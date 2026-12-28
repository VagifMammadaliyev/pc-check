<#
  check-gpu-load.ps1 - keeps the graphics card busy, tests its memory, and watches heat and speed.

  Run it from "Terminal (Admin)":
      powershell -NoProfile -ExecutionPolicy Bypass -File .\check-gpu-load.ps1

  A longer run gives a better answer about heat:
      powershell -NoProfile -ExecutionPolicy Bypass -File .\check-gpu-load.ps1 -Seconds 180

  It installs nothing. The load runs through OpenCL, which comes with the graphics driver.
  It is a normal heavy load, like a game. It changes no speed, voltage or fan settings. Ctrl+C stops it.
  It cannot tell how much the card was used before, because graphics cards do not record that.
#>
param(
    [int]$Seconds = 60,
    [switch]$UseProcessor,  # only for testing this script on a PC without a graphics card
    [string]$Inside         # used by the script itself, see "protection against crashes"
)

$ErrorActionPreference = 'Stop'
# Some Windows commands ignore that setting and print red errors. This makes them follow it too.
$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Seconds = [math]::Max(10, [math]::Min(600, $Seconds))

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Host 'Windows only allows simple scripts on this PC, so the graphics test cannot run here.'
    Write-Host 'Instead, run a game or a free benchmark and watch Task Manager > Performance > GPU.'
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
    if ($Inside) { try { [IO.File]::AppendAllText($Inside, "$Text`r`n") } catch { $Report.Add('    [detail] progress not saved') } }
}

# Technical details of a failed step: saved in the report only
function Add-Detail($ErrorItem) {
    $Report.Add("    [detail] line $($ErrorItem.InvocationInfo.ScriptLineNumber): $($ErrorItem.Exception.Message)")
}

function Get-Optional([scriptblock]$Body) {
    try { & $Body 2>$null } catch { Add-Detail $_; $null }
}

$Checks = [ordered]@{}
foreach ($name in 'Stability', 'Memory', 'Temperature', 'Speed', 'Fans') {
    $Checks[$name] = @{ Result = 'UNKNOWN'; Found = 'could not be tested'; Note = '' }
}
function Set-Check([string]$Name, [string]$Result, [string]$Found, [string]$Note = '') {
    $Checks[$Name] = @{ Result = $Result; Found = $Found; Note = $Note }
}

# The result table and the saved file
function Complete-Report {
    Out-Line
    Out-Line '==================== RESULT ====================' 'White'
    $colors = @{ OK = 'Green'; CHECK = 'Yellow'; BAD = 'Red'; UNKNOWN = 'Yellow' }
    foreach ($name in $Checks.Keys) {
        $c = $Checks[$name]
        Out-Line ('[{0,-7}] {1,-12} {2}' -f $c.Result, $name, $c.Found) $colors[$c.Result]
        if ($c.Note) { Out-Line (' ' * 23 + "-> $($c.Note)") $colors[$c.Result] }
    }
    Out-Line
    if (-not $samples.Count) {
        Out-Line 'Heat and speed could not be read here. Look at Task Manager > Performance > GPU, or AMD Adrenalin > Performance.'
    }
    Out-Line 'This shows how healthy the card is now. It cannot show how long it was used before.'
    Out-Line

    $fileName = 'pc-gpu-report-{0:yyyyMMdd-HHmmss}.txt' -f (Get-Date)
    $saved = $null
    foreach ($folder in [Environment]::GetFolderPath('Desktop'), $PSScriptRoot, $env:TEMP) {
        if (-not $folder) { continue }
        $path = Join-Path $folder $fileName
        try { $Report | Set-Content -Path $path -Encoding UTF8; $saved = $path; break } catch { continue }
    }
    if ($saved) { Write-Host "Report saved to $saved" -ForegroundColor Green }
    else { Write-Host 'The report could not be saved. Take a photo of the screen.' -ForegroundColor Yellow }
}

# ---------------------------------------------------------------- protection against crashes

# A broken card or driver can crash the whole program. So the test runs in a second PowerShell in the
# same window, and this one stays alive to say what happened.
if (-not $Inside -and $PSCommandPath) {
    $progress = Join-Path ([IO.Path]::GetTempPath()) "pc-gpu-progress-$PID.txt"
    $shell = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path $shell)) { $shell = (Get-Process -Id $PID).Path }
    $options = '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Seconds', $Seconds, '-Inside', $progress
    if ($UseProcessor) { $options += '-UseProcessor' }
    $code = $null
    try { & $shell $options; $code = $LASTEXITCODE } catch { Add-Detail $_ }
    $lines = @(Get-Optional { if (Test-Path $progress) { Get-Content $progress -Encoding UTF8; Remove-Item $progress -Force } })
    if ($code -eq 0) { exit }
    if ($lines) {
        $samples = @()
        $Report.AddRange([string[]]$lines)
        Out-Line
        Out-Line ('  The test program crashed (code 0x{0:X8}).' -f $code) 'Yellow'
        Set-Check 'Stability' 'CHECK' 'the test program crashed' 'This can be the driver or the card. Restart the PC and test again. If it happens twice, do not accept the card.'
        Complete-Report
        exit
    }
    # The second PowerShell did not start, so the test runs here
}

