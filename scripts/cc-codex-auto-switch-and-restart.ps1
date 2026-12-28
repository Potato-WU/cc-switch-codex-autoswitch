# End-to-end controlled bound-card switch + targeted Codex desktop restart script (Windows PowerShell 5.1).
# Pipeline:
#   0. Cross-process single-instance mutex + persistent fail-closed lockout latch check
#   1. Locate unique visible non-minimized Tauri Window / CC Switch -> Codex card page -> refresh active 5h quota
#      (uses the configured threshold, plus optional identity-bound recent event evidence)
#   2. Reuse windowfix candidate refresh (ChatGPT group only, conservative busy->ready fresh proof)
#      -> return to Codex card page -> double-snapshot exact full-account bound-card mapping
#      (preserves verbatim full-width/half-width card names; never guesses by short suffix; zero raw email output)
#   3. Discover exact OpenAI.Codex desktop root process tree & AppX AUMID (strictly isolated from VS Code,
#      Skydive, Windows sandbox service, and Chrome native host)
#   4. Without -Apply, live discovery still reads task state and refreshes the UI.
#      Unattended execution requires exact event targeting or an unambiguous scheduled snapshot.
#      plus fresh Snapshot 3 pre-switch drift check
#   5. Persist IN_PROGRESS latch -> single confirmed Invoke via windowfix switch probe (NO retry)
#      -> post-switch read-only UI verification (target uniquely active, old card inactive)
#   6. Only after verification, request graceful close of the original instance.
#      A forced exit is limited to verified, pinned members. Verify relaunch and app-server readiness.
#
# Strict boundaries:
# - Never modifies production scripts or Windows scheduled tasks.
# - Never reads or outputs auth.json, tokens, credentials, or raw account emails.
# - Verify continuation separately, with an independent per-turn receipt.
# - Pass -LoadFunctionsOnly for pure offline synthetic unit tests.
# Pure 7-bit ASCII source.

param(
    [switch]$Apply,
    [switch]$UnattendedAutoSwitch,
    [switch]$ForceCheck,
    [ValidateRange(1, 99)]
    [int]$QuotaThresholdPercent = 10,
    [ValidateSet('LessThan', 'LessThanOrEqual')]
    [string]$QuotaThresholdOperator = 'LessThan',
    [string]$TriggerEventKey = '',
    [ValidateRange(30,3600)][int]$WatcherCooldownSeconds = 180,
    [switch]$BypassQuotaGateOnRecentUsageLimit,
    [switch]$SkipRestart,
    [switch]$RestoreWindowIfMinimized,
    [string]$ConfirmTargetCard = '',
    [int]$ConfirmTimeoutSec = 120,
    [int]$MaxPreSwitchAgeSec = 120,
    [string]$CandidateScriptPath = '',
    [string]$SwitchProbeScriptPath = '',
    [string]$LatchFilePath = '',
    [switch]$ClearLatch,
    [switch]$AutoContinueTasks,
    [ValidateSet('DesktopUiResume', 'ExecResume')]
    [string]$ContinuationMode = 'DesktopUiResume',
    [int]$TaskLookbackMinutes = 60,
    [switch]$IncludeAbortedTasks,
    [switch]$AllowMultipleTasks,
    [ValidateRange(1, 5)]
    [int]$MaxTasksToResume = 3,
    [ValidateSet('Block', 'ResumeLatest', 'SwitchOnly')]
    [string]$MultiTaskPolicy = 'Block',
    [switch]$WaitForTaskCompletion,
    [string]$ContinuationPrompt = '',
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cc-codex-config.ps1')
# ==============================================================================
# Pure Helpers, Persistent Latch, Quota Parser & Process-Tree Isolation
# ==============================================================================

# Load the shared identity and page helpers in a module scope. No helper parameters
# are bound in the parent scope.
$mapLibPath = Join-Path $PSScriptRoot 'cc-codex-candidate-card-map.readonly.ps1'
$ccMapLib = New-Module -ArgumentList $mapLibPath -ScriptBlock {
    param($source)
    . $source -LoadFunctionsOnly
    Export-ModuleMember -Function ConvertTo-NormalizedFullAccount,Get-AccountSha256Prefix,Format-CardNameCodePoints,Select-UniqueCcSwitchTauriWindow,Assert-CodexCardPage
}
Import-Module $ccMapLib -Scope Local -DisableNameChecking

function Test-CcRecentLimit($Task,[string]$Account,[datetime]$Now,[datetime]$LastSwitch) {
    if ($null -eq $Task -or $Account -cnotmatch '^[0-9a-f]{12}$') { return $false }
    foreach ($k in @('State','ThreadId','UnfinishedTurnId','LastEventTimestampUtc','LimitAccountHash')) {
        if (!$Task.PSObject.Properties[$k] -or [string]::IsNullOrWhiteSpace([string]$Task.$k)) { return $false }
    }
    if ($Task.State -cne 'FAILED_USAGE_LIMIT' -or $Task.LimitAccountHash -cne $Account -or
        $Task.LastEventTimestampUtc -isnot [datetime]) { return $false }
    $when = $Task.LastEventTimestampUtc.ToUniversalTime()
    return ($when -gt $LastSwitch -and $when -le $Now -and ($Now - $when).TotalSeconds -le 120)
}

function Assert-CcOriginalDesktop($Before,$After) {
    if (!$Before.DesktopRunning -or !$After.DesktopRunning -or $Before.RootPid -le 0 -or
        $Before.RootPid -ne $After.RootPid -or !$Before.CreatedUtc -or
        $Before.CreatedUtc -ne $After.CreatedUtc -or $Before.ExpectedExe -ine $After.ExpectedExe -or
        $Before.Aumid -cne $After.Aumid -or $After.TreePids -contains $PID) { throw 'DESKTOP_IDENTITY_CHANGED' }
}

# Quota notifications do not always have a turn ID. Bind the originating thread
# and timestamp anyway, and never use the order of the task list as identity.
function Test-CcTaskEvent {
    param($Task,[string]$Key,[datetime]$NowUtc,[datetime]$LastSwitch,[string]$Account)
    if ($null -eq $Task -or !$Task.PSObject.Properties['LastEventTimestampUtc'] -or
        $Task.LastEventTimestampUtc -isnot [datetime] -or !$Task.UnfinishedTurnId) { return $false }
    $eventTime = $Task.LastEventTimestampUtc.ToUniversalTime()
    if ($Task.PSObject.Properties['LimitAccountHash'] -and $Task.LimitAccountHash -and
        $Task.LimitAccountHash -cne $Account) { return $false }
    if ($Key -cmatch '^QT\.([0-9]{15,19})\.([A-F0-9]{64})\z') {
        $stamp = [datetime]::new([long]$Matches[1],[DateTimeKind]::Utc)
        $digest = $Matches[2]
        $turnStartedUtc = if ($Task.PSObject.Properties['LastStartedTsUtc'] -and $Task.LastStartedTsUtc -is [datetime]) {
            $Task.LastStartedTsUtc.ToUniversalTime()
        } else {
            $eventTime
        }
        if ($turnStartedUtc -gt $stamp -or $eventTime -gt $NowUtc -or $stamp -gt $NowUtc -or $stamp -le $LastSwitch -or
            ($NowUtc - $stamp).TotalSeconds -gt 120) { return $false }
        return ($digest -ceq (Get-CcLimitEventKey $Task.ThreadId 'QT:' $stamp) -or
            $digest -ceq (Get-CcLimitEventKey $Task.ThreadId ('QT:' + $Task.UnfinishedTurnId) $stamp))
    }
    if ($Key -cnotmatch '^[A-F0-9]{64}\z' -or $Task.State -cne 'FAILED_USAGE_LIMIT' -or
        $eventTime -le $LastSwitch -or $eventTime -gt $NowUtc -or ($NowUtc - $eventTime).TotalSeconds -gt 120) { return $false }
    return $Key -ceq (Get-CcLimitEventKey $Task.ThreadId $Task.UnfinishedTurnId $eventTime)
}

function Assert-CcNoOtherWork([object[]]$Selected,[object[]]$Current) {
    foreach ($active in $Current) {
        if ($active.State -cne 'IN_PROGRESS') { continue }
        $matchesTarget = @($Selected | Where-Object {
            $_.ThreadId -ieq $active.ThreadId -and $_.UnfinishedTurnId -ceq $active.UnfinishedTurnId -and
            $_.RolloutPath -ieq $active.RolloutPath
        })
        if ($matchesTarget.Count -ne 1) { throw 'OTHER_ACTIVE_TASK' }
    }
}

function Assert-CcContinuationReady([scriptblock]$Check,[object[]]$Targets) {
    if ($null -eq $Check) { return }
    $result = & $Check $Targets
    if ($result -isnot [string] -or $result -cnotin @('OK','CLI_WRITER_CONFLICT',
        'CONTINUATION_ALREADY_RESERVED','UNVERIFIED_CONTEXT','CLI_UNAVAILABLE')) { throw 'CONTINUATION_PREFLIGHT_FAILED' }
    if ($result -cne 'OK') { throw $result }
}

function Get-CcSafeTaskCode([string]$Failure,[string]$Fallback) {
    if ($Failure -cin @('OTHER_ACTIVE_TASK','CLI_WRITER_CONFLICT','CONTINUATION_ALREADY_RESERVED',
        'UNVERIFIED_CONTEXT','CLI_UNAVAILABLE','CONTINUATION_PREFLIGHT_FAILED','TRIGGER_TARGET_UNPROVEN',
        'TOO_MANY_UNFINISHED_TASKS','BATCH_TARGET_UNPROVEN','TASK_CONTEXT_CHANGED')) { return $Failure }
    return $Fallback
}
# Extra batch members must have independently failed on this account and turn.
# A live task is never an incidental member of another task's batch.
function Test-CcAdditionalTask($Task,[string]$Account,[datetime]$Now,[datetime]$LastSwitch) {
    if (!(Test-CcRecentLimit $Task $Account $Now $LastSwitch)) { return $false }
    foreach ($name in @('LastStartedTurnId','LastStartedTsUtc','LastEventTurnId','Originator','RolloutPath')) {
        if (!$Task.PSObject.Properties[$name] -or !$Task.$name) { return $false }
    }
    return ($Task.Originator -ceq 'Codex Desktop' -and
        $Task.LastStartedTurnId -ceq $Task.UnfinishedTurnId -and $Task.LastEventTurnId -ceq $Task.UnfinishedTurnId -and
        $Task.LastStartedTsUtc -is [datetime] -and $Task.LastStartedTsUtc -le $Task.LastEventTimestampUtc)
}

function Select-CcDesktopBatch {
    param([object[]]$All,[AllowNull()]$Primary,[string]$Account,[datetime]$Now,[datetime]$LastSwitch,[int]$Max)
    if ($Max -lt 1 -or $Max -gt 5 -or $All.Count -gt $Max) { throw 'TOO_MANY_UNFINISHED_TASKS' }
    $batch=[Collections.Generic.List[object]]::new()
    if ($Primary) { $batch.Add($Primary) }
    foreach ($t in $All) {
        if ($Primary -and [object]::ReferenceEquals($Primary,$t)) { continue }
        if ($t.State -ceq 'IN_PROGRESS') { throw 'OTHER_ACTIVE_TASK' }
        if (Test-CcAdditionalTask $t $Account $Now $LastSwitch) { $batch.Add($t) }
    }
    if (!$batch.Count -and $All.Count) { throw 'BATCH_TARGET_UNPROVEN' }
    if (@($batch | ForEach-Object { $_.RolloutPath } | Sort-Object -Unique).Count -ne $batch.Count) {
        throw 'BATCH_TARGET_UNPROVEN'
    }
    return $batch.ToArray()
}

function Assert-CcBatchEligibility([object[]]$Pins,[bool]$HasPrimary,[string]$Account,[datetime]$Now,[datetime]$LastSwitch) {
    $first=if ($HasPrimary) { 1 } else { 0 }
    for ($j=$first; $j -lt $Pins.Count; $j++) {
        if (!(Test-CcAdditionalTask $Pins[$j] $Account $Now $LastSwitch)) { throw 'BATCH_TARGET_UNPROVEN' }
    }
}

function Read-CcTaskSnapshot([scriptblock]$Provider,[string]$EventKey='') {
    if ($null -eq $Provider) { throw 'TASK_SCAN_FAILED' }
    $snapshot = & $Provider
    if ($null -eq $snapshot) { throw 'TASK_SCAN_FAILED' }
    if ($snapshot.PSObject.Properties['Status'] -and $snapshot.Status -cne 'OK') { throw 'TASK_SCAN_FAILED' }
    if ($snapshot.PSObject.Properties['UnprovenLimits'] -and $EventKey -cmatch '^QT\.([0-9]{15,19})\.([A-F0-9]{64})\z') {
        $at = [datetime]::new([long]$Matches[1],[DateTimeKind]::Utc)
        $digest = $Matches[2]
        foreach ($unknown in $snapshot.UnprovenLimits) {
            if ($digest -ceq (Get-CcLimitEventKey $unknown.ThreadId 'QT:' $at) -or
                $digest -ceq (Get-CcLimitEventKey $unknown.ThreadId ('QT:' + $unknown.Turn) $at)) {
                throw 'TRIGGER_TARGET_UNPROVEN'
            }
        }
    }
    if ($snapshot.PSObject.Properties['UnfinishedTasks']) {
        if ($null -eq $snapshot.UnfinishedTasks) { throw 'TASK_SCAN_FAILED' }
        return $snapshot.UnfinishedTasks
    }
    return $snapshot
}

function Copy-CcTaskPin($Task) {
    $uuid = [guid]::Empty
    if ($null -eq $Task -or ![guid]::TryParseExact([string]$Task.ThreadId,'D',[ref]$uuid) -or $uuid -eq [guid]::Empty -or
        [string]::IsNullOrWhiteSpace([string]$Task.UnfinishedTurnId) -or
        [string]::IsNullOrWhiteSpace([string]$Task.RolloutPath) -or
        $Task.State -cnotin @('IN_PROGRESS','FAILED_USAGE_LIMIT','ABORTED_OR_ERROR')) { throw 'INVALID_TASK_IDENTITY' }
    # Snapshot primitives now. A provider may reuse a mutable object on its next scan.
    return $Task.PSObject.Copy()
}

function Confirm-CcTaskPins {
    param([object[]]$Pins,[object[]]$Current,[bool]$SkipContinuation=$false,[string]$ExpectedAccount='')
    Assert-CcNoOtherWork $Pins $Current
    if ($SkipContinuation) { return }
    if ($Pins.Count -eq 0 -and $Current.Count -ne 0) { throw 'TASK_TARGET_CHANGED' }
    foreach ($pin in $Pins) {
        $sameThread = @($Current | Where-Object { $_.ThreadId -ieq $pin.ThreadId })
        if ($sameThread.Count -ne 1) { throw 'TASK_TARGET_CHANGED' }
        $candidate = $sameThread[0]
        if (!(Test-CcSameExecContext $pin $candidate)) { throw 'TASK_CONTEXT_CHANGED' }
        $boundAccount = $ExpectedAccount
        if ($pin.PSObject.Properties['ExpectedActiveHash'] -and $pin.ExpectedActiveHash) {
            if ($boundAccount -and $boundAccount -cne $pin.ExpectedActiveHash) { throw 'TASK_TARGET_CHANGED' }
            $boundAccount = [string]$pin.ExpectedActiveHash
        }
        if (![string]::Equals($candidate.UnfinishedTurnId,$pin.UnfinishedTurnId,[StringComparison]::Ordinal) -or
            ![string]::Equals($candidate.RolloutPath,$pin.RolloutPath,[StringComparison]::OrdinalIgnoreCase) -or
            ($pin.PSObject.Properties['FileLength'] -and $candidate.FileLength -lt $pin.FileLength)) {
            throw 'TASK_TARGET_CHANGED'
        }
        if ($boundAccount -and $candidate.PSObject.Properties['LimitAccountHash'] -and $candidate.LimitAccountHash -and
            $candidate.LimitAccountHash -cne $boundAccount) { throw 'TASK_TARGET_CHANGED' }
        if ($candidate.State -ceq $pin.State) {
            if ($pin.State -cin @('IN_PROGRESS','FAILED_USAGE_LIMIT') -and $pin.PSObject.Properties['LastStartedTsUtc'] -and
                $pin.LastStartedTsUtc -is [datetime] -and (!$candidate.PSObject.Properties['LastStartedTsUtc'] -or $pin.LastStartedTsUtc -ne $candidate.LastStartedTsUtc)) {
                throw 'TASK_TARGET_CHANGED'
            }
            if ($pin.PSObject.Properties['LastEventTimestampUtc'] -and $candidate.LastEventTimestampUtc -ne $pin.LastEventTimestampUtc -and
                !(Test-CcTurnProgress $pin $candidate)) {
                throw 'TASK_TARGET_CHANGED'
            }
        } elseif ($pin.State -ceq 'IN_PROGRESS' -and $candidate.State -ceq 'FAILED_USAGE_LIMIT') {
            if ($pin.PSObject.Properties['LastStartedTsUtc'] -and $pin.LastStartedTsUtc -is [datetime]) {
                if (!$candidate.PSObject.Properties['LastStartedTsUtc'] -or $candidate.LastStartedTsUtc -ne $pin.LastStartedTsUtc) {
                    throw 'TASK_TARGET_CHANGED'
                }
            }
            if ($pin.PSObject.Properties['LastEventTimestampUtc'] -and $pin.LastEventTimestampUtc -is [datetime]) {
                if (!$candidate.PSObject.Properties['LastEventTimestampUtc'] -or $candidate.LastEventTimestampUtc -lt $pin.LastEventTimestampUtc) {
                    throw 'TASK_TARGET_CHANGED'
                }
            }
        } else {
            throw 'TASK_TARGET_CHANGED'
        }
        if ($pin.PSObject.Properties['LimitAccountHash'] -and -not [string]::IsNullOrWhiteSpace([string]$pin.LimitAccountHash) -and
            (!$candidate.PSObject.Properties['LimitAccountHash'] -or $candidate.LimitAccountHash -cne $pin.LimitAccountHash)) {
            throw 'TASK_TARGET_CHANGED'
        }
        $copy = Copy-CcTaskPin $candidate
        if ($boundAccount) { $copy | Add-Member -NotePropertyName ExpectedActiveHash -NotePropertyValue $boundAccount -Force }
        $copy
    }
}

function Test-CcExactCimTimestampMatch {
    param(
        [AllowNull()][Nullable[datetime]]$ProcessStartTimeUtc,
        [AllowNull()][Nullable[datetime]]$ExpectedCreatedUtc
    )
    if ($null -eq $ProcessStartTimeUtc -or $null -eq $ExpectedCreatedUtc) { return $false }
    # CIM truncates creation timestamps. Compare the same UTC microsecond/millisecond, never a +/- time window.
    $actual = ([datetime]$ProcessStartTimeUtc).ToUniversalTime().Ticks
    $recorded = ([datetime]$ExpectedCreatedUtc).ToUniversalTime().Ticks
    $precision = if (($recorded % 10000) -eq 0) { 10000L } else { 10L }
    return ($actual - ($actual % $precision)) -eq ($recorded - ($recorded % $precision))
}

function Test-CcSystemConsoleHostPath {
    param([AllowNull()][string]$ProcessPath)
    if ([string]::IsNullOrWhiteSpace($ProcessPath) -or $ProcessPath.Contains('..')) { return $false }
    $sysConhost = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('System'), 'conhost.exe')
    return [string]::Equals($ProcessPath.Trim(), $sysConhost, [StringComparison]::OrdinalIgnoreCase)
}

