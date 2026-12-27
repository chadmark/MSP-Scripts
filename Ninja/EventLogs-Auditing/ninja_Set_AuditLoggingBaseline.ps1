<#
.SYNOPSIS
    Applies a role-aware Windows audit policy and event log baseline for forensic visibility
    on workstations, member servers and domain controllers.

.DESCRIPTION
    Replaces the old onboarding logging snippet (Limit-EventLog + a short auditpol list).
    Detects the machine role (Workstation / Server / DomainController) from Win32_OperatingSystem
    ProductType, or uses the roleOverride variable, then:

      1. Forces subcategory audit settings to override legacy category settings
         (SCENoApplyLegacyAuditPolicy = 1).
      2. Sets advanced audit subcategories by GUID (locale independent) to a per-role
         desired state, based on Microsoft's audit policy recommendations and ASD's
         Windows Event Logging guidance. Noisy subcategories that bury useful history
         (Filtering Platform Connection, Filtering Platform Policy Change) are turned off.
         Removable Storage is workstation-only.
      3. Turns on command-line capture for process creation events (4688).
      4. Turns on PowerShell Script Block Logging (4104). Invocation logging stays off (noise).
      5. Raises event log sizes per role using EventLogConfiguration (works on classic AND
         modern channels; Limit-EventLog only works on classic logs). Never shrinks a log.
         Skips a log whose size is set by GPO. Enables Task Scheduler Operational history.
         Logs that don't exist on the machine (DNS Server, Defender, Sysmon...) are skipped.
      6. Verifies: reads the audit policy back, starts a marked test process and confirms a
         4688 event with its command line was written.
      7. Reports how many days each key log currently holds and a projected coverage at its
         new size, so noisy servers can be tuned with securityLogSizeMB.

    auditOnly mode makes no configuration changes and reports COMPLIANT or DRIFT (exit 1 on drift), so the
    same script can run weekly as a drift check.

    Domain-joined machines: if any GPO applies Advanced Audit Policy, Windows clears local
    audit settings and applies the GPO's at the next refresh. The script warns when it finds
    such a GPO. Put the same settings in that GPO, or schedule this script to re-apply.

.NOTES
    Author:      Chad Markley / Markley Technologies
    Last Edit:   12-26-2026
    GitHub:      MSP-Scripts/Ninja/EventLogs-Auditing/ninja_Set_AuditLoggingBaseline.ps1
    Environment: NinjaOne RMM, runs as SYSTEM
    Requires:    Windows 10/11 or Server 2016+ (2012 R2 best effort), Windows PowerShell 5.1
    Version:     1.2
    Ninja Note:  Script variables (all optional):
                   auditOnly          (Checkbox)   - report only, no changes. Default unchecked.
                   roleOverride       (Drop-down)  - Auto | Workstation | Server | DomainController.
                                                     Default Auto.
                   securityLogSizeMB  (Integer)    - overrides the role default Security log size.
                                                     Blank/0 = role default (WS 1024, Server 2048,
                                                     DC 4000). Max 4000.
                   auditFirewallDrops (Checkbox)   - logs blocked connections (5157) via Filtering
                                                     Platform Connection = Failure. Default unchecked.
                   statusFieldName    (String)     - Text custom field for the one-line result,
                                                     e.g. eventLoggingStatus.
                   htmlFieldName      (String)     - WYSIWYG custom field for the HTML report,
                                                     e.g. eventLoggingConfigurationReport.
                 Run As: System. 64-bit Windows PowerShell 5.1. Timeout: 5 minutes.
                 Usage: Run with auditOnly checked for compliance/drift checks; uncheck to
                        apply the baseline on workstations and member servers. On DCs managed
                        by the audit baseline GPO, use auditOnly to verify for drift.

