# Shared configuration, strict input validation, and bounded non-secret log rotation
# for Scheme C (Real-Time Watcher + Scheduled Fallback + Unified Control Center).
# Pure 7-bit ASCII source (Windows PowerShell 5.1 compatible).

# Pure function library (safe to dot-source without shadowing caller parameters).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-DefaultCcAutoSwitchConfig {
    return [pscustomobject]@{
        SchemaVersion            = 1
        QuotaThresholdPercent    = 10
        QuotaThresholdOperator   = 'LessThanOrEqual'
        TriggerOnUsageLimitError = $true
        ContinuationMode         = 'DesktopUiResume'
        AllowMultipleTasks       = $false
        MaxTasksToResume         = 3
        IncludeAbortedTasks      = $false
        RestoreWindowIfMinimized = $true
        TaskLookbackMinutes      = 60
        WatcherEnabled           = $true
        WatcherCooldownSeconds   = 180
        ScheduleIntervalMinutes  = 30
        MaxLogBytes              = 1048576
        UpdatedAtUtc             = ''
    }
}

function Parse-StrictIntInRange {
    param(
        [AllowNull()][string]$RawValue,
        [Parameter(Mandatory = $true)][int]$MinValue,
        [Parameter(Mandatory = $true)][int]$MaxValue,
        [Parameter(Mandatory = $true)][string]$FieldName
    )
    if ([string]::IsNullOrWhiteSpace($RawValue)) {
        throw "VALIDATION_ERROR:$FieldName cannot be empty (allowed range: $MinValue..$MaxValue)."
    }
    $trimmed = $RawValue.Trim()
    if ($trimmed -notmatch '^\d+$') {
        throw "VALIDATION_ERROR:$FieldName must be a whole integer (allowed range: $MinValue..$MaxValue, got: '$trimmed')."
    }
    $parsed = 0
    $ok = [int]::TryParse(
        $trimmed,
        [System.Globalization.NumberStyles]::Integer,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [ref]$parsed
    )
    if (-not $ok -or $parsed -lt $MinValue -or $parsed -gt $MaxValue) {
        throw "VALIDATION_ERROR:$FieldName is out of range ($MinValue..$MaxValue, got: '$trimmed')."
    }
    return $parsed
}

