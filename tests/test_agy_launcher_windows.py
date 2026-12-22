"""Windows AGY launcher tests: discovery, presence lock, hosts, and script byte formats."""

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
SCRIPT = ROOT / "resume-agy-sessions.ps1"
BAT = ROOT / "还原AGY会话.bat"

LIVE = "11111111-1111-4111-8111-111111111111"
IDLE = "22222222-2222-4222-8222-222222222222"
ARCHIVED = "33333333-3333-4333-8333-333333333333"
DELETED = "44444444-4444-4444-8444-444444444444"


def ps_literal(value):
    return "'" + str(value).replace("'", "''") + "'"


@unittest.skipUnless(POWERSHELL, "Windows PowerShell is required")
class WindowsAgyLauncherTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="resume-agy-test-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.home = self.root / "agy"
        for sub in ("conversations", "annotations", "presence"):
            (self.home / sub).mkdir(parents=True)
        self.work1 = self.root / "work space's"
        self.work2 = self.root / "work-two"
        self.work1.mkdir()
        self.work2.mkdir()

    def run_ps(self, body):
        source = (
            "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n"
            "$ErrorActionPreference = 'Stop'\n. " + ps_literal(SCRIPT) + "\n"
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
        return result.stdout.strip()

    def populate_fixture(self):
        for cid, mtime in ((LIVE, 1797920000), (IDLE, 1797910000), (ARCHIVED, 1797915000)):
            db_file = self.home / "conversations" / f"{cid}.db"
            db_file.write_bytes(b"")
            os.utime(db_file, (mtime, mtime))
        (self.home / "annotations" / f"{ARCHIVED}.pbtxt").write_text(
            'title:"Old" archived:true\n', encoding="utf-8"
        )
        (self.home / "presence" / f"{LIVE}.lock").write_bytes(b"")
        (self.home / "presence" / f"{IDLE}.lock").write_bytes(b"")
        records = [
            {"workspace": str(self.work1), "timestamp": 1797920000000, "conversationId": LIVE},
            {"workspace": str(self.work2), "timestamp": 1797910000000, "conversationId": IDLE},
            {"workspace": str(self.work1), "timestamp": 1797915000000, "conversationId": ARCHIVED},
            {"workspace": str(self.work1), "timestamp": 1797916000000, "conversationId": DELETED},
            {"workspace": str(self.root / "missing"), "timestamp": 1797917000000, "conversationId": "55555555-5555-4555-8555-555555555555"},
        ]
        (self.home / "history.jsonl").write_text(
            "{broken\n" + "\n".join(json.dumps(r) for r in records) + "\n",
            encoding="utf-8",
        )

    def test_discovery_filters_archived_deleted_and_detects_locked_presence(self):
        self.populate_fixture()
        body = (
            "function Get-CimInstance { }\n"
            "$lockPath = " + ps_literal(self.home / "presence" / f"{LIVE}.lock") + "\n"
            "$lock = [IO.File]::Open($lockPath, 'Open', 'ReadWrite', 'None')\n"
            "try {\n"
            "    $sessions = @(Get-AgySessions -DataHome " + ps_literal(self.home) + ")\n"
            "    $running = @(Get-AgyRunningIds -DataHome " + ps_literal(self.home) + ").Keys\n"
            "    ConvertTo-Json -InputObject @{ ids=@($sessions | ForEach-Object { $_.Id }); running=@($running) } -Compress\n"
            "} finally { $lock.Dispose() }\n"
        )
        data = json.loads(self.run_ps(body).splitlines()[-1])
        self.assertEqual(data["ids"], [LIVE, IDLE])
        self.assertEqual(data["running"], [LIVE])

    def test_background_scan_enqueues_complete_results(self):
        self.populate_fixture()
        body = (
            "$queue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()\n"
            "$control = [hashtable]::Synchronized(@{ Cancelled=$false })\n"
            "$worker = Start-AgySessionScan -DataHome " + ps_literal(self.home) + " -Queue $queue -Control $control\n"
            "[void]$worker.PowerShell.EndInvoke($worker.Handle)\n"
            "$worker.PowerShell.Dispose()\n"
            "$events = @(); $entry = $null\n"
            "while ($queue.TryDequeue([ref]$entry)) {\n"
            "    if ($entry.Kind -eq 'error') { throw $entry.Message }\n"
            "    $events += [pscustomobject]@{ kind=$entry.Kind; ids=@($entry.Sessions | ForEach-Object { $_.Id }) }\n"
            "}\n"
            "ConvertTo-Json -InputObject $events -Depth 4 -Compress\n"
        )
        events = json.loads(self.run_ps(body).splitlines()[-1])
        self.assertEqual([e["kind"] for e in events], ["complete"])
        self.assertEqual(events[0]["ids"], [LIVE, IDLE])

    def launch(self, host=None, separate=False, skip_permissions=None):
        script_path = str(SCRIPT).replace("'", "''")
        script = f"$ErrorActionPreference = 'Stop'\n. '{script_path}'"
        if host:
            script += f" -TerminalHost {host}"
        script += r"""
$AgyCommand = 'fake-agy.exe'
$DataHome = 'C:\fixture-agy-home'
$env:RESUME_AUTO_SELECT = '0'
$env:RESUME_DRY_RUN = '0'
$script:launches = New-Object 'System.Collections.Generic.List[object]'
$script:weztermGroups = @()
function Resolve-AgyCommand { return 'C:\fixture\agy.exe' }
function Start-ResumeWezTerm {
    param($Groups, $Provider)
    if ($Provider -ne 'Agy') { throw "Unexpected provider: $Provider" }
    $script:weztermGroups = @($Groups)
}
function Start-Process {
    param($FilePath, $ArgumentList)
    $script:launches.Add([pscustomobject]@{ File=$FilePath; Arguments=$ArgumentList })
}
function Get-Command {
    param($Name, $CommandType, $ErrorAction)
    if ($Name -ne 'wt.exe') { throw 'Unexpected executable lookup' }
    [pscustomobject]@{ Source='C:\fixture\wt.exe' }
}
function Show-AgySessionPicker {
    param($Sessions, $RunningIds, $DataHome)
    if (@($Sessions).Count -ne 0) { throw 'Interactive picker must start without a full scan' }
    $s1 = [pscustomobject]@{ Id='11111111-1111-4111-8111-111111111111'; Cwd="C:\test space's"; Name='one'; LastSeen=(Get-Date) }
    $s2 = [pscustomobject]@{ Id='22222222-2222-4222-8222-222222222222'; Cwd='C:\test-two'; Name='two'; LastSeen=(Get-Date) }
    [pscustomobject]@{ Session=$s1; Group='1'; Cli=$true }
    $secondGroup = if ($script:separate) { 'single-two' } else { '1' }
    [pscustomobject]@{ Session=$s2; Group=$secondGroup; Cli=$false }
}
"""
        script += f"$script:separate = ${str(separate).lower()}\n"
        script += "$env:RESUME_SKIP_PERMISSIONS = " + ("$null" if skip_permissions is None else f"'{skip_permissions}'") + "\n"
        script += r"""
Invoke-AgyResume
ConvertTo-Json -InputObject @{ launches=@($script:launches.ToArray()); groups=@($script:weztermGroups) } -Depth 8 -Compress
"""
        encoded = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
        result = subprocess.run(
            [POWERSHELL, "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            timeout=15,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def decoded_commands(self, launches):
        commands = []
        for launch in launches:
            arguments = launch["Arguments"]
            for index, argument in enumerate(arguments):
                if argument == "-EncodedCommand":
                    commands.append(base64.b64decode(arguments[index + 1]).decode("utf-16-le"))
        return commands

    def assert_session_commands(self, launches, bypass=True):
        commands = self.decoded_commands(launches)
        self.assertEqual(len(commands), 3)
        resumed = [command for command in commands if " --resume " in command]
        self.assertEqual(len(resumed), 2)
        for command in resumed:
            self.assertIn("'C:\\fixture\\agy.exe'", command)
            if bypass:
                self.assertIn("--dangerously-skip-permissions", command)
            else:
                self.assertNotIn("--dangerously-skip-permissions", command)
        self.assertIn("Set-Location -LiteralPath 'C:\\test space''s'", commands[0])

    def test_wezterm_wt_conhost_and_skip_permissions(self):
        default_res = self.launch()
        self.assertEqual(len(default_res["groups"]), 1)
        self.assert_session_commands([{"Arguments": tab["args"]} for tab in default_res["groups"][0]["tabs"]], bypass=True)

        safe_res = self.launch(skip_permissions="0")
        self.assert_session_commands([{"Arguments": tab["args"]} for tab in safe_res["groups"][0]["tabs"]], bypass=False)

        sep_res = self.launch(separate=True)
        self.assertEqual([len(g["tabs"]) for g in sep_res["groups"]], [2, 1])

        wt_res = self.launch("wt")["launches"]
        self.assertEqual(len(wt_res), 1)
        self.assertEqual(wt_res[0]["Arguments"].count("new-tab"), 3)
        self.assert_session_commands(wt_res)

        conhost_res = self.launch("conhost")["launches"]
        self.assertEqual(len(conhost_res), 3)
        self.assert_session_commands(conhost_res)

    def test_bat_passthrough_list_and_nonzero_exit_on_missing_dir(self):
        self.populate_fixture()
        res_ok = subprocess.run(
            ["cmd.exe", "/d", "/c", "call", str(BAT), "-DataHome", str(self.home), "-List"],
            cwd=str(ROOT),
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            timeout=20,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
        listed = json.loads(res_ok.stdout)
        self.assertEqual([s["Id"] for s in listed], [LIVE, IDLE])

        res_err = subprocess.run(
            ["cmd.exe", "/d", "/c", "call", str(BAT), "-DataHome", str(self.root / "missing-home"), "-List"],
            cwd=str(ROOT),
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            timeout=20,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.assertNotEqual(res_err.returncode, 0)

    def test_windows_script_encodings_and_bat_ascii_contract(self):
        # .ps1 files must be UTF-8 with BOM and CRLF.
        for path in (SCRIPT, ROOT / "scripts" / "wezterm.ps1"):
            raw = path.read_bytes()
            self.assertTrue(raw.startswith(b"\xef\xbb\xbf"), f"{path.name} must have UTF-8 BOM")
            body = raw[3:].decode("utf-8")
            self.assertEqual(body.replace("\r\n", "").count("\n"), 0, f"{path.name} must use CRLF")
            self.assertEqual(body.replace("\r\n", "").count("\r"), 0, f"{path.name} must use CRLF")

        # .bat must be UTF-8 without BOM, CRLF, fixed 3-line header, pure ASCII after :run.
        raw_bat = BAT.read_bytes()
        self.assertFalse(raw_bat.startswith(b"\xef\xbb\xbf"), "bat must not have UTF-8 BOM")
        text_bat = raw_bat.decode("utf-8")
        self.assertEqual(text_bat.replace("\r\n", "").count("\n"), 0, "bat must use CRLF")
        lines = text_bat.split("\r\n")
        self.assertEqual(lines[:3], ["@echo off", "chcp 65001 >nul", "goto :run"])
        in_run = False
        for idx, line in enumerate(lines, start=1):
            if line.strip().lower() == ":run":
                in_run = True
                continue
            if in_run:
                self.assertTrue(all(ord(ch) <= 127 for ch in line), f"Non-ASCII in :run at line {idx}: {line!r}")
        self.assertTrue(in_run, "Missing :run label")


if __name__ == "__main__":
    unittest.main()
