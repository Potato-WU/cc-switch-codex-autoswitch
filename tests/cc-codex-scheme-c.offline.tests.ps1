# Comprehensive offline unit tests + isolated temp-folder FileSystemWatcher test for Scheme C:
#   - cc-codex-config.ps1 (strict validation, atomic read/write, bounded log rotation, email redaction)
#   - cc-codex-realtime-watcher.ps1 (delta parsing, custom threshold <= and <, usage_limit_exceeded,
#     non-300m weekly window ignored, non-Desktop originator ignored, stale timestamp ignored,
#     dedup, cooldown, latch locked, mutex busy, AND live FileSystemWatcher on temp folder in -DryRunWatcher)
#   - cc-codex-control-center.ps1 (status & latch helpers)
# Touches NO real ~/.codex/sessions, NO real CC Switch, NO production scripts, NO Windows scheduled tasks.
# Pure 7-bit ASCII source.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptsDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'
if (-not (Test-Path -LiteralPath $scriptsDir)) { $scriptsDir = $PSScriptRoot }

. (Join-Path $scriptsDir 'cc-codex-config.ps1')
. (Join-Path $scriptsDir 'cc-codex-realtime-watcher.ps1') -LoadFunctionsOnly
. (Join-Path $scriptsDir 'cc-codex-control-center.ps1') -LoadFunctionsOnly

$script:PassedAssertions = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
    $script:PassedAssertions++
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -cne $Expected) { throw "ASSERTION FAILED: $Message (Expected='$Expected', Actual='$Actual')" }
    $script:PassedAssertions++
}

