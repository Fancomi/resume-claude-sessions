"""Tests for agy_sessions.py discovery (SQLite summaries + history.jsonl fallback)."""

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "agy_sessions.py"

sys.path.insert(0, str(ROOT))
import agy_sessions  # noqa: E402


def session_id(digit):
    return digit * 8 + "-" + "-".join([digit * 4] * 3) + "-" + digit * 12


def to_file_uri(path):
    posix = Path(path).resolve().as_posix()
    if not posix.startswith("/"):
        posix = "/" + posix
    return "file://" + posix


def create_summaries_db(home, rows, archived_ids=()):
    db_path = Path(home) / "conversation_summaries.db"
    conn = sqlite3.connect(str(db_path))
    cur = conn.cursor()
    cur.execute(
        """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            last_modified_time DATETIME NOT NULL,
            workspace_uris TEXT NOT NULL,
            parent_conversation_id TEXT NOT NULL DEFAULT '',
            nesting_depth INTEGER NOT NULL DEFAULT 0
        )
        """
    )
    cur.execute(
        """
        CREATE TABLE conversations_fts (
            conversation_id TEXT,
            chunk_index INTEGER,
            archived INTEGER
        )
        """
    )
    for row in rows:
        cur.execute(
            "INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?)",
            row,
        )
    for cid in archived_ids:
        cur.execute("INSERT INTO conversations_fts VALUES (?, -1, 1)", (cid,))
    conn.commit()
    conn.close()


class AgyDiscoveryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "agy"
        (self.home / "conversations").mkdir(parents=True)
        (self.home / "annotations").mkdir(parents=True)
        self.work = self.root / "my project"
        self.work.mkdir()

    def touch_conv_db(self, cid, mtime=None):
        path = self.home / "conversations" / f"{cid}.db"
        path.write_bytes(b"")
        if mtime is not None:
            os.utime(path, (mtime, mtime))
        return path

    def test_reads_top_level_sessions_and_filters_subagents_and_archived(self):
        top_id = session_id("1")
        sub_id = session_id("2")
        arch_fts_id = session_id("3")
        arch_ann_id = session_id("4")
        missing_cwd_id = session_id("5")
        deleted_db_id = session_id("6")

        for cid in (top_id, sub_id, arch_fts_id, arch_ann_id, missing_cwd_id):
            self.touch_conv_db(cid, mtime=1700000000)

        (self.home / "annotations" / f"{arch_ann_id}.pbtxt").write_text(
            'title:"Old" archived:true\n', encoding="utf-8"
        )
        uri = json.dumps([to_file_uri(self.work)])
        missing_uri = json.dumps([to_file_uri(self.root / "does-not-exist")])

        create_summaries_db(
            self.home,
            rows=[
                (top_id, "Main", "2026-12-20 10:00:00+00:00", uri, "", 0),
                (sub_id, "Sub", "2026-12-20 10:05:00+00:00", uri, top_id, 1),
                (arch_fts_id, "ArchFTS", "2026-12-20 10:01:00+00:00", uri, "", 0),
                (arch_ann_id, "ArchAnn", "2026-12-20 10:02:00+00:00", uri, "", 0),
                (missing_cwd_id, "Gone", "2026-12-20 10:03:00+00:00", missing_uri, "", 0),
                (deleted_db_id, "Cleaned", "2026-12-20 10:04:00+00:00", uri, "", 0),
            ],
            archived_ids=(arch_fts_id,),
        )

        sessions = agy_sessions.discover_sessions(self.home)
        self.assertEqual([s["id"] for s in sessions], [top_id])
        self.assertEqual(Path(sessions[0]["cwd"]).resolve(), self.work.resolve())
        self.assertEqual(sessions[0]["name"], "my project")

        with_sub = agy_sessions.discover_sessions(self.home, include_subagents=True)
        self.assertEqual([s["id"] for s in with_sub], [sub_id, top_id])

    def test_falls_back_to_history_jsonl_and_ignores_malformed_lines(self):
        cid = session_id("a")
        self.touch_conv_db(cid, mtime=1700000100)
        ts_ms = int(time.time() * 1000)
        lines = [
            "{not json",
            json.dumps({"display": "no id", "workspace": str(self.work), "timestamp": ts_ms}),
            json.dumps({"display": "hi", "workspace": str(self.work), "timestamp": ts_ms, "conversationId": cid}),
        ]
        (self.home / "history.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8")

        sessions = agy_sessions.discover_sessions(self.home)
        self.assertEqual([s["id"] for s in sessions], [cid])
        self.assertAlmostEqual(sessions[0]["last_seen"], ts_ms / 1000.0, delta=0.05)

    def test_cli_outputs_json_and_nul_formats(self):
        cid = session_id("b")
        self.touch_conv_db(cid, mtime=1700000200)
        (self.home / "history.jsonl").write_text(
            json.dumps({"workspace": str(self.work), "timestamp": 1797920000000, "conversationId": cid}) + "\n",
            encoding="utf-8",
        )
        res_json = subprocess.run(
            [sys.executable, str(HELPER), "--root", str(self.home), "--format", "json"],
            capture_output=True,
            text=True,
            check=True,
        )
        parsed = json.loads(res_json.stdout)
        self.assertEqual([s["id"] for s in parsed], [cid])

        res_nul = subprocess.run(
            [sys.executable, str(HELPER), "--root", str(self.home), "--format", "nul"],
            capture_output=True,
            check=True,
        )
        parts = res_nul.stdout.decode("utf-8").split("\0")
        self.assertEqual(parts[:3], ["1797920000", cid, str(self.work)])


if __name__ == "__main__":
    unittest.main()