# ---------------------------------------------------------------- load generator (OpenCL)

$LoadSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class GpuLoad
{
    const string CL = "OpenCL.dll";
    [DllImport(CL)] static extern int clGetPlatformIDs(uint n, IntPtr[] ids, out uint count);
    [DllImport(CL)] static extern int clGetDeviceIDs(IntPtr platform, ulong type, uint n, IntPtr[] ids, out uint count);
    [DllImport(CL)] static extern int clGetDeviceInfo(IntPtr device, uint what, UIntPtr size, byte[] value, out UIntPtr used);
    [DllImport(CL)] static extern IntPtr clCreateContext(IntPtr props, uint n, IntPtr[] devices, IntPtr cb, IntPtr data, out int err);
    [DllImport(CL)] static extern IntPtr clCreateCommandQueue(IntPtr context, IntPtr device, ulong props, out int err);
    [DllImport(CL)] static extern IntPtr clCreateProgramWithSource(IntPtr context, uint n,
        [MarshalAs(UnmanagedType.LPArray, ArraySubType = UnmanagedType.LPStr)] string[] text, IntPtr lengths, out int err);
    [DllImport(CL)] static extern int clBuildProgram(IntPtr program, uint n, IntPtr[] devices, IntPtr options, IntPtr cb, IntPtr data);
    [DllImport(CL)] static extern IntPtr clCreateKernel(IntPtr program, [MarshalAs(UnmanagedType.LPStr)] string name, out int err);
    [DllImport(CL)] static extern IntPtr clCreateBuffer(IntPtr context, ulong flags, UIntPtr size, IntPtr host, out int err);
    [DllImport(CL)] static extern int clSetKernelArg(IntPtr kernel, uint index, UIntPtr size, ref IntPtr value);
    [DllImport(CL)] static extern int clSetKernelArg(IntPtr kernel, uint index, UIntPtr size, ref uint value);
    [DllImport(CL)] static extern int clEnqueueNDRangeKernel(IntPtr queue, IntPtr kernel, uint dims, IntPtr offset,
        UIntPtr[] global, IntPtr local, uint n, IntPtr wait, IntPtr done);
    [DllImport(CL)] static extern int clEnqueueReadBuffer(IntPtr queue, IntPtr buffer, uint blocking, UIntPtr offset,
        UIntPtr size, uint[] data, uint n, IntPtr wait, IntPtr done);
    [DllImport(CL)] static extern int clEnqueueWriteBuffer(IntPtr queue, IntPtr buffer, uint blocking, UIntPtr offset,
        UIntPtr size, uint[] data, uint n, IntPtr wait, IntPtr done);
    [DllImport(CL)] static extern int clFinish(IntPtr queue);
    [DllImport(CL)] static extern int clReleaseMemObject(IntPtr buffer);
    [DllImport(CL)] static extern int clReleaseContext(IntPtr context);

    public class Card
    {
        public IntPtr Handle; public string Name; public string Driver;
        public ulong Memory; public ulong MaxBlock; public ulong Units; public bool Shared;
    }

    // Progress, read by the script while the test runs
    public static volatile string Stage = "";
    public static volatile string Error = "";
    public static string Notes = "";   // what the driver offered, for the report
    public static volatile bool Done, Stop;
    public static long Batches, WrongResults, MemoryErrors, MemoryTested;
    public static double Seconds, Operations, MemorySpeed, SlowestBlock;

    const string Kernels = @"
__kernel void burn(__global uint* o, uint loops) {
    uint id = (uint)get_global_id(0);
    float4 a = (float4)(id * 0.0000001f, 0.3f, 0.5f, 0.7f);
    float4 d = a + 0.25f;
    float4 b = (float4)(0.9991f, 0.9983f, 0.9977f, 0.9969f);
    float4 c = a * 0.001f;
    uint x = id * 2654435761u + 1u;
    for (uint i = 0; i < loops; i++) {
        a = mad(a, b, c); d = mad(d, b, c); a = mad(a, b, c); d = mad(d, b, c);
        a = mad(a, b, c); d = mad(d, b, c); a = mad(a, b, c); d = mad(d, b, c);
        a = mad(a, b, c); d = mad(d, b, c); a = mad(a, b, c); d = mad(d, b, c);
        a = mad(a, b, c); d = mad(d, b, c); a = mad(a, b, c); d = mad(d, b, c);
        x = (x ^ (x >> 15)) * 2246822519u + i;
    }
    uint4 u = as_uint4(a) ^ as_uint4(d);
    o[id] = x ^ u.x ^ u.y ^ u.z ^ u.w;
}
__kernel void same(__global uint* a, __global uint* b, volatile __global uint* wrong) {
    size_t i = get_global_id(0);
    if (a[i] != b[i]) atomic_inc(wrong);
}
uint pattern(uint i, uint seed) { uint x = i ^ seed; x = (x ^ (x >> 16)) * 73244475u; return (x ^ (x >> 16)) + seed; }
__kernel void fill(__global uint* m, uint seed) { uint i = (uint)get_global_id(0); m[i] = pattern(i, seed); }
__kernel void verify(__global uint* m, uint seed, volatile __global uint* wrong) {
    uint i = (uint)get_global_id(0);
    if (m[i] != pattern(i, seed)) atomic_inc(wrong);
}";

    static byte[] Info(IntPtr device, uint what)
    {
        UIntPtr used;
        if (clGetDeviceInfo(device, what, UIntPtr.Zero, null, out used) != 0) return new byte[8];
        byte[] value = new byte[Math.Max(8, (int)used)];
        clGetDeviceInfo(device, what, used, value, out used);
        return value;
    }
    static string Text(IntPtr device, uint what) { return Encoding.ASCII.GetString(Info(device, what)).Trim('\0', ' '); }
    static ulong Number(IntPtr device, uint what) { return BitConverter.ToUInt64(Info(device, what), 0); }

    public static List<Card> Find(ulong type)
    {
        List<Card> cards = new List<Card>();
        uint count;
        int answer = clGetPlatformIDs(0, null, out count);
        Notes = "OpenCL answer " + answer + ", drivers " + count;
        if (answer != 0 || count == 0) return cards;
        IntPtr[] platforms = new IntPtr[count];
        clGetPlatformIDs(count, platforms, out count);
        foreach (IntPtr platform in platforms)
        {
            uint n;
            answer = clGetDeviceIDs(platform, type, 0, null, out n);
            Notes += "; device answer " + answer + ", devices " + n;
            if (answer != 0 || n == 0) continue;
            IntPtr[] ids = new IntPtr[n];
            clGetDeviceIDs(platform, type, n, ids, out n);
            foreach (IntPtr id in ids)
            {
                string board = Text(id, 0x4038);   // full product name, AMD only
                cards.Add(new Card {
                    Handle = id, Name = board.Length > 0 ? board : Text(id, 0x102B), Driver = Text(id, 0x102D),
                    Memory = Number(id, 0x101F), MaxBlock = Number(id, 0x1010),
                    Units = Number(id, 0x1002), Shared = Number(id, 0x1035) != 0
                });
            }
        }
        return cards;
    }

    static void Check(int code, string step) { if (code != 0) throw new Exception(step + " failed with code " + code); }
    static UIntPtr Size(ulong n) { return new UIntPtr(n); }

    static IntPtr context, queue, program;

    static IntPtr Kernel(string name) { int e; IntPtr k = clCreateKernel(program, name, out e); Check(e, "Kernel " + name); return k; }
    static IntPtr Buffer(ulong bytes) { int e; IntPtr b = clCreateBuffer(context, 1, Size(bytes), IntPtr.Zero, out e); Check(e, "Memory request"); return b; }
    static void Arg(IntPtr kernel, uint i, IntPtr value) { Check(clSetKernelArg(kernel, i, Size((ulong)IntPtr.Size), ref value), "Setting"); }
    static void Arg(IntPtr kernel, uint i, uint value) { Check(clSetKernelArg(kernel, i, Size(4), ref value), "Setting"); }
    static double Run(IntPtr kernel, ulong items)
    {
        Stopwatch w = Stopwatch.StartNew();
        Check(clEnqueueNDRangeKernel(queue, kernel, 1, IntPtr.Zero, new UIntPtr[] { Size(items) }, IntPtr.Zero, 0, IntPtr.Zero, IntPtr.Zero), "Starting work");
        Check(clFinish(queue), "Finishing work");
        return w.Elapsed.TotalSeconds;
    }
    static uint ReadCounter(IntPtr counter)
    {
        uint[] value = new uint[1];
        Check(clEnqueueReadBuffer(queue, counter, 1, UIntPtr.Zero, Size(4), value, 0, IntPtr.Zero, IntPtr.Zero), "Reading the result");
        return value[0];
    }
    static void ClearCounter(IntPtr counter)
    {
        Check(clEnqueueWriteBuffer(queue, counter, 1, UIntPtr.Zero, Size(4), new uint[] { 0 }, 0, IntPtr.Zero, IntPtr.Zero), "Clearing the counter");
    }

    // Fills most of the card's memory with a known pattern, then reads all of it back. Done twice.
    static void TestMemory(Card card, IntPtr counter)
    {
        ulong block = Math.Min(512UL << 20, card.MaxBlock) & ~4095UL;
        // Shared memory belongs to the whole PC, so only a small part of it is tested
        ulong goal = card.Shared ? Math.Min(1UL << 30, card.Memory / 8) : card.Memory / 5 * 4;
        List<IntPtr> blocks = new List<IntPtr>();
        try
        {
            IntPtr fill = Kernel("fill"), verify = Kernel("verify");
            while ((ulong)(blocks.Count + 1) * block <= goal)
            {
                int e; IntPtr b = clCreateBuffer(context, 1, Size(block), IntPtr.Zero, out e);
                if (e != 0) break;
                blocks.Add(b);
            }
            if (blocks.Count == 0) return;
            double[] best = new double[blocks.Count];
            for (uint pass = 1; pass <= 2 && !Stop; pass++)
            {
                for (int i = 0; i < blocks.Count && !Stop; i++)
                {
                    Arg(fill, 0, blocks[i]); Arg(fill, 1, (uint)(i + 1) * 40503u * pass);
                    Run(fill, block / 4);
                }
                for (int i = 0; i < blocks.Count && !Stop; i++)
                {
                    ClearCounter(counter);
                    Arg(verify, 0, blocks[i]); Arg(verify, 1, (uint)(i + 1) * 40503u * pass); Arg(verify, 2, counter);
                    double speed = block / Run(verify, block / 4) / 1e9;
                    best[i] = Math.Max(best[i], speed);
                    MemoryErrors += ReadCounter(counter);
                }
            }
            if (Stop) return;
            Array.Sort(best);
            SlowestBlock = best[0];
            MemorySpeed = best[best.Length / 2];
            MemoryTested = (long)((ulong)blocks.Count * block);
        }
        finally { foreach (IntPtr b in blocks) clReleaseMemObject(b); clFinish(queue); }
    }

    static void Work(Card card, int seconds)
    {
        try
        {
            int e; IntPtr[] device = new IntPtr[] { card.Handle };
            Stage = "preparing";
            context = clCreateContext(IntPtr.Zero, 1, device, IntPtr.Zero, IntPtr.Zero, out e); Check(e, "Opening the card");
            queue = clCreateCommandQueue(context, card.Handle, 0, out e); Check(e, "Opening the queue");
            program = clCreateProgramWithSource(context, 1, new string[] { Kernels }, IntPtr.Zero, out e); Check(e, "Loading the test");
            Check(clBuildProgram(program, 1, device, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero), "Building the test");
            IntPtr counter = Buffer(4);

            Stage = "memory";
            TestMemory(card, counter);

            Stage = "load";
            const ulong items = 1UL << 20;
            IntPtr burn = Kernel("burn"), same = Kernel("same");
            IntPtr output = Buffer(items * 4), reference = Buffer(items * 4);
            Arg(burn, 0, output);
            // Short batches, so the screen stays usable and Windows does not think the card is stuck
            uint loops = 8;
            while (loops < 65536) { Arg(burn, 1, loops); Run(burn, items); if (Run(burn, items) > 0.02) break; loops *= 2; }
            Arg(burn, 0, reference); Arg(burn, 1, loops); Run(burn, items);
            Arg(burn, 0, output);
            Arg(same, 0, output); Arg(same, 1, reference); Arg(same, 2, counter);
            ClearCounter(counter);

            Stopwatch clock = Stopwatch.StartNew();
            while (!Stop && clock.Elapsed.TotalSeconds < seconds)
            {
                Run(burn, items);
                Run(same, items);
                WrongResults = ReadCounter(counter);
                Batches++;
                Seconds = clock.Elapsed.TotalSeconds;
                Operations = (double)Batches * items * loops * 128;
            }
            clReleaseMemObject(output); clReleaseMemObject(reference); clReleaseMemObject(counter);
            clReleaseContext(context);
        }
        catch (Exception x) { Error = x.Message; }
        Stage = "finished";
        Done = true;
    }

    public static void Start(Card card, int seconds)
    {
        Done = false; Stop = false; Error = ""; Batches = 0;
        // Drivers build the test on this thread, and some need far more stack than the usual 1 MB
        Thread t = new Thread(delegate() { Work(card, seconds); }, 64 << 20);
        t.IsBackground = true;
        t.Start();
    }
}
'@

