# Scheme A/C Scheduled Fallback Runner: reads live cc-auto-switch-config.json, logs bounded
# non-secret status lines, and invokes cc-codex-auto-switch-and-restart.ps1 with the user's
# custom threshold, operator, and continuation mode.
# Pure 7-bit ASCII source (Windows PowerShell 5.1 compatible).

param(
    [string]$ConfigPath = '',
    [string]$LogPath = '',
    [string]$LatchFilePath = '',
    [string]$PipelineScriptPath = '',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$configModulePath = Join-Path $PSScriptRoot 'cc-codex-config.ps1'
if (-not (Test-Path -LiteralPath $configModulePath)) {
    throw "Required helper not found: $configModulePath"
}
. $configModulePath

if ([string]::IsNullOrWhiteSpace($ConfigPath))         { $ConfigPath         = Join-Path $PSScriptRoot 'cc-auto-switch-config.json' }
if ([string]::IsNullOrWhiteSpace($LogPath))            { $LogPath            = Join-Path $PSScriptRoot 'cc-codex-auto-switch.log' }
if ([string]::IsNullOrWhiteSpace($LatchFilePath))      { $LatchFilePath      = Join-Path $PSScriptRoot 'cc-codex-auto-switch.latch.json' }
if ([string]::IsNullOrWhiteSpace($PipelineScriptPath)) { $PipelineScriptPath = Join-Path $PSScriptRoot 'cc-codex-auto-switch-and-restart.ps1' }

$cfg = Read-CcAutoSwitchConfig -ConfigPath $ConfigPath -RequireExisting
Write-CcRotatedLog -LogPath $LogPath -Tag 'SCHED_START' -Message ("Scheduled fallback run dryRun=$DryRun threshold=$($cfg.QuotaThresholdOperator) $($cfg.QuotaThresholdPercent)% mode=$($cfg.ContinuationMode)") -MaxLogBytes $cfg.MaxLogBytes

$pArgs = @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PipelineScriptPath,
    '-QuotaThresholdPercent', ([string]$cfg.QuotaThresholdPercent),
    '-QuotaThresholdOperator', ([string]$cfg.QuotaThresholdOperator),
    '-TaskLookbackMinutes', ([string]$cfg.TaskLookbackMinutes),
    '-WatcherCooldownSeconds', ([string]$cfg.WatcherCooldownSeconds),
    '-LatchFilePath', $LatchFilePath
)

if (-not $DryRun) {
    $pArgs += @('-Apply', '-UnattendedAutoSwitch')
}
if ([bool]$cfg.TriggerOnUsageLimitError) {
    $pArgs += '-BypassQuotaGateOnRecentUsageLimit'
}
if ([string]::IsNullOrWhiteSpace($cfg.ContinuationMode) -eq $false -and [string]$cfg.ContinuationMode -cne 'DetectOnly') {
    $pArgs += @('-AutoContinueTasks', '-ContinuationMode', ([string]$cfg.ContinuationMode))
    if ([bool]$cfg.AllowMultipleTasks -and [string]$cfg.ContinuationMode -ceq 'DesktopUiResume') {
        $pArgs += @('-AllowMultipleTasks', '-MaxTasksToResume', ([string]$cfg.MaxTasksToResume))
    } else {
        $pArgs += @('-MultiTaskPolicy', 'Block')
    }
}
if ([bool]$cfg.IncludeAbortedTasks)      { $pArgs += '-IncludeAbortedTasks' }
if ([bool]$cfg.RestoreWindowIfMinimized) { $pArgs += '-RestoreWindowIfMinimized' }

try {
    $out = & (Join-Path $PSHOME 'powershell.exe') @pArgs 2>&1
    $ec  = $LASTEXITCODE
    $summary = Get-CcPipelineSummary $out
    Write-CcRotatedLog -LogPath $LogPath -Tag 'SCHED_DONE' -Message ("ExitCode=$ec | $summary") -MaxLogBytes $cfg.MaxLogBytes
    exit $ec
} catch {
    Write-CcRotatedLog -LogPath $LogPath -Tag 'SCHED_ERROR' -Message 'Scheduled runner failed.' -MaxLogBytes $cfg.MaxLogBytes
    exit 1
}
