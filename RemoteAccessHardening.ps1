#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Hardens off-site (non-domain, non-Intune) machines against remote sessions that
    connect and then drop instantly, for RDP and the Deep Freeze Cloud remote control.

.DESCRIPTION
    Fixes the usual causes of a remote session that connects and then drops at once
    on machines that no GPO or Intune policy manages:

      1. Check that this Windows edition can host RDP (Home cannot)
      2. Turn off the WDDM display driver for RDP sessions (black screen / drop)
      3. Force RDP to TCP only (UDP transport is a common cause of drops)
      4. Turn on RDP keep-alives so idle relay connections are not cut
      5. Keep the machine awake on AC power (no sleep, no hibernate)
      6. Turn off Modern Standby, if the hardware uses it (the agent looks online
         while the session is suspended). Skip with -SkipModernStandby.

    Run it while the machine is THAWED, then reboot. A frozen machine undoes every
    change at reboot. If Deep Freeze's DFC.exe is found, the script checks this and
    warns. WDDM and Modern Standby changes need a reboot before they take effect.

    Settings are written to the same policy keys a GPO would use. That is safe here
    because these machines get no GPO, and those keys win over local settings.

    Every step runs even if an earlier one fails, and the result is summarised.

    Exit codes: 0 = all steps succeeded
                1 = one or more steps failed
                3 = all steps succeeded, but the machine is FROZEN (changes will revert)
    Log: %ProgramData%\DeepFreezeScripts\Logs\RemoteAccessHardening.log

.PARAMETER SkipModernStandby
    Leave Modern Standby alone. Use this if a laptop must sleep normally on battery.
    Note: a device whose firmware has no S3 sleep cannot sleep at all once Modern
    Standby is off; it hibernates or stays on instead.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RemoteAccessHardening.ps1
#>
# No [CmdletBinding()] on purpose: deployment consoles sometimes pass extra text as
# script arguments (for example the whole 'powershell.exe ... -File' command line).
# A plain param block puts anything it doesn't recognise in $args, which is logged and
# ignored, instead of failing with "A positional parameter cannot be found".
param(
    [switch]$SkipModernStandby
)

# The policy keys live under HKLM\SOFTWARE, so a 32-bit agent must relaunch in 64-bit PowerShell.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if ($SkipModernStandby) { $relaunchArgs += '-SkipModernStandby' }
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" @relaunchArgs
    exit $LASTEXITCODE
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'RemoteAccessHardening.log') -Append | Out-Null

if ($args.Count -gt 0) {
    Write-Warning "Ignoring unexpected arguments: $($args -join ' ')"
    Write-Warning 'Leave the deployment tool''s parameters/arguments box empty (or use only -SkipModernStandby).'
}

$TsPolicy  = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
$PowerKey  = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'
$script:Failed         = @()
$script:RebootRequired = $false
$isFrozen              = $false

function Invoke-Step {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Action)
    Write-Host "`n$Name..." -ForegroundColor Cyan
    try {
        & $Action
        Write-Host '[SUCCESS]' -ForegroundColor Green
    }
    catch {
        Write-Warning "[FAILED] $($_.Exception.Message)"
        $script:Failed += $Name
    }
}

function Set-DwordValue {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$Value)
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force -ErrorAction Stop | Out-Null }
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType DWord -Force -ErrorAction Stop | Out-Null
    Write-Host "  $Name = $Value"
}

function Invoke-PowerCfg {
    param([Parameter(Mandatory)][string[]]$Arguments, [Parameter(Mandatory)][string]$Description)
    $output = & powercfg.exe @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "$Description failed (exit $LASTEXITCODE): $output" }
    Write-Host "  $Description"
}

# --- Deep Freeze state (informational) ----------------------------------------------
# DFC.exe is the Deep Freeze command-line tool. 'DFC get /ISFROZEN' exits 1 when frozen
# and 0 when thawed. If it isn't present (or behaves differently on this agent), skip.
$dfc = @("$env:SystemRoot\SysWOW64\DFC.exe", "$env:SystemRoot\System32\DFC.exe") |
       Where-Object { Test-Path $_ } | Select-Object -First 1
