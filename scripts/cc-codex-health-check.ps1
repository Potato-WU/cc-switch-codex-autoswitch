# Codex & CC Switch Health Check + Safe Auto-Rescue Utility (Scheme C Layer 3 Watchdog)
# Read-only by default. Pass -AutoRescue to perform strictly safe deterministic recovery
# (never deletes auth/credentials, never clears active safety latches blindly, never blind-kills Desktop).
# Pure 7-bit ASCII source (Windows PowerShell 5.1 compatible).

param(
    [string]$ScriptsDir = '',
    [string]$ConfigPath = '',
    [string]$LogPath = '',
    [string]$StatusFilePath = '',
    [string]$StopFilePath = '',
    [string]$LatchFilePath = '',
    [string]$CliOwnerPath = '',
    [string]$TaskName = '',
    [string]$SessionsRoot = '',
    [int]$RolloutLookbackMinutes = 90,
    [int]$HeartbeatStaleSeconds = 120,
    [int]$StuckLimitSeconds = 180,
    [switch]$AutoRescue,
    [switch]$Detailed,
    [switch]$Json,
    [switch]$ExitNonZeroOnAnomaly,
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($ScriptsDir))     { $ScriptsDir     = $PSScriptRoot }
if ([string]::IsNullOrWhiteSpace($ConfigPath))     { $ConfigPath     = Join-Path $ScriptsDir 'cc-auto-switch-config.json' }
if ([string]::IsNullOrWhiteSpace($LogPath))        { $LogPath        = Join-Path $ScriptsDir 'cc-codex-auto-switch.log' }
if ([string]::IsNullOrWhiteSpace($StatusFilePath)) { $StatusFilePath = Join-Path $ScriptsDir 'cc-codex-watcher.status.json' }
if ([string]::IsNullOrWhiteSpace($StopFilePath))   { $StopFilePath   = Join-Path $ScriptsDir 'cc-codex-watcher.stop' }
if ([string]::IsNullOrWhiteSpace($LatchFilePath))  { $LatchFilePath  = Join-Path $ScriptsDir 'cc-codex-auto-switch.latch.json' }
if ([string]::IsNullOrWhiteSpace($CliOwnerPath))   { $CliOwnerPath   = Join-Path $ScriptsDir 'cc-codex-cli.owner' }
if ([string]::IsNullOrWhiteSpace($TaskName)) {
    $TaskName = -join (@(0x0043,0x0043,0x0020,0x0053,0x0077,0x0069,0x0074,0x0063,0x0068,0x0020,0x4E94,0x5C0F,0x65F6,0x989D,0x5EA6,0x68C0,0x67E5) | ForEach-Object { [char]$_ })
}
if ([string]::IsNullOrWhiteSpace($SessionsRoot)) {
    $SessionsRoot = Join-Path $env:USERPROFILE '.codex\sessions'
}

$ccCfgPath = Join-Path $ScriptsDir 'cc-codex-config.ps1'
if (-not (Test-Path -LiteralPath $ccCfgPath)) {
    throw "Required helper not found: $ccCfgPath"
}
. $ccCfgPath

function Get-CcHealthUtcNow {
    return [datetime]::UtcNow
}

function ConvertFrom-CcHealthIsoUtc {
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try {
        return [datetime]::Parse($Text, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    } catch {
        return $null
    }
}

function Test-CcOpenAiCodexAppPath {
    param([AllowNull()][string]$ExecutablePath, [AllowNull()][string]$CommandLine)
    $txt = ($ExecutablePath + ' ' + $CommandLine)
    return ($txt -match 'OpenAI\.Codex_[A-Za-z0-9_]+')
}

function Invoke-CcDetachedViaExplorer {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Arguments = '',
        [string]$WorkingDirectory = '',
        [int]$ShowCmd = 0
    )
    $shell = New-Object -ComObject Shell.Application
    $hwnd = 0
    $desktopWin = $shell.Windows().FindWindowSW(0, 0, 8, [ref]$hwnd, 1)
    if ($null -eq $desktopWin -or $null -eq $desktopWin.Document -or $null -eq $desktopWin.Document.Application) {
        throw 'EXPLORER_SHELL_UNAVAILABLE'
    }
    $desktopWin.Document.Application.ShellExecute($FilePath, $Arguments, $WorkingDirectory, 'open', $ShowCmd)
}

