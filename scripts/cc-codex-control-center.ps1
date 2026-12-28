# Scheme C Unified Customizable Control Center GUI (Windows PowerShell 5.1, pure 7-bit ASCII source).
# Controls:
#   1. Custom Switch Threshold (1..99%, <= or <), Usage-Limit instant trigger, Continuation Mode
#      (DesktopUiResume / ExecResume / DetectOnly), IncludeAbortedTasks, RestoreWindowIfMinimized, Cooldown (30..3600s)
#      -> Saved atomically to cc-auto-switch-config.json (hot-reloaded by watcher & scheduled runner).
#   2. Real-Time Event Watcher: cooperative stop with instance verification.
#   3. Scheduled Fallback Task (Scheme A): Start datetime (>= now+10s), strict integer interval (1..10080 min,
#      no silent clamping), quick preset buttons (15/30/60/120/180 min), Enable/Update, Disable, Status.
#      NOTE: Defaults to isolated test task name; never touches production task unless explicitly passed via -TaskName.
#   4. Safety Latch Status + manual Clear Latch + bounded non-secret log tail viewer.
# Pass -LoadFunctionsOnly for offline unit tests (no GUI shown).

param(
    [string]$TaskName = '',
    [string]$ConfigPath = '',
    [string]$LogPath = '',
    [string]$StatusFilePath = '',
    [string]$StopFilePath = '',
    [string]$LatchFilePath = '',
    [string]$WatcherScriptPath = '',
    [string]$ScheduledRunnerPath = '',
    [switch]$LoadFunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$configModulePath = Join-Path $PSScriptRoot 'cc-codex-config.ps1'
if (-not (Test-Path -LiteralPath $configModulePath)) {
    throw "Required helper not found: $configModulePath"
}
. $configModulePath

function ConvertFrom-CodePoints {
    param([int[]]$Codes)
    return (-join ($Codes | ForEach-Object { [char]$_ }))
}

function Get-CcWatcherHealth([bool]$Alive,[string]$State,[string]$Updated,[string]$Note,[bool]$Heartbeat,[datetime]$NowUtc) {
    if (!$Alive) {
        if ($State -ceq 'RUNNING') { return 'EXITED' }
        if ($State -ceq 'FAILED') { return 'FAILED' }
        return 'STOPPED'
    }
    if ($State -cne 'RUNNING') { return 'STOPPING' }
    if (!$Heartbeat) { return 'LEGACY' }
    try { $age=($NowUtc-[datetime]::ParseExact($Updated,'o',[cultureinfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()).TotalSeconds }
    catch { return 'STALE' }
    if ($age -lt -5) { return 'STALE' }
    if ($Note -ceq 'PIPELINE_ACTIVE' -and $age -le 1200) { return 'BUSY' }
    if ($age -gt 60) { return 'STALE' }
    if ($Note -like 'CONFIG_INVALID*') { return 'SUSPENDED' }
    return 'RUNNING'
}

function Get-CcWatcherRuntimeState {
    param(
        [Parameter(Mandatory = $true)][string]$StatusFilePath
    )
    if (-not (Test-Path -LiteralPath $StatusFilePath)) {
        return [pscustomobject]@{ IsRunning = $false; Pid = 0; State = 'STOPPED'; LastNote = ''; TriggerCount = 0; UpdatedAtUtc = '' }
    }
    try {
        $o = (Get-Content -LiteralPath $StatusFilePath -Raw -Encoding UTF8) | ConvertFrom-Json
        $wPid = if ($o.PSObject.Properties['Pid']) { [int]$o.Pid } else { 0 }
        $st   = if ($o.PSObject.Properties['State']) { [string]$o.State } else { 'STOPPED' }
        $note = if ($o.PSObject.Properties['LastNote']) { [string]$o.LastNote } else { '' }
        $cnt  = if ($o.PSObject.Properties['TriggerCount']) { [int]$o.TriggerCount } else { 0 }
        $upd  = if ($o.PSObject.Properties['UpdatedAtUtc']) { [string]$o.UpdatedAtUtc } else { '' }
        $started = [string]$o.StartedAtUtc
        $process = if ($wPid -gt 0) { Get-Process -Id $wPid -ErrorAction SilentlyContinue }
        $alive = $false
        if ($null -ne $process) {
            try { $alive=($process.ProcessName -ieq 'powershell' -and $process.StartTime.ToUniversalTime().ToString('o') -ceq $started) }
            finally { $process.Dispose() }
        }
        $health=Get-CcWatcherHealth $alive $st $upd $note ([bool]($o.PSObject.Properties['HeartbeatVersion'] -and $o.HeartbeatVersion -eq 1)) ([datetime]::UtcNow)
        if ($health -ceq 'EXITED') { $note='Instance exited. Verify safety state before restarting.' }
        if ($health -ceq 'STALE') { $note='Heartbeat expired. Instance still exists.' }
        if ($health -ceq 'LEGACY') { $note='Loaded before heartbeat update.' }
        return [pscustomobject]@{
            IsRunning    = $alive
            Pid          = $wPid
            StartedAtUtc = $started
            State        = $health
            LastNote     = $note
            TriggerCount = $cnt
            UpdatedAtUtc = $upd
        }
    } catch {
        return [pscustomobject]@{ IsRunning = $false; Pid = 0; State = 'UNKNOWN'; LastNote = $_.Exception.Message; TriggerCount = 0; UpdatedAtUtc = '' }
    }
}

function Get-CcLatchSummary {
    param([Parameter(Mandatory = $true)][string]$LatchFilePath)
    if (-not (Test-Path -LiteralPath $LatchFilePath)) {
        return [pscustomobject]@{ IsLocked = $false; Status = 'CLEAR'; ReasonCode = ''; Detail = '' }
    }
    try {
        $o = (Get-Content -LiteralPath $LatchFilePath -Raw -Encoding UTF8) | ConvertFrom-Json
        $st = if ($o.PSObject.Properties['Status']) { [string]$o.Status } else { 'UNKNOWN' }
        $rc = if ($o.PSObject.Properties['ReasonCode']) { [string]$o.ReasonCode } else { '' }
        $dt = if ($o.PSObject.Properties['Detail']) { [string]$o.Detail } else { '' }
        return [pscustomobject]@{ IsLocked = ($st -cne 'CLEAR'); Status = $st; ReasonCode = $rc; Detail = $dt }
    } catch {
        return [pscustomobject]@{ IsLocked = $true; Status = 'CORRUPT'; ReasonCode = 'LATCH_CORRUPT'; Detail = $_.Exception.Message }
    }
}

function Start-CcRealtimeWatcherHidden {
    param(
        [Parameter(Mandatory = $true)][string]$WatcherScriptPath,
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string]$StatusFilePath,
        [Parameter(Mandatory = $true)][string]$StopFilePath,
        [Parameter(Mandatory = $true)][string]$LatchFilePath
    )
    $args = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', $WatcherScriptPath,
        '-ConfigPath', $ConfigPath,
        '-LogPath', $LogPath,
        '-StatusFilePath', $StatusFilePath,
        '-StopFilePath', $StopFilePath,
        '-LatchFilePath', $LatchFilePath
    )
    $quoted = foreach ($arg in $args) {
        if ($arg -match '["\r\n]') { throw 'INVALID_ARGUMENT' }
        '"' + $arg + '"'
    }
    $proc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ($quoted -join ' ') -WindowStyle Hidden -PassThru
    return [int]$proc.Id
}

function Stop-CcRealtimeWatcherGracefully {
    param(
        [Parameter(Mandatory = $true)][string]$StatusFilePath,
        [Parameter(Mandatory = $true)][string]$StopFilePath,
        [int]$WaitMs = 4000
    )
    $st = Get-CcWatcherRuntimeState -StatusFilePath $StatusFilePath
    if (-not $st.IsRunning) { return ($st.State -cin @('STOPPED','EXITED','FAILED')) }
    Write-CcAtomicText $StopFilePath $st.StartedAtUtc
    $deadline = (Get-Date).AddMilliseconds($WaitMs)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        $proc = Get-Process -Id $st.Pid -ErrorAction SilentlyContinue
        if ($null -eq $proc -or $proc.StartTime.ToUniversalTime().ToString('o') -cne $st.StartedAtUtc) { return $true }
    }
    # Never force-stop a process identified by a status file.
    return $false
}

