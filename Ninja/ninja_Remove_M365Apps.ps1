<#
.SYNOPSIS
    Completely removes Microsoft 365 Apps / Office (Click-to-Run) from a Windows device via NinjaOne.

.DESCRIPTION
    Multi-stage Office removal designed to run as SYSTEM from NinjaOne:

      1. Inventory installed Office products (Add/Remove Programs + ClickToRun registry).
      2. Close running Office apps so the uninstall and scrub aren't blocked.
      3. Stage 1 - Native Click-to-Run uninstall: runs each Office C2R product's own
         OfficeClickToRun.exe uninstall string silently (DisplayLevel=False). No download needed.
      4. Stage 2 - Microsoft Get Help command-line scrub (the replacement for SaRA, which
         Microsoft removed from Windows on 03-10-2026). Downloads the current build fresh each
         run (builds expire 90 days after creation) and runs:
             GetHelpCmd.exe -S OfficeScrubScenario -AcceptEula
         GetHelpCmd extracts SaRACmd.exe to SYSTEM's temp folder and returns while SaRACmd
         keeps working in the background; the script tracks that child process tree and
         waits for it to finish (60 min cap) before verifying, cleaning up, or rebooting.
      5. Stage 3 - Leftover cleanup (only if verification shows no Office left): Office
         scheduled tasks, ClickToRun/Office folders and registry key, broken Start Menu shortcuts.
      6. Optional: remove Store/MSIX Office apps (Microsoft 365 Copilot hub, new Outlook,
         new Teams, OneNote for Windows 10) and machine-wide OneDrive.
      7. Verify, report, optionally schedule a reboot.

    Stage 1 removes every Click-to-Run product (incl. Project/Visio C2R); Stage 2 scrubs whatever it auto-detects.
    Pass/fail is decided by the final verification, never by GetHelpCmd's exit code (it exits 0 even on errors).

.NOTES
    Author:       Chad Markley - Markley Technologies
    Last Edit:    12-04-2026
    GitHub:       MSP-Scripts/ninja/ninja_Remove_M365Apps.ps1
    Environment:  NinjaOne RMM, runs as SYSTEM, Windows 10 22H2 / Windows 11
    Requires:     PowerShell 5.1, outbound HTTPS to aka.ms / download.microsoft.com
    Version:      1.0
    Ninja Note:   Script variables (all Checkbox type, all optional):
                    Dry Run              | dryRun           | Checkbox | Inventory + report only, changes nothing
                    Remove Store Apps    | removeStoreApps  | Checkbox | Remove MS365 Copilot hub, new Outlook, new Teams, OneNote UWP
                    Remove OneDrive      | removeOneDrive   | Checkbox | Run machine-wide OneDrive uninstall
                    Reboot When Done     | rebootWhenDone   | Checkbox | Reboot in 5 min after a clean removal
                  Run As: System. Set the Ninja script timeout to at least 60 minutes;
                  the scrub can take 20-40 min on machines with several Office versions.
                  Log: C:\ProgramData\MarkleyTech\Logs\Remove-M365Apps_<timestamp>.log
    Known Limits: - GetHelpCmd (file version 1.0.0.0, 12-2026) rejects the documented -OfficeVersion
                    switch and prints plain text instead of the documented "NN:" result codes.
                  - Tested on Click-to-Run Microsoft 365 Apps only. Stage 2 removing MSI Office is
                    untested; if it misses anything, verification fails the run (exit 1, no cleanup,
                    no reboot).
                  - Per-user OneDrive installs are reported, not removed (need user context).

.CHANGELOG
    1.0 - 12-04-2026 - Initial release: native C2R uninstall, Get Help scrub with background SaRACmd wait, leftover cleanup, optional Store apps/OneDrive/reboot

.LINK
    https://learn.microsoft.com/en-us/troubleshoot/microsoft-365/admin/miscellaneous/get-help-office-uninstall
    https://learn.microsoft.com/troubleshoot/microsoft-365/admin/miscellaneous/get-help-command-line-overview
