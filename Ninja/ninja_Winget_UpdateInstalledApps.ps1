<#
.SYNOPSIS
    Installs or updates apps via winget as SYSTEM (NinjaOne), with retries, timeouts,
    exclusions, logging and a per-app summary.

.DESCRIPTION
    Resolves a working winget for SYSTEM (newest version, native arch, verified before use).
    Modes: Install (default), Update (listed apps), or -UpdateAll (lists available updates,
    then updates each package individually, skipping -ExcludeIds).
    Per app: install-state check, timed attempts with process-tree kill, retries that fail
    fast on non-retryable winget codes, machine scope with default-scope fallback, reboot
    detection. Logs to %ProgramData%\WingetInstall\Logs (SYSTEM/Admins only, 30-day
    retention). Optionally writes a status line and an HTML table to Ninja custom fields.

.PARAMETER AppIDs
    Package IDs (array or comma/space separated). Falls back to the AppIDs variable.
.PARAMETER Mode
    Install (default) or Update. Update skips apps that are not installed.
.PARAMETER UpdateAll
    Update every package with an available update. If the list can't be parsed and no
    exclusions are active, falls back to one "winget upgrade --all" run.
.PARAMETER ExcludeIds
    IDs skipped by -UpdateAll. Default: Synology.ActiveBackupForBusinessAgent,
    Synology.DriveClient, SonicWall.NetExtender. "none" = no exclusions. While any
    exclusion is active the unfiltered --all fallback is blocked.
.PARAMETER IncludeUnknown
    Pass --include-unknown (packages with an unknown installed version).
.PARAMETER UserFallback
    Off (default), Auto or Always. Re-runs winget as the logged-on user for per-user
    installs. Runs with limited rights; machine-scope installers may fail or show UAC.
.PARAMETER Scope
    Machine (default), User or Default.
.PARAMETER NoScopeFallback
    Don't fall back to default scope when no machine-scope installer exists.
.PARAMETER Force
    Pass --force to winget.
.PARAMETER Source
    winget (default) or msstore. '' = all configured sources.
.PARAMETER MaxRetries
    Attempts per app (default 3).
.PARAMETER RetryDelaySeconds
    Delay between attempts (default 10; at least 60 after MSI 1618).
.PARAMETER InstallTimeoutMinutes
    Timeout per install/update attempt (default 10).
.PARAMETER CheckTimeoutMinutes
    Timeout per "is it installed" check (default 2).
.PARAMETER UpdateAllTimeoutMinutes
    Timeout for the single --all fallback run (default 60).
.PARAMETER TotalTimeoutMinutes
    Overall deadline (0 = none). Set a few minutes under the Ninja script timeout.
.PARAMETER LogDirectory
    Log location (default %ProgramData%\WingetInstall\Logs).
.PARAMETER LogRetentionDays
    Delete logs older than this (default 30; 0 = keep).
.PARAMETER RebootExitCode
    Exit 3010 instead of 0 when a reboot is pending.
.PARAMETER NinjaCustomField
    Ninja Text field name for a one-line status.
.PARAMETER NinjaHtmlField
    Ninja WYSIWYG field name for the HTML results table.

.EXAMPLE
    -UpdateAll -TotalTimeoutMinutes 50
.EXAMPLE
    -AppIDs "Git.Git,VideoLAN.VLC" -TotalTimeoutMinutes 40
.EXAMPLE
    -UpdateAll -ExcludeIds "Synology.DriveClient,Zoom.Zoom" -NinjaHtmlField wingetResults

.NOTES
    Author          : Chad Markley
    Original Author : Not listed in the source script
    Last Edit       : 12-07-2026
    GitHub          : MSP-Scripts/ninja/ninja_Winget_UpdateInstalledApps.ps1
    Environment     : NinjaOne RMM (SYSTEM context), Windows PowerShell 5.1 or PowerShell 7
    Requires        : winget / App Installer already present, Administrator / SYSTEM
    Version         : 1.1
    Exit Codes      : 0 success, 1 failed, 2 partial, 3010 reboot pending (-RebootExitCode)
    Ninja Note      : Run as System, 64-bit PowerShell. Parameters go in Preset Parameter.
                      Optional script variables (calculated name must match; explicit
                      parameters win): AppIDs (Text), WingetMode (Dropdown: Install|Update),
                      WingetUpdateAll (Checkbox), WingetIncludeUnknown (Checkbox),
                      WingetExcludeIds (Text; blank = defaults, "none" = no exclusions),
                      WingetUserFallback (Dropdown: Auto|Always|Off), WingetScope
                      (Dropdown: Machine|User|Default), WingetNoScopeFallback (Checkbox),
                      WingetForce (Checkbox), WingetRebootExitCode (Checkbox),
                      WingetTotalTimeoutMinutes (Integer), WingetCustomField (Text),
                      WingetHtmlField (Text).

.CHANGELOG
    1.0 - 11-10-2026 - Forked into MSP-Scripts; added -ExcludeIds / WingetExcludeIds (default Synology ABB, Synology Drive, SonicWall NetExtender); blocked unfiltered --all fallback while exclusions are active; defaults changed to -Source winget and -UserFallback Off
    1.1 - 12-07-2026 - Fixed update-list parsing when app names contain wide (CJK) characters; table columns are now measured by display width instead of character count; renamed from winget_install_apps.ps1 to ninja_Winget_UpdateInstalledApps.ps1

.LINK
    https://github.com/chadmark/MSP-Scripts
#>
#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [Alias('AppID', 'Id')]
    [string[]]$AppIDs,

    [ValidateSet('Install', 'Update')]
    [string]$Mode = 'Install',

    [switch]$UpdateAll,

    [switch]$IncludeUnknown,

    [string[]]$ExcludeIds = @('Synology.ActiveBackupForBusinessAgent', 'Synology.DriveClient', 'SonicWall.NetExtender'),

    [ValidateRange(1, 480)]
    [int]$UpdateAllTimeoutMinutes = 60,

    [ValidateSet('Auto', 'Always', 'Off')]
    [string]$UserFallback = 'Off',

    [ValidateSet('Machine', 'User', 'Default')]
    [string]$Scope = 'Machine',

    [switch]$NoScopeFallback,

    [switch]$Force,

    [ValidateSet('', 'winget', 'msstore')]
    [string]$Source = 'winget',

    [ValidateRange(1, 10)]
    [int]$MaxRetries = 3,

    [ValidateRange(0, 600)]
    [int]$RetryDelaySeconds = 10,

    [ValidateRange(1, 240)]
    [int]$InstallTimeoutMinutes = 10,

    [ValidateRange(1, 60)]
    [int]$CheckTimeoutMinutes = 2,

    [ValidateRange(0, 1440)]
    [int]$TotalTimeoutMinutes = 0,

    [string]$LogDirectory = (Join-Path $env:ProgramData 'WingetInstall\Logs'),

    [ValidateRange(0, 3650)]
    [int]$LogRetentionDays = 30,

    [switch]$RebootExitCode,

    [string]$NinjaCustomField,

    [string]$NinjaHtmlField
)

Set-StrictMode -Version 2.0
$ProgressPreference = 'SilentlyContinue'

# Remember which parameters were passed explicitly (they win over NinjaOne script variables).
$Script:ExplicitParams = @($PSBoundParameters.Keys)

#=============================================================================#
#                               Global state                                  #
#=============================================================================#

$Script:LogFile   = $null
$Script:Fatal     = $false
$Script:UserFallbackActive = $false
$Script:Deadline  = $null
$Script:StartTime = Get-Date

# Per-app results. Always enumerate this with foreach and plain counters: wrapping the list in
# @(...) (for example @($Script:Summary.Apps)) threw "Argument types do not match" on
# Windows PowerShell 5.1 and silently broke the final summary.
$Script:AppResults = New-Object System.Collections.Generic.List[object]

$Script:Summary = [ordered]@{
    ComputerName    = $env:COMPUTERNAME
    RunAs           = $null
    PSVersion       = $PSVersionTable.PSVersion.ToString()
    Mode            = $Mode
    Scope           = $Scope
    ExcludeIds      = $null
    WingetPath      = $null
    WingetVersion   = $null
    WingetResolver  = 'NotStarted'
    Logging         = 'NotStarted'
    RebootRequired  = $false
    Apps            = $null
    OverallResult   = 'NotStarted'
    DurationSeconds = 0
    LogFile         = $null
}

#=============================================================================#
#                       winget exit code knowledge                            #
#=============================================================================#

# winget returns HRESULTs. Hex strings are converted to signed Int32 so they can
# be compared with Process.ExitCode.
function ConvertFrom-HResultHex {
    param([Parameter(Mandatory)][string]$Hex)
    return [Convert]::ToInt32($Hex, 16)
}

$Script:WingetCodeText = @{
    '8A150008' = 'Download failed'
    '8A150010' = 'No applicable installer for this system or scope'
    '8A150011' = 'Installer hash mismatch'
    '8A150014' = 'No package found matching the ID'
    '8A150016' = 'Multiple packages matched the ID'
    '8A150019' = 'Command requires administrator rights'
    '8A15002B' = 'No applicable upgrade (already up to date)'
    '8A15002C' = 'One or more packages failed to update'
    '8A15002D' = 'Installer security check failed'
    '8A150101' = 'Package is in use (close the application and retry)'
    '8A150102' = 'Another installation is in progress'
    '8A150103' = 'Installer file is in use'
    '8A150105' = 'Disk full'
    '8A150107' = 'No network connectivity'
    '8A150109' = 'Reboot required to finish installation'
    '8A15010A' = 'Reboot required to install'
    '8A15010B' = 'Reboot initiated by installer'
    '8A15010C' = 'Cancelled by user'
    '8A15010D' = 'Already installed'
    '8A15010F' = 'Blocked by policy'
    '8A150111' = 'Application is running (close it and retry)'
}

$Script:NotFoundCode              = ConvertFrom-HResultHex '8A150014'
$Script:NoApplicableInstallerCode = ConvertFrom-HResultHex '8A150010'
$Script:RebootCodes           = @(3010, 1641) + @('8A150109', '8A15010A', '8A15010B' | ForEach-Object { ConvertFrom-HResultHex $_ })
$Script:AlreadyInstalledCodes = @('8A15010D', '8A15002B' | ForEach-Object { ConvertFrom-HResultHex $_ })
$Script:NonRetryableCodes     = @('8A150014', '8A150016', '8A150019', '8A15002D', '8A150101', '8A15010C', '8A15010F', '8A150105', '8A150111' | ForEach-Object { ConvertFrom-HResultHex $_ })

# Failures that running as another user cannot fix (policy, disk, app running, timeouts, ...).
$Script:NoUserFallbackCodes = @(-2) + @('8A15010F', '8A150105', '8A15002D', '8A15010C', '8A150101', '8A150111', '8A150016' | ForEach-Object { ConvertFrom-HResultHex $_ })

function Test-UserFallbackEligible {
    param([int]$ExitCode)
    return -not ($Script:NoUserFallbackCodes -contains $ExitCode)
}

