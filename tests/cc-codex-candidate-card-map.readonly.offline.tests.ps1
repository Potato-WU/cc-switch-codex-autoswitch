# Pure offline synthetic unit tests for tests\cc-codex-candidate-card-map.readonly.ps1
# Covers: unique match, full-width/half-width verbatim preservation, missing/no short-prefix guessing,
# duplicates, ambiguous/masked bindings, stale/invalid references, window/page guards, state drift
# across Snapshot 1 & Snapshot 2, and zero credential/raw-email leakage.
# Touches NO real CC Switch window, NO real accounts, NO auth.json, NO switching, NO restart.
# Pure 7-bit ASCII source.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptsDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'
if (-not (Test-Path -LiteralPath $scriptsDir)) { $scriptsDir = $PSScriptRoot }

Add-Type -AssemblyName UIAutomationTypes

$scriptPath = Join-Path $scriptsDir 'cc-codex-candidate-card-map.readonly.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) {
    throw "Mapper script not found: $scriptPath"
}

. $scriptPath -LoadFunctionsOnly

$script:PassedAssertions = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw "ASSERTION FAILED: $Message"
    }
    $script:PassedAssertions++
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -cne $Expected) {
        throw "ASSERTION FAILED: $Message (Expected='$Expected', Actual='$Actual')"
    }
    $script:PassedAssertions++
}

function Assert-ThrowsContaining {
    param([scriptblock]$Action, [string]$ExpectedSubstring, [string]$Message)
    $threw = $false
    $errMsg = ''
    try {
        & $Action
    } catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }
    if (-not $threw) {
        throw "ASSERTION FAILED: $Message (Expected exception containing '$ExpectedSubstring', but did not throw)"
    }
    if (-not $errMsg.Contains($ExpectedSubstring)) {
        throw "ASSERTION FAILED: $Message (Expected exception containing '$ExpectedSubstring', Actual='$errMsg')"
    }
    $script:PassedAssertions++
}

# Full-width parentheses helper (U+FF08 / U+FF09)
$fwOpen  = [string][char]0xFF08
$fwClose = [string][char]0xFF09
$ellipsis = [string][char]0x2026

function New-FakePageMarkers {
    param(
        [int]$TotalDescendants = 194,
        [int]$CodexNavButtonCount = 1,
        [int]$ChatGPTGroupCount = 0,
        [int]$RefreshQuotaButtonCount = 0,
        [int]$ActiveTextCount = 1,
        [int]$EditButtonCount = 4,
        [int]$SaveButtonCount = 0,
        [int]$CancelButtonCount = 0,
        [int]$LoginMethodCount = 0
    )
    return [pscustomobject]@{
        CodexSelected           = $true
        TotalDescendants        = $TotalDescendants
        CodexNavButtonCount     = $CodexNavButtonCount
        ChatGPTGroupCount       = $ChatGPTGroupCount
        RefreshQuotaButtonCount = $RefreshQuotaButtonCount
        ActiveTextCount         = $ActiveTextCount
        EditButtonCount         = $EditButtonCount
        SaveButtonCount         = $SaveButtonCount
        CancelButtonCount       = $CancelButtonCount
        LoginMethodCount        = $LoginMethodCount
    }
}

