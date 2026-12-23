# windows-dualboot-clock-fix

Fixes Windows showing the wrong time after you boot into Linux on a dual-boot PC.

[![Download DualBootClockFix.ps1](https://img.shields.io/badge/Download-DualBootClockFix.ps1-2ea44f?style=for-the-badge)](https://github.com/kevinaboos/windows-dualboot-clock-fix/releases/latest/download/DualBootClockFix.ps1)

## Quick usage guide

Paste this into PowerShell, approve the administrator prompt, and then restart Windows once:

```powershell
irm https://github.com/kevinaboos/windows-dualboot-clock-fix/releases/latest/download/DualBootClockFix.ps1 -OutFile "$env:TEMP\DualBootClockFix.ps1"; powershell -ExecutionPolicy Bypass -File "$env:TEMP\DualBootClockFix.ps1"
```

To undo it, run the same line with `-Uninstall` added at the end.

## The problem

A PC has one hardware clock (the RTC), shared by every operating system on it. Linux stores UTC in it, but Windows assumes it holds local time. After a Linux session, Windows therefore starts with its clock off by your time zone's UTC offset (for example, 8 hours ahead in California in winter) and stays wrong until it happens to resync with an internet time server. After a Windows session, Linux has the same problem in reverse.

## What the script does

[`DualBootClockFix.ps1`](DualBootClockFix.ps1) is a single, self-contained PowerShell script that uses only tools built into Windows. It makes two changes:

1. **It makes Windows keep the hardware clock in UTC**, like Linux does, by setting the `RealTimeIsUniversal` registry value. The time is then right from the moment Windows starts, even offline, and Linux is no longer off after a Windows session either.
2. **It installs a scheduled task as a safety net.** The task, "Force Time Sync on boot", runs as SYSTEM at startup, at logon, and on resume from sleep or hibernation. It starts the Windows Time service, waits until the time server answers, forces a resync, and checks that the clock ends up within a second of the server.

## Usage

### 1. Check how Linux keeps the hardware clock

In Linux, run `timedatectl`. If it shows `RTC in local TZ: no`, Linux keeps the hardware clock in UTC (the default), and this script is the right fix.

If it shows `yes`, either switch Linux to UTC:

```sh
sudo timedatectl set-local-rtc 0
```

or install only the resync task by running the script with `-SkipUtcSetting` (see [Options](#options)).

### 2. Download and run the script

[![Download DualBootClockFix.ps1](https://img.shields.io/badge/Download-DualBootClockFix.ps1-2ea44f?style=for-the-badge)](https://github.com/kevinaboos/windows-dualboot-clock-fix/releases/latest/download/DualBootClockFix.ps1)

If your browser asks whether to keep the file, choose **Keep**. Then right-click the downloaded file, choose **Run with PowerShell** (on Windows 11 it can be under **Show more options**), and approve the administrator prompt. Or run it from PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File .\DualBootClockFix.ps1
```

The script test-runs the task once and shows the result.

### 3. Restart Windows once

Windows only reads the UTC setting while it boots, so restart once after installing. Use **Restart**, not Shut down: with Fast Startup on, Shut down doesn't fully restart Windows.

On that first boot the clock can still be off for a few seconds, because the hardware clock still holds local time from before the change. The task corrects it, and from then on Windows keeps the hardware clock in UTC.

## Checking that it works

Each run of the task appends to `C:\ProgramData\ClockSync\sync-clock.log`. After switching from Linux to Windows, look at the last few lines:

```powershell
Get-Content C:\ProgramData\ClockSync\sync-clock.log -Tail 3
```

A successful run looks like this:

```text
2026-12-23 12:39:23 -08:00 [+  0.1s] Started; system uptime 1768s.
2026-12-23 12:39:23 -08:00 [+  0.5s] In sync: offset from time.windows.com was +0.011s before the resync and +0.011s after; w32tm /resync returned 0x00000000.
```

The offset "before the resync" shows how far off the clock was when the task ran. Close to zero means the UTC setting works. An offset of several hours is expected on the first boot after installing (see step 3). After that, it means Windows still read the hardware clock as local time and the task had to correct it.

## Options

Pass these to the script on the command line, for example `powershell -ExecutionPolicy Bypass -File .\DualBootClockFix.ps1 -Uninstall`.

| Option | What it does |
| --- | --- |
| *(none)* | Installs both changes. Running it again updates an existing install. |
| `-SkipUtcSetting` | Installs only the resync task and leaves `RealTimeIsUniversal` as it is. |
| `-Uninstall` | Removes the task and its folder and puts `RealTimeIsUniversal` back the way it was before the first install. Restart afterwards. |

## What gets installed

- The registry value `HKLM\SYSTEM\CurrentControlSet\Control\TimeZoneInformation\RealTimeIsUniversal` = `1` (DWORD), unless you use `-SkipUtcSetting`.
- The scheduled task `\Force Time Sync on boot`, which runs as SYSTEM. Its triggers are startup, logon of any user, and resume from sleep or hibernation (System log, `Microsoft-Windows-Power-Troubleshooter` event 1). It has no battery or idle conditions and a 20-minute time limit.
- The folder `C:\ProgramData\ClockSync`. SYSTEM runs the script in it, so only SYSTEM and Administrators can change its contents. It holds:
  - `Sync-Clock.ps1`, the script the task runs.
  - `sync-clock.log`, which gets a few lines per run and is trimmed once it passes 1 MB.
  - `previous-RealTimeIsUniversal.txt`, the value from before the install, which `-Uninstall` restores.

## How the resync works

At boot, a scheduled task usually runs before the network is up and before the Windows Time service has started, so a plain `w32tm /resync` at startup fails. `Sync-Clock.ps1` handles that:

1. It starts the Windows Time service.
2. It polls the first server in the Windows Time `NtpServer` list with `w32tm /stripchart` until the server answers. It polls every 2 seconds for the first minute, then backs off to every 30 seconds.
3. It runs `w32tm /resync /rediscover`, which also re-resolves the server in case Windows Time gave up while the network was down.
4. It measures the offset again and stops once the clock is within 1 second of the server. Otherwise it retries for up to 15 minutes.

All waiting uses a monotonic stopwatch, because the resync itself can make the wall clock jump by hours.

## Notes

- **Is `RealTimeIsUniversal` safe?** Microsoft doesn't document it, but it is the long-standing dual-boot fix that the Arch and Gentoo wikis describe, and people have used it on Windows 10 and 11 for years. If it ever misbehaves, the resync task still corrects the clock.
- **Why not make Linux use local time instead?** That works too (`timedatectl set-local-rtc 1`), but systemd warns that the mode "cannot be fully supported" and causes problems with time zone changes and daylight saving time. Keeping the hardware clock in UTC is the more robust choice.
- **"Set time automatically" needs to be on** (Settings > Time & language > Date & time) for the task to resync. The script warns you if it is off.
- **The firmware shows UTC.** Your BIOS/UEFI setup screen shows the hardware clock in UTC from now on.

## Requirements

Windows 10 or 11 and an administrator account. The script uses only built-in tools: Windows PowerShell 5.1, `w32tm`, `icacls`, and Task Scheduler. It has been tested on Windows 11 25H2.

## License

[MIT](LICENSE)
