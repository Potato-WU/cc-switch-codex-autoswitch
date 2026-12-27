# Stage 3: Interrupted Codex Desktop task detection & post-restart continuation module (Windows PowerShell 5.1).
#
# Structural lifecycle detection using bounded tail windows. Do not print raw records.
# UI sends require a stable editor and independently verifiable thread UUID.
#   4. Detects threads whose latest lifecycle event is an open task_started (IN_PROGRESS), plus optionally
#      turn_aborted / error (-IncludeAbortedTasks).
# Exec continuation is restricted to read-only child execution with bounded completion.
# UI verification records a new turn, not proof of the signed-in account.
#
# Strict fail-closed boundaries:
# - Default mode is read-only detection only (-ResumeTasks:$false).
# - Rejects >1 concurrent unfinished tasks unless -AllowMultipleTasks is explicitly supplied.
# - Skips if the thread was already resumed externally (prevents duplicate prompting).
# - Never claims SessionContinuationVerified=$true unless rollout fingerprint proves a new turn started
#   (or 0 unfinished tasks existed).
# - Pass -LoadFunctionsOnly for pure offline synthetic unit tests.
# Pure 7-bit ASCII source.

param(
    [string]$SessionsRoot = '',
    [int]$LookbackMinutes = 60,
    [switch]$IncludeAbortedTasks,
    [switch]$ResumeTasks,
    [ValidateSet('DesktopUiResume', 'ExecResume')]
    [string]$ContinuationMode = 'DesktopUiResume',
    [switch]$AllowMultipleTasks,
    [int]$MaxTasksToResume = 3,
    [switch]$WaitForCompletion,
    [int]$VerifyStartTimeoutSec = 30,
    [switch]$RestoreWindowIfMinimized,
    [string]$ContinuationPrompt = '',
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-DefaultContinuationPrompt {
    # Exact 6-char Chinese prompt built strictly from Unicode code points (pure 7-bit ASCII source).
    return (-join @([char]0x7EE7, [char]0x7EED, [char]0x5B8C, [char]0x6210, [char]0x4EFB, [char]0x52A1))
}

function ConvertTo-SafeUtcDateTime {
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
        $dto = [System.DateTimeOffset]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
        return $dto.UtcDateTime
    } catch {
        return $null
    }
}

function Read-RolloutFirstLineAndTailLines {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [int]$TailBytes = 524288
    )

    $fs = [System.IO.FileStream]::new(
        $FilePath,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite
    )
    try {
        $fileLen = [long]$fs.Length
        if ($fileLen -le 0) {
            return [pscustomobject]@{ FileLength = 0L; FirstLine = ''; TailLines = @() }
        }

        # Do not interpret a partial final JSONL record as a missing termination.
        $fs.Position=$fileLen-1
        if ($fs.ReadByte() -ne 10) { throw 'ROLLOUT_PARTIAL_LINE' }
        $fs.Position=0
        $srFirst = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true, 4096, $true)
        $firstLine = $srFirst.ReadLine()
        $srFirst.Dispose()

        $startPos = [Math]::Max(0L,$fileLen-$TailBytes)
        $partial = $false
        if ($startPos -gt 0) { $fs.Position=$startPos-1; $partial=$fs.ReadByte() -ne 10 }
        $take = [int]($fileLen - $startPos)
        $lines = [Collections.Generic.List[string]]::new()
        if ($take -gt 0) {
            $buf = [byte[]]::new($take)
            $fs.Position = $startPos
            $readTotal = 0
            while ($readTotal -lt $take) {
                $got = $fs.Read($buf, $readTotal, ($take - $readTotal))
                if ($got -le 0) { throw 'ROLLOUT_CHANGED_DURING_READ' }
                $readTotal += $got
            }
            $sliceStart = 0
            if ($partial) {
                $nlIdx = [Array]::IndexOf($buf, [byte]10)
                if ($nlIdx -lt 0 -or ($nlIdx + 1) -ge $take) {
                    $sliceStart = $take
                } else {
                    $sliceStart = $nlIdx + 1
                }
            }
            if ($sliceStart -lt $take) {
                $txt = [Text.Encoding]::UTF8.GetString($buf, $sliceStart, ($take - $sliceStart))
                foreach ($rawLine in $txt.Split([char]10)) {
                    $line = $rawLine.TrimEnd([char]13)
                    if ($line.Length -eq 0) { continue }
                    if ($line.Contains('"event_msg"') -or $line.Contains('"turn_context"')) {
                        if ($line.Contains('"task_started"') -or $line.Contains('"task_complete"') -or
                            $line.Contains('"turn_aborted"') -or $line.Contains('"turn_context"') -or $line.Contains('"error"')) {
                            $lines.Add($line)
                            continue
                        }
                    }
                    if ($line -match '^\s*\{\s*"timestamp"\s*:\s*"([^"]{1,64})"') { $lines.Add('{"timestamp":"' + $Matches[1] + '"}') }
                }
            }
        }
        if ($fs.Length -lt $fileLen) { throw 'ROLLOUT_CHANGED_DURING_READ' }

        return [pscustomobject]@{
            FileLength = $fileLen
            FirstLine  = if ($null -ne $firstLine) { $firstLine } else { '' }
            TailLines  = $lines.ToArray()
        }
    } finally {
        $fs.Dispose()
    }
}

