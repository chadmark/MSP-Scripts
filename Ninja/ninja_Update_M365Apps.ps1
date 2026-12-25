<#
.SYNOPSIS
    Checks Microsoft 365 Apps (Click-to-Run) against the latest build on its channel and, unless set to check only, updates it. Optional HTML report to NinjaOne.

.DESCRIPTION
    Replaces the separate Office version/channel report script. Designed to run as SYSTEM from NinjaOne,
    so no user needs to be logged in.

    Version check (always runs):
      - Installed build from the Click-to-Run Inventory key (OfficePackageVersion), per Microsoft guidance (09-2026).
      - Update channel identified by GUID (cloud policy > GPO policy > UpdateChannel > CDNBaseUrl).
      - Latest build and end-of-support date from Microsoft's release feed
        (clients.config.office.net/releases/v1.0/OfficeReleases).

    Check only mode (versionCheckOnly = true):
      - Reports Up to Date / Update Available / Newer Than Published / Potentially Unsupported and exits. No changes.

    Full run (default):
      - Already current: reports Up to Date and exits.
      - Behind: records logged-on users and open Office apps (PID/start time), runs OfficeC2RClient.exe /update user (silent),
        polls OfficePackageVersion until the target build lands or the timeout is hit, and reports the result.
      - Reports whether open Office apps were closed and reopened, closed, or left running by the updater.
        Office closes and restores open apps on its own when the update is ready; an app with unsaved work holds the
        update, which is reported as Update Staged (applies when the user closes the app).
      - On failure or timeout, pulls error lines from the newest Click-to-Run log in C:\Windows\Temp.

    Observed update times in testing: 3.5 to 10 minutes.

    Optional: writes an HTML status table to the devhtml WYSIWYG field (writeDevhtml = true).
    Logs to C:\ProgramData\MarkleyTech\Logs\M365AppsUpdate_<timestamp>.log (30-day retention).

.NOTES
    Author:       Chad Markley - Markley Technologies
    Last Edit:    12-08-2026
    GitHub:       MSP-Scripts/ninja/ninja_Update_M365Apps.ps1
    Environment:  NinjaOne, run as SYSTEM
    Requires:     PowerShell 5.1+, Microsoft 365 Apps / Office 2019+ Click-to-Run
    Version:      1.0
    Ninja Note:   Script variables (all optional):
                    - Version Check Only  | versionCheckOnly | Checkbox | Report version status only, no update. Default: false
                    - Write Devhtml       | writeDevhtml     | Checkbox | Write the HTML status report to the devhtml field. Default: false
                    - Force App Shutdown  | forceAppShutdown | Checkbox | Passed to OfficeC2RClient. Office closed/reopened apps with it on or off in testing. Default: false
                    - Timeout Minutes     | timeoutMinutes   | Integer  | How long to wait for the new build to land. Recommended: 15. Default: 45
                  Run As: System. Set the Ninja script timeout at least 5 min longer than Timeout Minutes.
                  The devhtml WYSIWYG field must allow Automation write access. Best run after hours.

.CHANGELOG
    1.0 - 12-08-2026 - Initial release. Combines the Office version/channel report with a SYSTEM-context update: check-only mode, Inventory-based version detection, GUID channel matching, end-of-support check, version polling, before/after Office app tracking, staged detection, C2R log diagnostics, optional devhtml HTML report, and logging.

.LINK
    https://github.com/chadmark/MSP-Scripts
    https://learn.microsoft.com/en-us/microsoft-365-apps/updates/microsoft-guidance-on-office-build-install
#>

#region ---------- Settings / Ninja variables ----------
$ReportField   = 'devhtml'
$LogDir        = 'C:\ProgramData\MarkleyTech\Logs'
$LogRetainDays = 30
$PollSeconds   = 30
$ReleaseFeed   = 'https://clients.config.office.net/releases/v1.0/OfficeReleases'
$InventoryKey  = 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Inventory\Office\16.0'
$C2RConfigKey  = 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration'
$PolicyKeys    = @(
    'HKLM:\SOFTWARE\Policies\Microsoft\cloud\office\16.0\Common\officeupdate',   # Cloud Policy / Intune (higher priority)
    'HKLM:\SOFTWARE\Policies\Microsoft\office\16.0\Common\officeupdate'          # GPO
)
$OfficeProcs   = 'WINWORD','EXCEL','OUTLOOK','POWERPNT','MSACCESS','ONENOTE','MSPUB','VISIO','WINPROJ','lync'

