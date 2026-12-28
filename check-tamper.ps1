<#
  check-tamper.ps1 - looks for signs that a Windows PC was changed to show false hardware details.

  Run it from "Terminal (Admin)":
      powershell -NoProfile -ExecutionPolicy Bypass -File .\check-tamper.ps1

  How it works: the same fact is read from several independent places and compared. A faked name
  usually changes only one of them. It also checks Windows itself and looks for known editing tools.

  It only reads information. It needs no internet and saves one report on the Desktop.
  The percentage at the end is a rough score, not a measured statistic. No script can prove 0%.
#>

$ErrorActionPreference = 'Stop'
# Some Windows commands ignore that setting and print red errors. This makes them follow it too.
$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Host 'Windows only allows simple scripts on this PC, so the tamper check cannot run here.'
    Write-Host 'Compare the parts by hand in the BIOS instead: restart, press Del or F2, and read the first screen.'
    Write-Host 'The steps are in the README, under "Check in the BIOS".'
    exit
}

[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
$PSDefaultParameterValues['Get-CimInstance:OperationTimeoutSec'] = 60

# Anything unexpected goes to the saved report, not to the screen, and the script carries on.
trap { Add-Detail $_; continue }

# ---------------------------------------------------------------- helpers

$Report = New-Object System.Collections.Generic.List[string]
$Results = New-Object System.Collections.Generic.List[object]

function Out-Line([string]$Text = '', [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    $Report.Add($Text)
}

# Technical details of a failed step: saved in the report only
function Add-Detail($ErrorItem) {
    $Report.Add("    [detail] line $($ErrorItem.InvocationInfo.ScriptLineNumber): $($ErrorItem.Exception.Message)")
}

function Get-Optional([scriptblock]$Body) {
    try { & $Body 2>$null } catch { Add-Detail $_; $null }
}

# Hardware information from Windows, with the older command as a second way in
function Get-Hardware([string]$Class) {
    $items = Get-Optional { Get-CimInstance $Class }
    if ($null -eq $items) { $items = Get-Optional { Get-WmiObject $Class } }
    @($items | Where-Object { $_ })
}

function Get-RegistryValue([string]$Path, [string]$Name) {
    Get-Optional { (Get-ItemProperty $Path).$Name }
}

# Keeps letters and digits only, so spacing and (R) or (TM) spelling do not count as a difference
function Get-Plain($Text) { ("$Text" -replace '\((R|TM)\)', '' -replace '[^0-9A-Za-z]', '').ToLowerInvariant() }

$Colors = @{ PASS = 'Green'; FLAG = 'Red'; INFO = 'Gray'; SKIP = 'Yellow' }

<#
  Runs one check and prints it. The body returns @{ Ok = $true / $false / $null; Evidence = lines; Weight = optional }.
  Ok = $null means "for information only". No result, or an error, means the check is skipped.
  Weight = how strongly a failure points to tampering, from 0 to 1.
#>
function Invoke-Check([string]$Name, [hashtable]$About, [scriptblock]$Body) {
    $r = $null
    try { $r = & $Body 2>$null | Select-Object -Last 1 } catch { Add-Detail $_ }

    $status = 'SKIP'
    if ($r) { $status = if ($null -eq $r.Ok) { 'INFO' } elseif ($r.Ok) { 'PASS' } else { 'FLAG' } }
    $weight = if ($r -and $r.Weight) { $r.Weight } else { $About.Weight }

    Out-Line
    Out-Line "[$status] $Name" $Colors[$status]
    Out-Line "       What this checks: $($About.What)"
    if ($r) { foreach ($line in $r.Evidence) { if ($line) { Out-Line "         $line" 'White' } } }
    else { Out-Line '         (not available on this PC, so not counted)' }
    if ($status -eq 'FLAG') {
        Out-Line "       Harmless reason : $($About.Harmless)" 'Yellow'
        Out-Line "       Check by hand   : $($About.ByHand)" 'Yellow'
    }
    $Results.Add([pscustomobject]@{ Name = $Name; Status = $status; Weight = $weight; ByHand = $About.ByHand })
}

# Compares one fact from several places. Needs at least two answers.
function Compare-Source([System.Collections.IDictionary]$Sources) {
    $lines = @(); $seen = @{}; $count = 0
    foreach ($key in $Sources.Keys) {
        $text = "$($Sources[$key])".Trim()
        if (-not $text) { $lines += ('{0,-20}: (not reported)' -f $key); continue }
        $lines += ('{0,-20}: {1}' -f $key, $text)
        $seen[(Get-Plain $text)] = 1
        $count++
    }
    if ($count -eq 0) { return }
    if ($count -eq 1) { return @{ Ok = $null; Evidence = $lines + 'Only one source answered, so there is nothing to compare.' } }
    @{ Ok = ($seen.Count -eq 1); Evidence = $lines }
}

# ---------------------------------------------------------------- direct hardware access

$HwSource = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class HwQuery
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] input, int inputSize,
        byte[] output, int outputSize, out int returned, IntPtr overlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint GetSystemFirmwareTable(uint provider, uint table, byte[] buffer, uint size);

    [DllImport("ntdll.dll")]
    static extern int NtQuerySystemInformation(int infoClass, uint[] data, int size, out int returned);

    // Asks the NVMe driver for the drive's own data. Nothing is written.
    static byte[] Nvme(int disk, uint propertyId, uint dataType, uint requestValue, int length)
    {
        int error = 0;
        foreach (uint access in new uint[] { 0x80000000u, 0xC0000000u })
        {
            using (SafeFileHandle handle = CreateFile("\\\\.\\PhysicalDrive" + disk, access, 3,
                IntPtr.Zero, 3, 0, IntPtr.Zero))
            {
                if (handle.IsInvalid) { error = Marshal.GetLastWin32Error(); continue; }
                byte[] buffer = new byte[48 + length];
                BitConverter.GetBytes(propertyId).CopyTo(buffer, 0);
                BitConverter.GetBytes(3u).CopyTo(buffer, 8);
                BitConverter.GetBytes(dataType).CopyTo(buffer, 12);
                BitConverter.GetBytes(requestValue).CopyTo(buffer, 16);
                BitConverter.GetBytes(40).CopyTo(buffer, 24);
                BitConverter.GetBytes(length).CopyTo(buffer, 28);
                int returned;
                if (!DeviceIoControl(handle, 0x002D1400, buffer, buffer.Length, buffer, buffer.Length,
                    out returned, IntPtr.Zero)) { error = Marshal.GetLastWin32Error(); continue; }
                int start = 8 + BitConverter.ToInt32(buffer, 24);
                if (start < 48 || start + length > buffer.Length)
                    throw new InvalidOperationException("The drive returned an unexpected reply.");
                byte[] data = new byte[length];
                Array.Copy(buffer, start, data, 0, length);
                return data;
            }
        }
        throw new Win32Exception(error);
    }

    public static byte[] Smart(int disk) { return Nvme(disk, 50, 2, 2, 512); }
    public static byte[] Identify(int disk) { return Nvme(disk, 49, 1, 1, 4096); }

    // The hardware table written by the BIOS (SMBIOS), without its 8-byte header
    public static byte[] Firmware()
    {
        const uint Rsmb = 0x52534D42;
        uint size = GetSystemFirmwareTable(Rsmb, 0, null, 0);
        if (size <= 8) throw new Win32Exception(Marshal.GetLastWin32Error());
        byte[] raw = new byte[size];
        GetSystemFirmwareTable(Rsmb, 0, raw, size);
        byte[] data = new byte[size - 8];
        Array.Copy(raw, 8, data, 0, data.Length);
        return data;
    }

    // What the running Windows kernel says about driver signature checking
    public static uint CodeIntegrity()
    {
        uint[] data = new uint[] { 8, 0 };
        int returned;
        int status = NtQuerySystemInformation(103, data, 8, out returned);
        if (status != 0) throw new InvalidOperationException("Status " + status);
        return data[1];
    }
}
'@

