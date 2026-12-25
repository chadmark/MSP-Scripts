<#
.SYNOPSIS
    Configures IIS request logging for forensic use: full W3C fields, X-Forwarded-For, IIS
    configuration-change auditing and retention. Exits cleanly where IIS is absent.

.DESCRIPTION
    Companion to ninja_Set_AuditLoggingBaseline.ps1 (the OS-level baseline for every machine).
    This script covers what only IIS servers need. Safe to run on every server: if the W3SVC
    service doesn't exist it reports "IIS not installed" and exits 0.

      1. Makes sure HTTP logging isn't turned off server-wide (system.webServer/httpLogging
         dontLog = false, selectiveLogging = LogAll). Turning logging off is an attacker move.
      2. siteDefaults and every site: W3C format, logging enabled, daily rollover, UTC file
         names, and the full useful field set (adds Host, Referer, bytes sent/received,
         time-taken, protocol version, server name/port, substatus, win32 status).
         Cookie is optional (it can contain session tokens).
      3. Adds an X-Forwarded-For custom field (IIS 8.5+), so requests through a load
         balancer / reverse proxy (F5 SNAT) show the real client IP. The proxy must insert
         the header. Log files with a custom field get an "_x" suffix (u_ex261209_x.log).
      4. Turns on Microsoft-IIS-Configuration/Operational (off by default): records changes
         made through IIS Manager/appcmd/PowerShell such as new handlers, modules, bindings.
      5. Optional new log directory (e.g. D:\IISLogs). Existing files are not moved.
      6. Deletes *.log files older than retentionDays from the IIS site log folders and
         HTTPERR. IIS never deletes its own logs. 0 = never delete.
      7. Reports per site: field config, XFF present, log days on disk, size, and whether the
         newest log actually has X-Forwarded-For values in it.

    auditOnly mode changes and deletes nothing, reports COMPLIANT or DRIFT (exit 1 on drift).

.NOTES
    Author:      Chad Markley / Markley Technologies
    Last Edit:   12-09-2026
    GitHub:      MSP-Scripts/ninja/ninja_Set_IISLoggingBaseline.ps1
    Environment: NinjaOne RMM, runs as SYSTEM
    Requires:    IIS 8.5+ (Server 2012 R2 or later) for the X-Forwarded-For field, WebAdministration module
    Version:     1.0
    Ninja Note:  Script variables (all optional):
                   auditOnly      (Checkbox) - report only; no config changes, no deletes. Default unchecked.
                   retentionDays  (Integer)  - delete IIS/HTTPERR .log files older than this. Blank = 365.
                                               0 = never delete. Use 0 on any server under investigation.
                   logCookies     (Checkbox) - add the Cookie field. Default unchecked.
                   logDirectory   (String)   - new IIS log root, e.g. D:\IISLogs. Blank = leave as is.
                   statusFieldName (String)  - Text custom field for the one-line result, e.g. iisLogStatus.
                   htmlFieldName   (String)  - WYSIWYG custom field for the HTML report, e.g. devhtml.
                 Run As: System. Timeout: 5 minutes.

.CHANGELOG
    1.0 - 12-09-2026 - Initial release. Full W3C fields, X-Forwarded-For, httpLogging guard,
                       IIS configuration auditing, retention, coverage report.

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

$apphost = 'MACHINE/WEBROOT/APPHOST'

function Get-CfgValue {
    # Get-WebConfigurationProperty returns either a ConfigurationAttribute or a plain value depending on the attribute.
    param([string]$Filter, [string]$Name)
    try {
        $p = Get-WebConfigurationProperty -PSPath $apphost -Filter $Filter -Name $Name -ErrorAction Stop
        if ($p -is [Microsoft.IIs.PowerShell.Framework.ConfigurationAttribute]) { return $p.Value }
        return $p
    } catch { return $null }
}