function Get-CodexRolloutLifecycleState {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [int[]]$TailWindowsBytes = @(524288, 2097152, 8388608, 33554432, 67108864),
        [int]$MaxTransientRetries = 3,
        [int]$RetryDelayMs = 100
    )

    if (-not (Test-Path -LiteralPath $FilePath)) {
        throw "ROLLOUT_NOT_FOUND:Rollout file does not exist: $FilePath"
    }

    $fi = Get-Item -LiteralPath $FilePath
    $threadId = ''
    $originator = ''
    $cwd = ''
    $fileLen = [long]$fi.Length

    $lastEventType = ''
    $lastEventTurnId = ''
    $lastEventReason = ''
    $lastEventTsUtc = $null
    $lastActivityTsUtc = $null
    $lastStartedTurnId = ''
    $lastStartedTsUtc = $null
    $lastCompletedTurnId = ''
    $lastCompletedTsUtc = $null
    $lastAbortedTurnId = ''
    $lastAbortedReason = ''
    $lastAbortedTsUtc = $null
    $sandboxType = ''
    $approvalPolicy = ''

    foreach ($winBytes in $TailWindowsBytes) {
        $raw = $null
        for ($attempt = 0; $attempt -le $MaxTransientRetries; $attempt++) {
            try {
                $raw = Read-RolloutFirstLineAndTailLines -FilePath $FilePath -TailBytes $winBytes
                break
            } catch {
                $isTransient = ($_.Exception.Message -cin @('ROLLOUT_PARTIAL_LINE', 'ROLLOUT_CHANGED_DURING_READ')) -or ($_.Exception -is [System.IO.IOException])
                if ($isTransient -and $attempt -lt $MaxTransientRetries) {
                    Start-Sleep -Milliseconds $RetryDelayMs
                    continue
                }
                throw
            }
        }
        $fileLen = [long]$raw.FileLength

        if ($threadId -eq '' -and (-not [string]::IsNullOrWhiteSpace($raw.FirstLine))) {
            try {
                $meta = $raw.FirstLine | ConvertFrom-Json
                if ($meta.PSObject.Properties['type'] -and [string]$meta.type -ceq 'session_meta' -and
                    $meta.PSObject.Properties['payload'] -and $null -ne $meta.payload) {
                    $pl = $meta.payload
                    if ($pl.PSObject.Properties['id'])         { $threadId   = [string]$pl.id }
                    if ($pl.PSObject.Properties['originator']) { $originator = [string]$pl.originator }
                    if ($pl.PSObject.Properties['cwd'])        { $cwd        = [string]$pl.cwd }
                }
            } catch {}
        }

        $limitHash = ''
        $lastEventType = ''
        $lastEventTurnId = ''
        $lastEventReason = ''
        $lastEventTsUtc = $null
        $lastStartedTurnId = ''
        $lastStartedTsUtc = $null
        $lastCompletedTurnId = ''
        $lastCompletedTsUtc = $null
        $lastAbortedTurnId = ''
        $lastAbortedReason = ''
        $lastAbortedTsUtc = $null

        foreach ($line in @($raw.TailLines)) {
            if ($line.Contains('"timestamp":"') -and $line -match '"timestamp":"([^"]+)"') {
                $lt = ConvertTo-SafeUtcDateTime -RawTimestamp $Matches[1]
                if ($null -ne $lt -and ($null -eq $lastActivityTsUtc -or $lt -gt $lastActivityTsUtc)) {
                    $lastActivityTsUtc = $lt
                }
            }

            if ($line.Contains('"type":"turn_context"')) {
                try {
                    $tc = $line | ConvertFrom-Json
                    if ($tc.PSObject.Properties['type'] -and [string]$tc.type -ceq 'turn_context' -and
                        $tc.PSObject.Properties['payload'] -and $null -ne $tc.payload) {
                        $tpl = $tc.payload
                        if ($tpl.PSObject.Properties['approval_policy'] -and $null -ne $tpl.approval_policy) {
                            $approvalPolicy = [string]$tpl.approval_policy
                        }
                        if ($tpl.PSObject.Properties['sandbox_policy'] -and $null -ne $tpl.sandbox_policy) {
                            if ($tpl.sandbox_policy -is [string]) {
                                $sandboxType = [string]$tpl.sandbox_policy
                            } elseif ($tpl.sandbox_policy.PSObject.Properties['type']) {
                                $sandboxType = [string]$tpl.sandbox_policy.type
                            }
                        }
                    }
                } catch {}
                continue
            }

            # Fast pre-filter before JSON parsing to keep multi-MB tail scans super fast
            if (-not $line.Contains('"event_msg"')) { continue }
            if ((-not $line.Contains('"task_started"')) -and
                (-not $line.Contains('"task_complete"')) -and
                (-not $line.Contains('"turn_aborted"')) -and
                (-not $line.Contains('"error"'))) {
                continue
            }
            try {
                $obj = $line | ConvertFrom-Json
                if (-not ($obj.PSObject.Properties['type'] -and [string]$obj.type -ceq 'event_msg')) { continue }
                if (-not ($obj.PSObject.Properties['payload'] -and $null -ne $obj.payload -and $obj.payload.PSObject.Properties['type'])) { continue }

                $pt = [string]$obj.payload.type
                if ($pt -notin @('task_started', 'task_complete', 'turn_aborted', 'error')) { continue }

                $rawTs = if ($obj.PSObject.Properties['timestamp']) { $obj.timestamp } else { $null }
                $tsUtc = ConvertTo-SafeUtcDateTime -RawTimestamp $rawTs
                $tid   = if ($obj.payload.PSObject.Properties['turn_id']) { [string]$obj.payload.turn_id } else { '' }
                $rsn   = if ($obj.payload.PSObject.Properties['reason'])  { [string]$obj.payload.reason }  else { '' }

                if ($pt -ceq 'task_started') {
                    $lastStartedTurnId = $tid
                    $lastStartedTsUtc  = $tsUtc
                    $lastEventType     = $pt
                    $lastEventTurnId   = $tid
                    $lastEventReason   = ''
                    $lastEventTsUtc    = $tsUtc
                } elseif ($pt -ceq 'task_complete') {
                    $hasErr = ($obj.payload.PSObject.Properties['error'] -and $null -ne $obj.payload.error)
                    if ($hasErr) {
                        $errObj  = $obj.payload.error
                        $errCode = 'task_complete_error'
                        $errMsg  = ''
                        if ($errObj -is [string]) {
                            $errCode = [string]$errObj
                            $errMsg  = [string]$errObj
                        } else {
                            if ($errObj.PSObject.Properties['codex_error_info'] -and $null -ne $errObj.codex_error_info) {
                                if ($errObj.codex_error_info -is [string]) {
                                    $errCode = [string]$errObj.codex_error_info
                                } else {
                                    $errCode = ($errObj.codex_error_info | ConvertTo-Json -Compress -Depth 2)
                                }
                            }
                            if ($errObj.PSObject.Properties['message'] -and $null -ne $errObj.message) {
                                $errMsg = [string]$errObj.message
                            }
                        }
                        $isUsageLimit = ($errCode -cin @('usage_limit_exceeded','usage_limit_reached'))
                        # Never infer account ownership from a thread title, a timestamp or the current CC card.
                        $limitHash = ''
                        if ($isUsageLimit -and $obj.payload.PSObject.Properties['account_sha256_prefix'] -and
                            [string]$obj.payload.account_sha256_prefix -cmatch '^[a-f0-9]{12}$') { $limitHash = [string]$obj.payload.account_sha256_prefix }
                        $lastEventType   = if ($isUsageLimit) { 'task_complete_usage_limit' } else { 'task_complete_error' }
                        $lastEventTurnId = $tid
                        $lastEventReason = if ($isUsageLimit) { $errCode } else { 'task_complete_error' }
                        $lastEventTsUtc  = $tsUtc
                    } else {
                        $lastCompletedTurnId = $tid
                        $lastCompletedTsUtc  = $tsUtc
                        $lastEventType       = $pt
                        $lastEventTurnId     = $tid
                        $lastEventReason     = ''
                        $lastEventTsUtc      = $tsUtc
                    }
                } elseif ($pt -ceq 'turn_aborted') {
                    $lastAbortedTurnId = $tid
                    $lastAbortedReason = $rsn
                    $lastAbortedTsUtc  = $tsUtc
                    $lastEventType     = $pt
                    $lastEventTurnId   = $tid
                    $lastEventReason   = $rsn
                    $lastEventTsUtc    = $tsUtc
                } elseif ($pt -ceq 'error') {
                    # Record error only if we currently have an open turn
                    if ($lastEventType -ceq 'task_started') {
                        $lastEventType   = 'error'
                        $lastEventReason = if ($rsn -ne '') { $rsn } else { 'error_event' }
                        $lastEventTsUtc  = $tsUtc
                    }
                }
            } catch {
                continue
            }
        }

        if ($lastEventType -ne '' -or $fileLen -le $winBytes) {
            break
        }
    }

    $state = 'UNKNOWN'
    $unfinishedTurnId = ''
    if ($lastEventType -ceq 'task_started') {
        $state = 'IN_PROGRESS'
        $unfinishedTurnId = $lastStartedTurnId
    } elseif ($lastEventType -ceq 'task_complete_usage_limit') {
        $state = 'FAILED_USAGE_LIMIT'
        $unfinishedTurnId = if ($lastEventTurnId -ne '') { $lastEventTurnId } else { $lastStartedTurnId }
    } elseif ($lastEventType -ceq 'turn_aborted' -or $lastEventType -ceq 'error' -or $lastEventType -ceq 'task_complete_error') {
        $state = 'ABORTED_OR_ERROR'
        $unfinishedTurnId = if ($lastEventTurnId -ne '') { $lastEventTurnId } else { $lastStartedTurnId }
    } elseif ($lastEventType -ceq 'task_complete') {
        $state = 'COMPLETED'
        $unfinishedTurnId = ''
    }

    $cwdLeaf = if (-not [string]::IsNullOrWhiteSpace($cwd)) { Split-Path -Leaf $cwd } else { '' }

    return [pscustomobject]@{
        LimitAccountHash      = $limitHash
        ThreadId              = $threadId
        Originator            = $originator
        Cwd                   = $cwd
        CwdLeaf               = $cwdLeaf
        RolloutPath           = $fi.FullName
        FileLength            = $fileLen
        LastWriteTimeUtc      = $fi.LastWriteTimeUtc
        State                 = $state
        UnfinishedTurnId      = $unfinishedTurnId
        LastEventType         = $lastEventType
        LastEventTurnId       = $lastEventTurnId
        LastEventReason       = $lastEventReason
        LastEventTimestampUtc = $lastEventTsUtc
        LastActivityTsUtc     = $lastActivityTsUtc
        LastStartedTurnId     = $lastStartedTurnId
        LastStartedTsUtc      = $lastStartedTsUtc
        LastCompletedTurnId   = $lastCompletedTurnId
        LastCompletedTsUtc    = $lastCompletedTsUtc
        SandboxType           = $sandboxType
        ApprovalPolicy        = $approvalPolicy
    }
}

function Find-InterruptedCodexDesktopTasks {
    param(
        [Parameter(Mandatory = $true)][string]$SessionsRoot,
        [int]$LookbackMinutes = 60,
        [switch]$IncludeAbortedTasks,
        [AllowNull()][Nullable[datetime]]$ReferenceNowUtc = $null,
        [string]$RequiredOriginator = 'Codex Desktop'
    )

    if (-not (Test-Path -LiteralPath $SessionsRoot)) {
        return [pscustomobject]@{
            Status            = 'SCAN_UNAVAILABLE'
            ScannedFilesCount = 0
            UnfinishedTasks   = @()
        }
    }

    $nowUtc = if ($null -ne $ReferenceNowUtc) { [datetime]$ReferenceNowUtc } else { (Get-Date).ToUniversalTime() }
    $cutoffUtc = $nowUtc.AddMinutes(-1 * [Math]::Abs($LookbackMinutes))

    $scanErrors = @()
    $candidates = @(Get-ChildItem -LiteralPath $SessionsRoot -Recurse -File -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue -ErrorVariable scanErrors |
        Where-Object { $_.LastWriteTimeUtc -ge $cutoffUtc } |
        Sort-Object LastWriteTimeUtc -Descending)

    $scanStatus = if ($scanErrors.Count) { 'SCAN_INCOMPLETE' } else { 'OK' }
    $unfinished = New-Object 'System.Collections.Generic.List[object]'
    $seenThreads = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($cf in $candidates) {
        try {
            $st = Get-CodexRolloutLifecycleState -FilePath $cf.FullName
        } catch {
            $scanStatus = 'SCAN_INCOMPLETE'
            continue
        }

        if ([string]::IsNullOrWhiteSpace($st.ThreadId)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($RequiredOriginator) -and $st.Originator -cne $RequiredOriginator) { continue }
        if (-not $seenThreads.Add($st.ThreadId)) { continue }

        # Verify latest activity timestamp (not just task_started) is within lookback window
        $effectiveLatestUtc = $st.LastEventTimestampUtc
        if ($null -ne $st.LastActivityTsUtc -and ($null -eq $effectiveLatestUtc -or $st.LastActivityTsUtc -gt $effectiveLatestUtc)) {
            $effectiveLatestUtc = $st.LastActivityTsUtc
        }
        if ($null -eq $effectiveLatestUtc -or $effectiveLatestUtc -lt $cutoffUtc -or $effectiveLatestUtc -gt $nowUtc.AddSeconds(30)) {
            continue
        }

        $isMatch = $false
        if ($st.State -ceq 'IN_PROGRESS' -or $st.State -ceq 'FAILED_USAGE_LIMIT') {
            $isMatch = $true
        } elseif ($IncludeAbortedTasks -and $st.State -ceq 'ABORTED_OR_ERROR' -and
                  $st.LastEventReason -cin @('usage_limit','usage_limit_exceeded','stream_disconnected','connection_lost')) {
            $isMatch = $true
        }

        if ($isMatch) {
            $unfinished.Add($st)
        }
    }

    $arr = $unfinished.ToArray()
    $sorted = @($arr | Sort-Object -Property @(
        @{ Expression = { if ($null -ne $_.LastEventTimestampUtc) { $_.LastEventTimestampUtc } else { $_.LastWriteTimeUtc } }; Descending = $true },
        @{ Expression = 'ThreadId'; Descending = $false }
    ))

    return [pscustomobject]@{
        Status            = $scanStatus
        ScannedFilesCount = $candidates.Count
        UnfinishedTasks   = $sorted
    }
}