function Get-CcLogOutcomeSnapshot {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$TailLines = 150
    )
    $res = [ordered]@{
        Exists               = $false
        LastEntryTimestamp   = ''
        LastEntryTag         = ''
        LastDoneTimestamp    = ''
        LastDoneTag          = ''
        LastDoneExitCode     = $null
        LastDoneStatus       = ''
        LastDoneReasonCode   = ''
        LastHealthyTimestamp = ''
        ConsecutiveErrors    = 0
        RecentEntries        = @()
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]$res
    }
    $res.Exists = $true
    $lines = @(Get-Content -LiteralPath $Path -Tail $TailLines -Encoding UTF8 -ErrorAction SilentlyContinue)
    $entries = @()
    foreach ($ln in $lines) {
        if ($ln -match '^([0-9]{4}-[0-9]{2}-[0-9]{2}\s+[0-9]{2}:[0-9]{2}:[0-9]{2})\s+\[([A-Z0-9_]+)\]\s+(.*)$') {
            $entries += [pscustomobject]@{
                Timestamp = $Matches[1]
                Tag       = $Matches[2]
                Message   = $Matches[3]
            }
        }
    }
    if ($entries.Count -gt 0) {
        $last = $entries[$entries.Count - 1]
        $res.LastEntryTimestamp = $last.Timestamp
        $res.LastEntryTag       = $last.Tag
    }
    for ($i = $entries.Count - 1; $i -ge 0; $i--) {
        $e = $entries[$i]
        $isRunOutcome = ($e.Tag -cin @('SCHED_DONE', 'SCHED_ERROR', 'WATCHER_DONE', 'WATCHER_TRIGGER', 'WATCHER_ERROR', 'PIPELINE_DONE', 'PIPELINE_ERROR'))
        if (-not $isRunOutcome) { continue }
        $ec = $null
        $st = ''
        $rc = ''
        if ($e.Message -match 'ExitCode=([0-9]+)') { $ec = [int]$Matches[1] }
        if ($e.Message -match 'Status=([A-Z0-9_]+)') { $st = $Matches[1] }
        if ($e.Message -match 'ReasonCode=([A-Z0-9_]+)') { $rc = $Matches[1] }
        if ($e.Tag -cin @('SCHED_ERROR', 'WATCHER_ERROR', 'PIPELINE_ERROR') -and $null -eq $ec) { $ec = 1 }
        if ([string]::IsNullOrEmpty($res.LastDoneTag)) {
            $res.LastDoneTimestamp  = $e.Timestamp
            $res.LastDoneTag        = $e.Tag
            $res.LastDoneExitCode   = $ec
            $res.LastDoneStatus     = $st
            $res.LastDoneReasonCode = $rc
        }
        $failed = ($e.Tag -like '*_ERROR') -or ($null -ne $ec -and $ec -ne 0) -or ($st -cin @('FAILED', 'BLOCKED', 'UNVERIFIED'))
        if (-not $failed -and [string]::IsNullOrEmpty($res.LastHealthyTimestamp)) {
            $res.LastHealthyTimestamp = $e.Timestamp
        }
    }
    for ($i = $entries.Count - 1; $i -ge 0; $i--) {
        $e = $entries[$i]
        if ($e.Tag -cnotin @('SCHED_DONE', 'SCHED_ERROR', 'WATCHER_DONE', 'WATCHER_ERROR', 'PIPELINE_DONE', 'PIPELINE_ERROR')) { continue }
        $ec = $null; $st = ''
        if ($e.Message -match 'ExitCode=([0-9]+)') { $ec = [int]$Matches[1] }
        if ($e.Message -match 'Status=([A-Z0-9_]+)') { $st = $Matches[1] }
        $failed = ($e.Tag -like '*_ERROR') -or ($null -ne $ec -and $ec -ne 0) -or ($st -cin @('FAILED', 'BLOCKED', 'UNVERIFIED'))
        if ($failed) { $res.ConsecutiveErrors++ } else { break }
    }
    $tailCount = [Math]::Min(5, $entries.Count)
    if ($tailCount -gt 0) {
        $res.RecentEntries = @($entries[($entries.Count - $tailCount)..($entries.Count - 1)])
    }
    return [pscustomobject]$res
}

function Read-CcRolloutTailMetadata {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [int]$TailBytes = 524288
    )
    $meta = [ordered]@{
        ThreadPrefix         = ''
        FileName             = [IO.Path]::GetFileName($FilePath)
        LastEventUtc         = $null
        LastTerminalType     = ''
        LastTerminalUtc      = $null
        LastStartedUtc       = $null
        IsUsageLimit         = $false
        PrimaryUsedPercent   = $null
        PrimaryResetsAtUtc   = ''
    }
    $fn = $meta.FileName
    if ($fn -match '([a-f0-9]{8})-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\.jsonl$') {
        $meta.ThreadPrefix = $Matches[1]
    }
    $fs = [IO.File]::Open($FilePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $len = $fs.Length
        $offset = [Math]::Max(0L, $len - [long]$TailBytes)
        [void]$fs.Seek($offset, [IO.SeekOrigin]::Begin)
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        if ($offset -gt 0) { [void]$sr.ReadLine() }
        while ($null -ne ($line = $sr.ReadLine())) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            if ($line -notmatch '"event_msg"') { continue }
            $obj = $null
            try { $obj = $line | ConvertFrom-Json } catch { continue }
            if ($null -eq $obj -or $obj.type -cne 'event_msg') { continue }
            $evUtc = ConvertFrom-CcHealthIsoUtc ([string]$obj.timestamp)
            if ($null -ne $evUtc) { $meta.LastEventUtc = $evUtc }
            $p = $obj.payload
            if ($null -eq $p) { continue }
            $pt = [string]$p.type
            if ($pt -ceq 'task_started') {
                $meta.LastStartedUtc   = $evUtc
                $meta.LastTerminalType = 'IN_PROGRESS'
                $meta.LastTerminalUtc  = $evUtc
                $meta.IsUsageLimit     = $false
            } elseif ($pt -ceq 'task_complete') {
                $meta.LastTerminalType = 'COMPLETED'
                $meta.LastTerminalUtc  = $evUtc
                $meta.IsUsageLimit     = $false
            } elseif ($pt -ceq 'turn_aborted') {
                $reason = [string]$p.reason
                if ($reason -match 'usage[_\s-]?limit|quota') {
                    $meta.LastTerminalType = 'FAILED_USAGE_LIMIT'
                    $meta.IsUsageLimit     = $true
                } else {
                    $meta.LastTerminalType = 'ABORTED'
                    $meta.IsUsageLimit     = $false
                }
                $meta.LastTerminalUtc = $evUtc
            } elseif ($pt -ceq 'error') {
                $msg = [string]$p.message
                if ($msg -match 'usage\s*limit|hit your usage limit|try again at|upgrade your plan') {
                    $meta.LastTerminalType = 'FAILED_USAGE_LIMIT'
                    $meta.LastTerminalUtc  = $evUtc
                    $meta.IsUsageLimit     = $true
                }
            } elseif ($pt -ceq 'token_count' -and $null -ne $p.rate_limits -and $null -ne $p.rate_limits.primary) {
                $prim = $p.rate_limits.primary
                if ($null -ne $prim.used_percent) {
                    $meta.PrimaryUsedPercent = [double]$prim.used_percent
                }
                if ($null -ne $prim.resets_at) {
                    try {
                        $epoch = [long]$prim.resets_at
                        $meta.PrimaryResetsAtUtc = ([datetimeoffset]::FromUnixTimeSeconds($epoch).UtcDateTime).ToString('o')
                    } catch {}
                }
            }
        }
    } finally {
        $fs.Dispose()
    }
    return [pscustomobject]$meta
}

