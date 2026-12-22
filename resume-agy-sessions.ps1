# Windows PowerShell 5.1+; no Python dependency. Dot-source to use the functions.
[CmdletBinding()]
param(
    [Alias('AgyHome')][string]$DataHome,
    [string]$AgyCommand,
    [ValidateSet('wezterm', 'conhost', 'wt')][string]$TerminalHost = 'wezterm',
    [switch]$List,
    [switch]$AutoSelect,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\wezterm.ps1')
. (Join-Path $PSScriptRoot 'scripts\session-picker.ps1')

function Test-AgyArchivedAnnotation([string]$DataHome, [string]$ConversationId) {
    $path = Join-Path (Join-Path $DataHome 'annotations') ($ConversationId + '.pbtxt')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    try {
        $text = [IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        return $text -match '(?:^|\s)archived\s*:\s*true(?:\s|$)'
    } catch {
        return $false
    }
}

function Get-AgySessions([string]$DataHome) {
    if (-not (Test-Path -LiteralPath $DataHome -PathType Container)) {
        throw "找不到 AGY 会话目录：$DataHome"
    }
    $historyPath = Join-Path $DataHome 'history.jsonl'
    if (-not (Test-Path -LiteralPath $historyPath -PathType Leaf)) { return @() }
    $conversationsDir = Join-Path $DataHome 'conversations'
    $requireDb = Test-Path -LiteralPath $conversationsDir -PathType Container
    $epoch = [DateTimeOffset]::new(1970, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
    $byId = @{}
    $stream = $null
    $reader = $null
    try {
        # Allow a running agy process to append to history.jsonl during discovery.
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.File]::Open($historyPath, 'Open', 'Read', $share)
        $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8, $true)
        while (-not $reader.EndOfStream) {
            $line = $reader.ReadLine()
            if (-not $line -or -not $line.Trim()) { continue }
            try { $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
            $rawId = $record.conversationId
            if ($rawId -isnot [string] -or -not $rawId) { continue }
            $parsedId = [guid]::Empty
            if (-not [guid]::TryParseExact($rawId.Trim(), 'D', [ref]$parsedId)) { continue }
            $id = $parsedId.ToString()
            $cwd = $record.workspace
            if ($cwd -isnot [string] -or -not [System.IO.Path]::IsPathRooted($cwd) -or -not (Test-Path -LiteralPath $cwd -PathType Container)) { continue }
            $lastSeen = $null
            if ($null -ne $record.timestamp) {
                $ms = 0.0
                if ([double]::TryParse([string]$record.timestamp, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$ms) -and $ms -gt 0) {
                    if ($ms -lt 1e12) { $ms = $ms * 1000.0 }
                    $lastSeen = $epoch.AddMilliseconds($ms).LocalDateTime
                }
            }
            if ($null -eq $lastSeen) { continue }
            $name = Split-Path -Path $cwd -Leaf
            $session = [pscustomobject]@{
                Id = $id
                Cwd = $cwd
                Name = $(if ($name) { $name } else { $cwd })
                LastSeen = $lastSeen
            }
            Add-ResumeSession $byId $session
        }
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $stream) { $stream.Dispose() }
    }

    $result = New-Object 'System.Collections.Generic.List[object]'
    foreach ($session in $byId.Values) {
        if (Test-AgyArchivedAnnotation -DataHome $DataHome -ConversationId $session.Id) { continue }
        $dbPath = Join-Path $conversationsDir ($session.Id + '.db')
        if (Test-Path -LiteralPath $dbPath -PathType Leaf) {
            $dbTime = (Get-Item -LiteralPath $dbPath -ErrorAction SilentlyContinue).LastWriteTime
            if ($null -ne $dbTime -and $dbTime -gt $session.LastSeen) { $session.LastSeen = $dbTime }
        } elseif ($requireDb) {
            continue
        }
        $result.Add($session)
    }
    $result | Sort-Object @{Expression='LastSeen'; Descending=$true}, Id
}

function Get-AgyRunningIds([string]$DataHome) {
    $ids = @{}
    # agy holds an OS file lock on presence\<id>.lock for every live conversation,
    # including sessions started without --resume/--conversation on the command line.
    if ($DataHome) {
        $presenceDir = Join-Path $DataHome 'presence'
        Get-ChildItem -LiteralPath $presenceDir -Filter '*.lock' -File -ErrorAction SilentlyContinue | ForEach-Object {
            $parsedId = [guid]::Empty
            if (-not [guid]::TryParseExact($_.BaseName, 'D', [ref]$parsedId)) { return }
            $handle = $null
            try {
                $handle = [IO.File]::Open($_.FullName, 'Open', 'ReadWrite', 'None')
            } catch [System.IO.IOException] {
                $ids[$parsedId.ToString()] = $true
            } catch {
                # Ignore permission or disappeared lock files.
            } finally {
                if ($null -ne $handle) { $handle.Dispose() }
            }
        }
    }
    try {
        Get-CimInstance Win32_Process -Filter "Name = 'agy.exe'" -ErrorAction Stop | ForEach-Object {
            if ($_.CommandLine -match '(?i)(?:^|\s)(?:--conversation|--resume|-r)(?:\s+|=)["'']?([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})(?=$|[\s"''])') {
                $ids[$matches[1].ToLowerInvariant()] = $true
            }
        }
    } catch { }
    return $ids
}

function Start-AgySessionScan([string]$DataHome, $Queue, $Control) {
    $worker = [powershell]::Create()
    $body = {
        param($ScriptPath, $ScanRoot, $Queue, $Control)
        try {
            . $ScriptPath
            if ($Control.Cancelled) { throw [System.OperationCanceledException]::new() }
            $running = Get-AgyRunningIds -DataHome $ScanRoot
            if ($Control.Cancelled) { throw [System.OperationCanceledException]::new() }
            $sessions = @(Get-AgySessions -DataHome $ScanRoot)
            if ($Control.Cancelled) { throw [System.OperationCanceledException]::new() }
            $Queue.Enqueue([pscustomobject]@{ Kind='complete'; RunningIds=$running; Sessions=$sessions })
        } catch [System.OperationCanceledException] {
            # Closing the picker cancels further work.
        } catch {
            $Queue.Enqueue([pscustomobject]@{ Kind='error'; Message=$_.Exception.Message })
        }
    }
    [void]$worker.AddScript($body.ToString())
    foreach ($argument in @($PSCommandPath, $DataHome, $Queue, $Control)) {
        [void]$worker.AddArgument($argument)
    }
    $handle = $worker.BeginInvoke()
    [pscustomobject]@{ PowerShell=$worker; Handle=$handle }
}

function Resolve-AgyCommand([string]$Override, [switch]$AllowFallback) {
    $command = $Override
    if (-not $command) { $command = $env:RESUME_AGY_CMD }
    if ($command) {
        $trimmed = $command.Trim().Trim('"')
        if ($trimmed -match '[\\/]') {
            if (Test-Path -LiteralPath $trimmed -PathType Leaf) { return (Get-Item -LiteralPath $trimmed).FullName }
            if ($AllowFallback) { return $trimmed }
            throw "找不到指定的 AGY 命令：$trimmed"
        }
        $found = Get-Command -Name $trimmed -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { return $found.Source }
        if ($AllowFallback) { return $trimmed }
        throw "找不到指定的 AGY 命令：$trimmed"
    }
    $found = Get-Command agy.exe,agy.cmd,agy.ps1,agy.bat,agy -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.Source }
    if ($env:LOCALAPPDATA) {
        $defaultBin = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
        if (Test-Path -LiteralPath $defaultBin -PathType Leaf) { return $defaultBin }
    }
    if ($AllowFallback) { return 'agy' }
    throw '找不到 AGY CLI（agy.exe）。请先安装 agy，或设置 RESUME_AGY_CMD 为可执行文件路径。'
}

