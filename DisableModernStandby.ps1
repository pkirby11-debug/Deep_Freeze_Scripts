#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Turns off Modern Standby (S0 Low Power Idle) so the machine uses classic sleep
    (S3) or no sleep at all, and checks the result with powercfg /a. Only changes the
    machine when Deep Freeze reports it THAWED.

.DESCRIPTION
    Modern Standby keeps the PC "connected" while asleep. On desktops it is a common
    cause of machines that stop responding, drop off the Deep Freeze console, or come
    back from sleep with no network (HangDiagnostics.ps1 flags it). This script sets

        HKLM\SYSTEM\CurrentControlSet\Control\Power  PlatformAoAcOverride = 0 (DWORD)

    which is the supported switch on Windows 10 2004 and later and Windows 11.
    It takes effect AFTER A RESTART. Until then powercfg /a still lists S0.

    Deep Freeze: a frozen machine throws the registry change away at the next
    restart, so the script makes NO change while frozen (exit 3). Thaw the machine
    (or run it in the maintenance window), run this, then restart while still thawed.

    What happens when it runs:
      1. Reads the Deep Freeze state. Frozen = stop (exit 3).
      2. Reads powercfg /a. If the machine doesn't use Modern Standby and the value
         isn't set, there is nothing to do (exit 0).
      3. Sets PlatformAoAcOverride = 0 and reads it back.
      4. Reports that a restart is needed, or restarts with a 2-minute warning
         (-Restart).
      Run it again after the restart to confirm: if the value is set, the machine has
      restarted since, and powercfg /a STILL shows S0, the firmware or Windows build
      ignores the override (exit 1). Some newer desktops have no S3 in firmware; on
      those, turning Modern Standby off means the PC no longer sleeps, only hibernates
      (powercfg /a shows it). For desktops that must stay reachable, that is fine.

    Exit codes: 0 = Modern Standby off, or turned off and waiting for a restart,
                    or this device doesn't use it
                1 = failed, or the override is set but Windows ignores it
                3 = machine FROZEN (no change made), or -Revert while frozen
    Log: %ProgramData%\DeepFreezeScripts\Logs\DisableModernStandby.log

.PARAMETER Restart
    Restart the machine (2-minute warning) when the change needs one.

.PARAMETER Revert
    Remove PlatformAoAcOverride, giving Modern Standby back after a restart.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\DisableModernStandby.ps1
    Turns Modern Standby off; restart the machine (thawed) afterwards.
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\DisableModernStandby.ps1 -Restart
    Turns it off and restarts in 2 minutes if needed.
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\DisableModernStandby.ps1 -Revert
#>
# No [CmdletBinding()] on purpose: deployment consoles sometimes pass extra text as
# script arguments. A plain param block puts anything it doesn't recognise in $args.
param(
    [switch]$Restart,
    [switch]$Revert
)

# Keep registry access in 64-bit space: relaunch if a 32-bit agent started us.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess -and $PSCommandPath) {
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if ($Restart) { $relaunchArgs += '-Restart' }
    if ($Revert)  { $relaunchArgs += '-Revert' }
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" @relaunchArgs
    exit $LASTEXITCODE
}

$DataDir   = Join-Path $env:ProgramData 'DeepFreezeScripts'
$LogDir    = Join-Path $DataDir 'Logs'
$StateFile = Join-Path $DataDir 'DisableModernStandby.state.json'
$PowerKey  = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'
$ValueName = 'PlatformAoAcOverride'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'DisableModernStandby.log') -Append | Out-Null
if ($args.Count -gt 0) { Write-Warning "Ignoring unexpected arguments: $($args -join ' ')" }

function Stop-Script([int]$Code) {
    Stop-Transcript | Out-Null
    exit $Code
}

# Returns Frozen, Thawed, NotInstalled or Unknown. (Same check as WindowsUpdateMaintenance.ps1.)
function Get-DeepFreezeState {
    $dfc = @("$env:SystemRoot\SysWOW64\DFC.exe", "$env:SystemRoot\System32\DFC.exe") |
           Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($dfc) {
        & $dfc get /ISFROZEN *> $null
        switch ($LASTEXITCODE) { 1 { return 'Frozen' } 0 { return 'Thawed' } default { return 'Unknown' } }
    }
    if (Get-Service -Name DFServ -ErrorAction SilentlyContinue) { return 'Unknown' }   # Deep Freeze present, no DFC
    return 'NotInstalled'
}

# Runs powercfg /a and returns the "available" lines, the full text, and whether S0 is in use.
# The first block of output (up to the first blank line) is what the machine CAN use now.
function Get-SleepStates {
    $out = @(& powercfg.exe /a 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw "powercfg /a failed (exit $LASTEXITCODE): $($out -join ' ')" }
    $available = @()
    foreach ($line in $out) {
        if ([string]::IsNullOrWhiteSpace($line)) { if ($available.Count -gt 0) { break } else { continue } }
        $available += $line
    }
    [pscustomobject]@{
        Available = $available
        All       = $out
        S0Active  = (($available -join "`n") -match 'S0 Low Power Idle|\bS0\b')
    }
}

function Write-SleepStates($States, [string]$Heading) {
    Write-Host "`n$Heading (powercfg /a):" -ForegroundColor Cyan
    $States.All | ForEach-Object { Write-Host "  $_" }
}

function Get-Override {
    (Get-ItemProperty -Path $PowerKey -Name $ValueName -ErrorAction SilentlyContinue).$ValueName
}

