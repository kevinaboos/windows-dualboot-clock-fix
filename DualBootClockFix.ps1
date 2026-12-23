<#
.SYNOPSIS
    Fixes the wrong clock in Windows after booting Linux on a dual-boot PC.

.DESCRIPTION
    THE PROBLEM
    Linux stores UTC in the PC's hardware clock, but Windows assumes the hardware clock holds local time. After a
    Linux session, Windows therefore starts with its clock off by your time zone's UTC offset (in California, for
    example, 8 hours ahead) and stays wrong until it happens to resync with an internet time server.

    WHAT THIS SCRIPT DOES
    1. It sets the RealTimeIsUniversal registry value so that Windows reads and writes the hardware clock as UTC,
       like Linux does. The time is then right from the moment Windows starts, even offline, and Linux also stops
       being off after a Windows session. Microsoft does not document this value, but dual-booters have relied on it
       for years.
    2. It installs a scheduled task, "Force Time Sync on boot", that runs as SYSTEM at startup, at logon, and on
       resume from sleep or hibernation. The task starts the Windows Time service, waits until the time server
       answers, forces a resync, and checks the result. Every run is logged to C:\ProgramData\ClockSync\sync-clock.log.

    BEFORE RUNNING IT
    In Linux, run `timedatectl`. "RTC in local TZ: no" means Linux keeps the hardware clock in UTC (the default), and
    this script is the right fix. If it says "yes", either switch Linux to UTC with `sudo timedatectl set-local-rtc 0`
    or run this script with -SkipUtcSetting.

    HOW TO RUN IT
    Right-click this file, choose "Run with PowerShell" (on Windows 11 it can be under "Show more options"), and
    approve the administrator prompt. Or, from PowerShell:
        powershell -ExecutionPolicy Bypass -File .\DualBootClockFix.ps1
    Then restart Windows once so the UTC setting takes effect. Use Restart, not Shut down: with Fast Startup on,
    Shut down does not fully restart Windows. On that first boot the clock can still be off for a few seconds until
    the task corrects it. After that it is right from power-on.

    HOW TO UNDO IT
        powershell -ExecutionPolicy Bypass -File .\DualBootClockFix.ps1 -Uninstall
    This removes the task and its folder and puts RealTimeIsUniversal back the way it was before the install.

.PARAMETER SkipUtcSetting
    Installs only the scheduled task and leaves RealTimeIsUniversal as it is.

.PARAMETER Uninstall
    Removes everything this script installed.

.LINK
    https://github.com/kevinaboos/windows-dualboot-clock-fix
#>
param(
    [switch] $SkipUtcSetting,
    [switch] $Uninstall
)

$TaskName = 'Force Time Sync on boot'
$InstallDir = Join-Path $env:ProgramData 'ClockSync'
$ScriptPath = Join-Path $InstallDir 'Sync-Clock.ps1'
$LogPath = Join-Path $InstallDir 'sync-clock.log'
# This file records the RealTimeIsUniversal value from before the first install, so that -Uninstall can restore it.
$PreviousValuePath = Join-Path $InstallDir 'previous-RealTimeIsUniversal.txt'
$TimeZoneKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\TimeZoneInformation'
$PowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    # The script relaunches itself elevated, and -NoExit keeps that window open so its output can be read.
    $arguments = @('-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($SkipUtcSetting) { $arguments += '-SkipUtcSetting' }
    if ($Uninstall) { $arguments += '-Uninstall' }
    try {
        Start-Process -FilePath $PowerShellExe -Verb RunAs -ArgumentList $arguments -ErrorAction Stop
    } catch {
        Write-Warning 'This script needs administrator rights. Approve the prompt, or run it from an administrator PowerShell.'
    }
    return
}

# The scheduled task runs this script. Install-ClockSync writes it to $ScriptPath.
$SyncScript = @'
<#
.SYNOPSIS
    Resyncs the system clock with the configured NTP server right after boot, logon, or resume.

.DESCRIPTION
    Windows shares the hardware clock with a dual-booted Linux install, so the time Windows reads at boot can be off
    by hours. The "Force Time Sync on boot" scheduled task runs this script as SYSTEM at startup, at logon, and on
    resume from sleep or hibernation. The script starts the Windows Time service, waits until the time server
    answers, forces a resync, and checks that the remaining offset is small. Each run appends to sync-clock.log next
    to this script. DualBootClockFix.ps1 installs and uninstalls it:
    https://github.com/kevinaboos/windows-dualboot-clock-fix
#>
param(
    # The longest time to keep waiting for the time server and retrying the resync.
    [int] $TimeoutSeconds = 900,
    # The largest remaining offset from the time server that counts as in sync.
    [double] $MaxOffsetSeconds = 1.0
)

$LogPath = Join-Path $PSScriptRoot 'sync-clock.log'
$W32tm = Join-Path $env:SystemRoot 'System32\w32tm.exe'
$Invariant = [Globalization.CultureInfo]::InvariantCulture
# Get-Date jumps whenever the resync steps the clock, so all waiting is timed with this monotonic stopwatch instead.
$Elapsed = [Diagnostics.Stopwatch]::StartNew()

