#requires -Version 5.1
<#
  check-pc.ps1 - compares a Windows PC with the seller's listing and shows how much it was used.

  Run it from "Terminal (Admin)" on the PC you are checking:
      powershell -ExecutionPolicy Bypass -File .\check-pc.ps1

  It only reads information. It needs no internet, installs nothing and changes no settings.
  The only thing it writes is a text report on the Desktop. The report contains serial numbers.

  If this version does not work: check-basic.ps1, then check-cmd.cmd.
#>

$ErrorActionPreference = 'Stop'
# Some Windows commands ignore that setting and print red errors. This makes them follow it too.
$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    # Windows only allows simple scripts on this PC, so switch to the simple version.
    $basic = "$PSScriptRoot\check-basic.ps1"
    if (Test-Path $basic) { & $basic } else { Write-Host 'Please run check-basic.ps1 on this PC.' }
    exit
}

# Same number and text rules on every Windows language
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
$PSDefaultParameterValues['Get-CimInstance:OperationTimeoutSec'] = 30

# Anything unexpected goes to the saved report, not to the screen, and the script carries on.
trap { Add-Detail $_; continue }

# ---------------------------------------------------------------- output helpers

$Report = New-Object System.Collections.Generic.List[string]

function Out-Line([string]$Text = '', [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    $Report.Add($Text)
}

# Technical details of a failed step: saved in the report only
function Add-Detail($ErrorItem) {
    $Report.Add("    [detail] line $($ErrorItem.InvocationInfo.ScriptLineNumber): $($ErrorItem.Exception.Message)")
}

function Out-Field([string]$Name, $Value) {
    $text = "$Value".Trim()
    if (-not $text) { $text = '(not reported)' }
    Out-Line ('  {0,-22}: {1}' -f $Name, $text)
}

# Runs one section. If it fails, the other sections still run.
function Invoke-Section([string]$Title, [scriptblock]$Body) {
    Out-Line
    Out-Line "=== $Title ===" 'Cyan'
    try { & $Body 2>$null } catch { Out-Line '  (not available on this PC)'; Add-Detail $_ }
}

# Runs an optional query. Returns nothing if it fails.
function Get-Optional([scriptblock]$Body) {
    try { & $Body 2>$null } catch { Add-Detail $_; $null }
}

# ---------------------------------------------------------------- results

$Checks = [ordered]@{}
foreach ($name in 'CPU', 'Motherboard', 'RAM', 'Graphics card', 'SSD model', 'SSD usage', 'Windows licence', 'Error history') {
    $Checks[$name] = @{ Result = 'UNKNOWN'; Found = 'could not be read'; Note = '' }
}

function Set-Check([string]$Name, [string]$Result, [string]$Found, [string]$Note = '') {
    $Checks[$Name] = @{ Result = $Result; Found = $Found; Note = $Note }
}

# ---------------------------------------------------------------- NVMe SMART reader

# Asks the Windows NVMe driver for the drive's own data (IOCTL_STORAGE_QUERY_PROPERTY).
$NvmeSource = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class NvmeQuery
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] input, int inputSize,
        byte[] output, int outputSize, out int returned, IntPtr overlapped);

    const int Header = 8;         // PropertyId + QueryType, or Version + Size in the reply
    const int ProtocolData = 40;  // sizeof(STORAGE_PROTOCOL_SPECIFIC_DATA)

    public static byte[] BuildRequest(uint propertyId, uint dataType, uint requestValue, int length)
    {
        byte[] buffer = new byte[Header + ProtocolData + length];
        BitConverter.GetBytes(propertyId).CopyTo(buffer, 0);
        BitConverter.GetBytes(3u).CopyTo(buffer, 8);             // ProtocolTypeNvme
        BitConverter.GetBytes(dataType).CopyTo(buffer, 12);
        BitConverter.GetBytes(requestValue).CopyTo(buffer, 16);
        BitConverter.GetBytes(ProtocolData).CopyTo(buffer, 24);  // ProtocolDataOffset
        BitConverter.GetBytes(length).CopyTo(buffer, 28);        // ProtocolDataLength
        return buffer;
    }

    static byte[] Query(int disk, uint propertyId, uint dataType, uint requestValue, int length)
    {
        int error = 0;
        // Read access first, then read+write, because some drivers insist on it. Nothing is written.
        foreach (uint access in new uint[] { 0x80000000u, 0xC0000000u })
        {
            using (SafeFileHandle handle = CreateFile("\\\\.\\PhysicalDrive" + disk, access, 3,
                IntPtr.Zero, 3, 0, IntPtr.Zero))
            {
                if (handle.IsInvalid) { error = Marshal.GetLastWin32Error(); continue; }
                byte[] buffer = BuildRequest(propertyId, dataType, requestValue, length);
                int returned;
                if (!DeviceIoControl(handle, 0x002D1400, buffer, buffer.Length, buffer, buffer.Length,
                    out returned, IntPtr.Zero))
                {
                    error = Marshal.GetLastWin32Error();
                    continue;
                }
                int start = Header + BitConverter.ToInt32(buffer, 24);
                if (start < Header + ProtocolData || start + length > buffer.Length)
                    throw new InvalidOperationException("The drive returned an unexpected reply.");
                byte[] data = new byte[length];
                Array.Copy(buffer, start, data, 0, length);
                return data;
            }
        }
        throw new Win32Exception(error);
    }

    // SMART / health log: device property 50, log page data type 2, page 2
    public static byte[] Smart(int disk) { return Query(disk, 50, 2, 2, 512); }

    // Identify Controller: adapter property 49, identify data type 1, CNS 1
    public static byte[] Identify(int disk) { return Query(disk, 49, 1, 1, 4096); }
}
'@