.CHANGELOG
    1.2 - 12-26-2026 - Fixed role-specific event log indexing and Task Scheduler enable flag; added version reporting to console and status/HTML reports, including failure status.
    1.1 - 12-24-2026 - An unhandled error now reports the script line, the code on that line,
                       the exception type and the steps completed before it, in the output and
                       in the status field. Fixed "Specified cast is not valid." on domain
                       controllers: the GPO check read every value in the GP history keys with
                       Get-ItemProperty; it now reads only DisplayName/GPOName, and a read error
                       there is a WARN instead of failing the whole run.
    1.0 - 12-09-2026 - Initial release. Role-aware audit policy by GUID, command-line 4688,
                       script block logging, per-role log sizes via EventLogConfiguration,
                       live 4688 test, coverage report, auditOnly drift mode, GPO warning.

.LINK
    https://github.com/chadmark/MSP-Scripts
#>

#region 64-bit relaunch
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}
#endregion

#region Helpers
function Get-NinjaBool {
    param([string]$Name, [bool]$Default = $false)
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    try { return [System.Convert]::ToBoolean($v.Trim()) } catch { return $Default }
}

function Get-NinjaInt {
    param([string]$Name, [int]$Default = 0)
    $v = [Environment]::GetEnvironmentVariable($Name)
    $n = 0
    if (-not [string]::IsNullOrWhiteSpace($v) -and [int]::TryParse($v.Trim(), [ref]$n)) { return $n }
    return $Default
}

function Get-NinjaString {
    param([string]$Name, [string]$Default = '')
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}

function Set-NinjaField {
    # Always reports what happened, so a missing field name or a rejected write shows up in the Ninja output.
    param([string]$Name, [string]$Value, [string]$Purpose = 'value', [switch]$Piped)
    if ([string]::IsNullOrWhiteSpace($Name)) {
        Write-Output "Field: $Purpose not written (no field name set in the script variable)."
        return
    }
    if (-not (Get-Command Ninja-Property-Set -ErrorAction SilentlyContinue)) {
        Write-Output "Field: WARN Ninja cmdlets not available; '$Name' not written."
        return
    }
    try {
        if ($Piped -and (Get-Command Ninja-Property-Set-Piped -ErrorAction SilentlyContinue)) {
            $out = $Value | Ninja-Property-Set-Piped -Name $Name 2>&1
        } else {
            $out = Ninja-Property-Set -Name $Name -Value $Value 2>&1
        }
        $msg = ($out | Out-String).Trim()
        if ($msg) { Write-Output "Field: WARN '$Name' ($Purpose) returned: $msg" }
        else      { Write-Output "Field: $Purpose written to '$Name' ($($Value.Length) characters)." }
    } catch {
        Write-Output "Field: WARN could not write '$Name' ($Purpose): $($_.Exception.Message)"
    }
}

$script:Rows = New-Object System.Collections.Generic.List[object]
function Add-Row {
    param([string]$Status, [string]$Area, [string]$Item, [string]$Detail)
    $script:Rows.Add([PSCustomObject]@{ Status = $Status; Area = $Area; Item = $Item; Detail = $Detail })
}

function ConvertTo-AuditText {
    param($Value)
    switch ($Value) {
        0 { 'No Auditing' } 1 { 'Success' } 2 { 'Failure' } 3 { 'Success and Failure' } default { 'Unknown' }
    }
}

