<#
.SYNOPSIS
    Triggers an Entra Connect Sync cycle on a remote sync server.

.DESCRIPTION
    Runs from an admin workstation. Connects to the Entra Connect server over
    PowerShell remoting, then:
      1. Warns if the server is in staging mode (exports are suppressed in staging).
      2. Waits if a connector is already running, so the start doesn't collide with a scheduled cycle.
      3. Starts a Delta (default) or Initial sync cycle and returns.

.PARAMETER ComputerName
    Entra Connect server name. Defaults to VESTENTRA.

.PARAMETER Initial
    Run an Initial (full) sync instead of Delta.

.PARAMETER Credential
    Optional credential for the remote session.

.PARAMETER TimeoutMinutes
    How long to wait for a busy sync engine before giving up. Default 10.

.PARAMETER NoPause
    Skip the "Press Enter to exit" prompt (use when calling from another script).

.EXAMPLE
    .\Invoke-RemoteADSync.ps1
    Delta sync on SERVERNAME.

.EXAMPLE
    .\Invoke-RemoteADSync.ps1 -ComputerName CIDC01 -Initial -Credential (Get-Credential)

.NOTES
    Author:      Chad Markley, Markley Technologies
    Last Edit:   12-02-2026
    GitHub:      MSP-Scripts/Invoke-RemoteADSync.ps1
    Environment: Admin workstation with WinRM access to the Entra Connect server
    Requires:    PowerShell 5.1+, WinRM enabled on target, admin rights on the sync server
    Version:     1.0

.CHANGELOG
    1.0 - 12-02-2026 - Initial release: remote Delta/Initial sync with staging-mode warning and busy-engine wait

.LINK
    https://learn.microsoft.com/en-us/entra/identity/hybrid/connect/how-to-connect-sync-feature-scheduler
#>

[CmdletBinding()]
param(
    [string]$ComputerName = 'SERVERNAME',
    [switch]$Initial,
    [pscredential]$Credential,
    [int]$TimeoutMinutes = 10,
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
$PolicyType = if ($Initial) { 'Initial' } else { 'Delta' }

$sessionParams = @{ ComputerName = $ComputerName }
if ($Credential) { $sessionParams.Credential = $Credential }

$session = $null
try {
    Write-Host "Connecting to $ComputerName..." -ForegroundColor Cyan
    $session = New-PSSession @sessionParams
    Invoke-Command -Session $session -ScriptBlock { Import-Module ADSync -ErrorAction Stop }

    # --- Staging mode check ---
    $sched = Invoke-Command -Session $session -ScriptBlock { Get-ADSyncScheduler }
    if ($sched.StagingModeEnabled) {
        Write-Warning "$ComputerName is in STAGING MODE. Nothing will export to Entra ID."
    }

    # --- Wait if a connector is already running (empty result = idle) ---
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ($running = Invoke-Command -Session $session -ScriptBlock { Get-ADSyncConnectorRunStatus }) {
        if ((Get-Date) -gt $deadline) { throw "Sync engine still busy after $TimeoutMinutes minutes." }
        Write-Host "Engine busy ($(@($running.ConnectorName) -join ', ')). Waiting 10s..." -ForegroundColor Yellow
        Start-Sleep -Seconds 10
    }

    # --- Start the cycle ---
    Write-Host "Starting $PolicyType sync on $ComputerName..." -ForegroundColor Cyan
    $start = Invoke-Command -Session $session -ScriptBlock {
        param($p) Start-ADSyncSyncCycle -PolicyType $p
    } -ArgumentList $PolicyType
    Write-Host "Start-ADSyncSyncCycle result: $($start.Result)" -ForegroundColor Green
}
catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
finally {
    if ($session) { Remove-PSSession $session }
    if (-not $NoPause) { Read-Host -Prompt 'Press Enter to exit' | Out-Null }
}
