<#
.SYNOPSIS
    Detects the manufacturer and form factor (2.5" SATA SSD, M.2 NVMe SSD, etc.) of the
    OS/boot physical disk and writes them to NinjaOne custom fields.

.DESCRIPTION
    Identifies the physical disk backing the system drive (usually C:), then:

    Manufacturer
        Get-PhysicalDisk, preferring a keyword match against FriendlyName because
        Manufacturer is often blank/generic ("ATA", "(Standard disk drives)") for SSDs.

    Form factor / architecture
        1. Asks the storage driver directly via IOCTL_STORAGE_QUERY_PROPERTY
           (StorageDevicePhysicalTopologyProperty -> STORAGE_DEVICE_FORM_FACTOR).
           Authoritative when the driver populates it, but many drivers do not.
        2. Falls back to heuristics:
           - Interface from BusType (NVMe, SATA, SAS, USB, SD/MMC, Virtual...).
             Intel RST/VMD reports NVMe drives as BusType RAID, so PNPDeviceID is
             checked for "NVME" to catch those.
           - Media from MediaType, then SpindleSpeed (0 = SSD) if Unspecified.
           - Physical size: NVMe is assumed M.2 (U.2 / add-in cards are not
             distinguishable here). SATA SSDs use model-number hints (e.g. Crucial
             ...SSD1 = 2.5", ...SSD4 = M.2); otherwise reported as undetermined.

    Results are written to a single multi-line custom field with Ninja-Property-Set.

.NOTES
    Author      : Chad
    Last Edit   : 12-07-2026
    GitHub      : https://github.com/chadmark/MSP-Scripts/blob/main/ninja/ninja_Get_BootDiskInfo.ps1
    Environment : NinjaOne RMM / SYSTEM context, Windows 10/11
    Requires    : PowerShell 5.1+, Storage module (built-in)
    Version     : 1.1
    Ninja Note  : Script Variable "customFieldName" (String, optional) - name of the
                  NinjaOne custom field to write to. Defaults to "drivetype".
                  Field type: Multi-line, Automation write access. Written as:
                    Manufacturer: <name>
                    Form Factor: <e.g. M.2 NVMe SSD>
                    Model: <FriendlyName>

.CHANGELOG
    1.0 - 07-21-2026 - Initial version.
    1.1 - 12-07-2026 - Renamed to ninja_Get_BootDiskInfo.ps1. Added form factor detection (driver topology query with BusType/MediaType/model-number fallback, Intel RST/VMD NVMe handling); writes Manufacturer, Form Factor and Model to the multi-line custom field.

.LINK
    https://github.com/chadmark/MSP-Scripts
#>

#region Configuration
$CustomFieldName = if ($env:customFieldName) { $env:customFieldName } else { 'drivetype' }

$KnownManufacturers = @(
    'Samsung','Western Digital','WD','Seagate','Crucial','Micron','SanDisk',
    'Kingston','Intel','SK hynix','Hynix','Toshiba','Hitachi','HGST','Kioxia',
    'Lite-On','LiteOn','ADATA','XPG','Corsair','PNY','Transcend','Fujitsu','Apple','Kingfast',
    'Lexar','Solidigm','SUNEAST','Sabrent','Phison','SSSTC','Super Talent'
)

# OEM part numbers that don't contain the brand name (checked after the keyword list).
# Verified: Crucial retail parts start "CT<capacity>" (e.g. CT1000P310SSD8);
#           Micron OEM parts start "MTFD" (e.g. MTFDKBA1T0TFH = Micron 3400).
#           SK hynix OEM parts start "HFS"/"HFM"/"HFB" (e.g. HFB1M8MQ331C0MR = SK hynix 128GB NVMe).
# Output avoids the " inch mark: NinjaOne multi-line fields strip quote characters.
$ManufacturerPrefixes = @(
    @{ Pattern = '^(NVMe\s+)?CT\d{3,4}[A-Z]'; Name = 'Crucial' }
    @{ Pattern = '^(NVMe\s+)?MTFD';           Name = 'Micron'  }
    @{ Pattern = '^(NVMe\s+)?HF[BMS]\d';      Name = 'SK hynix' }  # HFS (PC801), HFM (BC711), HFB
    # Verified via SSD databases: UMIS/Union Memory (Lenovo OEM) LENSE.., RPETJ.., RPITJ..;
    #   Super Talent FTM..; HP-branded OEM PSE.. (e.g. PSENN512GA87QC0).
    @{ Pattern = '^(UMIS\s+)?(LENSE|RP[A-Z]{2}J\d)'; Name = 'Union Memory (UMIS)' }  # RPETJ, RPITJ, RPEYJ...
    @{ Pattern = '^FTM\d';                     Name = 'Super Talent' }
    @{ Pattern = '^PSE[A-Z]{2}\d';              Name = 'HP (OEM)' }
    # From known part-number schemes (not individually verified):
    @{ Pattern = '^SH[GP]P\d';                  Name = 'SK hynix' }     # Gold P31 / Platinum P41
    @{ Pattern = '^MKN';                        Name = 'Mushkin' }
    @{ Pattern = '^T-?FORCE|^TEAM';             Name = 'TeamGroup' }
    @{ Pattern = '^SPCC';                       Name = 'Silicon Power' }
    @{ Pattern = '^PC SN\d|^SD[A-Z]{2}[A-Z0-9]{3}-'; Name = 'WD' }         # WD/SanDisk OEM, e.g. PC SN5000S SDEPNSJ-512G
    @{ Pattern = '^ST\d{3,5}[A-Z]{2}\d';        Name = 'Seagate' }      # e.g. ST500DM009
)

# Values Get-PhysicalDisk returns in Manufacturer that are bus names, not vendors.
$GenericManufacturerValues = '^(ATA|NVMe|SCSI|\(Standard disk drives\))$'

# Keyword hits that should report under one consistent name.
$ManufacturerAliases = @{
    'Hynix'           = 'SK hynix'   # e.g. 'SKHynix_HFS512GEJ4X112N', 'HFM001TD3GX013N-SKhynix'
    'Western Digital' = 'WD'
    'LiteOn'          = 'Lite-On'
    'XPG'             = 'ADATA'      # XPG is ADATA's gaming brand
}

# STORAGE_DEVICE_FORM_FACTOR enum (winioctl.h)
$FormFactorMap = @{
    1  = '3.5-inch'
    2  = '2.5-inch'
    3  = '1.8-inch'
    4  = 'Sub-1.8-inch'
    5  = 'Embedded'
    6  = 'Memory Card'
    7  = 'mSATA'
    8  = 'M.2'
    9  = 'PCIe Add-in Card'
    10 = 'DIMM'
}

# SATA SSD model-number hints (FriendlyName). Order matters: first match wins.
$SataModelHints = @(
    # Kingston (verified against Kingston datasheets): SA400S37 = 2.5", SA400M8 = M.2 2280,
    #   SKC600 = 2.5", SKC600MS = mSATA.
    # Kingston Design-In/Industrial (verified, Kingston industrial SSD table):
    #   OCP0S3 = 2.5", OM8P0S3 = M.2 2280, OM4P0S3 = M.2 2242, OMSP0S3 = mSATA.
    # Crucial SSD1/SSD4, Samsung MZ7/MZN/MZM, WD ...0A/...B0B: from known part-number schemes.
    @{ Pattern = 'mSATA|\bMZ-?M|SKC600MS|\bOMSP';                          FormFactor = 'mSATA' }
    @{ Pattern = 'M\.2|SSD4$|\bMZ-?N|WDS\w+B0B\b|SA400M8|\bOM[348]P';      FormFactor = 'M.2'   }
    # Lexar NS100 and Super Talent FTM..N325H are 2.5-inch only (verified, retailer specs).
    @{ Pattern = 'SSD1$|\bMZ-?7|WDS\w+0A\b|SA400S37|SKC600\d|\bOCP0S3|Lexar SSD NS100|^FTM\d+N325'; FormFactor = '2.5-inch' }
)
#endregion

#region Functions
function Get-DriverTopologyBytes {
    <#
        Returns the raw STORAGE_PHYSICAL_TOPOLOGY_DESCRIPTOR bytes for a disk, or $null.
        PropertyId 54 = StorageDevicePhysicalTopologyProperty.
    #>
    param([int]$DiskNumber)

    if (-not ([System.Management.Automation.PSTypeName]'MTDiskTopology').Type) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class MTDiskTopology
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share,
        IntPtr sa, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inBuf, int inSize,
        byte[] outBuf, int outSize, out int returned, IntPtr overlapped);

    public static byte[] Query(int diskNumber, int propertyId)
    {
        // Access 0 is enough for IOCTL_STORAGE_QUERY_PROPERTY; share read/write; OPEN_EXISTING
        using (SafeFileHandle h = CreateFile(@"\\.\PhysicalDrive" + diskNumber, 0, 3,
                                             IntPtr.Zero, 3, 0, IntPtr.Zero))
        {
            if (h.IsInvalid) return null;

            byte[] query = new byte[12];                    // STORAGE_PROPERTY_QUERY
            BitConverter.GetBytes(propertyId).CopyTo(query, 0);
            // QueryType 0 = PropertyStandardQuery (already zeroed)

            byte[] output = new byte[8192];
            int returned;
            if (!DeviceIoControl(h, 0x2D1400, query, query.Length, output, output.Length,
                                 out returned, IntPtr.Zero)) return null;

            byte[] trimmed = new byte[returned];
            Array.Copy(output, trimmed, returned);
            return trimmed;
        }
    }
}
'@ -ErrorAction Stop
    }

    return [MTDiskTopology]::Query($DiskNumber, 54)
}

