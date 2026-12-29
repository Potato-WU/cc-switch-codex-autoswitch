# Pure offline synthetic unit tests for cc-codex-start-all-timers.ps1 (Windows PowerShell 5.1).
# Touches NO real CC Switch window, NO Codex Desktop, NO credentials, and NO network.
# Pure 7-bit ASCII source.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptsDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'
if (-not (Test-Path -LiteralPath $scriptsDir)) { $scriptsDir = $PSScriptRoot }
$scriptPath = Join-Path $scriptsDir 'cc-codex-start-all-timers.ps1'
if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
    throw "Required script not found: $scriptPath"
}
. $scriptPath -LoadFunctionsOnly

$script:Passed = 0
function Assert-True {
    param([bool]$Cond, [string]$Msg)
    if (-not $Cond) { throw "ASSERTION FAILED: $Msg" }
    $script:Passed++
}
function Assert-Equal {
    param($Actual, $Expected, [string]$Msg)
    if ($Actual -cne $Expected) {
        throw "ASSERTION FAILED: $Msg (Expected='$Expected', Actual='$Actual')"
    }
    $script:Passed++
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern, [string]$Msg)
    $threw = $false
    $text  = ''
    try { & $Action } catch { $threw = $true; $text = [string]$_.Exception.Message }
    if (-not $threw) { throw "ASSERTION FAILED: $Msg (Did not throw)" }
    if ($Pattern -and $text -notmatch $Pattern) {
        throw "ASSERTION FAILED: $Msg (Expected='$Pattern', Actual='$text')"
    }
    $script:Passed++
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('cc_timer_test_' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempRoot -Force)

