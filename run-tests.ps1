# Verification runner for CC Switch + Codex Desktop Scheme C repository.
# 1. Checks all .ps1 files for pure 7-bit ASCII (zero bytes >= 128, zero NUL bytes) and PS 5.1 AST parseErrors=0.
# 2. Runs all 5 offline synthetic test suites in isolated child powershell.exe processes.
# Touches NO real CC Switch window, NO Codex process, NO credentials, NO scheduled tasks.
# Pure 7-bit ASCII source.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot   = $PSScriptRoot
$scriptsDir = Join-Path $repoRoot 'scripts'
$testsDir   = Join-Path $repoRoot 'tests'
$psExe      = Join-Path $PSHOME 'powershell.exe'

$allPs1 = @()
$allPs1 += Get-ChildItem -LiteralPath $repoRoot   -File -Filter '*.ps1'
$allPs1 += Get-ChildItem -LiteralPath $scriptsDir -File -Filter '*.ps1'
$allPs1 += Get-ChildItem -LiteralPath $testsDir   -File -Filter '*.ps1'

Write-Output "=== 1. ASCII & AST Syntax Check ($($allPs1.Count) files) ==="
$syntaxFailed = 0
foreach ($fi in ($allPs1 | Sort-Object FullName)) {
    $bytes = [System.IO.File]::ReadAllBytes($fi.FullName)
    $high  = @($bytes | Where-Object { $_ -ge 128 }).Count
    $nul   = @($bytes | Where-Object { $_ -eq 0 }).Count
    $errs  = $null
    $tok   = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($fi.FullName, [ref]$tok, [ref]$errs)
    $rel = $fi.FullName.Substring($repoRoot.Length).TrimStart('\')
    if ($high -gt 0 -or $nul -gt 0 -or $errs.Count -gt 0) {
        Write-Output "  [FAIL] $rel (high=$high nul=$nul parseErrors=$($errs.Count))"
        $syntaxFailed++
    } else {
        Write-Output "  [PASS] $rel (high=0 nul=0 parseErrors=0)"
    }
}
if ($syntaxFailed -gt 0) {
    Write-Output "Syntax/ASCII verification failed ($syntaxFailed file(s))."
    exit 1
}

$suites = @(
    'cc-codex-scheme-c.offline.tests.ps1',
    'cc-codex-auto-switch-and-restart.offline.tests.ps1',
    'cc-codex-task-continuation.offline.tests.ps1',
    'cc-codex-candidate-card-map.readonly.offline.tests.ps1',
    'cc-codex-card-switch-windowfix.probe.offline.tests.ps1',
    'cc-codex-start-all-timers.offline.tests.ps1',
    'cc-codex-health-check.offline.tests.ps1'
)

Write-Output ''
Write-Output "=== 2. Offline Synthetic Test Suites ($($suites.Count) suites) ==="
$failedSuites = 0
$totalAssertions = 0
foreach ($s in $suites) {
    $sp = Join-Path $testsDir $s
    $out = & $psExe -NoProfile -ExecutionPolicy Bypass -File $sp 2>&1
    $ec = $LASTEXITCODE
    $line = ($out | Select-Object -Last 1)
    if ($ec -ne 0) {
        Write-Output "  [FAIL] $s (exit=$ec)"
        $out | ForEach-Object { Write-Output "         $_" }
        $failedSuites++
    } else {
        if ([string]$line -match 'ALL\s+(\d+)\s+') {
            $totalAssertions += [int]$Matches[1]
        }
        Write-Output "  [PASS] $s -> $line"
    }
}

Write-Output ''
if ($failedSuites -gt 0) {
    Write-Output "FAILED: $failedSuites suite(s) failed."
    exit 1
}
Write-Output "ALL $($suites.Count)/$($suites.Count) OFFLINE SUITES PASSED ($totalAssertions total assertions, $($allPs1.Count) scripts verified)."
exit 0
