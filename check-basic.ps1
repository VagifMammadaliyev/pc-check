<#
  check-basic.ps1 - backup for check-pc.ps1. It lists the parts but does not judge them.

      powershell -ExecutionPolicy Bypass -File .\check-basic.ps1

  It uses only simple built-in commands, so it also works where Windows restricts scripts.
  Anything it cannot read is skipped. It only reads, and it saves a report on the Desktop.
#>

$ErrorActionPreference = 'Stop'
# Some Windows commands ignore that setting and print red errors. This makes them follow it too.
$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Report = ''

function Show([string]$Title, [scriptblock]$Body) {
    $text = ''
    try { $text = (& $Body 2>$null | Out-String).Trim() } catch { $text = '' }
    if (-not $text) { $text = '(not available on this PC)' }
    Write-Host "`n=== $Title ===" -ForegroundColor Cyan
    Write-Host $text
    $script:Report += "`r`n=== $Title ===`r`n$text`r`n"
}

$HardwareKey = 'HKLM:\HARDWARE\DESCRIPTION\System'
$DisplayKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'

Show 'CPU (want: Ryzen 9 9950X, 16 cores, 32 threads)' {
    Get-CimInstance Win32_Processor | Format-List Name, NumberOfCores, NumberOfLogicalProcessors, Caption
}
Show 'CPU, second source' {
    (Get-ItemProperty "$HardwareKey\CentralProcessor\0").ProcessorNameString
}
Show 'MOTHERBOARD (want: Asus X870E MAX GAMING WIFI7)' {
    Get-CimInstance Win32_BaseBoard | Format-List Manufacturer, Product, Version, SerialNumber
}
Show 'MOTHERBOARD, second source' {
    Get-ItemProperty "$HardwareKey\BIOS" | Format-List BaseBoardManufacturer, BaseBoardProduct, BIOSVersion, BIOSReleaseDate
}
Show 'RAM (want: 2 sticks of 32 GB, 6000)' {
    Get-CimInstance Win32_PhysicalMemory | Format-List DeviceLocator, Manufacturer, PartNumber,
        @{ Name = 'SizeGB'; Expression = { $_.Capacity / 1GB } }, ConfiguredClockSpeed, SerialNumber
}
Show 'GRAPHICS CARD (want: DEV_744C, REV_CC = RX 7900 XT, and SUBSYS ending in 1EAE = XFX)' {
    Get-CimInstance Win32_VideoController | Format-List Name, PNPDeviceID, DriverVersion
}
Show 'GRAPHICS CARD, second source (REV_CC = RX 7900 XT, SUBSYS ending in 1EAE = XFX)' {
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Enum\PCI' | ForEach-Object { $_.PSChildName } | Where-Object { $_ -match 'DEV_744C' }
}
Show 'GRAPHICS MEMORY (want: about 20 GB)' {
    foreach ($n in '0000', '0001', '0002', '0003') {
        if (Test-Path "$DisplayKey\$n") {
            $k = Get-ItemProperty "$DisplayKey\$n"
            '{0}: {1:N1} GB' -f $k.DriverDesc, ($k.'HardwareInformation.qwMemorySize' / 1GB)
        }
    }
}
Show 'DRIVES (want: Crucial, model starting with CT2000)' {
    Get-PhysicalDisk | Format-List FriendlyName, BusType, MediaType,
        @{ Name = 'SizeGB'; Expression = { '{0:N0}' -f ($_.Size / 1000000000) } }, FirmwareVersion, SerialNumber, HealthStatus
}
Show 'DRIVES, second source' {
    Get-CimInstance Win32_DiskDrive | Format-List Model, Size, FirmwareRevision, SerialNumber, Status
}
Show 'DRIVES, third source' {
    Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\disk\Enum' | Format-List '0', '1', '2', '3'
}
Show 'DRIVE USAGE (needs admin; a new drive has few hours and Wear 0)' {
    foreach ($disk in Get-PhysicalDisk) {
        # USB sticks often have no counters, and that must not hide the SSD
        try {
            $disk | Get-StorageReliabilityCounter | Format-List DeviceId, PowerOnHours, Wear, Temperature,
                ReadErrorsUncorrected, WriteErrorsUncorrected
        }
        catch { continue }
    }
}
Show 'NETWORK' {
    Get-CimInstance Win32_NetworkAdapter -Filter 'PhysicalAdapter=TRUE' | Format-List NetConnectionID, Name
}
Show 'WINDOWS' {
    Get-CimInstance Win32_OperatingSystem | Format-List Caption, BuildNumber, InstallDate
}

Write-Host "`nThe cooler, power supply and case must be checked by eye.`n"

$saved = $false
foreach ($folder in "$env:USERPROFILE\Desktop", "$env:OneDrive\Desktop", $env:TEMP) {
    if ($saved -or -not (Test-Path $folder)) { continue }
    try {
        $Report | Out-File "$folder\pc-report-basic.txt" -Encoding utf8
        $saved = $true
        Write-Host "Report saved to $folder\pc-report-basic.txt" -ForegroundColor Green
    }
    catch { continue }
}
if (-not $saved) { Write-Host 'The report could not be saved. Take a photo of the screen.' }