# Ninja checkboxes arrive as the string "true"/"false", so compare as strings
$CheckOnly      = ("$env:versionCheckOnly" -eq 'true')
$WriteReport    = ("$env:writeDevhtml"     -eq 'true')
$ForceShutdown  = ("$env:forceAppShutdown" -eq 'true')
$TimeoutMinutes = if ("$env:timeoutMinutes" -match '^\d+$') { [int]$env:timeoutMinutes } else { 45 }

# Report state, filled in as the script runs
$Report = [ordered]@{
    Mode         = $(if ($CheckOnly) { 'Version Check Only' } else { 'Check + Update' })
    StartVersion = ''
    Installed    = 'Unknown'
    Channel      = 'Unknown'
    Latest       = 'Unknown'
    EndOfSupport = ''
    Status       = 'Unknown'
    Color        = '#6B7280'
    Notes        = [System.Collections.Generic.List[string]]::new()
}
#endregion

#region ---------- Logging / helpers ----------
if (-not (Test-Path $LogDir)) { New-Item -Path $LogDir -ItemType Directory -Force | Out-Null }
Get-ChildItem $LogDir -Filter 'M365AppsUpdate_*.log' -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetainDays) } |
    Remove-Item -Force -ErrorAction SilentlyContinue

$LogFile = Join-Path $LogDir ("M365AppsUpdate_{0}.log" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
Start-Transcript -Path $LogFile -Force | Out-Null

function Write-Log {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR','OK')][string]$Level = 'INFO')
    Write-Output ("[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message)
}

function Add-Note { param([string]$Text) $Report.Notes.Add($Text) }

function Get-ChannelId {
    # Pulls the channel GUID out of any CDN URL, so host differences don't break matching
    param([AllowNull()][string]$Value)
    if ($Value -match '([a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12})') {
        return $Matches[1].ToLowerInvariant()
    }
    return $null
}

function Get-InstalledVersion {
    # Microsoft-recommended source; VersionToReport is telemetry and can run ahead of what's on disk
    $inv = (Get-ItemProperty -Path $InventoryKey -Name OfficePackageVersion -ErrorAction SilentlyContinue).OfficePackageVersion
    if ($inv) { return [version]$inv }
    $vtr = (Get-ItemProperty -Path $C2RConfigKey -Name VersionToReport -ErrorAction SilentlyContinue).VersionToReport
    if ($vtr) { $script:UsedFallbackVersion = $true; return [version]$vtr }
    return $null
}

function ConvertTo-SafeHtml { param([AllowNull()][object]$Value) [System.Net.WebUtility]::HtmlEncode([string]$Value) }

function Write-DevhtmlReport {
    if (-not $WriteReport) { return }
    $cell = 'padding:5px;border:1px solid #ddd;'
    $th   = "${cell}text-align:left;width:35%;"
    $rows = [System.Text.StringBuilder]::new()
    $addRow = {
        param($Label, $Value, $Style = '')
        [void]$rows.AppendLine("<tr><th style='$th'>$(ConvertTo-SafeHtml $Label)</th><td style='$cell$Style'>$(ConvertTo-SafeHtml $Value)</td></tr>")
    }
    & $addRow 'Mode'              $Report.Mode
    if ($Report.StartVersion) { & $addRow 'Previous Version' $Report.StartVersion }
    & $addRow 'Installed Version' $Report.Installed
    & $addRow 'Update Channel'    $Report.Channel
    & $addRow 'Latest Version'    $Report.Latest
    if ($Report.EndOfSupport) { & $addRow 'Build End of Support' $Report.EndOfSupport }
    & $addRow 'Status'            $Report.Status "color:$($Report.Color);font-weight:bold;"

    $notes = ($Report.Notes | ForEach-Object { ConvertTo-SafeHtml $_ }) -join '<br>'
    $stamp = ConvertTo-SafeHtml (Get-Date -Format 'MM-dd-yyyy hh:mm tt')

    $Html = @"
<div style='font-family:Calibri, sans-serif;'>
<table style='width:100%;border-collapse:collapse;font-size:13px;'>
$($rows.ToString())</table>
<p style='font-size:12px;color:#666;'>$notes</p>
<p style='font-size:11px;color:#999;'>Microsoft 365 Apps check - last run $stamp</p>
</div>
"@
    try {
        if (Get-Command Set-NinjaProperty -ErrorAction SilentlyContinue) {
            Set-NinjaProperty -Name $ReportField -Value $Html -Type 'WYSIWYG' -ErrorAction Stop
        } elseif (Get-Command Ninja-Property-Set -ErrorAction SilentlyContinue) {
            Ninja-Property-Set $ReportField $Html
        } else {
            Write-Log 'No NinjaOne property cmdlet found. Skipping devhtml write.' 'WARN'; return
        }
        Write-Log "Wrote HTML report to '$ReportField'."
    } catch {
        Write-Log "Could not write '$ReportField': $($_.Exception.Message)" 'WARN'
    }
}

function Exit-Script {
    param([int]$Code, [string]$Status, [string]$Color = '#D97706', [string]$Note = '')
    $Report.Status = $Status
    $Report.Color  = $Color
    if ($Note) { $Report.Notes.Insert(0, $Note) }
    Write-Log '-----------------------------------'
    Write-Log "Mode:      $($Report.Mode)"
    if ($Report.StartVersion) { Write-Log "Previous:  $($Report.StartVersion)" }
    Write-Log "Installed: $($Report.Installed)"
    Write-Log "Channel:   $($Report.Channel)"
    Write-Log "Latest:    $($Report.Latest)"
    # Tag follows the outcome: failure = ERROR, current/updated = OK, behind or needs attention = WARN
    $statusLevel = if ($Code -ne 0) { 'ERROR' } elseif ($Color -eq '#16A34A') { 'OK' } elseif ($Color -eq '#6B7280') { 'INFO' } else { 'WARN' }
    Write-Log "Status:    $Status" $statusLevel
    foreach ($n in $Report.Notes) { Write-Log "Note:      $n" }
    Write-Log '-----------------------------------'
    Write-DevhtmlReport
    Write-Log "Log file: $LogFile"
    Stop-Transcript | Out-Null
    exit $Code
}
#endregion

#region ---------- Detect install ----------
$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
Write-Log "Running as: $($identity.Name) | Mode: $($Report.Mode)"
if ($identity.User.Value -ne 'S-1-5-18') {
    Write-Log 'Not running as SYSTEM. This works as an admin too, but NinjaOne should be set to Run As: System.' 'WARN'
}

$C2RClient = @(
    "$env:ProgramFiles\Common Files\microsoft shared\ClickToRun\OfficeC2RClient.exe",
    "${env:ProgramFiles(x86)}\Common Files\microsoft shared\ClickToRun\OfficeC2RClient.exe"
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

$C2RConfig    = Get-ItemProperty -Path $C2RConfigKey -ErrorAction SilentlyContinue
$Inventory    = Get-ItemProperty -Path $InventoryKey -ErrorAction SilentlyContinue
$StartVersion = Get-InstalledVersion

if ((-not $C2RConfig -and -not $Inventory) -or -not $StartVersion) {
    Exit-Script 0 'Not Installed' '#6B7280' 'Office Click-to-Run was not detected.'
}
$Report.Installed = "$StartVersion"
if ($UsedFallbackVersion) {
    Add-Note 'Inventory OfficePackageVersion missing; used VersionToReport, which can show a newer build than is installed.'
    Write-Log 'Inventory OfficePackageVersion not found. Falling back to VersionToReport.' 'WARN'
}

$Products = if ($Inventory.OfficeProductReleaseIds) { $Inventory.OfficeProductReleaseIds } else { $C2RConfig.ProductReleaseIds }
Write-Log "Installed version: $StartVersion ($($C2RConfig.Platform))"
Write-Log "Products: $Products"
#endregion

#region ---------- Channel detection ----------
# First policy key with an UpdatePath wins (cloud > GPO); then UpdateChannel; then install-time CDNBaseUrl
$PolicyPath = $null; $PolicyTarget = $null; $PolicyDisabled = $false
foreach ($pk in $PolicyKeys) {
    $p = Get-ItemProperty -Path $pk -ErrorAction SilentlyContinue
    if (-not $p) { continue }
    if ($p.enableautomaticupdates -eq 0) { $PolicyDisabled = $true }
    if (-not $PolicyTarget -and $p.updatetargetversion) { $PolicyTarget = $p.updatetargetversion }
    if (-not $PolicyPath -and $p.updatepath) { $PolicyPath = [string]$p.updatepath }
}

$UpdateSource = @($PolicyPath, $C2RConfig.UpdateChannel, $C2RConfig.UpdateUrl, $C2RConfig.CDNBaseUrl) |
                Where-Object { $_ } | Select-Object -First 1
$ChannelId    = Get-ChannelId $UpdateSource
Write-Log "Effective update source: $UpdateSource"
Write-Log "Channel ID: $(if ($ChannelId) { $ChannelId } else { 'not a CDN channel' })"

$ChannelPending = $false
if ($PolicyPath -and $C2RConfig.UpdateChannel -and (Get-ChannelId $PolicyPath) -ne (Get-ChannelId $C2RConfig.UpdateChannel)) {
    $ChannelPending = $true
    Add-Note 'Policy UpdatePath differs from the active UpdateChannel; a channel change may be pending.'
    Write-Log 'Policy UpdatePath differs from UpdateChannel. Channel transition may be pending.' 'WARN'
}
if (-not $C2RConfig.UpdateChannel -and -not $PolicyPath -and $C2RConfig.CDNBaseUrl) {
    Add-Note 'Active channel not set; used the original install channel (CDNBaseUrl).'
}
if ($C2RConfig.UpdatesEnabled -eq 'False') {
    Add-Note 'Automatic updates disabled in C2R config (ODT UpdatesEnabled=False).'
    Write-Log 'UpdatesEnabled=False in C2R config.' 'WARN'
}
if ($PolicyDisabled) {
    Add-Note 'Automatic updates disabled by policy.'
    Write-Log 'Policy disables automatic updates.' 'WARN'
}
if ($PolicyTarget -or $C2RConfig.UpdateToVersion) {
    Add-Note "Target version pinned ($PolicyTarget$($C2RConfig.UpdateToVersion)); Office will not update past it."
    Write-Log "Target version pinned (policy: '$PolicyTarget' / config: '$($C2RConfig.UpdateToVersion)')." 'WARN'
}
#endregion

#region ---------- Latest build + support status ----------
$TargetVersion = $null
$PastEOS       = $false
if ($ChannelId) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $releases = Invoke-RestMethod -Uri $ReleaseFeed -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
        $match = $releases | Where-Object {
            @($_.officeVersions) | Where-Object { (Get-ChannelId ([string]$_.cdnBaseUrl)) -eq $ChannelId }
        } | Select-Object -First 1

        if ($match -and $match.latestVersion) {
            $TargetVersion  = [version]$match.latestVersion
            $Report.Channel = [string]$match.channel
            $Report.Latest  = "$TargetVersion"
            Write-Log "Channel: $($Report.Channel) | Latest available build: $TargetVersion"

            # End-of-support date for the installed build.
            # The feed lists only builds Microsoft still publishes for the channel; 0001-01-01 means no end date is set.
            $ours = @($match.officeVersions) | Where-Object { $_.legacyVersion -eq "$StartVersion" } | Select-Object -First 1
            $eos  = [datetime]::MinValue
            if (-not $ours) {
                Add-Note 'Installed build is no longer listed in Microsoft release data for this channel (likely an older, out-of-support version).'
                Write-Log "Installed build $StartVersion not listed in the release feed for this channel." 'WARN'
            } elseif (-not $ours.endOfSupportDate -or $ours.endOfSupportDate -like '0001-01-01*') {
                $Report.EndOfSupport = 'None set (supported)'
            } elseif ([datetime]::TryParse([string]$ours.endOfSupportDate, [ref]$eos)) {
                $Report.EndOfSupport = $eos.ToString('MM-dd-yyyy')
                if ($eos.ToUniversalTime() -lt (Get-Date).ToUniversalTime()) {
                    $PastEOS = $true
                    Write-Log "Installed build $StartVersion passed end of support on $($Report.EndOfSupport)." 'WARN'
                }
            }
        } else {
            $Report.Channel = $ChannelId
            Add-Note "Channel $ChannelId not found in Microsoft release data."
            Write-Log "Channel $ChannelId not found in release feed." 'WARN'
        }
    } catch {
        Add-Note "Microsoft release feed unavailable: $($_.Exception.Message)"
        Write-Log "Could not reach release feed: $($_.Exception.Message)" 'WARN'
    }
} else {
    $Report.Channel = 'Local/UNC source'
    Add-Note "Update source is not the Office CDN ($UpdateSource); latest build cannot be checked."
    Write-Log 'Update source is a local/UNC path or unknown.' 'WARN'
}
#endregion

#region ---------- Evaluate ----------
if ($TargetVersion) {
    if ($StartVersion -eq $TargetVersion) {
        if ($ChannelPending) { Exit-Script 0 'Channel Verification Needed' '#D97706' 'Installed build matches the latest for the active channel, but a channel change looks pending.' }
        Exit-Script 0 'Up to Date' '#16A34A' 'Installed build matches the latest published build for this channel.'
    }
    if ($StartVersion -gt $TargetVersion) {
        Exit-Script 0 'Newer Than Published' '#D97706' 'Installed build is newer than the published latest (preview build, feed delay, or channel change).'
    }
    Write-Log "Update available: $StartVersion -> $TargetVersion" 'WARN'
}

if ($CheckOnly) {
    if (-not $TargetVersion) { Exit-Script 1 'Unable to Verify' '#D97706' 'Could not determine the latest build for this channel.' }
    if ($PastEOS) { Exit-Script 1 'Potentially Unsupported' '#DC2626' "Update available ($TargetVersion). Installed build is past end of support." }
    Exit-Script 0 'Update Available' '#D97706' "Installed build is older than the latest published build ($TargetVersion)."
}
#endregion

#region ---------- Update preflight ----------
$Report.StartVersion = "$StartVersion"
if ($PastEOS) { Add-Note "Starting build was past end of support ($($Report.EndOfSupport))." }
if (-not $TargetVersion) { Add-Note 'Latest build unknown; success is judged by the installed version changing.' }

if (-not $C2RClient) { Exit-Script 1 'Update Failed' '#DC2626' 'OfficeC2RClient.exe not found. Office install may be damaged.' }

$svc = Get-Service -Name 'ClickToRunSvc' -ErrorAction SilentlyContinue
if (-not $svc)                     { Exit-Script 1 'Update Failed' '#DC2626' 'ClickToRunSvc service not found. Office install may be damaged.' }
if ($svc.StartType -eq 'Disabled') { Exit-Script 1 'Update Failed' '#DC2626' 'ClickToRunSvc is Disabled. Updates cannot run.' }
if ($svc.Status -ne 'Running') {
    Write-Log 'ClickToRunSvc not running. Starting it.' 'WARN'
    try { Start-Service ClickToRunSvc -ErrorAction Stop }
    catch { Exit-Script 1 'Update Failed' '#DC2626' "Could not start ClickToRunSvc: $($_.Exception.Message)" }
}

$LoggedOn = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue |
              ForEach-Object { (Invoke-CimMethod -InputObject $_ -MethodName GetOwner).User } |
              Where-Object { $_ } | Sort-Object -Unique)
