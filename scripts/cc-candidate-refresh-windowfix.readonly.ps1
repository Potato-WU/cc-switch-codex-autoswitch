# Minimal window-fix independent copy of cc-candidate-refresh.ps1 (Windows PowerShell 5.1).
# Wait for the ChatGPT refresh controls to settle before using busy-to-ready evidence.
# Use a unique visible Tauri window owned by the expected CC Switch process
# (never relying on Process.MainWindowHandle or fixed HWND).
# Read-only quota refresh only: never switches accounts, edits cards, saves credentials, or restarts.
# Pure 7-bit ASCII source.

param([string]$Exclude = '',[switch]$AsMappingInput,[switch]$RestoreWindowIfMinimized,
      [long]$ExpectedHwnd=0,[int]$ExpectedProcessId=0,[switch]$LoadFunctionsOnly)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function Test-CcRefreshRowsStable([string[]]$Previous,[string[]]$Current) {
    if (!$Previous -or !$Current -or $Previous.Count -ne $Current.Count) { return $false }
    $enabled = $false
    for ($ix=0;$ix -lt $Current.Count;$ix++) {
        if (![string]::Equals($Previous[$ix],$Current[$ix],[StringComparison]::Ordinal)) { return $false }
        if ($Current[$ix].StartsWith('1|',[StringComparison]::Ordinal)) { $enabled = $true }
    }
    return $enabled
}

if ($LoadFunctionsOnly) { return }

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