function Test-RolloutShowsNewResumedTurn {
    param(
        [Parameter(Mandatory = $true)]$PreTask,
        [Parameter(Mandatory = $true)][AllowNull()]$PostState,
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc
    )

    if ($null -eq $PostState) { return [pscustomobject]@{ Verified = $false; Completed = $false; NewTurnId = ''; Detail = 'PostState is null.' } }
    if ($PostState.ThreadId -cne $PreTask.ThreadId) {
        return [pscustomobject]@{ Verified = $false; Completed = $false; NewTurnId = ''; Detail = 'PostState ThreadId mismatch.' }
    }
    if ([long]$PostState.FileLength -le [long]$PreTask.FileLength) {
        return [pscustomobject]@{ Verified = $false; Completed = $false; NewTurnId = ''; Detail = 'Rollout file did not grow after continuation attempt.' }
    }

    $newStartedId   = [string]$PostState.LastStartedTurnId
    $newCompletedId = [string]$PostState.LastCompletedTurnId
    $oldTurnId      = [string]$PreTask.UnfinishedTurnId
    $startedAtUtc   = $PostState.LastStartedTsUtc
    $completedAtUtc = $PostState.LastCompletedTsUtc
    if ([string]::IsNullOrWhiteSpace($oldTurnId)) { return [pscustomobject]@{ Verified=$false; Completed=$false; NewTurnId=''; Detail='No original turn identity.' } }
    $minTsUtc = $RestartCompletedAtUtc

    $hasNewError = ($PostState.State -in @('FAILED_USAGE_LIMIT', 'ABORTED_OR_ERROR')) -and
        (-not [string]::IsNullOrWhiteSpace([string]$PostState.LastEventTurnId)) -and
        ($oldTurnId -eq '' -or [string]$PostState.LastEventTurnId -cne $oldTurnId) -and
        ($null -ne $PostState.LastEventTimestampUtc -and $PostState.LastEventTimestampUtc -ge $minTsUtc)

    if ($hasNewError) {
        return [pscustomobject]@{
            Verified  = $false
            Completed = $false
            NewTurnId = [string]$PostState.LastEventTurnId
            Detail    = "Resumed turn ended with error ($($PostState.LastEventReason))."
        }
    }

    $hasNewStarted = ($PostState.State -in @('IN_PROGRESS', 'COMPLETED')) -and
        (-not [string]::IsNullOrWhiteSpace($newStartedId)) -and
        ($oldTurnId -eq '' -or $newStartedId -cne $oldTurnId) -and
        ($null -ne $startedAtUtc -and $startedAtUtc -ge $minTsUtc)

    $hasNewCompleted = ($PostState.State -ceq 'COMPLETED') -and
        (-not [string]::IsNullOrWhiteSpace($newCompletedId)) -and
        ($oldTurnId -eq '' -or $newCompletedId -cne $oldTurnId) -and
        ($null -ne $completedAtUtc -and $completedAtUtc -ge $minTsUtc)

    if ($hasNewCompleted) {
        return [pscustomobject]@{
            Verified  = $true
            Completed = $true
            NewTurnId = $newCompletedId
            Detail    = 'New turn started and completed on original ThreadId.'
        }
    }

    if ($hasNewStarted) {
        $completed = ($PostState.State -ceq 'COMPLETED') -and ($newCompletedId -ceq $newStartedId)
        return [pscustomobject]@{
            Verified  = $true
            Completed = $completed
            NewTurnId = $newStartedId
            Detail    = if ($completed) { 'New turn started and completed on original ThreadId.' } else { 'New turn started and is actively running on original ThreadId.' }
        }
    }

    return [pscustomobject]@{ Verified = $false; Completed = $false; NewTurnId = ''; Detail = 'No new post-restart task_started or task_complete turn_id observed in rollout.' }
}

function Test-CcThreadId([string]$Id) {
    $v = [guid]::Empty
    return ($Id.Length -eq 36 -and [guid]::TryParseExact($Id,'D',[ref]$v) -and $v -ne [guid]::Empty)
}

function Test-CcExecContext($Task) {
    if ($null -eq $Task -or !(Test-CcThreadId $Task.ThreadId) -or !$Task.UnfinishedTurnId) { return $false }
    if ($Task.SandboxType -cnotin @('read-only','workspace-write','danger-full-access') -or
        $Task.ApprovalPolicy -cnotin @('never','on-request','on-failure','untrusted')) { return $false }
    return ([string]$Task.Cwd -match '^[a-zA-Z]:\\' -and (Test-Path -LiteralPath $Task.Cwd -PathType Container))
}

function Test-CcSameOpenTurn($Original,$Current) {
    if ($null -eq $Current -or !(Test-CcThreadId $Original.ThreadId) -or !$Original.UnfinishedTurnId) { return $false }
    if ($Current.ThreadId -cne $Original.ThreadId -or $Current.Originator -cne 'Codex Desktop' -or
        ![string]::Equals($Current.UnfinishedTurnId,$Original.UnfinishedTurnId,[StringComparison]::Ordinal) -or
        ![string]::Equals($Current.RolloutPath,$Original.RolloutPath,[StringComparison]::OrdinalIgnoreCase) -or
        $Current.FileLength -lt $Original.FileLength -or
        $Current.State -cnotin @('IN_PROGRESS','FAILED_USAGE_LIMIT','ABORTED_OR_ERROR')) {
        return $false
    }
    if ($Current.State -ceq $Original.State) {
        return ($Current.LastEventTimestampUtc -eq $Original.LastEventTimestampUtc)
    }
    if ($Original.State -ceq 'IN_PROGRESS' -and $Current.State -ceq 'FAILED_USAGE_LIMIT') {
        if ($Original.PSObject.Properties['LastStartedTsUtc'] -and $Original.LastStartedTsUtc -is [datetime]) {
            if (!$Current.PSObject.Properties['LastStartedTsUtc'] -or $Current.LastStartedTsUtc -ne $Original.LastStartedTsUtc) { return $false }
        }
        return ($Current.LastEventTimestampUtc -ge $Original.LastEventTimestampUtc)
    }
    return $false
}

