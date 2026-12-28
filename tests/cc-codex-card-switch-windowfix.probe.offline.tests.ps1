# Pure Offline Synthetic Tests for tests\cc-codex-card-switch-windowfix.probe.ps1
# Covers window targeting (0, multiple, IPC helper windows, minimized, hidden, wrong class/title, valid)
# and Codex card page verification (empty tree, Authorization Center, edit modal, ambiguous active badge, valid).
# NEVER touches real CC Switch, real windows, -Apply, accounts, credentials, or network.
# Pure 7-bit ASCII source.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptsDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'
if (-not (Test-Path -LiteralPath $scriptsDir)) { $scriptsDir = $PSScriptRoot }

. (Join-Path $scriptsDir 'cc-codex-card-switch-windowfix.probe.ps1') -LoadFunctionsOnly

$script:Passed = 0
function Assert-True([bool]$Cond, [string]$Msg) {
    if (-not $Cond) { throw "ASSERTION FAILED: $Msg" }
    $script:Passed++
}

function Assert-Throws([scriptblock]$Block, [string]$ExpectedPattern, [string]$Msg) {
    $threw = $false
    $errMsg = ''
    try {
        [void](& $Block)
    } catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }
    Assert-True $threw "$Msg (expected throw, but succeeded)"
    if (-not [string]::IsNullOrEmpty($ExpectedPattern)) {
        Assert-True ($errMsg -match $ExpectedPattern) "$Msg (error '$errMsg' did not match '$ExpectedPattern')"
    }
}

function New-WinMock {
    param(
        [long]$Hwnd,
        [int]$ProcessId = 40001,
        [string]$ClassName = 'Tauri Window',
        [string]$Title = 'CC Switch',
        [bool]$IsVisible = $true,
        [bool]$IsIconic = $false
    )
    return [ordered]@{
        Hwnd      = $Hwnd
        ProcessId = $ProcessId
        ClassName = $ClassName
        Title     = $Title
        IsVisible = $IsVisible
        IsIconic  = $IsIconic
    }
}

# Standard IPC/helper windows observed on cc-switch
$ipcHelpers = @(
    (New-WinMock -Hwnd 0x20001 -ClassName 'com.ccswitch.desktop-sic' -Title 'com.ccswitch.desktop-siw' -IsVisible $true  -IsIconic $false),
    (New-WinMock -Hwnd 0x20002 -ClassName 'Tao Thread Event Target'  -Title ''                         -IsVisible $true  -IsIconic $false),
    (New-WinMock -Hwnd 0x20003 -ClassName 'tray_icon_app'            -Title ''                         -IsVisible $false -IsIconic $false),
    (New-WinMock -Hwnd 0x20004 -ClassName 'IME'                      -Title 'Default IME'              -IsVisible $false -IsIconic $false)
)

# ============================================================================
# GROUP 1: Window Selection Tests (Select-UniqueCcSwitchTauriWindow)
# ============================================================================

# 1. Zero cc-switch processes -> rejected
Assert-Throws { Select-UniqueCcSwitchTauriWindow -CcSwitchPids @() -TopWindows @() } 'exactly one cc-switch process' 'Zero processes must fail'

# 2. Multiple cc-switch processes -> rejected
Assert-Throws {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001, 40002) -TopWindows @(
        (New-WinMock -Hwnd 0x30001 -ProcessId 40001)
    )
} 'exactly one cc-switch process' 'Multiple processes must fail'

# 3. Zero windows for single PID -> rejected
Assert-Throws { Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows @() } 'No Tauri Window' 'Zero windows must fail'

# 4. IPC / helper windows ONLY (exact com.ccswitch.desktop-sic trap) -> rejected
Assert-Throws { Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows $ipcHelpers } 'No Tauri Window' 'IPC helper windows alone must fail'

# 5. Minimized Tauri Window alongside IPC helpers (exact real observed scenario!) -> rejected
Assert-Throws {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows ($ipcHelpers + @(
        (New-WinMock -Hwnd 0x30005 -IsVisible $true -IsIconic $true)
    ))
} 'minimized' 'Minimized Tauri Window must fail'