function ConvertFrom-Smart([byte[]]$b) {
    [pscustomobject]@{
        CriticalWarning = [int]$b[0]
        TemperatureC    = [BitConverter]::ToUInt16($b, 1) - 273
        SparePercent    = [int]$b[3]
        UsedPercent     = [int]$b[5]
        ReadTB          = [double][BitConverter]::ToUInt64($b, 32) * 512000 / 1e12
        WrittenTB       = [double][BitConverter]::ToUInt64($b, 48) * 512000 / 1e12
        PowerCycles     = [BitConverter]::ToUInt64($b, 112)
        PowerOnHours    = [BitConverter]::ToUInt64($b, 128)
        UnsafeShutdowns = [BitConverter]::ToUInt64($b, 144)
        MediaErrors     = [BitConverter]::ToUInt64($b, 160)
    }
}

# Keeps one core busy for a few seconds and reads its real speed, the same way Task Manager does
function Measure-BoostGHz([double]$BaseMHz) {
    $worker = [powershell]::Create()
    try {
        $null = $worker.AddScript({ $end = (Get-Date).AddSeconds(7); while ((Get-Date) -lt $end) { foreach ($i in 1..20000) { $null = $i * $i } } })
        $null = $worker.BeginInvoke()
        [double]$best = 0
        foreach ($try in 1..5) {
            Start-Sleep -Seconds 1
            $busiest = @(Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation |
                    Where-Object { $_.Name -notmatch 'Total' } | Sort-Object PercentProcessorTime -Descending)[0]
            $best = [math]::Max($best, $BaseMHz * $busiest.PercentProcessorPerformance / 100000)
        }
        if ($best -gt 0) { $best }
    }
    finally { $worker.Dispose() }
}

function Format-Data([double]$TB) {
    if ($TB -ge 1) { '{0:N2} TB' -f $TB } else { '{0:N0} GB' -f ($TB * 1000) }
}

# ---------------------------------------------------------------- start