function Assert-CcTaskName([string]$Name) {
    if ($Name -notmatch '^[\p{L}0-9 _.()-]{1,180}$' -or $Name.Trim() -cne $Name -or [string]::IsNullOrWhiteSpace($Name)) { throw 'INVALID_TASK_NAME' }
}

function Resolve-DefaultCcTaskName {
    param([AllowNull()][string]$ScriptDir)
    if (-not [string]::IsNullOrWhiteSpace($ScriptDir) -and ((Split-Path -Leaf $ScriptDir) -ieq 'tests')) {
        return 'CC Switch AutoSwitch Test 20261228'
    }
    return (ConvertFrom-CodePoints @(0x0043,0x0043,0x0020,0x0053,0x0077,0x0069,0x0074,0x0063,0x0068,0x0020,0x4E94,0x5C0F,0x65F6,0x989D,0x5EA6,0x68C0,0x67E5))
}

function Test-CcTaskOwnerMatch {
    param(
        [AllowNull()][string]$TaskUserId,
        [AllowNull()][string]$ExpectedOwner,
        [string]$MachineName = [Environment]::MachineName,
        [string]$CurrentIdentityName = '',
        [string]$CurrentSid = ''
    )
    if ([string]::IsNullOrWhiteSpace($TaskUserId) -or [string]::IsNullOrWhiteSpace($ExpectedOwner)) { return $false }
    if ($TaskUserId -ieq $ExpectedOwner) { return $true }
    if ($ExpectedOwner -match '^([^\\]+)\\([^\\]+)$') {
        $expDom = $Matches[1]
        $expUser = $Matches[2]
        if ((-not [string]::IsNullOrWhiteSpace($MachineName)) -and ($expDom -ieq $MachineName) -and ($TaskUserId -ieq $expUser)) {
            return $true
        }
    }
    if ($TaskUserId -cmatch '^S-1-[0-9-]+$') {
        $curName = if (-not [string]::IsNullOrWhiteSpace($CurrentIdentityName)) { $CurrentIdentityName } else { [Security.Principal.WindowsIdentity]::GetCurrent().Name }
        $curSid  = if (-not [string]::IsNullOrWhiteSpace($CurrentSid)) { $CurrentSid } else { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
        if (($ExpectedOwner -ieq $curName) -and ($TaskUserId -ieq $curSid)) {
            return $true
        }
    }
    return $false
}

function Assert-CcOwnedTask($Task,[string]$Name,[string]$Exe,[string]$Arguments,[string]$Owner) {
    Assert-CcTaskName $Name
    if (@($Task).Count -ne 1 -or $Task.TaskName -cne $Name -or $Task.TaskPath -cne '\' -or
        $Task.Description -cne 'CC Switch Scheme C managed v2' -or
        @($Task.Actions).Count -ne 1 -or $Task.Actions[0].Execute -ine $Exe -or
        $Task.Actions[0].Arguments -cne $Arguments -or
        -not [string]::IsNullOrWhiteSpace($Task.Actions[0].WorkingDirectory) -or
        (-not (Test-CcTaskOwnerMatch -TaskUserId ([string]$Task.Principal.UserId) -ExpectedOwner $Owner)) -or $Task.Principal.LogonType -ne 'Interactive' -or
        $Task.Principal.RunLevel -ne 'Limited' -or @($Task.Triggers).Count -ne 1 -or
        $Task.Triggers[0].CimClass.CimClassName -ne 'MSFT_TaskTimeTrigger' -or
        $null -eq $Task.Triggers[0].Repetition -or [string]::IsNullOrWhiteSpace($Task.Triggers[0].Repetition.Interval)) {
        throw 'UNMANAGED_TASK:Task owner, action or trigger differs. Refusing to modify.'
    }
}

function Resolve-CcManagedCliTarget {
    param($Owner,[object[]]$Processes,[string]$ExpectedPath,[int]$CurrentSessionId)
    if (!$Owner -or $Owner.ProcessId -le 0 -or $Owner.ProcessId -eq $PID -or
        $Owner.SessionId -ne $CurrentSessionId -or $CurrentSessionId -lt 0 -or
        !$ExpectedPath -or [IO.Path]::GetFileName($ExpectedPath) -ine 'codex.exe') { return }
    $matchesPid=@($Processes | Where-Object {$_ -and $_.PSObject.Properties['ProcessId'] -and $_.ProcessId -eq $Owner.ProcessId})
    if ($matchesPid.Count -ne 1) { return }
    $p=$matchesPid[0]
    foreach ($field in @('Name','SessionId','CreationDate','ExecutablePath','CommandLine')) {
        if (!$p.PSObject.Properties[$field] -or $null -eq $p.$field) { return }
    }
    if ($p.Name -ine 'codex.exe' -or $p.SessionId -ne $CurrentSessionId -or
        $p.CreationDate -isnot [datetime] -or $p.ExecutablePath -ine $ExpectedPath) { return }
    # WMI may truncate 100 ns ticks to microseconds. Do not accept a tolerance window.
    $ticks=[long]$Owner.Ticks
    $seen=$p.CreationDate.ToUniversalTime().Ticks
    if ($seen -ne $ticks -and $seen -ne ($ticks-($ticks%10))) { return }
    $exe=[regex]::Escape($ExpectedPath)
    $head='^(?:"'+$exe+'"|'+$exe+'|"?codex\.exe"?)\s+-a never -s read-only '
    $uuid='([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})'
    $tail=if ($Owner.Mode -ceq 'EXEC_RESUME') {
        'exec resume --skip-git-repo-check '+$uuid+' -\z'
    } elseif ($Owner.Mode -ceq 'INTERACTIVE_RESUME') {
        'resume --no-daemon '+$uuid+' [^\x00\r\n]+\z'
    } else { return }
    if ([string]$p.CommandLine -notmatch ($head+$tail)) { return }
    $thread=$Matches[1]
    $key=Get-CcCliOwnerKey $Owner.ProcessId $ticks $CurrentSessionId $Owner.Mode $thread
    if (![string]::Equals($key,[string]$Owner.Key,[StringComparison]::Ordinal)) { return }
    return [pscustomobject]@{ProcessId=$Owner.ProcessId;Ticks=$ticks;SessionId=$CurrentSessionId
        Mode=$Owner.Mode;Path=$ExpectedPath;Key=$key}
}

function Get-CcManagedCliTarget {
    $owner=Read-CcCliOwner (Join-Path $PSScriptRoot 'cc-codex-cli.owner')
    if (!$owner) { return }
    $pkgs=@(Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction Stop)
    if ($pkgs.Count -ne 1 -or !$pkgs[0].InstallLocation) { throw 'CLI_PACKAGE_UNPROVEN' }
    $expected=Join-Path $pkgs[0].InstallLocation 'app\resources\codex.exe'
    $session=[Diagnostics.Process]::GetCurrentProcess().SessionId
    $rows=@(Get-CimInstance -ClassName Win32_Process -Filter ("Name='codex.exe' AND ProcessId="+[int]$owner.ProcessId) -Property Name,ProcessId,SessionId,CreationDate,ExecutablePath,CommandLine -ErrorAction Stop)
    return Resolve-CcManagedCliTarget $owner $rows $expected $session
}

function Assert-CcSameCliTarget($Confirmed,$Fresh) {
    if (!$Confirmed -or !$Fresh -or $Confirmed -is [array] -or $Fresh -is [array]) { throw 'CLI_TARGET_CHANGED' }
    foreach ($field in @('ProcessId','Ticks','SessionId','Path','Mode','Key')) {
        if (!$Confirmed.PSObject.Properties[$field] -or !$Fresh.PSObject.Properties[$field] -or
            $null -eq $Confirmed.$field -or $Confirmed.$field -cne $Fresh.$field) { throw 'CLI_TARGET_CHANGED' }
    }
}

function Invoke-CcConfirmedCliStop($Confirmed,[scriptblock]$ReadTarget,[scriptblock]$StopPinned) {
    $fresh=& $ReadTarget
    Assert-CcSameCliTarget $Confirmed $fresh
    $exited=& $StopPinned $Confirmed
    if ($exited -isnot [bool] -or !$exited) { throw 'CLI_EXIT_UNVERIFIED' }
}

function Stop-CcBlockingCodexCliProcesses {
    param([Parameter(Mandatory=$true)]$Confirmed)
    $mutex=Enter-CcSwitchMutex
    try {
        Invoke-CcConfirmedCliStop $Confirmed { Get-CcManagedCliTarget } {
            param($target)
            $proc=Get-Process -Id $target.ProcessId -ErrorAction Stop
            try {
                # Keep this exact process handle open until exit verification. Never kill by PID.
                [void]$proc.Handle
                if ($proc.HasExited -or $proc.Id -ne $target.ProcessId -or $proc.Id -eq $PID -or
                    $proc.ProcessName -ine 'codex' -or $proc.Path -ine $target.Path -or
                    $proc.SessionId -ne $target.SessionId -or $proc.StartTime.ToUniversalTime().Ticks -ne $target.Ticks) {
                    throw 'CLI_TARGET_CHANGED'
                }
                Assert-CcSameCliTarget $target (Get-CcManagedCliTarget)
                $proc.Kill()
                return $proc.WaitForExit(5000)
            } finally { $proc.Dispose() }
        }
    } finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
}

if ($LoadFunctionsOnly) {
    return
}

# ==============================================================================
# Paths & Windows Forms UI
# ==============================================================================
if ([string]::IsNullOrWhiteSpace($ConfigPath))          { $ConfigPath          = Join-Path $PSScriptRoot 'cc-auto-switch-config.json' }
if ([string]::IsNullOrWhiteSpace($LogPath))             { $LogPath             = Join-Path $PSScriptRoot 'cc-codex-auto-switch.log' }
if ([string]::IsNullOrWhiteSpace($StatusFilePath))      { $StatusFilePath      = Join-Path $PSScriptRoot 'cc-codex-watcher.status.json' }
if ([string]::IsNullOrWhiteSpace($StopFilePath))        { $StopFilePath        = Join-Path $PSScriptRoot 'cc-codex-watcher.stop' }
if ([string]::IsNullOrWhiteSpace($LatchFilePath))       { $LatchFilePath       = Join-Path $PSScriptRoot 'cc-codex-auto-switch.latch.json' }
if ([string]::IsNullOrWhiteSpace($WatcherScriptPath))   { $WatcherScriptPath   = Join-Path $PSScriptRoot 'cc-codex-realtime-watcher.ps1' }
if ([string]::IsNullOrWhiteSpace($ScheduledRunnerPath)) { $ScheduledRunnerPath = Join-Path $PSScriptRoot 'cc-codex-scheduled-runner.ps1' }

if ([string]::IsNullOrWhiteSpace($TaskName)) { $TaskName = Resolve-DefaultCcTaskName -ScriptDir $PSScriptRoot }
Assert-CcTaskName $TaskName
$taskExe = Join-Path $PSHOME 'powershell.exe'
$taskOwner = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$actionArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -ConfigPath "{1}" -LogPath "{2}" -LatchFilePath "{3}"' -f $ScheduledRunnerPath,$ConfigPath,$LogPath,$LatchFilePath

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# Localized UI strings via pure Unicode code points (7-bit ASCII source)
$S_TITLE       = ConvertFrom-CodePoints @(0x0043,0x0043,0x0020,0x0053,0x0077,0x0069,0x0074,0x0063,0x0068,0x0020,0x81EA,0x52A8,0x5207,0x53F7,0x4E0E,0x7EED,0x63A5,0x63A7,0x5236,0x4E2D,0x5FC3)
$S_GRP_RULE    = ConvertFrom-CodePoints @(0x0031,0x002E,0x0020,0x5207,0x6362,0x9608,0x503C,0x4E0E,0x63A5,0x7EED,0x6A21,0x5F0F,0xFF08,0x4FDD,0x5B58,0x540E,0x7ACB,0x5373,0x751F,0x6548,0xFF09)
$S_LBL_THRESH  = ConvertFrom-CodePoints @(0x0035,0x5C0F,0x65F6,0x5269,0x4F59,0x989D,0x5EA6,0x9608,0x503C,0xFF08,0x0031,0x002D,0x0039,0x0039,0x0025,0xFF09)
$S_LBL_OP      = ConvertFrom-CodePoints @(0x89E6,0x53D1,0x6761,0x4EF6)
$S_OP_LE       = ConvertFrom-CodePoints @(0x003C,0x003D,0x0020,0x5C0F,0x4E8E,0x7B49,0x4E8E,0xFF08,0x542B,0x9608,0x503C,0xFF09)
$S_OP_LT       = ConvertFrom-CodePoints @(0x003C,0x0020,0x4E25,0x683C,0x5C0F,0x4E8E,0xFF08,0x4E0D,0x542B,0x9608,0x503C,0xFF09)
$S_CHK_UL = ConvertFrom-CodePoints @(0x8FBE,0x5230,0x4F7F,0x7528,0x4E0A,0x9650,0x65F6,0x590D,0x6838,0x5F53,0x524D,0x8D26,0x53F7,0x548C,0x989D,0x5EA6)
$S_LBL_MODE    = ConvertFrom-CodePoints @(0x4EFB,0x52A1,0x63A5,0x7EED,0x6A21,0x5F0F)
$S_MODE_UI = ConvertFrom-CodePoints @(0x684C,0x9762,0x7AEF,0x539F,0x751F,0x63A5,0x7EED,0xFF08,0x9700,0x9A8C,0x8BC1,0x4F1A,0x8BDD,0x0020,0x0049,0x0044,0xFF09)
$S_MODE_CLI = ConvertFrom-CodePoints @(0x540E,0x53F0,0x0020,0x0043,0x004C,0x0049,0x0020,0x63A5,0x7EED,0xFF08,0x53EA,0x8BFB,0xFF0C,0x9000,0x51FA,0x540E,0x91CD,0x542F,0x684C,0x9762,0x7AEF,0xFF09)
$S_MODE_NONE   = ConvertFrom-CodePoints @(0x4EC5,0x5207,0x53F7,0x91CD,0x542F,0xFF08,0x4E0D,0x81EA,0x52A8,0x53D1,0x9001,0x63A5,0x7EED,0xFF09)
$S_CHK_ABORT    = ConvertFrom-CodePoints @(0x540C,0x65F6,0x63A5,0x7EED,0x53EF,0x6062,0x590D,0x7684,0x5F02,0x5E38,0x4E2D,0x65AD,0x4EFB,0x52A1)
$S_CHK_RESTORE  = ConvertFrom-CodePoints @(0x7A97,0x53E3,0x6700,0x5C0F,0x5316,0x65F6,0x81EA,0x52A8,0x6062,0x590D)
$S_CHK_MULTI    = ConvertFrom-CodePoints @(0x540C,0x65F6,0x63A5,0x7EED,0x540C,0x8D26,0x53F7,0x8FD1,0x671F,0x9650,0x989D,0x4EFB,0x52A1)
$S_LBL_MAXTASKS = ConvertFrom-CodePoints @(0x6700,0x591A,0x63A5,0x7EED,0x6570,0xFF08,0x0031,0x002D,0x0035,0xFF09)
$S_LBL_COOL     = ConvertFrom-CodePoints @(0x5B9E,0x65F6,0x76D1,0x542C,0x51B7,0x5374,0xFF08,0x79D2,0xFF0C,0x0033,0x0030,0x002D,0x0033,0x0036,0x0030,0x0030,0xFF09)
$S_BTN_SAVE    = ConvertFrom-CodePoints @(0x4FDD,0x5B58,0x914D,0x7F6E)

$S_GRP_WATCH   = ConvertFrom-CodePoints @(0x0032,0x002E,0x0020,0x5B9E,0x65F6,0x79D2,0x7EA7,0x76D1,0x542C,0xFF08,0x65B9,0x6848,0x0042,0xFF0C,0x4E8B,0x4EF6,0x9A71,0x52A8,0x96F6,0x8F6E,0x8BE2,0xFF09)
$S_BTN_WSTART  = ConvertFrom-CodePoints @(0x542F,0x52A8,0x5B9E,0x65F6,0x76D1,0x542C)
$S_BTN_WSTOP   = ConvertFrom-CodePoints @(0x505C,0x6B62,0x5B9E,0x65F6,0x76D1,0x542C)

$S_GRP_SCHED   = ConvertFrom-CodePoints @(0x0033,0x002E,0x0020,0x5B9A,0x65F6,0x515C,0x5E95,0x8C03,0x5EA6,0xFF08,0x65B9,0x6848,0x0041,0xFF0C,0x4EFB,0x52A1,0x8BA1,0x5212,0xFF09)
$S_LBL_FIRST   = ConvertFrom-CodePoints @(0x9996,0x6B21,0x68C0,0x67E5,0x65E5,0x671F,0x4E0E,0x65F6,0x95F4,0xFF08,0x987B,0x665A,0x4E8E,0x73B0,0x5728,0x0031,0x0030,0x79D2,0xFF09)
$S_LBL_INTV    = ConvertFrom-CodePoints @(0x91CD,0x590D,0x95F4,0x9694,0xFF08,0x5206,0x949F,0xFF0C,0x0031,0x002D,0x0031,0x0030,0x0030,0x0038,0x0030,0xFF09)
$S_BTN_SSTART  = ConvertFrom-CodePoints @(0x542F,0x7528,0x0020,0x002F,0x0020,0x66F4,0x65B0,0x5B9A,0x65F6)
$S_BTN_SSTOP   = ConvertFrom-CodePoints @(0x505C,0x7528,0x5B9A,0x65F6)

$S_GRP_STATE   = ConvertFrom-CodePoints @(0x0034,0x002E,0x0020,0x5B89,0x5168,0x9501,0x5B58,0x4E0E,0x6700,0x8FD1,0x65E5,0x5FD7,0xFF08,0x81EA,0x52A8,0x8F6E,0x8F6C,0x0020,0x2264,0x0031,0x004D,0x0042,0xFF09)
$S_BTN_STOPCLI = ConvertFrom-CodePoints @(0x505C,0x6B62,0x6258,0x7BA1,0x0020,0x0043,0x004C,0x0049)
$S_BTN_UNLOCK  = ConvertFrom-CodePoints @(0x89E3,0x9664,0x9501,0x5B58)
$S_BTN_REFRESH = ConvertFrom-CodePoints @(0x5237,0x65B0,0x5168,0x90E8,0x72B6,0x6001)
$S_OK          = ConvertFrom-CodePoints @(0x64CD,0x4F5C,0x6210,0x529F)
$S_ERR         = ConvertFrom-CodePoints @(0x64CD,0x4F5C,0x5931,0x8D25)

$form = New-Object System.Windows.Forms.Form
$form.Text = "$S_TITLE [$TaskName]"
$form.ClientSize = New-Object System.Drawing.Size(660, 718)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

# --- Group 1: Threshold & Continuation Rules ---
$grp1 = New-Object System.Windows.Forms.GroupBox
$grp1.Text = $S_GRP_RULE
$grp1.SetBounds(16, 12, 628, 218)
$form.Controls.Add($grp1)

$lblThresh = New-Object System.Windows.Forms.Label
$lblThresh.Text = $S_LBL_THRESH
$lblThresh.SetBounds(14, 28, 210, 22)
$grp1.Controls.Add($lblThresh)

$txtThresh = New-Object System.Windows.Forms.TextBox
$txtThresh.SetBounds(228, 25, 68, 24)
$grp1.Controls.Add($txtThresh)

$lblOp = New-Object System.Windows.Forms.Label
$lblOp.Text = $S_LBL_OP
$lblOp.SetBounds(316, 28, 72, 22)
$grp1.Controls.Add($lblOp)

$cmbOp = New-Object System.Windows.Forms.ComboBox
$cmbOp.DropDownStyle = 'DropDownList'
[void]$cmbOp.Items.Add($S_OP_LE)
[void]$cmbOp.Items.Add($S_OP_LT)
$cmbOp.SetBounds(392, 25, 218, 24)
$grp1.Controls.Add($cmbOp)

$lblMode = New-Object System.Windows.Forms.Label
$lblMode.Text = $S_LBL_MODE
$lblMode.SetBounds(14, 62, 110, 22)
$grp1.Controls.Add($lblMode)

$cmbMode = New-Object System.Windows.Forms.ComboBox
$cmbMode.DropDownStyle = 'DropDownList'
[void]$cmbMode.Items.Add($S_MODE_UI)
[void]$cmbMode.Items.Add($S_MODE_CLI)
[void]$cmbMode.Items.Add($S_MODE_NONE)
$cmbMode.SetBounds(128, 59, 482, 24)
$grp1.Controls.Add($cmbMode)

$chkUl = New-Object System.Windows.Forms.CheckBox
$chkUl.Text = $S_CHK_UL
$chkUl.SetBounds(14, 94, 340, 24)
$grp1.Controls.Add($chkUl)

$chkRestore = New-Object System.Windows.Forms.CheckBox
$chkRestore.Text = $S_CHK_RESTORE
$chkRestore.SetBounds(370, 94, 240, 24)
$grp1.Controls.Add($chkRestore)

$chkAbort = New-Object System.Windows.Forms.CheckBox
$chkAbort.Text = $S_CHK_ABORT
$chkAbort.SetBounds(14, 122, 310, 24)
$grp1.Controls.Add($chkAbort)

$lblCool = New-Object System.Windows.Forms.Label
$lblCool.Text = $S_LBL_COOL
$lblCool.SetBounds(330, 125, 195, 22)
$grp1.Controls.Add($lblCool)

$txtCool = New-Object System.Windows.Forms.TextBox
$txtCool.SetBounds(530, 122, 80, 24)
$grp1.Controls.Add($txtCool)

$chkMulti = New-Object System.Windows.Forms.CheckBox
$chkMulti.Text = $S_CHK_MULTI
$chkMulti.SetBounds(14, 150, 310, 24)
$grp1.Controls.Add($chkMulti)

$lblMaxTasks = New-Object System.Windows.Forms.Label
$lblMaxTasks.Text = $S_LBL_MAXTASKS
$lblMaxTasks.SetBounds(330, 153, 195, 22)
$grp1.Controls.Add($lblMaxTasks)

$txtMaxTasks = New-Object System.Windows.Forms.TextBox
$txtMaxTasks.SetBounds(530, 150, 80, 24)
$grp1.Controls.Add($txtMaxTasks)

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = $S_BTN_SAVE
$btnSave.SetBounds(470, 180, 140, 28)
$grp1.Controls.Add($btnSave)

$lblCfgHint = New-Object System.Windows.Forms.Label
$lblCfgHint.SetBounds(14, 184, 445, 22)
$grp1.Controls.Add($lblCfgHint)

# --- Group 2: Real-Time Watcher ---
$grp2 = New-Object System.Windows.Forms.GroupBox
$grp2.Text = $S_GRP_WATCH
$grp2.SetBounds(16, 240, 628, 92)
$form.Controls.Add($grp2)

$btnWStart = New-Object System.Windows.Forms.Button
$btnWStart.Text = $S_BTN_WSTART
$btnWStart.SetBounds(14, 24, 150, 28)
$grp2.Controls.Add($btnWStart)

$btnWStop = New-Object System.Windows.Forms.Button
$btnWStop.Text = $S_BTN_WSTOP
$btnWStop.SetBounds(178, 24, 150, 28)
$grp2.Controls.Add($btnWStop)

$lblWStatus = New-Object System.Windows.Forms.Label
$lblWStatus.SetBounds(14, 60, 600, 22)
$grp2.Controls.Add($lblWStatus)

# --- Group 3: Scheduled Fallback ---
$grp3 = New-Object System.Windows.Forms.GroupBox
$grp3.Text = $S_GRP_SCHED
$grp3.SetBounds(16, 342, 628, 156)
$form.Controls.Add($grp3)

$lblFirst = New-Object System.Windows.Forms.Label
$lblFirst.Text = $S_LBL_FIRST
$lblFirst.SetBounds(14, 26, 310, 22)
$grp3.Controls.Add($lblFirst)

$dtDate = New-Object System.Windows.Forms.DateTimePicker
$dtDate.Format = 'Short'
$dtDate.SetBounds(330, 23, 145, 24)
$grp3.Controls.Add($dtDate)

$dtTime = New-Object System.Windows.Forms.DateTimePicker
$dtTime.Format = 'Custom'
$dtTime.CustomFormat = 'HH:mm:ss'
$dtTime.ShowUpDown = $true
$initWhen = (Get-Date).AddMinutes(2)
$dtDate.Value = $initWhen
$dtTime.Value = $initWhen
$dtTime.SetBounds(485, 23, 125, 24)
$grp3.Controls.Add($dtTime)

$lblIntv = New-Object System.Windows.Forms.Label
$lblIntv.Text = $S_LBL_INTV
$lblIntv.SetBounds(14, 60, 210, 22)
$grp3.Controls.Add($lblIntv)

$txtIntv = New-Object System.Windows.Forms.TextBox
$txtIntv.Text = '30'
$txtIntv.SetBounds(228, 57, 72, 24)
$grp3.Controls.Add($txtIntv)

$presets = @(
    @{ Label = '15m';  Val = '15';  X = 312 },
    @{ Label = '30m';  Val = '30';  X = 370 },
    @{ Label = '1h';   Val = '60';  X = 428 },
    @{ Label = '2h';   Val = '120'; X = 486 },
    @{ Label = '3h';   Val = '180'; X = 544 }
)
foreach ($pr in $presets) {
    $pb = New-Object System.Windows.Forms.Button
    $pb.Text = $pr.Label
    $pb.Tag  = $pr.Val
    $pb.SetBounds($pr.X, 56, 52, 26)
    $pb.Add_Click({ param($s, $e) $txtIntv.Text = [string]$s.Tag })
    $grp3.Controls.Add($pb)
}

$btnSStart = New-Object System.Windows.Forms.Button
$btnSStart.Text = $S_BTN_SSTART
$btnSStart.SetBounds(14, 92, 165, 28)
$grp3.Controls.Add($btnSStart)

$btnSStop = New-Object System.Windows.Forms.Button
$btnSStop.Text = $S_BTN_SSTOP
$btnSStop.SetBounds(192, 92, 130, 28)
$grp3.Controls.Add($btnSStop)

$lblSStatus = New-Object System.Windows.Forms.Label
$lblSStatus.SetBounds(14, 126, 600, 22)
$grp3.Controls.Add($lblSStatus)

# --- Group 4: Safety Latch & Log Tail ---
$grp4 = New-Object System.Windows.Forms.GroupBox
$grp4.Text = $S_GRP_STATE
$grp4.SetBounds(16, 508, 628, 198)
$form.Controls.Add($grp4)

$lblLatch = New-Object System.Windows.Forms.Label
$lblLatch.SetBounds(14, 26, 245, 22)
$grp4.Controls.Add($lblLatch)

$btnStopCli = New-Object System.Windows.Forms.Button
$btnStopCli.Text = $S_BTN_STOPCLI
$btnStopCli.SetBounds(264, 22, 114, 28)
$grp4.Controls.Add($btnStopCli)

$btnUnlock = New-Object System.Windows.Forms.Button
$btnUnlock.Text = $S_BTN_UNLOCK
$btnUnlock.SetBounds(384, 22, 105, 28)
$grp4.Controls.Add($btnUnlock)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = $S_BTN_REFRESH
$btnRefresh.SetBounds(498, 22, 116, 28)
$grp4.Controls.Add($btnRefresh)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 8.5)
$txtLog.SetBounds(14, 58, 600, 128)
$grp4.Controls.Add($txtLog)