function Test-CcAllowedAuxRuntimePath {
    param(
        [AllowNull()][string]$ProcessPath,
        [AllowNull()][string]$ExpectedInstallLocation
    )
    if ([string]::IsNullOrWhiteSpace($ProcessPath) -or [string]::IsNullOrWhiteSpace($ExpectedInstallLocation)) { return $false }
    # Trust the app install location resolved from Get-AppxPackage, never a process-provided base.
    # PrimaryRuntime may be staged outside the current user's registered dependency list.
    $desktop = $ExpectedInstallLocation.TrimEnd('\')
    if ($desktop -notmatch '^[a-z]:\\(?:Program Files\\)?WindowsApps\\OpenAI\.Codex_[0-9]+(?:\.[0-9]+){3}_(x64|arm64)__2p2nqsd0c76g0\z') { return $false }
    $arch = $Matches[1]
    $prefix = [System.IO.Path]::GetDirectoryName($desktop) + '\'
    if (!$ProcessPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    $relative = $ProcessPath.Substring($prefix.Length)
    $pattern = '^OpenAI\.CodexPrimaryRuntime\.v([0-9]{1,5})-([0-9]{1,5})-([0-9]{1,5})-([0-9]{1,5})_' +
               '\1\.\2\.\3\.\4_' + $arch + '__3k8sg7r9htsxt\\dependencies\\node\\bin\\node\.exe\z'
    if ($relative -notmatch $pattern) { return $false }
    foreach ($key in 1..4) {
        if ([int]$Matches[$key] -gt 65535 -or $Matches[$key] -cne ([int]$Matches[$key]).ToString()) { return $false }
    }
    return $true
}

# Run the same path allowlist before invoking the card probe and on the final fresh tree.
function Assert-CcDesktopTreePaths {
    param(
        [Parameter(Mandatory = $true)]$Tree,
        [Parameter(Mandatory = $true)][string]$ExpectedInstallLocation
    )
    if (!$Tree.DesktopRunning) { return }
    $appPrefix = $ExpectedInstallLocation.TrimEnd('\') + '\app\'
    foreach ($tp in $Tree.TreePids) {
        if (!$Tree.TreePaths.ContainsKey($tp) -or !$Tree.TreeCreatedUtcMap.ContainsKey($tp) -or
            $Tree.TreeCreatedUtcMap[$tp] -isnot [datetime]) {
            throw 'MISSING_PROCESS_IDENTITY:Cannot verify a desktop tree member before restart.'
        }
        $path = [string]$Tree.TreePaths[$tp]
        if ([string]::IsNullOrWhiteSpace($path)) {
            if ($tp -eq $Tree.RootPid) { throw 'DESKTOP_IDENTITY_CHANGED:Missing root path.' }
            throw 'DESKTOP_CHILD_PATH_UNAVAILABLE:Child image path could not be established.'
        }
        if ($path.Contains('..') -or $path -cne $path.Trim()) {
            throw 'DESKTOP_MEMBER_PATH_INVALID:Invalid member path.'
        }
        if ($tp -eq $Tree.RootPid) {
            if (![string]::Equals($path, $Tree.ExpectedExe, [StringComparison]::OrdinalIgnoreCase)) { throw 'DESKTOP_IDENTITY_CHANGED:Unexpected root path.' }
            continue
        }
        if ($path.StartsWith($appPrefix,[StringComparison]::OrdinalIgnoreCase) -or (Test-CcSystemConsoleHostPath $path)) { continue }
        if (!(Test-CcAllowedAuxRuntimePath $path $ExpectedInstallLocation)) {
            throw 'DESKTOP_MEMBER_IDENTITY_CHANGED:Untrusted child executable. Restart refused.'
        }
    }
}


function Test-CcPinnedDesktopProcessIdentity {
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [AllowNull()][string]$ProcessPath,
        [Parameter(Mandatory = $true)][int]$ProcessSessionId,
        [AllowNull()][Nullable[datetime]]$ProcessStartTimeUtc,
        [Parameter(Mandatory = $true)][string]$ExpectedInstallLocation,
        [AllowNull()][string]$ExpectedProcessPath,
        [Parameter(Mandatory = $true)][int]$ExpectedSessionId,
        [AllowNull()][Nullable[datetime]]$ExpectedCreatedUtc,
        [AllowEmptyCollection()][int[]]$ProtectedPids = @(),
        [switch]$AllowAuxRuntimeChild
    )
    if ($ProcessId -le 0 -or $ProcessId -eq $PID) { return $false }
    if ($ProtectedPids -contains $ProcessId) { return $false }
    if ($ProcessSessionId -ne $ExpectedSessionId) { return $false }
    if ([string]::IsNullOrWhiteSpace($ProcessPath) -or [string]::IsNullOrWhiteSpace($ExpectedInstallLocation) -or
        [string]::IsNullOrWhiteSpace($ExpectedProcessPath)) { return $false }
    if ($ProcessPath.Contains('..') -or $ExpectedInstallLocation.Contains('..')) { return $false }
    $instPrefix = $ExpectedInstallLocation.TrimEnd('\') + '\app\'
    $inAppDir = $ProcessPath.StartsWith($instPrefix, [StringComparison]::OrdinalIgnoreCase)
    $inAuxDir = $AllowAuxRuntimeChild -and (Test-CcAllowedAuxRuntimePath -ProcessPath $ProcessPath -ExpectedInstallLocation $ExpectedInstallLocation)
    if ((-not $inAppDir -and -not $inAuxDir) -or
        ![string]::Equals($ProcessPath,$ExpectedProcessPath,[StringComparison]::OrdinalIgnoreCase)) { return $false }
    return (Test-CcExactCimTimestampMatch -ProcessStartTimeUtc $ProcessStartTimeUtc -ExpectedCreatedUtc $ExpectedCreatedUtc)
}

function Get-CcQuotaFailureCode([string]$Message) {
    switch -Regex ($Message) {
        '^WINDOW_ERROR:Expected exactly one cc-switch process \(found 0\)' { return 'CC_SWITCH_NOT_RUNNING' }
        '^WINDOW_ERROR:.*not visible' { return 'CC_SWITCH_HIDDEN' }
        '^WINDOW_ERROR:.*minimized' { return 'CC_SWITCH_MINIMIZED' }
        '^WINDOW_ERROR:' { return 'CC_SWITCH_WINDOW_UNPROVEN' }
        '^(PAGE_ERROR:An edit|An edit dialog)' { return 'CODEX_EDIT_DIALOG_OPEN' }
        '^Timed out waiting for Codex card' { return 'CODEX_PAGE_TIMEOUT' }
        '^PAGE_ERROR:Ambiguous card page' { return 'CODEX_PAGE_AMBIGUOUS' }
        '^PAGE_ERROR:(Navigation changed|Codex button changed|Codex card page is no longer active)' { return 'CODEX_PAGE_CHANGED' }
        '^(PAGE_ERROR:|Cannot uniquely locate Codex)' { return 'CODEX_PAGE_UNPROVEN' }
        '^(QUOTA_IDENTITY_CHANGED|Active Codex card does not expose)' { return 'ACTIVE_ACCOUNT_UNPROVEN' }
        '^(QUOTA_PARSE_ERROR:|Cannot uniquely identify active card five-hour)' { return 'ACTIVE_QUOTA_LABEL_UNPROVEN' }
        '^(Could not observe active quota|Active card five-hour quota button remained disabled)' { return 'ACTIVE_REFRESH_UNVERIFIED' }
        default { return 'ACTIVE_QUOTA_CHECK_FAILED' }
    }
}

# Bounded observation phase. Only the navigation control may be invoked, at most once.
# Window selection, quota refresh, switch and restart are never retried here.
function Wait-CcCardPageReady {
    param([scriptblock]$Observe,[scriptblock]$Navigate,[int]$Attempts=36,[int]$DelayMs=250)
    $previous = ''
    $activeIdentity = ''
    $sent = $false
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    for ($k=0; $k -lt $Attempts -and $elapsed.ElapsedMilliseconds -lt 12000; $k++) {
        if ($k -and $DelayMs -gt 0) { Start-Sleep -Milliseconds $DelayMs }
        $view = & $Observe
        if ($null -eq $view -or $view.Kind -ceq 'PENDING') { $previous=''; continue }
        if ($view.Kind -ceq 'EDIT') { throw 'An edit dialog/form is open; close it before running.' }
        if ($view.Kind -ceq 'DRIFT') { throw 'QUOTA_IDENTITY_CHANGED' }
        if ($view.Kind -cnotin @('NAVIGATE','READY') -or !$view.Key) { throw 'PAGE_ERROR:Ambiguous card page.' }
        $signature = $view.Kind + '|' + $view.Key
        if ($view.Kind -ceq 'READY') {
            if ($activeIdentity -and $activeIdentity -cne $view.Key) { throw 'QUOTA_IDENTITY_CHANGED' }
            $activeIdentity = $view.Key
            if ($previous -ceq $signature) { return $view.Summary }
        } elseif ($activeIdentity) {
            throw 'PAGE_ERROR:Navigation changed after card list was observed.'
        } elseif (!$sent -and $previous -ceq $signature) {
            $sent = $true
            [void](& $Navigate $view)
            $previous=''
            continue
        }
        $previous=$signature
    }
    throw 'Timed out waiting for Codex card list page.'
}


function Test-CcVerifiedFlag($Result,[string]$Key) {
    # PS 5.1 would cast a nonempty string such as "false" to true.
    if ($null -eq $Result -or $Result -is [array]) { return $false }
    $p = $Result.PSObject.Properties[$Key]
    return ($null -ne $p -and $p.Value -is [bool] -and $p.Value)
}

function Invoke-CcCandidateLookup {
    param($Active,[scriptblock]$Map,[scriptblock]$Recheck,[int]$DelayMs=1800)
    $first = & $Map $Active
    if ($null -eq $first -or $first.Status -cne 'FAILED' -or
        $first.ReasonCode -cne 'NO_ELIGIBLE_CANDIDATE' -or
        !$first.PSObject.Properties['EmptyRefresh'] -or $first.EmptyRefresh -isnot [bool] -or !$first.EmptyRefresh -or
        $first.SwitchInvoked -or $first.RestartInvoked) { return $first }
    if ($DelayMs -gt 0) { Start-Sleep -Milliseconds $DelayMs }
    $now = & $Recheck
    if (!(Test-CcVerifiedFlag $now 'FreshRefreshVerified') -or
        $now.WindowHwnd -ne $Active.WindowHwnd -or $now.WindowProcessId -ne $Active.WindowProcessId -or
        $now.ActiveAccountSha256Prefix -cne $Active.ActiveAccountSha256Prefix -or
        $now.ActiveCardName -cne $Active.ActiveCardName) { throw 'CANDIDATE_RETRY_IDENTITY_CHANGED' }
    # Preserve the original evidence and its time budget. A changed quota needs a new run.
    if ($now.FiveHourRemaining -isnot [int] -or $now.FiveHourRemaining -ne $Active.FiveHourRemaining) { throw 'CANDIDATE_RETRY_QUOTA_CHANGED' }
    return & $Map $now
}

function Wait-CcTrustedDesktopTree {
    param([scriptblock]$ReadTree,[string]$Install,[int]$Attempts=5,[int]$DelayMs=750,[AllowNull()]$ExpectedOriginal=$null)
    $first=$ExpectedOriginal
    for ($i=0;$i -lt $Attempts;$i++) {
        if ($i -and $DelayMs -gt 0) { Start-Sleep -Milliseconds $DelayMs }
        $tree = & $ReadTree
        if ($null -ne $first) { Assert-CcOriginalDesktop $first $tree }
        try {
            Assert-CcDesktopTreePaths -Tree $tree -ExpectedInstallLocation $Install
            return $tree
        } catch {
            # Re-read the entire tree, never erase an unknown child from the snapshot.
            $reason = $_.Exception.Message.Split(':')[0]
            if ($reason -cnotin @('MISSING_PROCESS_IDENTITY','DESKTOP_CHILD_PATH_UNAVAILABLE',
                'DESKTOP_MEMBER_IDENTITY_CHANGED')) { throw }
            if ($reason -ceq 'DESKTOP_MEMBER_IDENTITY_CHANGED' -and
                $_.Exception.Message -cne 'DESKTOP_MEMBER_IDENTITY_CHANGED:Untrusted child executable. Restart refused.') { throw }
            if ($i -eq ($Attempts - 1) -and $reason -cne 'DESKTOP_MEMBER_IDENTITY_CHANGED') { throw }
            if ($null -eq $first) { $first=$tree }
        }
    }
    if ($null -ne $ExpectedOriginal) {
        throw 'DESKTOP_EXTERNAL_CHILD_BUSY:An external child remained active before restart.'
    }
    throw 'DESKTOP_EXTERNAL_CHILD_BUSY:An external child still exists. No switch was attempted.'
}

function Test-QuotaTriggersSwitch {
    param(
        [Parameter(Mandatory = $true)][int]$RemainingPercent,
        [int]$ThresholdPercent = 10,
        [ValidateSet('LessThan', 'LessThanOrEqual')]
        [string]$Operator = 'LessThan'
    )
    if ($ThresholdPercent -lt 1 -or $ThresholdPercent -gt 99) {
        throw "QUOTA_THRESHOLD_OUT_OF_RANGE:ThresholdPercent ($ThresholdPercent) must be between 1 and 99."
    }
    if ($Operator -ceq 'LessThanOrEqual') {
        return ($RemainingPercent -le $ThresholdPercent)
    }
    return ($RemainingPercent -lt $ThresholdPercent)
}

function Parse-FiveHourQuotaPercent {
    param([AllowNull()][string]$Label)

    if ([string]::IsNullOrWhiteSpace($Label)) {
        throw 'QUOTA_PARSE_ERROR:Active quota label is empty.'
    }
    $hoursWord     = -join @([char]0x5C0F, [char]0x65F6)
    $exhaustedWord = -join @([char]0x5DF2, [char]0x7528, [char]0x5B8C)
    $remainWord    = -join @([char]0x5269, [char]0x4F59)

    $patExhausted = '5\s*' + [regex]::Escape($hoursWord) + [regex]::Escape($exhaustedWord)
    $patRemain    = '5\s*' + [regex]::Escape($hoursWord) + [regex]::Escape($remainWord) + '\s*(\d+)%'

    if ($Label -match $patExhausted) {
        return 0
    }
    if ($Label -match $patRemain) {
        $pct = [int]$Matches[1]
        if ($pct -lt 0 -or $pct -gt 100) {
            throw "QUOTA_PARSE_ERROR:Parsed five-hour quota ($pct) is out of 0..100 range."
        }
        return $pct
    }
    throw 'QUOTA_PARSE_ERROR:Cannot parse five-hour remaining quota from active card label.'
}

function Read-AutoSwitchLatchFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ IsLocked = $false; Status = 'CLEAR'; ReasonCode = ''; Detail = ''; TimestampUtc = '' }
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return [pscustomobject]@{ IsLocked = $true; Status = 'CORRUPT_LATCH'; ReasonCode = 'CORRUPT_LATCH'; Detail = 'Latch file exists but is empty.'; TimestampUtc = '' }
        }
        $obj = $raw | ConvertFrom-Json
        $st = if ($null -ne $obj.PSObject.Properties['Status']) { [string]$obj.Status } else { 'UNKNOWN' }
        return [pscustomobject]@{
            IsLocked     = $true
            Status       = $st
            ReasonCode   = if ($null -ne $obj.PSObject.Properties['ReasonCode']) { [string]$obj.ReasonCode } else { $st }
            Detail       = if ($null -ne $obj.PSObject.Properties['Detail']) { [string]$obj.Detail } else { '' }
            TimestampUtc = if ($null -ne $obj.PSObject.Properties['TimestampUtc']) { [string]$obj.TimestampUtc } else { '' }
        }
    } catch {
        return [pscustomobject]@{ IsLocked = $true; Status = 'CORRUPT_LATCH'; ReasonCode = 'CORRUPT_LATCH'; Detail = $_.Exception.Message; TimestampUtc = '' }
    }
}