function Test-AndNormalizeCcAutoSwitchConfig {
    param(
        [Parameter(Mandatory = $true)]$RawConfig
    )

    $def = Get-DefaultCcAutoSwitchConfig
    if ($RawConfig -isnot [pscustomobject] -and $RawConfig -isnot [Collections.IDictionary]) { throw 'VALIDATION_ERROR:Expected a config object.' }
    function Get-CfgProp {
        param($Obj, [string]$Name, $Fallback)
        if ($null -eq $Obj) { return $Fallback }
        if ($Obj -is [System.Collections.IDictionary]) {
            if ($Obj.Contains($Name) -and $null -ne $Obj[$Name]) { return $Obj[$Name] }
            return $Fallback
        }
        if ($Obj.PSObject.Properties[$Name] -and $null -ne $Obj.PSObject.Properties[$Name].Value) {
            return $Obj.PSObject.Properties[$Name].Value
        }
        return $Fallback
    }
    function Read-CcBoolean($Name, $Default) {
        $v = Get-CfgProp $RawConfig $Name $Default
        if ($v -isnot [bool]) { throw "VALIDATION_ERROR:Expected boolean for $Name." }
        return $v
    }
    $known = @($def.PSObject.Properties.Name)
    $names = if ($RawConfig -is [Collections.IDictionary]) { $RawConfig.Keys } else { $RawConfig.PSObject.Properties.Name }
    foreach ($n in $names) {
        if ($n -cin @('QuotaThresholdPercent','WatcherCooldownSeconds','ScheduleIntervalMinutes','MaxLogBytes','TaskLookbackMinutes','MaxTasksToResume','SchemaVersion') -and
            $RawConfig.$n -isnot [int] -and $RawConfig.$n -isnot [long] -and $RawConfig.$n -isnot [string]) { throw 'VALIDATION_ERROR:Invalid integer type.' }
        if ($n -cnotin $known -or $null -eq $RawConfig.$n -or $RawConfig.$n -is [array]) { throw 'VALIDATION_ERROR:Unexpected config key, array or null.' }
    }
    if ((Get-CfgProp $RawConfig 'SchemaVersion' 1) -cne 1) { throw 'VALIDATION_ERROR:Unsupported config version.' }

    $rawThresh = Get-CfgProp $RawConfig 'QuotaThresholdPercent' $def.QuotaThresholdPercent
    $thresh = Parse-StrictIntInRange -RawValue ([string]$rawThresh) -MinValue 1 -MaxValue 99 -FieldName 'QuotaThresholdPercent'

    $op = ([string](Get-CfgProp $RawConfig 'QuotaThresholdOperator' $def.QuotaThresholdOperator)).Trim()
    if ($op -cnotin @('LessThan', 'LessThanOrEqual')) {
        throw "VALIDATION_ERROR:QuotaThresholdOperator must be LessThan or LessThanOrEqual (got: '$op')."
    }

    $cm = ([string](Get-CfgProp $RawConfig 'ContinuationMode' $def.ContinuationMode)).Trim()
    if ($cm -cnotin @('DesktopUiResume', 'ExecResume', 'DetectOnly')) {
        throw "VALIDATION_ERROR:ContinuationMode must be DesktopUiResume, ExecResume, or DetectOnly (got: '$cm')."
    }

    $rawCool = Get-CfgProp $RawConfig 'WatcherCooldownSeconds' $def.WatcherCooldownSeconds
    $cool = Parse-StrictIntInRange -RawValue ([string]$rawCool) -MinValue 30 -MaxValue 3600 -FieldName 'WatcherCooldownSeconds'

    $rawIntv = Get-CfgProp $RawConfig 'ScheduleIntervalMinutes' $def.ScheduleIntervalMinutes
    $intv = Parse-StrictIntInRange -RawValue ([string]$rawIntv) -MinValue 1 -MaxValue 10080 -FieldName 'ScheduleIntervalMinutes'

    $rawLook = Get-CfgProp $RawConfig 'TaskLookbackMinutes' $def.TaskLookbackMinutes
    $look = Parse-StrictIntInRange -RawValue ([string]$rawLook) -MinValue 5 -MaxValue 1440 -FieldName 'TaskLookbackMinutes'

    $rawMaxLog = Get-CfgProp $RawConfig 'MaxLogBytes' $def.MaxLogBytes
    $maxLog = Parse-StrictIntInRange -RawValue ([string]$rawMaxLog) -MinValue 65536 -MaxValue 1048576 -FieldName 'MaxLogBytes'

    $rawMaxTasks = Get-CfgProp $RawConfig 'MaxTasksToResume' $def.MaxTasksToResume
    if ((Read-CcBoolean 'AllowMultipleTasks' $false) -and $names -cnotcontains 'MaxTasksToResume') {
        throw 'VALIDATION_ERROR:Multiple tasks require an explicit maximum.'
    }
    $maxTasks = Parse-StrictIntInRange -RawValue ([string]$rawMaxTasks) -MinValue 1 -MaxValue 5 -FieldName 'MaxTasksToResume'

    return [pscustomobject]@{
        SchemaVersion            = 1
        QuotaThresholdPercent    = $thresh
        QuotaThresholdOperator   = $op
        TriggerOnUsageLimitError = Read-CcBoolean 'TriggerOnUsageLimitError' $def.TriggerOnUsageLimitError
        ContinuationMode         = $cm
        AllowMultipleTasks       = Read-CcBoolean 'AllowMultipleTasks' $def.AllowMultipleTasks
        MaxTasksToResume         = $maxTasks
        IncludeAbortedTasks = Read-CcBoolean 'IncludeAbortedTasks' $def.IncludeAbortedTasks
        RestoreWindowIfMinimized = Read-CcBoolean 'RestoreWindowIfMinimized' $def.RestoreWindowIfMinimized
        TaskLookbackMinutes      = $look
        WatcherEnabled = Read-CcBoolean 'WatcherEnabled' $def.WatcherEnabled
        WatcherCooldownSeconds   = $cool
        ScheduleIntervalMinutes  = $intv
        MaxLogBytes              = $maxLog
        UpdatedAtUtc             = ([string](Get-CfgProp $RawConfig 'UpdatedAtUtc' ''))
    }
}

