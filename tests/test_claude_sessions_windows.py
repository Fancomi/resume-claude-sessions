"""Windows Claude discovery: running-session detection and background scan."""

import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
POWERSHELL = shutil.which("powershell.exe") if os.name == "nt" else None
SCRIPT = ROOT / "resume-claude-sessions.ps1"
LIVE = "11111111-1111-4111-8111-111111111111"
REUSED = "22222222-2222-4222-8222-222222222222"
DEAD = "33333333-3333-4333-8333-333333333333"


def ps_literal(value):
    return "'" + str(value).replace("'", "''") + "'"


@unittest.skipUnless(POWERSHELL, "Windows PowerShell is required")
class WindowsClaudeSessionTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="resume-claude-test-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.projects = self.root / "claude" / "projects"
        self.sessions = self.root / "claude" / "sessions"
        self.work = self.root / "work"
        for folder in (self.projects, self.sessions, self.work):
            folder.mkdir(parents=True)

    def run_powershell(self, body):
        source = (
            "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n"
            "$ErrorActionPreference = 'Stop'\n. " + ps_literal(SCRIPT) + "\n"
            # The fixture records describe this PowerShell process.
            "$sessionsRoot = " + ps_literal(self.sessions) + "\n"
            "function Write-SessionRecord($Name, $Record) {\n"
            "    [IO.File]::WriteAllText((Join-Path $sessionsRoot $Name), (ConvertTo-Json $Record))\n"
            "}\n"
            "$started = (Get-Process -Id $PID).StartTime.ToFileTimeUtc().ToString()\n"
            "Write-SessionRecord 'live.json' @{ pid=$PID; sessionId='" + LIVE + "'; procStart=$started }\n"
            "Write-SessionRecord 'reused.json' @{ pid=$PID; sessionId='" + REUSED + "'; procStart='1' }\n"
            "Write-SessionRecord 'dead.json' @{ pid=2147483000; sessionId='" + DEAD + "' }\n"
            "[IO.File]::WriteAllText((Join-Path $sessionsRoot 'broken.json'), '{not json')\n"
            + body
        )
        encoded = base64.b64encode(source.encode("utf-16-le")).decode("ascii")
        result = subprocess.run(
            [POWERSHELL, "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout.strip().splitlines()[-1])

    def test_claude_tab_command_carries_proxy_environment_without_mutating_process(self):
        result = self.run_powershell(
            "$env:HTTP_PROXY = $null\n"
            "$env:HTTPS_PROXY = $null\n"
            "$env:ALL_PROXY = $null\n"
            "$env:RESUME_PROXY = 'http://127.0.0.1:17890'\n"
            "$env:NO_PROXY = 'localhost,127.0.0.1'\n"
            "$session = [pscustomobject]@{ Id='" + LIVE + "'; Cwd='C:\\fixture work' }\n"
            "$encoded = New-ClaudeTabCommand -Session $session -Command 'claude.cmd'\n"
            "$decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded))\n"
            "ConvertTo-Json -Compress -InputObject @{ command=$decoded; http=$env:HTTP_PROXY; no=$env:NO_PROXY }\n"
        )
        self.assertIn("$env:HTTP_PROXY = 'http://127.0.0.1:17890';", result["command"])
        self.assertIn("$env:NO_PROXY = 'localhost,127.0.0.1,::1,.baidu-int.com,.bcebos.com';", result["command"])
        self.assertIn("& 'claude.cmd' --resume '" + LIVE + "'", result["command"])
        self.assertIsNone(result["http"])
        self.assertEqual(result["no"], "localhost,127.0.0.1")

    def test_only_live_session_records_count_as_running(self):
        ids = self.run_powershell(
            "function Get-CimInstance { }\n"
            "ConvertTo-Json -InputObject @((Get-ClaudeRunningIds -SessionsRoot $sessionsRoot).Keys) -Compress\n"
        )
        self.assertEqual(ids, [LIVE])

    def test_scan_reports_running_ids_and_skips_subagents(self):
        project = self.projects / "project"
        (project / LIVE / "subagents").mkdir(parents=True)
        record = {"type": "user", "cwd": str(self.work), "timestamp": "2026-12-01T10:00:00Z"}
        # Claude writes compact JSON.
        compact = {"separators": (",", ":")}
        transcript = json.dumps(record, **compact) + "\n" + json.dumps({"type": "cost-state"}, **compact) + "\n"
        (project / (LIVE + ".jsonl")).write_text(transcript, encoding="utf-8")
        (project / LIVE / "subagents" / "agent-1.jsonl").write_text(json.dumps(record) + "\n", encoding="utf-8")
        events = self.run_powershell(
            "$queue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()\n"
            "$control = [hashtable]::Synchronized(@{ Cancelled=$false })\n"
            "$worker = Start-ClaudeSessionScan -ProjectsRoot " + ps_literal(self.projects)
            + " -Queue $queue -Control $control\n"
            "[void]$worker.PowerShell.EndInvoke($worker.Handle)\n"
            "$worker.PowerShell.Dispose()\n"
            "$events = @()\n"
            "$entry = $null\n"
            "while ($queue.TryDequeue([ref]$entry)) {\n"
            "    if ($entry.Kind -eq 'error') { throw $entry.Message }\n"
            "    $events += [pscustomobject]@{\n"
            "        kind=$entry.Kind; ids=@($entry.Sessions | ForEach-Object { $_.Id })\n"
            "        running=@($entry.RunningIds.Keys)\n"
            "        seen=@($entry.Sessions | ForEach-Object { $_.LastSeen.ToUniversalTime().ToString('s') })\n"
            "    }\n"
            "}\n"
            "ConvertTo-Json -InputObject $events -Depth 4 -Compress\n"
        )
        self.assertEqual([event["kind"] for event in events], ["recent", "complete"])
        complete = events[-1]
        self.assertEqual(complete["ids"], [LIVE])
        self.assertIn(LIVE, complete["running"])
        self.assertNotIn(REUSED, complete["running"])
        self.assertEqual(complete["seen"], ["2026-12-01T10:00:00"])


if __name__ == "__main__":
    unittest.main()