# 6. Hidden (tray) Tauri Window alongside IPC helpers -> rejected
Assert-Throws {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows ($ipcHelpers + @(
        (New-WinMock -Hwnd 0x30006 -IsVisible $false -IsIconic $false)
    ))
} 'not visible' 'Hidden Tauri Window must fail'

# 7. Multiple Tauri Window / CC Switch windows (2 visible) -> rejected
Assert-Throws {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows @(
        (New-WinMock -Hwnd 0x30007),
        (New-WinMock -Hwnd 0x30008)
    )
} 'Multiple Tauri Window' 'Two visible Tauri Windows must fail'

# 8. Multiple Tauri Window / CC Switch windows (1 visible + 1 minimized) -> rejected
Assert-Throws {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows @(
        (New-WinMock -Hwnd 0x30007 -IsVisible $true -IsIconic $false),
        (New-WinMock -Hwnd 0x30008 -IsVisible $true -IsIconic $true)
    )
} 'Multiple Tauri Window' 'Visible plus minimized Tauri Window must fail'

# 9. Wrong class or wrong title or wrong PID -> rejected
Assert-Throws {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows @(
        (New-WinMock -Hwnd 0x30009 -ClassName 'Chrome_WidgetWin_1' -Title 'CC Switch'),
        (New-WinMock -Hwnd 0x3000A -ClassName 'Tauri Window'       -Title 'Other App'),
        (New-WinMock -Hwnd 0x3000B -ProcessId 99999 -ClassName 'Tauri Window' -Title 'CC Switch')
    )
} 'No Tauri Window' 'Wrong class/title/PID must be ignored and fail'

# 10. Zero HWND on matched window -> rejected
Assert-Throws {
    Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows @(
        (New-WinMock -Hwnd 0)
    )
} 'invalid zero handle' 'Zero HWND must fail'

# 11. Valid: unique visible non-minimized Tauri Window / CC Switch alongside IPC helpers (arbitrary dynamic HWND, no fixed handle!)
$picked1 = Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(40001) -TopWindows ($ipcHelpers + @(
    (New-WinMock -Hwnd 0x998877 -ProcessId 40001 -ClassName 'Tauri Window' -Title 'CC Switch' -IsVisible $true -IsIconic $false)
))
Assert-True ($picked1.Hwnd -eq 0x998877 -and $picked1.ClassName -ceq 'Tauri Window' -and $picked1.Title -ceq 'CC Switch') 'Must pick exact visible non-minimized Tauri Window ignoring IPC helpers'

$picked2 = Select-UniqueCcSwitchTauriWindow -CcSwitchPids @(55555) -TopWindows @(
    (New-WinMock -Hwnd 0x112233 -ProcessId 55555 -ClassName 'com.ccswitch.desktop-sic' -Title 'com.ccswitch.desktop-siw'),
    (New-WinMock -Hwnd 0x445566 -ProcessId 55555 -ClassName 'Tauri Window' -Title 'CC Switch')
)
Assert-True ($picked2.Hwnd -eq 0x445566) 'Must work dynamically for any PID/HWND (no fixed handle)'

# ============================================================================
# GROUP 2: Codex Card Page Verification Tests (Assert-CodexCardPage)
# ============================================================================

function New-Markers {
    param(
        [int]$Total = 350,
        [int]$CodexNav = 1,
        [int]$ChatGPTGrp = 0,
        [int]$RefreshBtn = 0,
        [int]$ActiveTxt = 1,
        [int]$EditBtn = 8,
        [int]$SaveBtn = 0,
        [int]$CancelBtn = 0,
        [int]$LoginMethod = 0
    )
    return [ordered]@{
        CodexSelected           = $true
        TotalDescendants        = $Total
        CodexNavButtonCount     = $CodexNav
        ChatGPTGroupCount       = $ChatGPTGrp
        RefreshQuotaButtonCount = $RefreshBtn
        ActiveTextCount         = $ActiveTxt
        EditButtonCount         = $EditBtn
        SaveButtonCount         = $SaveBtn
        CancelButtonCount       = $CancelBtn
        LoginMethodCount        = $LoginMethod
    }
}

