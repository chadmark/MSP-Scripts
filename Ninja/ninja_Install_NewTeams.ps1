<#
.SYNOPSIS
    Installs or updates the new Microsoft Teams client machine-wide. Built to run as SYSTEM.
.DESCRIPTION
    Downloads the latest teamsbootstrapper.exe and runs it in online provisioning mode (-p), which
    detects the CPU architecture, downloads the most recent new Teams MSIX from Microsoft and
    provisions it for all users on the machine. Running it again on a machine that already has
    Teams re-provisions the current release, so the script always leaves the latest version in place.

    If the classic "Teams Machine-Wide Installer" is found, it is removed with the bootstrapper's
    documented -u switch (replaces the Get-Package / Uninstall-Package method).

    Runs as SYSTEM (NinjaOne "Run As: System"), so no domain admin or local admin credentials are
    needed. If launched from a 32-bit PowerShell host on a 64-bit OS, it relaunches itself in
    64-bit PowerShell because the Appx cmdlets do not work under WOW64.

    Output is written to the Ninja activity log and to a transcript file:
    C:\ProgramData\MarkleyTech\Logs\ninja_Install_NewTeams.log
.NOTES
    Author:       Chad Markley / Markley Technologies
    Last Edit:    12-17-2026
    GitHub:       MSP-Scripts/ninja/ninja_Install_NewTeams.ps1
    Environment:  NinjaOne, Windows 10/11 (64-bit or ARM64), Windows PowerShell 5.1
    Requires:     SYSTEM or local admin context; HTTPS access to go.microsoft.com and the Teams CDN
    Version:      1.0
    Ninja Note:   No script variables or custom fields required. Run As: System. Timeout: 15 minutes.
                  Exit 0 = Teams provisioned/updated, Exit 1 = failure (see activity log or transcript).
    Based on:     InstallTeams.ps1 by Aaron J. Stevenson (github.com/wise-io/scripts)
.CHANGELOG
    1.0 - 12-17-2026 - Initial version. Runs as SYSTEM, 64-bit relaunch, online bootstrapper -p (always latest), bootstrapper JSON result check, classic removal via -u, transcript logging.
.LINK
    https://learn.microsoft.com/en-us/microsoftteams/new-teams-bulk-install-client
#>

# --- Relaunch in 64-bit PowerShell if started from a 32-bit host on a 64-bit OS ---
if ($env:PROCESSOR_ARCHITEW6432 -and -not [Environment]::Is64BitProcess) {
    $PS64 = Join-Path $env:SystemRoot 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path $PS64) {
        Write-Output 'Running in 32-bit PowerShell. Relaunching in 64-bit PowerShell...'
        & $PS64 -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
        exit $LASTEXITCODE
    }
}

# --- Settings ---
$ProgressPreference    = 'SilentlyContinue'
$ErrorActionPreference = 'Stop'
$BootstrapperURL = 'https://go.microsoft.com/fwlink/?linkid=2243204'
$WorkDir         = Join-Path $env:ProgramData 'MarkleyTech\TeamsInstall'
$LogDir          = Join-Path $env:ProgramData 'MarkleyTech\Logs'
$LogFile         = Join-Path $LogDir 'ninja_Install_NewTeams.log'
$Bootstrapper    = Join-Path $WorkDir 'teamsbootstrapper.exe'
$ExitCode        = 0

foreach ($Dir in @($WorkDir, $LogDir)) {
    if (-not (Test-Path $Dir)) { New-Item -Path $Dir -ItemType Directory -Force | Out-Null }
}
try { Start-Transcript -Path $LogFile -Force | Out-Null } catch { }

# Force TLS 1.2 for the download (Windows PowerShell 5.1 can default to older protocols)
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Get-ProvisionedTeamsVersion {
    $Pkg = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -eq 'MSTeams' }
    if ($Pkg) { return ($Pkg | Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1).Version }
    return $null
}

function Invoke-Bootstrapper {
    param([string[]]$Arguments)
    $Raw  = & $Bootstrapper @Arguments 2>&1 | Out-String
    $Code = $LASTEXITCODE
    Write-Output "Bootstrapper output ($($Arguments -join ' ')):"
    Write-Output $Raw.Trim()
    $Json = $null
    try { $Json = $Raw | ConvertFrom-Json } catch { }
    [pscustomobject]@{
        Success  = ($Json -and $Json.success -eq $true) -or (-not $Json -and $Code -eq 0)
        ExitCode = $Code
    }
}

try {
    # --- Context check ---
    $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $IsAdmin  = (New-Object Security.Principal.WindowsPrincipal $Identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Write-Output "Running as: $($Identity.Name) | 64-bit process: $([Environment]::Is64BitProcess) | Arch: $env:PROCESSOR_ARCHITECTURE"
    if (-not $IsAdmin) { throw 'This script must run as SYSTEM or a local administrator.' }

    # --- Current state ---
    $Before = Get-ProvisionedTeamsVersion
    if ($Before) { Write-Output "Provisioned new Teams before run: $Before" }
    else         { Write-Output 'New Teams is not currently provisioned on this machine.' }

    # --- Download latest bootstrapper ---
    Write-Output 'Downloading latest teamsbootstrapper.exe...'
    Invoke-WebRequest -Uri $BootstrapperURL -OutFile $Bootstrapper -UseBasicParsing
    Write-Output "Bootstrapper version: $((Get-Item $Bootstrapper).VersionInfo.FileVersion)"

    # --- Provision latest new Teams (online mode picks the right architecture) ---
    Write-Output 'Provisioning latest new Teams machine-wide...'
    $Result = Invoke-Bootstrapper -Arguments @('-p')
    if (-not $Result.Success) { throw "Bootstrapper -p failed (exit code $($Result.ExitCode))." }

    $After = Get-ProvisionedTeamsVersion
    if ($After) { Write-Output "Provisioned new Teams after run: $After" }
    else        { throw 'Bootstrapper reported success but no MSTeams provisioned package was found.' }

    # --- Remove classic Teams machine-wide installer if present ---
    $UninstallKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $Classic = Get-ItemProperty -Path $UninstallKeys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -eq 'Teams Machine-Wide Installer' }

    if ($Classic) {
        Write-Output 'Classic Teams Machine-Wide Installer detected. Removing with bootstrapper -u...'
        $Remove = Invoke-Bootstrapper -Arguments @('-u')
        $Still  = Get-ItemProperty -Path $UninstallKeys -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -eq 'Teams Machine-Wide Installer' }
        if ($Remove.Success -and -not $Still) { Write-Output 'Classic Teams removed.' }
        else { Write-Warning 'Classic Teams removal did not complete. New Teams is still installed.' }
    }
    else {
        Write-Output 'Classic Teams Machine-Wide Installer not found. Nothing to remove.'
    }

    Write-Output 'SUCCESS: New Teams is provisioned at the latest version.'
}
catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    $ExitCode = 1
}
finally {
    Remove-Item -Path $Bootstrapper -Force -ErrorAction SilentlyContinue
    try { Stop-Transcript | Out-Null } catch { }
}

exit $ExitCode