if ($dfc) {
    & $dfc get /ISFROZEN *> $null
    if ($LASTEXITCODE -eq 1) {
        $isFrozen = $true
        Write-Warning 'Deep Freeze reports this machine is FROZEN. These changes will be lost at the next reboot. Thaw it and run again.'
    }
    elseif ($LASTEXITCODE -eq 0) { Write-Host 'Deep Freeze reports this machine is thawed.' -ForegroundColor Green }
    else { Write-Host "Could not determine Deep Freeze state (DFC exit $LASTEXITCODE)." }
}
else {
    Write-Host 'DFC.exe not found; skipping the frozen/thawed check.'
}

# --- 1. Edition check -----------------------------------------------------------------
Invoke-Step '1/6 Checking that this Windows edition can host RDP' {
    $edition = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop).EditionID
    Write-Host "  Edition: $edition"
    if ($edition -like 'Core*') {
        throw "Windows Home ('$edition') cannot accept RDP connections. Upgrade to Pro/Enterprise or use the Faronics remote control only."
    }
}

# --- 2. WDDM ------------------------------------------------------------------------
Invoke-Step '2/6 Turning off the WDDM display driver for RDP sessions' {
    Set-DwordValue -Path $TsPolicy -Name 'fEnableWddmDriver' -Value 0
    $script:RebootRequired = $true
}

# --- 3. TCP only ----------------------------------------------------------------------
Invoke-Step '3/6 Forcing RDP to use TCP only' {
    # 'Select RDP transport protocols': 0 = UDP and TCP, 1 = TCP only, 2 = either
    Set-DwordValue -Path $TsPolicy -Name 'SelectTransport' -Value 1
}

# --- 4. Keep-alives -------------------------------------------------------------------
Invoke-Step '4/6 Turning on RDP keep-alives (every 1 minute)' {
    Set-DwordValue -Path $TsPolicy -Name 'KeepAliveEnable'   -Value 1
    Set-DwordValue -Path $TsPolicy -Name 'KeepAliveInterval' -Value 1
}

# --- 5. Stay awake on AC --------------------------------------------------------------
Invoke-Step '5/6 Keeping the machine awake on AC power' {
    Invoke-PowerCfg -Arguments '/change', 'standby-timeout-ac', '0'   -Description 'Sleep = Never (AC)'
    Invoke-PowerCfg -Arguments '/change', 'hibernate-timeout-ac', '0' -Description 'Hibernate = Never (AC)'
}

# --- 6. Modern Standby ----------------------------------------------------------------
if ($SkipModernStandby) {
    Write-Host "`n6/6 Modern Standby: skipped (-SkipModernStandby)." -ForegroundColor Yellow
}
else {
    Invoke-Step '6/6 Turning off Modern Standby (if this hardware uses it)' {
        $current = (Get-ItemProperty -Path $PowerKey -Name 'PlatformAoAcOverride' -ErrorAction SilentlyContinue).PlatformAoAcOverride
        if ($current -eq 0) {
            Write-Host '  Already turned off (PlatformAoAcOverride = 0).'
            return
        }

        # The first block of 'powercfg /a' lists the sleep states that are AVAILABLE.
        $available = @()
        foreach ($line in (powercfg.exe /a)) {
            if ([string]::IsNullOrWhiteSpace($line)) { break }
            $available += $line
        }
        if (($available -join "`n") -match 'S0') {
            Write-Host '  Modern Standby (S0 Low Power Idle) detected.'
            Set-DwordValue -Path $PowerKey -Name 'PlatformAoAcOverride' -Value 0
            $script:RebootRequired = $true
        }
        else {
            Write-Host '  This device does not use Modern Standby; nothing to change.'
        }
    }
}

# --- Summary --------------------------------------------------------------------------
if ($script:RebootRequired) {
    Write-Host "`nA REBOOT is required for the WDDM and Modern Standby changes to take effect." -ForegroundColor Yellow
}

if ($script:Failed.Count -gt 0) {
    Write-Warning "`n$($script:Failed.Count) step(s) failed: $($script:Failed -join '; ')"
    $exitCode = 1
}
elseif ($isFrozen) {
    Write-Warning "`nAll steps succeeded, but the machine is FROZEN: the changes will revert at reboot."
    $exitCode = 3
}
else {
    Write-Host "`nAll steps succeeded." -ForegroundColor Green
    $exitCode = 0
}
Stop-Transcript | Out-Null
exit $exitCode