# --- Helper Functions ---
function Load-UiFromConfig {
    $c = Read-CcAutoSwitchConfig -ConfigPath $ConfigPath
    $txtThresh.Text = [string]$c.QuotaThresholdPercent
    $cmbOp.SelectedIndex = if ($c.QuotaThresholdOperator -ceq 'LessThanOrEqual') { 0 } else { 1 }
    $cmbMode.SelectedIndex = switch ($c.ContinuationMode) {
        'DesktopUiResume' { 0 }
        'ExecResume'      { 1 }
        default           { 2 }
    }
    $chkUl.Checked      = [bool]$c.TriggerOnUsageLimitError
    $chkAbort.Checked   = [bool]$c.IncludeAbortedTasks
    $chkRestore.Checked = [bool]$c.RestoreWindowIfMinimized
    $chkMulti.Checked   = [bool]$c.AllowMultipleTasks
    $txtMaxTasks.Text   = [string]$c.MaxTasksToResume
    $txtCool.Text       = [string]$c.WatcherCooldownSeconds
    $txtIntv.Text       = [string]$c.ScheduleIntervalMinutes
    $lblCfgHint.Text    = "Config: $(Split-Path -Leaf $ConfigPath)"
}

function Save-ConfigFromUi {
    $thresh   = Parse-StrictIntInRange -RawValue $txtThresh.Text   -MinValue 1 -MaxValue 99    -FieldName 'QuotaThresholdPercent'
    $maxTasks = Parse-StrictIntInRange -RawValue $txtMaxTasks.Text -MinValue 1 -MaxValue 5     -FieldName 'MaxTasksToResume'
    $cool     = Parse-StrictIntInRange -RawValue $txtCool.Text     -MinValue 30 -MaxValue 3600 -FieldName 'WatcherCooldownSeconds'
    $intv     = Parse-StrictIntInRange -RawValue $txtIntv.Text     -MinValue 1 -MaxValue 10080 -FieldName 'ScheduleIntervalMinutes'
    if ($cmbOp.SelectedIndex -notin @(0,1) -or $cmbMode.SelectedIndex -notin @(0,1,2)) { throw 'INVALID_SELECTION' }
    $op = if ($cmbOp.SelectedIndex -eq 0) { 'LessThanOrEqual' } else { 'LessThan' }
    $mode   = switch ($cmbMode.SelectedIndex) {
        0 { 'DesktopUiResume' }
        1 { 'ExecResume' }
        default { 'DetectOnly' }
    }
    $cur = Read-CcAutoSwitchConfig -ConfigPath $ConfigPath
    $newCfg = [pscustomobject]@{
        SchemaVersion            = 1
        QuotaThresholdPercent    = $thresh
        QuotaThresholdOperator   = $op
        TriggerOnUsageLimitError = [bool]$chkUl.Checked
        ContinuationMode         = $mode
        AllowMultipleTasks       = [bool]$chkMulti.Checked
        MaxTasksToResume         = $maxTasks
        IncludeAbortedTasks      = [bool]$chkAbort.Checked
        RestoreWindowIfMinimized = [bool]$chkRestore.Checked
        TaskLookbackMinutes      = [int]$cur.TaskLookbackMinutes
        WatcherEnabled           = $cur.WatcherEnabled
        WatcherCooldownSeconds   = $cool
        ScheduleIntervalMinutes  = $intv
        MaxLogBytes              = [int]$cur.MaxLogBytes
    }
    return Write-CcAutoSwitchConfig -ConfigPath $ConfigPath -Config $newCfg
}

