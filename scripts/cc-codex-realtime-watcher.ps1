# Scheme B/C Real-Time Event Watcher for Codex Desktop quota & usage-limit triggers.
#
# Architecture:
# - Watches rollout files and reconciles recent files on timer or overflow.
# - Processes bounded complete lines, checks Desktop metadata and reloads verified configuration.
# - Triggers cc-codex-auto-switch-and-restart.ps1 ONLY when:
#     Signal 1: token_count.rate_limits.primary (window_minutes==300) remaining triggers custom threshold
#     Signal 2: an explicit usage-limit code prompts a fresh account check
# - Enforces freshness (<=120s), deduplication, cooldown, latch check, and cross-process switch mutex guard.
# - Bounded non-secret log rotation (default 1 MB cap; zero disk bloat; zero raw emails/tokens/prompts).
# - Pass -LoadFunctionsOnly for pure offline unit tests; pass -DryRunWatcher for non-switching event tests.
# Pure 7-bit ASCII source.

param(
    [string]$SessionsRoot = '',
    [string]$ConfigPath = '',
    [string]$LogPath = '',
    [string]$StatusFilePath = '',
    [string]$StopFilePath = '',
    [string]$LatchFilePath = '',
    [string]$PipelineScriptPath = '',
    [switch]$DryRunWatcher,
    [int]$MaxRuntimeSeconds = 0,
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$configModulePath = Join-Path $PSScriptRoot 'cc-codex-config.ps1'
if (-not (Test-Path -LiteralPath $configModulePath)) {
    throw "Required helper not found: $configModulePath"
}
. $configModulePath

function ConvertTo-WatcherUtcDateTime {
    param([AllowNull()]$RawTimestamp)
    if ($null -eq $RawTimestamp) { return $null }
    if ($RawTimestamp -is [datetime]) {
        $dt = [datetime]$RawTimestamp
        if ($dt.Kind -eq [System.DateTimeKind]::Unspecified) {
            return [datetime]::SpecifyKind($dt, [System.DateTimeKind]::Utc)
        }
        return $dt.ToUniversalTime()
    }
    if ($RawTimestamp -is [System.DateTimeOffset]) {
        return ([System.DateTimeOffset]$RawTimestamp).UtcDateTime
    }
    $s = [string]$RawTimestamp
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    try {
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        return ([System.DateTimeOffset]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, $styles)).UtcDateTime
    } catch {
        return $null
    }
}

function Test-WatcherRemainingTriggers {
    param(
        [Parameter(Mandatory = $true)][double]$RemainingPercent,
        [Parameter(Mandatory = $true)][int]$ThresholdPercent,
        [Parameter(Mandatory = $true)][string]$Operator
    )
    if ($Operator -ceq 'LessThanOrEqual') {
        return ($RemainingPercent -le [double]$ThresholdPercent)
    }
    return ($RemainingPercent -lt [double]$ThresholdPercent)
}

function Read-RolloutSessionOriginator {
    param([Parameter(Mandatory = $true)][string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath)) {
        return [pscustomobject]@{ ThreadId = ''; Originator = '' }
    }
    $fs = [System.IO.FileStream]::new($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true, 4096, $true)
        $firstLine = $sr.ReadLine()
        $sr.Dispose()
        if ([string]::IsNullOrWhiteSpace($firstLine)) {
            return [pscustomobject]@{ ThreadId = ''; Originator = '' }
        }
        $obj = $firstLine | ConvertFrom-Json
        if ($obj.PSObject.Properties['type'] -and [string]$obj.type -ceq 'session_meta' -and $null -ne $obj.payload) {
            $tid = if ($obj.payload.PSObject.Properties['id']) { [string]$obj.payload.id } else { '' }
            $org = if ($obj.payload.PSObject.Properties['originator']) { [string]$obj.payload.originator } else { '' }
            return [pscustomobject]@{ ThreadId = $tid; Originator = $org }
        }
    } catch {}
    finally { $fs.Dispose() }
    return [pscustomobject]@{ ThreadId = ''; Originator = '' }
}

function Get-CcOffsetStamp($Stream,[long]$Position) {
    if ($Position -le 0) { return '' }
    $n = [int][Math]::Min(64L,$Position)
    $b = [byte[]]::new($n)
    $Stream.Position = $Position - $n
    if ($Stream.Read($b,0,$n) -ne $n) { throw 'ROLLOUT_REPLACED' }
    $h = [Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($h.ComputeHash($b)) } finally { $h.Dispose() }
}