if (-not ('CcSwitchCandRefreshWinFix.Win32Enum' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace CcSwitchCandRefreshWinFix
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

$procs = @(Get-Process -Name 'cc-switch' -ErrorAction SilentlyContinue)
if ($procs.Count -ne 1) {
    throw "CC Switch process unavailable (count=$($procs.Count))."
}
$targetPid = [int]$procs[0].Id
$topWins = [CcSwitchCandRefreshWinFix.Win32Enum]::GetTopWindowsForPid($targetPid).ToArray()
$tauriWins = @($topWins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
if ($tauriWins.Count -ne 1) {
    throw "Expected exactly one Tauri Window / CC Switch window (found $($tauriWins.Count))."
}
$winInfo = $tauriWins[0]
$originalHwnd = [long]$winInfo.Hwnd
if (($ExpectedProcessId -gt 0 -and $ExpectedProcessId -ne $targetPid) -or
    ($ExpectedHwnd -ne 0 -and $ExpectedHwnd -ne $originalHwnd)) { throw 'WINDOW_CHANGED' }
if ($RestoreWindowIfMinimized -and $originalHwnd -ne 0 -and ((-not $winInfo.IsVisible) -or $winInfo.IsIconic)) {
    [void][CcSwitchCandRefreshWinFix.Win32Enum]::RestoreWindow($originalHwnd)
    $restoreDeadline = [datetime]::UtcNow.AddMilliseconds(2500)
    do {
        Start-Sleep -Milliseconds 200
        $topWins = [CcSwitchCandRefreshWinFix.Win32Enum]::GetTopWindowsForPid($targetPid).ToArray()
        $tauriWins = @($topWins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
        if ($tauriWins.Count -ne 1 -or $tauriWins[0].Hwnd -ne $originalHwnd) { throw 'WINDOW_CHANGED' }
        $winInfo = $tauriWins[0]
        if ($winInfo.IsVisible -and !$winInfo.IsIconic) { break }
    } while ([datetime]::UtcNow -lt $restoreDeadline)
    Start-Sleep -Milliseconds 600
    $topWins = [CcSwitchCandRefreshWinFix.Win32Enum]::GetTopWindowsForPid($targetPid).ToArray()
    $tauriWins = @($topWins | Where-Object { $_.ClassName -ceq 'Tauri Window' -and $_.Title -ceq 'CC Switch' })
    if ($tauriWins.Count -ne 1 -or $tauriWins[0].Hwnd -ne $originalHwnd) {
        throw "Expected exactly one Tauri Window / CC Switch window (found $($tauriWins.Count))."
    }
    $winInfo = $tauriWins[0]
}
if ($winInfo.Hwnd -eq 0 -or (-not $winInfo.IsVisible) -or $winInfo.IsIconic) {
    throw 'CC Switch Tauri Window must be visible and not minimized.'
}
if (($ExpectedProcessId -gt 0 -and $ExpectedProcessId -ne $targetPid) -or
    ($ExpectedHwnd -ne 0 -and $ExpectedHwnd -ne $winInfo.Hwnd)) { throw 'WINDOW_CHANGED' }
$scope     = [System.Windows.Automation.TreeScope]::Descendants
$condition = [System.Windows.Automation.Condition]::TrueCondition
$invoke    = [System.Windows.Automation.InvokePattern]::Pattern
$btnType   = [System.Windows.Automation.ControlType]::Button
$grpType   = [System.Windows.Automation.ControlType]::Group
$barType   = [System.Windows.Automation.ControlType]::ProgressBar

$authCenterName = -join @([char]0x6388, [char]0x6743, [char]0x4E2D, [char]0x5FC3)
$refreshWord    = -join @([char]0x5237, [char]0x65B0)
$quotaSuffix    = -join @([char]0x7684, [char]0x989D, [char]0x5EA6)
$hoursWord      = -join @([char]0x5C0F, [char]0x65F6)
$fullColon      = [string][char]0xFF1A
$remainWord     = -join @([char]0x5269, [char]0x4F59)
$failQueryWord  = -join @([char]0x989D, [char]0x5EA6, [char]0x67E5, [char]0x8BE2, [char]0x5931, [char]0x8D25)
$expiredWord    = -join @([char]0x767B, [char]0x5F55, [char]0x5DF2, [char]0x8FC7, [char]0x671F)
$weeklyWord     = -join @([char]0x6BCF, [char]0x5468)
$resetAfterWord = -join @([char]0x540E, [char]0x91CD, [char]0x7F6E)

$refreshPattern = '^' + [regex]::Escape($refreshWord) + ' (.+) ' + [regex]::Escape($quotaSuffix) + '$'
$barPattern     = '^5\s*' + [regex]::Escape($hoursWord) + '[:' + [regex]::Escape($fullColon) + ']\s*' + [regex]::Escape($remainWord) + '\s*\d+%$'
$failPattern    = [regex]::Escape($failQueryWord) + '|' + [regex]::Escape($expiredWord)
$resetCheckPat  = '^(\d+h)?(\d+m)?' + [regex]::Escape($resetAfterWord) + '$'
$resetParsePat  = '^(?:(\d+)h)?(?:(\d+)m)?' + [regex]::Escape($resetAfterWord) + '$'

$excludeNorm = if ([string]::IsNullOrWhiteSpace($Exclude)) { '' } else { $Exclude.Trim().ToLowerInvariant() }

$window = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$winInfo.Hwnd)
if (!$window -or $window.Current.ProcessId -ne $targetPid) { throw 'WINDOW_CHANGED' }
$nav = @($window.FindAll($scope, $condition) | Where-Object { $_.Current.Name -ceq $authCenterName -and $_.Current.ControlType -eq $btnType })
if ($nav.Count -ne 1 -or $nav[0].Current.IsOffscreen -or !$nav[0].Current.IsEnabled) {
    throw "Cannot uniquely identify Authorization Center (count=$($nav.Count))."
}
$nav[0].GetCurrentPattern($invoke).Invoke()

# The authorization section can appear before its rows. Wait for two matching,
# snapshots. A permanently disabled row must not prevent other rows refreshing.
$navDeadline = [datetime]::UtcNow.AddSeconds(8)
$refreshArr = @()
$prevNames = @()
$settled = $false
do {
    Start-Sleep -Milliseconds 250
    try {
        $window = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$winInfo.Hwnd)
        if ($null -eq $window -or $window.Current.ProcessId -ne $targetPid) { throw 'WINDOW_CHANGED' }
        $sections = @($window.FindAll($scope, $condition) | Where-Object { $_.Current.Name -ceq 'ChatGPT' -and $_.Current.ControlType -eq $grpType })
        if ($sections.Count -gt 1) { throw 'AMBIGUOUS_CHATGPT_GROUP' }
        if (!$sections.Count) { $prevNames=@(); continue }
        $section = $sections[0]
        $refresh = [Collections.Generic.List[object]]::new()
        $inChat = $false
        foreach ($e in $section.FindAll($scope,$condition)) {
            if ($e.Current.Name -ceq 'ChatGPT') { $inChat = $true; continue }
            if ($inChat -and $e.Current.ControlType -eq $btnType -and ([string]$e.Current.Name) -match $refreshPattern) {
                $refresh.Add($e)
            }
        }
        $refreshArr=$refresh.ToArray()
        $curNames = @($refreshArr | ForEach-Object { ([int][bool]$_.Current.IsEnabled).ToString() + '|' + [string]$_.Current.Name })
        if (Test-CcRefreshRowsStable -Previous $prevNames -Current $curNames) {
            $settled=$true
            break
        }
        $prevNames=$curNames
    } catch {
        if ($_.Exception.GetBaseException() -isnot [System.Windows.Automation.ElementNotAvailableException] -and
            $_.Exception.GetBaseException() -isnot [Runtime.InteropServices.COMException]) { throw }
        $prevNames=@()
        $refreshArr=@()
    }
} while ([datetime]::UtcNow -lt $navDeadline)
if (!$settled) { $refreshArr=@() }

$fresh = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
foreach ($e in $refreshArr) {
    try {
        $n = [string]$e.Current.Name
        if ($n -notmatch $refreshPattern) { continue }
        $acct = $Matches[1]
        if (@($refreshArr | Where-Object { $_.Current.Name -ceq $n }).Count -ne 1) { continue }
        if (-not $e.Current.IsEnabled) { continue }
        $e.GetCurrentPattern($invoke).Invoke()
        $seen = $false
        $btnDeadline = (Get-Date).AddSeconds(10)
        while ((Get-Date) -lt $btnDeadline) {
            Start-Sleep -Milliseconds 50
            if (-not $e.Current.IsEnabled) {
                $seen = $true
            } elseif ($seen -and [string]$e.Current.Name -ceq $n) {
                [void]$fresh.Add($acct)
                break
            }
        }
    } catch {
        continue
    }
}

if (!$fresh.Count) { return }
$nodes = @($section.FindAll($scope, $condition))
$inChat = $false
$chunk = New-Object 'System.Collections.Generic.List[object]'
$results = New-Object 'System.Collections.Generic.List[object]'

foreach ($element in $nodes) {
    $name = [string]$element.Current.Name
    if ($name -ceq 'ChatGPT') {
        $inChat = $true
        $chunk.Clear()
        continue
    }
    if (-not $inChat) { continue }
    if ($element.Current.ControlType -eq $btnType -and $name -match $refreshPattern) {
        $account = $Matches[1]
        $acctNorm = $account.Trim().ToLowerInvariant()
        $chunkArr = $chunk.ToArray()
        $names = @($chunkArr | ForEach-Object { [string]$_.Current.Name })
        $identity = @($names | Where-Object { $_ -ceq $account })
        $bars = @($chunkArr | Where-Object { $_.Current.ControlType -eq $barType -and ([string]$_.Current.Name) -match $barPattern })
        $failures = @($names | Where-Object { $_ -match $failPattern })

        if ($fresh.Contains($account) -and ($excludeNorm -eq '' -or $acctNorm -cne $excludeNorm) -and $identity.Count -eq 1 -and $bars.Count -eq 1 -and $failures.Count -eq 0) {
            if ([string]$bars[0].Current.Name -notmatch '(\d+)%') { throw 'QUOTA_CHANGED' }
            $percent = [int]$Matches[1]
            $index = [array]::IndexOf($names, [string]$bars[0].Current.Name)
            $resetText = ''
            for ($j = $index + 1; $j -lt $names.Count; $j++) {
                if ($names[$j] -ceq $weeklyWord) { break }
                if ($names[$j] -match $resetCheckPat) {
                    $resetText = $names[$j]
                    break
                }
            }
            $minutes = [int]::MaxValue
            if ($resetText -match $resetParsePat) {
                $hPart = if ($null -ne $Matches[1]) { $Matches[1] } else { '' }
                $mPart = if ($null -ne $Matches[2]) { $Matches[2] } else { '' }
                $minutes = [int]("0$hPart") * 60 + [int]("0$mPart")
            }
            # Deliver all valid fresh readings, including zero. The mapper owns the policy.
            if ($percent -ge 0 -and $percent -le 100) {
                $results.Add([pscustomobject]@{
                    Account   = $account
                    Remaining = $percent
                    Reset     = $resetText
                    Minutes   = $minutes
                })
            }
        }
        $chunk.Clear()
    } else {
        $chunk.Add($element)
    }
}

if (!$AsMappingInput) {
    $results.ToArray() | Select-Object Remaining,Reset,Minutes
    return
}
$results.ToArray() | Sort-Object -Property @(
    @{ Expression = 'Minutes'; Descending = $false },
    @{ Expression = 'Remaining'; Descending = $true },
    @{ Expression = { $_.Account.Trim().ToLowerInvariant() }; Descending = $false }
)