function Evaluate-CcSystemHealthSnapshot {
    param(
        [Parameter(Mandatory = $true)]$Snapshot,
        [int]$HeartbeatStaleSeconds = 120,
        [int]$StuckLimitSeconds = 180
    )
    $anomalies = New-Object System.Collections.ArrayList
    $infos     = New-Object System.Collections.ArrayList

    function Add-Anomaly([string]$Code, [string]$Severity, [string]$Detail, [string]$SuggestedAction) {
        [void]$anomalies.Add([pscustomobject]@{
            Code            = $Code
            Severity        = $Severity
            Detail          = $Detail
            SuggestedAction = $SuggestedAction
        })
    }

    if (-not $Snapshot.Config.Valid) {
        Add-Anomaly 'CONFIG_INVALID' 'CRITICAL' ("Config invalid or missing: $($Snapshot.Config.Error)") 'Inspect or restore cc-auto-switch-config.json.'
    }

    # 1. Watcher checks
    if ($Snapshot.Config.WatcherEnabled) {
        if ($Snapshot.Watcher.MatchingProcessCount -gt 1) {
            Add-Anomaly 'WATCHER_DUPLICATE' 'CRITICAL' ("Multiple realtime watcher processes detected: count=$($Snapshot.Watcher.MatchingProcessCount)") 'Stop duplicate watcher instances gracefully so only 1 remains.'
        } elseif (-not $Snapshot.Watcher.Alive) {
            Add-Anomaly 'WATCHER_NOT_RUNNING' 'CRITICAL' ("WatcherEnabled=true but watcher is not alive (State=$($Snapshot.Watcher.StatusState) Pid=$($Snapshot.Watcher.StatusPid))") 'Restart cc-codex-realtime-watcher.ps1 cleanly via Explorer COM.'
        } elseif ($Snapshot.Watcher.IsHeartbeatStale) {
            Add-Anomaly 'WATCHER_STALE_HEARTBEAT' 'CRITICAL' ("Watcher heartbeat stale: ageSec=$($Snapshot.Watcher.HeartbeatAgeSec) limit=$HeartbeatStaleSeconds") 'Inspect watcher process and restart if frozen.'
        }
    }
    if ($Snapshot.Watcher.StopFileExists -and $Snapshot.Watcher.StopFileAgeSec -gt 30) {
        Add-Anomaly 'WATCHER_STRAY_STOP_FILE' 'WARN' ("Stray stop marker present for $($Snapshot.Watcher.StopFileAgeSec)s") 'Remove stale cc-codex-watcher.stop and verify watcher health.'
    }

    # 2. Scheduled Task checks
    if (-not $Snapshot.ScheduledTask.Exists) {
        Add-Anomaly 'SCHED_TASK_MISSING' 'CRITICAL' 'Scheduled fallback task is missing.' 'Re-register scheduled task via cc-codex-control-center.ps1 logic.'
    } elseif ($Snapshot.ScheduledTask.State -eq 'Disabled') {
        Add-Anomaly 'SCHED_TASK_DISABLED' 'CRITICAL' 'Scheduled fallback task is Disabled.' 'Re-enable owned scheduled task.'
    } else {
        if ($Snapshot.ScheduledTask.LastTaskResult -ne 0 -and $Snapshot.ScheduledTask.LastTaskResult -ne 267009) {
            $recoveredAfterTask = $false
            if ($Snapshot.LogOutcome.LastDoneTag -ceq 'SCHED_DONE' -and $Snapshot.LogOutcome.LastDoneExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($Snapshot.LogOutcome.LastDoneTimestamp) -and -not [string]::IsNullOrWhiteSpace($Snapshot.ScheduledTask.LastRunTime)) {
                try {
                    $doneDt = [datetime]::ParseExact($Snapshot.LogOutcome.LastDoneTimestamp, 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
                    $taskDt = [datetime]::ParseExact($Snapshot.ScheduledTask.LastRunTime, 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
                    if ($doneDt -ge $taskDt) { $recoveredAfterTask = $true }
                } catch {}
            }
            if ($recoveredAfterTask) {
                [void]$infos.Add('SCHED_RECOVERED_SINCE_LAST_TASK_RUN')
            } else {
                Add-Anomaly 'SCHED_LAST_RESULT_NONZERO' 'WARN' ("Scheduled task LastTaskResult=$($Snapshot.ScheduledTask.LastTaskResult) Reason=$($Snapshot.LogOutcome.LastDoneReasonCode)") 'Check log tail and CC Switch window visibility; re-verify with DryRun or scheduled runner.'
            }
        }
        if ($Snapshot.ScheduledTask.IsOverdue) {
            Add-Anomaly 'SCHED_RUN_OVERDUE' 'WARN' ("Scheduled task NextRunTime overdue by $($Snapshot.ScheduledTask.OverdueMinutes)m") 'Inspect Windows Task Scheduler trigger state.'
        }
    }

    # 3. Safety Latch
    if ($Snapshot.Latch.IsLocked) {
        Add-Anomaly 'SAFETY_LATCH_ACTIVE' 'CRITICAL' ("Safety latch is LOCKED (Reason=$($Snapshot.Latch.ReasonCode))") 'Do NOT blindly clear; audit log + processes first before unlocking.'
    }

    # 4. Log Tail Errors
    if ($Snapshot.LogOutcome.LastDoneStatus -cin @('FAILED', 'BLOCKED', 'UNVERIFIED') -or $Snapshot.LogOutcome.LastDoneTag -like '*_ERROR') {
        Add-Anomaly ('LATEST_RUN_FAILED:' + $Snapshot.LogOutcome.LastDoneReasonCode) 'WARN' ("Latest run ended with Tag=$($Snapshot.LogOutcome.LastDoneTag) Status=$($Snapshot.LogOutcome.LastDoneStatus) Reason=$($Snapshot.LogOutcome.LastDoneReasonCode) ExitCode=$($Snapshot.LogOutcome.LastDoneExitCode)") 'Diagnose reason code and recover underlying cause.'
    }

    # 5. Orphaned CLI Lock
    if ($Snapshot.CliOwner.Exists) {
        if ($Snapshot.CliOwner.Corrupt) {
            Add-Anomaly 'ORPHANED_CLI_LOCK' 'WARN' 'Managed CLI owner marker is corrupt.' 'Clean corrupt cc-codex-cli.owner after confirming no managed codex CLI child is alive.'
        } elseif (-not $Snapshot.CliOwner.ProcessAlive) {
            Add-Anomaly 'ORPHANED_CLI_LOCK' 'WARN' ("Orphaned CLI owner marker points to dead PID=$($Snapshot.CliOwner.Pid)") 'Remove stale cc-codex-cli.owner marker.'
        } else {
            [void]$infos.Add("MANAGED_CLI_ACTIVE:Pid=$($Snapshot.CliOwner.Pid)")
        }
    }

    # 6. Codex Desktop Health
    if ($Snapshot.CodexDesktop.RootCount -eq 0 -and $Snapshot.CodexDesktop.ChildCount -gt 0) {
        Add-Anomaly 'CODEX_ZOMBIE_CHILDREN' 'CRITICAL' ("Codex root process missing while $($Snapshot.CodexDesktop.ChildCount) child processes remain.") 'Inspect orphaned processes and relaunch OpenAI.Codex cleanly.'
    } elseif ($Snapshot.CodexDesktop.RootCount -eq 0) {
        Add-Anomaly 'CODEX_NOT_RUNNING' 'CRITICAL' 'No OpenAI.Codex ChatGPT.exe root process is running.' 'Launch OpenAI.Codex cleanly via Explorer shell.'
    } elseif ($Snapshot.CodexDesktop.RootCount -gt 1) {
        Add-Anomaly 'CODEX_MULTIPLE_ROOTS' 'WARN' ("Multiple OpenAI.Codex root processes detected: count=$($Snapshot.CodexDesktop.RootCount)") 'Inspect duplicate Desktop roots before touching windows.'
    } elseif (-not $Snapshot.CodexDesktop.AllResponding) {
        Add-Anomaly 'CODEX_NOT_RESPONDING' 'CRITICAL' 'Codex Desktop main process is not responding to UI messages.' 'Inspect hung Desktop window and recover cleanly.'
    }

    # 7. CC Switch App Health
    if (-not $Snapshot.CcSwitch.Running) {
        Add-Anomaly 'CC_SWITCH_NOT_RUNNING' 'CRITICAL' 'cc-switch.exe is not running; auto-switch UIA will fail.' 'Launch or verify CC Switch process.'
    } elseif (-not $Snapshot.CcSwitch.Responding) {
        Add-Anomaly 'CC_SWITCH_NOT_RESPONDING' 'CRITICAL' 'cc-switch.exe is not responding.' 'Inspect hung CC Switch process.'
    } elseif ($Snapshot.CcSwitch.MainWindowHandle -eq 0) {
        [void]$infos.Add('CC_SWITCH_MINIMIZED_OR_TRAY')
    }

    # 8. Stuck Usage Limit in recent rollouts
    $capUtc = ConvertFrom-CcHealthIsoUtc ([string]$Snapshot.CapturedUtc)
    if ($null -eq $capUtc) { $capUtc = [datetime]::UtcNow }
    foreach ($r in @($Snapshot.RecentRollouts)) {
        $termUtc = if ($r.LastTerminalUtc -is [datetime]) { ([datetime]$r.LastTerminalUtc).ToUniversalTime() } else { ConvertFrom-CcHealthIsoUtc ([string]$r.LastTerminalUtc) }
        if ($r.IsUsageLimit -and $null -ne $termUtc -and -not $Snapshot.Latch.IsLocked) {
            $ageSec = [int](($capUtc - $termUtc).TotalSeconds)
            if ($ageSec -ge $StuckLimitSeconds -and $ageSec -le 3600) {
                $switchAfterLimit = $false
                if (-not [string]::IsNullOrWhiteSpace($Snapshot.LogOutcome.LastHealthyTimestamp)) {
                    try {
                        $hDt = [datetime]::ParseExact($Snapshot.LogOutcome.LastHealthyTimestamp, 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal).ToUniversalTime()
                        if ($hDt -gt $termUtc) { $switchAfterLimit = $true }
                    } catch {}
                }
                if (-not $switchAfterLimit) {
                    Add-Anomaly 'UNHANDLED_USAGE_LIMIT_STUCK' 'CRITICAL' ("Session $($r.ThreadPrefix) hit usage limit ${ageSec}s ago with no subsequent recovery.") 'Run safety dry-run/scheduled runner to switch & resume unfinished tasks.'
                }
            }
        }
    }

    $anomalyList = @($anomalies.ToArray())
    $infoList    = @($infos.ToArray())
    $maxSev = 'NONE'
    if (@($anomalyList | Where-Object { $_.Severity -eq 'CRITICAL' }).Count -gt 0) {
        $maxSev = 'CRITICAL'
    } elseif ($anomalyList.Count -gt 0) {
        $maxSev = 'WARN'
    }

    return [pscustomobject]@{
        HealthStatus   = if ($anomalyList.Count -eq 0) { 'OK' } else { 'ANOMALY' }
        Severity       = $maxSev
        AnomalyCount   = $anomalyList.Count
        AnomalyCodes   = @(foreach ($x in $anomalyList) { $x.Code })
        Anomalies      = $anomalyList
        InfoFlags      = $infoList
    }
}

function Get-CcSystemHealthSnapshot {
    param(
        [string]$ConfigPath = $script:ConfigPath,
        [string]$LogPath = $script:LogPath,
        [string]$StatusFilePath = $script:StatusFilePath,
        [string]$StopFilePath = $script:StopFilePath,
        [string]$LatchFilePath = $script:LatchFilePath,
        [string]$CliOwnerPath = $script:CliOwnerPath,
        [string]$TaskName = $script:TaskName,
        [string]$SessionsRoot = $script:SessionsRoot,
        [int]$RolloutLookbackMinutes = 90,
        [int]$HeartbeatStaleSeconds = 120
    )
    $nowUtc = Get-CcHealthUtcNow

    # 1. Config
    $cfgObj = $null
    $cfgValid = $false
    $cfgErr = ''
    try {
        $cfgObj = Read-CcAutoSwitchConfig -ConfigPath $ConfigPath -RequireExisting
        $cfgValid = $true
    } catch {
        $cfgErr = $_.Exception.Message
    }

    $cfgSummary = [pscustomobject]@{
        Valid                   = $cfgValid
        Error                   = $cfgErr
        WatcherEnabled          = if ($cfgValid) { [bool]$cfgObj.WatcherEnabled } else { $true }
        ScheduleIntervalMinutes = if ($cfgValid) { [int]$cfgObj.ScheduleIntervalMinutes } else { 30 }
        QuotaThresholdPercent   = if ($cfgValid) { [int]$cfgObj.QuotaThresholdPercent } else { 10 }
        ContinuationMode        = if ($cfgValid) { [string]$cfgObj.ContinuationMode } else { '' }
    }

    # 2. All processes once
    $allWin32Procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $watcherProcs = @($allWin32Procs | Where-Object {
        $_.Name -ieq 'powershell.exe' -and
        $_.CommandLine -like '*cc-codex-realtime-watcher.ps1*' -and
        $_.CommandLine -like ("*$StatusFilePath*")
    })

    # Status file
    $wStatusPid = 0; $wStatusState = 'STOPPED'; $wStatusNote = ''; $wUpdatedUtc = $null; $wStartedStr = ''; $wAlive = $false; $wHbAge = -1; $wHbStale = $false
    if (Test-Path -LiteralPath $StatusFilePath) {
        try {
            $so = (Get-Content -LiteralPath $StatusFilePath -Raw -Encoding UTF8) | ConvertFrom-Json
            if ($so.PSObject.Properties['Pid'])          { $wStatusPid   = [int]$so.Pid }
            if ($so.PSObject.Properties['State'])        { $wStatusState = [string]$so.State }
            if ($so.PSObject.Properties['LastNote'])     { $wStatusNote  = [string]$so.LastNote }
            if ($so.PSObject.Properties['StartedAtUtc']) { $wStartedStr  = [string]$so.StartedAtUtc }
            if ($so.PSObject.Properties['UpdatedAtUtc']) { $wUpdatedUtc  = ConvertFrom-CcHealthIsoUtc ([string]$so.UpdatedAtUtc) }
        } catch {
            $wStatusState = 'CORRUPT'
        }
    }
    if ($wStatusPid -gt 0 -and -not [string]::IsNullOrWhiteSpace($wStartedStr)) {
        $wp = Get-Process -Id $wStatusPid -ErrorAction SilentlyContinue
        if ($null -ne $wp) {
            try {
                if ($wp.ProcessName -ieq 'powershell' -and $wp.StartTime.ToUniversalTime().ToString('o') -ceq $wStartedStr -and $wStatusState -ceq 'RUNNING') {
                    $wAlive = $true
                }
            } finally { $wp.Dispose() }
        }
    }
    if ($null -ne $wUpdatedUtc) {
        $wHbAge = [int]($nowUtc - $wUpdatedUtc).TotalSeconds
        $limit = if ($wStatusNote -ceq 'PIPELINE_ACTIVE') { 1200 } else { $HeartbeatStaleSeconds }
        if ($wHbAge -gt $limit -or $wHbAge -lt -10) { $wHbStale = $true }
    } elseif ($wAlive) {
        $wHbStale = $true
    }

    $stopExists = Test-Path -LiteralPath $StopFilePath
    $stopAge = 0
    if ($stopExists) {
        try { $stopAge = [int]($nowUtc - (Get-Item -LiteralPath $StopFilePath).LastWriteTimeUtc).TotalSeconds } catch {}
    }

    # 3. Scheduled task
    $stExists = $false; $stState = 'MISSING'; $stLastResult = 0; $stLastRun = ''; $stNextRun = ''; $stOverdue = $false; $stOverdueMin = 0
    try {
        $t = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $t) {
            $stExists = $true
            $stState = [string]$t.State
            $ti = Get-ScheduledTaskInfo -InputObject $t -ErrorAction SilentlyContinue
            if ($null -ne $ti) {
                $stLastResult = [int]$ti.LastTaskResult
                if ($ti.LastRunTime.Year -gt 2000) { $stLastRun = $ti.LastRunTime.ToString('yyyy-MM-dd HH:mm:ss') }
                if ($ti.NextRunTime.Year -gt 2000) {
                    $stNextRun = $ti.NextRunTime.ToString('yyyy-MM-dd HH:mm:ss')
                    if ($stState -eq 'Ready') {
                        $diffMin = ([datetime]::Now - $ti.NextRunTime).TotalMinutes
                        if ($diffMin -gt ($cfgSummary.ScheduleIntervalMinutes + 5)) {
                            $stOverdue = $true
                            $stOverdueMin = [int]$diffMin
                        }
                    }
                }
            }
        }
    } catch {}

    # 4. Latch
    $latchLocked = $false; $latchStatus = 'CLEAR'; $latchReason = ''
    if (Test-Path -LiteralPath $LatchFilePath) {
        try {
            $lo = (Get-Content -LiteralPath $LatchFilePath -Raw -Encoding UTF8) | ConvertFrom-Json
            $latchStatus = if ($lo.PSObject.Properties['Status']) { [string]$lo.Status } else { 'UNKNOWN' }
            $latchReason = if ($lo.PSObject.Properties['ReasonCode']) { [string]$lo.ReasonCode } else { '' }
            $latchLocked = ($latchStatus -cne 'CLEAR')
        } catch {
            $latchLocked = $true; $latchStatus = 'CORRUPT'; $latchReason = 'LATCH_CORRUPT'
        }
    }

    # 5. CLI Owner Marker
    $cliExists = Test-Path -LiteralPath $CliOwnerPath
    $cliCorrupt = $false; $cliAlive = $false; $cliPid = 0
    if ($cliExists) {
        try {
            $co = Read-CcCliOwner -Path $CliOwnerPath
            if ($null -ne $co) {
                $cliPid = [int]$co.ProcessId
                $cp = Get-Process -Id $cliPid -ErrorAction SilentlyContinue
                if ($null -ne $cp) {
                    try {
                        $seenTicks = $cp.StartTime.ToUniversalTime().Ticks
                        if ($cp.ProcessName -ieq 'codex' -and ($seenTicks -eq $co.Ticks -or $seenTicks -eq ($co.Ticks - ($co.Ticks % 10)))) {
                            $cliAlive = $true
                        }
                    } finally { $cp.Dispose() }
                }
            }
        } catch { $cliCorrupt = $true }
    }

    # 6. Log outcome
    $logOutcome = Get-CcLogOutcomeSnapshot -Path $LogPath

    # 7. Codex Desktop processes (strictly OpenAI.Codex app paths only)
    $codexProcs = @($allWin32Procs | Where-Object {
        $_.Name -ieq 'ChatGPT.exe' -and (Test-CcOpenAiCodexAppPath $_.ExecutablePath $_.CommandLine)
    })
    $codexRoots = @($codexProcs | Where-Object { $_.CommandLine -notmatch '--type=' })
    $codexChildren = @($codexProcs | Where-Object { $_.CommandLine -match '--type=' })
    $codexResponding = $true
    $codexHwnd = 0L
    foreach ($rp in $codexRoots) {
        $gp = Get-Process -Id ([int]$rp.ProcessId) -ErrorAction SilentlyContinue
        if ($null -ne $gp) {
            try {
                if (-not $gp.Responding) { $codexResponding = $false }
                if ($gp.MainWindowHandle -ne [IntPtr]::Zero) { $codexHwnd = [long]$gp.MainWindowHandle }
            } finally { $gp.Dispose() }
        }
    }

    # 8. CC Switch
    $ccProcs = @(Get-Process -Name 'cc-switch' -ErrorAction SilentlyContinue)
    $ccRunning = ($ccProcs.Count -gt 0)
    $ccResp = $true
    $ccHwnd = 0L
    foreach ($cp in $ccProcs) {
        try {
            if (-not $cp.Responding) { $ccResp = $false }
            if ($cp.MainWindowHandle -ne [IntPtr]::Zero) { $ccHwnd = [long]$cp.MainWindowHandle }
        } finally { $cp.Dispose() }
    }

    # 9. Recent rollout metadata (NO chat text)
    $rollouts = @()
    if (Test-Path -LiteralPath $SessionsRoot) {
        $cutoff = [datetime]::UtcNow.AddMinutes(-1 * [Math]::Abs($RolloutLookbackMinutes))
        $files = @(Get-ChildItem -LiteralPath $SessionsRoot -Filter 'rollout-*.jsonl' -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTimeUtc -ge $cutoff } |
            Sort-Object LastWriteTimeUtc -Descending |
            Select-Object -First 8)
        foreach ($f in $files) {
            try { $rollouts += Read-CcRolloutTailMetadata -FilePath $f.FullName } catch {}
        }
    }

    return [pscustomobject]@{
        CapturedUtc    = $nowUtc.ToString('o')
        Config         = $cfgSummary
        Watcher        = [pscustomobject]@{
            Alive                = $wAlive
            MatchingProcessCount = $watcherProcs.Count
            StatusPid            = $wStatusPid
            StatusState          = $wStatusState
            LastNote             = $wStatusNote
            HeartbeatAgeSec      = $wHbAge
            IsHeartbeatStale     = $wHbStale
            StopFileExists       = $stopExists
            StopFileAgeSec       = $stopAge
        }
        ScheduledTask  = [pscustomobject]@{
            Exists         = $stExists
            State          = $stState
            LastTaskResult = $stLastResult
            LastRunTime    = $stLastRun
            NextRunTime    = $stNextRun
            IsOverdue      = $stOverdue
            OverdueMinutes = $stOverdueMin
        }
        Latch          = [pscustomobject]@{
            IsLocked   = $latchLocked
            Status     = $latchStatus
            ReasonCode = $latchReason
        }
        CliOwner       = [pscustomobject]@{
            Exists       = $cliExists
            Corrupt      = $cliCorrupt
            ProcessAlive = $cliAlive
            Pid          = $cliPid
        }
        LogOutcome     = $logOutcome
        CodexDesktop   = [pscustomobject]@{
            RootCount        = $codexRoots.Count
            ChildCount       = $codexChildren.Count
            MainWindowHandle = $codexHwnd
            AllResponding    = $codexResponding
        }
        CcSwitch       = [pscustomobject]@{
            Running          = $ccRunning
            Count            = $ccProcs.Count
            MainWindowHandle = $ccHwnd
            Responding       = $ccResp
        }
        RecentRollouts = @($rollouts)
    }
}