function New-CcTurnReceipt([string]$Directory,$Task) {
    if (!(Test-CcThreadId $Task.ThreadId) -or !$Task.UnfinishedTurnId) { throw 'INVALID_TURN_ID' }
    [void][IO.Directory]::CreateDirectory($Directory)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $key = ([string]$Task.ThreadId).ToLowerInvariant() + '|' + $Task.UnfinishedTurnId
        $name = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))).Replace('-','')
    } finally { $sha.Dispose() }
    $path = Join-Path $Directory ($name + '.receipt')
    # CreateNew is atomic across instances. Retain an uncertain reservation until manual review.
    $file = [IO.File]::Open($path,'CreateNew','Write','None')
    try {
        $b = [Text.Encoding]::ASCII.GetBytes('RESERVED ' + [datetime]::UtcNow.ToString('o'))
        $file.Write($b,0,$b.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
    return $path
}

function Invoke-CodexTaskContinuationCore {
    param(
        [AllowEmptyCollection()][object[]]$PreRestartTasks = @(),
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc,
        [switch]$ResumeTasks,
        [ValidateSet('DesktopUiResume', 'ExecResume', 'QueueResume')]
        [string]$ContinuationMode = 'DesktopUiResume',
        [switch]$AllowMultipleTasks,
        [int]$MaxTasksToResume = 3,
        [string]$ContinuationPrompt = '',
        [string]$ReceiptRoot = '',
        [Parameter(Mandatory = $true)][scriptblock]$RolloutStateProvider,
        [Parameter(Mandatory = $true)][scriptblock]$ResumeExecutor
    )

    if ($ContinuationMode -cnotin @('DesktopUiResume','ExecResume','QueueResume')) { throw 'INVALID_CONTINUATION_MODE' }
    $tasks = @($PreRestartTasks)
    if ($tasks.Count -eq 0) {
        return [pscustomobject]@{
            Status                      = 'NO_UNFINISHED_TASK'
            ReasonCode                  = 'OK'
            Detail                      = 'No unfinished Codex Desktop tasks were in progress before restart.'
            DetectedCount               = 0
            ResumedCount                = 0
            SessionContinuationVerified = $true
            TaskReports                 = @()
        }
    }

    if (-not $ResumeTasks) {
        $detectReports = New-Object 'System.Collections.Generic.List[object]'
        foreach ($t in $tasks) {
            $detectReports.Add([pscustomobject]@{
                ThreadId         = [string]$t.ThreadId
                CwdLeaf          = [string]$t.CwdLeaf
                PreState         = [string]$t.State
                OldTurnId        = [string]$t.UnfinishedTurnId
                NewTurnId        = ''
                Action           = 'DETECT_ONLY'
                Verified         = $false
                Detail           = 'Detected unfinished task; -ResumeTasks not supplied.'
            })
        }
        return [pscustomobject]@{
            Status                      = 'CONTINUATION_SKIPPED_DETECT_ONLY'
            ReasonCode                  = 'DETECT_ONLY'
            Detail                      = "Detected $($tasks.Count) unfinished Codex Desktop task(s); continuation not invoked because -ResumeTasks is off."
            DetectedCount               = $tasks.Count
            ResumedCount                = 0
            SessionContinuationVerified = $false
            TaskReports                 = $detectReports.ToArray()
        }
    }

    if ($tasks.Count -gt 1 -and (-not $AllowMultipleTasks)) {
        $ambReports = New-Object 'System.Collections.Generic.List[object]'
        foreach ($t in $tasks) {
            $ambReports.Add([pscustomobject]@{
                ThreadId  = [string]$t.ThreadId
                CwdLeaf   = [string]$t.CwdLeaf
                PreState  = [string]$t.State
                OldTurnId = [string]$t.UnfinishedTurnId
                NewTurnId = ''
                Action    = 'BLOCKED_AMBIGUOUS'
                Verified  = $false
                Detail    = 'Multiple concurrent unfinished tasks detected; refusing to resume without -AllowMultipleTasks.'
            })
        }
        return [pscustomobject]@{
            Status                      = 'FAILED'
            ReasonCode                  = 'MULTIPLE_UNFINISHED_TASKS_AMBIGUOUS'
            Detail                      = "Found $($tasks.Count) simultaneous unfinished Codex Desktop tasks; pass -AllowMultipleTasks to resume more than one."
            DetectedCount               = $tasks.Count
            ResumedCount                = 0
            SessionContinuationVerified = $false
            TaskReports                 = $ambReports.ToArray()
        }
    }

    if ($tasks.Count -gt $MaxTasksToResume) {
        return [pscustomobject]@{
            Status                      = 'FAILED'
            ReasonCode                  = 'TOO_MANY_UNFINISHED_TASKS'
            Detail                      = "Found $($tasks.Count) unfinished tasks which exceeds MaxTasksToResume=$MaxTasksToResume."
            DetectedCount               = $tasks.Count
            ResumedCount                = 0
            SessionContinuationVerified = $false
            TaskReports                 = @()
        }
    }

    $effectivePrompt = if ([string]::IsNullOrWhiteSpace($ContinuationPrompt)) { Get-DefaultContinuationPrompt } else { $ContinuationPrompt }
    $reports = New-Object 'System.Collections.Generic.List[object]'
    $verifiedCount = 0
    $allVerified = $true
    $firstFailureCode = ''

    foreach ($task in $tasks) {
        # Anti-duplicate guard: check if thread was already resumed externally before invoking anything
        $preCheckState = $null
        try {
            $preCheckState = & $RolloutStateProvider ([string]$task.RolloutPath)
        } catch {
            $preCheckState = $null
        }
        if ($null -ne $preCheckState) {
            $already = Test-RolloutShowsNewResumedTurn -PreTask $task -PostState $preCheckState -RestartCompletedAtUtc $RestartCompletedAtUtc
            if ($already.Verified) {
                $verifiedCount++
                $reports.Add([pscustomobject]@{
                    ThreadId  = [string]$task.ThreadId
                    CwdLeaf   = [string]$task.CwdLeaf
                    PreState  = [string]$task.State
                    OldTurnId = [string]$task.UnfinishedTurnId
                    NewTurnId = [string]$already.NewTurnId
                    Action    = 'ALREADY_RESUMED_EXTERNALLY'
                    Verified  = $true
                    Detail    = 'Thread already started a new turn after restart; skipped duplicate continuation.'
                })
                continue
            }
        }

        if (!(Test-CcSameOpenTurn $task $preCheckState)) {
            $allVerified = $false
            if (!$firstFailureCode) { $firstFailureCode = 'PRECHECK_UNCERTAIN' }
            $reports.Add([pscustomobject]@{ ThreadId=$task.ThreadId; Action='PRECHECK_BLOCKED'; Verified=$false; Detail='Original turn unavailable or changed.' })
            continue
        }
        $receipt = ''
        if ($ReceiptRoot) {
            try { $receipt = New-CcTurnReceipt $ReceiptRoot $task } catch {
                $allVerified = $false
                if (!$firstFailureCode) { $firstFailureCode = 'CONTINUATION_ALREADY_RESERVED' }
                $reports.Add([pscustomobject]@{ ThreadId=$task.ThreadId; Action='RESERVATION_BLOCKED'; Verified=$false; Detail='Turn already reserved or receipt unavailable.' })
                continue
            }
        }
        $execRes = $null
        try {
            $execRes = & $ResumeExecutor $task $ContinuationMode $effectivePrompt
        } catch {
            $allVerified = $false
            if ($firstFailureCode -eq '') { $firstFailureCode = 'CONTINUATION_EXEC_FAILED' }
            $reports.Add([pscustomobject]@{
                ThreadId  = [string]$task.ThreadId
                CwdLeaf   = [string]$task.CwdLeaf
                PreState  = [string]$task.State
                OldTurnId = [string]$task.UnfinishedTurnId
                NewTurnId = ''
                Action    = $ContinuationMode
                Verified  = $false
                Detail    = 'Continuation executor failed. No automatic retry.'
            })
            continue
        }

        if ($null -eq $execRes -or (-not [bool]$execRes.InvokedOk)) {
            $allVerified = $false
            if (!$firstFailureCode) {
                $firstFailureCode = 'CONTINUATION_EXEC_FAILED'
                if ($null -ne $execRes -and $execRes.PSObject.Properties['ReasonCode'] -and
                    [string]$execRes.ReasonCode -cmatch '^DESKTOP_[A-Z_]{1,60}$') { $firstFailureCode = $execRes.ReasonCode }
            }
            $dt = if ($null -ne $execRes) { [string]$execRes.Detail } else { 'Continuation executor returned failure.' }
            $reports.Add([pscustomobject]@{
                ThreadId  = [string]$task.ThreadId
                CwdLeaf   = [string]$task.CwdLeaf
                PreState  = [string]$task.State
                OldTurnId = [string]$task.UnfinishedTurnId
                NewTurnId = ''
                Action    = $ContinuationMode
                Verified  = $false
                Detail    = $dt
            })
            continue
        }

        # Strict post-continuation rollout fingerprint verification
        $postState = $null
        try {
            $postState = & $RolloutStateProvider ([string]$task.RolloutPath)
        } catch {
            $postState = $null
        }
        $check = Test-RolloutShowsNewResumedTurn -PreTask $task -PostState $postState -RestartCompletedAtUtc $RestartCompletedAtUtc

        if ($check.Verified) {
            if ($receipt) { [IO.File]::WriteAllText($receipt,('VERIFIED ' + [datetime]::UtcNow.ToString('o')),[Text.Encoding]::ASCII) }
            $verifiedCount++
            $reports.Add([pscustomobject]@{
                ThreadId  = [string]$task.ThreadId
                CwdLeaf   = [string]$task.CwdLeaf
                PreState  = [string]$task.State
                OldTurnId = [string]$task.UnfinishedTurnId
                NewTurnId = [string]$check.NewTurnId
                Action    = if ($check.Completed) { 'RESUMED_COMPLETED_VERIFIED' } else { 'RESUMED_RUNNING_VERIFIED' }
                Verified  = $true
                Detail    = $check.Detail
            })
        } else {
            $allVerified = $false
            $code = if ($ContinuationMode -ceq 'QueueResume') { 'QUEUED_UNVERIFIED_START' } else { 'CONTINUATION_UNVERIFIED_NO_NEW_TURN' }
            if ($firstFailureCode -eq '') { $firstFailureCode = $code }
            $reports.Add([pscustomobject]@{
                ThreadId  = [string]$task.ThreadId
                CwdLeaf   = [string]$task.CwdLeaf
                PreState  = [string]$task.State
                OldTurnId = [string]$task.UnfinishedTurnId
                NewTurnId = ''
                Action    = $code
                Verified  = $false
                Detail    = $check.Detail
            })
        }
    }

    if ($allVerified) {
        return [pscustomobject]@{
            Status                      = 'CONTINUATION_VERIFIED'
            ReasonCode                  = 'OK'
            Detail                      = "Verified continuation on $verifiedCount/$($tasks.Count) unfinished Codex Desktop task(s)."
            DetectedCount               = $tasks.Count
            ResumedCount                = $verifiedCount
            SessionContinuationVerified = $true
            TaskReports                 = $reports.ToArray()
        }
    }

    return [pscustomobject]@{
        Status                      = 'CONTINUATION_UNVERIFIED'
        ReasonCode                  = if ($firstFailureCode -ne '') { $firstFailureCode } else { 'CONTINUATION_UNVERIFIED' }
        Detail                      = "Only $verifiedCount/$($tasks.Count) unfinished task(s) verified resumed; inspect TaskReports."
        DetectedCount               = $tasks.Count
        ResumedCount                = $verifiedCount
        SessionContinuationVerified = $false
        TaskReports                 = $reports.ToArray()
    }
}

function Get-OpenAICodexCliExecutable {
    $pkgs = @(Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue)
    if ($pkgs.Count -ne 1) {
        throw "CODEX_CLI_UNAVAILABLE:Expected exactly one OpenAI.Codex AppX package (found $($pkgs.Count))."
    }
    $cli = Join-Path (Join-Path (Join-Path $pkgs[0].InstallLocation 'app') 'resources') 'codex.exe'
    if (-not (Test-Path -LiteralPath $cli)) {
        throw "CODEX_CLI_UNAVAILABLE:codex.exe not found at $cli"
    }
    return $cli
}

function Get-CodexThreadNameFromIndex {
    param(
        [Parameter(Mandatory = $true)][string]$CodexHome,
        [Parameter(Mandatory = $true)][string]$ThreadId
    )

    $idxPath = Join-Path $CodexHome 'session_index.jsonl'
    if (-not (Test-Path -LiteralPath $idxPath)) { return '' }

    $foundName = ''
    $fs = [System.IO.FileStream]::new(
        $idxPath,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite
    )
    try {
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
        try {
            while ($null -ne ($line = $sr.ReadLine())) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                if (-not $line.Contains($ThreadId)) { continue }
                try {
                    $obj = $line | ConvertFrom-Json
                    if ($obj.PSObject.Properties['id'] -and [string]$obj.id -ceq $ThreadId -and
                        $obj.PSObject.Properties['thread_name'] -and (-not [string]::IsNullOrWhiteSpace([string]$obj.thread_name))) {
                        $foundName = ([string]$obj.thread_name).Trim()
                    }
                } catch {}
            }
        } finally {
            $sr.Dispose()
        }
    } finally {
        $fs.Dispose()
    }
    return $foundName
}