function Read-RolloutAppendedLines {
    param([string]$FilePath,[long]$LastOffset,[int]$InitialTailBytes = 65536,
          [string]$PreviousStamp = '',[int]$MaxChunkBytes = 2097152)
    $fs = [IO.File]::Open($FilePath,'Open','Read','ReadWrite, Delete')
    try {
        $len = $fs.Length
        $pos = $LastOffset
        if ($pos -lt 0 -or $pos -gt $len -or ($PreviousStamp -and $PreviousStamp -cne (Get-CcOffsetStamp $fs $pos))) {
            $pos = [Math]::Max(0L,$len - $InitialTailBytes)
        }
        $partial = $false
        if ($pos -gt 0) { $fs.Position = $pos-1; $partial = $fs.ReadByte() -ne 10 }
        $fs.Position = $pos
        $take = [int][Math]::Min([long]$MaxChunkBytes,($len - $pos))
        $buf = [byte[]]::new($take)
        $n = 0
        while ($n -lt $take) {
            $got = $fs.Read($buf,$n,$take-$n)
            if ($got -le 0) { throw 'ROLLOUT_CHANGED' }
            $n += $got
        }
        $lines = [Collections.Generic.List[string]]::new()
        $next = $pos
        $skipped = $false
        if ($n -gt 0) {
            $end = [Array]::LastIndexOf($buf,[byte]10)
            if ($end -ge 0) {
                $next = $pos + $end + 1
                $start = if ($partial) { [Array]::IndexOf($buf,[byte]10) + 1 } else { 0 }
                if ($start -le $end) {
                    $txt = [Text.Encoding]::UTF8.GetString($buf,$start,($end+1-$start))
                    foreach ($ln in $txt.Split([char]10)) {
                        if ($ln.Length) { $lines.Add($ln.TrimEnd([char]13)) }
                    }
                }
            } elseif ($n -eq $MaxChunkBytes) {
                # One oversized record. Skip its fragments up to the next LF.
                $next = $pos + $n
                $skipped = $true
            }
        }
        return [pscustomobject]@{ NewOffset=$next; Lines=$lines.ToArray(); Stamp=(Get-CcOffsetStamp $fs $next)
            More=($next -gt $pos -and $next -lt $len); Oversized=$skipped }
    } finally { $fs.Dispose() }
}

function Test-CcLimitCode($Code) {
    return ([string]$Code -cin @('usage_limit_exceeded','usage_limit_reached'))
}