function Write-Log([string] $Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss zzz} [+{1,5:0.0}s] {2}' -f (Get-Date), $Elapsed.Elapsed.TotalSeconds, $Message
    try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch { }
}

function Invoke-W32tm([string[]] $Arguments) {
    $lines = & $W32tm @Arguments 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = ($lines -join "`n") }
}

# Returns the first server in the Windows Time NtpServer list, without flags such as ",0x9".
function Get-NtpPeer {
    $servers = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters' -ErrorAction SilentlyContinue).NtpServer
    $first = @("$servers" -split '\s+' | Where-Object { $_ })[0]
    if ($first) { $first.Split(',')[0] } else { 'time.windows.com' }
}

# Returns this clock's offset from the peer in seconds, or $null if the peer does not answer.
function Get-PeerOffset([string] $Peer) {
    $result = Invoke-W32tm @('/stripchart', "/computer:$Peer", '/samples:1', '/dataonly')
    $match = [regex]::Match($result.Text, ',\s*([+-]?\d+(?:[.,]\d+)?)s\s*$', 'Multiline')
    if (-not $match.Success) { return $null }
    [double]::Parse($match.Groups[1].Value.Replace(',', '.'), $Invariant)
}

function Format-Offset($Seconds) {
    if ($null -eq $Seconds) { 'n/a' } else { $Seconds.ToString('+0.000;-0.000', $Invariant) + 's' }
}

# Returns $true once the Windows Time service is running. It is a delayed-start or trigger-start service, so at boot
# this script usually runs before it has started.
function Start-TimeService {
    if ((Get-Service -Name W32Time).Status -eq 'Running') { return $true }
    try {
        Start-Service -Name W32Time -ErrorAction Stop
        Write-Log 'Started the Windows Time service.'
        return $true
    } catch {
        Write-Log "Could not start the Windows Time service: $($_.Exception.Message)"
        return $false
    }
}

if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 1MB) {
    Set-Content -LiteralPath $LogPath -Value (Get-Content -LiteralPath $LogPath -Tail 2000) -Encoding UTF8
}

$uptimeMs = [int64][Environment]::TickCount
if ($uptimeMs -lt 0) { $uptimeMs += 4294967296 }
Write-Log ('Started; system uptime {0:0}s.' -f ($uptimeMs / 1000))

$null = Start-TimeService
$peer = Get-NtpPeer
$attempt = 0
$delay = 2
$loggedWait = $false
while ($true) {
    $before = Get-PeerOffset $peer
    if ($null -eq $before) {
        if (-not $loggedWait) {
            Write-Log "Waiting for $peer to answer."
            $loggedWait = $true
        }
    } elseif (Start-TimeService) {
        $attempt++
        $resync = Invoke-W32tm @('/resync', '/rediscover')
        $after = Get-PeerOffset $peer
        $summary = "offset from $peer was $(Format-Offset $before) before the resync and $(Format-Offset $after) after; " +
            "w32tm /resync returned 0x$($resync.ExitCode.ToString('X8'))"
        if ($null -ne $after -and [Math]::Abs($after) -le $MaxOffsetSeconds) {
            Write-Log "In sync: $summary."
            exit 0
        }
        Write-Log "Attempt $attempt is not in sync: $summary. w32tm output: $($resync.Text -replace '\s+', ' ')"
    }
    if ($Elapsed.Elapsed.TotalSeconds + $delay -ge $TimeoutSeconds) { break }
    Start-Sleep -Seconds $delay
    # Polling stays fast for the first minute, when the network usually comes up, and then backs off.
    if ($Elapsed.Elapsed.TotalSeconds -ge 60) { $delay = [Math]::Min($delay * 2, 30) }
}
Write-Log "Gave up after $([int] $Elapsed.Elapsed.TotalSeconds)s without getting the clock in sync."
exit 1
'@

