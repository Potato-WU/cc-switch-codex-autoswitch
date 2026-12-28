# Pure offline synthetic unit tests for tests\cc-codex-auto-switch-and-restart.ps1
# Covers:
#   - Group 1: Active 5h quota parsing, >=10% stop, <10% proceed, -ForceCheck, unverified cache rejection
#   - Group 2: Safe dry-run default, -ConfirmTargetCard full/half-width strict binding, interactive reject/expire, pre-switch drift
#   - Group 3: Switch failure/uncertain -> persistent latch on temp file + NO restart; next run blocked until ClearLatch; post-switch UI mismatch -> locked + NO restart
#   - Group 4: Targeted OpenAI.Codex desktop process-tree isolation (VS Code, Skydive, sandbox service, Chrome native host strictly protected), ambiguous roots, overlap guard, restart survivors / relaunch timeout
#   - Group 5: Full end-to-end happy path (switch + restart, and -SkipRestart) + zero raw email/credential leakage
# Touches NO real CC Switch window, NO real Codex process, NO auth.json, NO production files.
# Pure 7-bit ASCII source.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptsDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'
if (-not (Test-Path -LiteralPath $scriptsDir)) { $scriptsDir = $PSScriptRoot }
$scriptPath = Join-Path $scriptsDir 'cc-codex-auto-switch-and-restart.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) {
    throw "Script not found: $scriptPath"
}

. $scriptPath -LoadFunctionsOnly -ContinuationMode ExecResume -IncludeAbortedTasks -CandidateScriptPath 'synthetic-path'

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

function Assert-ThrowsContaining {
    param([scriptblock]$Action, [string]$ExpectedSubstring, [string]$Message)
    $threw = $false; $msg = ''
    try { & $Action } catch { $threw = $true; $msg = $_.Exception.Message }
    if (-not $threw) { throw "ASSERTION FAILED: $Message (Did not throw)" }
    if (-not $msg.Contains($ExpectedSubstring)) { throw "ASSERTION FAILED: $Message (Expected '$ExpectedSubstring', Actual '$msg')" }
    $script:PassedAssertions++
}

$fwOpen   = [string][char]0xFF08
$fwClose  = [string][char]0xFF09
$hoursW   = -join @([char]0x5C0F, [char]0x65F6)
$remainW  = -join @([char]0x5269, [char]0x4F59)
$exhaustW = -join @([char]0x5DF2, [char]0x7528, [char]0x5B8C)

$cardA1Full = "OpenAI Official${fwOpen}T1${fwClose}_a1"
$cardE5Full = "OpenAI Official${fwOpen}T1${fwClose}_e5"
$cardE5Half = 'OpenAI Official (T1) _e5'
$fakeInst   = 'C:\Program Files\WindowsApps\OpenAI.Codex_26.1218.6710.0_x64__2p2nqsd0c76g0'
$fakeExe    = "$fakeInst\app\ChatGPT.exe"
$fakeAumid  = 'OpenAI.Codex_2p2nqsd0c76g0!App'

$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("cc_auto_e5ain_test_" + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempDir -Force)