#>

#region 64-bit relaunch
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}
#endregion

#region Helpers
$ErrorActionPreference = 'Stop'
$WorkRoot  = 'C:\ProgramData\MarkleyTech\OfficeRemoval'
$LogRoot   = 'C:\ProgramData\MarkleyTech\Logs'
$Stamp     = Get-Date -Format 'yyyyMMdd_HHmmss'
$LogFile   = Join-Path $LogRoot "Remove-M365Apps_$Stamp.log"
$GetHelpUrl = 'https://aka.ms/SaRA_EnterpriseVersionFiles'

New-Item -Path $WorkRoot, $LogRoot -ItemType Directory -Force | Out-Null
Start-Transcript -Path $LogFile -Force | Out-Null

function Write-Log {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR','OK')][string]$Level = 'INFO')
    Write-Host ("[{0}] [{1}] {2}" -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message)
}

function Get-NinjaBool {
    # Ninja checkboxes arrive as the strings "true"/"false"
    param([string]$Name, [bool]$Default = $false)
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    try { return [System.Convert]::ToBoolean($v) } catch { return $Default }
}

function Get-OfficeArpEntries {
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $pattern = '^(Microsoft 365|Microsoft Office|Office 16 Click-to-Run|Microsoft Visio|Microsoft Project|Microsoft Access (database engine|Runtime)|Microsoft Publisher|Microsoft Word|Microsoft Excel|Microsoft Outlook 20|Microsoft PowerPoint|Microsoft OneNote - )'
    Get-ItemProperty -Path $paths -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match $pattern -and $_.SystemComponent -ne 1 } |
        Select-Object DisplayName, DisplayVersion, UninstallString, PSPath,
            @{ n = 'IsC2R'; e = { $_.UninstallString -match 'OfficeClickToRun\.exe' } }
}

function Test-OfficeC2RPresent {
    $cfg = 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration'
    if (Test-Path $cfg) {
        $ids = (Get-ItemProperty $cfg -ErrorAction SilentlyContinue).ProductReleaseIds
        if ($ids) { return $ids }
    }
    return $null
}

function Stop-OfficeApps {
    param([switch]$IncludeOneDrive)
    # Process list taken from Microsoft's documented exit-06 condition, plus new Teams/Outlook
    $names = 'lync','winword','excel','msaccess','mstore','infopath','setlang','msouc','ois',
             'onenote','onenotem','outlook','olk','powerpnt','mspub','groove','visio','winproj',
             'graph','teams','ms-teams'
    if ($IncludeOneDrive) { $names += 'onedrive' }
    $procs = Get-Process -Name $names -ErrorAction SilentlyContinue
    foreach ($p in $procs) {
        Write-Log "Stopping $($p.ProcessName) (PID $($p.Id))"
        try { $p | Stop-Process -Force -ErrorAction Stop } catch { Write-Log "Could not stop $($p.ProcessName): $_" 'WARN' }
    }
    if ($procs) { Start-Sleep -Seconds 5 }
}

function Invoke-C2RNativeUninstall {
    param($Entry)
    if ($Entry.UninstallString -notmatch '^\s*"([^"]+)"\s*(.*)$') {
        Write-Log "Could not parse uninstall string for $($Entry.DisplayName)" 'WARN'; return
    }
    $exe  = $Matches[1]
    $c2rArgs = "$($Matches[2]) DisplayLevel=False"
    if (-not (Test-Path $exe)) { Write-Log "C2R client missing at $exe; skipping to scrub stage" 'WARN'; return }

    Write-Log "Native C2R uninstall: $($Entry.DisplayName)"
    Write-Log "  $exe $c2rArgs"
    $p = Start-Process -FilePath $exe -ArgumentList $c2rArgs -PassThru -WindowStyle Hidden
    $p | Wait-Process -Timeout 1800 -ErrorAction SilentlyContinue

    # OfficeClickToRun hands work to the service, so poll for the ARP key to disappear
    $deadline = (Get-Date).AddMinutes(20)
    while ((Test-Path $Entry.PSPath) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 15 }
    if (Test-Path $Entry.PSPath) { Write-Log "  Still registered after native uninstall: $($Entry.DisplayName)" 'WARN' }
    else { Write-Log "  Removed: $($Entry.DisplayName)" 'OK' }
}

