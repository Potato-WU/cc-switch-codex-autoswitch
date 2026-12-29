# Standalone CC Switch x Codex Desktop Multi-Account 5-Hour Quota Timer Starter (Windows PowerShell 5.1).
# Purpose:
#   Discover all healthy bound Codex cards in CC Switch whose 5h quota timer has not started yet
#   (or all usable bound cards with -TargetScope AllAvailable), switch through them one by one,
#   cleanly restart ONLY OpenAI.Codex Desktop into the target thread, send a lightweight prompt
#   (default '111') via native UIA when the editor is idle & empty, wait for backend rollout turn
#   completion + primary 300m resets_at receipt, and report the final timer table.
#
# Strict safety boundaries:
# - Never invokes cc-codex-auto-switch-and-restart.ps1 (independent workflow).
# - Never reads or outputs auth.json, OAuth tokens, credentials, or raw account emails.
# - Acquires cross-process Global pipeline mutex while switching so Watcher / Scheduled Runner cannot collide.
# - Fails closed on active IN_PROGRESS Codex tasks (unless -AllowActiveTasks), active safety latch,
#   thread lock banner, pre-existing composer draft, or ambiguous CC Switch / Codex window state.
# - Strictly isolates OpenAI.Codex Desktop processes (never touches VS Code, Skydive, sandbox service, or daemon).
# - Pass -LoadFunctionsOnly for pure offline synthetic unit tests.
# Pure 7-bit ASCII source.

param(
    [string]$ThreadId = '',
    [string]$PromptText = '111',
    [ValidateSet('OnlyUnstarted', 'AllAvailable')]
    [string]$TargetScope = 'OnlyUnstarted',
    [string]$IncludeCards = '',
    [string]$ExcludeCards = '',
    [switch]$IncludeActiveCard,
    [switch]$RestoreOriginalCard,
    [switch]$Apply,
    [switch]$DryRun,
    [switch]$InteractiveConfirm,
    [switch]$AllowActiveTasks,
    [ValidateRange(15, 180)]
    [int]$TurnTimeoutSec = 45,
    [string]$CcSwitchExePath = '',
    [string]$LatchFilePath = '',
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$callerLoadOnly = [bool]$LoadFunctionsOnly
$depPaths = @(
    (Join-Path $PSScriptRoot 'cc-codex-config.ps1'),
    (Join-Path $PSScriptRoot 'cc-codex-candidate-card-map.readonly.ps1'),
    (Join-Path $PSScriptRoot 'cc-codex-auto-switch-and-restart.ps1'),
    (Join-Path $PSScriptRoot 'cc-codex-task-continuation.ps1')
)
foreach ($reqPath in $depPaths) {
    if (-not (Test-Path -LiteralPath $reqPath -PathType Leaf)) {
        throw "MISSING_DEPENDENCY:$reqPath"
    }
}

# Load helper libraries inside an isolated module scope so their param() defaults never overwrite caller parameters.
$ccDepsMod = New-Module -ArgumentList (, $depPaths) -ScriptBlock {
    param([string[]]$Paths)
    . $Paths[0]
    . $Paths[1] -LoadFunctionsOnly
    . $Paths[2] -LoadFunctionsOnly
    . $Paths[3] -LoadFunctionsOnly
    Export-ModuleMember -Function *
}
Import-Module $ccDepsMod -Scope Local -DisableNameChecking

# ==============================================================================
# Pure Testable Helpers (No Live UI / Process / Network Side Effects)
# ==============================================================================
function Test-CcSafeWarmupPrompt {
    param([AllowNull()][string]$Prompt)
    if ([string]::IsNullOrWhiteSpace($Prompt)) { return $false }
    if ($Prompt -match '[\x00\r\n]') { return $false }
    return ($Prompt.Trim().Length -le 200)
}

function Select-CcTimerWarmupTargets {
    param(
        [Parameter(Mandatory = $true)][object[]]$Cards,
        [Parameter(Mandatory = $true)][object[]]$QuotaReadings,
        [ValidateSet('OnlyUnstarted', 'AllAvailable')]
        [string]$Scope = 'OnlyUnstarted',
        [string[]]$IncludeCardNames = @(),
        [string[]]$ExcludeCardNames = @(),
        [switch]$IncludeActive
    )

    $cardByHash = @{}
    $dupHashes  = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $activeHash = ''
    $activeCard = ''

    foreach ($c in @($Cards)) {
        if ($null -eq $c) { continue }
        $hash = if ($c.PSObject.Properties['AccountHash']) { [string]$c.AccountHash } else { '' }
        $name = if ($c.PSObject.Properties['CardName']) { [string]$c.CardName } else { '' }
        $isAct = ($c.PSObject.Properties['IsActive'] -and [bool]$c.IsActive)
        if ($isAct -and $name) {
            $activeCard = $name
            if ($hash) { $activeHash = $hash }
        }
        if ([string]::IsNullOrWhiteSpace($hash) -or [string]::IsNullOrWhiteSpace($name)) { continue }
        if ($cardByHash.ContainsKey($hash)) {
            [void]$dupHashes.Add($hash)
            continue
        }
        $cardByHash[$hash] = $c
    }

    $candByHash = @{}
    foreach ($q in @($QuotaReadings)) {
        if ($null -eq $q) { continue }
        $norm = if ($q.PSObject.Properties['AccountNorm'] -and $q.AccountNorm) {
            [string]$q.AccountNorm
        } elseif ($q.PSObject.Properties['Account']) {
            ConvertTo-NormalizedFullAccount ([string]$q.Account)
        } else { $null }
        if ([string]::IsNullOrWhiteSpace($norm)) { continue }
        $h = Get-AccountSha256Prefix $norm
        if (-not $candByHash.ContainsKey($h)) {
            $candByHash[$h] = $q
        }
    }

    $incSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($n in @($IncludeCardNames)) { if (-not [string]::IsNullOrWhiteSpace($n)) { [void]$incSet.Add($n.Trim()) } }
    $excSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($n in @($ExcludeCardNames)) { if (-not [string]::IsNullOrWhiteSpace($n)) { [void]$excSet.Add($n.Trim()) } }

    $targets = [Collections.Generic.List[object]]::new()
    $skipped = [Collections.Generic.List[object]]::new()

    foreach ($c in @($Cards)) {
        if ($null -eq $c) { continue }
        $name = [string]$c.CardName
        $hash = if ($c.PSObject.Properties['AccountHash']) { [string]$c.AccountHash } else { '' }
        $isAct = ($c.PSObject.Properties['IsActive'] -and [bool]$c.IsActive)

        if ([string]::IsNullOrWhiteSpace($hash)) {
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = ''; Reason = 'UNBOUND_OR_THIRD_PARTY_CARD' })
            continue
        }
        if ($dupHashes.Contains($hash)) {
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = $hash; Reason = 'DUPLICATE_ACCOUNT_HASH' })
            continue
        }
        if ($incSet.Count -gt 0 -and (-not $incSet.Contains($name))) {
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = $hash; Reason = 'FILTERED_OUT_NOT_INCLUDED' })
            continue
        }
        if ($excSet.Contains($name)) {
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = $hash; Reason = 'EXCLUDED_BY_USER' })
            continue
        }
        if (-not $candByHash.ContainsKey($hash)) {
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = $hash; Reason = 'QUOTA_UNAVAILABLE_OR_EXPIRED' })
            continue
        }
        $q = $candByHash[$hash]
        $rem = [int]$q.Remaining
        $rst = if ($q.PSObject.Properties['Reset']) { [string]$q.Reset } else { '' }
        $hasTimer = -not [string]::IsNullOrWhiteSpace($rst)

        if ($rem -le 0) {
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = $hash; Reason = 'QUOTA_EXHAUSTED_0PCT' })
            continue
        }
        if ($isAct -and (-not $IncludeActive) -and $hasTimer) {
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = $hash; Reason = 'ACTIVE_CARD_ALREADY_TIMING' })
            continue
        }
        if ($Scope -ceq 'OnlyUnstarted' -and ($hasTimer -or $rem -lt 100)) {
            $reason = if ($hasTimer) { 'TIMER_ALREADY_RUNNING' } else { "QUOTA_BELOW_100PCT ($rem%)" }
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = $hash; Reason = $reason })
            continue
        }
        if (-not $isAct -and $c.PSObject.Properties['SwitchEnabled'] -and (-not [bool]$c.SwitchEnabled)) {
            $skipped.Add([pscustomobject]@{ CardName = $name; Hash = $hash; Reason = 'SWITCH_BUTTON_DISABLED' })
            continue
        }

        $targets.Add([pscustomobject]@{
            CardName  = $name
            Hash      = $hash
            Remaining = $rem
            Reset     = $rst
            IsActive  = $isAct
        })
    }

    return [pscustomobject]@{
        ActiveCard = $activeCard
        ActiveHash = $activeHash
        Targets    = $targets.ToArray()
        Skipped    = $skipped.ToArray()
    }
}