function Get-DriverDeviceData {
    <#
        Parses STORAGE_PHYSICAL_TOPOLOGY_DESCRIPTOR -> first node -> first
        STORAGE_PHYSICAL_DEVICE_DATA. DeviceDataOffset is relative to the start of
        the NODE (verified against live output). Returns @{ FormFactor; Protocol } or $null.
          Device data layout: DeviceId +0, Role +4, HealthStatus +8,
                              CommandProtocol +12, SpecVersion +16, FormFactor +20
    #>
    param([byte[]]$Bytes)

    if (-not $Bytes -or $Bytes.Length -lt 56) { return $null }

    $nodeCount = [BitConverter]::ToInt32($Bytes, 8)
    if ($nodeCount -lt 1) { return $null }

    $node        = 16                                         # first STORAGE_PHYSICAL_NODE_DATA
    $deviceCount = [BitConverter]::ToInt32($Bytes, $node + 16)
    $deviceOff   = [BitConverter]::ToInt32($Bytes, $node + 24)
    $devBase     = $node + $deviceOff

    if ($deviceCount -lt 1 -or $deviceOff -le 0 -or ($devBase + 24) -gt $Bytes.Length) { return $null }

    return @{
        Protocol   = [BitConverter]::ToInt32($Bytes, $devBase + 12)   # 1=SCSI 2=ATA 3=NVMe
        FormFactor = [BitConverter]::ToInt32($Bytes, $devBase + 20)   # STORAGE_DEVICE_FORM_FACTOR
    }
}
#endregion