$isAdmin = Get-Optional {
    $me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Out-Line 'PC CHECK REPORT' 'White'
Out-Line ('Created {0:yyyy-MM-dd HH:mm} on {1}' -f (Get-Date), $env:COMPUTERNAME)
if (-not $isAdmin) {
    Out-Line 'Not opened as administrator, so SSD usage will be missing. Use Terminal (Admin) for the full report.' 'Yellow'
}

# ---------------------------------------------------------------- CPU

Invoke-Section 'CPU' {
    $cpu = @(Get-CimInstance Win32_Processor)[0]
    $name = "$($cpu.Name)".Trim()
    if (-not $name) { throw 'Windows returned no processor name.' }
    Out-Field 'Name' $name
    Out-Field 'Cores / threads' "$($cpu.NumberOfCores) / $($cpu.NumberOfLogicalProcessors)"
    Out-Field 'Base speed' ('{0:N2} GHz (a 9950X has 4.30)' -f ($cpu.MaxClockSpeed / 1000))
    $boost = Get-Optional { Measure-BoostGHz $cpu.MaxClockSpeed }
    if ($boost) { Out-Field 'Boost speed, measured' ('{0:N2} GHz on one busy core (listing: up to 5.7, a bit less is normal)' -f $boost) }
    else { Out-Field 'Boost speed, measured' '' }
    Out-Field 'L3 cache' "$([math]::Round($cpu.L3CacheSize / 1024)) MB"
    Out-Field 'Chip ID' $cpu.Caption
    Out-Field 'Socket' $cpu.SocketDesignation

    $nameOk = $name -match '9950X(?!3D)'
    $coresOk = $cpu.NumberOfCores -eq 16 -and $cpu.NumberOfLogicalProcessors -eq 32
    $chipOk = $cpu.Caption -match 'Family 26 Model 68'
    if ($nameOk -and $coresOk -and $chipOk) { Set-Check 'CPU' 'OK' $name }
    elseif ($nameOk) { Set-Check 'CPU' 'CHECK' $name 'The name matches, but the core count or chip ID does not. Confirm with CPU-Z.' }
    else { Set-Check 'CPU' 'BAD' $name 'The listing says Ryzen 9 9950X.' }
}

# ---------------------------------------------------------------- motherboard

Invoke-Section 'MOTHERBOARD' {
    $board = @(Get-CimInstance Win32_BaseBoard)[0]
    if (-not $board.Product) { throw 'Windows returned no motherboard name.' }
    $bios = @(Get-Optional { Get-CimInstance Win32_BIOS })[0]
    $found = "$($board.Manufacturer) $($board.Product)"
    Out-Field 'Manufacturer' $board.Manufacturer
    Out-Field 'Model' $board.Product
    Out-Field 'Revision' $board.Version
    Out-Field 'Serial number' $board.SerialNumber
    Out-Field 'BIOS version' $bios.SMBIOSBIOSVersion
    if ($bios.ReleaseDate) { Out-Field 'BIOS date' ('{0:yyyy-MM-dd}' -f $bios.ReleaseDate) }

    if ($board.Manufacturer -notmatch 'ASUS') { Set-Check 'Motherboard' 'BAD' $found 'The listing says Asus.' }
    elseif ($board.Product -match 'X870E') { Set-Check 'Motherboard' 'OK' $found }
    elseif ($board.Product -match 'X870 MAX GAMING') {
        Set-Check 'Motherboard' 'CHECK' $found 'This is X870, a lower chipset than the X870E in the listing.'
    }
    else { Set-Check 'Motherboard' 'BAD' $found 'The listing says Asus MAX Gaming X870E WiFi 7.' }
}

# ---------------------------------------------------------------- RAM

Invoke-Section 'RAM' {
    $sticks = @(Get-CimInstance Win32_PhysicalMemory | Where-Object { $_.Capacity })
    if (-not $sticks.Count) { throw 'Windows returned no memory sticks.' }
    # Most brands write the latency (CL) after the speed in the part number: 6000C30, 6000J3040, KF560C30
    $latency = "$(@($sticks | Where-Object { $_.PartNumber -match '[4-9]\d(0|00)?(HC|[CJZ])[2-6]\d' })[0].PartNumber)" -replace '^.*?[4-9]\d(?:0|00)?(?:HC|[CJZ])([2-6]\d).*$', '$1'
    $totalGB = [math]::Round(($sticks | Measure-Object Capacity -Sum).Sum / 1GB)
    Out-Field 'Total' "$totalGB GB in $($sticks.Count) stick(s)"
    foreach ($s in $sticks) {
        $type = switch ($s.SMBIOSMemoryType) { 34 { 'DDR5' } 26 { 'DDR4' } default { "type $_" } }
        Out-Line
        Out-Field 'Slot' $s.DeviceLocator
        Out-Field 'Brand' $s.Manufacturer
        Out-Field 'Part number' $s.PartNumber
        Out-Field 'Size / type' "$([math]::Round($s.Capacity / 1GB)) GB $type"
        Out-Field 'Running at' "$($s.ConfiguredClockSpeed) MT/s"
        Out-Field 'Serial number' $s.SerialNumber
    }
    Out-Line
    Out-Field 'Latency' $(if ($latency) { "CL$latency, read from the part number (seller said CL30)" } else { 'not in the part number. Search for the part number, or look at the EXPO profile in the BIOS' })

    $speed = ($sticks | Measure-Object ConfiguredClockSpeed -Minimum).Minimum
    $found = "$totalGB GB, $($sticks.Count) stick(s), $speed MT/s, $("$($sticks[0].Manufacturer)".Trim()) $("$($sticks[0].PartNumber)".Trim())"
    $notDdr5 = @($sticks | Where-Object { $_.SMBIOSMemoryType -ne 34 }).Count
    if ($totalGB -ne 64 -or $notDdr5) { Set-Check 'RAM' 'BAD' $found 'The listing says 64 GB DDR5.' }
    elseif ($sticks.Count -ne 2) { Set-Check 'RAM' 'CHECK' $found 'The listing says 2 x 32 GB.' }
    elseif ($speed -lt 6000) {
        Set-Check 'RAM' 'CHECK' $found 'Running below 6000. Either EXPO is off in BIOS (easy fix) or the kit is slower. Look up the part number.'
    }
    elseif ($latency -and [int]$latency -gt 30) {
        Set-Check 'RAM' 'CHECK' $found "The part number says CL$latency, the seller said CL30. It is slightly slower and cheaper."
    }
    else { Set-Check 'RAM' 'OK' $found }
}

# ---------------------------------------------------------------- graphics card

Invoke-Section 'GRAPHICS CARD' {
    # The PCI IDs come from the card itself, so they are stronger evidence than the name.
    $chips = @{ 'C8' = 'RX 7900 XTX'; 'CC' = 'RX 7900 XT'; 'CE' = 'RX 7900 GRE'; 'CF' = 'RX 7900M' }
    $makers = @{
        '1EAE' = 'XFX'; '1682' = 'XFX'; '1DA2' = 'Sapphire'; '148C' = 'PowerColor'; '1849' = 'ASRock'
        '1043' = 'ASUS'; '1458' = 'Gigabyte'; '1462' = 'MSI'; '1002' = 'AMD'
    }
    $names = @()
    $card = $null

    foreach ($gpu in @(Get-CimInstance Win32_VideoController)) {
        Out-Field 'Name' $gpu.Name
        $names += $gpu.Name
        if ($gpu.PNPDeviceID -notmatch 'VEN_(\w{4})&DEV_(\w{4})&SUBSYS_(\w{4})(\w{4})&REV_(\w{2})') { Out-Line; continue }
        $ven, $dev, $sub, $makerId, $rev = $Matches[1..5]

        $maker = $makers[$makerId]
        if (-not $maker) { $maker = "unknown maker (ID $makerId)" }
        $chip = $null
        if ($ven -eq '1002' -and $dev -eq '744C') { $chip = $chips[$rev] }

        # Win32_VideoController cannot report more than 4 GB, so read the size from the driver's registry key.
        $vram = $null
        $vbios = $null
        $driverKey = Get-Optional { (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Enum\$($gpu.PNPDeviceID)").Driver }
        if ($driverKey) {
            $reg = Get-Optional { Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$driverKey" }
            $size = $reg.'HardwareInformation.qwMemorySize'
            if ($size -is [byte[]]) { $size = [BitConverter]::ToUInt64($size, 0) }
            if ($size) { $vram = [math]::Round($size / 1GB) }
            $vbios = $reg.'HardwareInformation.BiosString'
            if ($vbios -is [byte[]]) { $vbios = [Text.Encoding]::Unicode.GetString($vbios).Trim([char]0) }
        }

        if ($chip) { Out-Field 'Chip, from device ID' $chip }
        Out-Field 'Card maker' $maker
        if ($vram) { Out-Field 'Video memory' "$vram GB" }
        Out-Field 'Device ID' "${ven}:${dev} rev $rev, board ${makerId}:${sub}"
        if ($vbios) { Out-Field 'Card BIOS' $vbios }
        Out-Field 'Driver' $gpu.DriverVersion
        Out-Line
        if ($chip) { $card = @{ Chip = $chip; Maker = $maker; Vram = $vram } }
    }
    Out-Line '  A second "AMD Radeon(TM) Graphics" entry is normal. It is the small GPU inside the CPU.'

    if (-not @($names | Where-Object { $_ }).Count) { throw 'Windows returned no graphics card.' }
    if (-not $card) { Set-Check 'Graphics card' 'BAD' ($names -join ', ') 'The listing says XFX RX 7900 XT.' }
    else {
        $found = "$($card.Maker) $($card.Chip)"
        if ($card.Vram) { $found += ", $($card.Vram) GB" }
        if ($card.Chip -ne 'RX 7900 XT') { Set-Check 'Graphics card' 'BAD' $found 'The listing says RX 7900 XT.' }
        elseif ($card.Maker -ne 'XFX') { Set-Check 'Graphics card' 'CHECK' $found 'Right chip, but the card does not identify as XFX.' }
        elseif ($card.Vram -and $card.Vram -ne 20) { Set-Check 'Graphics card' 'CHECK' $found 'An RX 7900 XT should have 20 GB.' }
        else { Set-Check 'Graphics card' 'OK' $found }
    }
}

# ---------------------------------------------------------------- SSD

Invoke-Section 'DRIVES' {
    $internal = @()

    $disks = @(Get-Optional { Get-PhysicalDisk | Sort-Object { [int]$_.DeviceId } } | Where-Object { $_ })
    if (-not $disks.Count) {
        # Second source, if the Windows storage service does not answer
        $disks = @(Get-CimInstance Win32_DiskDrive | Sort-Object Index | ForEach-Object {
                $bus = if ($_.PNPDeviceID -match 'NVME') { 'NVMe' } elseif ($_.PNPDeviceID -match '^USB') { 'USB' } else { 'other' }
                [pscustomobject]@{
                    DeviceId = $_.Index; FriendlyName = $_.Model; Size = $_.Size; BusType = $bus
                    MediaType = ''; FirmwareVersion = $_.FirmwareRevision; HealthStatus = $_.Status
                }
            })
    }

    foreach ($disk in $disks) {
        $number = [int]$disk.DeviceId
        Out-Field 'Model' $disk.FriendlyName
        Out-Field 'Size / type' ('{0:N0} GB {1} {2}' -f ($disk.Size / 1e9), $disk.BusType, $disk.MediaType)
        if ("$($disk.BusType)" -eq 'USB') { Out-Line '  (USB drive, skipped)'; Out-Line; continue }

        $d = @{ Model = "$($disk.FriendlyName)".Trim(); Size = $disk.Size; MaxGen = $null; NowGen = $null; Smart = $null; Hours = $null; Wear = $null }
        Out-Field 'Firmware' $disk.FirmwareVersion
        Out-Field 'Windows health' $disk.HealthStatus

        if ("$($disk.BusType)" -in 'NVMe', 'RAID') {
            # PCIe generation, from the controller that the disk hangs on
            $link = Get-Optional {
                $id = (Get-CimInstance Win32_DiskDrive -Filter "Index=$number").PNPDeviceID
                $parent = (Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_Parent').Data
                $value = @{}
                $keys = @{ CurrentLinkSpeed = 9; CurrentLinkWidth = 10; MaxLinkSpeed = 11 }
                foreach ($key in $keys.Keys) {
                    $value[$key] = Get-Optional { (Get-PnpDeviceProperty -InstanceId $parent -KeyName "DEVPKEY_PciDevice_$key").Data }
                    # Same value by its number, in case Windows does not know the name
                    if (-not $value[$key]) { $value[$key] = Get-Optional { (Get-PnpDeviceProperty -InstanceId $parent -KeyName "{3AB22E31-8264-4B4E-9AF5-A8D2D8E33E62} $($keys[$key])").Data } }
                }
                $value
            }
            if ($link -and $link.MaxLinkSpeed) {
                $d.MaxGen = [int]$link.MaxLinkSpeed
                $d.NowGen = [int]$link.CurrentLinkSpeed
                Out-Field 'PCIe' "drive supports Gen$($d.MaxGen), now running at Gen$($d.NowGen) x$($link.CurrentLinkWidth)"
            }
            else { Out-Field 'PCIe' '' }

            try {
                if (-not ('NvmeQuery' -as [type])) { Add-Type -TypeDefinition $NvmeSource }
                $identity = Get-Optional { [NvmeQuery]::Identify($number) }
                if ($identity) { Out-Field 'Serial number' ([Text.Encoding]::ASCII.GetString($identity, 4, 20)) }
                $d.Smart = ConvertFrom-Smart ([NvmeQuery]::Smart($number))
            }
            catch { Out-Line '  (detailed usage data not available, using the Windows counters)'; Add-Detail $_ }
        }

        if ($d.Smart) {
            $m = $d.Smart
            Out-Field 'TOTAL WRITTEN' (Format-Data $m.WrittenTB)
            Out-Field 'TOTAL READ' (Format-Data $m.ReadTB)
            Out-Field 'POWER-ON HOURS' $m.PowerOnHours
            Out-Field 'Times powered on' $m.PowerCycles
            Out-Field 'Life used' "$($m.UsedPercent)%"
            Out-Field 'Spare blocks left' "$($m.SparePercent)%"
            Out-Field 'Media errors' $m.MediaErrors
            Out-Field 'Unsafe shutdowns' $m.UnsafeShutdowns
            Out-Field 'Temperature' "$($m.TemperatureC) C"
        }
        else {
            $counter = Get-Optional { $disk | Get-StorageReliabilityCounter }
            if ($counter) {
                Out-Field 'Power-on hours' $counter.PowerOnHours
                Out-Field 'Life used' "$($counter.Wear)%"
                if ($null -ne $counter.PowerOnHours) {
                    $d.Hours = $counter.PowerOnHours
                    $d.Wear = $counter.Wear
                }
            }
        }
        Out-Line
        $internal += $d
    }

    if (-not $internal.Count) { throw 'No internal drive found.' }

    # Judge the drive from the listing if it is there, otherwise the first internal one.
    $isMatch = { $_.Model -match 'CT2000|Crucial' -and $_.Size -gt 1.9e12 -and $_.Size -lt 2.1e12 }
    $main = @($internal | Where-Object $isMatch)[0]
    $isClaimed = [bool]$main
    if (-not $main) { $main = $internal[0] }

    $found = '{0}, {1:N0} GB' -f $main.Model, ($main.Size / 1e9)
    if ($main.MaxGen) { $found += ", Gen$($main.MaxGen)" }
    if (-not $main.Model) { Set-Check 'SSD model' 'UNKNOWN' 'Windows did not give the name' }
    elseif (-not $isClaimed) { Set-Check 'SSD model' 'BAD' $found 'The listing says a 2 TB Crucial drive.' }
    elseif ($main.MaxGen -and $main.MaxGen -lt 5) { Set-Check 'SSD model' 'BAD' $found "The listing says Gen5, but this drive only supports Gen$($main.MaxGen)." }
    elseif (-not $main.MaxGen) { Set-Check 'SSD model' 'CHECK' $found 'PCIe generation could not be read. Look up the model number.' }
    elseif ($main.NowGen -lt 5) { Set-Check 'SSD model' 'CHECK' $found "A Gen5 drive running at Gen$($main.NowGen). It may be in the wrong M.2 slot." }
    else { Set-Check 'SSD model' 'OK' $found }

    if ($main.Smart) {
        $m = $main.Smart
        $found = "$(Format-Data $m.WrittenTB) written, $(Format-Data $m.ReadTB) read, $($m.PowerOnHours) hours on, $($m.UsedPercent)% life used"
        if (-not $m.WrittenTB -and -not $m.PowerCycles) {
            Set-Check 'SSD usage' 'CHECK' $found 'All zero is impossible on a drive in use. The counters were reset or are hidden. Run check-tamper.ps1.'
        }
        elseif ($m.CriticalWarning -or $m.MediaErrors) { Set-Check 'SSD usage' 'BAD' $found 'The drive reports errors. Do not accept it.' }
        elseif ($m.WrittenTB -lt 0.5 -and $m.PowerOnHours -lt 100) { Set-Check 'SSD usage' 'OK' $found 'Fits a new drive with Windows installed.' }
        elseif ($m.WrittenTB -lt 5 -and $m.PowerOnHours -lt 500) { Set-Check 'SSD usage' 'CHECK' $found 'More than a fresh Windows install needs. Ask why.' }
        else { Set-Check 'SSD usage' 'BAD' $found 'This is a used drive.' }
    }
    elseif ($null -ne $main.Hours) {
        $found = "$($main.Hours) hours on, $($main.Wear)% life used"
        if ($main.Hours -ge 500) { Set-Check 'SSD usage' 'BAD' $found 'This is a used drive.' }
        else { Set-Check 'SSD usage' 'CHECK' $found 'The amount written could not be read. CrystalDiskInfo shows it.' }
    }
}

# ---------------------------------------------------------------- network

Invoke-Section 'NETWORK' {
    foreach ($n in @(Get-CimInstance Win32_NetworkAdapter -Filter 'PhysicalAdapter=TRUE')) {
        Out-Field $n.NetConnectionID $n.Name
    }
}

# ---------------------------------------------------------------- Windows

Invoke-Section 'WINDOWS' {
    $os = Get-CimInstance Win32_OperatingSystem
    Out-Field 'Edition' "$($os.Caption) (build $($os.BuildNumber))"
    Out-Field 'Installed on' ('{0:yyyy-MM-dd HH:mm}' -f $os.InstallDate)

    $secureBoot = Get-Optional { Confirm-SecureBootUEFI }
    if ($null -ne $secureBoot) { Out-Field 'Secure Boot on' $secureBoot }
    $defender = Get-Optional { Get-MpComputerStatus }
    if ($defender) { Out-Field 'Antivirus on' $defender.RealTimeProtectionEnabled }
    $excluded = @(Get-Optional { (Get-MpPreference).ExclusionPath } | Where-Object { $_ })
    if ($excluded.Count) { Out-Field 'Antivirus ignores' ($excluded -join '; ') }

    $broken = @(Get-CimInstance Win32_PnPEntity -Filter 'ConfigManagerErrorCode<>0')
    Out-Field 'Devices with problems' $broken.Count
    foreach ($b in $broken) {
        $label = if ($b.Name) { $b.Name } else { "Unknown device $($b.DeviceID)" }
        Out-Line "      - $label (code $($b.ConfigManagerErrorCode))" 'Yellow'
    }

    $licence = @(Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL")[0]
    Out-Field 'Licence type' $licence.Description
    if (-not $licence -or $licence.LicenseStatus -ne 1) { Set-Check 'Windows licence' 'CHECK' 'not activated' }
    elseif ($licence.Description -match 'KMSCLIENT') {
        Set-Check 'Windows licence' 'CHECK' 'activated through KMS' 'KMS is for companies. On a home PC it usually means a pirated activation.'
    }
    else { Set-Check 'Windows licence' 'OK' 'activated' }
}

# ---------------------------------------------------------------- error history

function Get-EventCount([hashtable]$Filter) {
    $Filter.LogName = 'System'
    try { @(Get-WinEvent -FilterHashtable $Filter).Count }
    catch { if ($_.FullyQualifiedErrorId -match 'NoMatchingEventsFound') { 0 } else { $null } }
}

Invoke-Section 'ERROR HISTORY (since Windows was installed or the log was cleared)' {
    $first = Get-WinEvent -LogName System -Oldest -MaxEvents 1
    $hardware = Get-EventCount @{ ProviderName = 'Microsoft-Windows-WHEA-Logger'; Level = 1, 2, 3 }
    $crashes = Get-EventCount @{ ProviderName = 'Microsoft-Windows-WER-SystemErrorReporting'; Id = 1001 }
    $powerLoss = Get-EventCount @{ ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41 }
    Out-Field 'Log starts' ('{0:yyyy-MM-dd HH:mm}' -f $first.TimeCreated)
    Out-Field 'Hardware errors' $hardware
    Out-Field 'Blue screens' $crashes
    Out-Field 'Sudden power-offs' $powerLoss

    $found = "$hardware hardware errors, $crashes blue screens, $powerLoss sudden power-offs"
    if ($null -eq $hardware -or $null -eq $crashes) { Set-Check 'Error history' 'UNKNOWN' 'part of the log could not be read' }
    elseif ($hardware -or $crashes) { Set-Check 'Error history' 'CHECK' $found 'Ask the seller about these. They can point to unstable parts.' }
    else { Set-Check 'Error history' 'OK' $found }
}

# ---------------------------------------------------------------- summary

Out-Line
Out-Line '==================== SUMMARY ====================' 'White'
$colors = @{ OK = 'Green'; CHECK = 'Yellow'; BAD = 'Red'; UNKNOWN = 'Yellow' }
foreach ($name in $Checks.Keys) {
    $c = $Checks[$name]
    Out-Line ('[{0,-7}] {1,-16} {2}' -f $c.Result, $name, $c.Found) $colors[$c.Result]
    if ($c.Note) { Out-Line (' ' * 27 + "-> $($c.Note)") $colors[$c.Result] }
}
Out-Line
if (@($Checks.Values | Where-Object { $_.Result -eq 'UNKNOWN' }).Count) {
    Out-Line 'UNKNOWN means Windows did not give that information. Try check-basic.ps1.'
    Out-Line
}
Out-Line 'CHECK BY EYE (software cannot see these):' 'White'
Out-Line '  [ ] CPU cooler    Thermalright Knight Vision 280mm'
Out-Line '  [ ] Power supply  Thermalright 850W, 80+ Gold, fully modular: read the label on the unit'
Out-Line '  [ ] Case          Zalman, 7 fans, all spinning'
Out-Line '  [ ] Graphics card XFX sticker and serial number, no dust in the fins, no worn screws'
Out-Line

# ---------------------------------------------------------------- save

$fileName = 'pc-report-{0:yyyyMMdd-HHmmss}.txt' -f (Get-Date)
$saved = $null
foreach ($folder in [Environment]::GetFolderPath('Desktop'), $PSScriptRoot, $env:TEMP) {
    if (-not $folder) { continue }
    $path = Join-Path $folder $fileName
    try { $Report | Set-Content -Path $path -Encoding UTF8; $saved = $path; break } catch { continue }
}
if ($saved) { Write-Host "Report saved to $saved" -ForegroundColor Green }
else { Write-Host 'The report could not be saved. Take a photo of the screen.' -ForegroundColor Yellow }
