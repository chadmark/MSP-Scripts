<#
.SYNOPSIS
    Installs Microsoft 365 Apps using the Office Deployment Tool (ODT).
.DESCRIPTION
    Downloads the latest ODT from Microsoft, checks its signature, builds or fetches a
    configuration XML and installs Microsoft 365 Apps. Uses a built-in configuration
    unless a custom XML (local path or HTTPS URL) is provided.
    After a successful install it removes the Microsoft.MicrosoftOfficeHub Store app
    (now the "Microsoft 365 Copilot" app).

    WARNING: The built-in configuration uses <RemoveMSI />, which removes existing
    MSI-based Office installs (except Visio Pro/Std).

    Exit codes: 0 = success, 1 = failure (details in the log and ODT logs).
.NOTES
    Original Author:  Aaron J. Stevenson
    Modified By:      Chad Markley / Markley Technologies
    Last Edit:        12-04-2026
    GitHub:           MSP-Scripts/ninja/ninja_Install_M365Apps.ps1
    Environment:      NinjaOne (runs as SYSTEM) or an elevated PowerShell session
    Requires:         Windows PowerShell 5.1, admin rights, internet access to
                      microsoft.com, download.microsoft.com and officecdn.microsoft.com
    Version:          2.0
    Ninja Note:       Optional script variables:
                        - Config        | calculated name: config        | String/Text
                          (local .xml path or HTTPS URL to a custom configuration XML)
                        - Install 32 Bit | calculated name: install32Bit | Checkbox
                          (built-in config only; ignored when Config is set)
                      Leave both blank to install 64-bit with the built-in config.
                      Check that the calculated names in Ninja match the ones above.
                      Log: C:\ProgramData\MarkleyTech\Logs\Install-M365Apps.log
                      ODT logs: C:\ProgramData\MarkleyTech\Logs\ODT
.CHANGELOG
    1.0 - Original release by Aaron J. Stevenson
    2.0 - 12-04-2026 - Exit code/registry verification of install, no fallback to default config on bad -Config, ODT link validation + Authenticode check, transcript and ODT logging, NinjaOne variables, 64-bit relaunch, TLS fix, prerequisite checks
.LINK
    XML Configuration Generator: https://config.office.com/
    Supported Product IDs: https://learn.microsoft.com/en-us/microsoft-365/troubleshoot/installation/product-ids-supported-office-deployment-click-to-run
    ODT Release History: https://learn.microsoft.com/officeupdates/odt-release-history
#>

[CmdletBinding(DefaultParameterSetName = 'None')]
param (
  [Parameter(ParameterSetName = 'Custom')]
  [Alias('Configure')][String]$Config,

  [Parameter(ParameterSetName = 'Builtin')]
  [Alias('32', '32bit')][Switch]$x86
)

#region 64-bit relaunch
# DISM/Appx cmdlets fail in 32-bit PowerShell on 64-bit Windows, so relaunch in 64-bit.
# Environment variables (Ninja script variables) carry over to the child process.
$Sysnative = "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe"
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and (Test-Path $Sysnative)) {
  $RelaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
  if ($Config) { $RelaunchArgs += @('-Config', $Config) }
  if ($x86) { $RelaunchArgs += '-x86' }
  & $Sysnative @RelaunchArgs
  exit $LASTEXITCODE
}
#endregion

#region Variables
$Script:LogDir     = "$env:ProgramData\MarkleyTech\Logs"
$Script:LogFile    = "$Script:LogDir\Install-M365Apps.log"
$Script:ODTLogDir  = "$Script:LogDir\ODT"
$Script:ODT        = "$env:TEMP\ODT"
$Script:ConfigFile = "$Script:ODT\office-config.xml"
$Script:Installer  = "$env:TEMP\ODTSetup.exe"
$Script:ODTPage    = 'https://www.microsoft.com/en-us/download/details.aspx?id=49117'
$Script:MinFreeGB  = 4
#endregion

#region Helpers
function Test-ValidUrl {
  param([String]$Url)
  try {
    $Uri = [System.Uri]::New($Url)
    return $Uri.Scheme -eq 'https'
  }
  catch { return $false }
}

function Stop-Script {
  param([String]$Message, [Int]$Code = 1)
  if ($Message) { Write-Warning $Message }
  Remove-Item $Script:ODT, $Script:Installer -Recurse -Force -ErrorAction Ignore
  try { Stop-Transcript | Out-Null } catch { }
  exit $Code
}

function Test-Prerequisites {
  $Principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
  if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Stop-Script 'This script must run elevated or as SYSTEM.'
  }

  $SysDrive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'"
  $FreeGB = [Math]::Round($SysDrive.FreeSpace / 1GB, 1)
  if ($FreeGB -lt $Script:MinFreeGB) {
    Stop-Script "Only $FreeGB GB free on $env:SystemDrive. At least $Script:MinFreeGB GB is needed."
  }

  # Log what's there before we touch it
  $C2R = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -ErrorAction SilentlyContinue
  if ($C2R) {
    Write-Output "Existing Click-to-Run install: $($C2R.ProductReleaseIds) | $($C2R.VersionToReport) | $($C2R.Platform)"
  }
  else { Write-Output 'No existing Click-to-Run Office install found.' }
}