try {
    #region Resolve OS disk
    $systemDriveLetter = $env:SystemDrive.TrimEnd(':')
    $osPartition  = Get-Partition -DriveLetter $systemDriveLetter -ErrorAction Stop
    $osDiskNumber = $osPartition.DiskNumber

    $physicalDisk = Get-PhysicalDisk -ErrorAction Stop | Where-Object { $_.DeviceId -eq $osDiskNumber }
    if (-not $physicalDisk) {
        throw "Could not resolve physical disk for device number $osDiskNumber."
    }

    $friendlyName    = $physicalDisk.FriendlyName
    $rawManufacturer = $physicalDisk.Manufacturer
    $busType         = [string]$physicalDisk.BusType
    $mediaType       = [string]$physicalDisk.MediaType
    $spindleSpeed    = $physicalDisk.SpindleSpeed

    $win32Disk = Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction SilentlyContinue |
                 Where-Object { $_.Index -eq $osDiskNumber }
    $pnpId     = if ($win32Disk) { [string]$win32Disk.PNPDeviceID } else { '' }
    #endregion

    #region Manufacturer
    $manufacturer = $null
    foreach ($name in $KnownManufacturers) {
        if ($friendlyName -match [regex]::Escape($name)) { $manufacturer = $name; break }
    }

    if (-not $manufacturer) {
        # Some drivers prepend 'NVMe ' to the model (e.g. 'NVMe T-FORCE TM8FPL1000G').
        $matchName = $friendlyName -replace '^NVMe\s+', ''
        foreach ($prefix in $ManufacturerPrefixes) {
            if ($matchName -match $prefix.Pattern) { $manufacturer = $prefix.Name; break }
        }
    }

    if (-not $manufacturer) {
        if ($rawManufacturer -and $rawManufacturer.Trim() -notmatch $GenericManufacturerValues) {
            $manufacturer = $rawManufacturer.Trim()
        }
        elseif ($friendlyName) { $manufacturer = "Unrecognized: $friendlyName" }
        else                   { $manufacturer = 'Unknown' }
    }

    if ($ManufacturerAliases.ContainsKey($manufacturer)) { $manufacturer = $ManufacturerAliases[$manufacturer] }
    #endregion

    #region Interface (bus)
    $interface = switch -Regex ($busType) {
        '^NVMe$'                   { 'NVMe'; break }
        '^SATA$|^ATA$'             { 'SATA'; break }
        '^SAS$'                    { 'SAS'; break }
        '^USB$'                    { 'USB'; break }
        '^SD$|^MMC$'               { 'eMMC/SD'; break }
        '^UFS$'                    { 'UFS'; break }
        'Virtual'                  { 'Virtual'; break }
        '^RAID$|^SCSI$|^Unknown$'  { 'RAID/Controller'; break }
        default                    { $busType }
    }

    # Driver topology data (also used for form factor below). Fails harmlessly on USB etc.
    $driverData = $null
    try {
        $topoBytes  = Get-DriverTopologyBytes -DiskNumber $osDiskNumber
        $driverData = Get-DriverDeviceData -Bytes $topoBytes
    }
    catch {
        Write-Output "Driver topology query failed: $($_.Exception.Message)"
    }

    # Intel RST/VMD hides NVMe behind BusType RAID (PNP ID shows SCSI\DISK&VEN_NVME...).
    # Driver CommandProtocol is the most reliable signal, then PNP ID, then name.
    if ($interface -eq 'RAID/Controller' -and $driverData) {
        switch ($driverData.Protocol) {
            3 { $interface = 'NVMe' }
            2 { $interface = 'SATA' }
        }
    }
    if ($interface -eq 'RAID/Controller' -and $pnpId -match 'VEN_NVME|\\NVME') { $interface = 'NVMe' }
    if ($interface -ne 'NVMe' -and $friendlyName -match 'NVMe')                { $interface = 'NVMe' }
    #endregion

    #region Media
    $media = switch ($mediaType) {
        'SSD' { 'SSD' }
        'HDD' { 'HDD' }
        'SCM' { 'SCM' }
        default {
            if ($interface -in 'NVMe','eMMC/SD','UFS') { 'SSD' }
            elseif ($spindleSpeed -eq 0)               { 'SSD' }
            elseif ($spindleSpeed -gt 0 -and $spindleSpeed -lt 4294967295) { 'HDD' }
            else                                       { $null }
        }
    }
    #endregion

    #region Form factor
    $formFactor = $null
    $ffSource   = $null

    # 1. Driver-reported (authoritative when populated; 0 = Unknown)
    if ($driverData -and $FormFactorMap.ContainsKey($driverData.FormFactor)) {
        $formFactor = $FormFactorMap[$driverData.FormFactor]
        $ffSource   = "driver (FormFactor=$($driverData.FormFactor))"
    }
    else {
        $reported = if ($driverData) { $driverData.FormFactor } else { 'n/a' }
        Write-Output "Driver did not report a usable form factor (value: $reported)."
    }

    # 2. Heuristic fallback
    if (-not $formFactor) {
        $ffSource = 'heuristic'
        switch ($interface) {
            'NVMe'    { $formFactor = 'M.2'; $ffSource = 'heuristic (NVMe assumed M.2)' }
            'eMMC/SD' { $formFactor = 'Embedded' }
            'UFS'     { $formFactor = 'Embedded' }
            'USB'     { $formFactor = 'External' }
            'Virtual' { $formFactor = 'Virtual' }
            'SATA' {
                if ($media -eq 'SSD') {
                    foreach ($hint in $SataModelHints) {
                        if ($friendlyName -match $hint.Pattern) {
                            $formFactor = $hint.FormFactor
                            $ffSource   = "heuristic (model number: $($Matches[0]))"
                            break
                        }
                    }
                }
            }
        }
    }

    # Build the label, e.g. 'M.2 NVMe SSD', '2.5-inch SATA SSD', 'SATA HDD', 'Virtual Disk'
    if ($interface -eq 'Virtual') {
        $formFactorLabel = 'Virtual Disk'
    }
    else {
        $parts = @($formFactor, $interface, $media) | Where-Object { $_ }
        $formFactorLabel = ($parts -join ' ').Trim()
        if ($interface -eq 'SATA' -and $media -eq 'SSD' -and -not $formFactor) {
            $formFactorLabel = 'SATA SSD (2.5-inch or M.2 - undetermined)'
        }
        if (-not $formFactorLabel) { $formFactorLabel = 'Unknown' }
    }
    #endregion

    #region Output
    Write-Output "OS disk (Disk $osDiskNumber): FriendlyName='$friendlyName'"
    Write-Output "  BusType='$busType' MediaType='$mediaType' SpindleSpeed='$spindleSpeed' PNPDeviceID='$pnpId'"
    Write-Output "  Manufacturer='$manufacturer'"
    Write-Output "  FormFactor='$formFactorLabel' (source: $ffSource)"

    # Multi-line custom field: one value per line. Ninja strips formatting, so plain text only.
    $fieldValue = @(
        "Manufacturer: $manufacturer"
        "Form Factor: $formFactorLabel"
        "Model: $friendlyName"
    ) -join "`n"

    Ninja-Property-Set $CustomFieldName $fieldValue
    Write-Output "Custom field '$CustomFieldName' set to:`n$fieldValue"
    #endregion
}
catch {
    Write-Error "Failed to determine/set boot disk info: $_"
    exit 1
}

exit 0