function Get-GetHelpCmd {
    $zip     = Join-Path $WorkRoot 'GetHelpCmd.zip'
    $extract = Join-Path $WorkRoot 'GetHelpCmd'
    Remove-Item $zip, $extract -Recurse -Force -ErrorAction SilentlyContinue

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    Write-Log "Downloading Get Help command-line tool from $GetHelpUrl"
    Invoke-WebRequest -Uri $GetHelpUrl -OutFile $zip -UseBasicParsing
    Expand-Archive -Path $zip -DestinationPath $extract -Force

    # Folder layout inside the zip isn't documented, so search for the exe
    $exe = Get-ChildItem -Path $extract -Filter 'GetHelpCmd.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { throw "GetHelpCmd.exe not found after extracting $zip" }
    Write-Log "GetHelpCmd: $($exe.FullName) (file version $($exe.VersionInfo.FileVersion))"
    return $exe.FullName
}

function Get-ScrubWorkerProcesses {
    # Child processes of the given PIDs (recursive) started after $Since, plus any process
    # whose command line looks like an Office scrub. GetHelpCmd hands the uninstall to a
    # background worker, and which process that is isn't documented, so match both ways.
    param([int[]]$RootIds, [datetime]$Since)
    $all   = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CreationDate -ge $Since -and $_.ProcessId -ne $PID })
    $found = @{}
    $queue = New-Object System.Collections.Queue
    foreach ($r in $RootIds) { $queue.Enqueue([int]$r) }
    while ($queue.Count -gt 0) {
        $id = $queue.Dequeue()
        foreach ($c in ($all | Where-Object { $_.ParentProcessId -eq $id })) {
            if (-not $found.ContainsKey([int]$c.ProcessId)) { $found[[int]$c.ProcessId] = $c; $queue.Enqueue([int]$c.ProcessId) }
        }
    }
    foreach ($c in ($all | Where-Object { $_.CommandLine -match 'OffScrub|OfficeScrub|GetHelp' })) {
        if (-not $found.ContainsKey([int]$c.ProcessId)) { $found[[int]$c.ProcessId] = $c }
    }
    return $found.Values
}