function Read-CcAutoSwitchConfig {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [switch]$RequireExisting
    )
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        if ($RequireExisting) { throw 'CONFIG_MISSING' }
        return Get-DefaultCcAutoSwitchConfig
    }
    $rawText = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        throw 'CONFIG_EMPTY'
    }
    if (!$rawText.TrimStart().StartsWith('{')) { throw 'CONFIG_INVALID' }
    try { $obj = $rawText | ConvertFrom-Json } catch { throw 'CONFIG_INVALID' }
    if ($RequireExisting) {
        foreach ($key in (Get-DefaultCcAutoSwitchConfig).PSObject.Properties.Name) {
            if ($key -cin @('AllowMultipleTasks', 'MaxTasksToResume')) { continue }
            if (!$obj.PSObject.Properties[$key]) { throw 'CONFIG_INCOMPLETE' }
        }
    }
    return Test-AndNormalizeCcAutoSwitchConfig -RawConfig $obj
}

function Write-CcAutoSwitchConfig {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)]$Config
    )
    $norm = Test-AndNormalizeCcAutoSwitchConfig -RawConfig $Config
    $norm.UpdatedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
    $dir = Split-Path -Parent $ConfigPath
    if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not (Test-Path -LiteralPath $dir))) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    Write-CcAtomicText $ConfigPath ($norm | ConvertTo-Json -Depth 4)
    return $norm
}

function Write-CcRotatedLog {
    param(
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string]$Tag,
        [Parameter(Mandatory = $true)][string]$Message,
        [int]$MaxLogBytes = 1048576
    )

    if ($MaxLogBytes -lt 4096 -or $MaxLogBytes -gt 1048576) { throw 'INVALID_LOG_CAP' }
    if ($Tag -cnotmatch '^[A-Z0-9_]{1,64}$') { throw 'INVALID_LOG_TAG' }
    $dir = Split-Path -Parent $LogPath
    if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not (Test-Path -LiteralPath $dir))) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }

    # Sanitize: strip newlines and never allow email-like strings into logs
    $safeMsg = ($Message -replace '[\r\n]+', ' ').Trim()
    if ($safeMsg -match '[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}') {
        $safeMsg = [regex]::Replace($safeMsg, '[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}', '[REDACTED_ACCOUNT]')
    }

    if ($safeMsg.Length -gt 1024) { $safeMsg = $safeMsg.Substring(0,1024) }
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "$ts [$Tag] $safeMsg" + [Environment]::NewLine
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $mtx = New-Object System.Threading.Mutex($false, (Get-CcLogMutexName $LogPath))
    $got = $false
    try {
        try { $got = $mtx.WaitOne(2000) } catch [System.Threading.AbandonedMutexException] { $got = $true }
        if (!$got) { throw 'LOG_LOCK_TIMEOUT' }
        $bytes = $utf8NoBom.GetByteCount($line)
        $fi = Get-Item -LiteralPath $LogPath -ErrorAction SilentlyContinue
        if ($null -ne $fi -and ($fi.Length + $bytes) -gt $MaxLogBytes) {
            $keep = [int](($MaxLogBytes - $bytes) / 2)
            $fs = [IO.File]::Open($LogPath,'Open','Read','ReadWrite')
            try {
                [void]$fs.Seek([Math]::Max(0L, $fs.Length - $keep), 'Begin')
                $reader = [IO.StreamReader]::new($fs,$utf8NoBom)
                [void]$reader.ReadLine()
                $tail = $reader.ReadToEnd()
            } finally { $fs.Dispose() }
            Write-CcAtomicText $LogPath ($tail + $line)
        } else {
            [IO.File]::AppendAllText($LogPath,$line,$utf8NoBom)
        }
    } finally {
        if ($got) { try { $mtx.ReleaseMutex() } catch {} }
        $mtx.Dispose()
    }
}

function Write-CcAtomicText([string]$Path,[string]$Text) {
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp,$Text,[Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp,$Path,[NullString]::Value) }
        else { [IO.File]::Move($tmp,$Path) }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

# One recovery slot for the latest child we launched. No prompts, paths, or raw thread IDs.
# This is an additional ownership check, never a substitute for the live process handle.
function Get-CcCliOwnerKey([int]$Id,[long]$Ticks,[int]$Session,[string]$Mode,[string]$Thread) {
    if ($Id -le 0 -or $Ticks -le 0 -or $Session -lt 0 -or
        $Mode -cnotin @('EXEC_RESUME','INTERACTIVE_RESUME') -or
        $Thread -notmatch '^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z' -or [guid]$Thread -eq [guid]::Empty) {
        throw 'INVALID_CLI_IDENTITY'
    }
    $sha=[Security.Cryptography.SHA256]::Create()
    try {
        $data="$Id|$Ticks|$Session|$Mode|" + $Thread.ToLowerInvariant()
        return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($data))).Replace('-','')
    } finally { $sha.Dispose() }
}

