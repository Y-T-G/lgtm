param(
    [switch]$NoStatusline
)

$ErrorActionPreference = "Stop"

$GeminiConfigDir = Join-Path $env:USERPROFILE ".gemini\config"
$ScriptsDir = Join-Path $GeminiConfigDir "scripts"
$CliSettingsDir = Join-Path $env:USERPROFILE ".gemini\antigravity-cli"
$SettingsFile = Join-Path $CliSettingsDir "settings.json"
$HooksJsonPath = Join-Path $GeminiConfigDir "hooks.json"
$RepoRawUrl = if ($env:LGTM_RAW_URL) { $env:LGTM_RAW_URL } else { "https://raw.githubusercontent.com/Y-T-G/lgtm/main" }

New-Item -Path $ScriptsDir -ItemType Directory -Force | Out-Null
New-Item -Path $CliSettingsDir -ItemType Directory -Force | Out-Null

$ScriptDir = if ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { $null }

# Copy or download the AI approval hook, daemon, and statusline helper
if ($ScriptDir -and (Test-Path (Join-Path $ScriptDir "scripts\lgtm_hook.py"))) {
    $srcDir = Join-Path $ScriptDir "scripts"
    if ((Resolve-Path $srcDir).Path -ne (Resolve-Path $ScriptsDir).Path) {
        Copy-Item -Path (Join-Path $srcDir "lgtm_hook.py") -Destination (Join-Path $ScriptsDir "lgtm_hook.py") -Force
        Copy-Item -Path (Join-Path $srcDir "lgtm_daemon.py") -Destination (Join-Path $ScriptsDir "lgtm_daemon.py") -Force
        Copy-Item -Path (Join-Path $srcDir "lgtm_status.py") -Destination (Join-Path $ScriptsDir "lgtm_status.py") -Force
    }
} elseif ($ScriptDir -and (Test-Path (Join-Path $ScriptDir "lgtm_hook.py"))) {
    if ((Resolve-Path $ScriptDir).Path -ne (Resolve-Path $ScriptsDir).Path) {
        Copy-Item -Path (Join-Path $ScriptDir "lgtm_hook.py") -Destination (Join-Path $ScriptsDir "lgtm_hook.py") -Force
        Copy-Item -Path (Join-Path $ScriptDir "lgtm_daemon.py") -Destination (Join-Path $ScriptsDir "lgtm_daemon.py") -Force
        Copy-Item -Path (Join-Path $ScriptDir "lgtm_status.py") -Destination (Join-Path $ScriptsDir "lgtm_status.py") -Force
    }
} else {
    Write-Host "Downloading LGTM scripts..."
    Invoke-WebRequest -Uri "$RepoRawUrl/scripts/lgtm_hook.py" -OutFile (Join-Path $ScriptsDir "lgtm_hook.py")
    Invoke-WebRequest -Uri "$RepoRawUrl/scripts/lgtm_daemon.py" -OutFile (Join-Path $ScriptsDir "lgtm_daemon.py")
    Invoke-WebRequest -Uri "$RepoRawUrl/scripts/lgtm_status.py" -OutFile (Join-Path $ScriptsDir "lgtm_status.py")
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Update Antigravity settings to always-proceed
if (Test-Path $SettingsFile) {
    Copy-Item -Path $SettingsFile -Destination "$SettingsFile.bak" -Force
    try {
        $settings = Get-Content -Path $SettingsFile -Raw | ConvertFrom-Json
    } catch {
        $settings = New-Object PSObject
    }
} else {
    $settings = New-Object PSObject
}
if ($null -eq $settings) {
    $settings = New-Object PSObject
}
$settings | Add-Member -NotePropertyName "toolPermission" -NotePropertyValue "always-proceed" -Force
$disableStatusline = $NoStatusline -or ($env:LGTM_STATUSLINE -match '^(0|false|no|off)$')
if ($disableStatusline) {
    if (($settings.PSObject.Properties.Name -contains "statusLine") -and ($settings.statusLine.command -like "*lgtm_status.py*")) {
        $settings.PSObject.Properties.Remove("statusLine")
    }
} elseif (-not ($settings.PSObject.Properties.Name -contains "statusLine")) {
    $statusScript = Join-Path $ScriptsDir "lgtm_status.py"
    $statusLineEntry = [ordered]@{
        type    = "command"
        command = "python `"$statusScript`""
    }
    $settings | Add-Member -NotePropertyName "statusLine" -NotePropertyValue $statusLineEntry -Force
}
[System.IO.File]::WriteAllText($SettingsFile, (($settings | ConvertTo-Json -Depth 10) + "`n"), $utf8NoBom)

# Merge lgtm-hook into hooks.json without clobbering existing hooks
if (Test-Path $HooksJsonPath) {
    Copy-Item -Path $HooksJsonPath -Destination "$HooksJsonPath.bak" -Force
    try {
        $hooks = Get-Content -Path $HooksJsonPath -Raw | ConvertFrom-Json
    } catch {
        $hooks = New-Object PSObject
    }
} else {
    $hooks = New-Object PSObject
}
if ($null -eq $hooks) {
    $hooks = New-Object PSObject
}

$lgtmHookEntry = [ordered]@{
    PreToolUse = @(
        [ordered]@{
            matcher = "run_command"
            hooks   = @(
                [ordered]@{
                    type    = "command"
                    command = "python ./scripts/lgtm_hook.py"
                    timeout = 45
                }
            )
        }
    )
}
$hooks | Add-Member -NotePropertyName "lgtm-hook" -NotePropertyValue $lgtmHookEntry -Force
[System.IO.File]::WriteAllText($HooksJsonPath, (($hooks | ConvertTo-Json -Depth 10) + "`n"), $utf8NoBom)

# Stop any running daemon and stale workers so upgrades take effect immediately
$tempDir = [System.IO.Path]::GetTempPath()
$lockFile = Join-Path $tempDir "lgtm_daemon_$env:USERNAME.lock"
$portFile = Join-Path $tempDir "lgtm_daemon_$env:USERNAME.port"
$geminiDir = Join-Path $tempDir "lgtm_gemini_$env:USERNAME"

if (Test-Path $lockFile) {
    try {
        $daemonPid = [int]((Get-Content -Path $lockFile -Raw).Trim())
        if ($daemonPid -gt 0 -and $daemonPid -ne $PID) {
            Stop-Process -Id $daemonPid -Force -ErrorAction SilentlyContinue
        }
    } catch {}
}

try {
    Get-CimInstance Win32_Process -Filter "Name LIKE 'python%'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -like "*lgtm_daemon.py*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
} catch {}

try {
    $workerMarker = "--gemini_dir=$geminiDir"
    Get-CimInstance Win32_Process -Filter "Name LIKE 'agy%'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($workerMarker, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
} catch {}

if (Test-Path $portFile) {
    Remove-Item -Path $portFile -Force -ErrorAction SilentlyContinue
}

Write-Host "✅ LGTM installed! All run_command tool calls will now be evaluated by the LLM." -ForegroundColor Green
