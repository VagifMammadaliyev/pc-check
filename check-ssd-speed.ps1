<#
  check-ssd-speed.ps1 - measures the real read and write speed of the SSD with very little writing.

  Run it from "Terminal (Admin)":
      powershell -NoProfile -ExecutionPolicy Bypass -File .\check-ssd-speed.ps1

  It writes 4 GB of temporary files once, reads them back for a few seconds, and deletes them.
  4 GB is about 0.0003% of what a 2 TB Crucial P510 is rated for. Reading causes no wear.

  To test another drive, give a folder on it:
      powershell -NoProfile -ExecutionPolicy Bypass -File .\check-ssd-speed.ps1 -Folder D:\
#>
param(
    [string]$Folder = $env:TEMP,
    [int]$SizeGB = 4
)

$ErrorActionPreference = 'Stop'
# Some Windows commands ignore that setting and print red errors. This makes them follow it too.
$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$SizeGB = [math]::Max(1, [math]::Min(16, $SizeGB))

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Host 'Windows only allows simple scripts on this PC, so the speed test cannot run here.'
    Write-Host 'Use the free tool CrystalDiskMark instead.'
    exit
}

[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture

# Anything unexpected goes to the saved report, not to the screen, and the script carries on.
trap { Add-Detail $_; continue }

# ---------------------------------------------------------------- helpers

$Report = New-Object System.Collections.Generic.List[string]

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

$Checks = [ordered]@{}
foreach ($name in 'Read speed', 'Write speed', 'Data') {
    $Checks[$name] = @{ Result = 'UNKNOWN'; Found = 'could not be tested'; Note = '' }
}
function Set-Check([string]$Name, [string]$Result, [string]$Found, [string]$Note = '') {
    $Checks[$Name] = @{ Result = $Result; Found = $Found; Note = $Note }
}

# ---------------------------------------------------------------- speed test

# Several files are used at the same time, because fast SSDs only reach full speed that way.
# The Windows file cache is bypassed, so the numbers come from the drive and not from the RAM.
$SpeedSource = @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class DiskSpeed
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle file, IntPtr buffer, int size, out int done, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(SafeFileHandle file, IntPtr buffer, int size, out int done, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(SafeFileHandle file, long position, IntPtr newPosition, int from);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetEndOfFile(SafeFileHandle file);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool FlushFileBuffers(SafeFileHandle file);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr VirtualAlloc(IntPtr at, UIntPtr size, uint type, uint protection);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool VirtualFree(IntPtr at, UIntPtr size, uint type);

    const int Block = 1 << 20;
    const int Files = 8;
    const uint NoCache = 0x20000000;

    public static long WrongBlocks;

    static void Need(bool ok) { if (!ok) throw new Win32Exception(Marshal.GetLastWin32Error()); }
    static string Name(string folder, int i) { return Path.Combine(folder, "part" + i + ".tmp"); }

    // Returns megabytes per second. Writing goes through the files once. Reading repeats for the given time.
    static double Run(string folder, bool write, int blocksPerFile, double seconds)
    {
        Exception problem = null;
        long total = 0;
        Stopwatch clock = new Stopwatch();
        ManualResetEvent go = new ManualResetEvent(false);
        CountdownEvent ready = new CountdownEvent(Files);
        Thread[] threads = new Thread[Files];
        for (int t = 0; t < Files; t++)
        {
            int file = t;
            threads[t] = new Thread(delegate()
            {
                IntPtr buffer = IntPtr.Zero;
                bool signalled = false;
                try
                {
                    buffer = VirtualAlloc(IntPtr.Zero, new UIntPtr(Block), 0x3000, 4);
                    Need(buffer != IntPtr.Zero);
                    using (SafeFileHandle h = CreateFile(Name(folder, file), write ? 0x40000000u : 0x80000000u, 1, IntPtr.Zero, write ? 2u : 3u, NoCache, IntPtr.Zero))
                    {
                        Need(!h.IsInvalid);
                        if (write)
                        {
                            byte[] noise = new byte[Block];
                            new Random(file + 1).NextBytes(noise);   // random data, so the drive cannot compress it
                            Marshal.Copy(noise, 0, buffer, Block);
                            Need(SetFilePointerEx(h, (long)blocksPerFile * Block, IntPtr.Zero, 0));
                            Need(SetEndOfFile(h));
                            Need(SetFilePointerEx(h, 0, IntPtr.Zero, 0));
                        }
                        signalled = true; ready.Signal(); go.WaitOne();
                        for (int pass = 0; problem == null && (pass == 0 || (!write && clock.Elapsed.TotalSeconds < seconds)); pass++)
                        {
                            Need(SetFilePointerEx(h, 0, IntPtr.Zero, 0));
                            for (int b = 0; b < blocksPerFile && problem == null; b++)
                            {
                                if (pass > 0 && clock.Elapsed.TotalSeconds >= seconds) break;
                                long mark = ((long)(file + 1) << 32) + b + 1;
                                int done;
                                if (write)
                                {
                                    Marshal.WriteInt64(buffer, 0, mark); Marshal.WriteInt64(buffer, Block - 8, mark);
                                    Need(WriteFile(h, buffer, Block, out done, IntPtr.Zero));
                                }
                                else
                                {
                                    Need(ReadFile(h, buffer, Block, out done, IntPtr.Zero));
                                    if (Marshal.ReadInt64(buffer, 0) != mark || Marshal.ReadInt64(buffer, Block - 8) != mark) Interlocked.Increment(ref WrongBlocks);
                                }
                                if (done != Block) throw new IOException("The drive stopped in the middle of a block.");
                                Interlocked.Add(ref total, Block);
                            }
                        }
                        if (write) Need(FlushFileBuffers(h));
                    }
                }
                catch (Exception x) { problem = x; }
                finally
                {
                    if (!signalled) ready.Signal();
                    if (buffer != IntPtr.Zero) VirtualFree(buffer, UIntPtr.Zero, 0x8000);
                }
            });
            threads[t].IsBackground = true;
            threads[t].Start();
        }
        ready.Wait();
        clock.Start();
        go.Set();
        foreach (Thread t in threads) t.Join();
        double time = clock.Elapsed.TotalSeconds;
        if (problem != null) throw problem;
        return total / time / 1e6;
    }

    public static double Write(string folder, int sizeGB) { return Run(folder, true, sizeGB * 1024 / Files, 0); }
    public static double Read(string folder, int sizeGB, double seconds) { WrongBlocks = 0; return Run(folder, false, sizeGB * 1024 / Files, seconds); }
}
'@

# ---------------------------------------------------------------- start

Out-Line 'SSD SPEED TEST' 'White'
Out-Line ('Created {0:yyyy-MM-dd HH:mm} on {1}' -f (Get-Date), $env:COMPUTERNAME)

$root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Folder))
$letter = $root.Substring(0, 1)
$space = Get-Optional { New-Object IO.DriveInfo $letter }
$drive = Get-Optional { @(Get-Partition -DriveLetter $letter | Get-Disk)[0].FriendlyName }
if (-not $drive) { $drive = Get-Optional { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\disk\Enum').'0' } }
$locked = Get-Optional { (New-Object -ComObject Shell.Application).NameSpace("${letter}:").Self.ExtendedProperty('System.Volume.BitLockerProtection') }

Out-Line
Out-Line '=== DRIVE ===' 'Cyan'
Out-Line "  Testing               : $root on $drive"
if ($space) { Out-Line ('  Free space            : {0:N0} GB' -f ($space.AvailableFreeSpace / 1e9)) }
if ($locked -in 1, 3, 5) { Out-Line '  Encryption            : on (BitLocker). It can make the drive look slower than it is.' }
Out-Line "  This test writes      : $SizeGB GB, once"

$work = Join-Path $Folder 'pc-speed-test'
$read = 0; $write = 0; $problem = ''

if ($space -and $space.AvailableFreeSpace -lt ($SizeGB + 5) * 1GB) { $problem = 'There is not enough free space.' }
else {
    Out-Line
    Out-Line '=== TEST ===' 'Cyan'
    try {
        if (-not ('DiskSpeed' -as [type])) { Add-Type -TypeDefinition $SpeedSource }
        $null = New-Item $work -ItemType Directory -Force
        Out-Line '  Writing...'
        $write = [DiskSpeed]::Write($work, $SizeGB)
        Start-Sleep -Seconds 1
        Out-Line '  Reading...'
        $read = [DiskSpeed]::Read($work, $SizeGB, 5)
    }
    catch { $problem = 'The test stopped early.'; Add-Detail $_ }
    finally {
        # Only the test's own files are deleted
        foreach ($i in 0..7) { $null = Get-Optional { $f = Join-Path $work "part$i.tmp"; if (Test-Path $f) { Remove-Item $f -Force } } }
        $null = Get-Optional { if ((Test-Path $work) -and -not (Get-ChildItem $work -Force)) { Remove-Item $work -Force } }
    }
}

# ---------------------------------------------------------------- judge

if ($problem) { Out-Line "  $problem" 'Yellow' }

if ($read) {
    $found = '{0:N0} MB/s' -f $read
    if ($read -ge 8000) { Set-Check 'Read speed' 'OK' $found 'Only a Gen5 drive in a Gen5 slot can do this.' }
    elseif ($read -ge 4500) { Set-Check 'Read speed' 'CHECK' $found 'This is Gen4 speed. The listing says Gen5 with 11,000. The drive may be in the wrong slot, or not be Gen5.' }
    elseif ($read -ge 1000) { Set-Check 'Read speed' 'CHECK' $found 'This is Gen3 speed or lower. Close other programs, run it again, and compare with check-pc.ps1.' }
    else { Set-Check 'Read speed' 'CHECK' $found 'This is the speed of an old SATA drive or slower.' }

    if ([DiskSpeed]::WrongBlocks) { Set-Check 'Data' 'BAD' "$([DiskSpeed]::WrongBlocks) blocks came back wrong" 'The drive is faulty. Do not accept it.' }
    else { Set-Check 'Data' 'OK' 'everything was read back correctly' }
}
if ($write) {
    $found = '{0:N0} MB/s' -f $write
    if ($write -ge 6000) { Set-Check 'Write speed' 'OK' $found }
    else { Set-Check 'Write speed' 'CHECK' $found 'Lower than a Gen5 drive should be. Encryption, heat or a nearly full drive can cause this.' }
}

if ($read -and $write) {
    # Crucial's numbers for the 2 TB P510 without a heatsink
    Out-Line
    Out-Line '=== COMPARED WITH THE LISTED DRIVE (Crucial P510 2 TB) ===' 'Cyan'
    Out-Line ('  {0,-8} {1,-14} {2,-14} {3}' -f '', 'measured', 'promised', 'share')
    Out-Line ('  {0,-8} {1,-14} {2,-14} {3:N0}%' -f 'Read', ('{0:N0} MB/s' -f $read), '10,000 MB/s', ($read / 100))
    Out-Line ('  {0,-8} {1,-14} {2,-14} {3:N0}%' -f 'Write', ('{0:N0} MB/s' -f $write), '8,700 MB/s', ($write / 87))
    Out-Line '  Promised means "up to". 80% or more is good. The version with a heatsink promises 11,000 and 9,500.'
}

Out-Line
Out-Line '==================== RESULT ====================' 'White'
$colors = @{ OK = 'Green'; CHECK = 'Yellow'; BAD = 'Red'; UNKNOWN = 'Yellow' }
foreach ($name in $Checks.Keys) {
    $c = $Checks[$name]
    Out-Line ('[{0,-7}] {1,-12} {2}' -f $c.Result, $name, $c.Found) $colors[$c.Result]
    if ($c.Note) { Out-Line (' ' * 23 + "-> $($c.Note)") $colors[$c.Result] }
}
Out-Line
Out-Line 'Typical read speeds: SATA 550, Gen3 3,500, Gen4 5,000 to 7,400, Gen5 9,000 or more (MB/s).'
Out-Line 'If a number looks low, wait a minute and run it once more. Windows may have been busy.'
Out-Line

$fileName = 'pc-ssd-report-{0:yyyyMMdd-HHmmss}.txt' -f (Get-Date)
$saved = $null
foreach ($place in [Environment]::GetFolderPath('Desktop'), $PSScriptRoot, $env:TEMP) {
    if (-not $place) { continue }
    $path = Join-Path $place $fileName
    try { $Report | Set-Content -Path $path -Encoding UTF8; $saved = $path; break } catch { continue }
}
if ($saved) { Write-Host "Report saved to $saved" -ForegroundColor Green }
else { Write-Host 'The report could not be saved. Take a photo of the screen.' -ForegroundColor Yellow }