function Invoke-CcSafeAutoRescue {
    param(
        [Parameter(Mandatory = $true)]$Eval,
        [Parameter(Mandatory = $true)]$Snapshot,
        [string]$ScriptsDir = $script:ScriptsDir,
        [string]$ConfigPath = $script:ConfigPath,
        [string]$LogPath = $script:LogPath,
        [string]$StatusFilePath = $script:StatusFilePath,
        [string]$StopFilePath = $script:StopFilePath,
        [string]$LatchFilePath = $script:LatchFilePath,
        [string]$CliOwnerPath = $script:CliOwnerPath,
        [string]$TaskName = $script:TaskName
    )
    $actionsTaken = New-Object System.Collections.Generic.List[string]
    $skipped      = New-Object System.Collections.Generic.List[string]

    if ($Snapshot.Watcher.LastNote -ceq 'PIPELINE_ACTIVE' -and (-not $Snapshot.Watcher.IsHeartbeatStale)) {
        $skipped.Add('PIPELINE_ACTIVE:Skipping rescue while active switch pipeline is running.')
        return [pscustomobject]@{ ActionsTaken = @(); Skipped = @($skipped) }
    }

    $codes = @($Eval.AnomalyCodes)

    # 1. Remove stray stop marker if watcher stopped or marker stale
    if (($codes -contains 'WATCHER_STRAY_STOP_FILE') -and (Test-Path -LiteralPath $StopFilePath)) {
        Remove-Item -LiteralPath $StopFilePath -Force -ErrorAction SilentlyContinue
        $actionsTaken.Add('REMOVED_STRAY_WATCHER_STOP_FILE')
    }

    # 2. Clean orphaned CLI marker only when verified dead/corrupt
    if (($codes -contains 'ORPHANED_CLI_LOCK') -and (Test-Path -LiteralPath $CliOwnerPath)) {
        if ($Snapshot.CliOwner.Corrupt -or (-not $Snapshot.CliOwner.ProcessAlive)) {
            Remove-Item -LiteralPath $CliOwnerPath -Force -ErrorAction SilentlyContinue
            $actionsTaken.Add('CLEANED_ORPHANED_CLI_LOCK')
        }
    }

    # 3. Restart Watcher via Explorer COM if dead (never restart duplicates without user/safe check)
    if (($codes -contains 'WATCHER_NOT_RUNNING') -and $Snapshot.Config.WatcherEnabled -and $Snapshot.Watcher.MatchingProcessCount -eq 0) {
        $watcherScript = Join-Path $ScriptsDir 'cc-codex-realtime-watcher.ps1'
        if (Test-Path -LiteralPath $watcherScript) {
            $argList = @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                '-File', $watcherScript,
                '-ConfigPath', $ConfigPath,
                '-LogPath', $LogPath,
                '-StatusFilePath', $StatusFilePath,
                '-StopFilePath', $StopFilePath,
                '-LatchFilePath', $LatchFilePath
            )
            $argStr = ($argList | ForEach-Object { '"' + $_ + '"' }) -join ' '
            Invoke-CcDetachedViaExplorer -FilePath (Join-Path $PSHOME 'powershell.exe') -Arguments $argStr -WorkingDirectory $ScriptsDir -ShowCmd 0
            $deadline = [datetime]::UtcNow.AddSeconds(8)
            $startedOk = $false
            while ([datetime]::UtcNow -lt $deadline) {
                Start-Sleep -Milliseconds 350
                if (Test-Path -LiteralPath $StatusFilePath) {
                    try {
                        $so = (Get-Content -LiteralPath $StatusFilePath -Raw -Encoding UTF8) | ConvertFrom-Json
                        if ($so.State -ceq 'RUNNING' -and ([datetime]::UtcNow - (ConvertFrom-CcHealthIsoUtc ([string]$so.UpdatedAtUtc))).TotalSeconds -le 15) {
                            $startedOk = $true; break
                        }
                    } catch {}
                }
            }
            if ($startedOk) { $actionsTaken.Add('RESTARTED_WATCHER_RUNNING') }
            else { $skipped.Add('WATCHER_RESTART_UNVERIFIED') }
        }
    }

    # 4. Re-enable owned scheduled task if disabled
    if ($codes -contains 'SCHED_TASK_DISABLED') {
        try {
            $t = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction Stop
            if ($t.Description -ceq 'CC Switch Scheme C managed v2' -and $t.TaskPath -ceq '\') {
                Enable-ScheduledTask -InputObject $t -ErrorAction Stop | Out-Null
                $actionsTaken.Add('REENABLED_SCHEDULED_TASK')
            } else {
                $skipped.Add('SCHED_TASK_UNMANAGED_REFUSED')
            }
        } catch {
            $skipped.Add('SCHED_TASK_ENABLE_FAILED:' + $_.Exception.Message)
        }
    }

    # 5. Relaunch Codex Desktop if completely absent (zero roots, zero zombies)
    if ($codes -contains 'CODEX_NOT_RUNNING') {
        Invoke-CcDetachedViaExplorer -FilePath 'shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App' -ShowCmd 1
        $deadline = [datetime]::UtcNow.AddSeconds(15)
        $codexUp = $false
        while ([datetime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 500
            $roots = @(Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe'" -ErrorAction SilentlyContinue | Where-Object {
                (Test-CcOpenAiCodexAppPath $_.ExecutablePath $_.CommandLine) -and ($_.CommandLine -notmatch '--type=')
            })
            if ($roots.Count -ge 1) { $codexUp = $true; break }
        }
        if ($codexUp) { $actionsTaken.Add('RELAUNCHED_CODEX_DESKTOP') }
        else { $skipped.Add('CODEX_RELAUNCH_TIMEOUT') }
    }

    # 6. Never auto-clear latches or force-kill hung windows automatically
    if ($codes -contains 'SAFETY_LATCH_ACTIVE') {
        $skipped.Add('SAFETY_LATCH_ACTIVE_REQUIRES_AUDIT')
    }
    if ($codes -contains 'UNHANDLED_USAGE_LIMIT_STUCK' -or ($codes -like 'LATEST_RUN_FAILED:*')) {
        if (-not $Snapshot.Latch.IsLocked) {
            $runner = Join-Path $ScriptsDir 'cc-codex-scheduled-runner.ps1'
            if (Test-Path -LiteralPath $runner) {
                try {
                    & (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $runner -ConfigPath $ConfigPath -LogPath $LogPath -LatchFilePath $LatchFilePath | Out-Null
                    $actionsTaken.Add("RAN_SCHEDULED_RECOVERY_RUNNER_EC_$LASTEXITCODE")
                } catch {
                    $skipped.Add('SCHEDULED_RUNNER_THROW:' + $_.Exception.Message)
                }
            }
        } else {
            $skipped.Add('RECOVERY_RUNNER_SKIPPED_LATCHED')
        }
    }

    if ($actionsTaken.Count -gt 0 -and $Snapshot.Config.Valid) {
        try {
            Write-CcRotatedLog -LogPath $LogPath -Tag 'HEALTH_RESCUE' -Message ('Actions=' + ($actionsTaken -join ',')) -MaxLogBytes 1048576
        } catch {}
    }

    return [pscustomobject]@{
        ActionsTaken = @($actionsTaken)
        Skipped      = @($skipped)
    }
}