function Refresh-AllStatus {
    # Watcher status
    $ws = Get-CcWatcherRuntimeState -StatusFilePath $StatusFilePath
    $lblWStatus.Text = "Watcher: $($ws.State) | $($ws.LastNote)"
    $btnWStart.Enabled = (!$ws.IsRunning -and $ws.State -cne 'UNKNOWN')
    $btnWStop.Enabled  = $ws.IsRunning

    # Scheduled task status
    try {
        $t = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction Stop
        $i = Get-ScheduledTaskInfo -TaskPath '\' -TaskName $TaskName -ErrorAction Stop
        $nxt = if ($t.State -eq 'Disabled') { 'Disabled' } else { $i.NextRunTime.ToString('yyyy-MM-dd HH:mm:ss') }
        $intvStr = ''
        if (@($t.Triggers).Count -ge 1 -and $null -ne $t.Triggers[0].Repetition -and (-not [string]::IsNullOrWhiteSpace($t.Triggers[0].Repetition.Interval))) {
            $intvStr = ' | Interval=' + $t.Triggers[0].Repetition.Interval
        }
        $lblSStatus.Text = "Task [$TaskName]: $($t.State) | Next=$nxt$intvStr"
    } catch {
        $lblSStatus.Text = "Task [$TaskName]: status unavailable or not registered."
    }

    # Latch status
    $ls = Get-CcLatchSummary -LatchFilePath $LatchFilePath
    $lblLatch.Text = if ($ls.IsLocked) { "Latch: LOCKED ($($ls.ReasonCode))" } else { 'Latch: CLEAR (normal)' }
    $btnUnlock.Enabled = $ls.IsLocked

    # Log tail
    if (Test-Path -LiteralPath $LogPath) {
        try {
            $tail = @(Get-Content -LiteralPath $LogPath -Tail 20 -Encoding UTF8)
            $txtLog.Text = ($tail -join [Environment]::NewLine)
        } catch {
            $txtLog.Text = "Log read error: $($_.Exception.Message)"
        }
    } else {
        $txtLog.Text = '(No log entries yet)'
    }
}

