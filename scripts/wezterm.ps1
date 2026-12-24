# Windows PowerShell 5.1+. Dot-source for setup and isolated tab launch functions.
[CmdletBinding()]
param(
    [string]$CacheRoot,
    [string]$Proxy,
    [switch]$Direct,
    [string]$ArchivePath,
    [switch]$Offline,
    [switch]$CheckOnly,
    [switch]$TerminalOnly
)

$ErrorActionPreference = 'Stop'
$script:WezTermSourceRoot = Split-Path -Parent $PSScriptRoot

function Get-WezTermSettings {
    Get-Content -LiteralPath (Join-Path $script:WezTermSourceRoot 'config\wezterm.json') -Encoding UTF8 -Raw | ConvertFrom-Json
}

function Get-WezTermHome([string]$Override) {
    if (-not $Override) { $Override = $env:RESUME_WEZTERM_HOME }
    if (-not $Override) { $Override = Join-Path $env:LOCALAPPDATA 'resume-claude-sessions\wezterm' }
    [IO.Path]::GetFullPath($Override)
}

function Test-ResumeProxyPort {
    $client = [Net.Sockets.TcpClient]::new()
    try {
        $pending = $client.BeginConnect('127.0.0.1', 7890, $null, $null)
        if (-not $pending.AsyncWaitHandle.WaitOne(200)) { return $false }
        $client.EndConnect($pending)
        return $true
    } catch { return $false }
    finally { $client.Dispose() }
}