function Invoke-OfficeScrub {
    param([string]$Exe)
    $out = Join-Path $WorkRoot "GetHelp_stdout_$Stamp.txt"
    $err = Join-Path $WorkRoot "GetHelp_stderr_$Stamp.txt"
    # Current GetHelpCmd builds reject -OfficeVersion (documented, but "Invalid command line
    # arguments" as of 12-2026). Without it the scrub auto-detects the installed version.
    $argList  = '-S OfficeScrubScenario -AcceptEula'
    $launch   = (Get-Date).AddSeconds(-2)
    $deadline = (Get-Date).AddMinutes(60)
    $tracked  = @{}
    Write-Log "Running: GetHelpCmd.exe $argList"

    $p = Start-Process -FilePath $Exe -ArgumentList $argList -WorkingDirectory (Split-Path $Exe) `
            -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -WindowStyle Hidden

    # Poll the whole time so short-lived children are recorded while their parent is still alive.
    # GetHelpCmd returns while the uninstall continues in the background, so keep waiting
    # until every tracked worker has exited (or the 60 min deadline passes).
    do {
        Start-Sleep -Seconds 2
        $roots = @($p.Id) + @($tracked.Keys)
        foreach ($w in (Get-ScrubWorkerProcesses -RootIds $roots -Since $launch)) {
            if (-not $tracked.ContainsKey([int]$w.ProcessId)) {
                $tracked[[int]$w.ProcessId] = $w
                Write-Log ("  Scrub process started: {0} (PID {1}) {2}" -f $w.Name, $w.ProcessId, $w.CommandLine)
            }
        }
        $alive = @(Get-Process -Id @($tracked.Keys) -ErrorAction SilentlyContinue)
        if ($p.HasExited -and $alive.Count -gt 0 -and -not $announced) {
            Write-Log "GetHelpCmd returned; waiting for $($alive.Count) background scrub process(es)"
            $announced = $true
        }
    } while ((-not $p.HasExited -or $alive.Count -gt 0) -and (Get-Date) -lt $deadline)

    if ((Get-Date) -ge $deadline) {
        Write-Log 'Scrub still running after 60 min; leaving it running and skipping cleanup/reboot' 'ERROR'
        return 999
    }
    Write-Log ("Scrub finished after {0:N0} seconds ({1} process(es) tracked)" -f ((Get-Date) - $launch).TotalSeconds, $tracked.Count)

    $text = (Get-Content $out -Raw -ErrorAction SilentlyContinue) + (Get-Content $err -Raw -ErrorAction SilentlyContinue)
    if ($text) {
        # Strip the progress spinner (spinner chars, possibly redrawn with backspaces/CRs)
        $text = $text -replace '[\x08\r]', '' -replace '(?:[|/\\-] ?){4,}', ''
        Write-Log "GetHelpCmd output:`n$($text.Trim())"
    }

    # GetHelpCmd exits 0 even on bad arguments, so the exit code is never trusted.
    # The documented "NN:" codes are checked first; current builds print plain text instead.
    if ($text -match '(?m)^\s*(\d{2}):')                { return [int]$Matches[1] }
    if ($text -match 'Invalid command line arguments')  { Write-Log 'GetHelpCmd rejected the arguments' 'ERROR'; return 998 }
    if ($text -match 'Scenario completed successfully') { return 0 }
    Write-Log "No recognized result in GetHelpCmd output (process exit code $($p.ExitCode))" 'WARN'
    return 997
}

function Remove-StoreOfficeApps {
    $apps = 'Microsoft.MicrosoftOfficeHub', 'Microsoft.OutlookForWindows', 'MSTeams', 'Microsoft.Office.OneNote'
    foreach ($a in $apps) {
        Get-AppxPackage -AllUsers -Name $a -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Log "Removing Appx $($_.PackageFullName) (all users)"
            try { Remove-AppxPackage -Package $_.PackageFullName -AllUsers -ErrorAction Stop } catch { Write-Log "  $_" 'WARN' }
        }
        Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object DisplayName -eq $a | ForEach-Object {
            Write-Log "Deprovisioning $($_.PackageName)"
            try { Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -AllUsers -ErrorAction Stop | Out-Null } catch { Write-Log "  $_" 'WARN' }
        }
    }
}

function Remove-OneDriveMachineWide {
    Stop-OfficeApps -IncludeOneDrive
    $setups = @(
        Get-ChildItem "$env:ProgramFiles\Microsoft OneDrive\*\OneDriveSetup.exe" -ErrorAction SilentlyContinue
        Get-ChildItem "${env:ProgramFiles(x86)}\Microsoft OneDrive\*\OneDriveSetup.exe" -ErrorAction SilentlyContinue
    ) | Sort-Object LastWriteTime -Descending | Select-Object -First 1

    if ($setups) {
        Write-Log "Uninstalling machine-wide OneDrive: $($setups.FullName) /uninstall /allusers"
        Start-Process -FilePath $setups.FullName -ArgumentList '/uninstall /allusers' -Wait -WindowStyle Hidden
    } else {
        Write-Log 'No machine-wide OneDrive install found'
    }
    $perUser = Get-ChildItem 'C:\Users\*\AppData\Local\Microsoft\OneDrive\OneDrive.exe' -ErrorAction SilentlyContinue
    foreach ($u in $perUser) {
        Write-Log "Per-user OneDrive remains (needs a user-context uninstall): $($u.FullName)" 'WARN'
    }
}