function New-FakeCard {
    param(
        [Parameter(Mandatory = $true)][string]$CardName,
        [string]$BoundAccountRaw = '',
        [bool]$IsActive = $false,
        [int]$RowProcessId = 31624,
        [string]$IdTag = '1',
        [bool]$TitleIsOffscreen = $false,
        [bool]$EditIsOffscreen = $false,
        [bool]$SwitchIsOffscreen = $false,
        [bool]$SwitchIsEnabled = $true,
        [int]$LocalTitleCount = 1,
        [int]$GlobalTitleCount = 1,
        [int]$GlobalEditCount = 1,
        [int]$GlobalAccountCount = 1,
        [int]$AtNodeCount = -1,
        [string]$AccountControlType = 'ControlType.Text',
        [bool]$SwitchIsDirectRowChild = $true,
        [int]$ActiveTextCount = -1,
        [int]$SwitchButtonCount = -1,
        [string]$RowRuntimeId = '',
        [string]$TitleRuntimeId = '',
        [string]$EditRuntimeId = '',
        [string]$AccountRuntimeId = '',
        [string]$SwitchRuntimeId = '',
        [int]$TitleProcessId = -1,
        [int]$EditProcessId = -1,
        [int]$AccountProcessId = -1,
        [int]$SwitchProcessId = -1
    )

    $effAtCnt = if ($AtNodeCount -ge 0) { $AtNodeCount } elseif ([string]::IsNullOrEmpty($BoundAccountRaw)) { 0 } else { 1 }
    $effActCnt = if ($ActiveTextCount -ge 0) { $ActiveTextCount } elseif ($IsActive) { 1 } else { 0 }
    $effSwCnt  = if ($SwitchButtonCount -ge 0) { $SwitchButtonCount } elseif ($IsActive) { 0 } else { 1 }

    return [pscustomobject]@{
        CardName               = $CardName
        RowRuntimeId           = if ($RowRuntimeId -ne '') { $RowRuntimeId } else { "42.row.$IdTag" }
        RowProcessId           = $RowProcessId
        TitleRuntimeId         = if ($TitleRuntimeId -ne '') { $TitleRuntimeId } else { "42.title.$IdTag" }
        TitleProcessId         = if ($TitleProcessId -ge 0) { $TitleProcessId } else { $RowProcessId }
        TitleIsOffscreen       = $TitleIsOffscreen
        EditRuntimeId          = if ($EditRuntimeId -ne '') { $EditRuntimeId } else { "42.edit.$IdTag" }
        EditProcessId          = if ($EditProcessId -ge 0) { $EditProcessId } else { $RowProcessId }
        EditIsOffscreen        = $EditIsOffscreen
        LocalTitleCount        = $LocalTitleCount
        GlobalTitleCount       = $GlobalTitleCount
        GlobalEditCount        = $GlobalEditCount
        ActiveTextCount        = $effActCnt
        SwitchButtonCount      = $effSwCnt
        SwitchRuntimeId        = if ($effSwCnt -gt 0) { if ($SwitchRuntimeId -ne '') { $SwitchRuntimeId } else { "42.sw.$IdTag" } } else { '' }
        SwitchProcessId        = if ($SwitchProcessId -ge 0) { $SwitchProcessId } else { $RowProcessId }
        SwitchIsOffscreen      = $SwitchIsOffscreen
        SwitchIsEnabled        = $SwitchIsEnabled
        SwitchIsDirectRowChild = $SwitchIsDirectRowChild
        AtNodeCount            = $effAtCnt
        AccountControlType     = $AccountControlType
        BoundAccountRaw        = $BoundAccountRaw
        AccountRuntimeId       = if ($effAtCnt -gt 0) { if ($AccountRuntimeId -ne '') { $AccountRuntimeId } else { "42.acct.$IdTag" } } else { '' }
        AccountProcessId       = if ($AccountProcessId -ge 0) { $AccountProcessId } else { $RowProcessId }
        GlobalAccountCount     = if ($effAtCnt -gt 0) { $GlobalAccountCount } else { 0 }
    }
}

function New-FakeSnapshot {
    param(
        [object[]]$Cards,
        [long]$WindowHwnd = 67290,
        [int]$WindowProcessId = 31576,
        [int]$RootProcessId = 31576,
        [long]$RootNativeHwnd = 67290,
        [int[]]$AllowedProcessIds = @(31576, 31624, 22844),
        $PageMarkers = $null
    )
    if ($null -eq $PageMarkers) {
        $PageMarkers = New-FakePageMarkers -EditButtonCount $Cards.Count
    }
    return [pscustomobject]@{
        WindowHwnd        = $WindowHwnd
        WindowProcessId   = $WindowProcessId
        RootProcessId     = $RootProcessId
        RootNativeHwnd    = $RootNativeHwnd
        AllowedProcessIds = $AllowedProcessIds
        PageMarkers       = $PageMarkers
        Cards             = $Cards
    }
}

function New-FakeCandidate {
    param(
        [string]$Account,
        [int]$Remaining = 50,
        [int]$Minutes = 56,
        [string]$Reset = '56m'
    )
    return [pscustomobject]@{
        Account   = $Account
        Remaining = $Remaining
        Reset     = $Reset
        Minutes   = $Minutes
    }
}

$cardB2Half = 'OpenAI Official (T1) _b2'
$cardA1Full = "OpenAI Official${fwOpen}T1${fwClose}_a1"
$cardD4Half = 'OpenAI Official (T1) _d4'
$cardD4Full = "OpenAI Official${fwOpen}T1${fwClose}_d4"
$cardApi    = 'gpt_plus_fandai'

# ==============================================================================
# GROUP 1: Unique Exact Mapping + Full-Width / Half-Width Preservation
# ==============================================================================
$baseCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid' -IsActive $true  -IdTag 'b2' -TitleIsOffscreen $true -EditIsOffscreen $true),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1'),
    (New-FakeCard -CardName $cardD4Half -BoundAccountRaw 'delta.half@example.invalid' -IsActive $false -IdTag 'deh'),
    (New-FakeCard -CardName $cardD4Full -BoundAccountRaw 'delta.full@example.invalid' -IsActive $false -IdTag 'def'),
    (New-FakeCard -CardName $cardApi    -BoundAccountRaw ''                           -IsActive $false -IdTag 'api')
)

# 1A: Unique full-width card mapped verbatim; API card with 0 emails does not break inventory
$cands1A = @(
    (New-FakeCandidate -Account 'delta.half@example.invalid' -Remaining 100 -Minutes ([int]::MaxValue) -Reset ''),
    (New-FakeCandidate -Account 'alpha.synth@example.invalid' -Remaining 50  -Minutes 56 -Reset '56m')
)
$snap1A = New-FakeSnapshot -Cards $baseCards
$res1A = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res1A.Status 'MAPPED' '1A: unique full-width card must map'
Assert-Equal $res1A.ReasonCode 'OK' '1A: reason code OK'
Assert-Equal $res1A.CardName $cardA1Full '1A: must return exact verbatim full-width card name'
Assert-True ($res1A.CardName -cne 'OpenAI Official (T1) _a1') '1A: full-width card name must NOT be normalized to half-width'
Assert-True ($res1A.CardNameCodePoints.Contains('[U+FF08]T1[U+FF09]_a1')) '1A: code points must show full-width parens without extra spaces'
Assert-Equal $res1A.ActiveCardName $cardB2Half '1A: active card name preserved verbatim'
Assert-True ($res1A.ReadOnlyVerified -and $res1A.ReadyForDirectVisibleSwitch) '1A: verified and visible'
Assert-True ((-not $res1A.SwitchInvoked) -and (-not $res1A.RestartInvoked)) '1A: strictly read-only, no switch or restart'