function Set-ConfigValue {
    # Compares one IIS config attribute to the desired value and sets it unless auditOnly.
    param([string]$Filter, [string]$Name, $Want, [string]$Area, [string]$Label, [scriptblock]$Compare)
    $have = Get-CfgValue -Filter $Filter -Name $Name
    $match = if ($Compare) { & $Compare $have $Want } else { "$have" -eq "$Want" }
    if ($match) { return 'PASS' }
    if ($script:AuditOnly) {
        Add-Row 'DRIFT' $Area $Label "$Name is '$have', expected '$Want'"
        $script:Drift++
        return 'DRIFT'
    }
    try {
        Set-WebConfigurationProperty -PSPath $apphost -Filter $Filter -Name $Name -Value $Want -ErrorAction Stop
        Add-Row 'CHANGED' $Area $Label "$Name '$have' -> '$Want'"
        $script:Changed++
        return 'CHANGED'
    } catch {
        Add-Row 'FAIL' $Area $Label "$Name : $($_.Exception.Message)"
        $script:Failed++
        return 'FAIL'
    }
}

function Set-XffField {
    param([string]$Filter, [string]$Label)
    $cf = "$Filter/customFields"
    $existing = @()
    try {
        $existing = @(Get-WebConfigurationProperty -PSPath $apphost -Filter $cf -Name Collection -ErrorAction Stop |
            ForEach-Object { $_.logFieldName })
    } catch { }
    if ($existing -contains 'X-Forwarded-For') { return 'PASS' }
    if ($script:AuditOnly) {
        Add-Row 'DRIFT' 'Fields' $Label 'X-Forwarded-For custom field missing'
        $script:Drift++
        return 'DRIFT'
    }
    try {
        Add-WebConfigurationProperty -PSPath $apphost -Filter $cf -Name '.' -ErrorAction Stop -Value @{
            logFieldName = 'X-Forwarded-For'; sourceName = 'X-Forwarded-For'; sourceType = 'RequestHeader'
        }
        Add-Row 'CHANGED' 'Fields' $Label 'Added X-Forwarded-For custom field'
        $script:Changed++
        return 'CHANGED'
    } catch {
        Add-Row 'FAIL' 'Fields' $Label "X-Forwarded-For: $($_.Exception.Message)"
        $script:Failed++
        return 'FAIL'
    }
}

function Get-XffPopulation {
    # Reads the newest log in a folder and counts lines with a real X-Forwarded-For value.
    param([string]$Folder)
    $newest = Get-ChildItem -Path $Folder -Filter '*.log' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $newest) { return 'no log yet' }
    $lines = Get-Content -Path $newest.FullName -Tail 2000 -ErrorAction SilentlyContinue
    $fieldsLine = Get-Content -Path $newest.FullName -TotalCount 10 -ErrorAction SilentlyContinue | Where-Object { $_ -like '#Fields:*' } | Select-Object -Last 1
    if (-not $fieldsLine) { return "no #Fields header in $($newest.Name)" }
    $fields = ($fieldsLine -replace '^#Fields:\s*', '') -split ' '
    $idx = [array]::IndexOf($fields, 'X-Forwarded-For')
    if ($idx -lt 0) { return "not in $($newest.Name) yet (new _x file starts after the change)" }
    $data = $lines | Where-Object { $_ -and $_ -notlike '#*' }
    $total = @($data).Count
    $withXff = @($data | Where-Object { $c = $_ -split ' '; $c.Count -gt $idx -and $c[$idx] -ne '-' }).Count
    return "$withXff of last $total requests in $($newest.Name) have a value"
}
#endregion

#region Settings
$script:AuditOnly = Get-NinjaBool   'auditOnly'       $false
$retentionDays    = Get-NinjaInt    'retentionDays'   365
$logCookies       = Get-NinjaBool   'logCookies'      $false
$newLogDir        = Get-NinjaString 'logDirectory'    ''
$statusFieldName  = Get-NinjaString 'statusFieldName' ''
$htmlFieldName    = Get-NinjaString 'htmlFieldName'   ''

$script:Changed = 0
$script:Drift   = 0
$script:Failed  = 0