# ---------------------------------------------------------------- sensors

$SensorSource = @'
using System;
using System.Runtime.InteropServices;

public class GpuReading
{
    public string Source = "";
    public int Clock = -1, Core = -1, Hotspot = -1, MemoryTemp = -1, Fan = -1, Power = -1;
}

// First choice: the AMD driver's own sensors
public static class AmdSensors
{
    delegate IntPtr Allocate(int size);
    [DllImport("atiadlxx.dll")] static extern int ADL2_Main_Control_Create(Allocate callback, int connectedOnly, out IntPtr context);
    [DllImport("atiadlxx.dll")] static extern int ADL2_Adapter_NumberOfAdapters_Get(IntPtr context, out int count);
    [DllImport("atiadlxx.dll")] static extern int ADL2_Adapter_MemoryInfo_Get(IntPtr context, int adapter, byte[] info);
    [DllImport("atiadlxx.dll")] static extern int ADL2_New_QueryPMLogData_Get(IntPtr context, int adapter, int[] data);

    static readonly Allocate allocate = delegate(int size) { return Marshal.AllocCoTaskMem(size); };
    static IntPtr context;
    static int adapter = -1;

    static int[] Query(int index)
    {
        int[] data = new int[1 + 256 * 2];
        data[0] = data.Length * 4;
        return ADL2_New_QueryPMLogData_Get(context, index, data) == 0 ? data : null;
    }

