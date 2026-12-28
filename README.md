# PC check

Scripts to check a Windows PC before you pay for it: are the parts the ones in the listing, how much was the SSD used, and does anything look faked?

They use only what comes with Windows 10 and 11. They install nothing and change no settings. Each one saves a report on the Desktop. Only the SSD speed test writes more than that: 4 GB of temporary files, which it deletes.

| Script | What it does | When to run it |
|---|---|---|
| `check-pc.ps1` | Compares the parts with the listing: `OK`, `CHECK` or `BAD` | First, always |
| `check-tamper.ps1` | Looks for faked details and gives a rough percentage | Second |
| `check-gpu-load.ps1` | Keeps the graphics card busy for a minute, tests its memory, and watches heat and speed | Third |
| `check-ssd-speed.ps1` | Measures the SSD's real read and write speed. Writes only 4 GB | Fourth |
| `check-basic.ps1` | Lists the parts without judging them | Only if `check-pc.ps1` does not work |
| `check-cmd.cmd` | Shows the main part names without PowerShell | Only if PowerShell does not work |

The expected parts are written inside the scripts. On any other PC, `BAD` results are normal.

## Run it

1. Right-click Start and choose **Terminal (Admin)**. On Windows 10 it is **Windows PowerShell (Admin)**.
2. Download the scripts:

   ```powershell
   cd $env:TEMP
   $u = 'https://raw.githubusercontent.com/VagifMammadaliyev/pc-check/master'
   'check-pc.ps1','check-tamper.ps1','check-gpu-load.ps1','check-ssd-speed.ps1','check-basic.ps1','check-cmd.cmd' | % { curl.exe -fLO "$u/$_" }
   ```

3. Run the four main ones:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\check-pc.ps1
   powershell -NoProfile -ExecutionPolicy Bypass -File .\check-tamper.ps1
   powershell -NoProfile -ExecutionPolicy Bypass -File .\check-gpu-load.ps1
   powershell -NoProfile -ExecutionPolicy Bypass -File .\check-ssd-speed.ps1
   ```

4. Backups, only if needed:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\check-basic.ps1
   .\check-cmd.cmd
   ```

**"Running scripts is disabled on this system"?** Some changed versions of Windows block scripts. This form still works, with any of the script names:

```powershell
powershell -NoProfile -Command "iex (Get-Content .\check-pc.ps1 -Raw)"
```

**Pirated or "lite" Windows?** Parts such as the antivirus are often removed. The scripts skip what is missing and show `UNKNOWN` or `SKIP`.

