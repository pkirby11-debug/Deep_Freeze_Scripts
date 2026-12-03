#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Hardens off-site (non-domain, non-Intune) machines against remote sessions that
    connect and then drop, for RDP and the Deep Freeze Cloud remote control, and
    records a diagnostic snapshot so you don't need hands-on access to read the logs.

.DESCRIPTION
    Fixes the usual causes of a remote session that connects and then drops or goes
    black, on machines that no GPO or Intune policy manages:

      1. Check that this Windows edition can host RDP (Home cannot)
      2. Turn off the WDDM display driver for RDP sessions (black screen / drop)
      3. Force RDP to TCP only (UDP can't pass through the Faronics web tunnel)
      4. Turn on RDP keep-alives so idle relay connections are not cut
      5. Log off EVERY current RDP session (active or disconnected) and set Windows
         to auto log off disconnected sessions (Faronics cuts sessions at 30 minutes;
         leftover sessions block or hang the next connection)
      6. Keep the machine awake on AC power and stop Windows powering down the
         network adapters (power management, Energy Efficient Ethernet, Wi-Fi
         power saving, USB selective suspend)
      7. Turn off Modern Standby, if the hardware uses it. Skip with -SkipModernStandby.
      8. Diagnostic snapshot (read-only): RDP state, sessions, recent disconnect
         reason codes and RDP transport errors, printed to the console output AND
         written to a separate file.

    Run it while the machine is THAWED, then reboot. A frozen machine undoes every
    change at reboot. If Deep Freeze's DFC.exe is found, the script checks this and
    warns. WDDM, NIC and Modern Standby changes need a reboot before they take effect.

    Settings are written to the same policy keys a GPO would use. That is safe here
    because these machines get no GPO, and those keys win over local settings.

    Every step runs even if an earlier one fails, and the result is summarised.

    Exit codes: 0 = all steps succeeded
                1 = one or more steps failed
                3 = all steps succeeded, but the machine is FROZEN (changes will revert)
    Logs: %ProgramData%\DeepFreezeScripts\Logs\RemoteAccessHardening.log  (transcript)
          %ProgramData%\DeepFreezeScripts\Logs\RemoteAccessDiag.txt       (snapshot)
    Note: on a frozen machine these log files are also lost at reboot unless
    %ProgramData%\DeepFreezeScripts sits in a ThawSpace or excluded location.

.PARAMETER SkipModernStandby
    Leave Modern Standby alone. Use this if a laptop must sleep normally on battery.

.PARAMETER DisconnectedSessionMinutes
    How long a disconnected RDP session is kept before Windows logs it off.
    Default 15. Long enough to reconnect after a dropped session, short enough
    that orphans don't pile up.

.PARAMETER DiagnosticsOnly
    Make no changes; only run the diagnostic snapshot (step 8). Use this to
    check a machine remotely before or after the fix.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RemoteAccessHardening.ps1
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RemoteAccessHardening.ps1 -DiagnosticsOnly
#>
# No [CmdletBinding()] on purpose: deployment consoles sometimes pass extra text as
# script arguments. A plain param block puts anything it doesn't recognise in $args,
# which is logged and ignored, instead of failing.
param(
    [switch]$SkipModernStandby,
    [int]$DisconnectedSessionMinutes = 15,
    [switch]$DiagnosticsOnly
)

# The policy keys live under HKLM\SOFTWARE, so a 32-bit agent must relaunch in 64-bit PowerShell.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    if (-not $PSCommandPath) {
        Write-Warning 'Running in 32-bit PowerShell without a script path; cannot relaunch as 64-bit. Policy writes may land in WOW6432Node.'
    }
    else {
        $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
        if ($SkipModernStandby)     { $relaunchArgs += '-SkipModernStandby' }
        if ($DiagnosticsOnly)       { $relaunchArgs += '-DiagnosticsOnly' }
        $relaunchArgs += @('-DisconnectedSessionMinutes', $DisconnectedSessionMinutes)
        & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" @relaunchArgs
        exit $LASTEXITCODE
    }
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'RemoteAccessHardening.log') -Append | Out-Null