function Get-CodexSessionIndexLatestTitles {
    param(
        [AllowNull()][string]$CodexHome = '',
        [AllowEmptyCollection()][string[]]$IndexLines = $null
    )
    $map = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $IndexLines) {
        foreach ($line in $IndexLines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $obj = $line | ConvertFrom-Json
                if ($obj.PSObject.Properties['id'] -and $obj.PSObject.Properties['thread_name']) {
                    $idVal = ([string]$obj.id).Trim()
                    $nmVal = ([string]$obj.thread_name).Trim()
                    if ($idVal -and $nmVal) { $map[$idVal] = $nmVal }
                }
            } catch {}
        }
        return $map
    }
    if ([string]::IsNullOrWhiteSpace($CodexHome)) { return $map }
    $idxPath = Join-Path $CodexHome 'session_index.jsonl'
    if (-not (Test-Path -LiteralPath $idxPath)) { return $map }
    $fs = [System.IO.FileStream]::new(
        $idxPath,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite
    )
    try {
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
        try {
            while ($null -ne ($line = $sr.ReadLine())) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                try {
                    $obj = $line | ConvertFrom-Json
                    if ($obj.PSObject.Properties['id'] -and $obj.PSObject.Properties['thread_name']) {
                        $idVal = ([string]$obj.id).Trim()
                        $nmVal = ([string]$obj.thread_name).Trim()
                        if ($idVal -and $nmVal) { $map[$idVal] = $nmVal }
                    }
                } catch {}
            }
        } finally {
            $sr.Dispose()
        }
    } finally {
        $fs.Dispose()
    }
    return $map
}