    public static GpuReading Read()
    {
        if (adapter < 0)
        {
            if (ADL2_Main_Control_Create(allocate, 1, out context) != 0) throw new Exception("AMD sensors not available");
            int count; long most = -1;
            ADL2_Adapter_NumberOfAdapters_Get(context, out count);
            for (int i = 0; i < count; i++)
            {
                byte[] info = new byte[1024];
                if (ADL2_Adapter_MemoryInfo_Get(context, i, info) != 0 || Query(i) == null) continue;
                long size = BitConverter.ToInt64(info, 0);   // the card with the most memory is the real one
                if (size > most) { most = size; adapter = i; }
            }
            if (adapter < 0) throw new Exception("No AMD card with sensors");
        }
        int[] d = Query(adapter);
        if (d == null) throw new Exception("AMD sensors did not answer");
        Func<int, int> get = delegate(int id) { return d[1 + id * 2] != 0 ? d[2 + id * 2] : -1; };
        GpuReading r = new GpuReading();
        r.Source = "AMD driver";
        r.Clock = get(1); r.Core = get(8); r.MemoryTemp = get(9); r.Fan = get(14); r.Hotspot = get(27);
        r.Power = get(73) > 0 ? get(73) : get(23);
        return r;
    }
}

// Second choice: what Windows itself knows (the same place Task Manager uses)
public static class WindowsSensors
{
    [StructLayout(LayoutKind.Sequential)] struct AdapterInfo { public uint Handle, LuidLow, LuidHigh, Sources, Flag; }
    [StructLayout(LayoutKind.Sequential)] struct EnumAdapters { public uint Count; public IntPtr List; }
    [StructLayout(LayoutKind.Sequential)] struct QueryInfo { public uint Handle; public int Type; public IntPtr Data; public uint Size; }
    [DllImport("gdi32.dll")] static extern int D3DKMTEnumAdapters2(ref EnumAdapters request);
    [DllImport("gdi32.dll")] static extern int D3DKMTQueryAdapterInfo(ref QueryInfo request);