function Invoke-LeftoverCleanup {
    Write-Log 'Removing Office scheduled tasks'
    Get-ScheduledTask -TaskPath '\Microsoft\Office\*' -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Log "  Task: $($_.TaskPath)$($_.TaskName)"
        Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
    }

    $folders = @(
        "$env:ProgramFiles\Microsoft Office",
        "${env:ProgramFiles(x86)}\Microsoft Office",
        "$env:CommonProgramFiles\Microsoft Shared\ClickToRun",
        "$env:ProgramData\Microsoft\ClickToRun"
    )
    foreach ($f in $folders) {
        if (Test-Path $f) {
            Write-Log "  Folder: $f"
            Remove-Item $f -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path $f) { Write-Log "    Partially removed (files in use; clears after reboot)" 'WARN' }
        }
    }

    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun') {
        Write-Log '  Registry: HKLM\SOFTWARE\Microsoft\Office\ClickToRun'
        Remove-Item 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun' -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Only delete shortcuts whose target no longer exists
    Write-Log 'Removing broken Start Menu shortcuts'
    $shell = New-Object -ComObject WScript.Shell
    $menus = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs") +
             (Get-ChildItem 'C:\Users\*\AppData\Roaming\Microsoft\Windows\Start Menu\Programs' -Directory -ErrorAction SilentlyContinue).FullName
    foreach ($m in $menus) {
        Get-ChildItem $m -Filter *.lnk -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
            $t = $shell.CreateShortcut($_.FullName).TargetPath
            if ($t -match '\\Microsoft Office\\' -and -not (Test-Path $t)) {
                Write-Log "  Shortcut: $($_.FullName)"
                Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
            }
        }
    }
    $tools = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Microsoft Office Tools"
    if ((Test-Path $tools) -and -not (Get-ChildItem $tools -Recurse -File)) { Remove-Item $tools -Recurse -Force -ErrorAction SilentlyContinue }
}
#endregion