function Test-CodexThreadTitleUniqueInIndex {
    param(
        [Parameter(Mandatory = $true)][string]$ThreadId,
        [Parameter(Mandatory = $true)][string]$ExpectedTitle,
        [AllowNull()][string]$ActualUiTitle = '',
        [AllowNull()][hashtable]$TitlesById = $null,
        [AllowNull()][string]$CodexHome = ''
    )
    if (!(Test-CcThreadId $ThreadId) -or [string]::IsNullOrWhiteSpace($ExpectedTitle)) { return $false }
    $map = if ($null -ne $TitlesById) {
        $TitlesById
    } elseif (-not [string]::IsNullOrWhiteSpace($CodexHome)) {
        Get-CodexSessionIndexLatestTitles -CodexHome $CodexHome
    } else {
        return $false
    }
    if ($map.Count -eq 0 -or (-not $map.ContainsKey($ThreadId))) { return $false }
    if (-not (Test-DesktopThreadTitleMatches -ExpectedTitle $ExpectedTitle -ActualTitle ([string]$map[$ThreadId]))) { return $false }
    foreach ($otherId in $map.Keys) {
        if ([string]::Equals([string]$otherId, $ThreadId, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $otherTitle = [string]$map[$otherId]
        if ([string]::IsNullOrWhiteSpace($otherTitle)) { continue }
        if ((Test-DesktopThreadTitleMatches -ExpectedTitle $ExpectedTitle -ActualTitle $otherTitle) -or
            (Test-DesktopThreadTitleMatches -ExpectedTitle $otherTitle -ActualTitle $ExpectedTitle) -or
            ((-not [string]::IsNullOrWhiteSpace($ActualUiTitle)) -and (Test-DesktopThreadTitleMatches -ExpectedTitle $otherTitle -ActualTitle $ActualUiTitle))) {
            return $false
        }
    }
    return $true
}

function Test-DesktopThreadTitleMatches {
    param(
        [AllowNull()][string]$ExpectedTitle,
        [AllowNull()][string]$ActualTitle
    )

    if ([string]::IsNullOrWhiteSpace($ExpectedTitle)) { return $false }
    if ([string]::IsNullOrWhiteSpace($ActualTitle)) { return $false }

    $exp = $ExpectedTitle.Trim()
    $act = $ActualTitle.Trim()
    if ($act -ceq $exp) { return $true }

    # Allow UI ellipsis truncation only when shared prefix is substantial (>= 10 chars)
    if ($act.EndsWith('...') -or $act.EndsWith([string][char]0x2026)) {
        $prefix = $act.TrimEnd('.', [char]0x2026).Trim()
        if ($prefix.Length -ge 10 -and $exp.StartsWith($prefix,[StringComparison]::Ordinal)) {
            return $true
        }
    }

    # Normalize Markdown inline-code backticks (stripped by Codex Desktop toolbar rendering) and whitespace
    $expPlain = (($exp -replace '`', '') -replace '\s+', ' ').Trim()
    $actPlain = (($act -replace '`', '') -replace '\s+', ' ').Trim()
    if ($actPlain -ceq $expPlain) { return $true }

    $actTrunc = $actPlain.EndsWith('...') -or $actPlain.EndsWith([string][char]0x2026)
    $expTrunc = $expPlain.EndsWith('...') -or $expPlain.EndsWith([string][char]0x2026)
    $actP = $actPlain.TrimEnd('.', [char]0x2026).Trim()
    $expP = $expPlain.TrimEnd('.', [char]0x2026).Trim()

    if ($actTrunc -and $actP.Length -ge 10 -and $expPlain.StartsWith($actP, [StringComparison]::Ordinal)) {
        return $true
    }
    if ($actTrunc -and $expTrunc -and $actP.Length -ge 10 -and $expP.Length -ge 10) {
        if ($expP.StartsWith($actP, [StringComparison]::Ordinal) -or $actP.StartsWith($expP, [StringComparison]::Ordinal)) {
            return $true
        }
    }
    return $false
}

function Test-CcRootCmdMatchesThreadDeepLink {
    param(
        [AllowNull()][string]$RootCommandLine,
        [Parameter(Mandatory = $true)][string]$ThreadId
    )
    if ([string]::IsNullOrWhiteSpace($RootCommandLine) -or (-not (Test-CcThreadId $ThreadId))) { return $false }
    $pat = '(?i)codex://threads/' + [regex]::Escape($ThreadId) + '(?=$|[\s"''&?])'
    return ($RootCommandLine -match $pat)
}

function Resolve-CcUiThreadIdState {
    param([AllowEmptyCollection()][string[]]$AutomationIds)
    # Tier-1 proof: exact identifier on this element's live ancestor chain.
    $resolved = ''
    foreach ($id in $AutomationIds) {
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        if ($id -notmatch '^(?:thread-|codex://threads/)?([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\z') {
            if ($id -match '^(?:thread-|codex://threads/)') {
                return [pscustomobject]@{ Status = 'CONFLICT'; ThreadId = '' }
            }
            continue
        }
        $candidate = $Matches[1].ToLowerInvariant()
        if (!(Test-CcThreadId $candidate) -or ($resolved -and $resolved -cne $candidate)) {
            return [pscustomobject]@{ Status = 'CONFLICT'; ThreadId = '' }
        }
        $resolved = $candidate
    }
    if ($resolved) {
        return [pscustomobject]@{ Status = 'MATCHED'; ThreadId = $resolved }
    }
    return [pscustomobject]@{ Status = 'NONE'; ThreadId = '' }
}

function Resolve-CcUiThreadId {
    param([AllowEmptyCollection()][string[]]$AutomationIds)
    return [string](Resolve-CcUiThreadIdState -AutomationIds $AutomationIds).ThreadId
}

function Get-CcLiveElementThreadIdState($Element,$Root) {
    if ($null -eq $Element -or $null -eq $Root) {
        return [pscustomobject]@{ Status = 'CONFLICT'; ThreadId = '' }
    }
    $chain = [Collections.Generic.List[string]]::new()
    $rootRid = $Root.GetRuntimeId() -join '.'
    if (!$rootRid) {
        return [pscustomobject]@{ Status = 'CONFLICT'; ThreadId = '' }
    }
    $node = $Element
    for ($depth = 0; $depth -lt 48 -and $null -ne $node; $depth++) {
        if (($node.GetRuntimeId() -join '.') -ceq $rootRid) {
            return (Resolve-CcUiThreadIdState -AutomationIds $chain.ToArray())
        }
        $chain.Add([string]$node.Current.AutomationId)
        $node = [System.Windows.Automation.TreeWalker]::RawViewWalker.GetParent($node)
    }
    return [pscustomobject]@{ Status = 'CONFLICT'; ThreadId = '' }
}

function Get-CcLiveElementThreadId($Element,$Root) {
    return [string](Get-CcLiveElementThreadIdState $Element $Root).ThreadId
}

function Test-CcEditorTier2Proven($Snapshot) {
    return ($null -ne $Snapshot -and
        (-not $Snapshot.PSObject.Properties['ThreadId'] -or [string]::IsNullOrWhiteSpace([string]$Snapshot.ThreadId)) -and
        $Snapshot.PSObject.Properties['UiThreadState'] -and ([string]$Snapshot.UiThreadState -ceq 'NONE') -and
        $Snapshot.PSObject.Properties['DeepLinkVerified'] -and [bool]$Snapshot.DeepLinkVerified -and
        $Snapshot.PSObject.Properties['TitleUniqueInIndex'] -and [bool]$Snapshot.TitleUniqueInIndex)
}

function Test-CcSendControlCompatible($Snapshot,[string]$ThreadId) {
    if ($null -eq $Snapshot -or $Snapshot.SendButtonCount -gt 1) { return $false }
    if ($Snapshot.SendButtonCount -eq 0) { return $true }
    if (Test-CcEditorTier2Proven $Snapshot) {
        if ($Snapshot.PSObject.Properties['SendUiThreadState'] -and ([string]$Snapshot.SendUiThreadState -ceq 'CONFLICT')) { return $false }
        $sTid = if ($Snapshot.PSObject.Properties['SendThreadId']) { [string]$Snapshot.SendThreadId } else { '' }
        return ([string]::IsNullOrWhiteSpace($sTid) -or [string]::Equals($sTid,$ThreadId,[StringComparison]::OrdinalIgnoreCase))
    }
    return ($Snapshot.PSObject.Properties['SendThreadId'] -and
        [string]::Equals([string]$Snapshot.SendThreadId,$ThreadId,[StringComparison]::OrdinalIgnoreCase))
}

function Test-CcSendIdentity($Snapshot,[string]$ThreadId) {
    return ($null -ne $Snapshot -and $Snapshot.SendButtonCount -eq 1 -and
        $Snapshot.SendButtonEnabled -and (Test-CcSendControlCompatible $Snapshot $ThreadId))
}

function Test-CcEditorIdentity($Snapshot,[string]$ThreadId,[string]$Title,[string]$Editor) {
    if ($null -eq $Snapshot -or $Snapshot.LockedByOtherApp -or
        $Snapshot.ComposerCount -ne 1 -or !$Snapshot.ComposerEnabled -or $Snapshot.ComposerReadOnly -or
        !(Test-DesktopThreadTitleMatches $Title $Snapshot.ThreadTitle) -or
        !$Snapshot.PSObject.Properties['ComposerId'] -or [string]::IsNullOrWhiteSpace($Snapshot.ComposerId) -or
        ($Editor -and $Snapshot.ComposerId -cne $Editor)) {
        return $false
    }
    $tier1 = $Snapshot.PSObject.Properties['ThreadId'] -and
        [string]::Equals([string]$Snapshot.ThreadId,$ThreadId,[StringComparison]::OrdinalIgnoreCase) -and
        (-not $Snapshot.PSObject.Properties['UiThreadState'] -or [string]$Snapshot.UiThreadState -cne 'CONFLICT')
    if ($tier1) { return $true }
    return (Test-CcEditorTier2Proven $Snapshot)
}

function Invoke-CodexDesktopUiSendCore {
    param(
        [Parameter(Mandatory = $true)][string]$PromptText,
        [Parameter(Mandatory = $true)][string]$ExpectedThreadId,
        [AllowNull()][string]$ExpectedTitle = '',
        [Parameter(Mandatory = $true)][scriptblock]$SnapshotProvider,
        [Parameter(Mandatory = $true)][scriptblock]$SetComposerText,
        [Parameter(Mandatory = $true)][scriptblock]$InvokeSendButton,
        [int]$MaxReadyChecks = 40,
        [int]$MaxSendReadyChecks = 10,
        [int]$PollDelayMs = 500
    )

    if (!(Test-CcThreadId $ExpectedThreadId) -or [string]::IsNullOrWhiteSpace($ExpectedTitle)) {
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_IDENTITY_UNAVAILABLE'; Detail='Missing expected thread identity.' }
    }
    $lastReason = 'DESKTOP_COMPOSER_NOT_READY'
    $lastDetail = 'Codex Desktop composer did not become ready.'
    $ready = $false

    for ($i = 0; $i -lt $MaxReadyChecks; $i++) {
        $snap = & $SnapshotProvider
        if ($null -eq $snap) {
            $lastReason = 'DESKTOP_UI_UNAVAILABLE'
            $lastDetail = 'Codex Desktop UIA snapshot returned null.'
        } elseif ([bool]$snap.LockedByOtherApp) {
            $lastReason = 'DESKTOP_THREAD_LOCKED_BY_OTHER_APP'
            $lastDetail = 'Codex Desktop reports thread is still opened in another app.'
        } elseif (-not (Test-DesktopThreadTitleMatches -ExpectedTitle $ExpectedTitle -ActualTitle ([string]$snap.ThreadTitle))) {
            $lastReason = 'DESKTOP_WRONG_THREAD_TITLE'
            $lastDetail = 'Codex Desktop active thread title does not match target ThreadId.'
        } elseif ([int]$snap.ComposerCount -ne 1 -or (-not [bool]$snap.ComposerEnabled) -or [bool]$snap.ComposerReadOnly) {
            $lastReason = 'DESKTOP_COMPOSER_NOT_READY'
            $lastDetail = "Codex Desktop ProseMirror composer not uniquely ready (count=$($snap.ComposerCount), enabled=$($snap.ComposerEnabled))."
        } elseif (!(Test-CcEditorIdentity $snap $ExpectedThreadId $ExpectedTitle '')) {
            if ($snap.PSObject.Properties['UiThreadState'] -and ([string]$snap.UiThreadState -ceq 'NONE') -and
                $snap.PSObject.Properties['DeepLinkVerified'] -and [bool]$snap.DeepLinkVerified -and
                $snap.PSObject.Properties['TitleUniqueInIndex'] -and (-not [bool]$snap.TitleUniqueInIndex)) {
                $lastReason = 'DESKTOP_TITLE_AMBIGUOUS'
                $lastDetail = 'Another thread in session_index.jsonl collides with this title; refusing Tier-2 send.'
            } else {
                $lastReason = 'DESKTOP_THREAD_UNPROVEN'
                $lastDetail = 'Could not bind the editor to the requested UUID.'
            }
        } elseif (!(Test-CcSendControlCompatible $snap $ExpectedThreadId)) {
            $lastReason = 'DESKTOP_SEND_UNPROVEN'
            $lastDetail = 'Send control has no unique binding to this editor thread.'
        } elseif ([string]$snap.ComposerTextTrimmed -cne '') {
            return [pscustomobject]@{
                InvokedOk  = $false
                ReasonCode = 'DESKTOP_COMPOSER_NOT_EMPTY'
                Detail     = 'Codex Desktop composer already contains unsent text; refusing to overwrite user draft.'
            }
        } else {
            $ready = $true
            break
        }
        if ($PollDelayMs -gt 0 -and ($i + 1) -lt $MaxReadyChecks) {
            Start-Sleep -Milliseconds $PollDelayMs
        }
    }

    if (-not $ready) {
        return [pscustomobject]@{
            InvokedOk  = $false
            ReasonCode = $lastReason
            Detail     = $lastDetail
        }
    }

    $editor = [string]$snap.ComposerId
    $fresh = & $SnapshotProvider
    if (!(Test-CcEditorIdentity $fresh $ExpectedThreadId $ExpectedTitle $editor) -or $fresh.ComposerTextTrimmed -cne '' -or
        !(Test-CcSendControlCompatible $fresh $ExpectedThreadId)) {
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_STATE_CHANGED'; Detail='Editor changed before injection.' }
    }
    try {
        & $SetComposerText $PromptText '' $editor
        for ($j = 0; $j -lt $MaxSendReadyChecks; $j++) {
            if ($PollDelayMs -gt 0) { Start-Sleep -Milliseconds ([Math]::Min($PollDelayMs,300)) }
            $post = & $SnapshotProvider
            if (!(Test-CcEditorIdentity $post $ExpectedThreadId $ExpectedTitle $editor) -or
                $post.ComposerTextTrimmed -cne $PromptText) { throw 'EDITOR_CHANGED' }
            if ($post.SendButtonCount -eq 1 -and $post.SendButtonEnabled) {
                if (!(Test-CcSendIdentity $post $ExpectedThreadId)) { break }
                $last = & $SnapshotProvider
                if (!(Test-CcEditorIdentity $last $ExpectedThreadId $ExpectedTitle $editor) -or
                    $last.ComposerTextTrimmed -cne $PromptText -or !(Test-CcSendIdentity $last $ExpectedThreadId)) { throw 'SEND_CHANGED' }
                & $InvokeSendButton $editor $PromptText
                return [pscustomobject]@{ InvokedOk=$true; ReasonCode='OK'; Detail='Submitted once. Awaiting rollout evidence.' }
            }
        }
        $rollback = & $SnapshotProvider
        if (!(Test-CcEditorIdentity $rollback $ExpectedThreadId $ExpectedTitle $editor) -or $rollback.ComposerTextTrimmed -cne $PromptText) { throw 'ROLLBACK_UNSAFE' }
        & $SetComposerText '' $PromptText $editor
        $after = & $SnapshotProvider
        if (!(Test-CcEditorIdentity $after $ExpectedThreadId $ExpectedTitle $editor) -or $after.ComposerTextTrimmed -cne '') { throw 'ROLLBACK_UNVERIFIED' }
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_SEND_BUTTON_NOT_READY'; Detail='No send. Rollback verified.' }
    } catch {
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_SEND_UNCERTAIN'; Detail='State changed or UI failed. Inspect the editor before retrying.' }
    }
}

function Ensure-CodexDesktopUiWin32Helper {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    if (-not ('CcCodexDesktopUi.Win32' -as [type])) {
        Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace CcCodexDesktopUi {
    public static class Win32 {
        public delegate bool EnumProc(IntPtr hwnd, IntPtr lParam);
        [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lp);
        [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr lp);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder sb, int max);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int nCmdShow);
        [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(IntPtr h, uint msg, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr res);

        public static List<IntPtr> GetTopChromeWindowsForPid(int targetPid) {
            var list = new List<IntPtr>();
            EnumWindows((h, lp) => {
                uint pid;
                GetWindowThreadProcessId(h, out pid);
                if ((int)pid != targetPid) return true;
                if (!IsWindowVisible(h)) return true;
                var sb = new StringBuilder(256);
                GetClassName(h, sb, 256);
                if (sb.ToString() == "Chrome_WidgetWin_1") {
                    list.Add(h);
                }
                return true;
            }, IntPtr.Zero);
            return list;
        }

        public static IntPtr FindRenderWidgetHwnd(IntPtr parentHwnd) {
            IntPtr found = IntPtr.Zero;
            EnumChildWindows(parentHwnd, (h, lp) => {
                var sb = new StringBuilder(256);
                GetClassName(h, sb, 256);
                if (sb.ToString() == "Chrome_RenderWidgetHostHWND") {
                    found = h;
                    return false;
                }
                return true;
            }, IntPtr.Zero);
            return found;
        }

        public static void WakeChromiumAccessibility(IntPtr renderHwnd) {
            IntPtr res;
            SendMessageTimeout(renderHwnd, 0x003D, IntPtr.Zero, (IntPtr)(-4), 0x0002, 1000, out res);
        }
    }
}
"@
    }
}

function Invoke-LiveCodexDesktopUiResume {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [Parameter(Mandatory = $true)][string]$PromptText,
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc,
        [int]$VerifyStartTimeoutSec = 30,
        [switch]$RestoreWindowIfMinimized
    )

    Ensure-CodexDesktopUiWin32Helper

    $pkgs = @(Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue)
    if ($pkgs.Count -ne 1) {
        return [pscustomobject]@{ InvokedOk = $false; Detail = "DESKTOP_UI_UNAVAILABLE:Expected 1 OpenAI.Codex package (found $($pkgs.Count))." }
    }
    $expectedExe = Join-Path (Join-Path $pkgs[0].InstallLocation 'app') 'ChatGPT.exe'

    # 1. Wait up to 25s for unique OpenAI.Codex root window & Chrome_RenderWidgetHostHWND
    $rootHwnd = [IntPtr]::Zero
    $renderHwnd = [IntPtr]::Zero
    $rootCmdLine = ''
    $winDeadline = (Get-Date).AddSeconds(25)
    while ((Get-Date) -lt $winDeadline) {
        $roots = @(Get-CimInstance Win32_Process | Where-Object {
            [string]$_.ExecutablePath -ieq $expectedExe -and ([string]$_.CommandLine -notmatch '--type=')
        })
        if ($roots.Count -eq 1) {
            $rPid = [int]$roots[0].ProcessId
            $wins = [CcCodexDesktopUi.Win32]::GetTopChromeWindowsForPid($rPid).ToArray()
            if ($wins.Count -eq 1) {
                $candRoot = [IntPtr]$wins[0]
                if ([CcCodexDesktopUi.Win32]::IsIconic($candRoot)) {
                    if ($RestoreWindowIfMinimized) {
                        [void][CcCodexDesktopUi.Win32]::ShowWindow($candRoot, 9) # SW_RESTORE
                        Start-Sleep -Milliseconds 400
                    } else {
                        return [pscustomobject]@{ InvokedOk = $false; Detail = 'DESKTOP_UI_MINIMIZED:Codex Desktop window is minimized; pass -RestoreWindowIfMinimized or restore window.' }
                    }
                }
                $candRender = [CcCodexDesktopUi.Win32]::FindRenderWidgetHwnd($candRoot)
                if ($candRender -ne [IntPtr]::Zero) {
                    $rootHwnd = $candRoot
                    $renderHwnd = $candRender
                    $rootCmdLine = [string]$roots[0].CommandLine
                    break
                }
            }
        }
        Start-Sleep -Milliseconds 500
    }

    if ($renderHwnd -eq [IntPtr]::Zero) {
        return [pscustomobject]@{ InvokedOk = $false; Detail = 'DESKTOP_UI_UNAVAILABLE:Could not locate unique OpenAI.Codex Chrome_RenderWidgetHostHWND within 25s.' }
    }

    # 2. Wake Chromium UIA tree (do NOT spawn a second instance via codex:// if Desktop is already open;
    #    Step 10C launches Desktop directly onto codex://threads/<ThreadId> when restarting!)
    [CcCodexDesktopUi.Win32]::WakeChromiumAccessibility($renderHwnd)
    $threadId = [string]$Task.ThreadId

    $codexHome = Join-Path $env:USERPROFILE '.codex'
    $expectedTitle = Get-CodexThreadNameFromIndex -CodexHome $codexHome -ThreadId $threadId
    if (!(Test-CcThreadId $threadId) -or !$expectedTitle) { return [pscustomobject]@{ InvokedOk=$false; Detail='DESKTOP_THREAD_UNKNOWN' } }

    $zhLockBanner  = -join @([char]0x5DF2, [char]0x5728, [char]0x53E6, [char]0x4E00, [char]0x4E2A, [char]0x5E94, [char]0x7528, [char]0x4E2D, [char]0x6253, [char]0x5F00)
    $zhSendBtn     = -join @([char]0x53D1, [char]0x9001)
    $zhChatToolbar = -join @([char]0x804A, [char]0x5929, [char]0x5DE5, [char]0x5177, [char]0x680F)

    $deepLinkVerified = Test-CcRootCmdMatchesThreadDeepLink -RootCommandLine $rootCmdLine -ThreadId $threadId
    $titlesById = Get-CodexSessionIndexLatestTitles -CodexHome $codexHome

    $stateBox = @{
        RenderHwnd       = $renderHwnd
        DeepLinkVerified = $deepLinkVerified
        TitlesById       = $titlesById
        LastEditEl       = $null
        LastSendBtnEl    = $null
    }

    $titleUniqueFn = Get-Command Test-CodexThreadTitleUniqueInIndex -CommandType Function
    $checkSendCompat = Get-Command Test-CcSendControlCompatible -CommandType Function


    $snapshotProvider = {
        try {
            $rHwnd = [IntPtr]$stateBox.RenderHwnd
            [CcCodexDesktopUi.Win32]::WakeChromiumAccessibility($rHwnd)
            $rootEl = [System.Windows.Automation.AutomationElement]::FromHandle($rHwnd)
            if ($null -eq $rootEl) { return $null }

            $isLocked = $false
            foreach ($label in @($zhLockBanner,'Opened in another app')) {
                $hits = $rootEl.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                    (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty,$label)))
                foreach ($hit in $hits) {
                    if (!$hit.Current.IsOffscreen) { $isLocked = $true; break }
                }
            }

            # Read thread title from chat toolbar
            $uiTitle = ''
            $tb = $rootEl.FindFirst(
                [System.Windows.Automation.TreeScope]::Descendants,
                (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $zhChatToolbar))
            )
            if ($null -eq $tb) {
                $tb = $rootEl.FindFirst(
                    [System.Windows.Automation.TreeScope]::Descendants,
                    (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ToolBar))
                )
            }
            if ($null -ne $tb) {
                $tbBtn = $tb.FindFirst(
                    [System.Windows.Automation.TreeScope]::Children,
                    (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button))
                )
                if ($null -ne $tbBtn) { $uiTitle = [string]$tbBtn.Current.Name }
            }

            # Navigation is never inferred from a matching sidebar title.
            $verifiedTid = ''
            $uiThreadState = 'NONE'
            $editorRid = ''

            # Locate unique ProseMirror Edit control (class toggles between "ProseMirror" and "ProseMirror ProseMirror-focused")
            $allEdits = $rootEl.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants,
                (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit))
            )
            $pmEdits = New-Object 'System.Collections.Generic.List[object]'
            for ($ei = 0; $ei -lt $allEdits.Count; $ei++) {
                $candEd = $allEdits.Item($ei)
                if ([string]$candEd.Current.ClassName -match '\bProseMirror\b') {
                    $pmEdits.Add($candEd)
                }
            }
            $compCount = $pmEdits.Count
            $compEnabled = $false
            $compReadOnly = $true
            $compText = ''
            $stateBox.LastEditEl = $null
            if ($compCount -eq 1) {
                $ed = $pmEdits[0]
                $editorRid = $ed.GetRuntimeId() -join '.'
                $edState = Get-CcLiveElementThreadIdState $ed $rootEl
                $verifiedTid = [string]$edState.ThreadId
                $uiThreadState = [string]$edState.Status
                $stateBox.LastEditEl = $ed
                $compEnabled = [bool]$ed.Current.IsEnabled -and (-not [bool]$ed.Current.IsOffscreen)
                $vpObj = $null
                try { $vpObj = $ed.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern) } catch { $vpObj = $null }
                if ($null -ne $vpObj) {
                    $compReadOnly = [bool]$vpObj.Current.IsReadOnly
                    # Strip only ProseMirror trailing break newline (\r/\n), preserving any real whitespace/text draft
                    $compText = ([string]$vpObj.Current.Value).TrimEnd([char]13,[char]10)
                }
                if ($compText.Length -eq 0) {
                    $tpObj = $null
                    try { $tpObj = $ed.GetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern) } catch { $tpObj = $null }
                    if ($null -ne $tpObj) {
                        $compText = ([string]$tpObj.DocumentRange.GetText(-1)).TrimEnd([char]13,[char]10)
                    }
                }
            }

            # Locate unique Send button (Chinese/English "Send")
            $sendNameCond = New-Object System.Windows.Automation.OrCondition(
                (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $zhSendBtn)),
                (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, 'Send'))
            )
            $sendCond = New-Object System.Windows.Automation.AndCondition(
                (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)),
                $sendNameCond
            )
            $sends = $rootEl.FindAll([System.Windows.Automation.TreeScope]::Descendants, $sendCond)
            $visSends = New-Object 'System.Collections.Generic.List[object]'
            for ($k = 0; $k -lt $sends.Count; $k++) {
                $sb = $sends.Item($k)
                if (-not [bool]$sb.Current.IsOffscreen) { $visSends.Add($sb) }
            }
            $sendCount = $visSends.Count
            $sendEnabled = $false
            $sendTid = ''
            $sendUiState = 'NONE'
            $stateBox.LastSendBtnEl = $null
            if ($sendCount -eq 1) {
                $sb1 = $visSends[0]
                $sbState = Get-CcLiveElementThreadIdState $sb1 $rootEl
                $sendTid = [string]$sbState.ThreadId
                $sendUiState = [string]$sbState.Status
                $stateBox.LastSendBtnEl = $sb1
                $sendEnabled = [bool]$sb1.Current.IsEnabled
            }
            $titleUnique = & $titleUniqueFn -ThreadId $threadId -ExpectedTitle $expectedTitle -ActualUiTitle $uiTitle -TitlesById $stateBox.TitlesById

            return [pscustomobject]@{
                ComposerId          = $editorRid
                ThreadId            = $verifiedTid
                UiThreadState       = $uiThreadState
                DeepLinkVerified    = [bool]$stateBox.DeepLinkVerified
                TitleUniqueInIndex  = [bool]$titleUnique
                LockedByOtherApp    = $isLocked
                ThreadTitle         = $uiTitle
                ComposerCount       = $compCount
                ComposerEnabled     = $compEnabled
                ComposerReadOnly    = $compReadOnly
                ComposerTextTrimmed = $compText
                SendThreadId        = $sendTid
                SendUiThreadState   = $sendUiState
                SendButtonCount     = $sendCount
                SendButtonEnabled   = $sendEnabled
            }
        } catch {
            return $null
        }
    }

    $checkIdentity = Get-Command Test-CcEditorIdentity -CommandType Function
    $setComposer = {
        param([string]$txt,[string]$previous,[string]$editor)
        if ($txt -and !(Test-CcSameOpenTurn $Task (Get-CodexRolloutLifecycleState $Task.RolloutPath))) { throw 'TURN_CHANGED' }
        $check = & $snapshotProvider
        if (!(& $checkIdentity $check $threadId $expectedTitle $editor) -or $check.ComposerTextTrimmed -cne $previous) { throw 'EDITOR_CHANGED' }
        $ed = $stateBox.LastEditEl
        # Focusing can navigate or replace the editor. Re-read identity and draft afterwards.
        try { $ed.SetFocus() } catch {}
        Start-Sleep -Milliseconds 150
        $check = & $snapshotProvider
        if (!(& $checkIdentity $check $threadId $expectedTitle $editor) -or
            $check.ComposerTextTrimmed -cne $previous) { throw 'EDITOR_CHANGED' }
        if ($txt -and !(& $checkSendCompat $check $threadId)) { throw 'SEND_IDENTITY_CHANGED' }
        $ed = $stateBox.LastEditEl
        $vp = $ed.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $curAfterFocus = ([string]$vp.Current.Value).TrimEnd([char]13,[char]10)
        if ($vp.Current.IsReadOnly -or $curAfterFocus -cne $previous) { throw 'DRAFT_CHANGED' }
        $vp.SetValue($txt)
    }

    $invokeSend = {
        param([string]$editor,[string]$text)
        if (!(Test-CcSameOpenTurn $Task (Get-CodexRolloutLifecycleState $Task.RolloutPath))) { throw 'TURN_CHANGED' }
        $check = & $snapshotProvider
        if (!(& $checkIdentity $check $threadId $expectedTitle $editor) -or $check.ComposerTextTrimmed -cne $text -or
            !(Test-CcSendIdentity $check $threadId)) { throw 'SEND_CHANGED' }
        $sb = $stateBox.LastSendBtnEl
        $ip = $sb.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $render = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$stateBox.RenderHwnd)
        $sbLiveState = Get-CcLiveElementThreadIdState $sb $render
        $edLiveState = Get-CcLiveElementThreadIdState $stateBox.LastEditEl $render
        if ($sbLiveState.Status -ceq 'CONFLICT' -or $edLiveState.Status -ceq 'CONFLICT') { throw 'SEND_IDENTITY_CHANGED' }
        if (($sbLiveState.ThreadId -and $sbLiveState.ThreadId -ine $threadId) -or
            ($edLiveState.ThreadId -and $edLiveState.ThreadId -ine $threadId)) { throw 'SEND_IDENTITY_CHANGED' }
        if ($check.ThreadId -ieq $threadId -and ($edLiveState.ThreadId -ine $threadId -or $sbLiveState.ThreadId -ine $threadId)) {
            throw 'SEND_IDENTITY_CHANGED'
        }
        $vp = $stateBox.LastEditEl.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        if ($vp.Current.IsReadOnly -or ([string]$vp.Current.Value).TrimEnd([char]13,[char]10) -cne $text -or
            !$sb.Current.IsEnabled -or $sb.Current.IsOffscreen) { throw 'DRAFT_OR_SEND_CHANGED' }
        $ip.Invoke()
    }

    # Give codex://threads/<id> a short initial moment to begin navigating before first poll
    Start-Sleep -Milliseconds 700
    $uiRes = Invoke-CodexDesktopUiSendCore `
        -PromptText $PromptText `
        -ExpectedThreadId $threadId `
        -ExpectedTitle $expectedTitle `
        -SnapshotProvider $snapshotProvider `
        -SetComposerText $setComposer `
        -InvokeSendButton $invokeSend `
        -MaxReadyChecks 40 `
        -MaxSendReadyChecks 10 `
        -PollDelayMs 500

    if (-not [bool]$uiRes.InvokedOk) {
        return [pscustomobject]@{
            InvokedOk = $false
            ReasonCode = $uiRes.ReasonCode
            Detail     = "$($uiRes.ReasonCode):$($uiRes.Detail)"
        }
    }

    # 3. Verify against rollout file that Codex Desktop's own app-server started a brand-new turn!
    $deadline = (Get-Date).AddSeconds($VerifyStartTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        try {
            $st = Get-CodexRolloutLifecycleState -FilePath ([string]$Task.RolloutPath)
            $chk = Test-RolloutShowsNewResumedTurn -PreTask $Task -PostState $st -RestartCompletedAtUtc $RestartCompletedAtUtc
            if ($chk.Verified) {
                return [pscustomobject]@{
                    InvokedOk = $true
                    Detail    = "Codex Desktop UI natively started new turn $($chk.NewTurnId) with zero CLI lock."
                }
            }
            if ($chk.Detail -like 'Resumed turn ended with error*') {
                return [pscustomobject]@{ InvokedOk = $false; Detail = $chk.Detail }
            }
        } catch {}
    }

    return [pscustomobject]@{ InvokedOk = $true; Detail = 'Submitted natively in Codex Desktop UI; awaiting final rollout check.' }
}

function Invoke-LiveCodexResumeExecutor {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][string]$PromptText,
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc,
        [switch]$WaitForCompletion,
        [int]$VerifyStartTimeoutSec = 30,
        [switch]$RestoreWindowIfMinimized
    )

    if (!(Test-CcThreadId $Task.ThreadId)) { throw 'INVALID_THREAD_ID' }
    if ($Mode -ceq 'DesktopUiResume') {
        return Invoke-LiveCodexDesktopUiResume `
            -Task $Task `
            -PromptText $PromptText `
            -RestartCompletedAtUtc $RestartCompletedAtUtc `
            -VerifyStartTimeoutSec $VerifyStartTimeoutSec `
            -RestoreWindowIfMinimized:$RestoreWindowIfMinimized
    }

    if ($Mode -cne 'ExecResume') { throw 'UNSUPPORTED_LIVE_MODE' }
    if (!(Test-CcExecContext $Task)) { throw 'UNVERIFIED_CONTEXT' }
    $codexExe = Get-OpenAICodexCliExecutable
    $threadId = [string]$Task.ThreadId
    $workDir = [string]$Task.Cwd
    $desktopExe = Join-Path (Split-Path -Parent (Split-Path -Parent $codexExe)) 'ChatGPT.exe'
    if (@(Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe'" | Where-Object {
        !$_.ExecutablePath -or $_.ExecutablePath -ieq $desktopExe
    }).Count) { throw 'DESKTOP_STILL_RUNNING' }

    # Direct process creation. Do not inherit a prior bypass policy or persist input/output.
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $codexExe
    $psi.WorkingDirectory = $workDir
    $psi.Arguments = '-a never -s read-only exec resume --skip-git-repo-check ' + $threadId + ' -'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $child = [Diagnostics.Process]::new()
    $child.StartInfo = $psi
    try {
        if (!(Test-CcSameOpenTurn $Task (Get-CodexRolloutLifecycleState $Task.RolloutPath))) { throw 'TURN_CHANGED' }
        if (!$child.Start()) { throw 'EXEC_START_FAILED' }
        $child.BeginOutputReadLine()
        $child.BeginErrorReadLine()
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($PromptText)
        $stdin = $child.StandardInput.BaseStream
        try { $stdin.Write($bytes,0,$bytes.Length) } finally { $stdin.Close() }
        $waitMs = if ($WaitForCompletion) { 900000 } else { 180000 }
        if (!$child.WaitForExit($waitMs)) {
            return [pscustomobject]@{ InvokedOk=$false; Detail='EXEC_TIMEOUT:CLI may still be running. Relaunch blocked.' }
        }
        if ($child.ExitCode -ne 0) { return [pscustomobject]@{ InvokedOk=$false; Detail='EXEC_FAILED' } }
    } finally { $child.Dispose() }
    $st = Get-CodexRolloutLifecycleState $Task.RolloutPath
    $proof = Test-RolloutShowsNewResumedTurn $Task $st $RestartCompletedAtUtc
    return [pscustomobject]@{ InvokedOk=($proof.Verified -and $proof.Completed); Detail='EXEC_COMPLETION_CHECK' }
}