function Assert-Throws {
    param([scriptblock]$Block, [string]$ExpectedSubstr, [string]$Message)
    $threw = $false
    $msg = ''
    try { & $Block } catch { $threw = $true; $msg = $_.Exception.Message }
    if (-not $threw) { throw "ASSERTION FAILED: $Message (did not throw)" }
    if ($ExpectedSubstr -ne '' -and (-not $msg.Contains($ExpectedSubstr))) {
        throw "ASSERTION FAILED: $Message (expected substring '$ExpectedSubstr', got '$msg')"
    }
    $script:PassedAssertions++
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cc_scheme_c_test_" + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempRoot -Force)

try {
    # ==========================================================================
    # GROUP 1: Config Validation, Atomic Persistence & Bounded Log Rotation
    # ==========================================================================
    $cfgPath = Join-Path $tempRoot 'config.json'
    $defCfg = Read-CcAutoSwitchConfig -ConfigPath $cfgPath
    Assert-Equal $defCfg.QuotaThresholdPercent 10 '1A: default threshold 10'
    Assert-Equal $defCfg.QuotaThresholdOperator 'LessThanOrEqual' '1A: default operator LessThanOrEqual'
    Assert-Equal $defCfg.ContinuationMode 'DesktopUiResume' '1A: default mode DesktopUiResume'

    $custom = [pscustomobject]@{
        QuotaThresholdPercent    = 15
        QuotaThresholdOperator   = 'LessThan'
        TriggerOnUsageLimitError = $true
        ContinuationMode         = 'ExecResume'
        IncludeAbortedTasks      = $false
        RestoreWindowIfMinimized = $true
        WatcherCooldownSeconds   = 240
        ScheduleIntervalMinutes  = 60
        MaxLogBytes              = 131072
    }
    $saved = Write-CcAutoSwitchConfig -ConfigPath $cfgPath -Config $custom
    $reloaded = Read-CcAutoSwitchConfig -ConfigPath $cfgPath
    Assert-Equal $reloaded.QuotaThresholdPercent 15 '1B: persisted custom threshold 15'
    Assert-Equal $reloaded.QuotaThresholdOperator 'LessThan' '1B: persisted operator LessThan'
    Assert-Equal $reloaded.ContinuationMode 'ExecResume' '1B: persisted mode ExecResume'
    Assert-Equal $reloaded.WatcherCooldownSeconds 240 '1B: persisted cooldown 240'
    Assert-Equal $reloaded.ScheduleIntervalMinutes 60 '1B: persisted interval 60'

    # Negative validation: zero silent clamping!
    Assert-Throws { Parse-StrictIntInRange -RawValue '' -MinValue 1 -MaxValue 99 -FieldName 'T' } 'VALIDATION_ERROR' '1C: empty rejected'
    Assert-Throws { Parse-StrictIntInRange -RawValue '0' -MinValue 1 -MaxValue 99 -FieldName 'T' } 'VALIDATION_ERROR' '1C: 0 rejected'
    Assert-Throws { Parse-StrictIntInRange -RawValue '100' -MinValue 1 -MaxValue 99 -FieldName 'T' } 'VALIDATION_ERROR' '1C: 100 rejected'
    Assert-Throws { Parse-StrictIntInRange -RawValue '10.5' -MinValue 1 -MaxValue 99 -FieldName 'T' } 'VALIDATION_ERROR' '1C: float rejected'
    Assert-Throws { Parse-StrictIntInRange -RawValue 'abc' -MinValue 1 -MaxValue 99 -FieldName 'T' } 'VALIDATION_ERROR' '1C: alpha rejected'
    Assert-Throws { Parse-StrictIntInRange -RawValue '10081' -MinValue 1 -MaxValue 10080 -FieldName 'I' } 'VALIDATION_ERROR' '1C: 10081 interval rejected'
    Assert-Throws { Test-AndNormalizeCcAutoSwitchConfig -RawConfig ([pscustomobject]@{ QuotaThresholdOperator = 'Equals' }) } 'VALIDATION_ERROR' '1C: bad operator rejected'
    Assert-Throws { Test-AndNormalizeCcAutoSwitchConfig -RawConfig ([pscustomobject]@{ ContinuationMode = 'FakeMode' }) } 'VALIDATION_ERROR' '1C: bad continuation mode rejected'

    # Bounded log rotation + email redaction
    $logPath = Join-Path $tempRoot 'rot.log'
    Write-CcRotatedLog -LogPath $logPath -Tag 'TEST' -Message 'Never leak secret.user@example.invalid here' -MaxLogBytes 8192
    $logTxt1 = Get-Content -LiteralPath $logPath -Raw -Encoding UTF8
    Assert-True (-not $logTxt1.Contains('secret.user@example.invalid')) '1D: email redacted from log'
    Assert-True $logTxt1.Contains('[REDACTED_ACCOUNT]') '1D: redaction marker written'
    for ($i = 0; $i -lt 120; $i++) {
        Write-CcRotatedLog -LogPath $logPath -Tag 'ROT' -Message ("Entry $i " + ('x' * 120)) -MaxLogBytes 8192
    }
    $rotLen = (Get-Item -LiteralPath $logPath).Length
    Assert-True ($rotLen -le 8192) "1E: rotated log stays strictly <= MaxLogBytes (actual=$rotLen)"
    # Same helper, separate runspaces, private log and path-specific mutex.
    $parallelLog = Join-Path $tempRoot 'parallel.log'
    $library = Join-Path $scriptsDir 'cc-codex-config.ps1'
    $workers = @()
    try {
        foreach ($number in 1..3) {
            $worker = [powershell]::Create()
            [void]$worker.AddScript({
                param($helper,$file,$idx)
                . $helper
                foreach ($n in 1..60) { Write-CcRotatedLog $file 'SYNTH' ("row-$idx-$n " + ('x'*90)) 8192 }
            }).AddArgument($library).AddArgument($parallelLog).AddArgument($number)
            $workers += [pscustomobject]@{ Worker=$worker; Handle=$worker.BeginInvoke() }
        }
        foreach ($pair in $workers) {
            [void]$pair.Worker.EndInvoke($pair.Handle)
            Assert-True (!$pair.Worker.HadErrors) 'Concurrent writer completed'
        }
    } finally { foreach ($pair in $workers) { $pair.Worker.Dispose() } }
    Assert-True ((Get-Item -LiteralPath $parallelLog).Length -le 8192) 'Parallel rotation capped'
    $parallelLines = [IO.File]::ReadAllLines($parallelLog)
    Assert-True ($parallelLines.Count -gt 0) 'Parallel rotation retained data'
    Assert-True (@($parallelLines | Where-Object { $_ -notmatch '\[SYNTH\] row-\d+-\d+ x{90}$' }).Count -eq 0) 'No torn lines'

    # ==========================================================================
    # GROUP 2: Real-Time Rollout Delta Parser (Thresholds, Operators, Usage Limit)
    # ==========================================================================
    $nowUtc = [datetime]::new(2026, 12, 28, 1, 30, 0, [System.DateTimeKind]::Utc)
    $freshTs = '2026-12-28T01:29:50.000Z'
    $staleTs = '2026-12-28T01:20:00.000Z'

    function New-TokenLine {
        param([string]$Ts, [double]$UsedPct, [int]$WinMin = 300)
        return (@{
            timestamp = $Ts; type = 'event_msg'
            payload   = @{ type = 'token_count'; rate_limits = @{ limit_id = 'codex'; primary = @{ used_percent = $UsedPct; window_minutes = $WinMin } } }
        } | ConvertTo-Json -Compress -Depth 6)
    }

    function New-UsageLimitLine {
        param([string]$Ts, [string]$TurnId)
        return (@{
            timestamp = $Ts; type = 'event_msg'
            payload   = @{ type = 'task_complete'; turn_id = $TurnId; last_agent_message = $null; error = @{ message = 'You have hit your usage limit.'; codex_error_info = 'usage_limit_exceeded' } }
        } | ConvertTo-Json -Compress -Depth 6)
    }

    $cfgLe10 = Test-AndNormalizeCcAutoSwitchConfig -RawConfig ([pscustomobject]@{ QuotaThresholdPercent = 10; QuotaThresholdOperator = 'LessThanOrEqual' })
    $cfgLt10 = Test-AndNormalizeCcAutoSwitchConfig -RawConfig ([pscustomobject]@{ QuotaThresholdPercent = 10; QuotaThresholdOperator = 'LessThan' })
    $cfgLe20 = Test-AndNormalizeCcAutoSwitchConfig -RawConfig ([pscustomobject]@{ QuotaThresholdPercent = 20; QuotaThresholdOperator = 'LessThanOrEqual' })

    # used_percent = 90.0 -> remaining = 10.0%
    $ln90 = New-TokenLine -Ts $freshTs -UsedPct 90.0
    $s2A = Inspect-RolloutLinesForQuotaTrigger -Lines @($ln90) -ThreadId 'tid-1' -Originator 'Codex Desktop' -Config $cfgLe10 -NowUtc $nowUtc
    Assert-True $s2A.Triggered '2A: 90% used (10% rem) triggers <= 10%'
    Assert-Equal $s2A.SignalType 'QUOTA_THRESHOLD_REACHED' '2A: signal type'
    $kt = 'QT.' + $s2A.EventUtc.Ticks + '.' + (Get-CcLimitEventKey 'tid-1' 'QT:' $s2A.EventUtc)
    Assert-Equal $s2A.TriggerEventKey $kt 'Quota uses the exact originating thread and timestamp'
    $foreign = Inspect-RolloutLinesForQuotaTrigger @($ln90) 'tid-2' 'Codex Desktop' $cfgLe10 $nowUtc
    Assert-True ($foreign.TriggerEventKey -cne $kt) 'Different thread cannot reuse the same quota key'
    $withTurn = $ln90 | ConvertFrom-Json
    $withTurn.payload | Add-Member -NotePropertyName turn_id -NotePropertyValue 'fake-turn'
    $withSignal = Inspect-RolloutLinesForQuotaTrigger @(($withTurn | ConvertTo-Json -Depth 8 -Compress)) 'tid-1' 'Codex Desktop' $cfgLe10 $nowUtc
    $turnKey = 'QT.' + $s2A.EventUtc.Ticks + '.' + (Get-CcLimitEventKey 'tid-1' 'QT:fake-turn' $s2A.EventUtc)
    Assert-Equal $withSignal.TriggerEventKey $turnKey 'Quota event carries the original turn if present'
    Assert-True ($withSignal.TriggerEventKey -cne $kt) 'Known turn cannot downgrade to thread-only matching'
    Assert-True ($withSignal.TriggerEventKey -notmatch 'tid-1|fake-turn') 'Event key contains no clear-text identifier'
    # Exercise the production watcher -> pipeline event key contract with fake data only.
    & {
        . (Join-Path $scriptsDir 'cc-codex-auto-switch-and-restart.ps1') -LoadFunctionsOnly
        $account = 'aaaabbbbcccc'
        $tid = '11111111-1111-1111-1111-111111111111'
        $other = '22222222-2222-2222-2222-222222222222'
        $item = [pscustomobject]@{ThreadId=$tid; State='IN_PROGRESS'; UnfinishedTurnId='fake-turn'
            LastEventTimestampUtc=$nowUtc.AddSeconds(-30); LimitAccountHash=$account}
        foreach ($sample in @($ln90, ($withTurn | ConvertTo-Json -Depth 8 -Compress))) {
            $signal = Inspect-RolloutLinesForQuotaTrigger @($sample) $tid 'Codex Desktop' $cfgLe10 $nowUtc
            $wrong = $item.PSObject.Copy()
            $wrong.ThreadId = $other
            Assert-True (Test-CcTaskEvent $item $signal.TriggerEventKey $nowUtc ([datetime]::MinValue) $account) 'Quota key accepted by consumer for A'
            Assert-True (!(Test-CcTaskEvent $wrong $signal.TriggerEventKey $nowUtc ([datetime]::MinValue) $account)) 'Quota key rejects B'
            Assert-True (!(Test-CcTaskEvent $item $signal.TriggerEventKey $nowUtc $nowUtc $account)) 'Quota key predating switch rejected'
            Assert-True (!(Test-CcTaskEvent $item $signal.TriggerEventKey $nowUtc.AddSeconds(121) ([datetime]::MinValue) $account)) 'Expired quota key rejected'
        }
        $item.UnfinishedTurnId='other-turn'
        Assert-True (!(Test-CcTaskEvent $item $signal.TriggerEventKey $nowUtc ([datetime]::MinValue) $account)) 'Same UUID, different quota turn rejected'
        $ul = Inspect-RolloutLinesForQuotaTrigger @((New-UsageLimitLine $freshTs 'fake-turn')) $tid 'Codex Desktop' $cfgLe10 $nowUtc
        $item.State='FAILED_USAGE_LIMIT'
        $item.LastEventTimestampUtc=$ul.EventUtc
        Assert-True (!(Test-CcTaskEvent $item $ul.DedupKey $nowUtc ([datetime]::MinValue) $account)) 'Different limit turn rejected'
        $item.UnfinishedTurnId='fake-turn'
        Assert-True (Test-CcTaskEvent $item $ul.DedupKey $nowUtc ([datetime]::MinValue) $account) 'Original limit turn identified'
        Assert-True (!(Test-CcTaskEvent $item $ul.DedupKey $nowUtc ([datetime]::MinValue) 'dddddddddddd')) 'Other account rejected'
        $item.ThreadId=$other
        Assert-True (!(Test-CcTaskEvent $item $ul.DedupKey $nowUtc ([datetime]::MinValue) $account)) 'Other thread cannot claim limit event'
    }

    $s2B = Inspect-RolloutLinesForQuotaTrigger -Lines @($ln90) -ThreadId 'tid-1' -Originator 'Codex Desktop' -Config $cfgLt10 -NowUtc $nowUtc
    Assert-True (-not $s2B.Triggered) '2B: 90% used (10% rem) does NOT trigger < 10%'

    # used_percent = 91.0 -> remaining = 9.0% triggers < 10%
    $ln91 = New-TokenLine -Ts $freshTs -UsedPct 91.0
    $s2C = Inspect-RolloutLinesForQuotaTrigger -Lines @($ln91) -ThreadId 'tid-1' -Originator 'Codex Desktop' -Config $cfgLt10 -NowUtc $nowUtc
    Assert-True $s2C.Triggered '2C: 91% used (9% rem) triggers < 10%'

    # Custom threshold <= 20%: used_percent = 82.0 (18% rem) triggers!
    $ln82 = New-TokenLine -Ts $freshTs -UsedPct 82.0
    $s2D = Inspect-RolloutLinesForQuotaTrigger -Lines @($ln82) -ThreadId 'tid-1' -Originator 'Codex Desktop' -Config $cfgLe20 -NowUtc $nowUtc
    Assert-True $s2D.Triggered '2D: 82% used (18% rem) triggers custom <= 20%'

    # Weekly window (10080 min) must NEVER trigger!
    $lnWeekly = New-TokenLine -Ts $freshTs -UsedPct 99.0 -WinMin 10080
    $s2E = Inspect-RolloutLinesForQuotaTrigger -Lines @($lnWeekly) -ThreadId 'tid-1' -Originator 'Codex Desktop' -Config $cfgLe10 -NowUtc $nowUtc
    Assert-True (-not $s2E.Triggered) '2E: weekly window (10080m) NEVER triggers'

    # Non-Codex-Desktop originator must NEVER trigger!
    $s2F = Inspect-RolloutLinesForQuotaTrigger -Lines @($ln91) -ThreadId 'tid-1' -Originator 'Skydive' -Config $cfgLe10 -NowUtc $nowUtc
    Assert-True (-not $s2F.Triggered) '2F: Skydive originator ignored'

    # Stale timestamp (>120s old) must NEVER trigger!
    $lnStale = New-TokenLine -Ts $staleTs -UsedPct 95.0
    $s2G = Inspect-RolloutLinesForQuotaTrigger -Lines @($lnStale) -ThreadId 'tid-1' -Originator 'Codex Desktop' -Config $cfgLe10 -NowUtc $nowUtc
    Assert-True (-not $s2G.Triggered) '2G: stale event >120s old ignored'

    # usage_limit_exceeded triggers immediately even when token_count was still 75% used!
    $lnUl = New-UsageLimitLine -Ts $freshTs -TurnId 'turn-ul-99'
    $s2H = Inspect-RolloutLinesForQuotaTrigger -Lines @((New-TokenLine -Ts $freshTs -UsedPct 75.0), $lnUl) -ThreadId 'tid-1' -Originator 'Codex Desktop' -Config $cfgLe10 -NowUtc $nowUtc
    Assert-True $s2H.Triggered '2H: usage_limit_exceeded triggers immediately'
    Assert-Equal $s2H.SignalType 'USAGE_LIMIT_EXCEEDED' '2H: exact signal type'

    # ==========================================================================
    # GROUP 3: Debounce, Dedup, Cooldown, Latch & Mutex Guards
    # ==========================================================================
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $d3A = Test-WatcherShouldTriggerPipeline -Signal $s2A -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc $null -SeenDedupKeys $seen
    Assert-True $d3A.ShouldTrigger '3A: fresh valid signal triggers'

    [void]$seen.Add($s2A.DedupKey)
    $d3B = Test-WatcherShouldTriggerPipeline -Signal $s2A -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc $null -SeenDedupKeys $seen
    Assert-Equal $d3B.SkipReason 'DUPLICATE_EVENT_KEY' '3B: duplicate key skipped'

    $seen2 = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $d3C = Test-WatcherShouldTriggerPipeline -Signal $s2A -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc ($nowUtc.AddSeconds(-40)) -SeenDedupKeys $seen2
    Assert-Equal $d3C.SkipReason 'COOLDOWN_ACTIVE' '3C: cooldown blocks storm within 180s'

    $d3D = Test-WatcherShouldTriggerPipeline -Signal $s2A -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc ($nowUtc.AddSeconds(-200)) -SeenDedupKeys $seen2
    Assert-True $d3D.ShouldTrigger '3D: allows trigger after cooldown expires'

    $d3E = Test-WatcherShouldTriggerPipeline -Signal $s2A -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc $null -SeenDedupKeys $seen2 -LatchIsLocked $true
    Assert-Equal $d3E.SkipReason 'LATCH_LOCKED' '3E: locked safety latch blocks watcher trigger'

    $d3F = Test-WatcherShouldTriggerPipeline -Signal $s2A -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc $null -SeenDedupKeys $seen2 -SwitchMutexBusy $true
    Assert-Equal $d3F.SkipReason 'SWITCH_PIPELINE_ALREADY_RUNNING' '3F: busy switch mutex blocks duplicate trigger'

    # 3G: Failed-precheck short backoff & immediate escalation to USAGE_LIMIT_EXCEEDED
    $d3G1 = Test-WatcherShouldTriggerPipeline -Signal $s2H -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc ($nowUtc.AddSeconds(-10)) -SeenDedupKeys $seen2 -LastTriggerOutcome 'FAILED_PRECHECK' -LastTriggerSignalType 'QUOTA_THRESHOLD_REACHED'
    Assert-True $d3G1.ShouldTrigger '3G1: FAILED_PRECHECK quota signal escalates immediately to USAGE_LIMIT_EXCEEDED'
    $d3G2 = Test-WatcherShouldTriggerPipeline -Signal $s2A -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc ($nowUtc.AddSeconds(-5)) -SeenDedupKeys $seen2 -LastTriggerOutcome 'FAILED_PRECHECK' -LastTriggerSignalType 'QUOTA_THRESHOLD_REACHED'
    Assert-Equal $d3G2.SkipReason 'COOLDOWN_ACTIVE' '3G2: FAILED_PRECHECK same signal respects short backoff'
    $d3G3 = Test-WatcherShouldTriggerPipeline -Signal $s2A -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc ($nowUtc.AddSeconds(-20)) -SeenDedupKeys $seen2 -LastTriggerOutcome 'FAILED_PRECHECK' -LastTriggerSignalType 'QUOTA_THRESHOLD_REACHED'
    Assert-True $d3G3.ShouldTrigger '3G3: FAILED_PRECHECK allows retry after short backoff'
    $d3G4 = Test-WatcherShouldTriggerPipeline -Signal $s2H -Config $cfgLe10 -NowUtc $nowUtc -LastTriggerCompletedUtc ($nowUtc.AddSeconds(-10)) -SeenDedupKeys $seen2 -LastTriggerOutcome 'SWITCHED' -LastTriggerSignalType 'QUOTA_THRESHOLD_REACHED'
    Assert-Equal $d3G4.SkipReason 'COOLDOWN_ACTIVE' '3G4: actual SWITCHED outcome keeps full cooldown even on USAGE_LIMIT_EXCEEDED'

    # Hardening: invalid settings and summary containment
    foreach ($name in @('WatcherEnabled','RestoreWindowIfMinimized','IncludeAbortedTasks','TriggerOnUsageLimitError')) {
        $invalid = Get-DefaultCcAutoSwitchConfig
        $invalid.$name = 'false'
        Assert-Throws { Test-AndNormalizeCcAutoSwitchConfig $invalid } 'VALIDATION_ERROR' "Reject string boolean $name"
    }
    Assert-Throws { Test-AndNormalizeCcAutoSwitchConfig ([pscustomobject]@{ MaxLogBytes=1048577 }) } 'VALIDATION_ERROR' '1MiB cap'
    Assert-Throws { Test-AndNormalizeCcAutoSwitchConfig ([pscustomobject]@{ QuotaThresholdPercent=$null }) } 'VALIDATION_ERROR' 'Reject explicit null'
    Assert-Throws { Read-CcAutoSwitchConfig (Join-Path $tempRoot 'missing') -RequireExisting } 'CONFIG_MISSING' 'Live missing config'
    Assert-Equal (Get-CcPipelineSummary @('Detail : unwanted','Status : OK','ReasonCode : OK','TargetCardName : unwanted')) 'Status=OK ReasonCode=OK' 'summary allow list'
    $current = Get-DefaultCcAutoSwitchConfig
    $current.WatcherEnabled = $false
    [void](Write-CcAutoSwitchConfig $cfgPath $current)
    Assert-True (!(Read-CcAutoSwitchConfig $cfgPath -RequireExisting).WatcherEnabled) 'False stays false on replacement'
    Assert-True (!$current.IncludeAbortedTasks) 'No default cancellation resumes'
    Assert-Throws { Write-CcRotatedLog $logPath 'TEST' 'x' 1048577 } 'INVALID_LOG_CAP' 'Hard maximum'
    $combined = Inspect-RolloutLinesForQuotaTrigger @($lnUl,$ln91) 'tid-1' 'Codex Desktop' $cfgLe10 $nowUtc
    Assert-Equal $combined.SignalType 'USAGE_LIMIT_EXCEEDED' 'Limit wins even if a quota update follows'
    $rate = $lnUl.Replace('usage_limit_exceeded','rate_limit')
    Assert-True (!(Inspect-RolloutLinesForQuotaTrigger @($rate) 'tid-1' 'Codex Desktop' $cfgLe10 $nowUtc).Triggered) 'Temporary throttling does not authorize switching'
    $fakeTask = [pscustomobject]@{ TaskPath='\';TaskName='CC Test'; Description='CC Switch Scheme C managed v2'
        Actions=@([pscustomobject]@{Execute='fake.exe';Arguments='-file test';WorkingDirectory=''})
        Principal=[pscustomobject]@{ UserId='user';LogonType='Interactive'; RunLevel='Limited' }
        Triggers=@([pscustomobject]@{ CimClass=[pscustomobject]@{CimClassName='MSFT_TaskTimeTrigger'}; Repetition=[pscustomobject]@{Interval='PT10M'} })
    }
    Assert-CcOwnedTask $fakeTask 'CC Test' 'fake.exe' '-file test' 'user'
    Assert-Throws { Assert-CcOwnedTask $fakeTask 'CC Test' 'foreign.exe' '-file test' 'user' } 'UNMANAGED_TASK' 'Foreign task'
    Assert-Throws { Assert-CcOwnedTask $fakeTask 'CC Test' 'fake.exe' '-file test' 'other' } 'UNMANAGED_TASK' 'Foreign principal'
    Assert-Throws { Assert-CcTaskName 'Test*' } 'INVALID_TASK_NAME' 'No wildcard task selection'
    $fakeTask.Triggers += $fakeTask.Triggers[0]
    Assert-Throws { Assert-CcOwnedTask $fakeTask 'CC Test' 'fake.exe' '-file test' 'user' } 'UNMANAGED_TASK' 'Multiple triggers'

    # Task name resolution and Windows Task Scheduler Principal.UserId normalization
    $prodTaskName = -join (@(0x0043,0x0043,0x0020,0x0053,0x0077,0x0069,0x0074,0x0063,0x0068,0x0020,0x4E94,0x5C0F,0x65F6,0x989D,0x5EA6,0x68C0,0x67E5) | ForEach-Object { [char]$_ })
    Assert-Equal (Resolve-DefaultCcTaskName 'D:\fake\tests') 'CC Switch AutoSwitch Test 20261228' 'Default task name in tests dir'
    Assert-Equal (Resolve-DefaultCcTaskName 'D:\fake\prod') $prodTaskName 'Default task name in prod dir'
    Assert-CcTaskName $prodTaskName

    $localTask = [pscustomobject]@{ TaskPath='\'; TaskName='CC Test'; Description='CC Switch Scheme C managed v2'
        Actions=@([pscustomobject]@{Execute='fake.exe';Arguments='-file test';WorkingDirectory=''})
        Principal=[pscustomobject]@{ UserId='alice'; LogonType='Interactive'; RunLevel='Limited' }
        Triggers=@([pscustomobject]@{ CimClass=[pscustomobject]@{CimClassName='MSFT_TaskTimeTrigger'}; Repetition=[pscustomobject]@{Interval='PT10M'} })
    }
    Assert-CcOwnedTask $localTask 'CC Test' 'fake.exe' '-file test' "$env:COMPUTERNAME\alice"

    $curIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $sidTask = [pscustomobject]@{ TaskPath='\'; TaskName='CC Test'; Description='CC Switch Scheme C managed v2'
        Actions=@([pscustomobject]@{Execute='fake.exe';Arguments='-file test';WorkingDirectory=''})
        Principal=[pscustomobject]@{ UserId=$curIdentity.User.Value; LogonType='Interactive'; RunLevel='Limited' }
        Triggers=@([pscustomobject]@{ CimClass=[pscustomobject]@{CimClassName='MSFT_TaskTimeTrigger'}; Repetition=[pscustomobject]@{Interval='PT10M'} })
    }
    Assert-CcOwnedTask $sidTask 'CC Test' 'fake.exe' '-file test' $curIdentity.Name

    $sysTask = [pscustomobject]@{ TaskPath='\'; TaskName='CC Test'; Description='CC Switch Scheme C managed v2'
        Actions=@([pscustomobject]@{Execute='fake.exe';Arguments='-file test';WorkingDirectory=''})
        Principal=[pscustomobject]@{ UserId='SYSTEM'; LogonType='Interactive'; RunLevel='Limited' }
        Triggers=@([pscustomobject]@{ CimClass=[pscustomobject]@{CimClassName='MSFT_TaskTimeTrigger'}; Repetition=[pscustomobject]@{Interval='PT10M'} })
    }
    Assert-Throws { Assert-CcOwnedTask $sysTask 'CC Test' 'fake.exe' '-file test' "$env:COMPUTERNAME\alice" } 'UNMANAGED_TASK' 'Reject SYSTEM principal'

    $otherHostTask = [pscustomobject]@{ TaskPath='\'; TaskName='CC Test'; Description='CC Switch Scheme C managed v2'
        Actions=@([pscustomobject]@{Execute='fake.exe';Arguments='-file test';WorkingDirectory=''})
        Principal=[pscustomobject]@{ UserId='OTHERHOST\alice'; LogonType='Interactive'; RunLevel='Limited' }
        Triggers=@([pscustomobject]@{ CimClass=[pscustomobject]@{CimClassName='MSFT_TaskTimeTrigger'}; Repetition=[pscustomobject]@{Interval='PT10M'} })
    }
    Assert-Throws { Assert-CcOwnedTask $otherHostTask 'CC Test' 'fake.exe' '-file test' "$env:COMPUTERNAME\alice" } 'UNMANAGED_TASK' 'Reject OTHERHOST principal'

    $emptyOwnerTask = [pscustomobject]@{ TaskPath='\'; TaskName='CC Test'; Description='CC Switch Scheme C managed v2'
        Actions=@([pscustomobject]@{Execute='fake.exe';Arguments='-file test';WorkingDirectory=''})
        Principal=[pscustomobject]@{ UserId=''; LogonType='Interactive'; RunLevel='Limited' }
        Triggers=@([pscustomobject]@{ CimClass=[pscustomobject]@{CimClassName='MSFT_TaskTimeTrigger'}; Repetition=[pscustomobject]@{Interval='PT10M'} })
    }
    Assert-Throws { Assert-CcOwnedTask $emptyOwnerTask 'CC Test' 'fake.exe' '-file test' "$env:COMPUTERNAME\alice" } 'UNMANAGED_TASK' 'Reject empty principal'

    # Line checkpoint survives split UTF-8, truncation and same-length rewrites.
    $deltaPath = Join-Path $tempRoot 'fake-delta.jsonl'
    $bytes = [Text.Encoding]::UTF8.GetBytes(("ok`n" + [char]0x6D4B + "x`n"))
    [IO.File]::WriteAllBytes($deltaPath,[byte[]]$bytes[0..3])
    $one = Read-RolloutAppendedLines $deltaPath -1
    Assert-Equal $one.NewOffset 3 'No mid-character commit'
    Assert-Equal $one.Lines.Count 1 'No partial record'
    [IO.File]::WriteAllBytes($deltaPath,$bytes)
    $two = Read-RolloutAppendedLines $deltaPath $one.NewOffset -PreviousStamp $one.Stamp
    Assert-Equal $two.Lines[0] ([string][char]0x6D4B+'x') 'Split record recovered'
    $dup = Read-RolloutAppendedLines $deltaPath $two.NewOffset -PreviousStamp $two.Stamp
    Assert-Equal $dup.Lines.Count 0 'Duplicate event has no delta'
    [IO.File]::WriteAllBytes($deltaPath,[Text.Encoding]::ASCII.GetBytes("changed`n"))
    $changed = Read-RolloutAppendedLines $deltaPath $two.NewOffset -PreviousStamp $two.Stamp
    Assert-Equal $changed.Lines[0] 'changed' 'Replacement resets offset'
    [IO.File]::WriteAllBytes($deltaPath,[Text.Encoding]::ASCII.GetBytes("x`n"))
    $short = Read-RolloutAppendedLines $deltaPath $changed.NewOffset -PreviousStamp $changed.Stamp
    Assert-Equal $short.Lines[0] 'x' 'Truncation recovered'
    [IO.File]::WriteAllBytes($deltaPath,[Text.Encoding]::ASCII.GetBytes("abc`ndef`n"))
    $part = Read-RolloutAppendedLines $deltaPath -1 -MaxChunkBytes 5
    Assert-True $part.More 'Bounded chunk continues'
    Assert-Equal $part.NewOffset 4 'Only complete record committed'
    $next = Read-RolloutAppendedLines $deltaPath $part.NewOffset -PreviousStamp $part.Stamp
    Assert-Equal $next.Lines[0] 'def' 'Chunk continues at a full boundary'
    # GROUP 4: Isolated Live FileSystemWatcher Integration Test (-DryRunWatcher)
    # ==========================================================================
    $fakeSessDir = Join-Path $tempRoot 'fake_sessions\2026\12\28'
    [void](New-Item -ItemType Directory -Path $fakeSessDir -Force)
    $wCfgPath  = Join-Path $tempRoot 'watcher_cfg.json'
    $wLogPath  = Join-Path $tempRoot 'watcher_live.log'
    $wStatPath = Join-Path $tempRoot 'watcher_stat.json'
    $wStopPath = Join-Path $tempRoot 'watcher_stop.flag'
    $wLatch    = Join-Path $tempRoot 'watcher_latch.json'

    [void](Write-CcAutoSwitchConfig -ConfigPath $wCfgPath -Config ([pscustomobject]@{
        QuotaThresholdPercent = 12; QuotaThresholdOperator = 'LessThanOrEqual'; WatcherCooldownSeconds = 60
    }))

    $watcherScript = Join-Path $scriptsDir 'cc-codex-realtime-watcher.ps1'
    $wArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', $watcherScript,
        '-SessionsRoot', (Join-Path $tempRoot 'fake_sessions'),
        '-ConfigPath', $wCfgPath,
        '-LogPath', $wLogPath,
        '-StatusFilePath', $wStatPath,
        '-StopFilePath', $wStopPath,
        '-LatchFilePath', $wLatch,
        '-DryRunWatcher',
        '-MaxRuntimeSeconds', '15'
    )
    $wQuoted = foreach ($item in $wArgs) { '"' + $item + '"' }
    $wProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ($wQuoted -join ' ') -WindowStyle Hidden -PassThru

    # Wait up to 4s for watcher RUNNING status
    $wUp = $false
    for ($k = 0; $k -lt 20; $k++) {
        Start-Sleep -Milliseconds 200
        $stCheck = Get-CcWatcherRuntimeState -StatusFilePath $wStatPath
        if ($stCheck.IsRunning) { $wUp = $true; break }
    }
    Assert-True $wUp '4A: isolated live FileSystemWatcher came up RUNNING'

    # Create synthetic rollout file & append live 89% used (11% rem <= 12% custom threshold!)
    $synthRollout = Join-Path $fakeSessDir 'rollout-2026-12-28T01-30-00-bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb.jsonl'
    $metaLine = '{"timestamp":"2026-12-28T01:30:00.000Z","type":"session_meta","payload":{"id":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","originator":"Codex Desktop","cwd":"E:\\fake"}}'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($synthRollout, ($metaLine + "`n"), $utf8NoBom)
    Start-Sleep -Milliseconds 400
    $liveNowIso = (Get-Date).ToUniversalTime().ToString('o')
    $tokLine = New-TokenLine -Ts $liveNowIso -UsedPct 89.0
    [System.IO.File]::AppendAllText($synthRollout, ($tokLine + "`n"), $utf8NoBom)

    # Wait up to 5s for watcher to detect and log WATCHER_DRYRUN
    $detected = $false
    for ($k = 0; $k -lt 25; $k++) {
        Start-Sleep -Milliseconds 200
        if (Test-Path -LiteralPath $wLogPath) {
            $lt = Get-Content -LiteralPath $wLogPath -Raw -Encoding UTF8
            if ($lt -like '*WATCHER_TRIGGER*' -and $lt -like '*WATCHER_DRYRUN*') {
                $detected = $true
                break
            }
        }
    }
    Assert-True $detected '4B: real FileSystemWatcher detected appended 11% remaining (<=12%) within seconds'

    # Gracefully stop watcher via stop file
    $stoppedOk = Stop-CcRealtimeWatcherGracefully -StatusFilePath $wStatPath -StopFilePath $wStopPath -WaitMs 5000
    Assert-True $stoppedOk '4C: watcher exited cleanly on stop signal'
    Assert-True ($wProc.WaitForExit(2000) -and $wProc.ExitCode -eq 0) '4C: watcher process actually exited successfully'

    # Group 5: Control Center blocking codex resume CLI detection & safe PID-verified stop
    $nowCli = [datetime]::UtcNow
    $synthCliProcs = @(
        [pscustomobject]@{ ProcessId = 1001; Name = 'codex.exe'; SessionId = 1; CreationDate = $nowCli; ExecutablePath = 'C:\Program Files\WindowsApps\OpenAI.Codex\app\resources\codex.exe'; CommandLine = 'codex.exe -a never -s read-only resume --no-daemon 11111111-1111-4111-8111-111111111111 prompt' },
        [pscustomobject]@{ ProcessId = 1002; Name = 'codex.exe'; SessionId = 1; CreationDate = $nowCli; ExecutablePath = 'C:\Program Files\WindowsApps\OpenAI.Codex\app\resources\codex.exe'; CommandLine = 'codex.exe -a never -s read-only exec resume --skip-git-repo-check 22222222-2222-4222-8222-222222222222 -' },
        [pscustomobject]@{ ProcessId = 1003; Name = 'codex.exe'; SessionId = 1; CreationDate = $nowCli; ExecutablePath = 'C:\Program Files\WindowsApps\OpenAI.Codex\app\resources\codex.exe'; CommandLine = 'codex.exe app-server --listen stdio://' },
        [pscustomobject]@{ ProcessId = 1004; Name = 'codex.exe'; SessionId = 1; CreationDate = $nowCli; ExecutablePath = 'C:\Users\fake\.codex\packages\app-server-daemon\releases\0.180.0\bin\codex.exe'; CommandLine = 'codex.exe resume 33333333-3333-4333-8333-333333333333' },
        [pscustomobject]@{ ProcessId = 1005; Name = 'ChatGPT.exe'; SessionId = 1; CreationDate = $nowCli; ExecutablePath = 'C:\Program Files\WindowsApps\OpenAI.Codex\app\ChatGPT.exe'; CommandLine = 'ChatGPT.exe resume' },
        [pscustomobject]@{ ProcessId = 1006; Name = 'Code.exe'; SessionId = 1; CreationDate = $nowCli; ExecutablePath = 'C:\VSCode\Code.exe'; CommandLine = 'Code.exe resume' },
        [pscustomobject]@{ ProcessId = 1007; Name = 'codex.exe'; SessionId = 1; CreationDate = $nowCli; ExecutablePath = 'C:\Program Files\WindowsApps\OpenAI.Codex\app\resources\codex.exe'; CommandLine = '' },
        [pscustomobject]@{ ProcessId = 1008; Name = 'codex.exe'; SessionId = 2; CreationDate = $nowCli; ExecutablePath = 'C:\Program Files\WindowsApps\OpenAI.Codex\app\resources\codex.exe'; CommandLine = 'codex.exe resume 44444444-4444-4444-8444-444444444444' },
        [pscustomobject]@{ ProcessId = 1009; Name = 'codex.exe'; SessionId = 1; CreationDate = $nowCli; ExecutablePath = 'C:\Program Files\WindowsApps\OpenAI.Codex\app\resources\codex.exe'; CommandLine = 'codex.exe resume 55555555-5555-4555-8555-555555555555' }
    )
    $foundCli = @(Get-CcBlockingCodexCliProcesses -Processes $synthCliProcs -CurrentPid 1009 -CurrentSessionId 1)
    Assert-Equal $foundCli.Count 2 '5A: selects only current-session codex resume CLI processes (excludes daemon/app-server/self/other-session/empty)'
    Assert-Equal $foundCli[0].ProcessId 1001 '5A: selects interactive resume PID 1001'
    Assert-Equal $foundCli[0].Mode 'INTERACTIVE_RESUME' '5A: labels interactive resume mode'
    Assert-Equal $foundCli[1].ProcessId 1002 '5A: selects exec resume PID 1002'
    Assert-Equal $foundCli[1].Mode 'EXEC_RESUME' '5A: labels exec resume mode'

    $stopLog = [Collections.Generic.List[int]]::new()
    $stopRes = Stop-CcBlockingCodexCliProcesses -Processes $synthCliProcs -CurrentPid 1009 -CurrentSessionId 1 -StopProcessAction ({ param($t) $stopLog.Add([int]$t.ProcessId) }.GetNewClosure())
    Assert-Equal $stopRes.FoundCount 2 '5B: Stop reports FoundCount=2'
    Assert-Equal (($stopRes.StoppedPids) -join ',') '1001,1002' '5B: Stop stops only verified CLI PIDs'
    Assert-Equal $stopRes.FailedPids.Count 0 '5B: Stop reports zero failures on success'
    Assert-Equal $stopRes.SkippedCount 0 '5B: Stop reports zero skipped'

    $stopErr = Stop-CcBlockingCodexCliProcesses -Processes $synthCliProcs -CurrentPid 1009 -CurrentSessionId 1 -StopProcessAction ({ param($t) if ($t.ProcessId -eq 1002) { throw 'ACCESS_DENIED' } }.GetNewClosure())
    Assert-Equal (($stopErr.StoppedPids) -join ',') '1001' '5C: Stop records succeeded PID when sibling fails'
    Assert-Equal (($stopErr.FailedPids) -join ',') '1002' '5C: Stop records failed PID when StopProcessAction throws'

    # Group 6: Multi-task config fields (AllowMultipleTasks / MaxTasksToResume) & legacy backward compatibility
    Assert-True ([bool]$defCfg.AllowMultipleTasks -and $defCfg.MaxTasksToResume -eq 3) '6A: default config enables AllowMultipleTasks with MaxTasksToResume=3'
    $legacyCfgPath = Join-Path $tempRoot 'legacy_v1_config.json'
    [System.IO.File]::WriteAllText($legacyCfgPath, (@{
        SchemaVersion            = 1
        QuotaThresholdPercent    = 12
        QuotaThresholdOperator   = 'LessThanOrEqual'
        TriggerOnUsageLimitError = $true
        ContinuationMode         = 'DesktopUiResume'
        IncludeAbortedTasks      = $false
        RestoreWindowIfMinimized = $true
        TaskLookbackMinutes      = 60
        WatcherEnabled           = $true
        WatcherCooldownSeconds   = 60
        ScheduleIntervalMinutes  = 30
        MaxLogBytes              = 1048576
        UpdatedAtUtc             = ''
    } | ConvertTo-Json -Depth 4), [System.Text.Encoding]::UTF8)
    $legLoaded = Read-CcAutoSwitchConfig -ConfigPath $legacyCfgPath -RequireExisting
    Assert-True ([bool]$legLoaded.AllowMultipleTasks -and $legLoaded.MaxTasksToResume -eq 3) '6B: legacy v1 config without new multi-task fields still loads cleanly under -RequireExisting'
    Assert-Throws { Parse-StrictIntInRange -RawValue '0' -MinValue 1 -MaxValue 5 -FieldName 'MaxTasksToResume' } 'VALIDATION_ERROR' '6C: MaxTasksToResume=0 rejected'
    Assert-Throws { Parse-StrictIntInRange -RawValue '6' -MinValue 1 -MaxValue 5 -FieldName 'MaxTasksToResume' } 'VALIDATION_ERROR' '6C: MaxTasksToResume=6 rejected'
    Assert-Throws { Test-AndNormalizeCcAutoSwitchConfig -RawConfig ([pscustomobject]@{ AllowMultipleTasks = 'true' }) } 'VALIDATION_ERROR' '6C: string boolean for AllowMultipleTasks rejected'
    $multiCustom = Write-CcAutoSwitchConfig -ConfigPath $legacyCfgPath -Config ([pscustomobject]@{
        QuotaThresholdPercent    = 12
        QuotaThresholdOperator   = 'LessThanOrEqual'
        TriggerOnUsageLimitError = $true
        ContinuationMode         = 'DesktopUiResume'
        AllowMultipleTasks       = $false
        MaxTasksToResume         = 2
        IncludeAbortedTasks      = $false
        RestoreWindowIfMinimized = $true
        WatcherCooldownSeconds   = 60
        ScheduleIntervalMinutes  = 30
        MaxLogBytes              = 1048576
    })
    Assert-True ((-not [bool]$multiCustom.AllowMultipleTasks) -and $multiCustom.MaxTasksToResume -eq 2) '6D: custom AllowMultipleTasks=false & MaxTasksToResume=2 persisted accurately'

    Write-Output "ALL $($script:PassedAssertions) SCHEME-C CONFIG + REAL-TIME WATCHER + CONTROL CENTER ASSERTIONS PASSED (ISOLATED TEST ONLY; NO REAL CC SWITCH OR PROD SCHEDULE TOUCHED)."
    exit 0
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