function Get-AuditState {
    # auditpol /backup gives a numeric "Setting Value" column (0-3), which avoids localized text.
    $map = @{}
    $tmp = Join-Path $env:TEMP ("auditpol_{0}.csv" -f [guid]::NewGuid().ToString('N'))
    try {
        & auditpol.exe /backup /file:"$tmp" | Out-Null
        if (Test-Path $tmp) {
            Get-Content $tmp | Select-Object -Skip 1 |
                ConvertFrom-Csv -Header 'Machine', 'Target', 'Subcategory', 'Guid', 'Inclusion', 'Exclusion', 'Value' |
                Where-Object { $_.Guid -match '^\{?[0-9A-Fa-f-]{36}\}?$' } |
                ForEach-Object {
                    $n = 0
                    if ([int]::TryParse("$($_.Value)", [ref]$n)) { $map[$_.Guid.Trim('{}').ToUpper()] = $n }
                }
        }
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
    return $map
}

function Set-RegDword {
    param([string]$Path, [string]$Name, [int]$Value, [string]$Label)
    $current = $null
    try { $current = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop).$Name } catch { }
    if ($current -eq $Value) {
        Add-Row 'PASS' 'Registry' $Label "Already $Value"
        return $true
    }
    if ($script:AuditOnly) {
        Add-Row 'DRIFT' 'Registry' $Label "Is '$current', expected $Value"
        $script:Drift++
        return $false
    }
    try {
        if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType DWord -Force | Out-Null
        Add-Row 'CHANGED' 'Registry' $Label "Set to $Value (was '$current')"
        $script:Changed++
        return $true
    } catch {
        Add-Row 'FAIL' 'Registry' $Label $_.Exception.Message
        $script:Failed++
        return $false
    }
}

function Get-LogCoverage {
    # Days of history the log holds now, and a projection at its configured max size.
    param([string]$LogName)
    try {
        $cfg = Get-WinEvent -ListLog $LogName -ErrorAction Stop
    } catch { return $null }
    $oldest  = Get-WinEvent -LogName $LogName -MaxEvents 1 -Oldest -ErrorAction SilentlyContinue
    $ageDays = if ($oldest) { ((Get-Date) - $oldest.TimeCreated).TotalDays } else { 0 }
    $fill    = 0
    if ($cfg.MaximumSizeInBytes -gt 0 -and $cfg.FileSize) { $fill = [double]$cfg.FileSize / $cfg.MaximumSizeInBytes }
    $projected = $null
    if ($fill -ge 0.95) { $projected = $ageDays }
    elseif ($fill -gt 0.01 -and $ageDays -ge 0.25) { $projected = $ageDays / $fill }
    [PSCustomObject]@{
        Log       = $LogName
        MaxMB     = [math]::Round($cfg.MaximumSizeInBytes / 1MB)
        UsedMB    = if ($cfg.FileSize) { [math]::Round($cfg.FileSize / 1MB) } else { 0 }
        FillPct   = [math]::Round($fill * 100)
        AgeDays   = [math]::Round($ageDays, 1)
        Projected = if ($null -ne $projected) { [math]::Round($projected) } else { $null }
    }
}
#endregion

#region Settings
$script:Version    = '1.2'
$script:AuditOnly  = Get-NinjaBool   'auditOnly'          $false
$roleOverride      = Get-NinjaString 'roleOverride'       'Auto'
$secLogOverrideMB  = Get-NinjaInt    'securityLogSizeMB'  0
$auditFwDrops      = Get-NinjaBool   'auditFirewallDrops' $false
$statusFieldName   = Get-NinjaString 'statusFieldName'    ''
$htmlFieldName     = Get-NinjaString 'htmlFieldName'      ''

$script:Changed = 0
$script:Drift   = 0
$script:Failed  = 0
$guidSuffix     = '-69AE-11D9-BED3-505054503030'

