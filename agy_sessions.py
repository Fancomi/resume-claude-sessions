#!/usr/bin/env python3
"""Read local Antigravity (agy) conversation metadata without modifying any files."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
from urllib.parse import unquote, urlparse
import uuid


RFC3339_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})?$"
)
ARCHIVED_RE = re.compile(r"(?:^|\s)archived\s*:\s*true(?:\s|$)")


def parse_file_uri(uri):
    if not isinstance(uri, str) or not uri:
        return None
    if not uri.startswith("file://"):
        return uri
    parsed = urlparse(uri)
    path = unquote(parsed.path or "")
    if parsed.netloc and parsed.netloc.lower() != "localhost":
        path = f"//{parsed.netloc}{path}"
    elif len(path) >= 3 and path[0] == "/" and path[2] == ":" and path[1].isalpha():
        path = path[1:]
    if os.name == "nt":
        path = path.replace("/", "\\")
    return path


def parse_timestamp(value):
    if value is None:
        return None
    if isinstance(value, (int, float)):
        # history.jsonl stores epoch milliseconds; normalize to seconds.
        ts = float(value)
        if ts > 1e12:
            ts /= 1000.0
        return ts if ts > 0 else None
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text or text.startswith("0001-01-01"):
        return None
    match = RFC3339_RE.match(text)
    if not match:
        return None
    date_part, time_part, frac, tz_part = match.groups()
    micro = int((frac or "0")[:6].ljust(6, "0"))
    iso = f"{date_part}T{time_part}.{micro:06d}"
    if not tz_part or tz_part == "Z":
        dt = datetime.fromisoformat(iso).replace(tzinfo=timezone.utc)
    else:
        dt = datetime.fromisoformat(iso + tz_part)
    return dt.timestamp()


def normalize_id(raw_id):
    try:
        return str(uuid.UUID(str(raw_id)))
    except (ValueError, TypeError, AttributeError):
        return None


def is_archived_annotation(root, conversation_id):
    path = Path(root) / "annotations" / f"{conversation_id}.pbtxt"
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    return bool(ARCHIVED_RE.search(text))


def conversation_db_mtime(root, conversation_id, require_db):
    conv_dir = Path(root) / "conversations"
    conv_db = conv_dir / f"{conversation_id}.db"
    try:
        return conv_db.stat().st_mtime
    except OSError:
        if require_db:
            return None
        return 0.0


def _merge_session(sessions, conversation_id, cwd, last_seen):
    if not conversation_id or not cwd or last_seen is None or last_seen <= 0:
        return
    cwd_path = Path(cwd)
    if not cwd_path.is_absolute() or not cwd_path.is_dir():
        return
    previous = sessions.get(conversation_id)
    if previous is None or last_seen > previous["last_seen"]:
        sessions[conversation_id] = {
            "id": conversation_id,
            "cwd": str(cwd_path),
            "name": cwd_path.name or str(cwd_path),
            "last_seen": float(last_seen),
        }


def _read_summaries_db(root, include_subagents, require_db):
    db_path = Path(root) / "conversation_summaries.db"
    if not db_path.is_file():
        return {}
    sessions = {}
    conn = None
    try:
        uri = f"file:{db_path.as_posix()}?mode=ro"
        conn = sqlite3.connect(uri, uri=True, timeout=2.0)
        cur = conn.cursor()
        archived_ids = set()
        try:
            for (cid,) in cur.execute(
                "SELECT conversation_id FROM conversations_fts WHERE chunk_index = -1 AND archived = 1"
            ):
                norm = normalize_id(cid)
                if norm:
                    archived_ids.add(norm)
        except sqlite3.Error:
            pass
        rows = cur.execute(
            "SELECT conversation_id, last_modified_time, workspace_uris, "
            "parent_conversation_id, nesting_depth "
            "FROM conversation_summaries"
        ).fetchall()
        for cid, last_modified, uris_raw, parent_id, nesting_depth in rows:
            norm_id = normalize_id(cid)
            if not norm_id:
                continue
            if not include_subagents and (parent_id or (nesting_depth or 0) > 0):
                continue
            if norm_id in archived_ids or is_archived_annotation(root, norm_id):
                continue
            db_mtime = conversation_db_mtime(root, norm_id, require_db)
            if db_mtime is None:
                continue
            last_seen = parse_timestamp(last_modified)
            if last_seen is None:
                continue
            if db_mtime > last_seen:
                last_seen = db_mtime
            cwd = None
            try:
                uris = json.loads(uris_raw) if isinstance(uris_raw, str) else []
            except (ValueError, TypeError):
                uris = []
            if isinstance(uris, list):
                for entry in uris:
                    candidate = parse_file_uri(entry)
                    if candidate and Path(candidate).is_absolute() and Path(candidate).is_dir():
                        cwd = candidate
                        break
            if cwd:
                _merge_session(sessions, norm_id, cwd, last_seen)
    except sqlite3.Error:
        return {}
    finally:
        if conn is not None:
            conn.close()
    return sessions


def _read_history_jsonl(root, require_db):
    history_path = Path(root) / "history.jsonl"
    if not history_path.is_file():
        return {}
    sessions = {}
    try:
        with history_path.open(encoding="utf-8-sig", errors="replace") as stream:
            for line in stream:
                line = line.strip()
                if not line:
                    continue
                try:
                    record = json.loads(line)
                except (ValueError, TypeError):
                    continue
                if not isinstance(record, dict):
                    continue
                norm_id = normalize_id(record.get("conversationId"))
                if not norm_id or is_archived_annotation(root, norm_id):
                    continue
                db_mtime = conversation_db_mtime(root, norm_id, require_db)
                if db_mtime is None:
                    continue
                cwd = record.get("workspace")
                ts = parse_timestamp(record.get("timestamp"))
                if ts is None:
                    ts = db_mtime if db_mtime > 0 else None
                elif db_mtime > ts:
                    ts = db_mtime
                if isinstance(cwd, str) and cwd:
                    _merge_session(sessions, norm_id, cwd, ts)
    except OSError:
        return {}
    return sessions


def discover_sessions(root, include_subagents=False):
    root_path = Path(root)
    require_db = (root_path / "conversations").is_dir()
    sessions = _read_summaries_db(root_path, include_subagents, require_db)
    # Merge history.jsonl so newly created sessions or DB-less installations still appear.
    for cid, session in _read_history_jsonl(root_path, require_db).items():
        _merge_session(sessions, cid, session["cwd"], session["last_seen"])
    return sorted(sessions.values(), key=lambda s: (-s["last_seen"], s["id"]))


def main():
    default_home = (
        os.environ.get("RESUME_AGY_HOME")
        or os.environ.get("ANTIGRAVITY_CLI_HOME")
        or str(Path.home() / ".gemini" / "antigravity-cli")
    )
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(default_home))
    parser.add_argument("--include-subagents", action="store_true")
    parser.add_argument("--format", choices=("json", "nul"), default="json")
    args = parser.parse_args()
    if not args.root.is_dir():
        parser.error("AGY data directory not found: %s" % args.root)
    sessions = discover_sessions(args.root, args.include_subagents)
    if args.format == "nul":
        for session in sessions:
            fields = (str(int(session["last_seen"])), session["id"], session["cwd"])
            sys.stdout.buffer.write(("\0".join(fields) + "\0").encode("utf-8"))
    else:
        print(json.dumps(sessions, ensure_ascii=True, indent=2))


if __name__ == "__main__":
    main()