    static uint adapter;

    static byte[] Query(uint handle, int type, int size)
    {
        IntPtr memory = Marshal.AllocHGlobal(size);
        try
        {
            byte[] data = new byte[size];
            Marshal.Copy(data, 0, memory, size);
            QueryInfo q = new QueryInfo { Handle = handle, Type = type, Data = memory, Size = (uint)size };
            if (D3DKMTQueryAdapterInfo(ref q) != 0) return null;
            Marshal.Copy(memory, data, 0, size);
            return data;
        }
        finally { Marshal.FreeHGlobal(memory); }
    }

    public static GpuReading Read()
    {
        if (adapter == 0)
        {
            EnumAdapters e = new EnumAdapters();
            if (D3DKMTEnumAdapters2(ref e) != 0 || e.Count == 0) throw new Exception("Windows lists no graphics card");
            int size = Marshal.SizeOf(typeof(AdapterInfo));
            e.List = Marshal.AllocHGlobal(size * (int)e.Count);
            try
            {
                if (D3DKMTEnumAdapters2(ref e) != 0) throw new Exception("Windows did not list the graphics cards");
                ulong most = 0;
                for (int i = 0; i < e.Count; i++)
                {
                    AdapterInfo a = (AdapterInfo)Marshal.PtrToStructure(new IntPtr(e.List.ToInt64() + i * size), typeof(AdapterInfo));
                    byte[] memory = Query(a.Handle, 3, 24);
                    if (memory != null && BitConverter.ToUInt64(memory, 0) > most) { most = BitConverter.ToUInt64(memory, 0); adapter = a.Handle; }
                }
            }
            finally { Marshal.FreeHGlobal(e.List); }
            if (adapter == 0) throw new Exception("No graphics card with its own memory");
        }
        GpuReading r = new GpuReading();
        r.Source = "Windows";
        byte[] card = Query(adapter, ADAPTERPERF, 64), engine = Query(adapter, NODEPERF, 64);
        if (card != null)
        {
            int heat = BitConverter.ToInt32(card, 56), fan = BitConverter.ToInt32(card, 48);
            if (heat > 0) r.Core = heat / 10;
            if (fan > 0) r.Fan = fan;
        }
        if (engine != null && BitConverter.ToUInt64(engine, 8) > 0) r.Clock = (int)(BitConverter.ToUInt64(engine, 8) / 1000000);
        if (r.Core < 0 && r.Clock < 0) throw new Exception("Windows has no sensor data for this card");
        return r;
    }
    const int NODEPERF = 61, ADAPTERPERF = 62;
}
'@