try {
    function New-TempLatch { return Join-Path $tempDir ("latch_" + [guid]::NewGuid().ToString('N') + '.json') }

    function New-DefaultMocks {
        param(
            [int]$ActivePct = 4,
            [bool]$FreshQuota = $true,
            [bool]$DesktopRunning = $true,
            [bool]$ApproveConfirm = $true,
            [int]$ConfirmDelaySec = 2,
            [int]$PreSwitchDelaySec = 1,
            [bool]$PreSwitchValid = $true,
            [bool]$SwitchOk = $true,
            [bool]$SwitchThrows = $false,
            [bool]$PostSwitchVerified = $true,
            [bool]$RestartOk = $true,
            [string]$RestartFailCode = 'LOCKED_RESTART_RELAUNCH_FAILED'
        )

        $state = [ordered]@{
            Clock              = [datetime]::SpecifyKind([datetime]'2026-12-27T15:00:00Z', [System.DateTimeKind]::Utc)
            MapCalls           = 0
            ConfirmCalls       = 0
            SwitchCalls        = 0
            PostSwitchCalls    = 0
            RestartCalls       = 0
            ActivePct          = $ActivePct
            FreshQuota         = $FreshQuota
            DesktopRunning     = $DesktopRunning
            ApproveConfirm     = $ApproveConfirm
            ConfirmDelaySec    = $ConfirmDelaySec
            PreSwitchDelaySec  = $PreSwitchDelaySec
            PreSwitchValid     = $PreSwitchValid
            SwitchOk           = $SwitchOk
            SwitchThrows       = $SwitchThrows
            PostSwitchVerified = $PostSwitchVerified
            RestartOk          = $RestartOk
            RestartFailCode    = $RestartFailCode
            CardMaFull         = $cardA1Full
            CardE5Full         = $cardE5Full
            FakeExe            = $fakeExe
            FakeAumid          = $fakeAumid
            TickCount          = 0
        }

        return [pscustomobject]@{
            State = $state
            ClockProvider = ({
                $state.TickCount++
                return $state.Clock
            }.GetNewClosure())
            ActiveQuotaProvider = ({
                return [pscustomobject]@{
                    ActiveCardName            = $state.CardMaFull
                    ActiveAccountSha256Prefix = '62a3a28b3183'
                    FiveHourRemaining         = $state.ActivePct
                    FreshRefreshVerified      = $state.FreshQuota
                }
            }.GetNewClosure())
            CandidateMapProvider = ({
                param($act)
                $state.MapCalls++
                return [pscustomobject]@{
                    Status                      = 'MAPPED'
                    ReasonCode                  = 'OK'
                    Detail                      = 'Synthetic exact match'
                    CardName                    = $state.CardE5Full
                    CardNameCodePoints          = 'OpenAI[U+0020]Official[U+FF08]T1[U+FF09]_e5'
                    ActiveCardName              = $state.CardMaFull
                    AccountSha256Prefix         = 'e776d2404d38'
                    ActiveAccountSha256Prefix   = '62a3a28b3183'
                    CandidateRemaining          = 76
                    CandidateReset              = '2h48m'
                    CandidateMinutes            = 168
                    ReadyForDirectVisibleSwitch = $true
                }
            }.GetNewClosure())
            CodexTreeProvider = ({
                return [pscustomobject]@{
                DesktopRunning = $state.DesktopRunning
                CreatedUtc = [datetime]'2026-01-01T00:00:00Z'
                    RootPid        = if ($state.DesktopRunning) { 13500 } else { 0 }
                    ExpectedExe    = $state.FakeExe
                    Aumid          = $state.FakeAumid
                    TreePids       = if ($state.DesktopRunning) { @(13500, 32788, 41748) } else { @() }
                    ProtectedPids  = @(28704, 50788, 7564)
                }
            }.GetNewClosure())
            ConfirmProvider = ({
                param($prop)
                $state.ConfirmCalls++
                $state.Clock = $state.Clock.AddSeconds($state.ConfirmDelaySec)
                return [pscustomobject]@{ Approved = $state.ApproveConfirm }
            }.GetNewClosure())
            PreSwitchVerifyProvider = ({
                param($m)
                return [pscustomobject]@{ StillValid = $state.PreSwitchValid; Detail = 'Synthetic pre-switch check' }
            }.GetNewClosure())
            SwitchInvokeProvider = ({
                param($m)
                $state.SwitchCalls++
                if ($state.SwitchThrows) { throw 'Simulated UIA COM exception mid-Invoke' }
                return [pscustomobject]@{ InvokedOk = $state.SwitchOk; Detail = 'Synthetic switch result' }
            }.GetNewClosure())
            PostSwitchVerifyProvider = ({
                param($m)
                $state.PostSwitchCalls++
                return [pscustomobject]@{ Verified = $state.PostSwitchVerified; Detail = 'Synthetic post-switch result' }
            }.GetNewClosure())
            CodexRestartProvider = ({
                param($tree)
                $state.RestartCalls++
                if ($state.RestartOk) {
                    return [pscustomobject]@{ RestartVerified = $true; NewRootPid = 44056; ReasonCode = 'OK'; Detail = 'Synthetic restart OK' }
                }
                return [pscustomobject]@{ RestartVerified = $false; NewRootPid = 0; ReasonCode = $state.RestartFailCode; Detail = 'Synthetic restart failure' }
            }.GetNewClosure())
        }
    }

    # ==========================================================================
    # GROUP 1: Quota Parsing & Threshold Gate
    # ==========================================================================
    Assert-Equal (Parse-FiveHourQuotaPercent -Label ("5 ${hoursW}${exhaustW}")) 0 '1-parse-0: exhausted parses to 0'
    Assert-Equal (Parse-FiveHourQuotaPercent -Label ("5 ${hoursW}${remainW} 7%")) 7 '1-parse-7: 7% parses to 7'
    Assert-Equal (Parse-FiveHourQuotaPercent -Label ("5 ${hoursW}${remainW} 100%")) 100 '1-parse-100: 100% parses to 100'
    Assert-ThrowsContaining -Action { Parse-FiveHourQuotaPercent -Label 'Weekly remaining 5%' } -ExpectedSubstring 'QUOTA_PARSE_ERROR' -Message '1-parse-weekly: weekly label must not parse as 5h'

    # 1A: Active 5h = 10% without -ForceCheck stops cleanly
    $m1A = New-DefaultMocks -ActivePct 10
    $r1A = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Full -LatchFilePath (New-TempLatch) `
        -ClockProvider $m1A.ClockProvider -ActiveQuotaProvider $m1A.ActiveQuotaProvider `
        -CandidateMapProvider $m1A.CandidateMapProvider -CodexTreeProvider $m1A.CodexTreeProvider `
        -ConfirmProvider $m1A.ConfirmProvider -PreSwitchVerifyProvider $m1A.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m1A.SwitchInvokeProvider -PostSwitchVerifyProvider $m1A.PostSwitchVerifyProvider `
        -CodexRestartProvider $m1A.CodexRestartProvider
    Assert-Equal $r1A.Status 'NO_SWITCH_NEEDED' '1A: 10% must not switch'
    Assert-Equal $m1A.State.MapCalls 0 '1A: must not scan candidates when >= 10%'
    Assert-Equal $m1A.State.SwitchCalls 0 '1A: 0 switches'
    Assert-Equal $m1A.State.RestartCalls 0 '1A: 0 restarts'

    # 1B: Active 5h = 50% WITH -ForceCheck proceeds in dry-run
    $m1B = New-DefaultMocks -ActivePct 50
    $r1B = Invoke-AutoSwitchAndRestartCore -ForceCheck -LatchFilePath (New-TempLatch) `
        -ClockProvider $m1B.ClockProvider -ActiveQuotaProvider $m1B.ActiveQuotaProvider `
        -CandidateMapProvider $m1B.CandidateMapProvider -CodexTreeProvider $m1B.CodexTreeProvider `
        -ConfirmProvider $m1B.ConfirmProvider -PreSwitchVerifyProvider $m1B.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m1B.SwitchInvokeProvider -PostSwitchVerifyProvider $m1B.PostSwitchVerifyProvider `
        -CodexRestartProvider $m1B.CodexRestartProvider
    Assert-Equal $r1B.Status 'DRY_RUN_READY' '1B: -ForceCheck allows dry-run when >= 10%'
    Assert-Equal $m1B.State.MapCalls 1 '1B: candidate mapping ran'
    Assert-Equal $m1B.State.SwitchCalls 0 '1B: dry-run 0 switches'

    # 1C: Unverified cached active quota rejected
    $m1C = New-DefaultMocks -ActivePct 2 -FreshQuota $false
    $r1C = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Full -LatchFilePath (New-TempLatch) `
        -ClockProvider $m1C.ClockProvider -ActiveQuotaProvider $m1C.ActiveQuotaProvider `
        -CandidateMapProvider $m1C.CandidateMapProvider -CodexTreeProvider $m1C.CodexTreeProvider `
        -ConfirmProvider $m1C.ConfirmProvider -PreSwitchVerifyProvider $m1C.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m1C.SwitchInvokeProvider -PostSwitchVerifyProvider $m1C.PostSwitchVerifyProvider `
        -CodexRestartProvider $m1C.CodexRestartProvider
    Assert-Equal $r1C.ReasonCode 'ACTIVE_QUOTA_NOT_FRESH' '1C: cached active quota must fail closed'
    Assert-Equal $m1C.State.SwitchCalls 0 '1C: 0 switches'

    # ==========================================================================
    # GROUP 2: Dry-Run & Confirmation Guards
    # ==========================================================================
    # 2A: Default dry-run returns exact verbatim full-width card name, 0 side effects
    $m2A = New-DefaultMocks -ActivePct 5
    $r2A = Invoke-AutoSwitchAndRestartCore -LatchFilePath (New-TempLatch) `
        -ClockProvider $m2A.ClockProvider -ActiveQuotaProvider $m2A.ActiveQuotaProvider `
        -CandidateMapProvider $m2A.CandidateMapProvider -CodexTreeProvider $m2A.CodexTreeProvider `
        -ConfirmProvider $m2A.ConfirmProvider -PreSwitchVerifyProvider $m2A.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m2A.SwitchInvokeProvider -PostSwitchVerifyProvider $m2A.PostSwitchVerifyProvider `
        -CodexRestartProvider $m2A.CodexRestartProvider
    Assert-Equal $r2A.Status 'DRY_RUN_READY' '2A: default dry-run ready'
    Assert-Equal $r2A.TargetCardName $cardE5Full '2A: verbatim full-width target card'
    Assert-Equal $r2A.CodexOldRootPid 13500 '2A: reports discovered Codex desktop root PID'
    Assert-Equal $m2A.State.SwitchCalls 0 '2A: 0 switches'
    Assert-Equal $m2A.State.RestartCalls 0 '2A: 0 restarts'

    # 2B: Half-width -ConfirmTargetCard rejected against full-width live target
    $m2B = New-DefaultMocks -ActivePct 5
    $r2B = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Half -LatchFilePath (New-TempLatch) `
        -ClockProvider $m2B.ClockProvider -ActiveQuotaProvider $m2B.ActiveQuotaProvider `
        -CandidateMapProvider $m2B.CandidateMapProvider -CodexTreeProvider $m2B.CodexTreeProvider `
        -ConfirmProvider $m2B.ConfirmProvider -PreSwitchVerifyProvider $m2B.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m2B.SwitchInvokeProvider -PostSwitchVerifyProvider $m2B.PostSwitchVerifyProvider `
        -CodexRestartProvider $m2B.CodexRestartProvider
    Assert-Equal $r2B.ReasonCode 'CONFIRMED_TARGET_MISMATCH' '2B: half-width vs full-width confirmation mismatch must abort'
    Assert-Equal $m2B.State.SwitchCalls 0 '2B: 0 switches'

    # 2C: Interactive confirmation rejected OR expired -> abort, 0 switches
    $m2C1 = New-DefaultMocks -ActivePct 5 -ApproveConfirm $false
    $r2C1 = Invoke-AutoSwitchAndRestartCore -Apply -LatchFilePath (New-TempLatch) `
        -ClockProvider $m2C1.ClockProvider -ActiveQuotaProvider $m2C1.ActiveQuotaProvider `
        -CandidateMapProvider $m2C1.CandidateMapProvider -CodexTreeProvider $m2C1.CodexTreeProvider `
        -ConfirmProvider $m2C1.ConfirmProvider -PreSwitchVerifyProvider $m2C1.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m2C1.SwitchInvokeProvider -PostSwitchVerifyProvider $m2C1.PostSwitchVerifyProvider `
        -CodexRestartProvider $m2C1.CodexRestartProvider
    Assert-Equal $r2C1.ReasonCode 'CONFIRMATION_REJECTED_OR_EXPIRED' '2C1: rejected confirmation aborts'
    Assert-Equal $m2C1.State.SwitchCalls 0 '2C1: 0 switches'

    $m2C2 = New-DefaultMocks -ActivePct 5 -ApproveConfirm $true -ConfirmDelaySec 150
    $r2C2 = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTimeoutSec 120 -LatchFilePath (New-TempLatch) `
        -ClockProvider $m2C2.ClockProvider -ActiveQuotaProvider $m2C2.ActiveQuotaProvider `
        -CandidateMapProvider $m2C2.CandidateMapProvider -CodexTreeProvider $m2C2.CodexTreeProvider `
        -ConfirmProvider $m2C2.ConfirmProvider -PreSwitchVerifyProvider $m2C2.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m2C2.SwitchInvokeProvider -PostSwitchVerifyProvider $m2C2.PostSwitchVerifyProvider `
        -CodexRestartProvider $m2C2.CodexRestartProvider
    Assert-Equal $r2C2.ReasonCode 'CONFIRMATION_REJECTED_OR_EXPIRED' '2C2: expired confirmation aborts'
    Assert-Equal $m2C2.State.SwitchCalls 0 '2C2: 0 switches'

    # 2D: Pre-switch UI drift after confirmation aborts cleanly with 0 switches
    $m2D = New-DefaultMocks -ActivePct 5 -PreSwitchValid $false
    $r2D = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Full -LatchFilePath (New-TempLatch) `
        -ClockProvider $m2D.ClockProvider -ActiveQuotaProvider $m2D.ActiveQuotaProvider `
        -CandidateMapProvider $m2D.CandidateMapProvider -CodexTreeProvider $m2D.CodexTreeProvider `
        -ConfirmProvider $m2D.ConfirmProvider -PreSwitchVerifyProvider $m2D.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m2D.SwitchInvokeProvider -PostSwitchVerifyProvider $m2D.PostSwitchVerifyProvider `
        -CodexRestartProvider $m2D.CodexRestartProvider
    Assert-Equal $r2D.ReasonCode 'PRE_SWITCH_STATE_DRIFT' '2D: pre-switch drift aborts'
    Assert-Equal $m2D.State.SwitchCalls 0 '2D: 0 switches'

    # ==========================================================================
    # GROUP 3: Switch Uncertainty, Post-Switch Failure & Persistent Latch
    # ==========================================================================
    # 3A: Switch throws -> persistent latch active, NO restart, next run blocked until cleared
    $latch3A = New-TempLatch
    $m3A = New-DefaultMocks -ActivePct 3 -SwitchThrows $true
    $r3A = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Full -LatchFilePath $latch3A `
        -ClockProvider $m3A.ClockProvider -ActiveQuotaProvider $m3A.ActiveQuotaProvider `
        -CandidateMapProvider $m3A.CandidateMapProvider -CodexTreeProvider $m3A.CodexTreeProvider `
        -ConfirmProvider $m3A.ConfirmProvider -PreSwitchVerifyProvider $m3A.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m3A.SwitchInvokeProvider -PostSwitchVerifyProvider $m3A.PostSwitchVerifyProvider `
        -CodexRestartProvider $m3A.CodexRestartProvider
    Assert-Equal $r3A.Status 'UNKNOWN_LOCKED' '3A: switch exception produces UNKNOWN_LOCKED'
    Assert-Equal $r3A.ReasonCode 'LOCKED_SWITCH_UNCERTAIN' '3A: reason LOCKED_SWITCH_UNCERTAIN'
    Assert-True $r3A.LatchActive '3A: persistent latch must be active'
    Assert-Equal $m3A.State.RestartCalls 0 '3A: MUST NOT restart Codex after uncertain switch'

    # 3B: Subsequent run against same latch file is immediately blocked
    $m3B = New-DefaultMocks -ActivePct 3
    $r3B = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Full -LatchFilePath $latch3A `
        -ClockProvider $m3B.ClockProvider -ActiveQuotaProvider $m3B.ActiveQuotaProvider `
        -CandidateMapProvider $m3B.CandidateMapProvider -CodexTreeProvider $m3B.CodexTreeProvider `
        -ConfirmProvider $m3B.ConfirmProvider -PreSwitchVerifyProvider $m3B.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m3B.SwitchInvokeProvider -PostSwitchVerifyProvider $m3B.PostSwitchVerifyProvider `
        -CodexRestartProvider $m3B.CodexRestartProvider
    Assert-Equal $r3B.ReasonCode 'LATCHED_REQUIRES_MANUAL_CLEAR' '3B: active latch blocks next run'
    Assert-Equal $m3B.State.MapCalls 0 '3B: blocked before candidate scan'
    Assert-Equal $m3B.State.SwitchCalls 0 '3B: blocked before switch'

    # 3C: Clearing latch unblocks cleanly
    Clear-AutoSwitchLatchFile -Path $latch3A
    Assert-True (-not (Read-AutoSwitchLatchFile -Path $latch3A).IsLocked) '3C: cleared latch is unlocked'

    # 3D: Switch invokes OK but post-switch UI fails verification -> locked, NO restart
    $latch3D = New-TempLatch
    $m3D = New-DefaultMocks -ActivePct 3 -PostSwitchVerified $false
    $r3D = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Full -LatchFilePath $latch3D `
        -ClockProvider $m3D.ClockProvider -ActiveQuotaProvider $m3D.ActiveQuotaProvider `
        -CandidateMapProvider $m3D.CandidateMapProvider -CodexTreeProvider $m3D.CodexTreeProvider `
        -ConfirmProvider $m3D.ConfirmProvider -PreSwitchVerifyProvider $m3D.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m3D.SwitchInvokeProvider -PostSwitchVerifyProvider $m3D.PostSwitchVerifyProvider `
        -CodexRestartProvider $m3D.CodexRestartProvider
    Assert-Equal $r3D.ReasonCode 'LOCKED_POST_SWITCH_UNVERIFIED' '3D: unverified post-switch UI locks'
    Assert-True $r3D.LatchActive '3D: latch active'
    Assert-Equal $m3D.State.RestartCalls 0 '3D: MUST NOT restart Codex when post-switch UI unverified'

    # ==========================================================================
    # GROUP 4: Targeted Codex Desktop Process-Tree Isolation & Restart Failures
    # ==========================================================================
    $fakeProcTable = @(
        [pscustomobject]@{ ProcessId = 1908;  ParentProcessId = 4;     Name = 'services.exe';                    ExecutablePath = 'C:\Windows\System32\services.exe'; CommandLine = '' },
        [pscustomobject]@{ ProcessId = 7564;  ParentProcessId = 1908;  Name = 'codex-windows-sandbox-service.exe'; ExecutablePath = ''; CommandLine = '' },
        [pscustomobject]@{ ProcessId = 13500; ParentProcessId = 12768; Name = 'ChatGPT.exe';                     ExecutablePath = $fakeExe; CommandLine = "`"$fakeExe`"" },
        [pscustomobject]@{ ProcessId = 32788; ParentProcessId = 13500; Name = 'ChatGPT.exe';                     ExecutablePath = $fakeExe; CommandLine = "`"$fakeExe`" --type=utility" },
        [pscustomobject]@{ ProcessId = 41748; ParentProcessId = 32788; Name = 'codex.exe';                       ExecutablePath = "$fakeInst\app\resources\codex.exe"; CommandLine = 'app-server' },
        [pscustomobject]@{ ProcessId = 47480; ParentProcessId = 41748; Name = 'node_repl.exe';                   ExecutablePath = "$fakeInst\app\resources\cua_node\bin\node_repl.exe"; CommandLine = '' },
        [pscustomobject]@{ ProcessId = 3152;  ParentProcessId = 12768; Name = 'Code.exe';                        ExecutablePath = 'C:\Users\u\AppData\Local\Programs\Microsoft VS Code\Code.exe'; CommandLine = '' },
        [pscustomobject]@{ ProcessId = 28704; ParentProcessId = 3152;  Name = 'codex.exe';                       ExecutablePath = 'c:\Users\u\.vscode\extensions\openai.chatgpt-26\bin\codex.exe'; CommandLine = 'app-server' },
        [pscustomobject]@{ ProcessId = 40980; ParentProcessId = 12768; Name = 'Skydive.exe';                     ExecutablePath = 'C:\Users\u\AppData\Local\Skydive\Skydive.exe'; CommandLine = '' },
        [pscustomobject]@{ ProcessId = 50788; ParentProcessId = 40980; Name = 'codex.exe';                       ExecutablePath = "$fakeInst\app\resources\codex.exe"; CommandLine = 'app-server --listen stdio://' },
        [pscustomobject]@{ ProcessId = 27416; ParentProcessId = 2700;  Name = 'extension-host.exe';              ExecutablePath = "$fakeInst\app\resources\plugins\chrome\extension-host.exe"; CommandLine = 'codex-chrome-native-host.exe' }
    )

    # 4A: Strictly selects only PID 13500 subtree (4 PIDs) and isolates VS Code, Skydive, sandbox service, Chrome host
    $tree4A = Resolve-CodexDesktopTargetTree -AllProcesses $fakeProcTable -ExpectedInstallLocation $fakeInst -ExpectedAumid $fakeAumid
    Assert-True $tree4A.DesktopRunning '4A: desktop detected running'
    Assert-Equal $tree4A.RootPid 13500 '4A: root PID 13500'
    Assert-Equal ($tree4A.TreePids -join ',') '13500,32788,41748,47480' '4A: exact scoped descendant tree only'
    Assert-True ($tree4A.ProtectedPids -contains 28704) '4A: VS Code codex.exe protected'
    Assert-True ($tree4A.ProtectedPids -contains 50788) '4A: Skydive codex.exe protected'
    Assert-True ($tree4A.ProtectedPids -contains 7564)  '4A: sandbox service protected'
    Assert-True ($tree4A.ProtectedPids -contains 27416) '4A: Chrome native host protected'

    # 4B: Two desktop root processes -> AMBIGUOUS_CODEX_DESKTOP_ROOTS
    $dupRootsTable = $fakeProcTable + @(
        [pscustomobject]@{ ProcessId = 99001; ParentProcessId = 12768; Name = 'ChatGPT.exe'; ExecutablePath = $fakeExe; CommandLine = "`"$fakeExe`"" }
    )
    Assert-ThrowsContaining -Action {
        Resolve-CodexDesktopTargetTree -AllProcesses $dupRootsTable -ExpectedInstallLocation $fakeInst -ExpectedAumid $fakeAumid
    } -ExpectedSubstring 'AMBIGUOUS_CODEX_DESKTOP_ROOTS' -Message '4B: two desktop roots must fail closed'

    # 4C: Overlap safety guard if protected process appears as descendant of desktop root
    $overlapTable = $fakeProcTable + @(
        [pscustomobject]@{ ProcessId = 88888; ParentProcessId = 13500; Name = 'extension-host.exe'; ExecutablePath = 'C:\fake\extension-host.exe'; CommandLine = 'codex-chrome-native-host.exe' }
    )
    Assert-ThrowsContaining -Action {
        Resolve-CodexDesktopTargetTree -AllProcesses $overlapTable -ExpectedInstallLocation $fakeInst -ExpectedAumid $fakeAumid
    } -ExpectedSubstring 'PROTECTED_PROCESS_OVERLAP' -Message '4C: protected PID inside target tree must abort'

    # 4D: Restart relaunch failure persists lockout latch
    $latch4D = New-TempLatch
    $m4D = New-DefaultMocks -ActivePct 3 -RestartOk $false -RestartFailCode 'LOCKED_RESTART_RELAUNCH_FAILED'
    $r4D = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Full -LatchFilePath $latch4D `
        -ClockProvider $m4D.ClockProvider -ActiveQuotaProvider $m4D.ActiveQuotaProvider `
        -CandidateMapProvider $m4D.CandidateMapProvider -CodexTreeProvider $m4D.CodexTreeProvider `
        -ConfirmProvider $m4D.ConfirmProvider -PreSwitchVerifyProvider $m4D.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m4D.SwitchInvokeProvider -PostSwitchVerifyProvider $m4D.PostSwitchVerifyProvider `
        -CodexRestartProvider $m4D.CodexRestartProvider
    Assert-Equal $r4D.ReasonCode 'LOCKED_RESTART_RELAUNCH_FAILED' '4D: restart failure locks'
    Assert-True ($r4D.SwitchInvoked -and $r4D.PostSwitchUiVerified -and $r4D.RestartInvoked -and (-not $r4D.RestartVerified) -and $r4D.LatchActive) '4D: accurate partial-completion flags'

    # ==========================================================================
    # GROUP 5: End-to-End Synthetic Happy Path & Zero Secret Leakage
    # ==========================================================================
    # 5A: Full switch + restart verified, latch cleared, SessionContinuationVerified=$false
    $latch5A = New-TempLatch
    $m5A = New-DefaultMocks -ActivePct 4
    $r5A = Invoke-AutoSwitchAndRestartCore -Apply -ConfirmTargetCard $cardE5Full -LatchFilePath $latch5A `
        -ClockProvider $m5A.ClockProvider -ActiveQuotaProvider $m5A.ActiveQuotaProvider `
        -CandidateMapProvider $m5A.CandidateMapProvider -CodexTreeProvider $m5A.CodexTreeProvider `
        -ConfirmProvider $m5A.ConfirmProvider -PreSwitchVerifyProvider $m5A.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m5A.SwitchInvokeProvider -PostSwitchVerifyProvider $m5A.PostSwitchVerifyProvider `
        -CodexRestartProvider $m5A.CodexRestartProvider
    Assert-Equal $r5A.Status 'SWITCH_AND_RESTART_VERIFIED' '5A: full happy path verified'
    Assert-Equal $r5A.TargetCardName $cardE5Full '5A: exact full-width target card'
    Assert-Equal $r5A.CodexNewRootPid 44056 '5A: new root PID reported'
    Assert-True ($r5A.SwitchInvoked -and $r5A.PostSwitchUiVerified -and $r5A.RestartInvoked -and $r5A.RestartVerified) '5A: all execution flags true'
    Assert-True (-not $r5A.SessionContinuationVerified) '5A: honestly reports SessionContinuationVerified=false'
    Assert-True (-not (Read-AutoSwitchLatchFile -Path $latch5A).IsLocked) '5A: latch cleared on success'
    Assert-Equal $m5A.State.SwitchCalls 1 '5A: exactly 1 switch call'
    Assert-Equal $m5A.State.RestartCalls 1 '5A: exactly 1 restart call'
    $json5A = ($r5A | ConvertTo-Json -Depth 4 -Compress)
    Assert-True (-not $json5A.Contains('@')) '5A: zero raw email leakage in output'

    # 5B: -SkipRestart happy path
    $latch5B = New-TempLatch
    $m5B = New-DefaultMocks -ActivePct 4
    $r5B = Invoke-AutoSwitchAndRestartCore -Apply -SkipRestart -ConfirmTargetCard $cardE5Full -LatchFilePath $latch5B `
        -ClockProvider $m5B.ClockProvider -ActiveQuotaProvider $m5B.ActiveQuotaProvider `
        -CandidateMapProvider $m5B.CandidateMapProvider -CodexTreeProvider $m5B.CodexTreeProvider `
        -ConfirmProvider $m5B.ConfirmProvider -PreSwitchVerifyProvider $m5B.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m5B.SwitchInvokeProvider -PostSwitchVerifyProvider $m5B.PostSwitchVerifyProvider `
        -CodexRestartProvider $m5B.CodexRestartProvider
    Assert-Equal $r5B.Status 'SWITCH_VERIFIED_NO_RESTART' '5B: -SkipRestart status'
    Assert-Equal $m5B.State.RestartCalls 0 '5B: 0 restart calls'
    Assert-True (-not (Read-AutoSwitchLatchFile -Path $latch5B).IsLocked) '5B: latch cleared'

    # ==========================================================================
    # GROUP 6: Stage 3 Task Continuation Integration (Pre-Restart Detect + Post-Restart Resume)
    # ==========================================================================
    $fakeTask1 = [pscustomobject]@{
        ThreadId         = '11111111-1111-1111-1111-111111111111'
        CwdLeaf          = 'proj_alpha'
        State            = 'IN_PROGRESS'
        UnfinishedTurnId = 'turn-old-99'
        RolloutPath      = 'C:\fake\rollout.jsonl'
    }

    # 6A: -AutoContinueTasks happy path with 1 unfinished task -> SWITCH_RESTART_AND_CONTINUATION_VERIFIED
    $latch6A = New-TempLatch
    $m6A = New-DefaultMocks -ActivePct 3
    $contCalls6A = [ordered]@{ Count = 0 }
    $r6A = Invoke-AutoSwitchAndRestartCore -Apply -AutoContinueTasks -ConfirmTargetCard $cardE5Full -LatchFilePath $latch6A `
        -ClockProvider $m6A.ClockProvider -ActiveQuotaProvider $m6A.ActiveQuotaProvider `
        -CandidateMapProvider $m6A.CandidateMapProvider -CodexTreeProvider $m6A.CodexTreeProvider `
        -ConfirmProvider $m6A.ConfirmProvider -PreSwitchVerifyProvider $m6A.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6A.SwitchInvokeProvider -PostSwitchVerifyProvider $m6A.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6A.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($fakeTask1) } }.GetNewClosure()) `
        -TaskContinuationProvider ({
            param($tasks, $restartDoneUtc)
            $contCalls6A.Count++
            return [pscustomobject]@{
                Status                      = 'CONTINUATION_VERIFIED'
                ReasonCode                  = 'OK'
                Detail                      = 'Synthetic rollout verified new turn.'
                ResumedCount                = $tasks.Count
                SessionContinuationVerified = $true
            }
        }.GetNewClosure())
    Assert-Equal $r6A.Status 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' '6A: full switch+restart+continuation verified'
    Assert-True $r6A.SessionContinuationVerified '6A: SessionContinuationVerified=true'
    Assert-Equal $r6A.DetectedUnfinishedTaskCount 1 '6A: detected 1 unfinished task'
    Assert-Equal $r6A.ResumedTaskCount 1 '6A: resumed 1 task'
    Assert-Equal $contCalls6A.Count 1 '6A: continuation called once after restart'

    # 6B: -AutoContinueTasks when continuation fails -> SWITCH_RESTART_OK_CONTINUATION_UNVERIFIED (honest false!)
    $latch6B = New-TempLatch
    $m6B = New-DefaultMocks -ActivePct 3
    $r6B = Invoke-AutoSwitchAndRestartCore -Apply -AutoContinueTasks -ConfirmTargetCard $cardE5Full -LatchFilePath $latch6B `
        -ClockProvider $m6B.ClockProvider -ActiveQuotaProvider $m6B.ActiveQuotaProvider `
        -CandidateMapProvider $m6B.CandidateMapProvider -CodexTreeProvider $m6B.CodexTreeProvider `
        -ConfirmProvider $m6B.ConfirmProvider -PreSwitchVerifyProvider $m6B.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6B.SwitchInvokeProvider -PostSwitchVerifyProvider $m6B.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6B.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($fakeTask1) } }.GetNewClosure()) `
        -TaskContinuationProvider ({
            param($tasks, $restartDoneUtc)
            return [pscustomobject]@{
                Status                      = 'CONTINUATION_UNVERIFIED'
                ReasonCode                  = 'CONTINUATION_UNVERIFIED_NO_NEW_TURN'
                Detail                      = 'Rollout did not advance.'
                ResumedCount                = 0
                SessionContinuationVerified = $false
            }
        }.GetNewClosure())
    Assert-Equal $r6B.Status 'SWITCH_RESTART_OK_CONTINUATION_UNVERIFIED' '6B: honest partial status when continuation unverified'
    Assert-Equal $r6B.ReasonCode 'CONTINUATION_UNVERIFIED_NO_NEW_TURN' '6B: preserves exact continuation failure reason'
    Assert-True (-not $r6B.SessionContinuationVerified) '6B: SessionContinuationVerified stays false'
    Assert-True (-not (Read-AutoSwitchLatchFile -Path $latch6B).IsLocked) '6B: switch/restart latch cleared since switch+restart succeeded'

    # 6C: -AutoContinueTasks when 0 unfinished tasks -> SWITCH_AND_RESTART_VERIFIED + SessionContinuationVerified=true
    $latch6C = New-TempLatch
    $m6C = New-DefaultMocks -ActivePct 3
    $r6C = Invoke-AutoSwitchAndRestartCore -Apply -AutoContinueTasks -ConfirmTargetCard $cardE5Full -LatchFilePath $latch6C `
        -ClockProvider $m6C.ClockProvider -ActiveQuotaProvider $m6C.ActiveQuotaProvider `
        -CandidateMapProvider $m6C.CandidateMapProvider -CodexTreeProvider $m6C.CodexTreeProvider `
        -ConfirmProvider $m6C.ConfirmProvider -PreSwitchVerifyProvider $m6C.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6C.SwitchInvokeProvider -PostSwitchVerifyProvider $m6C.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6C.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @() } }) `
        -TaskContinuationProvider ({
            param($tasks, $restartDoneUtc)
            return [pscustomobject]@{
                Status                      = 'NO_UNFINISHED_TASK'
                ReasonCode                  = 'OK'
                Detail                      = 'No unfinished tasks.'
                ResumedCount                = 0
                SessionContinuationVerified = $true
            }
        })
    Assert-Equal $r6C.Status 'SWITCH_AND_RESTART_VERIFIED' '6C: 0 unfinished tasks status'
    Assert-True $r6C.SessionContinuationVerified '6C: verified true when nothing unfinished'
    Assert-Equal $r6C.ContinuationStatus 'NO_UNFINISHED_TASK' '6C: ContinuationStatus NO_UNFINISHED_TASK'

    # 6D: -UnattendedAutoSwitch runs hands-free (0 ConfirmProvider calls) when <10%, still enforces pre-switch drift & <10% gate
    $latch6D1 = New-TempLatch
    $m6D1 = New-DefaultMocks -ActivePct 5
    $r6D1 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -LatchFilePath $latch6D1 `
        -ClockProvider $m6D1.ClockProvider -ActiveQuotaProvider $m6D1.ActiveQuotaProvider `
        -CandidateMapProvider $m6D1.CandidateMapProvider -CodexTreeProvider $m6D1.CodexTreeProvider `
        -ConfirmProvider $m6D1.ConfirmProvider -PreSwitchVerifyProvider $m6D1.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6D1.SwitchInvokeProvider -PostSwitchVerifyProvider $m6D1.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6D1.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($fakeTask1) } }.GetNewClosure()) `
        -TaskContinuationProvider ({ param($t,$u) return [pscustomobject]@{ Status = 'CONTINUATION_VERIFIED'; ReasonCode = 'OK'; Detail = 'ok'; ResumedCount = 1; SessionContinuationVerified = $true } })
    Assert-Equal $r6D1.Status 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' '6D1: unattended hands-free full chain succeeds'
    Assert-Equal $m6D1.State.ConfirmCalls 0 '6D1: unattended skips interactive prompt'
    Assert-True $r6D1.SessionContinuationVerified '6D1: verified continuation'

    $latch6D2 = New-TempLatch
    $m6D2 = New-DefaultMocks -ActivePct 12
    $r6D2 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -LatchFilePath $latch6D2 `
        -ClockProvider $m6D2.ClockProvider -ActiveQuotaProvider $m6D2.ActiveQuotaProvider `
        -CandidateMapProvider $m6D2.CandidateMapProvider -CodexTreeProvider $m6D2.CodexTreeProvider `
        -ConfirmProvider $m6D2.ConfirmProvider -PreSwitchVerifyProvider $m6D2.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6D2.SwitchInvokeProvider -PostSwitchVerifyProvider $m6D2.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6D2.CodexRestartProvider
    Assert-Equal $r6D2.Status 'NO_SWITCH_NEEDED' '6D2: unattended still respects <10% gate'
    Assert-Equal $m6D2.State.SwitchCalls 0 '6D2: 0 switches when >=10%'

    $latch6D3 = New-TempLatch
    $m6D3 = New-DefaultMocks -ActivePct 5 -PreSwitchValid $false
    $r6D3 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -LatchFilePath $latch6D3 `
        -ClockProvider $m6D3.ClockProvider -ActiveQuotaProvider $m6D3.ActiveQuotaProvider `
        -CandidateMapProvider $m6D3.CandidateMapProvider -CodexTreeProvider $m6D3.CodexTreeProvider `
        -ConfirmProvider $m6D3.ConfirmProvider -PreSwitchVerifyProvider $m6D3.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6D3.SwitchInvokeProvider -PostSwitchVerifyProvider $m6D3.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6D3.CodexRestartProvider -PreRestartTaskProvider { [pscustomobject]@{ UnfinishedTasks=@() } }
    Assert-Equal $r6D3.ReasonCode 'PRE_SWITCH_STATE_DRIFT' '6D3: unattended still aborts on pre-switch drift'
    Assert-Equal $m6D3.State.SwitchCalls 0 '6D3: 0 switches on drift'

    # 6E: Mode ordering proof: DesktopUiResume runs AFTER relaunch (earlyCb=$null), ExecResume runs BEFORE relaunch (earlyCb!=null)
    $latch6E1 = New-TempLatch
    $m6E1 = New-DefaultMocks -ActivePct 5
    $ord6E1 = [ordered]@{ EarlyCbWasNull = $false; Step11Called = $false }
    $r6E1 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -ContinuationMode 'DesktopUiResume' -LatchFilePath $latch6E1 `
        -ClockProvider $m6E1.ClockProvider -ActiveQuotaProvider $m6E1.ActiveQuotaProvider `
        -CandidateMapProvider $m6E1.CandidateMapProvider -CodexTreeProvider $m6E1.CodexTreeProvider `
        -ConfirmProvider $m6E1.ConfirmProvider -PreSwitchVerifyProvider $m6E1.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6E1.SwitchInvokeProvider -PostSwitchVerifyProvider $m6E1.PostSwitchVerifyProvider `
        -CodexRestartProvider ({
            param($tree, $preT, $earlyCb)
            $ord6E1.EarlyCbWasNull = ($null -eq $earlyCb)
            return [pscustomobject]@{ RestartVerified = $true; NewRootPid = 44444; ReasonCode = 'OK'; Detail = 'ok'; EarlyContinuationResult = $null }
        }.GetNewClosure()) `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($fakeTask1) } }.GetNewClosure()) `
        -TaskContinuationProvider ({
            param($t, $u)
            $ord6E1.Step11Called = $true
            return [pscustomobject]@{ Status = 'CONTINUATION_VERIFIED'; ReasonCode = 'OK'; Detail = 'desktop ui ok'; ResumedCount = 1; SessionContinuationVerified = $true }
        }.GetNewClosure())
    Assert-True $ord6E1.EarlyCbWasNull '6E1: DesktopUiResume passes null earlyCb so it runs AFTER Desktop relaunch'
    Assert-True $ord6E1.Step11Called '6E1: DesktopUiResume invokes continuation in Step 11 after relaunch'
    Assert-Equal $r6E1.Status 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' '6E1: DesktopUiResume full status'

    $latch6E2 = New-TempLatch
    $m6E2 = New-DefaultMocks -ActivePct 5
    $ord6E2 = [ordered]@{ EarlyCbPassed = $false }
    $r6E2 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -ContinuationMode 'ExecResume' -LatchFilePath $latch6E2 `
        -ClockProvider $m6E2.ClockProvider -ActiveQuotaProvider $m6E2.ActiveQuotaProvider `
        -CandidateMapProvider $m6E2.CandidateMapProvider -CodexTreeProvider $m6E2.CodexTreeProvider `
        -ConfirmProvider $m6E2.ConfirmProvider -PreSwitchVerifyProvider $m6E2.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6E2.SwitchInvokeProvider -PostSwitchVerifyProvider $m6E2.PostSwitchVerifyProvider `
        -CodexRestartProvider ({
            param($tree, $preT, $earlyCb)
            $ord6E2.EarlyCbPassed = ($null -ne $earlyCb)
            $ec = & $earlyCb $preT ([datetime]::UtcNow)
            return [pscustomobject]@{ RestartVerified = $true; NewRootPid = 55555; ReasonCode = 'OK'; Detail = 'ok'; EarlyContinuationResult = $ec }
        }.GetNewClosure()) `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($fakeTask1) } }.GetNewClosure()) `
        -TaskContinuationProvider ({
            param($t, $u)
            return [pscustomobject]@{ Status = 'CONTINUATION_VERIFIED'; ReasonCode = 'OK'; Detail = 'cli ok'; ResumedCount = 1; SessionContinuationVerified = $true }
        }.GetNewClosure())
    Assert-True $ord6E2.EarlyCbPassed '6E2: ExecResume passes non-null earlyCb so it runs BEFORE Desktop relaunch'
    Assert-Equal $r6E2.Status 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' '6E2: ExecResume full status'

    # A released child with no completion proof permits Desktop recovery, never success.
    $latch6E3 = New-TempLatch
    $m6E3 = New-DefaultMocks -ActivePct 5
    $r6E3 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -ContinuationMode 'ExecResume' -LatchFilePath $latch6E3 `
        -ClockProvider $m6E3.ClockProvider -ActiveQuotaProvider $m6E3.ActiveQuotaProvider `
        -CandidateMapProvider $m6E3.CandidateMapProvider -CodexTreeProvider $m6E3.CodexTreeProvider `
        -ConfirmProvider $m6E3.ConfirmProvider -PreSwitchVerifyProvider $m6E3.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6E3.SwitchInvokeProvider -PostSwitchVerifyProvider $m6E3.PostSwitchVerifyProvider `
        -CodexRestartProvider ({
            param($tree, $preT, $earlyCb)
            $ec = & $earlyCb $preT ([datetime]::UtcNow)
            return [pscustomobject]@{ RestartVerified = $true; NewRootPid = 66666; ReasonCode = 'OK'; Detail = 'ok'; EarlyContinuationResult = $ec }
        }.GetNewClosure()) `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($fakeTask1) } }.GetNewClosure()) `
        -TaskContinuationProvider ({
            param($t, $u)
            return [pscustomobject]@{ Status = 'CONTINUATION_UNVERIFIED'; ReasonCode = 'CLI_DIALOG_START_UNVERIFIED'; Detail = 'timeout'; ResumedCount = 0; SessionContinuationVerified = $false }
        }.GetNewClosure())
    Assert-Equal $r6E3.Status 'SWITCH_RESTART_OK_CONTINUATION_UNVERIFIED' '6E3: ExecResume failure keeps Desktop relaunch verified status'
    Assert-Equal $r6E3.ReasonCode 'CLI_DIALOG_START_UNVERIFIED' '6E3: ExecResume preserves CLI_DIALOG_START_UNVERIFIED'
    Assert-True ($r6E3.RestartVerified -and (-not $r6E3.LatchActive)) '6E3: RestartVerified=true and latch stays CLEAR'

    # 6E4: Test-CcConflictingCliResumeProcess detects empty cmdline, exec resume, and same-thread interactive resume only
    $target6E4 = @([pscustomobject]@{ ThreadId = '11111111-1111-4111-8111-111111111111' })
    Assert-True (Test-CcConflictingCliResumeProcess -Processes @([pscustomobject]@{ Name = 'codex.exe'; CommandLine = '' }) -TargetTasks $target6E4) '6E4a: Empty codex.exe command line fails closed'
    Assert-True (Test-CcConflictingCliResumeProcess -Processes @([pscustomobject]@{ Name = 'codex.exe'; CommandLine = 'codex.exe -a never -s read-only exec resume --skip-git-repo-check 99999999-9999-4999-8999-999999999999 -' }) -TargetTasks $target6E4) '6E4b: Headless exec resume conflicts'
    Assert-True (Test-CcConflictingCliResumeProcess -Processes @([pscustomobject]@{ Name = 'codex.exe'; CommandLine = 'codex.exe resume -C "C:\work" 11111111-1111-4111-8111-111111111111 prompt' }) -TargetTasks $target6E4) '6E4c: Same-thread interactive codex resume conflicts'
    Assert-True (-not (Test-CcConflictingCliResumeProcess -Processes @([pscustomobject]@{ Name = 'codex.exe'; CommandLine = 'codex.exe resume -C "C:\work" 22222222-2222-4222-8222-222222222222 prompt' }) -TargetTasks $target6E4)) '6E4d: Different-thread interactive codex resume allowed'
    Assert-True (-not (Test-CcConflictingCliResumeProcess -Processes @([pscustomobject]@{ Name = 'codex.exe'; CommandLine = 'codex.exe app-server --listen stdio://' }) -TargetTasks $target6E4)) '6E4e: Non-resume app-server allowed'
    Assert-True (-not (Test-CcConflictingCliResumeProcess -Processes @([pscustomobject]@{ Name = 'notepad.exe'; CommandLine = 'notepad.exe resume 11111111-1111-4111-8111-111111111111' }) -TargetTasks $target6E4)) '6E4f: Non-codex process ignored'

    # 6F: Custom QuotaThresholdPercent & QuotaThresholdOperator + BypassQuotaGateOnRecentUsageLimit
    Assert-True (Test-QuotaTriggersSwitch -RemainingPercent 10 -ThresholdPercent 10 -Operator 'LessThanOrEqual') '6F1: 10% triggers <= 10%'
    Assert-True (-not (Test-QuotaTriggersSwitch -RemainingPercent 10 -ThresholdPercent 10 -Operator 'LessThan')) '6F2: 10% does not trigger < 10%'
    Assert-True (Test-QuotaTriggersSwitch -RemainingPercent 19 -ThresholdPercent 20 -Operator 'LessThan') '6F3: 19% triggers < 20%'
    Assert-True (-not (Test-QuotaTriggersSwitch -RemainingPercent 21 -ThresholdPercent 20 -Operator 'LessThanOrEqual')) '6F4: 21% does not trigger <= 20%'

    $latch6F1 = New-TempLatch
    $m6F1 = New-DefaultMocks -ActivePct 10
    $r6F1 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -QuotaThresholdPercent 10 -QuotaThresholdOperator 'LessThanOrEqual' -LatchFilePath $latch6F1 `
        -ClockProvider $m6F1.ClockProvider -ActiveQuotaProvider $m6F1.ActiveQuotaProvider `
        -CandidateMapProvider $m6F1.CandidateMapProvider -CodexTreeProvider $m6F1.CodexTreeProvider `
        -ConfirmProvider $m6F1.ConfirmProvider -PreSwitchVerifyProvider $m6F1.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6F1.SwitchInvokeProvider -PostSwitchVerifyProvider $m6F1.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6F1.CodexRestartProvider
    Assert-Equal $r6F1.Status 'SWITCH_AND_RESTART_VERIFIED' '6F5: 10% triggers when operator is LessThanOrEqual'

    $latch6F2 = New-TempLatch
    $m6F2 = New-DefaultMocks -ActivePct 25
    $fakeUlTask = [pscustomobject]@{
        ThreadId = '99999999-9999-9999-9999-999999999999'; CwdLeaf = 'proj'; State = 'FAILED_USAGE_LIMIT'
        UnfinishedTurnId = 'turn-ul-9'; RolloutPath = 'C:\fake\ul.jsonl'
        LimitAccountHash = '62a3a28b3183'
        LastEventTimestampUtc = ([datetime](& $m6F2.ClockProvider)).ToUniversalTime().AddSeconds(-30)
    }
    $r6F2 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -QuotaThresholdPercent 10 -QuotaThresholdOperator 'LessThanOrEqual' -BypassQuotaGateOnRecentUsageLimit -LatchFilePath $latch6F2 `
        -ClockProvider $m6F2.ClockProvider -ActiveQuotaProvider $m6F2.ActiveQuotaProvider `
        -CandidateMapProvider $m6F2.CandidateMapProvider -CodexTreeProvider $m6F2.CodexTreeProvider `
        -ConfirmProvider $m6F2.ConfirmProvider -PreSwitchVerifyProvider $m6F2.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6F2.SwitchInvokeProvider -PostSwitchVerifyProvider $m6F2.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6F2.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($fakeUlTask) } }.GetNewClosure())
    Assert-Equal $r6F2.Status 'SWITCH_AND_RESTART_VERIFIED' '6F6: BypassQuotaGateOnRecentUsageLimit allows switch when fresh FAILED_USAGE_LIMIT exists'

    $latch6F3 = New-TempLatch
    $m6F3 = New-DefaultMocks -ActivePct 25
    $r6F3 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -QuotaThresholdPercent 10 -QuotaThresholdOperator 'LessThanOrEqual' -BypassQuotaGateOnRecentUsageLimit -LatchFilePath $latch6F3 `
        -ClockProvider $m6F3.ClockProvider -ActiveQuotaProvider $m6F3.ActiveQuotaProvider `
        -CandidateMapProvider $m6F3.CandidateMapProvider -CodexTreeProvider $m6F3.CodexTreeProvider `
        -ConfirmProvider $m6F3.ConfirmProvider -PreSwitchVerifyProvider $m6F3.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $m6F3.SwitchInvokeProvider -PostSwitchVerifyProvider $m6F3.PostSwitchVerifyProvider `
        -CodexRestartProvider $m6F3.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @() } })
    Assert-Equal $r6F3.Status 'NO_SWITCH_NEEDED' '6F7: BypassQuotaGateOnRecentUsageLimit does NOT bypass when no FAILED_USAGE_LIMIT exists'
    # Verify both imported helper modules resolve dependencies and never shadow caller parameters.
    Assert-Equal $ContinuationMode 'ExecResume' 'Task mode preserved'
    Assert-Equal $CandidateScriptPath 'synthetic-path' 'Candidate path preserved'
    Assert-True ([bool]$IncludeAbortedTasks) 'Include flag preserved'
    $fileForModule = Join-Path $tempDir 'module-test.jsonl'
    $metaForModule = '{"type":"session_meta","payload":{"id":"22222222-2222-2222-2222-222222222222","originator":"Codex Desktop"}}'
    $evForModule = '{"type":"event_msg","timestamp":"2026-12-27T10:00:00Z","payload":{"type":"task_started","turn_id":"t1"}}'
    [IO.File]::WriteAllLines($fileForModule, [string[]]@($metaForModule,$evForModule))
    $readFn = Get-Command Get-CodexRolloutLifecycleState -CommandType Function
    $viaClosure = { param($p) & $readFn -FilePath $p }.GetNewClosure()
    Assert-Equal (& $viaClosure $fileForModule).State 'IN_PROGRESS' 'Module functions visible from dynamic closure'
    $typedParams = (Get-Command Invoke-AutoSwitchAndRestartCore).Parameters
    Assert-True ($typedParams.ContainsKey('TriggerEventKey') -and $typedParams.ContainsKey('WatcherCooldownSeconds')) 'Pipeline binding options'
    # Safety regressions use synthetic providers only.
    $refTime = $m6F2.State.Clock.ToUniversalTime()
    $testAccount = $fakeUlTask.LimitAccountHash
    Assert-True (Test-CcRecentLimit $fakeUlTask $testAccount $refTime ([datetime]::MinValue)) 'fresh account-bound event'
    foreach ($invalidTs in @($null, 'invalid', $refTime.AddSeconds(-121), $refTime.AddSeconds(1))) {
        $badUl = $fakeUlTask.PSObject.Copy()
        $badUl.LastEventTimestampUtc = $invalidTs
        Assert-True (!(Test-CcRecentLimit $badUl $testAccount $refTime ([datetime]::MinValue))) 'Missing, future or expired timestamp blocked'
    }
    Assert-True (!(Test-CcRecentLimit $fakeUlTask 'abcabcabcabc' $refTime ([datetime]::MinValue))) 'Foreign account blocked'
    Assert-True (!(Test-CcRecentLimit $fakeUlTask $testAccount $refTime $refTime)) 'Prior switch invalidates event'
    $before = [pscustomobject]@{DesktopRunning=$true; RootPid=660; CreatedUtc=$refTime; ExpectedExe='test'; Aumid='test'; TreePids=@(660,661)}
    $after = $before.PSObject.Copy()
    $after.CreatedUtc=$refTime.AddSeconds(1)
    Assert-ThrowsContaining { Assert-CcOriginalDesktop $before $after } 'DESKTOP_IDENTITY_CHANGED' 'Reused PID'
    $after = $before.PSObject.Copy()
    $after.DesktopRunning=$false
    Assert-ThrowsContaining { Assert-CcOriginalDesktop $before $after } 'DESKTOP_IDENTITY_CHANGED' 'No false restart success after external exit'
    $after = $before.PSObject.Copy()
    $after.TreePids=@(660,$PID)
    Assert-ThrowsContaining { Assert-CcOriginalDesktop $before $after } 'DESKTOP_IDENTITY_CHANGED' 'Refuse to stop own tree'

    $mH = New-DefaultMocks -ActivePct 5
    $paramsH = @{UnattendedAutoSwitch=$true; LatchFilePath=$latch6F2}
    foreach ($prop in $mH.PSObject.Properties) { if ($prop.Name.EndsWith('Provider')) { $paramsH[$prop.Name]=$prop.Value } }
    $blocked = Invoke-AutoSwitchAndRestartCore @paramsH
    Assert-Equal $blocked.ReasonCode 'COOLDOWN_ACTIVE' 'Shared cooldown across invocations'
    Assert-Equal $mH.State.MapCalls 0 'No map during cooldown'
    $paramsH.LatchFilePath = New-TempLatch
    $origMap = $paramsH.CandidateMapProvider
    $paramsH.CandidateMapProvider = { $map = & $origMap; $map.ActiveCardName='unrelated'; $map }
    Assert-Equal (Invoke-AutoSwitchAndRestartCore @paramsH).ReasonCode 'ACTIVE_IDENTITY_CHANGED' 'Active card drift after quota check'
    $paramsH.CandidateMapProvider = { $map = & $origMap; $map.CandidateRemaining=12; $map }
    $paramsH.QuotaThresholdPercent=20
    Assert-Equal (Invoke-AutoSwitchAndRestartCore @paramsH).ReasonCode 'TARGET_QUOTA_LOW' 'No switching to another exhausted card'
    Assert-Equal $mH.State.SwitchCalls 0 'All negative cases cause zero switch calls'
    $paramsH.ContinuationMode = 'desktopuiresume'
    Assert-ThrowsContaining { Invoke-AutoSwitchAndRestartCore @paramsH } 'INVALID_MODE' 'Reject mixed case rather than falling back to CLI'
    $latchTest = New-TempLatch
    Write-AutoSwitchLatchFile $latchTest 'IN_PROGRESS' 'IN_PROGRESS' 'unwanted' 'private' 'private'
    $safeLatch = [IO.File]::ReadAllText($latchTest)
    Assert-True ($safeLatch -notmatch 'unwanted|private') 'No free text in persistent latch'
    Assert-True (Read-AutoSwitchLatchFile $latchTest).IsLocked 'In-progress latch blocks'

    # Verify pinned Desktop process identity guard (prevents PID reuse & protected process kill)
    $instLoc = 'C:\Program Files\WindowsApps\OpenAI.Codex_26.1218.6710.0_x64__2p2nqsd0c76g0'
    $t0 = [datetime]::new(2026, 12, 27, 17, 0, 0, [System.DateTimeKind]::Utc)
    $pin = @{ ProcessId=4444; ProcessPath="$instLoc\app\ChatGPT.exe"; ProcessSessionId=1; ProcessStartTimeUtc=$t0
        ExpectedInstallLocation=$instLoc; ExpectedSessionId=1; ExpectedCreatedUtc=$t0; ExpectedProcessPath="$instLoc\app\ChatGPT.exe"; ProtectedPids=@(9999) }
    Assert-True (Test-CcPinnedDesktopProcessIdentity @pin) 'Exact lifetime and path accepted'
    foreach ($ms in @(1,50,1500,2000,2001,-1,-50)) {
        $pin.ProcessStartTimeUtc=$t0.AddMilliseconds($ms)
        Assert-True (!(Test-CcPinnedDesktopProcessIdentity @pin)) "Reject PID time delta $ms ms"
    }
    $pin.ProcessStartTimeUtc=$t0
    $pin.ProcessPath="$instLoc\app\resources\codex.exe"
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity @pin)) 'Same installation, different executable'
    $pin.ProcessPath=$pin.ExpectedProcessPath
    $pin.ProcessSessionId=3
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity @pin)) 'Other logon session rejected'
    $pin.ProcessSessionId=1
    $pin.ExpectedCreatedUtc=$null
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity @pin)) 'No creation time refused'
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity -ProcessId 4444 -ProcessPath "$instLoc\app\ChatGPT.exe" -ExpectedProcessPath "$instLoc\app\ChatGPT.exe" -ProcessSessionId 1 -ProcessStartTimeUtc $t0.AddSeconds(5) -ExpectedInstallLocation $instLoc -ExpectedSessionId 1 -ExpectedCreatedUtc $t0 -ProtectedPids @(9999))) 'Pinned identity rejects reused PID with drifted start time'
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity -ProcessId 9999 -ProcessPath "$instLoc\app\resources\codex.exe" -ExpectedProcessPath "$instLoc\app\resources\codex.exe" -ProcessSessionId 1 -ProcessStartTimeUtc $t0 -ExpectedInstallLocation $instLoc -ExpectedSessionId 1 -ExpectedCreatedUtc $t0 -ProtectedPids @(9999))) 'Protected PID rejected'
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity -ProcessId 5555 -ProcessPath 'C:\Windows\System32\notepad.exe' -ExpectedProcessPath 'C:\Windows\System32\notepad.exe' -ProcessSessionId 1 -ProcessStartTimeUtc $t0 -ExpectedInstallLocation $instLoc -ExpectedSessionId 1 -ExpectedCreatedUtc $t0 -ProtectedPids @())) 'Foreign executable rejected'

    # Scheme A regression tests: System32 conhost, OpenAI.CodexPrimaryRuntime aux child, microsecond CIM precision
    $sysConhost = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('System'), 'conhost.exe')
    Assert-True (Test-CcSystemConsoleHostPath $sysConhost) 'System32 conhost accepted'
    Assert-True (!(Test-CcSystemConsoleHostPath 'C:\Windows\System32\notepad.exe')) 'Non-conhost rejected'
    Assert-True (!(Test-CcSystemConsoleHostPath 'C:\Temp\conhost.exe')) 'Spoofed conhost dir rejected'
    Assert-True (!(Test-CcSystemConsoleHostPath 'C:\Windows\System32\..\System32\conhost.exe')) 'Traversal conhost rejected'

    $auxNode = 'C:\Program Files\WindowsApps\OpenAI.CodexPrimaryRuntime.v26-1221-1159-0_26.1221.1159.0_x64__3k8sg7r9htsxt\dependencies\node\bin\node.exe'
    Assert-True (Test-CcAllowedAuxRuntimePath -ProcessPath $auxNode -ExpectedInstallLocation $instLoc) 'CodexPrimaryRuntime node path accepted'
    $auxBase = $auxNode.Substring(0, $auxNode.IndexOf('\dependencies\'))
    $otherAux = $auxNode.Replace('26-1221-1159-0_26.1221.1159.0', '26-1130-87-0_26.1130.87.0')
    Assert-True (Test-CcAllowedAuxRuntimePath $otherAux $instLoc) 'Different well-formed release accepted without depending on package enumeration'
    Assert-True (Test-CcAllowedAuxRuntimePath $auxNode.ToUpperInvariant() $instLoc) 'Case-independent Windows path'
    Assert-True (!(Test-CcAllowedAuxRuntimePath $auxNode $instLoc.Replace('2p2nqsd0c76g0','wrongpublisher'))) 'Desktop publisher must match'
    Assert-True (!(Test-CcAllowedAuxRuntimePath $auxNode.Replace('C:\Program Files\WindowsApps','C:\Temp') $instLoc.Replace('C:\Program Files\WindowsApps','C:\Temp'))) 'Untrusted base not accepted even for a matching sibling'
    $rejected = @(
        ($auxBase + '\misc\unrelated.exe'),
        ($auxBase + '\dependencies\node\bin\node_modules.exe'),
        ($auxBase + '\dependencies\tools\bin\node.exe'),
        ($auxNode + '.bak'),
        ($auxNode + ':alternate'),
        ($auxNode + ' '),
        ($auxNode.Replace('3k8sg7r9htsxt','3k8sg7r9htsxy')),
        ($auxNode.Replace('26.1221.1159.0','26.1130.87.0')),
        ($auxNode.Replace('v26-1221-1159-0','fake')),
        ($auxNode.Replace('26-1221-1159-0_26.1221.1159.0','26-1221-99999-0_26.1221.99999.0')),
        ($auxNode.Replace('_x64__','_arm64__')),
        ($auxNode.Replace('C:\','D:\')),
        ($auxNode.Replace('dependencies','dependencies\..\dependencies')),
        ($auxNode.Replace('OpenAI.CodexPrimaryRuntime','OpenAI.CodexPrimaryRuntime.evil'))
    )
    foreach ($unsafe in $rejected) {
        Assert-True (!(Test-CcAllowedAuxRuntimePath $unsafe $instLoc)) 'Reject unrelated file, forged identity, path drift or traversal'
    }
    $syntheticTree = [pscustomobject]@{
        DesktopRunning=$true; RootPid=100; ExpectedExe=$fakeExe; TreePids=@(100,101,102)
        TreePaths=@{100=$fakeExe;101=$sysConhost;102=$auxNode}
        TreeCreatedUtcMap=@{100=$t0;101=$t0;102=$t0}
    }
    Assert-CcDesktopTreePaths $syntheticTree $instLoc
    $syntheticTree.TreePaths[102] = $rejected[0]
    Assert-ThrowsContaining { Assert-CcDesktopTreePaths $syntheticTree $instLoc } 'DESKTOP_MEMBER_IDENTITY_CHANGED' 'Unexpected runtime child refused in initial tree'
    $preflight = New-DefaultMocks -ActivePct 5
    $preflightArgs = @{Apply=$true;UnattendedAutoSwitch=$true;LatchFilePath=(New-TempLatch)}
    foreach ($pr in $preflight.PSObject.Properties) { if ($pr.Name.EndsWith('Provider')) { $preflightArgs[$pr.Name]=$pr.Value } }
    $preflightArgs.CodexTreeProvider = { Assert-CcDesktopTreePaths $syntheticTree $instLoc; return $syntheticTree }
    $blockedPreflight = Invoke-AutoSwitchAndRestartCore @preflightArgs
    Assert-Equal $blockedPreflight.ReasonCode 'DESKTOP_MEMBER_IDENTITY_CHANGED' 'Reject unknown auxiliary path before switching'
    Assert-Equal $preflight.State.SwitchCalls 0 'Bad runtime never reaches the switch probe'
    Assert-Equal $preflight.State.RestartCalls 0 'Bad runtime never restarts the desktop'
    Assert-True (!(Test-Path -LiteralPath $preflightArgs.LatchFilePath)) 'No switch latch written for preflight rejection'
    $syntheticTree.TreePaths[102] = $auxNode
    $syntheticTree.TreeCreatedUtcMap.Remove(102)
    Assert-ThrowsContaining { Assert-CcDesktopTreePaths $syntheticTree $instLoc } 'MISSING_PROCESS_IDENTITY' 'Missing creation time blocked before switching'

    Assert-True (!(Test-CcAllowedAuxRuntimePath -ProcessPath 'C:\Program Files\WindowsApps\OpenAI.CodexPrimaryRuntimeEvil\node.exe' -ExpectedInstallLocation $instLoc)) 'Spoofed sibling package prefix rejected'
    Assert-True (!(Test-CcAllowedAuxRuntimePath -ProcessPath 'C:\Program Files\WindowsApps\OpenAI.CodexPrimaryRuntime.v26\..\Evil\node.exe' -ExpectedInstallLocation $instLoc)) 'Traversal in aux runtime rejected'
    $auxPin = @{ ProcessId=7777; ProcessPath=$auxNode; ProcessSessionId=1; ProcessStartTimeUtc=$t0
        ExpectedInstallLocation=$instLoc; ExpectedSessionId=1; ExpectedCreatedUtc=$t0; ExpectedProcessPath=$auxNode; ProtectedPids=@(9999) }
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity @auxPin)) 'Aux runtime rejected without switch'
    Assert-True (Test-CcPinnedDesktopProcessIdentity @auxPin -AllowAuxRuntimeChild) 'Aux runtime accepted with switch'
    $auxPin.ExpectedProcessPath = $otherAux
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity @auxPin -AllowAuxRuntimeChild)) 'An approved runtime version still must match the pinned path'
    $auxPin.ExpectedProcessPath = $auxNode
    $auxPin.ProtectedPids = @(7777)
    Assert-True (!(Test-CcPinnedDesktopProcessIdentity @auxPin -AllowAuxRuntimeChild)) 'Protected descendant cannot be an eligible auxiliary node'
    $auxPin.ProtectedPids = @(9999)
    foreach ($badAux in @('C:\Program Files\WindowsApps\OpenAI.CodexPrimaryRuntimeEvil\node.exe', $sysConhost, 'C:\Windows\System32\notepad.exe', $rejected[0])) {
        $auxPin.ProcessPath = $badAux
        $auxPin.ExpectedProcessPath = $badAux
        Assert-True (!(Test-CcPinnedDesktopProcessIdentity @auxPin -AllowAuxRuntimeChild)) "Rejected even with AllowAuxRuntimeChild: $badAux"
    }
    $tMicro = [datetime]::new(($t0.Ticks + 5940L), [System.DateTimeKind]::Utc)
    Assert-True (Test-CcExactCimTimestampMatch -ProcessStartTimeUtc ($tMicro.AddTicks(7)) -ExpectedCreatedUtc $tMicro) 'Microsecond CIM truncation matches +7 ticks'
    Assert-True (!(Test-CcExactCimTimestampMatch -ProcessStartTimeUtc ($tMicro.AddTicks(10)) -ExpectedCreatedUtc $tMicro)) 'Microsecond CIM truncation rejects +10 ticks'
    Assert-True (!(Test-CcExactCimTimestampMatch -ProcessStartTimeUtc ($tMicro.AddTicks(-1)) -ExpectedCreatedUtc $tMicro)) 'Microsecond CIM truncation rejects -1 tick'

    # Never infer the target from ordering. The key identifies A even when B is newer.
    $mt1=$fakeUlTask.PSObject.Copy()
    $mt2=$fakeTask1.PSObject.Copy()
    $mt2 | Add-Member -NotePropertyName LastEventTimestampUtc -NotePropertyValue $mt1.LastEventTimestampUtc.AddSeconds(1)
    $mBlock = New-DefaultMocks -ActivePct 5
    $rBlock = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -MultiTaskPolicy 'Block' -LatchFilePath (New-TempLatch) `
        -ClockProvider $mBlock.ClockProvider -ActiveQuotaProvider $mBlock.ActiveQuotaProvider -CandidateMapProvider $mBlock.CandidateMapProvider `
        -CodexTreeProvider $mBlock.CodexTreeProvider -ConfirmProvider $mBlock.ConfirmProvider -PreSwitchVerifyProvider $mBlock.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $mBlock.SwitchInvokeProvider -PostSwitchVerifyProvider $mBlock.PostSwitchVerifyProvider -CodexRestartProvider $mBlock.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($mt1, $mt2) } }.GetNewClosure())
    Assert-Equal $rBlock.Status 'BLOCKED' 'MultiTaskPolicy Block stops run'
    Assert-Equal $rBlock.ReasonCode 'MULTIPLE_UNFINISHED_TASKS_AMBIGUOUS' 'MultiTaskPolicy Block reason'
    Assert-Equal $mBlock.State.SwitchCalls 0 'MultiTaskPolicy Block does not switch'

    $keyA=Get-CcLimitEventKey $mt1.ThreadId $mt1.UnfinishedTurnId $mt1.LastEventTimestampUtc
    foreach ($scenario in @('onlyA','newerB','olderB','Bappears','Aremoved','changedTurn','changedPath','changedState','duplicateA','missingKeyTarget','wrongKey','legacyAmbiguous','legacySingle','schedulerMultiple','scheduledOverride','noTasksThenB','quota','quotaWrongThread','quotaWrongTurn','quotaNewerTurn','overrideDrift','staleBeforeSwitch','mutation')) {
        $m = New-DefaultMocks -ActivePct 5
        $x = @{ Scans=0; Sent=0; Target=''; Turn=''; Phase='before'; Scenario=$scenario; A=$mt1.PSObject.Copy(); B=$mt2.PSObject.Copy() }
        $params = @{ Apply=$true; UnattendedAutoSwitch=$true; AutoContinueTasks=$true; TriggerEventKey=$keyA
            MultiTaskPolicy='Block'; LatchFilePath=(New-TempLatch) }
        foreach ($prop in $m.PSObject.Properties) { if ($prop.Name.EndsWith('Provider')) { $params[$prop.Name]=$prop.Value } }
        if ($scenario -in @('scheduledOverride','overrideDrift')) { $m.State.ActivePct=75; $params.BypassQuotaGateOnRecentUsageLimit=$true }
        if ($scenario -in @('scheduledOverride','overrideDrift','legacyAmbiguous','legacySingle','schedulerMultiple','noTasksThenB')) { $params.TriggerEventKey='' }
        if ($scenario -in @('legacyAmbiguous','legacySingle')) { $params.MultiTaskPolicy='ResumeLatest' }
        if ($scenario -eq 'wrongKey') { $params.TriggerEventKey='A'*64 }
        if ($scenario -like 'quota*') {
            $at=$x.A.LastEventTimestampUtc.AddSeconds(4)
            $id=if ($scenario -eq 'quotaWrongThread') {'33333333-3333-3333-3333-333333333333'} else {$x.A.ThreadId}
            $tag=if ($scenario -eq 'quotaWrongTurn') {'QT:other'} else {'QT:'}
            $params.TriggerEventKey='QT.'+$at.Ticks+'.'+(Get-CcLimitEventKey $id $tag $at)
            if ($scenario -eq 'quotaNewerTurn') { $x.A.LastEventTimestampUtc=$at.AddSeconds(1) }
        }
        $params.PreRestartTaskProvider={
            $x.Scans++
            $list=@($x.A)
            if ($x.Scenario -in @('newerB','schedulerMultiple','scheduledOverride','legacyAmbiguous','quota','quotaWrongThread')) { $list=@($x.B,$x.A) }
            if ($x.Scenario -eq 'olderB') { $list=@($x.A,$x.B) }
            if ($x.Scenario -eq 'duplicateA') { $list=@($x.A,$x.A) }
            if ($x.Scenario -eq 'missingKeyTarget' -or ($x.Scenario -eq 'overrideDrift' -and $x.Scans -gt 1)) { $list=@($x.B) }
            if ($x.Scenario -eq 'staleBeforeSwitch' -and $x.Scans -gt 1) { $list=@($x.B) }
            if ($x.Scenario -eq 'noTasksThenB') { $list=@() }
            if ($x.Phase -eq 'after') {
                switch ($x.Scenario) {
                    'Bappears' { $list=@($x.B,$x.A) }
                    'Aremoved' { $list=@($x.B) }
                    'noTasksThenB' { $list=@($x.B) }
                    'changedTurn' { $new=$x.A.PSObject.Copy(); $new.UnfinishedTurnId='other'; $list=@($new) }
                    'mutation' { $x.A.UnfinishedTurnId='other' }
                    'changedPath' { $new=$x.A.PSObject.Copy(); $new.RolloutPath='C:\fake\other'; $list=@($new) }
                    'changedState' { $new=$x.A.PSObject.Copy(); $new.State='IN_PROGRESS'; $list=@($new) }
                }
            }
            return [pscustomobject]@{UnfinishedTasks=$list}
        }.GetNewClosure()
        $normalSwitch=$params.SwitchInvokeProvider
        $params.SwitchInvokeProvider={param($mapped) $x.Phase='after'; & $normalSwitch $mapped}.GetNewClosure()
        $params.TaskContinuationProvider={
            param($tasks,$utc)
            foreach ($task in $tasks) { $x.Sent++; $x.Target=$task.ThreadId; $x.Turn=$task.UnfinishedTurnId }
            [pscustomobject]@{Status='CONTINUATION_VERIFIED';ReasonCode='OK';Detail='synthetic';ResumedCount=$x.Sent;SessionContinuationVerified=$true}
        }.GetNewClosure()
        $testResult=Invoke-AutoSwitchAndRestartCore @params
        if ($scenario -eq 'onlyA') {
            Assert-Equal $testResult.Status 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' "Verified $scenario"
            Assert-Equal $x.Sent 1 "Single submit $scenario"
            Assert-Equal $x.Target $mt1.ThreadId "Thread A only $scenario"
            Assert-Equal $x.Turn $mt1.UnfinishedTurnId "Original turn $scenario"
        } else {
            Assert-Equal $x.Sent 0 "No substitute continuation $scenario"
            Assert-Equal $m.State.RestartCalls 0 "No unsafe restart $scenario"
            if ($scenario -in @('newerB','olderB','Bappears','scheduledOverride','quota')) {
                Assert-Equal $testResult.ReasonCode 'OTHER_ACTIVE_TASK' "Active B protected even with a matching event: $scenario"
            }
            if ($scenario -in @('Aremoved','changedTurn','mutation','changedPath','changedState','noTasksThenB','Bappears')) {
                Assert-Equal $m.State.SwitchCalls 1 "Drift after switch $scenario"
                Assert-True (Read-AutoSwitchLatchFile $params.LatchFilePath).IsLocked "Drift locks $scenario"
            } else {
                Assert-Equal $m.State.SwitchCalls 0 "Precheck rejects $scenario"
            }
        }
    }

    # Scheme A pipeline tests: QT in-progress -> FAILED_USAGE_LIMIT (same turn), QT 0 tasks, and wrong-turn transition lock
    foreach ($scA in @('quotaInProgressToLimit','quotaZeroTasksCompleted','inProgressToLimitWrongTurn')) {
        $mA = New-DefaultMocks -ActivePct 5
        $qtStart = $mt1.LastEventTimestampUtc.AddSeconds(-10)
        $qtStamp = $mt1.LastEventTimestampUtc
        $qtKey = 'QT.' + $qtStamp.Ticks + '.' + (Get-CcLimitEventKey $mt1.ThreadId 'QT:' $qtStamp)
        $aBase = $mt1.PSObject.Copy()
        $aBase.State = 'IN_PROGRESS'
        $aBase.LastEventTimestampUtc = $qtStart
        $aBase | Add-Member -NotePropertyName LastStartedTsUtc -NotePropertyValue $qtStart -Force
        $aBase | Add-Member -NotePropertyName FileLength -NotePropertyValue 1024 -Force
        $aBase | Add-Member -NotePropertyName LimitAccountHash -NotePropertyValue '' -Force
        $stA = @{ Phase='before'; Sent=0; Target=''; Turn=''; Base=$aBase; Scenario=$scA; Stamp=$qtStamp }
        $pA = @{ Apply=$true; UnattendedAutoSwitch=$true; AutoContinueTasks=$true; TriggerEventKey=$qtKey; MultiTaskPolicy='Block'; LatchFilePath=(New-TempLatch) }
        foreach ($prop in $mA.PSObject.Properties) { if ($prop.Name.EndsWith('Provider')) { $pA[$prop.Name] = $prop.Value } }
        $pA.PreRestartTaskProvider = {
            if ($stA.Scenario -eq 'quotaZeroTasksCompleted') {
                return [pscustomobject]@{ UnfinishedTasks = @() }
            }
            $tCur = $stA.Base.PSObject.Copy()
            if ($stA.Phase -eq 'after') {
                $tCur.State = 'FAILED_USAGE_LIMIT'
                $tCur.FileLength = $stA.Base.FileLength + 512
                $tCur.LastEventTimestampUtc = $stA.Stamp.AddSeconds(5)
                if ($stA.Scenario -eq 'inProgressToLimitWrongTurn') {
                    $tCur.UnfinishedTurnId = 'different-turn-id'
                }
            }
            return [pscustomobject]@{ UnfinishedTasks = @($tCur) }
        }.GetNewClosure()
        $origSwA = $pA.SwitchInvokeProvider
        $pA.SwitchInvokeProvider = { param($mapped) $stA.Phase='after'; & $origSwA $mapped }.GetNewClosure()
        $pA.TaskContinuationProvider = {
            param($tasks,$utc)
            foreach ($task in $tasks) { $stA.Sent++; $stA.Target=$task.ThreadId; $stA.Turn=$task.UnfinishedTurnId }
            [pscustomobject]@{Status='CONTINUATION_VERIFIED';ReasonCode='OK';Detail='synthetic';ResumedCount=$stA.Sent;SessionContinuationVerified=$true}
        }.GetNewClosure()
        $resA = Invoke-AutoSwitchAndRestartCore @pA
        if ($scA -eq 'quotaInProgressToLimit') {
            Assert-Equal $resA.Status 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' 'QT same-turn IN_PROGRESS->FAILED_USAGE_LIMIT verified'
            Assert-Equal $stA.Sent 1 'QT same-turn transition sends once'
            Assert-Equal $stA.Target $mt1.ThreadId 'QT same-turn keeps Thread A'
            Assert-Equal $stA.Turn $mt1.UnfinishedTurnId 'QT same-turn keeps original TurnId'
        } elseif ($scA -eq 'quotaZeroTasksCompleted') {
            Assert-Equal $resA.Status 'SWITCH_AND_RESTART_VERIFIED' 'QT 0 tasks switches and restarts cleanly'
            Assert-Equal $mA.State.SwitchCalls 1 'QT 0 tasks invoked switch once'
            Assert-Equal $mA.State.RestartCalls 1 'QT 0 tasks restarted once'
            Assert-Equal $stA.Sent 0 'QT 0 tasks does not send continuation'
            Assert-True (!(Read-AutoSwitchLatchFile $pA.LatchFilePath).IsLocked) 'QT 0 tasks leaves latch clear'
        } else {
            Assert-Equal $resA.Status 'UNKNOWN_LOCKED' 'Wrong-turn transition locks after switch'
            Assert-Equal $mA.State.SwitchCalls 1 'Wrong-turn transition occurred after switch'
            Assert-Equal $mA.State.RestartCalls 0 'Wrong-turn transition blocks restart'
            Assert-Equal $stA.Sent 0 'Wrong-turn transition sends nothing'
            Assert-True (Read-AutoSwitchLatchFile $pA.LatchFilePath).IsLocked 'Wrong-turn transition leaves latch locked'
        }
    }
    # Same turn timing, quota identity, and zero-task versus unproven-target distinction.
    $progress = $aBase.PSObject.Copy()
    $progress | Add-Member -NotePropertyName LastStartedTurnId -NotePropertyValue $progress.UnfinishedTurnId -Force
    $later = $progress.PSObject.Copy()
    $later.LastEventTimestampUtc = $qtStamp.AddSeconds(2)
    $later.FileLength += 128
    $clockSample = $qtStamp.AddSeconds(25)
    Assert-True (Test-CcTaskEvent $later $qtKey $clockSample ([datetime]::MinValue) 'aaaabbbbcccc') 'Quota event follows the proven start'
    Assert-Equal @(Confirm-CcTaskPins @($progress) @($later)).Count 1 'A growing active turn stays bound'
    $changedStart = $later.PSObject.Copy()
    $changedStart.LastStartedTsUtc = $later.LastStartedTsUtc.AddSeconds(1)
    Assert-ThrowsContaining {Confirm-CcTaskPins @($progress) @($changedStart)} 'TASK_TARGET_CHANGED' 'Do not accept a different start'
    $wrongAccount = $later.PSObject.Copy()
    $wrongAccount.State='FAILED_USAGE_LIMIT'
    $wrongAccount.LimitAccountHash='111122223333'
    Assert-True (!(Test-CcTaskEvent $wrongAccount $qtKey $clockSample ([datetime]::MinValue) 'aaaabbbbcccc')) 'Other account cannot claim QT event'
    Assert-ThrowsContaining { Confirm-CcTaskPins @($progress) @($wrongAccount) -ExpectedAccount 'aaaabbbbcccc' } 'TASK_TARGET_CHANGED' 'Foreign limit after switch blocked'
    $orphan = [pscustomobject]@{ ThreadId=$progress.ThreadId; Turn=$progress.UnfinishedTurnId }
    $unknownStage={ [pscustomobject]@{ Status='OK'; UnfinishedTasks=@(); UnprovenLimits=@($orphan) } }
    Assert-ThrowsContaining {Read-CcTaskSnapshot $unknownStage $qtKey} 'TRIGGER_TARGET_UNPROVEN' 'Unprovable target must not pass as zero tasks'
    $orphan.ThreadId='44444444-4444-4444-4444-444444444444'
    Assert-Equal @(Read-CcTaskSnapshot $unknownStage $qtKey).Count 0 'An unrelated unproven target does not block completed threads'
    Assert-Equal (Get-CcQuotaFailureCode 'WINDOW_ERROR:CC Switch Tauri Window is not visible.') 'CC_SWITCH_HIDDEN' 'Safe hidden status'
    Assert-Equal (Get-CcQuotaFailureCode 'WINDOW_ERROR:Expected exactly one cc-switch process (found 0).') 'CC_SWITCH_NOT_RUNNING' 'Separate absence from hidden'
    Assert-Equal (Get-CcQuotaFailureCode 'PAGE_ERROR:unavailable') 'CODEX_PAGE_UNPROVEN' 'Safe page status'
    Assert-Equal (Get-CcQuotaFailureCode 'An edit dialog/form is open') 'CODEX_EDIT_DIALOG_OPEN' 'Differentiate an unsafe modal'
    Assert-Equal (Get-CcQuotaFailureCode 'Timed out waiting for Codex card list page.') 'CODEX_PAGE_TIMEOUT' 'Separate readiness timeout'
    Assert-Equal (Get-CcQuotaFailureCode 'PAGE_ERROR:Ambiguous card page.') 'CODEX_PAGE_AMBIGUOUS' 'Ambiguity does not masquerade as slow loading'
    Assert-Equal (Get-CcQuotaFailureCode 'PAGE_ERROR:Codex button changed.') 'CODEX_PAGE_CHANGED' 'Unstable control has its own safe code'
    Assert-Equal (Get-CcQuotaFailureCode 'Could not observe active quota refresh start and complete') 'ACTIVE_REFRESH_UNVERIFIED' 'Safe refresh status'
    Assert-Equal (Get-CcQuotaFailureCode 'unrecognized simulated output') 'ACTIVE_QUOTA_CHECK_FAILED' 'No free text diagnostic'

    # Propagate per-relaunch evidence only from the verified restart callback.
    $pipeline = New-DefaultMocks -ActivePct 4
    $handoff = @{ Received=$false; Count=0 }
    $arguments = @{Apply=$true; UnattendedAutoSwitch=$true; AutoContinueTasks=$true; LatchFilePath=(New-TempLatch)}
    foreach ($prop in $pipeline.PSObject.Properties) { if ($prop.Name.EndsWith('Provider')) { $arguments[$prop.Name]=$prop.Value } }
    $arguments.PreRestartTaskProvider={ [pscustomobject]@{UnfinishedTasks=@($fakeTask1)} }
    $arguments.CodexRestartProvider={ [pscustomobject]@{RestartVerified=$true;NewRootPid=7272;DesktopLaunch=[pscustomobject]@{RootPid=7272;ThreadId=$fakeTask1.ThreadId}} }
    $arguments.TaskContinuationProvider={
        param($tasks,$end,$launch)
        $handoff.Received=($launch.RootPid -eq 7272 -and $launch.ThreadId -ceq $tasks[0].ThreadId)
        $handoff.Count++
        [pscustomobject]@{ Status='CONTINUATION_VERIFIED'; ReasonCode='OK'; ResumedCount=1; SessionContinuationVerified=$true; Detail='synthetic' }
    }
    $handoffResult=Invoke-AutoSwitchAndRestartCore @arguments
    Assert-True $handoff.Received 'Launch belongs to the same thread'
    Assert-Equal $handoff.Count 1 'Launch consumed once'
    Assert-Equal $handoffResult.Status 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' 'Compatible handoff'
    # Wake-up racing the WebView: re-observe reads but never repeat navigation.
    $cold=@{Calls=0;Clicks=0}
    $readyPage = Wait-CcCardPageReady -Attempts 9 -DelayMs 0 -Observe {
        $cold.Calls++
        if ($cold.Calls -le 3) { return @{ Kind='PENDING' } }
        if ($cold.Calls -le 6) { return @{Kind='NAVIGATE';Key='codex'} }
        return @{Kind='READY';Key='A';Summary='stable'}
    } -Navigate { $cold.Clicks++ }
    Assert-Equal $readyPage 'stable' 'Rendered after tray wake'
    Assert-Equal $cold.Clicks 1 'Slow navigation issued once'
    Assert-Equal $cold.Calls 8 'Two consecutive successful reads'
    $cold.Clicks=0
    Assert-ThrowsContaining {Wait-CcCardPageReady { @{Kind='PENDING'} } { $cold.Clicks++ } 3 0} 'Timed out' 'Pending state bounded'
    Assert-ThrowsContaining {Wait-CcCardPageReady { @{Kind='EDIT'} } { $cold.Clicks++ } 3 0} 'edit dialog' 'Edit interrupts wait'
    Assert-ThrowsContaining {Wait-CcCardPageReady { @{Kind='DRIFT'} } { $cold.Clicks++ } 3 0} 'QUOTA_IDENTITY_CHANGED' 'Window replacement stops wait'
    $cold.Calls=0
    Assert-ThrowsContaining {Wait-CcCardPageReady { $cold.Calls++; @{Kind='READY'; Key=[string]$cold.Calls;Summary='no'} } { $cold.Clicks++ } 3 0} 'QUOTA_IDENTITY_CHANGED' 'Two different accounts must not settle'
    Assert-Equal $cold.Clicks 0 'No navigation during failed reads'
    $cold.Clicks=0
    Assert-ThrowsContaining {Wait-CcCardPageReady { @{Kind='NAVIGATE';Key='codex'} } { $cold.Clicks++;throw 'uncertain nav' } 6 0} 'uncertain nav' 'Do not repeat uncertain navigation'
    Assert-Equal $cold.Clicks 1 'No uncertain navigation retry'

    $activeSim=[pscustomobject]@{ActiveCardName='A'; ActiveAccountSha256Prefix='aaaa';WindowHwnd=606;WindowProcessId=1002;FiveHourRemaining=5;FreshRefreshVerified=$true}
    foreach ($mode in @('valid','emptyThenReady','emptyTwice','thresholdFilter','stale','drift','quotaChanged','identityError','alreadyInvoked')) {
        $calls=@{Reads=0;Quota=0}
        $lookup = {
            $calls.Reads++
            if ($mode -eq 'valid' -or ($mode -eq 'emptyThenReady' -and $calls.Reads -eq 2)) {return [pscustomobject]@{Status='MAPPED'}}
            $code=if ($mode -eq 'identityError') {'AMBIGUOUS_CARD_IDENTITY'} else {'NO_ELIGIBLE_CANDIDATE'}
            [pscustomobject]@{Status='FAILED';ReasonCode=$code;EmptyRefresh=($mode -ne 'thresholdFilter');SwitchInvoked=($mode -eq 'alreadyInvoked');RestartInvoked=$false}
        }
        $readQuota={
            $calls.Quota++
            $fresh=$activeSim.PSObject.Copy()
            if ($mode -eq 'drift') { $fresh.WindowHwnd++ }
            if ($mode -eq 'stale') { $fresh.FreshRefreshVerified=$false }
            if ($mode -eq 'quotaChanged') { $fresh.FiveHourRemaining=70 }
            $fresh
        }
        if ($mode -in @('drift','quotaChanged','stale')) {
            Assert-ThrowsContaining { Invoke-CcCandidateLookup $activeSim $lookup $readQuota 0 } 'CANDIDATE_RETRY_' "Stop on $mode"
        } else {
            $res=Invoke-CcCandidateLookup $activeSim $lookup $readQuota 0
            $expectedStatus=if ($mode -in @('valid','emptyThenReady')) { 'MAPPED' } else { 'FAILED' }
            Assert-Equal $res.Status $expectedStatus "Candidate lookup $mode"
        }
        Assert-Equal $calls.Reads (1+[int]($mode -in @('emptyThenReady','emptyTwice'))) "Bounded attempts $mode"
        Assert-Equal $calls.Quota ([int]($mode -in @('emptyThenReady','emptyTwice','drift','stale','quotaChanged'))) "Recheck quota on retry only $mode"
    }
    $rootExe=Join-Path $instLoc 'app\ChatGPT.exe'
    $busyTree=[pscustomobject]@{DesktopRunning=$true;RootPid=310102;CreatedUtc=$t0;ExpectedExe=$rootExe;Aumid='mock'
        TreePids=@(310102,310103);TreeCreatedUtcMap=@{310102=$t0;310103=$t0};TreePaths=@{310102=$rootExe;310103='C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'}}
    $idleTree=$busyTree.PSObject.Copy()
    $idleTree.TreePids=@(310102)
    $readCount=@{N=0}
    $waitResult=Wait-CcTrustedDesktopTree { $readCount.N++; if($readCount.N -lt 3){$busyTree}else{$idleTree} } $instLoc 4 0
    Assert-Equal $readCount.N 3 'Wait only for natural child exit'
    Assert-Equal $waitResult.TreePids.Count 1 'Only newly confirmed members returned'
    Assert-ThrowsContaining { Wait-CcTrustedDesktopTree { $busyTree } $instLoc 3 0 } 'DESKTOP_EXTERNAL_CHILD_BUSY' 'No permission to kill external tools'
    $driftTree=$idleTree.PSObject.Copy(); $driftTree.CreatedUtc=$t0.AddSeconds(1)
    $readCount.N=0
    Assert-ThrowsContaining {Wait-CcTrustedDesktopTree { $readCount.N++;if ($readCount.N -eq 1){$busyTree}else{$driftTree} } $instLoc 2 0} 'DESKTOP_IDENTITY_CHANGED' 'New process cannot inherit preflight'
    $readCount.N=0
    $waitOrigOk=Wait-CcTrustedDesktopTree -ReadTree { $readCount.N++; if($readCount.N -lt 3){$busyTree}else{$idleTree} } -Install $instLoc -Attempts 4 -DelayMs 0 -ExpectedOriginal $idleTree
    Assert-Equal $readCount.N 3 'Post-switch restart waits briefly for transient child exit'
    Assert-Equal $waitOrigOk.RootPid 310102 'Original root verified after child exit'
    Assert-ThrowsContaining { Wait-CcTrustedDesktopTree -ReadTree { $driftTree } -Install $instLoc -Attempts 2 -DelayMs 0 -ExpectedOriginal $idleTree } 'DESKTOP_IDENTITY_CHANGED' 'Post-switch restart rejects drifted root immediately'
    Assert-ThrowsContaining { Wait-CcTrustedDesktopTree -ReadTree { $busyTree } -Install $instLoc -Attempts 2 -DelayMs 0 -ExpectedOriginal $idleTree } 'DESKTOP_EXTERNAL_CHILD_BUSY:An external child remained active before restart.' 'Post-switch restart reports persistent external child'

    # A transient CIM omission must neither authorize a blind switch nor be permanent.
    $missingTree = $busyTree.PSObject.Copy()
    $missingTree.TreePaths = @{310102=$rootExe;310103=''}
    $countMissing = @{N=0}
    $waited=Wait-CcTrustedDesktopTree { $countMissing.N++; if ($countMissing.N -lt 3) { $missingTree } else { $idleTree } } $instLoc 5 0
    Assert-Equal $countMissing.N 3 'Refresh the full tree when a child path was unavailable'
    Assert-Equal $waited.TreePids.Count 1 'Only the new snapshot permits continuation'
    $countMissing.N=0
    Assert-ThrowsContaining { Wait-CcTrustedDesktopTree { $countMissing.N++; $missingTree } $instLoc 5 0 } 'DESKTOP_CHILD_PATH_UNAVAILABLE' 'Bounded lookup never trusts a missing path'
    Assert-Equal $countMissing.N 5 'Missing path attempts are bounded'
    Assert-ThrowsContaining { Wait-CcTrustedDesktopTree { $missingTree } $instLoc 2 0 $idleTree } 'DESKTOP_CHILD_PATH_UNAVAILABLE' 'Also block after switch when evidence stays unavailable'
    $countMissing.N=0
    Assert-ThrowsContaining { Wait-CcTrustedDesktopTree { $countMissing.N++; if ($countMissing.N -eq 1) {$missingTree} else {$driftTree} } $instLoc 5 0 } 'DESKTOP_IDENTITY_CHANGED' 'Do not inherit a changed root on a retry'
    $malformedTree=$missingTree.PSObject.Copy()
    $malformedTree.TreePaths=@{310102=$rootExe;310103=($instLoc+'\app\..\unknown.exe')}
    $countMissing.N=0
    Assert-ThrowsContaining { Wait-CcTrustedDesktopTree { $countMissing.N++; $malformedTree } $instLoc 5 0 } 'DESKTOP_MEMBER_PATH_INVALID' 'Invalid paths never use the missing path fallback'
    Assert-Equal $countMissing.N 1 'Invalid path rejected immediately'
    $timeGone=$busyTree.PSObject.Copy();$timeGone.TreeCreatedUtcMap=@{310102=$t0}
    Assert-ThrowsContaining { Wait-CcTrustedDesktopTree { $timeGone } $instLoc 2 0 } 'MISSING_PROCESS_IDENTITY' 'Creation time remains mandatory'
    $preflightArgs.CodexTreeProvider={ Wait-CcTrustedDesktopTree { $missingTree } $instLoc 2 0 }
    $blockedMissing = Invoke-AutoSwitchAndRestartCore @preflightArgs
    Assert-Equal $blockedMissing.ReasonCode 'DESKTOP_CHILD_PATH_UNAVAILABLE' 'Actionable diagnostic before switch'
    Assert-Equal $preflight.State.SwitchCalls 0 'No switch after failed metadata retries'
    Assert-Equal $preflight.State.RestartCalls 0 'No restart after failed metadata retries'
    Assert-True (!(Test-Path -LiteralPath $preflightArgs.LatchFilePath)) 'Metadata preflight never writes a switch latch'

    # No live process access. Provide all fallback evidence through a mock.
    $sidLocal=[Diagnostics.Process]::GetCurrentProcess().SessionId
    $fixtureRoot=[pscustomobject]@{ProcessId=401001;ParentProcessId=0;SessionId=$sidLocal;Name='ChatGPT.exe'
        CreationDate=$t0;ExecutablePath=$rootExe;CommandLine='mock'}
    $fixtureChild=[pscustomobject]@{ProcessId=401002;ParentProcessId=401001;SessionId=$sidLocal;Name='node.exe'
        CreationDate=$t0.AddSeconds(3);ExecutablePath='';CommandLine='mock'}
    $probeEvidence=[pscustomobject]@{ProcessId=401002;SessionId=$sidLocal;CreatedUtc=$fixtureChild.CreationDate;Path=$auxNode}
    $evState=@{Count=0}
    $fakeProbe={param($id) $evState.Count++;$probeEvidence}
    $observed=Resolve-CodexDesktopTargetTree @($fixtureRoot,$fixtureChild) $instLoc 'mock' $fakeProbe
    Assert-Equal $evState.Count 1 'One second-source read for one blank image'
    Assert-Equal $observed.TreePaths[401002] $auxNode 'Same PID, time, session and filename recovered'
    Assert-CcDesktopTreePaths $observed $instLoc
    foreach($failure in @('pid','session','timestamp','filename','unknownCommand','missing','exception','duplicate')) {
        $badProbe=$probeEvidence.PSObject.Copy(); $probeChild=$fixtureChild.PSObject.Copy()
        switch($failure) {
            'pid' {$badProbe.ProcessId++}
            'session' {$badProbe.SessionId++}
            'timestamp' {$badProbe.CreatedUtc=$badProbe.CreatedUtc.AddMilliseconds(1)}
            'filename' {$badProbe.Path='C:\Mock\other.exe'}
            'unknownCommand' {$probeChild.CommandLine=''}
            'missing' {$badProbe=$null}
            'duplicate' {$badProbe=@($badProbe,$badProbe)}
        }
        $badTree=Resolve-CodexDesktopTargetTree @($fixtureRoot,$probeChild) $instLoc 'mock' { if ($failure -eq 'exception') {throw 'mock'}; $badProbe }
        Assert-Equal $badTree.TreePaths[401002] '' "Fallback refused: $failure"
        Assert-ThrowsContaining { Assert-CcDesktopTreePaths $badTree $instLoc } 'DESKTOP_CHILD_PATH_UNAVAILABLE' "No trust after failed evidence: $failure"
    }
    $foreignEvidence=$probeEvidence.PSObject.Copy();$foreignEvidence.Path='C:\Mock\node.exe'
    $foreignTree=Resolve-CodexDesktopTargetTree @($fixtureRoot,$fixtureChild) $instLoc 'mock' {$foreignEvidence}
    Assert-ThrowsContaining { Assert-CcDesktopTreePaths $foreignTree $instLoc } 'DESKTOP_MEMBER_IDENTITY_CHANGED' 'A recovered path still needs the exact allowlist'
    $emptyRoot=$fixtureRoot.PSObject.Copy();$emptyRoot.ExecutablePath=''
    Assert-ThrowsContaining { Resolve-CodexDesktopTargetTree @($emptyRoot) $instLoc 'mock' $fakeProbe } 'DESKTOP_ROOT_PATH_UNAVAILABLE' 'Unknown root cannot look like a stopped Desktop'
    $oldChild=$fixtureChild.PSObject.Copy(); $oldChild.CreationDate=$t0.AddSeconds(-5)
    $olderLeaf=$oldChild.PSObject.Copy();$olderLeaf.ProcessId=401003;$olderLeaf.ParentProcessId=401002
    $evState.Count=0
    $unrelated=Resolve-CodexDesktopTargetTree @($fixtureRoot,$oldChild,$olderLeaf) $instLoc 'mock' $fakeProbe
    Assert-Equal $unrelated.TreePids.Count 1 'A stale parent PID must not capture an older unrelated process tree'
    Assert-Equal $evState.Count 0 'Never inspect the path of an unrelated old subtree'
    Assert-True (!(Test-CcPredatesParent $t0 $t0)) 'Equal timestamps do not exclude a child'
    Assert-True (!(Test-CcPredatesParent $t0.AddTicks(-5) $t0)) 'Sub-millisecond differences remain ambiguous'
    Assert-True (!(Test-CcPredatesParent $null $t0)) 'Missing timestamps are not proof of a stale edge'
    $protectedUnknown=$fixtureChild.PSObject.Copy();$protectedUnknown.Name='extension-host.exe'
    Assert-ThrowsContaining { Resolve-CodexDesktopTargetTree @($fixtureRoot,$protectedUnknown) $instLoc 'mock' $fakeProbe } 'PROTECTED_PROCESS_OVERLAP' 'Protection has priority over secondary path evidence'
    Assert-Equal $evState.Count 0 'No fallback for a known protected process'
    Assert-True ($null -ne (Get-Command Get-CcDesktopInputSample -CommandType Function -ErrorAction Stop)) 'Input sampler exported to the restart pipeline'

    foreach ($variantTree in @('exit','changedStart','lateChild','unknownFailure','appeared')) {
        $xTree=@{Count=0}
        $treeMock=New-DefaultMocks -ActivePct 5
        $treeArgs=@{Apply=$true;UnattendedAutoSwitch=$true;LatchFilePath=(New-TempLatch)}
        foreach($prop in $treeMock.PSObject.Properties) { if($prop.Name.EndsWith('Provider')) { $treeArgs[$prop.Name]=$prop.Value } }
        $treeArgs.CodexTreeProvider={
            $xTree.Count++
            if($xTree.Count -eq 1){
                if($variantTree -eq 'appeared'){return [pscustomobject]@{DesktopRunning=$false;RootPid=0;TreePids=@();Aumid='mock'}}
                return $idleTree
            }
            switch($variantTree){
                'exit' {return [pscustomobject]@{DesktopRunning=$false}}
                'changedStart' {return $driftTree}
                'lateChild' {throw 'DESKTOP_CHILD_PATH_UNAVAILABLE:synthetic'}
                'unknownFailure' {throw 'untrusted input'}
                'appeared' {return $idleTree}
            }
        }
        $blockedTree=Invoke-AutoSwitchAndRestartCore @treeArgs
        $treeCode=switch ($variantTree) {
            'lateChild' {'DESKTOP_CHILD_PATH_UNAVAILABLE'}
            'unknownFailure' {'DESKTOP_RECHECK_FAILED'}
            default {'DESKTOP_IDENTITY_CHANGED'}
        }
        Assert-Equal $xTree.Count 2 "Two tree reads before a switch: $variantTree"
        Assert-Equal $blockedTree.ReasonCode $treeCode "Safe desktop drift code: $variantTree"
        Assert-Equal $treeMock.State.SwitchCalls 0 "No switch on drift: $variantTree"
        Assert-Equal $treeMock.State.RestartCalls 0 "No restart on drift: $variantTree"
        Assert-True (!(Test-Path -LiteralPath $treeArgs.LatchFilePath)) "No latch on drift: $variantTree"
    }

    foreach ($arg in @('resume','resume --last','resume --all','resume -C "C:\mock"','resume unknown',
                       'resume --last 22222222-2222-4222-8222-222222222222','resume "11111111-1111-4111-8111-111111111111"','')) {
        $line='codex.exe '+$arg
        $out=@(Test-CcConflictingCliResumeProcess @([pscustomobject]@{Name='codex.exe';CommandLine=$line}) $target6E4)
        Assert-Equal $out.Count 1 'Single Boolean conflict signal'
        Assert-True ($out[0] -is [bool] -and $out[0]) 'Uncertain or same target is a conflict'
    }
    Assert-True (!(Test-CcCliRelease @{Pending=$true} {$false})) 'A live child prevents relaunch'
    Assert-True (!(Test-CcCliRelease @{Pending=$false} {$true})) 'External writer prevents relaunch'
    Assert-True (!(Test-CcCliRelease @{Pending=$false} {throw 'unknown'})) 'Missing writer evidence prevents relaunch'
    Assert-True (!(Test-CcCliRelease @{Pending=$false} {$null})) 'Empty writer result prevents relaunch'
    Assert-True (!(Test-CcCliRelease @{Pending=$false} {$false;$false})) 'Ambiguous writer result prevents relaunch'
    Assert-True (Test-CcCliRelease @{Pending=$false} {$false}) 'Released and no conflicting writer'
    foreach ($scenario in @('contextCwd','contextApproval','contextSandbox','lateWork','busyBefore','busyDuring','busyAfter','reserved','noAuto','unknown')) {
        $m=New-DefaultMocks -ActivePct 5
        $a=$fakeTask1.PSObject.Copy()
        $a|Add-Member Cwd 'C:\fake'
        $a|Add-Member ApprovalPolicy 'on-request'
        $a|Add-Member SandboxType 'read-only'
        $cases=@{Calls=0;Checks=0}
        $params=@{Apply=$true;UnattendedAutoSwitch=$true;AutoContinueTasks=($scenario -ne 'noAuto')
            ContinuationMode='ExecResume';LatchFilePath=(New-TempLatch)}
        foreach($p in $m.PSObject.Properties){if($p.Name.EndsWith('Provider')){$params[$p.Name]=$p.Value}}
        $params.PreRestartTaskProvider={
            $cases.Calls++
            $next=$a.PSObject.Copy()
            $list=@($next)
            if($cases.Calls -gt 1){
                switch($scenario){
                    'contextCwd' {$next.Cwd='C:\changed'}
                    'contextApproval' {$next.ApprovalPolicy='never'}
                    'contextSandbox' {$next.SandboxType='workspace-write'}
                    'lateWork' {$other=$next.PSObject.Copy();$other.ThreadId='33333333-3333-3333-3333-333333333333';$list=@($next,$other)}
                }
            }
            [pscustomobject]@{UnfinishedTasks=$list}
        }
        $params.ContinuationCheckProvider={
            param($targets)
            $cases.Checks++
            if($scenario -eq 'reserved'){return 'CONTINUATION_ALREADY_RESERVED'}
            if($scenario -eq 'unknown'){return $null}
            if($scenario -eq 'busyBefore' -or ($scenario -eq 'busyDuring' -and $cases.Checks -eq 2) -or
               ($scenario -eq 'busyAfter' -and $cases.Checks -eq 3)){return 'CLI_WRITER_CONFLICT'}
            return 'OK'
        }
        $resultMock=Invoke-AutoSwitchAndRestartCore @params
        $why=switch($scenario){
            'lateWork' {'OTHER_ACTIVE_TASK'}
            'noAuto' {'OTHER_ACTIVE_TASK'}
            'reserved' {'CONTINUATION_ALREADY_RESERVED'}
            'unknown' {'CONTINUATION_PREFLIGHT_FAILED'}
            default { if ($scenario.StartsWith('busy')) {'CLI_WRITER_CONFLICT'} else {'TASK_CONTEXT_CHANGED'} }
        }
        Assert-Equal $resultMock.ReasonCode $why "Failure reason $scenario"
        Assert-Equal $m.State.SwitchCalls ([int]($scenario -eq 'busyAfter')) "Stop before switch $scenario"
        Assert-Equal $m.State.RestartCalls 0 "Protect desktop $scenario"
        Assert-Equal (Read-AutoSwitchLatchFile $params.LatchFilePath).IsLocked ($scenario -eq 'busyAfter') "Latch only after switch $scenario"
    }
    # A non-empty string or multi-result pipeline is never affirmative evidence.
    foreach ($invalid in @('false','true',1,0,$null,@($true,$true))) {
        Assert-True (!(Test-CcVerifiedFlag ([pscustomobject]@{Flag=$invalid}) 'Flag')) 'Only actual true is affirmative'
    }
    Assert-True (!(Test-CcVerifiedFlag @([pscustomobject]@{Flag=$true},[pscustomobject]@{Flag=$true}) 'Flag')) 'Result cardinality is one'
    Assert-True (!(Test-CcCliRelease @{} {$false})) 'Missing release state blocks relaunch'
    Assert-True (Test-CcConflictingCliResumeProcess @([pscustomobject]@{Name='codex.exe';CommandLine='codex.exe resume 22222222-2222-4222-8222-222222222222'}) @()) 'An unknown target cannot rule out writer conflicts'

    $bound=$fakeTask1.PSObject.Copy()
    $bound | Add-Member ExpectedActiveHash '0123456789ab'
    $boundCopy=@(Confirm-CcTaskPins @($bound) @($fakeTask1))
    Assert-Equal $boundCopy[0].ExpectedActiveHash '0123456789ab' 'Final pre-close scan keeps original account'
    $late=$fakeTask1.PSObject.Copy(); $late | Add-Member LimitAccountHash 'abcdef123456'
    Assert-ThrowsContaining { Confirm-CcTaskPins $boundCopy @($late) } 'TASK_TARGET_CHANGED' 'Final scan blocks different account'
    Assert-Equal @(Confirm-CcTaskPins @() @() -SkipContinuation $true).Count 0 'SwitchOnly never invents a target'

    foreach ($fault in @('fresh','pctNull','pctString','pctFraction','target','desktop','confirm','pre','invoke','post','restart','writer','multiple','lateWorkAfter')) {
        $m=New-DefaultMocks -ActivePct 5
        $params=@{Apply=$true;ConfirmTargetCard=$cardE5Full;LatchFilePath=(New-TempLatch)}
        foreach($p in $m.PSObject.Properties){if($p.Name.EndsWith('Provider')){$params[$p.Name]=$p.Value}}
        $faultCounter=@{N=0}
        switch($fault){
            'fresh' {$m.State.FreshQuota='false'}
            'pctNull' {$m.State.ActivePct=$null}
            'pctString' {$m.State.ActivePct='0'}
            'pctFraction' {$m.State.ActivePct=0.1}
            'target' {
                $mapOrig=$params.CandidateMapProvider
                $params.CandidateMapProvider={param($x) $f=& $mapOrig $x; $f.CandidateRemaining=101; return $f}.GetNewClosure()
            }
            'desktop' {$m.State.DesktopRunning='false'}
            'confirm' {$params.Remove('ConfirmTargetCard'); $m.State.ApproveConfirm='false'}
            'pre' {$m.State.PreSwitchValid='false'}
            'invoke' {$m.State.SwitchOk='false'}
            'post' {$m.State.PostSwitchVerified='false'}
            'restart' {
                $params.CodexRestartProvider={ $faultCounter.N++; [pscustomobject]@{RestartVerified='false';NewRootPid=44056;ReasonCode='OK';Detail='uncertain'} }
            }
            'writer' {
                $params.PreRestartTaskProvider={ [pscustomobject]@{UnfinishedTasks=@()} }
                $params.ContinuationCheckProvider={param($targets) if(!$targets.Count){return 'CLI_WRITER_CONFLICT'};return 'OK'}
            }
            'multiple' {
                $params.AutoContinueTasks=$true; $params.AllowMultipleTasks=$true; $params.ContinuationMode='ExecResume'
                $other=$fakeTask1.PSObject.Copy();$other.ThreadId='22222222-2222-4222-8222-222222222222'
                $params.PreRestartTaskProvider={ [pscustomobject]@{UnfinishedTasks=@($fakeTask1,$other)} }
            }
            'lateWorkAfter' {
                $params.AutoContinueTasks=$true
                $other=$fakeTask1.PSObject.Copy();$other.ThreadId='22222222-2222-4222-8222-222222222222'
                $params.PreRestartTaskProvider={
                    $faultCounter.N++;$list=@($fakeTask1)
                    if ($faultCounter.N -ge 3) { $list+=$other }
                    [pscustomobject]@{UnfinishedTasks=$list}
                }
            }
        }
        $faultResult=Invoke-AutoSwitchAndRestartCore @params
        $afterSwitch=$fault -in @('invoke','post','restart','lateWorkAfter')
        Assert-Equal $m.State.SwitchCalls ([int]$afterSwitch) "Single or zero switch $fault"
        Assert-Equal $m.State.RestartCalls 0 "No default restart $fault"
        Assert-True (!$faultResult.RestartVerified) "No restart claim $fault"
        Assert-Equal (Read-AutoSwitchLatchFile $params.LatchFilePath).IsLocked $afterSwitch "Latch on uncertainty $fault"
        if ($fault -eq 'restart') { Assert-Equal $faultCounter.N 1 'One uncertain restart only' }
        if ($fault -eq 'lateWorkAfter') { Assert-Equal $faultResult.ReasonCode 'OTHER_ACTIVE_TASK' 'Second active task after switch is protected' }
        if ($fault -eq 'writer') { Assert-Equal $faultResult.ReasonCode 'CLI_WRITER_CONFLICT' 'Detect-only runs respect writers even without unfinished tasks' }
        if ($fault -eq 'multiple') { Assert-Equal $faultResult.ReasonCode 'CLI_REQUIRES_ONE_TARGET' 'A second target cannot overwrite writer state' }
    }

    # Only individually attributed, recent failed tasks may join the event target.
    $mtTask1 = $fakeUlTask.PSObject.Copy()
    $mtTask2 = $fakeTask1.PSObject.Copy()
    $mtTask2 | Add-Member -NotePropertyName LastEventTimestampUtc -NotePropertyValue $mtTask1.LastEventTimestampUtc.AddSeconds(2) -Force
    $mtTask3 = $fakeTask1.PSObject.Copy(); $mtTask3.ThreadId = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee'; $mtTask3.UnfinishedTurnId = 'turn-mt-3'
    $mtTask3 | Add-Member -NotePropertyName LastEventTimestampUtc -NotePropertyValue $mtTask1.LastEventTimestampUtc.AddSeconds(4) -Force
    $mtTask4 = $fakeTask1.PSObject.Copy(); $mtTask4.ThreadId = 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff'; $mtTask4.UnfinishedTurnId = 'turn-mt-4'
    $mtTask4 | Add-Member -NotePropertyName LastEventTimestampUtc -NotePropertyValue $mtTask1.LastEventTimestampUtc.AddSeconds(6) -Force
    $mtEventKey = Get-CcLimitEventKey $mtTask1.ThreadId $mtTask1.UnfinishedTurnId $mtTask1.LastEventTimestampUtc
    $unrelatedActive=$mtTask2.PSObject.Copy()
    $mtTask2.State='FAILED_USAGE_LIMIT'
    $mtTask2 | Add-Member LimitAccountHash $mtTask1.LimitAccountHash
    foreach($fixture in @($mtTask1,$mtTask2)) {
        $fixture | Add-Member Originator 'Codex Desktop'
        $fixture | Add-Member LastStartedTurnId $fixture.UnfinishedTurnId
        $fixture | Add-Member LastEventTurnId $fixture.UnfinishedTurnId
        $fixture | Add-Member LastStartedTsUtc ($fixture.LastEventTimestampUtc.AddSeconds(-40))
    }
    $mtNow=$mtTask1.LastEventTimestampUtc.AddSeconds(30)
    $mtAcct=$mtTask1.LimitAccountHash
    $priorSwitch=$mtNow.AddMinutes(-5)
    foreach($invalid in @('expired','otherAccount','noAccount','missingStart','turnMismatch','otherClient','aborted','future')){
        $bad=$mtTask2.PSObject.Copy()
        switch($invalid){
            'expired' {$bad.LastEventTimestampUtc=$mtNow.AddMinutes(-35);$bad.LastStartedTsUtc=$mtNow.AddMinutes(-36)}
            'otherAccount' {$bad.LimitAccountHash='000000000000'}
            'noAccount' {$bad.LimitAccountHash=''}
            'missingStart' {$bad.LastStartedTsUtc=$null}
            'turnMismatch' {$bad.LastEventTurnId='unrelated'}
            'otherClient' {$bad.Originator='other'}
            'aborted' {$bad.State='ABORTED_OR_ERROR'}
            'future' {$bad.LastEventTimestampUtc=$mtNow.AddSeconds(10)}
        }
        $chosen=@(Select-CcDesktopBatch @($bad,$mtTask1) $mtTask1 $mtAcct $mtNow $priorSwitch 3)
        Assert-Equal $chosen.Count 1 "Exclude unsafe extra task $invalid"
        Assert-Equal $chosen[0].ThreadId $mtTask1.ThreadId "Keep original source $invalid"
    }
    $eligible=@(Select-CcDesktopBatch @($mtTask2,$mtTask1) $null $mtAcct $mtNow $priorSwitch 3)
    Assert-Equal $eligible.Count 2 'Two attributed failed tasks in scheduled batch'
    Assert-ThrowsContaining {Assert-CcBatchEligibility $eligible $false $mtAcct $mtNow.AddMinutes(3) $priorSwitch} 'BATCH_TARGET_UNPROVEN' 'Expired while awaiting switch'
    Assert-ThrowsContaining {Select-CcDesktopBatch @($mtTask1,$unrelatedActive) $mtTask1 $mtAcct $mtNow $priorSwitch 3} 'OTHER_ACTIVE_TASK' 'Independent work never interrupted'
    Assert-ThrowsContaining {Select-CcDesktopBatch @($mtTask1,$unrelatedActive) $null $mtAcct $mtNow $priorSwitch 3} 'OTHER_ACTIVE_TASK' 'Scheduled run protects independent active work'
    $clone=$mtTask2.PSObject.Copy();$clone.RolloutPath=$mtTask1.RolloutPath
    Assert-ThrowsContaining {Select-CcDesktopBatch @($mtTask1,$clone) $mtTask1 $mtAcct $mtNow $priorSwitch 3} 'BATCH_TARGET_UNPROVEN' 'Duplicate rollout path blocked'

    $mMulti = New-DefaultMocks -ActivePct 5
    $multiResumedIds = [Collections.Generic.List[string]]::new()
    $rMultiOk = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -ContinuationMode 'DesktopUiResume' -AllowMultipleTasks -MaxTasksToResume 3 -TriggerEventKey $mtEventKey -LatchFilePath (New-TempLatch) `
        -ClockProvider $mMulti.ClockProvider -ActiveQuotaProvider $mMulti.ActiveQuotaProvider -CandidateMapProvider $mMulti.CandidateMapProvider `
        -CodexTreeProvider $mMulti.CodexTreeProvider -ConfirmProvider $mMulti.ConfirmProvider -PreSwitchVerifyProvider $mMulti.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $mMulti.SwitchInvokeProvider -PostSwitchVerifyProvider $mMulti.PostSwitchVerifyProvider -CodexRestartProvider $mMulti.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($mtTask2, $mtTask1) } }.GetNewClosure()) `
        -TaskContinuationProvider ({
            param($tasks, $utc, $launch)
            foreach ($tk in $tasks) { [void]$multiResumedIds.Add([string]$tk.ThreadId) }
            return [pscustomobject]@{ Status = 'CONTINUATION_VERIFIED'; ReasonCode = 'OK'; Detail = '2/2 ok'; ResumedCount = @($tasks).Count; SessionContinuationVerified = $true }
        }.GetNewClosure())
    Assert-Equal $rMultiOk.Status 'SWITCH_RESTART_AND_CONTINUATION_VERIFIED' "Eligible multi-task run $($rMultiOk.ReasonCode)"
    Assert-Equal $multiResumedIds[0] $mtTask1.ThreadId 'Event target first even if another task is newer'
    Assert-Equal $rMultiOk.DetectedUnfinishedTaskCount 2 'Multi-task DesktopUiResume detects both tasks'
    Assert-Equal $rMultiOk.ResumedTaskCount 2 'Multi-task DesktopUiResume resumes both tasks'
    Assert-Equal $multiResumedIds.Count 2 'Multi-task continuation callback received both tasks'

    # Exceeding MaxTasksToResume blocks safely before switching
    $mTooMany = New-DefaultMocks -ActivePct 5
    $rTooMany = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -ContinuationMode 'DesktopUiResume' -AllowMultipleTasks -MaxTasksToResume 3 -TriggerEventKey $mtEventKey -LatchFilePath (New-TempLatch) `
        -ClockProvider $mTooMany.ClockProvider -ActiveQuotaProvider $mTooMany.ActiveQuotaProvider -CandidateMapProvider $mTooMany.CandidateMapProvider `
        -CodexTreeProvider $mTooMany.CodexTreeProvider -ConfirmProvider $mTooMany.ConfirmProvider -PreSwitchVerifyProvider $mTooMany.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $mTooMany.SwitchInvokeProvider -PostSwitchVerifyProvider $mTooMany.PostSwitchVerifyProvider -CodexRestartProvider $mTooMany.CodexRestartProvider `
        -PreRestartTaskProvider ({ return [pscustomobject]@{ UnfinishedTasks = @($mtTask1, $mtTask2, $mtTask3, $mtTask4) } }.GetNewClosure())
    Assert-Equal $rTooMany.Status 'BLOCKED' 'Multi-task count > MaxTasksToResume blocks safely'
    Assert-Equal $rTooMany.ReasonCode 'TOO_MANY_UNFINISHED_TASKS' 'Multi-task overflow reason code'
    Assert-Equal $mTooMany.State.SwitchCalls 0 'No switch invoked on TOO_MANY_UNFINISHED_TASKS'

    # Late appearing unpinned 3rd task after initial 2-task pin still fails closed at Step 6
    $mLate3 = New-DefaultMocks -ActivePct 5
    $late3Scan = @{ N = 0 }
    $rLate3 = Invoke-AutoSwitchAndRestartCore -Apply -UnattendedAutoSwitch -AutoContinueTasks -ContinuationMode 'DesktopUiResume' -AllowMultipleTasks -MaxTasksToResume 3 -TriggerEventKey $mtEventKey -LatchFilePath (New-TempLatch) `
        -ClockProvider $mLate3.ClockProvider -ActiveQuotaProvider $mLate3.ActiveQuotaProvider -CandidateMapProvider $mLate3.CandidateMapProvider `
        -CodexTreeProvider $mLate3.CodexTreeProvider -ConfirmProvider $mLate3.ConfirmProvider -PreSwitchVerifyProvider $mLate3.PreSwitchVerifyProvider `
        -SwitchInvokeProvider $mLate3.SwitchInvokeProvider -PostSwitchVerifyProvider $mLate3.PostSwitchVerifyProvider -CodexRestartProvider $mLate3.CodexRestartProvider `
        -PreRestartTaskProvider ({
            $late3Scan.N++
            $arr = if ($late3Scan.N -ge 2) { @($mtTask1, $mtTask2, $mtTask3) } else { @($mtTask1, $mtTask2) }
            return [pscustomobject]@{ UnfinishedTasks = $arr }
        }.GetNewClosure())
    Assert-Equal $rLate3.ReasonCode 'OTHER_ACTIVE_TASK' 'Late unpinned 3rd task before switch still caught by Assert-CcNoOtherWork'
    Assert-Equal $mLate3.State.SwitchCalls 0 'No switch when late unpinned 3rd task appears before Step 7'
    $independent=New-DefaultMocks -ActivePct 5
    $protectArgs=@{Apply=$true;UnattendedAutoSwitch=$true;AutoContinueTasks=$true;ContinuationMode='DesktopUiResume'
        AllowMultipleTasks=$true;MaxTasksToResume=3;TriggerEventKey=$mtEventKey;LatchFilePath=(New-TempLatch)
        PreRestartTaskProvider={ [pscustomobject]@{UnfinishedTasks=@($unrelatedActive,$mtTask1)} }}
    foreach($p in $independent.PSObject.Properties){if($p.Name.EndsWith('Provider')){$protectArgs[$p.Name]=$p.Value}}
    $protected=Invoke-AutoSwitchAndRestartCore @protectArgs
    Assert-Equal $protected.ReasonCode 'OTHER_ACTIVE_TASK' 'AllowMultipleTasks cannot enroll another live task'
    Assert-Equal $independent.State.SwitchCalls 0 'No switch around other work'
    Assert-Equal $independent.State.RestartCalls 0 'No restart around other work'
    $staleSingle=$mtTask2.PSObject.Copy()
    $staleSingle.LastEventTimestampUtc=$mtNow.AddMinutes(-35)
    $staleSingle.LastStartedTsUtc=$mtNow.AddMinutes(-36)
    $protectArgs.TriggerEventKey=''
    $protectArgs.PreRestartTaskProvider={ [pscustomobject]@{UnfinishedTasks=@($staleSingle)} }
    $invalidScheduled=Invoke-AutoSwitchAndRestartCore @protectArgs
    Assert-Equal $invalidScheduled.ReasonCode 'BATCH_TARGET_UNPROVEN' 'An old failure cannot become eligible just because other tasks finished'
    Assert-Equal $independent.State.SwitchCalls 0 'Stale scheduled failure never triggers a switch'
    $changedStart=$mtTask2.PSObject.Copy()
    $changedStart.LastStartedTsUtc=$mtTask2.LastStartedTsUtc.AddSeconds(1)
    Assert-ThrowsContaining {Confirm-CcTaskPins @($mtTask2) @($changedStart)} 'TASK_TARGET_CHANGED' 'Failed turn start must remain identical'

    Write-Output "ALL $($script:PassedAssertions) AUTO-SWITCH-AND-RESTART PIPELINE OFFLINE SYNTHETIC ASSERTIONS PASSED (OFFLINE SYNTHETIC TEST ONLY; NO REAL CC SWITCH OR CODEX TOUCHED)."
    exit 0
} finally {
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