function Get-TaskXml {
    $command = [Security.SecurityElement]::Escape($PowerShellExe)
    $arguments = [Security.SecurityElement]::Escape("-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`"")
    $description = [Security.SecurityElement]::Escape(
        'Resyncs the system clock with the internet time server at startup, at logon, and on resume from sleep or ' +
        'hibernation, because a dual-booted Linux install shares the hardware clock. ' +
        "Runs $ScriptPath, which logs to $LogPath. " +
        'Installed by DualBootClockFix.ps1 from https://github.com/kevinaboos/windows-dualboot-clock-fix.')
    @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>$description</Description>
  </RegistrationInfo>
  <Triggers>
    <BootTrigger>
      <Enabled>true</Enabled>
    </BootTrigger>
    <LogonTrigger>
      <Enabled>true</Enabled>
    </LogonTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT20M</ExecutionTimeLimit>
    <Priority>4</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$command</Command>
      <Arguments>$arguments</Arguments>
    </Exec>
  </Actions>
</Task>
"@
}

function Install-ClockSync {
    Write-Host 'Installing the dual-boot clock fix...'

    # SYSTEM runs the installed script, so only SYSTEM and Administrators may change anything in its folder.
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    $null = & icacls.exe $InstallDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX'
    if ($LASTEXITCODE -ne 0) { throw "icacls could not secure $InstallDir (exit code $LASTEXITCODE)." }
    Set-Content -LiteralPath $ScriptPath -Value $SyncScript -Encoding UTF8
    Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Xml (Get-TaskXml) -Force | Out-Null
    Write-Host "  Installed the scheduled task `"$TaskName`"."

    if ($SkipUtcSetting) {
        Write-Host '  Left RealTimeIsUniversal unchanged (-SkipUtcSetting).'
    } else {
        if (-not (Test-Path -LiteralPath $PreviousValuePath)) {
            $previous = (Get-ItemProperty -Path $TimeZoneKey -Name RealTimeIsUniversal -ErrorAction SilentlyContinue).RealTimeIsUniversal
            $record = if ($null -eq $previous) { 'absent' } else { "$previous" }
            Set-Content -LiteralPath $PreviousValuePath -Value $record -Encoding ASCII
        }
        New-ItemProperty -Path $TimeZoneKey -Name RealTimeIsUniversal -PropertyType DWord -Value 1 -Force | Out-Null
        Write-Host '  Set Windows to keep the hardware clock in UTC (RealTimeIsUniversal = 1).'
    }

    if ((Get-Service -Name W32Time).StartType -eq 'Disabled') {
        Set-Service -Name W32Time -StartupType Manual
        Write-Host '  Enabled the Windows Time service, which was disabled.'
    }
    $syncType = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters' -ErrorAction SilentlyContinue).Type
    if ($syncType -eq 'NoSync') {
        Write-Warning '"Set time automatically" is off, so Windows cannot resync. Turn it on in Settings > Time & language > Date & time.'
    }

    Write-Host '  Test-running the task...'
    $logLinesBefore = if (Test-Path -LiteralPath $LogPath) { @(Get-Content -LiteralPath $LogPath).Count } else { 0 }
    $lastRun = (Get-ScheduledTaskInfo -TaskName $TaskName -TaskPath '\').LastRunTime
    Start-ScheduledTask -TaskName $TaskName -TaskPath '\'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Seconds 1
        $info = Get-ScheduledTaskInfo -TaskName $TaskName -TaskPath '\'
        $running = (Get-ScheduledTask -TaskName $TaskName -TaskPath '\').State -eq 'Running'
    } while (($info.LastRunTime -eq $lastRun -or $running) -and $timer.Elapsed.TotalSeconds -lt 120)
    if (Test-Path -LiteralPath $LogPath) {
        Get-Content -LiteralPath $LogPath | Select-Object -Skip $logLinesBefore | ForEach-Object { Write-Host "    $_" }
    }
    if ($running) {
        Write-Host '  The test run is still waiting for the time server and keeps trying in the background.'
    } elseif ($info.LastTaskResult -eq 0) {
        Write-Host '  The test run succeeded.' -ForegroundColor Green
    } else {
        Write-Warning ('The test run failed with result 0x{0:X8}. See {1}.' -f $info.LastTaskResult, $LogPath)
    }

    Write-Host ''
    Write-Host 'Done.' -ForegroundColor Green
    if (-not $SkipUtcSetting) {
        Write-Host 'Restart Windows once (Restart, not Shut down) so the UTC setting takes effect. On that first boot'
        Write-Host 'the clock can still be off for a few seconds until the task corrects it.'
    }
    Write-Host "Every sync is logged to $LogPath."
}

function Uninstall-ClockSync {
    Write-Host 'Removing the dual-boot clock fix...'
    if (Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false
        Write-Host "  Removed the scheduled task `"$TaskName`"."
    }
    if (Test-Path -LiteralPath $PreviousValuePath) {
        $previous = "$(Get-Content -LiteralPath $PreviousValuePath -TotalCount 1)".Trim()
        if ($previous -eq 'absent') {
            Remove-ItemProperty -Path $TimeZoneKey -Name RealTimeIsUniversal -ErrorAction SilentlyContinue
        } else {
            New-ItemProperty -Path $TimeZoneKey -Name RealTimeIsUniversal -PropertyType DWord -Value ([int] $previous) -Force | Out-Null
        }
        Write-Host '  Put RealTimeIsUniversal back the way it was. Restart Windows for that to take effect.'
    } else {
        Write-Host '  Left RealTimeIsUniversal unchanged, because this script did not set it.'
    }
    if (Test-Path -LiteralPath $InstallDir) {
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Host "  Removed $InstallDir."
    }
    Write-Host 'Done.' -ForegroundColor Green
}

$ErrorActionPreference = 'Stop'
try {
    if ($Uninstall) { Uninstall-ClockSync } else { Install-ClockSync }
} catch {
    Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red
}