# --- Event Handlers ---
$btnSave.Add_Click({
    try {
        $saved = Save-ConfigFromUi
        $opSym = if ($saved.QuotaThresholdOperator -ceq 'LessThanOrEqual') { '<=' } else { '<' }
        Write-CcRotatedLog -LogPath $LogPath -Tag 'CONFIG_SAVED' -Message ("threshold=$opSym $($saved.QuotaThresholdPercent)% mode=$($saved.ContinuationMode) multi=$($saved.AllowMultipleTasks)/$($saved.MaxTasksToResume) cooldown=$($saved.WatcherCooldownSeconds)s interval=$($saved.ScheduleIntervalMinutes)m") -MaxLogBytes $saved.MaxLogBytes
        Refresh-AllStatus
        [void][System.Windows.Forms.MessageBox]::Show("Saved: $opSym $($saved.QuotaThresholdPercent)%, mode=$($saved.ContinuationMode), multi=$($saved.AllowMultipleTasks) (max=$($saved.MaxTasksToResume)), cooldown=$($saved.WatcherCooldownSeconds)s.", $S_OK)
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, $S_ERR)
    }
})

$btnWStart.Add_Click({
    try {
        $live=Get-CcWatcherRuntimeState $StatusFilePath
        if ($live.IsRunning -or $live.State -ceq 'UNKNOWN') { throw 'WATCHER_STATE_UNCERTAIN_OR_ACTIVE' }
        [void](Save-ConfigFromUi)
        $wPid = Start-CcRealtimeWatcherHidden -WatcherScriptPath $WatcherScriptPath -ConfigPath $ConfigPath -LogPath $LogPath -StatusFilePath $StatusFilePath -StopFilePath $StopFilePath -LatchFilePath $LatchFilePath
        $deadline=[datetime]::UtcNow.AddSeconds(6)
        do {
            Start-Sleep -Milliseconds 200
            $live=Get-CcWatcherRuntimeState $StatusFilePath
            if ($live.IsRunning -and $live.Pid -eq $wPid -and $live.State -cin @('RUNNING','BUSY')) { break }
        } while ([datetime]::UtcNow -lt $deadline)
        if (!$live.IsRunning -or $live.Pid -ne $wPid -or $live.State -cnotin @('RUNNING','BUSY')) { throw 'WATCHER_START_UNVERIFIED' }
        Refresh-AllStatus
    } catch {
        Refresh-AllStatus
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, $S_ERR)
    }
})