function Get-ExitCodeText {
    param([int]$Code)
    if     ($Code -eq 0)    { return 'Success' }
    elseif ($Code -eq 3010) { return 'Success, reboot required' }
    elseif ($Code -eq 1641) { return 'Success, reboot initiated' }
    elseif ($Code -eq 1618) { return 'Another installation is already in progress' }
    elseif ($Code -eq 1603) { return 'Fatal error during installation' }
    elseif ($Code -eq -1)   { return 'Process failed to start' }
    elseif ($Code -eq -2)   { return 'Timed out' }
    $hex = '{0:X8}' -f $Code
    if ($Script:WingetCodeText.ContainsKey($hex)) { return $Script:WingetCodeText[$hex] }
    return ''
}

function Format-ExitCode {
    param([int]$Code)
    $text = Get-ExitCodeText -Code $Code
    $hex  = '0x{0:X8}' -f $Code
    if ($text) { return "$Code ($hex, $text)" }
    return "$Code ($hex)"
}

function Get-InstallOutcome {
    param([int]$ExitCode)

    $reboot  = $Script:RebootCodes -contains $ExitCode
    $already = $Script:AlreadyInstalledCodes -contains $ExitCode
    $noInst  = ($ExitCode -eq $Script:NoApplicableInstallerCode)
    $ok      = ($ExitCode -eq 0) -or $reboot -or $already
    $retry   = -not ($ok -or $noInst -or ($Script:NonRetryableCodes -contains $ExitCode))

    return [pscustomobject]@{
        Success               = $ok
        RebootRequired        = $reboot
        AlreadyInstalled      = $already
        NoApplicableInstaller = $noInst
        Retryable             = $retry
    }
}

#=============================================================================#
#                                  Logging                                    #
#=============================================================================#

function Write-ToLogFile {
    param([string]$Text)
    if (-not $Script:LogFile) { return }
    try { Add-Content -LiteralPath $Script:LogFile -Value $Text -Encoding UTF8 -ErrorAction Stop } catch { }
}

function Write-Log {
    param(
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [Parameter(Mandatory)][string]$Message
    )
    $line = '{0} [{1,-5}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
    Write-ToLogFile $line
}

function Test-IsElevated {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        if ($identity.IsSystem) { return $true }
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Set-LogDirectoryAcl {
    param([Parameter(Mandatory)][string]$Path)
    try {
        $acl = Get-Acl -LiteralPath $Path
        $acl.SetAccessRuleProtection($true, $false)   # break inheritance, drop inherited rules
        foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {   # SYSTEM, Administrators
            $sid  = New-Object System.Security.Principal.SecurityIdentifier($sidText)
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
        }
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    } catch {
        Write-Log WARN "Could not restrict permissions on ${Path}: $($_.Exception.Message)"
    }
}

function Initialize-Logging {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [int]$RetentionDays
    )

    $candidates = @($Directory)
    if ($env:TEMP) { $candidates += (Join-Path $env:TEMP 'WingetInstall\Logs') }

    foreach ($dir in $candidates) {
        try {
            $isNew = -not (Test-Path -LiteralPath $dir)
            if ($isNew) {
                New-Item -Path $dir -ItemType Directory -Force -ErrorAction Stop | Out-Null
                if (Test-IsElevated) { Set-LogDirectoryAcl -Path $dir }
            }

            $file = Join-Path $dir ('InstallLog_{0}_{1}.txt' -f (Get-Date -Format 'yyyyMMdd_HHmmss'), $PID)
            Set-Content -LiteralPath $file -Value ('Winget Installation Log - {0}' -f (Get-Date)) -Encoding UTF8 -ErrorAction Stop

            $Script:LogFile = $file
            $Script:Summary.LogFile = $file
            if ($dir -eq $Directory) { $Script:Summary.Logging = 'Success' } else { $Script:Summary.Logging = 'Fallback' }

            if ($RetentionDays -gt 0) {
                $cutoff = (Get-Date).AddDays(-$RetentionDays)
                Get-ChildItem -LiteralPath $dir -Filter 'InstallLog_*.txt' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.LastWriteTime -lt $cutoff } |
                    ForEach-Object { try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop } catch { } }
            }
            return
        } catch {
            Write-Host ("WARNING: cannot use log directory {0}: {1}" -f $dir, $_.Exception.Message) -ForegroundColor Yellow
        }
    }

    # Logging problems are not fatal for an install job: continue console-only.
    $Script:Summary.Logging = 'Failed'
    Write-Host 'WARNING: file logging is unavailable; continuing with console output only.' -ForegroundColor Yellow
}

#=============================================================================#
#                         Summary / argument helpers                          #
#=============================================================================#

function Add-AppSummary {
    param(
        [string]$Id,
        [string]$Result,
        [int]$ExitCode,
        [bool]$RebootRequired,
        [string]$Message,
        [double]$DurationSeconds = 0,
        [string]$Context = 'System'
    )

    $Script:AppResults.Add([pscustomobject]@{
        Id              = $Id
        Result          = $Result
        ExitCode        = $ExitCode
        RebootRequired  = $RebootRequired
        DurationSeconds = [math]::Round($DurationSeconds, 1)
        Context         = $Context
        Message         = $Message
    })
    if ($RebootRequired) { $Script:Summary.RebootRequired = $true }
}

function ConvertTo-AppIdList {
    param([string[]]$Raw)

    $list = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($Raw)) {
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        foreach ($part in ($item -split '[,;\s]+')) {
            $token = $part.Trim().Trim('"').Trim("'")
            if ($token -and -not ($list -contains $token)) { $list.Add($token) }
        }
    }
    return $list
}