function Write-AutoSwitchLatchFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Status,
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [string]$Detail = '',
        [string]$ActiveCardName = '',
        [string]$TargetCardName = '',
        [string]$TargetAccountHash = ''
    )

    # Never write raw emails or credentials to disk
    $payload = [ordered]@{
        Status            = $Status
        ReasonCode        = $ReasonCode
        Detail            = $ReasonCode
        TargetAccountHash = $TargetAccountHash
        TimestampUtc      = (Get-Date).ToUniversalTime().ToString('o')
    }
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not (Test-Path -LiteralPath $dir))) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    $json = ($payload | ConvertTo-Json -Depth 4)
    Write-CcAtomicText $Path $json
}

function Clear-AutoSwitchLatchFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Force
    }
}

function Test-CcPredatesParent($ChildCreated,$ParentCreated) {
    # ParentProcessId survives the parent's exit. A later owner of that PID is
    # unrelated. Do not discard an ambiguous edge or a missing creation time.
    if ($ChildCreated -isnot [datetime] -or $ParentCreated -isnot [datetime]) { return $false }
    $childUtc = $ChildCreated.ToUniversalTime()
    $parentUtc = $ParentCreated.ToUniversalTime()
    return ($childUtc -gt [datetime]::MinValue -and ($parentUtc - $childUtc).Ticks -ge 10000L)
}

function Get-CcLiveMemberEvidence([int]$MemberId) {
    $handleOwner = $null
    try {
        $handleOwner = [Diagnostics.Process]::GetProcessById($MemberId)
        [void]$handleOwner.Handle
        $evidence = [pscustomobject]@{
            ProcessId = $handleOwner.Id
            CreatedUtc = $handleOwner.StartTime.ToUniversalTime()
            SessionId = $handleOwner.SessionId
            Path = [string]$handleOwner.Path
        }
        if (!$handleOwner.HasExited) { return $evidence }
    } catch {
        # A disappearing or inaccessible image requires another full snapshot.
    } finally {
        if ($null -ne $handleOwner) { $handleOwner.Dispose() }
    }
}

function Resolve-CcMissingMemberPath($Member,[int]$SessionId,[scriptblock]$ReadEvidence) {
    # This is only a second source for a missing CIM path. The caller still
    # applies the path allowlist and pins the live process again before close.
    $memberId = [int]$Member.ProcessId
    if ($memberId -le 0 -or $memberId -eq $PID -or $null -eq $ReadEvidence -or
        !$Member.PSObject.Properties['SessionId'] -or $null -eq $Member.SessionId -or
        [int]$Member.SessionId -ne $SessionId -or $Member.CreationDate -isnot [datetime]) { return '' }
    try {
        $probe = & $ReadEvidence $memberId
        if ($null -eq $probe -or $probe -is [array] -or $probe.ProcessId -ne $memberId -or
            $probe.SessionId -ne $SessionId -or $probe.CreatedUtc -isnot [datetime] -or
            !(Test-CcExactCimTimestampMatch $probe.CreatedUtc $Member.CreationDate)) { return '' }
        $image = [string]$probe.Path
        if (!$image -or [IO.Path]::GetFileName($image) -ine [string]$Member.Name) { return '' }
        if ([string]::IsNullOrWhiteSpace([string]$Member.CommandLine) -and
            !(Test-CcSystemConsoleHostPath $image)) { return '' }
        return $image
    } catch { return '' }
}

function Resolve-CodexDesktopTargetTree {
    param(
        [AllowEmptyCollection()][object[]]$AllProcesses = @(),
        [Parameter(Mandatory = $true)][string]$ExpectedInstallLocation,
        [Parameter(Mandatory = $true)][string]$ExpectedAumid,
        [AllowNull()][scriptblock]$ReadMemberEvidence = $null
    )

    if ([string]::IsNullOrWhiteSpace($ExpectedInstallLocation) -or [string]::IsNullOrWhiteSpace($ExpectedAumid)) {
        throw 'CODEX_PACKAGE_UNAVAILABLE:Missing OpenAI.Codex InstallLocation or AUMID.'
    }

    $expectedExe = Join-Path (Join-Path $ExpectedInstallLocation 'app') 'ChatGPT.exe'
    $byPid = @{}
    $thisSession = [Diagnostics.Process]::GetCurrentProcess().SessionId
    foreach ($p in @($AllProcesses)) {
        if ($null -eq $p) { continue }
        $byPid[[int]$p.ProcessId] = $p
    }

    # 1. Identify strictly protected non-target processes (VS Code extension, Skydive & its descendants,
    #    Windows sandbox service, Chrome native host)
    $protectedSet = New-Object 'System.Collections.Generic.HashSet[int]'
    $skydiveRoots = New-Object 'System.Collections.Generic.Queue[int]'

    foreach ($p in @($AllProcesses)) {
        if ($null -eq $p) { continue }
        $pidVal = [int]$p.ProcessId
        $name   = [string]$p.Name
        $exe    = [string]$p.ExecutablePath
        $cmd    = [string]$p.CommandLine

        if ($name -ieq 'codex-windows-sandbox-service.exe') {
            [void]$protectedSet.Add($pidVal)
        } elseif ($exe -match '\\\.vscode\\extensions\\') {
            [void]$protectedSet.Add($pidVal)
        } elseif ($name -ieq 'extension-host.exe' -or $cmd -match 'codex-chrome-native-host') {
            [void]$protectedSet.Add($pidVal)
        } elseif ($name -ieq 'Skydive.exe') {
            if ($protectedSet.Add($pidVal)) {
                $skydiveRoots.Enqueue($pidVal)
            }
        }
    }

    # Include all descendants of Skydive.exe in protectedSet
    while ($skydiveRoots.Count -gt 0) {
        $curSky = $skydiveRoots.Dequeue()
        foreach ($p in @($AllProcesses)) {
            if ($null -eq $p) { continue }
            if ([int]$p.ParentProcessId -eq $curSky -and $protectedSet.Add([int]$p.ProcessId)) {
                $skydiveRoots.Enqueue([int]$p.ProcessId)
            }
        }
    }

    # 2. Identify root OpenAI.Codex desktop browser process(es): exact exe path AND no '--type=' argument
    $roots = New-Object 'System.Collections.Generic.List[object]'
    foreach ($p in @($AllProcesses)) {
        if ($null -eq $p) { continue }
        if ($p.Name -ieq 'ChatGPT.exe' -and [string]::IsNullOrWhiteSpace([string]$p.ExecutablePath) -and
            $p.PSObject.Properties['SessionId'] -and $p.SessionId -eq $thisSession -and
            [string]$p.CommandLine -notmatch '--type=') {
            throw 'DESKTOP_ROOT_PATH_UNAVAILABLE:Cannot exclude an unidentified desktop root.'
        }
        if ([string]$p.ExecutablePath -ieq $expectedExe -and [string]::IsNullOrWhiteSpace([string]$p.CommandLine)) { throw 'DESKTOP_COMMAND_UNAVAILABLE' }
        if ([string]$p.ExecutablePath -ieq $expectedExe -and ([string]$p.CommandLine -notmatch '--type=')) {
            $roots.Add($p)
        }
    }
    $rootArr = $roots.ToArray()

    if ($rootArr.Count -gt 1) {
        throw "AMBIGUOUS_CODEX_DESKTOP_ROOTS:Expected 0 or 1 OpenAI.Codex desktop root process (found $($rootArr.Count))."
    }

    $protectedArr = @($protectedSet | Sort-Object)

    if ($rootArr.Count -eq 0) {
        return [pscustomobject]@{
            DesktopRunning = $false
            RootPid        = 0
            ExpectedExe    = $expectedExe
            Aumid          = $ExpectedAumid
            TreePids       = @()
            ProtectedPids  = $protectedArr
        }
    }

    $rootPid = [int]$rootArr[0].ProcessId
    $treeSet = New-Object 'System.Collections.Generic.HashSet[int]'
    $queue   = New-Object 'System.Collections.Generic.Queue[int]'
    [void]$treeSet.Add($rootPid)
    $queue.Enqueue($rootPid)

    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        foreach ($p in @($AllProcesses)) {
            if ($null -eq $p) { continue }
            if ([int]$p.ParentProcessId -ne $cur) { continue }
            $parent = $byPid[$cur]
            if ($parent.PSObject.Properties['CreationDate'] -and $p.PSObject.Properties['CreationDate'] -and
                (Test-CcPredatesParent $p.CreationDate $parent.CreationDate)) { continue }
            if ($treeSet.Add([int]$p.ProcessId)) { $queue.Enqueue([int]$p.ProcessId) }
        }
    }

    foreach ($pp in $protectedArr) {
        if ($treeSet.Contains($pp)) {
            throw "PROTECTED_PROCESS_OVERLAP:Protected PID $pp appeared inside Codex desktop target tree; refusing to terminate."
        }
    }

    $treeCreatedMap = @{}
    $treePaths = @{}
    foreach ($p in @($AllProcesses)) {
        if ($null -eq $p) { continue }
        $pidInt = [int]$p.ProcessId
        if ($treeSet.Contains($pidInt) -and $p.PSObject.Properties['CreationDate'] -and $p.CreationDate) {
            $treeCreatedMap[$pidInt] = ([datetime]$p.CreationDate).ToUniversalTime()
            $image = [string]$p.ExecutablePath
            if ($pidInt -ne $rootPid -and [string]::IsNullOrWhiteSpace($image) -and $null -ne $ReadMemberEvidence) {
                $image = Resolve-CcMissingMemberPath $p $thisSession $ReadMemberEvidence
            }
            $treePaths[$pidInt] = $image
        }
    }

    return [pscustomobject]@{
        CreatedUtc        = if ($rootArr[0].PSObject.Properties['CreationDate'] -and $rootArr[0].CreationDate) { ([datetime]$rootArr[0].CreationDate).ToUniversalTime() } else { $null }
        DesktopRunning    = $true
        RootPid           = $rootPid
        ExpectedExe       = $expectedExe
        Aumid             = $ExpectedAumid
        TreePids          = @($treeSet | Sort-Object)
        TreeCreatedUtcMap = $treeCreatedMap
        TreePaths         = $treePaths
        ProtectedPids     = $protectedArr
    }
}

function New-PipelineResult {
    param(
        [Parameter(Mandatory = $true)][string]$Status,
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [Parameter(Mandatory = $true)][string]$Detail,
        [string]$ActiveCardName = '',
        [string]$TargetCardName = '',
        [string]$TargetCardCodePoints = '',
        [string]$ActiveAccountHash = '',
        [string]$TargetAccountHash = '',
        $ActiveRemaining = $null,
        $CandidateRemaining = $null,
        [string]$CandidateReset = '',
        $CandidateMinutes = $null,
        [int]$CodexOldRootPid = 0,
        [int]$CodexOldTreeCount = 0,
        [int]$CodexNewRootPid = 0,
        [string]$CodexAumid = '',
        [bool]$SwitchInvoked = $false,
        [bool]$PostSwitchUiVerified = $false,
        [bool]$RestartInvoked = $false,
        [bool]$RestartVerified = $false,
        [bool]$SessionContinuationVerified = $false,
        [int]$DetectedUnfinishedTaskCount = 0,
        [string]$DetectedUnfinishedThreadIds = '',
        [string]$ContinuationStatus = 'NOT_RUN',
        [int]$ResumedTaskCount = 0,
        [int]$ExternalTaskCount = 0,
        [int]$SkippedTaskCount = 0,
        [int]$UnverifiedTaskCount = 0,
        [bool]$LatchActive = $false
    )

    return [pscustomobject]@{
        Status                      = $Status
        ReasonCode                  = $ReasonCode
        Detail                      = $Detail
        ActiveCardName              = $ActiveCardName
        TargetCardName              = $TargetCardName
        TargetCardCodePoints        = $TargetCardCodePoints
        ActiveAccountSha256Prefix   = $ActiveAccountHash
        TargetAccountSha256Prefix   = $TargetAccountHash
        ActiveFiveHourRemaining     = $ActiveRemaining
        CandidateRemaining          = $CandidateRemaining
        CandidateReset              = $CandidateReset
        CandidateMinutes            = $CandidateMinutes
        CodexOldRootPid             = $CodexOldRootPid
        CodexOldTreeCount           = $CodexOldTreeCount
        CodexNewRootPid             = $CodexNewRootPid
        CodexAumid                  = $CodexAumid
        SwitchInvoked               = $SwitchInvoked
        PostSwitchUiVerified        = $PostSwitchUiVerified
        RestartInvoked              = $RestartInvoked
        RestartVerified             = $RestartVerified
        DetectedUnfinishedTaskCount = $DetectedUnfinishedTaskCount
        DetectedUnfinishedThreadIds = $DetectedUnfinishedThreadIds
        ContinuationStatus          = $ContinuationStatus
        ResumedTaskCount            = $ResumedTaskCount
        ExternalTaskCount           = $ExternalTaskCount
        SkippedTaskCount            = $SkippedTaskCount
        UnverifiedTaskCount         = $UnverifiedTaskCount
        SessionContinuationVerified = $SessionContinuationVerified
        LatchActive                 = $LatchActive
    }
}

