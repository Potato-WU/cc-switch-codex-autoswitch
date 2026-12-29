# Offline isolated tests for cc-codex-health-check.ps1 (Pure 7-bit ASCII, Windows PowerShell 5.1)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$passed = 0
$failed = 0

function Assert-True([bool]$Cond, [string]$Msg) {
    if ($Cond) { $script:passed++ }
    else { $script:failed++; Write-Host "FAIL: $Msg" -ForegroundColor Red }
}

function Assert-Equal($Actual, $Expected, [string]$Msg) {
    if ($Actual -eq $Expected) { $script:passed++ }
    else { $script:failed++; Write-Host "FAIL: $Msg (actual='$Actual' expected='$Expected')" -ForegroundColor Red }
}

$scriptsDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'
if (-not (Test-Path -LiteralPath $scriptsDir)) { $scriptsDir = $PSScriptRoot }
$prodScript = Join-Path $scriptsDir 'cc-codex-health-check.ps1'
Assert-True (Test-Path -LiteralPath $prodScript) 'Production health-check script exists'

# Load functions inside isolated local module so caller variables remain untouched
$mod = New-Module -ScriptBlock {
    param($Path)
    . $Path -LoadFunctionsOnly
} -ArgumentList $prodScript
Import-Module $mod -Scope Local | Out-Null

function New-MockSnapshot {
    $now = [datetime]::UtcNow
    return [pscustomobject]@{
        CapturedUtc    = $now.ToString('o')
        Config         = [pscustomobject]@{ Valid = $true; Error = ''; WatcherEnabled = $true; ScheduleIntervalMinutes = 30; QuotaThresholdPercent = 10; ContinuationMode = 'DesktopUiResume' }
        Watcher        = [pscustomobject]@{ Alive = $true; MatchingProcessCount = 1; StatusPid = 1234; StatusState = 'RUNNING'; LastNote = 'Watching'; HeartbeatAgeSec = 10; IsHeartbeatStale = $false; StopFileExists = $false; StopFileAgeSec = 0 }
        ScheduledTask  = [pscustomobject]@{ Exists = $true; State = 'Ready'; LastTaskResult = 0; LastRunTime = '2026-12-29 12:16:00'; NextRunTime = '2026-12-29 12:46:00'; IsOverdue = $false; OverdueMinutes = 0 }
        Latch          = [pscustomobject]@{ IsLocked = $false; Status = 'CLEAR'; ReasonCode = '' }
        CliOwner       = [pscustomobject]@{ Exists = $false; Corrupt = $false; ProcessAlive = $false; Pid = 0 }
        LogOutcome     = [pscustomobject]@{ Exists = $true; LastEntryTimestamp = '2026-12-29 12:16:16'; LastEntryTag = 'SCHED_DONE'; LastDoneTimestamp = '2026-12-29 12:16:16'; LastDoneTag = 'SCHED_DONE'; LastDoneExitCode = 0; LastDoneStatus = 'NO_SWITCH_NEEDED'; LastDoneReasonCode = 'QUOTA_SUFFICIENT'; LastHealthyTimestamp = '2026-12-29 12:16:16'; ConsecutiveErrors = 0; RecentEntries = @() }
        CodexDesktop   = [pscustomobject]@{ RootCount = 1; ChildCount = 4; MainWindowHandle = 123456; AllResponding = $true }
        CcSwitch       = [pscustomobject]@{ Running = $true; Count = 1; MainWindowHandle = 654321; Responding = $true }
        RecentRollouts = @()
    }
}

# 1. Baseline OK
$s1 = New-MockSnapshot
$e1 = Evaluate-CcSystemHealthSnapshot -Snapshot $s1
Assert-Equal $e1.HealthStatus 'OK' 'Healthy snapshot returns OK'
Assert-Equal $e1.AnomalyCount 0 'Healthy snapshot has 0 anomalies'
Assert-Equal $e1.Severity 'NONE' 'Healthy snapshot severity NONE'

# 2. Watcher dead + duplicate
$s2 = New-MockSnapshot
$s2.Watcher.Alive = $false; $s2.Watcher.MatchingProcessCount = 0; $s2.Watcher.StatusState = 'EXITED'
$e2 = Evaluate-CcSystemHealthSnapshot -Snapshot $s2
Assert-Equal $e2.HealthStatus 'ANOMALY' 'Dead watcher -> ANOMALY'
Assert-Equal $e2.Severity 'CRITICAL' 'Dead watcher severity CRITICAL'
Assert-True (@($e2.AnomalyCodes) -contains 'WATCHER_NOT_RUNNING') 'Detects WATCHER_NOT_RUNNING'

$s2b = New-MockSnapshot
$s2b.Watcher.MatchingProcessCount = 2
$e2b = Evaluate-CcSystemHealthSnapshot -Snapshot $s2b
Assert-True (@($e2b.AnomalyCodes) -contains 'WATCHER_DUPLICATE') 'Detects WATCHER_DUPLICATE'