if ($LoadFunctionsOnly) {
    return
}

$snap = Get-CcSystemHealthSnapshot
$eval = Evaluate-CcSystemHealthSnapshot -Snapshot $snap -HeartbeatStaleSeconds $HeartbeatStaleSeconds -StuckLimitSeconds $StuckLimitSeconds
$rescue = $null

if ($AutoRescue -and $eval.HealthStatus -ceq 'ANOMALY') {
    $rescue = Invoke-CcSafeAutoRescue -Eval $eval -Snapshot $snap
    $snap = Get-CcSystemHealthSnapshot
    $eval = Evaluate-CcSystemHealthSnapshot -Snapshot $snap -HeartbeatStaleSeconds $HeartbeatStaleSeconds -StuckLimitSeconds $StuckLimitSeconds
}

if ($Json) {
    [pscustomobject]@{
        Evaluation = $eval
        Rescue     = $rescue
        Snapshot   = $snap
    } | ConvertTo-Json -Depth 6
} else {
    Write-Output ('HEALTH_STATUS=' + $eval.HealthStatus)
    Write-Output ('SEVERITY=' + $eval.Severity)
    Write-Output ('ANOMALY_COUNT=' + $eval.AnomalyCount)
    Write-Output ('ANOMALIES=' + ($(if ($eval.AnomalyCodes.Count -gt 0) { $eval.AnomalyCodes -join ',' } else { 'NONE' })))
    if ($eval.InfoFlags.Count -gt 0) {
        Write-Output ('INFO_FLAGS=' + ($eval.InfoFlags -join ','))
    }
    Write-Output ("WATCHER: Alive=$($snap.Watcher.Alive) State=$($snap.Watcher.StatusState) Pid=$($snap.Watcher.StatusPid) AgeSec=$($snap.Watcher.HeartbeatAgeSec) Instances=$($snap.Watcher.MatchingProcessCount)")
    Write-Output ("SCHED_TASK: Exists=$($snap.ScheduledTask.Exists) State=$($snap.ScheduledTask.State) LastResult=$($snap.ScheduledTask.LastTaskResult) NextRun=$($snap.ScheduledTask.NextRunTime)")
    Write-Output ("LATCH: Locked=$($snap.Latch.IsLocked) Status=$($snap.Latch.Status) Reason=$($snap.Latch.ReasonCode)")
    Write-Output ("CODEX_DESKTOP: Roots=$($snap.CodexDesktop.RootCount) Children=$($snap.CodexDesktop.ChildCount) Responding=$($snap.CodexDesktop.AllResponding) Hwnd=$($snap.CodexDesktop.MainWindowHandle)")
    Write-Output ("CC_SWITCH: Running=$($snap.CcSwitch.Running) Responding=$($snap.CcSwitch.Responding) Hwnd=$($snap.CcSwitch.MainWindowHandle)")
    Write-Output ("LAST_RUN: Time=$($snap.LogOutcome.LastDoneTimestamp) Tag=$($snap.LogOutcome.LastDoneTag) Status=$($snap.LogOutcome.LastDoneStatus) Reason=$($snap.LogOutcome.LastDoneReasonCode) ExitCode=$($snap.LogOutcome.LastDoneExitCode)")
    if ($null -ne $rescue) {
        Write-Output ('RESCUE_ACTIONS=' + ($(if ($rescue.ActionsTaken.Count -gt 0) { $rescue.ActionsTaken -join ',' } else { 'NONE' })))
        Write-Output ('RESCUE_SKIPPED=' + ($(if ($rescue.Skipped.Count -gt 0) { $rescue.Skipped -join ',' } else { 'NONE' })))
    }
    if ($Detailed -or $eval.Anomalies.Count -gt 0) {
        foreach ($a in $eval.Anomalies) {
            Write-Output ("ANOMALY_DETAIL: [$($a.Severity)] $($a.Code) -> $($a.Detail) | Action=$($a.SuggestedAction)")
        }
        foreach ($r in @($snap.RecentRollouts)) {
            Write-Output ("ROLLOUT_META: Thread=$($r.ThreadPrefix) Terminal=$($r.LastTerminalType) UsageLimit=$($r.IsUsageLimit) UsedPct=$($r.PrimaryUsedPercent) ResetsAt=$($r.PrimaryResetsAtUtc)")
        }
    }
}

if ($ExitNonZeroOnAnomaly -and $eval.HealthStatus -ceq 'ANOMALY') {
    exit 2
}
exit 0