function Resolve-CcTimerTargetThread {
    param(
        [AllowNull()][string]$RequestedThreadId = '',
        [AllowNull()][string]$LiveToolbarTitle = '',
        [AllowNull()][string]$RootCommandLine = '',
        [AllowNull()][string]$WarmupFallbackTitle = '',
        [Parameter(Mandatory = $true)][object[]]$RecentRollouts,
        [AllowNull()][hashtable]$IndexTitlesById = $null
    )

    if (-not [string]::IsNullOrWhiteSpace($RequestedThreadId)) {
        $tid = $RequestedThreadId.Trim()
        if (-not (Test-CcThreadId $tid)) {
            throw "INVALID_THREAD_ID:Expected UUID for -ThreadId."
        }
        $hits = @($RecentRollouts | Where-Object {
            $_.ThreadId -ieq $tid -and $_.Originator -ceq 'Codex Desktop' -and -not [string]::IsNullOrWhiteSpace([string]$_.RolloutPath)
        })
        if ($hits.Count -ne 1) {
            throw "THREAD_ROLLOUT_NOT_FOUND:Could not uniquely locate Codex Desktop rollout file for $tid."
        }
        $title = if ($null -ne $IndexTitlesById -and $IndexTitlesById.ContainsKey($hits[0].ThreadId)) {
            [string]$IndexTitlesById[$hits[0].ThreadId]
        } else { '' }
        return [pscustomobject]@{
            ThreadId     = [string]$hits[0].ThreadId
            RolloutPath  = [string]$hits[0].RolloutPath
            CwdLeaf      = [string]$hits[0].CwdLeaf
            Title        = $title
            ResolvedFrom = 'ExplicitThreadId'
        }
    }

    $cmdTid = ''
    if (-not [string]::IsNullOrWhiteSpace($RootCommandLine) -and $RootCommandLine -match 'codex://threads/([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
        $cmdTid = $Matches[1].ToLowerInvariant()
    }

    $desktopRollouts = @($RecentRollouts | Where-Object {
        $_.Originator -ceq 'Codex Desktop' -and (Test-CcThreadId ([string]$_.ThreadId)) -and -not [string]::IsNullOrWhiteSpace([string]$_.RolloutPath)
    } | Sort-Object -Property LastActivityTsUtc -Descending)

    if (-not [string]::IsNullOrWhiteSpace($LiveToolbarTitle) -and $null -ne $IndexTitlesById) {
        $titleMatches = @($desktopRollouts | Where-Object {
            $IndexTitlesById.ContainsKey($_.ThreadId) -and
            (Test-DesktopThreadTitleMatches -ExpectedTitle ([string]$IndexTitlesById[$_.ThreadId]) -ActualTitle $LiveToolbarTitle)
        })
        if ($titleMatches.Count -eq 1) {
            return [pscustomobject]@{
                ThreadId     = [string]$titleMatches[0].ThreadId
                RolloutPath  = [string]$titleMatches[0].RolloutPath
                CwdLeaf      = [string]$titleMatches[0].CwdLeaf
                Title        = [string]$IndexTitlesById[$titleMatches[0].ThreadId]
                ResolvedFrom = 'UniqueLiveToolbarMatch'
            }
        }
        if ($titleMatches.Count -gt 1) {
            if ($cmdTid) {
                $exact = @($titleMatches | Where-Object { $_.ThreadId -ieq $cmdTid })
                if ($exact.Count -eq 1) {
                    return [pscustomobject]@{
                        ThreadId     = [string]$exact[0].ThreadId
                        RolloutPath  = [string]$exact[0].RolloutPath
                        CwdLeaf      = [string]$exact[0].CwdLeaf
                        Title        = [string]$IndexTitlesById[$exact[0].ThreadId]
                        ResolvedFrom = 'LiveToolbarPlusCmdline'
                    }
                }
            }
            # When duplicate titles exist (e.g. two '111' threads), select the most recently active rollout matching live toolbar
            return [pscustomobject]@{
                ThreadId     = [string]$titleMatches[0].ThreadId
                RolloutPath  = [string]$titleMatches[0].RolloutPath
                CwdLeaf      = [string]$titleMatches[0].CwdLeaf
                Title        = [string]$IndexTitlesById[$titleMatches[0].ThreadId]
                ResolvedFrom = 'MostRecentMatchingLiveToolbar'
            }
        }
    }

    if ($cmdTid) {
        $byCmd = @($desktopRollouts | Where-Object { $_.ThreadId -ieq $cmdTid })
        if ($byCmd.Count -eq 1) {
            $ttl = if ($null -ne $IndexTitlesById -and $IndexTitlesById.ContainsKey($byCmd[0].ThreadId)) { [string]$IndexTitlesById[$byCmd[0].ThreadId] } else { '' }
            return [pscustomobject]@{
                ThreadId     = [string]$byCmd[0].ThreadId
                RolloutPath  = [string]$byCmd[0].RolloutPath
                CwdLeaf      = [string]$byCmd[0].CwdLeaf
                Title        = $ttl
                ResolvedFrom = 'DesktopDeepLinkCmdline'
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($WarmupFallbackTitle) -and $null -ne $IndexTitlesById) {
        $wantTitle = $WarmupFallbackTitle.Trim()
        $warmupMatches = @($desktopRollouts | Where-Object {
            $IndexTitlesById.ContainsKey($_.ThreadId) -and
            ([string]$IndexTitlesById[$_.ThreadId]).Trim() -ceq $wantTitle
        })
        if ($warmupMatches.Count -ge 1) {
            return [pscustomobject]@{
                ThreadId     = [string]$warmupMatches[0].ThreadId
                RolloutPath  = [string]$warmupMatches[0].RolloutPath
                CwdLeaf      = [string]$warmupMatches[0].CwdLeaf
                Title        = [string]$IndexTitlesById[$warmupMatches[0].ThreadId]
                ResolvedFrom = 'FallbackExactWarmupTitle'
            }
        }
    }

    throw 'TARGET_THREAD_UNRESOLVED:Open target chat in Codex Desktop or pass -ThreadId <UUID>.'
}

function Resolve-CcTimerActiveTaskPolicy {
    param(
        [int]$InProgressCount,
        [bool]$DesktopRunning,
        [switch]$AllowActiveTasks,
        [switch]$InteractiveConfirm
    )
    if ($InProgressCount -le 0 -or $AllowActiveTasks) {
        return [pscustomobject]@{ Action = 'PROCEED'; Reason = 'CLEAR_OR_ALLOWED' }
    }
    if ($InteractiveConfirm) {
        return [pscustomobject]@{
            Action = 'PROMPT_CONFIRM'
            Reason = if ($DesktopRunning) { 'ACTIVE_IN_LIVE_DESKTOP' } else { 'IN_PROGRESS_ON_DISK_DESKTOP_CLOSED' }
        }
    }
    return [pscustomobject]@{
        Action = 'THROW'
        Reason = if ($DesktopRunning) { 'ACTIVE_CODEX_TASK_RUNNING' } else { 'IN_PROGRESS_ROLLOUT_ON_DISK' }
    }
}

function Read-CcTurnRateLimitReceipt {
    param(
        [Parameter(Mandatory = $true)][string]$RolloutPath,
        [Parameter(Mandatory = $true)][string]$TurnId
    )
    if (-not (Test-Path -LiteralPath $RolloutPath -PathType Leaf)) { return $null }
    $curTurn = ''
    $matched = $null
    $fs = [System.IO.File]::Open($RolloutPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $len = $fs.Length
        $tail = [Math]::Min($len, [long]524288)
        if ($tail -lt $len) { [void]$fs.Seek(-$tail, [System.IO.SeekOrigin]::End) }
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8)
        if ($tail -lt $len) { [void]$sr.ReadLine() }
        while (-not $sr.EndOfStream) {
            $ln = $sr.ReadLine()
            if ([string]::IsNullOrWhiteSpace($ln)) { continue }
            if ($ln -notmatch 'task_started|token_count') { continue }
            try { $o = $ln | ConvertFrom-Json } catch { continue }
            if ($o.type -eq 'event_msg' -and $o.payload.type -eq 'task_started') {
                $curTurn = [string]$o.payload.turn_id
            } elseif ($o.type -eq 'event_msg' -and $o.payload.type -eq 'token_count' -and $curTurn -ceq $TurnId) {
                if ($o.payload.rate_limits -and $o.payload.rate_limits.primary) {
                    $p = $o.payload.rate_limits.primary
                    $rstLocal = if ($p.resets_at) {
                        [DateTimeOffset]::FromUnixTimeSeconds([long]$p.resets_at).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
                    } else { '' }
                    $matched = [pscustomobject]@{
                        TurnId        = $curTurn
                        UsedPercent   = [double]$p.used_percent
                        WindowMinutes = [int]$p.window_minutes
                        ResetsAtUnix  = if ($p.resets_at) { [long]$p.resets_at } else { 0L }
                        ResetsAtLocal = $rstLocal
                    }
                }
            }
        }
    } finally { $fs.Dispose() }
    return $matched
}

function Format-CcTimerWarmupSummary {
    param([AllowEmptyCollection()][object[]]$Entries = @())
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($e in @($Entries)) {
        if ($null -eq $e) { continue }
        $line = ("[{0}] Card={1} | Hash={2} | Status={3} | ResetAt={4} | TurnId={5}" -f `
            $e.Step, $e.CardName, $e.Hash, $e.Status, $e.ResetsAtLocal, $e.NewTurnId)
        $line = [regex]::Replace($line, '[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}', '[REDACTED_ACCOUNT]')
        $lines.Add($line)
    }
    return $lines.ToArray()
}

if ($callerLoadOnly) {
    return
}

# ==============================================================================
# Live Execution Helpers & Main Flow
# ==============================================================================
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Ensure-CodexDesktopUiWin32Helper

if (-not (Test-CcSafeWarmupPrompt $PromptText)) {
    throw 'INVALID_PROMPT:PromptText must be 1..200 chars with no NUL or newlines.'
}
if ([string]::IsNullOrWhiteSpace($LatchFilePath)) {
    $LatchFilePath = Join-Path $PSScriptRoot 'cc-codex-auto-switch.latch.json'
}

if (-not ('CcTimerPackWin32.Api' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
namespace CcTimerPackWin32 {
    public sealed class WinRow { public long Hwnd; public string Cls; public string Title; public bool Vis; public bool Iconic; }
    public static class Api {
        public delegate bool EnumProc(IntPtr h, IntPtr l);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int m);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int m);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
        public static List<WinRow> GetTop(int pid) {
            var res = new List<WinRow>();
            EnumWindows((h, l) => {
                uint p; GetWindowThreadProcessId(h, out p);
                if ((int)p != pid) return true;
                var cs = new StringBuilder(256); GetClassName(h, cs, 256);
                var ts = new StringBuilder(256); GetWindowText(h, ts, 256);
                res.Add(new WinRow { Hwnd = h.ToInt64(), Cls = cs.ToString(), Title = ts.ToString(), Vis = IsWindowVisible(h), Iconic = IsIconic(h) });
                return true;
            }, IntPtr.Zero);
            return res;
        }
    }
}
'@
}

function Invoke-ExplorerShellExecute([string]$FilePath, [string]$Arguments, [string]$WorkDir, [int]$ShowCmd = 1) {
    $shellApp = New-Object -ComObject Shell.Application
    $swHwnd = 0
    $desktopView = $shellApp.Windows().FindWindowSW(0, 0, 8, [ref]$swHwnd, 1)
    if ($null -eq $desktopView -or $null -eq $desktopView.Document -or $null -eq $desktopView.Document.Application) {
        throw 'EXPLORER_DISPATCH_UNAVAILABLE:Cannot dispatch detached process via explorer.exe.'
    }
    $desktopView.Document.Application.ShellExecute($FilePath, $Arguments, $WorkDir, 'open', $ShowCmd)
}

function Resolve-CcSwitchExePath {
    param([AllowNull()][string]$PreferredPath = '')
    if (-not [string]::IsNullOrWhiteSpace($PreferredPath) -and (Test-Path -LiteralPath $PreferredPath -PathType Leaf)) {
        return $PreferredPath
    }
    $running = @(Get-Process -Name 'cc-switch' -ErrorAction SilentlyContinue)
    if ($running.Count -ge 1) {
        try { if ($running[0].Path) { return [string]$running[0].Path } } catch {}
    }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\CC Switch\cc-switch.exe'),
        (Join-Path $env:ProgramFiles 'CC Switch\cc-switch.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'CC Switch\cc-switch.exe'),
        'D:\app\cc-switch.exe'
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    return ''
}

function Get-LiveCcSwitchTauriWindowEnsured {
    param([string]$ExePath = '')
    $ccProcs = @(Get-Process -Name 'cc-switch' -ErrorAction SilentlyContinue)
    if ($ccProcs.Count -eq 0) {
        $resolvedExe = Resolve-CcSwitchExePath -PreferredPath $ExePath
        if ([string]::IsNullOrWhiteSpace($resolvedExe) -or (-not (Test-Path -LiteralPath $resolvedExe -PathType Leaf))) {
            throw "CC_SWITCH_NOT_FOUND:Pass -CcSwitchExePath <path-to-cc-switch.exe> or start CC Switch first."
        }
        Invoke-ExplorerShellExecute -FilePath $resolvedExe -Arguments '' -WorkDir (Split-Path -Parent $resolvedExe) -ShowCmd 1
        $dl = [datetime]::UtcNow.AddSeconds(15)
        while ([datetime]::UtcNow -lt $dl) {
            Start-Sleep -Milliseconds 500
            $ccProcs = @(Get-Process -Name 'cc-switch' -ErrorAction SilentlyContinue)
            if ($ccProcs.Count -eq 1) {
                $ws = [CcTimerPackWin32.Api]::GetTop([int]$ccProcs[0].Id)
                $tw = @($ws | Where-Object { $_.Cls -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
                if ($tw.Count -eq 1) { break }
            }
        }
    }
    $ccProcs = @(Get-Process -Name 'cc-switch' -ErrorAction Stop)
    if ($ccProcs.Count -ne 1) { throw "WINDOW_ERROR:Expected 1 cc-switch process, found $($ccProcs.Count)." }
    $ws = [CcTimerPackWin32.Api]::GetTop([int]$ccProcs[0].Id)
    $tw = @($ws | Where-Object { $_.Cls -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
    if ($tw.Count -ne 1) { throw "WINDOW_ERROR:Expected 1 Tauri Window / CC Switch window, found $($tw.Count)." }
    $w = $tw[0]
    if (-not $w.Vis -or $w.Iconic) {
        [void][CcTimerPackWin32.Api]::ShowWindow([IntPtr]$w.Hwnd, 5)
        [void][CcTimerPackWin32.Api]::ShowWindow([IntPtr]$w.Hwnd, 9)
        Start-Sleep -Milliseconds 500
    }
    return [pscustomobject]@{ Pid = [int]$ccProcs[0].Id; Hwnd = [long]$w.Hwnd }
}

function Read-LiveCcSwitchCodexCards([long]$Hwnd) {
    $root   = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
    $scope  = [System.Windows.Automation.TreeScope]::Descendants
    $cond   = [System.Windows.Automation.Condition]::TrueCondition
    $btnT   = [System.Windows.Automation.ControlType]::Button
    $txtT   = [System.Windows.Automation.ControlType]::Text
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker

    $codexBtns = @($root.FindAll($scope, $cond) | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq 'Codex' })
    if ($codexBtns.Count -ne 1) { throw "PAGE_ERROR:Cannot uniquely locate Codex button (count=$($codexBtns.Count))." }
    if ([string]$codexBtns[0].Current.ClassName -notlike '*bg-selected*') {
        $codexBtns[0].GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Start-Sleep -Milliseconds 1000
        $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
    }

    $editPrefix = (-join @([char]0x7F16, [char]0x8F91)) + ' '
    $switchWord = -join @([char]0x5207, [char]0x6362)
    $activeWord = -join @([char]0x4F7F, [char]0x7528, [char]0x4E2D)
    $all = @($root.FindAll($scope, $cond))
    $edits = @($all | Where-Object { $_.Current.ControlType -eq $btnT -and ([string]$_.Current.Name).StartsWith($editPrefix, 'Ordinal') })

    $cards = [Collections.Generic.List[object]]::new()
    foreach ($e in $edits) {
        $cn = $e.Current.Name.Substring($editPrefix.Length)
        $row = $walker.GetParent($e)
        $rn = @($row.FindAll($scope, $cond))
        $act = @($rn | Where-Object { $_.Current.ControlType -eq $txtT -and $_.Current.Name -ceq $activeWord }).Count
        $sws = @($rn | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq $switchWord })
        $at  = @($rn | Where-Object { $_.Current.ControlType -eq $txtT -and ([string]$_.Current.Name).Contains('@') })
        $h = ''
        if ($at.Count -eq 1) {
            $norm = ConvertTo-NormalizedFullAccount ([string]$at[0].Current.Name)
            if ($norm) { $h = Get-AccountSha256Prefix $norm }
        }
        $cards.Add([pscustomobject]@{
            CardName      = $cn
            AccountHash   = $h
            IsActive      = ($act -eq 1)
            SwitchEnabled = ($sws.Count -eq 1 -and [bool]$sws[0].Current.IsEnabled)
        })
    }
    return $cards.ToArray()
}

function Invoke-LiveCcSwitchCardByNameAndHash([long]$Hwnd, [string]$CardName, [string]$ExpectedHash) {
    $root   = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
    $scope  = [System.Windows.Automation.TreeScope]::Descendants
    $cond   = [System.Windows.Automation.Condition]::TrueCondition
    $btnT   = [System.Windows.Automation.ControlType]::Button
    $txtT   = [System.Windows.Automation.ControlType]::Text
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker

    $codexBtns = @($root.FindAll($scope, $cond) | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq 'Codex' })
    if ($codexBtns.Count -ne 1) { throw 'PAGE_ERROR:Codex nav button unavailable.' }
    if ([string]$codexBtns[0].Current.ClassName -notlike '*bg-selected*') {
        $codexBtns[0].GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Start-Sleep -Milliseconds 900
        $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
    }

    $editPrefix = (-join @([char]0x7F16, [char]0x8F91)) + ' '
    $switchWord = -join @([char]0x5207, [char]0x6362)
    $activeWord = -join @([char]0x4F7F, [char]0x7528, [char]0x4E2D)

    $edits = @($root.FindAll($scope, $cond) | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq ($editPrefix + $CardName) })
    if ($edits.Count -ne 1) { throw "SWITCH_TARGET_UNAVAILABLE:Card '$CardName' edit count=$($edits.Count)" }
    $row = $walker.GetParent($edits[0])
    $rn  = @($row.FindAll($scope, $cond))
    $at  = @($rn | Where-Object { $_.Current.ControlType -eq $txtT -and ([string]$_.Current.Name).Contains('@') })
    if ($at.Count -ne 1) { throw "SWITCH_TARGET_UNBOUND:Card '$CardName' account missing." }
    $h = Get-AccountSha256Prefix (ConvertTo-NormalizedFullAccount ([string]$at[0].Current.Name))
    if ($h -cne $ExpectedHash) { throw "SWITCH_HASH_DRIFT:Card '$CardName' expected $ExpectedHash got $h" }

    $actNow = @($rn | Where-Object { $_.Current.ControlType -eq $txtT -and $_.Current.Name -ceq $activeWord }).Count
    if ($actNow -eq 1) { return }

    $sws = @($rn | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq $switchWord })
    if ($sws.Count -ne 1 -or (-not $sws[0].Current.IsEnabled)) {
        throw "SWITCH_BUTTON_DISABLED:Cannot click switch on '$CardName'"
    }
    if ($sws[0].Current.IsOffscreen) {
        $scr = $null
        if ($sws[0].TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$scr)) {
            $scr.ScrollIntoView()
            Start-Sleep -Milliseconds 250
        }
    }
    $sws[0].GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $dl = [datetime]::UtcNow.AddSeconds(12)
    while ([datetime]::UtcNow -lt $dl) {
        Start-Sleep -Milliseconds 350
        try {
            $r2 = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
            $e2 = @($r2.FindAll($scope, $cond) | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq ($editPrefix + $CardName) })
            if ($e2.Count -ne 1) { continue }
            $row2 = $walker.GetParent($e2[0])
            $rn2  = @($row2.FindAll($scope, $cond))
            $act2 = @($rn2 | Where-Object { $_.Current.ControlType -eq $txtT -and $_.Current.Name -ceq $activeWord }).Count
            $sw2  = @($rn2 | Where-Object { $_.Current.ControlType -eq $btnT -and $_.Current.Name -ceq $switchWord }).Count
            if ($act2 -eq 1 -and $sw2 -eq 0) { return }
        } catch {}
    }
    throw "POST_SWITCH_UNVERIFIED:Timed out waiting for '$CardName' to become active."
}

function Restart-CodexDesktopScopedToThread {
    param(
        [Parameter(Mandatory = $true)][string]$TargetThreadId,
        [Parameter(Mandatory = $true)][string]$InstallLoc,
        [Parameter(Mandatory = $true)][string]$Aumid
    )
    $expectedExe = Join-Path (Join-Path $InstallLoc 'app') 'ChatGPT.exe'
    $aliasPath   = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\chatgpt-desktop.exe'
    if (-not (Test-Path -LiteralPath $aliasPath -PathType Leaf)) {
        throw "DESKTOP_ALIAS_MISSING:$aliasPath"
    }

    $allProcs = @(Get-CimInstance Win32_Process)
    $tree = Resolve-CodexDesktopTargetTree -AllProcesses $allProcs -ExpectedInstallLocation $InstallLoc -ExpectedAumid $Aumid `
        -ReadMemberEvidence { param($id) Get-CcLiveMemberEvidence $id }
    if ($tree.DesktopRunning) {
        $oldRootPid = [int]$tree.RootPid
        $rootP = Get-Process -Id $oldRootPid -ErrorAction SilentlyContinue
        if ($rootP) {
            [void]$rootP.CloseMainWindow()
            $null = $rootP.WaitForExit(3500)
            $rootP.Dispose()
        }
        $curSess = [Diagnostics.Process]::GetCurrentProcess().SessionId
        foreach ($tp in $tree.TreePids) {
            if ($tree.ProtectedPids -contains $tp) { continue }
            $p = Get-Process -Id $tp -ErrorAction SilentlyContinue
            if ($p) {
                try {
                    $pPath = [string]$tree.TreePaths[$tp]
                    if ((Test-CcSystemConsoleHostPath $pPath)) { continue }
                    if (Test-CcPinnedDesktopProcessIdentity -ProcessId $p.Id -ProcessPath $p.Path -ProcessSessionId $p.SessionId `
                        -ProcessStartTimeUtc $p.StartTime.ToUniversalTime() -ExpectedInstallLocation $InstallLoc `
                        -ExpectedProcessPath $pPath -ExpectedSessionId $curSess -ExpectedCreatedUtc $tree.TreeCreatedUtcMap[$tp] `
                        -ProtectedPids $tree.ProtectedPids -AllowAuxRuntimeChild:($tp -ne $oldRootPid)) {
                        $p.Kill()
                        [void]$p.WaitForExit(3000)
                    }
                } catch {} finally { $p.Dispose() }
            }
        }
        Start-Sleep -Milliseconds 500
    }

    Invoke-ExplorerShellExecute -FilePath $aliasPath -Arguments ('--single-argument codex://threads/' + $TargetThreadId) -WorkDir $env:USERPROFILE -ShowCmd 1

    $dl = [datetime]::UtcNow.AddSeconds(25)
    while ([datetime]::UtcNow -lt $dl) {
        Start-Sleep -Milliseconds 500
        $ps = @(Get-CimInstance Win32_Process | Where-Object { [string]$_.ExecutablePath -ieq $expectedExe -and ([string]$_.CommandLine -notmatch '--type=') })
        if ($ps.Count -eq 1) {
            $rPid = [int]$ps[0].ProcessId
            $wins = [CcCodexDesktopUi.Win32]::GetTopChromeWindowsForPid($rPid).ToArray()
            if ($wins.Count -eq 1) {
                $rw = [CcCodexDesktopUi.Win32]::FindRenderWidgetHwnd([IntPtr]$wins[0])
                if ($rw -ne [IntPtr]::Zero) {
                    $newTree = Resolve-CodexDesktopTargetTree -AllProcesses @(Get-CimInstance Win32_Process) -ExpectedInstallLocation $InstallLoc -ExpectedAumid $Aumid
                    $srv = @($newTree.TreePids | Where-Object { $newTree.TreePaths[$_] -like '*\app\resources\codex.exe' })
                    if ($srv.Count -ge 1) {
                        return [pscustomobject]@{ RootPid = $rPid; RootHwnd = [IntPtr]$wins[0]; RenderHwnd = $rw }
                    }
                }
            }
        }
    }
    throw 'DESKTOP_RELAUNCH_TIMEOUT:OpenAI.Codex Desktop did not become ready within 25s.'
}

function Invoke-LiveDesktopPromptSubmit {
    param(
        [Parameter(Mandatory = $true)][IntPtr]$RootHwnd,
        [Parameter(Mandatory = $true)][IntPtr]$RenderHwnd,
        [Parameter(Mandatory = $true)][string]$ExpectedTitle,
        [Parameter(Mandatory = $true)][string]$Prompt
    )
    $zhTb   = -join @([char]0x804A, [char]0x5929, [char]0x5DE5, [char]0x5177, [char]0x680F)
    $zhSend = -join @([char]0x53D1, [char]0x9001)
    $zhLock = -join @([char]0x5DF2, [char]0x5728, [char]0x53E6, [char]0x4E00, [char]0x4E2A, [char]0x5E94, [char]0x7528, [char]0x4E2D, [char]0x6253, [char]0x5F00)

    $dl = [datetime]::UtcNow.AddSeconds(22)
    while ([datetime]::UtcNow -lt $dl) {
        Start-Sleep -Milliseconds 400
        if ([CcCodexDesktopUi.Win32]::IsIconic($RootHwnd)) { [void][CcCodexDesktopUi.Win32]::ShowWindow($RootHwnd, 9) }
        [CcCodexDesktopUi.Win32]::WakeChromiumAccessibility($RenderHwnd)
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($RenderHwnd)
        if ($null -eq $el) { continue }

        $locks = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $zhLock)))
        foreach ($lk in $locks) { if (-not $lk.Current.IsOffscreen) { throw 'THREAD_LOCKED_BY_OTHER_APP' } }

        $tb = $el.FindFirst([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $zhTb)))
        if ($null -eq $tb) { continue }
        $tbBtn = $tb.FindFirst([System.Windows.Automation.TreeScope]::Children, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)))
        if ($null -eq $tbBtn) { continue }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedTitle) -and -not (Test-DesktopThreadTitleMatches -ExpectedTitle $ExpectedTitle -ActualTitle ([string]$tbBtn.Current.Name))) {
            continue
        }

        $edits = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)))
        $pm = [Collections.Generic.List[object]]::new()
        foreach ($ed in $edits) { if ([string]$ed.Current.ClassName -match '\bProseMirror\b') { $pm.Add($ed) } }
        if ($pm.Count -ne 1 -or -not $pm[0].Current.IsEnabled -or $pm[0].Current.IsOffscreen) { continue }

        $vp = $pm[0].GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $cur = ([string]$vp.Current.Value).TrimEnd([char]13, [char]10)
        if ($vp.Current.IsReadOnly) { continue }
        if ($cur -cne '') { throw 'COMPOSER_NOT_EMPTY:Refusing to overwrite non-empty draft in Codex Desktop.' }

        $pm[0].SetFocus()
        Start-Sleep -Milliseconds 150
        $vp.SetValue($Prompt)

        $sdl = [datetime]::UtcNow.AddSeconds(4)
        while ([datetime]::UtcNow -lt $sdl) {
            Start-Sleep -Milliseconds 200
            $sends = $el.FindAll([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)))
            $vis = @($sends | Where-Object { (-not $_.Current.IsOffscreen) -and ($_.Current.Name -ceq $zhSend -or $_.Current.Name -ceq 'Send') })
            if ($vis.Count -eq 1 -and $vis[0].Current.IsEnabled) {
                $vis[0].GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                return
            }
        }
    }
    throw 'DESKTOP_SEND_TIMEOUT:Failed to locate idle composer and send prompt.'
}

# ==============================================================================
# Entry Execution
# ==============================================================================
$exitCode = 0
$mutex = $null
try {
    $latchState = Read-AutoSwitchLatchFile -Path $LatchFilePath
    if ($latchState.IsLocked) {
        throw "LATCH_ACTIVE:Safety latch is locked ($($latchState.ReasonCode)). Clear latch before running."
    }

    $mutex = Enter-CcSwitchMutex

    $pkgs = @(Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction Stop)
    if ($pkgs.Count -ne 1 -or [string]::IsNullOrWhiteSpace($pkgs[0].InstallLocation)) {
        throw "CODEX_PACKAGE_UNAVAILABLE:Expected 1 OpenAI.Codex package, found $($pkgs.Count)."
    }
    $installLoc  = $pkgs[0].InstallLocation
    $aumid       = $pkgs[0].PackageFamilyName + '!App'
    $expectedExe = Join-Path (Join-Path $installLoc 'app') 'ChatGPT.exe'

    $codexHome = Join-Path $env:USERPROFILE '.codex'
    $sessRoot  = Join-Path $codexHome 'sessions'
    $rootProcs = @(Get-CimInstance Win32_Process | Where-Object { [string]$_.ExecutablePath -ieq $expectedExe -and ([string]$_.CommandLine -notmatch '--type=') })
    $desktopRunning = ($rootProcs.Count -gt 0)

    $scan      = Find-InterruptedCodexDesktopTasks -SessionsRoot $sessRoot -LookbackMinutes 120 -IncludeAbortedTasks
    if ($scan.Status -cne 'OK') { throw 'ROLLOUT_SCAN_FAILED' }
    $inProgTasks = @($scan.UnfinishedTasks | Where-Object { $_.State -ceq 'IN_PROGRESS' })
    $gatePolicy  = Resolve-CcTimerActiveTaskPolicy -InProgressCount $inProgTasks.Count -DesktopRunning $desktopRunning -AllowActiveTasks:$AllowActiveTasks -InteractiveConfirm:$InteractiveConfirm
    if ($gatePolicy.Action -ceq 'THROW') {
        throw 'ACTIVE_CODEX_TASK_RUNNING:An IN_PROGRESS task exists in Codex Desktop; finish it or pass -AllowActiveTasks.'
    } elseif ($gatePolicy.Action -ceq 'PROMPT_CONFIRM') {
        Write-Host ''
        if ($desktopRunning) {
            Write-Host 'WARNING: Detected IN_PROGRESS task(s) in running Codex Desktop (switching accounts will restart Desktop):' -ForegroundColor Yellow
        } else {
            Write-Host 'NOTICE: Codex Desktop is currently closed, but interrupted IN_PROGRESS rollout(s) exist on disk:' -ForegroundColor Yellow
        }
        foreach ($ip in $inProgTasks) {
            Write-Host ("  - Thread={0} | cwd={1} | LastActivityUtc={2}" -f $ip.ThreadId, $ip.CwdLeaf, $ip.LastActivityTsUtc) -ForegroundColor Yellow
        }
        $ansTask = Read-Host 'Continue anyway? [Y/N]'
        if ($ansTask -ine 'Y' -and $ansTask -ine 'YES') {
            Write-Host 'Cancelled by user.' -ForegroundColor Yellow
            exit 0
        }
    }

    # Observe live Codex Desktop toolbar & cmdline if open, to help disambiguate target thread
    $liveToolbar = ''
    $rootCmdLine = ''
    if ($rootProcs.Count -eq 1) {
        $rootCmdLine = [string]$rootProcs[0].CommandLine
        $wins = [CcCodexDesktopUi.Win32]::GetTopChromeWindowsForPid([int]$rootProcs[0].ProcessId).ToArray()
        if ($wins.Count -eq 1 -and -not [CcCodexDesktopUi.Win32]::IsIconic([IntPtr]$wins[0])) {
            $rw = [CcCodexDesktopUi.Win32]::FindRenderWidgetHwnd([IntPtr]$wins[0])
            if ($rw -ne [IntPtr]::Zero) {
                [CcCodexDesktopUi.Win32]::WakeChromiumAccessibility($rw)
                $elTmp = [System.Windows.Automation.AutomationElement]::FromHandle($rw)
                if ($null -ne $elTmp) {
                    $zhTbTmp = -join @([char]0x804A, [char]0x5929, [char]0x5DE5, [char]0x5177, [char]0x680F)
                    $tbTmp = $elTmp.FindFirst([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $zhTbTmp)))
                    if ($null -ne $tbTmp) {
                        $tbBtnTmp = $tbTmp.FindFirst([System.Windows.Automation.TreeScope]::Children, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)))
                        if ($null -ne $tbBtnTmp) { $liveToolbar = [string]$tbBtnTmp.Current.Name }
                    }
                }
            }
        }
    }

    $recentFiles = @(Get-ChildItem -LiteralPath $sessRoot -Recurse -File -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -ge [datetime]::UtcNow.AddDays(-14) } |
        Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 80)
    $recentStates = @(foreach ($rf in $recentFiles) { Get-CodexRolloutLifecycleState -FilePath $rf.FullName })
    $idxTitles    = Get-CodexSessionIndexLatestTitles -CodexHome $codexHome

    $targetThread = Resolve-CcTimerTargetThread `
        -RequestedThreadId $ThreadId `
        -LiveToolbarTitle $liveToolbar `
        -RootCommandLine $rootCmdLine `
        -WarmupFallbackTitle $PromptText.Trim() `
        -RecentRollouts $recentStates `
        -IndexTitlesById $idxTitles

    Write-Host ("Target Thread : {0} (title='{1}', cwd={2}, source={3})" -f $targetThread.ThreadId, $targetThread.Title, $targetThread.CwdLeaf, $targetThread.ResolvedFrom) -ForegroundColor Cyan

    # Inspect CC Switch quotas + bound cards
    Write-Host 'Refreshing CC Switch quotas and inspecting bound Codex cards...' -ForegroundColor Cyan
    $ccWin = Get-LiveCcSwitchTauriWindowEnsured -ExePath $CcSwitchExePath
    $refreshScript = Join-Path $PSScriptRoot 'cc-candidate-refresh-windowfix.readonly.ps1'
    $cands = @(& $refreshScript -RestoreWindowIfMinimized -AsMappingInput -ExpectedHwnd $ccWin.Hwnd -ExpectedProcessId $ccWin.Pid)
    $cards = @(Read-LiveCcSwitchCodexCards -Hwnd $ccWin.Hwnd)

    $incArr = if ([string]::IsNullOrWhiteSpace($IncludeCards)) { @() } else { $IncludeCards -split ',' }
    $excArr = if ([string]::IsNullOrWhiteSpace($ExcludeCards)) { @() } else { $ExcludeCards -split ',' }

    $plan = Select-CcTimerWarmupTargets `
        -Cards $cards `
        -QuotaReadings $cands `
        -Scope $TargetScope `
        -IncludeCardNames $incArr `
        -ExcludeCardNames $excArr `
        -IncludeActive:$IncludeActiveCard

    Write-Host ("Starting Active Card : {0} ({1})" -f $plan.ActiveCard, $plan.ActiveHash)
    Write-Host ("Targets Selected ({0}) [Scope={1}, Prompt='{2}']:" -f $plan.Targets.Count, $TargetScope, $PromptText) -ForegroundColor Green
    if ($plan.Targets.Count -gt 0) {
        $plan.Targets | Select-Object CardName, Hash, Remaining, Reset, IsActive | Format-Table -AutoSize | Out-String | Write-Host
    }
    if ($plan.Skipped.Count -gt 0) {
        Write-Host ("Skipped ({0}):" -f $plan.Skipped.Count) -ForegroundColor DarkGray
        $plan.Skipped | Select-Object CardName, Hash, Reason | Format-Table -AutoSize | Out-String | Write-Host
    }

    if ($DryRun -or (-not $Apply)) {
        Write-Host 'Dry-run complete (pass -Apply to execute switches and send prompt).' -ForegroundColor Yellow
        exit 0
    }

    if ($plan.Targets.Count -eq 0) {
        Write-Host 'No matching accounts need timer warmup right now.' -ForegroundColor Yellow
        exit 0
    }

    if ($InteractiveConfirm) {
        $ans = Read-Host ("Proceed to switch & send '{0}' on {1} account(s)? [Y/N]" -f $PromptText, $plan.Targets.Count)
        if ($ans -ine 'Y' -and $ans -ine 'YES') {
            Write-Host 'Cancelled by user.' -ForegroundColor Yellow
            exit 0
        }
    }

    $runResults = [Collections.Generic.List[object]]::new()
    $step = 0
    $total = $plan.Targets.Count
    foreach ($tgt in $plan.Targets) {
        $step++
        Write-Host ("[{0}/{1}] Switching to {2} ({3})..." -f $step, $total, $tgt.CardName, $tgt.Hash) -ForegroundColor Cyan
        $stBefore = Get-CodexRolloutLifecycleState -FilePath $targetThread.RolloutPath
        $prevTurn = [string]$stBefore.LastStartedTurnId

        Invoke-LiveCcSwitchCardByNameAndHash -Hwnd $ccWin.Hwnd -CardName $tgt.CardName -ExpectedHash $tgt.Hash
        $desk = Restart-CodexDesktopScopedToThread -TargetThreadId $targetThread.ThreadId -InstallLoc $installLoc -Aumid $aumid
        $sendUtc = [datetime]::UtcNow
        Invoke-LiveDesktopPromptSubmit -RootHwnd $desk.RootHwnd -RenderHwnd $desk.RenderHwnd -ExpectedTitle $targetThread.Title -Prompt $PromptText

        $dlTurn = [datetime]::UtcNow.AddSeconds($TurnTimeoutSec)
        $newTurn = ''
        while ([datetime]::UtcNow -lt $dlTurn) {
            Start-Sleep -Milliseconds 500
            $stNow = Get-CodexRolloutLifecycleState -FilePath $targetThread.RolloutPath
            if ($stNow.LastStartedTurnId -and $stNow.LastStartedTurnId -cne $prevTurn -and
                $stNow.LastStartedTsUtc -ge $sendUtc.AddSeconds(-2) -and $stNow.State -ceq 'COMPLETED') {
                $newTurn = [string]$stNow.LastStartedTurnId
                break
            }
        }
        if (-not $newTurn) {
            throw "TURN_TIMEOUT:Timed out waiting ${TurnTimeoutSec}s for completion on $($tgt.CardName)."
        }

        $rl = Read-CcTurnRateLimitReceipt -RolloutPath $targetThread.RolloutPath -TurnId $newTurn
        $rstStr = if ($null -ne $rl -and $rl.ResetsAtLocal) { $rl.ResetsAtLocal } else { 'UNKNOWN' }
        $runResults.Add([pscustomobject]@{
            Step          = "$step/$total"
            CardName      = $tgt.CardName
            Hash          = $tgt.Hash
            Status        = 'TIMER_STARTED'
            ResetsAtLocal = $rstStr
            NewTurnId     = $newTurn
        })
        Write-Host ("  -> OK: Turn={0} ResetsAt={1}" -f $newTurn, $rstStr) -ForegroundColor Green
        Start-Sleep -Milliseconds 600
    }

    if ($RestoreOriginalCard -and $plan.ActiveCard -and $plan.ActiveHash) {
        Write-Host ("Restoring original starting card {0}..." -f $plan.ActiveCard) -ForegroundColor Cyan
        Invoke-LiveCcSwitchCardByNameAndHash -Hwnd $ccWin.Hwnd -CardName $plan.ActiveCard -ExpectedHash $plan.ActiveHash
        [void](Restart-CodexDesktopScopedToThread -TargetThreadId $targetThread.ThreadId -InstallLoc $installLoc -Aumid $aumid)
    }

    Write-Host ''
    Write-Host '=== Final Quota Refresh & Summary ===' -ForegroundColor Cyan
    [void](& $refreshScript -RestoreWindowIfMinimized -AsMappingInput -ExpectedHwnd $ccWin.Hwnd -ExpectedProcessId $ccWin.Pid)
    [void](Read-LiveCcSwitchCodexCards -Hwnd $ccWin.Hwnd)
    Format-CcTimerWarmupSummary -Entries $runResults.ToArray() | ForEach-Object { Write-Host $_ }
} catch {
    $exitCode = 1
    Write-Host ("ERROR: $($_.Exception.Message)") -ForegroundColor Red
} finally {
    if ($null -ne $mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
    if ($InteractiveConfirm) {
        Write-Host ''
        [void](Read-Host 'Press Enter to close')
    }
}
exit $exitCode
