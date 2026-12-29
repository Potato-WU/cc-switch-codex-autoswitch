# Pure offline synthetic unit tests for tests\cc-codex-task-continuation.ps1
# Covers:
#   - Group 1: Rollout tail-seek parsing (IN_PROGRESS, COMPLETED, ABORTED_OR_ERROR, >1MB padded file,
#              originator filter, stale mtime exclusion)
#   - Group 2: Detection-only mode, 0 unfinished tasks -> NO_UNFINISHED_TASK, multi-task ambiguity fail-closed
#   - Group 3: Rollout-verified ExecResume continuation (new turn_id started & completed), anti-duplicate
#              ALREADY_RESUMED_EXTERNALLY guard, failure when no new turn appears, executor exception/exit!=0
#   - Group 4: QueueResume honest reporting (QUEUED_UNVERIFIED_START when rollout doesn't advance)
#   - Group 5: Zero prompt/credential/raw-email leakage in output
# Touches NO real ~/.codex/sessions, NO real codex.exe, NO auth.json.
# Pure 7-bit ASCII source.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptsDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'
if (-not (Test-Path -LiteralPath $scriptsDir)) { $scriptsDir = $PSScriptRoot }
$scriptPath = Join-Path $scriptsDir 'cc-codex-task-continuation.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) {
    throw "Continuation script not found: $scriptPath"
}

. $scriptPath -LoadFunctionsOnly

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

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cc_task_cont_test_" + [guid]::NewGuid().ToString('N'))
$sessRoot = Join-Path $tempRoot 'sessions\2026\12\28'
[void](New-Item -ItemType Directory -Path $sessRoot -Force)

