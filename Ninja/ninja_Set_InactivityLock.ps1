<#
.SYNOPSIS
    Locks idle sessions on standalone (non-domain) Windows servers using the built-in machine inactivity limit.

.DESCRIPTION
    Sets the security policy "Interactive logon: Machine inactivity limit" (InactivityTimeoutSecs)
    so Windows locks sessions itself after a period of no input. Replaces the scheduled
    "rundll32.exe user32.dll,LockWorkStation" job.

    Per Microsoft, a restart is required before a new value takes effect. This script never restarts the server.

    Optional: lockNow disconnects every active session immediately. Programs keep running and the
    user must sign in again to get back in. This covers the gap until the server is restarted.

    Domain-joined machines are skipped, since Group Policy should own this setting there.

.NOTES
    Author:         Chad Markley - Markley Technologies
    Last Edit:      12-29-2026
    GitHub path:    MSP-Scripts/ninja/ninja_Set_InactivityLock.ps1
    Environment:    NinjaOne, Windows Server 2012 or later, workgroup machines
    Requires:       Windows PowerShell 5.1, Run As System
    Version:        1.0
    Ninja Note:     Script variables:
                    Inactivity Minutes / inactivityMinutes / Integer  / default 15 (1-9999)
                    Lock Now           / lockNow           / Checkbox / default unchecked
                    No custom fields required.

.CHANGELOG
    1.0 - 12-29-2026 - Initial release, replaces scheduled LockWorkStation command

.LINK
    https://github.com/chadmark/MSP-Scripts
#>

# Relaunch in 64-bit PowerShell if started as 32-bit
if ($env:PROCESSOR_ARCHITEW6432) {
    & "$env:WINDIR\sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'Stop'

#region Helpers
function Get-ActiveSessionId {
    # quser writes to stderr when nobody is signed in, which is not a failure here
    $ErrorActionPreference = 'Continue'
    $lines = & "$env:WINDIR\System32\quser.exe" 2>$null
    foreach ($line in $lines) {
        if ($line -match '\s(\d+)\s+Active\s') { [int]$Matches[1] }
    }
}
#endregion Helpers

try {
    # Read Ninja variables
    $minutes = 15
    if (-not [string]::IsNullOrWhiteSpace($env:inactivityMinutes)) {
        $minutes = [int]$env:inactivityMinutes
    }
    if ($minutes -lt 1 -or $minutes -gt 9999) {
        throw "inactivityMinutes must be between 1 and 9999. Received: $minutes"
    }

    $lockNow = $false
    if (-not [string]::IsNullOrWhiteSpace($env:lockNow)) {
        $lockNow = [System.Convert]::ToBoolean($env:lockNow)
    }

    # Leave domain-joined machines to Group Policy
    if ((Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain) {
        Write-Output "SKIPPED: $env:COMPUTERNAME is domain-joined. Set this through Group Policy. No changes made."
        exit 0
    }

    # Set the inactivity limit
    $key     = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    $name    = 'InactivityTimeoutSecs'
    $seconds = $minutes * 60
    $current = (Get-ItemProperty -Path $key).$name

    if ($current -eq $seconds) {
        Write-Output "OK: Inactivity limit is already $minutes minutes. If the server has not restarted since it was set, a restart is still needed."
    }
    else {
        New-ItemProperty -Path $key -Name $name -Value $seconds -PropertyType DWord -Force | Out-Null
        $verify = (Get-ItemProperty -Path $key).$name
        if ($verify -ne $seconds) { throw "Value did not save. Expected $seconds, found '$verify'." }

        $old = if ($null -eq $current) { 'not set' } else { "$current seconds" }
        Write-Output "CHANGED: Inactivity limit was $old, now $seconds seconds ($minutes minutes)."
        Write-Output "RESTART REQUIRED: The new limit takes effect after the next restart."
    }

    # Optionally secure active sessions right away
    if ($lockNow) {
        $ids = @(Get-ActiveSessionId)
        if ($ids.Count -eq 0) { Write-Output "Lock now: no active sessions found." }

        $failed = 0
        foreach ($id in $ids) {
            & "$env:WINDIR\System32\tsdiscon.exe" $id
            if ($LASTEXITCODE -eq 0) {
                Write-Output "Lock now: disconnected session $id."
            }
            else {
                Write-Output "Lock now: FAILED to disconnect session $id (exit code $LASTEXITCODE)."
                $failed++
            }
        }
        if ($failed -gt 0) { throw "$failed session(s) could not be disconnected." }
    }

    exit 0
}
catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    exit 1
}