if ($LoadFunctionsOnly) {
    return
}

if ([string]::IsNullOrWhiteSpace($SessionsRoot)) {
    $SessionsRoot = Join-Path (Join-Path $env:USERPROFILE '.codex') 'sessions'
}

$nowUtc = (Get-Date).ToUniversalTime()
$found = Find-InterruptedCodexDesktopTasks -SessionsRoot $SessionsRoot -LookbackMinutes $LookbackMinutes -IncludeAbortedTasks:$IncludeAbortedTasks -ReferenceNowUtc $nowUtc
if ($found.Status -cne 'OK') { throw 'INCOMPLETE_SCAN' }
$receiptRoot = Join-Path $PSScriptRoot '.cc-turn-receipts'
$liveExecFn = Get-Command Invoke-LiveCodexResumeExecutor -CommandType Function
$liveStateFn = Get-Command Get-CodexRolloutLifecycleState -CommandType Function
$waitFlag    = [bool]$WaitForCompletion
$verifySec   = [int]$VerifyStartTimeoutSec
$restoreWin  = [bool]$RestoreWindowIfMinimized

$result = Invoke-CodexTaskContinuationCore `
    -PreRestartTasks $found.UnfinishedTasks `
    -RestartCompletedAtUtc $nowUtc `
    -ResumeTasks:$ResumeTasks `
    -ContinuationMode $ContinuationMode `
    -AllowMultipleTasks:$AllowMultipleTasks `
    -MaxTasksToResume $MaxTasksToResume `
    -ContinuationPrompt $ContinuationPrompt `
    -ReceiptRoot $receiptRoot `
    -RolloutStateProvider ({ param($p) & $liveStateFn -FilePath $p }.GetNewClosure()) `
    -ResumeExecutor ({
        param($t, $m, $pr)
        & $liveExecFn -Task $t -Mode $m -PromptText $pr -RestartCompletedAtUtc $nowUtc -WaitForCompletion:$waitFlag -VerifyStartTimeoutSec $verifySec -RestoreWindowIfMinimized:$restoreWin
    }.GetNewClosure())

$result
if ($result.Status -in @('NO_UNFINISHED_TASK', 'CONTINUATION_VERIFIED', 'CONTINUATION_SKIPPED_DETECT_ONLY')) {
    exit 0
}
exit 1
