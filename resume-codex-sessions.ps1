# Windows PowerShell 5.1+; no Python dependency. Dot-source to use the functions.
[CmdletBinding()]
param(
    [Alias('CodexHome')][string]$DataHome,
    [string]$CodexCommand,
    [ValidateSet('wezterm', 'conhost', 'wt')][string]$TerminalHost = 'wezterm',
    [switch]$List,
    [switch]$AutoSelect,
    [switch]$DryRun,
    [switch]$IncludeSubagents
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\wezterm.ps1')
. (Join-Path $PSScriptRoot 'scripts\session-picker.ps1')

function Test-CodexSubagent($Source) {
    if ($Source -is [string]) { return ($Source -replace '_', '') -match '^subagent' }
    if ($null -ne $Source) {
        foreach ($key in $Source.PSObject.Properties.Name) {
            if (($key -replace '_', '') -eq 'subagent') { return $true }
        }
    }
    return $false
}

function Get-CodexTranscriptChatTime([System.IO.FileInfo]$File) {
    $lines = @(Read-ResumeTailLines -File $File -MaxBytes 4194304)
    for ($index = $lines.Count - 1; $index -ge 0; $index--) {
        $line = $lines[$index]
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $candidate = ($line -match '(?<!\\)"type"\s*:\s*"response_item"' -and $line -match '(?<!\\)"type"\s*:\s*"message"' -and $line -match '(?<!\\)"role"\s*:\s*"(?:user|assistant)"') -or ($line -match '(?<!\\)"type"\s*:\s*"event_msg"' -and $line -match '(?<!\\)"type"\s*:\s*"(?:user_message|agent_message)"')
        if (-not $candidate) { continue }
        try {
            $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop
            $payload = $record.payload
            if ($null -eq $payload) { continue }
            $isChat = ($record.type -eq 'response_item' -and $payload.type -eq 'message' -and $payload.role -in @('user', 'assistant')) -or ($record.type -eq 'event_msg' -and $payload.type -in @('user_message', 'agent_message'))
        } catch { continue }
        if (-not $isChat) { continue }
        if ($line -match '"timestamp"\s*:\s*"([^"]+)"') {
            try {
                return [DateTimeOffset]::Parse($matches[1], [Globalization.CultureInfo]::InvariantCulture).LocalDateTime
            } catch { continue }
        }
    }
    return $null
}

function Get-CodexSessionFile([System.IO.FileInfo]$File, [switch]$IncludeSubagents) {
    $reader = $null
    $stream = $null
    try {
        # Allow Codex to keep writing while the picker reads metadata.
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.File]::Open($File.FullName, 'Open', 'Read', $share)
        $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8, $true)
        for ($lineNumber = 0; $lineNumber -lt 64 -and -not $reader.EndOfStream; $lineNumber++) {
            $line = $reader.ReadLine()
            try { $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
            if ($record.type -ne 'session_meta' -or $null -eq $record.payload) { continue }
            $meta = $record.payload
            if (-not $IncludeSubagents -and ((Test-CodexSubagent $meta.source) -or (Test-CodexSubagent $meta.thread_source))) { break }
            $id = if ($meta.id) { [string]$meta.id } else { [string]$meta.session_id }
            if (-not $id -and $File.BaseName -match '([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})$') { $id = $matches[1] }
            $parsedId = [guid]::Empty
            if (-not [guid]::TryParseExact($id, 'D', [ref]$parsedId)) { break }
            $cwd = $meta.cwd
            if ($cwd -isnot [string] -or -not [System.IO.Path]::IsPathRooted($cwd) -or -not (Test-Path -LiteralPath $cwd -PathType Container)) { break }
            if (-not (Test-ResumePathUnderOnlyUnder $cwd)) { break }
            $modified = $File.LastWriteTime
            $chat = Get-CodexTranscriptChatTime $File
            if ($null -eq $chat) { $chat = $modified }
            return [pscustomobject]@{
                Id = $parsedId.ToString()
                Cwd = $cwd
                Name = $(if (Split-Path -Path $cwd -Leaf) { Split-Path -Path $cwd -Leaf } else { $cwd })
                LastSeen = $modified
                LastChat = $chat
                LastActivity = $modified
            }
        }
    } catch {
        # Skip files that disappeared, are unreadable, or contain invalid metadata.
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $stream) { $stream.Dispose() }
    }
}

function Get-CodexSessions([string]$SessionsRoot, [switch]$IncludeSubagents) {
    if (-not (Test-Path -LiteralPath $SessionsRoot -PathType Container)) {
        throw "Sessions directory not found: $SessionsRoot"
    }
    $byId = @{}
    Get-ChildItem -LiteralPath $SessionsRoot -Recurse -Filter '*.jsonl' -File -ErrorAction SilentlyContinue | ForEach-Object {
        Add-ResumeSession $byId (Get-CodexSessionFile -File $_ -IncludeSubagents:$IncludeSubagents)
    }
    Sort-ResumeSessions $byId.Values (Get-ResumeSortMode)
}

function Start-CodexSessionScan([string]$SessionsRoot, [bool]$IncludeSubagents, $Queue, $Control) {
    Start-ResumeSessionScan -ScriptPath $PSCommandPath -Root $SessionsRoot -MissingMessage "Sessions directory not found: $SessionsRoot" `
        -ReadCommand 'Get-CodexSessionFile' -ReadArguments @{ IncludeSubagents=$IncludeSubagents } `
        -RunningCommand 'Get-CodexRunningIds' -Queue $Queue -Control $Control
}

