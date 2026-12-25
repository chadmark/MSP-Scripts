<#
.SYNOPSIS
    Creates (or updates) a Group Policy Object that holds a complete Advanced Audit Policy and
    event log baseline for domain controllers, so the same DC auditing can be reproduced in any
    client domain with one command.

.DESCRIPTION
    Builds the GPO directly, without clicking through the Group Policy editor:

      1. Creates the GPO (or reuses it if a GPO with that name exists) on the PDC emulator.
      2. Writes the Advanced Audit Policy (audit.csv) with every DC subcategory, matching the
         DomainController column of ninja_Set_AuditLoggingBaseline.ps1, so the GPO and the
         Ninja drift check agree.
      3. Writes the Security template (GptTmpl.inf):
           - "Audit: Force audit policy subcategory settings to override audit policy category
             settings" = Enabled (SCENoApplyLegacyAuditPolicy).
           - Security / System / Application maximum log sizes, overwrite as needed.
      4. Sets two registry policies with Set-GPRegistryValue:
           - Include command line in process creation events (4688).
           - PowerShell Script Block Logging (4104).
      5. Registers the Audit and Security client-side extensions on the GPO and raises the
         computer version, so domain controllers pick up the files at the next refresh.
      6. Optionally links the GPO to the Domain Controllers OU at link order 1 (-Link).
         Without -Link it only creates the GPO, so it can be reviewed in GPMC first.

    It does not change any other GPO. If other GPOs linked to Domain Controllers also define
    Advanced Audit Policy, the script lists them: remove their audit settings so this GPO is
    the only one defining DC audit policy.

    Supports -WhatIf. Writes a transcript to C:\ProgramData\MarkleyTech\Logs.

.PARAMETER GpoName
    Name of the GPO. Default "Computer - DC Audit Baseline".

.PARAMETER Link
    Link the GPO to the Domain Controllers OU at link order 1 (enabled).

.PARAMETER SecurityLogSizeMB
    Security log maximum size. Default 4000 (the Windows maximum for this setting is ~4095).

.PARAMETER SystemLogSizeMB
    System and Application log maximum size. Default 256.

.PARAMETER SkipLogSizes
    Leave log sizes out of the GPO (manage them another way, e.g. the Ninja script).

.EXAMPLE
    .\New-DCAuditBaselineGPO.ps1 -WhatIf
    Shows what would be created, changes nothing.

.EXAMPLE
    .\New-DCAuditBaselineGPO.ps1
    Creates the GPO unlinked. Review it in GPMC (Settings tab), then link it.

.EXAMPLE
    .\New-DCAuditBaselineGPO.ps1 -Link
    Creates the GPO and links it to Domain Controllers at link order 1.

.NOTES
    Author:      Chad Markley / Markley Technologies
    Last Edit:   12-24-2026
    GitHub:      MSP-Scripts/ActiveDirectory/New-DCAuditBaselineGPO.ps1
    Environment: Run as Domain Admin on a domain controller (or a member server with RSAT
                 Group Policy Management), Windows PowerShell 5.1.
    Requires:    GroupPolicy module.
    Version:     1.0

.CHANGELOG
    1.0 - 12-24-2026 - Initial release. Advanced Audit Policy (all DC subcategories), force
                       subcategory override, log sizes, 4688 command line, script block
                       logging, CSE registration and version bump, optional DC OU link.
                       Transcript also runs under -WhatIf (no Stop-Transcript error).