Write-Log ("Logged-on users: {0}" -f $(if ($LoggedOn) { $LoggedOn -join ', ' } else { 'none' }))

# Keep the process IDs so we can tell afterward whether the updater closed/reopened the apps
$RunningProcs = @(Get-Process -Name $OfficeProcs -ErrorAction SilentlyContinue)
$Running      = @($RunningProcs | Select-Object -ExpandProperty Name -Unique)
if ($Running) {
    foreach ($rp in $RunningProcs) { Write-Log ("Office app open: {0} (PID {1}, started {2})" -f $rp.Name, $rp.Id, $rp.StartTime) }
} else { Write-Log 'No Office apps open.' }

$WillStage = ($Running -and -not $ForceShutdown)   # informational only; see Trigger update region
if ($WillStage) {
    Write-Log 'Apps are open and forceAppShutdown is off. Office may still close and reopen them when the update is ready.' 'WARN'
}
#endregion

#region ---------- Trigger update ----------
$C2RArgs = @(
    '/update', 'user',
    'displaylevel=false',
    'updatepromptuser=false',
    ("forceappshutdown={0}" -f $ForceShutdown.ToString().ToLower())
)
Write-Log "Launching: OfficeC2RClient.exe $($C2RArgs -join ' ')"
try {
    $proc = Start-Process -FilePath $C2RClient -ArgumentList $C2RArgs -PassThru -Wait -WindowStyle Hidden -ErrorAction Stop
    Write-Log "OfficeC2RClient exit code: $($proc.ExitCode)"
    if ($proc.ExitCode -ne 0) { Write-Log 'Non-zero exit from OfficeC2RClient. Continuing to monitor in case the service picked it up.' 'WARN' }
} catch {
    Exit-Script 1 'Update Failed' '#DC2626' "Failed to launch OfficeC2RClient: $($_.Exception.Message)"
}