# 3. Stale heartbeat + stray stop file
$s3 = New-MockSnapshot
$s3.Watcher.IsHeartbeatStale = $true; $s3.Watcher.HeartbeatAgeSec = 250
$s3.Watcher.StopFileExists = $true; $s3.Watcher.StopFileAgeSec = 95
$e3 = Evaluate-CcSystemHealthSnapshot -Snapshot $s3
Assert-True (@($e3.AnomalyCodes) -contains 'WATCHER_STALE_HEARTBEAT') 'Detects WATCHER_STALE_HEARTBEAT'
Assert-True (@($e3.AnomalyCodes) -contains 'WATCHER_STRAY_STOP_FILE') 'Detects WATCHER_STRAY_STOP_FILE'

# 4. Scheduled task disabled / missing / nonzero result / overdue
$s4a = New-MockSnapshot; $s4a.ScheduledTask.State = 'Disabled'
Assert-True (@((Evaluate-CcSystemHealthSnapshot -Snapshot $s4a).AnomalyCodes) -contains 'SCHED_TASK_DISABLED') 'Detects SCHED_TASK_DISABLED'

$s4b = New-MockSnapshot; $s4b.ScheduledTask.Exists = $false
Assert-True (@((Evaluate-CcSystemHealthSnapshot -Snapshot $s4b).AnomalyCodes) -contains 'SCHED_TASK_MISSING') 'Detects SCHED_TASK_MISSING'

$s4c = New-MockSnapshot; $s4c.ScheduledTask.LastTaskResult = 1; $s4c.ScheduledTask.LastRunTime = '2026-12-29 12:46:06'; $s4c.LogOutcome.LastDoneTimestamp = '2026-12-29 12:46:11'; $s4c.LogOutcome.LastDoneExitCode = 1; $s4c.ScheduledTask.IsOverdue = $true; $s4c.ScheduledTask.OverdueMinutes = 40
$e4c = Evaluate-CcSystemHealthSnapshot -Snapshot $s4c
Assert-True (@($e4c.AnomalyCodes) -contains 'SCHED_LAST_RESULT_NONZERO') 'Detects SCHED_LAST_RESULT_NONZERO'
Assert-True (@($e4c.AnomalyCodes) -contains 'SCHED_RUN_OVERDUE') 'Detects SCHED_RUN_OVERDUE'

$s4d = New-MockSnapshot; $s4d.ScheduledTask.LastTaskResult = 1; $s4d.ScheduledTask.LastRunTime = '2026-12-29 12:46:06'; $s4d.LogOutcome.LastDoneTag = 'SCHED_DONE'; $s4d.LogOutcome.LastDoneTimestamp = '2026-12-29 13:09:02'; $s4d.LogOutcome.LastDoneExitCode = 0
$e4d = Evaluate-CcSystemHealthSnapshot -Snapshot $s4d
Assert-Equal $e4d.HealthStatus 'OK' 'Does not false-alarm once newer SCHED_DONE ExitCode=0 succeeds'
Assert-True (@($e4d.InfoFlags) -contains 'SCHED_RECOVERED_SINCE_LAST_TASK_RUN') 'Emits SCHED_RECOVERED_SINCE_LAST_TASK_RUN info'

# 5. Latch locked + latest run failed
$s5 = New-MockSnapshot
$s5.Latch.IsLocked = $true; $s5.Latch.Status = 'LOCKED'; $s5.Latch.ReasonCode = 'SWITCH_VERIFICATION_FAILED'
$s5.LogOutcome.LastDoneStatus = 'FAILED'; $s5.LogOutcome.LastDoneReasonCode = 'ACTIVE_QUOTA_LABEL_UNPROVEN'; $s5.LogOutcome.LastDoneExitCode = 1
$e5 = Evaluate-CcSystemHealthSnapshot -Snapshot $s5
Assert-True (@($e5.AnomalyCodes) -contains 'SAFETY_LATCH_ACTIVE') 'Detects SAFETY_LATCH_ACTIVE'
Assert-True (@($e5.AnomalyCodes) -contains 'LATEST_RUN_FAILED:ACTIVE_QUOTA_LABEL_UNPROVEN') 'Detects LATEST_RUN_FAILED reason'

# 6. Orphaned CLI lock
$s6 = New-MockSnapshot; $s6.CliOwner.Exists = $true; $s6.CliOwner.ProcessAlive = $false; $s6.CliOwner.Pid = 99999
Assert-True (@((Evaluate-CcSystemHealthSnapshot -Snapshot $s6).AnomalyCodes) -contains 'ORPHANED_CLI_LOCK') 'Detects ORPHANED_CLI_LOCK'

# 7. Codex Desktop crash / zombie / hung + CC Switch missing
$s7a = New-MockSnapshot; $s7a.CodexDesktop.RootCount = 0; $s7a.CodexDesktop.ChildCount = 0
Assert-True (@((Evaluate-CcSystemHealthSnapshot -Snapshot $s7a).AnomalyCodes) -contains 'CODEX_NOT_RUNNING') 'Detects CODEX_NOT_RUNNING'