# 1B: Sibling half-width vs full-width cards with identical suffix (_d4) disambiguated strictly by full account
$cands1B = @(
    (New-FakeCandidate -Account 'delta.half@example.invalid' -Remaining 80 -Minutes 30 -Reset '30m')
)
$res1B = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1B -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res1B.Status 'MAPPED' '1B: half-width sibling must map by exact full account'
Assert-Equal $res1B.CardName $cardD4Half '1B: must return exact half-width card name'

$cands1B2 = @(
    (New-FakeCandidate -Account 'delta.full@example.invalid' -Remaining 80 -Minutes 30 -Reset '30m')
)
$res1B2 = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1B2 -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res1B2.Status 'MAPPED' '1B2: full-width sibling must map by exact full account'
Assert-Equal $res1B2.CardName $cardD4Full '1B2: must return exact full-width card name'

# 1C: Case & surrounding whitespace normalization on full email while keeping card name strictly verbatim
$cands1C = @(
    (New-FakeCandidate -Account '  ALPHA.SYNTH@EXAMPLE.INVALID  ' -Remaining 52 -Minutes 40 -Reset '40m')
)
$res1C = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1C -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res1C.Status 'MAPPED' '1C: normalized email case/trim must match'
Assert-Equal $res1C.CardName $cardA1Full '1C: card name still exact verbatim'

# 1D: Offscreen bound card still maps accurately when -RequireTargetVisible is off, and fails closed when on
$offCards = @(
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $true -IdTag 'a1'),
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $false -IdTag 'b2' -TitleIsOffscreen $true -EditIsOffscreen $true -SwitchIsOffscreen $true)
)
$snapOff = New-FakeSnapshot -Cards $offCards
$cands1D = @( (New-FakeCandidate -Account 'activeb2@example.invalid' -Remaining 90 -Minutes 20 -Reset '20m') )
$res1D = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1D -SnapshotProvider ({ param($n) $snapOff }.GetNewClosure())
Assert-Equal $res1D.Status 'MAPPED' '1D: offscreen target maps in read-only discovery mode'
Assert-Equal $res1D.CardName $cardB2Half '1D: offscreen target returns exact card name'
Assert-True ($res1D.TargetSwitchIsOffscreen -and (-not $res1D.ReadyForDirectVisibleSwitch)) '1D: reports offscreen and not ready for blind visible invoke'

$res1DVis = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1D -SnapshotProvider ({ param($n) $snapOff }.GetNewClosure()) -RequireTargetVisible
Assert-Equal $res1DVis.Status 'FAILED' '1D-vis: fails closed when -RequireTargetVisible is set and card is offscreen'
Assert-Equal $res1DVis.ReasonCode 'TARGET_CARD_NOT_VISIBLE_OR_DISABLED' '1D-vis: reason code'

# 1E: Active card with GlobalTitleCount=2 (card row + top current-provider banner) succeeds;
#     inactive card with GlobalTitleCount=2 or active card with GlobalTitleCount=3 fails closed
$bannerCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2' -GlobalTitleCount 2),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1' -GlobalTitleCount 1)
)
$snap1E = New-FakeSnapshot -Cards $bannerCards
$res1E = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap1E }.GetNewClosure())
Assert-Equal $res1E.Status 'MAPPED' '1E1: active card with top-banner GlobalTitleCount=2 must succeed'
Assert-Equal $res1E.CardName $cardA1Full '1E1: maps target card verbatim'

$badInactiveTitleCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2' -GlobalTitleCount 2),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1' -GlobalTitleCount 2)
)
$snap1E2 = New-FakeSnapshot -Cards $badInactiveTitleCards
$res1E2 = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap1E2 }.GetNewClosure())
Assert-Equal $res1E2.ReasonCode 'AMBIGUOUS_CARD_IDENTITY' '1E2: inactive card with GlobalTitleCount=2 must fail closed'

$badActiveTitleCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2' -GlobalTitleCount 3),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1' -GlobalTitleCount 1)
)
$snap1E3 = New-FakeSnapshot -Cards $badActiveTitleCards
$res1E3 = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap1E3 }.GetNewClosure())
Assert-Equal $res1E3.ReasonCode 'AMBIGUOUS_CARD_IDENTITY' '1E3: active card with GlobalTitleCount=3 must fail closed'