$btnWStop.Add_Click({
    try {
        if (!(Stop-CcRealtimeWatcherGracefully -StatusFilePath $StatusFilePath -StopFilePath $StopFilePath)) { throw 'WATCHER_STOP_PENDING:No process was forced to exit.' }
        Refresh-AllStatus
    } catch {
        Refresh-AllStatus
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, $S_ERR)
    }
})

$btnSStart.Add_Click({
    try {
        $when = $dtDate.Value.Date.Add($dtTime.Value.TimeOfDay)
        if ($when -lt (Get-Date).AddSeconds(10)) {
            throw 'First check time must be at least 10 seconds in the future.'
        }
        $intervalMinutes = Parse-StrictIntInRange -RawValue $txtIntv.Text -MinValue 1 -MaxValue 10080 -FieldName 'ScheduleIntervalMinutes'
        $existing = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $existing) { Assert-CcOwnedTask $existing $TaskName $taskExe $actionArgs $taskOwner }
        [void](Save-ConfigFromUi)
        if ($null -eq $existing) {
            $action = New-ScheduledTaskAction -Execute $taskExe -Argument $actionArgs
            $tr = New-ScheduledTaskTrigger -Once -At $when -RepetitionInterval ([TimeSpan]::FromMinutes([double]$intervalMinutes))
            $tr.EndBoundary = $null
            $tr.Repetition.Duration = $null
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
            $principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
            Register-ScheduledTask -TaskPath '\' -TaskName $TaskName -Description 'CC Switch Scheme C managed v2' -Action $action -Trigger $tr -Settings $settings -Principal $principal -ErrorAction Stop | Out-Null
        } else {
            if (@($existing.Triggers).Count -ne 1 -or $null -eq $existing.Triggers[0].Repetition) {
                throw 'Scheduled task triggers do not match expected single repetition trigger; refusing to overwrite.'
            }
            $tr = $existing.Triggers[0]
            $tr.StartBoundary = $when.ToString('yyyy-MM-ddTHH:mm:ss')
            $tr.Repetition.Interval = [System.Xml.XmlConvert]::ToString([TimeSpan]::FromMinutes([double]$intervalMinutes))
            $tr.EndBoundary = $null
            $tr.Repetition.Duration = $null
            $tr.Enabled = $true
            Set-ScheduledTask -TaskPath '\' -TaskName $TaskName -Trigger $tr -ErrorAction Stop | Out-Null
            Enable-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction Stop | Out-Null
        }
        Refresh-AllStatus
    } catch {
        Refresh-AllStatus
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, $S_ERR)
    }
})

