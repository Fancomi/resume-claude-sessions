# Windows PowerShell 5.1+. Dot-source to use the functions.
[CmdletBinding()]
param(
    [string]$ClaudeCommand,
    [ValidateSet('wezterm', 'conhost', 'wt')][string]$TerminalHost = 'wezterm'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\wezterm.ps1')
. (Join-Path $PSScriptRoot 'scripts\session-picker.ps1')

function Get-ClaudeTranscriptTimes([System.IO.FileInfo]$File) {
    # Chat time = last actual user/assistant message record. Activity keeps the
    # old meaning (last record carrying any timestamp). Bookkeeping appended by
    # opening/idling a session must not move it up the list.
    $times = [pscustomobject]@{ Chat=$null; Activity=$null }
    $lines = @(Read-ResumeTailLines -File $File -MaxBytes 4194304)
    for ($index = $lines.Count - 1; $index -ge 0; $index--) {
        $line = $lines[$index]
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $isChat = $false
        if ($line -match '(?<!\\)"type"\s*:\s*"(?:user|assistant)"') {
            try {
                $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop
                if ($record.type -in @('user', 'assistant')) { $isChat = $true }
            } catch { $isChat = $false }
        }
        if ($line -match '"timestamp"\s*:\s*"([^"]+)"') {
            try {
                $parsed = [DateTimeOffset]::Parse($matches[1], [Globalization.CultureInfo]::InvariantCulture).LocalDateTime
            } catch { continue }
            if ($null -eq $times.Activity) { $times.Activity = $parsed }
            if ($isChat -and $null -eq $times.Chat) { $times.Chat = $parsed }
            if ($null -ne $times.Chat -and $null -ne $times.Activity) { break }
        }
    }
    return $times
}

function Get-ClaudeSessionFile([System.IO.FileInfo]$File) {
    $reader = $null
    $stream = $null
    try {
        # A running Claude process can append to the transcript during discovery.
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.File]::Open($File.FullName, 'Open', 'Read', $share)
        $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8, $true)
        while (-not $reader.EndOfStream) {
            $line = $reader.ReadLine()
            if (-not $line.Trim()) { continue }
            try { $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
            $cwd = $record.cwd
            if ($cwd -isnot [string] -or -not $cwd) { continue }
            if (-not (Test-Path -LiteralPath $cwd -PathType Container)) { return }
            if (-not (Test-ResumePathUnderOnlyUnder $cwd)) { return }
            $name = Split-Path -Path $cwd -Leaf
            $times = Get-ClaudeTranscriptTimes $File
            $activity = if ($null -ne $times.Activity) { $times.Activity } else { $File.LastWriteTime }
            $chat = if ($null -ne $times.Chat) { $times.Chat } else { $File.LastWriteTime }
            return [pscustomobject]@{
                Id=$File.BaseName; Cwd=$cwd; Name=$(if ($name) { $name } else { $cwd }); LastSeen=$activity; LastChat=$chat; LastActivity=$activity
            }
        }
    } catch {
        # Skip unreadable files and files that disappear during the scan.
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $stream) { $stream.Dispose() }
    }
}

