# Minimal read-only candidate-to-bound-card mapper for CC Switch (Windows PowerShell 5.1).
# Reuses existing candidate detection schema/script (cc-candidate-refresh.ps1), maps the top eligible
# candidate's exact full normalized account to the unique real bound Codex provider card, and returns
# the exact original verbatim card name (preserving full-width/half-width characters and spacing).
#
# Strict fail-closed boundaries:
# - Never invokes card switching, never clicks edit/save, never restarts Codex, never deploys.
# - Never reads or outputs auth.json, tokens, credentials, or raw account emails in output.
# - Never guesses by short suffix/prefix (_a1, _b2, etc.) or row index.
# - Fails closed on missing, duplicate, ambiguous/masked binding, stale/invalid UIA reference,
#   wrong window/page, or state change between double read-only snapshots.
# - Pass -LoadFunctionsOnly for pure offline synthetic unit tests.
# Pure 7-bit ASCII source.

param(
    [object[]]$Candidates = @(),
    [switch]$RunCandidateRefresh,
    [string]$CandidateScriptPath = '',
    [ValidateRange(1,100)][int]$MinimumRemaining = 10,
    [switch]$RequireTargetVisible,
    [switch]$RestoreWindowIfMinimized,
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertTo-NormalizedFullAccount {
    param([AllowNull()][string]$RawAccount)

    if ([string]::IsNullOrWhiteSpace($RawAccount)) {
        return $null
    }
    $trimmed = $RawAccount.Trim()
    if ($trimmed.Contains('...') -or $trimmed.Contains([string][char]0x2026) -or $trimmed.Contains('*')) {
        return $null
    }
    if ($trimmed -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') {
        return $null
    }
    return $trimmed.ToLowerInvariant()
}

function Get-AccountSha256Prefix {
    param([Parameter(Mandatory = $true)][string]$NormalizedAccount)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($NormalizedAccount)
        $hash  = $sha.ComputeHash($bytes)
        $hex   = -join ($hash | ForEach-Object { $_.ToString('x2') })
        return $hex.Substring(0, 12)
    } finally {
        $sha.Dispose()
    }
}

