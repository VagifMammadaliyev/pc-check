@echo off
rem check-cmd.cmd - last backup, for when PowerShell does not work at all.
rem Uses only built-in Windows commands. It only reads, and it saves a report on the Desktop.
setlocal
set "OUT=%USERPROFILE%\Desktop\pc-report-cmd.txt"
if not exist "%USERPROFILE%\Desktop" set "OUT=%TEMP%\pc-report-cmd.txt"
set "HW=HKLM\HARDWARE\DESCRIPTION\System"
set "SYS=HKLM\SYSTEM\CurrentControlSet"
set "GPU=%SYS%\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"

echo Reading the hardware, about 20 seconds...

echo === CPU - want Ryzen 9 9950X, 32 threads === > "%OUT%"
reg query "%HW%\CentralProcessor\0" /v ProcessorNameString >> "%OUT%" 2>nul
echo     Threads: %NUMBER_OF_PROCESSORS% >> "%OUT%"
echo. >> "%OUT%"
echo === MOTHERBOARD - want Asus X870E MAX GAMING WIFI7 === >> "%OUT%"
reg query "%HW%\BIOS" /v BaseBoardManufacturer >> "%OUT%" 2>nul
reg query "%HW%\BIOS" /v BaseBoardProduct >> "%OUT%" 2>nul
echo. >> "%OUT%"
echo === GRAPHICS CARD - want RX 7900 XT, memory about 0x500000000 which is 20 GB === >> "%OUT%"
reg query "%GPU%" /s /v DriverDesc >> "%OUT%" 2>nul
reg query "%GPU%" /s /v HardwareInformation.qwMemorySize >> "%OUT%" 2>nul
echo. >> "%OUT%"
echo === GRAPHICS CARD ID - want REV_CC, and SUBSYS ending in 1EAE which is XFX === >> "%OUT%"
reg query "%SYS%\Enum\PCI" /s /k /f "DEV_744C" >> "%OUT%" 2>nul
echo. >> "%OUT%"
echo === DRIVES - want Crucial, CT2000... === >> "%OUT%"
reg query "%SYS%\Services\disk\Enum" >> "%OUT%" 2>nul
echo. >> "%OUT%"
echo === SYSTEM AND TOTAL RAM - want about 64 GB === >> "%OUT%"
systeminfo >> "%OUT%" 2>nul

type "%OUT%"
echo.
echo Report saved to %OUT%
echo SSD usage and RAM brand cannot be read this way. Use CrystalDiskInfo and CPU-Z for those.
pause