function Invoke-Restart([string]$Why) {
    Write-Host "Restarting in 2 minutes ($Why)." -ForegroundColor Yellow
    # p:2:4 = Operating System: Reconfiguration (Planned). Shows up as such in HangDiagnostics.
    & shutdown.exe /r /t 120 /d p:2:4 /c "Applying a power setting (Modern Standby off). This PC restarts in 2 minutes."
    if ($LASTEXITCODE -ne 0) { Write-Warning "shutdown.exe failed (exit $LASTEXITCODE). Restart the machine yourself." }
}

Write-Host "Disable Modern Standby started $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') on $env:COMPUTERNAME"
$dfState = Get-DeepFreezeState
Write-Host "Deep Freeze state: $dfState"
$lastBoot = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).LastBootUpTime
Write-Host "Last boot: $lastBoot"

if ($dfState -eq 'Frozen') {
    Write-Warning 'Machine is FROZEN: the registry change would be lost at the next restart. No change made. Thaw it (or run this in the maintenance window) and run again.'
    try { Write-SleepStates (Get-SleepStates) 'Current sleep states' } catch { }
    Stop-Script 3
}
if ($dfState -eq 'Unknown') {
    Write-Warning 'Deep Freeze is installed but its state could not be read. Continuing; if the machine is frozen the change will be lost at restart.'
}

try {
    $before   = Get-SleepStates
    $override = Get-Override
    Write-SleepStates $before 'Sleep states now'
    Write-Host "`n$ValueName = $(if ($null -eq $override) { '(not set)' } else { $override })"
}
catch {
    Write-Warning "Could not read the current power state: $($_.Exception.Message)"
    Stop-Script 1
}

# ==========================================================================================
# Revert
# ==========================================================================================
if ($Revert) {
    if ($null -eq $override) {
        Write-Host "$ValueName is not set; Modern Standby is at the hardware default. Nothing to do." -ForegroundColor Green
        Stop-Script 0
    }
    try {
        Remove-ItemProperty -Path $PowerKey -Name $ValueName -ErrorAction Stop
        Remove-Item $StateFile -Force -ErrorAction SilentlyContinue
        Write-Host "Removed $ValueName. Modern Standby comes back (if the hardware supports it) after a restart." -ForegroundColor Green
    }
    catch {
        Write-Warning "Could not remove ${ValueName}: $($_.Exception.Message)"
        Stop-Script 1
    }
    if ($Restart) { Invoke-Restart 'Modern Standby restored' }
    else { Write-Host 'A RESTART is required (while thawed).' -ForegroundColor Yellow }
    Stop-Script 0
}

# ==========================================================================================
# Already off: confirm it actually took
# ==========================================================================================
if ($override -eq 0) {
    if (-not $before.S0Active) {
        Write-Host "`nModern Standby is OFF ($ValueName = 0, powercfg /a no longer lists S0)." -ForegroundColor Green
        Stop-Script 0
    }
    # Set, but S0 still active: either waiting for a restart, or Windows ignores it.
    $setAt = $null
    if (Test-Path $StateFile) { try { $setAt = [datetime](Get-Content $StateFile -Raw | ConvertFrom-Json).SetAt } catch { } }
    if ($setAt -and $lastBoot -and $lastBoot -gt $setAt) {
        Write-Warning "$ValueName = 0 was set $setAt and the machine has restarted since ($lastBoot), but powercfg /a still lists S0. This firmware or Windows build ignores the override; check for a BIOS setting (often 'Sleep mode' / 'Modern Standby' / 'S3') instead."
        Stop-Script 1
    }
    Write-Host "`n$ValueName is already 0. powercfg /a still lists S0 because the machine has not restarted since it was set." -ForegroundColor Yellow
    if ($Restart) { Invoke-Restart 'Modern Standby off' }
    else { Write-Host 'A RESTART is required (while thawed).' -ForegroundColor Yellow }
    Stop-Script 0
}

# ==========================================================================================
# Not in use: nothing to change
# ==========================================================================================
if (-not $before.S0Active) {
    Write-Host "`nThis device does not use Modern Standby (no S0 in powercfg /a). Nothing to change." -ForegroundColor Green
    Stop-Script 0
}

# ==========================================================================================
# Turn it off
# ==========================================================================================
Write-Host "`nModern Standby (S0 Low Power Idle) is in use. Turning it off..."
try {
    New-ItemProperty -Path $PowerKey -Name $ValueName -Value 0 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
    $check = Get-Override
    if ($check -ne 0) { throw "read back '$check' instead of 0" }
    Write-Host "  $ValueName = 0" -ForegroundColor Green
    [pscustomobject]@{ SetAt = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
}
catch {
    Write-Warning "Could not set ${ValueName}: $($_.Exception.Message)"
    Stop-Script 1
}

# S3 shows under "not available" while S0 is on; firmware without S3 leaves only hibernate.
# Look only at the line right after "Standby (S3)": other states list their own firmware reasons.
$s3Reason = ''
for ($i = 0; $i -lt $before.All.Count - 1; $i++) {
    if ($before.All[$i] -match 'Standby \(S3\)' -and $before.Available -notcontains $before.All[$i]) { $s3Reason = $before.All[$i + 1]; break }
}
if ($s3Reason -match 'firmware') {
    Write-Warning 'powercfg says the firmware does not offer Standby (S3). After the restart this desktop will not sleep at all, only hibernate. That is fine for machines that must stay reachable from the console.'
}

Write-Host "`nDone. The change takes effect after a RESTART. Restart while the machine is still thawed, then run this again to confirm (powercfg /a should no longer list S0)." -ForegroundColor Yellow
if ($dfState -ne 'NotInstalled') {
    Write-Host 'Keep the machine thawed until it has restarted, or Deep Freeze undoes the change.' -ForegroundColor Yellow
}
if ($Restart) { Invoke-Restart 'Modern Standby off' }
Stop-Script 0