function Get-ODT {
  Write-Output "`nLocating the latest Office Deployment Tool..."
  try {
    $Page = Invoke-WebRequest -Uri $Script:ODTPage -UseBasicParsing
    # Non-greedy match on a single URL, so a minified page can't over-capture
    $Script:ODTURL = ([regex]::Matches($Page.Content, 'https://download\.microsoft\.com/[^"''\s<>]*?officedeploymenttool[^"''\s<>]*?\.exe') |
      Select-Object -First 1).Value
  }
  catch { Stop-Script "Unable to reach the ODT download page: $_" }

  if (-not $Script:ODTURL) {
    Stop-Script 'Could not find the ODT download link on the Microsoft page. The page layout may have changed.'
  }
  Write-Output "ODT URL: $Script:ODTURL"

  try {
    Write-Output 'Downloading Office Deployment Tool...'
    Invoke-WebRequest -Uri $Script:ODTURL -OutFile $Script:Installer -UseBasicParsing

    # Check the download is Microsoft-signed before running it as SYSTEM
    $Sig = Get-AuthenticodeSignature -FilePath $Script:Installer
    if ($Sig.Status -ne 'Valid' -or $Sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
      throw "ODT signature check failed (Status: $($Sig.Status), Signer: $($Sig.SignerCertificate.Subject))"
    }

    $Extract = Start-Process -FilePath $Script:Installer -ArgumentList "/extract:`"$Script:ODT`" /quiet" -Wait -PassThru -NoNewWindow
    if ($Extract.ExitCode -ne 0 -or -not (Test-Path "$Script:ODT\setup.exe")) {
      throw "ODT extraction failed (exit code $($Extract.ExitCode))"
    }
  }
  catch { Stop-Script "Error getting the Office Deployment Tool: $_" }
}

function Set-ConfigXML {
  if (-not (Test-Path -Path $Script:ODT -PathType Container)) {
    New-Item -Path $Script:ODT -ItemType Directory -Force | Out-Null
  }

  if ($Config) {
    if ((Test-Path -Path $Config -PathType Leaf) -and ([IO.Path]::GetExtension($Config) -eq '.xml')) {
      Write-Output 'Configuration file path provided - copying to temp directory...'
      try { Copy-Item -Path $Config -Destination $Script:ConfigFile -Force }
      catch { Stop-Script "Unable to copy configuration file: $_" }
    }
    elseif (Test-ValidUrl -Url $Config) {
      Write-Output 'Configuration URL provided - downloading to temp directory...'
      try { Invoke-WebRequest -Uri $Config -OutFile $Script:ConfigFile -UseBasicParsing }
      catch { Stop-Script "Unable to download configuration file: $_" }
    }
    else {
      # Never fall back to the built-in config here - it would remove MSI Office
      Stop-Script "Config '$Config' is not an existing .xml file or an HTTPS URL. Nothing was installed."
    }

    try { $XML = [XML](Get-Content -Path $Script:ConfigFile -Raw) }
    catch { Stop-Script "The configuration file is not valid XML: $_" }
  }
  else {
    Write-Output 'No configuration provided - using built-in configuration...'
    $XML = [XML]@'
<Configuration ID="e12c359d-194d-49ec-9cb3-b1858d52bbf7">
  <Add OfficeClientEdition="64" Channel="MonthlyEnterprise" MigrateArch="TRUE">
    <Product ID="O365BusinessRetail">
      <Language ID="MatchOS" />
      <ExcludeApp ID="Groove" />
      <ExcludeApp ID="Lync" />
      <ExcludeApp ID="OneNote" />
    </Product>
  </Add>
  <Property Name="SharedComputerLicensing" Value="0" />
  <Property Name="FORCEAPPSHUTDOWN" Value="TRUE" />
  <Property Name="DeviceBasedLicensing" Value="0" />
  <Property Name="SCLCacheOverride" Value="0" />
  <Property Name="PinIconsToTaskbar" Value="TRUE" />
  <Updates Enabled="TRUE" />
  <RemoveMSI>
    <IgnoreProduct ID="VisPro" />
    <IgnoreProduct ID="VisStd" />
  </RemoveMSI>
  <AppSettings>
    <Setup Name="Company" Value="Office 365" />
    <User Key="software\microsoft\office\16.0\excel\options" Name="defaultformat" Value="51" Type="REG_DWORD" App="excel16" Id="L_SaveExcelfilesas" />
    <User Key="software\microsoft\office\16.0\powerpoint\options" Name="defaultformat" Value="27" Type="REG_DWORD" App="ppt16" Id="L_SavePowerPointfilesas" />
    <User Key="software\microsoft\office\16.0\word\options" Name="defaultformat" Value="" Type="REG_SZ" App="word16" Id="L_SaveWordfilesas" />
    <User Key="software\microsoft\office\16.0\firstrun" Name="bootedrtm" Value="1" Type="REG_DWORD" App="office16" Id="L_DisableOfficeFirstrun" />
  </AppSettings>
  <Display Level="None" AcceptEULA="TRUE" />
</Configuration>
'@

    if ($x86 -or -not [Environment]::Is64BitOperatingSystem) {
      Write-Output 'Setting 32-bit Office edition.'
      $XML.SelectSingleNode('//Add[@OfficeClientEdition]').SetAttribute('OfficeClientEdition', '32')
    }
  }

  # Make sure ODT writes its logs somewhere that survives cleanup
  if (-not $XML.Configuration.SelectSingleNode('Logging')) {
    $Logging = $XML.CreateElement('Logging')
    $Logging.SetAttribute('Level', 'Standard')
    $Logging.SetAttribute('Path', $Script:ODTLogDir)
    $XML.Configuration.AppendChild($Logging) | Out-Null
  }

  try { $XML.Save($Script:ConfigFile) }
  catch { Stop-Script "Unable to save configuration file: $_" }
}

function Install-Office {
  # Result goes in $Script:InstallSucceeded, not a return value, because Write-Output
  # text would otherwise end up in the function's output and read as "true"
  $Script:InstallSucceeded = $false
  Write-Output "`nInstalling Microsoft 365 Apps..."
  try {
    $Setup = Start-Process -FilePath "$Script:ODT\setup.exe" -ArgumentList "/configure `"$Script:ConfigFile`"" -Wait -PassThru -WindowStyle Hidden
    if ($Setup.ExitCode -ne 0) {
      Write-Warning "ODT setup.exe exited with code $($Setup.ExitCode). Check the ODT logs in $Script:ODTLogDir"
      return
    }

    $C2R = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -ErrorAction SilentlyContinue
    if (-not $C2R) {
      Write-Warning 'setup.exe returned 0 but no Click-to-Run configuration was found.'
      return
    }
    Write-Output "Installation complete: $($C2R.ProductReleaseIds) | $($C2R.VersionToReport) | $($C2R.Platform)"
    $Script:InstallSucceeded = $true
  }
  catch {
    Write-Warning "Error during Office installation: $_"
  }
  finally { Remove-Item $Script:ODT, $Script:Installer -Recurse -Force -ErrorAction Ignore }
}

function Remove-OfficeHub {
  $AppName = 'Microsoft.MicrosoftOfficeHub'
  try {
    $Package = Get-AppxPackage -AllUsers -Name $AppName
    $ProvisionedPackage = Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -eq $AppName }
    if ($Package -or $ProvisionedPackage) {
      Write-Output "`nRemoving [$AppName] (Microsoft 365 Copilot Store app)..."
      if ($ProvisionedPackage) { $ProvisionedPackage | Remove-AppxProvisionedPackage -Online -AllUsers | Out-Null }
      if ($Package) { $Package | Remove-AppxPackage -AllUsers }
    }
  }
  catch {
    # Non-fatal: Office itself is installed
    Write-Warning "Error during [$AppName] removal: $_"
  }
}
#endregion