# No early exit when apps are open: testing (12-08-2026) showed Office closes and reopens the apps itself
# once the update is ready, even with forceappshutdown=false. Monitor and report what actually happened.
#endregion

#region ---------- Monitor ----------
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$done     = $false
Write-Log "Monitoring for up to $TimeoutMinutes minutes (every $PollSeconds s)..."

while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds $PollSeconds
    # OfficeC2RClient hands off and exits within seconds; ClickToRunSvc does the work, so watch the version only
    $now = Get-InstalledVersion
    Write-Log ("Installed: {0} | Elapsed: {1:N1} min" -f $now, ((Get-Date) - $deadline.AddMinutes(-$TimeoutMinutes)).TotalMinutes)

    if ($TargetVersion) { if ($now -ge $TargetVersion) { $done = $true; break } }
    elseif ($now -gt $StartVersion) { $done = $true; break }
}

$EndVersion = Get-InstalledVersion
$Report.Installed = "$EndVersion"

# Report what actually happened to apps that were open before the update.
# Office restores closed apps shortly after applying, so give it a moment before checking.
if ($RunningProcs -and $done) {
    Write-Log 'Waiting 60 s for Office to restore closed apps before checking...'
    Start-Sleep -Seconds 60
}
if ($RunningProcs) {
    $after    = @(Get-Process -Name $OfficeProcs -ErrorAction SilentlyContinue)
    $samePids = @($RunningProcs | Where-Object { $after.Id -contains $_.Id } | Select-Object -ExpandProperty Name -Unique)
    $reopened = @($after | Where-Object { $RunningProcs.Id -notcontains $_.Id } | Select-Object -ExpandProperty Name -Unique)
    $closed   = @($Running | Where-Object { $samePids -notcontains $_ -and $reopened -notcontains $_ })
    foreach ($ap in $after) { Write-Log ("Office app now: {0} (PID {1}, started {2})" -f $ap.Name, $ap.Id, $ap.StartTime) }
    if ($reopened) { Add-Note "Office apps closed and reopened by the updater: $($reopened -join ', ')." }
    if ($closed)   { Add-Note "Office apps closed by the update and not reopened: $($closed -join ', ')." }
    # Only worth calling out when the build changed underneath a still-running app; the staged case has its own note
    if ($samePids -and $EndVersion -gt $StartVersion) { Add-Note "Office apps never closed (same process still running): $($samePids -join ', '). They will run the old build until restarted." }
}