function Invoke-AutoSwitchAndRestartCore {
    param(
        [switch]$Apply,
        [switch]$UnattendedAutoSwitch,
        [switch]$ForceCheck,
        [int]$QuotaThresholdPercent = 10,
        [ValidateSet('LessThan', 'LessThanOrEqual')]
        [string]$QuotaThresholdOperator = 'LessThan',
        [string]$TriggerEventKey = '',
        [switch]$AllowMultipleTasks,
        [ValidateRange(1, 5)]
        [int]$MaxTasksToResume = 3,
        [ValidateSet('Block', 'ResumeLatest', 'SwitchOnly')]
        [string]$MultiTaskPolicy = 'Block',
        [ValidateRange(30,3600)][int]$WatcherCooldownSeconds = 180,
        [switch]$BypassQuotaGateOnRecentUsageLimit,
        [switch]$SkipRestart,
        [switch]$AutoContinueTasks,
        [string]$ContinuationMode = 'DesktopUiResume',
        [string]$ConfirmTargetCard = '',
        [int]$ConfirmTimeoutSec = 120,
        [int]$MaxPreSwitchAgeSec = 120,
        [Parameter(Mandatory = $true)][string]$LatchFilePath,
        [Parameter(Mandatory = $true)][scriptblock]$ClockProvider,
        [Parameter(Mandatory = $true)][scriptblock]$ActiveQuotaProvider,
        [Parameter(Mandatory = $true)][scriptblock]$CandidateMapProvider,
        [Parameter(Mandatory = $true)][scriptblock]$CodexTreeProvider,
        [Parameter(Mandatory = $true)][scriptblock]$ConfirmProvider,
        [Parameter(Mandatory = $true)][scriptblock]$PreSwitchVerifyProvider,
        [Parameter(Mandatory = $true)][scriptblock]$SwitchInvokeProvider,
        [Parameter(Mandatory = $true)][scriptblock]$PostSwitchVerifyProvider,
        [Parameter(Mandatory = $true)][scriptblock]$CodexRestartProvider,
        [AllowNull()][scriptblock]$PreRestartTaskProvider = $null,
        [AllowNull()][scriptblock]$ContinuationCheckProvider = $null,
        [AllowNull()][scriptblock]$TaskContinuationProvider = $null
    )

    # 0. Check persistent lockout latch first (fail closed!)
    $latch = Read-AutoSwitchLatchFile -Path $LatchFilePath
    if ($latch.IsLocked) {
        return New-PipelineResult -Status 'BLOCKED' -ReasonCode 'LATCHED_REQUIRES_MANUAL_CLEAR' `
            -Detail ("Persistent safety latch is active (status=$($latch.Status), reason=$($latch.ReasonCode), detail=$($latch.Detail)). Inspect real state and pass -ClearLatch before retrying.") `
            -LatchActive $true
    }
    if ($ContinuationMode -cnotin @('DesktopUiResume','ExecResume') -or $QuotaThresholdOperator -cnotin @('LessThan','LessThanOrEqual') -or
        $MultiTaskPolicy -cnotin @('Block','ResumeLatest','SwitchOnly')) { throw 'INVALID_MODE_OR_OPERATOR' }
    $guardPath = $LatchFilePath + '.guard'
    $lastSwitch = [datetime]::MinValue
    if (Test-Path -LiteralPath $guardPath) {
        try {
            $lastSwitch = [datetime]::ParseExact([IO.File]::ReadAllText($guardPath),'o',[cultureinfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        } catch { return New-PipelineResult -Status BLOCKED -ReasonCode GUARD_INVALID -Detail 'Invalid switch timestamp.' }
        if ($UnattendedAutoSwitch -and (([datetime](& $ClockProvider)).ToUniversalTime() - $lastSwitch).TotalSeconds -lt $WatcherCooldownSeconds) {
            return New-PipelineResult -Status BLOCKED -ReasonCode COOLDOWN_ACTIVE -Detail 'Shared cooldown active.'
        }
    }
    # 1. Live active 5-hour quota refresh & threshold check (weekly quota NEVER triggers)
    $activeCheck = $null
    try {
        $activeCheck = & $ActiveQuotaProvider
    } catch {
        # Allow only fixed diagnostic codes through the scheduler's redacted summary.
        $reason = Get-CcQuotaFailureCode $_.Exception.Message
        return New-PipelineResult -Status 'FAILED' -ReasonCode $reason -Detail 'Active quota could not be verified. No switch attempted.'
    }

    if (!(Test-CcVerifiedFlag $activeCheck 'FreshRefreshVerified')) {
        return New-PipelineResult -Status 'FAILED' -ReasonCode 'ACTIVE_QUOTA_NOT_FRESH' `
            -Detail 'Could not verify fresh live five-hour quota refresh (cached values are rejected).'
    }

    $quotaAt = ([datetime](& $ClockProvider)).ToUniversalTime()
    if (!$activeCheck.PSObject.Properties['FiveHourRemaining'] -or $activeCheck.FiveHourRemaining -isnot [int]) {
        return New-PipelineResult -Status FAILED -ReasonCode ACTIVE_QUOTA_INVALID -Detail 'Expected one integer percentage.'
    }
    $activePct = $activeCheck.FiveHourRemaining
    if ($activePct -lt 0 -or $activePct -gt 100) {
        return New-PipelineResult -Status 'FAILED' -ReasonCode 'ACTIVE_QUOTA_OUT_OF_RANGE' `
            -Detail "Active five-hour remaining ($activePct) is out of 0..100 range."
    }

    $quotaTriggered = Test-QuotaTriggersSwitch -RemainingPercent $activePct -ThresholdPercent $QuotaThresholdPercent -Operator $QuotaThresholdOperator
    $usageLimitOverrideActive = $false
    $targetKey = $TriggerEventKey
    if ((-not $quotaTriggered) -and (-not $ForceCheck) -and $BypassQuotaGateOnRecentUsageLimit -and $null -ne $PreRestartTaskProvider) {
        try {
            $checkNowUtc = ([datetime](& $ClockProvider)).ToUniversalTime()
            $ulSnap = & $PreRestartTaskProvider
            $ulTasks = if ($null -ne $ulSnap -and $null -ne $ulSnap.PSObject.Properties['UnfinishedTasks']) { @($ulSnap.UnfinishedTasks) } elseif ($null -ne $ulSnap) { @($ulSnap) } else { @() }
            $eligible = @($ulTasks | Where-Object { (Test-CcRecentLimit $_ $activeCheck.ActiveAccountSha256Prefix $checkNowUtc $lastSwitch) -and
                (!$TriggerEventKey -or $TriggerEventKey -ceq (Get-CcLimitEventKey $_.ThreadId $_.UnfinishedTurnId $_.LastEventTimestampUtc)) })
            if ($eligible.Count -eq 1) {
                $limitEvent = $eligible[0].PSObject.Copy()
                $targetKey = Get-CcLimitEventKey $limitEvent.ThreadId $limitEvent.UnfinishedTurnId $limitEvent.LastEventTimestampUtc
                $usageLimitOverrideActive = $true
            }
        } catch {}
    }

    if ((-not $quotaTriggered) -and (-not $ForceCheck) -and (-not $usageLimitOverrideActive)) {
        $opSym = if ($QuotaThresholdOperator -ceq 'LessThanOrEqual') { '<=' } else { '<' }
        return New-PipelineResult -Status 'NO_SWITCH_NEEDED' -ReasonCode 'QUOTA_SUFFICIENT' `
            -Detail "Active five-hour remaining is $activePct% (does not trigger $opSym $QuotaThresholdPercent%); no candidate scan, switch, or restart performed." `
            -ActiveCardName ([string]$activeCheck.ActiveCardName) `
            -ActiveAccountHash ([string]$activeCheck.ActiveAccountSha256Prefix) `
            -ActiveRemaining $activePct
    }

    # 2. Candidate refresh + exact full-account double-snapshot bound-card mapping
    $mapped = $null
    try {
        $mapped = Invoke-CcCandidateLookup -Active $activeCheck -Map $CandidateMapProvider -Recheck $ActiveQuotaProvider
    } catch {
        $mapFailure = if ($_.Exception.Message -cin @('CANDIDATE_RETRY_IDENTITY_CHANGED','CANDIDATE_RETRY_QUOTA_CHANGED')) {
            $_.Exception.Message
        } else { 'CANDIDATE_MAPPING_FAILED' }
        return New-PipelineResult -Status 'FAILED' -ReasonCode $mapFailure -Detail 'No eligible and verified card mapping.' `
            -ActiveCardName ([string]$activeCheck.ActiveCardName) `
            -ActiveAccountHash ([string]$activeCheck.ActiveAccountSha256Prefix) `
            -ActiveRemaining $activePct
    }

    if ($null -eq $mapped -or [string]$mapped.Status -cne 'MAPPED') {
        $rc = if ($null -ne $mapped -and (-not [string]::IsNullOrWhiteSpace([string]$mapped.ReasonCode))) { [string]$mapped.ReasonCode } else { 'CANDIDATE_MAPPING_FAILED' }
        $dt = if ($null -ne $mapped -and (-not [string]::IsNullOrWhiteSpace([string]$mapped.Detail))) { [string]$mapped.Detail } else { 'Candidate mapping did not succeed.' }
        return New-PipelineResult -Status 'FAILED' -ReasonCode $rc -Detail $dt `
            -ActiveCardName ([string]$activeCheck.ActiveCardName) `
            -ActiveAccountHash ([string]$activeCheck.ActiveAccountSha256Prefix) `
            -ActiveRemaining $activePct
    }
    if ($mapped.ActiveAccountSha256Prefix -cne $activeCheck.ActiveAccountSha256Prefix -or
        $mapped.ActiveCardName -cne $activeCheck.ActiveCardName -or
        $mapped.AccountSha256Prefix -ceq $mapped.ActiveAccountSha256Prefix -or
        ($activeCheck.PSObject.Properties['WindowHwnd'] -and
            ($activeCheck.WindowHwnd -ne $mapped.WindowHwnd -or $activeCheck.WindowProcessId -ne $mapped.WindowProcessId))) {
        return New-PipelineResult -Status ABORTED -ReasonCode ACTIVE_IDENTITY_CHANGED -Detail 'Active account changed after quota check.'
    }
    if (!$mapped.PSObject.Properties['CandidateRemaining'] -or $mapped.CandidateRemaining -isnot [int] -or
        $mapped.CandidateRemaining -lt 0 -or $mapped.CandidateRemaining -gt 100) {
        return New-PipelineResult -Status ABORTED -ReasonCode TARGET_QUOTA_INVALID -Detail 'Missing or invalid candidate percentage.'
    }
    if (Test-QuotaTriggersSwitch -RemainingPercent $mapped.CandidateRemaining -ThresholdPercent $QuotaThresholdPercent -Operator $QuotaThresholdOperator) {
        return New-PipelineResult -Status ABORTED -ReasonCode TARGET_QUOTA_LOW -Detail 'Candidate meets the switching threshold.'
    }
    if (!(Test-CcVerifiedFlag $mapped 'ReadyForDirectVisibleSwitch')) {
        return New-PipelineResult -Status 'FAILED' -ReasonCode 'TARGET_CARD_NOT_VISIBLE_OR_DISABLED' `
            -Detail 'Mapped target card is offscreen or its switch button is disabled.' `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes
    }

    # 3. Discover exact Codex desktop process tree (unless -SkipRestart)
    $codexTree = $null
    $oldRootPid = 0
    $oldTreeCount = 0
    $aumid = ''
    if (-not $SkipRestart) {
        try {
            $codexTree = & $CodexTreeProvider
            if ($null -eq $codexTree -or $codexTree -is [array] -or $codexTree.DesktopRunning -isnot [bool]) { throw 'DESKTOP_IDENTITY_CHANGED' }
            $oldRootPid = [int]$codexTree.RootPid
            $oldTreeCount = @($codexTree.TreePids).Count
            $aumid = [string]$codexTree.Aumid
        } catch {
            $msg = $_.Exception.Message
            $rc = 'CODEX_DISCOVERY_FAILED'
            $ci = $msg.IndexOf(':')
            if ($ci -gt 0 -and $msg.Substring(0, $ci) -cmatch '^[A-Z0-9_]+$') {
                $rc = $msg.Substring(0, $ci)
                $msg = $msg.Substring($ci + 1)
            }
            return New-PipelineResult -Status 'FAILED' -ReasonCode $rc -Detail $msg `
                -ActiveCardName ([string]$mapped.ActiveCardName) `
                -TargetCardName ([string]$mapped.CardName) `
                -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
                -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
                -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
                -ActiveRemaining $activePct `
                -CandidateRemaining $mapped.CandidateRemaining `
                -CandidateReset ([string]$mapped.CandidateReset) `
                -CandidateMinutes $mapped.CandidateMinutes
        }
    }

    # Resolve once before confirmation. Never select a substitute on a later scan.
    $preRestartTasks = @()
    $preTaskIdsStr = ''
    $skipContinuation = $false
    $batchChecked = $false
    if ($null -ne $PreRestartTaskProvider -or $AutoContinueTasks) {
        try {
            $allTasks = @(Read-CcTaskSnapshot $PreRestartTaskProvider $targetKey)
            $selected = $allTasks
            if ($AutoContinueTasks) {
                $allowMultiDesktop = $AllowMultipleTasks -and ($ContinuationMode -ceq 'DesktopUiResume')
                if ($targetKey) {
                    if ($targetKey -cmatch '^QT\.' -and (-not $usageLimitOverrideActive) -and $allTasks.Count -eq 0) {
                        $selected = @()
                    } else {
                        $matchedKey = @($allTasks | Where-Object {
                            Test-CcTaskEvent $_ $targetKey $quotaAt $lastSwitch $activeCheck.ActiveAccountSha256Prefix
                        })
                        if ($matchedKey.Count -ne 1) {
                            return New-PipelineResult -Status BLOCKED -ReasonCode TRIGGER_TARGET_UNPROVEN -Detail 'No unique original event target.'
                        }
                        $selected = $matchedKey
                        if ($allowMultiDesktop -and $allTasks.Count -gt 1) {
                            $selected = @(Select-CcDesktopBatch $allTasks $matchedKey[0] $activeCheck.ActiveAccountSha256Prefix $quotaAt $lastSwitch $MaxTasksToResume)
                            $batchChecked=$true
                        }
                    }
                } elseif ($MultiTaskPolicy -ceq 'ResumeLatest' -and $allTasks.Count -gt 0) {
                    # Older running watchers have no source binding for threshold notifications.
                    return New-PipelineResult -Status BLOCKED -ReasonCode TRIGGER_IDENTITY_REQUIRED -Detail 'Legacy caller did not bind the event. No latest-task fallback.'
                } elseif ($allowMultiDesktop -and $MultiTaskPolicy -cne 'SwitchOnly' -and ($allTasks.Count -gt 1 -or
                    ($allTasks.Count -eq 1 -and $allTasks[0].State -ceq 'FAILED_USAGE_LIMIT'))) {
                    $selected = @(Select-CcDesktopBatch $allTasks $null $activeCheck.ActiveAccountSha256Prefix $quotaAt $lastSwitch $MaxTasksToResume)
                    $batchChecked=$true
                } elseif ($allTasks.Count -gt 1 -and (!$AllowMultipleTasks -or $UnattendedAutoSwitch)) {
                    if ($MultiTaskPolicy -ceq 'SwitchOnly') { $skipContinuation = $true; $selected = @() }
                    else {
                        return New-PipelineResult -Status BLOCKED -ReasonCode MULTIPLE_UNFINISHED_TASKS_AMBIGUOUS -Detail 'No unique task. No automatic selection.'
                    }
                }
                $preRestartTasks = @($selected | ForEach-Object { Copy-CcTaskPin $_ })
                if (@($preRestartTasks | ForEach-Object { $_.ThreadId } | Sort-Object -Unique).Count -ne $preRestartTasks.Count) { throw 'DUPLICATE_TASK' }
                if (!$SkipRestart -and $ContinuationMode -ceq 'ExecResume' -and $preRestartTasks.Count -gt 1) {
                    return New-PipelineResult -Status BLOCKED -ReasonCode CLI_REQUIRES_ONE_TARGET -Detail 'CLI continuation requires a single target.'
                }
            } else {
                $preRestartTasks = @($selected)
            }
            if (!$SkipRestart) {
                if ($AutoContinueTasks) {
                    Assert-CcNoOtherWork $preRestartTasks $allTasks
                    Assert-CcContinuationReady $ContinuationCheckProvider $preRestartTasks
                } else {
                    Assert-CcNoOtherWork @() $allTasks
                    Assert-CcContinuationReady $ContinuationCheckProvider @()
                }
            }
            $preTaskIdsStr = (@($preRestartTasks | ForEach-Object { [string]$_.ThreadId }) -join ',')
        } catch {
            if ($AutoContinueTasks -or !$SkipRestart) {
                $reason = Get-CcSafeTaskCode $_.Exception.Message 'TASK_SCAN_FAILED'
                return New-PipelineResult -Status BLOCKED -ReasonCode $reason -Detail 'Task snapshot could not verify the original turn.'
            }
        }
    }
    # 4. Safe Dry-Run exit when -Apply is NOT set
    if (-not $Apply) {
        return New-PipelineResult -Status 'DRY_RUN_READY' -ReasonCode 'OK' `
            -Detail 'Dry-run complete: active quota, candidate mapping, switch readiness, Codex desktop tree, and unfinished task scan verified. Pass -Apply to execute with confirmation.' `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexAumid $aumid `
            -DetectedUnfinishedTaskCount $preRestartTasks.Count `
            -DetectedUnfinishedThreadIds $preTaskIdsStr `
            -ContinuationStatus 'DRY_RUN_DETECTED'
    }

    # 5. Per-action confirmation (or explicit -UnattendedAutoSwitch for zero-human hands-free mode)
    $proposedAt = [datetime](& $ClockProvider)
    $confirmedAt = $proposedAt

    if ($UnattendedAutoSwitch) {
        # Explicit opt-in hands-free mode: still strictly subject to <10% gate, double-snapshot mapping,
        # Snapshot 3 pre-switch drift check, persistent latch, post-switch UI verify, and scoped restart.
        if (-not [string]::IsNullOrWhiteSpace($ConfirmTargetCard) -and ($ConfirmTargetCard -cne [string]$mapped.CardName)) {
            return New-PipelineResult -Status 'ABORTED' -ReasonCode 'CONFIRMED_TARGET_MISMATCH' `
                -Detail 'Supplied -ConfirmTargetCard does not strictly match live mapped full card name.' `
                -ActiveCardName ([string]$mapped.ActiveCardName) `
                -TargetCardName ([string]$mapped.CardName) `
                -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
                -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
                -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
                -ActiveRemaining $activePct `
                -CandidateRemaining $mapped.CandidateRemaining `
                -CandidateReset ([string]$mapped.CandidateReset) `
                -CandidateMinutes $mapped.CandidateMinutes `
                -CodexOldRootPid $oldRootPid `
                -CodexOldTreeCount $oldTreeCount `
                -CodexAumid $aumid
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($ConfirmTargetCard)) {
        if ($ConfirmTargetCard -cne [string]$mapped.CardName) {
            return New-PipelineResult -Status 'ABORTED' -ReasonCode 'CONFIRMED_TARGET_MISMATCH' `
                -Detail 'Supplied -ConfirmTargetCard does not strictly match live mapped full card name (full-width/half-width sensitive).' `
                -ActiveCardName ([string]$mapped.ActiveCardName) `
                -TargetCardName ([string]$mapped.CardName) `
                -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
                -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
                -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
                -ActiveRemaining $activePct `
                -CandidateRemaining $mapped.CandidateRemaining `
                -CandidateReset ([string]$mapped.CandidateReset) `
                -CandidateMinutes $mapped.CandidateMinutes `
                -CodexOldRootPid $oldRootPid `
                -CodexOldTreeCount $oldTreeCount `
                -CodexAumid $aumid
        }
    } else {
        $proposal = [pscustomobject]@{
            ActiveCardName            = [string]$mapped.ActiveCardName
            TargetCardName            = [string]$mapped.CardName
            TargetCardCodePoints      = [string]$mapped.CardNameCodePoints
            ActiveFiveHourRemaining   = $activePct
            CandidateRemaining        = $mapped.CandidateRemaining
            CandidateReset            = [string]$mapped.CandidateReset
            WillRestartCodexDesktop   = (-not $SkipRestart) -and ($null -ne $codexTree) -and [bool]$codexTree.DesktopRunning
            CodexOldRootPid           = $oldRootPid
            CodexOldTreeCount         = $oldTreeCount
            CodexAumid                = $aumid
            ProposedAtUtc             = $proposedAt
            ExpiresAtUtc              = $proposedAt.AddSeconds($ConfirmTimeoutSec)
        }
        $confirmRes = & $ConfirmProvider $proposal
        $confirmedAt = [datetime](& $ClockProvider)
        if (!(Test-CcVerifiedFlag $confirmRes 'Approved') -or
            $confirmedAt -lt $proposedAt -or $confirmedAt -gt $proposal.ExpiresAtUtc) {
            return New-PipelineResult -Status 'ABORTED' -ReasonCode 'CONFIRMATION_REJECTED_OR_EXPIRED' `
                -Detail 'User did not approve the exact switch/restart proposal within the confirmation window.' `
                -ActiveCardName ([string]$mapped.ActiveCardName) `
                -TargetCardName ([string]$mapped.CardName) `
                -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
                -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
                -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
                -ActiveRemaining $activePct `
                -CandidateRemaining $mapped.CandidateRemaining `
                -CandidateReset ([string]$mapped.CandidateReset) `
                -CandidateMinutes $mapped.CandidateMinutes `
                -CodexOldRootPid $oldRootPid `
                -CodexOldTreeCount $oldTreeCount `
                -CodexAumid $aumid
        }
    }

    # Confirmation and task scans can take seconds. Check the original Desktop
    # again before the final UI/task snapshots and before writing any switch latch.
    if (!$SkipRestart) {
        try {
            $freshDesktop = & $CodexTreeProvider
            if ($null -eq $freshDesktop -or $freshDesktop -is [array] -or $freshDesktop.DesktopRunning -isnot [bool] -or
                $freshDesktop.DesktopRunning -ne $codexTree.DesktopRunning) {
                throw 'DESKTOP_IDENTITY_CHANGED'
            }
            if ($codexTree.DesktopRunning) { Assert-CcOriginalDesktop $codexTree $freshDesktop }
        } catch {
            $reason = $_.Exception.Message.Split(':')[0]
            if ($reason -cnotin @('DESKTOP_IDENTITY_CHANGED','DESKTOP_EXTERNAL_CHILD_BUSY',
                'DESKTOP_CHILD_PATH_UNAVAILABLE','DESKTOP_MEMBER_PATH_INVALID','MISSING_PROCESS_IDENTITY',
                'DESKTOP_ROOT_PATH_UNAVAILABLE','PROTECTED_PROCESS_OVERLAP','AMBIGUOUS_CODEX_DESKTOP_ROOTS')) {
                $reason = 'DESKTOP_RECHECK_FAILED'
            }
            return New-PipelineResult -Status 'ABORTED' -ReasonCode $reason -Detail 'Desktop recheck failed before switch.'
        }
    }

    # 6. Immediate Pre-Switch Drift Check (Snapshot 3 + confirmation age check)
    $preSwitchNow = [datetime](& $ClockProvider)
    if ($preSwitchNow -lt $confirmedAt -or ($preSwitchNow - $confirmedAt).TotalSeconds -gt $MaxPreSwitchAgeSec) {
        return New-PipelineResult -Status 'ABORTED' -ReasonCode 'CONFIRMATION_EXPIRED_BEFORE_SWITCH' `
            -Detail 'Clock regression or confirmation exceeded max pre-switch age.' `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexAumid $aumid
    }

    $preVerify = $null
    try {
        $preVerify = & $PreSwitchVerifyProvider $mapped
    } catch {
        return New-PipelineResult -Status 'ABORTED' -ReasonCode 'PRE_SWITCH_STATE_DRIFT' -Detail $_.Exception.Message `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexAumid $aumid
    }

    if (!(Test-CcVerifiedFlag $preVerify 'StillValid')) {
        $dt = if ($null -ne $preVerify -and (-not [string]::IsNullOrWhiteSpace([string]$preVerify.Detail))) { [string]$preVerify.Detail } else { 'UI state drifted before switch Invoke.' }
        return New-PipelineResult -Status 'ABORTED' -ReasonCode 'PRE_SWITCH_STATE_DRIFT' -Detail $dt `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexAumid $aumid
    }
    if ($AutoContinueTasks -or $usageLimitOverrideActive -or (!$SkipRestart -and $null -ne $PreRestartTaskProvider)) {
        try {
            $currentTasks = @(Read-CcTaskSnapshot $PreRestartTaskProvider $targetKey)
            if ($AutoContinueTasks) {
                $preRestartTasks = @(Confirm-CcTaskPins -Pins $preRestartTasks -Current $currentTasks -SkipContinuation $skipContinuation -ExpectedAccount $activeCheck.ActiveAccountSha256Prefix)
                if (!$SkipRestart) {
                    if ($batchChecked) {
                        Assert-CcBatchEligibility $preRestartTasks ([bool]$targetKey) $activeCheck.ActiveAccountSha256Prefix ([datetime](& $ClockProvider)) $lastSwitch
                    }
                    Assert-CcContinuationReady $ContinuationCheckProvider $preRestartTasks
                }
            } elseif (!$SkipRestart) {
                Assert-CcNoOtherWork @() $currentTasks
                Assert-CcContinuationReady $ContinuationCheckProvider @()
            }
            if ($targetKey -and ($preRestartTasks.Count -gt 0 -or $usageLimitOverrideActive)) {
                $checkTime = ([datetime](& $ClockProvider)).ToUniversalTime()
                $matching = @($currentTasks | Where-Object {
                    Test-CcTaskEvent $_ $targetKey $checkTime $lastSwitch $activeCheck.ActiveAccountSha256Prefix
                })
                if ($matching.Count -ne 1 -or ($usageLimitOverrideActive -and
                    !(Test-CcRecentLimit $matching[0] $activeCheck.ActiveAccountSha256Prefix $checkTime $lastSwitch))) { throw 'TRIGGER_TARGET_CHANGED' }
            }
        } catch {
            $why = Get-CcSafeTaskCode $_.Exception.Message 'TASK_TARGET_CHANGED'
            return New-PipelineResult -Status ABORTED -ReasonCode $why -Detail 'Continuation preflight changed before switch.'
        }
    }
    $beforeInvoke = ([datetime](& $ClockProvider)).ToUniversalTime()
    if ($beforeInvoke -lt $quotaAt -or ($beforeInvoke - $quotaAt).TotalSeconds -gt $MaxPreSwitchAgeSec -or
        ($usageLimitOverrideActive -and !(Test-CcRecentLimit $limitEvent $activeCheck.ActiveAccountSha256Prefix $beforeInvoke $lastSwitch))) {
        return New-PipelineResult -Status ABORTED -ReasonCode QUOTA_EVIDENCE_EXPIRED -Detail 'Refresh required.'
    }
    # 7. Write persistent IN_PROGRESS latch BEFORE single switch Invoke (NO retry on failure/uncertainty!)
    Write-AutoSwitchLatchFile -Path $LatchFilePath -Status 'SWITCH_IN_PROGRESS' -ReasonCode 'SWITCH_IN_PROGRESS' `
        -Detail 'Invoking single card switch.' `
        -ActiveCardName ([string]$mapped.ActiveCardName) `
        -TargetCardName ([string]$mapped.CardName) `
        -TargetAccountHash ([string]$mapped.AccountSha256Prefix)
    Write-CcAtomicText $guardPath $beforeInvoke.ToString('o')
    $switchInvoked = $true
    try {
        $swRes = & $SwitchInvokeProvider $mapped
        if (!(Test-CcVerifiedFlag $swRes 'InvokedOk')) {
            $errDetail = if ($null -ne $swRes -and (-not [string]::IsNullOrWhiteSpace([string]$swRes.Detail))) { [string]$swRes.Detail } else { 'Switch invoke returned failure or uncertain status.' }
            Write-AutoSwitchLatchFile -Path $LatchFilePath -Status 'LOCKED_UNKNOWN_STATE' -ReasonCode 'LOCKED_SWITCH_UNCERTAIN' `
                -Detail $errDetail `
                -ActiveCardName ([string]$mapped.ActiveCardName) `
                -TargetCardName ([string]$mapped.CardName) `
                -TargetAccountHash ([string]$mapped.AccountSha256Prefix)
            return New-PipelineResult -Status 'UNKNOWN_LOCKED' -ReasonCode 'LOCKED_SWITCH_UNCERTAIN' `
                -Detail ($errDetail + ' Automatic retry and Codex restart are forbidden until manual inspection and -ClearLatch.') `
                -ActiveCardName ([string]$mapped.ActiveCardName) `
                -TargetCardName ([string]$mapped.CardName) `
                -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
                -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
                -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
                -ActiveRemaining $activePct `
                -CandidateRemaining $mapped.CandidateRemaining `
                -CandidateReset ([string]$mapped.CandidateReset) `
                -CandidateMinutes $mapped.CandidateMinutes `
                -CodexOldRootPid $oldRootPid `
                -CodexOldTreeCount $oldTreeCount `
                -CodexAumid $aumid `
                -SwitchInvoked $true -PostSwitchUiVerified $false -RestartInvoked $false -RestartVerified $false -LatchActive $true
        }
    } catch {
        $errDetail = $_.Exception.Message
        Write-AutoSwitchLatchFile -Path $LatchFilePath -Status 'LOCKED_UNKNOWN_STATE' -ReasonCode 'LOCKED_SWITCH_UNCERTAIN' `
            -Detail $errDetail `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix)
        return New-PipelineResult -Status 'UNKNOWN_LOCKED' -ReasonCode 'LOCKED_SWITCH_UNCERTAIN' `
            -Detail ($errDetail + ' Automatic retry and Codex restart are forbidden until manual inspection and -ClearLatch.') `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexAumid $aumid `
            -SwitchInvoked $true -PostSwitchUiVerified $false -RestartInvoked $false -RestartVerified $false -LatchActive $true
    }

    # 8. Post-Switch Read-Only UI Verification (MUST pass before Codex restart!)
    $postVerified = $false
    $postDetail = ''
    try {
        $postRes = & $PostSwitchVerifyProvider $mapped
        $postVerified = Test-CcVerifiedFlag $postRes 'Verified'
        $postDetail = if ($null -ne $postRes) { [string]$postRes.Detail } else { 'Empty post-switch verification result.' }
    } catch {
        $postVerified = $false
        $postDetail = $_.Exception.Message
    }

    if (-not $postVerified) {
        Write-AutoSwitchLatchFile -Path $LatchFilePath -Status 'LOCKED_UNKNOWN_STATE' -ReasonCode 'LOCKED_POST_SWITCH_UNVERIFIED' `
            -Detail $postDetail `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix)
        return New-PipelineResult -Status 'UNKNOWN_LOCKED' -ReasonCode 'LOCKED_POST_SWITCH_UNVERIFIED' `
            -Detail ($postDetail + ' Codex restart is forbidden until manual inspection and -ClearLatch.') `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexAumid $aumid `
            -SwitchInvoked $true -PostSwitchUiVerified $false -RestartInvoked $false -RestartVerified $false -LatchActive $true
    }

    Write-CcAtomicText $guardPath (([datetime](& $ClockProvider)).ToUniversalTime().ToString('o'))
    # 9. Verified switch with optional restart.
    if ($SkipRestart) {
        Clear-AutoSwitchLatchFile -Path $LatchFilePath
        return New-PipelineResult -Status 'SWITCH_VERIFIED_NO_RESTART' -ReasonCode 'OK' `
            -Detail 'Card switch verified in CC Switch UI; Codex restart skipped per -SkipRestart.' `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -SwitchInvoked $true -PostSwitchUiVerified $true -RestartInvoked $false -RestartVerified $false -LatchActive $false
    }

    if ($null -eq $codexTree -or (-not [bool]$codexTree.DesktopRunning)) {
        Clear-AutoSwitchLatchFile -Path $LatchFilePath
        return New-PipelineResult -Status 'SWITCH_VERIFIED_DESKTOP_NOT_RUNNING' -ReasonCode 'OK' `
            -Detail 'Card switch verified in CC Switch UI; OpenAI.Codex desktop app was not running, so no restart was needed.' `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexAumid $aumid `
            -SwitchInvoked $true -PostSwitchUiVerified $true -RestartInvoked $false -RestartVerified $false -LatchActive $false
    }

    # The card has already switched. On drift preserve the latch and do not close the desktop.
    if ($AutoContinueTasks -or $null -ne $PreRestartTaskProvider) {
        try {
            $currentTasks = @(Read-CcTaskSnapshot $PreRestartTaskProvider $targetKey)
            if ($AutoContinueTasks) {
                $preRestartTasks = @(Confirm-CcTaskPins -Pins $preRestartTasks -Current $currentTasks -SkipContinuation $skipContinuation -ExpectedAccount $activeCheck.ActiveAccountSha256Prefix)
                Assert-CcContinuationReady $ContinuationCheckProvider $preRestartTasks
            } else {
                Assert-CcNoOtherWork @() $currentTasks
                Assert-CcContinuationReady $ContinuationCheckProvider @()
            }
        } catch {
            $why = Get-CcSafeTaskCode $_.Exception.Message 'TASK_TARGET_CHANGED'
            Write-AutoSwitchLatchFile $LatchFilePath 'LOCKED_TASK_SCAN' $why
            return New-PipelineResult -Status UNKNOWN_LOCKED -ReasonCode $why -Detail 'Switch verified. Task or writer changed. Restart stopped.' `
                -SwitchInvoked $true -PostSwitchUiVerified $true -LatchActive $true
        }
    }

    # 10. Targeted Safe Codex Desktop Restart (scoped PID tree + AUMID relaunch)
    Write-AutoSwitchLatchFile -Path $LatchFilePath -Status 'RESTART_IN_PROGRESS' -ReasonCode 'RESTART_IN_PROGRESS' `
        -Detail "Restarting OpenAI.Codex desktop process tree (root=$oldRootPid)." `
        -ActiveCardName ([string]$mapped.ActiveCardName) `
        -TargetCardName ([string]$mapped.CardName) `
        -TargetAccountHash ([string]$mapped.AccountSha256Prefix)

    # ExecResume must complete before relaunch. DesktopUiResume uses live UI identity afterwards.
    $earlyCb = if ($AutoContinueTasks -and $null -ne $TaskContinuationProvider -and $preRestartTasks.Count -gt 0 -and $ContinuationMode -ceq 'ExecResume') { $TaskContinuationProvider } else { $null }
    $restartRes = $null
    try {
        $restartRes = & $CodexRestartProvider $codexTree $preRestartTasks $earlyCb $skipContinuation
    } catch {
        $rErr = $_.Exception.Message
        Write-AutoSwitchLatchFile -Path $LatchFilePath -Status 'LOCKED_RESTART_UNCERTAIN' -ReasonCode 'LOCKED_RESTART_FAILED' `
            -Detail $rErr `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix)
        return New-PipelineResult -Status 'UNKNOWN_LOCKED' -ReasonCode 'LOCKED_RESTART_FAILED' `
            -Detail ($rErr + ' Switch succeeded, but Codex desktop restart failed or is uncertain; inspect and run -ClearLatch.') `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexAumid $aumid `
            -SwitchInvoked $true -PostSwitchUiVerified $true -RestartInvoked $true -RestartVerified $false -LatchActive $true
    }

    if (!(Test-CcVerifiedFlag $restartRes 'RestartVerified') -or !$restartRes.PSObject.Properties['NewRootPid'] -or
        $restartRes.NewRootPid -isnot [int] -or $restartRes.NewRootPid -le 0 -or $restartRes.NewRootPid -eq $oldRootPid) {
        $rCode = 'LOCKED_RESTART_FAILED'
        $rDet  = 'Codex desktop restart could not be verified.'
        if ($null -ne $restartRes -and $restartRes -isnot [array] -and $restartRes.PSObject.Properties['ReasonCode'] -and
            [string]$restartRes.ReasonCode -cmatch '^LOCKED_[A-Z0-9_]{1,64}\z') {
            $rCode = [string]$restartRes.ReasonCode
            if ($restartRes.PSObject.Properties['Detail'] -and $restartRes.Detail) { $rDet = [string]$restartRes.Detail }
        }
        Write-AutoSwitchLatchFile -Path $LatchFilePath -Status 'LOCKED_RESTART_UNCERTAIN' -ReasonCode $rCode `
            -Detail $rDet `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix)
        return New-PipelineResult -Status 'UNKNOWN_LOCKED' -ReasonCode $rCode `
            -Detail ($rDet + ' Inspect Codex desktop state and run -ClearLatch before retrying.') `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexAumid $aumid `
            -SwitchInvoked $true -PostSwitchUiVerified $true -RestartInvoked $true -RestartVerified $false -LatchActive $true
    }

    # Switch + Restart succeeded -> clear switch/restart latch cleanly
    Write-CcAtomicText $guardPath (([datetime](& $ClockProvider)).ToUniversalTime().ToString('o'))
    Clear-AutoSwitchLatchFile -Path $LatchFilePath

    # 11. Stage 3: Post-Restart Unfinished Task Continuation (when -AutoContinueTasks is supplied)
    if ($AutoContinueTasks -and $null -ne $TaskContinuationProvider) {
        $contRes = $null
        $hasEarlyCont = ($null -ne $restartRes) -and ($null -ne $restartRes.PSObject.Properties['EarlyContinuationResult']) -and ($null -ne $restartRes.EarlyContinuationResult)
        if ($hasEarlyCont) {
            $contRes = $restartRes.EarlyContinuationResult
        } elseif ($ContinuationMode -ceq 'ExecResume' -and $preRestartTasks.Count -gt 0) {
            return New-PipelineResult -Status SWITCH_RESTART_OK_CONTINUATION_UNVERIFIED -ReasonCode EXEC_EARLY_RESULT_MISSING -Detail 'No pre-launch result. No retry.'
        } else {
            $restartDoneUtc = [datetime](& $ClockProvider)
            try {
                $launchContext = if ($restartRes.PSObject.Properties['DesktopLaunch']) { $restartRes.DesktopLaunch } else { $null }
                $contRes = & $TaskContinuationProvider $preRestartTasks $restartDoneUtc $launchContext
            } catch {
                return New-PipelineResult -Status 'SWITCH_RESTART_OK_CONTINUATION_UNVERIFIED' -ReasonCode 'CONTINUATION_EXEC_FAILED' `
                    -Detail ("Switch and restart succeeded, but task continuation threw: $($_.Exception.Message)") `
                    -ActiveCardName ([string]$mapped.ActiveCardName) `
                    -TargetCardName ([string]$mapped.CardName) `
                    -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
                    -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
                    -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
                    -ActiveRemaining $activePct `
                    -CandidateRemaining $mapped.CandidateRemaining `
                    -CandidateReset ([string]$mapped.CandidateReset) `
                    -CandidateMinutes $mapped.CandidateMinutes `
                    -CodexOldRootPid $oldRootPid `
                    -CodexOldTreeCount $oldTreeCount `
                    -CodexNewRootPid ([int]$restartRes.NewRootPid) `
                    -CodexAumid $aumid `
                    -SwitchInvoked $true -PostSwitchUiVerified $true -RestartInvoked $true -RestartVerified $true `
                    -SessionContinuationVerified $false `
                    -DetectedUnfinishedTaskCount $preRestartTasks.Count `
                    -DetectedUnfinishedThreadIds $preTaskIdsStr `
                    -ContinuationStatus 'CONTINUATION_EXEC_FAILED' `
                    -ResumedTaskCount 0 -LatchActive $false
            }
        }

        $contOk = Test-CcVerifiedFlag $contRes 'SessionContinuationVerified'
        $contStatus = if ($null -ne $contRes) { [string]$contRes.Status } else { 'CONTINUATION_UNVERIFIED' }
        $contCode   = if ($null -ne $contRes) { [string]$contRes.ReasonCode } else { 'CONTINUATION_UNVERIFIED' }
        $contDetail = if ($null -ne $contRes) { [string]$contRes.Detail } else { 'No continuation result returned.' }
        $resumedCnt = if ($null -ne $contRes) { [int]$contRes.ResumedCount } else { 0 }
        $externalCnt=0; $skippedCnt=0; $unverifiedCnt=0
        if ($contRes -and $contRes.PSObject.Properties['ExternalCount']) { $externalCnt=[int]$contRes.ExternalCount }
        if ($contRes -and $contRes.PSObject.Properties['SkippedCount']) { $skippedCnt=[int]$contRes.SkippedCount }
        $unverifiedCnt=[Math]::Max(0,($preRestartTasks.Count-$resumedCnt-$externalCnt-$skippedCnt))
        $firstReportDetail = ''
        if ($contRes -and $contRes.PSObject.Properties['TaskReports']) {
            $actions=@(foreach ($entry in @($contRes.TaskReports)) {
                if ($entry -and $entry.PSObject.Properties['Action'] -and [string]$entry.Action -cmatch '^[A-Z_]{1,64}$') { [string]$entry.Action }
            })
            if ($actions.Count) { $firstReportDetail=' ['+($actions -join ', ')+']' }
        }

        if ($contOk -and ($resumedCnt -ne $preRestartTasks.Count -or $externalCnt -or $skippedCnt -or $unverifiedCnt)) {
            $contOk=$false
            $contCode='CONTINUATION_COUNTS_INCONSISTENT'
            $contStatus='CONTINUATION_UNVERIFIED'
        }
        if ($contOk) {
            $finalSt = if ($preRestartTasks.Count -gt 0) { 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' } else { 'SWITCH_AND_RESTART_VERIFIED' }
            return New-PipelineResult -Status $finalSt -ReasonCode 'OK' `
                -Detail ("Card switch and OpenAI.Codex restart verified. " + $contDetail) `
                -ActiveCardName ([string]$mapped.ActiveCardName) `
                -TargetCardName ([string]$mapped.CardName) `
                -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
                -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
                -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
                -ActiveRemaining $activePct `
                -CandidateRemaining $mapped.CandidateRemaining `
                -CandidateReset ([string]$mapped.CandidateReset) `
                -CandidateMinutes $mapped.CandidateMinutes `
                -CodexOldRootPid $oldRootPid `
                -CodexOldTreeCount $oldTreeCount `
                -CodexNewRootPid ([int]$restartRes.NewRootPid) `
                -CodexAumid $aumid `
                -SwitchInvoked $true -PostSwitchUiVerified $true -RestartInvoked $true -RestartVerified $true `
                -SessionContinuationVerified $true `
                -DetectedUnfinishedTaskCount $preRestartTasks.Count `
                -DetectedUnfinishedThreadIds $preTaskIdsStr `
                -ContinuationStatus $contStatus `
            -ResumedTaskCount $resumedCnt -ExternalTaskCount $externalCnt -SkippedTaskCount $skippedCnt -UnverifiedTaskCount $unverifiedCnt -LatchActive $false
        }

        return New-PipelineResult -Status 'SWITCH_RESTART_OK_CONTINUATION_UNVERIFIED' -ReasonCode $contCode `
            -Detail ("Card switch and OpenAI.Codex restart verified, but unfinished task continuation was not verified: " + $contDetail + $firstReportDetail) `
            -ActiveCardName ([string]$mapped.ActiveCardName) `
            -TargetCardName ([string]$mapped.CardName) `
            -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
            -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
            -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
            -ActiveRemaining $activePct `
            -CandidateRemaining $mapped.CandidateRemaining `
            -CandidateReset ([string]$mapped.CandidateReset) `
            -CandidateMinutes $mapped.CandidateMinutes `
            -CodexOldRootPid $oldRootPid `
            -CodexOldTreeCount $oldTreeCount `
            -CodexNewRootPid ([int]$restartRes.NewRootPid) `
            -CodexAumid $aumid `
            -SwitchInvoked $true -PostSwitchUiVerified $true -RestartInvoked $true -RestartVerified $true `
            -SessionContinuationVerified $false `
            -DetectedUnfinishedTaskCount $preRestartTasks.Count `
            -DetectedUnfinishedThreadIds $preTaskIdsStr `
            -ContinuationStatus $contStatus `
            -ResumedTaskCount $resumedCnt -ExternalTaskCount $externalCnt -SkippedTaskCount $skippedCnt -UnverifiedTaskCount $unverifiedCnt -LatchActive $false
    }

    return New-PipelineResult -Status 'SWITCH_AND_RESTART_VERIFIED' -ReasonCode 'OK' `
        -Detail 'Card switch verified in CC Switch UI and OpenAI.Codex desktop restarted cleanly with zero protected-process overlap (pass -AutoContinueTasks to resume detected unfinished tasks).' `
        -ActiveCardName ([string]$mapped.ActiveCardName) `
        -TargetCardName ([string]$mapped.CardName) `
        -TargetCardCodePoints ([string]$mapped.CardNameCodePoints) `
        -ActiveAccountHash ([string]$mapped.ActiveAccountSha256Prefix) `
        -TargetAccountHash ([string]$mapped.AccountSha256Prefix) `
        -ActiveRemaining $activePct `
        -CandidateRemaining $mapped.CandidateRemaining `
        -CandidateReset ([string]$mapped.CandidateReset) `
        -CandidateMinutes $mapped.CandidateMinutes `
        -CodexOldRootPid $oldRootPid `
        -CodexOldTreeCount $oldTreeCount `
        -CodexNewRootPid ([int]$restartRes.NewRootPid) `
        -CodexAumid $aumid `
        -SwitchInvoked $true -PostSwitchUiVerified $true -RestartInvoked $true -RestartVerified $true `
        -SessionContinuationVerified $false `
        -DetectedUnfinishedTaskCount $preRestartTasks.Count `
        -DetectedUnfinishedThreadIds $preTaskIdsStr `
        -ContinuationStatus 'DETECT_ONLY' `
        -ResumedTaskCount 0 -LatchActive $false
}

$continuationScriptPath = Join-Path $PSScriptRoot 'cc-codex-task-continuation.ps1'
$taskLib = New-Module -ArgumentList $continuationScriptPath -ScriptBlock {
    param($source)
    . $source -LoadFunctionsOnly
    Export-ModuleMember -Function Test-CcTurnProgress,Test-CcExecContext,Test-CcSameExecContext,Find-InterruptedCodexDesktopTasks,Invoke-CodexTaskContinuationCore,Invoke-LiveCodexResumeExecutor,Get-CodexRolloutLifecycleState,Get-CcDesktopInputSample,Test-CcConflictingCliResumeProcess,Test-CcLiveCliConflict,Test-CcCliRelease,Get-CcTurnReceiptPath,Get-OpenAICodexCliExecutable
}
Import-Module $taskLib -Scope Local -DisableNameChecking
if ($LoadFunctionsOnly) { return }

# ==============================================================================
# Live Execution Wiring (reuses verified tests\ windowfix scripts)
# ==============================================================================

if ([string]::IsNullOrWhiteSpace($LatchFilePath)) {
    $LatchFilePath = Join-Path $PSScriptRoot 'cc-codex-auto-switch.latch.json'
}

if ($ClearLatch) {
    Clear-CcInactiveLatch $LatchFilePath
    Write-Output "LATCH_CLEARED path=$LatchFilePath"
    exit 0
}

# Capture caller parameters before dot-sourcing helper scripts (prevents param-name shadowing!)
$resolvedCandidateScriptPath = if ([string]::IsNullOrWhiteSpace($CandidateScriptPath)) {
    Join-Path $PSScriptRoot 'cc-candidate-refresh-windowfix.readonly.ps1'
} else {
    $CandidateScriptPath
}
$resolvedSwitchProbePath = if ([string]::IsNullOrWhiteSpace($SwitchProbeScriptPath)) {
    Join-Path $PSScriptRoot 'cc-codex-card-switch-windowfix.probe.ps1'
} else {
    $SwitchProbeScriptPath
}
$mapperScriptPath = Join-Path $PSScriptRoot 'cc-codex-candidate-card-map.readonly.ps1'

foreach ($reqPath in @($resolvedCandidateScriptPath, $resolvedSwitchProbePath, $mapperScriptPath, $continuationScriptPath)) {
    if (-not (Test-Path -LiteralPath $reqPath)) {
        New-PipelineResult -Status 'FAILED' -ReasonCode 'DEPENDENCY_NOT_FOUND' -Detail "Required helper script not found: $reqPath"
        exit 1
    }
}


Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

if (-not ('CcAutoChain.Win32' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace CcAutoChain
{
    public sealed class TopWindowInfo
    {
        public long Hwnd;
        public int ProcessId;
        public string ClassName;
        public string Title;
        public bool IsVisible;
        public bool IsIconic;
    }

    public static class Win32
    {
        private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
        [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool IsIconic(IntPtr hWnd);
        [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

        public static List<TopWindowInfo> GetTopWindowsForPid(int targetPid)
        {
            var results = new List<TopWindowInfo>();
            EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
            {
                uint pid = 0;
                GetWindowThreadProcessId(hWnd, out pid);
                if ((int)pid != targetPid) return true;
                var cls = new StringBuilder(256); GetClassName(hWnd, cls, cls.Capacity);
                var ttl = new StringBuilder(256); GetWindowText(hWnd, ttl, ttl.Capacity);
                results.Add(new TopWindowInfo
                {
                    Hwnd = hWnd.ToInt64(),
                    ProcessId = (int)pid,
                    ClassName = cls.ToString(),
                    Title = ttl.ToString(),
                    IsVisible = IsWindowVisible(hWnd),
                    IsIconic = IsIconic(hWnd)
                });
                return true;
            }, IntPtr.Zero);
            return results;
        }

        public static bool RestoreWindow(long hwnd)
        {
            IntPtr h = new IntPtr(hwnd);
            ShowWindow(h, 5); // SW_SHOW (unhides tray-hidden Tauri window)
            return ShowWindow(h, 9); // SW_RESTORE (restores minimized window)
        }
    }
}
'@
}

function Get-LiveTauriWindowOptionalRestore {
    param([switch]$AllowRestore)

    $procs = @(Get-Process -Name 'cc-switch' -ErrorAction SilentlyContinue)
    $pids  = [int[]]@($procs | ForEach-Object { [int]$_.Id })
    $wins = @()
    if ($pids.Length -eq 1) { $wins = [CcAutoChain.Win32]::GetTopWindowsForPid($pids[0]).ToArray() }

    if ($AllowRestore -and $pids.Length -eq 1) {
        $tauri = @($wins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
        if ($tauri.Count -eq 1 -and $tauri[0].Hwnd -ne 0 -and ((-not [bool]$tauri[0].IsVisible) -or [bool]$tauri[0].IsIconic)) {
            $originalHwnd = [long]$tauri[0].Hwnd
            [void][CcAutoChain.Win32]::RestoreWindow($originalHwnd)
            $deadline = [datetime]::UtcNow.AddMilliseconds(2500)
            do {
                Start-Sleep -Milliseconds 200
                $wins = [CcAutoChain.Win32]::GetTopWindowsForPid($pids[0]).ToArray()
                $tauri = @($wins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
                if ($tauri.Count -gt 1 -or ($tauri.Count -eq 1 -and $tauri[0].Hwnd -ne $originalHwnd)) { throw 'WINDOW_ERROR:Window changed during restore.' }
                if ($tauri.Count -eq 1 -and [bool]$tauri[0].IsVisible -and (-not [bool]$tauri[0].IsIconic)) { break }
            } while ([datetime]::UtcNow -lt $deadline)
            if ($tauri.Count -ne 1 -or $tauri[0].Hwnd -ne $originalHwnd) { throw 'WINDOW_ERROR:Restore timed out.' }
        }
    }
    return Select-UniqueCcSwitchTauriWindow -CcSwitchPids $pids -TopWindows $wins
}

function Read-LiveCardSummaryByName {
    param([Parameter(Mandatory = $true)][long]$Hwnd)

    $root   = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
    $scope  = [System.Windows.Automation.TreeScope]::Descendants
    $cond   = [System.Windows.Automation.Condition]::TrueCondition
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    $btnT   = [System.Windows.Automation.ControlType]::Button
    $txtT   = [System.Windows.Automation.ControlType]::Text
    $grpT   = [System.Windows.Automation.ControlType]::Group

    $editPrefix  = (-join @([char]0x7F16, [char]0x8F91)) + ' '
    $switchWord  = -join @([char]0x5207, [char]0x6362)
    $activeWord  = -join @([char]0x4F7F, [char]0x7528, [char]0x4E2D)
    $saveWord    = -join @([char]0x4FDD, [char]0x5B58)
    $cancelWord  = -join @([char]0x53D6, [char]0x6D88)
    $loginWord   = -join @([char]0x767B, [char]0x5F55, [char]0x65B9, [char]0x5F0F)
    $refreshWord = -join @([char]0x5237, [char]0x65B0)

    $all = @($root.FindAll($scope, $cond))
    $markers = [pscustomobject]@{
        CodexSelected = @($all | Where-Object {
            $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and
            $_.Current.Name -ceq 'Codex' -and !$_.Current.IsOffscreen -and
            [string]$_.Current.ClassName -like '*bg-selected*'
        }).Count -eq 1
        TotalDescendants        = $all.Count
        CodexNavButtonCount     = @($all | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq 'Codex' }).Count
        ChatGPTGroupCount       = @($all | Where-Object { $_.Current.ControlType -eq $grpT -and $_.Current.Name -ceq 'ChatGPT' }).Count
        RefreshQuotaButtonCount = @($all | Where-Object { $_.Current.ControlType -eq $btnT -and ([string]$_.Current.Name).StartsWith($refreshWord, [System.StringComparison]::Ordinal) }).Count
        ActiveTextCount         = @($all | Where-Object { $_.Current.ControlType -eq $txtT -and $_.Current.Name -ceq $activeWord }).Count
        EditButtonCount         = @($all | Where-Object { $_.Current.ControlType -eq $btnT -and ([string]$_.Current.Name).StartsWith($editPrefix, [System.StringComparison]::Ordinal) }).Count
        SaveButtonCount         = @($all | Where-Object { $_.Current.ControlType -eq $btnT -and ([string]$_.Current.Name).StartsWith($saveWord, [System.StringComparison]::Ordinal) }).Count
        CancelButtonCount       = @($all | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq $cancelWord }).Count
        LoginMethodCount        = @($all | Where-Object { $_.Current.Name -ceq $loginWord }).Count
    }
    Assert-CodexCardPage -PageMarkers $markers

    $edits = @($all | Where-Object { $_.Current.ControlType -eq $btnT -and ([string]$_.Current.Name).StartsWith($editPrefix, [System.StringComparison]::Ordinal) })
    $byName = New-Object 'System.Collections.Hashtable' ([System.StringComparer]::Ordinal)
    $activeCard = $null

    foreach ($e in $edits) {
        $cn = $e.Current.Name.Substring($editPrefix.Length)
        $row = $walker.GetParent($e)
        if ($null -eq $row -or $row.Current.ControlType -ne $grpT) {
            throw 'Card row parent is not a Group.'
        }
        $rn  = @($row.FindAll($scope, $cond))
        $act = @($rn | Where-Object { $_.Current.ControlType -eq $txtT -and $_.Current.Name -ceq $activeWord }).Count
        $sws = @($rn | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq $switchWord })
        $at  = @($rn | Where-Object { $_.Current.ControlType -eq $txtT -and ([string]$_.Current.Name).Contains('@') })
        $hash = ''
        $normAcct = ''
        if ($at.Count -eq 1) {
            $norm = ConvertTo-NormalizedFullAccount -RawAccount ([string]$at[0].Current.Name)
            if ($null -ne $norm) {
                $normAcct = $norm
                $hash = Get-AccountSha256Prefix -NormalizedAccount $norm
            }
        }
        $gTitle = @($all | Where-Object { $_.Current.ControlType -eq $txtT -and $_.Current.Name -ceq $cn }).Count
        $swOff  = if ($sws.Count -eq 1) { [bool]$sws[0].Current.IsOffscreen } else { $true }
        $swEn   = if ($sws.Count -eq 1) { [bool]$sws[0].Current.IsEnabled } else { $false }

        $entry = [pscustomobject]@{
            CardName         = $cn
            ActiveCount      = $act
            SwitchCount      = $sws.Count
            SwitchIsOffscreen = $swOff
            SwitchIsEnabled  = $swEn
            GlobalTitleCount = $gTitle
            AccountHash      = $hash
            AccountNorm      = $normAcct
            RowElement       = $row
        }
        if ($byName.ContainsKey($cn)) { throw 'DUPLICATE_CARD_NAME' }
        $byName[$cn] = $entry
        if ($act -eq 1) { $activeCard = $entry }
    }

    return [pscustomobject]@{
        ActiveTotal = $markers.ActiveTextCount
        ActiveCard  = $activeCard
        ByName      = $byName
    }
}

function Ensure-OnCodexCardPage {
    param([long]$Hwnd,[int]$ExpectedPid,[switch]$ReadOnlyNoNavigate)
    $scope = [System.Windows.Automation.TreeScope]::Descendants
    $cond = [System.Windows.Automation.Condition]::TrueCondition
    $btnT = [System.Windows.Automation.ControlType]::Button
    $saveWord = -join @([char]0x4FDD,[char]0x5B58)
    $cancelWord = -join @([char]0x53D6,[char]0x6D88)
    $observePage = {
        $currentWin = Get-LiveTauriWindowOptionalRestore
        if ($currentWin.Hwnd -ne $Hwnd -or $currentWin.ProcessId -ne $ExpectedPid) { return @{Kind='DRIFT'} }
        try {
            # A WebView can be replaced during a restore. Never reuse a stale root.
            $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
            if ($null -eq $root) { return @{Kind='PENDING'} }
            if ($root.Current.ProcessId -ne $ExpectedPid) { return @{Kind='DRIFT'} }
            $elements = @($root.FindAll($scope,$cond))
            $dialog = @($elements | Where-Object {
                !$_.Current.IsOffscreen -and $_.Current.ControlType -eq $btnT -and
                (([string]$_.Current.Name).StartsWith($saveWord,[StringComparison]::Ordinal) -or $_.Current.Name -ceq $cancelWord)
            })
            if ($dialog.Count) { return @{Kind='EDIT'} }
            $nav = @($elements | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq 'Codex' })
            if ($nav.Count -gt 1) { return @{Kind='AMBIGUOUS'} }
            if (!$nav.Count -or $nav[0].Current.IsOffscreen) { return @{Kind='PENDING'} }
            if ([string]$nav[0].Current.ClassName -notlike '*bg-selected*') {
                if (!$nav[0].Current.IsEnabled) { return @{Kind='PENDING'} }
                return @{ Kind='NAVIGATE'; Key=($nav[0].GetRuntimeId() -join '.'); Button=$nav[0] }
            }
            $summaryNow = Read-LiveCardSummaryByName -Hwnd $Hwnd
            if (!$summaryNow.ActiveCard -or !$summaryNow.ActiveCard.AccountHash) { return @{Kind='PENDING'} }
            $card = $summaryNow.ActiveCard
            return @{ Kind='READY'; Key=($card.AccountHash + '|' + $card.CardName); Summary=$summaryNow }
        } catch {
            if ($_.Exception.Message -eq 'DUPLICATE_CARD_NAME') { return @{Kind='AMBIGUOUS'} }
            if ($_.Exception.Message -like 'PAGE_ERROR:An edit*') { return @{Kind='EDIT'} }
            if ($_.Exception.Message -like 'PAGE_ERROR:*' -or
                $_.Exception.GetBaseException() -is [System.Windows.Automation.ElementNotAvailableException] -or
                $_.Exception.GetBaseException() -is [Runtime.InteropServices.COMException]) { return @{Kind='PENDING'} }
            throw
        }
    }
    $navigatePage = if ($ReadOnlyNoNavigate) {
        { param($view) throw 'PAGE_ERROR:Codex card page is no longer active.' }
    } else {
        {
            param($view)
            $button = $view.Button
            if (!$button.Current.IsEnabled -or $button.Current.IsOffscreen -or $button.Current.Name -cne 'Codex' -or
                ($button.GetRuntimeId() -join '.') -cne $view.Key) { throw 'PAGE_ERROR:Codex button changed.' }
            $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        }
    }
    return Wait-CcCardPageReady $observePage $navigatePage
}

function Get-OpenAICodexPackageInfo {
    $pkgs = @(Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue)
    if ($pkgs.Count -ne 1) {
        throw "CODEX_PACKAGE_UNAVAILABLE:Expected exactly one OpenAI.Codex AppX package (found $($pkgs.Count))."
    }
    $pkg = $pkgs[0]
    $manifest = Join-Path $pkg.InstallLocation 'AppxManifest.xml'
    if (-not (Test-Path -LiteralPath $manifest)) {
        throw 'CODEX_PACKAGE_UNAVAILABLE:OpenAI.Codex AppxManifest.xml not found.'
    }
    [xml]$xml = Get-Content -LiteralPath $manifest -Raw
    $appEntry = @($xml.Package.Applications.Application | Where-Object { $_.Id -ceq 'App' })
    if ($appEntry.Count -ne 1) {
        throw 'CODEX_PACKAGE_UNAVAILABLE:Cannot uniquely resolve App entry in OpenAI.Codex manifest.'
    }
    return [pscustomobject]@{
        InstallLocation = [string]$pkg.InstallLocation
        Aumid           = "$($pkg.PackageFamilyName)!$($appEntry[0].Id)"
    }
}

# Acquire cross-process single-instance mutex (fail closed if another instance is running)
$mutex = [Threading.Mutex]::new($false,(Get-CcMutexName 'Pipeline'))
$acquired = $false
try {
    try {
        $acquired = $mutex.WaitOne(0, $false)
    } catch [System.Threading.AbandonedMutexException] {
        $acquired = $true
    }
    if (-not $acquired) {
        $res = New-PipelineResult -Status 'BLOCKED' -ReasonCode 'CONCURRENT_RUN_BLOCKED' -Detail 'Another cc-codex-auto-switch-and-restart instance is currently running.'
        $res
        exit 1
    }

    $clockProvider = { (Get-Date).ToUniversalTime() }

    $activeQuotaProvider = {
        $win = Get-LiveTauriWindowOptionalRestore -AllowRestore:$RestoreWindowIfMinimized
        $summary = Ensure-OnCodexCardPage -Hwnd $win.Hwnd -ExpectedPid $win.ProcessId
        if ($null -eq $summary.ActiveCard -or [string]::IsNullOrWhiteSpace($summary.ActiveCard.AccountHash)) {
            throw 'Active Codex card does not expose a unique bound full account.'
        }

        $scope = [System.Windows.Automation.TreeScope]::Descendants
        $cond  = [System.Windows.Automation.Condition]::TrueCondition
        $btnT  = [System.Windows.Automation.ControlType]::Button
        $invokePat = [System.Windows.Automation.InvokePattern]::Pattern
        $hoursWord     = -join @([char]0x5C0F, [char]0x65F6)
        $exhaustedWord = -join @([char]0x5DF2, [char]0x7528, [char]0x5B8C)
        $remainWord    = -join @([char]0x5269, [char]0x4F59)
        $quotaBtnPat   = '5\s*' + [regex]::Escape($hoursWord) + '(?:' + [regex]::Escape($remainWord) + '\s*\d+%|' + [regex]::Escape($exhaustedWord) + ')'

        $findActiveQuotaBtn = {
            $sNow = Read-LiveCardSummaryByName -Hwnd $win.Hwnd
            if ($sNow.ActiveCard.CardName -cne $summary.ActiveCard.CardName -or $sNow.ActiveCard.AccountHash -cne $summary.ActiveCard.AccountHash) { throw 'QUOTA_IDENTITY_CHANGED' }
            $qBtns = @($sNow.ActiveCard.RowElement.FindAll($scope, $cond) | Where-Object {
                $_.Current.ControlType -eq $btnT -and ([string]$_.Current.Name) -match $quotaBtnPat
            })
            if ($qBtns.Count -ne 1) { throw "Cannot uniquely identify active card five-hour quota button (count=$($qBtns.Count))." }
            return $qBtns[0]
        }

        $qBtn = & $findActiveQuotaBtn
        for ($j = 0; $j -lt 30 -and (-not $qBtn.Current.IsEnabled); $j++) {
            Start-Sleep -Seconds 1
            $qBtn = & $findActiveQuotaBtn
        }
        if (-not $qBtn.Current.IsEnabled) {
            throw 'Active card five-hour quota button remained disabled (already refreshing).'
        }

        $qBtn.GetCurrentPattern($invokePat).Invoke()
        $busy = $false
        $done = $false
        $deadline = (Get-Date).AddSeconds(20)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 50
            $isEn = $true
            try {
                $isEn = [bool]$qBtn.Current.IsEnabled
            } catch {
                $qBtn = & $findActiveQuotaBtn
                $isEn = [bool]$qBtn.Current.IsEnabled
            }
            if (-not $isEn) { $busy = $true }
            if ($busy -and $isEn) { $done = $true; break }
        }
        if (-not $done) {
            throw 'Could not observe active quota refresh start and complete; refusing cached value.'
        }

        $qBtn = & $findActiveQuotaBtn
        $pct = Parse-FiveHourQuotaPercent -Label ([string]$qBtn.Current.Name)
        return [pscustomobject]@{
            WindowHwnd                = $win.Hwnd
            WindowProcessId           = $win.ProcessId
            ActiveCardName            = $summary.ActiveCard.CardName
            ActiveAccountSha256Prefix = $summary.ActiveCard.AccountHash
            FiveHourRemaining         = $pct
            FreshRefreshVerified      = $true
        }
    }

    $candidateMapProvider = {
        param($activeInfo)
        # Call in-process via & using explicit $resolvedCandidateScriptPath (never shadowed by dot-sourcing)
        $mapParams = @{
            RunCandidateRefresh = $true
            CandidateScriptPath = $resolvedCandidateScriptPath
            RequireTargetVisible = $true
            MinimumRemaining = ($QuotaThresholdPercent + [int]($QuotaThresholdOperator -ceq 'LessThanOrEqual'))
        }
        if ($RestoreWindowIfMinimized) { $mapParams['RestoreWindowIfMinimized'] = $true }
        $res = & $mapperScriptPath @mapParams
        return $res
    }

    $codexTreeProvider = {
        $pkgInfo = Get-OpenAICodexPackageInfo
        $readDesktop = {
            $allProcs = @(Get-CimInstance Win32_Process)
            return Resolve-CodexDesktopTargetTree -AllProcesses $allProcs -ExpectedInstallLocation $pkgInfo.InstallLocation -ExpectedAumid $pkgInfo.Aumid `
                -ReadMemberEvidence { param($id) Get-CcLiveMemberEvidence $id }
        }
        return Wait-CcTrustedDesktopTree -ReadTree $readDesktop -Install $pkgInfo.InstallLocation
    }

    $confirmProvider = {
        param($proposal)
        Write-Host '================ CONFIRM BOUND-CARD SWITCH ================' -ForegroundColor Yellow
        Write-Host ("Current active card : {0} (5h remaining: {1}%)" -f $proposal.ActiveCardName, $proposal.ActiveFiveHourRemaining)
        Write-Host ("Target bound card   : {0}" -f $proposal.TargetCardName)
        Write-Host ("Target code points  : {0}" -f $proposal.TargetCardCodePoints)
        Write-Host ("Candidate quota     : {0}% | Reset: {1}" -f $proposal.CandidateRemaining, $proposal.CandidateReset)
        if ($proposal.WillRestartCodexDesktop) {
            Write-Host ("Post-switch restart : OpenAI.Codex desktop ONLY (root PID={0}, tree={1} procs, AUMID={2})" -f $proposal.CodexOldRootPid, $proposal.CodexOldTreeCount, $proposal.CodexAumid)
            Write-Host 'NOTICE              : Automated previous-task continuation is NOT yet verified.' -ForegroundColor Yellow
        } else {
            Write-Host 'Post-switch restart : None (skipped or desktop not running)'
        }
        Write-Host ("Confirm within {0}s by typing YES (anything else cancels):" -f [int]($proposal.ExpiresAtUtc - $proposal.ProposedAtUtc).TotalSeconds)
        $ans = Read-Host 'Confirm (YES/NO)'
        return [pscustomobject]@{ Approved = ($ans -ceq 'YES') }
    }

    $preSwitchVerifyProvider = {
        param($mapped)
        $win = Get-LiveTauriWindowOptionalRestore -AllowRestore:$RestoreWindowIfMinimized
        if ($win.Hwnd -ne $mapped.WindowHwnd -or $win.ProcessId -ne $mapped.WindowProcessId) { throw 'WINDOW_CHANGED' }
        $sum = Ensure-OnCodexCardPage -Hwnd $win.Hwnd -ExpectedPid $win.ProcessId -ReadOnlyNoNavigate
        if ($sum.ActiveTotal -ne 1 -or $null -eq $sum.ActiveCard) {
            return [pscustomobject]@{ StillValid = $false; Detail = 'Active card marker is no longer uniquely 1.' }
        }
        if ($sum.ActiveCard.CardName -cne [string]$mapped.ActiveCardName -or
            $sum.ActiveCard.AccountHash -cne [string]$mapped.ActiveAccountSha256Prefix) {
            return [pscustomobject]@{ StillValid = $false; Detail = 'Active card or bound account changed before switch.' }
        }
        if (-not $sum.ByName.ContainsKey([string]$mapped.CardName)) {
            return [pscustomobject]@{ StillValid = $false; Detail = 'Target card disappeared before switch.' }
        }
        $t = $sum.ByName[[string]$mapped.CardName]
        if ($t.ActiveCount -ne 0 -or $t.SwitchCount -ne 1 -or $t.SwitchIsOffscreen -or (-not $t.SwitchIsEnabled) -or
            $t.AccountHash -cne [string]$mapped.AccountSha256Prefix) {
            return [pscustomobject]@{ StillValid = $false; Detail = 'Target card state, visibility, or binding changed before switch.' }
        }
        return [pscustomobject]@{ StillValid = $true; Detail = 'Pre-switch snapshot matches.' }
    }

    $switchInvokeProvider = {
        param($mapped)
        $probeParams = @{
            CardName = [string]$mapped.CardName
            ExpectedBinding = $mapped
            Apply = $true
        }
        if ($RestoreWindowIfMinimized) { $probeParams['RestoreWindowIfMinimized'] = $true }
        $out = @(& $resolvedSwitchProbePath @probeParams)
        $ok = ($out.Count -eq 2 -and $out[1] -ceq 'INVOKED: inspect CC Switch state; restart not performed.')
        return [pscustomobject]@{ InvokedOk=$ok; Detail='Probe completed.' }
    }

    $postSwitchVerifyProvider = {
        param($mapped)
        $win = Get-LiveTauriWindowOptionalRestore -AllowRestore:$RestoreWindowIfMinimized
        if ($win.Hwnd -ne $mapped.WindowHwnd -or $win.ProcessId -ne $mapped.WindowProcessId) { throw 'WINDOW_CHANGED' }
        for ($i = 0; $i -lt 12; $i++) {
            Start-Sleep -Milliseconds 500
            try {
                $sum = Read-LiveCardSummaryByName -Hwnd $win.Hwnd
                if (-not $sum.ByName.ContainsKey([string]$mapped.CardName) -or
                    (-not $sum.ByName.ContainsKey([string]$mapped.ActiveCardName))) {
                    continue
                }
                $newC = $sum.ByName[[string]$mapped.CardName]
                $oldC = $sum.ByName[[string]$mapped.ActiveCardName]
                if ($sum.ActiveTotal -eq 1 -and
                    $newC.ActiveCount -eq 1 -and $newC.SwitchCount -eq 0 -and $newC.AccountHash -ceq [string]$mapped.AccountSha256Prefix -and
                    $oldC.ActiveCount -eq 0 -and $oldC.SwitchCount -eq 1 -and $oldC.AccountHash -ceq [string]$mapped.ActiveAccountSha256Prefix) {
                    return [pscustomobject]@{ Verified = $true; Detail = 'Target card uniquely active and old card inactive in CC Switch UI.' }
                }
            } catch {
                continue
            }
        }
        return [pscustomobject]@{ Verified = $false; Detail = 'Timed out waiting for CC Switch UI to reflect target card as uniquely active.' }
    }

    $codexRestartProvider = {
        param($initialTree, $preTasksForEarlyResume, $earlyResumeCallback, [bool]$skipAtClose=$false)
        # Re-resolve fresh process tree right before stopping (wait briefly for transient external children)
        $pkgInfo = Get-OpenAICodexPackageInfo
        $readLiveTree = {
            $allProcs = @(Get-CimInstance Win32_Process)
            return Resolve-CodexDesktopTargetTree -AllProcesses $allProcs -ExpectedInstallLocation $pkgInfo.InstallLocation -ExpectedAumid $pkgInfo.Aumid `
                -ReadMemberEvidence { param($id) Get-CcLiveMemberEvidence $id }
        }
        $liveTree = Wait-CcTrustedDesktopTree -ReadTree $readLiveTree -Install $pkgInfo.InstallLocation -ExpectedOriginal $initialTree
        $rootPid = [int]$liveTree.RootPid
        $treePids = @($liveTree.TreePids)
        $protPids = @($liveTree.ProtectedPids)
        $curSessId = [Diagnostics.Process]::GetCurrentProcess().SessionId
        # Pin every surviving member before the first close. Never reacquire a PID to terminate it.
        $pinned = @{}
        $passiveConhosts = @{}
        try {
            foreach ($tp in $treePids) {
                $proc = Get-Process -Id $tp -ErrorAction SilentlyContinue
                if ($null -eq $proc) {
                    if ($tp -eq $rootPid) { throw 'DESKTOP_IDENTITY_CHANGED' }
                    continue
                }
                [void]$proc.Handle
                if (!$liveTree.TreePaths.ContainsKey($tp) -or !$liveTree.TreeCreatedUtcMap.ContainsKey($tp)) {
                    $proc.Dispose()
                    throw 'MISSING_PROCESS_IDENTITY'
                }
                if ($tp -ne $rootPid -and (Test-CcSystemConsoleHostPath $liveTree.TreePaths[$tp])) {
                    $passiveConhosts[$tp] = $proc
                    $conhostOk = ($proc.Id -eq $tp) -and ($proc.Id -ne $PID) -and ($protPids -notcontains $tp) -and
                        ($proc.SessionId -eq $curSessId) -and
                        [string]::Equals($proc.Path, $liveTree.TreePaths[$tp], [StringComparison]::OrdinalIgnoreCase) -and
                        (Test-CcExactCimTimestampMatch -ProcessStartTimeUtc $proc.StartTime.ToUniversalTime() -ExpectedCreatedUtc $liveTree.TreeCreatedUtcMap[$tp])
                    if (!$conhostOk) { throw 'DESKTOP_MEMBER_IDENTITY_CHANGED' }
                } else {
                    $pinned[$tp] = $proc
                    $verified = Test-CcPinnedDesktopProcessIdentity `
                        -ProcessId $proc.Id -ProcessPath $proc.Path -ExpectedProcessPath $liveTree.TreePaths[$tp] `
                        -ProcessSessionId $proc.SessionId -ProcessStartTimeUtc $proc.StartTime.ToUniversalTime() `
                        -ExpectedInstallLocation $pkgInfo.InstallLocation -ExpectedSessionId $curSessId `
                        -ExpectedCreatedUtc $liveTree.TreeCreatedUtcMap[$tp] -ProtectedPids $protPids `
                        -AllowAuxRuntimeChild:($tp -ne $rootPid)
                    if (!$verified -or $proc.Id -ne $tp) { throw 'DESKTOP_MEMBER_IDENTITY_CHANGED' }
                }
            }
            # Pinning can take time. Do not close Desktop around newly opened work.
            $atClose = @(Read-CcTaskSnapshot $preRestartTaskProvider)
            if ($AutoContinueTasks) {
                $preTasksForEarlyResume = @(Confirm-CcTaskPins -Pins $preTasksForEarlyResume -Current $atClose -SkipContinuation $skipAtClose)
                Assert-CcContinuationReady $continuationCheckProvider $preTasksForEarlyResume
            } else {
                Assert-CcNoOtherWork @() $atClose
                Assert-CcContinuationReady $continuationCheckProvider @()
            }
            $rootProc = $pinned[$rootPid]
            if (!$rootProc -or $rootProc.HasExited -or $rootProc.Path -ine $liveTree.ExpectedExe) { throw 'DESKTOP_IDENTITY_CHANGED' }
            if ($rootProc.MainWindowHandle -ne [IntPtr]::Zero) {
                if (!$rootProc.CloseMainWindow() -and !$rootProc.HasExited) { throw 'DESKTOP_CLOSE_REFUSED' }
            }
            if (!$rootProc.WaitForExit(5000) -and !$rootProc.HasExited) {
                $rootProc.Kill()
                if (!$rootProc.WaitForExit(4000)) { throw 'LOCKED_RESTART_SURVIVORS' }
            }
            foreach ($tp in $pinned.Keys) {
                if ($tp -eq $rootPid) { continue }
                $child = $pinned[$tp]
                if (!$child.HasExited -and !$child.WaitForExit(500)) { $child.Kill() }
                if (!$child.WaitForExit(4000)) { throw 'LOCKED_RESTART_SURVIVORS' }
            }
            if ($passiveConhosts.Count -gt 0) {
                $conDeadline = [datetime]::UtcNow.AddMilliseconds(3000)
                while ([datetime]::UtcNow -lt $conDeadline) {
                    $anyAlive = $false
                    foreach ($cp in $passiveConhosts.Values) {
                        if (-not $cp.HasExited) { $anyAlive = $true; break }
                    }
                    if (-not $anyAlive) { break }
                    Start-Sleep -Milliseconds 100
                }
            }
        } finally {
            foreach ($held in $pinned.Values) { $held.Dispose() }
            foreach ($held in $passiveConhosts.Values) { $held.Dispose() }
        }
        $remaining = @()
        $survivors = @()
        $remDeadline = [datetime]::UtcNow.AddMilliseconds(3000)
        do {
            $remaining = @(Get-CimInstance Win32_Process)
            $survivors = @($remaining | Where-Object {
                $_.ExecutablePath -ieq $liveTree.ExpectedExe -or
                ($treePids -contains [int]$_.ParentProcessId -and $protPids -notcontains [int]$_.ProcessId -and
                 !(Test-CcPredatesParent $_.CreationDate $liveTree.TreeCreatedUtcMap[[int]$_.ParentProcessId]))
            })
            if (!$survivors.Count) { break }
            Start-Sleep -Milliseconds 250
        } while ([datetime]::UtcNow -lt $remDeadline)
        if ($survivors.Count) { throw 'DESKTOP_INSTANCE_OR_CHILD_REMAINS' }
        $earlyContRes = $null
        if ($null -ne $earlyResumeCallback -and @($preTasksForEarlyResume).Count -gt 0) {
            $writer = @{Pending=$false}
            if (Test-CcConflictingCliResumeProcess -Processes $remaining -TargetTasks $preTasksForEarlyResume) {
                $writer.Pending=$true
            } else {
                try {
                    $earlyContRes = & $earlyResumeCallback $preTasksForEarlyResume ([datetime]::UtcNow) $null $writer
                } catch {
                    $earlyContRes = [pscustomobject]@{Status='CONTINUATION_UNVERIFIED';ReasonCode='CONTINUATION_EXEC_FAILED'
                        Detail='CLI continuation failed.'; ResumedCount=0; SessionContinuationVerified=$false; TaskReports=@()}
                }
            }
            # Completion data never authorizes a relaunch by itself. A timed-out
            # or unobservable child must not compete with a new Desktop writer.
            if (!(Test-CcCliRelease $writer { Test-CcLiveCliConflict $preTasksForEarlyResume })) {
                return [pscustomobject]@{RestartVerified=$false;NewRootPid=0;ReasonCode='LOCKED_CLI_WRITER_UNRELEASED'
                    Detail='Cannot verify exclusive release. Desktop relaunch withheld. Inspect active writers before recovery.'
                    EarlyContinuationResult=$earlyContRes}
            }
        } elseif (Test-CcLiveCliConflict @($preTasksForEarlyResume)) {
            return [pscustomobject]@{RestartVerified=$false;NewRootPid=0;ReasonCode='LOCKED_CLI_WRITER_UNRELEASED'
                Detail='Conflicting CLI detected after close. Desktop relaunch withheld.'}
        }

        # Step 10C: Relaunch OpenAI.Codex Desktop cleanly
        # Deep links are navigation hints only. The UI sender must independently prove thread identity.
        $launchedViaDeepLink = $false
        if ($AutoContinueTasks -and $ContinuationMode -ceq 'DesktopUiResume' -and @($preTasksForEarlyResume).Count -ge 1) {
            $firstTid = [string](@($preTasksForEarlyResume)[0].ThreadId)
            $aliasPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\chatgpt-desktop.exe'
            if ($firstTid -cmatch '^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$' -and (Test-Path -LiteralPath $aliasPath -PathType Leaf)) {
                # Bind the first input check to the owners before launch. Never delay
                # reopening Desktop on a failed sample, but do block automatic input.
                $launchInput = Get-CcDesktopInputSample
                $launchTime = [datetime]::UtcNow
                Start-Process -FilePath $aliasPath -ArgumentList @('--single-argument', ("codex://threads/" + $firstTid))
                $launchedViaDeepLink = $true
            }
        }
        if (-not $launchedViaDeepLink) {
            Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ("shell:AppsFolder\" + $liveTree.Aumid)
        }

        $newRootPid = 0
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Milliseconds 500
            $cands = @(Get-CimInstance Win32_Process | Where-Object {
                [string]$_.ExecutablePath -ieq $liveTree.ExpectedExe -and
                [int]$_.ProcessId -ne $rootPid -and
                ([string]$_.CommandLine -notmatch '--type=')
            })
            if ($cands.Count -eq 1) {
                $candPid = [int]$cands[0].ProcessId
                $wins = [CcAutoChain.Win32]::GetTopWindowsForPid($candPid).ToArray()
                $visMain = @($wins | Where-Object { [bool]$_.IsVisible -and $_.ClassName -ceq 'Chrome_WidgetWin_1' })
                if ($visMain.Count -eq 1) {
                    $newRootPid = $candPid
                    break
                }
            }
        }

        if ($newRootPid -le 0) {
            return [pscustomobject]@{ RestartVerified = $false; NewRootPid = 0; ReasonCode = 'LOCKED_RESTART_RELAUNCH_FAILED'; Detail = 'Relaunched OpenAI.Codex desktop window was not observed within 15 seconds.'; EarlyContinuationResult = $earlyContRes }
        }

        # Brief settle and verify protected PIDs survived
        Start-Sleep -Seconds 2
        $goneProt = @($protPids | Where-Object { $null -eq (Get-Process -Id $_ -ErrorAction SilentlyContinue) })
        if ($goneProt.Count -gt 0) {
            return [pscustomobject]@{ RestartVerified = $false; NewRootPid = $newRootPid; ReasonCode = 'LOCKED_PROTECTED_PROCESS_LOST'; Detail = "Unexpectedly lost protected PIDs during restart ($($goneProt -join ','))."; EarlyContinuationResult = $earlyContRes }
        }
        $newProcesses = @(Get-CimInstance Win32_Process)
        $newTree = Resolve-CodexDesktopTargetTree $newProcesses $pkgInfo.InstallLocation $pkgInfo.Aumid
        $serverPath = Join-Path $pkgInfo.InstallLocation 'app\resources\codex.exe'
        $servers = @($newProcesses | Where-Object {
            $newTree.TreePids -contains [int]$_.ProcessId -and $_.ExecutablePath -ieq $serverPath -and
            [string]$_.CommandLine -match '\bapp-server\b'
        })
        if ($newTree.RootPid -ne $newRootPid -or $servers.Count -ne 1 -or $newTree.CreatedUtc -le $liveTree.CreatedUtc) { throw 'DESKTOP_SERVER_UNVERIFIED' }
        $launch = $null
        if ($launchedViaDeepLink) {
            $launch = [pscustomobject]@{ RootPid=$newRootPid; CreatedUtc=$newTree.CreatedUtc
                InputTick=$launchInput.InputTick; ForegroundPid=$launchInput.ForegroundPid
                CursorPid=$launchInput.CursorPid; ThreadId=$firstTid; RequestedUtc=$launchTime; BatchGuard=@{} }
            if ($newTree.CreatedUtc -lt $launchTime.AddMilliseconds(-1)) { $launch.InputTick = -1L }
        }
        return [pscustomobject]@{ RestartVerified=$true; NewRootPid=$newRootPid; ReasonCode='OK'; Detail='Desktop restart verified.'
            EarlyContinuationResult=$earlyContRes; DesktopLaunch=$launch }
    }

    $sessionsRootPath = Join-Path (Join-Path $env:USERPROFILE '.codex') 'sessions'

    $preRestartTaskProvider = {
        $scan = Find-InterruptedCodexDesktopTasks `
            -SessionsRoot $sessionsRootPath `
            -LookbackMinutes $TaskLookbackMinutes `
            -IncludeAbortedTasks:$IncludeAbortedTasks
        if ($scan.Status -cne 'OK') { throw 'INCOMPLETE_TASK_SCAN' }
        return $scan
    }

    $continuationCheckProvider = {
        param([object[]]$targets)
        if (Test-CcLiveCliConflict $targets) { return 'CLI_WRITER_CONFLICT' }
        if (!$targets.Count) { return 'OK' }
        foreach ($target in $targets) {
            $path = Get-CcTurnReceiptPath (Join-Path $PSScriptRoot '.cc-turn-receipts') $target
            if (Test-Path -LiteralPath $path -ErrorAction Stop) { return 'CONTINUATION_ALREADY_RESERVED' }
            if ($ContinuationMode -ceq 'ExecResume' -and !(Test-CcExecContext $target)) { return 'UNVERIFIED_CONTEXT' }
        }
        if ($ContinuationMode -ceq 'ExecResume') {
            try { [void](Get-OpenAICodexCliExecutable) } catch { return 'CLI_UNAVAILABLE' }
        }
        return 'OK'
    }

    $liveExecFn = Get-Command Invoke-LiveCodexResumeExecutor -CommandType Function
    $liveStateFn = Get-Command Get-CodexRolloutLifecycleState -CommandType Function
    $waitTaskFlg = [bool]$WaitForTaskCompletion
    $restoreFlg  = [bool]$RestoreWindowIfMinimized

    $taskContinuationProvider = {
        param($tasks, $restartDoneUtc, $launchContext = $null, [hashtable]$writerState = $null)
        $writerCopy = $writerState
        $launchCopy = $launchContext
        $rdUtc   = $restartDoneUtc
        $fnExec  = $liveExecFn
        $fnState = $liveStateFn
        $wtFlg   = $waitTaskFlg
        $rsFlg   = $restoreFlg
        $seqState = @{ Index = 0 }
        if ($ContinuationMode -ceq 'DesktopUiResume' -and @($tasks).Count -gt 1 -and
            ($null -eq $launchCopy -or !$launchCopy.PSObject.Properties['BatchGuard'] -or
             $launchCopy.ThreadId -ine $tasks[0].ThreadId)) { throw 'DESKTOP_BATCH_LAUNCH_UNPROVEN' }
        return Invoke-CodexTaskContinuationCore `
            -PreRestartTasks $tasks `
            -RestartCompletedAtUtc $rdUtc `
            -ResumeTasks:$AutoContinueTasks `
            -ContinuationMode $ContinuationMode `
            -AllowMultipleTasks:$AllowMultipleTasks `
            -MaxTasksToResume $MaxTasksToResume `
            -ContinuationPrompt $ContinuationPrompt `
            -ReceiptRoot (Join-Path $PSScriptRoot '.cc-turn-receipts') `
            -RolloutStateProvider ({ param($p) & $fnState -FilePath $p }.GetNewClosure()) `
            -ResumeExecutor ({
                param($t, $m, $pr)
                $inWinNav = $seqState.Index -gt 0
                $seqState.Index++
                & $fnExec -Task $t -Mode $m -PromptText $pr -RestartCompletedAtUtc $rdUtc -WaitForCompletion:$wtFlg -RestoreWindowIfMinimized:$rsFlg -DesktopLaunch $launchCopy -NavigateWithinWindow:$inWinNav -HeadlessExecOnly -WriterState $writerCopy
            }.GetNewClosure())
    }

    $finalResult = Invoke-AutoSwitchAndRestartCore `
        -Apply:$Apply `
        -UnattendedAutoSwitch:$UnattendedAutoSwitch `
        -ForceCheck:$ForceCheck `
        -QuotaThresholdPercent $QuotaThresholdPercent `
        -QuotaThresholdOperator $QuotaThresholdOperator `
        -TriggerEventKey $TriggerEventKey `
        -AllowMultipleTasks:$AllowMultipleTasks `
        -MaxTasksToResume $MaxTasksToResume `
        -MultiTaskPolicy $MultiTaskPolicy `
        -WatcherCooldownSeconds $WatcherCooldownSeconds `
        -BypassQuotaGateOnRecentUsageLimit:$BypassQuotaGateOnRecentUsageLimit `
        -SkipRestart:$SkipRestart `
        -AutoContinueTasks:$AutoContinueTasks `
        -ContinuationMode $ContinuationMode `
        -ConfirmTargetCard $ConfirmTargetCard `
        -ConfirmTimeoutSec $ConfirmTimeoutSec `
        -MaxPreSwitchAgeSec $MaxPreSwitchAgeSec `
        -LatchFilePath $LatchFilePath `
        -ClockProvider $clockProvider `
        -ActiveQuotaProvider $activeQuotaProvider `
        -CandidateMapProvider $candidateMapProvider `
        -CodexTreeProvider $codexTreeProvider `
        -ConfirmProvider $confirmProvider `
        -PreSwitchVerifyProvider $preSwitchVerifyProvider `
        -SwitchInvokeProvider $switchInvokeProvider `
        -PostSwitchVerifyProvider $postSwitchVerifyProvider `
        -CodexRestartProvider $codexRestartProvider `
        -PreRestartTaskProvider $preRestartTaskProvider `
        -ContinuationCheckProvider $continuationCheckProvider `
        -TaskContinuationProvider $taskContinuationProvider

    $finalResult
    if ($finalResult.Status -in @('NO_SWITCH_NEEDED', 'DRY_RUN_READY', 'SWITCH_AND_RESTART_VERIFIED', 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED', 'SWITCH_VERIFIED_NO_RESTART', 'SWITCH_VERIFIED_DESKTOP_NOT_RUNNING')) {
        exit 0
    }
    exit 1
} finally {
    if ($acquired) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    $mutex.Dispose()
}