try {
    function Write-SynthRollout {
        param(
            [string]$FileName,
            [string]$ThreadId,
            [string]$Originator = 'Codex Desktop',
            [string]$Cwd = 'E:\synth_ws\proj_alpha',
            [string[]]$EventLines = @(),
            [int]$PadBytes = 0,
            [AllowNull()][Nullable[datetime]]$ForceMtimeUtc = $null
        )
        $fullPath = Join-Path $sessRoot $FileName
        $metaLine = (@{
            timestamp = '2026-12-27T15:30:00.000Z'
            type      = 'session_meta'
            payload   = @{ id = $ThreadId; originator = $Originator; cwd = $Cwd; source = 'vscode' }
        } | ConvertTo-Json -Compress -Depth 4)

        $sw = [System.IO.StreamWriter]::new($fullPath, $false, [System.Text.Encoding]::UTF8)
        try {
            $sw.WriteLine($metaLine)
            if ($PadBytes -gt 0) {
                $chunk = '{"timestamp":"2026-12-27T15:35:00.000Z","type":"response_item","payload":{"type":"message","secret_prompt":"DO_NOT_LEAK_PROMPT_CONTENT_12345","pad":"' + ('x' * 4000) + '"}}'
                $written = 0
                while ($written -lt $PadBytes) {
                    $sw.WriteLine($chunk)
                    $written += ($chunk.Length + 2)
                }
            }
            foreach ($el in $EventLines) {
                $sw.WriteLine($el)
            }
        } finally {
            $sw.Dispose()
        }
        if ($null -ne $ForceMtimeUtc) {
            (Get-Item -LiteralPath $fullPath).LastWriteTimeUtc = [datetime]$ForceMtimeUtc
        }
        return $fullPath
    }

    function New-EvLine {
        param([string]$Ts, [string]$PayloadType, [string]$TurnId = '', [string]$Reason = '', $ErrorObj = $null)
        $pl = @{ type = $PayloadType }
        if ($TurnId -ne '') { $pl.turn_id = $TurnId }
        if ($Reason -ne '') { $pl.reason  = $Reason }
        if ($null -ne $ErrorObj) { $pl.error = $ErrorObj }
        return (@{ timestamp = $Ts; type = 'event_msg'; payload = $pl } | ConvertTo-Json -Compress -Depth 5)
    }

    $nowUtc = [datetime]::new(2026, 12, 27, 16, 10, 0, [System.DateTimeKind]::Utc)

    # ==========================================================================
    # GROUP 1: Tail-Seek Lifecycle Parsing & Filtering
    # ==========================================================================
    # 1A: Large >1MB rollout file with open IN_PROGRESS task_started at tail
    $fOpen = Write-SynthRollout -FileName 'rollout-2026-12-27T15-30-00-11111111-1111-1111-1111-111111111111.jsonl' `
        -ThreadId '11111111-1111-1111-1111-111111111111' `
        -PadBytes 1100000 `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T15:50:00.000Z' -PayloadType 'task_started'  -TurnId 'turn-old-1'),
            (New-EvLine -Ts '2026-12-27T15:55:00.000Z' -PayloadType 'task_complete' -TurnId 'turn-old-1'),
            (New-EvLine -Ts '2026-12-27T16:05:00.000Z' -PayloadType 'task_started'  -TurnId 'turn-open-2')
        ) -ForceMtimeUtc $nowUtc.AddMinutes(-5)

    # 1B: Completed Codex Desktop thread (must NOT be flagged)
    $fDone = Write-SynthRollout -FileName 'rollout-2026-12-27T15-40-00-22222222-2222-2222-2222-222222222222.jsonl' `
        -ThreadId '22222222-2222-2222-2222-222222222222' `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T16:00:00.000Z' -PayloadType 'task_started'  -TurnId 'turn-done-1'),
            (New-EvLine -Ts '2026-12-27T16:02:00.000Z' -PayloadType 'task_complete' -TurnId 'turn-done-1')
        ) -ForceMtimeUtc $nowUtc.AddMinutes(-8)

    # 1C: Non-Desktop originator open thread (must be excluded)
    $fOtherOrig = Write-SynthRollout -FileName 'rollout-2026-12-27T16-00-00-33333333-3333-3333-3333-333333333333.jsonl' `
        -ThreadId '33333333-3333-3333-3333-333333333333' `
        -Originator 'Skydive' `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T16:06:00.000Z' -PayloadType 'task_started' -TurnId 'turn-sky-1')
        ) -ForceMtimeUtc $nowUtc.AddMinutes(-4)

    # 1D: Aborted Codex Desktop thread (ignored by default, included with -IncludeAbortedTasks)
    $fAbort = Write-SynthRollout -FileName 'rollout-2026-12-27T16-01-00-44444444-4444-4444-4444-444444444444.jsonl' `
        -ThreadId '44444444-4444-4444-4444-444444444444' `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T16:01:00.000Z' -PayloadType 'task_started' -TurnId 'turn-ab-1'),
            (New-EvLine -Ts '2026-12-27T16:04:00.000Z' -PayloadType 'turn_aborted' -TurnId 'turn-ab-1' -Reason 'usage_limit')
        ) -ForceMtimeUtc $nowUtc.AddMinutes(-6)

    # 1E: Stale open thread from 3 hours ago (excluded by 60m lookback)
    $fStale = Write-SynthRollout -FileName 'rollout-2026-12-27T12-00-00-55555555-5555-5555-5555-555555555555.jsonl' `
        -ThreadId '55555555-5555-5555-5555-555555555555' `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T12:00:00.000Z' -PayloadType 'task_started' -TurnId 'turn-stale-1')
        ) -ForceMtimeUtc $nowUtc.AddHours(-4)

    $stOpen = Get-CodexRolloutLifecycleState -FilePath $fOpen
    Assert-Equal $stOpen.State 'IN_PROGRESS' '1A: >1MB padded file detects IN_PROGRESS at tail'
    Assert-Equal $stOpen.ThreadId '11111111-1111-1111-1111-111111111111' '1A: ThreadId from line 1'
    Assert-Equal $stOpen.UnfinishedTurnId 'turn-open-2' '1A: exact open turn_id'
    Assert-Equal $stOpen.CwdLeaf 'proj_alpha' '1A: CwdLeaf parsed'

    $stDone = Get-CodexRolloutLifecycleState -FilePath $fDone
    Assert-Equal $stDone.State 'COMPLETED' '1B: completed thread parses COMPLETED'

    # 1F: Active turn with >2.5MB of tool output AFTER task_started (exceeds 2MB window -> caught by 8MB window)
    $fHugeTail = Join-Path $sessRoot 'rollout-2026-12-27T15-50-00-77777777-7777-7777-7777-777777777777.jsonl'
    $swHuge = [System.IO.StreamWriter]::new($fHugeTail, $false, [System.Text.Encoding]::UTF8)
    try {
        $swHuge.WriteLine('{"timestamp":"2026-12-27T15:50:00.000Z","type":"session_meta","payload":{"id":"77777777-7777-7777-7777-777777777777","originator":"Codex Desktop","cwd":"E:\\huge_proj"}}')
        $swHuge.WriteLine((New-EvLine -Ts '2026-12-27T15:52:00.000Z' -PayloadType 'task_started' -TurnId 'turn-huge-open'))
        $swHuge.WriteLine('{"timestamp":"2026-12-27T15:52:01.000Z","type":"turn_context","payload":{"approval_policy":"never","sandbox_policy":{"type":"danger-full-access"}}}')
        $bigOut = '{"timestamp":"2026-12-27T16:08:00.000Z","type":"response_item","payload":{"type":"message","pad":"' + ('q' * 4000) + '"}}'
        for ($k = 0; $k -lt 680; $k++) { $swHuge.WriteLine($bigOut) }
    } finally { $swHuge.Dispose() }
    (Get-Item -LiteralPath $fHugeTail).LastWriteTimeUtc = $nowUtc.AddMinutes(-2)
    $stHuge = Get-CodexRolloutLifecycleState -FilePath $fHugeTail
    Assert-Equal $stHuge.State 'IN_PROGRESS' '1F: >2.5MB tool output after task_started must still detect IN_PROGRESS'
    Assert-Equal $stHuge.UnfinishedTurnId 'turn-huge-open' '1F: exact turn_id found beyond 2MB window'
    Assert-Equal $stHuge.SandboxType 'danger-full-access' '1F: captures original sandbox_policy'
    Assert-Equal $stHuge.ApprovalPolicy 'never' '1F: captures original approval_policy'
    # 1F2: a limit failure can be inside the 512 KiB window while its start is far outside.
    # Plain activity advances LastActivityTsUtc only. It must never change the open-turn pin.
    $noise = New-EvLine -Ts '2026-12-27T16:08:25.000Z' -PayloadType 'token_count'
    [IO.File]::AppendAllText($fHugeTail, $noise + [Environment]::NewLine)
    $progress = Get-CodexRolloutLifecycleState -FilePath $fHugeTail
    Assert-True ($progress.LastActivityTsUtc -gt $stHuge.LastActivityTsUtc) 'Ordinary quota activity advances'
    Assert-Equal $progress.LastEventTimestampUtc $stHuge.LastEventTimestampUtc 'Same turn lifecycle time is stable'
    Assert-True (Test-CcSameOpenTurn $stHuge $progress) 'Ordinary token event does not invalidate the open turn'
    $terminalLimit = New-EvLine -Ts '2026-12-27T16:08:30.000Z' -PayloadType 'task_complete' -TurnId 'turn-huge-open' -ErrorObj @{codex_error_info='usage_limit_exceeded'}
    [IO.File]::AppendAllText($fHugeTail, $terminalLimit + [Environment]::NewLine)
    $limited = Get-CodexRolloutLifecycleState -FilePath $fHugeTail
    Assert-Equal $limited.State 'FAILED_USAGE_LIMIT' 'Limit at EOF detected'
    Assert-Equal $limited.LastStartedTurnId $stHuge.UnfinishedTurnId 'Start recovered outside two smaller windows'
    Assert-Equal $limited.LastStartedTsUtc $stHuge.LastStartedTsUtc 'Retain true original start time'
    Assert-Equal $limited.LastEventTurnId $limited.LastStartedTurnId 'Start and failure refer to the same turn'
    Assert-True (Test-CcSameOpenTurn $stHuge $limited) 'Large same-turn limit transition remains eligible'
    $capped = Get-CodexRolloutLifecycleState -FilePath $fHugeTail -TailWindowsBytes @(524288,2097152)
    Assert-Equal $capped.State 'UNKNOWN' 'A start beyond the scan cap cannot authorize a limit transition'
    Assert-True (!(Test-CcSameOpenTurn $stHuge $capped)) 'Bounded scan cannot substitute a timestamp'
    foreach ($badCase in @('orphan','wrongTurn','wrongTime','noTime','missingTurn','alreadyClosed')) {
        $events = [Collections.Generic.List[string]]::new()
        $startId = if ($badCase -eq 'wrongTurn') { 'previous-id' } else { 'turn-huge-open' }
        $startAt = if ($badCase -eq 'wrongTime') { '2026-12-27T16:09:00.000Z' } elseif ($badCase -eq 'noTime') { '' } else { '2026-12-27T15:52:00.000Z' }
        if ($badCase -ne 'orphan') { $events.Add((New-EvLine -Ts $startAt -PayloadType 'task_started' -TurnId $startId)) }
        if ($badCase -eq 'alreadyClosed') { $events.Add((New-EvLine -Ts '2026-12-27T16:07:00.000Z' -PayloadType 'task_complete' -TurnId $startId)) }
        if ($badCase -eq 'missingTurn') {
            $events.Add((New-EvLine -Ts '2026-12-27T16:08:30.000Z' -PayloadType 'task_complete' -ErrorObj @{codex_error_info='usage_limit_exceeded'}))
        } else { $events.Add($terminalLimit) }
        $badPath = Write-SynthRollout -FileName 'rollout-unproven.jsonl' -ThreadId '13131313-1313-1313-1313-131313131313' -EventLines $events.ToArray() -ForceMtimeUtc $nowUtc
        $unproven = Get-CodexRolloutLifecycleState -FilePath $badPath
        Assert-Equal $unproven.State 'UNKNOWN' "Untrusted limit start blocked: $badCase"
        Assert-Equal $unproven.LastEventReason 'ROLLOUT_LIMIT_START_UNPROVEN' "Reason retained for $badCase"
        Assert-True (!$unproven.UnfinishedTurnId -and !$unproven.LastStartedTsUtc -and !$unproven.LastStartedTurnId -and !$unproven.LimitAccountHash) "No authority for $badCase"
    }
    (Get-Item -LiteralPath $fHugeTail).LastWriteTimeUtc = $nowUtc
    $incomplete = Find-InterruptedCodexDesktopTasks -SessionsRoot $sessRoot -LookbackMinutes 60 -ReferenceNowUtc $nowUtc
    Assert-Equal $incomplete.Status 'OK' 'A single unprovable turn cannot block unrelated threads'
    Assert-Equal @($incomplete.UnfinishedTasks | Where-Object { $_.RolloutPath -eq $badPath }).Count 0 'Unsafe turn excluded'
    Assert-Equal @($incomplete.UnfinishedTasks | Where-Object { $_.RolloutPath -eq $fHugeTail }).Count 1 'Verified limit retained despite unrelated malformed event'
    Assert-Equal @($incomplete.UnprovenLimits).Count 1 'A missing start is not silently treated as completion'
    Assert-Equal $incomplete.UnprovenLimits[0].ThreadId $unproven.ThreadId 'Preserve correlation only for the excluded target'
    Remove-Item -LiteralPath $badPath -Force

    Remove-Item -LiteralPath $fHugeTail -Force
    # Exercise the actual 64 MiB step: the start is approximately 63 MiB behind EOF.
    $tail64 = Join-Path $tempRoot 'tail64.jsonl'
    $pad = 'p' * 65534
    $stream = [IO.StreamWriter]::new($tail64,$false,[Text.UTF8Encoding]::new($false))
    try {
        $stream.WriteLine('{"type":"session_meta","payload":{"id":"22222222-2222-2222-2222-222222222222","originator":"Codex Desktop"}}')
        for ($i=0;$i -lt 32;$i++) { $stream.WriteLine($pad) }
        $stream.WriteLine((New-EvLine -Ts '2026-12-27T16:05:00.000Z' -PayloadType 'task_started' -TurnId 'tail64'))
        for ($i=0;$i -lt 1008;$i++) { $stream.WriteLine($pad) }
    } finally { $stream.Dispose() }
    $tailState = Get-CodexRolloutLifecycleState $tail64
    Assert-True ($tailState.FileLength -gt 64MB) 'Large fixture exceeds 64 MiB'
    Assert-Equal $tailState.UnfinishedTurnId 'tail64' 'Recovered the open turn in the largest tail window'
    Assert-True (!(Test-CcExecContext $tailState)) 'Missing policy never falls back to default CLI permissions'
    $bounded = Read-RolloutFirstLineAndTailLines -FilePath $tail64 -TailBytes 4096
    Assert-True ($bounded.FileLength -gt 64MB) 'Bounded read records exact snapshot length'
    [IO.File]::AppendAllText($tail64,'{"fragment":')
    $partialRefused = $false
    try { [void](Get-CodexRolloutLifecycleState $tail64 -MaxTransientRetries 0) } catch { $partialRefused = $_.Exception.Message -eq 'ROLLOUT_PARTIAL_LINE' }
    Assert-True $partialRefused 'Unfinished last line cannot authorize continuation'
    Remove-Item -LiteralPath $tail64 -Force

    # Exercise >64 MiB open turn (start ~70 MiB behind EOF, e.g. heavy image/tool output rollouts)
    $tailOver64 = Join-Path $tempRoot 'tail70.jsonl'
    $stream70 = [IO.StreamWriter]::new($tailOver64,$false,[Text.UTF8Encoding]::new($false))
    try {
        $stream70.WriteLine('{"type":"session_meta","payload":{"id":"33333333-3333-4333-8333-333333333333","originator":"Codex Desktop"}}')
        $stream70.WriteLine((New-EvLine -Ts '2026-12-27T16:05:00.000Z' -PayloadType 'task_started' -TurnId 'turn-over64'))
        $stream70.WriteLine('{"type":"turn_context","payload":{"turn_id":"turn-over64","cwd":"D:\\proj","approval_policy":"never","sandbox_policy":{"type":"danger-full-access"}}}')
        for ($i=0;$i -lt 1120;$i++) { $stream70.WriteLine($pad) }
    } finally { $stream70.Dispose() }
    $stOver64 = Get-CodexRolloutLifecycleState $tailOver64
    Assert-True ($stOver64.FileLength -gt 70MB) 'Large fixture exceeds 70 MiB'
    Assert-Equal $stOver64.State 'IN_PROGRESS' 'Recovers IN_PROGRESS beyond legacy 64 MiB cap'
    Assert-Equal $stOver64.UnfinishedTurnId 'turn-over64' 'Recovers open turn id beyond 64 MiB'
    Remove-Item -LiteralPath $tailOver64 -Force
    $foundDefault = Find-InterruptedCodexDesktopTasks -SessionsRoot $sessRoot -LookbackMinutes 60 -ReferenceNowUtc $nowUtc
    Assert-Equal $foundDefault.UnfinishedTasks.Count 1 '1-find-default: finds ONLY the 1 recent Codex Desktop IN_PROGRESS thread'
    Assert-Equal $foundDefault.UnfinishedTasks[0].ThreadId '11111111-1111-1111-1111-111111111111' '1-find-default: exact ThreadId'

    $foundWithAbort = Find-InterruptedCodexDesktopTasks -SessionsRoot $sessRoot -LookbackMinutes 60 -IncludeAbortedTasks -ReferenceNowUtc $nowUtc
    Assert-Equal $foundWithAbort.UnfinishedTasks.Count 2 '1-find-abort: includes aborted thread when -IncludeAbortedTasks is set'

    # 1G: task_complete WITH error.codex_error_info = "usage_limit_exceeded" (real Codex quota-stop format!)
    $fUsageLimit = Write-SynthRollout -FileName 'rollout-2026-12-27T16-02-00-88888888-8888-8888-8888-888888888888.jsonl' `
        -ThreadId '88888888-8888-8888-8888-888888888888' `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T16:02:00.000Z' -PayloadType 'task_started' -TurnId 'turn-ul-1'),
            (New-EvLine -Ts '2026-12-27T16:07:00.000Z' -PayloadType 'task_complete' -TurnId 'turn-ul-1' -ErrorObj @{
                message          = 'You have hit your usage limit. Upgrade to Pro or try again later.'
                codex_error_info = 'usage_limit_exceeded'
            })
        ) -ForceMtimeUtc $nowUtc.AddMinutes(-3)

    $stUl = Get-CodexRolloutLifecycleState -FilePath $fUsageLimit
    Assert-Equal $stUl.State 'FAILED_USAGE_LIMIT' '1G: task_complete with usage_limit_exceeded must classify as FAILED_USAGE_LIMIT (not COMPLETED)'
    Assert-Equal $stUl.UnfinishedTurnId 'turn-ul-1' '1G: captures interrupted turn_id'
    Assert-Equal $stUl.LastEventReason 'usage_limit_exceeded' '1G: captures codex_error_info'

    $foundWithUl = Find-InterruptedCodexDesktopTasks -SessionsRoot $sessRoot -LookbackMinutes 60 -ReferenceNowUtc $nowUtc
    Assert-Equal $foundWithUl.UnfinishedTasks.Count 2 '1G-find: FAILED_USAGE_LIMIT is detected by default without -IncludeAbortedTasks'
    Remove-Item -LiteralPath $fUsageLimit -Force

    # 1H: task_complete WITH non-quota error (e.g. stream_error) -> ABORTED_OR_ERROR
    $fStreamErr = Write-SynthRollout -FileName 'rollout-2026-12-27T16-03-00-99999999-9999-9999-9999-999999999999.jsonl' `
        -ThreadId '99999999-9999-9999-9999-999999999999' `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T16:03:00.000Z' -PayloadType 'task_started' -TurnId 'turn-se-1'),
            (New-EvLine -Ts '2026-12-27T16:06:00.000Z' -PayloadType 'task_complete' -TurnId 'turn-se-1' -ErrorObj @{
                message          = 'stream disconnected'
                codex_error_info = 'stream_error'
            })
        ) -ForceMtimeUtc $nowUtc.AddMinutes(-4)
    $stSe = Get-CodexRolloutLifecycleState -FilePath $fStreamErr
    Assert-Equal $stSe.State 'ABORTED_OR_ERROR' '1H: non-quota task_complete.error classifies as ABORTED_OR_ERROR'
    Assert-Equal $stSe.UnfinishedTurnId 'turn-se-1' '1H: captures failed turn_id'
    Remove-Item -LiteralPath $fStreamErr -Force

    # ==========================================================================
    # GROUP 2: Zero Tasks, Detect-Only & Multi-Task Ambiguity Fail-Closed
    # ==========================================================================
    $restartUtc = [datetime]::new(2026, 12, 27, 16, 11, 0, [System.DateTimeKind]::Utc)
    $execCalls = [ordered]@{ Count = 0 }

    # 2A: Zero unfinished tasks -> NO_UNFINISHED_TASK, SessionContinuationVerified=true
    $r2A = Invoke-CodexTaskContinuationCore -PreRestartTasks @() -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({ param($t,$m,$pr) $execCalls.Count++; return [pscustomobject]@{ InvokedOk = $true; Detail = '' } }.GetNewClosure())
    Assert-Equal $r2A.Status 'NO_UNFINISHED_TASK' '2A: zero unfinished tasks'
    Assert-True $r2A.SessionContinuationVerified '2A: verified true when nothing unfinished'
    Assert-Equal $execCalls.Count 0 '2A: 0 resume invocations'

    # 2B: Detect-only (-ResumeTasks omitted) -> CONTINUATION_SKIPPED_DETECT_ONLY, 0 invocations
    $r2B = Invoke-CodexTaskContinuationCore -PreRestartTasks $foundDefault.UnfinishedTasks -RestartCompletedAtUtc $restartUtc `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({ param($t,$m,$pr) $execCalls.Count++; return [pscustomobject]@{ InvokedOk = $true; Detail = '' } }.GetNewClosure())
    Assert-Equal $r2B.Status 'CONTINUATION_SKIPPED_DETECT_ONLY' '2B: detect-only skips resume'
    Assert-True (-not $r2B.SessionContinuationVerified) '2B: honest false when skipped'
    Assert-Equal $execCalls.Count 0 '2B: 0 resume invocations'

    # 2C: Multiple unfinished tasks without -AllowMultipleTasks -> fail closed MULTIPLE_UNFINISHED_TASKS_AMBIGUOUS
    $r2C = Invoke-CodexTaskContinuationCore -PreRestartTasks $foundWithAbort.UnfinishedTasks -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({ param($t,$m,$pr) $execCalls.Count++; return [pscustomobject]@{ InvokedOk = $true; Detail = '' } }.GetNewClosure())
    Assert-Equal $r2C.ReasonCode 'MULTIPLE_UNFINISHED_TASKS_AMBIGUOUS' '2C: 2 concurrent unfinished tasks fail closed by default'
    Assert-True (-not $r2C.SessionContinuationVerified) '2C: verified false'
    Assert-Equal $execCalls.Count 0 '2C: 0 resume invocations'

    # ==========================================================================
    # GROUP 3: Rollout-Verified Continuation, Negative Verification & Anti-Duplicate
    # ==========================================================================
    # 3A: Executor returns InvokedOk=true BUT rollout file does NOT get a new turn -> CONTINUATION_UNVERIFIED_NO_NEW_TURN
    $r3A = Invoke-CodexTaskContinuationCore -PreRestartTasks $foundDefault.UnfinishedTasks -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({ param($t,$m,$pr) $execCalls.Count++; return [pscustomobject]@{ InvokedOk = $true; Detail = 'fake exit 0 without writing turn' } }.GetNewClosure())
    Assert-Equal $r3A.Status 'CONTINUATION_UNVERIFIED' '3A: unverified when rollout did not advance'
    Assert-Equal $r3A.ReasonCode 'CONTINUATION_UNVERIFIED_NO_NEW_TURN' '3A: exact reason code'
    Assert-True (-not $r3A.SessionContinuationVerified) '3A: MUST NOT claim verified without rollout proof'

    # 3B: QueueResume returns ok without advancing rollout -> QUEUED_UNVERIFIED_START (honest)
    $r3B = Invoke-CodexTaskContinuationCore -PreRestartTasks $foundDefault.UnfinishedTasks -RestartCompletedAtUtc $restartUtc -ResumeTasks -ContinuationMode 'QueueResume' `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({ param($t,$m,$pr) return [pscustomobject]@{ InvokedOk = $true; Detail = 'queued' } })
    Assert-Equal $r3B.ReasonCode 'QUEUED_UNVERIFIED_START' '3B: QueueResume honestly reports unverified start'
    Assert-True (-not $r3B.SessionContinuationVerified) '3B: verified false until rollout advances'

    # 3C: Executor throws -> CONTINUATION_EXEC_FAILED
    $r3C = Invoke-CodexTaskContinuationCore -PreRestartTasks $foundDefault.UnfinishedTasks -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({ param($t,$m,$pr) throw 'simulated codex exec failure' })
    Assert-Equal $r3C.ReasonCode 'CONTINUATION_EXEC_FAILED' '3C: executor exception caught cleanly'
    Assert-True (-not $r3C.SessionContinuationVerified) '3C: verified false'

    # 3D: Happy path! Executor appends new task_started (turn-resumed-3) to exact same rollout file -> CONTINUATION_VERIFIED
    $mkEv = ${function:New-EvLine}
    $r3D = Invoke-CodexTaskContinuationCore -PreRestartTasks $foundDefault.UnfinishedTasks -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({
            param($t,$m,$pr)
            $line = & $mkEv -Ts '2026-12-27T16:11:05.000Z' -PayloadType 'task_started' -TurnId 'turn-resumed-3'
            Add-Content -LiteralPath $t.RolloutPath -Value $line -Encoding UTF8
            return [pscustomobject]@{ InvokedOk = $true; NewTurnId='turn-resumed-3'; Detail = 'resumed' }
        }.GetNewClosure())
    Assert-Equal $r3D.Status 'CONTINUATION_VERIFIED' '3D: rollout-verified continuation succeeds'
    Assert-True $r3D.SessionContinuationVerified '3D: SessionContinuationVerified=true with real rollout proof'
    Assert-Equal $r3D.ResumedCount 1 '3D: resumed count 1'
    Assert-Equal $r3D.TaskReports[0].NewTurnId 'turn-resumed-3' '3D: new turn_id recorded'
    Assert-Equal $r3D.TaskReports[0].Action 'RESUMED_RUNNING_VERIFIED' '3D: action RESUMED_RUNNING_VERIFIED'

    # 3E: Anti-duplicate guard! Re-running continuation against same PreTask sees turn-resumed-3 already present -> skips executor!
    $dupCalls = [ordered]@{ Count = 0 }
    $r3E = Invoke-CodexTaskContinuationCore -PreRestartTasks $foundDefault.UnfinishedTasks -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({ param($t,$m,$pr) $dupCalls.Count++; return [pscustomobject]@{ InvokedOk = $true; Detail = '' } }.GetNewClosure())
    Assert-Equal $r3E.ReasonCode 'DESKTOP_EXTERNAL_TURN' '3E: external recovery distinct from automatic verification'
    Assert-Equal $r3E.ResumedCount 0 '3E: external recovery never counts as auto-send'
    Assert-Equal $r3E.ExternalCount 1 '3E: external turn separately reported'
    Assert-Equal $r3E.TaskReports[0].Action 'ALREADY_RESUMED_EXTERNALLY' '3E: anti-duplicate action'
    Assert-Equal $dupCalls.Count 0 '3E: MUST NOT send duplicate continuation prompt'

    # 3F: Large >600KB resumed turn where task_started scrolled past the 512KB tail window and ONLY task_complete is in tail
    $fBigComplete = Write-SynthRollout -FileName 'rollout-2026-12-27T16-00-00-66666666-6666-6666-6666-666666666666.jsonl' `
        -ThreadId '66666666-6666-6666-6666-666666666666' `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T16:05:00.000Z' -PayloadType 'task_started' -TurnId 'turn-big-old')
        ) -ForceMtimeUtc $nowUtc.AddMinutes(-5)
    $preBig = Get-CodexRolloutLifecycleState -FilePath $fBigComplete
    $r3F = Invoke-CodexTaskContinuationCore -PreRestartTasks @($preBig) -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({
            param($t,$m,$pr)
            $swBig = [System.IO.StreamWriter]::new($t.RolloutPath, $true, [System.Text.Encoding]::UTF8)
            try {
                $swBig.WriteLine((& $mkEv -Ts '2026-12-27T16:11:05.000Z' -PayloadType 'task_started' -TurnId 'turn-big-new'))
                $padLine = '{"timestamp":"2026-12-27T16:11:30.000Z","type":"response_item","payload":{"type":"message","pad":"' + ('z' * 4000) + '"}}'
                for ($k = 0; $k -lt 160; $k++) { $swBig.WriteLine($padLine) }
                $swBig.WriteLine((& $mkEv -Ts '2026-12-27T16:12:00.000Z' -PayloadType 'task_complete' -TurnId 'turn-big-new'))
            } finally { $swBig.Dispose() }
            return [pscustomobject]@{ InvokedOk = $true; NewTurnId='turn-big-new'; Detail = 'big resumed turn completed' }
        }.GetNewClosure())
    Assert-Equal $r3F.Status 'CONTINUATION_VERIFIED' '3F: >600KB completed resumed turn must verify via LastCompletedTurnId'
    Assert-True $r3F.SessionContinuationVerified '3F: SessionContinuationVerified=true'
    Assert-Equal $r3F.TaskReports[0].NewTurnId 'turn-big-new' '3F: captures new completed turn_id'
    Assert-Equal $r3F.TaskReports[0].Action 'RESUMED_COMPLETED_VERIFIED' '3F: action RESUMED_COMPLETED_VERIFIED'

    # 3G: Resuming a FAILED_USAGE_LIMIT thread fails verification if the resumed turn ALSO hits usage_limit_exceeded
    $fUlRetry = Write-SynthRollout -FileName 'rollout-2026-12-27T16-02-00-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl' `
        -ThreadId 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' `
        -EventLines @(
            (New-EvLine -Ts '2026-12-27T16:02:00.000Z' -PayloadType 'task_started' -TurnId 'turn-ul-old'),
            (New-EvLine -Ts '2026-12-27T16:07:00.000Z' -PayloadType 'task_complete' -TurnId 'turn-ul-old' -ErrorObj @{
                message          = 'You have hit your usage limit.'
                codex_error_info = 'usage_limit_exceeded'
            })
        ) -ForceMtimeUtc $nowUtc.AddMinutes(-3)
    $preUlRetry = Get-CodexRolloutLifecycleState -FilePath $fUlRetry
    $r3G = Invoke-CodexTaskContinuationCore -PreRestartTasks @($preUlRetry) -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({
            param($t,$m,$pr)
            Add-Content -LiteralPath $t.RolloutPath -Value (& $mkEv -Ts '2026-12-27T16:11:05.000Z' -PayloadType 'task_started' -TurnId 'turn-ul-new') -Encoding UTF8
            Add-Content -LiteralPath $t.RolloutPath -Value (& $mkEv -Ts '2026-12-27T16:11:09.000Z' -PayloadType 'task_complete' -TurnId 'turn-ul-new' -ErrorObj @{
                message          = 'You have hit your usage limit.'
                codex_error_info = 'usage_limit_exceeded'
            }) -Encoding UTF8
            return [pscustomobject]@{ InvokedOk = $true; Detail = 'ran but hit limit again' }
        }.GetNewClosure())
    Assert-Equal $r3G.Status 'CONTINUATION_UNVERIFIED' '3G: resumed turn hitting usage limit must NOT verify as success'
    Assert-True (-not $r3G.SessionContinuationVerified) '3G: SessionContinuationVerified=false on resumed error'

    # 3H: Resuming a FAILED_USAGE_LIMIT thread succeeds when new turn starts cleanly on new account
    $preUlRetry = Get-CodexRolloutLifecycleState -FilePath $fUlRetry
    $r3H = Invoke-CodexTaskContinuationCore -PreRestartTasks @($preUlRetry) -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider ({ param($p) Get-CodexRolloutLifecycleState -FilePath $p }) `
        -ResumeExecutor ({
            param($t,$m,$pr)
            Add-Content -LiteralPath $t.RolloutPath -Value (& $mkEv -Ts '2026-12-27T16:11:20.000Z' -PayloadType 'task_started' -TurnId 'turn-ul-ok') -Encoding UTF8
            return [pscustomobject]@{ InvokedOk = $true; NewTurnId='turn-ul-ok'; Detail = 'started cleanly on new account' }
        }.GetNewClosure())
    Assert-Equal $r3H.Status 'CONTINUATION_VERIFIED' '3H: FAILED_USAGE_LIMIT thread verifies when new turn starts cleanly'
    Assert-True $r3H.SessionContinuationVerified '3H: SessionContinuationVerified=true'
    Assert-Equal $r3H.TaskReports[0].NewTurnId 'turn-ul-ok' '3H: captures new running turn_id'

    # ==========================================================================
    # GROUP 5: Zero Prompt Content Leakage & Default Continuation Prompt
    # ==========================================================================
    $expectedPrompt = -join @([char]0x7EE7, [char]0x7EED, [char]0x5B8C, [char]0x6210, [char]0x4EFB, [char]0x52A1)
    Assert-Equal (Get-DefaultContinuationPrompt) $expectedPrompt '5-prompt: default prompt must be exact 6-char string'
    $jsonOut = ($r3D | ConvertTo-Json -Depth 5 -Compress)
    Assert-True (-not $jsonOut.Contains('DO_NOT_LEAK_PROMPT_CONTENT_12345')) '5A: rollout prompt text never leaked in output'
    Assert-True (-not $jsonOut.Contains('@')) '5B: no email addresses in output'

    # ==========================================================================
    # GROUP 6: DesktopUiResume Pure Logic & Safety Guards (Zero CLI Lock Mode)
    # ==========================================================================
    $fakeHome = Join-Path $tempRoot 'fake_codex_home'
    [void](New-Item -ItemType Directory -Path $fakeHome -Force)
    $idxLines = @(
        '{"id":"11111111-1111-1111-1111-111111111111","thread_name":"Old Title","updated_at":"2026-12-27T10:00:00Z"}',
        '{"id":"11111111-1111-1111-1111-111111111111","thread_name":"Final Target Thread Title","updated_at":"2026-12-27T12:00:00Z"}'
    )
    [System.IO.File]::WriteAllLines((Join-Path $fakeHome 'session_index.jsonl'), $idxLines, [System.Text.Encoding]::UTF8)

    Assert-Equal (Get-CodexThreadNameFromIndex -CodexHome $fakeHome -ThreadId '11111111-1111-1111-1111-111111111111') 'Final Target Thread Title' '6A: reads latest thread_name for exact ThreadId'
    Assert-Equal (Get-CodexThreadNameFromIndex -CodexHome $fakeHome -ThreadId '99999999-9999-9999-9999-999999999999') '' '6A: unknown ThreadId returns empty'
    Assert-True (Test-DesktopThreadTitleMatches -ExpectedTitle 'Final Target Thread Title' -ActualTitle 'Final Target Thread Title') '6B: exact title match'
    Assert-True (Test-DesktopThreadTitleMatches -ExpectedTitle 'Final Target Thread Title' -ActualTitle 'Final Target...') '6B: truncated title match'
    Assert-True (-not (Test-DesktopThreadTitleMatches -ExpectedTitle 'Final Target Thread Title' -ActualTitle 'Completely Different Chat')) '6B: mismatched title rejected'

    $uiTid = '11111111-1111-1111-1111-111111111111'
    $uiSt6C = [ordered]@{ Text = ''; SetCalls = 0; SendCalls = 0 }
    $r6C = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $uiTid -PromptText $expectedPrompt -ExpectedTitle 'Final Target Thread Title' -MaxReadyChecks 3 -MaxSendReadyChecks 3 -PollDelayMs 0 `
        -SnapshotProvider ({
            return [pscustomobject]@{
                ThreadId='11111111-1111-1111-1111-111111111111'; ComposerId='editor-1'
                LockedByOtherApp    = $false
                ThreadTitle         = 'Final Target Thread Title'
                ComposerCount       = 1
                ComposerEnabled     = $true
                ComposerReadOnly    = $false
                ComposerTextTrimmed = $uiSt6C.Text
                SendButtonCount     = if ($uiSt6C.Text -ne '') { 1 } else { 0 }
                SendThreadId = '11111111-1111-1111-1111-111111111111'
                SendButtonEnabled   = ($uiSt6C.Text -ne '')
            }
        }.GetNewClosure()) `
        -SetComposerText ({ param($t) $uiSt6C.SetCalls++; $uiSt6C.Text = $t }.GetNewClosure()) `
        -InvokeSendButton ({ $uiSt6C.SendCalls++ }.GetNewClosure())
    Assert-True $r6C.InvokedOk '6C: DesktopUiSendCore happy path succeeds'
    Assert-Equal $uiSt6C.SetCalls 1 '6C: SetValue called exactly once'
    Assert-Equal $uiSt6C.SendCalls 1 '6C: Send button invoked exactly once'

    # 6D: Non-empty composer -> refuses to overwrite user draft (0 SetValue, 0 Send)
    $uiSt6D = [ordered]@{ SetCalls = 0; SendCalls = 0 }
    $r6D = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $uiTid -PromptText $expectedPrompt -ExpectedTitle 'Final Target Thread Title' -MaxReadyChecks 2 -MaxSendReadyChecks 2 -PollDelayMs 0 `
        -SnapshotProvider ({
            return [pscustomobject]@{
                ThreadId='11111111-1111-1111-1111-111111111111'; ComposerId='editor-1'
                LockedByOtherApp = $false; ThreadTitle = 'Final Target Thread Title'; ComposerCount = 1
                ComposerEnabled = $true; ComposerReadOnly = $false; ComposerTextTrimmed = 'user unfinished draft'
                SendButtonCount = 1; SendButtonEnabled = $true; SendThreadId='11111111-1111-1111-1111-111111111111'
            }
        }) `
        -SetComposerText ({ param($t) $uiSt6D.SetCalls++ }.GetNewClosure()) `
        -InvokeSendButton ({ $uiSt6D.SendCalls++ }.GetNewClosure())
    Assert-True (-not $r6D.InvokedOk) '6D: rejects non-empty composer'
    Assert-Equal $r6D.ReasonCode 'DESKTOP_COMPOSER_NOT_EMPTY' '6D: exact reason code'
    Assert-Equal $uiSt6D.SetCalls 0 '6D: 0 SetValue calls'
    Assert-Equal $uiSt6D.SendCalls 0 '6D: 0 Send calls'

    # 6E: Wrong thread title -> aborts without touching composer
    $uiSt6E = [ordered]@{ SetCalls = 0; SendCalls = 0 }
    $r6E = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $uiTid -PromptText $expectedPrompt -ExpectedTitle 'Final Target Thread Title' -MaxReadyChecks 2 -MaxSendReadyChecks 2 -PollDelayMs 0 `
        -SnapshotProvider ({
            return [pscustomobject]@{
                ThreadId='11111111-1111-1111-1111-111111111111'; ComposerId='editor-1'
                LockedByOtherApp = $false; ThreadTitle = 'Some Other Thread'; ComposerCount = 1
                ComposerEnabled = $true; ComposerReadOnly = $false; ComposerTextTrimmed = ''
                SendButtonCount = 0; SendButtonEnabled = $false
            }
        }) `
        -SetComposerText ({ param($t) $uiSt6E.SetCalls++ }.GetNewClosure()) `
        -InvokeSendButton ({ $uiSt6E.SendCalls++ }.GetNewClosure())
    Assert-Equal $r6E.ReasonCode 'DESKTOP_WRONG_THREAD_TITLE' '6E: wrong thread title aborts'
    Assert-Equal $uiSt6E.SetCalls 0 '6E: 0 SetValue calls'

    # 6F: Locked by other app -> aborts cleanly
    $r6F = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $uiTid -PromptText $expectedPrompt -ExpectedTitle 'Final Target Thread Title' -MaxReadyChecks 2 -MaxSendReadyChecks 2 -PollDelayMs 0 `
        -SnapshotProvider ({
            return [pscustomobject]@{
                ThreadId='11111111-1111-1111-1111-111111111111'; ComposerId='editor-1'
                LockedByOtherApp = $true; ThreadTitle = 'Final Target Thread Title'; ComposerCount = 0
                ComposerEnabled = $false; ComposerReadOnly = $true; ComposerTextTrimmed = ''
                SendButtonCount = 0; SendButtonEnabled = $false
            }
        }) `
        -SetComposerText ({ param($t) }) `
        -InvokeSendButton ({})
    Assert-Equal $r6F.ReasonCode 'DESKTOP_THREAD_LOCKED_BY_OTHER_APP' '6F: lock banner aborts'

    # 6G: Send button fails to appear after SetValue -> rolls back composer to empty & 0 Send calls
    $uiSt6G = [ordered]@{ Text = ''; SendCalls = 0 }
    $r6G = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $uiTid -PromptText $expectedPrompt -ExpectedTitle 'Final Target Thread Title' -MaxReadyChecks 2 -MaxSendReadyChecks 2 -PollDelayMs 0 `
        -SnapshotProvider ({
            return [pscustomobject]@{
                ThreadId='11111111-1111-1111-1111-111111111111'; ComposerId='editor-1'
                LockedByOtherApp = $false; ThreadTitle = 'Final Target Thread Title'; ComposerCount = 1
                ComposerEnabled = $true; ComposerReadOnly = $false; ComposerTextTrimmed = $uiSt6G.Text
                SendButtonCount = 0; SendButtonEnabled = $false
            }
        }.GetNewClosure()) `
        -SetComposerText ({ param($t) $uiSt6G.Text = $t }.GetNewClosure()) `
        -InvokeSendButton ({ $uiSt6G.SendCalls++ }.GetNewClosure())
    Assert-Equal $r6G.ReasonCode 'DESKTOP_SEND_BUTTON_NOT_READY' '6G: missing send button aborts'
    Assert-Equal $uiSt6G.Text '' '6G: rolls back composer text to empty'
    Assert-Equal $uiSt6G.SendCalls 0 '6G: 0 Send calls'
    # Preflight and post-send errors must never be treated as a safe retry.
    Assert-True (!(Test-CcThreadId 'invalid')) 'Malformed thread id'
    Assert-True (!(Test-CcThreadId ([guid]::Empty.ToString()))) 'Empty UUID'
    Assert-True (!(Test-DesktopThreadTitleMatches '' 'other')) 'No title is not a proof'
    Assert-True (!(Test-DesktopThreadTitleMatches 'Shared title ABC' 'Shared title')) 'Plain shared prefix blocked'
    $nullPost = Test-RolloutShowsNewResumedTurn $preBig $null $restartUtc
    Assert-True (!$nullPost.Verified) 'Null post state safely rejected'
    $moved = $preBig.PSObject.Copy()
    $moved.RolloutPath = Join-Path $tempRoot 'other-file.jsonl'
    Assert-True (!(Test-CcSameOpenTurn $preBig $moved)) 'Cannot continue a different rollout with a matching ID'
    $moved = $preBig.PSObject.Copy()
    $moved.LastEventTimestampUtc = $moved.LastEventTimestampUtc.AddSeconds(1)
    Assert-True (!(Test-CcSameOpenTurn $preBig $moved)) 'Changed lifecycle timestamp blocks late injection'
    $reasonCheck = Invoke-CodexTaskContinuationCore -PreRestartTasks @($preBig) -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider { $preBig } -ResumeExecutor { [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_THREAD_UNPROVEN';Detail='Synthetic'} }
    Assert-Equal $reasonCheck.ReasonCode 'DESKTOP_THREAD_UNPROVEN' 'Precise safe UI reason available to the summary'
    $preFail = [ordered]@{ Invokes = 0 }
    $missResult = Invoke-CodexTaskContinuationCore -PreRestartTasks @($preBig) -RestartCompletedAtUtc $restartUtc -ResumeTasks `
        -RolloutStateProvider { throw 'read failed' } -ResumeExecutor { $preFail.Invokes++ }
    Assert-Equal $missResult.ReasonCode 'PRECHECK_UNCERTAIN' 'Read failure blocks submission'
    Assert-Equal $preFail.Invokes 0 'No submission on missing state'
    $savedReceipt = Join-Path $tempRoot 'receipts'
    $receiptParams = @{PreRestartTasks=@($preBig);RestartCompletedAtUtc=$restartUtc;ResumeTasks=$true;ReceiptRoot=$savedReceipt
        RolloutStateProvider={return $preBig}; ResumeExecutor={ $preFail.Invokes++; throw 'uncertain' }}
    $firstTry = Invoke-CodexTaskContinuationCore @receiptParams
    $secondTry = Invoke-CodexTaskContinuationCore @receiptParams
    Assert-Equal $firstTry.ReasonCode 'CONTINUATION_EXEC_FAILED' 'Initial uncertain execution reported'
    Assert-Equal $secondTry.ReasonCode 'CONTINUATION_ALREADY_RESERVED' 'No repeat after uncertain execution'
    Assert-Equal $preFail.Invokes 1 'Only one attempt across invocations'
    Assert-Equal @(Get-ChildItem -LiteralPath $savedReceipt -File).Count 1 'Only a single receipt'
    $cancelFile = Write-SynthRollout -FileName 'rollout-cancel.jsonl' -ThreadId '77777777-7777-7777-7777-777777777777' `
        -EventLines @((New-EvLine -Ts '2026-12-27T16:05:00.000Z' -PayloadType 'turn_aborted' -TurnId 'cancel' -Reason 'user_cancelled')) -ForceMtimeUtc $nowUtc
    $afterCancel = Find-InterruptedCodexDesktopTasks $sessRoot -ReferenceNowUtc $nowUtc -IncludeAbortedTasks
    Assert-Equal @($afterCancel.UnfinishedTasks | Where-Object { $_.RolloutPath -eq $cancelFile }).Count 0 'Explicit user cancellation excluded'

    foreach ($caseName in @('noId','foreign','typedBefore','typedAfter','changedTab','newEditor','locked','rollbackFailed','sendThrown')) {
        $box = @{ N=0; Sends=0; Writes=0; Text=''; Case=$caseName }
        $f = @{
            ExpectedThreadId=$uiTid; ExpectedTitle='Synthetic Title'; PromptText='synthetic'; PollDelayMs=0; MaxReadyChecks=2; MaxSendReadyChecks=2
            SnapshotProvider = {
                $box.N++
                $id = $uiTid
                $title = 'Synthetic Title'
                $rid = 'ed-1'
                if ($box.Case -eq 'noId') { $id='' }
                if ($box.Case -eq 'foreign') { $id='99999999-9999-9999-9999-999999999999' }
                if ($box.N -eq 2 -and $box.Case -eq 'typedBefore') { $box.Text='new draft' }
                if ($box.N -gt 2 -and $box.Case -eq 'typedAfter') { $box.Text='new draft' }
                if ($box.N -gt 2 -and $box.Case -eq 'changedTab') { $title='Different Title' }
                if ($box.N -gt 2 -and $box.Case -eq 'newEditor') { $rid='ed-2' }
                [pscustomobject]@{ ThreadId=$id; ThreadTitle=$title; ComposerId=$rid; SendThreadId=$id
                    LockedByOtherApp=($box.N -gt 2 -and $box.Case -eq 'locked'); ComposerCount=1; ComposerEnabled=$true
                    ComposerReadOnly=$false; ComposerTextTrimmed=$box.Text; SendButtonCount=1; SendButtonEnabled=($box.Case -ne 'rollbackFailed') }
            }
            SetComposerText = { param($t) $box.Writes++; if ($box.Case -eq 'rollbackFailed' -and !$t) { throw 'rollback failed' }; $box.Text=$t }
            InvokeSendButton = { $box.Sends++; throw 'send uncertain' }
        }
        $attempt = Invoke-CodexDesktopUiSendCore @f
        Assert-True (!$attempt.InvokedOk) "Reject $caseName"
        if ($caseName -in @('noId','foreign','typedBefore')) { Assert-Equal $box.Writes 0 "No writes: $caseName" }
        if ($caseName -in @('typedBefore','typedAfter')) { Assert-Equal $box.Text 'new draft' 'Concurrent draft preserved' }
        if ($caseName -ne 'sendThrown') { Assert-Equal $box.Sends 0 "No sends: $caseName" }
        else { Assert-Equal $box.Sends 1 'Uncertain send never repeated' }
        if ($caseName -in @('sendThrown','rollbackFailed')) { Assert-Equal $attempt.ReasonCode 'DESKTOP_SEND_UNCERTAIN' 'No false rollback success' }
    }

    # Identity must come from the editor tree. The launch command cannot prove current navigation.
    $otherTid = '22222222-2222-2222-2222-222222222222'
    Assert-Equal (Resolve-CcUiThreadId @('editor', ('thread-' + $uiTid), 'panel')) $uiTid 'Exact thread node'
    Assert-Equal (Resolve-CcUiThreadId @("codex://threads/$uiTid",$uiTid)) $uiTid 'Repeated matching proof'
    Assert-Equal (Resolve-CcUiThreadId @('editor','panel')) '' 'Missing proof'
    Assert-Equal (Resolve-CcUiThreadId @($otherTid,('thread-' + $uiTid))) '' 'Conflicting ancestors'
    Assert-Equal (Resolve-CcUiThreadId @("codex://threads/$uiTid/path")) '' 'No partial UUID match'
    Assert-Equal (Resolve-CcUiThreadId @('thread-invalid',$uiTid)) '' 'Malformed thread marker'
    foreach ($scenario in @('correct','sameTitle','truncated','explicitOther','conflicting','switchedAfterSet','buttonElsewhere','buttonUnknown','focusMoved','proofLost','buttonChanged')) {
        $box = @{ Sends=0; Writes=0; Clears=0; Text=''; Reads=0 }
        $uiCase = @{
            ExpectedThreadId=$uiTid; ExpectedTitle='Synthetic review Alpha'; PromptText='synthetic'
            MaxReadyChecks=1; MaxSendReadyChecks=1; PollDelayMs=0
            SnapshotProvider={
                $box.Reads++
                $proof = @($uiTid)
                $buttonTid = $uiTid
                $label = 'Synthetic review Alpha'
                if ($scenario -in @('sameTitle','truncated')) { $proof = @('editor') }
                if ($scenario -eq 'truncated') { $label = 'Synthetic review...' }
                if ($scenario -eq 'explicitOther') { $proof = @($otherTid) }
                if ($scenario -eq 'conflicting') { $proof = @($otherTid, $uiTid) }
                if ($scenario -eq 'switchedAfterSet' -and $box.Writes) { $proof = @($otherTid) }
                if ($scenario -eq 'proofLost' -and $box.Writes) { $proof = @('blank') }
                if ($scenario -eq 'focusMoved' -and $box.Reads -ge 2) { $proof = @($otherTid) }
                if ($scenario -eq 'buttonElsewhere') { $buttonTid = $otherTid }
                if ($scenario -eq 'buttonChanged' -and $box.Writes -gt 0) { $buttonTid=$otherTid }
                if ($scenario -eq 'buttonUnknown') { $buttonTid = '' }
                [pscustomobject]@{ ThreadId=(Resolve-CcUiThreadId $proof); ThreadTitle=$label; ComposerId='reused-editor'
                    RootCommandLine=('fake codex://threads/' + $uiTid); LockedByOtherApp=$false; ComposerCount=1
                    ComposerEnabled=$true; ComposerReadOnly=$false; ComposerTextTrimmed=$box.Text; SendButtonCount=1
                    SendThreadId=$buttonTid; SendButtonEnabled=$true }
            }
            SetComposerText={ param($t) if ($t) { $box.Writes++ } else { $box.Clears++ }; $box.Text=$t }
            InvokeSendButton={ $box.Sends++ }
        }
        $attempt = Invoke-CodexDesktopUiSendCore @uiCase
        Assert-Equal $box.Sends ([int]($scenario -eq 'correct')) "Only proven target sends: $scenario"
        Assert-Equal $attempt.InvokedOk ($scenario -eq 'correct') "Honest status: $scenario"
        if ($scenario -in @('sameTitle','truncated','explicitOther','conflicting','focusMoved','buttonElsewhere','buttonUnknown')) {
            Assert-Equal $box.Writes 0 "No writes when uncertain: $scenario"
        }
        if ($scenario -eq 'buttonChanged') { Assert-Equal $box.Clears 1 'Safe guarded rollback after button drift' }
        if ($scenario -in @('switchedAfterSet','proofLost')) { Assert-Equal $box.Clears 0 'Do not clear a changed editor' }
    }

    # Verify Markdown backtick-stripped & double-ellipsis toolbar title matching
    $bt = [string][char]0x0060
    $el = [string][char]0x2026
    Assert-True (Test-DesktopThreadTitleMatches -ExpectedTitle "Audit ${bt}C:\path\file.ps1${bt} now$el" -ActualTitle "Audit C:\path\file.ps1 now$el") 'Backtick-stripped toolbar title matches'
    Assert-True (Test-DesktopThreadTitleMatches -ExpectedTitle "Audit ${bt}C:\path\file.ps1${bt} long suffix here$el" -ActualTitle "Audit C:\path\file.ps1 long$el") 'Double-ellipsis truncated backtick-stripped title matches'
    Assert-True (!(Test-DesktopThreadTitleMatches -ExpectedTitle "Audit ${bt}C:\path\file.ps1${bt} now$el" -ActualTitle "Different thread title$el")) 'Unrelated toolbar title rejected'

    # Scheme A regression tests: Test-CcSameOpenTurn same-turn exhaustion transition
    $origTurn = $preBig.PSObject.Copy()
    $origTurn.State = 'IN_PROGRESS'
    $origTurn | Add-Member -NotePropertyName LastStartedTsUtc -NotePropertyValue $origTurn.LastEventTimestampUtc -Force
    $progressed=$origTurn.PSObject.Copy()
    $progressed.LastEventTimestampUtc = $origTurn.LastEventTimestampUtc.AddSeconds(2)
    $progressed.FileLength+=12
    Assert-True (Test-CcSameOpenTurn $origTurn $progressed) 'Same active turn with proven start and file growth'
    $progressed.LastStartedTurnId='different'
    Assert-True (!(Test-CcSameOpenTurn $origTurn $progressed)) 'A different start ID cannot authorize a later event'
    $sameLimit = $origTurn.PSObject.Copy()
    $sameLimit.State = 'FAILED_USAGE_LIMIT'
    $sameLimit.FileLength = $origTurn.FileLength + 256
    $sameLimit.LastEventTimestampUtc = $origTurn.LastEventTimestampUtc.AddSeconds(5)
    Assert-True (Test-CcSameOpenTurn $origTurn $sameLimit) 'Same turn IN_PROGRESS->FAILED_USAGE_LIMIT accepted'
    $badLimitTurn = $sameLimit.PSObject.Copy()
    $badLimitTurn.UnfinishedTurnId = 'other-turn'
    Assert-True (!(Test-CcSameOpenTurn $origTurn $badLimitTurn)) 'Different turn FAILED_USAGE_LIMIT rejected'
    $badLimitTs = $sameLimit.PSObject.Copy()
    $badLimitTs.LastEventTimestampUtc = $origTurn.LastEventTimestampUtc.AddSeconds(-1)
    Assert-True (!(Test-CcSameOpenTurn $origTurn $badLimitTs)) 'Earlier timestamp FAILED_USAGE_LIMIT rejected'

    # Scheme A regression tests: session_index duplicate-title collision guard
    $tidA = '11111111-1111-1111-1111-111111111111'
    $tidB = '22222222-2222-2222-2222-222222222222'
    $mapUnique = Get-CodexSessionIndexLatestTitles -IndexLines @(
        "{`"id`":`"$tidA`",`"thread_name`":`"Unique Review Alpha Task`"}",
        "{`"id`":`"$tidB`",`"thread_name`":`"Completely Different Beta`"}"
    )
    Assert-True (Test-CodexThreadTitleUniqueInIndex -ThreadId $tidA -ExpectedTitle 'Unique Review Alpha Task' -ActualUiTitle 'Unique Review Alpha Task' -TitlesById $mapUnique) 'Unique title passes collision guard'
    $mapDupExact = Get-CodexSessionIndexLatestTitles -IndexLines @(
        "{`"id`":`"$tidA`",`"thread_name`":`"Shared Duplicate Title`"}",
        "{`"id`":`"$tidB`",`"thread_name`":`"Shared Duplicate Title`"}"
    )
    Assert-True (!(Test-CodexThreadTitleUniqueInIndex -ThreadId $tidA -ExpectedTitle 'Shared Duplicate Title' -ActualUiTitle 'Shared Duplicate Title' -TitlesById $mapDupExact)) 'Exact duplicate title blocked'
    $mapDupBt = Get-CodexSessionIndexLatestTitles -IndexLines @(
        "{`"id`":`"$tidA`",`"thread_name`":`"Check ${bt}script.ps1${bt} output`"}",
        "{`"id`":`"$tidB`",`"thread_name`":`"Check script.ps1 output`"}"
    )
    Assert-True (!(Test-CodexThreadTitleUniqueInIndex -ThreadId $tidA -ExpectedTitle "Check ${bt}script.ps1${bt} output" -ActualUiTitle 'Check script.ps1 output' -TitlesById $mapDupBt)) 'Backtick-stripped duplicate title blocked'
    $mapDupTrunc = Get-CodexSessionIndexLatestTitles -IndexLines @(
        "{`"id`":`"$tidA`",`"thread_name`":`"Project Alpha Build Pipeline Step One`"}",
        "{`"id`":`"$tidB`",`"thread_name`":`"Project Alpha Build Pipeline Step Two`"}"
    )
    Assert-True (!(Test-CodexThreadTitleUniqueInIndex -ThreadId $tidA -ExpectedTitle 'Project Alpha Build Pipeline Step One' -ActualUiTitle 'Project Alpha Build Pipeline...' -TitlesById $mapDupTrunc)) 'Ambiguous truncated toolbar title blocked'
    $mapRenamed = Get-CodexSessionIndexLatestTitles -IndexLines @(
        "{`"id`":`"$tidA`",`"thread_name`":`"Initially Shared Title`"}",
        "{`"id`":`"$tidB`",`"thread_name`":`"Initially Shared Title`"}",
        "{`"id`":`"$tidB`",`"thread_name`":`"Renamed Away Later Title`"}"
    )
    Assert-True (Test-CodexThreadTitleUniqueInIndex -ThreadId $tidA -ExpectedTitle 'Initially Shared Title' -ActualUiTitle 'Initially Shared Title' -TitlesById $mapRenamed) 'Renamed-away old duplicate passes'

    # Scheme A regression tests: Two-Tier UIA + DeepLink + Unique Index Title
    Assert-Equal (Resolve-CcUiThreadIdState @('editor','panel')).Status 'NONE' 'Missing UUID returns NONE'
    Assert-Equal (Resolve-CcUiThreadIdState @($tidA)).Status 'MATCHED' 'Valid UUID returns MATCHED'
    Assert-Equal (Resolve-CcUiThreadIdState @($tidA,$tidB)).Status 'CONFLICT' 'Conflicting UUIDs return CONFLICT'
    foreach ($t2 in @('tier2RealDesktopUnique','tier2AmbiguousTitle','tier2NoDeepLink','tier2EditorForeignUuid','tier2EditorConflict','tier2SendForeignUuid','tier2SendConflictAfterSet')) {
        $b2 = @{ Sends=0; Writes=0; Clears=0; Text='' }
        $r2 = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $tidA -ExpectedTitle 'Unique Review Alpha Task' -PromptText 'synthetic' `
            -MaxReadyChecks 1 -MaxSendReadyChecks 1 -PollDelayMs 0 `
            -SnapshotProvider ({
                $eTid = ''; $eSt = 'NONE'; $dl = $true; $uq = $true; $sTid = ''; $sSt = 'NONE'
                if ($t2 -eq 'tier2AmbiguousTitle') { $uq = $false }
                if ($t2 -eq 'tier2NoDeepLink') { $dl = $false }
                if ($t2 -eq 'tier2EditorForeignUuid') { $eTid = $tidB; $eSt = 'MATCHED' }
                if ($t2 -eq 'tier2EditorConflict') { $eSt = 'CONFLICT' }
                if ($t2 -eq 'tier2SendForeignUuid') { $sTid = $tidB; $sSt = 'MATCHED' }
                if ($t2 -eq 'tier2SendConflictAfterSet' -and $b2.Writes -gt 0) { $sTid = $tidB; $sSt = 'MATCHED' }
                [pscustomobject]@{
                    LaunchContinuous=$true; SelectionKey='pid|window|sidebar-1'
                    ThreadId = $eTid; UiThreadState = $eSt; DeepLinkVerified = $dl; TitleUniqueInIndex = $uq
                    ThreadTitle = 'Unique Review Alpha Task'; ComposerId = 'ed-t2'; LockedByOtherApp = $false
                    ComposerCount = 1; ComposerEnabled = $true; ComposerReadOnly = $false; ComposerTextTrimmed = $b2.Text
                    SendThreadId = $sTid; SendUiThreadState = $sSt; SendButtonCount = 1; SendButtonEnabled = $true
                }
            }.GetNewClosure()) `
            -SetComposerText ({ param($t) if ($t) { $b2.Writes++ } else { $b2.Clears++ }; $b2.Text = $t }.GetNewClosure()) `
            -InvokeSendButton ({ $b2.Sends++ }.GetNewClosure())
        if ($t2 -eq 'tier2RealDesktopUnique') {
            Assert-True $r2.InvokedOk 'Tier-2 unique desktop sends cleanly'
            Assert-Equal $b2.Writes 1 'Tier-2 unique desktop writes once'
            Assert-Equal $b2.Sends 1 'Tier-2 unique desktop sends once'
        } elseif ($t2 -eq 'tier2AmbiguousTitle') {
            Assert-True (!$r2.InvokedOk) 'Tier-2 ambiguous title rejected'
            Assert-Equal $r2.ReasonCode 'DESKTOP_TITLE_AMBIGUOUS' 'Tier-2 ambiguous title reason code'
            Assert-Equal $b2.Writes 0 'Tier-2 ambiguous title writes 0'
            Assert-Equal $b2.Sends 0 'Tier-2 ambiguous title sends 0'
        } elseif ($t2 -eq 'tier2SendConflictAfterSet') {
            Assert-True (!$r2.InvokedOk) 'Tier-2 send conflict after set rejected'
            Assert-Equal $b2.Sends 0 'Tier-2 send conflict sends 0'
            Assert-Equal $b2.Clears 1 'Tier-2 send conflict rolls back composer'
        } else {
            Assert-True (!$r2.InvokedOk) "Tier-2 rejects $t2"
            Assert-Equal $b2.Writes 0 "Tier-2 writes 0 for $t2"
            Assert-Equal $b2.Sends 0 "Tier-2 sends 0 for $t2"
        }
    }
    # No-ID continuity must not survive a desktop change, a second indexed row, or intervening input.
    $now = [datetime]::new(2026,12,27,18,20,0,[DateTimeKind]::Utc)
    $launch = [pscustomobject]@{RootPid=8152;ThreadId=$tidA;CreatedUtc=$now.AddSeconds(-4);RequestedUtc=$now.AddSeconds(-5);InputTick=17L}
    Assert-True (Test-CcLaunchContinuity $launch $tidA 8152 $launch.CreatedUtc 17 $now) 'Fresh idle launch'
    Assert-True (!(Test-CcLaunchContinuity $launch $tidB 8152 $launch.CreatedUtc 17 $now)) 'Foreign launch'
    Assert-True (!(Test-CcLaunchContinuity $launch $tidA 8152 $launch.CreatedUtc 18 $now)) 'Input changed after launch'
    Assert-True (!(Test-CcLaunchContinuity $launch $tidA 8153 $launch.CreatedUtc 17 $now)) 'Different root'
    Assert-True (!(Test-CcLaunchContinuity $launch $tidA 8152 $now 17 $now)) 'Reused root'
    Assert-True (!(Test-CcLaunchContinuity $launch $tidA 8152 $launch.CreatedUtc 17 $now.AddSeconds(61))) 'Expired launch'
    Assert-True (!(Test-CcLaunchContinuity $null $tidA 8152 $launch.CreatedUtc 17 $now)) 'No launch ticket'
    Assert-True (Test-CcRootCmdMatchesThreadDeepLink "synthetic --single-argument codex://threads/$tidA" $tidA) 'Exact launch'
    Assert-True (!(Test-CcRootCmdMatchesThreadDeepLink "synthetic codex://threads/$tidA codex://threads/$tidB" $tidA)) 'Multiple links'
    Assert-True (!(Test-CcRootCmdMatchesThreadDeepLink "synthetic text=codex://threads/$tidA" $tidA)) 'Embedded link'
    $nav = [pscustomobject]@{Selected=$true; Visible=$true; Title='Unique Review Alpha Task';RuntimeId='item-a';ThreadId='';Conflict=$false}
    Assert-Equal (Get-CcUniqueSelectedRow @($nav) $nav.Title $tidA) 'item-a' 'One selected sidebar row'
    $otherNav=$nav.PSObject.Copy(); $otherNav.Selected=$false
    Assert-Equal (Get-CcUniqueSelectedRow @($nav,$otherNav) $nav.Title $tidA) '' 'Stale index cannot hide a duplicate sidebar row'
    $otherNav.Selected=$true; $otherNav.ThreadId=$tidB
    Assert-Equal (Get-CcUniqueSelectedRow @($otherNav) $nav.Title $tidA) '' 'Explicitly foreign selected sidebar item'
    $otherNav.ThreadId='';$otherNav.Title='Unique Review...'
    Assert-Equal (Get-CcUniqueSelectedRow @($otherNav) $nav.Title $tidA) '' 'Truncated sidebar item'
    $otherNav.Title=$nav.Title; $otherNav.Visible=$false
    Assert-Equal (Get-CcUniqueSelectedRow @($otherNav) $nav.Title $tidA) '' 'Offscreen selected item'
    $testIndex = Join-Path $tempRoot 'mock-index'
    [void][IO.Directory]::CreateDirectory($testIndex)
    $indexFile = Join-Path $testIndex 'session_index.jsonl'
    $recordA = @{id=$tidA;thread_name=$nav.Title} | ConvertTo-Json -Compress
    $recordB = @{id=$tidB;thread_name=$nav.Title} | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($indexFile, $recordA + [Environment]::NewLine)
    Assert-Equal (Get-CodexSessionIndexLatestTitles $testIndex).Count 1 'Complete synthetic index'
    [IO.File]::AppendAllText($indexFile,$recordB)
    Assert-Equal (Get-CodexSessionIndexLatestTitles $testIndex).Count 0 'Uncommitted line refused'
    [IO.File]::AppendAllText($indexFile,[Environment]::NewLine)
    Assert-True (!(Test-CodexThreadTitleUniqueInIndex $tidA $nav.Title $nav.Title (Get-CodexSessionIndexLatestTitles $testIndex))) 'Newly added duplicate detected'
    [IO.File]::AppendAllText($indexFile,'{' + [Environment]::NewLine)
    Assert-Equal (Get-CodexSessionIndexLatestTitles $testIndex).Count 0 'Malformed line refused'
    foreach ($variant in @('staleIndex','missingSelection','intervention','lostUuid','changedSelection','newDuplicate','staleAfterSet','staleLaunch','changedTitle','inputAfterSet')) {
        $state = @{Writes=0;Clears=0;Sends=0;Text='';ActiveKey='item-a'}
        $argsUi = @{
            ExpectedThreadId=$tidA; ExpectedTitle=$nav.Title; PromptText='synthetic'; MaxReadyChecks=1; MaxSendReadyChecks=1; PollDelayMs=0
            SnapshotProvider={
                $valid = ($variant -notin @('intervention','staleLaunch'))
                $key = if ($variant -in @('staleIndex','missingSelection')) { '' } else { 'item-a' }
                $uniq=$true; $idVal=''; $mode='NONE'; $tit=$nav.Title; $sid=''
                if ($variant -eq 'lostUuid' -and !$state.Writes) { $idVal=$tidA; $sid=$tidA; $mode='MATCHED' }
                if ($state.Writes) {
                    if ($variant -eq 'changedSelection') { $key='item-b' }
                    if ($variant -eq 'newDuplicate') { $uniq=$false }
                    if ($variant -eq 'staleAfterSet') { $key='' }
                    if ($variant -eq 'changedTitle') { $tit='Unique Review...' }
                    if ($variant -eq 'inputAfterSet') { $valid=$false }
                }
                [pscustomobject]@{ThreadId=$idVal;UiThreadState=$mode;DeepLinkVerified=$true;TitleUniqueInIndex=$uniq;LaunchContinuous=$valid;SelectionKey=$key
                    ThreadTitle=$tit;ComposerId='same';LockedByOtherApp=$false;ComposerCount=1;ComposerEnabled=$true;ComposerReadOnly=$false
                    ComposerTextTrimmed=$state.Text;SendThreadId=$sid;SendUiThreadState=$mode;SendButtonCount=1;SendButtonEnabled=$true}
            }
            SetComposerText={param($text) if ($text){$state.Writes++}else{$state.Clears++};$state.Text=$text}
            InvokeSendButton={ $state.Sends++ }
        }
        $guarded = Invoke-CodexDesktopUiSendCore @argsUi
        if ($variant -in @('intervention','staleLaunch')) { Assert-Equal $guarded.ReasonCode 'DESKTOP_LAUNCH_OR_INPUT_CHANGED' 'No ambiguous-title misreport' }
        if ($variant -in @('staleIndex','missingSelection')) { Assert-Equal $guarded.ReasonCode 'DESKTOP_SIDEBAR_UNPROVEN' 'Sidebar unavailable is distinct' }
        if ($variant -eq 'inputAfterSet') { Assert-Equal $guarded.ReasonCode 'DESKTOP_INPUT_CHANGED_AFTER_WRITE' 'Input changed after injection' }
        Assert-True (!$guarded.InvokedOk) "No stale proof accepted: $variant"
        Assert-Equal $state.Sends 0 "Zero sends: $variant"
        Assert-Equal $state.Clears 0 "Do not clear changed editor: $variant"
        Assert-Equal $state.Writes ([int]($variant -notin @('staleIndex','missingSelection','intervention','staleLaunch'))) "Expected write checkpoint: $variant"
    }
    # Standalone helper compilation only. Do not call any Win32 entry point.
    Ensure-CodexDesktopUiWin32Helper
    $clockMethod = [CcCodexDesktopUi.Win32].GetMethod('ReadInputStamp')
    Assert-True ($null -ne $clockMethod -and $clockMethod.IsStatic) 'The standalone helper owns its input clock'
    Assert-True (!([IO.File]::ReadAllText($scriptPath).Contains('[CcAutoChain.Win32]'))) 'No dependency on the pipeline type'

    $realClass = 'sidebar-item px-2 [--color-text:var(--color-text-emphasis)]'
    Assert-True (Test-CcSidebarSelected $realClass) 'Selected Chromium sidebar class'
    Assert-True (Test-CcSidebarSelected 'group/sidebar-item [--color-text: var(--color-text-emphasis)] x') 'Emphasis token with whitespace'
    Assert-True (Test-CcSidebarSelected 'sidebar-item --color-text:var(--color-text-emphasis)') 'Bare exact emphasis declaration'
    Assert-True (Test-CcSidebarSelected 'sidebar-item' $true) 'Native selection preferred'
    Assert-True (!(Test-CcSidebarSelected $realClass $false)) 'Native negative overrides CSS'
    foreach ($notSelected in @('sidebar-item hover:[--color-text:var(--color-text-emphasis)]',
        'sidebar-item [--color-text:var(--color-text-primary)]','content [--color-text:var(--color-text-emphasis)]',
        'sidebar-item [--color-text:var(--color-text-emphasis)]-extra','sidebar-item group-hover:active','fake-sidebar-item active')) {
        Assert-True (!(Test-CcSidebarSelected $notSelected)) 'Reject unrelated/conditional style'
    }
    $label='Synthetic long title primary'
    $rowCut=[pscustomobject]@{Title='Synthetic long title...';Selected=(Test-CcSidebarSelected $realClass);RuntimeId='row-1';Visible=$true;ThreadId='';Conflict=$false}
    $mapOk=@{$tidA=$label; $tidB='Other synthetic document'}
    Assert-Equal (Get-CcUniqueSelectedRow @($rowCut) $label $tidA $mapOk) 'row-1' 'Truncated selection with unique current index'
    $matchTwo=@{$tidA=$label; $tidB='Synthetic long title secondary'}
    Assert-Equal (Get-CcUniqueSelectedRow @($rowCut) $label $tidA $matchTwo) '' 'Unique toolbar cannot mask an ambiguous sidebar prefix'
    Assert-Equal (Get-CcUniqueSelectedRow @($rowCut) $label $tidA) '' 'No index no truncation match'
    $unselected=$rowCut.PSObject.Copy()
    $unselected.Selected=$false
    Assert-Equal (Get-CcUniqueSelectedRow @($rowCut,$unselected) $label $tidA $mapOk) '' 'Duplicate sidebar rows blocked'
    $rowCut.Title='Tiny...'
    Assert-Equal (Get-CcUniqueSelectedRow @($rowCut) $label $tidA $mapOk) '' 'Short truncated prefix blocked'
    $blankA=@{id=$tidA;thread_name=''}|ConvertTo-Json -Compress
    $blankB=@{id=$tidB;thread_name='  '}|ConvertTo-Json -Compress
    $mapBlank=Get-CodexSessionIndexLatestTitles -IndexLines @($recordA,$blankB)
    Assert-Equal $mapBlank.Count 1 'Unrelated untitled row does not invalidate the target'
    Assert-True $mapBlank.ContainsKey($tidA) 'Target still present'
    $mapBlank=Get-CodexSessionIndexLatestTitles -IndexLines @($recordA,$recordB,$blankA)
    Assert-True (!$mapBlank.ContainsKey($tidA)) 'Empty replacement cannot restore an older target title'
    Assert-True (!(Test-CodexThreadTitleUniqueInIndex $tidA $nav.Title $nav.Title $mapBlank)) 'Target with empty title refused'
    Assert-Equal (Get-CodexSessionIndexLatestTitles -IndexLines @($recordA,'{"id":"bad","thread_name":""}')).Count 0 'Bad ID still invalidates index'
    $snapBad=[pscustomobject]@{UiThreadState='NONE';DeepLinkVerified=$true;LaunchContinuous=$false;TitleUniqueInIndex=$false;SelectionKey='';IndexAvailable=$false}
    Assert-Equal (Get-CcEditorFailureCode $snapBad) 'DESKTOP_LAUNCH_OR_INPUT_CHANGED' 'Intervention reported before unchecked index'
    $snapBad.LaunchContinuous=$true
    Assert-Equal (Get-CcEditorFailureCode $snapBad) 'DESKTOP_INDEX_UNAVAILABLE' 'No current index'
    $snapBad.IndexAvailable=$true
    Assert-Equal (Get-CcEditorFailureCode $snapBad) 'DESKTOP_TITLE_AMBIGUOUS' 'Actual collision'
    $focusMock=@{Sends=0}
    $attempt = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $tidA -ExpectedTitle 'Synthetic Focus' -PromptText 'synthetic' -MaxReadyChecks 1 -PollDelayMs 0 `
        -SnapshotProvider { [pscustomobject]@{ThreadId=$tidA;ThreadTitle='Synthetic Focus';ComposerId='ed';LockedByOtherApp=$false;ComposerCount=1;ComposerEnabled=$true;ComposerReadOnly=$false;ComposerTextTrimmed='';SendButtonCount=0;SendButtonEnabled=$false} } `
        -SetComposerText { throw 'FOCUS_UNAVAILABLE' } -InvokeSendButton { $focusMock.Sends++ }
    Assert-Equal $attempt.ReasonCode 'DESKTOP_FOCUS_UNAVAILABLE' 'Failed focus before write is not an uncertain send'
    Assert-Equal $focusMock.Sends 0 'Never send on focus failure'

    # Hidden exact-title mirror DOM row in real OpenAI.Codex Desktop accepted ONLY with unique non-truncated index; conflicts/truncations/visible duplicates still rejected.
    $mirrorSel = [pscustomobject]@{Title=$label;Selected=$true;RuntimeId='sel-1';Visible=$true;ThreadId='';Conflict=$false}
    $mirrorHid = [pscustomobject]@{Title=$label;Selected=$false;RuntimeId='hid-1';Visible=$false;ThreadId='';Conflict=$false}
    Assert-Equal (Get-CcUniqueSelectedRow @($mirrorSel,$mirrorHid) $label $tidA $mapOk) 'sel-1' 'Real Desktop unbound hidden mirror accepted with unique non-truncated index'
    $offUnbound = $mirrorSel.PSObject.Copy(); $offUnbound.Visible = $false
    Assert-Equal (Get-CcUniqueSelectedRow @($offUnbound,$mirrorHid) $label $tidA $mapOk -ForReveal) '' 'ForReveal rejects unbound offscreen namesake before ScrollIntoView'
    $boundSel=$mirrorSel.PSObject.Copy();$boundSel.ThreadId=$tidA
    $boundHid=$mirrorHid.PSObject.Copy();$boundHid.ThreadId=$tidA
    Assert-Equal (Get-CcUniqueSelectedRow @($boundSel,$boundHid) $label $tidA $mapOk) 'sel-1' 'Explicitly bound mirror accepted'
    Assert-Equal (Get-CcUniqueSelectedRow @($mirrorSel,$mirrorHid) $label $tidA) '' 'Hidden mirror row rejected without index'
    $exactDupIdx = @{$tidA=$label; $tidB=$label}
    Assert-Equal (Get-CcUniqueSelectedRow @($mirrorSel,$mirrorHid) $label $tidA $exactDupIdx) '' 'Hidden mirror row rejected when index collides'
    $mirrorSelTrunc = [pscustomobject]@{Title='Synthetic long title...';Selected=$true;RuntimeId='sel-t';Visible=$true;ThreadId='';Conflict=$false}
    $mirrorHidTrunc = [pscustomobject]@{Title='Synthetic long title...';Selected=$false;RuntimeId='hid-t';Visible=$false;ThreadId='';Conflict=$false}
    Assert-Equal (Get-CcUniqueSelectedRow @($mirrorSelTrunc,$mirrorHidTrunc) $label $tidA $mapOk) '' 'Truncated unbound hidden mirror row rejected even with unique index'
    Assert-Equal (Get-CcUniqueSelectedRow @($mirrorSelTrunc,$mirrorHidTrunc) $label $tidA $matchTwo) '' 'Truncated hidden mirror row rejected on prefix collision'
    $mirrorForeign = $mirrorHid.PSObject.Copy(); $mirrorForeign.ThreadId = $tidB
    Assert-Equal (Get-CcUniqueSelectedRow @($mirrorSel,$mirrorForeign) $label $tidA $mapOk) '' 'Hidden mirror row with foreign UUID rejected'
    $mirrorConflict = $mirrorHid.PSObject.Copy(); $mirrorConflict.Conflict = $true
    Assert-Equal (Get-CcUniqueSelectedRow @($mirrorSel,$mirrorConflict) $label $tidA $mapOk) '' 'Hidden mirror row with conflict rejected'
    $mirrorDiffTitle = $mirrorHid.PSObject.Copy(); $mirrorDiffTitle.Title = 'Synthetic long title...'
    Assert-Equal (Get-CcUniqueSelectedRow @($mirrorSel,$mirrorDiffTitle) $label $tidA $mapOk) '' 'Hidden row with different title rejected'

    # Codex-scoped input stamp ignores input in unrelated apps and latches permanently on Codex interaction.
    Assert-Equal (Resolve-CcScopedInputStamp 100 100 100 100 999 888 @(500)) 100L 'Unchanged tick keeps baseline'
    Assert-Equal (Resolve-CcScopedInputStamp 100 100 150 100 999 888 @(500)) 100L 'Input in other app keeps baseline'
    Assert-Equal (Resolve-CcScopedInputStamp 100 100 150 100 500 888 @(500)) 150L 'Foreground Codex input breaks continuity'
    Assert-Equal (Resolve-CcScopedInputStamp 100 100 150 100 999 500 @(500)) 150L 'Cursor over Codex input breaks continuity'
    Assert-Equal (Resolve-CcScopedInputStamp 100 150 200 150 999 888 @(500)) 150L 'Scoped input change stays latched'
    Assert-Equal (Resolve-CcScopedInputStamp 100 100 -1 100 999 888 @(500)) -1L 'Negative raw tick fails closed'
    $fgM = [CcCodexDesktopUi.Win32].GetMethod('GetForegroundPid')
    $curM = [CcCodexDesktopUi.Win32].GetMethod('GetCursorWindowPid')
    Assert-True ($null -ne $fgM -and $fgM.IsStatic -and $fgM.ReturnType -eq [int]) 'Win32 helper exposes static GetForegroundPid'
    Assert-True ($null -ne $curM -and $curM.IsStatic -and $curM.ReturnType -eq [int]) 'Win32 helper exposes static GetCursorWindowPid'

    # Rollback-time input change reports DESKTOP_INPUT_CHANGED_AFTER_WRITE without wiping draft or sending.
    $rbMock = @{Writes=0;Clears=0;Sends=0;Poll=0}
    $rbRes = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $tidA -ExpectedTitle $label -PromptText 'synthetic' -MaxReadyChecks 1 -MaxSendReadyChecks 1 -PollDelayMs 0 `
        -SnapshotProvider {
            $rbMock.Poll++
            $lc = ($rbMock.Poll -lt 4)
            $txt = if ($rbMock.Writes -gt 0) { 'synthetic' } else { '' }
            [pscustomobject]@{ThreadId='';UiThreadState='NONE';DeepLinkVerified=$true;IndexAvailable=$true;TitleUniqueInIndex=$true;LaunchContinuous=$lc;SelectionKey='sel-1'
                ThreadTitle=$label;ComposerId='ed';LockedByOtherApp=$false;ComposerCount=1;ComposerEnabled=$true;ComposerReadOnly=$false
                ComposerTextTrimmed=$txt;SendThreadId='';SendUiThreadState='NONE';SendButtonCount=1;SendButtonEnabled=$false}
        } `
        -SetComposerText { param($t) if ($t) { $rbMock.Writes++ } else { $rbMock.Clears++ } } `
        -InvokeSendButton { $rbMock.Sends++ }
    Assert-Equal $rbRes.ReasonCode 'DESKTOP_INPUT_CHANGED_AFTER_WRITE' 'Rollback-time input change uses accurate code'
    Assert-Equal $rbMock.Writes 1 'Single write before rollback check'
    Assert-Equal $rbMock.Clears 0 'Do not clear after input change'
    Assert-Equal $rbMock.Sends 0 'Do not send after input change'

    foreach ($owners in @(@(0,5001),@(5001,0),@(0,0))) {
        Assert-Equal (Resolve-CcScopedInputStamp 100 100 150 100 $owners[0] $owners[1] @(500)) -1L 'Unknown input ownership blocks'
    }
    Assert-Equal (Resolve-CcScopedInputStamp 100 150 200 -1 5001 5002 @(500)) -1L 'Uncertain input remains blocked'
    Assert-Equal (Resolve-CcScopedInputStamp 100 150 100 100 5001 5002 @(500)) -1L 'Clock wrap cannot restore authorization'
    # Exercise the same mandatory guard as the live path, with synthetic samples only.
    Assert-True (!(Get-Command Invoke-LiveCodexDesktopUiResume).Parameters.ContainsKey('StrictInputGuard')) 'Input guard has no opt-out'
    Assert-True ((Get-Command Invoke-LiveCodexDesktopUiResume).Definition.Contains('Update-CcInputGuard -State $stateBox -Sample (Get-CcDesktopInputSample)')) 'Live sender always collects a guarded input sample'
    Assert-True (!(Get-Command Resolve-CcLiveInputStamp).Parameters.ContainsKey('EnforceInputStamp')) 'Input samples cannot be bypassed'
    foreach ($row in @(
        @('target',500,888,500,888,150,150),
        @('cursor',777,500,777,500,150,150),
        @('unknown',0,0,0,0,150,-1),
        @('focusChange',999,888,500,888,150,-1),
        @('cursorChange',777,888,777,999,150,-1),
        @('launchGap',0,0,777,888,150,-1),
        @('otherStable',777,888,777,888,150,100),
        @('noInput',777,888,500,888,100,100),
        @('tickFailure',777,888,777,888,-1,-1),
        @('wrap',777,888,777,888,99,-1)
    )) {
        $guard = @{RootPid=500; BaselineInputTick=100L; LastRawInputTick=100L; ScopedInputTick=100L
            LastForeground=$row[1];LastCursor=$row[2]}
        $sample = [pscustomobject]@{InputTick=$row[5];ForegroundPid=$row[3];CursorPid=$row[4]}
        $got = Update-CcInputGuard $guard $sample
        Assert-Equal $got ([long]$row[6]) "Mandatory guard: $($row[0])"
        if ($got -ne 100) {
            $later = [pscustomobject]@{InputTick=200L;ForegroundPid=777;CursorPid=888}
            Assert-Equal (Update-CcInputGuard $guard $later) $got 'An unsafe observation is sticky'
        }
    }
    $guard = @{RootPid=500; BaselineInputTick=100L; LastRawInputTick=100L; ScopedInputTick=100L
        LastForeground=777;LastCursor=888}
    Assert-Equal (Update-CcInputGuard $guard $null) -1L 'Missing sample blocked'
    Assert-Equal (Update-CcInputGuard $guard ([pscustomobject]@{InputTick=100L;ForegroundPid=777;CursorPid=888})) -1L 'Missing sample remains blocked'

    foreach ($scenario in @('before','after','final','unknown','ownerChange','outside')) {
        $guardState = @{RootPid=500; BaselineInputTick=100L; LastRawInputTick=100L; ScopedInputTick=100L
            LastForeground=777;LastCursor=888}
        if ($scenario -in @('before','after','final')) { $guardState.LastForeground=500 }
        $ctxInput = @{ Reads=0; Writes=0; Sends=0; Text='' }
        $guardResult = Invoke-CodexDesktopUiSendCore -PromptText 'synthetic' -ExpectedThreadId $tidA -ExpectedTitle $label `
            -MaxReadyChecks 1 -MaxSendReadyChecks 1 -PollDelayMs 0 -SnapshotProvider {
                $ctxInput.Reads++
                $advance = switch ($scenario) { 'after' {3} 'final' {4} default {2} }
                $sample = [pscustomobject]@{InputTick=100L;ForegroundPid=$guardState.LastForeground;CursorPid=888}
                if ($ctxInput.Reads -ge $advance) {
                    $sample.InputTick=150L
                    if ($scenario -eq 'unknown') { $sample.CursorPid=0 }
                    if ($scenario -eq 'ownerChange') { $sample.ForegroundPid=999 }
                }
                $stamp = Update-CcInputGuard $guardState $sample
                [pscustomobject]@{InputChanged=($stamp -ne 100L);ThreadId='';UiThreadState='NONE'
                    DeepLinkVerified=$true;IndexAvailable=$true;TitleUniqueInIndex=$true;LaunchContinuous=($stamp -eq 100L)
                    SelectionKey='sel';ThreadTitle=$label;ComposerId='ed';LockedByOtherApp=$false
                    ComposerCount=1;ComposerEnabled=$true;ComposerReadOnly=$false;ComposerTextTrimmed=$ctxInput.Text
                    SendThreadId='';SendUiThreadState='NONE';SendButtonCount=1;SendButtonEnabled=$true}
            } -SetComposerText {param($t) $ctxInput.Writes++;$ctxInput.Text=$t} -InvokeSendButton {$ctxInput.Sends++}
        Assert-Equal $ctxInput.Sends ([int]($scenario -eq 'outside')) "Guarded sends: $scenario"
        Assert-Equal $ctxInput.Writes ([int]($scenario -in @('outside','after','final'))) "No unsafe clearing or writing: $scenario"
        Assert-Equal $guardResult.InvokedOk ($scenario -eq 'outside') "Only stable unrelated input accepted: $scenario"
        if ($scenario -ne 'outside') {
            Assert-True (!$guardResult.PSObject.Properties['RetryBeforeWrite']) 'No retry after intervention'
        }
    }
    Assert-True (!(Test-CcLaunchContinuity $launch $tidA 8152 $launch.CreatedUtc 18 $now.AddSeconds(15) -MaxAgeSec 120)) 'Changed tick blocked'
    Assert-True (Test-CcLaunchContinuity $launch $tidA 8152 $launch.CreatedUtc 17 $now.AddSeconds(80) -MaxAgeSec 120) 'Verified launch within extended readiness budget'
    Assert-True (!(Test-CcLaunchContinuity $launch $tidA 8152 $launch.CreatedUtc 17 $now.AddSeconds(126) -MaxAgeSec 120)) 'Age limit retained'

    # Exact prompt is still a user draft unless written during this single invocation.
    $exMock = @{Writes=0;Sends=0}
    $exOk = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $tidA -ExpectedTitle $label -PromptText 'CONTINUE_EXACT' -MaxReadyChecks 1 -MaxSendReadyChecks 1 -PollDelayMs 0 `
        -SnapshotProvider { [pscustomobject]@{ThreadId='';UiThreadState='NONE';DeepLinkVerified=$true;IndexAvailable=$true;TitleUniqueInIndex=$true;LaunchContinuous=$true;SelectionKey='sel-1'
            ThreadTitle=$label;ComposerId='ed';LockedByOtherApp=$false;ComposerCount=1;ComposerEnabled=$true;ComposerReadOnly=$false
            ComposerTextTrimmed='CONTINUE_EXACT';SendThreadId='';SendUiThreadState='NONE';SendButtonCount=1;SendButtonEnabled=$true} } `
        -SetComposerText { $exMock.Writes++ } -InvokeSendButton { $exMock.Sends++ }
    Assert-True (!$exOk.InvokedOk) 'Exact draft is not permission to send'
    Assert-Equal $exOk.ReasonCode 'DESKTOP_COMPOSER_NOT_EMPTY' 'Draft blocks injection'
    Assert-Equal $exMock.Writes 0 'No rewrite when exact prompt already present'
    Assert-Equal $exMock.Sends 0 'Zero sends for matching draft'
    $exForeign = Invoke-CodexDesktopUiSendCore -ExpectedThreadId $tidA -ExpectedTitle $label -PromptText 'CONTINUE_EXACT' -MaxReadyChecks 1 -MaxSendReadyChecks 1 -PollDelayMs 0 `
        -SnapshotProvider { [pscustomobject]@{ThreadId='';UiThreadState='NONE';DeepLinkVerified=$true;IndexAvailable=$true;TitleUniqueInIndex=$true;LaunchContinuous=$true;SelectionKey='sel-1'
            ThreadTitle=$label;ComposerId='ed';LockedByOtherApp=$false;ComposerCount=1;ComposerEnabled=$true;ComposerReadOnly=$false
            ComposerTextTrimmed='user own draft';SendThreadId='';SendUiThreadState='NONE';SendButtonCount=1;SendButtonEnabled=$true} } `
        -SetComposerText { $exMock.Writes++ } -InvokeSendButton { $exMock.Sends++ }
    Assert-Equal $exForeign.ReasonCode 'DESKTOP_COMPOSER_NOT_EMPTY' 'Foreign user draft still rejected'
    Assert-Equal $exMock.Sends 0 'Never send over foreign user draft'

    # Auto-retry continuation engine verifies rollout before retrying and stops immediately once started.
    $baseTurn = '33333333-3333-4333-8333-333333333333'
    $newTurn  = '44444444-4444-4444-8444-444444444444'
    $restartUtc = [datetime]::new(2026,12,28,4,0,0,[DateTimeKind]::Utc)
    $fakeTask = [pscustomobject]@{
        ThreadId=$tidA; RolloutPath='fake.jsonl'; State='FAILED_USAGE_LIMIT'; UnfinishedTurnId=$baseTurn
        LastStartedTurnId=$baseTurn; LastStartedTsUtc=$restartUtc.AddSeconds(-30)
        LastEventTurnId=$baseTurn; LastEventTimestampUtc=$restartUtc.AddSeconds(-10); FileLength=100L
    }
    $openSt = [pscustomobject]@{
        ThreadId=$tidA; Originator='Codex Desktop'; RolloutPath='fake.jsonl'; UnfinishedTurnId=$baseTurn
        State='FAILED_USAGE_LIMIT'; LastStartedTurnId=$baseTurn; LastCompletedTurnId=''
        LastEventTurnId=$baseTurn; LastEventReason='usage_limit_exceeded'; LastStartedTsUtc=$restartUtc.AddSeconds(-30)
        LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(-10); LastActivityTsUtc=$restartUtc.AddSeconds(-10); FileLength=100L
    }
    $startedSt = [pscustomobject]@{
        ThreadId=$tidA; Originator='Codex Desktop'; RolloutPath='fake.jsonl'; UnfinishedTurnId=$newTurn
        State='IN_PROGRESS'; LastStartedTurnId=$newTurn; LastCompletedTurnId=''
        LastEventTurnId=$newTurn; LastEventReason=''; LastStartedTsUtc=$restartUtc.AddSeconds(5)
        LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(5); LastActivityTsUtc=$restartUtc.AddSeconds(5); FileLength=250L
    }
    $errSt = [pscustomobject]@{
        ThreadId=$tidA; Originator='Codex Desktop'; RolloutPath='fake.jsonl'; UnfinishedTurnId=$newTurn
        State='FAILED_USAGE_LIMIT'; LastStartedTurnId=$newTurn; LastCompletedTurnId=''
        LastEventTurnId=$newTurn; LastEventReason='usage_limit_exceeded'; LastStartedTsUtc=$restartUtc.AddSeconds(5)
        LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(6); LastActivityTsUtc=$restartUtc.AddSeconds(6); FileLength=260L
    }

    # Case 1: attempt 1 fails pre-send, attempt 2 succeeds and rollout starts new turn.
    $c1 = @{Sent=0;Roll=0;Retries=0}
    $r1 = Invoke-CodexDesktopUiContinueWithRetry -Task $fakeTask -RestartCompletedAtUtc $restartUtc -MaxAttempts 4 -VerifyWaitSec 0 -FinalVerifyWaitSec 0 -UncertainWaitSec 0 -RetryDelayMs 0 -PollIntervalMs 0 `
        -RolloutStateProvider { $c1.Roll++; if ($c1.Sent -ge 1) { $startedSt } else { $openSt } } `
        -OnBeforeRetry { $c1.Retries++ } `
        -AttemptSend { param($a) if ($a -eq 1) { [pscustomobject]@{InvokedOk=$false;RetryBeforeWrite=$true;ReasonCode='DESKTOP_SIDEBAR_UNPROVEN';Detail='temp'} } else { $c1.Sent++; [pscustomobject]@{InvokedOk=$true;ReasonCode='OK';Detail='sent'} } }
    Assert-True ($r1.InvokedOk -and $r1.Verified) 'Retry succeeds after transient pre-send failure'
    Assert-Equal $r1.AttemptsUsed 2 'Used 2 attempts on case 1'
    Assert-Equal $c1.Sent 1 'Sent only once on case 1'
    Assert-Equal $c1.Retries 1 'OnBeforeRetry invoked before attempt 2'

    # A submission with a delayed receipt must never cause another send.
    $c2 = @{Sends=0}
    $r2 = Invoke-CodexDesktopUiContinueWithRetry -Task $fakeTask -RestartCompletedAtUtc $restartUtc -MaxAttempts 4 -VerifyWaitSec 0 -FinalVerifyWaitSec 0 -UncertainWaitSec 0 -RetryDelayMs 0 -PollIntervalMs 0 `
        -RolloutStateProvider { if ($c2.Sends -ge 2) { $startedSt } else { $openSt } } `
        -AttemptSend { $c2.Sends++; [pscustomobject]@{InvokedOk=$true;ReasonCode='OK';Detail='sent'} }
    Assert-True (!$r2.InvokedOk -and !$r2.Verified) 'Unverified means unverified'
    Assert-Equal $r2.ReasonCode 'DESKTOP_SUBMITTED_UNVERIFIED' 'No misleading OK'
    Assert-Equal $r2.AttemptsUsed 1 'One submission only'
    Assert-Equal $c2.Sends 1 'No second send during delayed acknowledgement'

    # Case 3: attempt 1 returns DESKTOP_SEND_UNCERTAIN, rollout actually started -> no duplicate retry.
    $c3 = @{Calls=0}
    $r3 = Invoke-CodexDesktopUiContinueWithRetry -Task $fakeTask -RestartCompletedAtUtc $restartUtc -MaxAttempts 4 -VerifyWaitSec 0 -FinalVerifyWaitSec 0 -UncertainWaitSec 0 -RetryDelayMs 0 -PollIntervalMs 0 `
        -RolloutStateProvider { if ($c3.Calls -ge 1) { $startedSt } else { $openSt } } `
        -AttemptSend { $c3.Calls++; [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_SEND_UNCERTAIN';Detail='uncertain'} }
    Assert-True ($r3.InvokedOk -and $r3.Verified) 'Uncertain send verified via rollout without retry'
    Assert-Equal $r3.AttemptsUsed 1 'Stopped after attempt 1 on uncertain send that succeeded'
    Assert-Equal $c3.Calls 1 'No duplicate send on case 3'

    # Exhaust the configured limit only on explicit pre-write readiness failures.
    $c4 = @{Calls=0}
    $r4 = Invoke-CodexDesktopUiContinueWithRetry -Task $fakeTask -RestartCompletedAtUtc $restartUtc -MaxAttempts 3 -VerifyWaitSec 0 -FinalVerifyWaitSec 0 -UncertainWaitSec 0 -RetryDelayMs 0 -PollIntervalMs 0 `
        -RolloutStateProvider { $openSt } `
        -AttemptSend { $c4.Calls++; [pscustomobject]@{InvokedOk=$false;RetryBeforeWrite=$true;ReasonCode='DESKTOP_COMPOSER_NOT_READY';Detail='not ready'} }
    Assert-True ((!$r4.InvokedOk) -and (!$r4.Verified)) 'Exhausted retries return failure'
    Assert-Equal $r4.AttemptsUsed 3 'Exhausted exactly MaxAttempts'
    Assert-Equal $c4.Calls 3 'Attempted exactly 3 times'

    # Case 5: resumed turn ends with error -> stops on attempt 1 without retry loop.
    $c5 = @{Calls=0}
    $r5 = Invoke-CodexDesktopUiContinueWithRetry -Task $fakeTask -RestartCompletedAtUtc $restartUtc -MaxAttempts 4 -VerifyWaitSec 0 -FinalVerifyWaitSec 0 -UncertainWaitSec 0 -RetryDelayMs 0 -PollIntervalMs 0 `
        -RolloutStateProvider { if ($c5.Calls -ge 1) { $errSt } else { $openSt } } `
        -AttemptSend { $c5.Calls++; [pscustomobject]@{InvokedOk=$true;ReasonCode='OK';Detail='sent'} }
    Assert-Equal $r5.ReasonCode 'CONTINUATION_RESUMED_ERROR' 'Errored resumed turn aborts retries'
    Assert-Equal $r5.AttemptsUsed 1 'Stopped on attempt 1 when resumed turn errored'
    $retryArgs=@{Task=$fakeTask;RestartCompletedAtUtc=$restartUtc;MaxAttempts=5;VerifyWaitSec=0;FinalVerifyWaitSec=0;UncertainWaitSec=0;RetryDelayMs=0;PollIntervalMs=0}
    foreach($failure in @('exception','nullResult','uncertain','occupied','lostBinding','intervention','missingRead','readError','transient','external','beforeReplay','delayedProof')) {
        $metrics=@{Calls=0;Reads=0;Clicked=0}
        $readFake={
            $metrics.Reads++
            if($failure -eq 'readError'){throw 'simulated'}
            if($failure -eq 'missingRead'){return $null}
            if($failure -eq 'external' -or ($failure -eq 'beforeReplay' -and $metrics.Reads -ge 2) -or ($failure -eq 'delayedProof' -and $metrics.Reads -ge 3)){return $startedSt}
            return $openSt
        }
        $submitFake={
            $metrics.Calls++
            switch ($failure) {
                'exception' { $metrics.Clicked++;throw 'simulated after click' }
                'nullResult' { $metrics.Clicked++;return $null }
                'uncertain' { $metrics.Clicked++;$why='DESKTOP_SEND_UNCERTAIN' }
                'occupied' { $why='DESKTOP_COMPOSER_NOT_EMPTY' }
                'lostBinding' { $why='DESKTOP_THREAD_UNPROVEN' }
                'intervention' { $why='DESKTOP_INPUT_CHANGED_AFTER_WRITE' }
                'delayedProof' { $metrics.Clicked++;return [pscustomobject]@{InvokedOk=$true;ReasonCode='OK'} }
                default { $why='DESKTOP_UI_UNAVAILABLE' }
            }
            return [pscustomobject]@{InvokedOk=$false;ReasonCode=$why;RetryBeforeWrite=$true}
        }
        $retryArgs.FinalVerifyWaitSec=if($failure -eq 'delayedProof'){1}else{0}
        $retryArgs.PollIntervalMs=if($failure -eq 'delayedProof'){10}else{0}
        $resTest=Invoke-CodexDesktopUiContinueWithRetry @retryArgs -RolloutStateProvider $readFake -AttemptSend $submitFake
        $expectedCalls=if($failure -in @('missingRead','readError','external')){0}elseif($failure -eq 'transient'){5}else{1}
        Assert-Equal $metrics.Calls $expectedCalls "Bounded checks $failure"
        Assert-True ($metrics.Clicked -le 1) "At most one invocation $failure"
        Assert-Equal $resTest.Verified ($failure -in @('external','beforeReplay','delayedProof')) "Rollout proof required $failure"
    }
    $offRow=$mirrorSel.PSObject.Copy(); $offRow.Visible=$false
    $side=@{PinnedRow='';RevealTried=$false;Changed=$false;CanReveal=$true;Scrolls=0}
    $reveal={param($key) $side.Scrolls++}
    Assert-Equal (Resolve-CcSidebarSelection @($offRow) $label $tidA $mapOk $side $reveal) '' 'Scroll does not authorize send'
    Assert-Equal $side.Scrolls 1 'Exactly one scroll requested'
    Assert-Equal (Resolve-CcSidebarSelection @($offRow) $label $tidA $mapOk $side $reveal) '' 'Still invisible'
    Assert-Equal $side.Scrolls 1 'No repeat scroll'
    Assert-Equal (Resolve-CcSidebarSelection @($mirrorSel) $label $tidA $mapOk $side $reveal) 'sel-1' 'Same visible row verified after scroll'
    $otherRow=$mirrorSel.PSObject.Copy();$otherRow.RuntimeId='other'
    Assert-Equal (Resolve-CcSidebarSelection @($otherRow) $label $tidA $mapOk $side $reveal) '' 'Selection replacement blocked'
    Assert-Equal (Resolve-CcSidebarSelection @($mirrorSel) $label $tidA $mapOk $side $reveal) '' 'No revival of changed selection'
    $side=@{PinnedRow='';RevealTried=$false;Changed=$false;CanReveal=$true;Scrolls=0}
    Assert-Equal (Resolve-CcSidebarSelection @($offRow,$mirrorHid) $label $tidA $mapOk $side $reveal) '' 'Hidden namesake prevents reveal'
    Assert-Equal $side.Scrolls 0 'Ambiguous rows never navigate'
    # Integrate the outer continuation, durable receipt, inner readiness retry and editor guard.
    foreach($variant in @('transientThenOk','lateAck','unknownSend','draftSame','userIntervened','noProgress','newTurnAlready','unreadable','changedDuringWait','permanentBlock')) {
        $ctx=@{Sends=0;Writes=0;Clears=0;Rounds=0;Reads=0;Text='';Outcome=$variant}
        if ($variant -eq 'draftSame') { $ctx.Text='synthetic' }
        $orig=$fakeTask.PSObject.Copy()
        $orig | Add-Member -NotePropertyName CwdLeaf -NotePropertyValue 'test'
        $readState = {
            if ($ctx.Outcome -eq 'unreadable') { throw 'test read failure' }
            if ($ctx.Outcome -eq 'newTurnAlready' -or ($ctx.Outcome -eq 'changedDuringWait' -and $ctx.Rounds)) { return $startedSt }
            if ($ctx.Sends) {
                $ctx.Reads++
                if ($ctx.Outcome -eq 'transientThenOk' -or ($ctx.Outcome -eq 'lateAck' -and $ctx.Reads -gt 1)) { return $startedSt }
            }
            return $openSt
        }
        $fakeUI = {
            $ctx.Rounds++
            $later = $ctx.Outcome -eq 'permanentBlock' -or ($ctx.Outcome -in @('transientThenOk','changedDuringWait') -and $ctx.Rounds -eq 1)
            Invoke-CodexDesktopUiSendCore -ExpectedThreadId $tidA -ExpectedTitle 'Fixture' -PromptText 'synthetic' -MaxReadyChecks 1 -MaxSendReadyChecks 1 -PollDelayMs 0 `
                -SnapshotProvider {
                    if ($later) {return $null}
                    [pscustomobject]@{ThreadId=$tidA;ThreadTitle='Fixture';ComposerId='box';ComposerCount=1;ComposerEnabled=$true;ComposerReadOnly=$false
                        InputChanged=($ctx.Outcome -eq 'userIntervened' -and $ctx.Writes -gt 0); LockedByOtherApp=$false;ComposerTextTrimmed=$ctx.Text
                        SendButtonCount=1;SendButtonEnabled=$true;SendThreadId=$tidA}
                } -SetComposerText {param($value) if($value){$ctx.Writes++}else{$ctx.Clears++};$ctx.Text=$value} `
                -InvokeSendButton { $ctx.Sends++; if ($ctx.Outcome -eq 'unknownSend'){throw 'unknown delivery'} }
        }
        $execUI = {
            $wait=if ($ctx.Outcome -eq 'lateAck') {1} else {0}
            Invoke-CodexDesktopUiContinueWithRetry -Task $orig -RestartCompletedAtUtc $restartUtc -RolloutStateProvider $readState -AttemptSend $fakeUI `
                -MaxAttempts 20 -VerifyWaitSec 0 -FinalVerifyWaitSec $wait -UncertainWaitSec 0 -RetryDelayMs 0 -PollIntervalMs 10
        }
        $integration=@{PreRestartTasks=@($orig);RestartCompletedAtUtc=$restartUtc;ResumeTasks=$true;ReceiptRoot=(Join-Path $tempRoot ('integrate_'+$variant))
            RolloutStateProvider=$readState;ResumeExecutor=$execUI;ContinuationPrompt='synthetic'}
        $one=Invoke-CodexTaskContinuationCore @integration
        $wantSend=[int]($variant -in @('transientThenOk','lateAck','unknownSend','noProgress'))
        Assert-Equal $ctx.Sends $wantSend "End-to-end number of sends: $variant"
        Assert-Equal $ctx.Clears 0 "No foreign cleanup: $variant"
        Assert-Equal $one.SessionContinuationVerified ($variant -in @('transientThenOk','lateAck')) "Proof: $variant"
        if ($variant -in @('newTurnAlready','changedDuringWait')) {
            Assert-Equal $one.ExternalCount 1 "External recovery counted $variant"
            Assert-Equal $one.ResumedCount 0 "External recovery is not an automatic send $variant"
        }
        if ($variant -eq 'permanentBlock') {Assert-Equal $ctx.Rounds 5 'Readiness capped at five'}
        if ($variant -eq 'userIntervened') {Assert-Equal $one.ReasonCode 'DESKTOP_INPUT_CHANGED_AFTER_WRITE' 'UUID mode detects input change'}
        if ($variant -eq 'draftSame') {Assert-Equal $ctx.Writes 0 'Never adopt matching drafts'}
        $two=Invoke-CodexTaskContinuationCore @integration
        Assert-Equal $ctx.Sends $wantSend "No repeated send on reentry: $variant"
        if ($variant -in @('unknownSend','noProgress')) { Assert-Equal $two.ReasonCode 'CONTINUATION_ALREADY_RESERVED' 'Uncertain receipt retained' }
    }
    $changedPath=$startedSt.PSObject.Copy()
    $changedPath.RolloutPath='unrelated.jsonl'
    Assert-True (!(Test-RolloutShowsNewResumedTurn $fakeTask $changedPath $restartUtc).Verified) 'Another file cannot prove this attempt'
    $changedPath=$startedSt.PSObject.Copy()
    $changedPath.Originator='Other'
    Assert-True (!(Test-RolloutShowsNewResumedTurn $fakeTask $changedPath $restartUtc).Verified) 'Another client cannot prove this attempt'

    # ==============================================================================
    # Automatic read-only CLI and explicit interactive entry point
    # ==============================================================================
    Assert-Equal (Format-Win32CommandLineArg 'plain') 'plain' 'Win32 arg plain'
    Assert-Equal (Format-Win32CommandLineArg '') '""' 'Win32 arg empty'
    Assert-Equal (Format-Win32CommandLineArg 'C:\my dir\proj') '"C:\my dir\proj"' 'Win32 arg spaces'
    Assert-Equal (Format-Win32CommandLineArg 'say "hi"') '"say \"hi\""' 'Win32 arg embedded quotes'
    Assert-Equal (Format-Win32CommandLineArg 'C:\dir with space\') '"C:\dir with space\\"' 'Win32 arg trailing backslash'

    $cliDir = Join-Path $tempRoot 'cli_proj'
    [void][IO.Directory]::CreateDirectory($cliDir)
    $cliTid = '019a0000-0000-7000-8000-000000000abc'
    $cliTask = [pscustomobject]@{
        ThreadId         = $cliTid
        UnfinishedTurnId = '019a0000-0000-7000-8000-000000000def'
        RolloutPath      = (Join-Path $tempRoot 'cli_rollout.jsonl')
        Cwd              = $cliDir
        SandboxType      = 'workspace-write'
        ApprovalPolicy   = 'never'
        Originator       = 'Codex Desktop'
        State            = 'IN_PROGRESS'
        LastStartedTurnId = '019a0000-0000-7000-8000-000000000def'
        LastEventTimestampUtc = $restartUtc.AddSeconds(-10)
        FileLength       = 100L
    }
    $cliPrompt = -join @([char]0x7EE7, [char]0x7EED, [char]0x5B8C, [char]0x6210, [char]0x4EFB, [char]0x52A1)
    $synthExe = 'C:\Program Files\Codex\codex.exe'
    $autoSpec = Build-CcCliSpec $synthExe $cliTask $cliPrompt
    Assert-Equal $autoSpec.FilePath $synthExe 'Only the direct CLI is used'
    Assert-Equal $autoSpec.WorkingDirectory $cliDir 'Exact working directory preserved'
    Assert-Equal $autoSpec.Arguments ("-a never -s read-only exec resume --skip-git-repo-check $cliTid -") 'Automatic mode is non-interactive, read-only, with full thread ID and stdin'
    Assert-True ($autoSpec.RedirectInput -and !$autoSpec.Interactive -and !$autoSpec.Arguments.Contains($cliPrompt)) 'Prompt kept off automatic command line'
    $manualSpec = Build-CcCliSpec $synthExe $cliTask $cliPrompt -InteractiveCli
    Assert-Equal $manualSpec.Arguments ("-a never -s read-only resume --no-daemon $cliTid " + $cliPrompt) 'Manual interactive mode is separate, read-only, and uses --no-daemon'
    Assert-True ($manualSpec.Interactive -and !$manualSpec.RedirectInput) 'Manual mode has console input'
    $otherCliTid = '019a0000-0000-7000-8000-000000000ffe'
    Assert-True (Test-CcConflictingCliResumeProcess -Processes @([pscustomobject]@{ Name='codex.exe'; CommandLine=("codex.exe -a never -s read-only resume --no-daemon $cliTid prompt") }) -TargetTasks @($cliTask)) 'Same-thread resume --no-daemon detected as conflict'
    Assert-True (-not (Test-CcConflictingCliResumeProcess -Processes @([pscustomobject]@{ Name='codex.exe'; CommandLine=("codex.exe -a never -s read-only resume --no-daemon $otherCliTid prompt") }) -TargetTasks @($cliTask))) 'Different-thread resume --no-daemon allowed to coexist'
    $withSemi = $cliTask.PSObject.Copy()
    $withSemi.Cwd = Join-Path $tempRoot 'space ; project'
    [void][IO.Directory]::CreateDirectory($withSemi.Cwd)
    $semiSpec = Build-CcCliSpec $synthExe $withSemi 'continue;echo hi'
    Assert-Equal $semiSpec.WorkingDirectory $withSemi.Cwd 'Special directory characters remain literal'
    Assert-Equal $semiSpec.Arguments $autoSpec.Arguments 'No prompt or directory interpolation'
    foreach ($sourceSandbox in @('read-only','workspace-write','danger-full-access')) {
        foreach ($sourcePolicy in @('never','on-request','on-failure','untrusted')) {
            $alternate = $cliTask.PSObject.Copy()
            $alternate.SandboxType=$sourceSandbox; $alternate.ApprovalPolicy=$sourcePolicy
            Assert-Equal (Build-CcCliSpec $synthExe $alternate $cliPrompt).Arguments $autoSpec.Arguments 'Source cannot elevate automatic CLI'
            Assert-Equal (Build-CcCliSpec $synthExe $alternate $cliPrompt -InteractiveCli).Arguments $manualSpec.Arguments 'Source cannot elevate manual CLI'
        }
    }
    foreach ($badPrompt in @('-bad',"line1`nline2",' ',"x`0y")) {
        $rejected=$false
        try { [void](Build-CcCliSpec $synthExe $cliTask $badPrompt) } catch { $rejected=$true }
        Assert-True $rejected 'Unsafe prompt rejected'
    }
    foreach ($badKey in @('ThreadId','Cwd','ApprovalPolicy','SandboxType','UnfinishedTurnId')) {
        $invalidTask=$cliTask.PSObject.Copy(); $invalidTask.$badKey=''
        $rejected=$false
        try { [void](Build-CcCliSpec $synthExe $invalidTask $cliPrompt) } catch { $rejected=$true }
        Assert-True $rejected ("Missing $badKey rejected")
    }
    foreach ($badExe in @('relative\codex.exe','C:\app\other.exe','C:\app\codex.exe"')) {
        $rejected=$false
        try { [void](Build-CcCliSpec $badExe $cliTask $cliPrompt) } catch { $rejected=$true }
        Assert-True $rejected 'Invalid CLI executable rejected'
    }

    $cliPolls = @{ N = 0 }
    $cliOk = Wait-CodexInteractiveCliTurnStart -Task $cliTask -RestartCompletedAtUtc $restartUtc -TimeoutSec 5 -PollIntervalMs 1 -RolloutStateProvider {
        param($p)
        $cliPolls.N++
        $turn = if ($cliPolls.N -ge 3) { '019a0000-0000-7000-8000-000000009999' } else { $cliTask.UnfinishedTurnId }
        return [pscustomobject]@{
            ThreadId=$cliTid; RolloutPath=$cliTask.RolloutPath; Originator='Codex Desktop'; State='IN_PROGRESS'
            UnfinishedTurnId=$turn; LastStartedTurnId=$turn; LastStartedTsUtc=$restartUtc.AddSeconds(1)
            LastCompletedTurnId=''; LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(2)
            FileLength=200L; LastTurnAbortedError=''
        }
    }
    Assert-True ($cliOk.InvokedOk -and $cliOk.Verified -and $cliOk.ReasonCode -ceq 'OK' -and $cliOk.NewTurnId -ceq '019a0000-0000-7000-8000-000000009999') 'Wait-CodexInteractiveCliTurnStart verifies new turn on poll 3'

    $cliEarly = Wait-CodexInteractiveCliTurnStart -Task $cliTask -RestartCompletedAtUtc $restartUtc -TimeoutSec 5 -PollIntervalMs 1 -ProcessExitChecker { $true } -RolloutStateProvider {
        param($p)
        return [pscustomobject]@{
            ThreadId=$cliTid; RolloutPath=$cliTask.RolloutPath; Originator='Codex Desktop'; State='IN_PROGRESS'
            UnfinishedTurnId=$cliTask.UnfinishedTurnId; LastStartedTurnId=$cliTask.UnfinishedTurnId; LastStartedTsUtc=$restartUtc.AddSeconds(-10)
            LastCompletedTurnId=''; LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(-10)
            FileLength=100L; LastTurnAbortedError=''
        }
    }
    Assert-True ((-not $cliEarly.InvokedOk) -and $cliEarly.ReasonCode -ceq 'CLI_DIALOG_EXITED_EARLY') 'Early CLI exit detected cleanly'

    $cliTimeout = Wait-CodexInteractiveCliTurnStart -Task $cliTask -RestartCompletedAtUtc $restartUtc -TimeoutSec 1 -PollIntervalMs 50 -RolloutStateProvider { param($p) return $null }
    Assert-True ((-not $cliTimeout.InvokedOk) -and $cliTimeout.ReasonCode -ceq 'CLI_DIALOG_START_UNVERIFIED') 'CLI start timeout reported cleanly'

    Assert-True ((Get-Command Invoke-LiveCodexResumeExecutor).Parameters.ContainsKey('HeadlessExecOnly')) 'Invoke-LiveCodexResumeExecutor keeps HeadlessExecOnly fallback switch'

    # CLI_DIALOG_* reason codes must pass through Invoke-CodexTaskContinuationCore intact
    $cliTaskCore = $cliTask.PSObject.Copy()
    $cliTaskCore | Add-Member -NotePropertyName CwdLeaf -NotePropertyValue 'cli_work' -Force
    foreach ($cliCode in @('CLI_DIALOG_START_UNVERIFIED', 'CLI_DIALOG_EXITED_EARLY', 'CLI_DIALOG_TURN_ERROR')) {
        $cliStPre = [pscustomobject]@{
            ThreadId=$cliTid; RolloutPath=$cliTaskCore.RolloutPath; Originator='Codex Desktop'; State='IN_PROGRESS'; Cwd=$cliDir; SandboxType='workspace-write'; ApprovalPolicy='never'
            UnfinishedTurnId=$cliTaskCore.UnfinishedTurnId; LastStartedTurnId=$cliTaskCore.UnfinishedTurnId
            LastStartedTsUtc=$restartUtc.AddSeconds(-10); LastCompletedTurnId=''; LastCompletedTsUtc=$null
            LastEventTimestampUtc=$restartUtc.AddSeconds(-10); FileLength=100L; LastTurnAbortedError=''
        }
        $coreFail = Invoke-CodexTaskContinuationCore `
            -PreRestartTasks @($cliTaskCore) `
            -RestartCompletedAtUtc $restartUtc `
            -ResumeTasks `
            -ContinuationMode 'ExecResume' `
            -RolloutStateProvider ({ param($p) return $cliStPre }.GetNewClosure()) `
            -ResumeExecutor ({ param($t, $m, $pr) return [pscustomobject]@{ InvokedOk=$false; ReasonCode=$cliCode; CliWindowTitle='Codex CLI - 019a0000'; CliProcessId=4321; Detail=($cliCode + ':synth') } }.GetNewClosure())
        Assert-Equal $coreFail.ReasonCode $cliCode ("Core preserves reason code $cliCode")
        Assert-Equal $coreFail.TaskReports[0].CliWindowTitle 'Codex CLI - 019a0000' ("Core keeps CliWindowTitle on $cliCode")
        Assert-Equal $coreFail.TaskReports[0].CliProcessId 4321 ("Core keeps CliProcessId on $cliCode")
    }

    # Verified ExecResume propagates CliWindowTitle and CliProcessId onto TaskReports
    $cliPollCore = @{ N = 0 }
    $coreCliOk = Invoke-CodexTaskContinuationCore `
        -PreRestartTasks @($cliTaskCore) `
        -RestartCompletedAtUtc $restartUtc `
        -ResumeTasks `
        -ContinuationMode 'ExecResume' -InteractiveCli `
        -RolloutStateProvider ({
            param($p)
            $cliPollCore.N++
            if ($cliPollCore.N -eq 1) {
                return [pscustomobject]@{
                    ThreadId=$cliTid; RolloutPath=$cliTaskCore.RolloutPath; Originator='Codex Desktop'; State='IN_PROGRESS'; Cwd=$cliDir; SandboxType='workspace-write'; ApprovalPolicy='never'
                    UnfinishedTurnId=$cliTaskCore.UnfinishedTurnId; LastStartedTurnId=$cliTaskCore.UnfinishedTurnId
                    LastStartedTsUtc=$restartUtc.AddSeconds(-10); LastCompletedTurnId=''; LastCompletedTsUtc=$null
                    LastEventTimestampUtc=$restartUtc.AddSeconds(-10); FileLength=100L; LastTurnAbortedError=''
                }
            }
            $turn = '019a0000-0000-7000-8000-00000000aaaa'
            return [pscustomobject]@{
                ThreadId=$cliTid; RolloutPath=$cliTaskCore.RolloutPath; Originator='Codex Desktop'; State='IN_PROGRESS'
                UnfinishedTurnId=$turn; LastStartedTurnId=$turn; LastStartedTsUtc=$restartUtc.AddSeconds(1)
                LastCompletedTurnId=''; LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(2)
                FileLength=200L; LastTurnAbortedError=''
            }
        }.GetNewClosure()) `
        -ResumeExecutor ({ param($t, $m, $pr) return [pscustomobject]@{ InvokedOk=$true; NewTurnId='019a0000-0000-7000-8000-00000000aaaa'; ReasonCode='OK'; CliWindowTitle='Codex CLI - 019a0000'; CliProcessId=5678; Detail='OK:synth' } }.GetNewClosure())
    Assert-True $coreCliOk.SessionContinuationVerified 'Verified ExecResume succeeds'
    Assert-Equal $coreCliOk.TaskReports[0].CliWindowTitle 'Codex CLI - 019a0000' 'Verified ExecResume keeps CliWindowTitle'
    Assert-Equal $coreCliOk.TaskReports[0].CliProcessId 5678 'Verified ExecResume keeps CliProcessId'

    $execBody = (Get-Command Invoke-LiveCodexResumeExecutor).Definition
    Assert-True ($execBody -notmatch 'Show-CodexCliDialogWindow|EnumWindows|SetForegroundWindow|wt\.exe') 'No CLI window enumeration or focus stealing'
    Assert-True ($execBody.Contains('Wait-CcReadOnlyCli') -and $execBody.Contains('RedirectStandardInput = $true')) 'Live default uses bounded wait and redirected input'
    $synthRunning = $cliStPre.PSObject.Copy()
    $synthRunning.LastStartedTurnId='turn-new'; $synthRunning.UnfinishedTurnId='turn-new'
    $synthRunning.LastStartedTsUtc=$restartUtc.AddSeconds(1); $synthRunning.LastEventTimestampUtc=$restartUtc.AddSeconds(1)
    $synthRunning.FileLength=200L
    $synthDone = $synthRunning.PSObject.Copy()
    $synthDone.State='COMPLETED'; $synthDone.UnfinishedTurnId=''; $synthDone.FileLength=300L
    $synthDone.LastCompletedTurnId='turn-new'; $synthDone.LastCompletedTsUtc=$restartUtc.AddSeconds(2)
    $synthDone.LastEventTimestampUtc=$synthDone.LastCompletedTsUtc
    foreach ($scenario in @('ok','wrong-turn','running','missing','wrong-file','foreign','exit','timeout','bad-exit','wrong-order','old-start','changed-start','uncertain')) {
        $synthFinal=$synthDone.PSObject.Copy(); $synthWait=@{N=0}; $synthWriter=@{Pending=$true}
        $synthTimeout=2
        switch ($scenario) {
            'wrong-turn' { $synthFinal.LastStartedTurnId='other'; $synthFinal.LastCompletedTurnId='other' }
            'running'    { $synthFinal=$synthRunning }
            'missing'    { $synthFinal=$null }
            'wrong-file' { $synthFinal.RolloutPath+='-other' }
            'foreign'    { $synthFinal.ThreadId='019a0000-0000-7000-8000-00000000bbbc' }
            'timeout'    { $synthTimeout=0 }
            'wrong-order'{ $synthFinal.LastCompletedTsUtc=$restartUtc }
            'old-start'  { $synthFinal.LastStartedTsUtc=$restartUtc.AddSeconds(-1) }
            'changed-start' { $synthFinal.LastStartedTurnId='other' }
        }
        $waitResult=Wait-CcReadOnlyCli -Task $cliTaskCore -StartedUtc $restartUtc -Writer $synthWriter `
            -WaitExit { param($ms) $synthWait.N++; if ($scenario -eq 'uncertain') {return 'unknown'}; return ($synthWait.N -ge 2) } `
            -ReadExitCode { if ($scenario -eq 'exit') {return 1}; if ($scenario -eq 'bad-exit') {return '0'}; return 0 } `
            -ReadRollout { param($p) if ($synthWait.N -eq 1) {return $synthRunning}; return $synthFinal } `
            -TimeoutSec $synthTimeout -PollMs 0
        Assert-Equal $waitResult.InvokedOk ($scenario -eq 'ok') ("Exit and complete proof $scenario")
        Assert-Equal $synthWriter.Pending ($scenario -in @('timeout','uncertain')) ("Pending writer $scenario")
        Assert-Equal $waitResult.WriterReleased (!$synthWriter.Pending) ("Release evidence $scenario")
        if ($scenario -eq 'ok') { Assert-Equal $waitResult.NewTurnId 'turn-new' 'Completed ID bound' }
    }
    foreach ($scenario in @('ok','missing-id','different-id','missing-release','busy','string-release','running','mismatch','Cwd','SandboxType','ApprovalPolicy')) {
        $synthBefore=$cliStPre.PSObject.Copy(); $synthAfter=$synthDone.PSObject.Copy()
        $synthReply=[pscustomobject]@{InvokedOk=$true;NewTurnId='turn-new';WriterReleased=$true}
        $synthCalls=@{Read=0;Send=0}; $synthReceipt=Join-Path $tempRoot ('cli-proof-'+$scenario)
        $preChanged=$scenario -in @('Cwd','SandboxType','ApprovalPolicy')
        if ($preChanged) { $synthBefore.$scenario='changed' }
        switch ($scenario) {
            'missing-id' { $synthReply.PSObject.Properties.Remove('NewTurnId') }
            'different-id' { $synthReply.NewTurnId='different' }
            'missing-release' { $synthReply.PSObject.Properties.Remove('WriterReleased') }
            'busy' { $synthReply.WriterReleased=$false }
            'string-release' { $synthReply.WriterReleased='true' }
            'running' { $synthAfter=$synthRunning }
            'mismatch' { $synthAfter.LastStartedTurnId='different' }
        }
        $synthArgs=@{PreRestartTasks=@($cliTaskCore);RestartCompletedAtUtc=$restartUtc;ResumeTasks=$true;ContinuationMode='ExecResume';ReceiptRoot=$synthReceipt
            RolloutStateProvider={param($p) $synthCalls.Read++; if ($synthCalls.Read -eq 1) {return $synthBefore}; return $synthAfter}
            ResumeExecutor={param($t,$m,$pr) $synthCalls.Send++; return $synthReply}}
        $synthResult=Invoke-CodexTaskContinuationCore @synthArgs
        Assert-Equal $synthResult.SessionContinuationVerified ($scenario -eq 'ok') ("Core proof $scenario")
        Assert-Equal $synthCalls.Send ([int](!$preChanged)) ("Preflight count $scenario")
        if (!$preChanged) {
            $synthCalls.Read=0
            $secondRun=Invoke-CodexTaskContinuationCore @synthArgs
            Assert-Equal $secondRun.ReasonCode 'CONTINUATION_ALREADY_RESERVED' ("No retry after $scenario")
            Assert-Equal $synthCalls.Send 1 ("Single attempt $scenario")
        }
    }
    # Whole-turn proofs must survive a second read and must not accept late completions alone.
    foreach ($caseName in @('ok','preLaunch','mismatch','clock','no-start','closed-active','other-active')) {
        $proofState = $synthDone.PSObject.Copy()
        switch($caseName) {
            'preLaunch' { $proofState.LastStartedTsUtc=$restartUtc.AddSeconds(-1) }
            'mismatch' { $proofState.LastCompletedTurnId='other-turn' }
            'clock' { $proofState.LastCompletedTsUtc=$restartUtc }
            'no-start' { $proofState.LastStartedTurnId=''; $proofState.LastStartedTsUtc=$null }
            'closed-active' { $proofState.State='IN_PROGRESS'; $proofState.UnfinishedTurnId='turn-new' }
            'other-active' { $proofState=$synthRunning.PSObject.Copy(); $proofState.UnfinishedTurnId='other-turn' }
        }
        $proofRes=Test-RolloutShowsNewResumedTurn $cliTaskCore $proofState $restartUtc
        Assert-Equal $proofRes.Verified ($caseName -ceq 'ok') "Only matching post-launch starts prove a new turn $caseName"
    }
    $outerState=@{Sends=0}
    $outerArgs=@{PreRestartTasks=@($cliTaskCore);RestartCompletedAtUtc=$restartUtc;ResumeTasks=$true;ContinuationMode='ExecResume'
        RolloutStateProvider={param($p) return $synthRunning}
        ResumeExecutor={param($t,$m,$pr) $outerState.Sends++; throw 'unexpected execution'}}
    $externalResult=Invoke-CodexTaskContinuationCore @outerArgs
    Assert-True (!$externalResult.SessionContinuationVerified -and $externalResult.ReasonCode -ceq 'CLI_EXTERNAL_TURN') 'External start cannot complete this CLI invocation'
    Assert-Equal $outerState.Sends 0 'No external task duplicate'
    $outerArgs.PreRestartTasks=@($cliTaskCore,$cliTaskCore)
    $outerArgs.AllowMultipleTasks=$true
    foreach ($interactiveMode in @($true,$false)) {
        $caught=$false
        try { [void](Invoke-CodexTaskContinuationCore @outerArgs -InteractiveCli:$interactiveMode) }
        catch { $caught=$_.Exception.Message -cin @('CLI_REQUIRES_ONE_TARGET','INTERACTIVE_CLI_REQUIRES_ONE_EXPLICIT_EXEC_RESUME') }
        Assert-True $caught 'Multiple CLI writers refused before any launch'
    }
    Assert-Equal $outerState.Sends 0 'No second CLI launched'
    $dupRoot=Join-Path $tempRoot 'dupe-rollouts'
    [void][IO.Directory]::CreateDirectory($dupRoot)
    foreach ($f in @('rollout-a.jsonl','rollout-b.jsonl')) {
        $meta=@{type='session_meta';payload=@{id=$cliTid;originator='Codex Desktop';cwd=$cliDir}}|ConvertTo-Json -Compress
        $eventLine=New-EvLine -Ts '2026-12-27T16:05:00.000Z' -PayloadType task_started -TurnId 'one'
        $ctx=@{type='turn_context';payload=@{turn_id='one';cwd=$cliDir;approval_policy='never';sandbox_policy=@{type='read-only'}}}|ConvertTo-Json -Depth 4 -Compress
        $dupPath=Join-Path $dupRoot $f
        [IO.File]::WriteAllLines($dupPath,@($meta,$eventLine,$ctx),[Text.UTF8Encoding]::new($false))
        [IO.File]::SetLastWriteTimeUtc($dupPath,$nowUtc)
    }
    $dupScan=Find-InterruptedCodexDesktopTasks -SessionsRoot $dupRoot -ReferenceNowUtc $nowUtc
    Assert-Equal $dupScan.Status 'SCAN_INCOMPLETE' 'Two live rollout files for one thread do not resolve by timestamp'

    # Rollout segmentation: <thread>_<seg>.jsonl cleanly supersedes earlier terminated rollout for same thread
    $segRoot = Join-Path $tempRoot 'seg-rollouts'
    [void][IO.Directory]::CreateDirectory($segRoot)
    $segTid = '11111111-2222-4333-8444-555555555555'
    $segUid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee'
    $oldSegPath = Join-Path $segRoot ("rollout-2026-12-29T11-41-46-$segTid.jsonl")
    $newSegPath = Join-Path $segRoot ("rollout-2026-12-29T13-01-17-$segTid" + '_' + "$segUid.jsonl")
    $oldMeta = @{type='session_meta';payload=@{id=$segTid;originator='Codex Desktop';cwd=$cliDir;timestamp='2026-12-29T03:41:46.886Z'}} | ConvertTo-Json -Compress
    $newMeta = @{type='session_meta';payload=@{id=$segTid;originator='Codex Desktop';cwd=$cliDir;timestamp='2026-12-29T05:01:17.990Z'}} | ConvertTo-Json -Compress
    $oldStart = New-EvLine -Ts '2026-12-29T05:00:45.000Z' -PayloadType task_started -TurnId 'old-turn'
    $oldAbort = @{timestamp='2026-12-29T05:00:47.000Z';type='event_msg';payload=@{type='turn_aborted';turn_id='old-turn';reason='interrupted'}} | ConvertTo-Json -Compress
    $newStart = New-EvLine -Ts '2026-12-29T05:27:00.000Z' -PayloadType task_started -TurnId 'new-turn'
    $newCtx   = @{type='turn_context';payload=@{turn_id='new-turn';cwd=$cliDir;approval_policy='never';sandbox_policy=@{type='danger-full-access'}}} | ConvertTo-Json -Depth 4 -Compress
    $segNow   = [datetime]::Parse('2026-12-29T05:30:00.000Z').ToUniversalTime()
    [IO.File]::WriteAllLines($oldSegPath, @($oldMeta, $oldStart, $oldAbort), [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllLines($newSegPath, @($newMeta, $newStart, $newCtx), [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTimeUtc($oldSegPath, [datetime]::Parse('2026-12-29T05:00:47.000Z').ToUniversalTime())
    [IO.File]::SetLastWriteTimeUtc($newSegPath, [datetime]::Parse('2026-12-29T05:27:05.000Z').ToUniversalTime())
    $segScan = Find-InterruptedCodexDesktopTasks -SessionsRoot $segRoot -ReferenceNowUtc $segNow -IncludeAbortedTasks
    Assert-Equal $segScan.Status 'OK' 'Segmented rollout cleanly supersedes earlier terminated rollout for same thread'
    Assert-Equal @($segScan.UnfinishedTasks).Count 1 'Returns exact 1 active segmented rollout task'
    Assert-Equal $segScan.UnfinishedTasks[0].RolloutPath $newSegPath 'Selects newer segmented rollout file'

    $badSegPath = Join-Path $segRoot ("rollout-2026-12-29T12-59-00-$segTid" + '_99999999-bbbb-4ccc-8ddd-eeeeeeeeeeee.jsonl')
    [IO.File]::WriteAllLines($badSegPath, @($newMeta, $newStart, $newCtx), [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTimeUtc($badSegPath, [datetime]::Parse('2026-12-29T05:26:00.000Z').ToUniversalTime())
    $badSegScan = Find-InterruptedCodexDesktopTasks -SessionsRoot $segRoot -ReferenceNowUtc $segNow -IncludeAbortedTasks
    Assert-Equal $badSegScan.Status 'SCAN_INCOMPLETE' 'Two active segmented rollouts still fail closed with SCAN_INCOMPLETE'
    Remove-Item -LiteralPath $badSegPath -Force
    $overlapOld = @{timestamp='2026-12-29T05:02:00.000Z';type='event_msg';payload=@{type='turn_aborted';turn_id='old-turn';reason='interrupted'}} | ConvertTo-Json -Compress
    [IO.File]::WriteAllLines($oldSegPath, @($oldMeta, $oldStart, $overlapOld), [Text.UTF8Encoding]::new($false))
    [IO.File]::SetLastWriteTimeUtc($oldSegPath, [datetime]::Parse('2026-12-29T05:02:00.000Z').ToUniversalTime())
    $overlapScan = Find-InterruptedCodexDesktopTasks -SessionsRoot $segRoot -ReferenceNowUtc $segNow -IncludeAbortedTasks
    Assert-Equal $overlapScan.Status 'SCAN_INCOMPLETE' 'Overlapping activity across segments still fails closed'
    $ctxTest=Get-CodexRolloutLifecycleState $dupPath
    Assert-True (Test-CcExecContext $ctxTest) 'Matching same-turn context available'
    $otherStart=New-EvLine -Ts '2026-12-27T16:06:00.000Z' -PayloadType task_started -TurnId 'two'
    [IO.File]::AppendAllText($dupPath,$otherStart+[Environment]::NewLine)
    $changedCtx=Get-CodexRolloutLifecycleState $dupPath
    Assert-True (!(Test-CcExecContext $changedCtx)) 'A new turn cannot inherit old sandbox or approval evidence'
    [IO.File]::AppendAllText($dupPath,$ctx+[Environment]::NewLine)
    Assert-True (!(Test-CcExecContext (Get-CodexRolloutLifecycleState $dupPath))) 'A late old context cannot authorize another turn'
    $paired=Get-CodexRolloutLifecycleState $fBigComplete
    Assert-Equal $paired.LastStartedTurnId 'turn-big-new' 'Completed turn reads beyond first small tail for start evidence'

    # Test-CcEffectiveThreadNavVerified: initial launch thread vs verified in-window multi-task navigation
    $navTid1 = '11111111-1111-4111-8111-111111111111'
    $navTid2 = '22222222-2222-4222-8222-222222222222'
    $navCmd  = '"C:\Users\fake\AppData\Local\Microsoft\WindowsApps\chatgpt-desktop.exe" --single-argument codex://threads/' + $navTid1
    $navLaunch = [pscustomobject]@{ ThreadId = $navTid1; RootPid = 1234; CreatedUtc = [datetime]::UtcNow.AddSeconds(-5) }
    Assert-True (Test-CcEffectiveThreadNavVerified -RootCommandLine $navCmd -ThreadId $navTid1 -DesktopLaunch $navLaunch) 'Launch thread verified via root cmdline'
    Assert-True (-not (Test-CcEffectiveThreadNavVerified -RootCommandLine $navCmd -ThreadId $navTid2 -DesktopLaunch $navLaunch)) 'Different thread fails without NavigateWithinWindow'
    Assert-True (-not (Test-CcEffectiveThreadNavVerified -RootCommandLine $navCmd -ThreadId $navTid2 -DesktopLaunch $navLaunch -NavigateWithinWindow)) 'NavigateWithinWindow requires InWindowNavDispatched'
    Assert-True (!(Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched)) 'Dispatch alone cannot identify a second thread'
    Assert-True (!(Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -NavigationCompleted)) 'A matching title alone cannot identify a second thread'
    Assert-True (!(Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -NavigationCompleted -ObservedThreadId $navTid1)) 'Old UUID cannot identify next thread'
    Assert-True (!(Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -ObservedThreadId $navTid2)) 'Navigation timeout refuses submission'
    Assert-True (Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -NavigationCompleted -ObservedThreadId $navTid2) 'Independent UUID and navigation proof accepted'
    Assert-True (Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -NavigationCompleted -AllowTitleAndSelectionShift -PreviousTitle 'Task Alpha' -CurrentTitle 'Task Beta' -PreviousSelectionKey '1|2|row1' -CurrentSelectionKey '1|2|row2' -TitleUniqueInIndex:$true) 'No-UUID Desktop multi-task accepted only with unique index + distinct title + distinct sidebar SelectionKey shift'
    Assert-True (!(Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -NavigationCompleted -ObservedThreadId $navTid1 -AllowTitleAndSelectionShift -PreviousTitle 'Task Alpha' -CurrentTitle 'Task Beta' -PreviousSelectionKey '1|2|row1' -CurrentSelectionKey '1|2|row2' -TitleUniqueInIndex:$true)) 'Foreign or old UIA UUID overrides title/selection shift and rejects'
    Assert-True (!(Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -NavigationCompleted -AllowTitleAndSelectionShift -PreviousTitle 'Task Alpha' -CurrentTitle 'Task Beta' -PreviousSelectionKey '1|2|row1' -CurrentSelectionKey '1|2|row1' -TitleUniqueInIndex:$true)) 'Unchanged sidebar SelectionKey rejected during in-window nav'
    Assert-True (!(Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -NavigationCompleted -AllowTitleAndSelectionShift -PreviousTitle 'Task Alpha' -CurrentTitle 'Task Alpha' -PreviousSelectionKey '1|2|row1' -CurrentSelectionKey '1|2|row2' -TitleUniqueInIndex:$true)) 'Identical previous/current title rejected during in-window nav'
    Assert-True (!(Test-CcEffectiveThreadNavVerified $navCmd $navTid2 $navLaunch -NavigateWithinWindow -InWindowNavDispatched -NavigationCompleted -AllowTitleAndSelectionShift -PreviousTitle 'Task Alpha' -CurrentTitle 'Task Beta' -PreviousSelectionKey '1|2|row1' -CurrentSelectionKey '1|2|row2' -TitleUniqueInIndex:$false)) 'Non-unique index title rejected during in-window nav'
    Assert-True (-not (Test-CcEffectiveThreadNavVerified -RootCommandLine $navCmd -ThreadId $navTid1 -DesktopLaunch $navLaunch -NavigateWithinWindow -InWindowNavDispatched)) 'In-window mode rejects navigating back onto launch threadId itself'
    Assert-True (-not (Test-CcEffectiveThreadNavVerified -RootCommandLine 'C:\app\ChatGPT.exe' -ThreadId $navTid2 -DesktopLaunch $navLaunch -NavigateWithinWindow -InWindowNavDispatched)) 'In-window navigation rejects when root cmdline lacked original deep link'

    # Multi-task DesktopUiResume partial vs full verification & independent per-turn receipts
    $mtFile1 = Join-Path $tempRoot 'mt_r1.jsonl'
    $mtFile2 = Join-Path $tempRoot 'mt_r2.jsonl'
    $mtT1 = [pscustomobject]@{
        ThreadId=$navTid1; CwdLeaf='proj1'; RolloutPath=$mtFile1; Originator='Codex Desktop'; State='IN_PROGRESS'
        UnfinishedTurnId='turn-mt-1'; LastStartedTurnId='turn-mt-1'; LastStartedTsUtc=$restartUtc.AddSeconds(-10)
        LastCompletedTurnId=''; LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(-10); FileLength=100L
    }
    $mtT2 = [pscustomobject]@{
        ThreadId=$navTid2; CwdLeaf='proj2'; RolloutPath=$mtFile2; Originator='Codex Desktop'; State='IN_PROGRESS'
        UnfinishedTurnId='turn-mt-2'; LastStartedTurnId='turn-mt-2'; LastStartedTsUtc=$restartUtc.AddSeconds(-8)
        LastCompletedTurnId=''; LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(-8); FileLength=100L
    }
    $mtCalls = @{ ($mtFile1)=0; ($mtFile2)=0 }
    $mtRcptDir = Join-Path $tempRoot 'mt-receipts'
    $mtFull = Invoke-CodexTaskContinuationCore -PreRestartTasks @($mtT1, $mtT2) -RestartCompletedAtUtc $restartUtc `
        -ResumeTasks -ContinuationMode 'DesktopUiResume' -AllowMultipleTasks -MaxTasksToResume 3 -ReceiptRoot $mtRcptDir `
        -RolloutStateProvider ({
            param($p)
            $mtCalls[$p]++
            $base = if ($p -eq $mtFile1) { $mtT1 } else { $mtT2 }
            if ($mtCalls[$p] -eq 1) { return $base }
            $newTid = if ($p -eq $mtFile1) { 'new-turn-1' } else { 'new-turn-2' }
            return [pscustomobject]@{
                ThreadId=$base.ThreadId; RolloutPath=$base.RolloutPath; Originator='Codex Desktop'; State='IN_PROGRESS'
                UnfinishedTurnId=$newTid; LastStartedTurnId=$newTid; LastStartedTsUtc=$restartUtc.AddSeconds(2)
                LastCompletedTurnId=''; LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(2)
                FileLength=250L; LastTurnAbortedError=''
            }
        }.GetNewClosure()) `
        -ResumeExecutor ({ param($t,$m,$pr) return [pscustomobject]@{ InvokedOk=$true; NewTurnId=$(if($t.ThreadId -eq $navTid1){'new-turn-1'}else{'new-turn-2'}); ReasonCode='OK' } }.GetNewClosure())
    Assert-True $mtFull.SessionContinuationVerified 'Multi-task DesktopUiResume 2/2 verified'
    Assert-Equal $mtFull.ResumedCount 2 'Multi-task DesktopUiResume reports ResumedCount=2'
    Assert-Equal @(Get-ChildItem -LiteralPath $mtRcptDir -File).Count 2 'Creates 2 independent per-turn receipts'

    $mtPartCalls = @{ ($mtFile1)=0; ($mtFile2)=0 }
    $mtPart = Invoke-CodexTaskContinuationCore -PreRestartTasks @($mtT1, $mtT2) -RestartCompletedAtUtc $restartUtc `
        -ResumeTasks -ContinuationMode 'DesktopUiResume' -AllowMultipleTasks -MaxTasksToResume 3 `
        -RolloutStateProvider ({
            param($p)
            $mtPartCalls[$p]++
            $base = if ($p -eq $mtFile1) { $mtT1 } else { $mtT2 }
            if ($mtPartCalls[$p] -eq 1 -or $p -eq $mtFile2) { return $base }
            return [pscustomobject]@{
                ThreadId=$base.ThreadId; RolloutPath=$base.RolloutPath; Originator='Codex Desktop'; State='IN_PROGRESS'
                UnfinishedTurnId='new-turn-1'; LastStartedTurnId='new-turn-1'; LastStartedTsUtc=$restartUtc.AddSeconds(2)
                LastCompletedTurnId=''; LastCompletedTsUtc=$null; LastEventTimestampUtc=$restartUtc.AddSeconds(2)
                FileLength=250L; LastTurnAbortedError=''
            }
        }.GetNewClosure()) `
        -ResumeExecutor ({ param($t,$m,$pr) if($t.ThreadId -eq $navTid2){ return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_TITLE_AMBIGUOUS'; Detail='ambig' } }; return [pscustomobject]@{ InvokedOk=$true; NewTurnId='new-turn-1'; ReasonCode='OK' } }.GetNewClosure())
    Assert-True ((-not $mtPart.SessionContinuationVerified) -and $mtPart.ResumedCount -eq 1 -and $mtPart.ReasonCode -ceq 'DESKTOP_TITLE_AMBIGUOUS') 'Partial multi-task reports 1/2 resumed cleanly without losing failure reason'
    $navLaunch | Add-Member BatchGuard @{}
    $navLaunch | Add-Member InputTick 100L
    $navLaunch | Add-Member ForegroundPid 5001
    $navLaunch | Add-Member CursorPid 5002
    $batchState=Get-CcBatchState $navLaunch $navLaunch 1234 $navLaunch.CreatedUtc ([IntPtr]1) ([IntPtr]2) $false
    $again=Get-CcBatchState $navLaunch $navLaunch 1234 $navLaunch.CreatedUtc ([IntPtr]1) ([IntPtr]2) $true
    Assert-True ([object]::ReferenceEquals($batchState,$again)) 'One guard shared across the batch'
    $guardedInput=Update-CcInputGuard $again ([pscustomobject]@{InputTick=120;ForegroundPid=1234;CursorPid=1234})
    Assert-True ($guardedInput -ne 100) 'Input guarded in live target'
    $blockedReset=$false
    try{[void](Get-CcBatchState $navLaunch $navLaunch 1234 $navLaunch.CreatedUtc ([IntPtr]1) ([IntPtr]2) $true)}catch{$blockedReset=$_.Exception.Message -eq 'DESKTOP_BATCH_CONTEXT_CHANGED'}
    Assert-True $blockedReset 'Input refusal cannot reset between tasks'
    $newSample=[pscustomobject]@{InputTick=150;ForegroundPid=5001;CursorPid=5002}
    Assert-True ((Update-CcInputGuard $batchState $newSample) -ne 100) 'Outside input cannot revive interrupted batch'
    Assert-True (!(Test-CcNavigationWindow $false $restartUtc $restartUtc)) 'Dispatch alone insufficient'
    Assert-True (Test-CcNavigationWindow $true $restartUtc $restartUtc.AddSeconds(1)) 'Independent navigation time budget'
    Assert-True (!(Test-CcNavigationWindow $true $restartUtc $restartUtc.AddSeconds(-1))) 'Clock rollback blocked'
    Assert-True (!(Test-CcNavigationWindow $true $restartUtc $restartUtc.AddSeconds(31))) 'Expired navigation proof blocked'
    foreach($cause in @('DESKTOP_LAUNCH_OR_INPUT_CHANGED','DESKTOP_INPUT_CHANGED_AFTER_WRITE','DESKTOP_SEND_UNCERTAIN',
        'DESKTOP_COMPOSER_NOT_EMPTY','DESKTOP_IDENTITY_CHANGED','DESKTOP_SUBMITTED_UNVERIFIED','DESKTOP_NAVIGATION_TIMEOUT',
        'DESKTOP_DRAFT_UNPROVEN','EXCEPTION','EXTERNAL','MISSING','NO_PROGRESS','STALE_TARGET')){
        $track=@{Calls=0;Reads=0;BReads=0}
        $receiptPath=Join-Path $tempRoot ('batch-'+$cause)
        $batchArgs=@{PreRestartTasks=@($mtT1,$mtT2);RestartCompletedAtUtc=$restartUtc;ResumeTasks=$true
            ContinuationMode='DesktopUiResume';AllowMultipleTasks=$true;MaxTasksToResume=2;ReceiptRoot=$receiptPath
            RolloutStateProvider={
                param($file)
                $track.Reads++
                if($file -ceq $mtT2.RolloutPath){$track.BReads++;return $mtT2}
                if($cause -ceq 'MISSING'){return $null}
                if($cause -ceq 'STALE_TARGET'){$wrong=$mtT1.PSObject.Copy();$wrong.RolloutPath='other';return $wrong}
                if($cause -ceq 'EXTERNAL'){
                    $advanced=$mtT1.PSObject.Copy();$advanced.FileLength=200L;$advanced.LastStartedTurnId='external'
                    $advanced.UnfinishedTurnId='external';$advanced.LastStartedTsUtc=$restartUtc.AddSeconds(1)
                    return $advanced
                }
                return $mtT1
            }
            ResumeExecutor={
                param($t,$m,$pr)
                $track.Calls++
                if($cause -ceq 'EXCEPTION'){throw 'synthetic'}
                if($cause -ceq 'NO_PROGRESS'){return [pscustomobject]@{InvokedOk=$true;NewTurnId='new'}}
                return [pscustomobject]@{InvokedOk=$false;ReasonCode=$cause;Detail='synthetic'}
            }}
        $outcome=Invoke-CodexTaskContinuationCore @batchArgs
        Assert-True (!$outcome.SessionContinuationVerified) "No success after $cause"
        Assert-Equal $outcome.SkippedCount 1 "Second task skipped $cause"
        Assert-Equal $outcome.TaskReports[1].Action 'BATCH_STOPPED' "Stop reason $cause"
        Assert-Equal $outcome.ResumedCount 0 "No extra automatic completion $cause"
        Assert-Equal $outcome.ExternalCount ([int]($cause -eq 'EXTERNAL')) "Separate external count $cause"
        Assert-Equal $outcome.UnverifiedCount ([int]($cause -ne 'EXTERNAL')) "Separate unverified count $cause"
        Assert-Equal $track.Calls ([int]($cause -notin @('MISSING','EXTERNAL','STALE_TARGET'))) "No second execution $cause"
        Assert-Equal $track.BReads 0 "No navigation or read for B after $cause"
        Assert-True (!(Test-Path -LiteralPath (Get-CcTurnReceiptPath $receiptPath $mtT2))) "No receipt for skipped B $cause"
    }
    Assert-Equal (Get-CcObservedSidebarThread @($boundSel) $tidA) $tidA 'Use actual selected UUID'
    Assert-Equal (Get-CcObservedSidebarThread @($boundSel) $tidB) '' 'Foreign UUID rejected'
    Assert-Equal (Get-CcObservedSidebarThread @($mirrorSel) $tidA) '' 'No inferred UUID for navigation'
    Assert-Equal (Get-CcObservedSidebarThread @($boundSel,$boundSel) $tidA) '' 'Ambiguous selection has no proof'
    $badRow=$boundSel.PSObject.Copy(); $badRow.Visible=$false
    Assert-Equal (Get-CcObservedSidebarThread @($badRow) $tidA) '' 'Hidden row does not prove next target'
    $terminalChange=$limited.PSObject.Copy()
    $terminalChange.LastStartedTsUtc=$limited.LastStartedTsUtc.AddSeconds(1)
    Assert-True (!(Test-CcSameOpenTurn $limited $terminalChange)) 'Same terminal event cannot change start identity'

    Write-Output "ALL $($script:PassedAssertions) STAGE-3 TASK CONTINUATION OFFLINE SYNTHETIC ASSERTIONS PASSED (OFFLINE SYNTHETIC TEST ONLY; NO REAL CODEX SESSIONS TOUCHED)."
    exit 0
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
