# Stage 3: Interrupted Codex Desktop task detection & post-restart continuation module (Windows PowerShell 5.1).
#
# Structural lifecycle detection using bounded tail windows. Do not print raw records.
# Prefer a live thread UUID. A fresh verified relaunch additionally supports an unambiguous sidebar selection.
#   4. Detects threads whose latest lifecycle event is an open task_started (IN_PROGRESS), plus optionally
#      turn_aborted / error (-IncludeAbortedTasks).
# Automated CLI waits for verified exit and completion. Interactive CLI is standalone only.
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
    [ValidateRange(1,5)][int]$MaxTasksToResume = 3,
    [switch]$WaitForCompletion,
    [int]$VerifyStartTimeoutSec = 30,
    [switch]$RestoreWindowIfMinimized,
    [string]$ContinuationPrompt = '',
    [switch]$InteractiveCli,
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cc-codex-config.ps1')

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
        [long]$TailBytes = 524288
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

        $startPos = [Math]::Max(0L, ($fileLen - $TailBytes))
        $partial = $false
        if ($startPos -gt 0) { $fs.Position=$startPos-1; $partial=$fs.ReadByte() -ne 10 }
        $lines = [Collections.Generic.List[string]]::new()
        if ($startPos -lt $fileLen) {
            $fs.Position = $startPos
            $srTail = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, ($startPos -eq 0L), 65536, $true)
            try {
                if ($partial) { [void]$srTail.ReadLine() }
                while ($null -ne ($line = $srTail.ReadLine())) {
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
            } finally {
                $srTail.Dispose()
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
        [long[]]$TailWindowsBytes = @(524288L, 2097152L, 8388608L, 33554432L, 67108864L, 268435456L, 1073741824L),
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
    $sessionCwd = ''
    $sessionMetaTsUtc = $null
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
    $limitStartVerified = $false
    $limitHash = ''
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

        if ($threadId -and ($raw.FirstLine -cne $originalHeader -or $fileLen -lt $previousLength)) {
            throw 'ROLLOUT_CHANGED_DURING_SCAN'
        }
        $originalHeader = $raw.FirstLine
        $previousLength = $fileLen
        if ($threadId -eq '' -and (-not [string]::IsNullOrWhiteSpace($raw.FirstLine))) {
            try {
                $meta = $raw.FirstLine | ConvertFrom-Json
                if ($meta.PSObject.Properties['type'] -and [string]$meta.type -ceq 'session_meta' -and
                    $meta.PSObject.Properties['payload'] -and $null -ne $meta.payload) {
                    $pl = $meta.payload
                    if ($pl.PSObject.Properties['id'])         { $threadId   = [string]$pl.id }
                    if ($pl.PSObject.Properties['originator']) { $originator = [string]$pl.originator }
                    if ($pl.PSObject.Properties['cwd']) { $sessionCwd = [string]$pl.cwd }
                    if ($pl.PSObject.Properties['timestamp']) {
                        $sessionMetaTsUtc = ConvertTo-SafeUtcDateTime -RawTimestamp $pl.timestamp
                    } elseif ($meta.PSObject.Properties['timestamp']) {
                        $sessionMetaTsUtc = ConvertTo-SafeUtcDateTime -RawTimestamp $meta.timestamp
                    }
                }
            } catch {}
        }

        # Treat each larger tail as its own snapshot, never splice two lifecycle histories.
        $cwd = $sessionCwd
        $contextTurn = ''
        $sandboxType = ''
        $approvalPolicy = ''
        $lastActivityTsUtc = $null
        $limitStartVerified = $false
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

            if ($line -match '"type"\s*:\s*"turn_context"') {
                try {
                    $tc = $line | ConvertFrom-Json
                    if ($tc.PSObject.Properties['type'] -and [string]$tc.type -ceq 'turn_context' -and
                        $tc.PSObject.Properties['payload'] -and $null -ne $tc.payload) {
                        $tpl = $tc.payload
                        $contextTurn = if ($tpl.PSObject.Properties['turn_id']) { [string]$tpl.turn_id } else { $lastStartedTurnId }
                        $cwd = if ($tpl.PSObject.Properties['cwd']) { [string]$tpl.cwd } else { $sessionCwd }
                        $approvalPolicy = ''
                        $sandboxType = ''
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
                    if (!$contextTurn -or $contextTurn -cne $tid) {
                        $sandboxType=''; $approvalPolicy=''; $cwd=$sessionCwd
                    }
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
                        # A terminal failure alone is insufficient to attribute the turn.
                        # Preserve the exact start even when ordinary activity advances the file.
                        $limitStartVerified = $isUsageLimit -and
                            ($lastEventType -cin @('task_started','error')) -and
                            ![string]::IsNullOrWhiteSpace($tid) -and
                            [string]::Equals($lastStartedTurnId,$tid,[StringComparison]::Ordinal) -and
                            $lastStartedTsUtc -is [datetime] -and $tsUtc -is [datetime] -and
                            $lastStartedTsUtc -le $tsUtc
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

        # The first small tail can contain task_complete but omit its task_started.
        # Require enough history to pair a completed CLI turn with its start.
        if ($fileLen -le $winBytes) { break }
        if ($lastEventType -ceq 'task_complete_usage_limit' -and !$limitStartVerified) { continue }
        if ($lastEventType -ceq 'task_complete' -and (!$lastStartedTurnId -or $lastStartedTurnId -cne $lastCompletedTurnId)) { continue }
        if ($lastEventType -in @('task_started','task_complete_usage_limit','turn_aborted','error','task_complete_error') -and
            (!$lastStartedTurnId -or !$contextTurn -or $contextTurn -cne $lastStartedTurnId)) { continue }
        if ($lastEventType -ne '') { break }
    }

    $state = 'UNKNOWN'
    $unfinishedTurnId = ''
    if ($lastEventType -ceq 'task_started') {
        $state = 'IN_PROGRESS'
        $unfinishedTurnId = $lastStartedTurnId
    } elseif ($lastEventType -ceq 'task_complete_usage_limit') {
        if ($limitStartVerified) {
            $state = 'FAILED_USAGE_LIMIT'
            $unfinishedTurnId = $lastEventTurnId
        } else {
            # Unproven failures stay UNKNOWN. Exclude only this thread, not other tasks.
            $lastEventReason = 'ROLLOUT_LIMIT_START_UNPROVEN'
            $lastStartedTurnId = ''
            $lastStartedTsUtc = $null
            $limitHash = ''
            $sandboxType = ''
            $approvalPolicy = ''
        }
    } elseif ($lastEventType -ceq 'turn_aborted' -or $lastEventType -ceq 'error' -or $lastEventType -ceq 'task_complete_error') {
        $state = 'ABORTED_OR_ERROR'
        $unfinishedTurnId = if ($lastEventTurnId -ne '') { $lastEventTurnId } else { $lastStartedTurnId }
    } elseif ($lastEventType -ceq 'task_complete') {
        $state = 'COMPLETED'
        $unfinishedTurnId = ''
    }

    if ($unfinishedTurnId -and $contextTurn -cne $unfinishedTurnId) { $sandboxType=''; $approvalPolicy=''; $cwd=$sessionCwd }
    $cwdLeaf = if (-not [string]::IsNullOrWhiteSpace($cwd)) { Split-Path -Leaf $cwd } else { '' }

    return [pscustomobject]@{
        LimitAccountHash      = $limitHash
        ThreadId              = $threadId
        SessionMetaTimestampUtc = $sessionMetaTsUtc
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

function Test-CcSameThreadRolloutSuperseded {
    param(
        [Parameter(Mandatory = $true)]$Newer,
        [Parameter(Mandatory = $true)]$Older
    )
    if ($null -eq $Newer -or $null -eq $Older) { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$Newer.ThreadId) -or $Newer.ThreadId -ine [string]$Older.ThreadId) { return $false }
    if ($Newer.Originator -cne $Older.Originator) { return $false }

    $nName = [IO.Path]::GetFileName([string]$Newer.RolloutPath)
    $oName = [IO.Path]::GetFileName([string]$Older.RolloutPath)
    $segPat = '^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})_([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})\.jsonl$'
    $anyPat = '^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})(?:_[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})?\.jsonl$'
    if ($nName -inotmatch $segPat -or $Matches[1] -ine $Newer.ThreadId) { return $false }
    if ($oName -inotmatch $anyPat -or $Matches[1] -ine $Older.ThreadId) { return $false }

    if ($null -eq $Newer.SessionMetaTimestampUtc -or $null -eq $Older.SessionMetaTimestampUtc) { return $false }
    if ([datetime]$Newer.SessionMetaTimestampUtc -le [datetime]$Older.SessionMetaTimestampUtc) { return $false }

    $olderResumable = ($Older.State -ceq 'IN_PROGRESS' -or $Older.State -ceq 'FAILED_USAGE_LIMIT' -or
        ($Older.State -ceq 'ABORTED_OR_ERROR' -and $Older.LastEventReason -cin @('usage_limit','usage_limit_exceeded','stream_disconnected','connection_lost')))
    if ($olderResumable) { return $false }

    if ($null -ne $Older.LastActivityTsUtc -and [datetime]$Older.LastActivityTsUtc -gt [datetime]$Newer.SessionMetaTimestampUtc) { return $false }
    if ($null -ne $Newer.LastActivityTsUtc -and $null -ne $Older.LastActivityTsUtc -and [datetime]$Newer.LastActivityTsUtc -lt [datetime]$Older.LastActivityTsUtc) { return $false }
    return $true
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
        Sort-Object -Property @(
            @{ Expression = 'LastWriteTimeUtc'; Descending = $true },
            @{ Expression = { $_.Name -match '_[a-f0-9-]{36}\.jsonl$' }; Descending = $true },
            @{ Expression = 'Name'; Descending = $true }
        ))

    $scanStatus = if ($scanErrors.Count) { 'SCAN_INCOMPLETE' } else { 'OK' }
    $unfinished = New-Object 'System.Collections.Generic.List[object]'
    $unproven = [Collections.Generic.List[object]]::new()
    $seenThreads = New-Object 'System.Collections.Hashtable' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($cf in $candidates) {
        try {
            $st = Get-CodexRolloutLifecycleState -FilePath $cf.FullName
        } catch {
            $scanStatus = 'SCAN_INCOMPLETE'
            continue
        }

        if ([string]::IsNullOrWhiteSpace($st.ThreadId)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($RequiredOriginator) -and $st.Originator -cne $RequiredOriginator) { continue }
        # A timestamp alone does not disambiguate arbitrary duplicate files for one thread,
        # but an explicit segmented continuation rollout (<tid>_<seg>.jsonl) unambiguously supersedes an earlier ended rollout.
        if ($seenThreads.ContainsKey($st.ThreadId)) {
            $prev = $seenThreads[$st.ThreadId]
            if (Test-CcSameThreadRolloutSuperseded -Newer $prev -Older $st) {
                continue
            }
            if (Test-CcSameThreadRolloutSuperseded -Newer $st -Older $prev) {
                $seenThreads[$st.ThreadId] = $st
            } else {
                $scanStatus = 'SCAN_INCOMPLETE'
                continue
            }
        } else {
            $seenThreads[$st.ThreadId] = $st
        }

        # Verify latest activity timestamp (not just task_started) is within lookback window
        $effectiveLatestUtc = $st.LastEventTimestampUtc
        if ($null -ne $st.LastActivityTsUtc -and ($null -eq $effectiveLatestUtc -or $st.LastActivityTsUtc -gt $effectiveLatestUtc)) {
            $effectiveLatestUtc = $st.LastActivityTsUtc
        }
        if ($null -eq $effectiveLatestUtc -or $effectiveLatestUtc -lt $cutoffUtc -or $effectiveLatestUtc -gt $nowUtc.AddSeconds(30)) {
            continue
        }
        if ($st.LastEventReason -ceq 'ROLLOUT_LIMIT_START_UNPROVEN') {
            $unproven.Add([pscustomobject]@{ThreadId=$st.ThreadId; Turn=$st.LastEventTurnId})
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
        UnprovenLimits    = $unproven.ToArray()
    }
}

function Test-RolloutShowsNewResumedTurn {
    param(
        [Parameter(Mandatory = $true)]$PreTask,
        [Parameter(Mandatory = $true)][AllowNull()]$PostState,
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc
    )

    if ($null -eq $PostState) { return [pscustomobject]@{ Verified = $false; Completed = $false; NewTurnId = ''; Detail = 'PostState is null.' } }
    if (!$PostState.PSObject.Properties['RolloutPath'] -or !$PostState.PSObject.Properties['Originator'] -or
        $PostState.Originator -cne 'Codex Desktop' -or
        ![string]::Equals([string]$PostState.RolloutPath,[string]$PreTask.RolloutPath,[StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{Verified=$false;Completed=$false;NewTurnId='';Detail='Rollout identity is not the original Desktop file.'}
    }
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

    # A completion alone may belong to work which started before the launch.
    # The large-tail reader seeks the matching start before presenting this state.
    $newStart = $startedAtUtc -is [datetime] -and $startedAtUtc -ge $minTsUtc -and
        ![string]::IsNullOrWhiteSpace($newStartedId) -and $newStartedId -cne $oldTurnId
    if ($newStart -and $PostState.State -ceq 'COMPLETED' -and $newCompletedId -ceq $newStartedId -and
        $completedAtUtc -is [datetime] -and $completedAtUtc -ge $startedAtUtc) {
        return [pscustomobject]@{ Verified=$true; Completed=$true; NewTurnId=$newStartedId
            Detail='New turn started and completed on original ThreadId.' }
    }
    if ($newStart -and $PostState.State -ceq 'IN_PROGRESS' -and
        $PostState.UnfinishedTurnId -ceq $newStartedId -and $newCompletedId -cne $newStartedId) {
        return [pscustomobject]@{ Verified=$true; Completed=$false; NewTurnId=$newStartedId
            Detail='New turn started and is actively running on original ThreadId.' }
    }
    return [pscustomobject]@{ Verified=$false; Completed=$false; NewTurnId=''
        Detail='No coherent new post-restart turn observed in rollout.' }
}

function Test-CcThreadId([string]$Id) {
    $v = [guid]::Empty
    return ($Id.Length -eq 36 -and [guid]::TryParseExact($Id,'D',[ref]$v) -and $v -ne [guid]::Empty)
}

function Test-CcSameExecContext($Before,$After) {
    if ($null -eq $Before -or $null -eq $After) { return $false }
    foreach ($key in @('Cwd','SandboxType','ApprovalPolicy')) {
        $left = $Before.PSObject.Properties[$key]
        $right = $After.PSObject.Properties[$key]
        if ($null -eq $left -and $null -eq $right) { continue }
        if ($null -eq $left -or $null -eq $right -or
            ![string]::Equals([string]$left.Value,[string]$right.Value,[StringComparison]::Ordinal)) { return $false }
    }
    return $true
}

function Test-CcConflictingCliResumeProcess {
    param([AllowEmptyCollection()][object[]]$Processes=@(),[AllowEmptyCollection()][object[]]$TargetTasks=@())
    $targets = @($TargetTasks | ForEach-Object {
        if ($null -ne $_ -and $_.PSObject.Properties['ThreadId'] -and (Test-CcThreadId $_.ThreadId)) { [string]$_.ThreadId }
    })
    foreach ($p in $Processes) {
        if ($null -eq $p -or !$p.PSObject.Properties['Name']) { return $true }
        if ($p.Name -ine 'codex.exe') { continue }
        if (!$p.PSObject.Properties['CommandLine'] -or [string]::IsNullOrWhiteSpace($p.CommandLine)) { return $true }
        $cmd = [string]$p.CommandLine
        if ($cmd -match '(?s)\bexec\b.*\bresume\b') { return $true }
        if ($cmd -notmatch '\bresume\b') {
            # Bare interactive sessions can select a thread after launch.
            if ($cmd -match '^\s*(?:"[^"]*codex\.exe"|\S*codex\.exe)\s*$') { return $true }
            continue
        }
        if (!$targets.Count -or $targets.Count -ne $TargetTasks.Count -or
            $cmd -match '(?:^|\s)--(?:last|all)(?:\s|$)' -or $cmd -match '[\r\n]') { return $true }
        # Only an explicit, unambiguous different target permits coexistence.
        foreach ($id in $targets) {
            if ($cmd.IndexOf($id,[StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
        }
        if ($cmd -notmatch '(?:^|\s)"?resume"?\s+(?:(?:(?:-C|--cd)\s+(?:"[^"]+"|[^\s"]+)|--no-daemon)\s+)*"?([a-f0-9-]{36})"?(?=\s|$)') { return $true }
        if (!(Test-CcThreadId $Matches[1])) { return $true }
    }
    return $false
}

function Test-CcLiveCliConflict([object[]]$Tasks) {
    try {
        $processes = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='codex.exe'" -Property Name,CommandLine -ErrorAction Stop)
        return Test-CcConflictingCliResumeProcess -Processes $processes -TargetTasks $Tasks
    } catch { return $true }
}

function Test-CcCliRelease([hashtable]$Writer,[scriptblock]$CheckConflict) {
    if ($null -eq $Writer -or !$Writer.ContainsKey('Pending') -or $Writer.Pending -isnot [bool] -or $Writer.Pending) { return $false }
    try {
        $busy = & $CheckConflict
        return ($busy -is [bool] -and !$busy)
    } catch { return $false }
}

function Test-CcExecContext($Task) {
    if ($null -eq $Task -or !(Test-CcThreadId $Task.ThreadId) -or !$Task.UnfinishedTurnId) { return $false }
    foreach ($name in @('Cwd','SandboxType','ApprovalPolicy')) {
        if (!$Task.PSObject.Properties[$name] -or $Task.$name -isnot [string]) { return $false }
    }
    if ($Task.SandboxType -cnotin @('read-only','workspace-write','danger-full-access') -or
        $Task.ApprovalPolicy -cnotin @('never','on-request','on-failure','untrusted')) { return $false }
    $path = [string]$Task.Cwd
    if ($path -notmatch '^[a-zA-Z]:\\' -or $path -match '[\x00-\x1F"]|(?:^|\\)\.\.?(?:\\|$)') { return $false }
    try {
        return ([IO.Path]::GetFullPath($path) -ceq $path -and (Test-Path -LiteralPath $path -PathType Container))
    } catch { return $false }
}

function Test-CcTurnProgress($Before,$After) {
    # Identity and timestamps are separate: a longer log may advance within the same live turn.
    if ($Before.State -cne 'IN_PROGRESS' -or $After.State -cne 'IN_PROGRESS') { return $false }
    foreach ($key in @('LastStartedTsUtc','LastEventTimestampUtc','LastStartedTurnId','FileLength')) {
        if (!$Before.PSObject.Properties[$key] -or !$After.PSObject.Properties[$key]) { return $false }
    }
    return ($Before.LastStartedTsUtc -is [datetime] -and $Before.LastEventTimestampUtc -is [datetime] -and
        $After.LastEventTimestampUtc -is [datetime] -and $Before.LastStartedTsUtc -eq $After.LastStartedTsUtc -and
        $Before.UnfinishedTurnId -and $Before.UnfinishedTurnId -ceq $After.UnfinishedTurnId -and
        $Before.LastStartedTurnId -ceq $Before.UnfinishedTurnId -and $After.LastStartedTurnId -ceq $After.UnfinishedTurnId -and
        $After.FileLength -gt $Before.FileLength -and $After.LastEventTimestampUtc -gt $Before.LastEventTimestampUtc)
}

function Test-CcSameOpenTurn($Original,$Current) {
    if ($null -eq $Current -or !(Test-CcThreadId $Original.ThreadId) -or !$Original.UnfinishedTurnId) { return $false }
    if (!(Test-CcSameExecContext $Original $Current)) { return $false }
    if ($Current.ThreadId -cne $Original.ThreadId -or $Current.Originator -cne 'Codex Desktop' -or
        ![string]::Equals($Current.UnfinishedTurnId,$Original.UnfinishedTurnId,[StringComparison]::Ordinal) -or
        ![string]::Equals($Current.RolloutPath,$Original.RolloutPath,[StringComparison]::OrdinalIgnoreCase) -or
        $Current.FileLength -lt $Original.FileLength -or
        $Current.State -cnotin @('IN_PROGRESS','FAILED_USAGE_LIMIT','ABORTED_OR_ERROR')) {
        return $false
    }
    if ($Original.PSObject.Properties['ExpectedActiveHash'] -and $Original.ExpectedActiveHash -and
        $Current.PSObject.Properties['LimitAccountHash'] -and $Current.LimitAccountHash -and
        $Original.ExpectedActiveHash -cne $Current.LimitAccountHash) { return $false }
    if ($Current.State -ceq $Original.State) {
        if ($Original.PSObject.Properties['LimitAccountHash'] -and $Original.LimitAccountHash -and
            $Original.LimitAccountHash -cne $Current.LimitAccountHash) { return $false }
        if ($Original.State -cin @('IN_PROGRESS','FAILED_USAGE_LIMIT') -and $Original.PSObject.Properties['LastStartedTsUtc'] -and
            $Original.LastStartedTsUtc -is [datetime] -and (!$Current.PSObject.Properties['LastStartedTsUtc'] -or
            $Current.LastStartedTsUtc -ne $Original.LastStartedTsUtc)) { return $false }
        return ($Current.LastEventTimestampUtc -eq $Original.LastEventTimestampUtc -or (Test-CcTurnProgress $Original $Current))
    }
    if ($Original.State -ceq 'IN_PROGRESS' -and $Current.State -ceq 'FAILED_USAGE_LIMIT') {
        if ($Original.PSObject.Properties['LastStartedTsUtc'] -and $Original.LastStartedTsUtc -is [datetime]) {
            if (!$Current.PSObject.Properties['LastStartedTsUtc'] -or $Current.LastStartedTsUtc -ne $Original.LastStartedTsUtc) { return $false }
        }
        return ($Current.LastEventTimestampUtc -ge $Original.LastEventTimestampUtc)
    }
    return $false
}

function Get-CcTurnReceiptPath([string]$Directory,$Task) {
    if (!(Test-CcThreadId $Task.ThreadId) -or !$Task.UnfinishedTurnId) { throw 'INVALID_TURN_ID' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $key = ([string]$Task.ThreadId).ToLowerInvariant() + '|' + $Task.UnfinishedTurnId
        $name = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))).Replace('-','')
    } finally { $sha.Dispose() }
    return Join-Path $Directory ($name + '.receipt')
}

function New-CcTurnReceipt([string]$Directory,$Task) {
    $path = Get-CcTurnReceiptPath $Directory $Task
    [void][IO.Directory]::CreateDirectory($Directory)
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
        [ValidateRange(1,5)][int]$MaxTasksToResume = 3,
        [string]$ContinuationPrompt = '',
        [string]$ReceiptRoot = '',
        [switch]$InteractiveCli,
        [Parameter(Mandatory = $true)][scriptblock]$RolloutStateProvider,
        [Parameter(Mandatory = $true)][scriptblock]$ResumeExecutor
    )

    if ($ContinuationMode -cnotin @('DesktopUiResume','ExecResume','QueueResume')) { throw 'INVALID_CONTINUATION_MODE' }
    $tasks = @($PreRestartTasks)
    if ($InteractiveCli -and (!$ResumeTasks -or $ContinuationMode -cne 'ExecResume' -or $AllowMultipleTasks -or $tasks.Count -ne 1)) {
        throw 'INTERACTIVE_CLI_REQUIRES_ONE_EXPLICIT_EXEC_RESUME'
    }
    if ($ResumeTasks -and $ContinuationMode -ceq 'ExecResume' -and $tasks.Count -gt 1) {
        throw 'CLI_REQUIRES_ONE_TARGET'
    }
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
    $externalCount = 0
    $skippedCount = 0
    $allVerified = $true
    $firstFailureCode = ''
    $processedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($task in $tasks) {
        # All desktop tasks share one UI. Once an outcome is uncertain, never navigate
        # again, reserve another turn, or invoke another callback in this batch.
        if (!$allVerified -and $ContinuationMode -ceq 'DesktopUiResume') {
            $skippedCount++
            $reports.Add([pscustomobject]@{ThreadId=$task.ThreadId;Action='BATCH_STOPPED';Verified=$false;Detail='Stopped after earlier uncertainty.'})
            continue
        }
        if (!(Test-CcThreadId $task.ThreadId) -or !$processedIds.Add([string]$task.ThreadId)) {
            $allVerified=$false
            if (!$firstFailureCode) { $firstFailureCode='INVALID_OR_DUPLICATE_THREAD' }
            $reports.Add([pscustomobject]@{Action='DUPLICATE_OR_INVALID';Verified=$false;Detail='Refusing duplicate or invalid thread.'})
            continue
        }
        # Check for external resumption before any attempt.
        $preCheckState = $null
        try {
            $preCheckState = & $RolloutStateProvider ([string]$task.RolloutPath)
        } catch {
            $preCheckState = $null
        }
        if ($null -ne $preCheckState) {
            $already = Test-RolloutShowsNewResumedTurn -PreTask $task -PostState $preCheckState -RestartCompletedAtUtc $RestartCompletedAtUtc
            if ($already.Verified) {
                $allVerified=$false
                $externalCount++
                $firstFailureCode=if ($ContinuationMode -ceq 'ExecResume') {'CLI_EXTERNAL_TURN'} else {'DESKTOP_EXTERNAL_TURN'}
                $reports.Add([pscustomobject]@{ThreadId=$task.ThreadId; Action='ALREADY_RESUMED_EXTERNALLY'; Verified=$false
                    Detail='New external turn detected before submission. No send.'})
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

        $cliTitle = if ($null -ne $execRes -and $execRes.PSObject.Properties['CliWindowTitle'] -and $null -ne $execRes.CliWindowTitle) { [string]$execRes.CliWindowTitle } else { '' }
        $cliPid   = if ($null -ne $execRes -and $execRes.PSObject.Properties['CliProcessId'] -and $null -ne $execRes.CliProcessId) { [int]$execRes.CliProcessId } else { 0 }
        if ($null -ne $execRes -and $execRes -isnot [array] -and $execRes.PSObject.Properties['ReasonCode'] -and
            $execRes.ReasonCode -ceq 'DESKTOP_EXTERNAL_TURN') {
            $externalCount++
            $allVerified=$false
            $firstFailureCode='DESKTOP_EXTERNAL_TURN'
            $reports.Add([pscustomobject]@{ThreadId=$task.ThreadId; Action='ALREADY_RESUMED_EXTERNALLY';Verified=$false;Detail='Turn advanced before writing.'})
            continue
        }

        if ($null -eq $execRes -or $execRes -is [array] -or !$execRes.PSObject.Properties['InvokedOk'] -or
            $execRes.InvokedOk -isnot [bool] -or !$execRes.InvokedOk) {
            $allVerified = $false
            if (!$firstFailureCode) {
                $firstFailureCode = 'CONTINUATION_EXEC_FAILED'
                if ($null -ne $execRes -and $execRes.PSObject.Properties['ReasonCode'] -and
                    [string]$execRes.ReasonCode -cmatch '^(?:DESKTOP|CLI)_[A-Z_]{1,60}$') { $firstFailureCode = $execRes.ReasonCode }
            }
            $dt = if ($null -ne $execRes -and $execRes.PSObject.Properties['Detail']) { [string]$execRes.Detail } else { 'Continuation executor returned failure.' }
            $reports.Add([pscustomobject]@{
                ThreadId       = [string]$task.ThreadId
                CwdLeaf        = [string]$task.CwdLeaf
                PreState       = [string]$task.State
                OldTurnId      = [string]$task.UnfinishedTurnId
                NewTurnId      = ''
                Action         = $firstFailureCode
                Verified       = $false
                CliWindowTitle = $cliTitle
                CliProcessId   = $cliPid
                Detail         = $dt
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

        $turnMatches = $execRes.PSObject.Properties['NewTurnId'] -and
            ![string]::IsNullOrWhiteSpace([string]$execRes.NewTurnId) -and
            [string]::Equals([string]$execRes.NewTurnId,[string]$check.NewTurnId,[StringComparison]::Ordinal)
        $needsExit = ($ContinuationMode -ceq 'ExecResume' -and !$InteractiveCli)
        $released = !$needsExit -or ($execRes.PSObject.Properties['WriterReleased'] -and
            $execRes.WriterReleased -is [bool] -and $execRes.WriterReleased -and $check.Completed -and
            $postState.LastStartedTurnId -ceq $check.NewTurnId -and $postState.LastCompletedTurnId -ceq $check.NewTurnId)
        if ($check.Verified -and $turnMatches -and $released) {
            if ($receipt) { [IO.File]::WriteAllText($receipt,('VERIFIED ' + [datetime]::UtcNow.ToString('o')),[Text.Encoding]::ASCII) }
            $verifiedCount++
            $reports.Add([pscustomobject]@{
                ThreadId       = [string]$task.ThreadId
                CwdLeaf        = [string]$task.CwdLeaf
                PreState       = [string]$task.State
                OldTurnId      = [string]$task.UnfinishedTurnId
                NewTurnId      = [string]$check.NewTurnId
                Action         = if ($check.Completed) { 'RESUMED_COMPLETED_VERIFIED' } else { 'RESUMED_RUNNING_VERIFIED' }
                Verified       = $true
                CliWindowTitle = $cliTitle
                CliProcessId   = $cliPid
                Detail         = $check.Detail
            })
        } else {
            $allVerified = $false
            $code = if ($ContinuationMode -ceq 'QueueResume') { 'QUEUED_UNVERIFIED_START' } else { 'CONTINUATION_UNVERIFIED_NO_NEW_TURN' }
            if ($check.Verified -and !$turnMatches) { $code = 'CONTINUATION_TURN_MISMATCH' }
            elseif ($check.Verified -and !$released) { $code = 'CLI_RELEASE_OR_COMPLETION_UNPROVEN' }
            if ($firstFailureCode -eq '') { $firstFailureCode = $code }
            $reports.Add([pscustomobject]@{
                ThreadId       = [string]$task.ThreadId
                CwdLeaf        = [string]$task.CwdLeaf
                PreState       = [string]$task.State
                OldTurnId      = [string]$task.UnfinishedTurnId
                NewTurnId      = ''
                Action         = $code
                Verified       = $false
                CliWindowTitle = $cliTitle
                CliProcessId   = $cliPid
                Detail         = if ($check.Verified) { $code } else { $check.Detail }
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
            ExternalCount               = 0
            SkippedCount                = 0
            UnverifiedCount             = 0
            SessionContinuationVerified = $true
            TaskReports                 = $reports.ToArray()
        }
    }

    return [pscustomobject]@{
        Status                      = 'CONTINUATION_UNVERIFIED'
        ReasonCode                  = if ($firstFailureCode -ne '') { $firstFailureCode } else { 'CONTINUATION_UNVERIFIED' }
        Detail                      = "Automatic=$verifiedCount external=$externalCount skipped=$skippedCount unverified=$($tasks.Count-$verifiedCount-$externalCount-$skippedCount)."
        DetectedCount               = $tasks.Count
        ResumedCount                = $verifiedCount
        ExternalCount               = $externalCount
        SkippedCount                = $skippedCount
        UnverifiedCount             = ($tasks.Count-$verifiedCount-$externalCount-$skippedCount)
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
    param([AllowNull()][string]$CodexHome = '', [AllowEmptyCollection()][string[]]$IndexLines = $null)
    $map = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
    if ($null -eq $IndexLines) {
        if (!$CodexHome) { return $map }
        $path = Join-Path $CodexHome 'session_index.jsonl'
        try {
            # Do not cache a launch-time index or trust an incomplete last record.
            $fs = [IO.File]::Open($path,'Open','Read','ReadWrite,Delete')
            try {
                $n = $fs.Length
                if ($n -lt 2 -or $n -gt 16MB) { return @{} }
                $bytes = [byte[]]::new([int]$n)
                $offset = 0
                while ($offset -lt $n) {
                    $read = $fs.Read($bytes,$offset,([int]$n - $offset))
                    if ($read -le 0) { return @{} }
                    $offset += $read
                }
                if ($fs.Length -ne $n -or $bytes[$n-1] -ne 10) { return @{} }
            } finally { $fs.Dispose() }
            $IndexLines = [Text.UTF8Encoding]::new($false,$true).GetString($bytes).TrimStart([char]0xFEFF).Split([char]10)
        } catch { return @{} }
    }
    foreach ($line in $IndexLines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $obj = $line | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $obj -or $obj -is [array] -or !$obj.PSObject.Properties['id'] -or
                !$obj.PSObject.Properties['thread_name'] -or $obj.thread_name -isnot [string] -or
                !(Test-CcThreadId ([string]$obj.id))) { return @{} }
            $idKey = [string]$obj.id
            if ([string]::IsNullOrWhiteSpace($obj.thread_name)) {
                # An untitled thread is not a candidate. Invalidate an older title for this UUID.
                $map.Remove($idKey)
                continue
            }
            $map[$idKey] = $obj.thread_name.Trim()
        } catch { return @{} }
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
    $links = [regex]::Matches($RootCommandLine,'(?i)codex://threads/')
    if ($links.Count -ne 1) { return $false }
    $pat = '(?i)(?:^|\s)"?codex://threads/' + [regex]::Escape($ThreadId) + '"?(?=\s|$)'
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

function Test-CcLaunchContinuity($Launch,[string]$ThreadId,[int]$RootPid,[datetime]$CreatedUtc,[long]$InputTick,[datetime]$NowUtc,[int]$MaxAgeSec=60) {
    if ($null -eq $Launch -or $RootPid -le 0 -or !(Test-CcThreadId $ThreadId)) { return $false }
    $age = ($NowUtc - $Launch.RequestedUtc).TotalSeconds
    $inputOk = $InputTick -ge 0 -and $Launch.InputTick -eq $InputTick
    return ($Launch.ThreadId -ceq $ThreadId -and $Launch.RootPid -eq $RootPid -and
        $Launch.CreatedUtc -eq $CreatedUtc -and $CreatedUtc -ge $Launch.RequestedUtc.AddMilliseconds(-1) -and
        $CreatedUtc -le $NowUtc -and $age -ge 0 -and $age -le $MaxAgeSec -and $inputOk)
}

function Test-CcEffectiveThreadNavVerified {
    param(
        [AllowNull()][string]$RootCommandLine = '',
        [Parameter(Mandatory = $true)][string]$ThreadId,
        [AllowNull()]$DesktopLaunch = $null,
        [switch]$NavigateWithinWindow,
        [switch]$InWindowNavDispatched,
        [string]$ObservedThreadId = '',
        [switch]$NavigationCompleted,
        [switch]$AllowTitleAndSelectionShift,
        [string]$PreviousTitle = '',
        [string]$CurrentTitle = '',
        [string]$PreviousSelectionKey = '',
        [string]$CurrentSelectionKey = '',
        [bool]$TitleUniqueInIndex = $false
    )
    if ($null -eq $DesktopLaunch -or !(Test-CcThreadId $ThreadId)) { return $false }
    if (-not $NavigateWithinWindow) {
        return (Test-CcRootCmdMatchesThreadDeepLink -RootCommandLine $RootCommandLine -ThreadId $ThreadId)
    }
    if (!$InWindowNavDispatched -or !$NavigationCompleted) { return $false }
    if (!$DesktopLaunch.PSObject.Properties['ThreadId'] -or !(Test-CcThreadId ([string]$DesktopLaunch.ThreadId))) { return $false }
    if ([string]::Equals([string]$DesktopLaunch.ThreadId, $ThreadId, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if (!(Test-CcRootCmdMatchesThreadDeepLink -RootCommandLine $RootCommandLine -ThreadId ([string]$DesktopLaunch.ThreadId))) { return $false }
    if (![string]::IsNullOrWhiteSpace($ObservedThreadId)) {
        return ((Test-CcThreadId $ObservedThreadId) -and $ObservedThreadId -ieq $ThreadId)
    }
    if (-not $AllowTitleAndSelectionShift -or -not $TitleUniqueInIndex) { return $false }
    if ([string]::IsNullOrWhiteSpace($PreviousTitle) -or [string]::IsNullOrWhiteSpace($CurrentTitle) -or
        [string]::IsNullOrWhiteSpace($PreviousSelectionKey) -or [string]::IsNullOrWhiteSpace($CurrentSelectionKey)) {
        return $false
    }
    if ([string]::Equals($PreviousTitle, $CurrentTitle, [StringComparison]::Ordinal) -or
        [string]::Equals($PreviousSelectionKey, $CurrentSelectionKey, [StringComparison]::Ordinal) -or
        (Test-DesktopThreadTitleMatches -ExpectedTitle $PreviousTitle -ActualTitle $CurrentTitle) -or
        (Test-DesktopThreadTitleMatches -ExpectedTitle $CurrentTitle -ActualTitle $PreviousTitle)) {
        return $false
    }
    return $true
}

function Resolve-CcScopedInputStamp {
    param(
        [long]$BaselineTick,
        [long]$PrevRawTick,
        [long]$CurrentRawTick,
        [long]$LastScopedTick,
        [int]$ForegroundPid,
        [int]$CursorPid,
        [int[]]$TargetPids
    )
    if ($BaselineTick -lt 0 -or $CurrentRawTick -lt 0 -or $PrevRawTick -lt 0) { return -1L }
    if ($LastScopedTick -ne $BaselineTick) { return $LastScopedTick }
    if ($CurrentRawTick -eq $PrevRawTick) { return $BaselineTick }
    # An unknown foreground/cursor owner must never authorize a send. The caller
    # checks both sides of the sample and rejects a change in ownership.
    if (!$TargetPids -or $ForegroundPid -le 0 -or $CursorPid -le 0 -or $CurrentRawTick -le $PrevRawTick) { return -1L }
    if ($TargetPids -contains $ForegroundPid -or $TargetPids -contains $CursorPid) { return $CurrentRawTick }
    return $BaselineTick
}

function Resolve-CcLiveInputStamp {
    param(
        [long]$BaselineTick,
        [long]$PrevRawTick,
        [long]$CurrentRawTick,
        [long]$LastScopedTick,
        [int]$ForegroundPid,
        [int]$CursorPid,
        [int]$LastForegroundPid,
        [int]$LastCursorPid,
        [int[]]$TargetPids
    )
    # Never turn an unreadable, stale or interrupted sample into permission.
    if (!$TargetPids -or $TargetPids -contains 0) { return -1L }
    if ($CurrentRawTick -ne $PrevRawTick -and
        ($ForegroundPid -ne $LastForegroundPid -or $CursorPid -ne $LastCursorPid)) {
        return -1L
    }
    return (Resolve-CcScopedInputStamp `
        -BaselineTick $BaselineTick `
        -PrevRawTick $PrevRawTick `
        -CurrentRawTick $CurrentRawTick `
        -LastScopedTick $LastScopedTick `
        -ForegroundPid $ForegroundPid `
        -CursorPid $CursorPid `
        -TargetPids $TargetPids)
}

function Update-CcInputGuard([hashtable]$State,$Sample) {
    # Keep a refusal sticky across all snapshots, readiness retries and rollback.
    if ($State.ScopedInputTick -ne $State.BaselineInputTick) { return $State.ScopedInputTick }
    $State.ScopedInputTick = -1L
    if ($null -eq $Sample -or $null -eq $Sample.InputTick -or $State.RootPid -le 0) { return -1L }
    $next = Resolve-CcLiveInputStamp `
        -BaselineTick $State.BaselineInputTick -PrevRawTick $State.LastRawInputTick `
        -CurrentRawTick $Sample.InputTick -LastScopedTick $State.BaselineInputTick `
        -ForegroundPid $Sample.ForegroundPid -CursorPid $Sample.CursorPid `
        -LastForegroundPid $State.LastForeground -LastCursorPid $State.LastCursor `
        -TargetPids @([int]$State.RootPid)
    $State.LastForeground   = $Sample.ForegroundPid
    $State.LastCursor       = $Sample.CursorPid
    $State.LastRawInputTick = $Sample.InputTick
    $State.ScopedInputTick  = $next
    return $next
}

function Get-CcExactTitle([string]$Title) {
    return (($Title -replace '`','') -replace '\s+',' ').Trim()
}

function Test-CcSidebarClass([string]$ClassName) {
    return $ClassName -cmatch '(?:^|\s)(?:group/)?sidebar-item(?:\s|\z)'
}

function Test-CcSidebarSelected {
    param([string]$ClassName, [AllowNull()][Nullable[bool]]$PatternSelected=$null)
    if (!(Test-CcSidebarClass $ClassName)) { return $false }
    if ($null -ne $PatternSelected) { return [bool]$PatternSelected }
    if ($ClassName -cmatch '(?:^|\s)(?:bg-selected|selected|is-selected|active|is-active|bg-token-bg-selected)(?:\s|\z)') { return $true }
    # Only the unconditional emphasis token on a sidebar row. Ignore hover and group variants.
    return $ClassName -cmatch '(?:^|\s)(?:\[--color-text:\s*var\(--color-text-emphasis\)\]|--color-text:\s*var\(--color-text-emphasis\))(?:\s|\z)'
}

function Get-CcUniqueSelectedRow([object[]]$Rows,[string]$ExpectedTitle,[string]$ThreadId,[hashtable]$TitlesById=$null,[switch]$ForReveal) {
    $full = Get-CcExactTitle $ExpectedTitle
    if (!$full) { return '' }
    $selectedId = ''
    $selectedRow = $null
    foreach ($row in $Rows) {
        if ($row.Selected) {
            if ($selectedId -or !$row.RuntimeId -or (!$row.Visible -and !$ForReveal) -or $row.Conflict -or
                ($row.ThreadId -and $row.ThreadId -ine $ThreadId)) { return '' }
            if (![string]::Equals((Get-CcExactTitle $row.Title),$full,[StringComparison]::Ordinal)) {
                # A truncated row needs its own collision check. Toolbar uniqueness alone is insufficient.
                if (!$TitlesById -or !(Test-DesktopThreadTitleMatches $ExpectedTitle $row.Title) -or
                    !(Test-CodexThreadTitleUniqueInIndex $ThreadId $ExpectedTitle $row.Title $TitlesById)) { return '' }
            }
            $selectedId = [string]$row.RuntimeId
            $selectedRow = $row
        }
    }
    if (!$selectedId -or $null -eq $selectedRow) { return '' }
    $selExact = Get-CcExactTitle $selectedRow.Title
    $selectedMatchCount = 0
    foreach ($row in $Rows) {
        if (-not ((Test-DesktopThreadTitleMatches $ExpectedTitle $row.Title) -or
                  (Test-DesktopThreadTitleMatches $row.Title $ExpectedTitle))) { continue }
        if ([object]::ReferenceEquals($row, $selectedRow) -or
            ($row.Selected -and [string]$row.RuntimeId -ceq $selectedId)) {
            $selectedMatchCount++
            continue
        }
        # OpenAI.Codex Desktop UIA does not expose thread UUIDs on sidebar rows and can render an offscreen unselected mirror DOM node.
        # Accept an unbound hidden mirror when visible selection is proven, both rows have exact non-truncated full titles matching a globally unique index entry, and not during reveal scrolling.
        $idBound = ($row.ThreadId -ieq $ThreadId -and $selectedRow.ThreadId -ieq $ThreadId)
        $noUuidConflict = (!$row.ThreadId -or $row.ThreadId -ieq $ThreadId) -and (!$selectedRow.ThreadId -or $selectedRow.ThreadId -ieq $ThreadId)
        $isSafeHiddenMirror = !$row.Visible -and !$row.Selected -and !$row.Conflict -and
            $noUuidConflict -and
            (!$ForReveal -or $idBound) -and
            ($null -ne $TitlesById) -and
            [string]::Equals($selExact, $full, [StringComparison]::Ordinal) -and
            [string]::Equals((Get-CcExactTitle $row.Title), $full, [StringComparison]::Ordinal) -and
            (Test-CodexThreadTitleUniqueInIndex $ThreadId $ExpectedTitle $row.Title $TitlesById)
        if (-not $isSafeHiddenMirror) { return '' }
    }
    if ($selectedMatchCount -ne 1) { return '' }
    return $selectedId
}

function Resolve-CcSidebarSelection {
    param([object[]]$Rows,[string]$Title,[string]$ThreadId,[hashtable]$TitlesById,$State,[scriptblock]$Reveal)
    $current = Get-CcUniqueSelectedRow $Rows $Title $ThreadId $TitlesById
    if ($State.PinnedRow -and !$current -and !$State.RevealTried) { $State.Changed=$true; return '' }
    if ($current) {
        if ($State.PinnedRow -and $State.PinnedRow -cne $current) { $State.Changed=$true; return '' }
        if ($State.Changed) { return '' }
        $State.PinnedRow = $current
        $State.RevealTried = $false
        return $current
    }
    if ($State.PinnedRow -or $State.RevealTried -or $State.Changed -or !$State.CanReveal -or !$TitlesById) { return '' }
    $key = Get-CcUniqueSelectedRow $Rows $Title $ThreadId $TitlesById -ForReveal
    if (!$key -or !(Test-CodexThreadTitleUniqueInIndex $ThreadId $Title $Title $TitlesById)) { return '' }
    $State.RevealTried = $true
    $State.PinnedRow = $key
    # No selection, click or typing. A fresh visible snapshot is mandatory after scrolling.
    try { [void](& $Reveal $key) } catch { $State.Changed=$true }
    return ''
}

function Get-CcObservedSidebarThread([object[]]$Rows,[string]$Expected) {
    $chosen=@($Rows | Where-Object { $_.Selected })
    if ($chosen.Count -ne 1 -or !$chosen[0].Visible -or $chosen[0].Conflict -or
        !(Test-CcThreadId $chosen[0].ThreadId) -or $chosen[0].ThreadId -ine $Expected) { return '' }
    return [string]$chosen[0].ThreadId
}

function Get-CcActiveSidebarKey($Root,[string]$Title,[string]$ThreadId,[hashtable]$TitlesById,$State,[switch]$RequireThreadId) {
    $State.ObservedThreadId=''
    # Read only navigation controls, never infer selection from a transcript or an arbitrary title.
    $scope = [System.Windows.Automation.TreeScope]::Descendants
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $rows = [Collections.Generic.List[object]]::new()
    $selectedElement = $null
    foreach ($el in $Root.FindAll($scope,$cond)) {
        $cls = [string]$el.Current.ClassName
        if (!(Test-CcSidebarClass $cls)) { continue }
        $selection = $null
        $selectionFlag = $null
        if ($el.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern,[ref]$selection)) {
            $selectionFlag = [bool]$selection.Current.IsSelected
        }
        $selected = Test-CcSidebarSelected $cls $selectionFlag
        if ($selected) { $selectedElement=$el }
        $sid = Resolve-CcUiThreadIdState @([string]$el.Current.AutomationId)
        $rows.Add([pscustomobject]@{ Title=[string]$el.Current.Name; RuntimeId=($el.GetRuntimeId() -join '.')
            Visible=(!$el.Current.IsOffscreen); Selected=$selected; ThreadId=$sid.ThreadId; Conflict=($sid.Status -eq 'CONFLICT') })
    }
    $chosenSel = @($rows.ToArray() | Where-Object { $_.Selected })
    if ($chosenSel.Count -eq 1 -and !$chosenSel[0].Conflict -and (Test-CcThreadId $chosenSel[0].ThreadId)) {
        $State.ObservedThreadId = [string]$chosenSel[0].ThreadId
    }
    if ($RequireThreadId) {
        $State.ObservedThreadId=Get-CcObservedSidebarThread $rows.ToArray() $ThreadId
        if (!$State.ObservedThreadId) { return '' }
    }
    $reveal = {
        param($rid)
        if (!$selectedElement -or ($selectedElement.GetRuntimeId() -join '.') -cne $rid -or !$selectedElement.Current.IsOffscreen) { throw 'SELECTION_CHANGED' }
        $scroll = $null
        if (!$selectedElement.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern,[ref]$scroll)) { throw 'NO_SCROLL_PATTERN' }
        $scroll.ScrollIntoView()
    }
    return Resolve-CcSidebarSelection $rows.ToArray() $Title $ThreadId $TitlesById $State $reveal
}

function Test-CcEditorTier2Proven($Snapshot) {
    if ($null -eq $Snapshot) { return $false }
    foreach ($name in @('DeepLinkVerified','TitleUniqueInIndex','LaunchContinuous')) {
        if (!$Snapshot.PSObject.Properties[$name] -or $Snapshot.$name -isnot [bool] -or !$Snapshot.$name) { return $false }
    }
    return ($Snapshot.PSObject.Properties['ThreadId'] -and [string]::IsNullOrWhiteSpace([string]$Snapshot.ThreadId) -and
        $Snapshot.PSObject.Properties['UiThreadState'] -and $Snapshot.UiThreadState -ceq 'NONE' -and
        $Snapshot.PSObject.Properties['SelectionKey'] -and ![string]::IsNullOrWhiteSpace([string]$Snapshot.SelectionKey))
}

function Get-CcEditorBinding($Snapshot) {
    if ($Snapshot.ThreadId) { return 'uuid|' + $Snapshot.ThreadId + '|' + $Snapshot.ComposerId }
    if (Test-CcEditorTier2Proven $Snapshot) {
        return 'launch|' + $Snapshot.SelectionKey + '|' + $Snapshot.ComposerId + '|' + $Snapshot.ThreadTitle
    }
    return ''
}

function Test-CcSendControlCompatible($Snapshot,[string]$ThreadId) {
    if ($null -eq $Snapshot -or $Snapshot.SendButtonCount -gt 1) { return $false }
    if ($Snapshot.SendButtonCount -eq 0) { return $true }
    if (Test-CcEditorTier2Proven $Snapshot) {
        if (!$Snapshot.PSObject.Properties['SendUiThreadState'] -or !$Snapshot.PSObject.Properties['SendThreadId']) { return $false }
        $sTid = [string]$Snapshot.SendThreadId
        if (!$sTid) { return $Snapshot.SendUiThreadState -ceq 'NONE' }
        return ($Snapshot.SendUiThreadState -ceq 'MATCHED' -and $sTid -ieq $ThreadId)
    }
    return ($Snapshot.PSObject.Properties['SendThreadId'] -and
        [string]::Equals([string]$Snapshot.SendThreadId,$ThreadId,[StringComparison]::OrdinalIgnoreCase))
}

function Test-CcSendIdentity($Snapshot,[string]$ThreadId) {
    return ($null -ne $Snapshot -and $Snapshot.SendButtonCount -eq 1 -and
        $Snapshot.SendButtonEnabled -and (Test-CcSendControlCompatible $Snapshot $ThreadId))
}

function Test-CcEditorIdentity($Snapshot,[string]$ThreadId,[string]$Title,[string]$Editor) {
    if ($null -eq $Snapshot -or ($Snapshot.PSObject.Properties['InputChanged'] -and $Snapshot.InputChanged) -or $Snapshot.LockedByOtherApp -or
        $Snapshot.ComposerCount -ne 1 -or !$Snapshot.ComposerEnabled -or $Snapshot.ComposerReadOnly -or
        !(Test-DesktopThreadTitleMatches $Title $Snapshot.ThreadTitle) -or
        !$Snapshot.PSObject.Properties['ComposerId'] -or [string]::IsNullOrWhiteSpace($Snapshot.ComposerId) -or
        !$Snapshot.PSObject.Properties['ThreadId'] -or
        ($Editor -and ![string]::Equals((Get-CcEditorBinding $Snapshot),$Editor,[StringComparison]::Ordinal))) {
        return $false
    }
    $tier1 = $Snapshot.PSObject.Properties['ThreadId'] -and
        [string]::Equals([string]$Snapshot.ThreadId,$ThreadId,[StringComparison]::OrdinalIgnoreCase) -and
        (-not $Snapshot.PSObject.Properties['UiThreadState'] -or [string]$Snapshot.UiThreadState -cne 'CONFLICT')
    if ($tier1) { return $true }
    return (Test-CcEditorTier2Proven $Snapshot)
}

function Get-CcEditorFailureCode($Snapshot) {
    if ($null -ne $Snapshot -and $Snapshot.PSObject.Properties['InputChanged'] -and $Snapshot.InputChanged) { return 'DESKTOP_LAUNCH_OR_INPUT_CHANGED' }
    if ($null -eq $Snapshot -or !$Snapshot.PSObject.Properties['UiThreadState'] -or
        $Snapshot.UiThreadState -cne 'NONE' -or !$Snapshot.PSObject.Properties['DeepLinkVerified'] -or
        !$Snapshot.DeepLinkVerified) { return 'DESKTOP_THREAD_UNPROVEN' }
    if (!$Snapshot.PSObject.Properties['LaunchContinuous'] -or !$Snapshot.LaunchContinuous) {
        return 'DESKTOP_LAUNCH_OR_INPUT_CHANGED'
    }
    if ($Snapshot.PSObject.Properties['IndexAvailable'] -and !$Snapshot.IndexAvailable) { return 'DESKTOP_INDEX_UNAVAILABLE' }
    if (!$Snapshot.PSObject.Properties['TitleUniqueInIndex'] -or !$Snapshot.TitleUniqueInIndex) { return 'DESKTOP_TITLE_AMBIGUOUS' }
    if (!$Snapshot.PSObject.Properties['SelectionKey'] -or !$Snapshot.SelectionKey) { return 'DESKTOP_SIDEBAR_UNPROVEN' }
    return 'DESKTOP_THREAD_UNPROVEN'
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
        if ($null -ne $snap -and $snap.PSObject.Properties['InputChanged'] -and $snap.InputChanged) {
            return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_LAUNCH_OR_INPUT_CHANGED';Detail='User input or ownership changed.'}
        }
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
            $lastReason = Get-CcEditorFailureCode $snap
            $lastDetail = 'Thread identity was not established. No text entered.'
            if ($lastReason -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') { break }
        } elseif (!(Test-CcSendControlCompatible $snap $ExpectedThreadId)) {
            $lastReason = 'DESKTOP_SEND_UNPROVEN'
            $lastDetail = 'Send control has no unique binding to this editor thread.'
        } elseif ([string]$snap.ComposerTextTrimmed -cne '') {
            # Never adopt a user's existing draft, even when it equals the prompt.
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
            RetryBeforeWrite = ($lastReason -cin @('DESKTOP_COMPOSER_NOT_READY','DESKTOP_SIDEBAR_UNPROVEN','DESKTOP_UI_UNAVAILABLE','DESKTOP_INDEX_UNAVAILABLE'))
            InvokedOk  = $false
            ReasonCode = $lastReason
            Detail     = $lastDetail
        }
    }

    $editor = Get-CcEditorBinding $snap
    $expectedPreText = ''
    $fresh = & $SnapshotProvider
    if ((Get-CcEditorFailureCode $fresh) -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') {
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_LAUNCH_OR_INPUT_CHANGED'; Detail='Stopped before writing.' }
    }
    if (!(Test-CcEditorIdentity $fresh $ExpectedThreadId $ExpectedTitle $editor) -or $fresh.ComposerTextTrimmed -cne $expectedPreText -or
        !(Test-CcSendControlCompatible $fresh $ExpectedThreadId)) {
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_STATE_CHANGED'; Detail='Editor changed before injection.' }
    }
    $writeReturned = $false
    $sendAttempted = $false
    try {
        & $SetComposerText $PromptText '' $editor
        $writeReturned = $true
        for ($j = 0; $j -lt $MaxSendReadyChecks; $j++) {
            if ($PollDelayMs -gt 0) { Start-Sleep -Milliseconds ([Math]::Min($PollDelayMs,300)) }
            $post = & $SnapshotProvider
            if ((Get-CcEditorFailureCode $post) -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') { throw 'INPUT_CHANGED' }
            if (!(Test-CcEditorIdentity $post $ExpectedThreadId $ExpectedTitle $editor) -or
                $post.ComposerTextTrimmed -cne $PromptText) { throw 'EDITOR_CHANGED' }
            if ($post.SendButtonCount -eq 1 -and $post.SendButtonEnabled) {
                if (!(Test-CcSendIdentity $post $ExpectedThreadId)) { break }
                $last = & $SnapshotProvider
                if ((Get-CcEditorFailureCode $last) -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') { throw 'INPUT_CHANGED' }
                if (!(Test-CcEditorIdentity $last $ExpectedThreadId $ExpectedTitle $editor) -or
                    $last.ComposerTextTrimmed -cne $PromptText -or !(Test-CcSendIdentity $last $ExpectedThreadId)) { throw 'SEND_CHANGED' }
                $sendAttempted = $true
                & $InvokeSendButton $editor $PromptText
                return [pscustomobject]@{ InvokedOk=$true; ReasonCode='OK'; Detail='Submitted once. Awaiting rollout evidence.' }
            }
        }
        $rollback = & $SnapshotProvider
        if ((Get-CcEditorFailureCode $rollback) -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') { throw 'INPUT_CHANGED' }
        if (!(Test-CcEditorIdentity $rollback $ExpectedThreadId $ExpectedTitle $editor) -or $rollback.ComposerTextTrimmed -cne $PromptText) { throw 'ROLLBACK_UNSAFE' }
        & $SetComposerText '' $PromptText $editor
        $after = & $SnapshotProvider
        if (!(Test-CcEditorIdentity $after $ExpectedThreadId $ExpectedTitle $editor) -or $after.ComposerTextTrimmed -cne '') { throw 'ROLLBACK_UNVERIFIED' }
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_SEND_BUTTON_NOT_READY'; Detail='No send. Rollback verified.' }
    } catch {
        if (!$sendAttempted -and !$writeReturned -and $_.Exception.Message -ceq 'FOCUS_UNAVAILABLE') {
            return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_FOCUS_UNAVAILABLE'; Detail='Focus failed before writing.' }
        }
        if ($_.Exception.Message -ceq 'INPUT_CHANGED') {
            $reason = if ($writeReturned) { 'DESKTOP_INPUT_CHANGED_AFTER_WRITE' } else { 'DESKTOP_LAUNCH_OR_INPUT_CHANGED' }
            return [pscustomobject]@{ InvokedOk=$false; ReasonCode=$reason; Detail='Input changed. Check the draft before retrying.' }
        }
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_SEND_UNCERTAIN'; Detail='State changed or UI failed. Inspect the editor before retrying.' }
    }
}

function Invoke-CodexDesktopUiContinueWithRetry {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc,
        [Parameter(Mandatory = $true)][scriptblock]$RolloutStateProvider,
        [Parameter(Mandatory = $true)][scriptblock]$AttemptSend,
        [int]$MaxAttempts = 5,
        [int]$VerifyWaitSec = 15,
        [int]$FinalVerifyWaitSec = 30,
        [int]$UncertainWaitSec = 3,
        [int]$RetryDelayMs = 1500,
        [int]$PollIntervalMs = 500,
        [AllowNull()][scriptblock]$OnBeforeRetry = $null
    )

    $MaxAttempts = [Math]::Min(5,[Math]::Max(1,$MaxAttempts))
    $lastReason = 'DESKTOP_CONTINUATION_FAILED'
    $lastDetail = 'Continuation was not attempted.'

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        if ($attempt -gt 1) {
            if ($RetryDelayMs -gt 0) { Start-Sleep -Milliseconds $RetryDelayMs }
            if ($null -ne $OnBeforeRetry) {
                try { [void](& $OnBeforeRetry $attempt $lastReason) } catch {
                    return [pscustomobject]@{InvokedOk=$false;Verified=$false;AttemptsUsed=($attempt-1);NewTurnId='';ReasonCode='DESKTOP_RECHECK_FAILED';Detail='Retry preflight unavailable.'}
                }
            }
        }
        # Immediately re-read after any delay. Never call the submission callback on missing evidence.
        $st = $null
        try { $st = & $RolloutStateProvider ([string]$Task.RolloutPath) } catch { $st=$null }
        if ($null -eq $st -or $st.Originator -cne 'Codex Desktop' -or $st.RolloutPath -ine $Task.RolloutPath) {
            return [pscustomobject]@{InvokedOk=$false;Verified=$false;AttemptsUsed=($attempt-1);NewTurnId='';ReasonCode='DESKTOP_RECHECK_FAILED';Detail='Cannot confirm the original rollout.'}
        }
        if ($null -ne $st) {
            $preChk = Test-RolloutShowsNewResumedTurn -PreTask $Task -PostState $st -RestartCompletedAtUtc $RestartCompletedAtUtc
            if ($preChk.Verified) {
                return [pscustomobject]@{
                    InvokedOk    = $false
                    Verified     = $true
                    AttemptsUsed = ($attempt - 1)
                    NewTurnId    = [string]$preChk.NewTurnId
                    ReasonCode   = 'DESKTOP_EXTERNAL_TURN'
                    Detail       = 'External advance before submission.'
                }
            }
            if (!(Test-CcSameOpenTurn $Task $st)) {
                return [pscustomobject]@{
                    InvokedOk    = $false
                    Verified     = $false
                    AttemptsUsed = ($attempt - 1)
                    NewTurnId    = ''
                    ReasonCode   = 'DESKTOP_TURN_CHANGED'
                    Detail       = 'Original unfinished turn changed or closed before retry.'
                }
            }
        }


        $sendRes = $null
        try {
            $sendRes = & $AttemptSend $attempt
        } catch {
            $sendRes = [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_SEND_UNCERTAIN'; Detail='Submission callback threw.' }
        }
        if ($null -eq $sendRes -or !$sendRes.PSObject.Properties['InvokedOk'] -or $sendRes.InvokedOk -isnot [bool]) {
            $sendRes = [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_SEND_UNCERTAIN'; Detail='No reliable response.' }
        }
        $lastReason = if ($sendRes.PSObject.Properties['ReasonCode'] -and [string]$sendRes.ReasonCode -cmatch '^DESKTOP_[A-Z_]{1,60}$') {
            $sendRes.ReasonCode
        } else { 'DESKTOP_SEND_UNCERTAIN' }
        $canRetry = !$sendRes.InvokedOk -and $sendRes.PSObject.Properties['RetryBeforeWrite'] -and
            $sendRes.RetryBeforeWrite -is [bool] -and $sendRes.RetryBeforeWrite -and
            $lastReason -cin @('DESKTOP_COMPOSER_NOT_READY','DESKTOP_SIDEBAR_UNPROVEN','DESKTOP_UI_UNAVAILABLE','DESKTOP_INDEX_UNAVAILABLE')
        if ($canRetry -and $attempt -lt $MaxAttempts) { continue }
        if (!$sendRes.InvokedOk -and $lastReason -cne 'DESKTOP_SEND_UNCERTAIN') {
            return [pscustomobject]@{InvokedOk=$false;Verified=$false;AttemptsUsed=$attempt;NewTurnId='';ReasonCode=$lastReason;Detail='Submission stopped. No automatic resend.'}
        }
        # Once submission may have occurred, spend the remaining time observing only.
        if ($sendRes.InvokedOk) { $lastReason='DESKTOP_SUBMITTED_UNVERIFIED' }
        $waitSec = if ($sendRes.InvokedOk) { [Math]::Max($VerifyWaitSec,$FinalVerifyWaitSec) } else { [Math]::Max($UncertainWaitSec,$FinalVerifyWaitSec) }
        $lastDetail = 'No new turn confirmed. Inspect the original thread. Never resend automatically.'
        $deadline = (Get-Date).AddSeconds($waitSec)
        do {
            try {
                $postSt = & $RolloutStateProvider ([string]$Task.RolloutPath)
                if ($null -eq $postSt -or $postSt.Originator -cne 'Codex Desktop' -or $postSt.RolloutPath -ine $Task.RolloutPath) { throw 'INVALID_POST_STATE' }
                $chk = Test-RolloutShowsNewResumedTurn -PreTask $Task -PostState $postSt -RestartCompletedAtUtc $RestartCompletedAtUtc
                if ($chk.Verified) {
                    return [pscustomobject]@{
                        InvokedOk    = $true
                        Verified     = $true
                        AttemptsUsed = $attempt
                        NewTurnId    = [string]$chk.NewTurnId
                        ReasonCode   = 'OK'
                        Detail       = "Codex Desktop UI natively started new turn $($chk.NewTurnId) on attempt $attempt/$MaxAttempts with zero CLI lock."
                    }
                }
                if ($chk.Detail -like 'Resumed turn ended with error*') {
                    return [pscustomobject]@{
                        InvokedOk    = $false
                        Verified     = $false
                        AttemptsUsed = $attempt
                        NewTurnId    = ''
                        ReasonCode   = 'CONTINUATION_RESUMED_ERROR'
                        Detail       = [string]$chk.Detail
                    }
                }
            } catch {}
            if ((Get-Date) -lt $deadline -and $PollIntervalMs -gt 0) {
                Start-Sleep -Milliseconds $PollIntervalMs
            }
        } while ((Get-Date) -lt $deadline)
        break
    }

    return [pscustomobject]@{
        InvokedOk    = $false
        Verified     = $false
        AttemptsUsed = $attempt
        NewTurnId    = ''
        ReasonCode   = $lastReason
        Detail       = $lastDetail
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
        [StructLayout(LayoutKind.Sequential)] private struct InputInfo { public uint Size; public uint Tick; }
        [StructLayout(LayoutKind.Sequential)] private struct NativePoint { public int X; public int Y; }
        [DllImport("user32.dll")] private static extern bool GetLastInputInfo(ref InputInfo info);
        [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] private static extern bool GetCursorPos(out NativePoint pt);
        [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(NativePoint pt);
        public static long ReadInputStamp() {
            var info = new InputInfo { Size = (uint)Marshal.SizeOf(typeof(InputInfo)) };
            return GetLastInputInfo(ref info) ? (long)info.Tick : -1L;
        }
        public static int GetForegroundPid() {
            IntPtr h = GetForegroundWindow();
            if (h == IntPtr.Zero) return 0;
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            return (int)pid;
        }
        public static int GetCursorWindowPid() {
            NativePoint pt;
            if (!GetCursorPos(out pt)) return 0;
            IntPtr h = WindowFromPoint(pt);
            if (h == IntPtr.Zero) return 0;
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            return (int)pid;
        }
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

function Get-CcDesktopInputSample {
    # Capture owners with the input clock. No text, window titles or key values.
    try {
        if (-not ('CcCodexDesktopUi.Win32' -as [type])) { Ensure-CodexDesktopUiWin32Helper }
        $tick = [CcCodexDesktopUi.Win32]::ReadInputStamp()
        $fg = [CcCodexDesktopUi.Win32]::GetForegroundPid()
        $cursor = [CcCodexDesktopUi.Win32]::GetCursorWindowPid()
        if ($tick -ge 0 -and $tick -eq [CcCodexDesktopUi.Win32]::ReadInputStamp()) {
            return [pscustomobject]@{InputTick=$tick; ForegroundPid=$fg; CursorPid=$cursor}
        }
    } catch {}
    return [pscustomobject]@{InputTick=-1L; ForegroundPid=0; CursorPid=0}
}

function Get-CcBatchState($Launch,$Initial,[int]$RootPid,[datetime]$Created,[IntPtr]$Root,[IntPtr]$Render,[bool]$Subsequent) {
    if ($null -ne $Launch -and ($Launch.RootPid -ne $RootPid -or $Launch.CreatedUtc -ne $Created)) { throw 'DESKTOP_IDENTITY_CHANGED' }
    $hasShared=$null -ne $Launch -and $Launch.PSObject.Properties['BatchGuard'] -and $Launch.BatchGuard -is [hashtable]
    if ($Subsequent) {
        if (!$hasShared -or !$Launch.BatchGuard.ContainsKey('State')) { throw 'DESKTOP_BATCH_CONTEXT_MISSING' }
        $s=$Launch.BatchGuard.State
        if ($s.RootPid -ne $RootPid -or $s.RootCreated -ne $Created -or $s.RootHwnd -ne $Root -or
            $s.RenderHwnd -ne $Render -or $s.ScopedInputTick -ne $s.BaselineInputTick -or $s.Sidebar.Changed) {
            throw 'DESKTOP_BATCH_CONTEXT_CHANGED'
        }
        return $s
    }
    if ($hasShared -and $Launch.BatchGuard.ContainsKey('State')) { throw 'DESKTOP_BATCH_ALREADY_STARTED' }
    $tick=[long]$Initial.InputTick
    $s=@{RootPid=$RootPid;RootCreated=$Created;RootHwnd=$Root;RenderHwnd=$Render
        BaselineInputTick=$tick;LastRawInputTick=$tick;ScopedInputTick=$tick
        LastForeground=[int]$Initial.ForegroundPid;LastCursor=[int]$Initial.CursorPid
        Sidebar=@{PinnedRow='';RevealTried=$false;Changed=$false;CanReveal=$true}
        DeepLinkVerified=$false;LastEditEl=$null;LastSendBtnEl=$null
        LastVerifiedTitle='';LastSelectionKey=''
        PriorTitles=[Collections.Generic.List[string]]::new()
        PriorSelectionKeys=[Collections.Generic.List[string]]::new()}
    if ($hasShared) { $Launch.BatchGuard.State=$s }
    return $s
}

function Test-CcNavigationWindow([bool]$Completed,[datetime]$RequestUtc,[datetime]$NowUtc) {
    return ($Completed -and $NowUtc -ge $RequestUtc -and ($NowUtc-$RequestUtc).TotalSeconds -le 30)
}

function Invoke-LiveCodexDesktopUiResume {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [Parameter(Mandatory = $true)][string]$PromptText,
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc,
        [int]$VerifyStartTimeoutSec = 30,
        [int]$MaxContinueAttempts = 5,
        [switch]$RestoreWindowIfMinimized,
        [AllowNull()]$DesktopLaunch = $null,
        [switch]$NavigateWithinWindow
    )

    Ensure-CodexDesktopUiWin32Helper
    # A caller with no launch context may still prove the editor by UUID.
    # Never reset a supplied baseline to the current clock after waiting for UIA.
    $initial = if ($null -ne $DesktopLaunch) { $DesktopLaunch } else { Get-CcDesktopInputSample }
    if (!$initial.PSObject.Properties['InputTick'] -or $null -eq $initial.InputTick -or
        [long]$initial.InputTick -lt 0) {
        return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_LAUNCH_OR_INPUT_CHANGED'; Detail='Input baseline unavailable.' }
    }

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
                    if ($RestoreWindowIfMinimized -and !$NavigateWithinWindow) {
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
                    $rootCreated = ([datetime]$roots[0].CreationDate).ToUniversalTime()
                    break
                }
            }
        }
        Start-Sleep -Milliseconds 500
    }

    if ($renderHwnd -eq [IntPtr]::Zero) {
        return [pscustomobject]@{ InvokedOk = $false; Detail = 'DESKTOP_UI_UNAVAILABLE:Could not locate unique OpenAI.Codex Chrome_RenderWidgetHostHWND within 25s.' }
    }

    # 2. Wake Chromium UIA tree (Step 10C launches Desktop onto codex://threads/<tid1>;
    #    subsequent multi-task threads navigate inside that verified single root window).
    [CcCodexDesktopUi.Win32]::WakeChromiumAccessibility($renderHwnd)
    $threadId = [string]$Task.ThreadId

    $codexHome = Join-Path $env:USERPROFILE '.codex'
    $expectedTitle = Get-CodexThreadNameFromIndex -CodexHome $codexHome -ThreadId $threadId
    if (!(Test-CcThreadId $threadId) -or !$expectedTitle) { return [pscustomobject]@{ InvokedOk=$false; Detail='DESKTOP_THREAD_UNKNOWN' } }

    $zhLockBanner  = -join @([char]0x5DF2, [char]0x5728, [char]0x53E6, [char]0x4E00, [char]0x4E2A, [char]0x5E94, [char]0x7528, [char]0x4E2D, [char]0x6253, [char]0x5F00)
    $zhSendBtn     = -join @([char]0x53D1, [char]0x9001)
    $zhChatToolbar = -join @([char]0x804A, [char]0x5929, [char]0x5DE5, [char]0x5177, [char]0x680F)

    try { $stateBox=Get-CcBatchState $DesktopLaunch $initial $rPid $rootCreated $rootHwnd $renderHwnd ([bool]$NavigateWithinWindow) }
    catch { return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_IDENTITY_CHANGED';Detail='Lost batch identity.'} }
    $readScopedInput = {
        return Update-CcInputGuard -State $stateBox -Sample (Get-CcDesktopInputSample)
    }
    $inWindowNavDispatched = $false
    $navCompleted=$false
    $navRequested=[datetime]::MinValue
    if ($NavigateWithinWindow) {
        if ($null -eq $DesktopLaunch -or [int]$DesktopLaunch.RootPid -ne $rPid -or [datetime]$DesktopLaunch.CreatedUtc -ne $rootCreated) {
            return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_IDENTITY_CHANGED'; Detail='Root desktop identity changed before multi-task navigation.' }
        }
        $aliasPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\chatgpt-desktop.exe'
        if (-not (Test-Path -LiteralPath $aliasPath -PathType Leaf)) {
            return [pscustomobject]@{ InvokedOk=$false; ReasonCode='DESKTOP_UI_UNAVAILABLE'; Detail='chatgpt-desktop.exe alias unavailable for multi-task navigation.' }
        }
        # No navigation after a change of window, input, original turn or prior draft.
        if (!(Test-CcSameOpenTurn $Task (Get-CodexRolloutLifecycleState $Task.RolloutPath)) -or
            (Test-CcLiveCliConflict @($Task)) -or
            !(Test-CcRootCmdMatchesThreadDeepLink $rootCmdLine $DesktopLaunch.ThreadId)) {
            return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_RECHECK_FAILED';Detail='Navigation preflight failed.'}
        }
        $prevTitle = [string]$stateBox.LastVerifiedTitle
        $prevSelKey = [string]$stateBox.LastSelectionKey
        if ([string]::IsNullOrWhiteSpace($prevTitle) -or [string]::IsNullOrWhiteSpace($prevSelKey)) {
            return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_BATCH_CONTEXT_MISSING';Detail='Prior task identity missing before navigation.'}
        }
        foreach ($seenT in $stateBox.PriorTitles) {
            if ((Test-DesktopThreadTitleMatches -ExpectedTitle $seenT -ActualTitle $expectedTitle) -or
                (Test-DesktopThreadTitleMatches -ExpectedTitle $expectedTitle -ActualTitle $seenT)) {
                return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_TITLE_AMBIGUOUS';Detail='Multi-task batch target title collides with an earlier task in this batch.'}
            }
        }
        $prevDraftCleared = $false
        try {
            $prev=$stateBox.LastEditEl
            if ($null -ne $prev -and (-not $prev.Current.IsOffscreen)) {
                $vpPrev=$prev.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                if (([string]$vpPrev.Current.Value).TrimEnd([char]13,[char]10) -ceq '') { $prevDraftCleared = $true }
            }
        } catch {}
        if (-not $prevDraftCleared) {
            try {
                [CcCodexDesktopUi.Win32]::WakeChromiumAccessibility($renderHwnd)
                $liveRoot = [System.Windows.Automation.AutomationElement]::FromHandle($renderHwnd)
                if ($null -ne $liveRoot) {
                    $liveEdits = $liveRoot.FindAll([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)))
                    $pmList = [Collections.Generic.List[object]]::new()
                    for ($ei = 0; $ei -lt $liveEdits.Count; $ei++) {
                        $ce = $liveEdits.Item($ei)
                        if ([string]$ce.Current.ClassName -match '\bProseMirror\b') { $pmList.Add($ce) }
                    }
                    if ($pmList.Count -eq 1 -and (-not $pmList[0].Current.IsOffscreen)) {
                        $vpLive = $pmList[0].GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                        if (([string]$vpLive.Current.Value).TrimEnd([char]13,[char]10) -ceq '') { $prevDraftCleared = $true }
                    }
                }
            } catch { $prevDraftCleared = $false }
        }
        if (-not $prevDraftCleared) { return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_DRAFT_UNPROVEN';Detail='Original composer did not clear.'} }
        if ((& $readScopedInput) -ne $stateBox.BaselineInputTick) {
            return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_LAUNCH_OR_INPUT_CHANGED';Detail='Input changed before navigation.'}
        }
        $stateBox.Sidebar=@{PinnedRow='';RevealTried=$false;Changed=$false;CanReveal=$false}
        $stateBox.LastEditEl=$null
        $stateBox.LastSendBtnEl=$null
        $navRequested=[datetime]::UtcNow
        Start-Process -FilePath $aliasPath -ArgumentList @('--single-argument', ('codex://threads/' + $threadId)) -ErrorAction Stop
        $inWindowNavDispatched = $true
        $navClock=[Diagnostics.Stopwatch]::StartNew()
        while ($navClock.Elapsed.TotalSeconds -lt 10) {
            Start-Sleep -Milliseconds 500
            $curWins = [CcCodexDesktopUi.Win32]::GetTopChromeWindowsForPid($rPid).ToArray()
            if ($curWins.Length -ne 1 -or $curWins[0] -ne $rootHwnd -or [CcCodexDesktopUi.Win32]::IsIconic($rootHwnd) -or
                [CcCodexDesktopUi.Win32]::FindRenderWidgetHwnd($rootHwnd) -ne $renderHwnd) {
                return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_IDENTITY_CHANGED';Detail='Window changed during navigation.'}
            }
            if ((& $readScopedInput) -ne $stateBox.BaselineInputTick) {
                return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_LAUNCH_OR_INPUT_CHANGED';Detail='Input during navigation.'}
            }
            [CcCodexDesktopUi.Win32]::WakeChromiumAccessibility($renderHwnd)
            $navEl = [System.Windows.Automation.AutomationElement]::FromHandle($renderHwnd)
            if ($null -ne $navEl) {
                $navTb = $navEl.FindFirst([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $zhChatToolbar)))
                if ($null -eq $navTb) {
                    $navTb = $navEl.FindFirst([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ToolBar)))
                }
                if ($null -ne $navTb) {
                    $navBtn = $navTb.FindFirst([System.Windows.Automation.TreeScope]::Children, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)))
                    if ($null -ne $navBtn) {
                        $navBtnName = [string]$navBtn.Current.Name
                        if ((Test-DesktopThreadTitleMatches -ExpectedTitle $expectedTitle -ActualTitle $navBtnName) -and
                            !(Test-DesktopThreadTitleMatches -ExpectedTitle $stateBox.LastVerifiedTitle -ActualTitle $navBtnName)) {
                            $navCompleted=$navClock.Elapsed.TotalSeconds -lt 10
                            break
                        }
                    }
                }
            }
        }
        if (!$navCompleted) {
            return [pscustomobject]@{InvokedOk=$false;ReasonCode='DESKTOP_NAVIGATION_TIMEOUT';Detail='Navigation not confirmed. Batch stopped.'}
        }
    }

    $stateBox.DeepLinkVerified = !$NavigateWithinWindow -and
        (Test-CcEffectiveThreadNavVerified -RootCommandLine $rootCmdLine -ThreadId $threadId -DesktopLaunch $DesktopLaunch)

    $titleUniqueFn = Get-Command Test-CodexThreadTitleUniqueInIndex -CommandType Function
    $checkSendCompat = Get-Command Test-CcSendControlCompatible -CommandType Function


    $snapshotProvider = {
        try {
            if ($NavigateWithinWindow -and !(Test-CcNavigationWindow $navCompleted $navRequested ([datetime]::UtcNow))) {
                return [pscustomobject]@{ InputChanged=$true }
            }
            $rHwnd = [IntPtr]$stateBox.RenderHwnd
            $currentWindows = [CcCodexDesktopUi.Win32]::GetTopChromeWindowsForPid([int]$stateBox.RootPid).ToArray()
            if ($currentWindows.Length -ne 1 -or $currentWindows[0] -ne $rootHwnd -or
                [CcCodexDesktopUi.Win32]::FindRenderWidgetHwnd($rootHwnd) -ne $rHwnd -or
                [CcCodexDesktopUi.Win32]::IsIconic($rootHwnd)) { return $null }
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
            $titleUnique = $false
            $launchStable = $false
            $selectionKey = ''
            $indexAvailable = $false
            $inputSample = & $readScopedInput
            $inputChanged = $inputSample -lt 0 -or $inputSample -ne $stateBox.BaselineInputTick
            $deepLinkVerified=[bool]$stateBox.DeepLinkVerified
            if (!$inputChanged -and $uiThreadState -ceq 'NONE' -and ($deepLinkVerified -or $NavigateWithinWindow) -and $uiTitle) {
                $launchTid=if ($NavigateWithinWindow) { $DesktopLaunch.ThreadId } else { $threadId }
                $launchMaxAge=if ($NavigateWithinWindow) { 600 } else { 120 }
                $launchStable = Test-CcLaunchContinuity $DesktopLaunch $launchTid $stateBox.RootPid $stateBox.RootCreated $inputSample ([datetime]::UtcNow) -MaxAgeSec $launchMaxAge
                if ($launchStable) {
                    $titlesNow = Get-CodexSessionIndexLatestTitles -CodexHome $codexHome
                    $indexAvailable = ($null -ne $titlesNow -and $titlesNow.ContainsKey($threadId))
                    $titleUnique = $indexAvailable -and (& $titleUniqueFn -ThreadId $threadId -ExpectedTitle $expectedTitle -ActualUiTitle $uiTitle -TitlesById $titlesNow) -and
                        [string]::Equals($expectedTitle,[string]$titlesNow[$threadId],[StringComparison]::Ordinal)
                    if ($titleUnique) {
                        $stateBox.Sidebar.CanReveal = !$isLocked -and $compCount -eq 1 -and $compText -ceq '' -and $compEnabled -and !$compReadOnly
                        $selected = Get-CcActiveSidebarKey $rootEl $expectedTitle $threadId $titlesNow $stateBox.Sidebar
                        if ($selected) {
                            $candSelKey = "$($stateBox.RootPid)|$rHwnd|$selected"
                            if ($NavigateWithinWindow) {
                                $allowShift = ($stateBox.PriorSelectionKeys -notcontains $candSelKey)
                                # Prefer any UIA UUID if exposed; otherwise require strict index uniqueness + distinct toolbar title & distinct sidebar SelectionKey.
                                $deepLinkVerified = Test-CcEffectiveThreadNavVerified $rootCmdLine $threadId $DesktopLaunch `
                                    -NavigateWithinWindow -InWindowNavDispatched:$inWindowNavDispatched -ObservedThreadId $stateBox.Sidebar.ObservedThreadId -NavigationCompleted:$navCompleted `
                                    -AllowTitleAndSelectionShift:$allowShift `
                                    -PreviousTitle $stateBox.LastVerifiedTitle -CurrentTitle $expectedTitle `
                                    -PreviousSelectionKey $stateBox.LastSelectionKey -CurrentSelectionKey $candSelKey `
                                    -TitleUniqueInIndex:$titleUnique
                                if ($deepLinkVerified) { $selectionKey = $candSelKey }
                            } else {
                                $selectionKey = $candSelKey
                            }
                        }
                    }
                    if ((& $readScopedInput) -ne $inputSample) { $launchStable=$false; $inputChanged=$true }
                }
            }

            return [pscustomobject]@{
                InputChanged        = [bool]$inputChanged
                ComposerId          = $editorRid
                ThreadId            = $verifiedTid
                UiThreadState       = $uiThreadState
                DeepLinkVerified    = [bool]$deepLinkVerified
                IndexAvailable      = $indexAvailable
                TitleUniqueInIndex  = [bool]$titleUnique
                SelectionKey        = $selectionKey
                LaunchContinuous    = [bool]$launchStable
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
        if ((Get-CcEditorFailureCode $check) -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') { throw 'INPUT_CHANGED' }
        if (!(& $checkIdentity $check $threadId $expectedTitle $editor) -or $check.ComposerTextTrimmed -cne $previous) { throw 'EDITOR_CHANGED' }
        $ed = $stateBox.LastEditEl
        # Focusing can navigate or replace the editor. Re-read identity and draft afterwards.
        $focusFailed = $false
        try { $ed.SetFocus() } catch { $focusFailed = $true }
        Start-Sleep -Milliseconds 150
        $check = & $snapshotProvider
        if ((Get-CcEditorFailureCode $check) -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') { throw 'INPUT_CHANGED' }
        if (!(& $checkIdentity $check $threadId $expectedTitle $editor) -or
            $check.ComposerTextTrimmed -cne $previous) { throw 'EDITOR_CHANGED' }
        if ($txt -and !(& $checkSendCompat $check $threadId)) { throw 'SEND_IDENTITY_CHANGED' }
        $ed = $stateBox.LastEditEl
        if ($focusFailed -and !$ed.Current.HasKeyboardFocus) { throw 'FOCUS_UNAVAILABLE' }
        $vp = $ed.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $curAfterFocus = ([string]$vp.Current.Value).TrimEnd([char]13,[char]10)
        if ($vp.Current.IsReadOnly -or $curAfterFocus -cne $previous) { throw 'DRAFT_CHANGED' }
        if ((& $readScopedInput) -ne $stateBox.BaselineInputTick) { throw 'INPUT_CHANGED' }
        $vp.SetValue($txt)
    }

    $invokeSend = {
        param([string]$editor,[string]$text)
        if (!(Test-CcSameOpenTurn $Task (Get-CodexRolloutLifecycleState $Task.RolloutPath))) { throw 'TURN_CHANGED' }
        $check = & $snapshotProvider
        if ((Get-CcEditorFailureCode $check) -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') { throw 'INPUT_CHANGED' }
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
        if (!$check.ThreadId) {
            $final = & $snapshotProvider
            if ((Get-CcEditorFailureCode $final) -ceq 'DESKTOP_LAUNCH_OR_INPUT_CHANGED') { throw 'INPUT_CHANGED' }
            if (!(& $checkIdentity $final $threadId $expectedTitle $editor) -or
                !(Test-CcSendIdentity $final $threadId) -or $final.ComposerTextTrimmed -cne $text -or
                ($stateBox.LastSendBtnEl.GetRuntimeId() -join '.') -cne ($sb.GetRuntimeId() -join '.')) { throw 'SEND_IDENTITY_CHANGED' }
        }
        $vp = $stateBox.LastEditEl.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        if ($vp.Current.IsReadOnly -or ([string]$vp.Current.Value).TrimEnd([char]13,[char]10) -cne $text -or
            !$sb.Current.IsEnabled -or $sb.Current.IsOffscreen) { throw 'DRAFT_OR_SEND_CHANGED' }
        if ((& $readScopedInput) -ne $stateBox.BaselineInputTick) { throw 'INPUT_CHANGED' }
        if ($NavigateWithinWindow -and !(Test-CcNavigationWindow $navCompleted $navRequested ([datetime]::UtcNow))) { throw 'NAVIGATION_EXPIRED' }
        $ip.Invoke()
        $stateBox.LastVerifiedTitle = $expectedTitle
        if ($stateBox.PriorTitles -notcontains $expectedTitle) {
            [void]$stateBox.PriorTitles.Add($expectedTitle)
        }
        $sentSelKey = if ($check.PSObject.Properties['SelectionKey'] -and $check.SelectionKey) { [string]$check.SelectionKey } else { '' }
        if ($sentSelKey) {
            $stateBox.LastSelectionKey = $sentSelKey
            if ($stateBox.PriorSelectionKeys -notcontains $sentSelKey) {
                [void]$stateBox.PriorSelectionKeys.Add($sentSelKey)
            }
        }
    }

    # Give codex://threads/<id> a short initial moment to begin navigating before first poll
    Start-Sleep -Milliseconds 700
    $rolloutFn = Get-Command Get-CodexRolloutLifecycleState -CommandType Function
    $retryRes = Invoke-CodexDesktopUiContinueWithRetry `
        -Task $Task `
        -RestartCompletedAtUtc $RestartCompletedAtUtc `
        -MaxAttempts $MaxContinueAttempts `
        -VerifyWaitSec 15 `
        -FinalVerifyWaitSec $VerifyStartTimeoutSec `
        -UncertainWaitSec 3 `
        -RetryDelayMs 1500 `
        -PollIntervalMs 500 `
        -RolloutStateProvider ({ param($p) & $rolloutFn -FilePath $p }.GetNewClosure()) `
        -OnBeforeRetry {
            param([int]$att, [string]$lastRc)
            if ($stateBox.Sidebar.Changed) { throw 'SELECTION_CHANGED' }
            if ((& $readScopedInput) -ne $stateBox.BaselineInputTick) { throw 'INPUT_CHANGED' }
            [CcCodexDesktopUi.Win32]::WakeChromiumAccessibility([IntPtr]$stateBox.RenderHwnd)
        } `
        -AttemptSend {
            param([int]$att)
            return Invoke-CodexDesktopUiSendCore `
                -PromptText $PromptText `
                -ExpectedThreadId $threadId `
                -ExpectedTitle $expectedTitle `
                -SnapshotProvider $snapshotProvider `
                -SetComposerText $setComposer `
                -InvokeSendButton $invokeSend `
                -MaxReadyChecks 16 `
                -MaxSendReadyChecks 10 `
                -PollDelayMs 500
        }

    return [pscustomobject]@{
        InvokedOk    = [bool]$retryRes.InvokedOk
        NewTurnId    = if ($retryRes.PSObject.Properties['NewTurnId']) { [string]$retryRes.NewTurnId } else { '' }
        ReasonCode   = [string]$retryRes.ReasonCode
        AttemptsUsed = [int]$retryRes.AttemptsUsed
        Detail       = "$($retryRes.ReasonCode):$($retryRes.Detail)"
    }
}

function Format-Win32CommandLineArg {
    param([AllowEmptyString()][string]$Arg)
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $ch = $Arg[$i]
        if ($ch -eq '\') {
            $bs++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\', ($bs * 2) + 1)
            [void]$sb.Append('"')
            $bs = 0
        } else {
            if ($bs -gt 0) { [void]$sb.Append('\', $bs); $bs = 0 }
            [void]$sb.Append($ch)
        }
    }
    if ($bs -gt 0) { [void]$sb.Append('\', $bs * 2) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Build-CcCliSpec {
    param([string]$CodexExe,$Task,[string]$PromptText,[switch]$InteractiveCli)
    if (!(Test-CcExecContext $Task)) { throw 'UNVERIFIED_CONTEXT' }
    if ($CodexExe -notmatch '^[a-zA-Z]:\\' -or $CodexExe -match '[\0\r\n"]' -or
        [IO.Path]::GetFileName($CodexExe) -ine 'codex.exe') { throw 'INVALID_CODEX_EXE' }
    if ([string]::IsNullOrWhiteSpace($PromptText) -or $PromptText -match '[\0\r\n]' -or $PromptText.StartsWith('-')) {
        throw 'INVALID_PROMPT_TEXT'
    }
    # Both modes are capped at read-only with no automatic permission escalation.
    # The unattended prompt is supplied on stdin only. No shell or terminal broker.
    $flags = '-a never -s read-only '
    $arguments = if ($InteractiveCli) {
        $flags + 'resume --no-daemon ' + $Task.ThreadId + ' ' + (Format-Win32CommandLineArg $PromptText)
    } else {
        $flags + 'exec resume --skip-git-repo-check ' + $Task.ThreadId + ' -'
    }
    return [pscustomobject]@{
        FilePath=$CodexExe; WorkingDirectory=[string]$Task.Cwd; Arguments=$arguments
        Interactive=[bool]$InteractiveCli; RedirectInput=(!$InteractiveCli)
    }
}

function Wait-CcReadOnlyCli {
    param($Task,[datetime]$StartedUtc,[scriptblock]$ReadRollout,[scriptblock]$WaitExit,
          [scriptblock]$ReadExitCode,[hashtable]$Writer,[int]$TimeoutSec=180,[int]$PollMs=500)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $bound = ''
    $mismatch = $false
    $exitKnown = $false
    $reason = 'CLI_WRITER_UNRELEASED'
    $completed = $false
    do {
        $leftMs = [long]$TimeoutSec * 1000 - $timer.ElapsedMilliseconds
        $slice = [int][Math]::Max(0L,[Math]::Min([long]$PollMs,$leftMs))
        $exited = & $WaitExit $slice
        if ($exited -isnot [bool]) { break }
        if ($exited) {
            $Writer.Pending = $false
            $exitKnown = $true
            $code = & $ReadExitCode
            if ($code -isnot [int] -or $code -ne 0) { $reason='CLI_EXIT_FAILED'; break }
            $reason='CLI_COMPLETION_UNVERIFIED'
        }
        $st = $null
        try { $st = & $ReadRollout $Task.RolloutPath } catch { $st=$null }
        if ($null -ne $st) {
            $proof = Test-RolloutShowsNewResumedTurn $Task $st $StartedUtc
            if ($proof.NewTurnId) {
                if (!$bound) { $bound=[string]$proof.NewTurnId }
                if ($bound -cne $proof.NewTurnId -or !$proof.Verified) { $mismatch=$true }
            }
            if ($st.ThreadId -cne $Task.ThreadId -or $st.Originator -cne 'Codex Desktop' -or
                $st.RolloutPath -ine $Task.RolloutPath) { $mismatch=$true }
            if ($exited -and $proof.Verified -and $proof.Completed -and $bound -and
                $st.LastStartedTurnId -ceq $bound -and $st.LastCompletedTurnId -ceq $bound -and
                $st.LastStartedTsUtc -ge $StartedUtc -and $st.LastCompletedTsUtc -ge $st.LastStartedTsUtc) {
                $completed=$true
            }
        }
        if ($exited) { break }
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSec)
    if ($exitKnown -and $mismatch) { $reason='CLI_TURN_CHANGED' }
    $ok = $exitKnown -and $completed -and !$mismatch
    if ($ok) { $reason='OK' }
    return [pscustomobject]@{InvokedOk=$ok; NewTurnId=$bound; WriterReleased=$exitKnown
        ReasonCode=$reason; Detail=$reason}
}


function Wait-CodexInteractiveCliTurnStart {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc,
        [Parameter(Mandatory = $true)][scriptblock]$RolloutStateProvider,
        [AllowNull()][scriptblock]$ProcessExitChecker = $null,
        [int]$TimeoutSec = 45,
        [int]$PollIntervalMs = 500
    )
    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $TimeoutSec))
    do {
        $st = $null
        try { $st = & $RolloutStateProvider ([string]$Task.RolloutPath) } catch { $st = $null }
        if ($null -ne $st -and $st.Originator -ceq 'Codex Desktop' -and $st.RolloutPath -ieq $Task.RolloutPath) {
            $chk = Test-RolloutShowsNewResumedTurn -PreTask $Task -PostState $st -RestartCompletedAtUtc $RestartCompletedAtUtc
            if ($chk.Verified) {
                return [pscustomobject]@{
                    InvokedOk  = $true
                    Verified   = $true
                    NewTurnId  = [string]$chk.NewTurnId
                    ReasonCode = 'OK'
                    Detail     = 'CLI_DIALOG_RESUMED_VERIFIED'
                }
            }
            if ($chk.Detail -like 'Resumed turn ended with error*') {
                return [pscustomobject]@{
                    InvokedOk  = $false
                    Verified   = $false
                    NewTurnId  = ''
                    ReasonCode = 'CLI_DIALOG_TURN_ERROR'
                    Detail     = [string]$chk.Detail
                }
            }
        }
        $exitedEarly = $false
        if ($null -ne $ProcessExitChecker) {
            try { $exitedEarly = [bool](& $ProcessExitChecker) } catch { $exitedEarly = $false }
        }
        if ($exitedEarly) {
            $finalSt = $null
            try { $finalSt = & $RolloutStateProvider ([string]$Task.RolloutPath) } catch { $finalSt = $null }
            if ($null -ne $finalSt -and $finalSt.Originator -ceq 'Codex Desktop' -and $finalSt.RolloutPath -ieq $Task.RolloutPath) {
                $fchk = Test-RolloutShowsNewResumedTurn -PreTask $Task -PostState $finalSt -RestartCompletedAtUtc $RestartCompletedAtUtc
                if ($fchk.Verified) {
                    return [pscustomobject]@{
                        InvokedOk  = $true
                        Verified   = $true
                        NewTurnId  = [string]$fchk.NewTurnId
                        ReasonCode = 'OK'
                        Detail     = 'CLI_DIALOG_RESUMED_VERIFIED'
                    }
                }
            }
            return [pscustomobject]@{
                InvokedOk  = $false
                Verified   = $false
                NewTurnId  = ''
                ReasonCode = 'CLI_DIALOG_EXITED_EARLY'
                Detail     = 'Interactive CLI exited before a new turn was recorded.'
            }
        }
        if ((Get-Date) -lt $deadline -and $PollIntervalMs -gt 0) {
            Start-Sleep -Milliseconds $PollIntervalMs
        }
    } while ((Get-Date) -lt $deadline)
    return [pscustomobject]@{
        InvokedOk  = $false
        Verified   = $false
        NewTurnId  = ''
        ReasonCode = 'CLI_DIALOG_START_UNVERIFIED'
        Detail     = 'Timed out waiting for interactive CLI to record a new turn in rollout.'
    }
}


function Invoke-LiveCodexResumeExecutor {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][string]$PromptText,
        [Parameter(Mandatory = $true)][datetime]$RestartCompletedAtUtc,
        [switch]$WaitForCompletion,
        [int]$VerifyStartTimeoutSec = 30,
        [int]$MaxContinueAttempts = 5,
        [switch]$RestoreWindowIfMinimized,
        [AllowNull()]$DesktopLaunch = $null,
        [switch]$NavigateWithinWindow,
        [switch]$HeadlessExecOnly,
        [switch]$InteractiveCli,
        [AllowNull()][hashtable]$WriterState = $null
    )

    if (!(Test-CcThreadId $Task.ThreadId)) { throw 'INVALID_THREAD_ID' }
    if ($Mode -ceq 'DesktopUiResume') {
        return Invoke-LiveCodexDesktopUiResume `
            -Task $Task `
            -PromptText $PromptText `
            -RestartCompletedAtUtc $RestartCompletedAtUtc `
            -VerifyStartTimeoutSec $VerifyStartTimeoutSec `
            -MaxContinueAttempts $MaxContinueAttempts `
            -RestoreWindowIfMinimized:$RestoreWindowIfMinimized `
            -DesktopLaunch $DesktopLaunch `
            -NavigateWithinWindow:$NavigateWithinWindow
    }

    if ($Mode -cne 'ExecResume') { throw 'UNSUPPORTED_LIVE_MODE' }
    if (!(Test-CcExecContext $Task)) { throw 'UNVERIFIED_CONTEXT' }
    $codexExe = Get-OpenAICodexCliExecutable
    # The original Desktop must still be absent after the final rollout scan.

    if ($InteractiveCli -and $HeadlessExecOnly) { throw 'INCOMPATIBLE_CLI_MODES' }
    $spec = Build-CcCliSpec -CodexExe $codexExe -Task $Task -PromptText $PromptText -InteractiveCli:$InteractiveCli
    if (!(Test-CcSameOpenTurn $Task (Get-CodexRolloutLifecycleState $Task.RolloutPath))) { throw 'TURN_CHANGED' }
    if (Test-CcLiveCliConflict @($Task)) { throw 'CLI_DIALOG_CONFLICT_ACTIVE' }
    if (@(Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe'" -Property ProcessId -ErrorAction Stop).Count) {
        throw 'DESKTOP_STILL_RUNNING'
    }
    $launchFloor=[datetime]::UtcNow
    if ($RestartCompletedAtUtc -gt $launchFloor) { throw 'CLI_CLOCK_CHANGED' }

    if ($InteractiveCli) {
        # Explicit standalone action only. The console host owns its own focus.
        # Never search unrelated windows, send keystrokes or activate a title match.
        $proc = Start-Process -FilePath $spec.FilePath -ArgumentList $spec.Arguments -WorkingDirectory $spec.WorkingDirectory -WindowStyle Normal -PassThru -ErrorAction Stop
        if ($null -eq $proc) { throw 'CLI_DIALOG_START_UNVERIFIED' }
        try {
            Save-CcCliOwner $proc $Task.ThreadId 'INTERACTIVE_RESUME' (Join-Path $PSScriptRoot 'cc-codex-cli.owner')
            $waitRes = Wait-CodexInteractiveCliTurnStart -Task $Task -RestartCompletedAtUtc $launchFloor `
                -RolloutStateProvider { param($p) Get-CodexRolloutLifecycleState -FilePath $p } `
                -ProcessExitChecker { $proc.HasExited } -TimeoutSec ([Math]::Max(45,$VerifyStartTimeoutSec)) -PollIntervalMs 500
            return [pscustomobject]@{InvokedOk=[bool]$waitRes.InvokedOk; NewTurnId=$waitRes.NewTurnId
                ReasonCode=$waitRes.ReasonCode; Detail=$waitRes.ReasonCode; CliProcessId=[int]$proc.Id}
        } finally { $proc.Dispose() }
    }

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $spec.FilePath
    $psi.WorkingDirectory = $spec.WorkingDirectory
    $psi.Arguments = $spec.Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $child = [Diagnostics.Process]::new()
    $child.StartInfo = $psi
    if ($null -eq $WriterState) { $WriterState = @{Pending=$false} }
    $started = $false
    try {
        $WriterState.Pending=$true
        if (!$child.Start()) { $WriterState.Pending=$false; throw 'EXEC_START_FAILED' }
        $started=$true
        Save-CcCliOwner $child $Task.ThreadId 'EXEC_RESUME' (Join-Path $PSScriptRoot 'cc-codex-cli.owner')
        # Discard both streams asynchronously without retaining CLI output.
        $stdout = $child.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
        $stderr = $child.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        $bytes = [Text.Encoding]::UTF8.GetBytes($PromptText)
        $stdin = $child.StandardInput.BaseStream
        try { $stdin.Write($bytes,0,$bytes.Length) } finally { $stdin.Close() }
        $timeout = if ($WaitForCompletion) { 900 } else { 180 }
        return Wait-CcReadOnlyCli -Task $Task -StartedUtc $launchFloor -Writer $WriterState `
            -ReadRollout { param($p) Get-CodexRolloutLifecycleState -FilePath $p } `
            -WaitExit { param($ms) $child.WaitForExit($ms) } -ReadExitCode { [int]$child.ExitCode } -TimeoutSec $timeout
    } finally {
        if ($started -and $child.HasExited) { $WriterState.Pending=$false }
        $child.Dispose()
    }
}

if ($LoadFunctionsOnly) {
    return
}

if ([string]::IsNullOrWhiteSpace($SessionsRoot)) {
    $SessionsRoot = Join-Path (Join-Path $env:USERPROFILE '.codex') 'sessions'
}

if ($InteractiveCli -and (!$ResumeTasks -or $ContinuationMode -cne 'ExecResume' -or $AllowMultipleTasks)) {
    throw 'INTERACTIVE_CLI_REQUIRES_ONE_EXPLICIT_EXEC_RESUME'
}
$standaloneMutex=$null
try {
if ($ResumeTasks) {
    # Library loaded in script scope before the LoadFunctionsOnly return.
    $standaloneMutex=Enter-CcSwitchMutex
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'cc-codex-auto-switch.latch.json')) { throw 'ACTIVE_LATCH' }
}
$nowUtc = (Get-Date).ToUniversalTime()
$found = Find-InterruptedCodexDesktopTasks -SessionsRoot $SessionsRoot -LookbackMinutes $LookbackMinutes -IncludeAbortedTasks:$IncludeAbortedTasks -ReferenceNowUtc $nowUtc
if ($found.Status -cne 'OK') { throw 'INCOMPLETE_SCAN' }
if ($ResumeTasks -and $ContinuationMode -ceq 'DesktopUiResume' -and @($found.UnfinishedTasks).Count -gt 1) {
    throw 'DESKTOP_BATCH_REQUIRES_VERIFIED_RELAUNCH'
}
if ($ResumeTasks -and $ContinuationMode -ceq 'ExecResume') {
    if (@($found.UnfinishedTasks).Count -ne 1) { throw 'CLI_REQUIRES_ONE_TARGET' }
    if (Test-CcLiveCliConflict $found.UnfinishedTasks) { throw 'CLI_DIALOG_CONFLICT_ACTIVE' }
    if (!(Test-CcExecContext $found.UnfinishedTasks[0])) { throw 'UNVERIFIED_CONTEXT' }
    if (@(Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe'" -Property ProcessId -ErrorAction Stop).Count) { throw 'DESKTOP_STILL_RUNNING' }
}
$manualCli=[bool]$InteractiveCli
$receiptRoot = Join-Path $PSScriptRoot '.cc-turn-receipts'
$liveExecFn = Get-Command Invoke-LiveCodexResumeExecutor -CommandType Function
$liveStateFn = Get-Command Get-CodexRolloutLifecycleState -CommandType Function
$waitFlag    = [bool]$WaitForCompletion
$verifySec   = [int]$VerifyStartTimeoutSec
$restoreWin  = [bool]$RestoreWindowIfMinimized

$result = Invoke-CodexTaskContinuationCore `
    -PreRestartTasks $found.UnfinishedTasks `
    -RestartCompletedAtUtc $nowUtc `
    -ResumeTasks:$ResumeTasks -InteractiveCli:$manualCli `
    -ContinuationMode $ContinuationMode `
    -AllowMultipleTasks:$AllowMultipleTasks `
    -MaxTasksToResume $MaxTasksToResume `
    -ContinuationPrompt $ContinuationPrompt `
    -ReceiptRoot $receiptRoot `
    -RolloutStateProvider ({ param($p) & $liveStateFn -FilePath $p }.GetNewClosure()) `
    -ResumeExecutor ({
        param($t, $m, $pr)
        & $liveExecFn -Task $t -Mode $m -PromptText $pr -RestartCompletedAtUtc $nowUtc -WaitForCompletion:$waitFlag -VerifyStartTimeoutSec $verifySec -RestoreWindowIfMinimized:$restoreWin -InteractiveCli:$manualCli
    }.GetNewClosure())

$result
if ($result.Status -in @('NO_UNFINISHED_TASK', 'CONTINUATION_VERIFIED', 'CONTINUATION_SKIPPED_DETECT_ONLY')) {
    exit 0
}
exit 1
} finally {
    if ($null -ne $standaloneMutex) { $standaloneMutex.ReleaseMutex(); $standaloneMutex.Dispose() }
}