#region Main
New-Item -Path $Script:LogDir -ItemType Directory -Force | Out-Null
Start-Transcript -Path $Script:LogFile -Append | Out-Null

$ProgressPreference = 'SilentlyContinue'
$ErrorActionPreference = 'Stop'

# Add TLS 1.2 without overriding an OS-managed (SystemDefault = 0) setting
$Proto = [Net.ServicePointManager]::SecurityProtocol
if ([int]$Proto -ne 0 -and -not ($Proto -band [Net.SecurityProtocolType]::Tls12)) {
  [Net.ServicePointManager]::SecurityProtocol = $Proto -bor [Net.SecurityProtocolType]::Tls12
}

# NinjaOne script variables (used only when the matching parameter wasn't passed)
if (-not $Config -and $env:config) { $Config = $env:config.Trim() }
if (-not $x86 -and $env:install32Bit) {
  try { $x86 = [System.Convert]::ToBoolean($env:install32Bit) }
  catch { Write-Warning "Ignoring invalid install32Bit value '$env:install32Bit'" }
}
if ($Config -and $x86) { Write-Warning 'A custom config was provided, so the 32-bit option is ignored (set bitness in the XML).' }

Test-Prerequisites
Get-ODT
Set-ConfigXML

Install-Office
if ($Script:InstallSucceeded) {
  Remove-OfficeHub
  Stop-Script -Code 0
}
else {
  Stop-Script 'Microsoft 365 Apps installation failed.'
}
#endregion