$wantFields = @('Date', 'Time', 'ClientIP', 'UserName', 'SiteName', 'ComputerName', 'ServerIP', 'Method',
                'UriStem', 'UriQuery', 'HttpStatus', 'Win32Status', 'BytesSent', 'BytesRecv', 'TimeTaken',
                'ServerPort', 'UserAgent', 'Referer', 'ProtocolVersion', 'Host', 'HttpSubStatus')
if ($logCookies) { $wantFields += 'Cookie' }
$fieldCompare = {
    param($have, $want)
    $h = @("$have" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $w = @("$want" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    -not ($w | Where-Object { $h -notcontains $_ })     # every wanted field present; extra fields are fine
}
$wantFieldString = $wantFields -join ','
$httpErrDir = "$env:WINDIR\System32\LogFiles\HTTPERR"
#endregion

try {
    #region IIS present?
    if (-not (Get-Service -Name W3SVC -ErrorAction SilentlyContinue)) {
        $msg = "Result: N/A | IIS not installed | $(Get-Date -Format 'MM-dd-yyyy HH:mm')"
        Write-Output $msg
        Set-NinjaField -Name $statusFieldName -Value $msg -Purpose 'status line'
        exit 0
    }
    Import-Module WebAdministration -ErrorAction Stop
    $iisVer = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\InetStp' -ErrorAction SilentlyContinue)
    $iisVerText = if ($iisVer) { "$($iisVer.MajorVersion).$($iisVer.MinorVersion)" } else { 'unknown' }
    $xffSupported = $iisVer -and (($iisVer.MajorVersion -gt 8) -or ($iisVer.MajorVersion -eq 8 -and $iisVer.MinorVersion -ge 5))

    Write-Output "IIS logging baseline - $env:COMPUTERNAME | IIS $iisVerText | Audit only: $($script:AuditOnly) | Retention: $(if ($retentionDays -gt 0) { "$retentionDays days" } else { 'never delete' })"
    Write-Output ''
    if (-not $xffSupported) { Add-Row 'WARN' 'Fields' 'X-Forwarded-For' "IIS $iisVerText is older than 8.5; custom fields not supported. Skipped." }
    #endregion

    #region 1. Server-wide logging not disabled
    Set-ConfigValue -Filter 'system.webServer/httpLogging' -Name 'dontLog' -Want $false -Area 'Server' -Label 'httpLogging dontLog' `
        -Compare { param($h, $w) "$h" -eq 'False' } | Out-Null
    Set-ConfigValue -Filter 'system.webServer/httpLogging' -Name 'selectiveLogging' -Want 'LogAll' -Area 'Server' -Label 'httpLogging selectiveLogging' | Out-Null
    $centralMode = Get-CfgValue -Filter 'system.applicationHost/log' -Name 'centralLogFileMode'
    if ("$centralMode" -ne 'Site') {
        Add-Row 'WARN' 'Server' 'Central logging' "centralLogFileMode is '$centralMode'. Per-site W3C settings below won't apply; review manually."
    }
    #endregion

    #region 2/3/5. siteDefaults and each site
    $targets = @([PSCustomObject]@{ Label = 'siteDefaults'; Filter = 'system.applicationHost/sites/siteDefaults/logFile'; Id = $null })
    foreach ($s in Get-Website) {
        $safeName = $s.name -replace "'", "''"
        $targets += [PSCustomObject]@{ Label = $s.name; Filter = "system.applicationHost/sites/site[@name='$safeName']/logFile"; Id = $s.id }
    }

    foreach ($t in $targets) {
        $results = @(
            Set-ConfigValue -Filter $t.Filter -Name 'enabled'           -Want $true   -Area 'Site' -Label $t.Label -Compare { param($h, $w) "$h" -eq 'True' }
            Set-ConfigValue -Filter $t.Filter -Name 'logFormat'         -Want 'W3C'   -Area 'Site' -Label $t.Label
            Set-ConfigValue -Filter $t.Filter -Name 'period'            -Want 'Daily' -Area 'Site' -Label $t.Label
            Set-ConfigValue -Filter $t.Filter -Name 'localTimeRollover' -Want $false  -Area 'Site' -Label $t.Label -Compare { param($h, $w) "$h" -eq 'False' }
            Set-ConfigValue -Filter $t.Filter -Name 'logExtFileFlags'   -Want $wantFieldString -Area 'Fields' -Label $t.Label -Compare $fieldCompare
        )
        if ($newLogDir) {
            $results += Set-ConfigValue -Filter $t.Filter -Name 'directory' -Want $newLogDir -Area 'Site' -Label $t.Label
        }
        if ($xffSupported) { $results += Set-XffField -Filter $t.Filter -Label $t.Label }
        if (-not ($results | Where-Object { $_ -ne 'PASS' })) {
            Add-Row 'PASS' 'Site' $t.Label ('W3C, enabled, daily, UTC, full fields' + $(if ($xffSupported) { ', X-Forwarded-For' } else { '' }))
        }
    }

    if ($newLogDir -and -not $script:AuditOnly -and -not (Test-Path $newLogDir)) {
        New-Item -Path $newLogDir -ItemType Directory -Force | Out-Null
        Add-Row 'CHANGED' 'Site' 'Log directory' "Created $newLogDir. Existing logs were not moved; copy them if you want history in one place."
    }
    #endregion

    #region 4. IIS configuration auditing channel
    try {
        $cfgLog = Get-WinEvent -ListLog 'Microsoft-IIS-Configuration/Operational' -ErrorAction Stop
        $needEnable = -not $cfgLog.IsEnabled
        $needSize   = $cfgLog.MaximumSizeInBytes -lt 64MB
        if (-not $needEnable -and -not $needSize) {
            Add-Row 'PASS' 'Event log' 'IIS-Configuration/Operational' "Enabled, $([math]::Round($cfgLog.MaximumSizeInBytes / 1MB)) MB"
        } elseif ($script:AuditOnly) {
            Add-Row 'DRIFT' 'Event log' 'IIS-Configuration/Operational' "Enabled: $($cfgLog.IsEnabled), $([math]::Round($cfgLog.MaximumSizeInBytes / 1MB)) MB (want enabled, 64 MB)"
            $script:Drift++
        } else {
            if ($needSize)   { $cfgLog.MaximumSizeInBytes = 64MB }
            if ($needEnable) { $cfgLog.IsEnabled = $true }
            $cfgLog.SaveChanges()
            Add-Row 'CHANGED' 'Event log' 'IIS-Configuration/Operational' 'Enabled, 64 MB (records IIS config changes made through IIS Manager, appcmd, PowerShell)'
            $script:Changed++
        }
    } catch {
        Add-Row 'WARN' 'Event log' 'IIS-Configuration/Operational' "Not available: $($_.Exception.Message)"
    }
    #endregion

    #region Log folders
    $defaultDir = Get-CfgValue -Filter 'system.applicationHost/sites/siteDefaults/logFile' -Name 'directory'
    if (-not $defaultDir) { $defaultDir = '%SystemDrive%\inetpub\logs\LogFiles' }
    $siteFolders = foreach ($s in Get-Website) {
        $dir = Get-CfgValue -Filter "system.applicationHost/sites/site[@name='$($s.name -replace "'", "''")']/logFile" -Name 'directory'
        if (-not $dir) { $dir = $defaultDir }
        $root = [Environment]::ExpandEnvironmentVariables("$dir")
        [PSCustomObject]@{ Site = $s.name; Root = $root; Folder = Join-Path $root "W3SVC$($s.id)" }
    }
    #endregion

    #region 6. Retention
    if ($retentionDays -gt 0) {
        $cutoff = (Get-Date).AddDays(-$retentionDays)
        $old = @()
        # @() matters: with one site, Sort-Object returns a single string and + would join the two paths into one.
        $retentionFolders = @($siteFolders.Folder | Sort-Object -Unique) + @($httpErrDir)
        foreach ($f in $retentionFolders) {
            if (Test-Path $f) {
                $old += Get-ChildItem -Path $f -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff }
            }
        }
        if (-not $old) {
            Add-Row 'PASS' 'Retention' "Older than $retentionDays days" 'Nothing to delete'
        } elseif ($script:AuditOnly) {
            Add-Row 'INFO' 'Retention' "Older than $retentionDays days" "$($old.Count) files would be deleted (audit only, nothing deleted)"
        } else {
            $mb = [math]::Round((($old | Measure-Object Length -Sum).Sum) / 1MB, 1)
            $del = 0
            foreach ($o in $old) { try { Remove-Item $o.FullName -Force -ErrorAction Stop; $del++ } catch { } }
            Add-Row 'CHANGED' 'Retention' "Older than $retentionDays days" "Deleted $del of $($old.Count) files ($mb MB)"
            if ($del -gt 0) { $script:Changed++ }
        }
    } else {
        Add-Row 'INFO' 'Retention' 'Retention' 'retentionDays = 0, nothing deleted'
    }
    #endregion

    #region 7. Coverage and XFF check
    foreach ($sf in $siteFolders) {
        $files = @(Get-ChildItem -Path $sf.Folder -Filter '*.log' -File -ErrorAction SilentlyContinue)
        if (-not $files) { Add-Row 'INFO' 'Coverage' $sf.Site "No logs yet in $($sf.Folder)"; continue }
        $oldest = ($files | Sort-Object LastWriteTime | Select-Object -First 1).LastWriteTime
        $days = [math]::Round(((Get-Date) - $oldest).TotalDays)
        $mb = [math]::Round((($files | Measure-Object Length -Sum).Sum) / 1MB, 1)
        Add-Row 'INFO' 'Coverage' $sf.Site "$($files.Count) files, $days days, $mb MB in $($sf.Folder)"
        if ($xffSupported) { Add-Row 'INFO' 'XFF check' $sf.Site (Get-XffPopulation -Folder $sf.Folder) }
    }
    $drive = $null
    if ($siteFolders) { $drive = Split-Path -Qualifier ($siteFolders | Select-Object -First 1).Root -ErrorAction SilentlyContinue }
    if ($drive) {
        $vol = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$drive'" -ErrorAction SilentlyContinue
        if ($vol) {
            $freePct = [math]::Round($vol.FreeSpace / $vol.Size * 100)
            $st = if ($freePct -lt 15) { 'WARN' } else { 'INFO' }
            Add-Row $st 'Storage' "Log drive $drive" "$([math]::Round($vol.FreeSpace / 1GB, 1)) GB free ($freePct%)"
        }
    }
    #endregion

    #region Result
    $result = if ($script:Failed -gt 0) { 'FAILED' }
              elseif ($script:AuditOnly -and $script:Drift -gt 0) { 'DRIFT' }
              elseif ($script:AuditOnly) { 'COMPLIANT' }
              elseif ($script:Changed -gt 0) { 'APPLIED' }
              else { 'COMPLIANT' }
    $siteCount = @(Get-Website).Count
    $summary = "Result: $result | IIS $iisVerText | Sites: $siteCount | Changed: $($script:Changed) | Drift: $($script:Drift) | Failed: $($script:Failed) | XFF: $(if ($xffSupported) { 'on' } else { 'n/a' }) | Retention: $(if ($retentionDays -gt 0) { "${retentionDays}d" } else { 'off' }) | $(Get-Date -Format 'MM-dd-yyyy HH:mm')"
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
<p style='font-size:14px'><b>IIS logging baseline</b> - $(& $enc $summary)</p>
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
    Write-Output "Result: FAILED | Unhandled error: $($_.Exception.Message)"
    Set-NinjaField -Name $statusFieldName -Value "Result: FAILED | $($_.Exception.Message) | $(Get-Date -Format 'MM-dd-yyyy HH:mm')"
    exit 1
}