function ConvertTo-QuotedArg {
    param([string]$Arg)
    if ([string]::IsNullOrEmpty($Arg)) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

#=============================================================================#
#                 NinjaOne script variables (environment variables)           #
#=============================================================================#

function Get-EnvText {
    param([Parameter(Mandatory)][string]$Name)
    $value = [Environment]::GetEnvironmentVariable($Name)
    if ($null -eq $value) { return '' }
    return $value.Trim()
}

function Test-EnvTrue {
    # NinjaOne sends checkboxes as the strings 'true' / 'false'.
    param([Parameter(Mandatory)][string]$Name)
    return ((Get-EnvText -Name $Name) -match '^(true|1|yes)$')
}

function Set-ParametersFromEnvironment {
    # Parameters passed explicitly on the command line always win; NinjaOne script
    # variables only fill in what was not passed.
    $explicit = $Script:ExplicitParams

    if ($explicit -notcontains 'Scope') {
        $value = Get-EnvText -Name 'WingetScope'
        if ($value) {
            $canonical = @('Machine', 'User', 'Default') | Where-Object { $_ -eq $value } | Select-Object -First 1
            if ($canonical) { $Script:Scope = $canonical }
            else { Write-Log WARN "Ignoring invalid WingetScope value '$value' (expected Machine, User or Default)." }
        }
    }

    if ($explicit -notcontains 'Mode') {
        $value = Get-EnvText -Name 'WingetMode'
        if ($value) {
            $canonical = @('Install', 'Update') | Where-Object { $_ -eq $value } | Select-Object -First 1
            if ($canonical) { $Script:Mode = $canonical }
            else { Write-Log WARN "Ignoring invalid WingetMode value '$value' (expected Install or Update)." }
        }
    }

    if ($explicit -notcontains 'UserFallback') {
        $value = Get-EnvText -Name 'WingetUserFallback'
        if ($value) {
            $canonical = @('Auto', 'Always', 'Off') | Where-Object { $_ -eq $value } | Select-Object -First 1
            if ($canonical) { $Script:UserFallback = $canonical }
            else { Write-Log WARN "Ignoring invalid WingetUserFallback value '$value' (expected Auto, Always or Off)." }
        }
    }

    if (($explicit -notcontains 'NoScopeFallback') -and (Test-EnvTrue -Name 'WingetNoScopeFallback')) { $Script:NoScopeFallback = [switch]$true }
    if (($explicit -notcontains 'Force')           -and (Test-EnvTrue -Name 'WingetForce'))           { $Script:Force           = [switch]$true }
    if (($explicit -notcontains 'RebootExitCode')  -and (Test-EnvTrue -Name 'WingetRebootExitCode'))  { $Script:RebootExitCode  = [switch]$true }
    if (($explicit -notcontains 'UpdateAll')       -and (Test-EnvTrue -Name 'WingetUpdateAll'))       { $Script:UpdateAll       = [switch]$true }
    if (($explicit -notcontains 'IncludeUnknown')  -and (Test-EnvTrue -Name 'WingetIncludeUnknown'))  { $Script:IncludeUnknown  = [switch]$true }

    if ($explicit -notcontains 'TotalTimeoutMinutes') {
        $value = Get-EnvText -Name 'WingetTotalTimeoutMinutes'
        if ($value) {
            $minutes = 0
            if ([int]::TryParse($value, [ref]$minutes) -and $minutes -ge 0 -and $minutes -le 1440) { $Script:TotalTimeoutMinutes = $minutes }
            else { Write-Log WARN "Ignoring invalid WingetTotalTimeoutMinutes value '$value' (expected 0-1440)." }
        }
    }

    if ($explicit -notcontains 'NinjaCustomField') {
        $value = Get-EnvText -Name 'WingetCustomField'
        if ($value) { $Script:NinjaCustomField = $value }
    }

    if ($explicit -notcontains 'NinjaHtmlField') {
        $value = Get-EnvText -Name 'WingetHtmlField'
        if ($value) { $Script:NinjaHtmlField = $value }
    }

    if ($explicit -notcontains 'ExcludeIds') {
        $value = Get-EnvText -Name 'WingetExcludeIds'
        if ($value) { $Script:ExcludeIds = @($value) }   # blank keeps the built-in defaults
    }
    $Script:ExcludeIds = @(ConvertTo-AppIdList -Raw @($Script:ExcludeIds))
    if ($Script:ExcludeIds.Count -eq 1 -and $Script:ExcludeIds[0] -eq 'none') { $Script:ExcludeIds = @() }
    $Script:Summary.ExcludeIds = ($Script:ExcludeIds -join ', ')

    if ($Script:UpdateAll.IsPresent) { $Script:Mode = 'Update' }
    $Script:Summary.Mode  = $Script:Mode
    $Script:Summary.Scope = $Script:Scope
    Write-Log INFO ('Effective settings: Mode={0}, UpdateAll={1}, IncludeUnknown={2}, Scope={3}, NoScopeFallback={4}, Force={5}, RebootExitCode={6}, TotalTimeoutMinutes={7}, NinjaCustomField={8}, NinjaHtmlField={9}, UserFallback={10}, Source={11}, ExcludeIds={12}' -f `
        $Script:Mode, $Script:UpdateAll.IsPresent, $Script:IncludeUnknown.IsPresent, $Script:Scope, $Script:NoScopeFallback.IsPresent, $Script:Force.IsPresent, $Script:RebootExitCode.IsPresent, $Script:TotalTimeoutMinutes, $Script:NinjaCustomField, $Script:NinjaHtmlField, $Script:UserFallback, $Source, ($Script:ExcludeIds -join ', '))
}

#=============================================================================#
#                    Process execution with timeout + capture                 #
#=============================================================================#

function Get-DescendantPids {
    param([int]$TargetPid)

    $result = New-Object System.Collections.Generic.List[int]
    try {
        $children = @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId=$TargetPid" -ErrorAction Stop)
        foreach ($child in $children) {
            $childPid = [int]$child.ProcessId
            $result.Add($childPid)
            foreach ($grandchild in @(Get-DescendantPids -TargetPid $childPid)) { $result.Add([int]$grandchild) }
        }
    } catch { }
    return $result.ToArray()
}

function Stop-ProcessTree {
    param([int]$TargetPid)

    # Collect descendants first, then kill the parent and all descendants.
    $all = @(Get-DescendantPids -TargetPid $TargetPid)
    foreach ($procId in (@($TargetPid) + $all)) {
        try { Stop-Process -Id $procId -Force -ErrorAction Stop } catch { }
    }
}

function Get-TaskText {
    param($Task, [int]$WaitMs)
    try {
        if ($Task.Wait($WaitMs)) { return [string]$Task.Result }
    } catch { }
    return ''
}

function Start-ProcessWithCapture {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$TimeoutMs = 120000
    )

    $argString = ($Arguments | ForEach-Object { ConvertTo-QuotedArg $_ }) -join ' '
    Write-Log INFO "Starting process: $FilePath $argString (timeout $([int]($TimeoutMs / 1000))s)"

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $FilePath
    $psi.Arguments              = $argString
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        if (-not $proc.WaitForExit($TimeoutMs)) {
            Write-Log WARN "Process timed out after $([int]($TimeoutMs / 1000)) seconds. Killing process tree."
            Stop-ProcessTree -TargetPid $proc.Id
            # Bounded waits: a surviving grandchild could otherwise hold the pipes open forever.
            return [pscustomobject]@{
                TimedOut = $true
                ExitCode = -2
                StdOut   = (Get-TaskText -Task $outTask -WaitMs 5000)
                StdErr   = (Get-TaskText -Task $errTask -WaitMs 5000)
            }
        }

        return [pscustomobject]@{
            TimedOut = $false
            ExitCode = [int]$proc.ExitCode
            StdOut   = (Get-TaskText -Task $outTask -WaitMs 15000)
            StdErr   = (Get-TaskText -Task $errTask -WaitMs 15000)
        }
    } catch {
        Write-Log ERROR ("Exception running {0}: {1}" -f $FilePath, $_.Exception.Message)
        try { if (-not $proc.HasExited) { Stop-ProcessTree -TargetPid $proc.Id } } catch { }
        return [pscustomobject]@{
            TimedOut = $false
            ExitCode = -1
            StdOut   = ''
            StdErr   = $_.Exception.Message
        }
    } finally {
        $proc.Dispose()
    }
}

function Format-WingetOutput {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }

    $keep = New-Object System.Collections.Generic.List[string]
    foreach ($raw in ($Text -split "`r`n|`n|`r")) {
        $line = ($raw -replace "`b", '').TrimEnd()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.Trim() -match '^[-\\|/]$') { continue }                                       # spinner
        if ($line -match '[\u2588\u2591\u2592\u2593]') { continue }                              # progress bar
        if ($line.Trim() -match '^\d+(\.\d+)?\s*[KMG]B\s*/\s*\d+(\.\d+)?\s*[KMG]B$') { continue } # size progress
        $keep.Add($line)
    }
    return ($keep -join "`r`n")
}

function Write-ProcessOutput {
    param($Result)

    $out = Format-WingetOutput -Text ([string]$Result.StdOut)
    $err = Format-WingetOutput -Text ([string]$Result.StdErr)

    if ($out) {
        Write-Host $out -ForegroundColor Gray
        Write-ToLogFile $out
    }
    if ($err) {
        Write-Host 'STDERR:' -ForegroundColor Red
        Write-Host $err -ForegroundColor Red
        Write-ToLogFile ("STDERR:`r`n" + $err)
    }
}

#=============================================================================#
#                          Winget resolution (SYSTEM-safe)                    #
#=============================================================================#

function Get-WingetCandidates {
    $paths = New-Object System.Collections.Generic.List[string]

    # 1. Whatever is on PATH (normal for interactive users)
    $cmd = Get-Command -Name 'winget.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source) { $paths.Add([string]$cmd.Source) }

    # 2. WindowsApps package folders (how SYSTEM finds it). Native architecture
    #    first, then newest version (parsed numerically, not alphabetically).
    $pf = $env:ProgramW6432
    if ([string]::IsNullOrWhiteSpace($pf)) { $pf = $env:ProgramFiles }
    $windowsApps = Join-Path $pf 'WindowsApps'

    $nativeArch = $env:PROCESSOR_ARCHITEW6432
    if ([string]::IsNullOrWhiteSpace($nativeArch)) { $nativeArch = $env:PROCESSOR_ARCHITECTURE }
    $archTag = 'x64'
    if ($nativeArch -eq 'ARM64') { $archTag = 'arm64' } elseif ($nativeArch -eq 'x86') { $archTag = 'x86' }

    $folders = @(Get-ChildItem -LiteralPath $windowsApps -Directory -Filter 'Microsoft.DesktopAppInstaller_*__8wekyb3d8bbwe' -ErrorAction SilentlyContinue)
    $ranked = @(foreach ($folder in $folders) {
        $version = [version]'0.0'
        try { $version = [version](($folder.Name -split '_')[1]) } catch { }
        [pscustomobject]@{
            Path      = $folder.FullName
            Version   = $version
            ArchMatch = ($folder.Name -like "*_${archTag}__*")
        }
    }) | Sort-Object -Property @{ Expression = 'ArchMatch'; Descending = $true }, @{ Expression = 'Version'; Descending = $true }

    foreach ($entry in $ranked) {
        foreach ($exe in @('AppInstallerCLI.exe', 'winget.exe')) {
            $candidate = Join-Path $entry.Path $exe
            if (Test-Path -LiteralPath $candidate) { $paths.Add($candidate) }
        }
    }

    return @($paths.ToArray() | Select-Object -Unique)
}

function Get-WingetVersion {
    param([Parameter(Mandatory)][string]$Path)

    $res = Start-ProcessWithCapture -FilePath $Path -Arguments @('--version') -TimeoutMs 30000
    if ($res.TimedOut -or $res.ExitCode -ne 0) { return $null }
    $version = ([string]$res.StdOut).Trim()
    if ([string]::IsNullOrWhiteSpace($version)) { return $null }
    return $version
}

#=============================================================================#
#                              App install logic                              #
#=============================================================================#

function Get-AppInstallState {
    # Returns: Installed | NotInstalled | Unknown
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [Parameter(Mandatory)][string]$AppId,
        [int]$TimeoutMs = 120000
    )

    $wingetArgs = @('list', '--id', $AppId, '--exact', '--accept-source-agreements', '--disable-interactivity')
    $res = Start-ProcessWithCapture -FilePath $WingetPath -Arguments $wingetArgs -TimeoutMs $TimeoutMs

    if ($res.TimedOut) {
        Write-Log WARN "Timed out checking whether $AppId is installed."
        return 'Unknown'
    }
    if ($res.ExitCode -eq 0 -and ([string]$res.StdOut) -match [regex]::Escape($AppId)) { return 'Installed' }
    if ($res.ExitCode -eq 0 -or $res.ExitCode -eq $Script:NotFoundCode) { return 'NotInstalled' }

    Write-Log WARN "Install check for $AppId returned $(Format-ExitCode -Code $res.ExitCode); state is unknown."
    return 'Unknown'
}