# 12. Empty UIA tree (0 descendants) -> rejected
Assert-Throws { Assert-CodexCardPage -PageMarkers (New-Markers -Total 0) } 'zero UIA descendants' 'Zero descendants must fail'

# 13. Authorization Center page (exact real observed failure: ChatGPTGrp=1, RefreshBtn=21, ActiveTxt=0, EditBtn=0) -> rejected
Assert-Throws { Assert-CodexCardPage -PageMarkers (New-Markers -Total 400 -ChatGPTGrp 1 -RefreshBtn 21 -ActiveTxt 0 -EditBtn 0 -LoginMethod 1) } 'Authorization Center' 'Authorization Center page must fail'

# 14. Edit modal open (Save/Cancel/LoginMethod present) -> rejected
Assert-Throws { Assert-CodexCardPage -PageMarkers (New-Markers -SaveBtn 1 -CancelBtn 1 -LoginMethod 1) } 'edit dialog' 'Open edit modal must fail'

# 15. Missing or duplicate Codex nav button -> rejected
Assert-Throws { Assert-CodexCardPage -PageMarkers (New-Markers -CodexNav 0) } 'Codex navigation marker' 'Missing Codex nav must fail'
Assert-Throws { Assert-CodexCardPage -PageMarkers (New-Markers -CodexNav 2) } 'Codex navigation marker' 'Duplicate Codex nav must fail'

# 16. Missing or duplicate active-card marker -> rejected
Assert-Throws { Assert-CodexCardPage -PageMarkers (New-Markers -ActiveTxt 0) } 'exactly one active-card marker' 'Zero active markers must fail'
Assert-Throws { Assert-CodexCardPage -PageMarkers (New-Markers -ActiveTxt 2) } 'exactly one active-card marker' 'Duplicate active markers must fail'

# 17. Zero edit buttons on card list -> rejected
Assert-Throws { Assert-CodexCardPage -PageMarkers (New-Markers -EditBtn 0) } 'No provider card edit buttons' 'Zero edit buttons must fail'

# 18. Valid Codex card list page -> succeeds
Assert-CodexCardPage -PageMarkers (New-Markers)
$script:Passed++
$other = New-Markers
$other.CodexSelected = $false
Assert-Throws { Assert-CodexCardPage $other } 'not selected' 'Wrong selected tab rejected'
$expect = [ordered]@{ WindowHwnd=123; WindowProcessId=4; ActiveCardName='old'; ActiveAccountSha256Prefix='aaaa'
    ActiveRowRuntimeId='r1';CardName='new';AccountSha256Prefix='bbbb';RowRuntimeId='r2';TitleRuntimeId='t'
    EditRuntimeId='e';AccountRuntimeId='a';SwitchRuntimeId='s' }
Assert-CcFinalBinding $expect $expect
foreach ($key in $expect.Keys) {
    $drift = @{} + $expect
    $drift[$key] = 'changed'
    Assert-Throws { Assert-CcFinalBinding $expect $drift } 'SWITCH_IDENTITY_CHANGED' "Drift: $key"
}
$probeWin=New-WinMock -Hwnd 123 -ProcessId 4
Assert-CcProbeWindow $probeWin 123 4
Assert-Throws { Assert-CcProbeWindow $probeWin 124 4 } 'SWITCH_IDENTITY_CHANGED' 'Window replaced before restore'
Assert-Throws { Assert-CcProbeWindow $probeWin 123 5 } 'SWITCH_IDENTITY_CHANGED' 'Owner changed after restore'
Assert-Throws { Assert-CcProbeWindow (New-WinMock -Hwnd 123 -ProcessId 4 -Title 'Other') 123 4 } 'SWITCH_IDENTITY_CHANGED' 'Caption drift'
Assert-Throws { Assert-CcProbeWindow $null 123 4 } 'SWITCH_IDENTITY_CHANGED' 'Window lost'

"ALL $($script:Passed) WINDOW-FIX PROBE OFFLINE SYNTHETIC ASSERTIONS PASSED (OFFLINE SYNTHETIC TEST ONLY; NO REAL CC SWITCH TOUCHED)."
exit 0
