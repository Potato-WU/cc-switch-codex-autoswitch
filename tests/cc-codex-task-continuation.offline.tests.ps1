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
            return [pscustomobject]@{ InvokedOk = $true; Detail = 'resumed' }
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
    Assert-Equal $r3E.Status 'CONTINUATION_VERIFIED' '3E: already resumed externally verified'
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
            return [pscustomobject]@{ InvokedOk = $true; Detail = 'big resumed turn completed' }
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
            return [pscustomobject]@{ InvokedOk = $true; Detail = 'started cleanly on new account' }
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

    Write-Output "ALL $($script:PassedAssertions) STAGE-3 TASK CONTINUATION OFFLINE SYNTHETIC ASSERTIONS PASSED (OFFLINE SYNTHETIC TEST ONLY; NO REAL CODEX SESSIONS TOUCHED)."
    exit 0
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