function Invoke-WingetWithRetry {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [Parameter(Mandatory)][string]$AppId,
        [ValidateSet('Install', 'Update')][string]$Operation = 'Install',
        [bool]$AllowUnknown = $false,
        [string]$InstallScope = 'Machine',
        [bool]$AllowScopeFallback = $true,
        [bool]$ForceInstall = $false,
        [string]$InstallSource = '',
        [int]$Retries = 3,
        [int]$DelaySeconds = 10,
        [int]$TimeoutMs = 600000
    )

    $useScope = $InstallScope
    if ($Operation -eq 'Update') { $useScope = 'Default' }   # upgrades keep the package's existing scope
    $attempt  = 0
    $last = [pscustomobject]@{ Success = $false; ExitCode = -1; RebootRequired = $false; AlreadyInstalled = $false; Message = 'No attempts were made' }

    while ($attempt -lt $Retries) {
        $attempt++

        $effectiveTimeout = $TimeoutMs
        if ($Script:Deadline) {
            $remaining = [int][Math]::Floor(($Script:Deadline - (Get-Date)).TotalMilliseconds)
            if ($remaining -le 5000) {
                Write-Log WARN 'Overall timeout reached; not starting another attempt.'
                $last = [pscustomobject]@{ Success = $false; ExitCode = -2; RebootRequired = $false; AlreadyInstalled = $false; Message = 'Overall timeout reached' }
                break
            }
            $effectiveTimeout = [Math]::Min($TimeoutMs, $remaining)
        }

        if ($Operation -eq 'Update') {
            $wingetArgs = @('upgrade', '--id', $AppId, '--exact', '--silent',
                            '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
            if ($AllowUnknown) { $wingetArgs += '--include-unknown' }
        } else {
            $wingetArgs = @('install', '--id', $AppId, '--exact', '--silent',
                            '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
            if ($useScope -eq 'Machine')   { $wingetArgs += @('--scope', 'machine') }
            elseif ($useScope -eq 'User')  { $wingetArgs += @('--scope', 'user') }
        }
        if ($InstallSource)            { $wingetArgs += @('--source', $InstallSource) }
        if ($ForceInstall)             { $wingetArgs += '--force' }

        Write-Log INFO "Attempt $attempt of ${Retries}: $WingetPath $(($wingetArgs | ForEach-Object { ConvertTo-QuotedArg $_ }) -join ' ')"

        $res = Start-ProcessWithCapture -FilePath $WingetPath -Arguments $wingetArgs -TimeoutMs $effectiveTimeout
        Write-ProcessOutput -Result $res

        if ($res.TimedOut) {
            Write-Log WARN "Attempt $attempt timed out after $([int]($effectiveTimeout / 1000)) seconds."

            # An install may have finished even though winget hung. (An update cannot be
            # verified this way, because the app was already present before it started.)
            if ($Operation -eq 'Install') {
                $state = Get-AppInstallState -WingetPath $WingetPath -AppId $AppId -TimeoutMs 120000
                if ($state -eq 'Installed') {
                    Write-Log INFO "$AppId is present despite the timeout; treating as success."
                    return [pscustomobject]@{ Success = $true; ExitCode = 0; RebootRequired = $false; AlreadyInstalled = $false; Message = 'Installed (verified after timeout)' }
                }
            }
            $last = [pscustomobject]@{ Success = $false; ExitCode = -2; RebootRequired = $false; AlreadyInstalled = $false; Message = 'Timed out' }
        }
        else {
            $code    = [int]$res.ExitCode
            $outcome = Get-InstallOutcome -ExitCode $code
            $last = [pscustomobject]@{
                Success          = $outcome.Success
                ExitCode         = $code
                RebootRequired   = $outcome.RebootRequired
                AlreadyInstalled = $outcome.AlreadyInstalled
                Message          = "ExitCode=$(Format-ExitCode -Code $code)"
            }

            if ($outcome.Success) { return $last }

            if ($outcome.NoApplicableInstaller -and $useScope -eq 'Machine' -and $AllowScopeFallback) {
                Write-Log WARN "No machine-scope installer for $AppId. Falling back to default scope."
                $useScope = 'Default'
                $attempt--          # the scope change should not consume a retry
                continue
            }

            if (-not $outcome.Retryable) {
                Write-Log WARN "Non-retryable failure for ${AppId}: $(Format-ExitCode -Code $code). Not retrying."
                break
            }

            Write-Log WARN "Attempt $attempt failed: $(Format-ExitCode -Code $code)."
        }

        if ($attempt -lt $Retries) {
            $delay = $DelaySeconds
            if (-not $res.TimedOut -and $res.ExitCode -eq 1618) { $delay = [Math]::Max($delay, 60) }   # let the other MSI finish
            Write-Log INFO "Retrying in $delay seconds..."
            Start-Sleep -Seconds $delay
        }
    }

    return $last
}

function Invoke-WingetUpdateAll {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [bool]$AllowUnknown = $false,
        [string]$UpdateSource = '',
        [int]$TimeoutMs = 3600000
    )

    $effectiveTimeout = $TimeoutMs
    if ($Script:Deadline) {
        $remaining = [int][Math]::Floor(($Script:Deadline - (Get-Date)).TotalMilliseconds)
        if ($remaining -le 5000) {
            Write-Log WARN 'Overall timeout reached; not starting the update-all run.'
            return [pscustomobject]@{ Success = $false; ExitCode = -2; RebootRequired = $false; AlreadyInstalled = $false; Message = 'Overall timeout reached' }
        }
        $effectiveTimeout = [Math]::Min($TimeoutMs, $remaining)
    }

    $wingetArgs = @('upgrade', '--all', '--silent',
                    '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
    if ($AllowUnknown) { $wingetArgs += '--include-unknown' }
    if ($UpdateSource) { $wingetArgs += @('--source', $UpdateSource) }

    Write-Log INFO "Running: $WingetPath $(($wingetArgs | ForEach-Object { ConvertTo-QuotedArg $_ }) -join ' ')"

    # A single run (no retries): re-running --all after a partial failure would repeat the work.
    $res = Start-ProcessWithCapture -FilePath $WingetPath -Arguments $wingetArgs -TimeoutMs $effectiveTimeout
    Write-ProcessOutput -Result $res

    if ($res.TimedOut) {
        return [pscustomobject]@{ Success = $false; ExitCode = -2; RebootRequired = $false; AlreadyInstalled = $false; Message = 'Timed out (some packages may have been updated; see the log)' }
    }

    $code    = [int]$res.ExitCode
    $outcome = Get-InstallOutcome -ExitCode $code
    # Best-effort count from winget's English output; the log has the per-package detail.
    $updated = ([regex]::Matches([string]$res.StdOut, 'Successfully installed')).Count

    return [pscustomobject]@{
        Success          = $outcome.Success
        ExitCode         = $code
        RebootRequired   = $outcome.RebootRequired
        AlreadyInstalled = $outcome.AlreadyInstalled
        Message          = "ExitCode=$(Format-ExitCode -Code $code); 'Successfully installed' lines in output: $updated"
    }
}

#=============================================================================#
#            User-context fallback (run winget as the logged-on user)         #
#=============================================================================#

function Get-UpdateArgs {
    param(
        [Parameter(Mandatory)][string]$AppId,
        [bool]$AllowUnknown = $false,
        [string]$UpdateSource = '',
        [bool]$ForceUpdate = $false
    )
    $a = @('upgrade', '--id', $AppId, '--exact', '--silent',
           '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
    if ($AllowUnknown) { $a += '--include-unknown' }
    if ($UpdateSource) { $a += @('--source', $UpdateSource) }
    if ($ForceUpdate)  { $a += '--force' }
    return $a
}

function Get-UpdateAllArgs {
    param(
        [bool]$AllowUnknown = $false,
        [string]$UpdateSource = ''
    )
    $a = @('upgrade', '--all', '--silent',
           '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
    if ($AllowUnknown) { $a += '--include-unknown' }
    if ($UpdateSource) { $a += @('--source', $UpdateSource) }
    return $a
}

function ConvertTo-PSSingleQuoted {
    param([string]$Text)
    return "'" + ($Text -replace "'", "''") + "'"
}

function Get-InteractiveUserName {
    # The owner of explorer.exe is the user with an interactive desktop session.
    try {
        $candidates = @(Get-Process -Name 'explorer' -IncludeUserName -ErrorAction Stop |
            Where-Object { $_.UserName -and $_.UserName -notmatch '^(NT AUTHORITY|NT SERVICE|Window Manager|Font Driver Host)\\' } |
            Sort-Object -Property SessionId)
        if ($candidates.Count -gt 0) { return [string]$candidates[0].UserName }
    } catch { }
    return $null
}

function New-UserRunResult {
    param(
        [bool]$Attempted = $false,
        [string]$State = 'Unknown',
        [bool]$Success = $false,
        [int]$ExitCode = -1,
        [bool]$RebootRequired = $false,
        [bool]$AlreadyInstalled = $false,
        [bool]$TimedOut = $false,
        [string]$StdOut = '',
        [string]$StdErr = '',
        [string]$Message = ''
    )
    return [pscustomobject]@{
        Attempted        = $Attempted
        State            = $State
        Success          = $Success
        ExitCode         = $ExitCode
        RebootRequired   = $RebootRequired
        AlreadyInstalled = $AlreadyInstalled
        TimedOut         = $TimedOut
        StdOut           = $StdOut
        StdErr           = $StdErr
        Message          = $Message
    }
}

function New-UserRunDirectory {
    # Working folder for one user-context run: SYSTEM and Administrators full control,
    # the target user Modify (so the user's process can write its result file).
    param([Parameter(Mandatory)][string]$UserName)

    $base = Join-Path $env:ProgramData 'WingetInstall\UserRun'
    $dir  = Join-Path $base ([guid]::NewGuid().ToString('N'))
    New-Item -Path $dir -ItemType Directory -Force -ErrorAction Stop | Out-Null

    $acl = Get-Acl -LiteralPath $dir
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {
        $sid = New-Object System.Security.Principal.SecurityIdentifier($sidText)
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($UserName, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    Set-Acl -LiteralPath $dir -AclObject $acl -ErrorAction Stop
    return $dir
}

function New-UserWrapperScript {
    # Script that runs inside the user's session. It uses the user's own winget (on PATH),
    # because the SYSTEM-resolved WindowsApps path is normally not executable by users.
    # Result protocol: <out>.exit holds two lines: state (Installed|NotInstalled|Unknown) and the exit code.
    param(
        [Parameter(Mandatory)][string]$OutFile,
        [string]$AppId = '',
        [Parameter(Mandatory)][string[]]$UpArgs,
        [bool]$CheckInstalled = $true
    )

    $template = @'
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$out = __OUT__
$state = 'Unknown'
$code = -1
try {
    $w = (Get-Command -Name 'winget.exe' -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    if (__CHECK__) {
        $listText = (& $w list --id __ID__ --exact --accept-source-agreements --disable-interactivity 2>&1 | ForEach-Object { $_.ToString() } | Out-String)
        $listCode = $LASTEXITCODE
        $listText | Out-File -FilePath $out -Encoding utf8
        if ($listCode -eq 0 -and $listText -match [regex]::Escape(__ID__)) { $state = 'Installed' }
        elseif ($listCode -eq 0 -or $listCode -eq __NOTFOUND__) { $state = 'NotInstalled' }
    } else {
        $state = 'Installed'
    }
    if ($state -eq 'Installed') {
        $upArgs = __UPARGS__
        & $w @upArgs 2>&1 | ForEach-Object { $_.ToString() } | Out-File -FilePath $out -Encoding utf8 -Append
        $code = $LASTEXITCODE
    }
} catch {
    ('wrapper error: ' + $_.Exception.Message) | Out-File -FilePath $out -Encoding utf8 -Append
}
Set-Content -LiteralPath ($out + '.exit') -Value @($state, $code) -Encoding ASCII
'@

    if ($CheckInstalled) { $checkText = '$true' } else { $checkText = '$false' }
    $argsLiteral = '@(' + ((@($UpArgs) | ForEach-Object { ConvertTo-PSSingleQuoted $_ }) -join ', ') + ')'

    $wrapperText = $template.Replace('__OUT__', (ConvertTo-PSSingleQuoted $OutFile))
    $wrapperText = $wrapperText.Replace('__CHECK__', $checkText)
    $wrapperText = $wrapperText.Replace('__ID__', (ConvertTo-PSSingleQuoted $AppId))
    $wrapperText = $wrapperText.Replace('__NOTFOUND__', [string]$Script:NotFoundCode)
    $wrapperText = $wrapperText.Replace('__UPARGS__', $argsLiteral)
    return $wrapperText
}

function Invoke-WingetAsUser {
    # Runs winget as the logged-on interactive user via a one-shot scheduled task
    # (Interactive logon, limited rights), waits for the result file, then cleans up.
    param(
        [Parameter(Mandatory)][string[]]$UpArgs,
        [string]$AppId = '',
        [bool]$CheckInstalled = $true,
        [int]$TimeoutMs = 600000
    )

    $effectiveTimeout = $TimeoutMs
    if ($Script:Deadline) {
        $remaining = [int][Math]::Floor(($Script:Deadline - (Get-Date)).TotalMilliseconds)
        if ($remaining -le 20000) {
            return New-UserRunResult -Message 'Overall timeout reached; the user-context run was not started.'
        }
        $effectiveTimeout = [Math]::Min($TimeoutMs, $remaining - 10000)
    }

    $user = Get-InteractiveUserName
    if (-not $user) {
        return New-UserRunResult -Message 'No logged-on interactive user was found.'
    }
    Write-Log INFO "Running winget in the context of logged-on user '$user'."

    $taskName = 'WingetUserFallback-' + [guid]::NewGuid().ToString('N')
    $runDir   = $null

    try {
        $runDir   = New-UserRunDirectory -UserName $user
        $outFile  = Join-Path $runDir 'output.txt'
        $exitFile = $outFile + '.exit'
        $wrapper  = Join-Path $runDir 'run.ps1'

        Set-Content -LiteralPath $wrapper -Value (New-UserWrapperScript -OutFile $outFile -AppId $AppId -UpArgs $UpArgs -CheckInstalled $CheckInstalled) -Encoding ASCII -ErrorAction Stop

        $taskArgs  = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $wrapper
        $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::FromMilliseconds($effectiveTimeout + 60000))
        $task      = New-ScheduledTask -Action $action -Principal $principal -Settings $settings
        Register-ScheduledTask -TaskName $taskName -InputObject $task -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $finished = $false
        while ($sw.ElapsedMilliseconds -lt $effectiveTimeout) {
            if (Test-Path -LiteralPath $exitFile) { $finished = $true; break }

            if ($sw.ElapsedMilliseconds -gt 30000) {
                $taskInfo = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
                if ($taskInfo -and $taskInfo.State -eq 'Ready') {      # no longer running
                    Start-Sleep -Seconds 2
                    if (Test-Path -LiteralPath $exitFile) { $finished = $true }
                    break
                }
            }
            Start-Sleep -Seconds 2
        }

        if (-not $finished) {
            try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
            $partial = ''
            if (Test-Path -LiteralPath $outFile) { $partial = [string](Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue) }

            if ($sw.ElapsedMilliseconds -ge $effectiveTimeout) {
                return New-UserRunResult -Attempted $true -TimedOut $true -ExitCode -2 -StdOut $partial -Message "User-context run timed out after $([int]($effectiveTimeout / 1000)) seconds."
            }
            return New-UserRunResult -Attempted $true -ExitCode -1 -StdOut $partial -Message 'The user-context task ended without producing a result (the user may have logged off).'
        }

        $lines = @(Get-Content -LiteralPath $exitFile -ErrorAction Stop)
        $state = 'Unknown'
        $code  = -1
        if ($lines.Count -ge 1) { $state = ([string]$lines[0]).Trim() }
        if ($lines.Count -ge 2) { [void][int]::TryParse(([string]$lines[1]).Trim(), [ref]$code) }
        $text = [string](Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue)

        if ($state -eq 'NotInstalled') {
            return New-UserRunResult -Attempted $true -State 'NotInstalled' -StdOut $text -Message "Not installed for user '$user' either."
        }
        if ($state -ne 'Installed') {
            return New-UserRunResult -Attempted $true -State 'Unknown' -StdOut $text -Message "The user-context check was inconclusive (state '$state')."
        }

        $outcome = Get-InstallOutcome -ExitCode $code
        return New-UserRunResult -Attempted $true -State 'Installed' -Success $outcome.Success -ExitCode $code `
                -RebootRequired $outcome.RebootRequired -AlreadyInstalled $outcome.AlreadyInstalled -StdOut $text `
                -Message "User context ($user): ExitCode=$(Format-ExitCode -Code $code)"
    }
    catch {
        return New-UserRunResult -Message "Could not run in the user context: $($_.Exception.Message)"
    }
    finally {
        try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
        if ($runDir) { try { Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
    }
}

function Get-UpgradeListArgs {
    param(
        [bool]$AllowUnknown = $false,
        [string]$UpdateSource = ''
    )
    $a = @('upgrade', '--accept-source-agreements', '--disable-interactivity')
    if ($AllowUnknown) { $a += '--include-unknown' }
    if ($UpdateSource) { $a += @('--source', $UpdateSource) }
    return $a
}

function Get-CharDisplayWidth {
    # How many console columns a character takes. winget pads its table by display width,
    # so East Asian wide/fullwidth characters count as 2 and everything else as 1.
    param([char]$Char)
    $n = [int]$Char
    if ($n -ge 0xDC00 -and $n -le 0xDFFF) { return 0 }   # low surrogate: counted with its high surrogate
    if ($n -ge 0xD800 -and $n -le 0xDBFF) { return 2 }   # high surrogate (emoji, CJK Ext B+): treat as wide
    # Wide ranges: Hangul Jamo, CJK radicals/punctuation, Kana, CJK Ext A, CJK unified, Yi,
    # Hangul syllables, CJK compatibility ideographs and forms, fullwidth forms.
    if (($n -ge 0x1100 -and $n -le 0x115F) -or ($n -ge 0x2E80 -and $n -le 0x303E) -or ($n -ge 0x3041 -and $n -le 0x33FF) -or ($n -ge 0x3400 -and $n -le 0x4DBF) -or ($n -ge 0x4E00 -and $n -le 0x9FFF) -or ($n -ge 0xA000 -and $n -le 0xA4CF) -or ($n -ge 0xAC00 -and $n -le 0xD7A3) -or ($n -ge 0xF900 -and $n -le 0xFAFF) -or ($n -ge 0xFE30 -and $n -le 0xFE4F) -or ($n -ge 0xFF00 -and $n -le 0xFF60) -or ($n -ge 0xFFE0 -and $n -le 0xFFE6)) { return 2 }
    return 1
}

function Get-DisplayColumn {
    # Display column where character index $Index begins (or the full display width when $Index = length).
    param([string]$Line, [int]$Index)
    $col = 0
    $stop = [Math]::Min($Index, $Line.Length)
    for ($k = 0; $k -lt $stop; $k++) { $col += Get-CharDisplayWidth -Char $Line[$k] }
    return $col
}

function Get-DisplaySlice {
    # Returns the characters whose display column falls from StartCol up to (not including) EndCol.
    param([string]$Line, [int]$StartCol, [int]$EndCol)
    $sb  = New-Object System.Text.StringBuilder
    $col = 0
    foreach ($ch in $Line.ToCharArray()) {
        if ($col -ge $StartCol -and $col -lt $EndCol) { [void]$sb.Append($ch) }
        $col += Get-CharDisplayWidth -Char $ch
        if ($col -ge $EndCol) { break }
    }
    return $sb.ToString()
}

function Get-UpgradablePackageIds {
    # Reads the FIRST table printed by "winget upgrade" (the packages that can be upgraded
    # directly; the later "explicit targeting" table is ignored) and returns its Ids.
    # Column positions come from the header line, so it does not depend on the OS language.
    # Columns are measured in DISPLAY columns, not characters: winget pads each row to the
    # header by on-screen width, and wide (CJK) characters take two columns each.
    # Anything it cannot read with confidence is counted in Unparsed so the caller can fall back.
    param([string]$Text)

    # Ids look like Publisher.Package (never a pure number followed by a dot, so versions do not
    # match), or a 12-character Microsoft Store id.
    $idPattern = '^(?![0-9]+\.)(?:[A-Za-z0-9][A-Za-z0-9+_\-]*(?:\.[A-Za-z0-9+_\-]+)+|[A-Z0-9]{12})$'

    # Clean the text but KEEP blank lines (a blank line ends the first table).
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($raw in ([string]$Text -split "`r`n|`n|`r")) {
        $clean = ($raw -replace "`b", '').TrimEnd()
        if ($clean.Trim() -match '^[-\\|/]$') { continue }              # spinner
        if ($clean -match '[█░▒▓]') { continue }     # progress bar
        $lines.Add($clean)
    }

    $ids        = New-Object System.Collections.Generic.List[string]
    $tableFound = $false
    $unparsed   = 0
    $idStart    = -1
    $verStart   = -1
    $inTable    = $false

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]

        if (-not $inTable) {
            if ($i -gt 0 -and $line -match '^-{8,}\s*$') {
                $header = [string]$lines[$i - 1]
                $tokens = [regex]::Matches($header, '\S+')
                if ($tokens.Count -ge 3) {
                    $idStart    = Get-DisplayColumn -Line $header -Index $tokens[1].Index   # 2nd column = Id
                    $verStart   = Get-DisplayColumn -Line $header -Index $tokens[2].Index   # 3rd column = Version
                    $inTable    = $true
                    $tableFound = $true
                }
            }
            continue
        }

        if ([string]::IsNullOrWhiteSpace($line)) { break }   # end of the first table

        $cell = ''
        if ((Get-DisplayColumn -Line $line -Index $line.Length) -gt $verStart) {
            $cell = (Get-DisplaySlice -Line $line -StartCol $idStart -EndCol $verStart).Trim()
        }

        if ($cell -match $idPattern) {
            if (-not ($ids -contains $cell)) { $ids.Add($cell) }
            continue
        }

        # Not an Id cell: either the footer ("3 upgrades available.") or other text, which ends the
        # table, or a real row whose columns are still misaligned.
        $looksLikeRow = $false
        foreach ($token in ($line -split '\s+')) {
            if ($token -match $idPattern) { $looksLikeRow = $true; break }
        }
        if ($looksLikeRow) { $unparsed++ } else { break }
    }

    return [pscustomobject]@{ TableFound = $tableFound; Ids = $ids.ToArray(); Unparsed = $unparsed }
}

function Convert-UpgradeListResult {
    # Turns the result of a "winget upgrade" listing (system or user context) into: Ok, Ids, Message.
    param($Result)

    if ($Result.TimedOut) {
        return [pscustomobject]@{ Ok = $false; Ids = @(); Message = 'Timed out while listing available updates.' }
    }

    $parsed = Get-UpgradablePackageIds -Text ([string]$Result.StdOut)

    if ($parsed.Unparsed -gt 0) {
        return [pscustomobject]@{ Ok = $false; Ids = @(); Message = "$($parsed.Unparsed) row(s) in the update list could not be read." }
    }
    if ($parsed.TableFound) {
        return [pscustomobject]@{ Ok = $true; Ids = $parsed.Ids; Message = '' }
    }

    # No table at all: winget printed a "nothing to upgrade" style message.
    $code = [int]$Result.ExitCode
    if ($code -eq 0 -or $code -eq $Script:NotFoundCode -or ($Script:AlreadyInstalledCodes -contains $code)) {
        return [pscustomobject]@{ Ok = $true; Ids = @(); Message = '' }
    }
    return [pscustomobject]@{ Ok = $false; Ids = @(); Message = "winget upgrade returned $(Format-ExitCode -Code $code) and no update table." }
}

function Get-AvailableUpdateIds {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [bool]$AllowUnknown = $false,
        [string]$UpdateSource = ''
    )
    $res = Start-ProcessWithCapture -FilePath $WingetPath -Arguments (Get-UpgradeListArgs -AllowUnknown $AllowUnknown -UpdateSource $UpdateSource) -TimeoutMs 180000
    Write-ProcessOutput -Result $res
    return (Convert-UpgradeListResult -Result $res)
}

function New-UpdateResult {
    param(
        [Parameter(Mandatory)][string]$AppId,
        [Parameter(Mandatory)]$Outcome,
        [string]$Context = 'System'
    )

    $ctx = ''
    if ($Context -eq 'User') { $ctx = ' (user context)' }

    if ($Outcome.Success) {
        if ($Outcome.AlreadyInstalled) {
            $result = 'UpToDate'
            $msg = "$AppId is already up to date$ctx ($($Outcome.Message))."
        } elseif ($Outcome.RebootRequired) {
            $result = 'UpdatedRebootRequired'
            $msg = "Updated (reboot required)${ctx}: $AppId. $($Outcome.Message)"
        } else {
            $result = 'Updated'
            $msg = "Updated${ctx}: $AppId. $($Outcome.Message)"
        }
    } else {
        $result = 'Failed'
        $msg = "Failed: $AppId update failed$ctx. $($Outcome.Message)"
    }

    return [pscustomobject]@{ Success = [bool]$Outcome.Success; Result = $result; Message = $msg }
}

#=============================================================================#
#                     HTML results table (NinjaOne WYSIWYG)                   #
#=============================================================================#

function ConvertTo-HtmlText {
    param([string]$Text)
    return [System.Net.WebUtility]::HtmlEncode([string]$Text)
}

function Get-ResultRowClass {
    # Table row classes documented by NinjaOne: success, danger, warning, other, unknown.
    param([string]$Result)
    if     ($Result -in 'Success', 'AlreadyInstalled', 'Updated', 'UpToDate') { return 'success' }
    elseif ($Result -in 'SuccessRebootRequired', 'UpdatedRebootRequired')     { return 'warning' }
    elseif ($Result -in 'NotInstalled', 'Excluded')                           { return 'other' }
    elseif ($Result -eq 'NotRun')                                             { return 'unknown' }
    return 'danger'
}

function New-SummaryHtml {
    # Built only from elements, classes and styles on NinjaOne's WYSIWYG allowlist.
    # Single-quoted attributes (NinjaOne recommends them for HTML passed to the CLI) and no <br>.
    param(
        [Parameter(Mandatory)][string]$Overall,
        [int]$GoodCount,
        [int]$BadCount
    )

    $s  = $Script:Summary
    $sb = New-Object System.Text.StringBuilder
    $modeLabel = ([string]$s.Mode).ToLower()

    if     ($Overall -eq 'Success')        { $cardClass = 'success'; $icon = 'fa-circle-check' }
    elseif ($Overall -eq 'PartialSuccess') { $cardClass = 'warning'; $icon = 'fa-triangle-exclamation' }
    else                                   { $cardClass = 'error';   $icon = 'fa-circle-exclamation' }

    if ($s.Mode -eq 'Update') { $titleIcon = 'fa-arrows-rotate' } else { $titleIcon = 'fa-download' }

    $detail = "$GoodCount ok, $BadCount failed"
    if ($s.RebootRequired) { $detail += ' - reboot pending' }
    $detail += ' - ' + (Get-Date -Format 'yyyy-MM-dd HH:mm')

    # Header: NinjaOne info card
    [void]$sb.Append("<div class='info-card $cardClass'>")
    [void]$sb.Append("<i class='info-icon fa-solid $icon'></i>")
    [void]$sb.Append("<div class='info-text'>")
    [void]$sb.Append("<div class='info-title'>Winget ${modeLabel}: $(ConvertTo-HtmlText $Overall)</div>")
    [void]$sb.Append("<div class='info-description'>$(ConvertTo-HtmlText $detail)</div>")
    [void]$sb.Append('</div></div>')

    # Body: NinjaOne standard card holding the results table
    [void]$sb.Append("<div class='card flex-grow-1'>")
    [void]$sb.Append("<div class='card-title-box'><div class='card-title'><i class='fas $titleIcon'></i>&nbsp;&nbsp;Winget results</div></div>")
    [void]$sb.Append("<div class='card-body'>")
    [void]$sb.Append('<table><thead><tr><th>App ID</th><th>Result</th><th>Exit code</th><th>Reboot</th><th>Time (s)</th><th>Context</th><th>Details</th></tr></thead><tbody>')

    $omitted = 0
    foreach ($app in $Script:AppResults) {
        if ($sb.Length -gt 180000) { $omitted++; continue }   # stay well under the 199,999 character limit

        $details = [string]$app.Message
        if ($details.Length -gt 300) { $details = $details.Substring(0, 300) + '...' }
        if ($app.RebootRequired) { $rebootText = 'Yes' } else { $rebootText = 'No' }

        [void]$sb.Append(("<tr class='{0}'><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td><td>{5}</td><td>{6}</td><td>{7}</td></tr>" -f `
            (Get-ResultRowClass -Result $app.Result),
            (ConvertTo-HtmlText $app.Id),
            (ConvertTo-HtmlText $app.Result),
            (ConvertTo-HtmlText $app.ExitCode),
            $rebootText,
            (ConvertTo-HtmlText $app.DurationSeconds),
            (ConvertTo-HtmlText $app.Context),
            (ConvertTo-HtmlText $details)))
    }
    [void]$sb.Append('</tbody></table>')

    if ($omitted -gt 0) {
        [void]$sb.Append("<p><i>$omitted more row(s) omitted (size limit). See the log file for full details.</i></p>")
    }

    $footer = @(
        @('Computer', $s.ComputerName),
        @('Winget',   $s.WingetVersion),
        @('Scope',    $s.Scope),
        @('Duration', ('{0}s' -f $s.DurationSeconds)),
        @('Log',      $s.LogFile)
    )
    foreach ($item in $footer) {
        [void]$sb.Append(('<p><strong>{0}:</strong> {1}</p>' -f $item[0], (ConvertTo-HtmlText ([string]$item[1]))))
    }

    [void]$sb.Append('</div></div>')   # close card-body and card
    return $sb.ToString()
}

function Set-NinjaFieldValue {
    # Writes one NinjaOne custom field, trying the documented cmdlets in turn and logging every
    # attempt, so a failure names its cause instead of being silent.
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Value,
        [Parameter(Mandatory)][ValidateSet('Text', 'WYSIWYG')][string]$Type
    )

    # The NinjaOne cmdlets are vendor code: keep strict mode away from them.
    Set-StrictMode -Off

    $hasSet    = [bool](Get-Command -Name 'Set-NinjaProperty' -ErrorAction SilentlyContinue)
    $hasPiped  = [bool](Get-Command -Name 'Ninja-Property-Set-Piped' -ErrorAction SilentlyContinue)
    $hasLegacy = [bool](Get-Command -Name 'Ninja-Property-Set' -ErrorAction SilentlyContinue)

    if (-not ($hasSet -or $hasPiped -or $hasLegacy)) {
        Write-Log WARN "NinjaOne property cmdlets are not available in this session (they only exist inside a NinjaOne automation run), so field '$Name' was not updated."
        return $false
    }

    $methods = New-Object System.Collections.Generic.List[object]
    if ($hasSet) {
        $methods.Add([pscustomobject]@{ Label = "Set-NinjaProperty -Type $Type"; Run = { Set-NinjaProperty -Name $Name -Value $Value -Type $Type -ErrorAction Stop } })
    }
    if ($hasPiped -and $Type -eq 'WYSIWYG') {
        $methods.Add([pscustomobject]@{ Label = 'Ninja-Property-Set-Piped'; Run = { $Value | Ninja-Property-Set-Piped -Name $Name -ErrorAction Stop } })
    }
    if ($hasSet) {
        $methods.Add([pscustomobject]@{ Label = 'Set-NinjaProperty (no -Type)'; Run = { Set-NinjaProperty -Name $Name -Value $Value -ErrorAction Stop } })
    }
    if ($hasLegacy) {
        $methods.Add([pscustomobject]@{ Label = 'Ninja-Property-Set (legacy)'; Run = { Ninja-Property-Set -Name $Name -Value $Value -ErrorAction Stop } })
    }

    foreach ($method in $methods) {
        try {
            & $method.Run | Out-Null
            Write-Log INFO "Wrote NinjaOne field '$Name' with $($method.Label) ($($Value.Length) characters). It shows up after the device's next sync with NinjaOne."
            return $true
        } catch {
            Write-Log WARN "$($method.Label) failed for field '$Name': $($_.Exception.Message)"
        }
    }

    Write-Log ERROR "Could not write NinjaOne field '$Name'. Check that it exists, that you used its name (not its label), that its type is $Type, and that its Automation permission allows writing."
    return $false
}

function Get-FallbackExitCode {
    # Used only if the summary step itself fails: derive the exit code from the app results.
    try {
        if ($Script:Fatal) { return 1 }

        $total  = 0
        $failed = 0
        foreach ($app in $Script:AppResults) {
            $total++
            if ($app.Result -eq 'Failed' -or $app.Result -eq 'Skipped') { $failed++ }
        }

        if ($total -eq 0)       { return 1 }
        if ($failed -eq 0)      { return 0 }
        if ($failed -lt $total) { return 2 }
        return 1
    } catch {
        return 1
    }
}

#=============================================================================#
#                         Final summary and exit code                         #
#=============================================================================#

function Complete-Run {
    $s = $Script:Summary

    $totalCount = 0
    $goodCount  = 0
    $badCount   = 0
    foreach ($app in $Script:AppResults) {
        $totalCount++
        if     ($app.Result -in 'Success', 'SuccessRebootRequired', 'AlreadyInstalled', 'Updated', 'UpdatedRebootRequired', 'UpToDate') { $goodCount++ }
        elseif ($app.Result -in 'Failed', 'Skipped') { $badCount++ }
    }
    $s.Apps = $Script:AppResults.ToArray()

    if     ($Script:Fatal)                                 { $overall = 'Failed' }
    elseif ($totalCount -gt 0 -and $badCount -eq 0)        { $overall = 'Success' }
    elseif ($goodCount -gt 0)                              { $overall = 'PartialSuccess' }
    else                                                   { $overall = 'Failed' }

    $s.OverallResult   = $overall
    $s.DurationSeconds = [math]::Round(((Get-Date) - $Script:StartTime).TotalSeconds, 1)

    # Reporting must never change the outcome: guard the console summary.
    try {
        Write-Host ''
        Write-Host '=== SUMMARY ===' -ForegroundColor Cyan
        Write-Host "Computer / Run As      : $($s.ComputerName) / $($s.RunAs)"
        Write-Host "Winget                 : $($s.WingetResolver) ($($s.WingetVersion)) $($s.WingetPath)"
        Write-Host "Logging                : $($s.Logging)"
        Write-Host "Scope                  : $($s.Scope)"
        Write-Host "Overall Result         : $overall"
        Write-Host "Reboot Required        : $($s.RebootRequired)"
        Write-Host "Duration (seconds)     : $($s.DurationSeconds)"
        Write-Host "Log File               : $($s.LogFile)"

        if ($totalCount -gt 0) {
            Write-Host ''
            Write-Host 'App Installation Results:' -ForegroundColor Cyan
            foreach ($app in $Script:AppResults) {
                Write-Host ('  - {0}: {1} (ExitCode={2}, RebootRequired={3}, {4}s)' -f $app.Id, $app.Result, $app.ExitCode, $app.RebootRequired, $app.DurationSeconds)
            }
        } else {
            Write-Host ''
            Write-Host 'No apps were processed.' -ForegroundColor Yellow
        }
    } catch {
        Write-Log WARN ("Could not print the console summary: {0}" -f $_.Exception.Message)
    }

    # Full JSON to the log, compact JSON to stdout (easy for RMM / log parsers).
    try {
        Write-ToLogFile ("`r`n=== JSON SUMMARY ===`r`n" + ($s | ConvertTo-Json -Depth 6))
        Write-Host ''
        Write-Host ('JSON_SUMMARY: ' + ($s | ConvertTo-Json -Depth 6 -Compress))
    } catch {
        Write-Log WARN "Could not serialize JSON summary: $($_.Exception.Message)"
    }

    # Optional NinjaOne custom fields (each attempt is logged by Set-NinjaFieldValue).
    if ($NinjaCustomField) {
        $status = '{0} {1}: {2} ok, {3} failed' -f $s.Mode, $overall, $goodCount, $badCount
        if ($s.RebootRequired) { $status += ' | reboot pending' }
        $status += ' | ' + (Get-Date -Format 'yyyy-MM-dd HH:mm')
        if ($status.Length -gt 200) { $status = $status.Substring(0, 200) }
        [void](Set-NinjaFieldValue -Name $NinjaCustomField -Value $status -Type 'Text')
    } else {
        Write-Log INFO 'No NinjaOne text field configured (-NinjaCustomField / WingetCustomField); skipping.'
    }

    if ($NinjaHtmlField) {
        try {
            $html = New-SummaryHtml -Overall $overall -GoodCount $goodCount -BadCount $badCount
            Write-Log INFO "Built HTML summary ($($html.Length) characters)."
            Write-ToLogFile ("`r`n=== HTML SUMMARY ===`r`n" + $html)
            [void](Set-NinjaFieldValue -Name $NinjaHtmlField -Value $html -Type 'WYSIWYG')
        } catch {
            Write-Log WARN "Failed to build or write the HTML summary: $($_.Exception.Message)"
        }
    } else {
        Write-Log INFO 'No NinjaOne WYSIWYG field configured (-NinjaHtmlField / WingetHtmlField); skipping.'
    }

    if     ($overall -eq 'Success')        { $code = 0 }
    elseif ($overall -eq 'PartialSuccess') { $code = 2 }
    else                                   { $code = 1 }
    if ($overall -eq 'Success' -and $RebootExitCode -and $s.RebootRequired) { $code = 3010 }

    Write-Log INFO "Exiting with code $code."
    return $code
}

#=============================================================================#
#                                    Main                                     #
#=============================================================================#

function Invoke-Main {
    $s = $Script:Summary

    Initialize-Logging -Directory $LogDirectory -RetentionDays $LogRetentionDays

    $elevated = Test-IsElevated
    $s.RunAs  = [Security.Principal.WindowsIdentity]::GetCurrent().Name

    Write-Log INFO "=== Winget app installer starting ==="
    Set-ParametersFromEnvironment
    Write-Log INFO "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)), 64-bit process: $([Environment]::Is64BitProcess), run as: $($s.RunAs), elevated: $elevated"
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        Write-Log WARN 'Running in a 32-bit PowerShell process on a 64-bit OS. Configure the RMM to use 64-bit PowerShell.'
    }
    if (-not $elevated -and $Scope -eq 'Machine') {
        Write-Log WARN 'Not running elevated; machine-scope installs will likely fail. Run as SYSTEM/Administrator or use -Scope User.'
    }

    if ($TotalTimeoutMinutes -gt 0) {
        $Script:Deadline = $Script:StartTime.AddMinutes($TotalTimeoutMinutes)
        Write-Log INFO "Overall deadline: $($Script:Deadline.ToString('yyyy-MM-dd HH:mm:ss'))"
    }

    # ---- App list (parameter, then NinjaOne script variable) ----
    Write-Log INFO "Mode: $Mode"

    $Script:UserFallbackActive = $false
    if ($Mode -eq 'Update' -and $UserFallback -ne 'Off') {
        if ([Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
            if ($elevated) {
                $Script:UserFallbackActive = $true
                Write-Log INFO "User-context fallback is enabled ($UserFallback): if the system context cannot find or update an app, winget is retried as the logged-on user."
            } else {
                Write-Log WARN 'User-context fallback needs elevation to create the temporary task; it is disabled.'
            }
        } else {
            Write-Log INFO 'Not running as SYSTEM, so the user-context fallback does not apply.'
        }
    }
    $validIds = New-Object System.Collections.Generic.List[string]

    if ($UpdateAll) {
        Write-Log INFO 'Update-all mode: any App IDs supplied are ignored.'
        if ($ExcludeIds.Count -gt 0) { Write-Log INFO "Excluded from update-all: $($ExcludeIds -join ', ')" }
        else                         { Write-Log INFO 'No exclusions are active.' }
    } else {
        $raw = $AppIDs
        if (-not $raw -and $env:AppIDs) {
            $raw = @($env:AppIDs)
            Write-Log INFO 'No -AppIDs parameter supplied; using the AppIDs environment variable.'
        }

        $ids = @(ConvertTo-AppIdList -Raw $raw)
        if ($ids.Count -eq 0) {
            Write-Log ERROR 'No App IDs provided. Pass -AppIDs "Id1,Id2", set the AppIDs script variable, or use -UpdateAll.'
            $Script:Fatal = $true
            return
        }

        foreach ($id in $ids) {
            if ($id -match '^[A-Za-z0-9][A-Za-z0-9._+\-]*$') {
                $validIds.Add($id)
            } else {
                $msg = "Invalid winget package ID format: '$id'"
                Write-Log ERROR $msg
                Add-AppSummary -Id $id -Result 'Failed' -ExitCode -1 -RebootRequired $false -Message $msg
            }
        }
        if ($validIds.Count -eq 0) {
            Write-Log ERROR 'No valid App IDs remain after validation.'
            $Script:Fatal = $true
            return
        }
        Write-Log INFO "Apps to process ($($validIds.Count)): $($validIds -join ', ')"
    }

    # ---- Winget resolution ----
    $s.WingetResolver = 'InProgress'
    $winget = $null
    foreach ($candidate in @(Get-WingetCandidates)) {
        Write-Log INFO "Testing winget candidate: $candidate"
        $version = Get-WingetVersion -Path $candidate
        if ($version) {
            $winget = $candidate
            $s.WingetVersion = $version
            break
        }
        Write-Log WARN "Candidate did not run successfully: $candidate"
    }

    if (-not $winget) {
        Write-Log ERROR 'No working winget executable was found (App Installer missing or broken for this account).'
        $s.WingetResolver = 'Failed'
        $Script:Fatal = $true
        return
    }
    $s.WingetResolver = 'Success'
    $s.WingetPath     = $winget
    Write-Log INFO "Using winget $($s.WingetVersion) at $winget"

    # ---- Update all: list what can be updated, then update each package on its own ----
    $expandedUpdateAll = $false
    $systemIds = New-Object System.Collections.Generic.List[string]

    if ($UpdateAll) {
        Write-Host ''
        Write-Log INFO '=== Checking which packages have updates available ==='
        $found = Get-AvailableUpdateIds -WingetPath $winget -AllowUnknown $IncludeUnknown.IsPresent -UpdateSource $Source

        if ($found.Ok) {
            $expandedUpdateAll = $true
            $excludedCount = 0
            foreach ($foundId in $found.Ids) {
                if ($ExcludeIds -contains $foundId) {
                    $excludedCount++
                    $msg = "Excluded: $foundId has an update available but is on the exclusion list."
                    Write-Log INFO $msg
                    Add-AppSummary -Id $foundId -Result 'Excluded' -ExitCode 0 -RebootRequired $false -Message $msg
                    continue
                }
                $validIds.Add($foundId)
                $systemIds.Add($foundId)
            }
            if ($systemIds.Count -eq 0) {
                if ($excludedCount -gt 0) { $msg = 'No updates to apply; every available update is on the exclusion list.' }
                else                      { $msg = 'No updates were available.' }
                Write-Log INFO $msg
                Add-AppSummary -Id '(all packages)' -Result 'UpToDate' -ExitCode 0 -RebootRequired $false -Message $msg
            } else {
                Write-Log INFO "Updates available for $($systemIds.Count) package(s): $($systemIds -join ', ')"
            }
        } else {
            Write-Log WARN "Could not read the list of available updates ($($found.Message))."
        }
    }

    # ---- Update all fallback (one winget upgrade --all run) ----
    if ($UpdateAll -and -not $expandedUpdateAll) {
        if ($ExcludeIds.Count -gt 0) {
            # "winget upgrade --all" has no exclude option, so running it would update excluded packages.
            $msg = "Failed: the update list could not be read, and the 'winget upgrade --all' fallback cannot honor the exclusion list ($($ExcludeIds -join ', ')), so nothing was updated. Re-run later, or pass -ExcludeIds none to allow the unfiltered fallback."
            Write-Log ERROR $msg
            Add-AppSummary -Id '(all packages)' -Result 'Failed' -ExitCode -1 -RebootRequired $false -Message $msg
            return
        }

        Write-Log WARN "Falling back to a single 'winget upgrade --all' run, which has no per-app detail."
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Write-Host ''
        Write-Log INFO '=== Updating all packages (winget upgrade --all) ==='

        try {
            $r = Invoke-WingetUpdateAll -WingetPath $winget -AllowUnknown $IncludeUnknown.IsPresent `
                    -UpdateSource $Source -TimeoutMs ($UpdateAllTimeoutMinutes * 60000)

            if ($r.Success) {
                if ($r.AlreadyInstalled) {
                    $result = 'UpToDate'
                    $msg = "No updates were available. $($r.Message)"
                } elseif ($r.RebootRequired) {
                    $result = 'UpdatedRebootRequired'
                    $msg = "Update run finished (reboot required). $($r.Message)"
                } else {
                    $result = 'Updated'
                    $msg = "Update run finished. $($r.Message)"
                }
                Write-Log INFO $msg
            } else {
                $result = 'Failed'
                $msg = "Failed: winget upgrade --all did not complete cleanly. $($r.Message)"
                Write-Log ERROR $msg
            }

            Add-AppSummary -Id '(all packages)' -Result $result -ExitCode $r.ExitCode -RebootRequired ([bool]$r.RebootRequired) -Message $msg -DurationSeconds $sw.Elapsed.TotalSeconds

            # Second pass as the logged-on user: picks up per-user installs that SYSTEM cannot see.
            $userPass = $false
            $why = ''
            if ($Script:UserFallbackActive) {
                if ($UserFallback -eq 'Always') {
                    $userPass = $true
                    $why = 'requested with -UserFallback Always'
                } elseif ((-not $r.Success) -and (Test-UserFallbackEligible -ExitCode $r.ExitCode)) {
                    $userPass = $true
                    $why = 'the system-context run did not complete cleanly'
                }
            }

            if ($userPass) {
                Write-Host ''
                Write-Log INFO "=== Update-all pass in the logged-on user's context ($why) ==="
                $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
                $u = Invoke-WingetAsUser -UpArgs (Get-UpdateAllArgs -AllowUnknown $IncludeUnknown.IsPresent -UpdateSource $Source) `
                        -CheckInstalled $false -TimeoutMs ($UpdateAllTimeoutMinutes * 60000)
                Write-ProcessOutput -Result $u

                if ($u.Attempted) {
                    if ($u.Success) {
                        if ($u.AlreadyInstalled) {
                            $uResult = 'UpToDate'
                            $uMsg = "No user-context updates were available. $($u.Message)"
                        } elseif ($u.RebootRequired) {
                            $uResult = 'UpdatedRebootRequired'
                            $uMsg = "User-context update run finished (reboot required). $($u.Message)"
                        } else {
                            $uResult = 'Updated'
                            $uMsg = "User-context update run finished. $($u.Message)"
                        }
                        Write-Log INFO $uMsg
                    } else {
                        $uResult = 'Failed'
                        $uMsg = "Failed: user-context winget upgrade --all did not complete cleanly. $($u.Message)"
                        Write-Log ERROR $uMsg
                    }
                    Add-AppSummary -Id '(all packages - user)' -Result $uResult -ExitCode $u.ExitCode -RebootRequired ([bool]$u.RebootRequired) -Message $uMsg -DurationSeconds $sw2.Elapsed.TotalSeconds -Context 'User'
                } else {
                    $uMsg = "The user-context update pass did not run: $($u.Message)"
                    Write-Log WARN $uMsg
                    Add-AppSummary -Id '(all packages - user)' -Result 'NotRun' -ExitCode 0 -RebootRequired $false -Message $uMsg -DurationSeconds $sw2.Elapsed.TotalSeconds -Context 'User'
                }
            }
        }
        catch {
            $msg = "Unhandled error during update-all: $($_.Exception.Message)"
            Write-Log ERROR $msg
            Add-AppSummary -Id '(all packages)' -Result 'Failed' -ExitCode -1 -RebootRequired $false -Message $msg -DurationSeconds $sw.Elapsed.TotalSeconds
        }
        return
    }

    # ---- Per-app loop (Install or Update) ----
    foreach ($appId in $validIds) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()

        if ($Script:Deadline -and (Get-Date) -gt $Script:Deadline) {
            $msg = 'Skipped: overall timeout reached before this app was started.'
            Write-Log WARN "$appId - $msg"
            Add-AppSummary -Id $appId -Result 'Skipped' -ExitCode -2 -RebootRequired $false -Message $msg
            continue
        }

        Write-Host ''
        Write-Log INFO "=== Processing App ID: $appId ($Mode) ==="

        try {
            $state = Get-AppInstallState -WingetPath $winget -AppId $appId -TimeoutMs ($CheckTimeoutMinutes * 60000)

            if ($Mode -eq 'Install') {
                if ($state -eq 'Installed') {
                    $msg = "App $appId is already installed. Skipping installation."
                    Write-Log INFO $msg
                    Add-AppSummary -Id $appId -Result 'AlreadyInstalled' -ExitCode 0 -RebootRequired $false -Message $msg -DurationSeconds $sw.Elapsed.TotalSeconds
                    continue
                }
                if ($state -eq 'Unknown') {
                    Write-Log WARN "Could not determine whether $appId is installed; proceeding with install."
                }
            }
            else {
                if ($state -eq 'NotInstalled') {
                    $msg = "App $appId is not installed; nothing to update (use -Mode Install to install it)."

                    if ($Script:UserFallbackActive) {
                        Write-Log INFO "$appId was not found in the system context; checking the logged-on user's apps."
                        $u = Invoke-WingetAsUser -UpArgs (Get-UpdateArgs -AppId $appId -AllowUnknown $IncludeUnknown.IsPresent -UpdateSource $Source -ForceUpdate $Force.IsPresent) `
                                -AppId $appId -CheckInstalled $true -TimeoutMs ($InstallTimeoutMinutes * 60000)
                        Write-ProcessOutput -Result $u

                        if ($u.Attempted -and $u.State -ne 'NotInstalled') {
                            $ur = New-UpdateResult -AppId $appId -Outcome $u -Context 'User'
                            if ($ur.Success) { Write-Log INFO $ur.Message } else { Write-Log ERROR $ur.Message }
                            Add-AppSummary -Id $appId -Result $ur.Result -ExitCode $u.ExitCode -RebootRequired ([bool]$u.RebootRequired) -Message $ur.Message -DurationSeconds $sw.Elapsed.TotalSeconds -Context 'User'
                            continue
                        }

                        if ($u.Attempted) { $msg = "App $appId is not installed (checked the system and the logged-on user); nothing to update." }
                        else              { $msg = "$msg (User-context check unavailable: $($u.Message))" }
                    }

                    Write-Log INFO $msg
                    Add-AppSummary -Id $appId -Result 'NotInstalled' -ExitCode 0 -RebootRequired $false -Message $msg -DurationSeconds $sw.Elapsed.TotalSeconds
                    continue
                }
                if ($state -eq 'Unknown') {
                    Write-Log WARN "Could not determine whether $appId is installed; attempting the update anyway."
                }
            }

            $r = Invoke-WingetWithRetry -WingetPath $winget -AppId $appId -Operation $Mode `
                    -AllowUnknown $IncludeUnknown.IsPresent `
                    -InstallScope $Scope -AllowScopeFallback (-not $NoScopeFallback.IsPresent) `
                    -ForceInstall $Force.IsPresent -InstallSource $Source `
                    -Retries $MaxRetries -DelaySeconds $RetryDelaySeconds `
                    -TimeoutMs ($InstallTimeoutMinutes * 60000)

            $context = 'System'
            if ($Mode -eq 'Update' -and $Script:UserFallbackActive -and (-not $r.Success) -and (Test-UserFallbackEligible -ExitCode $r.ExitCode)) {
                Write-Log WARN "System-context update of $appId failed ($($r.Message)). Retrying in the logged-on user's context."
                $u = Invoke-WingetAsUser -UpArgs (Get-UpdateArgs -AppId $appId -AllowUnknown $IncludeUnknown.IsPresent -UpdateSource $Source -ForceUpdate $Force.IsPresent) `
                        -AppId $appId -CheckInstalled $true -TimeoutMs ($InstallTimeoutMinutes * 60000)
                Write-ProcessOutput -Result $u

                if ($u.Attempted -and $u.State -eq 'Installed') {
                    if ($u.Success) {
                        $r = $u
                        $context = 'User'
                    } else {
                        $r = [pscustomobject]@{ Success = $false; ExitCode = $r.ExitCode; RebootRequired = $false; AlreadyInstalled = $false; Message = "System: $($r.Message); User: $($u.Message)" }
                    }
                } else {
                    $r = [pscustomobject]@{ Success = $false; ExitCode = $r.ExitCode; RebootRequired = $false; AlreadyInstalled = $false; Message = "$($r.Message); user-context fallback did not help: $($u.Message)" }
                }
            }

            if ($r.Success) {
                if ($Mode -eq 'Update') {
                    $ur = New-UpdateResult -AppId $appId -Outcome $r -Context $context
                    $result = $ur.Result
                    $msg = $ur.Message
                } else {
                    if ($r.AlreadyInstalled) {
                        $result = 'AlreadyInstalled'
                        $msg = "$appId is already installed ($($r.Message))."
                    } elseif ($r.RebootRequired) {
                        $result = 'SuccessRebootRequired'
                        $msg = "Success (reboot required): $appId installed. $($r.Message)"
                    } else {
                        $result = 'Success'
                        $msg = "Success: $appId installed. $($r.Message)"
                    }
                }
                Write-Log INFO $msg
            } else {
                $result = 'Failed'
                if ($Mode -eq 'Update') { $verb = 'update' } else { $verb = 'installation' }
                $msg = "Failed: $appId $verb failed. $($r.Message)"
                Write-Log ERROR $msg
            }

            Add-AppSummary -Id $appId -Result $result -ExitCode $r.ExitCode -RebootRequired ([bool]$r.RebootRequired) -Message $msg -DurationSeconds $sw.Elapsed.TotalSeconds -Context $context
        }
        catch {
            $msg = "Unhandled error while processing ${appId}: $($_.Exception.Message)"
            Write-Log ERROR $msg
            Add-AppSummary -Id $appId -Result 'Failed' -ExitCode -1 -RebootRequired $false -Message $msg -DurationSeconds $sw.Elapsed.TotalSeconds
        }
    }

    # ---- Update all, user-context pass: per-user installs that SYSTEM cannot see ----
    if ($expandedUpdateAll -and $Script:UserFallbackActive -and $UserFallback -eq 'Always') {
        Write-Host ''
        Write-Log INFO "=== Update-all pass in the logged-on user's context ==="

        $ul = Invoke-WingetAsUser -UpArgs (Get-UpgradeListArgs -AllowUnknown $IncludeUnknown.IsPresent -UpdateSource $Source) -CheckInstalled $false -TimeoutMs 180000

        if (-not $ul.Attempted) {
            $uMsg = "The user-context update pass did not run: $($ul.Message)"
            Write-Log WARN $uMsg
            Add-AppSummary -Id '(all packages - user)' -Result 'NotRun' -ExitCode 0 -RebootRequired $false -Message $uMsg -Context 'User'
        } else {
            Write-ProcessOutput -Result $ul
            $ulist = Convert-UpgradeListResult -Result $ul

            if (-not $ulist.Ok) {
                $uMsg = "Could not read the user's list of available updates: $($ulist.Message)"
                Write-Log WARN $uMsg
                Add-AppSummary -Id '(all packages - user)' -Result 'NotRun' -ExitCode 0 -RebootRequired $false -Message $uMsg -Context 'User'
            } else {
                $userIds = New-Object System.Collections.Generic.List[string]
                foreach ($candidate in $ulist.Ids) {
                    if ($ExcludeIds -contains $candidate) {
                        Write-Log INFO "Excluded (user context): $candidate is on the exclusion list."
                        continue
                    }
                    if (-not ($systemIds -contains $candidate)) { $userIds.Add($candidate) }   # already handled above
                }

                if ($userIds.Count -eq 0) {
                    $uMsg = 'No additional user-context updates were available.'
                    Write-Log INFO $uMsg
                    Add-AppSummary -Id '(all packages - user)' -Result 'UpToDate' -ExitCode 0 -RebootRequired $false -Message $uMsg -Context 'User'
                } else {
                    Write-Log INFO "User-context updates available for $($userIds.Count) package(s): $($userIds -join ', ')"
                    foreach ($userAppId in $userIds) {
                        $sw3 = [System.Diagnostics.Stopwatch]::StartNew()

                        if ($Script:Deadline -and (Get-Date) -gt $Script:Deadline) {
                            Add-AppSummary -Id $userAppId -Result 'Skipped' -ExitCode -2 -RebootRequired $false -Message 'Skipped: overall timeout reached before this app was started.' -Context 'User'
                            continue
                        }

                        Write-Log INFO "=== Processing App ID: $userAppId (Update, user context) ==="
                        $u = Invoke-WingetAsUser -UpArgs (Get-UpdateArgs -AppId $userAppId -AllowUnknown $IncludeUnknown.IsPresent -UpdateSource $Source -ForceUpdate $Force.IsPresent) `
                                -AppId $userAppId -CheckInstalled $false -TimeoutMs ($InstallTimeoutMinutes * 60000)
                        Write-ProcessOutput -Result $u

                        if ($u.Attempted) {
                            $ur = New-UpdateResult -AppId $userAppId -Outcome $u -Context 'User'
                            if ($ur.Success) { Write-Log INFO $ur.Message } else { Write-Log ERROR $ur.Message }
                            Add-AppSummary -Id $userAppId -Result $ur.Result -ExitCode $u.ExitCode -RebootRequired ([bool]$u.RebootRequired) -Message $ur.Message -DurationSeconds $sw3.Elapsed.TotalSeconds -Context 'User'
                        } else {
                            $uMsg = "The user-context update did not run: $($u.Message)"
                            Write-Log WARN $uMsg
                            Add-AppSummary -Id $userAppId -Result 'NotRun' -ExitCode 0 -RebootRequired $false -Message $uMsg -DurationSeconds $sw3.Elapsed.TotalSeconds -Context 'User'
                        }
                    }
                }
            }
        }
    }
}

$exitCode = 1
try {
    Invoke-Main
}
catch {
    $Script:Fatal = $true
    Write-Log ERROR ("Unhandled exception: {0}" -f $_.Exception.Message)
    Write-ToLogFile ([string]$_.ScriptStackTrace)
}
finally {
    try {
        $runResult = @(Complete-Run)
        if ($runResult.Count -gt 0) { $exitCode = [int]$runResult[-1] } else { $exitCode = Get-FallbackExitCode }
    } catch {
        $details = 'Summary step failed: {0}{1}{2}' -f $_.Exception.Message, [Environment]::NewLine, [string]$_.ScriptStackTrace
        Write-Host $details -ForegroundColor Red
        Write-ToLogFile $details
        $exitCode = Get-FallbackExitCode
        Write-Host "Using exit code $exitCode derived from the app results."
    }
}

exit $exitCode