function Get-CodexRunningIds {
    $ids = @{}
    try {
        Get-CimInstance Win32_Process -Filter "Name = 'codex.exe' OR Name = 'node.exe'" -ErrorAction Stop | ForEach-Object {
            if ($_.CommandLine -match '(?i)\bcodex(?:\.exe|\.js|\.cmd)?\b.*?\bresume\s+.*?([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})') {
                $ids[$matches[1].ToLowerInvariant()] = $true
            }
        }
    } catch { }
    return $ids
}

function New-CodexTabCommand($Session, [string]$Command, [string]$SessionHome, [switch]$Cli, [switch]$BypassPermissions) {
    $script = '$env:CODEX_HOME = ' + (ConvertTo-ResumeLiteral $SessionHome) + '; '
    $script += New-ResumeTabPrelude $Session.Cwd
    if (-not $Cli) {
        $script += '& ' + (ConvertTo-ResumeLiteral $Command)
        if ($BypassPermissions) { $script += ' --dangerously-bypass-approvals-and-sandbox' }
        $script += ' resume ' + (ConvertTo-ResumeLiteral $Session.Id)
        $script += ' --no-daemon'
        $script += ' --cd ' + (ConvertTo-ResumeLiteral $Session.Cwd)
    }
    # Pass only ASCII arguments through Windows Terminal's command-line parser.
    [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
}

function Show-CodexSessionPicker([object[]]$Sessions, [hashtable]$RunningIds = @{}, [string]$SessionsRoot, [switch]$IncludeSubagents) {
    $scan = if ($SessionsRoot) {
        {
            param($queue, $control)
            Start-CodexSessionScan -SessionsRoot $SessionsRoot -IncludeSubagents ([bool]$IncludeSubagents) -Queue $queue -Control $control
        }
    }
    Show-ResumeSessionPicker -Provider 'Codex' -TerminalHost $TerminalHost -Sessions $Sessions -RunningIds $RunningIds -StartScan $scan
}

function Invoke-CodexResume {
    Set-ResumeProxyEnvironment
    $sessionHome = $DataHome
    if (-not $sessionHome) { $sessionHome = $env:RESUME_CODEX_HOME }
    if (-not $sessionHome) { $sessionHome = $env:CODEX_HOME }
    if (-not $sessionHome) { $sessionHome = Join-Path $env:USERPROFILE '.codex' }
    $sessionHome = [System.IO.Path]::GetFullPath($sessionHome)
    $includeAgents = $IncludeSubagents -or $env:RESUME_INCLUDE_SUBAGENTS -eq '1'
    $sessionsRoot = Join-Path $sessionHome 'sessions'
    $preview = $DryRun -or $env:RESUME_DRY_RUN -eq '1'
    $automatic = $AutoSelect -or $env:RESUME_AUTO_SELECT -eq '1'
    # Noninteractive modes need a complete result before making a decision.
    $sessions = @()
    if ($List -or $automatic) { $sessions = @(Get-CodexSessions -SessionsRoot $sessionsRoot -IncludeSubagents:$includeAgents) }
    if ($List) { ConvertTo-Json -InputObject $sessions -Depth 4; return }
    if ($automatic -and $sessions.Count -eq 0) { Write-Host "没有找到可恢复的 Codex 会话：$sessionsRoot"; return }
    # Unattended by default, matching the macOS/Linux launcher.
    # RESUME_SKIP_PERMISSIONS=0 falls back to Codex's own defaults.
    $bypass = $env:RESUME_SKIP_PERMISSIONS -ne '0'
    $command = $CodexCommand
    if (-not $command) { $command = $env:RESUME_CODEX_CMD }
    if (-not $command) {
        $found = Get-Command codex.exe,codex.cmd,codex.ps1,codex -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $command = $found.Source }
    }
    if (-not $command) {
        if ($preview) { $command = 'codex' }
        else { throw '找不到 Codex CLI。请安装 Codex CLI，或设置 RESUME_CODEX_CMD 为可执行文件路径。' }
    }
    if ($automatic) {
        $runningIds = Get-CodexRunningIds
        $sortMode = Get-ResumeSortMode
        $sessions = @(Sort-ResumeSessions $sessions $sortMode)
        $latestDate = if ($sessions.Count) { (Get-ResumeEffectiveTime $sessions[0] $sortMode).Date } else { $null }
        $chosen = @($sessions | Where-Object { (Get-ResumeEffectiveTime $_ $sortMode).Date -eq $latestDate -and -not $runningIds.ContainsKey($_.Id) } | ForEach-Object {
            [pscustomobject]@{ Session=$_; Group='1'; Cli=$false }
        })
    } else { $chosen = @(Show-CodexSessionPicker -Sessions $sessions -SessionsRoot $sessionsRoot -IncludeSubagents:$includeAgents) }
    if ($chosen.Count -eq 0) { Write-Host '未选择任何会话。'; return }
    if ($preview) {
        foreach ($item in $chosen) {
            Write-Output ('[dry-run] G{0}  {1}  {2}' -f $item.Group, $item.Session.Id, $item.Session.Cwd)
            $encoded = New-CodexTabCommand -Session $item.Session -Command $command -SessionHome $sessionHome -BypassPermissions:$bypass
            Write-Output ([System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded)))
            if ($item.Cli) { Write-Output '  +CLI' }
        }
        return
    }
    Start-ResumeSessionWindows -Chosen $chosen -TerminalHost $TerminalHost -NewTabCommand {
        param($item, $cli)
        New-CodexTabCommand -Session $item.Session -Command $command -SessionHome $sessionHome -Cli:$cli -BypassPermissions:$bypass
    } -StartWezTerm { param($groups) Start-ResumeWezTerm -Groups $groups -Provider 'Codex' }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-CodexResume }
    catch { Write-Error $_ -ErrorAction Continue; exit 1 }
}