$btnSStop.Add_Click({
    try {
        $existing = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction Stop
        Assert-CcOwnedTask $existing $TaskName $taskExe $actionArgs $taskOwner
        Disable-ScheduledTask -InputObject $existing -ErrorAction Stop | Out-Null
        Refresh-AllStatus
    } catch {
        Refresh-AllStatus
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, $S_ERR)
    }
})

$btnStopCli.Add_Click({
    try {
        $found = @(Get-CcManagedCliTarget)
        if ($found.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show(
                'No verified CLI launched by this installation was found. No process was stopped. Check the original thread separately.',
                $S_TITLE,
                'OK',
                'Information'
            )
            return
        }
        if ($found.Count -ne 1) { throw 'CLI_TARGET_AMBIGUOUS' }
        $confirmed=$found[0]
        $pidList=[string]$confirmed.ProcessId+' ('+[string]$confirmed.Mode+')'
        $answer = [System.Windows.Forms.MessageBox]::Show(
            ("Force stop the last managed CLI, PID $pidList ? Unsaved work may be lost. This does not clear any safety latch or prove that a thread was unlocked."),
            $S_TITLE,
            'YesNo',
            'Warning',
            'Button2'
        )
        if ($answer -ne 'Yes') { return }
        Stop-CcBlockingCodexCliProcesses -Confirmed $confirmed
        $cfg = Read-CcAutoSwitchConfig -ConfigPath $ConfigPath
        Write-CcRotatedLog -LogPath $LogPath -Tag 'CLI_FORCE_STOPPED' -Message 'Managed child exit verified. Lease not verified.' -MaxLogBytes $cfg.MaxLogBytes
        Refresh-AllStatus
        [void][System.Windows.Forms.MessageBox]::Show(
            'Managed CLI exit verified. Check the thread lock in Desktop. No latch or receipt was cleared.',
            $S_OK,
            'OK',
            'Information'
        )
    } catch {
        Refresh-AllStatus
        [void][System.Windows.Forms.MessageBox]::Show('CLI stop was blocked or could not be verified. Check for a running pipeline or changed process.', $S_ERR)
    }
})