if ($args.Count -gt 0) {
    Write-Warning "Ignoring unexpected arguments: $($args -join ' ')"
}

$TsPolicy  = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
$TsServer  = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$RdpTcp    = "$TsServer\WinStations\RDP-Tcp"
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

function Get-RegValue {
    param([string]$Path, [string]$Name)
    $v = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
    if ($null -eq $v) { '(not set)' } else { $v }
}

# Parses qwinsta into objects using the header's column positions.
# (A disconnected session has a blank SESSIONNAME, so splitting on spaces is unreliable.)
function Get-Sessions {
    $out = @(qwinsta 2>$null)
    if ($out.Count -lt 2) { return }
    $hdr  = $out[0]
    $uPos = $hdr.IndexOf('USERNAME')
    $sPos = $hdr.IndexOf('STATE')
    if ($uPos -lt 1 -or $sPos -le $uPos) { throw "Unexpected qwinsta header: $hdr" }
    foreach ($line in ($out | Select-Object -Skip 1)) {
        if ($line.Length -le $sPos) { continue }
        $mid = $line.Substring($uPos, $sPos - $uPos).Trim() -split '\s+'
        if ($mid[-1] -notmatch '^\d+$') { continue }
        [pscustomobject]@{
            Raw     = $line.TrimEnd()
            Current = $line.StartsWith('>')
            Name    = $line.Substring(1, $uPos - 1).Trim()
            User    = if ($mid.Count -gt 1) { ($mid[0..($mid.Count - 2)] -join ' ') } else { '' }
            Id      = [int]$mid[-1]
            State   = ($line.Substring($sPos).Trim() -split '\s+')[0]
        }
    }
}

# --- Deep Freeze state (informational) ----------------------------------------------
$dfc = @("$env:SystemRoot\SysWOW64\DFC.exe", "$env:SystemRoot\System32\DFC.exe") |
       Where-Object { Test-Path $_ } | Select-Object -First 1
if ($dfc) {
    & $dfc get /ISFROZEN *> $null
    if ($LASTEXITCODE -eq 1) {
        $isFrozen = $true
        Write-Warning 'Deep Freeze reports this machine is FROZEN. Changes will be lost at the next reboot. Thaw it and run again.'
    }
    elseif ($LASTEXITCODE -eq 0) { Write-Host 'Deep Freeze reports this machine is thawed.' -ForegroundColor Green }
    else { Write-Host "Could not determine Deep Freeze state (DFC exit $LASTEXITCODE)." }
}
else {
    Write-Host 'DFC.exe not found; skipping the frozen/thawed check.'
}