#region Main
$exitCode = 0
try {
    $DryRun          = Get-NinjaBool 'dryRun'
    $RemoveStoreApps = Get-NinjaBool 'removeStoreApps'
    $RemoveOneDrive  = Get-NinjaBool 'removeOneDrive'
    $RebootWhenDone  = Get-NinjaBool 'rebootWhenDone'
    Write-Log "Options: DryRun=$DryRun RemoveStoreApps=$RemoveStoreApps RemoveOneDrive=$RemoveOneDrive RebootWhenDone=$RebootWhenDone"
    Write-Log "Running as: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"

    # --- Inventory ---
    $before = @(Get-OfficeArpEntries)
    $c2rIds = Test-OfficeC2RPresent
    Write-Log "Office entries found: $($before.Count)"
    $before | ForEach-Object { Write-Log ("  {0} {1} [{2}]" -f $_.DisplayName, $_.DisplayVersion, $(if ($_.IsC2R) { 'C2R' } else { 'MSI/Other' })) }
    if ($c2rIds) { Write-Log "ClickToRun ProductReleaseIds: $c2rIds" }

    if ($DryRun) {
        if ($before.Count -eq 0 -and -not $c2rIds) { Write-Log 'DRY RUN: no Office found; a live run would only run the Get Help scrub and leftover cleanup.' 'WARN' }
        else { Write-Log 'DRY RUN: no changes made. A live run would close apps, uninstall the C2R products above, run the Get Help scrub and clean up leftovers.' 'WARN' }
        if ($RemoveStoreApps) { Get-AppxPackage -AllUsers -Name 'Microsoft.MicrosoftOfficeHub','Microsoft.OutlookForWindows','MSTeams','Microsoft.Office.OneNote' -ErrorAction SilentlyContinue | ForEach-Object { Write-Log "  Would remove Appx: $($_.Name)" } }
        exit 0   # finally block still runs
    }

    # --- Close apps ---
    Stop-OfficeApps -IncludeOneDrive:$RemoveOneDrive

    # --- Stage 1: native C2R uninstall ---
    $c2r = $before | Where-Object IsC2R
    if ($c2r) {
        Write-Log '=== Stage 1: Native Click-to-Run uninstall ==='
        foreach ($e in $c2r) {
            if (Test-Path $e.PSPath) { Invoke-C2RNativeUninstall -Entry $e }   # one uninstall can remove sibling language entries
        }
    }

    # --- Stage 2: Get Help scrub (always runs; catches MSI + leftovers) ---
    Write-Log '=== Stage 2: Get Help OfficeScrubScenario ==='
    $scrubBusy = $false
    try {
        $ghExe = Get-GetHelpCmd
        Stop-OfficeApps
        $code = Invoke-OfficeScrub -Exe $ghExe
        if ($code -eq 6) {
            Write-Log 'Code 06 (Office apps running). Closing apps and retrying once.' 'WARN'
            Stop-OfficeApps; $code = Invoke-OfficeScrub -Exe $ghExe
        }
        switch ($code) {
            0       { Write-Log 'Scrub reported success and its background work has finished' 'OK' }
            { $_ -in 66, 68 } { Write-Log "Scrub result $($code): no Office found to scrub (expected if Stage 1 removed everything)" 'OK' }
            10      { Write-Log 'Scrub result 10: not elevated. Unexpected under SYSTEM.' 'ERROR' }
            8       { Write-Log 'Scrub result 08: multiple Office versions detected; Get Help CLI cannot pick one without -OfficeVersion' 'ERROR' }
            999     { Write-Log 'Scrub timed out' 'ERROR'; $scrubBusy = $true }
            9       { Write-Log 'Scrub result 09: Get Help reported failure to remove Office' 'ERROR' }
            { $_ -in 997, 998 } { Write-Log 'Scrub did not run or returned no result code; relying on verification step' 'WARN' }
            default { Write-Log "Scrub result $($code): see output above" 'WARN' }
        }
    } catch {
        Write-Log "Get Help stage failed: $_" 'ERROR'
    }

    # --- Verify Office ---
    $after = @(Get-OfficeArpEntries)
    $c2rLeft = Test-OfficeC2RPresent
    $officeClean = ($after.Count -eq 0 -and -not $c2rLeft -and -not $scrubBusy)

    # --- Stage 3: leftovers (only when Office is confirmed gone) ---
    if ($officeClean) {
        Write-Log '=== Stage 3: Leftover cleanup ==='
        Invoke-LeftoverCleanup
    } else {
        Write-Log 'Office still detected or scrub still running; skipping leftover cleanup' 'WARN'
    }

    # --- Optional components ---
    if ($RemoveStoreApps) { Write-Log '=== Optional: Store Office apps ==='; Remove-StoreOfficeApps }
    if ($RemoveOneDrive)  { Write-Log '=== Optional: OneDrive ==='; Remove-OneDriveMachineWide }

    # --- Report ---
    Write-Log '=== Result ==='
    if ($officeClean) {
        Write-Log 'Microsoft 365 / Office fully removed. A reboot is recommended to finish cleanup.' 'OK'
        if ($RebootWhenDone) {
            Write-Log 'Scheduling reboot in 5 minutes'
            & shutdown.exe /r /t 300 /c "Markley Technologies: restarting to finish Microsoft Office removal." | Out-Null
        }
    } else {
        Write-Log 'Office still present after all stages:' 'ERROR'
        $after | ForEach-Object { Write-Log "  $($_.DisplayName) $($_.DisplayVersion)" 'ERROR' }
        if ($c2rLeft) { Write-Log "  ClickToRun config still lists: $c2rLeft" 'ERROR' }
        Write-Log 'Reboot the device and run this script again; a pending reboot often blocks the scrub.' 'WARN'
        $exitCode = 1
    }
}
catch {
    Write-Log "Unhandled error: $_" 'ERROR'
    $exitCode = 1
}
finally {
    Write-Log "Log: $LogFile"
    Stop-Transcript | Out-Null
}
exit $exitCode
#endregion