function Start-ClaudeSessionScan([string]$ProjectsRoot, $Queue, $Control) {
    Start-ResumeSessionScan -ScriptPath $PSCommandPath -Root $ProjectsRoot -MissingMessage "找不到 Claude 会话目录：$ProjectsRoot" `
        -ReadCommand 'Get-ClaudeSessionFile' -RunningCommand 'Get-ClaudeRunningIds' `
        -RunningArguments @{ SessionsRoot=(Join-Path (Split-Path -Parent $ProjectsRoot) 'sessions') } `
        -SkipPattern '(?:^|[\\/])subagents[\\/]' -Queue $Queue -Control $Control
}

function Get-ClaudeRunningIds([string]$SessionsRoot) {
    $ids = @{}
    # Claude Code records each live process as sessions\<pid>.json, including sessions started
    # without --resume (for example from an editor extension). A file left behind by a crash can
    # name a reused PID, so the recorded start time must match the process.
    if ($SessionsRoot) {
        Get-ChildItem -LiteralPath $SessionsRoot -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                $record = Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($record.sessionId -isnot [string] -or -not $record.sessionId) { return }
                $process = Get-Process -Id ([int]$record.pid) -ErrorAction Stop
                if ($null -ne $record.procStart -and $process.StartTime.ToFileTimeUtc().ToString() -ne [string]$record.procStart) { return }
                $ids[$record.sessionId] = $true
            } catch { }
        }
    }
    try {
        Get-CimInstance Win32_Process -Filter "Name = 'claude.exe' OR Name = 'node.exe'" -ErrorAction Stop | ForEach-Object {
            if ($_.Name -eq 'node.exe' -and $_.CommandLine -notmatch '@anthropic-ai[\\/]claude-code[\\/]') { return }
            if ($_.CommandLine -match '(?:^|\s)--resume(?:\s+|=)["'']?([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})(?=$|[\s"''])') {
                $ids[$matches[1]] = $true
            }
        }
    } catch { }
    return $ids
}

function Resolve-ClaudeCommand([bool]$UseCustom, [string]$Value) {
    $extensions = @('.exe', '.com', '.cmd', '.bat', '.ps1')
    if ($UseCustom) {
        $value = $Value.Trim().Trim('"')
        if (-not $value) { throw '请输入替代命令名或程序路径，例如 claude-work.cmd。' }
        if ($value -match '[\\/]') {
            $file = Get-Item -LiteralPath $value -ErrorAction SilentlyContinue
            if ($file -is [IO.FileInfo] -and $file.Extension -in $extensions) { return $file.FullName }
        } else {
            $found = Get-Command -Name $value -CommandType Application,ExternalScript -ErrorAction SilentlyContinue |
                Where-Object {
                    [IO.Path]::GetExtension($_.Name) -in $extensions -and
                    ($_.Name -eq $value -or [IO.Path]::GetFileNameWithoutExtension($_.Name) -eq $value)
                } | Select-Object -First 1
            if ($found) { return $found.Source }
        }
        throw "找不到替代命令：$value。请输入 PATH 中的命令名或 .exe、.com、.cmd、.bat、.ps1 路径。"
    }

    $npmCommand = Join-Path $env:APPDATA 'npm\claude.cmd'
    if (Test-Path -LiteralPath $npmCommand -PathType Leaf) { return $npmCommand }
    $found = Get-Command -Name claude.exe,claude.cmd,claude.ps1,claude.bat -CommandType Application,ExternalScript -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($found) { return $found.Source }
    throw '找不到 claude。请安装 Claude Code，或勾选“用其他命令代替 claude”并输入启动命令。'
}

function New-ClaudeTabCommand($Session, [string]$Command, [switch]$Cli, [switch]$BypassPermissions) {
    $script = New-ResumeTabPrelude $Session.Cwd
    if (-not $Cli) {
        $script += '& ' + (ConvertTo-ResumeLiteral $Command) + ' --resume ' + (ConvertTo-ResumeLiteral $Session.Id)
        if ($BypassPermissions) { $script += ' --dangerously-skip-permissions' }
    }
    [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
}

function Invoke-ClaudeResume {
    $projectsRoot = $env:RESUME_PROJECTS_ROOT
    if (-not $projectsRoot) { $projectsRoot = Join-Path $env:USERPROFILE '.claude\projects' }
    $projectsRoot = [IO.Path]::GetFullPath($projectsRoot)
    $chosen = @(Show-ResumeSessionPicker -Provider 'Claude Code' -TerminalHost $TerminalHost -Sessions @() -StartScan {
        param($queue, $control)
        Start-ClaudeSessionScan -ProjectsRoot $projectsRoot -Queue $queue -Control $control
    } -InitialCommand $ClaudeCommand -ResolveCommand {
        param($useCustom, $value)
        Resolve-ClaudeCommand -UseCustom $useCustom -Value $value
    })
    if ($chosen.Count -eq 0) { return }

    $bypass = $env:RESUME_SKIP_PERMISSIONS -ne '0'
    Start-ResumeSessionWindows -Chosen $chosen -TerminalHost $TerminalHost -NewTabCommand {
        param($item, $cli)
        New-ClaudeTabCommand -Session $item.Session -Command $item.Command -Cli:$cli -BypassPermissions:$bypass
    } -StartWezTerm { param($groups) Start-ResumeWezTerm -Groups $groups -Provider 'Claude' }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-ClaudeResume }
    catch { Write-Error $_ -ErrorAction Continue; exit 1 }
}