**No internet there?** Copy the six files to a USB stick first. In the terminal, type `cd D:\` (use the stick's letter) and start from step 3.

## Read the results

**`check-pc.ps1`** ends with a summary:

- `OK`: matches the listing.
- `CHECK`: probably fine, but read the note under it.
- `BAD`: does not match. Ask the seller before you pay.
- `UNKNOWN`: Windows did not give the information. This is not a sign of cheating.

**`check-tamper.ps1`** shows what it compared for every check, so you can judge it yourself:

- `PASS`: nothing wrong found.
- `FLAG`: look at it. It also shows a harmless reason and how to check by hand.
- `INFO`: for reading only, not scored.
- `SKIP`: could not be read, not scored.

The percentage at the end is a rough score, not proof. **Check every flag by hand before you accuse anyone.** `Secure Boot`, `Virus protection` and `Event log` flags are common on honest PCs.

**`check-gpu-load.ps1`** works like a heavy game. Loud fans are normal. While it runs, watch the screen for flashing, coloured dots or lines, and listen for rattling.

- `Stability` and `Memory` must be `OK`. If one is `BAD`, run it again. If it is `BAD` twice, do not accept the card.
- `Temperature`: the hottest spot should stay under 95 C. A gap of 30 C or more to the core can mean old thermal paste.
- For a better heat test, add `-Seconds 180` to the command.

For an RX 7900 XT it also shows the measured numbers next to what AMD promises.

It shows how healthy the card is now. Graphics cards do not record how long they were used.

**`check-ssd-speed.ps1`** shows the measured speed next to what Crucial promises.

- 8,000 MB/s or more when reading proves that the drive is Gen5 and sits in the Gen5 slot.
- 5,000 to 7,400 MB/s is Gen4 speed. Ask the seller to move the drive to the Gen5 slot.
- 4 GB of writing is about 0.0003% of what the drive is rated for.

## Take the reports with you

Every script saves its full output in a file on the Desktop, with more technical detail than the screen shows. To join them into one file, `all-reports.txt`:

```powershell
$d = [Environment]::GetFolderPath('Desktop'); Get-Content "$d\pc-*report*.txt" -Encoding UTF8 | Set-Content "$d\all-reports.txt" -Encoding UTF8
```

To have Claude check them:

- **With your own laptop:** copy the file over with a USB stick and give Claude its location.
- **With only a phone:** before you leave home, type `/remote-control` in Claude Code. The same chat then opens in the Claude app on your phone, and you can send photos and files there ([how it works](https://code.claude.com/docs/en/remote-control)). The computer at home must stay on, awake and online, with the session open. Send clear photos of each RESULT table, and of everything marked BAD, CHECK or FLAG.

Do not sign in to your email or chat accounts on this PC: a pirated Windows can contain programs that steal passwords.

## Check in the BIOS (by hand)

Scripts cannot run in the BIOS. You read it yourself, which takes about two minutes. It is the best second opinion, because it does not use the seller's Windows.

1. Restart the PC and keep pressing `Del` or `F2` until the BIOS opens.
2. The first screen on an Asus board (EZ Mode) shows the most important parts. Compare them with the report:

   | In the BIOS | Should be |
   |---|---|
   | Motherboard, at the top | The same name as in the report |
   | Processor | AMD Ryzen 9 9950X |
   | Memory | 64 GB, two sticks of 32 GB |
   | Memory profile (EXPO, sometimes DOCP) | 6000, with timings starting with 30, such as 30-36-36. That first number is the "CL30" |
   | Storage | Crucial, a name starting with `CT2000` |
   | Processor temperature | Steady, not climbing quickly |

3. Take a photo of the screen.
4. Leave **without saving**: press `Esc` or choose Exit, then discard changes.

The graphics card is often not listed there. Check its sticker instead.

## Check by eye

Software cannot see these:

- **Power supply:** read the label on the unit (brand, 850W, 80+ Gold).
- **Cooler:** the name on the box. The pump and all fans run, with no rattling.
- **Graphics card:** XFX sticker and serial number, no dust in the fins, no worn screws. The monitor cable goes into the card, not the motherboard.
- **Ports:** try the USB ports on the front and back, WiFi and sound.
- **Paperwork:** boxes, and a receipt with exact models and serial numbers.

## Check with Linux (strongest check)

A Linux USB stick ignores the installed Windows completely. Start the PC from it (`F8` opens the boot menu on Asus boards), choose "Try" and not "Install", then open a terminal:

```bash
lscpu | grep -E 'Model name|^CPU\(s\)|CPU family|Model:'
sudo dmidecode -t baseboard | grep -E 'Manufacturer|Product'
sudo dmidecode -t memory | grep -E 'Size|Part Number|Configured Memory Speed'
lspci -nn | grep -Ei 'vga|display|non-volatile'
sudo smartctl -a /dev/nvme0
```

What you want to see:

- **Processor:** 9950X, 32 CPUs, family 26, model 68.
- **Graphics card:** `[1002:744c] (rev cc)`, which is the RX 7900 XT.
- **SSD:** `c0a9:560a`, which is the Crucial P510.
- **SSD usage:** `Data Units Written` and `Power On Hours`.

If `smartctl` is missing, install it with `sudo apt install smartmontools`, or open the Disks app and choose "SMART Data".

## After you buy it

1. In the BIOS, choose **Load Optimized Defaults**, then turn EXPO on for the RAM.
2. Update the BIOS with the file from the board's page on asus.com.
3. Install your own system and let it **erase the whole disk**.
4. Delete the reports and scripts from the old Windows, if you keep it.

## Privacy

The reports contain serial numbers. Do not upload them to a public repo.