$script:SensorKind = $null
function Read-Sensor {
    if ($script:SensorKind -eq 'none') { return }
    if ($script:SensorKind -ne 'windows') {
        try { $r = [AmdSensors]::Read(); $script:SensorKind = 'amd'; return $r }
        catch { if (-not $script:SensorKind) { Add-Detail $_ } }
    }
    try { $r = [WindowsSensors]::Read(); if (-not $script:SensorKind) { $script:SensorKind = 'windows' }; return $r }
    catch { if (-not $script:SensorKind) { Add-Detail $_; $script:SensorKind = 'none' } }
}

function Format-Reading($r) {
    if (-not $r) { return 'no sensor data' }
    $parts = @()
    if ($r.Clock -ge 0) { $parts += '{0,4} MHz' -f $r.Clock }
    if ($r.Core -ge 0) { $parts += "core $($r.Core) C" }
    if ($r.Hotspot -ge 0) { $parts += "hottest spot $($r.Hotspot) C" }
    if ($r.MemoryTemp -ge 0) { $parts += "memory $($r.MemoryTemp) C" }
    if ($r.Fan -ge 0) { $parts += "fan $($r.Fan) rpm" }
    if ($r.Power -ge 0) { $parts += "$($r.Power) W" }
    $parts -join ', '
}

# ---------------------------------------------------------------- start

$began = Get-Date
Out-Line 'GRAPHICS CARD LOAD TEST' 'White'
Out-Line ('Created {0:yyyy-MM-dd HH:mm} on {1}' -f $began, $env:COMPUTERNAME)

$null = Get-Optional { if (-not ('GpuLoad' -as [type])) { Add-Type -TypeDefinition $LoadSource } }
$null = Get-Optional { if (-not ('AmdSensors' -as [type])) { Add-Type -TypeDefinition $SensorSource } }

$cards = @(Get-Optional { [GpuLoad]::Find($(if ($UseProcessor) { 2 } else { 4 })) } | Where-Object { $_ })
$null = Get-Optional { $Report.Add("    [detail] $([GpuLoad]::Notes)") }
$card = @($cards | Sort-Object @{ Expression = 'Shared' }, @{ Expression = 'Memory'; Descending = $true })[0]

Out-Line
Out-Line '=== CARD ===' 'Cyan'
if ($card) {
    Out-Line "  Testing               : $($card.Name)"
    Out-Line ('  Memory                : {0:N1} GB{1}' -f ($card.Memory / 1GB), $(if ($card.Shared) { ' (shared with the PC, so only a small part is tested)' }))
    Out-Line "  Driver                : $($card.Driver)"
    foreach ($other in $cards) { if ($other.Handle -ne $card.Handle) { Out-Line "  Not tested            : $($other.Name)" } }
}
else { Out-Line '  The driver offers no way to run the load (OpenCL is missing).' 'Yellow' }

$idle = Read-Sensor
Out-Line "  Before the test       : $(Format-Reading $idle)"

$samples = New-Object System.Collections.Generic.List[object]
$hung = $false