function Get-ResumeProxyEnvironment {
    $names = @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY')
    $environment = [ordered]@{}
    foreach ($name in $names) { $environment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
    $selected = $env:RESUME_PROXY
    if (-not $selected -and -not $environment['HTTPS_PROXY'] -and -not $environment['HTTP_PROXY'] -and -not $environment['ALL_PROXY'] -and (Test-ResumeProxyPort)) {
        $selected = 'http://127.0.0.1:7890'
    }
    if ($selected) {
        $environment['HTTP_PROXY'] = $selected
        $environment['HTTPS_PROXY'] = $selected
        $environment['ALL_PROXY'] = $selected
    }
    # Intranet model gateways must bypass the local proxy or Claude Code resets mid-stream.
    $bypass = @('localhost', '127.0.0.1', '::1', '.baidu-int.com', '.bcebos.com')
    $entries = @()
    if ($environment['NO_PROXY']) {
        $entries = @($environment['NO_PROXY'] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    foreach ($item in $bypass) {
        if ($entries -notcontains $item) { $entries += $item }
    }
    $environment['NO_PROXY'] = $entries -join ','
    return $environment
}

function Get-WezTermDownloadRoutes([string]$DownloadProxy, [switch]$Direct) {
    if ($Direct) {
        [pscustomobject]@{ Name='直连'; Proxy='' }
        return
    }
    if ($DownloadProxy) {
        [pscustomobject]@{ Name='指定代理'; Proxy=$DownloadProxy }
        return
    }
    $seen = @{}
    foreach ($candidate in @($env:RESUME_PROXY, $env:HTTPS_PROXY, $env:HTTP_PROXY, $env:ALL_PROXY)) {
        if ($candidate -and -not $seen.ContainsKey($candidate)) {
            $seen[$candidate] = $true
            [pscustomobject]@{ Name='环境代理'; Proxy=$candidate }
        }
    }
    $localProxy = 'http://127.0.0.1:7890'
    if (-not $seen.ContainsKey($localProxy) -and (Test-ResumeProxyPort)) {
        [pscustomobject]@{ Name='本机 7890 代理'; Proxy=$localProxy }
    }
    [pscustomobject]@{ Name='直连'; Proxy='' }
}

function Invoke-WezTermDownload([string]$Url, [string]$Destination, $Route) {
    $arguments = @('--fail', '--location', '--silent', '--show-error', '--connect-timeout', '10',
        '--retry', '2', '--retry-delay', '1', '--retry-max-time', '90',
        '--max-time', '180', '--speed-limit', '1024', '--speed-time', '20', '--output', $Destination)
    if ($Route.Proxy) { $arguments += @('--proxy', $Route.Proxy) }
    else { $arguments += @('--noproxy', '*') }
    & (Join-Path $env:SystemRoot 'System32\curl.exe') @arguments $Url
    if ($LASTEXITCODE -ne 0) { throw ('下载失败（退出码 ' + $LASTEXITCODE + '）') }
}

function Get-CachedWezTerm([string]$HomePath, [switch]$Verify) {
    $marker = Join-Path $HomePath 'current.json'
    if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) { return $null }
    $record = Get-Content -LiteralPath $marker -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($record.archive_sha256 -notmatch '^[0-9a-f]{64}$' -or
        $record.extract_dir -notmatch '^WezTerm-windows-[0-9]{8}-[0-9]{6}-[0-9a-f]+$') {
        throw 'WezTerm 缓存记录无效，请重新配置运行环境。'
    }
    if ($record.extract_dir.Substring('WezTerm-windows-'.Length, 8) -lt (Get-WezTermSettings).minimum_build) { return $null }
    $app = Join-Path (Join-Path $HomePath ('runtime\' + $record.archive_sha256)) $record.extract_dir
    $gui = Join-Path $app 'wezterm-gui.exe'
    $cli = Join-Path $app 'wezterm.exe'
    # Hashing both executables costs about a quarter second, so session launches skip it;
    # setup and -CheckOnly verify the full cache.
    if (-not (Test-Path -LiteralPath $gui -PathType Leaf) -or -not (Test-Path -LiteralPath $cli -PathType Leaf) -or
        ($Verify -and ((Get-FileHash -LiteralPath $gui -Algorithm SHA256).Hash -ne $record.gui_sha256 -or
        (Get-FileHash -LiteralPath $cli -Algorithm SHA256).Hash -ne $record.cli_sha256))) {
        throw 'WezTerm 缓存校验失败。关闭该终端后，用配置入口和原始 ZIP 重新配置。'
    }
    return $gui
}

function Get-ExistingWezTerm($Settings) {
    $command = Get-Command wezterm.exe -CommandType Application -ErrorAction SilentlyContinue
    if (-not $command) { return $null }
    $gui = Join-Path (Split-Path -Parent $command.Source) 'wezterm-gui.exe'
    if (-not (Test-Path -LiteralPath $gui -PathType Leaf)) { return $null }
    $version = (& $command.Source --version 2>$null) -join ' '
    if ($LASTEXITCODE -eq 0 -and $version -match '^wezterm ([0-9]{8})-[0-9]{6}-[0-9a-f]+') {
        if ($matches[1] -ge $Settings.minimum_build) { return $gui }
    }
    return $null
}

function Install-WezTermArchive([string]$ZipPath, [string]$ExpectedHash, [string]$HomePath, $Settings) {
    if ($ExpectedHash -notmatch '^[0-9a-fA-F]{64}$' -or
        (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash -ne $ExpectedHash) {
        throw 'WezTerm ZIP 的 SHA-256 不匹配，未解压或执行。'
    }
    $hash = $ExpectedHash.ToLowerInvariant()
    $versionRoot = Join-Path $HomePath ('runtime\' + $hash)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $roots = @($zip.Entries | Where-Object { $_.FullName -match '^WezTerm-windows-[0-9]{8}-[0-9]{6}-[0-9a-f]+/wezterm-gui\.exe$' })
        if ($roots.Count -ne 1) { throw 'WezTerm ZIP 目录结构不符合预期。' }
        $extractDir = $roots[0].FullName.Split('/')[0]
        $build = $extractDir.Substring('WezTerm-windows-'.Length, 8)
        if ($build -lt $Settings.minimum_build) { throw '此 WezTerm 版本过旧，缺少 Windows 输入法修复。' }
        $boundary = [IO.Path]::GetFullPath($versionRoot).TrimEnd('\') + '\'
        foreach ($entry in $zip.Entries) {
            $resolved = [IO.Path]::GetFullPath((Join-Path $versionRoot $entry.FullName))
            if (-not $resolved.StartsWith($boundary, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'WezTerm ZIP 包含越界路径。'
            }
        }
    } finally { $zip.Dispose() }
    New-Item -ItemType Directory -Path $versionRoot -Force | Out-Null
    Expand-Archive -LiteralPath $ZipPath -DestinationPath $versionRoot -Force
    $app = Join-Path $versionRoot $extractDir
    $gui = Join-Path $app 'wezterm-gui.exe'
    $cli = Join-Path $app 'wezterm.exe'
    if (-not (Test-Path -LiteralPath $gui -PathType Leaf) -or -not (Test-Path -LiteralPath $cli -PathType Leaf)) {
        throw 'WezTerm ZIP 缺少必要的可执行文件。'
    }
    $record = [ordered]@{
        archive_sha256=$hash
        extract_dir=$extractDir
        gui_sha256=(Get-FileHash -LiteralPath $gui -Algorithm SHA256).Hash.ToLowerInvariant()
        cli_sha256=(Get-FileHash -LiteralPath $cli -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    $marker = Join-Path $HomePath 'current.json'
    [IO.File]::WriteAllText($marker, (ConvertTo-Json $record), [Text.UTF8Encoding]::new($false))
    return $gui
}

function Install-WezTermPortable([string]$HomePath, [string]$DownloadProxy, [switch]$Direct, [string]$ArchivePath, [switch]$Offline) {
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'WezTerm 需要 Windows x64。' }
    $HomePath = Get-WezTermHome $HomePath
    $settings = Get-WezTermSettings
    if ($ArchivePath) {
        $archive = (Resolve-Path -LiteralPath $ArchivePath -ErrorAction Stop).Path
        Write-Host '正在校验并安装已验证的离线包。'
        return Install-WezTermArchive -ZipPath $archive -ExpectedHash $settings.tested.sha256 -HomePath $HomePath -Settings $settings
    }
    $cached = Get-CachedWezTerm $HomePath -Verify
    if ($cached) { Write-Host '复用已校验的 WezTerm 共享缓存。'; return $cached }
    $existing = Get-ExistingWezTerm $settings
    if ($existing) { Write-Host '复用本机已有的兼容 WezTerm。'; return $existing }
    $archives = Join-Path $HomePath 'archives'
    $testedArchive = Join-Path $archives ($settings.tested.sha256 + '.zip')
    if (Test-Path -LiteralPath $testedArchive -PathType Leaf) {
        return Install-WezTermArchive -ZipPath $testedArchive -ExpectedHash $settings.tested.sha256 -HomePath $HomePath -Settings $settings
    }
    if ($Offline) { throw '没有可用的离线缓存，请运行“配置运行环境.bat”，或用 -ArchivePath 指定已验证 ZIP。' }
    New-Item -ItemType Directory -Path $archives -Force | Out-Null
    $lastFailure = ''
    foreach ($route in @(Get-WezTermDownloadRoutes -DownloadProxy $DownloadProxy -Direct:$Direct)) {
        Write-Host ('准备从官方 GitHub Releases 下载约 71 MB；连接方式：' + $route.Name)
        $token = [guid]::NewGuid().ToString('N')
        $checksumFile = Join-Path $archives ($token + '.sha256')
        $partial = Join-Path $archives ($token + '.partial.zip')
        try {
            Invoke-WezTermDownload -Url $settings.checksum_url -Destination $checksumFile -Route $route
            $checksum = [IO.File]::ReadAllText($checksumFile).Trim()
            if ($checksum -notmatch '^([0-9a-fA-F]{64})(?:\s|$)') { throw '官方 SHA-256 校验文件格式无效。' }
            $expected = $matches[1].ToLowerInvariant()
            $archive = Join-Path $archives ($expected + '.zip')
            if (-not (Test-Path -LiteralPath $archive -PathType Leaf) -or
                (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $expected) {
                Invoke-WezTermDownload -Url $settings.url -Destination $partial -Route $route
                if ((Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash -ne $expected) {
                    throw '下载内容与官方 SHA-256 不一致，可能正值上游更新；请重新运行配置。'
                }
                Move-Item -LiteralPath $partial -Destination $archive -Force
            }
            return Install-WezTermArchive -ZipPath $archive -ExpectedHash $expected -HomePath $HomePath -Settings $settings
        } catch {
            $lastFailure = $_.Exception.Message
            Write-Host ($route.Name + ' 未完成：' + $lastFailure)
        } finally {
            Remove-Item -LiteralPath $partial, $checksumFile -Force -ErrorAction SilentlyContinue
        }
    }
    throw ('无法下载 WezTerm。请检查 GitHub Releases 连接、使用 -Proxy 指定代理，或导入离线 ZIP。最后错误：' + $lastFailure)
}

function Start-WezTermGuiProcess([Diagnostics.ProcessStartInfo]$StartInfo) {
    [Diagnostics.Process]::Start($StartInfo)
}

function Start-ResumeWezTerm($Groups, [ValidateSet('Claude', 'Codex', 'Agy')][string]$Provider) {
    $homePath = Get-WezTermHome
    $gui = Get-CachedWezTerm $homePath
    if (-not $gui) { $gui = Get-ExistingWezTerm (Get-WezTermSettings) }
    if (-not $gui) {
        $setup = if ($Provider -in @('Claude', 'Agy')) { '配置运行环境.bat -TerminalOnly' } else { '配置运行环境.bat' }
        throw ('WezTerm 尚未配置，请先运行“' + $setup + '”。')
    }
    # Windows' default IME context is shared by windows on the same GUI thread.
    # Keep separate windows in separate processes so candidate positions cannot
    # overwrite one another; tabs belonging to one group still share a window.
    $launches = @()
    foreach ($group in $Groups) {
        $run = Join-Path $homePath ('runs\' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $run -Force | Out-Null
        $planPath = Join-Path $run 'plan.json'
        $reportPath = Join-Path $run 'started.json'
        $plan = [ordered]@{ schema=1; provider=$Provider; groups=@($group); report=$reportPath }
        [IO.File]::WriteAllText($planPath, (ConvertTo-Json -InputObject $plan -Depth 8), [Text.UTF8Encoding]::new($false))
        $config = Join-Path $script:WezTermSourceRoot 'config\wezterm.lua'
        $info = [Diagnostics.ProcessStartInfo]::new()
        $info.FileName = $gui
        $info.UseShellExecute = $false
        $info.Arguments = '--config-file "' + $config + '" start --always-new-process --class Resume' + $Provider + 'WezTerm'
        foreach ($name in @('WEZTERM_PANE','WEZTERM_UNIX_SOCKET','WEZTERM_CONFIG_FILE','WT_SESSION','WT_PROFILE_ID','HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY')) { $info.EnvironmentVariables.Remove($name) }
        $info.EnvironmentVariables['RESUME_WEZTERM_PLAN'] = $planPath
        $launches += [pscustomobject]@{ Group=$group; Report=$reportPath; Process=(Start-WezTermGuiProcess -StartInfo $info) }
    }
    # The processes start concurrently; confirm each one and record every window that opened,
    # including a partial launch, before reporting the first failure.
    $deadline = [DateTime]::UtcNow.AddSeconds(25)
    $windows = @()
    $failure = $null
    foreach ($launch in $launches) {
        $group = $launch.Group
        $process = $launch.Process
        $reportPath = $launch.Report
        while (-not (Test-Path -LiteralPath $reportPath) -and -not $process.HasExited -and [DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 100
        }
        try {
            if (-not (Test-Path -LiteralPath $reportPath)) {
                $detail = if ($process.HasExited) { '退出码：' + $process.ExitCode } else { '等待超时' }
                throw ('WezTerm 未确认标签页启动，' + $detail)
            }
            $report = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $report.ok) { throw ('WezTerm 启动失败：' + $report.error) }
            if ($report.groups.Count -ne 1 -or $report.groups[0].name -ne $group.name) { throw 'WezTerm 窗口分组不匹配。' }
            if ($report.groups[0].tab_count -ne $group.tabs.Count) { throw 'WezTerm 标签页数量不匹配。' }
            $windows += [ordered]@{pid=$process.Id; report=$reportPath; group=$group.name}
        } catch {
            if ($null -eq $failure) { $failure = $_.Exception.Message }
        }
    }
    if ($windows.Count) {
        [IO.File]::WriteAllText((Join-Path $homePath 'last-run.json'),
            (ConvertTo-Json -InputObject @{schema=2; windows=@($windows)} -Depth 5), [Text.UTF8Encoding]::new($false))
    }
    if ($null -ne $failure) { throw $failure }
}

function ConvertTo-ResumeLiteral([string]$Value) { "'" + $Value.Replace("'", "''") + "'" }

function New-ResumeTabPrelude([string]$WorkingDirectory) {
    $script = ''
    # Existing Windows Terminal processes can supply stale environment variables.
    # Proxy settings belong only to the resumed tab process, never to the terminal itself.
    $proxyEnvironment = Get-ResumeProxyEnvironment
    foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY')) {
        $value = $proxyEnvironment[$name]
        $literal = if ($null -eq $value) { '$null' } else { ConvertTo-ResumeLiteral $value }
        $script += '$env:' + $name + ' = ' + $literal + '; '
    }
    $script += 'Set-Location -LiteralPath ' + (ConvertTo-ResumeLiteral $WorkingDirectory) + ' -ErrorAction Stop; '
    return $script
}

function Start-ResumeSessionWindows($Chosen, [string]$TerminalHost, [scriptblock]$NewTabCommand, [scriptblock]$StartWezTerm) {
    $windowsTerminal = $null
    if ($TerminalHost -eq 'wt') {
        $windowsTerminal = Get-Command wt.exe -CommandType Application -ErrorAction SilentlyContinue
        if (-not $windowsTerminal) { throw '找不到 Windows Terminal；可使用默认 WezTerm 或 -TerminalHost conhost。' }
    }
    $weztermGroups = @()
    foreach ($group in ($chosen | Group-Object Group)) {
        $weztermTabs = @()
        $arguments = New-Object 'System.Collections.Generic.List[string]'
        $arguments.Add('-w')
        $arguments.Add('new')
        $first = $true
        foreach ($item in $group.Group) {
            $shortId = $item.Session.Id.Substring(0, [Math]::Min(8, $item.Session.Id.Length))
            $tabKinds = @($false)
            if ($item.Cli) { $tabKinds += $true }
            foreach ($cli in $tabKinds) {
                $encoded = & $NewTabCommand $item $cli
                $shellArgs = @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
                if ($TerminalHost -eq 'wezterm') {
                    $title = $item.Session.Name + ' - ' + $shortId
                    if ($cli) { $title += ' +CLI' }
                    $weztermTabs += [pscustomobject]@{
                        title=$title; cwd=$item.Session.Cwd; args=@('powershell.exe') + $shellArgs
                    }
                } elseif ($windowsTerminal) {
                    if (-not $first) { $arguments.Add(';') }
                    $first = $false
                    $title = ($item.Session.Name -replace '[^a-zA-Z0-9._-]', '_')
                    if ($title.Length -gt 32) { $title = $title.Substring(0, 32) }
                    $title += '-' + $shortId
                    if ($cli) { $title += '-cli' }
                    $arguments.AddRange([string[]]@('new-tab', '--title', $title, 'powershell.exe'))
                    $arguments.AddRange([string[]]$shellArgs)
                } else {
                    # Explicit conhost bypasses Windows' default terminal delegation.
                    $consoleHost = Join-Path $env:SystemRoot 'System32\conhost.exe'
                    Start-Process -FilePath $consoleHost -ArgumentList (@('powershell.exe') + $shellArgs) | Out-Null
                }
            }
        }
        if ($TerminalHost -eq 'wezterm') { $weztermGroups += [pscustomobject]@{name=$group.Name; tabs=@($weztermTabs)} }
        if ($windowsTerminal) { Start-Process -FilePath $windowsTerminal.Source -ArgumentList $arguments.ToArray() | Out-Null }
    }
    if ($weztermGroups.Count) { & $StartWezTerm $weztermGroups }
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $homePath = Get-WezTermHome $CacheRoot
        if ($CheckOnly) {
            $gui = Get-CachedWezTerm $homePath -Verify
            if (-not $gui) { $gui = Get-ExistingWezTerm (Get-WezTermSettings) }
            if (-not $gui) { throw 'WezTerm 尚未配置，请先运行“配置运行环境.bat”。' }
        } else {
            $gui = Install-WezTermPortable -HomePath $homePath -DownloadProxy $Proxy -Direct:$Direct -ArchivePath $ArchivePath -Offline:$Offline
        }
        Write-Host ('WezTerm 已就绪：' + $gui)
        Write-Host ('共享缓存：' + $homePath)
        Write-Host '本项目的 WezTerm 窗口中，按 Ctrl+F2 重命名当前标签页，Enter 确认，Esc 取消。'
        if ($TerminalOnly) { return }
        $candidates = if ($env:RESUME_CODEX_CMD) { @($env:RESUME_CODEX_CMD) } else { @('codex.exe','codex.cmd','codex.ps1','codex') }
        $codex = Get-Command $candidates -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $codex) { throw 'WezTerm 已准备完成；未检测到 Codex CLI，请先安装并登录 Codex 后再恢复会话。' }
        Write-Host 'Codex CLI 检查通过。现在可以运行“还原Codex会话.bat”。'
    } catch { Write-Error $_ -ErrorAction Continue; exit 1 }
}
