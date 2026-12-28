# Minimal window-fix independent copy of CC Switch card probe (Windows PowerShell 5.1).
# Fixes ONLY window targeting (unique visible non-minimized Tauri Window / CC Switch under single cc-switch PID,
# no fixed HWND and no reliance on Process.MainWindowHandle) plus Codex card page verification.
# Default dry-run unless -Apply is supplied. Pass -LoadFunctionsOnly for pure offline unit tests.
# Pure 7-bit ASCII source.

param(
    [string]$CardName = '',
    [switch]$Apply,
    [AllowNull()]$ExpectedBinding = $null,
    [switch]$RestoreWindowIfMinimized,
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Select-UniqueCcSwitchTauriWindow {
    param(
        [AllowEmptyCollection()][int[]]$CcSwitchPids = @(),
        [AllowEmptyCollection()][object[]]$TopWindows = @()
    )

    $pidArr = @($CcSwitchPids | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    if ($pidArr.Count -ne 1) {
        throw "Expected exactly one cc-switch process (found $($pidArr.Count))."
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
        throw 'No Tauri Window / CC Switch window found for cc-switch PID (ignoring IPC/helper windows).'
    }
    if ($tauriMatches.Count -gt 1) {
        throw "Multiple Tauri Window / CC Switch windows found for cc-switch PID (found $($tauriMatches.Count))."
    }

    $win = $tauriMatches[0]
    if ([long]$win.Hwnd -eq 0) {
        throw 'Matched CC Switch Tauri Window has an invalid zero handle.'
    }
    if (-not [bool]$win.IsVisible) {
        throw 'CC Switch Tauri Window is not visible.'
    }
    if ([bool]$win.IsIconic) {
        throw 'CC Switch Tauri Window is minimized (restore window to foreground before running).'
    }

    return $win
}

function Assert-CodexCardPage {
    param(
        [Parameter(Mandatory = $true)]$PageMarkers
    )

    if ($null -eq $PageMarkers) {
        throw 'Missing page markers.'
    }
    if ([int]$PageMarkers.TotalDescendants -le 0) {
        throw 'CC Switch window exposed zero UIA descendants.'
    }
    if ([int]$PageMarkers.ChatGPTGroupCount -gt 0 -or [int]$PageMarkers.RefreshQuotaButtonCount -gt 0) {
        throw 'CC Switch appears to be on Authorization Center, not the Codex card list page.'
    }
    if ([int]$PageMarkers.SaveButtonCount -gt 0 -or [int]$PageMarkers.CancelButtonCount -gt 0 -or [int]$PageMarkers.LoginMethodCount -gt 0) {
        throw 'An edit dialog/form appears open; close it to return to the Codex card list page.'
    }
    if ([int]$PageMarkers.CodexNavButtonCount -ne 1) {
        throw "Cannot uniquely confirm Codex navigation marker (count=$($PageMarkers.CodexNavButtonCount))."
    }
    if ([int]$PageMarkers.ActiveTextCount -ne 1) {
        throw "Codex card page requires exactly one active-card marker (found $($PageMarkers.ActiveTextCount))."
    }
    if ([int]$PageMarkers.EditButtonCount -lt 1) {
        throw 'No provider card edit buttons found on Codex card page.'
    }
    if (!$PageMarkers.CodexSelected) { throw 'Codex is not selected.' }
}

function Assert-CcFinalBinding($Expected,$Now) {
    if ($null -eq $Expected -or $null -eq $Now) { throw 'MISSING_SWITCH_IDENTITY' }
    foreach ($field in @('WindowHwnd','WindowProcessId','ActiveCardName','ActiveAccountSha256Prefix',
                           'ActiveRowRuntimeId','CardName','AccountSha256Prefix','RowRuntimeId',
                           'TitleRuntimeId','EditRuntimeId','AccountRuntimeId','SwitchRuntimeId')) {
        if ([string]::IsNullOrWhiteSpace([string]$Expected.$field) -or
            ![string]::Equals([string]$Expected.$field,[string]$Now.$field,[StringComparison]::Ordinal)) {
            throw "SWITCH_IDENTITY_CHANGED:$field"
        }
    }
    if ($Expected.ActiveAccountSha256Prefix -ceq $Expected.AccountSha256Prefix) { throw 'SAME_ACCOUNT' }
}

function Assert-CcProbeWindow($Window,[long]$ExpectedHandle,[int]$ExpectedPid) {
    if (!$Window -or !$ExpectedHandle -or $ExpectedPid -le 0 -or $Window.Hwnd -ne $ExpectedHandle -or
        $Window.ProcessId -ne $ExpectedPid -or $Window.ClassName -cne 'Tauri Window' -or
        $Window.Title -cne 'CC Switch') { throw 'SWITCH_IDENTITY_CHANGED:Window' }
}

if ($LoadFunctionsOnly) {
    return
}

if ([string]::IsNullOrWhiteSpace($CardName)) {
    throw 'Parameter -CardName is required.'
}

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

if (-not ('CcSwitchProbeWinFix.Win32Enum' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace CcSwitchProbeWinFix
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

$buttonType = [System.Windows.Automation.ControlType]::Button
$textType   = [System.Windows.Automation.ControlType]::Text
$groupType  = [System.Windows.Automation.ControlType]::Group
$scope      = [System.Windows.Automation.TreeScope]::Descendants
$condition  = [System.Windows.Automation.Condition]::TrueCondition
$walker     = [System.Windows.Automation.TreeWalker]::RawViewWalker

$editWord    = -join @([char]0x7F16, [char]0x8F91)
$editPrefix  = $editWord + ' '
$editName    = $editPrefix + $CardName
$switchName  = -join @([char]0x5207, [char]0x6362)
$activeName  = -join @([char]0x4F7F, [char]0x7528, [char]0x4E2D)
$saveWord    = -join @([char]0x4FDD, [char]0x5B58)
$cancelWord  = -join @([char]0x53D6, [char]0x6D88)
$loginWord   = -join @([char]0x767B, [char]0x5F55, [char]0x65B9, [char]0x5F0F)
$refreshWord = -join @([char]0x5237, [char]0x65B0)

if ($Apply -and $null -eq $ExpectedBinding) { throw 'MISSING_SWITCH_IDENTITY' }
# Retain the original identity across restore and final selection.
$procs = @(Get-Process -Name 'cc-switch' -ErrorAction SilentlyContinue)
$pids  = [int[]]@($procs | ForEach-Object { [int]$_.Id })
$topWins = @()
if ($pids.Length -eq 1) {
    $topWins = [CcSwitchProbeWinFix.Win32Enum]::GetTopWindowsForPid($pids[0]).ToArray()
    if ($RestoreWindowIfMinimized) {
        $tauri = @($topWins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
        if ($tauri.Count -eq 1 -and $tauri[0].Hwnd -ne 0 -and ((-not [bool]$tauri[0].IsVisible) -or [bool]$tauri[0].IsIconic)) {
            $original = [long]$tauri[0].Hwnd
            if ($Apply) { Assert-CcProbeWindow $tauri[0] $ExpectedBinding.WindowHwnd $ExpectedBinding.WindowProcessId }
            [void][CcSwitchProbeWinFix.Win32Enum]::RestoreWindow($original)
            $restoreDeadline = [datetime]::UtcNow.AddMilliseconds(2500)
            do {
                Start-Sleep -Milliseconds 200
                $topWins = [CcSwitchProbeWinFix.Win32Enum]::GetTopWindowsForPid($pids[0]).ToArray()
                $tauri = @($topWins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
                if ($tauri.Count -ne 1) { throw 'SWITCH_IDENTITY_CHANGED:Window' }
                Assert-CcProbeWindow $tauri[0] $original $pids[0]
                if ($tauri[0].IsVisible -and !$tauri[0].IsIconic) { break }
            } while ([datetime]::UtcNow -lt $restoreDeadline)
            Start-Sleep -Milliseconds 600
            $topWins = [CcSwitchProbeWinFix.Win32Enum]::GetTopWindowsForPid($pids[0]).ToArray()
            $restored = Select-UniqueCcSwitchTauriWindow -CcSwitchPids $pids -TopWindows $topWins
            Assert-CcProbeWindow $restored $original $pids[0]
        }
    }
}
$selectedWin = Select-UniqueCcSwitchTauriWindow -CcSwitchPids $pids -TopWindows $topWins
if ($Apply) { Assert-CcProbeWindow $selectedWin $ExpectedBinding.WindowHwnd $ExpectedBinding.WindowProcessId }
$root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$selectedWin.Hwnd)
$all  = @($root.FindAll($scope, $condition))

# 2. Verify CC Switch is on the Codex card list page (fail closed on Authorization Center / edit modal / empty tree)
$markers = [ordered]@{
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
Assert-CodexCardPage -PageMarkers $markers

# 3. Original probe card uniqueness, RawView parent row, RuntimeId, and switch-button checks
$titles = @($all | Where-Object { $_.Current.ControlType -eq $textType   -and $_.Current.Name -ceq $CardName -and (-not $_.Current.IsOffscreen) })
$edits  = @($all | Where-Object { $_.Current.ControlType -eq $buttonType -and $_.Current.Name -ceq $editName -and (-not $_.Current.IsOffscreen) })
if ($titles.Count -ne 1 -or $edits.Count -ne 1) {
    throw "Target title or edit button is not unique and visible (titles=$($titles.Count), edits=$($edits.Count))."
}

$row = $walker.GetParent($edits[0])
if ($null -eq $row -or $row.Current.ControlType -ne $groupType) {
    throw 'Card row not found.'
}

$nodes       = @($row.FindAll($scope, $condition))
$localTitles = @($nodes | Where-Object { $_.Current.ControlType -eq $textType   -and $_.Current.Name -ceq $CardName })
$switches    = @($nodes | Where-Object { $_.Current.ControlType -eq $buttonType -and $_.Current.Name -ceq $switchName })
if ($localTitles.Count -ne 1 -or $switches.Count -ne 1) {
    throw 'Card association is ambiguous.'
}
if (($titles[0].GetRuntimeId() -join '.') -cne ($localTitles[0].GetRuntimeId() -join '.')) {
    throw 'Title identity changed.'
}

$target       = $switches[0]
$targetParent = $walker.GetParent($target)
if ($null -eq $targetParent -or (($targetParent.GetRuntimeId() -join '.') -cne ($row.GetRuntimeId() -join '.'))) {
    throw 'Switch is not a direct card child.'
}
if ($target.Current.IsOffscreen -or (-not $target.Current.IsEnabled)) {
    throw 'Switch button is not usable.'
}

$invoke = $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
Write-Output 'READY: unique visible switch.'
if (-not $Apply) {
    Write-Output 'DRY RUN: no switch invoked.'
    exit 0
}
if ($null -eq $ExpectedBinding) { throw 'MISSING_SWITCH_IDENTITY' }
# Invoked in the caller's process, under the pipeline mutex, with the exact second snapshot.
$active = @($all | Where-Object { $_.Current.ControlType -eq $buttonType -and $_.Current.Name -ceq ($editPrefix + $ExpectedBinding.ActiveCardName) })
if ($active.Count -ne 1) { throw 'ACTIVE_ROW_CHANGED' }
$oldRow = $walker.GetParent($active[0])
$oldNodes = @($oldRow.FindAll($scope,$condition))
$oldMarker = @($oldNodes | Where-Object { $_.Current.ControlType -eq $textType -and $_.Current.Name -ceq $activeName })
$oldAcct = @($oldNodes | Where-Object { ([string]$_.Current.Name).Contains('@') })
$newAcct = @($nodes | Where-Object { ([string]$_.Current.Name).Contains('@') })
if ($oldMarker.Count -ne 1 -or $oldAcct.Count -ne 1 -or $newAcct.Count -ne 1 -or
    $oldAcct[0].Current.ControlType -ne $textType -or $newAcct[0].Current.ControlType -ne $textType) { throw 'CARD_BINDING_AMBIGUOUS' }
$now = [pscustomobject]@{
    WindowHwnd = $root.Current.NativeWindowHandle
    WindowProcessId = $root.Current.ProcessId
    ActiveCardName = $active[0].Current.Name.Substring($editPrefix.Length)
    ActiveAccountSha256Prefix = Get-AccountSha256Prefix (ConvertTo-NormalizedFullAccount $oldAcct[0].Current.Name)
    ActiveRowRuntimeId = $oldRow.GetRuntimeId() -join '.'
    CardName = $titles[0].Current.Name
    AccountSha256Prefix = Get-AccountSha256Prefix (ConvertTo-NormalizedFullAccount $newAcct[0].Current.Name)
    RowRuntimeId = $row.GetRuntimeId() -join '.'
    TitleRuntimeId = $titles[0].GetRuntimeId() -join '.'
    EditRuntimeId = $edits[0].GetRuntimeId() -join '.'
    AccountRuntimeId = $newAcct[0].GetRuntimeId() -join '.'
    SwitchRuntimeId = $target.GetRuntimeId() -join '.'
}
Assert-CcFinalBinding $ExpectedBinding $now
if ($target.Current.IsOffscreen -or !$target.Current.IsEnabled) { throw 'SWITCH_NOT_USABLE' }
$invoke.Invoke()
Write-Output 'INVOKED: inspect CC Switch state; restart not performed.'