# 1F: Deterministic 3rd tie-breaker (NormalizedAccount asc) when Minutes and Remaining tie
$tiedCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardD4Half -BoundAccountRaw 'alpha.tied@example.invalid' -IsActive $false -IdTag 'al'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'zulu.tied@example.invalid'  -IsActive $false -IdTag 'zu')
)
$snap1F = New-FakeSnapshot -Cards $tiedCards
$tiedOrder1 = @(
    (New-FakeCandidate -Account 'zulu.tied@example.invalid'  -Remaining 100 -Minutes ([int]::MaxValue) -Reset ''),
    (New-FakeCandidate -Account 'alpha.tied@example.invalid' -Remaining 100 -Minutes ([int]::MaxValue) -Reset '')
)
$tiedOrder2 = @(
    (New-FakeCandidate -Account 'alpha.tied@example.invalid' -Remaining 100 -Minutes ([int]::MaxValue) -Reset ''),
    (New-FakeCandidate -Account 'zulu.tied@example.invalid'  -Remaining 100 -Minutes ([int]::MaxValue) -Reset '')
)
$res1F1 = Invoke-ReadOnlyCandidateCardMapping -Candidates $tiedOrder1 -SnapshotProvider ({ param($n) $snap1F }.GetNewClosure())
$res1F2 = Invoke-ReadOnlyCandidateCardMapping -Candidates $tiedOrder2 -SnapshotProvider ({ param($n) $snap1F }.GetNewClosure())
Assert-Equal $res1F1.Status 'MAPPED' '1F1: tied order [z,a] maps'
Assert-Equal $res1F1.CardName $cardD4Half '1F1: deterministic tie-breaker picks alpha regardless of input order'
Assert-Equal $res1F2.CardName $cardD4Half '1F2: deterministic tie-breaker picks alpha for [a,z] too'

# ==============================================================================
# GROUP 2: Missing / Not Found & No Short-Prefix Guessing
# ==============================================================================
# 2A: Unbound card named with _a1 suffix MUST NEVER match candidate starting with a1...
$noEmailMaCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid' -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw ''                         -IsActive $false -IdTag 'a1')
)
$snap2A = New-FakeSnapshot -Cards $noEmailMaCards
$cands2A = @( (New-FakeCandidate -Account 'alpha.synth@example.invalid' -Remaining 70 -Minutes 15 -Reset '15m') )
$res2A = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands2A -SnapshotProvider ({ param($n) $snap2A }.GetNewClosure())
Assert-Equal $res2A.Status 'FAILED' '2A: unbound _a1 card must NOT be guessed by suffix'
Assert-Equal $res2A.ReasonCode 'TARGET_CARD_NOT_FOUND' '2A: reason TARGET_CARD_NOT_FOUND'

# 2B: Top candidate missing from Codex cards must fail closed (do not silently jump to candidate #2)
$cands2B = @(
    (New-FakeCandidate -Account 'missing.top@example.invalid' -Remaining 80 -Minutes 10 -Reset '10m'),
    (New-FakeCandidate -Account 'alpha.synth@example.invalid'  -Remaining 90 -Minutes 90 -Reset '1h30m')
)
$res2B = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands2B -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res2B.Status 'FAILED' '2B: missing top candidate must fail closed without jumping to #2'
Assert-Equal $res2B.ReasonCode 'TARGET_CARD_NOT_FOUND' '2B: reason TARGET_CARD_NOT_FOUND'

# 2C: Empty candidate list fails closed
$res2C = Invoke-ReadOnlyCandidateCardMapping -Candidates @() -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res2C.Status 'FAILED' '2C: empty candidate list fails closed'
Assert-Equal $res2C.ReasonCode 'NO_ELIGIBLE_CANDIDATE' '2C: reason NO_ELIGIBLE_CANDIDATE'

# 2D: Candidate < 10% or masked email fails closed
$res2D1 = Invoke-ReadOnlyCandidateCardMapping -Candidates @( (New-FakeCandidate -Account 'alpha.synth@example.invalid' -Remaining 9 -Minutes 10) ) -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res2D1.ReasonCode 'NO_ELIGIBLE_CANDIDATE' '2D1: valid reading below default threshold filtered'

$res2D2 = Invoke-ReadOnlyCandidateCardMapping -Candidates @( (New-FakeCandidate -Account 'alpha***@example.invalid' -Remaining 50 -Minutes 10) ) -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res2D2.ReasonCode 'INVALID_CANDIDATE' '2D2: masked candidate email rejected'

# 2E: Top candidate matches active account (case variant) fails closed
$res2E = Invoke-ReadOnlyCandidateCardMapping -Candidates @( (New-FakeCandidate -Account 'ACTIVEB2@EXAMPLE.INVALID' -Remaining 50 -Minutes 10) ) -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res2E.Status 'FAILED' '2E: active account as top candidate must fail closed'
Assert-Equal $res2E.ReasonCode 'CANDIDATE_MATCHES_ACTIVE_ACCOUNT' '2E: reason CANDIDATE_MATCHES_ACTIVE_ACCOUNT'

# 2F: Active card is an unbound API card (0 emails) -> fail closed
$apiActiveCards = @(
    (New-FakeCard -CardName $cardApi    -BoundAccountRaw ''                           -IsActive $true  -IdTag 'api'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1')
)
$snap2F = New-FakeSnapshot -Cards $apiActiveCards
$res2F = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap2F }.GetNewClosure())
Assert-Equal $res2F.Status 'FAILED' '2F: unbound active card must fail closed'
Assert-Equal $res2F.ReasonCode 'ACTIVE_CARD_UNBOUND_OR_AMBIGUOUS' '2F: reason ACTIVE_CARD_UNBOUND_OR_AMBIGUOUS'