$btnUnlock.Add_Click({
    try {
        $answer = [System.Windows.Forms.MessageBox]::Show('Only clear after checking the account, desktop and continuation state. Continue?', $S_TITLE, 'YesNo', 'Warning', 'Button2')
        if ($answer -ne 'Yes') { return }
        Clear-CcInactiveLatch $LatchFilePath
        Write-CcRotatedLog -LogPath $LogPath -Tag 'LATCH_CLEARED' -Message 'Safety latch manually cleared from Control Center.'
        Refresh-AllStatus
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, $S_ERR)
    }
})

$btnRefresh.Add_Click({ Refresh-AllStatus })

function Update-CcMultiControls {
    $chkMulti.Enabled=($cmbMode.SelectedIndex -eq 0)
    $txtMaxTasks.Enabled=($chkMulti.Enabled -and $chkMulti.Checked)
}
$cmbMode.Add_SelectedIndexChanged({ Update-CcMultiControls })
$chkMulti.Add_CheckedChanged({ Update-CcMultiControls })
Load-UiFromConfig
Update-CcMultiControls
Refresh-AllStatus
$healthTimer=New-Object System.Windows.Forms.Timer
$healthTimer.Interval=15000
$healthTimer.Add_Tick({
    $ws=Get-CcWatcherRuntimeState $StatusFilePath
    $lblWStatus.Text="Watcher: $($ws.State) | $($ws.LastNote)"
    $btnWStart.Enabled=(!$ws.IsRunning -and $ws.State -cne 'UNKNOWN')
    $btnWStop.Enabled=$ws.IsRunning
})
try { $healthTimer.Start(); [void]$form.ShowDialog() }
finally { $healthTimer.Stop(); $healthTimer.Dispose() }
