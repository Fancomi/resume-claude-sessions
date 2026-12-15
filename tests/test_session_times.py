"""Sort/date basis tests for Claude and Codex session discovery.

The list must use the last real chat message time (user/assistant), not
bookkeeping records or file mtimes touched by opening/idling sessions.
"""

import datetime as dt
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "resume-sessions.sh"
CLAUDE_ENTRY = ROOT / "resume-claude-sessions.sh"
CODEX_ENTRY = ROOT / "resume-codex-sessions.sh"
HELPER = ROOT / "codex_sessions.py"

sys.path.insert(0, str(ROOT))
import codex_sessions  # noqa: E402
from bridge.comate_bridge_client import BridgeCandidate, detect_workspace_root  # noqa: E402


def local_label(iso_utc):
    stamp = dt.datetime.fromisoformat(iso_utc.replace("Z", "+00:00")).timestamp()
    return time.strftime("%m-%d %H:%M", time.localtime(stamp))


def compact(record):
    return json.dumps(record, separators=(",", ":"))


def session_id(digit):
    return digit * 8 + "-" + "-".join([digit * 4] * 3) + "-" + digit * 12


@unittest.skipIf(os.name == "nt", "requires bash and POSIX tools")
class ClaudeSortTimeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name in ("resume-sessions.sh", "resume-claude-sessions.sh", "resume-codex-sessions.sh"):
            target = self.root / name
            shutil.copy2(ROOT / name, target)
            target.chmod(0o755)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        fake_claude = self.bin / "claude"
        fake_claude.write_text("#!/usr/bin/env bash\necho fake-claude \"$@\"\n")
        fake_claude.chmod(0o755)
        self.projects = self.root / "projects" / "proj"
        self.projects.mkdir(parents=True)
        self.work = self.root / "work"
        self.work.mkdir()

    def write_session(self, name, records):
        path = self.projects / (name + ".jsonl")
        path.write_text("".join(compact(r) + "\n" for r in records), encoding="utf-8")
        now = time.time()
        os.utime(path, (now, now))  # mtime much newer than any chat record
        return path

    def run_launcher(self, extra_env=None):
        env = dict(os.environ)
        python_dir = os.path.dirname(os.path.realpath(sys.executable))
        env["PATH"] = os.pathsep.join(
            dict.fromkeys([str(self.bin), python_dir, "/usr/bin", "/bin", "/usr/local/bin"])
        )
        env.update({
            "HOME": str(self.root),
            "RESUME_PROJECTS_ROOT": str(self.root / "projects"),
            "RESUME_AUTO_SELECT": "1",
            "RESUME_FORCE_LAUNCH": "print",
            "RESUME_PYBIN": sys.executable,
            "TMPDIR": str(self.root),
        })
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(self.root / CLAUDE_ENTRY.name)],
            cwd=self.root, env=env, capture_output=True, text=True, timeout=30,
        )

    def test_chat_time_ignores_bookkeeping_and_progress_timestamps(self):
        self.write_session(session_id("1"), [
            {"type": "user", "cwd": str(self.work), "timestamp": "2026-12-01T10:00:00.000Z"},
            {"type": "assistant", "cwd": str(self.work), "timestamp": "2026-12-01T10:01:00.000Z"},
            # Nested message type spoofing + bookkeeping records with newer stamps.
            {"type": "progress", "timestamp": "2026-12-10T10:00:00.000Z",
             "data": {"message": {"type": "user"}}},
            {"type": "queue-operation", "timestamp": "2026-12-11T10:00:00.000Z"},
            {"type": "system", "timestamp": "2026-12-12T10:00:00.000Z"},
        ])
        result = self.run_launcher()
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        self.assertIn("[%s]" % local_label("2026-12-01T10:01:00.000Z"), result.stdout)

    def test_activity_sort_mode_keeps_legacy_timestamp(self):
        self.write_session(session_id("2"), [
            {"type": "user", "cwd": str(self.work), "timestamp": "2026-12-01T10:00:00.000Z"},
            {"type": "assistant", "cwd": str(self.work), "timestamp": "2026-12-01T10:01:00.000Z"},
            {"type": "queue-operation", "timestamp": "2026-12-11T10:00:00.000Z"},
        ])
        result = self.run_launcher({"RESUME_SORT": "activity"})
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        self.assertIn("[%s]" % local_label("2026-12-11T10:00:00.000Z"), result.stdout)

    def test_session_without_chat_records_falls_back_to_mtime(self):
        path = self.write_session(session_id("3"), [
            {"type": "cost-state", "cwd": str(self.work)},
        ])
        result = self.run_launcher()
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        self.assertIn("[%s]" % time.strftime("%m-%d %H:%M", time.localtime(path.stat().st_mtime)),
                      result.stdout)

    def test_claude_only_under_filters_by_directory_boundary(self):
        scope = self.root / "scope"
        inside = scope / "project"
        sibling = self.root / "scope2" / "project"
        inside.mkdir(parents=True)
        sibling.mkdir(parents=True)
        self.write_session(session_id("1"), [
            {"type": "user", "cwd": str(inside), "timestamp": "2026-12-01T10:00:00.000Z"},
        ])
        self.write_session(session_id("2"), [
            {"type": "user", "cwd": str(sibling), "timestamp": "2026-12-02T10:00:00.000Z"},
        ])
        result = self.run_launcher({
            "RESUME_ONLY_UNDER": str(scope),
            "RESUME_AUTO_SELECT": "0",
            "RESUME_FORCE_SELECT": "tui",
            "RESUME_FORCE_LAUNCH": "print",
        })
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        self.assertIn(str(inside), result.stderr)
        self.assertNotIn(str(sibling), result.stderr)