.LINK
    https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-gpac/
    https://learn.microsoft.com/en-us/windows-server/identity/ad-ds/plan/security-best-practices/advanced-audit-policy-configuration
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$GpoName = 'Computer - DC Audit Baseline',
    [switch]$Link,
    [ValidateRange(64, 4000)][int]$SecurityLogSizeMB = 4000,
    [ValidateRange(32, 4000)][int]$SystemLogSizeMB = 256,
    [switch]$SkipLogSizes
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Baseline. Setting value: 0 = No Auditing, 1 = Success, 2 = Failure, 3 = Success and Failure.
# Same as the DomainController column of ninja_Set_AuditLoggingBaseline.ps1.
# ---------------------------------------------------------------------------
$AuditPlan = @(
    # Account Logon
    @('Audit Credential Validation',              '0cce923f', 3),
    @('Audit Kerberos Authentication Service',    '0cce9242', 3),
    @('Audit Kerberos Service Ticket Operations', '0cce9240', 3),
    # Account Management
    @('Audit Computer Account Management',        '0cce9236', 3),
    @('Audit Other Account Management Events',    '0cce923a', 3),
    @('Audit Security Group Management',          '0cce9237', 3),
    @('Audit User Account Management',            '0cce9235', 3),
    # Detailed Tracking
    @('Audit PNP Activity',                       '0cce9248', 1),
    @('Audit Process Creation',                   '0cce922b', 1),
    @('Audit Process Termination',                '0cce922c', 1),
    # DS Access
    @('Audit Directory Service Access',           '0cce923b', 2),
    @('Audit Directory Service Changes',          '0cce923c', 1),
    # Logon/Logoff
    @('Audit Account Lockout',                    '0cce9217', 3),
    @('Audit Group Membership',                   '0cce9249', 1),
    @('Audit Logoff',                             '0cce9216', 1),
    @('Audit Logon',                              '0cce9215', 3),
    @('Audit Other Logon/Logoff Events',          '0cce921c', 3),
    @('Audit Special Logon',                      '0cce921b', 3),
    # Object Access
    @('Audit File Share',                         '0cce9224', 2),
    @('Audit Filtering Platform Connection',      '0cce9226', 0),
    @('Audit Other Object Access Events',         '0cce9227', 3),
    @('Audit Removable Storage',                  '0cce9245', 0),
    # Policy Change
    @('Audit Audit Policy Change',                '0cce922f', 3),
    @('Audit Authentication Policy Change',       '0cce9230', 1),
    @('Audit Filtering Platform Policy Change',   '0cce9233', 0),
    @('Audit MPSSVC Rule-Level Policy Change',    '0cce9232', 1),
    # System
    @('Audit IPsec Driver',                       '0cce9213', 3),
    @('Audit Other System Events',                '0cce9214', 3),
    @('Audit Security State Change',              '0cce9210', 3),
    @('Audit Security System Extension',          '0cce9211', 3),
    @('Audit System Integrity',                   '0cce9212', 3)
)
$GuidSuffix = '-69ae-11d9-bed3-505054503030'

# Client-side extension pairs (CSE GUID, tool extension GUID) the GPO must list for its files to apply.
$CseAudit    = @('{F3CCC681-B74C-4060-9F26-CD84525DCA2A}', '{0F3F3735-573D-9804-99E4-AB2A69BA5FD4}')
$CseSecurity = @('{827D319E-6EAC-11D2-A4EA-00C04F79F83A}', '{803E14A0-B4FB-11D0-A0D0-00A0C90F574B}')

function ConvertTo-InclusionText {
    param([int]$Value)
    switch ($Value) { 0 { 'No Auditing' } 1 { 'Success' } 2 { 'Failure' } 3 { 'Success and Failure' } }
}

function Merge-ExtensionNames {
    # gPCMachineExtensionNames is a sorted list of [{CSE}{tool}{tool}...] groups. Adds pairs without
    # dropping anything already registered (e.g. the registry extension added by Set-GPRegistryValue).
    param([string]$Current, [object[]]$Pairs)
    $map = @{}
    foreach ($grp in [regex]::Matches("$Current", '\[([^\]]+)\]')) {
        $guids = [regex]::Matches($grp.Groups[1].Value, '\{[0-9A-Fa-f-]{36}\}') | ForEach-Object { $_.Value.ToUpper() }
        if (-not $guids) { continue }
        $cse = $guids[0]
        if (-not $map.ContainsKey($cse)) { $map[$cse] = New-Object System.Collections.Generic.HashSet[string] }
        foreach ($t in ($guids | Select-Object -Skip 1)) { [void]$map[$cse].Add($t) }
    }
    foreach ($p in $Pairs) {
        $cse = $p[0].ToUpper()
        if (-not $map.ContainsKey($cse)) { $map[$cse] = New-Object System.Collections.Generic.HashSet[string] }
        [void]$map[$cse].Add($p[1].ToUpper())
    }
    return (($map.Keys | Sort-Object | ForEach-Object { '[' + $_ + (($map[$_] | Sort-Object) -join '') + ']' }) -join '')
}