if ($card) {
    Out-Line
    Out-Line '=== TEST ===' 'Cyan'
    Out-Line "  The card will be fully busy for about $Seconds seconds. Fans will get louder. That is normal."
    Out-Line '  Watch the screen for flashing, coloured dots or lines, and listen for rattling. Ctrl+C stops the test.'
    [GpuLoad]::Start($card, $Seconds)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $stage = ''; $lastBatches = -1; $lastProgress = 0; $lastPrint = -10
    try {
        while (-not [GpuLoad]::Done) {
            Start-Sleep -Milliseconds 1000
            $now = $watch.Elapsed.TotalSeconds
            if ([GpuLoad]::Stage -ne $stage) {
                $stage = [GpuLoad]::Stage
                $lastProgress = $now
                if ($stage -eq 'memory') { Out-Line '  Testing the memory...' }
                if ($stage -eq 'load') { Out-Line '  Full load...' }
            }
            if ([GpuLoad]::Batches -ne $lastBatches) { $lastBatches = [GpuLoad]::Batches; $lastProgress = $now }
            $limit = if ($stage -eq 'load') { 20 } else { 90 }
            if ($now - $lastProgress -gt $limit) { $hung = $true; break }
            if ($stage -ne 'load') { continue }
            $r = Read-Sensor
            if ($r) { $samples.Add($r) }
            if ($now - $lastPrint -ge 5) { $lastPrint = $now; Out-Line ('  {0,4:N0} s  {1}' -f [GpuLoad]::Seconds, (Format-Reading $r)) }
        }
    }
    finally { [GpuLoad]::Stop = $true }
}
elseif ($idle) {
    # No load of our own, but the sensors work: watch while the user runs something heavy
    Out-Line
    Out-Line '=== WATCHING ONLY ===' 'Cyan'
    Out-Line "  Start a game or a benchmark now. The script records the sensors for $Seconds seconds."
    foreach ($i in 1..$Seconds) {
        Start-Sleep -Seconds 1
        $r = Read-Sensor
        if ($r) { $samples.Add($r) }
        if ($i % 5 -eq 0) { Out-Line ('  {0,4:N0} s  {1}' -f $i, (Format-Reading $r)) }
    }
}

# ---------------------------------------------------------------- judge