function Format-CardNameCodePoints {
    param([AllowNull()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $parts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ch in $Text.ToCharArray()) {
        $cp = [int][char]$ch
        if ($ch -eq ' ') {
            $parts.Add('[U+0020]')
        } elseif ($cp -lt 0x20 -or $cp -ge 0x7F) {
            $parts.Add(('[U+{0:X4}]' -f $cp))
        } else {
            $parts.Add([string]$ch)
        }
    }
    return ($parts.ToArray() -join '')
}

function New-MapFailureResult {
    param(
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [Parameter(Mandatory = $true)][string]$Detail,
        [string]$ActiveCardName = ''
    )

    return [pscustomobject]@{
        Status                      = 'FAILED'
        ReasonCode                  = $ReasonCode
        Detail                      = $Detail
        CardName                    = ''
        CardNameCodePoints          = ''
        ActiveCardName              = $ActiveCardName
        AccountSha256Prefix         = ''
        ActiveAccountSha256Prefix   = ''
        CandidateRemaining          = $null
        CandidateReset              = ''
        CandidateMinutes            = $null
        TargetTitleIsOffscreen      = $null
        TargetEditIsOffscreen       = $null
        TargetSwitchIsOffscreen     = $null
        TargetSwitchIsEnabled       = $null
        ReadyForDirectVisibleSwitch = $false
        RowRuntimeId                = ''
        TitleRuntimeId              = ''
        EditRuntimeId               = ''
        AccountRuntimeId            = ''
        SwitchRuntimeId             = ''
        ReadOnlyVerified            = $false
        SwitchInvoked               = $false
        RestartInvoked              = $false
    }
}

function Select-UniqueCcSwitchTauriWindow {
    param(
        [AllowEmptyCollection()][int[]]$CcSwitchPids = @(),
        [AllowEmptyCollection()][object[]]$TopWindows = @()
    )

    $pidArr = @($CcSwitchPids | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    if ($pidArr.Count -ne 1) {
        throw "WINDOW_ERROR:Expected exactly one cc-switch process (found $($pidArr.Count))."
    }
    $targetPid = [int]$pidArr[0]

    $tauriMatches = New-Object 'System.Collections.Generic.List[object]'
    foreach ($w in @($TopWindows)) {
        if ($null -eq $w) { continue }
        if ([int]$w.ProcessId -ne $targetPid) { continue }
        if ([string]$w.ClassName -cne 'Tauri Window') { continue }
        if ([string]$w.Title -cne 'CC Switch') { continue }
        $tauriMatches.Add($w)
    }

    if ($tauriMatches.Count -eq 0) {
        throw 'WINDOW_ERROR:No Tauri Window / CC Switch window found for cc-switch PID (ignoring IPC/helper windows).'
    }
    if ($tauriMatches.Count -gt 1) {
        throw "WINDOW_ERROR:Multiple Tauri Window / CC Switch windows found for cc-switch PID (found $($tauriMatches.Count))."
    }

    $win = $tauriMatches[0]
    if ([long]$win.Hwnd -eq 0) {
        throw 'WINDOW_ERROR:Matched CC Switch Tauri Window has an invalid zero handle.'
    }
    if (-not [bool]$win.IsVisible) {
        throw 'WINDOW_ERROR:CC Switch Tauri Window is not visible.'
    }
    if ([bool]$win.IsIconic) {
        throw 'WINDOW_ERROR:CC Switch Tauri Window is minimized (restore window to foreground before running).'
    }

    return $win
}

function Assert-CodexCardPage {
    param(
        [Parameter(Mandatory = $true)]$PageMarkers
    )

    if ($null -eq $PageMarkers) {
        throw 'PAGE_ERROR:Missing page markers.'
    }
    if ([int]$PageMarkers.TotalDescendants -le 0) {
        throw 'PAGE_ERROR:CC Switch window exposed zero UIA descendants.'
    }
    if ([int]$PageMarkers.ChatGPTGroupCount -gt 0 -or [int]$PageMarkers.RefreshQuotaButtonCount -gt 0) {
        throw 'PAGE_ERROR:CC Switch appears to be on Authorization Center, not the Codex card list page.'
    }
    if ([int]$PageMarkers.SaveButtonCount -gt 0 -or [int]$PageMarkers.CancelButtonCount -gt 0 -or [int]$PageMarkers.LoginMethodCount -gt 0) {
        throw 'PAGE_ERROR:An edit dialog/form appears open; close it to return to the Codex card list page.'
    }
    if ($PageMarkers.CodexNavButtonCount -eq 1 -and !$PageMarkers.CodexSelected) { throw 'PAGE_ERROR:Codex is not selected.' }
    if ([int]$PageMarkers.CodexNavButtonCount -ne 1) {
        throw "PAGE_ERROR:Cannot uniquely confirm Codex navigation marker (count=$($PageMarkers.CodexNavButtonCount))."
    }
    if ([int]$PageMarkers.ActiveTextCount -ne 1) {
        throw "PAGE_ERROR:Codex card page requires exactly one active-card marker (found $($PageMarkers.ActiveTextCount))."
    }
    if ([int]$PageMarkers.EditButtonCount -lt 1) {
        throw 'PAGE_ERROR:No provider card edit buttons found on Codex card page.'
    }
}

function Resolve-TopEligibleCandidate {
    param(
        [AllowEmptyCollection()][object[]]$Candidates = @(),
        [Parameter(Mandatory = $true)][string]$ActiveAccountNorm,
        [ValidateRange(1,100)][int]$MinimumRemaining = 10
    )

    if ($null -eq $Candidates -or $Candidates.Count -eq 0) {
        throw 'NO_ELIGIBLE_CANDIDATE:Candidate list is empty.'
    }

    $seenAccounts = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $validated    = New-Object 'System.Collections.Generic.List[object]'
    $seq = 0

    foreach ($cand in $Candidates) {
        if ($null -eq $cand) {
            throw 'INVALID_CANDIDATE:Candidate entry is null.'
        }

        $acctProp = $cand.PSObject.Properties['Account']
        $remProp  = $cand.PSObject.Properties['Remaining']
        $minProp  = $cand.PSObject.Properties['Minutes']
        $rstProp  = $cand.PSObject.Properties['Reset']

        if ($null -eq $acctProp -or $null -eq $remProp -or $null -eq $minProp) {
            throw 'INVALID_CANDIDATE:Candidate entry missing required Account/Remaining/Minutes property.'
        }

        $norm = ConvertTo-NormalizedFullAccount -RawAccount ([string]$acctProp.Value)
        if ($null -eq $norm) {
            throw 'INVALID_CANDIDATE:Candidate Account is not a valid unmasked full email address.'
        }

        if (-not $seenAccounts.Add($norm)) {
            throw 'DUPLICATE_CANDIDATE_ACCOUNT:Candidate list contains duplicate normalized accounts.'
        }

        $remVal = 0
        if (-not [int]::TryParse([string]$remProp.Value, [ref]$remVal)) {
            throw 'INVALID_CANDIDATE:Candidate Remaining is not a valid integer.'
        }
        if ($remVal -lt 0 -or $remVal -gt 100) {
            throw 'INVALID_CANDIDATE:Candidate quota must be in the range 0..100.'
        }

        $minVal = 0
        if (-not [int]::TryParse([string]$minProp.Value, [ref]$minVal) -or $minVal -lt 0) {
            throw 'INVALID_CANDIDATE:Candidate Minutes is not a valid non-negative integer.'
        }

        if ($remVal -lt $MinimumRemaining) { continue }
        $rstVal = if ($null -ne $rstProp -and $null -ne $rstProp.Value) { [string]$rstProp.Value } else { '' }
        $seq++

        $validated.Add([pscustomobject]@{
            NormalizedAccount = $norm
            Remaining         = $remVal
            Minutes           = $minVal
            Reset             = $rstVal
            InputIndex        = $seq
        })
    }

    if (!$validated.Count) { throw 'NO_ELIGIBLE_CANDIDATE:All fresh results are below the configured minimum.' }
    $sorted = @($validated.ToArray() | Sort-Object -Property @(
        @{ Expression = 'Minutes'; Descending = $false },
        @{ Expression = 'Remaining'; Descending = $true },
        @{ Expression = 'NormalizedAccount'; Descending = $false }
    ))

    $top = $sorted[0]
    if ($top.NormalizedAccount -ceq $ActiveAccountNorm) {
        throw 'CANDIDATE_MATCHES_ACTIVE_ACCOUNT:Top eligible candidate matches the currently active card account.'
    }

    return $top
}

function Test-BoundCardSnapshotIntegrity {
    param(
        [Parameter(Mandatory = $true)]$Snapshot
    )

    if ($null -eq $Snapshot) {
        throw 'INVALID_UIA_REFERENCE:Snapshot is null.'
    }
    if ([long]$Snapshot.WindowHwnd -eq 0 -or [int]$Snapshot.WindowProcessId -le 0) {
        throw 'INVALID_UIA_REFERENCE:Snapshot missing valid WindowHwnd or WindowProcessId.'
    }
    if ([int]$Snapshot.RootProcessId -ne [int]$Snapshot.WindowProcessId) {
        throw 'INVALID_UIA_PROCESS_ID:UIA root element ProcessId does not match selected cc-switch window PID.'
    }
    if ([long]$Snapshot.RootNativeHwnd -ne [long]$Snapshot.WindowHwnd) {
        throw 'INVALID_UIA_REFERENCE:UIA root element NativeWindowHandle does not match selected window handle.'
    }

    Assert-CodexCardPage -PageMarkers $Snapshot.PageMarkers

    $allowedPidSet = New-Object 'System.Collections.Generic.HashSet[int]'
    [void]$allowedPidSet.Add([int]$Snapshot.WindowProcessId)
    foreach ($ap in @($Snapshot.AllowedProcessIds)) {
        if ($null -ne $ap -and [int]$ap -gt 0) {
            [void]$allowedPidSet.Add([int]$ap)
        }
    }

    $cards = @($Snapshot.Cards)
    if ($cards.Count -lt 1) {
        throw 'PAGE_ERROR:Snapshot contains zero card rows.'
    }

    $seenCardNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $boundByAccount = @{}
    $activeCards = New-Object 'System.Collections.Generic.List[object]'
    $validatedCards = New-Object 'System.Collections.Generic.List[object]'

    foreach ($card in $cards) {
        if ($null -eq $card) {
            throw 'INVALID_UIA_REFERENCE:Null card entry in snapshot.'
        }

        $cardName = [string]$card.CardName
        if ([string]::IsNullOrWhiteSpace($cardName)) {
            throw 'INVALID_UIA_REFERENCE:Card row has empty CardName.'
        }
        if (-not $seenCardNames.Add($cardName)) {
            throw "DUPLICATE_CARD_NAME:Duplicate exact card name detected on Codex page ($cardName)."
        }

        if ([string]::IsNullOrWhiteSpace([string]$card.RowRuntimeId) -or
            [string]::IsNullOrWhiteSpace([string]$card.TitleRuntimeId) -or
            [string]::IsNullOrWhiteSpace([string]$card.EditRuntimeId)) {
            throw 'INVALID_UIA_REFERENCE:Card row is missing RowRuntimeId, TitleRuntimeId, or EditRuntimeId.'
        }

        $rowPid = [int]$card.RowProcessId
        if ($rowPid -le 0 -or (-not $allowedPidSet.Contains($rowPid))) {
            throw "INVALID_UIA_PROCESS_ID:Card row ProcessId ($rowPid) is outside allowed cc-switch/WebView2 process set."
        }
        if ([int]$card.TitleProcessId -ne $rowPid -or [int]$card.EditProcessId -ne $rowPid) {
            throw 'INVALID_UIA_PROCESS_ID:Card title or edit button ProcessId does not match card row ProcessId.'
        }

        if ([int]$card.LocalTitleCount -ne 1 -or [int]$card.GlobalEditCount -ne 1) {
            throw 'AMBIGUOUS_CARD_IDENTITY:Card local title or global edit button count is not uniquely 1.'
        }

        $actCnt = [int]$card.ActiveTextCount
        $swCnt  = [int]$card.SwitchButtonCount
        $isActive = $false

        if ($actCnt -eq 1 -and $swCnt -eq 0) {
            $isActive = $true
            # Active card name may appear once in the card row and optionally once in the top current-provider banner.
            if ([int]$card.GlobalTitleCount -lt 1 -or [int]$card.GlobalTitleCount -gt 2) {
                throw "AMBIGUOUS_CARD_IDENTITY:Active card global title count must be 1 or 2 (found $($card.GlobalTitleCount))."
            }
        } elseif ($actCnt -eq 0 -and $swCnt -eq 1) {
            $isActive = $false
            if ([int]$card.GlobalTitleCount -ne 1) {
                throw "AMBIGUOUS_CARD_IDENTITY:Inactive card global title count must be uniquely 1 (found $($card.GlobalTitleCount))."
            }
            if (-not [bool]$card.SwitchIsDirectRowChild) {
                throw 'MALFORMED_CARD_ROW_STATE:Switch button is not a direct RawView child of the card row.'
            }
            if ([string]::IsNullOrWhiteSpace([string]$card.SwitchRuntimeId)) {
                throw 'INVALID_UIA_REFERENCE:Inactive card row is missing SwitchRuntimeId.'
            }
            if ([int]$card.SwitchProcessId -ne $rowPid) {
                throw 'INVALID_UIA_PROCESS_ID:Switch button ProcessId does not match card row ProcessId.'
            }
        } else {
            throw "MALFORMED_CARD_ROW_STATE:Card row has invalid active/switch counts (active=$actCnt, switch=$swCnt)."
        }

        $atCnt = [int]$card.AtNodeCount
        $isBound = $false
        $normAccount = ''
        $acctRid = ''

        if ($atCnt -eq 0) {
            $isBound = $false
        } elseif ($atCnt -gt 1) {
            throw 'AMBIGUOUS_CARD_BINDING:Card row exposes multiple @-containing nodes.'
        } else {
            if ([string]$card.AccountControlType -cne 'ControlType.Text') {
                throw 'AMBIGUOUS_OR_MASKED_CARD_BINDING:Card account node is not ControlType.Text.'
            }
            $parsedNorm = ConvertTo-NormalizedFullAccount -RawAccount ([string]$card.BoundAccountRaw)
            if ($null -eq $parsedNorm) {
                throw 'AMBIGUOUS_OR_MASKED_CARD_BINDING:Card account node is masked, truncated, or not a valid full email.'
            }
            if ([string]::IsNullOrWhiteSpace([string]$card.AccountRuntimeId)) {
                throw 'INVALID_UIA_REFERENCE:Bound card row is missing AccountRuntimeId.'
            }
            if ([int]$card.AccountProcessId -ne $rowPid) {
                throw 'INVALID_UIA_PROCESS_ID:Card account node ProcessId does not match card row ProcessId.'
            }
            if ([int]$card.GlobalAccountCount -ne 1) {
                throw 'DUPLICATE_BOUND_ACCOUNT:Normalized full account appears more than once across the Codex page.'
            }
            if ($boundByAccount.ContainsKey($parsedNorm)) {
                throw 'DUPLICATE_BOUND_ACCOUNT:Multiple cards on Codex page are bound to the same full account.'
            }
            $isBound = $true
            $normAccount = $parsedNorm
            $acctRid = [string]$card.AccountRuntimeId
        }

        $validatedCard = [pscustomobject]@{
            CardName               = $cardName
            IsActive               = $isActive
            IsBoundCard            = $isBound
            BoundAccountNorm       = $normAccount
            RowRuntimeId           = [string]$card.RowRuntimeId
            TitleRuntimeId         = [string]$card.TitleRuntimeId
            EditRuntimeId          = [string]$card.EditRuntimeId
            AccountRuntimeId       = $acctRid
            SwitchRuntimeId        = [string]$card.SwitchRuntimeId
            TitleIsOffscreen       = [bool]$card.TitleIsOffscreen
            EditIsOffscreen        = [bool]$card.EditIsOffscreen
            SwitchIsOffscreen      = [bool]$card.SwitchIsOffscreen
            SwitchIsEnabled        = [bool]$card.SwitchIsEnabled
        }

        if ($isBound) {
            $boundByAccount[$normAccount] = $validatedCard
        }
        if ($isActive) {
            $activeCards.Add($validatedCard)
        }
        $validatedCards.Add($validatedCard)
    }

    if ($activeCards.Count -ne 1) {
        throw "PAGE_ERROR:Expected exactly one active card row (found $($activeCards.Count))."
    }

    $activeCard = $activeCards[0]
    if (-not $activeCard.IsBoundCard) {
        throw 'ACTIVE_CARD_UNBOUND_OR_AMBIGUOUS:Active card row does not expose a unique bound full account.'
    }

    return [pscustomobject]@{
        WindowHwnd      = [long]$Snapshot.WindowHwnd
        WindowProcessId = [int]$Snapshot.WindowProcessId
        ActiveCard      = $activeCard
        BoundByAccount  = $boundByAccount
        Cards           = $validatedCards.ToArray()
    }
}

function Test-IsStaleUiaException {
    param($Exception)

    $cur = $Exception
    while ($null -ne $cur) {
        $fullName = $cur.GetType().FullName
        if ($fullName -ceq 'System.Windows.Automation.ElementNotAvailableException' -or
            $fullName -ceq 'System.Runtime.InteropServices.COMException') {
            return $true
        }
        $cur = $cur.InnerException
    }
    return $false
}

function Invoke-ReadOnlyCandidateCardMapping {
    param(
        [AllowEmptyCollection()][object[]]$Candidates = @(),
        [Parameter(Mandatory = $true)][scriptblock]$SnapshotProvider,
        [AllowNull()]$ExpectedPreRefreshActive = $null,
        [switch]$RequireTargetVisible,
        [ValidateRange(1,100)][int]$MinimumRemaining = 10,
        [switch]$FromRefresh
    )

    $activeCardNameForErr = ''

    try {
        # Snapshot 1: primary read-only scan
        $rawSnap1 = $null
        try {
            $rawSnap1 = & $SnapshotProvider 1
        } catch {
            if (Test-IsStaleUiaException -Exception $_.Exception) {
                throw 'STALE_UIA_REFERENCE:UIA element became unavailable or COM error occurred during Snapshot 1.'
            }
            throw
        }

        $snap1 = Test-BoundCardSnapshotIntegrity -Snapshot $rawSnap1
        $activeCardNameForErr = $snap1.ActiveCard.CardName

        if ($null -ne $ExpectedPreRefreshActive) {
            if ($snap1.ActiveCard.CardName -cne [string]$ExpectedPreRefreshActive.CardName -or
                $snap1.ActiveCard.BoundAccountNorm -cne [string]$ExpectedPreRefreshActive.BoundAccountNorm) {
                throw 'UI_STATE_CHANGED_DURING_REFRESH:Active card or bound account changed while refreshing candidates.'
            }
        }

        # Validate the raw observations before filtering. A low reading is not a missing reading.
        $topCand = Resolve-TopEligibleCandidate -Candidates $Candidates -ActiveAccountNorm $snap1.ActiveCard.BoundAccountNorm -MinimumRemaining $MinimumRemaining

        if (-not $snap1.BoundByAccount.ContainsKey($topCand.NormalizedAccount)) {
            throw 'TARGET_CARD_NOT_FOUND:Top eligible candidate full account has no matching bound card on Codex page (short-prefix guessing is forbidden).'
        }

        $target1 = $snap1.BoundByAccount[$topCand.NormalizedAccount]
        if ($target1.IsActive) {
            throw 'CANDIDATE_MATCHES_ACTIVE_ACCOUNT:Matched target card is already active.'
        }

        if ($RequireTargetVisible) {
            if ($target1.TitleIsOffscreen -or $target1.EditIsOffscreen -or $target1.SwitchIsOffscreen -or (-not $target1.SwitchIsEnabled)) {
                throw 'TARGET_CARD_NOT_VISIBLE_OR_DISABLED:Matched target card is offscreen or its switch button is disabled in Snapshot 1.'
            }
        }

        # Snapshot 2: independent read-only re-verification to catch stale references and mid-scan state drift
        $rawSnap2 = $null
        try {
            $rawSnap2 = & $SnapshotProvider 2
        } catch {
            if (Test-IsStaleUiaException -Exception $_.Exception) {
                throw 'STALE_UIA_REFERENCE:UIA element became unavailable or COM error occurred during Snapshot 2.'
            }
            throw
        }

        $snap2 = Test-BoundCardSnapshotIntegrity -Snapshot $rawSnap2

        if ($snap2.WindowHwnd -ne $snap1.WindowHwnd -or $snap2.WindowProcessId -ne $snap1.WindowProcessId) {
            throw 'UI_STATE_CHANGED_WINDOW:CC Switch window handle or PID changed between Snapshot 1 and Snapshot 2.'
        }

        if ($snap2.ActiveCard.CardName -cne $snap1.ActiveCard.CardName -or
            $snap2.ActiveCard.BoundAccountNorm -cne $snap1.ActiveCard.BoundAccountNorm -or
            $snap2.ActiveCard.RowRuntimeId -cne $snap1.ActiveCard.RowRuntimeId -or
            $snap2.ActiveCard.AccountRuntimeId -cne $snap1.ActiveCard.AccountRuntimeId) {
            throw 'UI_STATE_CHANGED_ACTIVE_CARD:Active card identity or RuntimeId changed between Snapshot 1 and Snapshot 2.'
        }

        if (-not $snap2.BoundByAccount.ContainsKey($topCand.NormalizedAccount)) {
            throw 'UI_STATE_CHANGED_TARGET_CARD:Target bound card disappeared between Snapshot 1 and Snapshot 2.'
        }

        $target2 = $snap2.BoundByAccount[$topCand.NormalizedAccount]
        if ($target2.IsActive) {
            throw 'UI_STATE_CHANGED_TARGET_CARD:Target card became active between Snapshot 1 and Snapshot 2.'
        }
        if ($target2.CardName -cne $target1.CardName -or $target2.BoundAccountNorm -cne $target1.BoundAccountNorm) {
            throw 'UI_STATE_CHANGED_TARGET_CARD:Target card name or bound account changed between Snapshot 1 and Snapshot 2.'
        }

        if ($target2.RowRuntimeId -cne $target1.RowRuntimeId -or
            $target2.TitleRuntimeId -cne $target1.TitleRuntimeId -or
            $target2.EditRuntimeId -cne $target1.EditRuntimeId -or
            $target2.AccountRuntimeId -cne $target1.AccountRuntimeId -or
            $target2.SwitchRuntimeId -cne $target1.SwitchRuntimeId) {
            throw 'UI_STATE_CHANGED_RUNTIME_ID:Target card UIA RuntimeId changed between Snapshot 1 and Snapshot 2.'
        }

        if ($snap2.BoundByAccount.Count -ne $snap1.BoundByAccount.Count) {
            throw 'UI_STATE_CHANGED_INVENTORY:Bound card inventory count changed between Snapshot 1 and Snapshot 2.'
        }
        foreach ($acctKey in $snap1.BoundByAccount.Keys) {
            if (-not $snap2.BoundByAccount.ContainsKey($acctKey)) {
                throw 'UI_STATE_CHANGED_INVENTORY:Bound card inventory changed between Snapshot 1 and Snapshot 2.'
            }
            if ($snap2.BoundByAccount[$acctKey].CardName -cne $snap1.BoundByAccount[$acctKey].CardName) {
                throw 'UI_STATE_CHANGED_INVENTORY:Bound card mapping changed between Snapshot 1 and Snapshot 2.'
            }
        }

        if ($RequireTargetVisible) {
            if ($target2.TitleIsOffscreen -or $target2.EditIsOffscreen -or $target2.SwitchIsOffscreen -or (-not $target2.SwitchIsEnabled)) {
                throw 'UI_STATE_CHANGED_VISIBILITY:Target card became offscreen or disabled in Snapshot 2.'
            }
        }

        $readyVisible = (-not $target2.TitleIsOffscreen) -and (-not $target2.EditIsOffscreen) -and (-not $target2.SwitchIsOffscreen) -and $target2.SwitchIsEnabled

        return [pscustomobject]@{
            Status                      = 'MAPPED'
            WindowHwnd                  = $snap2.WindowHwnd
            WindowProcessId             = $snap2.WindowProcessId
            ActiveRowRuntimeId          = $snap2.ActiveCard.RowRuntimeId
            ReasonCode                  = 'OK'
            Detail                      = 'Exact full-account match verified across two consecutive read-only snapshots.'
            CardName                    = $target2.CardName
            CardNameCodePoints          = Format-CardNameCodePoints -Text $target2.CardName
            ActiveCardName              = $snap2.ActiveCard.CardName
            AccountSha256Prefix         = Get-AccountSha256Prefix -NormalizedAccount $target2.BoundAccountNorm
            ActiveAccountSha256Prefix   = Get-AccountSha256Prefix -NormalizedAccount $snap2.ActiveCard.BoundAccountNorm
            CandidateRemaining          = $topCand.Remaining
            CandidateReset              = $topCand.Reset
            CandidateMinutes            = $topCand.Minutes
            TargetTitleIsOffscreen      = $target2.TitleIsOffscreen
            TargetEditIsOffscreen       = $target2.EditIsOffscreen
            TargetSwitchIsOffscreen     = $target2.SwitchIsOffscreen
            TargetSwitchIsEnabled       = $target2.SwitchIsEnabled
            ReadyForDirectVisibleSwitch = $readyVisible
            RowRuntimeId                = $target2.RowRuntimeId
            TitleRuntimeId              = $target2.TitleRuntimeId
            EditRuntimeId               = $target2.EditRuntimeId
            AccountRuntimeId            = $target2.AccountRuntimeId
            SwitchRuntimeId             = $target2.SwitchRuntimeId
            ReadOnlyVerified            = $true
            SwitchInvoked               = $false
            RestartInvoked              = $false
        }
    } catch {
        $msg = $_.Exception.Message
        $code = 'MAPPING_FAILED'
        $detail = $msg
        $colonIdx = $msg.IndexOf(':')
        if ($colonIdx -gt 0) {
            $prefix = $msg.Substring(0, $colonIdx)
            if ($prefix -cmatch '^[A-Z0-9_]+$') {
                $code = $prefix
                $detail = $msg.Substring($colonIdx + 1)
            }
        }
        $failure = New-MapFailureResult -ReasonCode $code -Detail $detail -ActiveCardName $activeCardNameForErr
        if ($FromRefresh -and $code -ceq 'NO_ELIGIBLE_CANDIDATE') {
            $failure | Add-Member -NotePropertyName EmptyRefresh -NotePropertyValue (@($Candidates).Count -eq 0)
        }
        return $failure
    }
}

function Assert-CcRestoreIdentity([object[]]$Windows,[long]$OriginalHwnd,[int]$OriginalPid) {
    if ($OriginalHwnd -eq 0 -or $OriginalPid -le 0 -or $Windows.Count -ne 1 -or
        $Windows[0].Hwnd -ne $OriginalHwnd -or $Windows[0].ProcessId -ne $OriginalPid -or
        $Windows[0].ClassName -cne 'Tauri Window' -or $Windows[0].Title -cne 'CC Switch') {
        throw 'WINDOW_ERROR:Window identity changed during restore.'
    }
}

function Wait-CcStableCardSnapshot {
    param([scriptblock]$ReadSnapshot,$Expected=$null,[int]$Attempts=24,[int]$DelayMs=250)
    $previous=$null
    $observed=$Expected
    for ($index=0; $index -lt $Attempts; $index++) {
        if ($index -gt 0 -and $DelayMs -gt 0) { Start-Sleep -Milliseconds $DelayMs }
        try {
            $next = Test-BoundCardSnapshotIntegrity -Snapshot (& $ReadSnapshot)
        } catch {
            $message = $_.Exception.Message
            if ($message -like 'PAGE_ERROR:An edit*') { throw }
            if ($message -notlike 'PAGE_ERROR:*' -and !(Test-IsStaleUiaException $_.Exception)) { throw }
            $previous=$null
            continue
        }
        if ($null -ne $observed -and ($next.WindowHwnd -ne $observed.WindowHwnd -or
            $next.WindowProcessId -ne $observed.WindowProcessId -or
            $next.ActiveCard.CardName -cne $observed.ActiveCard.CardName -or
            $next.ActiveCard.BoundAccountNorm -cne $observed.ActiveCard.BoundAccountNorm)) {
            throw 'UI_STATE_CHANGED_DURING_REFRESH:Window or binding changed while settling.'
        }
        if ($null -eq $observed) { $observed=$next }
        if ($null -ne $previous -and $previous.Cards.Count -eq $next.Cards.Count -and
            $previous.ActiveCard.RowRuntimeId -ceq $next.ActiveCard.RowRuntimeId) { return $next }
        $previous=$next
    }
    throw 'PAGE_ERROR:Stable Codex page was not observed.'
}

if ($LoadFunctionsOnly) {
    return
}

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

if (-not ('CcSwitchMapReadOnly.Win32Enum' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace CcSwitchMapReadOnly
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

    public static class Win32Enum
    {
        private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        public static bool RestoreWindow(long hwnd)
        {
            IntPtr h = new IntPtr(hwnd);
            ShowWindow(h, 5); // SW_SHOW (unhides tray-hidden Tauri window)
            return ShowWindow(h, 9); // SW_RESTORE (restores minimized window)
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

        public static List<TopWindowInfo> GetTopWindowsForPid(int targetPid)
        {
            var results = new List<TopWindowInfo>();
            EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
            {
                uint pid = 0;
                GetWindowThreadProcessId(hWnd, out pid);
                if ((int)pid != targetPid) return true;

                var cls = new StringBuilder(256);
                GetClassName(hWnd, cls, cls.Capacity);
                var ttl = new StringBuilder(256);
                GetWindowText(hWnd, ttl, ttl.Capacity);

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
    }
}
'@
}

function Get-RuntimeIdString {
    param($Element)
    if ($null -eq $Element) { return '' }
    $rid = $Element.GetRuntimeId()
    if ($null -eq $rid -or $rid.Length -eq 0) { return '' }
    return ($rid -join '.')
}

function Get-LiveCcSwitchTauriWindow {
    $procs = @(Get-Process -Name 'cc-switch' -ErrorAction SilentlyContinue)
    $pids  = [int[]]@($procs | ForEach-Object { [int]$_.Id })
    $topWins = @()
    if ($pids.Length -eq 1) {
        $topWins = [CcSwitchMapReadOnly.Win32Enum]::GetTopWindowsForPid($pids[0]).ToArray()
        if ($RestoreWindowIfMinimized) {
            $tauri = @($topWins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
            if ($tauri.Count -eq 1 -and $tauri[0].Hwnd -ne 0 -and ((-not [bool]$tauri[0].IsVisible) -or [bool]$tauri[0].IsIconic)) {
                $originalHwnd = [long]$tauri[0].Hwnd
                [void][CcSwitchMapReadOnly.Win32Enum]::RestoreWindow($originalHwnd)
                $deadline = [datetime]::UtcNow.AddMilliseconds(2500)
                do {
                    Start-Sleep -Milliseconds 200
                    $topWins = [CcSwitchMapReadOnly.Win32Enum]::GetTopWindowsForPid($pids[0]).ToArray()
                    $tauri = @($topWins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
                    Assert-CcRestoreIdentity $tauri $originalHwnd $pids[0]
                    if ($tauri[0].IsVisible -and !$tauri[0].IsIconic) { break }
                } while ([datetime]::UtcNow -lt $deadline)
                $topWins = [CcSwitchMapReadOnly.Win32Enum]::GetTopWindowsForPid($pids[0]).ToArray()
                $final = @($topWins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
                Assert-CcRestoreIdentity $final $originalHwnd $pids[0]
            }
        }
    }
    return Select-UniqueCcSwitchTauriWindow -CcSwitchPids $pids -TopWindows $topWins
}

function Get-LiveCodexCardSnapshotReadOnly {
    $selectedWin = Get-LiveCcSwitchTauriWindow
    $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$selectedWin.Hwnd)

    $buttonType = [System.Windows.Automation.ControlType]::Button
    $textType   = [System.Windows.Automation.ControlType]::Text
    $groupType  = [System.Windows.Automation.ControlType]::Group
    $scope      = [System.Windows.Automation.TreeScope]::Descendants
    $condition  = [System.Windows.Automation.Condition]::TrueCondition
    $walker     = [System.Windows.Automation.TreeWalker]::RawViewWalker

    $editPrefix  = (-join @([char]0x7F16, [char]0x8F91)) + ' '
    $switchName  = -join @([char]0x5207, [char]0x6362)
    $activeName  = -join @([char]0x4F7F, [char]0x7528, [char]0x4E2D)
    $saveWord    = -join @([char]0x4FDD, [char]0x5B58)
    $cancelWord  = -join @([char]0x53D6, [char]0x6D88)
    $loginWord   = -join @([char]0x767B, [char]0x5F55, [char]0x65B9, [char]0x5F0F)
    $refreshWord = -join @([char]0x5237, [char]0x65B0)

    $all = @($root.FindAll($scope, $condition))

    $markers = [pscustomobject]@{
        CodexSelected = @($all | Where-Object {
            $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and
            $_.Current.Name -ceq 'Codex' -and !$_.Current.IsOffscreen -and
            [string]$_.Current.ClassName -like '*bg-selected*'
        }).Count -eq 1
        TotalDescendants        = $all.Count
        CodexNavButtonCount     = @($all | Where-Object { $_.Current.ControlType -eq $buttonType -and $_.Current.Name -ceq 'Codex' }).Count
        ChatGPTGroupCount       = @($all | Where-Object { $_.Current.ControlType -eq $groupType  -and $_.Current.Name -ceq 'ChatGPT' }).Count
        RefreshQuotaButtonCount = @($all | Where-Object { $_.Current.ControlType -eq $buttonType -and ([string]$_.Current.Name).StartsWith($refreshWord, [System.StringComparison]::Ordinal) }).Count
        ActiveTextCount         = @($all | Where-Object { $_.Current.ControlType -eq $textType   -and $_.Current.Name -ceq $activeName }).Count
        EditButtonCount         = @($all | Where-Object { $_.Current.ControlType -eq $buttonType -and ([string]$_.Current.Name).StartsWith($editPrefix, [System.StringComparison]::Ordinal) }).Count
        SaveButtonCount         = @($all | Where-Object { $_.Current.ControlType -eq $buttonType -and ([string]$_.Current.Name).StartsWith($saveWord, [System.StringComparison]::Ordinal) }).Count
        CancelButtonCount       = @($all | Where-Object { $_.Current.ControlType -eq $buttonType -and $_.Current.Name -ceq $cancelWord }).Count
        LoginMethodCount        = @($all | Where-Object { $_.Current.Name -ceq $loginWord }).Count
    }

    $allowedPids = New-Object 'System.Collections.Generic.List[int]'
    $allowedPids.Add([int]$selectedWin.ProcessId)
    # Limit WebView hosts to descendants of this CC Switch process.
    $web = @(Get-CimInstance Win32_Process -Filter "Name='msedgewebview2.exe'" -Property ProcessId,ParentProcessId)
    do {
        $prior = $allowedPids.Count
        foreach ($wv in $web) {
            if ($allowedPids.Contains([int]$wv.ParentProcessId) -and !$allowedPids.Contains([int]$wv.ProcessId)) { $allowedPids.Add([int]$wv.ProcessId) }
        }
    } while ($allowedPids.Count -gt $prior)

    # Global indexes for uniqueness verification (strict ordinal, no short-prefix matching)
    $globalTextCounts = New-Object 'System.Collections.Hashtable' ([System.StringComparer]::Ordinal)
    $globalEditCounts = New-Object 'System.Collections.Hashtable' ([System.StringComparer]::Ordinal)
    $globalNormAcctCounts = New-Object 'System.Collections.Hashtable' ([System.StringComparer]::Ordinal)

    foreach ($el in $all) {
        $ct = $el.Current.ControlType
        $nm = [string]$el.Current.Name
        if ($ct -eq $textType) {
            if ($globalTextCounts.ContainsKey($nm)) { $globalTextCounts[$nm]++ } else { $globalTextCounts[$nm] = 1 }
            $normA = ConvertTo-NormalizedFullAccount -RawAccount $nm
            if ($null -ne $normA) {
                if ($globalNormAcctCounts.ContainsKey($normA)) { $globalNormAcctCounts[$normA]++ } else { $globalNormAcctCounts[$normA] = 1 }
            }
        } elseif ($ct -eq $buttonType -and $nm.StartsWith($editPrefix, [System.StringComparison]::Ordinal)) {
            if ($globalEditCounts.ContainsKey($nm)) { $globalEditCounts[$nm]++ } else { $globalEditCounts[$nm] = 1 }
        }
    }

    $editButtons = @($all | Where-Object { $_.Current.ControlType -eq $buttonType -and ([string]$_.Current.Name).StartsWith($editPrefix, [System.StringComparison]::Ordinal) })
    $cardList = New-Object 'System.Collections.Generic.List[object]'

    foreach ($editBtn in $editButtons) {
        $editFullName = [string]$editBtn.Current.Name
        $cardName = $editFullName.Substring($editPrefix.Length)
        $row = $walker.GetParent($editBtn)
        if ($null -eq $row -or $row.Current.ControlType -ne $groupType) {
            throw 'INVALID_UIA_REFERENCE:Edit button RawView parent is not a Group card row.'
        }

        $rowRid = Get-RuntimeIdString -Element $row
        $rowPid = [int]$row.Current.ProcessId
        $rowNodes = @($row.FindAll($scope, $condition))

        $localTitles = @($rowNodes | Where-Object { $_.Current.ControlType -eq $textType -and $_.Current.Name -ceq $cardName })
        $localActives = @($rowNodes | Where-Object { $_.Current.ControlType -eq $textType -and $_.Current.Name -ceq $activeName })
        $localSwitches = @($rowNodes | Where-Object { $_.Current.ControlType -eq $buttonType -and $_.Current.Name -ceq $switchName })
        $localAtNodes = @($rowNodes | Where-Object { ([string]$_.Current.Name).Contains('@') })

        $titleRid = if ($localTitles.Count -eq 1) { Get-RuntimeIdString -Element $localTitles[0] } else { '' }
        $titlePid = if ($localTitles.Count -eq 1) { [int]$localTitles[0].Current.ProcessId } else { 0 }
        $titleOff = if ($localTitles.Count -eq 1) { [bool]$localTitles[0].Current.IsOffscreen } else { $true }

        $swRid = ''
        $swPid = 0
        $swOff = $true
        $swEn  = $false
        $swDirect = $false
        if ($localSwitches.Count -eq 1) {
            $swEl = $localSwitches[0]
            $swRid = Get-RuntimeIdString -Element $swEl
            $swPid = [int]$swEl.Current.ProcessId
            $swOff = [bool]$swEl.Current.IsOffscreen
            $swEn  = [bool]$swEl.Current.IsEnabled
            $swParent = $walker.GetParent($swEl)
            $swDirect = ($null -ne $swParent) -and ((Get-RuntimeIdString -Element $swParent) -ceq $rowRid)
        }

        $acctRaw = ''
        $acctCt  = ''
        $acctRid = ''
        $acctPid = 0
        $globalAcctCount = 0
        if ($localAtNodes.Count -eq 1) {
            $aEl = $localAtNodes[0]
            $acctRaw = [string]$aEl.Current.Name
            $acctCt  = [string]$aEl.Current.ControlType.ProgrammaticName
            $acctRid = Get-RuntimeIdString -Element $aEl
            $acctPid = [int]$aEl.Current.ProcessId
            $normA   = ConvertTo-NormalizedFullAccount -RawAccount $acctRaw
            if ($null -ne $normA -and $globalNormAcctCounts.ContainsKey($normA)) {
                $globalAcctCount = [int]$globalNormAcctCounts[$normA]
            }
        }

        $gTitleCnt = if ($globalTextCounts.ContainsKey($cardName)) { [int]$globalTextCounts[$cardName] } else { 0 }
        $gEditCnt  = if ($globalEditCounts.ContainsKey($editFullName)) { [int]$globalEditCounts[$editFullName] } else { 0 }

        $cardList.Add([pscustomobject]@{
            CardName               = $cardName
            RowRuntimeId           = $rowRid
            RowProcessId           = $rowPid
            TitleRuntimeId         = $titleRid
            TitleProcessId         = $titlePid
            TitleIsOffscreen       = $titleOff
            EditRuntimeId          = Get-RuntimeIdString -Element $editBtn
            EditProcessId          = [int]$editBtn.Current.ProcessId
            EditIsOffscreen        = [bool]$editBtn.Current.IsOffscreen
            LocalTitleCount        = $localTitles.Count
            GlobalTitleCount       = $gTitleCnt
            GlobalEditCount        = $gEditCnt
            ActiveTextCount        = $localActives.Count
            SwitchButtonCount      = $localSwitches.Count
            SwitchRuntimeId        = $swRid
            SwitchProcessId        = $swPid
            SwitchIsOffscreen      = $swOff
            SwitchIsEnabled        = $swEn
            SwitchIsDirectRowChild = $swDirect
            AtNodeCount            = $localAtNodes.Count
            AccountControlType     = $acctCt
            BoundAccountRaw        = $acctRaw
            AccountRuntimeId       = $acctRid
            AccountProcessId       = $acctPid
            GlobalAccountCount     = $globalAcctCount
        })
    }

    return [pscustomobject]@{
        WindowHwnd        = [long]$selectedWin.Hwnd
        WindowProcessId   = [int]$selectedWin.ProcessId
        RootProcessId     = [int]$root.Current.ProcessId
        RootNativeHwnd    = [long]$root.Current.NativeWindowHandle
        AllowedProcessIds = $allowedPids.ToArray()
        PageMarkers       = $markers
        Cards             = $cardList.ToArray()
    }
}

# --- Live Entrypoint (strictly read-only mapping; never switches or restarts) ---
if (-not $RunCandidateRefresh -and ($null -eq $Candidates -or $Candidates.Count -eq 0)) {
    $errRes = New-MapFailureResult -ReasonCode 'MISSING_CANDIDATES' -Detail 'Provide -Candidates from cc-candidate-refresh.ps1 (pure zero-click read-only) or pass -RunCandidateRefresh to invoke cc-candidate-refresh.ps1 first.'
    $errRes
    exit 1
}

$expectedPreRefreshActive = $null
$effectiveCandidates = $Candidates

if ($RunCandidateRefresh) {
    if ([string]::IsNullOrWhiteSpace($CandidateScriptPath)) {
        $CandidateScriptPath = Join-Path $PSScriptRoot 'cc-candidate-refresh-windowfix.readonly.ps1'
    }
    if (-not (Test-Path -LiteralPath $CandidateScriptPath)) {
        $errRes = New-MapFailureResult -ReasonCode 'CANDIDATE_SCRIPT_NOT_FOUND' -Detail "Candidate detection script not found: $CandidateScriptPath"
        $errRes
        exit 1
    }

    # Snapshot 0: capture current active card & bound account on Codex page before refresh
    try {
        $snap0 = Wait-CcStableCardSnapshot -ReadSnapshot { Get-LiveCodexCardSnapshotReadOnly }
        $expectedPreRefreshActive = $snap0.ActiveCard
    } catch {
        $errRes = New-MapFailureResult -ReasonCode 'PRE_REFRESH_SNAPSHOT_FAILED' -Detail $_.Exception.Message
        $errRes
        exit 1
    }

    # Reuse existing candidate detection script verbatim with active account excluded
    try {
        $candParams = @{
            Exclude = $expectedPreRefreshActive.BoundAccountNorm
            AsMappingInput = $true
        }
    # The in-tree refresh implementation supports binding to the pre-refresh HWND and PID.
    if ([string]::Equals([IO.Path]::GetFullPath($CandidateScriptPath),
        (Join-Path $PSScriptRoot 'cc-candidate-refresh-windowfix.readonly.ps1'),[StringComparison]::OrdinalIgnoreCase)) {
        $candParams['ExpectedHwnd'] = $snap0.WindowHwnd
        $candParams['ExpectedProcessId'] = $snap0.WindowProcessId
    }
    if ($RestoreWindowIfMinimized) { $candParams['RestoreWindowIfMinimized'] = $true }
        $effectiveCandidates = @(& $CandidateScriptPath @candParams)
    } catch {
        $errRes = New-MapFailureResult -ReasonCode 'CANDIDATE_REFRESH_FAILED' -Detail $_.Exception.Message -ActiveCardName $expectedPreRefreshActive.CardName
        $errRes
        exit 1
    }

    # Return from Authorization Center to Codex card page via unique Codex nav button ONLY (never switch/edit/save)
    try {
        $win = Get-LiveCcSwitchTauriWindow
        if ($win.Hwnd -ne $snap0.WindowHwnd -or $win.ProcessId -ne $snap0.WindowProcessId) { throw 'WINDOW_CHANGED' }
        $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$win.Hwnd)
        $codexBtns = @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object {
            $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and $_.Current.Name -ceq 'Codex'
        })
        if ($codexBtns.Count -ne 1 -or $codexBtns[0].Current.IsOffscreen -or !$codexBtns[0].Current.IsEnabled) {
            throw "Cannot uniquely locate Codex navigation button after refresh (count=$($codexBtns.Count))."
        }
        $codexBtns[0].GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        [void](Wait-CcStableCardSnapshot -ReadSnapshot { Get-LiveCodexCardSnapshotReadOnly } -Expected $snap0)
    } catch {
        $errRes = New-MapFailureResult -ReasonCode 'RETURN_TO_CODEX_PAGE_FAILED' -Detail $_.Exception.Message -ActiveCardName $expectedPreRefreshActive.CardName
        $errRes
        exit 1
    }
}

$liveProvider = {
    param([int]$SnapshotIndex)
    return Get-LiveCodexCardSnapshotReadOnly
}

$result = Invoke-ReadOnlyCandidateCardMapping `
    -Candidates $effectiveCandidates `
    -SnapshotProvider $liveProvider `
    -ExpectedPreRefreshActive $expectedPreRefreshActive `
    -RequireTargetVisible:$RequireTargetVisible `
    -MinimumRemaining $MinimumRemaining `
    -FromRefresh:$RunCandidateRefresh
$result
if ($result.Status -ne 'MAPPED') {
    exit 1
}
exit 0