# ==============================================================================
# GROUP 3: Duplicate & Ambiguous Bindings
# ==============================================================================
# 3A: Half-width and full-width cards both bound to the same normalized account (even if one is offscreen)
$dupTargetCards = @(
    (New-FakeCard -CardName $cardB2Half               -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full               -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1_1'),
    (New-FakeCard -CardName 'OpenAI Official (T1) _a1' -BoundAccountRaw 'ALPHA.SYNTH@example.invalid' -IsActive $false -IdTag 'a1_2' -TitleIsOffscreen $true -EditIsOffscreen $true -SwitchIsOffscreen $true)
)
$snap3A = New-FakeSnapshot -Cards $dupTargetCards
$res3A = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap3A }.GetNewClosure())
Assert-Equal $res3A.Status 'FAILED' '3A: duplicate bound account across two cards must fail closed'
Assert-Equal $res3A.ReasonCode 'DUPLICATE_BOUND_ACCOUNT' '3A: reason DUPLICATE_BOUND_ACCOUNT'

# 3B: Duplicate bound account on two non-target cards still fails closed (polluted inventory)
$dupOtherCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1'),
    (New-FakeCard -CardName $cardD4Half -BoundAccountRaw 'other.dup@example.invalid'  -IsActive $false -IdTag 'd1'),
    (New-FakeCard -CardName $cardD4Full -BoundAccountRaw 'other.dup@example.invalid'  -IsActive $false -IdTag 'd2')
)
$snap3B = New-FakeSnapshot -Cards $dupOtherCards
$res3B = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap3B }.GetNewClosure())
Assert-Equal $res3B.ReasonCode 'DUPLICATE_BOUND_ACCOUNT' '3B: duplicate on unrelated cards fails closed'

# 3C: Single card row exposes two @-containing nodes -> ambiguous binding
$twoAtCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1' -AtNodeCount 2)
)
$snap3C = New-FakeSnapshot -Cards $twoAtCards
$res3C = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap3C }.GetNewClosure())
Assert-Equal $res3C.ReasonCode 'AMBIGUOUS_CARD_BINDING' '3C: multiple @ nodes in one card row fails closed'

# 3D: Masked / truncated email (ellipsis) or non-Text control fails closed
$maskedCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'                -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw ("alpha${ellipsis}@example.invalid")       -IsActive $false -IdTag 'a1')
)
$snap3D = New-FakeSnapshot -Cards $maskedCards
$res3D = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap3D }.GetNewClosure())
Assert-Equal $res3D.ReasonCode 'AMBIGUOUS_OR_MASKED_CARD_BINDING' '3D: truncated email on card fails closed'

# 3E: Duplicate exact card name fails closed
$dupNameCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'    -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid'  -IsActive $false -IdTag 'a1_1'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'other.card@example.invalid'  -IsActive $false -IdTag 'a1_2')
)
$snap3E = New-FakeSnapshot -Cards $dupNameCards
$res3E = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap3E }.GetNewClosure())
Assert-Equal $res3E.ReasonCode 'DUPLICATE_CARD_NAME' '3E: duplicate exact card name fails closed'

# 3F: Duplicate normalized candidate in input candidate list (case variant) fails closed
$dupCands = @(
    (New-FakeCandidate -Account 'alpha.synth@example.invalid' -Remaining 50 -Minutes 30),
    (New-FakeCandidate -Account 'ALPHA.SYNTH@example.invalid' -Remaining 50 -Minutes 30)
)
$res3F = Invoke-ReadOnlyCandidateCardMapping -Candidates $dupCands -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure())
Assert-Equal $res3F.ReasonCode 'DUPLICATE_CANDIDATE_ACCOUNT' '3F: duplicate candidate accounts fail closed'

# 3G: Malformed card state (both active=1 and switch=1, or non-direct switch child)
$badStateCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1' -SwitchIsDirectRowChild $false)
)
$snap3G = New-FakeSnapshot -Cards $badStateCards
$res3G = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap3G }.GetNewClosure())
Assert-Equal $res3G.ReasonCode 'MALFORMED_CARD_ROW_STATE' '3G: non-direct switch child fails closed'

# 3H: Stray global email node outside card row (GlobalAccountCount=2) fails closed
$strayEmailCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1' -GlobalAccountCount 2)
)
$snap3H = New-FakeSnapshot -Cards $strayEmailCards
$res3H = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap3H }.GetNewClosure())
Assert-Equal $res3H.ReasonCode 'DUPLICATE_BOUND_ACCOUNT' '3H: stray duplicate email node on page fails closed'

# ==============================================================================
# GROUP 4: Stale / Invalid References & Window / Page Guards
# ==============================================================================
# 4A: ElementNotAvailableException during Snapshot 1 or Snapshot 2 -> STALE_UIA_REFERENCE
$res4A1 = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider {
    param($n)
    throw (New-Object System.Windows.Automation.ElementNotAvailableException 'simulated stale UIA node')
}
Assert-Equal $res4A1.ReasonCode 'STALE_UIA_REFERENCE' '4A1: ElementNotAvailableException in Snap 1 -> STALE_UIA_REFERENCE'