# ---------------------------------------------------------------------------
$logDir = 'C:\ProgramData\MarkleyTech\Logs'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$transcript = Join-Path $logDir ("New-DCAuditBaselineGPO_{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
# -WhatIf:$false so the transcript runs in WhatIf mode too (Start-Transcript honours -WhatIf).
Start-Transcript -Path $transcript -WhatIf:$false | Out-Null

try {
    Import-Module GroupPolicy

    $domain   = [System.DirectoryServices.ActiveDirectory.Domain]::GetCurrentDomain()
    $dnsName  = $domain.Name
    $pdc      = $domain.PdcRoleOwner.Name
    $domainDN = ([ADSI]"LDAP://$pdc/RootDSE").defaultNamingContext.ToString()
    $dcOU     = "OU=Domain Controllers,$domainDN"
    Write-Output "Domain: $dnsName | PDC emulator: $pdc | Target OU: $dcOU"

    # 1. GPO
    $gpo = Get-GPO -Name $GpoName -Server $pdc -ErrorAction SilentlyContinue
    if ($gpo) {
        Write-Output "GPO exists: $GpoName {$($gpo.Id)} - its audit, security template and registry settings will be rewritten."
    } elseif ($PSCmdlet.ShouldProcess($GpoName, 'Create GPO')) {
        $gpo = New-GPO -Name $GpoName -Server $pdc -Comment 'DC Advanced Audit Policy and event log baseline. Created by New-DCAuditBaselineGPO.ps1 (Markley Technologies).'
        Write-Output "Created GPO: $GpoName {$($gpo.Id)}"
    }
    if (-not $gpo) {
        Write-Output 'WhatIf: GPO not created, so the remaining steps are listed only.'
        $gpoId = '00000000-0000-0000-0000-000000000000'
    } else {
        $gpoId = $gpo.Id.ToString()
    }
    $gpoPath = "\\$pdc\SYSVOL\$dnsName\Policies\{$gpoId}"

    # 4. Registry policies first: Set-GPRegistryValue raises the version and registers its own extension.
    $regPolicies = @(
        @('HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System\Audit', 'ProcessCreationIncludeCmdLine_Enabled', 'Include command line in 4688'),
        @('HKLM\Software\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging', 'EnableScriptBlockLogging', 'PowerShell script block logging')
    )
    foreach ($r in $regPolicies) {
        if ($PSCmdlet.ShouldProcess("$GpoName : $($r[2])", 'Set registry policy = 1')) {
            Set-GPRegistryValue -Guid $gpoId -Server $pdc -Key $r[0] -ValueName $r[1] -Type DWord -Value 1 | Out-Null
            Write-Output "Registry policy: $($r[2]) = 1"
        }
    }

    # 2. Advanced Audit Policy (audit.csv)
    $csvLines = New-Object System.Collections.Generic.List[string]
    $csvLines.Add('Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting,Setting Value')
    foreach ($a in $AuditPlan) {
        $csvLines.Add((',System,{0},{{{1}{2}}},{3},,{4}' -f $a[0], $a[1], $GuidSuffix, (ConvertTo-InclusionText $a[2]), $a[2]))
    }
    $auditDir  = Join-Path $gpoPath 'Machine\Microsoft\Windows NT\Audit'
    $auditFile = Join-Path $auditDir 'audit.csv'
    if ($PSCmdlet.ShouldProcess($auditFile, "Write $($AuditPlan.Count) audit subcategories")) {
        if (-not (Test-Path $auditDir)) { New-Item -ItemType Directory -Path $auditDir -Force | Out-Null }
        [System.IO.File]::WriteAllLines($auditFile, $csvLines, (New-Object System.Text.UTF8Encoding($false)))
        Write-Output "Advanced Audit Policy: $($AuditPlan.Count) subcategories written"
    }

    # 3. Security template (GptTmpl.inf, UTF-16 LE as the editor writes it)
    $inf = New-Object System.Collections.Generic.List[string]
    $inf.Add('[Unicode]'); $inf.Add('Unicode=yes')
    if (-not $SkipLogSizes) {
        # Sizes in KB. AuditLogRetentionPeriod 0 = overwrite events as needed.
        $inf.Add('[System Log]');      $inf.Add("MaximumLogSize=$($SystemLogSizeMB * 1024)");   $inf.Add('AuditLogRetentionPeriod=0')
        $inf.Add('[Security Log]');    $inf.Add("MaximumLogSize=$($SecurityLogSizeMB * 1024)"); $inf.Add('AuditLogRetentionPeriod=0')
        $inf.Add('[Application Log]'); $inf.Add("MaximumLogSize=$($SystemLogSizeMB * 1024)");   $inf.Add('AuditLogRetentionPeriod=0')
    }
    $inf.Add('[Version]'); $inf.Add('signature="$CHICAGO$"'); $inf.Add('Revision=1')
    $inf.Add('[Registry Values]')
    $inf.Add('MACHINE\System\CurrentControlSet\Control\Lsa\SCENoApplyLegacyAuditPolicy=4,1')
    $secDir  = Join-Path $gpoPath 'Machine\Microsoft\Windows NT\SecEdit'
    $secFile = Join-Path $secDir 'GptTmpl.inf'
    $secDesc = if ($SkipLogSizes) { 'force subcategory override' } else { "force subcategory override, Security $SecurityLogSizeMB MB, System/Application $SystemLogSizeMB MB" }
    if ($PSCmdlet.ShouldProcess($secFile, "Write security template ($secDesc)")) {
        if (-not (Test-Path $secDir)) { New-Item -ItemType Directory -Path $secDir -Force | Out-Null }
        [System.IO.File]::WriteAllLines($secFile, $inf, [System.Text.Encoding]::Unicode)
        Write-Output "Security template: $secDesc"
    }

    # 5. Register the Audit and Security extensions and raise the computer version
    if ($gpo -and $PSCmdlet.ShouldProcess($GpoName, 'Register Audit + Security extensions and raise the computer version')) {
        $adGpo   = [ADSI]"LDAP://$pdc/CN={$gpoId},CN=Policies,CN=System,$domainDN"
        $current = "$($adGpo.Properties['gPCMachineExtensionNames'].Value)"
        $adGpo.Properties['gPCMachineExtensionNames'].Value = Merge-ExtensionNames -Current $current -Pairs @($CseAudit, $CseSecurity)

        # versionNumber: high 16 bits = user version, low 16 bits = computer version.
        $ver  = [int]$adGpo.Properties['versionNumber'].Value
        $user = $ver -shr 16
        $comp = ($ver -band 0xFFFF) + 1
        $new  = ($user -shl 16) -bor $comp
        $adGpo.Properties['versionNumber'].Value = $new
        $adGpo.CommitChanges()

        $gptIni = Join-Path $gpoPath 'GPT.INI'
        [System.IO.File]::WriteAllLines($gptIni, @('[General]', "Version=$new", "displayName=$GpoName"), [System.Text.Encoding]::ASCII)
        Write-Output "Extensions registered; version $ver -> $new"
    }

    # 6. Link
    if ($Link) {
        $existing = (Get-GPInheritance -Target $dcOU -Server $pdc).GpoLinks | Where-Object { $_.GpoId -eq $gpoId }
        if ($existing) {
            Write-Output "Already linked to Domain Controllers (order $($existing.Order), enabled: $($existing.Enabled))."
        } elseif ($PSCmdlet.ShouldProcess($dcOU, "Link $GpoName at order 1")) {
            New-GPLink -Guid $gpoId -Target $dcOU -Server $pdc -LinkEnabled Yes -Order 1 | Out-Null
            Write-Output 'Linked to Domain Controllers at order 1.'
        }
    } else {
        Write-Output 'Not linked (run again with -Link, or link it in GPMC after reviewing the Settings tab).'
    }

    # Other GPOs on the DC OU that also define Advanced Audit Policy
    $others = foreach ($l in (Get-GPInheritance -Target $dcOU -Server $pdc).InheritedGpoLinks) {
        if ($l.GpoId -eq $gpoId) { continue }
        $f = "\\$pdc\SYSVOL\$dnsName\Policies\{$($l.GpoId)}\Machine\Microsoft\Windows NT\Audit\audit.csv"
        if (Test-Path $f) {
            $n = @(Import-Csv $f | Where-Object { $_.'Subcategory GUID' }).Count
            "  - $($l.DisplayName) ($n audit settings, link order $($l.Order))"
        }
    }
    if ($others) {
        Write-Output ''
        Write-Output 'Other GPOs applying to Domain Controllers also define Advanced Audit Policy. Remove their'
        Write-Output 'audit settings so this GPO is the only one (settings across GPOs may not merge as expected):'
        $others | Write-Output
    }

    Write-Output ''
    Write-Output 'Next: gpupdate /force on each DC, then auditpol /get /category:* to confirm.'
}
catch {
    Write-Output "FAILED at line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    exit 1
}
finally {
    try { Stop-Transcript -ErrorAction Stop | Out-Null; Write-Output "Transcript: $transcript" } catch { }
}