try {
    # 1. Test-CcSafeWarmupPrompt validation
    Assert-True (Test-CcSafeWarmupPrompt '111') '1A: default 111 valid'
    Assert-True (-not (Test-CcSafeWarmupPrompt '')) '1B: empty rejected'
    Assert-True (-not (Test-CcSafeWarmupPrompt "line1`nline2")) '1C: newline rejected'
    Assert-True (-not (Test-CcSafeWarmupPrompt ('x' * 201))) '1D: oversized prompt rejected'

    # 2. Select-CcTimerWarmupTargets: OnlyUnstarted vs AllAvailable vs filters & fail-closed exclusions
    $hActive = Get-AccountSha256Prefix 'alpha@example.invalid'
    $hIdle1  = Get-AccountSha256Prefix 'beta@example.invalid'
    $hIdle2  = Get-AccountSha256Prefix 'gamma@example.invalid'
    $hTimed  = Get-AccountSha256Prefix 'delta@example.invalid'
    $hZero   = Get-AccountSha256Prefix 'epsilon@example.invalid'
    $hExp    = Get-AccountSha256Prefix 'zeta@example.invalid'

    $cards = @(
        [pscustomobject]@{ CardName = 'Card_Alpha'; AccountHash = $hActive; IsActive = $true;  SwitchEnabled = $false },
        [pscustomobject]@{ CardName = 'Card_Beta';  AccountHash = $hIdle1;  IsActive = $false; SwitchEnabled = $true },
        [pscustomobject]@{ CardName = 'Card_Gamma'; AccountHash = $hIdle2;  IsActive = $false; SwitchEnabled = $true },
        [pscustomobject]@{ CardName = 'Card_Delta'; AccountHash = $hTimed;  IsActive = $false; SwitchEnabled = $true },
        [pscustomobject]@{ CardName = 'Card_Zero';  AccountHash = $hZero;   IsActive = $false; SwitchEnabled = $true },
        [pscustomobject]@{ CardName = 'Card_Zeta';  AccountHash = $hExp;    IsActive = $false; SwitchEnabled = $true },
        [pscustomobject]@{ CardName = 'Proxy_Card'; AccountHash = '';       IsActive = $false; SwitchEnabled = $true }
    )
    $quotas = @(
        [pscustomobject]@{ Account = 'alpha@example.invalid';   Remaining = 99;  Reset = '4h55m' },
        [pscustomobject]@{ Account = 'beta@example.invalid';    Remaining = 100; Reset = '' },
        [pscustomobject]@{ Account = 'gamma@example.invalid';   Remaining = 100; Reset = '' },
        [pscustomobject]@{ Account = 'delta@example.invalid';   Remaining = 95;  Reset = '3h12m' },
        [pscustomobject]@{ Account = 'epsilon@example.invalid'; Remaining = 0;   Reset = '1h10m' }
    )

    $pUnstarted = Select-CcTimerWarmupTargets -Cards $cards -QuotaReadings $quotas -Scope 'OnlyUnstarted'
    Assert-Equal $pUnstarted.ActiveCard 'Card_Alpha' '2A: preserves active card name'
    Assert-Equal $pUnstarted.Targets.Count 2 '2B: OnlyUnstarted picks exactly 2 unstarted 100% accounts'
    Assert-Equal $pUnstarted.Targets[0].CardName 'Card_Beta'  '2C: first unstarted target'
    Assert-Equal $pUnstarted.Targets[1].CardName 'Card_Gamma' '2D: second unstarted target'
    Assert-Equal $pUnstarted.Skipped.Count 5 '2E: active/timed/0%/expired/unbound cards skipped with reasons'

    $pAll = Select-CcTimerWarmupTargets -Cards $cards -QuotaReadings $quotas -Scope 'AllAvailable' -IncludeActive
    Assert-Equal $pAll.Targets.Count 4 '2F: AllAvailable + IncludeActive selects all 4 healthy positive accounts'

    $pFilt = Select-CcTimerWarmupTargets -Cards $cards -QuotaReadings $quotas -Scope 'OnlyUnstarted' -ExcludeCardNames @('Card_Gamma')
    Assert-Equal $pFilt.Targets.Count 1 '2G: ExcludeCardNames removes Card_Gamma'
    Assert-Equal $pFilt.Targets[0].CardName 'Card_Beta' '2H: remaining target after exclusion'

    # Duplicate hash card safety check
    $dupCards = $cards + @([pscustomobject]@{ CardName = 'Card_Beta_Dup'; AccountHash = $hIdle1; IsActive = $false; SwitchEnabled = $true })
    $pDup = Select-CcTimerWarmupTargets -Cards $dupCards -QuotaReadings $quotas -Scope 'OnlyUnstarted'
    Assert-Equal $pDup.Targets.Count 1 '2I: duplicate account hash safely skipped'

    # 3. Resolve-CcTimerTargetThread resolution + duplicate '111' disambiguation
    $tid1 = '11111111-1111-4111-8111-111111111111'
    $tid2 = '22222222-2222-4222-8222-222222222222'
    $tid3 = '33333333-3333-4333-8333-333333333333'
    $nowUtc = [datetime]::UtcNow
    $rollouts = @(
        [pscustomobject]@{ ThreadId = $tid1; Originator = 'Codex Desktop'; CwdLeaf = 'test'; RolloutPath = 'r1.jsonl'; LastActivityTsUtc = $nowUtc.AddMinutes(-20) },
        [pscustomobject]@{ ThreadId = $tid2; Originator = 'Codex Desktop'; CwdLeaf = 'test'; RolloutPath = 'r2.jsonl'; LastActivityTsUtc = $nowUtc.AddMinutes(-2) },
        [pscustomobject]@{ ThreadId = $tid3; Originator = 'Codex Desktop'; CwdLeaf = 'proj'; RolloutPath = 'r3.jsonl'; LastActivityTsUtc = $nowUtc.AddMinutes(-1) }
    )
    $idxMap = @{ $tid1 = '111'; $tid2 = '111'; $tid3 = 'other task' }

    $rExp = Resolve-CcTimerTargetThread -RequestedThreadId $tid1 -RecentRollouts $rollouts -IndexTitlesById $idxMap
    Assert-Equal $rExp.ThreadId $tid1 '3A: explicit ThreadId exact match'
    Assert-Equal $rExp.ResolvedFrom 'ExplicitThreadId' '3B: explicit source label'

    $rLiveDup = Resolve-CcTimerTargetThread -LiveToolbarTitle '111' -RecentRollouts $rollouts -IndexTitlesById $idxMap
    Assert-Equal $rLiveDup.ThreadId $tid2 '3C: picks most recent rollout matching live toolbar title when duplicate titles exist'

    $rCmd = Resolve-CcTimerTargetThread -LiveToolbarTitle '111' -RootCommandLine ("ChatGPT.exe --single-argument codex://threads/$tid1") -RecentRollouts $rollouts -IndexTitlesById $idxMap
    Assert-Equal $rCmd.ThreadId $tid1 '3D: cmdline disambiguates between duplicate 111 threads'

    Assert-Throws { Resolve-CcTimerTargetThread -RequestedThreadId 'bad-id' -RecentRollouts $rollouts } 'INVALID_THREAD_ID' '3E: rejects malformed ThreadId'
    Assert-Throws { Resolve-CcTimerTargetThread -LiveToolbarTitle '' -RootCommandLine '' -RecentRollouts $rollouts -IndexTitlesById $idxMap } 'TARGET_THREAD_UNRESOLVED' '3F: fails closed when unresolved'

    $rFallback = Resolve-CcTimerTargetThread -LiveToolbarTitle '' -RootCommandLine '' -WarmupFallbackTitle '111' -RecentRollouts $rollouts -IndexTitlesById $idxMap
    Assert-Equal $rFallback.ThreadId $tid2 '3G: fallback resolves most recent exact warmup title thread when Desktop closed'
    Assert-Equal $rFallback.ResolvedFrom 'FallbackExactWarmupTitle' '3H: fallback source label'
    Assert-Throws { Resolve-CcTimerTargetThread -LiveToolbarTitle '' -RootCommandLine '' -WarmupFallbackTitle 'nonexistent-warmup' -RecentRollouts $rollouts -IndexTitlesById $idxMap } 'TARGET_THREAD_UNRESOLVED' '3I: unknown fallback title never hijacks coding thread'

    # 3J..3M: Active task gate policy (fail-closed in non-interactive, prompt-confirm in interactive)
    $g0 = Resolve-CcTimerActiveTaskPolicy -InProgressCount 0 -DesktopRunning $false
    Assert-Equal $g0.Action 'PROCEED' '3J: proceeds cleanly when no IN_PROGRESS tasks'
    $g1 = Resolve-CcTimerActiveTaskPolicy -InProgressCount 1 -DesktopRunning $true
    Assert-Equal $g1.Action 'THROW' '3K: throws in non-interactive mode without -AllowActiveTasks'
    $g2 = Resolve-CcTimerActiveTaskPolicy -InProgressCount 1 -DesktopRunning $false -InteractiveConfirm
    Assert-Equal $g2.Action 'PROMPT_CONFIRM' '3L: interactive shortcut asks user instead of hard-failing when Desktop closed'
    Assert-Equal $g2.Reason 'IN_PROGRESS_ON_DISK_DESKTOP_CLOSED' '3M: distinguishes closed Desktop vs live Desktop'
    $g3 = Resolve-CcTimerActiveTaskPolicy -InProgressCount 1 -DesktopRunning $true -InteractiveConfirm -AllowActiveTasks
    Assert-Equal $g3.Action 'PROCEED' '3N: explicit -AllowActiveTasks proceeds immediately'

    # 4. Read-CcTurnRateLimitReceipt + Format-CcTimerWarmupSummary (zero email leak)
    $mockRollout = Join-Path $tempRoot 'rollout-mock.jsonl'
    $resetEpoch = [DateTimeOffset]::UtcNow.AddHours(5).ToUnixTimeSeconds()
    $j1 = (@{ type = 'event_msg'; payload = @{ type = 'task_started'; turn_id = 'turn-warmup-1' } } | ConvertTo-Json -Compress)
    $j2 = (@{ type = 'event_msg'; payload = @{ type = 'token_count'; rate_limits = @{ primary = @{ used_percent = 0.0; window_minutes = 300; resets_at = $resetEpoch } } } } | ConvertTo-Json -Compress -Depth 6)
    [System.IO.File]::WriteAllLines($mockRollout, @($j1, $j2), [System.Text.UTF8Encoding]::new($false))

    $rl = Read-CcTurnRateLimitReceipt -RolloutPath $mockRollout -TurnId 'turn-warmup-1'
    Assert-True ($null -ne $rl) '4A: reads rate_limits receipt for target TurnId'
    Assert-Equal $rl.WindowMinutes 300 '4B: window minutes preserved as 300'
    Assert-Equal $rl.ResetsAtUnix $resetEpoch '4C: resets_at unix timestamp matches'

    $summaryLines = @(Format-CcTimerWarmupSummary -Entries @(
        [pscustomobject]@{ Step = '1/1'; CardName = 'Card_Beta leak@example.invalid'; Hash = $hIdle1; Status = 'TIMER_STARTED'; ResetsAtLocal = $rl.ResetsAtLocal; NewTurnId = 'turn-warmup-1' }
    ))
    Assert-Equal $summaryLines.Count 1 '4D: formats 1 summary line'
    Assert-True (-not $summaryLines[0].Contains('leak@example.invalid')) '4E: raw email redacted in summary output'
    Assert-True $summaryLines[0].Contains('[REDACTED_ACCOUNT]') '4F: redaction marker applied'
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output "ALL $($script:Passed) START-ALL-TIMERS OFFLINE SYNTHETIC ASSERTIONS PASSED (NO REAL CC SWITCH OR CODEX TOUCHED)."
exit 0
