<#
.SYNOPSIS
    Collects installed RAM details and writes them to the NinjaOne "ramDetails" custom field.

.DESCRIPTION
    Queries Win32_PhysicalMemory and Win32_PhysicalMemoryArray once each, then reports
    DDR type, form factor, rated and running speed, manufacturer, per-slot and total
    capacity, and populated vs. total slots. Writes a multi-line summary to the NinjaOne
    custom field "ramDetails" and echoes it to the activity output.

.NOTES
    Author:       Chad Markley / Markley Technologies
    Last Edit:    12-01-2026
    GitHub:       MSP-Scripts/ninja/ninja_Get-RAMDetails.ps1
    Environment:  NinjaOne (runs as SYSTEM)
    Requires:     Windows 10 / Server 2016 or later, PowerShell 5.1+
    Version:      1.0
    Ninja Note:   No script variables required.
                  Requires a device custom field named "ramDetails" (type: Multi-line)
                  with Automations set to Read/Write.

.CHANGELOG
    1.0 - 12-01-2026 - Rewrite: single CIM query, corrected SMBIOS memory type map, per-slot + total capacity, running speed, sorted unique values, error handling

.LINK
    https://github.com/chadmark/MSP-Scripts
#>

# Relaunch in 64-bit PowerShell if started from a 32-bit host
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @args
    exit $LASTEXITCODE
}

#region Helpers
function Get-DDRType {
    # Raw SMBIOS Type 17 "Memory Type" codes (SMBIOSMemoryType property)
    param([int]$Code)
    switch ($Code) {
        20 { 'DDR' }
        21 { 'DDR2' }
        22 { 'DDR2 FB-DIMM' }
        24 { 'DDR3' }
        25 { 'FBD2' }
        26 { 'DDR4' }
        27 { 'LPDDR' }
        28 { 'LPDDR2' }
        29 { 'LPDDR3' }
        30 { 'LPDDR4' }   # LPDDR4X also reports as 30
        34 { 'DDR5' }
        35 { 'LPDDR5' }   # LPDDR5X also reports as 35
        default { "Unknown ($Code)" }
    }
}

function Get-FormFactorName {
    param([int]$Code)
    switch ($Code) {
        8       { 'DIMM' }
        12      { 'SODIMM' }
        default { "Unknown ($Code)" }
    }
}

function Join-Unique {
    # Sorts and de-duplicates values, drops blanks/zeros, returns a comma-separated string
    param($Values, [string]$Suffix = '')
    $clean = @($Values | ForEach-Object { "$_".Trim() } | Where-Object { $_ -and $_ -ne '0' } | Sort-Object -Unique)
    if ($clean.Count -eq 0) { return 'Unknown' }
    return ($clean -join ', ') + $Suffix
}
#endregion Helpers

try {
    # One query per class; keep only populated modules
    $dimms  = @(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop | Where-Object { $_.Capacity -gt 0 })
    $arrays = @(Get-CimInstance -ClassName Win32_PhysicalMemoryArray -ErrorAction Stop)

    if ($dimms.Count -eq 0) { throw 'No populated memory modules returned by WMI.' }

    # Count slots only on system-memory arrays (Use = 3); fall back to all arrays if none flagged
    $sysArrays = @($arrays | Where-Object { $_.Use -eq 3 })
    if ($sysArrays.Count -eq 0) { $sysArrays = $arrays }
    $totalSlots = ($sysArrays | Measure-Object -Property MemoryDevices -Sum).Sum
    if (-not $totalSlots) { $totalSlots = 'Unknown' }

    $slotCapacity = $dimms | ForEach-Object { '{0}GB' -f [math]::Round($_.Capacity / 1GB, 0) }
    $totalGB      = [math]::Round((($dimms | Measure-Object -Property Capacity -Sum).Sum) / 1GB, 0)

    $ramDetails = @"
DDR Type: $(Join-Unique ($dimms | ForEach-Object { Get-DDRType $_.SMBIOSMemoryType }))
Form Factor: $(Join-Unique ($dimms | ForEach-Object { Get-FormFactorName $_.FormFactor }))
Speed (Rated): $(Join-Unique $dimms.Speed -Suffix ' MT/s')
Speed (Running): $(Join-Unique $dimms.ConfiguredClockSpeed -Suffix ' MT/s')
Manufacturer: $(Join-Unique $dimms.Manufacturer)
Slot Capacity: $($slotCapacity -join ' / ')
Total Capacity: $totalGB GB
Slots Used: $($dimms.Count) of $totalSlots
"@

    Write-Output $ramDetails
    Ninja-Property-Set ramDetails $ramDetails
    exit 0
}
catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    exit 1
}