# Splits the BIOS hardware table into entries
function Read-Firmware([byte[]]$b) {
    $i = 0
    while ($i + 4 -le $b.Length) {
        $length = [int]$b[$i + 1]
        if ($length -lt 4) { break }
        $strings = @('')
        $s = $i + $length
        if ($s + 1 -lt $b.Length -and $b[$s] -eq 0 -and $b[$s + 1] -eq 0) { $s += 2 }
        else {
            while ($s -lt $b.Length -and $b[$s] -ne 0) {
                $e = $s
                while ($e -lt $b.Length -and $b[$e] -ne 0) { $e++ }
                $strings += [Text.Encoding]::ASCII.GetString($b, $s, $e - $s).Trim()
                $s = $e + 1
            }
            $s++
        }
        [pscustomobject]@{ Type = [int]$b[$i]; Data = [byte[]]$b[$i..($i + $length - 1)]; Strings = $strings }
        if ($b[$i] -eq 127) { break }
        $i = $s
    }
}

function Get-FirmwareText($Entry, [int]$Offset) {
    if ($Entry -and $Offset -lt $Entry.Data.Length) { $Entry.Strings[[int]$Entry.Data[$Offset]] }
}

# Turns the processor's built-in signature into "Family x Model y"
function Get-ChipId([uint32]$Signature) {
    if (-not $Signature) { return }   # zero means "not reported"
    $family = ($Signature -shr 8) -band 15
    $model = ($Signature -shr 4) -band 15
    if ($family -eq 6 -or $family -eq 15) { $model += (($Signature -shr 16) -band 15) * 16 }
    if ($family -eq 15) { $family += ($Signature -shr 20) -band 255 }
    "Family $family Model $model"
}

function Get-ChipIdFromText($Text) {
    if ("$Text" -match 'Family (\d+) Model (\d+)') { "Family $($Matches[1]) Model $($Matches[2])" }
}

# ---------------------------------------------------------------- collect