@unittest.skipIf(os.name == "nt", "requires bash and POSIX tools")
class CodexSortTimeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "codex"
        self.sessions = self.home / "sessions"
        self.sessions.mkdir(parents=True)
        self.work = self.root / "work"
        self.work.mkdir()

    def write_rollout(self, identifier, records, mtime=None):
        folder = self.sessions / "2026" / "12" / "01"
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / ("rollout-2026-12-01T10-00-00-%s.jsonl" % identifier)
        with path.open("w", encoding="utf-8") as stream:
            for record in records:
                stream.write(compact(record) + "\n")
        stamp = time.time() if mtime is None else mtime
        os.utime(path, (stamp, stamp))
        return path

    def test_codex_last_chat_ignores_events_and_tool_records(self):
        identifier = session_id("4")
        meta = {"type": "session_meta", "timestamp": "2026-12-01T09:00:00.000Z",
                "payload": {"id": identifier, "cwd": str(self.work)}}
        chat = {"type": "response_item", "timestamp": "2026-12-01T10:01:00.000Z",
                "payload": {"type": "message", "role": "assistant", "content": []}}
        event = {"type": "event_msg", "timestamp": "2026-12-10T10:00:00.000Z",
                 "payload": {"type": "token_count"}}
        tool = {"type": "response_item", "timestamp": "2026-12-11T10:00:00.000Z",
                "payload": {"type": "function_call"}}
        path = self.write_rollout(identifier, [meta, chat, event, tool])
        sessions = codex_sessions.discover_sessions(self.sessions)
        self.assertEqual(len(sessions), 1)
        self.assertEqual(sessions[0]["last_seen"], path.stat().st_mtime)
        self.assertEqual(
            int(sessions[0]["last_chat"]),
            int(dt.datetime.fromisoformat(chat["timestamp"].replace("Z", "+00:00")).timestamp()),
        )

    def test_codex_nul_output_includes_chat_and_activity(self):
        identifier = session_id("5")
        self.write_rollout(identifier, [
            {"type": "session_meta", "payload": {"id": identifier, "cwd": str(self.work)}},
            {"type": "response_item", "timestamp": "2026-12-01T10:01:00.000Z",
             "payload": {"type": "message", "role": "user", "content": []}},
        ])
        result = subprocess.run(
            [sys.executable, str(HELPER), "--root", str(self.sessions), "--format", "nul"],
            capture_output=True, timeout=30,
        )
        self.assertEqual(result.returncode, 0)
        fields = result.stdout.decode().split("\0")
        self.assertEqual(fields[2], identifier)
        self.assertEqual(int(fields[0]), int(dt.datetime.fromisoformat(
            "2026-12-01T10:01:00+00:00").timestamp()))
        self.assertGreater(int(fields[1]), int(fields[0]))


@unittest.skipIf(os.name == "nt", "requires bash and POSIX tools")
class CodexScopeFilterTests(unittest.TestCase):
    def test_codex_only_under_filters_realpath_prefix(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        home = root / "codex"
        sessions = home / "sessions"
        sessions.mkdir(parents=True)
        inside = root / "scope" / "work"
        sibling = root / "scope2" / "work"
        inside.mkdir(parents=True)
        sibling.mkdir(parents=True)
        for digit, cwd in (("6", inside), ("7", sibling)):
            identifier = session_id(digit)
            folder = sessions / "2026" / "12" / "01"
            folder.mkdir(parents=True, exist_ok=True)
            path = folder / ("rollout-2026-12-01T10-00-00-%s.jsonl" % identifier)
            path.write_text(compact({
                "type": "session_meta",
                "payload": {"id": identifier, "cwd": str(cwd)},
            }) + "\n", encoding="utf-8")
        old = os.environ.get("RESUME_ONLY_UNDER")
        os.environ["RESUME_ONLY_UNDER"] = str(root / "scope")
        try:
            found = codex_sessions.discover_sessions(sessions)
        finally:
            if old is None:
                os.environ.pop("RESUME_ONLY_UNDER", None)
            else:
                os.environ["RESUME_ONLY_UNDER"] = old
        self.assertEqual([s["id"] for s in found], [session_id("6")])


class WorkspaceAutoDetectTests(unittest.TestCase):
    def candidate(self, identity, root, focused=None):
        return BridgeCandidate(
            identity=identity,
            socket_path="/tmp/%s.sock" % identity,
            metadata_path="/tmp/%s.json" % identity,
            server_pid=1,
            workspace_roots=(str(root),),
            focused=focused,
        )

    def test_prefers_focused_candidate_among_multiple_windows(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        a = root / "a"
        b = root / "b"
        a.mkdir()
        b.mkdir()
        candidates = [
            self.candidate("one", a, focused=False),
            self.candidate("two", b, focused=True),
        ]
        self.assertEqual(detect_workspace_root(candidates, cwd=str(root)), str(b.resolve()))

    def test_matches_cwd_when_no_single_focused_and_ambiguous(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        a = root / "a"
        b = root / "b"
        (a / "sub").mkdir(parents=True)
        b.mkdir()
        candidates = [
            self.candidate("one", a, focused=False),
            self.candidate("two", b, focused=False),
        ]
        self.assertEqual(detect_workspace_root(candidates, cwd=str(a / "sub")), str(a.resolve()))
        outside = root / "outside"
        outside.mkdir()
        self.assertIsNone(detect_workspace_root(candidates, cwd=str(outside)))


if __name__ == "__main__":
    unittest.main()