$s7b = New-MockSnapshot; $s7b.CodexDesktop.RootCount = 0; $s7b.CodexDesktop.ChildCount = 3
Assert-True (@((Evaluate-CcSystemHealthSnapshot -Snapshot $s7b).AnomalyCodes) -contains 'CODEX_ZOMBIE_CHILDREN') 'Detects CODEX_ZOMBIE_CHILDREN'

$s7c = New-MockSnapshot; $s7c.CodexDesktop.AllResponding = $false; $s7c.CcSwitch.Running = $false
$e7c = Evaluate-CcSystemHealthSnapshot -Snapshot $s7c
Assert-True (@($e7c.AnomalyCodes) -contains 'CODEX_NOT_RESPONDING') 'Detects CODEX_NOT_RESPONDING'
Assert-True (@($e7c.AnomalyCodes) -contains 'CC_SWITCH_NOT_RUNNING') 'Detects CC_SWITCH_NOT_RUNNING'

# 8. Stuck usage limit rollout vs recovered rollout
$s8 = New-MockSnapshot
$nowUtc = [datetime]::UtcNow
$s8.CapturedUtc = $nowUtc.ToString('o')
$s8.RecentRollouts = @(
    [pscustomobject]@{ ThreadPrefix = 'deadbeef'; FileName = 'rollout.jsonl'; LastEventUtc = $nowUtc; LastTerminalType = 'FAILED_USAGE_LIMIT'; LastTerminalUtc = $nowUtc.AddMinutes(-8); LastStartedUtc = $nowUtc.AddMinutes(-10); IsUsageLimit = $true; PrimaryUsedPercent = 100; PrimaryResetsAtUtc = $nowUtc.AddHours(4).ToString('o') }
)
Assert-True (@((Evaluate-CcSystemHealthSnapshot -Snapshot $s8).AnomalyCodes) -contains 'UNHANDLED_USAGE_LIMIT_STUCK') 'Detects UNHANDLED_USAGE_LIMIT_STUCK when no newer healthy log'

# 9. Rollout metadata & Log parser real temp file + privacy check
$tmpDir = Join-Path ([IO.Path]::GetTempPath()) ('cc_hc_test_' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmpDir -Force)
try {
    $tmpLog = Join-Path $tmpDir 'test.log'
    @(
        '2026-12-29 12:16:16 [SCHED_DONE] ExitCode=0 | Status=NO_SWITCH_NEEDED ReasonCode=QUOTA_SUFFICIENT',
        '2026-12-29 12:46:11 [SCHED_DONE] ExitCode=1 | Status=FAILED ReasonCode=ACTIVE_QUOTA_LABEL_UNPROVEN'
    ) | Set-Content -LiteralPath $tmpLog -Encoding UTF8
    $lo = Get-CcLogOutcomeSnapshot -Path $tmpLog
    Assert-Equal $lo.LastDoneExitCode 1 'Parsed last ExitCode=1'
    Assert-Equal $lo.LastDoneReasonCode 'ACTIVE_QUOTA_LABEL_UNPROVEN' 'Parsed last ReasonCode'
    Assert-Equal $lo.LastHealthyTimestamp '2026-12-29 12:16:16' 'Tracked LastHealthyTimestamp'
    Assert-Equal $lo.ConsecutiveErrors 1 'Tracked ConsecutiveErrors=1'

    $tmpRoll = Join-Path $tmpDir 'rollout-2026-12-29T12-00-00-01234567-89ab-cdef-0123-456789abcdef.jsonl'
    @(
        '{"timestamp":"2026-12-29T04:00:00Z","type":"response_item","payload":{"type":"message","content":[{"type":"input_text","text":"secret user@example.invalid body"}]}}',
        '{"timestamp":"2026-12-29T04:01:00Z","type":"event_msg","payload":{"type":"task_started"}}',
        '{"timestamp":"2026-12-29T04:02:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":100,"resets_at":1798530000}}}}',
        '{"timestamp":"2026-12-29T04:02:05Z","type":"event_msg","payload":{"type":"error","message":"You have hit your usage limit"}}'
    ) | Set-Content -LiteralPath $tmpRoll -Encoding UTF8
    $rm = Read-CcRolloutTailMetadata -FilePath $tmpRoll
    Assert-Equal $rm.ThreadPrefix '01234567' 'Extracted thread prefix only'
    Assert-Equal $rm.IsUsageLimit $true 'Detected usage limit error'
    Assert-Equal ([int]$rm.PrimaryUsedPercent) 100 'Extracted PrimaryUsedPercent'
    $rmJson = $rm | ConvertTo-Json -Depth 4
    Assert-True ($rmJson -notmatch 'example\.invalid|secret') 'Zero chat body/email leakage in metadata output'
} finally {
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed -gt 0) {
    Write-Host "HEALTH_CHECK_TESTS: Passed=$passed Failed=$failed"
    exit 1
}
Write-Output "ALL $passed HEALTH-CHECK OFFLINE SYNTHETIC ASSERTIONS PASSED (ISOLATED TEST ONLY; NO REAL CC SWITCH OR CODEX TOUCHED)."
exit 0