$res4A2 = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({
    param($n)
    if ($n -eq 1) { return $snap1A }
    throw (New-Object System.Windows.Automation.ElementNotAvailableException 'stale on recheck')
}.GetNewClosure())
Assert-Equal $res4A2.ReasonCode 'STALE_UIA_REFERENCE' '4A2: ElementNotAvailableException in Snap 2 -> STALE_UIA_REFERENCE'

$res4A3 = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({
    param($n)
    if ($n -eq 1) { return $snap1A }
    throw (New-Object System.Runtime.InteropServices.COMException 'simulated UIA COM failure')
}.GetNewClosure())
Assert-Equal $res4A3.ReasonCode 'STALE_UIA_REFERENCE' '4A3: COMException in Snap 2 -> STALE_UIA_REFERENCE'

# 4B: Missing RuntimeId -> INVALID_UIA_REFERENCE
$missingRidCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1')
)
$missingRidCards[1].SwitchRuntimeId = ''
$snap4B = New-FakeSnapshot -Cards $missingRidCards
$res4B = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap4B }.GetNewClosure())
Assert-Equal $res4B.ReasonCode 'INVALID_UIA_REFERENCE' '4B: empty SwitchRuntimeId fails closed'

# 4C: Rogue / cross-process element PID -> INVALID_UIA_PROCESS_ID
$roguePidCards = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1' -SwitchProcessId 99999)
)
$snap4C = New-FakeSnapshot -Cards $roguePidCards
$res4C = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap4C }.GetNewClosure())
Assert-Equal $res4C.ReasonCode 'INVALID_UIA_PROCESS_ID' '4C: mismatched element PID fails closed'

# 4D: Window & page guards (IPC-only, minimized, multiple windows, Authorization Center)
Assert-ThrowsContaining -Action {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(31576) -TopWindows @(
        [pscustomobject]@{ Hwnd = 67288; ProcessId = 31576; ClassName = 'com.ccswitch.desktop-sic'; Title = 'com.ccswitch.desktop-siw'; IsVisible = $true; IsIconic = $false }
    )
} -ExpectedSubstring 'WINDOW_ERROR' -Message '4D1: IPC helper window only must be rejected'

Assert-ThrowsContaining -Action {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(31576) -TopWindows @(
        [pscustomobject]@{ Hwnd = 67290; ProcessId = 31576; ClassName = 'Tauri Window'; Title = 'CC Switch'; IsVisible = $true; IsIconic = $true }
    )
} -ExpectedSubstring 'WINDOW_ERROR' -Message '4D2: minimized Tauri Window must be rejected'

$authPageSnap = New-FakeSnapshot -Cards $baseCards -PageMarkers (New-FakePageMarkers -ChatGPTGroupCount 1 -RefreshQuotaButtonCount 21 -ActiveTextCount 0 -EditButtonCount 0)
$res4D3 = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $authPageSnap }.GetNewClosure())
Assert-Equal $res4D3.ReasonCode 'PAGE_ERROR' '4D3: Authorization Center page fails closed'

# ==============================================================================
# GROUP 5: State Changes Between Snapshot 1 and Snapshot 2 (and Pre-Refresh)
# ==============================================================================
# 5A: Active card switched between Snapshot 1 and Snapshot 2
$cards5A2 = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $false -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1'),
    (New-FakeCard -CardName $cardD4Half -BoundAccountRaw 'delta.half@example.invalid' -IsActive $true  -IdTag 'deh'),
    (New-FakeCard -CardName $cardD4Full -BoundAccountRaw 'delta.full@example.invalid' -IsActive $false -IdTag 'def'),
    (New-FakeCard -CardName $cardApi    -BoundAccountRaw ''                           -IsActive $false -IdTag 'api')
)
$snap5A2 = New-FakeSnapshot -Cards $cards5A2
$res5A = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({
    param($n) if ($n -eq 1) { return $snap1A } else { return $snap5A2 }
}.GetNewClosure())
Assert-Equal $res5A.ReasonCode 'UI_STATE_CHANGED_ACTIVE_CARD' '5A: active card drift between Snap 1 and Snap 2 fails closed'

# 5B: Target card becomes active between Snapshot 1 and Snapshot 2
$cards5B2 = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $false -IdTag 'b2'),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $true  -IdTag 'a1'),
    (New-FakeCard -CardName $cardD4Half -BoundAccountRaw 'delta.half@example.invalid' -IsActive $false -IdTag 'deh'),
    (New-FakeCard -CardName $cardD4Full -BoundAccountRaw 'delta.full@example.invalid' -IsActive $false -IdTag 'def'),
    (New-FakeCard -CardName $cardApi    -BoundAccountRaw ''                           -IsActive $false -IdTag 'api')
)
$snap5B2 = New-FakeSnapshot -Cards $cards5B2
$res5B = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({
    param($n) if ($n -eq 1) { return $snap1A } else { return $snap5B2 }
}.GetNewClosure())
Assert-Equal $res5B.Status 'FAILED' '5B: target becoming active mid-scan fails closed'
Assert-True ($res5B.ReasonCode -ceq 'UI_STATE_CHANGED_ACTIVE_CARD' -or $res5B.ReasonCode -ceq 'UI_STATE_CHANGED_TARGET_CARD') '5B: state-changed reason code'