$isAdmin = Get-Optional {
    $me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Out-Line 'TAMPER CHECK REPORT' 'White'
Out-Line ('Created {0:yyyy-MM-dd HH:mm} on {1}' -f (Get-Date), $env:COMPUTERNAME)
if (-not $isAdmin) { Out-Line 'Not opened as administrator, so several checks will be skipped. Use Terminal (Admin).' 'Yellow' }
Out-Line 'This takes one to three minutes.'
Out-Line 'PASS = nothing wrong found. FLAG = look at it. INFO = for reading only. SKIP = could not be read.'

$null = Get-Optional { if (-not ('HwQuery' -as [type])) { Add-Type -TypeDefinition $HwSource } }

$Hklm = 'HKLM:\SYSTEM\CurrentControlSet'
$HardwareKey = 'HKLM:\HARDWARE\DESCRIPTION\System'

$Cpu = @(Get-Hardware 'Win32_Processor')[0]
$Board = @(Get-Hardware 'Win32_BaseBoard')[0]
$Sticks = @(Get-Hardware 'Win32_PhysicalMemory')
$Gpus = @(Get-Hardware 'Win32_VideoController')
$Drives = @(Get-Hardware 'Win32_DiskDrive')
$Devices = @(Get-Hardware 'Win32_PnPEntity')
$Computer = @(Get-Hardware 'Win32_ComputerSystem')[0]
$IsVirtual = "$($Computer.Manufacturer) $($Computer.Model)" -match 'VMware|VirtualBox|innotek|QEMU|KVM|Xen|Parallels|Virtual Machine|Bochs'
$Os = @(Get-Hardware 'Win32_OperatingSystem')[0]
$Installed = $Os.InstallDate
if (-not $Installed) {
    $seconds = Get-RegistryValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' 'InstallDate'
    if ($seconds) { $Installed = [DateTimeOffset]::FromUnixTimeSeconds($seconds).LocalDateTime }
}
$CpuKeys = @(Get-Optional { Get-ItemProperty "$HardwareKey\CentralProcessor\*" } | Where-Object { $_ })

$bytes = Get-Optional { [HwQuery]::Firmware() }
if (-not $bytes) { $bytes = Get-Optional { (Get-CimInstance -Namespace root/wmi -ClassName MSSmBios_RawSMBiosTables).SMBiosData } }
$Firmware = @(if ($bytes) { Get-Optional { Read-Firmware $bytes } })
$FwBoard = @($Firmware | Where-Object { $_.Type -eq 2 })[0]
$FwCpu = @($Firmware | Where-Object { $_.Type -eq 4 })[0]
$FwSticks = @($Firmware | Where-Object { $_.Type -eq 17 -and $_.Data.Length -gt 0x1A -and [BitConverter]::ToUInt16($_.Data, 0x0C) -ne 0 })

# ================================================================ PART 1
Out-Line
Out-Line '################ PART 1: DO THE HARDWARE DETAILS AGREE? ################' 'Cyan'

Invoke-Check 'Processor name' @{
    Weight   = 0.7
    What     = 'The name from Windows, from the registry and from the BIOS. All should be the same.'
    Harmless = 'A few BIOS versions write the name in a different or shorter form.'
    ByHand   = 'Restart, press Del or F2, and read the processor name in the BIOS.'
} {
    $names = @($CpuKeys | ForEach-Object { "$($_.ProcessorNameString)".Trim() } | Sort-Object -Unique)
    Compare-Source ([ordered]@{
            'Windows'  = $Cpu.Name
            'Registry' = $names -join ' / '
            'BIOS'     = Get-FirmwareText $FwCpu 0x10
        })
}

Invoke-Check 'Processor chip ID' @{
    Weight   = 0.8
    What     = 'The ID built into the chip. All should match. A Ryzen 9 9950X is Family 26 Model 68.'
    Harmless = 'Very rare. An old BIOS may report a new processor wrongly.'
    ByHand   = 'Open the free tool CPU-Z and compare "Ext. Family" and "Ext. Model" (1A and 44 for a 9950X).'
} {
    $fromBios = $null
    if ($FwCpu) { $fromBios = Get-ChipId ([BitConverter]::ToUInt32($FwCpu.Data, 8)) }
    $fromId = $null
    if ("$($Cpu.ProcessorId)" -match '([0-9A-F]{8})$') { $fromId = Get-ChipId ([Convert]::ToUInt32($Matches[1], 16)) }
    Compare-Source ([ordered]@{
            'Windows'      = Get-ChipIdFromText $Cpu.Caption
            'Windows, raw' = $fromId
            'Registry'     = @($CpuKeys | ForEach-Object { Get-ChipIdFromText $_.Identifier } | Sort-Object -Unique) -join ' / '
            'BIOS'         = $fromBios
        })
}

Invoke-Check 'Processor name fits the chip' @{
    Weight   = 0.8
    What     = 'Whether the core count and chip ID belong to the processor in the name.'
    Harmless = 'Someone may have switched cores off in the BIOS. Loading BIOS defaults brings them back.'
    ByHand   = 'Task Manager > Performance > CPU shows the cores. A 9950X has 16 cores and 32 logical processors.'
} {
    if (-not $Cpu) { return }
    $lines = @("Name                : $("$($Cpu.Name)".Trim())", "Cores / threads     : $($Cpu.NumberOfCores) / $($Cpu.NumberOfLogicalProcessors)", "Chip ID             : $($Cpu.Caption)")
    $ok = $null
    if ($Cpu.Name -match '(\d+)-Core') {
        $lines += "Name promises       : $($Matches[1]) cores"
        # A virtual machine gets only some of the cores, so there is nothing to judge
        if (-not $IsVirtual) { $ok = [int]$Matches[1] -eq [int]$Cpu.NumberOfCores }
    }
    if ($Cpu.Name -match '9950X') {
        $lines += 'A real 9950X has    : 16 / 32, Family 26 Model 68'
        $ok = $Cpu.NumberOfCores -eq 16 -and $Cpu.NumberOfLogicalProcessors -eq 32 -and $Cpu.Caption -match 'Family 26 Model 68'
    }
    @{ Ok = $ok; Evidence = $lines }
}

Invoke-Check 'Processor thread count' @{
    Weight   = 0.6
    What     = 'The number of threads from three places. All should be the same.'
    Harmless = 'Windows can be told to use fewer processors in its boot settings (msconfig).'
    ByHand   = 'Compare with "Logical processors" in Task Manager > Performance > CPU.'
} {
    $registry = if ($CpuKeys.Count) { $CpuKeys.Count }
    Compare-Source ([ordered]@{
            'Windows'         = $Cpu.NumberOfLogicalProcessors
            'Registry'        = $registry
            'Running Windows' = [Environment]::ProcessorCount
        })
}

Invoke-Check 'Motherboard name' @{
    Weight   = 0.7
    What     = 'The board name from Windows, from the registry and from the BIOS. All should be the same.'
    Harmless = 'None that is common. These normally come from the same place.'
    ByHand   = 'Read the name on the BIOS screen, and the name printed on the board itself.'
} {
    Compare-Source ([ordered]@{
            'Windows'  = $Board.Product
            'Registry' = Get-RegistryValue "$HardwareKey\BIOS" 'BaseBoardProduct'
            'BIOS'     = Get-FirmwareText $FwBoard 5
        })
}

Invoke-Check 'Motherboard maker, from the parts on the board' @{
    Weight   = 0.5
    What     = 'Chips on the board carry the maker''s own ID. Most should belong to the maker in the name.'
    Harmless = 'Expansion cards from another brand also carry IDs, and some chips keep a generic one.'
    ByHand   = 'Look for the maker''s logo on the board and on the BIOS screen.'
} {
    $makers = @{ '1043' = 'ASUS'; '1458' = 'Gigabyte'; '1462' = 'Micro-Star (MSI)'; '1849' = 'ASRock' }
    $claimed = switch -Regex ("$($Board.Manufacturer)") {
        'ASUS' { '1043' } 'Gigabyte' { '1458' } 'Micro-Star|MSI' { '1462' } 'ASRock' { '1849' }
    }
    if (-not $claimed) { return }
    $counts = @{}
    foreach ($d in $Devices) {
        # Graphics cards are left out, because they carry the card maker's ID
        if ($d.DeviceID -match '^PCI\\VEN_(?!1002|10DE)\w{4}&DEV_\w{4}&SUBSYS_\w{4}(\w{4})' -and $makers[$Matches[1]]) {
            $counts[$Matches[1]] = 1 + [int]$counts[$Matches[1]]
        }
    }
    if (-not $counts.Count) { return }
    $top = @($counts.GetEnumerator() | Sort-Object Value -Descending)[0].Key
    $lines = @("Board says          : $($Board.Manufacturer)")
    foreach ($k in $counts.Keys) { $lines += "$($counts[$k]) chip(s) with the ID of $($makers[$k])" }
    @{ Ok = ($counts[$claimed] -eq $counts[$top]); Evidence = $lines }
}

Invoke-Check 'Chipset: X870E or X870' @{
    Weight   = 0.5
    What     = 'X870E boards have two chipset chips and X870 boards have one. This counts the real chips.'
    Harmless = 'A chip can be missing from the list if its driver failed.'
    ByHand   = 'Look up the exact board name on asus.com. The page names the chipset.'
} {
    $expected = 0
    if ($Board.Product -match 'X[68]70E') { $expected = 2 }
    elseif ($Board.Product -match 'X870|B[68]50') { $expected = 1 }
    $found = @($Devices | Where-Object { $_.DeviceID -match 'VEN_1022&DEV_43F4' }).Count
    if (-not $expected -or -not $found) { return }
    @{ Ok = ($found -eq $expected); Evidence = @("Board name          : $($Board.Product)", "Chips expected      : $expected", "Chips found         : $found") }
}

Invoke-Check 'RAM part numbers' @{
    Weight   = 0.6
    What     = 'The part numbers from Windows and from the BIOS. Both lists should be the same.'
    Harmless = 'None that is common.'
    ByHand   = 'Open the free tool CPU-Z, tab SPD. It reads the sticks directly. Or read the sticker on a stick.'
} {
    Compare-Source ([ordered]@{
            'Windows' = @($Sticks | ForEach-Object { "$($_.PartNumber)".Trim() } | Sort-Object) -join ', '
            'BIOS'    = @($FwSticks | ForEach-Object { Get-FirmwareText $_ 0x1A } | Sort-Object) -join ', '
        })
}

Invoke-Check 'RAM amount' @{
    Weight   = 0.7
    What     = 'The size of the sticks against the memory Windows can really use. A small gap is normal.'
    Harmless = 'The graphics inside the processor can reserve some memory (set in the BIOS).'
    ByHand   = 'Task Manager > Performance > Memory shows the real total.'
} {
    $listed = ($Sticks | Measure-Object Capacity -Sum).Sum / 1GB
    $usable = $Computer.TotalPhysicalMemory / 1GB
    if (-not $listed -or -not $usable) { return }
    @{ Ok = ($usable -ge $listed * 0.8 -and $usable -le $listed * 1.01)
        Evidence = @(('Sticks add up to    : {0:N1} GB' -f $listed), ('Windows can use     : {0:N1} GB' -f $usable)) }
}

$chips = @{ 'C8' = '7900 XTX'; 'CC' = '7900 XT'; 'CE' = '7900 GRE'; 'CF' = '7900M' }
$chipMemory = @{ 'C8' = 24; 'CC' = 20; 'CE' = 16; 'CF' = 16 }
foreach ($gpu in $Gpus) {
    Invoke-Check "Graphics: $($gpu.Name)" @{
        Weight   = 0.8
        What     = 'Whether the name and memory size fit the ID that the card itself reports.'
        Harmless = 'Without the AMD driver, Windows shows a generic name such as "Microsoft Basic Display Adapter".'
        ByHand   = 'Open the free tool GPU-Z. It marks known fake cards as [FAKE] and shows the real chip.'
    } {
        $lines = @("Device ID           : $($gpu.PNPDeviceID)")
        if ($gpu.PNPDeviceID -notmatch 'VEN_1002&DEV_744C&SUBSYS_\w{4}(\w{4})&REV_(\w{2})' -or -not $chips[$Matches[2]]) {
            $lines += 'This is not an RX 7900 card, so there is no reference to compare it with.'
            if ($gpu.Name -match '7900') { return @{ Ok = $false; Evidence = $lines + 'But the name says 7900.' } }
            return @{ Ok = $null; Evidence = $lines }
        }
        $rev = $Matches[2]
        $lines += "The ID means        : RX $($chips[$rev]), $($chipMemory[$rev]) GB"
        $ok = $gpu.Name -match "$($chips[$rev])$" -or $gpu.Name -match 'Basic|Standard'
        $driver = Get-RegistryValue "$Hklm\Enum\$($gpu.PNPDeviceID)" 'Driver'
        $size = if ($driver) { Get-RegistryValue "$Hklm\Control\Class\$driver" 'HardwareInformation.qwMemorySize' }
        if ($size -is [byte[]]) { $size = [BitConverter]::ToUInt64($size, 0) }
        if ($size) {
            $gb = [math]::Round($size / 1GB)
            $lines += "Memory reported     : $gb GB"
            if ($gb -ne $chipMemory[$rev]) { $ok = $false }
        }
        @{ Ok = $ok; Evidence = $lines }
    }
}

Invoke-Check 'Graphics and storage drivers are genuine' @{
    Weight   = 0.4
    What     = 'A changed driver can show a false name. Real ones have a valid digital signature.'
    Harmless = 'Modified gaming drivers exist and are not always made to deceive.'
    ByHand   = 'Device Manager > right-click the device > Properties > Driver > Digital Signer.'
} {
    $list = @(Get-Hardware 'Win32_PnPSignedDriver' | Where-Object { $_.DeviceClass -in 'DISPLAY', 'SCSIADAPTER' })
    if (-not $list.Count) { return }
    @{ Ok = -not @($list | Where-Object { $_.IsSigned -eq $false }).Count
        Evidence = @($list | ForEach-Object { "$($_.DeviceName): signed = $($_.IsSigned), signer = $($_.Signer)" }) }
}

# ---------------------------------------------------------------- SSD

$nvmeDrives = @($Drives | Where-Object { $_.PNPDeviceID -match 'NVME' })
if (-not $nvmeDrives.Count) {
    Invoke-Check 'SSD checks' @{ Weight = 0; What = 'These checks need an NVMe drive.' } { }
}
foreach ($drive in $nvmeDrives) {
    $n = [int]$drive.Index
    $identity = Get-Optional { [HwQuery]::Identify($n) }
    $smart = Get-Optional { [HwQuery]::Smart($n) }
    $ownName = if ($identity) { [Text.Encoding]::ASCII.GetString($identity, 24, 40).Trim() }
    $parent = Get-Optional { (Get-PnpDeviceProperty -InstanceId $drive.PNPDeviceID -KeyName 'DEVPKEY_Device_Parent').Data }

    Invoke-Check "SSD $n name" @{
        Weight   = 0.6
        What     = 'The name stored in the drive against the names Windows shows. All should be the same.'
        Harmless = 'Windows sometimes cuts a long name short.'
        ByHand   = 'Read the label on the drive (it may be under a metal cover) or the drive list in the BIOS.'
    } {
        $physical = Get-Optional { @(Get-PhysicalDisk | Where-Object { "$($_.DeviceId)" -eq "$n" })[0].FriendlyName }
        Compare-Source ([ordered]@{ 'Drive itself' = $ownName; 'Windows' = $drive.Model; 'Windows storage' = $physical })
    }

    Invoke-Check "SSD $n maker and model, from its hardware ID" @{
        Weight   = 0.6
        What     = 'The drive''s controller has its own ID. It should fit the brand and model in the name.'
        Harmless = 'A new model or revision can have an ID that this script does not know.'
        ByHand   = 'Search the web for the ID shown above, for example "VEN_C0A9 DEV_560A".'
    } {
        if ("$parent" -notmatch 'VEN_(\w{4})&DEV_(\w{4})') { return }
        $ven = $Matches[1]; $dev = $Matches[2]
        $name = if ($ownName) { $ownName } else { "$($drive.Model)" }
        $lines = @("Name                : $name", "Hardware ID         : VEN_$ven DEV_$dev")
        $brands = switch -Regex ($name) { '^CT\d|Crucial' { 'C0A9', '1344' } 'Samsung' { '144D' } 'KINGSTON' { '2646' } }
        if (-not $brands) { return @{ Ok = $null; Evidence = $lines + 'No reference for this brand.' } }
        $ok = $ven -in $brands
        $models = @{ '560A' = 'P510'; '5426' = 'P310'; '5427' = 'P310'; '5429' = 'P310'; '5415' = 'T500'; '5419' = 'T700'; '542B' = 'T705'; '5428' = 'T710' }
        if ($ven -eq 'C0A9' -and $models[$dev]) {
            $lines += "The ID means        : Crucial $($models[$dev])"
            if ($name -notmatch $models[$dev]) { $ok = $false }
        }
        @{ Ok = $ok; Evidence = $lines }
    }

    Invoke-Check "SSD $n size" @{
        Weight   = 0.6
        What     = 'The size stored in the drive against the size Windows shows.'
        Harmless = 'None that is common.'
        ByHand   = 'Disk Management shows the size. "2 TB" appears there as about 1863 GB.'
    } {
        if (-not $identity) { return }
        $own = [BitConverter]::ToUInt64($identity, 280)
        if (-not $own -or -not $drive.Size) { return }
        @{ Ok = ([math]::Abs($own - $drive.Size) -lt $own * 0.05)
            Evidence = @(('Drive itself        : {0:N0} GB' -f ($own / 1e9)), ('Windows             : {0:N0} GB' -f ($drive.Size / 1e9))) }
    }

    Invoke-Check "SSD $n usage counter was not reset" @{
        Weight   = 0.7
        What     = 'A drive cannot hold more data than was ever written to it. If it does, the counter was reset.'
        Harmless = 'Compressed files can take less space than shown. A small gap means nothing.'
        ByHand   = 'Compare "Total Host Writes" in CrystalDiskInfo with the used space in File Explorer.'
    } {
        if (-not $smart) { return }
        $written = [BitConverter]::ToUInt64($smart, 48) * 512000 / 1e9
        $used = 0
        foreach ($p in @(Get-Partition -DiskNumber $n | Where-Object { "$($_.DriveLetter)" -match '[A-Z]' })) {
            $v = Get-Volume -DriveLetter $p.DriveLetter
            $used += $v.Size - $v.SizeRemaining
            # These files reserve space without writing it
            foreach ($f in @(Get-ChildItem "$($p.DriveLetter):\" -Force -Filter '*.sys' -ErrorAction SilentlyContinue)) { $used -= $f.Length }
        }
        $used = $used / 1e9
        if ($used -le 1) { return @{ Ok = $null; Evidence = @('There is almost no data on this drive, so there is nothing to compare.') } }
        $allZero = -not $written -and -not [BitConverter]::ToUInt64($smart, 112)
        @{ Ok = ($written -ge $used * 0.7 - 10 -and -not $allZero)
            Evidence = @(('Total ever written  : {0:N0} GB' -f $written), ('Data on it now      : {0:N0} GB' -f $used)) }
    }

    Invoke-Check "SSD $n hours" @{
        Weight = 0
        What   = 'Hours on, against how long Windows has been running. Many drives do not count idle time, so this is not scored.'
    } {
        if (-not $smart) { return }
        $up = if ($Os.LastBootUpTime) { ((Get-Date) - $Os.LastBootUpTime).TotalHours }
        @{ Ok = $null; Evidence = @(
                "Hours on            : $([BitConverter]::ToUInt64($smart, 128))", "Times powered on    : $([BitConverter]::ToUInt64($smart, 112))",
                ('Running since boot  : {0:N1} hours' -f $up), ('Windows installed   : {0:yyyy-MM-dd HH:mm}' -f $Os.InstallDate)) }
    }
}

# ================================================================ PART 2
Out-Line
Out-Line '################ PART 2: CAN WINDOWS ITSELF BE TRUSTED? ################' 'Cyan'

Invoke-Check 'Real PC, not a virtual one' @{
    Weight   = 0.9
    What     = 'A virtual machine can show any hardware names it likes.'
    Harmless = 'You are testing this script in a virtual machine.'
    ByHand   = 'Task Manager > Performance > CPU must not say "Virtual machine: Yes".'
} {
    if (-not $Computer) { return }
    @{ Ok = -not $IsVirtual; Evidence = @("System              : $($Computer.Manufacturer) $($Computer.Model)") }
}

Invoke-Check 'Driver signature checking is on' @{
    Weight   = 0.5
    What     = 'In test mode, Windows accepts home-made drivers, and those can fake hardware details.'
    Harmless = 'Driver developers and some game-cheat or tuning tools switch this on.'
    ByHand   = 'Run: bcdedit    There should be no line "testsigning Yes" or "nointegritychecks Yes".'
} {
    $options = Get-RegistryValue "$Hklm\Control" 'SystemStartOptions'
    $kernel = Get-Optional { [HwQuery]::CodeIntegrity() }
    if ($null -eq $options -and $null -eq $kernel) { return }
    $lines = @("Windows start options: $options")
    $ok = "$options" -notmatch 'TESTSIGNING|DISABLE_INTEGRITY_CHECKS|NOINTEGRITYCHECKS'
    if ($null -ne $kernel) {
        $checking = [bool]($kernel -band 1); $test = [bool]($kernel -band 2)
        $lines += "Kernel says          : checking = $checking, test mode = $test"
        if (-not $checking -or $test) { $ok = $false }
    }
    @{ Ok = $ok; Evidence = $lines }
}

Invoke-Check 'Secure Boot' @{
    Weight   = 0.05
    What     = 'Stops changed Windows start files from loading. Off is common on home-built PCs, so it counts very little.'
    Harmless = 'Many builders never switch it on.'
    ByHand   = 'Press Win+R, type msinfo32, and read "Secure Boot State".'
} {
    $on = Confirm-SecureBootUEFI
    @{ Ok = [bool]$on; Evidence = @("Secure Boot on      : $on") }
}

Invoke-Check 'Windows system files are original' @{
    Weight   = 0.8
    What     = 'The files that report hardware must carry a valid Microsoft signature.'
    Harmless = 'A damaged Windows installation.'
    ByHand   = 'Run: sfc /scannow    It compares the system files with the originals and repairs them.'
} {
    $bad = @(); $good = 0; $unclear = @()
    foreach ($file in 'ntoskrnl.exe', 'ci.dll', 'ntdll.dll', 'kernel32.dll', 'wbem\WmiPrvSE.exe', 'wbem\cimwin32.dll',
        'WindowsPowerShell\v1.0\powershell.exe', 'drivers\stornvme.sys', 'drivers\storport.sys', 'drivers\disk.sys',
        'drivers\pci.sys', 'drivers\mssmbios.sys') {
        $sig = Get-Optional { Get-AuthenticodeSignature "$env:windir\System32\$file" }
        if (-not $sig) { continue }
        $status = "$($sig.Status)"
        if ($status -eq 'Valid' -and $sig.SignerCertificate.Subject -match 'Microsoft') { $good++ }
        elseif ($status -in 'Valid', 'NotSigned', 'HashMismatch') { $bad += "NOT ORIGINAL: $file ($status)" }
        else { $unclear += "Unclear, not counted: $file ($status)" }
    }
    if (-not $good -and -not $bad.Count) { return }
    @{ Ok = -not $bad.Count; Evidence = @("$good file(s) carry a valid Microsoft signature") + $bad + $unclear }
}

Invoke-Check 'Windows hardware database is original' @{
    Weight   = 0.9
    What     = 'The Windows database behind names and serial numbers can be replaced with fixed, false answers.'
    Harmless = 'None that is common.'
    ByHand   = 'Compare with the BIOS screen, which does not use Windows.'
} {
    $lines = @(); $ok = $true
    foreach ($class in 'Win32_Processor', 'Win32_BaseBoard', 'Win32_PhysicalMemory', 'Win32_VideoController', 'Win32_DiskDrive') {
        $c = Get-Optional { Get-CimClass -ClassName $class }
        if (-not $c) { continue }
        $provider = "$(@($c.CimClassQualifiers | Where-Object { $_.Name -eq 'provider' })[0].Value)"
        $lines += ('{0,-22}: answered by {1}' -f $class, $(if ($provider) { $provider } else { 'NOTHING (fixed data)' }))
        if ($provider -ne 'CIMWin32') { $ok = $false }
    }
    if (-not $lines.Count) { return }
    @{ Ok = $ok; Evidence = $lines + 'Each should be answered by CIMWin32.' }
}

Invoke-Check 'PowerShell commands are original' @{
    Weight   = 0.8
    What     = 'The commands used by these scripts can be replaced by fakes with the same name.'
    Harmless = 'None that is common.'
    ByHand   = 'Run: Get-Command Get-CimInstance    It should say Cmdlet and CimCmdlets.'
} {
    $expected = [ordered]@{
        'Get-CimInstance' = 'CimCmdlets'; 'Get-ItemProperty' = 'Microsoft.PowerShell.Management'
        'Get-AuthenticodeSignature' = 'Microsoft.PowerShell.Security'; 'Get-PhysicalDisk' = 'Storage'
    }
    $lines = @(); $ok = $true
    foreach ($name in $expected.Keys) {
        $c = Get-Optional { Get-Command $name }
        if (-not $c) { continue }
        $lines += ('{0,-26}: {1} from {2}' -f $name, $c.CommandType, $(if ($c.Source) { $c.Source } else { 'UNKNOWN' }))
        if ($c.Source -ne $expected[$name]) { $ok = $false }
    }
    if (-not $lines.Count) { return }
    @{ Ok = $ok; Evidence = $lines }
}

$DriverList = New-Object System.Collections.Generic.List[string]
Invoke-Check 'Running drivers are signed' @{
    Weight   = 0.35
    What     = 'A driver without a signature has deep access to Windows and could hide or change things.'
    Harmless = 'Some old or small hardware tools ship unsigned drivers.'
    ByHand   = 'Search the web for the file name. A known tool or device is usually harmless.'
} {
    $bad = @(); $count = 0
    foreach ($d in @(Get-Hardware 'Win32_SystemDriver' | Where-Object { $_.State -eq 'Running' -and $_.PathName })) {
        $path = "$($d.PathName)" -replace '^\\\?\?\\', '' -replace '^\\?SystemRoot', $env:windir -replace '^\\?System32', "$env:windir\System32"
        # One unreadable driver must not stop the check, and is not worth a line in the report
        try {
            $sig = Get-AuthenticodeSignature $path
            $company = "$((Get-Item $path).VersionInfo.CompanyName)".Trim()
        }
        catch { continue }
        $count++
        if ("$($sig.Status)" -in 'NotSigned', 'HashMismatch') { $bad += "NOT SIGNED: $($d.Name), $path, company: $company" }
        if ($company -notmatch 'Microsoft') { $DriverList.Add("$($d.Name): $company ($($sig.Status))") }
    }
    if (-not $count) { return }
    @{ Ok = -not $bad.Count; Evidence = @("$count running drivers checked, $($bad.Count) without a valid signature") + $bad }
}

Invoke-Check 'No programs hooked into Windows tools' @{
    Weight   = 0.3
    What     = 'Windows has settings that swap one program for another or load extra code into every program.'
    Harmless = 'Process Explorer can replace Task Manager this way on purpose.'
    ByHand   = 'Search the web for the program named above.'
} {
    $lines = @(); $nt = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    foreach ($exe in 'powershell.exe', 'cmd.exe', 'WmiPrvSE.exe', 'Taskmgr.exe', 'msinfo32.exe', 'regedit.exe', 'dxdiag.exe') {
        $key = "$nt\Image File Execution Options\$exe"
        if (Test-Path $key) {
            $debugger = Get-RegistryValue $key 'Debugger'
            if ($debugger) { $lines += "$exe is replaced by $debugger" }
        }
    }
    $windows = Get-ItemProperty "$nt\Windows"
    if ($windows.AppInit_DLLs -and $windows.LoadAppInit_DLLs -eq 1) { $lines += "Loaded into every program: $($windows.AppInit_DLLs)" }
    if ($lines.Count) { @{ Ok = $false; Evidence = $lines } } else { @{ Ok = $true; Evidence = @('None found.') } }
}

# ================================================================ PART 3
Out-Line
Out-Line '################ PART 3: TRACES OF EDITING TOOLS ################' 'Cyan'

$Apps = @(foreach ($root in 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node', 'HKCU:\SOFTWARE') {
        Get-Optional { Get-ItemProperty "$root\Microsoft\Windows\CurrentVersion\Uninstall\*" } | ForEach-Object { $_.DisplayName }
    }) | Where-Object { $_ } | Sort-Object -Unique

Invoke-Check 'Tools that change hardware details' @{
    Weight   = 0.6
    What     = 'Looks for known tools in installed apps, in recently run programs, and in common folders.'
    Harmless = 'Builders use graphics BIOS tools for real updates. A file with a similar name can also match.'
    ByHand   = 'Search the web for the file name shown above, and ask the seller what it was used for.'
} {
    $serious = 'amidewin|dmiedit|rweverything|^rw\.exe|spoofer|volumeid|mptool'
    $flash = 'amdvbflash|atiwinflash|atiflash|nvflash'
    $places = 0; $hits = @()

    if ($Apps) { $places++; foreach ($a in $Apps) { if ($a -match "$serious|$flash") { $hits += "Installed app: $a" } } }

    # Windows keeps a small file for each program that was run recently
    $ran = Get-Optional { Get-ChildItem "$env:windir\Prefetch" -Filter '*.pf' }
    if ($ran) { $places++; foreach ($f in $ran) { if ($f.Name -match "$serious|$flash") { $hits += "Was run: $($f.Name), last on $($f.LastWriteTime)" } } }

    $shallow = 'C:\', $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:TEMP
    $deep = 'C:\Users\*\Downloads', 'C:\Users\*\Desktop', 'C:\Users\*\Documents'
    foreach ($folder in $shallow + $deep) {
        if (-not $folder) { continue }
        $depth = if ($folder -in $deep) { 2 } elseif ($folder -eq 'C:\') { 0 } else { 1 }
        $files = Get-Optional { Get-ChildItem $folder -Depth $depth -Force -ErrorAction SilentlyContinue }
        if (-not $files) { continue }
        $places++
        foreach ($f in $files) { if ($f.Name -match "$serious|$flash") { $hits += "File: $($f.FullName)" } }
    }
    if (-not $places) { return }
    if (-not $hits.Count) { return @{ Ok = $true; Evidence = @("None found in $places places.") } }
    $weight = if (@($hits | Where-Object { $_ -notmatch $flash }).Count) { 0.6 } else { 0.25 }
    @{ Ok = $false; Evidence = @($hits | Select-Object -Unique -First 25); Weight = $weight }
}

Invoke-Check 'Virus protection' @{
    Weight   = 0.1
    What     = 'Protection that is off, or told to ignore folders, can hide a tool.'
    Harmless = 'Another antivirus is installed, or a game folder was excluded for speed.'
    ByHand   = 'Windows Security > Virus & threat protection > Manage settings > Exclusions.'
} {
    $s = Get-MpComputerStatus
    if (-not $s) { return }
    $p = Get-Optional { Get-MpPreference }
    $ignored = @(@($p.ExclusionPath) + @($p.ExclusionProcess) + @($p.ExclusionExtension) | Where-Object { $_ })
    $lines = @("Protection on       : $($s.RealTimeProtectionEnabled)", "Ignored items       : $($ignored.Count)") + $ignored
    @{ Ok = ([bool]$s.RealTimeProtectionEnabled -and -not $ignored.Count); Evidence = $lines }
}

Invoke-Check 'Threats Windows already found' @{
    Weight = 0
    What   = 'Names from the antivirus history. Not scored, because most have nothing to do with hardware. Names with KMS are Windows activation tools.'
} {
    $threats = @(Get-MpThreat | ForEach-Object { $_.ThreatName } | Sort-Object -Unique)
    @{ Ok = $null; Evidence = @(if ($threats.Count) { $threats } else { 'None.' }) }
}

Invoke-Check 'Event log was not cleared' @{
    Weight   = 0.08
    What     = 'Clearing the log removes old errors and traces.'
    Harmless = 'Setup tools and "cleaner" programs often clear it. This is weak evidence.'
    ByHand   = 'Event Viewer > Windows Logs > System. Look at the date of the oldest entry.'
} {
    $first = Get-WinEvent -LogName System -Oldest -MaxEvents 1
    $lines = @(('Log starts          : {0:yyyy-MM-dd HH:mm}' -f $first.TimeCreated), ('Windows installed   : {0:yyyy-MM-dd HH:mm}' -f $Installed))
    $cleared = @()
    try { $cleared = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Eventlog'; Id = 104 }) }
    catch { if ($_.FullyQualifiedErrorId -notmatch 'NoMatchingEventsFound') { throw } }
    # Windows setup clears the log itself before the installation is finished
    if ($Installed) { $cleared = @($cleared | Where-Object { $_.TimeCreated -gt $Installed }) }
    foreach ($e in $cleared) { $lines += ('Cleared on          : {0:yyyy-MM-dd HH:mm}' -f $e.TimeCreated) }
    if (-not $cleared.Count) { $lines += 'Not cleared since Windows was installed.' }
    @{ Ok = -not $cleared.Count; Evidence = $lines }
}

# ================================================================ PART 4
Out-Line
Out-Line '################ PART 4: LISTS TO READ YOURSELF (not scored) ################' 'Cyan'

function Out-List([string]$Title, $Items) {
    $all = @($Items | Where-Object { $_ })
    Out-Line
    Out-Line "$Title ($($all.Count))" 'White'
    if (-not $all.Count) { Out-Line '    (none, or not available)' }
    foreach ($i in $all) { Out-Line "    $i" }
}

Out-List 'Drivers not made by Microsoft' ($DriverList | Sort-Object)
Out-List 'Programs that start with Windows' @(Get-Hardware 'Win32_StartupCommand' | ForEach-Object { "$($_.Name): $($_.Command)" })
Out-List 'Scheduled tasks not made by Microsoft' @(Get-Optional { Get-ScheduledTask | Where-Object { $_.TaskPath -notlike '\Microsoft\*' } | ForEach-Object { "$($_.TaskPath)$($_.TaskName)" } })
Out-List 'Installed programs' $Apps

# ================================================================ RESULT

$flags = @($Results | Where-Object { $_.Status -eq 'FLAG' } | Sort-Object Weight -Descending)
$passed = @($Results | Where-Object { $_.Status -eq 'PASS' }).Count
$skipped = @($Results | Where-Object { $_.Status -eq 'SKIP' })
$scored = $passed + $flags.Count

# Each flag removes part of the remaining trust. It starts at 2%, because no check can prove 0.
$trust = 0.98
foreach ($f in $flags) { $trust *= 1 - $f.Weight }
$chance = [math]::Min(99, [math]::Round((1 - $trust) * 100))
$level = if ($chance -lt 15) { 'LOW' } elseif ($chance -lt 50) { 'MEDIUM' } else { 'HIGH' }
$enough = $scored -ge 12

Out-Line
Out-Line '==================== RESULT ====================' 'White'
Out-Line "Checks passed: $passed   flagged: $($flags.Count)   skipped: $($skipped.Count)"
foreach ($f in $flags) {
    Out-Line ('  [FLAG] {0} (weight {1:N0}%)' -f $f.Name, ($f.Weight * 100)) 'Red'
    Out-Line "         Check by hand: $($f.ByHand)" 'Yellow'
}
if ($skipped.Count) { Out-Line "  Skipped: $(@($skipped | ForEach-Object { $_.Name }) -join '; ')" 'Yellow' }
Out-Line
if ($enough) {
    Out-Line "ESTIMATED CHANCE OF TAMPERING: about $chance% ($level)" $(@{ LOW = 'Green'; MEDIUM = 'Yellow'; HIGH = 'Red' }[$level])
}
else {
    Out-Line "NOT ENOUGH DATA: only $scored check(s) worked, so a percentage would mean nothing." 'Yellow'
    if ($flags.Count) { Out-Line 'Look at the flags above one by one.' 'Yellow' }
}
Out-Line
Out-Line 'The percentage is a rough score made from the flags above. It is not proof in either direction.'
Out-Line 'Check every flag by hand before you talk to the seller. One weak flag alone means little.'
Out-Line 'The BIOS screen (restart, press Del or F2) is the best second opinion. It does not use Windows.'
Out-Line

$fileName = 'pc-tamper-report-{0:yyyyMMdd-HHmmss}.txt' -f (Get-Date)
$saved = $null
foreach ($folder in [Environment]::GetFolderPath('Desktop'), $PSScriptRoot, $env:TEMP) {
    if (-not $folder) { continue }
    $path = Join-Path $folder $fileName
    try { $Report | Set-Content -Path $path -Encoding UTF8; $saved = $path; break } catch { continue }
}
if ($saved) { Write-Host "Report saved to $saved" -ForegroundColor Green }
else { Write-Host 'The report could not be saved. Take a photo of the screen.' -ForegroundColor Yellow }
