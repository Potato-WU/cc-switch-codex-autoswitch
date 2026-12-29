# Setup script for CC Switch + Codex Desktop Scheme C Auto-Switch Suite (Windows PowerShell 5.1).
# Pure 7-bit ASCII source. Never reads credentials, tokens, or auth.json.

param(
    [string]$InstallDir = '',
    [switch]$CreateDesktopShortcut,
    [switch]$ForceConfigReset
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertFrom-CodePoints {
    param([int[]]$Codes)
    return (-join ($Codes | ForEach-Object { [char]$_ }))
}

if ($PSVersionTable.PSVersion.Major -lt 5) {
    throw "Windows PowerShell 5.1 or newer is required (detected: $($PSVersionTable.PSVersion))."
}

if ([string]::IsNullOrWhiteSpace($InstallDir)) {
    $InstallDir = Join-Path $PSScriptRoot 'scripts'
}
$InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
if (-not (Test-Path -LiteralPath $InstallDir -PathType Container)) {
    throw "Install directory not found: $InstallDir"
}

$requiredScripts = @(
    'cc-codex-config.ps1',
    'cc-codex-realtime-watcher.ps1',
    'cc-codex-scheduled-runner.ps1',
    'cc-codex-control-center.ps1',
    'cc-codex-auto-switch-and-restart.ps1',
    'cc-codex-task-continuation.ps1',
    'cc-codex-start-all-timers.ps1',
    'cc-codex-health-check.ps1',
    'cc-codex-candidate-card-map.readonly.ps1',
    'cc-candidate-refresh-windowfix.readonly.ps1',
    'cc-codex-card-switch-windowfix.probe.ps1'
)

foreach ($name in $requiredScripts) {
    $p = Join-Path $InstallDir $name
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
        throw "Required script missing: $p"
    }
}

. (Join-Path $InstallDir 'cc-codex-config.ps1')

$cfgPath = Join-Path $InstallDir 'cc-auto-switch-config.json'
if ((-not (Test-Path -LiteralPath $cfgPath)) -or $ForceConfigReset) {
    $def = Get-DefaultCcAutoSwitchConfig
    $cfg = Write-CcAutoSwitchConfig -ConfigPath $cfgPath -Config $def
    Write-Output "Initialized config: $cfgPath"
} else {
    $cfg = Read-CcAutoSwitchConfig -ConfigPath $cfgPath -RequireExisting
    Write-Output "Validated existing config (kept unchanged): $cfgPath"
}

$opSym = if ($cfg.QuotaThresholdOperator -ceq 'LessThanOrEqual') { '<=' } else { '<' }
Write-Output ("  Threshold      : {0} {1}% (5h window only)" -f $opSym, $cfg.QuotaThresholdPercent)
Write-Output ("  UsageLimitGate : {0}" -f $cfg.TriggerOnUsageLimitError)
Write-Output ("  Continuation   : {0}" -f $cfg.ContinuationMode)
Write-Output ("  IncludeAborted : {0}" -f $cfg.IncludeAbortedTasks)
Write-Output ("  RestoreWindow  : {0}" -f $cfg.RestoreWindowIfMinimized)
Write-Output ("  Cooldown       : {0}s" -f $cfg.WatcherCooldownSeconds)
Write-Output ("  ScheduleIntv   : {0} min" -f $cfg.ScheduleIntervalMinutes)
Write-Output ("  MaxLogBytes    : {0} bytes" -f $cfg.MaxLogBytes)

$psExe = Join-Path $PSHOME 'powershell.exe'
$ctrlScript  = Join-Path $InstallDir 'cc-codex-control-center.ps1'
$timerScript = Join-Path $InstallDir 'cc-codex-start-all-timers.ps1'

if ($CreateDesktopShortcut) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    # Localized shortcut name: CC Switch Auto-Switch Control Center (.lnk)
    $lnkName = (ConvertFrom-CodePoints @(0x0043,0x0043,0x0020,0x0053,0x0077,0x0069,0x0074,0x0063,0x0068,0x0020,0x81EA,0x52A8,0x5207,0x53F7,0x63A7,0x5236,0x4E2D,0x5FC3)) + '.lnk'
    $lnkDesc = ConvertFrom-CodePoints @(0x0043,0x0043,0x0020,0x0053,0x0077,0x0069,0x0074,0x0063,0x0068,0x0020,0x81EA,0x52A8,0x5207,0x53F7,0x3001,0x5B9A,0x5411,0x91CD,0x542F,0x4E0E,0x4EFB,0x52A1,0x7EED,0x63A5,0x63A7,0x5236,0x4E2D,0x5FC3)
    $lnkPath = Join-Path $desktop $lnkName
    $wsh = New-Object -ComObject WScript.Shell
    $sc = $wsh.CreateShortcut($lnkPath)
    $sc.TargetPath = $psExe
    $sc.Arguments = '-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $ctrlScript + '"'
    $sc.WorkingDirectory = $InstallDir
    $sc.WindowStyle = 7
    $sc.Description = $lnkDesc
    $sc.Save()
    Write-Output "Created Desktop shortcut: $lnkPath"

    # Localized shortcut name: CC Switch One-Click Start All Accounts 5-Hour Timer (.lnk)
    $timerLnkName = (ConvertFrom-CodePoints @(0x0043,0x0043,0x0020,0x0053,0x0077,0x0069,0x0074,0x0063,0x0068,0x0020,0x4E00,0x952E,0x5F00,0x542F,0x5168,0x8D26,0x53F7,0x0035,0x5C0F,0x65F6,0x8BA1,0x65F6)) + '.lnk'
    $timerLnkDesc = ConvertFrom-CodePoints @(0x4E00,0x952E,0x5237,0x65B0,0x0020,0x0043,0x0043,0x0020,0x0053,0x0077,0x0069,0x0074,0x0063,0x0068,0x0020,0x5168,0x90E8,0x53EF,0x7528,0x0020,0x0043,0x006F,0x0064,0x0065,0x0078,0x0020,0x8D26,0x53F7,0x7684,0x0020,0x0035,0x0020,0x5C0F,0x65F6,0x989D,0x5EA6,0x8BA1,0x65F6)
    $timerLnkPath = Join-Path $desktop $timerLnkName
    $scTimer = $wsh.CreateShortcut($timerLnkPath)
    $scTimer.TargetPath = $psExe
    $scTimer.Arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "' + $timerScript + '" -Apply -InteractiveConfirm'
    $scTimer.WorkingDirectory = $InstallDir
    $scTimer.WindowStyle = 1
    $scTimer.Description = $timerLnkDesc
    $scTimer.Save()
    Write-Output "Created Desktop shortcut: $timerLnkPath"
}

Write-Output ''
Write-Output 'Setup complete. Next steps:'
Write-Output '  1. Launch the Control Center (Desktop shortcut or command below):'
Write-Output ("     powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File `"{0}`"" -f $ctrlScript)
Write-Output '  2. Review threshold / continuation mode and click Save.'
Write-Output '  3. Click Start Real-Time Watcher (Scheme B) and/or Enable/Update Schedule (Scheme A).'
Write-Output '  4. Optional safe check before live use:'
Write-Output ("     powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"{0}`" -ForceCheck" -f (Join-Path $InstallDir 'cc-codex-auto-switch-and-restart.ps1'))