# 5C: Target card name mutates full-width -> half-width between Snapshot 1 and Snapshot 2
$cards5C2 = @(
    (New-FakeCard -CardName $cardB2Half               -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2' -TitleIsOffscreen $true -EditIsOffscreen $true),
    (New-FakeCard -CardName 'OpenAI Official (T1) _a1' -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1'),
    (New-FakeCard -CardName $cardD4Half               -BoundAccountRaw 'delta.half@example.invalid' -IsActive $false -IdTag 'deh'),
    (New-FakeCard -CardName $cardD4Full               -BoundAccountRaw 'delta.full@example.invalid' -IsActive $false -IdTag 'def'),
    (New-FakeCard -CardName $cardApi                  -BoundAccountRaw ''                           -IsActive $false -IdTag 'api')
)
$snap5C2 = New-FakeSnapshot -Cards $cards5C2
$res5C = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({
    param($n) if ($n -eq 1) { return $snap1A } else { return $snap5C2 }
}.GetNewClosure())
Assert-Equal $res5C.ReasonCode 'UI_STATE_CHANGED_TARGET_CARD' '5C: full-width/half-width card name drift fails closed'

# 5D: Target card SwitchRuntimeId re-renders / changes between Snapshot 1 and Snapshot 2
$cards5D2 = @(
    (New-FakeCard -CardName $cardB2Half -BoundAccountRaw 'activeb2@example.invalid'   -IsActive $true  -IdTag 'b2' -TitleIsOffscreen $true -EditIsOffscreen $true),
    (New-FakeCard -CardName $cardA1Full -BoundAccountRaw 'alpha.synth@example.invalid' -IsActive $false -IdTag 'a1' -SwitchRuntimeId '42.sw.a1.NEW'),
    (New-FakeCard -CardName $cardD4Half -BoundAccountRaw 'delta.half@example.invalid' -IsActive $false -IdTag 'deh'),
    (New-FakeCard -CardName $cardD4Full -BoundAccountRaw 'delta.full@example.invalid' -IsActive $false -IdTag 'def'),
    (New-FakeCard -CardName $cardApi    -BoundAccountRaw ''                           -IsActive $false -IdTag 'api')
)
$snap5D2 = New-FakeSnapshot -Cards $cards5D2
$res5D = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({
    param($n) if ($n -eq 1) { return $snap1A } else { return $snap5D2 }
}.GetNewClosure())
Assert-Equal $res5D.ReasonCode 'UI_STATE_CHANGED_RUNTIME_ID' '5D: RuntimeId drift between Snap 1 and Snap 2 fails closed'

# 5E: Active card drifted during -RunCandidateRefresh (ExpectedPreRefreshActive mismatch)
$preActive = [pscustomobject]@{ CardName = $cardD4Half; BoundAccountNorm = 'delta.half@example.invalid' }
$res5E = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({ param($n) $snap1A }.GetNewClosure()) -ExpectedPreRefreshActive $preActive
Assert-Equal $res5E.ReasonCode 'UI_STATE_CHANGED_DURING_REFRESH' '5E: active card drift during refresh fails closed'

# 5F: Page navigates to Authorization Center before Snapshot 2
$res5F = Invoke-ReadOnlyCandidateCardMapping -Candidates $cands1A -SnapshotProvider ({
    param($n) if ($n -eq 1) { return $snap1A } else { return $authPageSnap }
}.GetNewClosure())
Assert-Equal $res5F.ReasonCode 'PAGE_ERROR' '5F: navigation away before Snap 2 fails closed'

# ==============================================================================
# GROUP 6: Security / Zero Raw-Email or Credential Leakage
# ==============================================================================
$serialized1A = ($res1A | ConvertTo-Json -Depth 4 -Compress)
Assert-True (-not $serialized1A.Contains('alpha.synth@example.invalid')) '6A1: result must not leak raw candidate email'
Assert-True (-not $serialized1A.Contains('activeb2@example.invalid'))   '6A2: result must not leak raw active email'
Assert-True ($res1A.AccountSha256Prefix -cmatch '^[0-9a-f]{12}$')       '6A3: result exposes 12-hex non-reversible SHA-256 prefix'
Assert-True ($res1A.ActiveAccountSha256Prefix -cmatch '^[0-9a-f]{12}$') '6A4: result exposes active 12-hex SHA-256 prefix'
$wrongTab = New-FakePageMarkers
$wrongTab.CodexSelected = $false
Assert-ThrowsContaining { Assert-CodexCardPage $wrongTab } 'not selected' 'Wrong provider tab blocked'
$settle=@{ Reads=0 }
$stable=Wait-CcStableCardSnapshot -ReadSnapshot {
    $settle.Reads++
    if ($settle.Reads -le 2) { throw 'PAGE_ERROR:UIA tree not yet mounted' }
    return $snap1A
} -Attempts 5 -DelayMs 0
Assert-Equal $settle.Reads 4 'Readiness requires two matching snapshots'
Assert-Equal $stable.ActiveCard.CardName $cardB2Half 'Stable active card'
Assert-ThrowsContaining {Wait-CcStableCardSnapshot {throw 'PAGE_ERROR:An edit dialog/form appears open'} -Attempts 2 -DelayMs 0} 'edit dialog' 'No navigation while dialog is open'
Assert-ThrowsContaining {Wait-CcStableCardSnapshot {throw 'PAGE_ERROR:pending'} -Attempts 2 -DelayMs 0} 'Stable Codex page' 'No unbounded polling'
$replaced=$snap1A.PSObject.Copy()
$replaced.WindowHwnd=$stable.WindowHwnd+1
$replaced.RootNativeHwnd=$replaced.WindowHwnd
Assert-ThrowsContaining {Wait-CcStableCardSnapshot { $replaced } -Expected $stable -Attempts 2 -DelayMs 0} 'UI_STATE_CHANGED_DURING_REFRESH' 'Window replacement refused'
Assert-ThrowsContaining {Wait-CcStableCardSnapshot {throw 'DUPLICATE_CARD_NAME:simulated'} -Attempts 2 -DelayMs 0} 'DUPLICATE_CARD_NAME' 'Ambiguity refused immediately'
& {
    . (Join-Path $scriptsDir 'cc-candidate-refresh-windowfix.readonly.ps1') -LoadFunctionsOnly
    Assert-True (Test-CcRefreshRowsStable @('1|ready','0|expired') @('1|ready','0|expired')) 'One disabled row does not block healthy controls'
    Assert-True (Test-CcRefreshRowsStable @('1|only') @('1|only')) 'Single control survives PS enumeration'
    Assert-True (!(Test-CcRefreshRowsStable @() @())) 'Empty phase does not settle'
    Assert-True (!(Test-CcRefreshRowsStable @('0|busy') @('0|busy'))) 'Do not accept all disabled'
    Assert-True (!(Test-CcRefreshRowsStable @('0|busy') @('1|busy'))) 'Enabled transition needs another observation'
    Assert-True (!(Test-CcRefreshRowsStable @('1|old') @('1|new'))) 'Renamed row is not stable'
    Assert-True (!(Test-CcRefreshRowsStable @('1|a') @('1|a','1|b'))) 'Growing list is not stable'
}
# A populated list and a genuinely empty refresh must produce different retry decisions.
$read = { param($n) $snap1A }
foreach ($cutoff in 1,5,6,9,10,11,99,100) {
    foreach ($pct in @(0,($cutoff-1),$cutoff,100)) {
        $card=$cands1A[1].PSObject.Copy(); $card.Remaining=$pct
        $got=Invoke-ReadOnlyCandidateCardMapping -Candidates @($card) -SnapshotProvider $read -MinimumRemaining $cutoff -FromRefresh
        if ($pct -ge $cutoff) {
            Assert-Equal $got.Status 'MAPPED' "Fresh $pct reaches minimum $cutoff"
            Assert-Equal $got.CandidateRemaining $pct "Preserve exact percentage $pct"
        } else {
            Assert-Equal $got.ReasonCode 'NO_ELIGIBLE_CANDIDATE' "Reading $pct below $cutoff"
            Assert-True (!$got.EmptyRefresh) 'Low quota is not a failed refresh'
        }
    }
}
$zero=Invoke-ReadOnlyCandidateCardMapping -Candidates @() -SnapshotProvider $read -FromRefresh
Assert-True $zero.EmptyRefresh 'Only an empty, successfully queried candidate list permits recovery'
foreach ($bad in @(-1,101,'oops')) {
    $card=$cands1A[1].PSObject.Copy(); $card.Remaining=$bad
    $res=Invoke-ReadOnlyCandidateCardMapping -Candidates @($card) -SnapshotProvider $read -MinimumRemaining 1 -FromRefresh
    Assert-Equal $res.ReasonCode 'INVALID_CANDIDATE' 'Bad quota is invalid under any policy'
}
$window=[pscustomobject]@{Hwnd=888;ProcessId=444;Title='CC Switch';ClassName='Tauri Window'}
Assert-CcRestoreIdentity @($window) 888 444
Assert-ThrowsContaining {Assert-CcRestoreIdentity @($window) 999 444} 'WINDOW_ERROR' 'Stop on replaced handle'
Assert-ThrowsContaining {Assert-CcRestoreIdentity @($window) 888 555} 'WINDOW_ERROR' 'Stop on replaced PID'
Assert-ThrowsContaining {Assert-CcRestoreIdentity @() 888 444} 'WINDOW_ERROR' 'Stop on window disappearance'
Assert-ThrowsContaining {Assert-CcRestoreIdentity @($window,$window) 888 444} 'WINDOW_ERROR' 'Ambiguous window after restore'

Write-Output "ALL $($script:PassedAssertions) READ-ONLY CANDIDATE-TO-CARD MAPPING OFFLINE SYNTHETIC ASSERTIONS PASSED (OFFLINE SYNTHETIC TEST ONLY; NO REAL CC SWITCH OR CREDENTIALS TOUCHED)."
exit 0
