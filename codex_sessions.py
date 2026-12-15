#!/usr/bin/env python3
"""Read local Codex rollout metadata without changing any session files."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import sys
import uuid


SESSION_ID_SUFFIX = re.compile(r"([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})$")
TAIL_CHUNK_BYTES = 256 * 1024


def is_subagent(source):
    if isinstance(source, str):
        return source.lower().replace("_", "").startswith("subagent")
    if isinstance(source, dict):
        return any(str(key).lower().replace("_", "") == "subagent" for key in source)
    return False


def parse_timestamp(value):
    if not isinstance(value, str) or not value:
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.timestamp()


def is_chat_record(record):
    """Only real user/assistant chat messages count as chat activity."""
    record_type = record.get("type")
    payload = record.get("payload")
    if not isinstance(payload, dict):
        payload = {}
    if record_type == "response_item":
        return payload.get("type") == "message" and payload.get("role") in ("user", "assistant")
    if record_type == "event_msg":
        return payload.get("type") in ("user_message", "agent_message")
    return False


def read_last_chat_time(path):
    """Scan backwards for the last user/assistant message timestamp."""
    try:
        with path.open("rb") as stream:
            stream.seek(0, os.SEEK_END)
            position = stream.tell()
            leftover = b""
            while position > 0:
                take = min(TAIL_CHUNK_BYTES, position)
                position -= take
                stream.seek(position)
                data = stream.read(take) + leftover
                lines = data.split(b"\n")
                if position > 0:
                    leftover = lines.pop(0)
                else:
                    leftover = b""
                for raw in reversed(lines):
                    raw = raw.strip()
                    if not raw:
                        continue
                    try:
                        record = json.loads(raw.decode("utf-8", errors="replace"))
                    except (ValueError, TypeError):
                        continue
                    if not isinstance(record, dict) or not is_chat_record(record):
                        continue
                    stamp = record.get("timestamp")
                    if not stamp and isinstance(record.get("payload"), dict):
                        stamp = record["payload"].get("timestamp")
                    parsed = parse_timestamp(stamp)
                    if parsed is not None:
                        return parsed
    except (OSError, ValueError):
        return None
    return None


def sort_mode_from_env():
    return "activity" if os.environ.get("RESUME_SORT") == "activity" else "chat"


def effective_time(session, sort_mode):
    if sort_mode == "activity":
        return session["last_seen"]
    return session.get("last_chat", session["last_seen"])


def path_under_scope(cwd):
    root = os.environ.get("RESUME_ONLY_UNDER")
    if not root:
        return True
    root_real = os.path.normcase(os.path.realpath(root)).rstrip(os.sep) or os.sep
    cwd_real = os.path.normcase(os.path.realpath(cwd)).rstrip(os.sep) or os.sep
    if cwd_real == root_real:
        return True
    prefix = root_real if root_real.endswith(os.sep) else root_real + os.sep
    return cwd_real.startswith(prefix)


def read_session(path, include_subagents=False):
    try:
        with path.open(encoding="utf-8-sig", errors="replace") as stream:
            # Metadata is at the start; never scan a whole conversation looking for it.
            for line_number, line in enumerate(stream):
                if line_number >= 64:
                    break
                try:
                    record = json.loads(line)
                except (ValueError, TypeError):
                    continue
                if not isinstance(record, dict) or record.get("type") != "session_meta":
                    continue
                meta = record.get("payload")
                if not isinstance(meta, dict):
                    continue
                if not include_subagents and any(
                    is_subagent(meta.get(key)) for key in ("source", "thread_source")
                ):
                    return None
                session_id = meta.get("id") or meta.get("session_id")
                if not session_id:
                    match = SESSION_ID_SUFFIX.search(path.stem)
                    session_id = match.group(1) if match else ""
                session_id = str(uuid.UUID(str(session_id)))
                cwd = meta.get("cwd")
                if not isinstance(cwd, str) or not Path(cwd).is_absolute() or not Path(cwd).is_dir():
                    return None
                if not path_under_scope(cwd):
                    return None
                modified = path.stat().st_mtime
                last_chat = read_last_chat_time(path)
                return {
                    "id": session_id,
                    "cwd": cwd,
                    "name": Path(cwd).name or cwd,
                    "last_seen": modified,
                    "last_chat": last_chat if last_chat is not None else modified,
                }
    except (OSError, ValueError):
        # A deleted, unreadable, malformed, or incomplete rollout must not hide the others.
        return None
    return None


def discover_sessions(root, include_subagents=False, sort_mode=None):
    sessions = {}
    for path in Path(root).rglob("*.jsonl"):
        session = read_session(path, include_subagents)
        if session is None:
            continue
        previous = sessions.get(session["id"])
        if previous is None or session["last_seen"] > previous["last_seen"]:
            sessions[session["id"]] = session
    if sort_mode is None:
        sort_mode = sort_mode_from_env()
    return sorted(sessions.values(), key=lambda s: (-effective_time(s, sort_mode), s["id"]))


def main():
    default_home = os.environ.get("RESUME_CODEX_HOME") or os.environ.get("CODEX_HOME") or str(Path.home() / ".codex")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(default_home) / "sessions")
    parser.add_argument("--include-subagents", action="store_true")
    parser.add_argument("--format", choices=("json", "nul"), default="json")
    args = parser.parse_args()
    if not args.root.is_dir():
        parser.error("Sessions directory not found: %s" % args.root)
    sessions = discover_sessions(args.root, args.include_subagents)
    if args.format == "nul":
        for session in sessions:
            fields = (
                str(int(session.get("last_chat", session["last_seen"]))),
                str(int(session["last_seen"])),
                session["id"],
                session["cwd"],
            )
            sys.stdout.buffer.write(("\0".join(fields) + "\0").encode("utf-8"))
    else:
        # ensure_ascii also works in Windows consoles with a legacy code page.
        print(json.dumps(sessions, ensure_ascii=True, indent=2))


if __name__ == "__main__":
    main()
