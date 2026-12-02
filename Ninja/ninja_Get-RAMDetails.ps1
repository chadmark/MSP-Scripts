<#
.SYNOPSIS
    Collects installed RAM details and writes them to the NinjaOne "ramDetails" custom field.

.DESCRIPTION
    Queries Win32_PhysicalMemory and Win32_PhysicalMemoryArray once each, then reports
    DDR type, form factor, rated and running speed, manufacturer (JEDEC codes
    translated to vendor names), part number, per-slot and total capacity, populated
    vs. total slots, and BIOS-reported max supported capacity. Writes a multi-line summary to the NinjaOne
    custom field "ramDetails" and echoes it to the activity output.

.NOTES
    Author:       Chad Markley / Markley Technologies
    Last Edit:    12-01-2026
    GitHub:       MSP-Scripts/ninja/ninja_Get-RAMDetails.ps1
    Environment:  NinjaOne (runs as SYSTEM)
    Requires:     Windows 10 / Server 2016 or later, PowerShell 5.1+
    Version:      1.1
    Ninja Note:   No script variables required.
                  Requires a device custom field named "ramDetails" (type: Multi-line)
                  with Automations set to Read/Write.

.CHANGELOG
    1.1 - 12-01-2026 - Added JEDEC vendor lookup for raw manufacturer codes, part number, free slot count, and max supported capacity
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

# JEDEC JEP106 vendor IDs, keyed as (bank index << 8) | 7-bit ID, parity stripped.
# Source: memtest86+ system/jedec_id.h (based on JEP106BP, September 2026)
$script:JedecVendors = @{
    0x0004 = 'Fujitsu';       0x0009 = 'Intel';         0x0018 = 'Kioxia (Toshiba)'
    0x002C = 'Micron';        0x002D = 'SK Hynix';      0x0041 = 'Infineon'
    0x004E = 'Samsung';       0x0114 = 'Smart Modular'; 0x0118 = 'Kingston'
    0x0132 = 'Mushkin';       0x013A = 'PNY';           0x0145 = 'Micron CMS'
    0x014F = 'Transcend';     0x017A = 'Apacer';        0x021E = 'Corsair'
    0x027E = 'Elpida';        0x030B = 'Nanya';         0x0313 = 'GeIL'
    0x0314 = 'Mushkin';       0x0316 = 'Netlist';       0x0325 = 'Kingmax'
    0x0443 = 'Ramaxel';       0x044B = 'ADATA';         0x044D = 'G.Skill'
    0x046F = 'Team Group';    0x0502 = 'Patriot';       0x051B = 'Crucial'
    0x0551 = 'Qimonda';       0x0653 = 'Silicon Power'; 0x065E = 'Lexar Media'
    0x0671 = 'InnoDisk';      0x0707 = 'Unifosa';       0x076A = 'Transcend'
    0x0848 = 'Lenovo';        0x0871 = 'Asgard';        0x0968 = 'Kimtigo'
    0x0A11 = 'CXMT';          0x0A31 = 'Biwin';         0x0A56 = 'Longsys'
    0x0A76 = 'Lexar';         0x0C2B = 'Biwin';         0x0C7D = 'Dell'
}

function Resolve-MemoryVendor {
    # Converts a raw SMBIOS manufacturer value (e.g. 0198..., 802C, CE00...) to a vendor name.
    # Names pass through untouched; unmapped hex is returned as-is so nothing is hidden.
    param([string]$Raw)
    $s = "$Raw".Trim()
    if (-not $s -or $s -match '^(0+|Unknown|Undefined|Not Specified)$') { return $null }
    if ($s -notmatch '^[0-9A-Fa-f]{4,}$') { return $s }

    $b0 = [Convert]::ToInt32($s.Substring(0, 2), 16) -band 0x7F
    $b1 = [Convert]::ToInt32($s.Substring(2, 2), 16) -band 0x7F

    # Normal order is [bank][id] (e.g. 0198, 802C). Bank counts are small, so a large
    # first byte means the BIOS wrote [id][bank] instead (e.g. CE00 for Samsung).
    if ($b0 -gt 0x0F) { $bank = $b1; $id = $b0 } else { $bank = $b0; $id = $b1 }

    $key = ($bank -shl 8) -bor $id
    if ($script:JedecVendors.ContainsKey($key)) { return $script:JedecVendors[$key] }
    return $s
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
    $slotsLine = if ($totalSlots -is [string]) { "$($dimms.Count) of $totalSlots" }
                 else { "$($dimms.Count) of $totalSlots ($([math]::Max($totalSlots - $dimms.Count, 0)) free)" }

    # MaxCapacityEx is reported in kilobytes; 0 means the BIOS doesn't report it
    $maxKB = ($sysArrays | Measure-Object -Property MaxCapacityEx -Sum).Sum
    $maxSupported = if ($maxKB -gt 0) { '{0} GB' -f [math]::Round($maxKB / 1MB, 0) } else { 'Unknown' }

    $slotCapacity = $dimms | ForEach-Object { '{0}GB' -f [math]::Round($_.Capacity / 1GB, 0) }
    $totalGB      = [math]::Round((($dimms | Measure-Object -Property Capacity -Sum).Sum) / 1GB, 0)

    $ramDetails = @"
DDR Type: $(Join-Unique ($dimms | ForEach-Object { Get-DDRType $_.SMBIOSMemoryType }))
Form Factor: $(Join-Unique ($dimms | ForEach-Object { Get-FormFactorName $_.FormFactor }))
Speed (Rated): $(Join-Unique $dimms.Speed -Suffix ' MT/s')
Speed (Running): $(Join-Unique $dimms.ConfiguredClockSpeed -Suffix ' MT/s')
Manufacturer: $(Join-Unique ($dimms | ForEach-Object { Resolve-MemoryVendor $_.Manufacturer }))
Part Number: $(Join-Unique $dimms.PartNumber)
Slot Capacity: $($slotCapacity -join ' / ')
Total Capacity: $totalGB GB
Slots Used: $slotsLine
Max Supported: $maxSupported (BIOS-reported, verify against spec sheet)
"@

    Write-Output $ramDetails
    Ninja-Property-Set ramDetails $ramDetails
    exit 0
}
catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    exit 1
}