# Audit plan. Setting codes: 0 = No Auditing, 1 = Success, 2 = Failure, 3 = Success and Failure.
# $null = leave this role untouched. Columns: Name, GUID prefix, Workstation, Server, DomainController.
$fwConn = if ($auditFwDrops) { 2 } else { 0 }
$auditDefs = @(
    # Account Logon
    @('Credential Validation',              '0CCE923F', 3,     3,     3),
    @('Kerberos Authentication Service',    '0CCE9242', $null, $null, 3),
    @('Kerberos Service Ticket Operations', '0CCE9240', $null, $null, 3),
    # Account Management
    @('Computer Account Management',        '0CCE9236', $null, $null, 3),
    @('Other Account Management Events',    '0CCE923A', 3,     3,     3),
    @('Security Group Management',          '0CCE9237', 3,     3,     3),
    @('User Account Management',            '0CCE9235', 3,     3,     3),
    # Detailed Tracking
    @('Plug and Play Events',               '0CCE9248', 1,     1,     1),
    @('Process Creation',                   '0CCE922B', 1,     1,     1),
    @('Process Termination',                '0CCE922C', $null, 1,     1),
    # DS Access
    @('Directory Service Access',           '0CCE923B', $null, $null, 2),
    @('Directory Service Changes',          '0CCE923C', $null, $null, 1),
    # Logon/Logoff
    @('Account Lockout',                    '0CCE9217', 3,     3,     3),
    @('Group Membership',                   '0CCE9249', 1,     1,     1),
    @('Logoff',                             '0CCE9216', 1,     1,     1),
    @('Logon',                              '0CCE9215', 3,     3,     3),
    @('Other Logon/Logoff Events',          '0CCE921C', 3,     3,     3),
    @('Special Logon',                      '0CCE921B', 3,     3,     3),
    # Object Access
    @('File Share',                         '0CCE9224', $null, 3,     2),
    @('Filtering Platform Connection',      '0CCE9226', $fwConn, $fwConn, $fwConn),
    @('Other Object Access Events',         '0CCE9227', 3,     3,     3),
    @('Removable Storage',                  '0CCE9245', 3,     0,     0),
    # Policy Change
    @('Audit Policy Change',                '0CCE922F', 3,     3,     3),
    @('Authentication Policy Change',       '0CCE9230', 1,     1,     1),
    @('Filtering Platform Policy Change',   '0CCE9233', 0,     0,     0),
    @('MPSSVC Rule-Level Policy Change',    '0CCE9232', 1,     1,     1),
    # System
    @('IPsec Driver',                       '0CCE9213', 3,     3,     3),
    @('Other System Events',                '0CCE9214', 3,     3,     3),
    @('Security State Change',              '0CCE9210', 3,     3,     3),
    @('Security System Extension',          '0CCE9211', 3,     3,     3),
    @('System Integrity',                   '0CCE9212', 3,     3,     3)
)

# Log plan (MB). Columns: Log name, Workstation, Server, DomainController, enable if disabled.
# $null = skip for that role. Logs that don't exist on the machine are skipped.
$logDefs = @(
    @('Security',                                                                1024,  2048,  4000,  $false),
    @('System',                                                                  256,   256,   256,   $false),
    @('Application',                                                             256,   256,   256,   $false),
    @('Windows PowerShell',                                                      256,   256,   256,   $false),
    @('Microsoft-Windows-PowerShell/Operational',                                512,   512,   512,   $false),
    @('Microsoft-Windows-TaskScheduler/Operational',                             128,   128,   128,   $true),
    @('Microsoft-Windows-TerminalServices-LocalSessionManager/Operational',      64,    128,   128,   $false),
    @('Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational',  64,    128,   128,   $false),
    @('Microsoft-Windows-Windows Defender/Operational',                          128,   128,   128,   $false),
    @('Microsoft-Windows-WMI-Activity/Operational',                              64,    128,   128,   $false),
    @('Microsoft-Windows-Windows Firewall With Advanced Security/Firewall',      64,    128,   128,   $false),
    @('Microsoft-Windows-WinRM/Operational',                                     64,    128,   128,   $false),
    @('Microsoft-Windows-Bits-Client/Operational',                               64,    64,    64,    $false),
    @('Microsoft-Windows-CodeIntegrity/Operational',                             64,    64,    64,    $false),
    @('Microsoft-Windows-SMBServer/Security',                                    $null, 128,   128,   $false),
    @('Microsoft-Windows-Sysmon/Operational',                                    512,   1024,  1024,  $false),
    @('Directory Service',                                                       $null, $null, 1024,  $false),
    @('DNS Server',                                                              $null, $null, 256,   $false)
)