function Inspect-RolloutLinesForQuotaTrigger {
    param(
        [AllowEmptyCollection()][string[]]$Lines = @(),
        [Parameter(Mandatory = $true)][string]$ThreadId,
        [Parameter(Mandatory = $true)][string]$Originator,
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][datetime]$NowUtc,
        [int]$MaxEventAgeSeconds = 120,
        [datetime]$NotBeforeUtc = [datetime]::MinValue,
        [string]$RequiredOriginator = 'Codex Desktop'
    )

    if ([string]::IsNullOrWhiteSpace($ThreadId)) {
        return [pscustomobject]@{ Triggered = $false; SignalType = 'NONE'; Reason = 'EMPTY_THREAD_ID'; DedupKey = ''; RemainingPercent = $null; EventUtc = $null }
    }
    if (-not [string]::IsNullOrWhiteSpace($RequiredOriginator) -and $Originator -cne $RequiredOriginator) {
        return [pscustomobject]@{ Triggered = $false; SignalType = 'NONE'; Reason = 'NON_DESKTOP_ORIGINATOR'; DedupKey = ''; RemainingPercent = $null; EventUtc = $null }
    }

    $bestSignal = $null

    foreach ($line in @($Lines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if (-not $line.Contains('"event_msg"')) { continue }
        $isToken = $line.Contains('"token_count"')
        $isComplete = $line.Contains('"task_complete"')
        if ((-not $isToken) -and (-not $isComplete)) { continue }

        $obj = $null
        try { $obj = $line | ConvertFrom-Json } catch { continue }
        if ($null -eq $obj -or (-not $obj.PSObject.Properties['type']) -or [string]$obj.type -cne 'event_msg') { continue }
        if ((-not $obj.PSObject.Properties['payload']) -or $null -eq $obj.payload -or (-not $obj.payload.PSObject.Properties['type'])) { continue }

        $pt = [string]$obj.payload.type
        $rawTs = if ($obj.PSObject.Properties['timestamp']) { $obj.timestamp } else { $null }
        $evUtc = ConvertTo-WatcherUtcDateTime -RawTimestamp $rawTs
        if ($null -eq $evUtc) { continue }

        $ageSec = ($NowUtc - $evUtc).TotalSeconds
        if ($evUtc -lt $NotBeforeUtc -or $ageSec -gt $MaxEventAgeSeconds -or $ageSec -lt -30) { continue }

        if ($pt -ceq 'task_complete' -and [bool]$Config.TriggerOnUsageLimitError) {
            if ($obj.payload.PSObject.Properties['error'] -and $null -ne $obj.payload.error) {
                $errObj = $obj.payload.error
                $errCode = ''
                $errMsg  = ''
                if ($errObj -is [string]) {
                    $errCode = [string]$errObj; $errMsg = [string]$errObj
                } else {
                    if ($errObj.PSObject.Properties['codex_error_info'] -and $null -ne $errObj.codex_error_info) {
                        $errCode = [string]$errObj.codex_error_info
                    }
                    if ($errObj.PSObject.Properties['message'] -and $null -ne $errObj.message) {
                        $errMsg = [string]$errObj.message
                    }
                }
                if (Test-CcLimitCode $errCode) {
                    if (!$obj.payload.PSObject.Properties['turn_id'] -or !$obj.payload.turn_id) { continue }
                    $tid = [string]$obj.payload.turn_id
                    $bestSignal = [pscustomobject]@{
                        Triggered        = $true
                        SignalType       = 'USAGE_LIMIT_EXCEEDED'
                        Reason           = 'Codex reported a usage limit.'
                        DedupKey         = Get-CcLimitEventKey $ThreadId $tid $evUtc
                        RemainingPercent = 0
                        EventUtc         = $evUtc
                    }
                }
            }
        } elseif ($pt -ceq 'token_count') {
            if ($obj.payload.PSObject.Properties['rate_limits'] -and $null -ne $obj.payload.rate_limits) {
                $rl = $obj.payload.rate_limits
                if ($rl.PSObject.Properties['limit_id'] -and [string]$rl.limit_id -cne 'codex') { continue }
                if ($rl.PSObject.Properties['primary'] -and $null -ne $rl.primary) {
                    $prim = $rl.primary
                    if ($prim.PSObject.Properties['window_minutes'] -and [string]$prim.window_minutes -ceq '300' -and
                        $prim.PSObject.Properties['used_percent'] -and $null -ne $prim.used_percent) {
                        $used = 0.0
                        if (![double]::TryParse([string]$prim.used_percent,[Globalization.NumberStyles]::Float,[cultureinfo]::InvariantCulture,[ref]$used)) { continue }
                        if ($used -ge 0.0 -and $used -le 100.0) {
                            $rem = 100.0 - $used
                            if ($null -ne $bestSignal -and $bestSignal.SignalType -ceq 'USAGE_LIMIT_EXCEEDED') { continue }
                            if (Test-WatcherRemainingTriggers -RemainingPercent $rem -ThresholdPercent ([int]$Config.QuotaThresholdPercent) -Operator ([string]$Config.QuotaThresholdOperator)) {
                                $opSym = if ([string]$Config.QuotaThresholdOperator -ceq 'LessThanOrEqual') { '<=' } else { '<' }
                                $turnTag = 'QT:'
                                if ($obj.payload.PSObject.Properties['turn_id'] -and $obj.payload.turn_id) {
                                    $turnTag += [string]$obj.payload.turn_id
                                }
                                $sourceKey = 'QT.' + $evUtc.Ticks + '.' + (Get-CcLimitEventKey $ThreadId $turnTag $evUtc)
                                $bestSignal = [pscustomobject]@{
                                    TriggerEventKey  = $sourceKey
                                    Triggered        = $true
                                    SignalType       = 'QUOTA_THRESHOLD_REACHED'
                                    Reason           = "Primary 5h remaining=${rem}% triggered custom threshold ($opSym $($Config.QuotaThresholdPercent)%)."
                                    DedupKey         = "QT|$ThreadId|$($evUtc.ToString('o'))|$used"
                                    RemainingPercent = $rem
                                    EventUtc         = $evUtc
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if ($null -ne $bestSignal) { return $bestSignal }
    return [pscustomobject]@{ Triggered = $false; SignalType = 'NONE'; Reason = 'NO_TRIGGER_SIGNAL'; DedupKey = ''; RemainingPercent = $null; EventUtc = $null }
}

function Test-WatcherShouldTriggerPipeline {
    param(
        [Parameter(Mandatory = $true)]$Signal,
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][datetime]$NowUtc,
        [AllowNull()][Nullable[datetime]]$LastTriggerCompletedUtc,
        [Parameter(Mandatory = $true)]$SeenDedupKeys,
        [bool]$LatchIsLocked = $false,
        [bool]$SwitchMutexBusy = $false,
        [string]$LastTriggerOutcome = 'SWITCHED',
        [string]$LastTriggerSignalType = '',
        [int]$FailureBackoffSeconds = 15
    )

    if ($null -eq $Signal -or (-not [bool]$Signal.Triggered)) {
        return [pscustomobject]@{ ShouldTrigger = $false; SkipReason = 'NO_SIGNAL' }
    }
    if (-not [bool]$Config.WatcherEnabled) {
        return [pscustomobject]@{ ShouldTrigger = $false; SkipReason = 'WATCHER_DISABLED_IN_CONFIG' }
    }
    if ($SeenDedupKeys.Contains([string]$Signal.DedupKey)) {
        return [pscustomobject]@{ ShouldTrigger = $false; SkipReason = 'DUPLICATE_EVENT_KEY' }
    }
    # A live owner may hold a transient in-progress latch. Defer observation only.
    # Once idle, a remaining latch must block the event without any invocation.
    if ($SwitchMutexBusy) {
        return [pscustomobject]@{ ShouldTrigger = $false; SkipReason = 'SWITCH_PIPELINE_ALREADY_RUNNING' }
    }
    if ($LatchIsLocked) {
        return [pscustomobject]@{ ShouldTrigger = $false; SkipReason = 'LATCH_LOCKED' }
    }
    if ($null -ne $LastTriggerCompletedUtc) {
        $elapsed = ($NowUtc - ([datetime]$LastTriggerCompletedUtc)).TotalSeconds
        if ($LastTriggerOutcome -ceq 'FAILED_PRECHECK') {
            if ($Signal.SignalType -ceq 'USAGE_LIMIT_EXCEEDED' -and $LastTriggerSignalType -cne 'USAGE_LIMIT_EXCEEDED') {
                # Allow urgent escalation from threshold precheck failure to usage_limit_exceeded immediately.
            } else {
                $effectiveCooldown = [Math]::Min([int]$Config.WatcherCooldownSeconds, $FailureBackoffSeconds)
                if ($elapsed -lt $effectiveCooldown) {
                    return [pscustomobject]@{ ShouldTrigger = $false; SkipReason = 'COOLDOWN_ACTIVE' }
                }
            }
        } else {
            if ($elapsed -lt [int]$Config.WatcherCooldownSeconds) {
                return [pscustomobject]@{ ShouldTrigger = $false; SkipReason = 'COOLDOWN_ACTIVE' }
            }
        }
    }
    return [pscustomobject]@{ ShouldTrigger = $true; SkipReason = 'OK' }
}
# A busy pipeline has not accepted the event. Keep only a cursor and a deadline.
# Every retry reopens the original file and repeats metadata, signal and gate checks.
function Set-CcWatcherDeferral {
    param([hashtable]$Pending,[string]$Path,$Signal,[datetime]$NowUtc,[string]$Reason,
          [long]$PreviousOffset,[string]$PreviousStamp,[int]$Capacity=128)
    if ($Reason -cnotin @('SWITCH_PIPELINE_ALREADY_RUNNING','CONCURRENT_RUN_BLOCKED') -or
        !$Signal -or !$Signal.Triggered -or !$Signal.DedupKey -or $Signal.EventUtc -isnot [datetime] -or
        $Signal.EventUtc -gt $NowUtc -or ($NowUtc-$Signal.EventUtc).TotalSeconds -ge 120) { return $false }
    if (!$Pending.ContainsKey($Path) -and $Pending.Count -ge $Capacity) { return $false }
    $Pending[$Path]=@{Next=$NowUtc.AddSeconds(2);Until=$Signal.EventUtc.AddSeconds(120)
        Offset=$PreviousOffset; Stamp=$PreviousStamp; Key=[string]$Signal.DedupKey}
    return $true
}

function Get-CcDueWatcherPaths([hashtable]$Pending,[datetime]$NowUtc) {
    foreach($path in @($Pending.Keys)){
        if ($Pending[$path].Until -le $NowUtc) { $Pending.Remove($path); continue }
        if ($Pending[$path].Next -le $NowUtc) { $path }
    }
}

function Test-CcPipelineCollision([int]$Code,[string]$Summary) {
    if ($Code -ne 1) { return $false }
    $seen=@{}
    foreach ($field in ($Summary -split ' ')) {
        if ($field -cnotmatch '^(Status|ReasonCode|ContinuationStatus|DetectedUnfinishedTaskCount|ResumedTaskCount|ExternalTaskCount|SkippedTaskCount|UnverifiedTaskCount)=([A-Z_0-9]+)\z' -or $seen.ContainsKey($Matches[1])) { return $false }
        $k=$Matches[1]; $v=$Matches[2]
        if ($k -like '*Count' -and $v -cne '0') { return $false }
        $seen[$k]=$v
    }
    return ($seen.ContainsKey('Status') -and $seen['Status'] -ceq 'BLOCKED' -and
        $seen.ContainsKey('ReasonCode') -and $seen['ReasonCode'] -ceq 'CONCURRENT_RUN_BLOCKED' -and
        (!$seen.ContainsKey('ContinuationStatus') -or $seen['ContinuationStatus'] -ceq 'NOT_RUN'))
}

function Write-WatcherStatusFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$State,
        [string]$LastNote = '',
        [AllowNull()]$Config = $null,
        [int]$TriggerCount = 0
    )
    $obj = [pscustomobject]@{
        Pid                    = $PID
        StartedAtUtc           = $script:WatcherInstance
        HeartbeatVersion       = 1
        State                  = $State
        UpdatedAtUtc           = (Get-Date).ToUniversalTime().ToString('o')
        TriggerCount           = $TriggerCount
        LastNote               = $LastNote
        QuotaThresholdPercent  = if ($null -ne $Config) { [int]$Config.QuotaThresholdPercent } else { 0 }
        QuotaThresholdOperator = if ($null -ne $Config) { [string]$Config.QuotaThresholdOperator } else { '' }
        ContinuationMode       = if ($null -ne $Config) { [string]$Config.ContinuationMode } else { '' }
    }
    try {
        Write-CcAtomicText $Path ($obj | ConvertTo-Json -Depth 3)
    } catch {}
}

function Test-IsSwitchMutexCurrentlyBusy {
    $m = $null
    $got = $false
    try {
        $m = [Threading.Mutex]::new($false,(Get-CcMutexName 'Pipeline'))
        try { $got = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
        return (-not $got)
    } catch {
        return $true
    } finally {
        if ($got -and $null -ne $m) { try { $m.ReleaseMutex() } catch {} }
        if ($null -ne $m) { $m.Dispose() }
    }
}

function Test-IsAutoSwitchLatchLocked {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $o = (Get-Content -LiteralPath $Path -Raw -Encoding UTF8) | ConvertFrom-Json
        return (!$o.PSObject.Properties['Status'] -or [string]$o.Status -cne 'CLEAR')
    } catch {
        return $true
    }
}

if ($LoadFunctionsOnly) {
    return
}

# ==============================================================================
# Event-driven loop with periodic reconciliation
# ==============================================================================
if ([string]::IsNullOrWhiteSpace($SessionsRoot))       { $SessionsRoot       = Join-Path (Join-Path $env:USERPROFILE '.codex') 'sessions' }
if ([string]::IsNullOrWhiteSpace($ConfigPath))         { $ConfigPath         = Join-Path $PSScriptRoot 'cc-auto-switch-config.json' }
if ([string]::IsNullOrWhiteSpace($LogPath))            { $LogPath            = Join-Path $PSScriptRoot 'cc-codex-auto-switch.log' }
if ([string]::IsNullOrWhiteSpace($StatusFilePath))     { $StatusFilePath     = Join-Path $PSScriptRoot 'cc-codex-watcher.status.json' }
if ([string]::IsNullOrWhiteSpace($StopFilePath))       { $StopFilePath       = Join-Path $PSScriptRoot 'cc-codex-watcher.stop' }
if ([string]::IsNullOrWhiteSpace($LatchFilePath))      { $LatchFilePath      = Join-Path $PSScriptRoot 'cc-codex-auto-switch.latch.json' }
if ([string]::IsNullOrWhiteSpace($PipelineScriptPath)) { $PipelineScriptPath = Join-Path $PSScriptRoot 'cc-codex-auto-switch-and-restart.ps1' }

$script:WatcherInstance = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().ToString('o')
$watcherMutexName = if ($DryRunWatcher) { Get-CcMutexName ('DryRun_' + $PID) } else { Get-CcMutexName 'Watcher' }
$wMutex = New-Object System.Threading.Mutex($false, $watcherMutexName)
$wAcquired = $false
$cfg=$null
$triggerCount=0
$phase='INIT'
try {
    try { $wAcquired = $wMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $wAcquired = $true }
    if (-not $wAcquired) {
        Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_SKIP' -Message 'Another real-time watcher instance is already running.'
        exit 0
    }

    # We own the single-instance mutex. A stop for an exited instance is stale.
    if (Test-Path -LiteralPath $StopFilePath) {
        $oldStop = [IO.File]::ReadAllText($StopFilePath)
        if ($oldStop -notmatch '^\d{4}-\d{2}-\d{2}T[0-9:.]+Z$') { throw 'UNKNOWN_STOP_FILE' }
        Remove-Item -LiteralPath $StopFilePath -Force
    }
    if (-not (Test-Path -LiteralPath $SessionsRoot)) {
        [void](New-Item -ItemType Directory -Path $SessionsRoot -Force)
    }

    $cfg = Read-CcAutoSwitchConfig -ConfigPath $ConfigPath -RequireExisting
    Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_START' -Message ("Started PID=$PID dryRun=$DryRunWatcher threshold=$($cfg.QuotaThresholdOperator) $($cfg.QuotaThresholdPercent)% mode=$($cfg.ContinuationMode) cooldown=$($cfg.WatcherCooldownSeconds)s") -MaxLogBytes $cfg.MaxLogBytes

    $phase='SUBSCRIBE'
    $deferred=@{}
    $nextHeartbeat=[datetime]::UtcNow.AddSeconds(15)
    $configSuspended=$false
    $offsets = New-Object 'System.Collections.Generic.Dictionary[string,long]' ([System.StringComparer]::OrdinalIgnoreCase)
    $stamps = @{}
    $lastVisit = @{}
    $retryCounts = @{}
    $lastReconcile = [DateTime]::UtcNow
    $seenKeys  = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $lastTriggerCompletedUtc = $null
    $lastTriggerOutcome = 'NONE'
    $lastTriggerSignalType = ''
    $triggerCount = 0
    $startedAtUtc = (Get-Date).ToUniversalTime()

    $fsw = New-Object System.IO.FileSystemWatcher
    $fsw.Path = $SessionsRoot
    $fsw.Filter = 'rollout-*.jsonl'
    $fsw.IncludeSubdirectories = $true
    $fsw.NotifyFilter = ([System.IO.NotifyFilters]::LastWrite -bor [System.IO.NotifyFilters]::Size -bor [System.IO.NotifyFilters]::FileName)
    $fsw.InternalBufferSize = 32768

    $pendingPaths = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
    $evName = 'CcCodexFsw_' + [guid]::NewGuid().ToString('N')
    $evCreated = Register-ObjectEvent -InputObject $fsw -EventName 'Created' -SourceIdentifier ($evName + '_C') -MessageData $pendingPaths -Action {
        if ($null -ne $EventArgs -and (-not [string]::IsNullOrWhiteSpace($EventArgs.FullPath))) {
            $Event.MessageData.Enqueue($EventArgs.FullPath)
        }
    }
    $evChanged = Register-ObjectEvent -InputObject $fsw -EventName 'Changed' -SourceIdentifier ($evName + '_M') -MessageData $pendingPaths -Action {
        if ($null -ne $EventArgs -and (-not [string]::IsNullOrWhiteSpace($EventArgs.FullPath))) {
            $Event.MessageData.Enqueue($EventArgs.FullPath)
        }
    }
    $evRename = Register-ObjectEvent -InputObject $fsw -EventName Renamed -SourceIdentifier ($evName+'_R') -MessageData $pendingPaths -Action {
        $Event.MessageData.Enqueue($EventArgs.FullPath)
    }
    $evError = Register-ObjectEvent -InputObject $fsw -EventName Error -SourceIdentifier ($evName+'_E') -MessageData $pendingPaths -Action {
        $Event.MessageData.Enqueue('!RESCAN')
    }

    try {
        $fsw.EnableRaisingEvents = $true
        # Reconcile tails after subscription. Ignore pre-start events even if still fresh.
        $pendingPaths.Enqueue('!RESCAN')
        Write-WatcherStatusFile -Path $StatusFilePath -State 'RUNNING' -LastNote 'Watching Desktop events.' -Config $cfg
        $phase='EVENT_LOOP'
        while ($true) {
            $clock=[datetime]::UtcNow
            if ($clock -ge $nextHeartbeat) {
                $health=if ($configSuspended) {'CONFIG_INVALID: triggers suspended.'} elseif ($deferred.Count) {'Waiting for busy pipeline.'} else {'Watching Desktop events.'}
                Write-WatcherStatusFile -Path $StatusFilePath -State RUNNING -LastNote $health -Config $cfg -TriggerCount $triggerCount
                $nextHeartbeat=$clock.AddSeconds(15)
            }
            if ((Test-Path -LiteralPath $StopFilePath) -and [IO.File]::ReadAllText($StopFilePath) -ceq $script:WatcherInstance) {
                Remove-Item -LiteralPath $StopFilePath -Force -ErrorAction SilentlyContinue
                Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_STOP' -Message "Received graceful stop signal (PID=$PID)." -MaxLogBytes $cfg.MaxLogBytes
                break
            }
            if ($MaxRuntimeSeconds -gt 0 -and (((Get-Date).ToUniversalTime() - $startedAtUtc).TotalSeconds -ge $MaxRuntimeSeconds)) {
                Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_STOP' -Message "Reached MaxRuntimeSeconds=$MaxRuntimeSeconds (PID=$PID)." -MaxLogBytes $cfg.MaxLogBytes
                break
            }

            $batch = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            foreach($due in @(Get-CcDueWatcherPaths $deferred $clock)) { [void]$batch.Add($due) }
            $item = $null
            $rescan = ([DateTime]::UtcNow - $lastReconcile).TotalSeconds -gt 60
            while ($pendingPaths.TryDequeue([ref]$item)) {
                if ($item -ceq '!RESCAN') { $rescan = $true; continue }
                if ($item) { [void]$batch.Add($item) }
                if ($batch.Count -ge 256) { break }
            }
            if ($rescan) {
                $lastReconcile = [DateTime]::UtcNow
                if (!$fsw.EnableRaisingEvents) { $fsw.EnableRaisingEvents = $true }
                Get-ChildItem -LiteralPath $SessionsRoot -Recurse -File -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue |
                    Where-Object { $_.LastWriteTimeUtc -ge $lastReconcile.AddMinutes(-5) } |
                    ForEach-Object { [void]$batch.Add($_.FullName) }
                foreach ($key in @($lastVisit.Keys)) {
                    if ($lastVisit[$key] -lt $lastReconcile.AddHours(-1)) {
                        $lastVisit.Remove($key); $stamps.Remove($key); $retryCounts.Remove($key); [void]$offsets.Remove($key)
                    }
                }
                if ($seenKeys.Count -gt 4096) { $seenKeys.Clear() }
            }
            if ($batch.Count -eq 0) {
                Start-Sleep -Milliseconds 400
                continue
            }

            # Hot-reload config on active event so GUI edits apply immediately
            try { $cfg = Read-CcAutoSwitchConfig -ConfigPath $ConfigPath -RequireExisting; $configSuspended=$false } catch {
                $configSuspended=$true
                $deferred.Clear()
                Write-WatcherStatusFile -Path $StatusFilePath -State 'RUNNING' -LastNote 'CONFIG_INVALID: triggers suspended.' -TriggerCount $triggerCount
                Start-Sleep -Milliseconds 800
                continue
            }
            foreach ($fp in $batch) {
              try {
                if ((Test-Path -LiteralPath $StopFilePath) -and [IO.File]::ReadAllText($StopFilePath) -ceq $script:WatcherInstance) { break }
                $retry=$deferred[$fp]
                if ($retry -and $retry.Next -gt [datetime]::UtcNow) { continue }
                # Retain the cursor on transient read errors, with the original expiry.
                if ($retry) { $retry.Next=[datetime]::UtcNow.AddSeconds(2) }
                if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) { continue }
                $lastVisit[$fp] = [DateTime]::UtcNow
                $meta = Read-RolloutSessionOriginator -FilePath $fp
                if ($meta.Originator -cne 'Codex Desktop' -or !$meta.ThreadId) { continue }
                $prevOff = if ($offsets.ContainsKey($fp)) { [long]$offsets[$fp] } else { -1L }
                $prevStamp=[string]$stamps[$fp]
                if ($retry -and $retry.Until -gt [datetime]::UtcNow) {
                    $prevOff=[long]$retry.Offset
                    $prevStamp=[string]$retry.Stamp
                }
                $delta = Read-RolloutAppendedLines -FilePath $fp -LastOffset $prevOff -PreviousStamp $prevStamp -InitialTailBytes 2097152
                if ($delta.Oversized) { Write-CcRotatedLog $LogPath 'WATCHER_SKIP' 'Oversized JSONL record skipped.' $cfg.MaxLogBytes }
                $nowUtc = [datetime]::UtcNow
                $sig = Inspect-RolloutLinesForQuotaTrigger `
                    -Lines $delta.Lines `
                    -ThreadId ([string]$meta.ThreadId) `
                    -Originator ([string]$meta.Originator) `
                    -Config $cfg `
                    -NotBeforeUtc $startedAtUtc `
                    -NowUtc $nowUtc
                $deferred.Remove($fp)
                $offsets[$fp] = $delta.NewOffset
                $stamps[$fp] = $delta.Stamp
                $retryCounts.Remove($fp)
                if ($delta.More) { $pendingPaths.Enqueue($fp) }
                if (-not [bool]$sig.Triggered) { continue }
                # An old replay cursor cannot authorize a different, older signal after replacement.
                if ($retry -and $sig.DedupKey -cne $retry.Key -and $sig.EventUtc -le $retry.Until.AddSeconds(-120)) { continue }
                if ($retry -and $sig.DedupKey -ceq $retry.Key) {
                    $guardFile=$LatchFilePath+'.guard'
                    if (Test-Path -LiteralPath $guardFile) {
                        try {
                            $lastSwitchUtc=[datetime]::ParseExact([IO.File]::ReadAllText($guardFile),'o',[cultureinfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                        } catch { continue }
                        if ($sig.EventUtc -le $lastSwitchUtc) { continue }
                    }
                }

                $latchLocked = Test-IsAutoSwitchLatchLocked -Path $LatchFilePath
                $mutexBusy = if ($DryRunWatcher) { $false } else { Test-IsSwitchMutexCurrentlyBusy }
                $dec = Test-WatcherShouldTriggerPipeline `
                    -Signal $sig `
                    -Config $cfg `
                    -NowUtc $nowUtc `
                    -LastTriggerCompletedUtc $lastTriggerCompletedUtc `
                    -SeenDedupKeys $seenKeys `
                    -LatchIsLocked $latchLocked `
                    -SwitchMutexBusy $mutexBusy `
                    -LastTriggerOutcome $lastTriggerOutcome `
                    -LastTriggerSignalType $lastTriggerSignalType

                if (-not [bool]$dec.ShouldTrigger) {
                    if (Set-CcWatcherDeferral $deferred $fp $sig $nowUtc $dec.SkipReason $prevOff $prevStamp) {
                        if (!$retry) { Write-CcRotatedLog $LogPath 'WATCHER_DEFER' 'Busy pipeline. Rechecking fresh signal.' $cfg.MaxLogBytes }
                        continue
                    }
                    Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_SKIP' -Message ("Signal=$($sig.SignalType) skipped: $($dec.SkipReason)") -MaxLogBytes $cfg.MaxLogBytes
                    continue
                }

                [void]$seenKeys.Add([string]$sig.DedupKey)
                $triggerCount++
                Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_TRIGGER' -Message ("Signal=$($sig.SignalType) | $($sig.Reason)") -MaxLogBytes $cfg.MaxLogBytes
                Write-WatcherStatusFile -Path $StatusFilePath -State 'RUNNING' -LastNote ("Triggered: $($sig.SignalType)") -Config $cfg -TriggerCount $triggerCount

                if ($DryRunWatcher) {
                    $lastTriggerCompletedUtc = (Get-Date).ToUniversalTime()
                    $lastTriggerOutcome = 'SWITCHED'
                    $lastTriggerSignalType = [string]$sig.SignalType
                    Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_DRYRUN' -Message ("DryRunWatcher: would invoke pipeline with threshold=$($cfg.QuotaThresholdOperator) $($cfg.QuotaThresholdPercent)% mode=$($cfg.ContinuationMode)") -MaxLogBytes $cfg.MaxLogBytes
                    continue
                }

                # Invoke full verified auto-switch + restart + continuation pipeline
                $pArgs = @(
                    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PipelineScriptPath,
                    '-Apply', '-UnattendedAutoSwitch',
                    '-QuotaThresholdPercent', ([string]$cfg.QuotaThresholdPercent),
                    '-QuotaThresholdOperator', ([string]$cfg.QuotaThresholdOperator),
                    '-TaskLookbackMinutes', ([string]$cfg.TaskLookbackMinutes),
                    '-WatcherCooldownSeconds', ([string]$cfg.WatcherCooldownSeconds),
                    '-LatchFilePath', $LatchFilePath
                )
                if ([string]$sig.SignalType -ceq 'USAGE_LIMIT_EXCEEDED') {
                    $pArgs += @('-BypassQuotaGateOnRecentUsageLimit','-TriggerEventKey',([string]$sig.DedupKey))
                } elseif ($sig.SignalType -ceq 'QUOTA_THRESHOLD_REACHED') {
                    $pArgs += @('-TriggerEventKey',([string]$sig.TriggerEventKey))
                } else {
                    throw 'UNKNOWN_SIGNAL_TYPE'
                }
                $pArgs += @(Get-CcAutoContinuationArguments $cfg)
                if ([bool]$cfg.IncludeAbortedTasks)      { $pArgs += '-IncludeAbortedTasks' }
                if ([bool]$cfg.RestoreWindowIfMinimized) { $pArgs += '-RestoreWindowIfMinimized' }

                $runOutcome = 'SWITCHED'
                Write-WatcherStatusFile -Path $StatusFilePath -State RUNNING -LastNote 'PIPELINE_ACTIVE' -Config $cfg -TriggerCount $triggerCount
                try {
                    $outLines = & (Join-Path $PSHOME 'powershell.exe') @pArgs 2>&1
                    $ec = $LASTEXITCODE
                    $statusLine = Get-CcPipelineSummary $outLines
                    Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_RESULT' -Message ("ExitCode=$ec | $statusLine") -MaxLogBytes $cfg.MaxLogBytes
                    Write-WatcherStatusFile -Path $StatusFilePath -State 'RUNNING' -LastNote ("Last run exit=$ec ($($sig.SignalType))") -Config $cfg -TriggerCount $triggerCount
                    # A second instance can win after our non-blocking mutex check.
                    # Only this exact pre-entry rejection is safe to reconsider.
                    if ((Test-CcPipelineCollision $ec $statusLine) -and
                        (Set-CcWatcherDeferral $deferred $fp $sig ([datetime]::UtcNow) 'CONCURRENT_RUN_BLOCKED' $prevOff $prevStamp)) {
                        [void]$seenKeys.Remove([string]$sig.DedupKey)
                        continue
                    }
                    if ($ec -eq 0 -and $statusLine -match 'Status=NO_SWITCH_NEEDED') {
                        $runOutcome = 'NO_SWITCH'
                    } elseif ($ec -eq 0) {
                        $runOutcome = 'SWITCHED'
                    } elseif ($statusLine -match 'Status=(BLOCKED|FAILED|ABORTED)' -and (-not (Test-IsAutoSwitchLatchLocked -Path $LatchFilePath))) {
                        $runOutcome = 'FAILED_PRECHECK'
                    } else {
                        $runOutcome = 'SWITCHED'
                    }
                } catch {
                    $runOutcome = 'FAILED_PRECHECK'
                    Write-CcRotatedLog -LogPath $LogPath -Tag 'WATCHER_ERROR' -Message 'Pipeline invocation failed.' -MaxLogBytes $cfg.MaxLogBytes
                }

                $lastTriggerCompletedUtc = (Get-Date).ToUniversalTime()
                $lastTriggerOutcome = $runOutcome
                $lastTriggerSignalType = [string]$sig.SignalType
                $pendingPaths.Enqueue('!RESCAN')
              } catch {
                if (!$retryCounts.ContainsKey($fp)) { $retryCounts[$fp] = 0 }
                $retryCounts[$fp]++
                if ($retryCounts[$fp] -le 3) { Start-Sleep -Milliseconds 150; $pendingPaths.Enqueue($fp) }
                Write-WatcherStatusFile -Path $StatusFilePath -State RUNNING -LastNote 'EVENT_READ_FAILED' -Config $cfg -TriggerCount $triggerCount
              }
            }
        }
    } finally {
        foreach ($suffix in @('_R','_E')) { Unregister-Event -SourceIdentifier ($evName + $suffix) -ErrorAction SilentlyContinue }
        foreach ($job in @($evRename,$evError)) { Remove-Job -Id $job.Id -Force -ErrorAction SilentlyContinue }
        Unregister-Event -SourceIdentifier ($evName + '_C') -ErrorAction SilentlyContinue
        Unregister-Event -SourceIdentifier ($evName + '_M') -ErrorAction SilentlyContinue
        if ($null -ne $evCreated) { Remove-Job -Id $evCreated.Id -Force -ErrorAction SilentlyContinue }
        if ($null -ne $evChanged) { Remove-Job -Id $evChanged.Id -Force -ErrorAction SilentlyContinue }
        $fsw.EnableRaisingEvents = $false
        $fsw.Dispose()
    }
    Write-WatcherStatusFile -Path $StatusFilePath -State 'STOPPED' -LastNote 'Watcher stopped cleanly.' -Config $cfg -TriggerCount $triggerCount
} catch {
    if ($wAcquired) {
        $failType=$_.Exception.GetType().Name
        if ($failType -cnotmatch '^[A-Za-z0-9_]{1,64}$') { $failType='UNKNOWN' }
        $failure="WATCHER_FAILED phase=$phase line=$($_.InvocationInfo.ScriptLineNumber) type=$failType"
        try { Write-WatcherStatusFile -Path $StatusFilePath -State FAILED -LastNote $failure -Config $cfg -TriggerCount $triggerCount } catch {}
        try { Write-CcRotatedLog -LogPath $LogPath -Tag WATCHER_ERROR -Message $failure } catch {}
    }
    exit 1
} finally {
    if ($wAcquired) { try { $wMutex.ReleaseMutex() } catch {} }
    $wMutex.Dispose()
}