function Save-CcCliOwner($Process,[string]$Thread,[string]$Mode,[string]$Path) {
    # Failure to record a child disables manual recovery for it, never retries launch.
    try {
        if ($Process.HasExited -or $Process.ProcessName -ine 'codex') { return }
        $id=[int]$Process.Id
        $created=$Process.StartTime.ToUniversalTime().Ticks
        $session=[int]$Process.SessionId
        $key=Get-CcCliOwnerKey $id $created $session $Mode $Thread
        Write-CcAtomicText $Path ("$id|$created|$session|$Mode|$key")
    } catch { return }
}

function Read-CcCliOwner([string]$Path) {
    if (![IO.File]::Exists($Path)) { return $null }
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Length -gt 160 -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'INVALID_CLI_MARKER' }
    $s=[IO.File]::ReadAllText($Path)
    if ($s -cnotmatch '^([1-9][0-9]{0,9})\|([1-9][0-9]{0,18})\|([0-9]{1,10})\|(EXEC_RESUME|INTERACTIVE_RESUME)\|([A-F0-9]{64})\z') {
        throw 'INVALID_CLI_MARKER'
    }
    return [pscustomobject]@{ProcessId=[int]$Matches[1]; Ticks=[long]$Matches[2]; SessionId=[int]$Matches[3]; Mode=$Matches[4]; Key=$Matches[5]}
}

function Get-CcMutexName([string]$Purpose) {
    return 'Global\CcSwitch_C_' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value + '_' + $Purpose
}

function Get-CcLogMutexName([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $canonical = [IO.Path]::GetFullPath($Path).ToUpperInvariant()
        $digest = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($canonical))).Replace('-','')
        return Get-CcMutexName ('Log_' + $digest)
    } finally { $sha.Dispose() }
}

function Get-CcLimitEventKey([string]$ThreadId,[string]$TurnId,[datetime]$EventUtc) {
    if (!$ThreadId -or !$TurnId) { return '' }
    $inputKey = $ThreadId + '|' + $TurnId + '|' + $EventUtc.ToUniversalTime().Ticks
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($inputKey))).Replace('-','') }
    finally { $sha.Dispose() }
}

function Enter-CcSwitchMutex {
    $m = [Threading.Mutex]::new($false,(Get-CcMutexName 'Pipeline'))
    try {
        try { $got = $m.WaitOne(0) } catch [Threading.AbandonedMutexException] { $got = $true }
        if (!$got) { throw 'CONCURRENT_RUN_BLOCKED' }
        return $m
    } catch { $m.Dispose(); throw }
}

function Clear-CcInactiveLatch([string]$Path) {
    $m = Enter-CcSwitchMutex
    try {
        if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
    } finally { $m.ReleaseMutex(); $m.Dispose() }
}

function Get-CcAutoContinuationArguments($Config) {
    if ($Config.ContinuationMode -ceq 'DetectOnly') { return }
    if ($Config.ContinuationMode -cnotin @('DesktopUiResume','ExecResume')) { throw 'INVALID_CONTINUATION_MODE' }
    '-AutoContinueTasks'
    '-ContinuationMode'
    [string]$Config.ContinuationMode
    if ($Config.ContinuationMode -ceq 'DesktopUiResume' -and $Config.AllowMultipleTasks -is [bool] -and $Config.AllowMultipleTasks) {
        $max=Parse-StrictIntInRange ([string]$Config.MaxTasksToResume) 1 5 'MaxTasksToResume'
        '-AllowMultipleTasks'
        '-MaxTasksToResume'
        [string]$max
    } else {
        '-MultiTaskPolicy'
        'Block'
    }
}

function Get-CcPipelineSummary($Lines) {
    $safe = foreach ($s in @($Lines)) {
        if ([string]$s -cmatch '^\s*(Status|ReasonCode|ContinuationStatus)\s*:\s*([A-Z0-9_]{1,90})\s*$' -or
            [string]$s -cmatch '^\s*(DetectedUnfinishedTaskCount|ResumedTaskCount|ExternalTaskCount|SkippedTaskCount|UnverifiedTaskCount)\s*:\s*([0-9]{1,6})\s*$') {
            $Matches[1] + '=' + $Matches[2]
        }
    }
    return ($safe -join ' ')
}