if ($done) {
    Exit-Script 0 'Updated' '#16A34A' "Was behind. Updated $StartVersion -> $EndVersion."
}
#endregion

# Timed out, but the original Office processes are still running and nothing changed: Office is waiting on the apps
# (e.g. unsaved work or a running macro). Treat as staged, not failed.
if ($RunningProcs -and $samePids -and $EndVersion -eq $StartVersion) {
    Exit-Script 0 'Update Staged' '#D97706' "Was behind ($StartVersion). Update triggered; Office did not restart the open apps within $TimeoutMinutes min ($($samePids -join ', ')). It applies when they close."
}

#region ---------- Failure diagnostics ----------
Write-Log 'Update did not complete in time. Checking newest Click-to-Run log in C:\Windows\Temp...' 'WARN'
$c2rLog = Get-ChildItem "$env:windir\Temp" -Filter "$env:COMPUTERNAME-*.log" -ErrorAction SilentlyContinue |
          Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($c2rLog) {
    Write-Log "C2R log: $($c2rLog.FullName)"
    Add-Note "See C2R log $($c2rLog.Name) and $LogFile."
    Select-String -Path $c2rLog.FullName -Pattern 'error|fail|0x8' |
        Select-Object -Last 15 | ForEach-Object { Write-Log $_.Line.Trim() 'ERROR' }
} else {
    Add-Note "See $LogFile."
    Write-Log 'No C2R log found in C:\Windows\Temp.' 'WARN'
}

if ($EndVersion -gt $StartVersion) {
    Exit-Script 1 'Partially Updated' '#D97706' "Moved $StartVersion -> $EndVersion but target $TargetVersion was not reached in $TimeoutMinutes min."
} else {
    Exit-Script 1 'Update Failed' '#DC2626' "Timed out after $TimeoutMinutes min. Still on $StartVersion."
}
#endregion