$resets = 0
try { $resets = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Display'; Id = 4101; StartTime = $began }).Count }
catch { if ($_.FullyQualifiedErrorId -notmatch 'NoMatchingEventsFound') { Add-Detail $_ } }

if ($card) {
    $problem = [GpuLoad]::Error
    $ran = [GpuLoad]::Seconds
    if ($hung) { Set-Check 'Stability' 'BAD' 'the card stopped answering' 'Restart the PC and test again. If it happens twice, do not accept the card.' }
    elseif ($resets) { Set-Check 'Stability' 'BAD' "the graphics driver crashed $resets time(s)" 'Test again. If it happens twice, do not accept the card.' }
    elseif ([GpuLoad]::WrongResults) { Set-Check 'Stability' 'BAD' "$([GpuLoad]::WrongResults) wrong results" 'A healthy card makes none. It may be overclocked too far or damaged.' }
    elseif ($problem) { Set-Check 'Stability' 'CHECK' 'the test stopped early' "$problem. This can be a driver problem. Update the driver and test again." }
    elseif ([GpuLoad]::Batches) {
        Set-Check 'Stability' 'OK' ('{0:N0} seconds of full load, {1:N0} rounds, no wrong results' -f $ran, [GpuLoad]::Batches)
        Out-Line ('  Computing speed       : {0:N1} trillion operations per second' -f ([GpuLoad]::Operations / $ran / 1e12))
    }

    if ([GpuLoad]::MemoryErrors) { Set-Check 'Memory' 'BAD' "$([GpuLoad]::MemoryErrors) errors" 'The memory is faulty. Do not accept the card.' }
    elseif ([GpuLoad]::MemoryTested) {
        $found = '{0:N1} GB of {1:N1} GB tested, no errors' -f ([GpuLoad]::MemoryTested / 1GB), ($card.Memory / 1GB)
        Out-Line ('  Memory speed          : {0:N0} GB per second, slowest part {1:N0}' -f [GpuLoad]::MemorySpeed, [GpuLoad]::SlowestBlock)
        if (-not $card.Shared -and [GpuLoad]::SlowestBlock -lt [GpuLoad]::MemorySpeed / 5) {
            Set-Check 'Memory' 'CHECK' $found 'One part was very slow. Close other programs and test again. If it stays, the card may have less memory than it says.'
        }
        else { Set-Check 'Memory' 'OK' $found }
    }
}

if ($samples.Count -ge 5) {
    $third = [math]::Max(1, [int][math]::Floor($samples.Count / 3))
    $core = ($samples | Measure-Object Core -Maximum).Maximum
    $hot = ($samples | Measure-Object Hotspot -Maximum).Maximum
    $fan = ($samples | Measure-Object Fan -Maximum).Maximum
    $hasHot = $hot -gt 0
    if ($core -gt 0 -or $hasHot) {
        $found = @(if ($core -gt 0) { "core up to $core C" }; if ($hasHot) { "hottest spot up to $hot C" }) -join ', '
        $gap = if ($hasHot -and $core -gt 0) { $hot - $core } else { 0 }
        if (($hasHot -and $hot -ge 105) -or $core -ge 95) { Set-Check 'Temperature' 'BAD' $found 'Too hot. AMD cards slow down at 110 C on the hottest spot.' }
        elseif (($hasHot -and $hot -ge 95) -or $core -ge 85) { Set-Check 'Temperature' 'CHECK' $found 'Warm for a short test. Check the case fans and run it again with -Seconds 180.' }
        elseif ($gap -ge 30) { Set-Check 'Temperature' 'CHECK' $found "A $gap C gap is large. It can mean old or badly spread thermal paste, which is common on heavily used cards." }
        else { Set-Check 'Temperature' 'OK' $found }
    }

    $clocks = @($samples | Where-Object { $_.Clock -gt 0 })
    if ($clocks.Count -ge 5) {
        $early = ($clocks | Select-Object -First $third | Measure-Object Clock -Average).Average
        $late = ($clocks | Select-Object -Last $third | Measure-Object Clock -Average).Average
        $found = 'highest {0:N0} MHz, at the end {1:N0} MHz' -f ($clocks | Measure-Object Clock -Maximum).Maximum, $late
        if ($late -lt $early * 0.85) { Set-Check 'Speed' 'CHECK' $found 'It slowed down during the test. Usually heat or a power limit.' }
        elseif ($card.Name -match '7900 XT' -and $late -lt 1900) { Set-Check 'Speed' 'CHECK' $found 'An RX 7900 XT normally runs at 2000 MHz or more under load.' }
        else { Set-Check 'Speed' 'OK' $found }
    }

    if ($fan -gt 0) { Set-Check 'Fans' 'OK' "up to $fan rpm" 'Also look: all three fans on the card must turn.' }
    elseif ($core -ge 65 -or $hot -ge 80) { Set-Check 'Fans' 'CHECK' 'no fan speed was reported' 'Look at the card: all fans must turn when it is hot.' }
}

# ---------------------------------------------------------------- measured against promised

# AMD's numbers for the RX 7900 XT, from amd.com. XFX's own numbers for its MERC 310 models, from xfxforce.com.
if ($card -and $card.Name -match '7900 XT$') {
    function Out-Compare([string]$What, $Measured, [double]$Promised, [string]$Unit, [string]$Remark) {
        $left = if ($Measured -gt 0) { '{0:N0} {1}' -f $Measured, $Unit } else { 'not measured' }
        $share = if ($Measured -gt 0) { '{0:N0}%' -f (100 * $Measured / $Promised) } else { '' }
        Out-Line ('  {0,-18} {1,-14} {2,-14} {3,-6} {4}' -f $What, $left, ('{0:N0} {1}' -f $Promised, $Unit), $share, $Remark)
    }
    $clocked = @($samples | Where-Object { $_.Clock -gt 0 })
    $top = ($clocked | Measure-Object Clock -Maximum).Maximum
    $usual = ($clocked | Measure-Object Clock -Average).Average
    $watts = ($samples | Measure-Object Power -Maximum).Maximum
    $trillions = if ([GpuLoad]::Seconds -gt 0) { [GpuLoad]::Operations / [GpuLoad]::Seconds / 1e12 } else { 0 }
    Out-Line
    Out-Line '=== MEASURED AGAINST PROMISED (RX 7900 XT) ===' 'Cyan'
    Out-Line ('  {0,-18} {1,-14} {2,-14} {3}' -f '', 'measured', 'promised', 'share')
    Out-Compare 'Highest speed' $top 2400 'MHz' 'AMD boost speed. XFX MERC 310 cards: 2,535 to 2,560.'
    Out-Compare 'Speed under load' $usual 2000 'MHz' 'AMD game speed. 100% or more is good.'
    Out-Compare 'Memory speed' ([GpuLoad]::MemorySpeed) 800 'GB/s' 'The promise is a theoretical maximum. Real tests stay below it.'
    Out-Compare 'Computing' $trillions 51.6 'TFLOPS' 'The promise needs perfect conditions. About half is normal here.'
    Out-Compare 'Power' $watts 315 'W' 'AMD typical board power. Some sensors leave out part of the card.'
}

Complete-Report