function New-AgyTabCommand($Session, [string]$Command, [switch]$Cli, [switch]$BypassPermissions) {
    $script = New-ResumeTabPrelude $Session.Cwd
    if (-not $Cli) {
        $script += '& ' + (ConvertTo-ResumeLiteral $Command) + ' --resume ' + (ConvertTo-ResumeLiteral $Session.Id)
        if ($BypassPermissions) { $script += ' --dangerously-skip-permissions' }
    }
    [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
}

function Show-AgySessionPicker([object[]]$Sessions, [hashtable]$RunningIds = @{}, [string]$DataHome) {
    $scan = if ($DataHome) {
        {
            param($queue, $control)
            Start-AgySessionScan -DataHome $DataHome -Queue $queue -Control $control
        }
    }
    Show-ResumeSessionPicker -Provider 'AGY' -TerminalHost $TerminalHost -Sessions $Sessions -RunningIds $RunningIds -StartScan $scan
}

function Invoke-AgyResume {
    $sessionHome = $DataHome
    if (-not $sessionHome) { $sessionHome = $env:RESUME_AGY_HOME }
    if (-not $sessionHome) { $sessionHome = $env:ANTIGRAVITY_CLI_HOME }
    if (-not $sessionHome) { $sessionHome = Join-Path $env:USERPROFILE '.gemini\antigravity-cli' }
    $sessionHome = [System.IO.Path]::GetFullPath($sessionHome)
    $preview = $DryRun -or $env:RESUME_DRY_RUN -eq '1'
    $automatic = $AutoSelect -or $env:RESUME_AUTO_SELECT -eq '1'

    $sessions = @()
    if ($List -or $automatic) { $sessions = @(Get-AgySessions -DataHome $sessionHome) }
    if ($List) { ConvertTo-Json -InputObject $sessions -Depth 4; return }
    if ($automatic -and $sessions.Count -eq 0) { Write-Host "没有找到可恢复的 AGY 会话：$sessionHome"; return }

    $bypass = $env:RESUME_SKIP_PERMISSIONS -ne '0'
    $command = Resolve-AgyCommand -Override $AgyCommand -AllowFallback:$preview

    if ($automatic) {
        $runningIds = Get-AgyRunningIds -DataHome $sessionHome
        $latestDate = $sessions[0].LastSeen.Date
        $chosen = @($sessions | Where-Object { $_.LastSeen.Date -eq $latestDate -and -not $runningIds.ContainsKey($_.Id) } | ForEach-Object {
            [pscustomobject]@{ Session=$_; Group='1'; Cli=$false }
        })
    } else {
        $chosen = @(Show-AgySessionPicker -Sessions $sessions -DataHome $sessionHome)
    }
    if ($chosen.Count -eq 0) { Write-Host '未选择任何会话。'; return }

    if ($preview) {
        foreach ($item in $chosen) {
            Write-Output ('[dry-run] G{0}  {1}  {2}' -f $item.Group, $item.Session.Id, $item.Session.Cwd)
            $encoded = New-AgyTabCommand -Session $item.Session -Command $command -BypassPermissions:$bypass
            Write-Output ([System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded)))
            if ($item.Cli) { Write-Output '  +CLI' }
        }
        return
    }
    Start-ResumeSessionWindows -Chosen $chosen -TerminalHost $TerminalHost -NewTabCommand {
        param($item, $cli)
        New-AgyTabCommand -Session $item.Session -Command $command -Cli:$cli -BypassPermissions:$bypass
    } -StartWezTerm { param($groups) Start-ResumeWezTerm -Groups $groups -Provider 'Agy' }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-AgyResume }
    catch { Write-Error $_ -ErrorAction Continue; exit 1 }
}