# Classic logs whose size can be set by GPO (Administrative Templates > Event Log Service)
$gpoSizeKeys = @{
    'Security'    = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\EventLog\Security'
    'System'      = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\EventLog\System'
    'Application' = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\EventLog\Application'
}
#endregion

try {
    #region Role
    $os = Get-CimInstance Win32_OperatingSystem
    $detectedRole = switch ($os.ProductType) { 1 { 'Workstation' } 2 { 'DomainController' } default { 'Server' } }
    $role = if ($roleOverride -in 'Workstation', 'Server', 'DomainController') { $roleOverride } else { $detectedRole }
    $roleIndex = @{ 'Workstation' = 2; 'Server' = 3; 'DomainController' = 4 }[$role]
    $logRoleIndex = @{ 'Workstation' = 1; 'Server' = 2; 'DomainController' = 3 }[$role]
    $cs = Get-CimInstance Win32_ComputerSystem
    $domainJoined = [bool]$cs.PartOfDomain

    Write-Output "Audit logging baseline v$($script:Version) - $env:COMPUTERNAME | Role: $role (detected $detectedRole) | Domain joined: $domainJoined | Audit only: $($script:AuditOnly)"
    Write-Output "OS: $($os.Caption) $($os.Version)"
    Write-Output ''
    #endregion

    #region 1. Force subcategory settings + command line + script block logging
    Set-RegDword -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' -Name 'SCENoApplyLegacyAuditPolicy' -Value 1 `
        -Label 'Force subcategory audit settings' | Out-Null
    Set-RegDword -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\Audit' -Name 'ProcessCreationIncludeCmdLine_Enabled' -Value 1 `
        -Label 'Command line in 4688' | Out-Null
    Set-RegDword -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging' -Name 'EnableScriptBlockLogging' -Value 1 `
        -Label 'PowerShell script block logging' | Out-Null
    #endregion

    #region 2. Advanced audit policy
    $plan = foreach ($d in $auditDefs) {
        $want = $d[$roleIndex]
        if ($null -ne $want) {
            [PSCustomObject]@{ Name = $d[0]; Guid = ($d[1] + $guidSuffix).ToUpper(); Want = [int]$want }
        }
    }

    $before = Get-AuditState
    foreach ($p in $plan) {
        $have = if ($before.ContainsKey($p.Guid)) { $before[$p.Guid] } else { 0 }
        if ($have -eq $p.Want) { continue }
        if ($script:AuditOnly) { continue }   # drift is reported after the read-back below
        $s = if ($p.Want -band 1) { 'enable' } else { 'disable' }
        $f = if ($p.Want -band 2) { 'enable' } else { 'disable' }
        $out = & auditpol.exe /set /subcategory:"{$($p.Guid)}" /success:$s /failure:$f 2>&1
        if ($LASTEXITCODE -ne 0) {
            Add-Row 'FAIL' 'Audit policy' $p.Name "auditpol exit $LASTEXITCODE : $(($out | Out-String).Trim())"
            $script:Failed++
        }
    }

    $after = Get-AuditState
    foreach ($p in $plan) {
        $had  = if ($before.ContainsKey($p.Guid)) { $before[$p.Guid] } else { 0 }
        $have = if ($after.ContainsKey($p.Guid))  { $after[$p.Guid] }  else { 0 }
        if ($script:Rows | Where-Object { $_.Area -eq 'Audit policy' -and $_.Item -eq $p.Name -and $_.Status -eq 'FAIL' }) { continue }
        if ($have -eq $p.Want -and $had -eq $p.Want) {
            Add-Row 'PASS' 'Audit policy' $p.Name (ConvertTo-AuditText $have)
        } elseif ($have -eq $p.Want) {
            Add-Row 'CHANGED' 'Audit policy' $p.Name "$(ConvertTo-AuditText $had) -> $(ConvertTo-AuditText $have)"
            $script:Changed++
        } elseif ($script:AuditOnly) {
            Add-Row 'DRIFT' 'Audit policy' $p.Name "Is $(ConvertTo-AuditText $have), expected $(ConvertTo-AuditText $p.Want)"
            $script:Drift++
        } else {
            Add-Row 'FAIL' 'Audit policy' $p.Name "Is $(ConvertTo-AuditText $have) after set, expected $(ConvertTo-AuditText $p.Want)"
            $script:Failed++
        }
    }
    #endregion

    #region 3. Event log sizes
    foreach ($l in $logDefs) {
        $name     = $l[0]
        $targetMB = $l[$logRoleIndex]
        $enable   = [bool]$l[4]
        if ($name -eq 'Security' -and $secLogOverrideMB -gt 0) {
            $targetMB = [math]::Min($secLogOverrideMB, 4000)
            if ($secLogOverrideMB -gt 4000) { Add-Row 'WARN' 'Event log' $name "securityLogSizeMB $secLogOverrideMB capped at 4000" }
        }
        if ($null -eq $targetMB) { continue }

        try {
            $cfg = Get-WinEvent -ListLog $name -ErrorAction Stop
        } catch {
            continue   # log not present on this machine (role/feature not installed)
        }

        $targetBytes = [int64]$targetMB * 1MB
        $notes  = New-Object System.Collections.Generic.List[string]
        $needs  = $false

        if ($enable -and -not $cfg.IsEnabled) { $needs = $true; $notes.Add('enable log') }

        $gpoManaged = $false
        if ($gpoSizeKeys.ContainsKey($name)) {
            try { $gpoManaged = $null -ne (Get-ItemProperty -Path $gpoSizeKeys[$name] -Name MaxSize -ErrorAction Stop).MaxSize } catch { }
        }

        $curMB = [math]::Round($cfg.MaximumSizeInBytes / 1MB)
        if ($cfg.MaximumSizeInBytes -lt $targetBytes) {
            if ($gpoManaged) {
                Add-Row 'WARN' 'Event log' $name "Size set by GPO ($curMB MB); target $targetMB MB. Change it in the GPO."
            } else {
                $needs = $true
                $notes.Add("$curMB MB -> $targetMB MB")
            }
        }

        if ($cfg.LogMode -ne 'Circular') {
            Add-Row 'INFO' 'Event log' $name "LogMode is $($cfg.LogMode) (not overwrite). Left as is; check disk space if it archives."
        }

        if (-not $needs) {
            if (-not ($script:Rows | Where-Object { $_.Item -eq $name -and $_.Status -eq 'WARN' })) {
                Add-Row 'PASS' 'Event log' $name "$curMB MB$(if ($cfg.IsEnabled) { '' } else { ', disabled' })"
            }
            continue
        }

        if ($script:AuditOnly) {
            Add-Row 'DRIFT' 'Event log' $name ($notes -join '; ')
            $script:Drift++
            continue
        }

        try {
            if ($enable -and -not $cfg.IsEnabled) { $cfg.IsEnabled = $true }
            if ($cfg.MaximumSizeInBytes -lt $targetBytes -and -not $gpoManaged) { $cfg.MaximumSizeInBytes = $targetBytes }
            $cfg.SaveChanges()
            Add-Row 'CHANGED' 'Event log' $name ($notes -join '; ')
            $script:Changed++
        } catch {
            Add-Row 'FAIL' 'Event log' $name $_.Exception.Message
            $script:Failed++
        }
    }
    #endregion

    #region 4. GPO warning (domain-joined only)
    if ($domainJoined) {
        # Audit Policy Configuration client-side extension. Each subkey under History is a GPO that applied advanced audit settings.
        $cseHistory = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\History\{F3CCC681-B74C-4060-9F26-CD84525DCA2A}'
        $gpoNames = @()
        $gpoReadError = $null
        try {
            if (Test-Path $cseHistory) {
                # Read only the two name values. Get-ItemProperty reads every value in the key and throws
                # InvalidCastException on DCs (a history value whose data doesn't match its type), which
                # -ErrorAction does not suppress.
                $gpoNames = Get-ChildItem $cseHistory -ErrorAction SilentlyContinue | ForEach-Object {
                    $n = $null
                    try { $n = $_.GetValue('DisplayName'); if (-not $n) { $n = $_.GetValue('GPOName') } } catch { }
                    $n
                } | Where-Object { $_ -and $_ -ne 'Local Group Policy' } | Sort-Object -Unique
            }
        } catch { $gpoReadError = $_.Exception.Message }
        if ($gpoReadError) {
            Add-Row 'WARN' 'GPO' 'Advanced Audit Policy from GPO' "Could not read GP history ($gpoReadError). Check with gpresult /scope computer /h."
        } elseif ($gpoNames) {
            Add-Row 'WARN' 'GPO' 'Advanced Audit Policy from GPO' ("Applied by: $($gpoNames -join ', '). These replace local audit settings at policy refresh. Add this baseline to that GPO or schedule this script.")
        } else {
            Add-Row 'INFO' 'GPO' 'Advanced Audit Policy from GPO' 'None detected in GP history. Confirm with gpupdate /force then rerun with auditOnly.'
        }
    }
    #endregion

    #region 5. Live 4688 test
    $test4688 = 'NOT TESTED'
    $procCreation = $after[('0CCE922B' + $guidSuffix).ToUpper()]
    if ($procCreation -band 1) {
        $marker = 'MTAuditTest_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $start  = (Get-Date).AddSeconds(-5)
        Start-Process -FilePath "$env:WINDIR\System32\cmd.exe" -ArgumentList "/c echo $marker" -WindowStyle Hidden -Wait
        $hit = $null
        for ($i = 0; $i -lt 5 -and -not $hit; $i++) {
            Start-Sleep -Seconds 2
            $hit = Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4688; StartTime = $start } -MaxEvents 300 -ErrorAction SilentlyContinue |
                Where-Object { $_.Message -match $marker } | Select-Object -First 1
        }
        if ($hit) {
            $test4688 = 'OK'
            Add-Row 'PASS' 'Verify' 'Live 4688 test' 'Event found with command line'
        } else {
            $test4688 = 'FAILED'
            Add-Row 'FAIL' 'Verify' 'Live 4688 test' 'No 4688 event with the test command line was found'
            $script:Failed++
        }
    } else {
        Add-Row 'FAIL' 'Verify' 'Live 4688 test' 'Process Creation auditing is not on'
        $script:Failed++
    }
    #endregion

    #region 6. Coverage
    $coverageLogs = @('Security', 'System', 'Microsoft-Windows-PowerShell/Operational')
    $coverage = foreach ($c in $coverageLogs) { Get-LogCoverage $c }
    foreach ($c in $coverage | Where-Object { $_ }) {
        $proj = if ($null -ne $c.Projected) { "~$($c.Projected) days at $($c.MaxMB) MB (estimate)" } else { 'not enough data to project yet' }
        Add-Row 'INFO' 'Coverage' $c.Log "Holds $($c.AgeDays) days now; $($c.UsedMB)/$($c.MaxMB) MB ($($c.FillPct)%); $proj"
    }
    $secCov = $coverage | Where-Object { $_ -and $_.Log -eq 'Security' }
    $secCovText = if ($secCov -and $null -ne $secCov.Projected) { "~$($secCov.Projected)d" } elseif ($secCov) { "$($secCov.AgeDays)d so far" } else { 'n/a' }
    if ($secCov -and $null -ne $secCov.Projected -and $secCov.Projected -lt 30) {
        Add-Row 'WARN' 'Coverage' 'Security' "Projected under 30 days. Raise securityLogSizeMB for this device or find the noisy event IDs."
    }
    #endregion

    #region Result
    $auditCount = @($script:Rows | Where-Object { $_.Area -eq 'Audit policy' }).Count
    $auditOk    = @($script:Rows | Where-Object { $_.Area -eq 'Audit policy' -and $_.Status -in 'PASS', 'CHANGED' }).Count
    $result = if ($script:Failed -gt 0) { 'FAILED' }
              elseif ($script:AuditOnly -and $script:Drift -gt 0) { 'DRIFT' }
              elseif ($script:AuditOnly) { 'COMPLIANT' }
              elseif ($script:Changed -gt 0) { 'APPLIED' }
              else { 'COMPLIANT' }
    $stamp   = Get-Date -Format 'MM-dd-yyyy HH:mm'
    $summary = "Result: $result | Role: $role | Audit: $auditOk/$auditCount | Changed: $($script:Changed) | Drift: $($script:Drift) | Failed: $($script:Failed) | 4688: $test4688 | Security coverage: $secCovText | $stamp | Version: v$($script:Version)"

    Write-Output $summary
    Write-Output ''
    $order = @{ 'FAIL' = 0; 'DRIFT' = 1; 'WARN' = 2; 'CHANGED' = 3; 'INFO' = 4; 'PASS' = 5 }
    $sorted = $script:Rows | Sort-Object @{ Expression = { $order[$_.Status] } }, Area, Item
    $sorted | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Output

    Set-NinjaField -Name $statusFieldName -Value $summary -Purpose 'status line'

    if (-not $htmlFieldName) { Write-Output 'Field: HTML report not written (htmlFieldName is empty).' }
    else {
        $colors = @{ 'FAIL' = '#c62828'; 'DRIFT' = '#ef6c00'; 'WARN' = '#f9a825'; 'CHANGED' = '#1565c0'; 'INFO' = '#616161'; 'PASS' = '#2e7d32' }
        $enc = { param($t) [System.Net.WebUtility]::HtmlEncode("$t") }
        $rowsHtml = foreach ($r in $sorted) {
            "<tr><td style='padding:3px 8px;color:$($colors[$r.Status]);font-weight:bold'>$($r.Status)</td><td style='padding:3px 8px'>$(& $enc $r.Area)</td><td style='padding:3px 8px'>$(& $enc $r.Item)</td><td style='padding:3px 8px'>$(& $enc $r.Detail)</td></tr>"
        }
        $html = @"
<div style='font-family:Calibri, sans-serif;font-size:13px'>
<p style='font-size:14px'><b>Audit logging baseline</b> - $(& $enc $summary)</p>
<table style='border-collapse:collapse;font-size:13px'>
<tr style='background:#eeeeee'><th style='padding:3px 8px;text-align:left'>Status</th><th style='padding:3px 8px;text-align:left'>Area</th><th style='padding:3px 8px;text-align:left'>Item</th><th style='padding:3px 8px;text-align:left'>Detail</th></tr>
$($rowsHtml -join "`n")
</table></div>
"@
        Set-NinjaField -Name $htmlFieldName -Value $html -Purpose 'HTML report' -Piped
    }
    #endregion

    if ($result -in 'FAILED', 'DRIFT') { exit 1 } else { exit 0 }
}
catch {
    # Include where it failed, so an unexpected error can be traced without rerunning by hand.
    $where = "line $($_.InvocationInfo.ScriptLineNumber)"
    $code  = "$($_.InvocationInfo.Line)".Trim()
    if ($code.Length -gt 120) { $code = $code.Substring(0, 120) + '...' }
    Write-Output "Result: FAILED | Unhandled error at $where : $($_.Exception.Message) | Version: v$($script:Version)"
    Write-Output "Code: $code"
    Write-Output "Exception: $($_.Exception.GetType().FullName)"
    if ($script:Rows.Count) {
        Write-Output ''
        Write-Output 'Steps completed before the error:'
        $script:Rows | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Output
    }
    Set-NinjaField -Name $statusFieldName -Value "Result: FAILED | $($_.Exception.Message) ($where) | $(Get-Date -Format 'MM-dd-yyyy HH:mm') | Version: v$($script:Version)" -Purpose 'status line'
    exit 1
}