if (-not $DiagnosticsOnly) {

    # --- 1. Edition check -------------------------------------------------------------
    Invoke-Step '1/8 Checking that this Windows edition can host RDP' {
        $edition = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop).EditionID
        Write-Host "  Edition: $edition"
        if ($edition -like 'Core*') {
            throw "Windows Home ('$edition') cannot accept RDP connections. Upgrade to Pro/Enterprise or use the Faronics remote control only."
        }
    }

    # --- 2. WDDM ----------------------------------------------------------------------
    Invoke-Step '2/8 Turning off the WDDM display driver for RDP sessions' {
        Set-DwordValue -Path $TsPolicy -Name 'fEnableWddmDriver' -Value 0
        $script:RebootRequired = $true
    }

    # --- 3. TCP only ------------------------------------------------------------------
    Invoke-Step '3/8 Forcing RDP to use TCP only' {
        # 'Select RDP transport protocols': 0 = UDP and TCP, 1 = TCP only, 2 = either
        Set-DwordValue -Path $TsPolicy -Name 'SelectTransport' -Value 1
    }

    # --- 4. Keep-alives ---------------------------------------------------------------
    Invoke-Step '4/8 Turning on RDP keep-alives (every 1 minute)' {
        Set-DwordValue -Path $TsPolicy -Name 'KeepAliveEnable'   -Value 1
        Set-DwordValue -Path $TsPolicy -Name 'KeepAliveInterval' -Value 1
    }

    # --- 5. Disconnected session cleanup ----------------------------------------------
    Invoke-Step '5/8 Logging off all RDP sessions and limiting disconnected sessions' {
        if ($DisconnectedSessionMinutes -lt 1) { throw 'DisconnectedSessionMinutes must be 1 or more.' }
        # 'Set time limit for disconnected sessions' (milliseconds)
        Set-DwordValue -Path $TsPolicy -Name 'MaxDisconnectionTime' -Value ($DisconnectedSessionMinutes * 60000)

        # Targets: every active RDP session (rdp-tcp#N) and every disconnected session.
        # Never touched: session 0 (services), listeners, the local console session,
        # and the session this script runs in (so it can't log itself off mid-run).
        $mySession = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
        $targets = @(Get-Sessions | Where-Object {
            $_.Id -ne 0 -and $_.Id -ne $mySession -and -not $_.Current -and
            $_.State -ne 'Listen' -and
            ($_.Name -like 'rdp-tcp#*' -or $_.State -eq 'Disc')
        })
        if ($targets.Count -eq 0) {
            Write-Host '  No RDP sessions to log off.'
            return
        }
        $logoffErrors = @()
        foreach ($s in $targets) {
            Write-Host "  Logging off session $($s.Id) [$($s.State)] user '$($s.User)'"
            $out = logoff.exe $s.Id 2>&1
            if ($LASTEXITCODE -ne 0) { $logoffErrors += "session $($s.Id): $out" }
        }
        if ($logoffErrors.Count -gt 0) { throw "logoff failed for $($logoffErrors -join '; ')" }
    }

    # --- 6. Stay awake on AC (machine, USB and network adapter) ------------------------
    Invoke-Step '6/8 Keeping the machine and network adapter awake on AC power' {
        Invoke-PowerCfg -Arguments '/change', 'standby-timeout-ac', '0'   -Description 'Sleep = Never (AC)'
        Invoke-PowerCfg -Arguments '/change', 'hibernate-timeout-ac', '0' -Description 'Hibernate = Never (AC)'
        # USB selective suspend = Disabled on AC (matters for USB/dock network adapters)
        Invoke-PowerCfg -Arguments '/setacvalueindex', 'SCHEME_CURRENT', '2a737441-1930-4402-8d77-b2bebba308a3', '48e6b7a6-50f5-4782-a5d4-53bb8f07e226', '0' -Description 'USB selective suspend = Disabled (AC)'

        # Wi-Fi adapter power saving = Maximum Performance on AC
        # (non-fatal: some power schemes have no wireless subgroup, e.g. desktops without Wi-Fi)
        try {
            Invoke-PowerCfg -Arguments '/setacvalueindex', 'SCHEME_CURRENT', '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1', '12bbebe6-58d6-4636-95bb-3217ef867c1a', '0' -Description 'Wi-Fi power saving = Maximum Performance (AC)'
        }
        catch { Write-Host "  Wi-Fi power setting skipped: $($_.Exception.Message)" }
        Invoke-PowerCfg -Arguments '/setactive', 'SCHEME_CURRENT' -Description 'Re-applied current power scheme'

        # Network adapters. Everything uses -NoRestart so no adapter bounces and cuts the
        # remote agent mid-script; the changes apply at the next reboot.
        $nicClass = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
        # Advanced properties that put the NIC into a power-saving state. Set to 0 (off) where present.
        $powerSaveKeywords = '*EEE','AdvancedEEE','EEELinkAdvertisement','EnableGreenEthernet','GigaLite',
                             'PowerSavingMode','ULPMode','*SelectiveSuspend','*DeviceSleepOnDisconnect',
                             'AutoPowerSaveModeEnabled','EnablePowerManagement'
        $nics = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
        if ($nics.Count -eq 0) { throw 'No physical network adapters found.' }

        foreach ($nic in $nics) {
            Write-Host "  [$($nic.Name)] $($nic.InterfaceDescription)"

            # a) 'Allow the computer to turn off this device to save power' = off (cmdlet)
            try {
                Set-NetAdapterPowerManagement -Name $nic.Name -AllowComputerToTurnOffDevice Disabled -NoRestart -ErrorAction Stop
                Write-Host '    Allow computer to turn off device: Disabled'
            }
            catch { Write-Host "    Power management cmdlet not supported: $($_.Exception.Message)" }

            # b) Same setting via the driver's registry key (PnPCapabilities = 24), which also
            #    covers drivers where the cmdlet above does nothing. Microsoft's documented method.
            $drvKey = Get-ChildItem $nicClass -ErrorAction SilentlyContinue | Where-Object {
                (Get-ItemProperty $_.PSPath -Name NetCfgInstanceId -ErrorAction SilentlyContinue).NetCfgInstanceId -eq $nic.InterfaceGuid
            } | Select-Object -First 1
            if ($drvKey) {
                Set-DwordValue -Path $drvKey.PSPath -Name 'PnPCapabilities' -Value 24
            }
            else { Write-Host '    Driver registry key not found; PnPCapabilities not set.' }

            # c) Energy Efficient Ethernet / Green Ethernet / selective suspend and similar = off
            $props = @(Get-NetAdapterAdvancedProperty -Name $nic.Name -AllProperties -ErrorAction SilentlyContinue |
                       Where-Object { $powerSaveKeywords -contains $_.RegistryKeyword })
            foreach ($p in $props) {
                if ("$($p.RegistryValue)" -eq '0') { Write-Host "    $($p.RegistryKeyword) already 0"; continue }
                try {
                    Set-NetAdapterAdvancedProperty -Name $nic.Name -RegistryKeyword $p.RegistryKeyword -RegistryValue 0 -NoRestart -ErrorAction Stop
                    Write-Host "    $($p.RegistryKeyword) ($($p.DisplayName)) = 0"
                }
                catch { Write-Host "    Could not set $($p.RegistryKeyword): $($_.Exception.Message)" }
            }
            $script:RebootRequired = $true
        }
    }

    # --- 7. Modern Standby ------------------------------------------------------------
    if ($SkipModernStandby) {
        Write-Host "`n7/8 Modern Standby: skipped (-SkipModernStandby)." -ForegroundColor Yellow
    }
    else {
        Invoke-Step '7/8 Turning off Modern Standby (if this hardware uses it)' {
            $current = (Get-ItemProperty -Path $PowerKey -Name 'PlatformAoAcOverride' -ErrorAction SilentlyContinue).PlatformAoAcOverride
            if ($current -eq 0) {
                Write-Host '  Already turned off (PlatformAoAcOverride = 0).'
                return
            }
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
}

# --- 8. Diagnostic snapshot (read-only) -----------------------------------------------
Invoke-Step '8/8 Collecting a diagnostic snapshot' {
    $since = (Get-Date).AddDays(-7)
    $diag  = New-Object System.Collections.Generic.List[string]
    $diag.Add("=== Remote access diagnostics: $env:COMPUTERNAME  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===")
    $diag.Add("Deep Freeze frozen: $isFrozen")
    $diag.Add("Edition: $((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID)  Build: $([Environment]::OSVersion.Version)")
    $lastBoot = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).LastBootUpTime
    $diag.Add("Last boot: $lastBoot")

    $diag.Add('')
    $diag.Add('--- RDP state ---')
    $diag.Add("TermService: $((Get-Service TermService -ErrorAction SilentlyContinue).Status)")
    $diag.Add("fDenyTSConnections (local): $(Get-RegValue $TsServer 'fDenyTSConnections')   (policy): $(Get-RegValue $TsPolicy 'fDenyTSConnections')")
    $diag.Add("RDP port: $(Get-RegValue $RdpTcp 'PortNumber')   NLA (UserAuthentication): $(Get-RegValue $RdpTcp 'UserAuthentication')   SecurityLayer: $(Get-RegValue $RdpTcp 'SecurityLayer')")
    foreach ($n in 'fEnableWddmDriver','SelectTransport','KeepAliveEnable','KeepAliveInterval',
                   'MaxDisconnectionTime','MaxIdleTime','MaxConnectionTime','fResetBroken',
                   'fSingleSessionPerUser','MaxInstanceCount','SecurityLayer','UserAuthentication','MinEncryptionLevel') {
        $diag.Add("Policy $n = $(Get-RegValue $TsPolicy $n)")
    }
    $tls12 = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\TLS 1.2\Server'
    $diag.Add("SCHANNEL TLS 1.2 Server Enabled: $(Get-RegValue $tls12 'Enabled')  DisabledByDefault: $(Get-RegValue $tls12 'DisabledByDefault')")
    $rdpPort = (Get-ItemProperty -Path $RdpTcp -Name 'PortNumber' -ErrorAction SilentlyContinue).PortNumber
    if (-not $rdpPort) { $rdpPort = 3389 }
    $listen = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
              Where-Object LocalPort -eq ([int]$rdpPort)
    $diag.Add("RDP listener up: $([bool]$listen)")

    $diag.Add('')
    $diag.Add('--- Sessions (qwinsta) ---')
    (qwinsta 2>$null) | ForEach-Object { $diag.Add($_.TrimEnd()) }

    $diag.Add('')
    $diag.Add('--- Disconnect reason codes, last 7 days (LSM event 40) ---')
    try {
        $ev40 = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational'; Id = 40; StartTime = $since } -ErrorAction Stop)
        $codes = $ev40 | ForEach-Object { if ($_.Message -match 'reason code (\d+)') { [int]$Matches[1] } }
        $codes | Group-Object | Sort-Object Count -Descending |
            ForEach-Object { $diag.Add("  reason $($_.Name): $($_.Count) time(s)") }
        $ev40 | Select-Object -First 10 | ForEach-Object {
            $c = if ($_.Message -match 'reason code (\d+)') { $Matches[1] } else { '?' }
            $diag.Add("  $($_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss'))  reason $c")
        }
    }
    catch { $diag.Add("  none found ($($_.Exception.Message))") }

    $diag.Add('')
    $diag.Add('--- RdpCoreTS warnings/errors, last 7 days (newest 15) ---')
    try {
        Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-RemoteDesktopServices-RdpCoreTS/Operational'; Level = 2,3; StartTime = $since } -MaxEvents 15 -ErrorAction Stop |
            ForEach-Object { $diag.Add("  $($_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss'))  ID $($_.Id)  $((($_.Message -split "`r?`n")[0]))") }
    }
    catch { $diag.Add("  none found ($($_.Exception.Message))") }

    $diag.Add('')
    $diag.Add('--- Sleep/wake, last 7 days (Kernel-Power 42 sleep, Power-Troubleshooter 1 wake) ---')
    try {
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power','Microsoft-Windows-Power-Troubleshooter'; Id = 42,1; StartTime = $since } -MaxEvents 10 -ErrorAction Stop |
            ForEach-Object { $diag.Add("  $($_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss'))  $($_.ProviderName) ID $($_.Id)") }
    }
    catch { $diag.Add('  none found') }

    $diagFile = Join-Path $LogDir 'RemoteAccessDiag.txt'
    $diag | Set-Content -Path $diagFile -Encoding UTF8
    # Print to the console too, so it shows in the deployment tool's script output if it captures it.
    $diag | ForEach-Object { Write-Output $_ }
    Write-Host "  Snapshot written to $diagFile"
}

# --- Summary --------------------------------------------------------------------------
if ($script:RebootRequired) {
    Write-Host "`nA REBOOT is required for the WDDM, network adapter and Modern Standby changes to take effect." -ForegroundColor Yellow
}

if ($script:Failed.Count -gt 0) {
    Write-Warning "`n$($script:Failed.Count) step(s) failed: $($script:Failed -join '; ')"
    $exitCode = 1
}
elseif ($isFrozen -and -not $DiagnosticsOnly) {
    Write-Warning "`nAll steps succeeded, but the machine is FROZEN: the changes will revert at reboot."
    $exitCode = 3
}
else {
    Write-Host "`nAll steps succeeded." -ForegroundColor Green
    $exitCode = 0
}
Stop-Transcript | Out-Null
exit $exitCode
