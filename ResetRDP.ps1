#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Logs off every RDP session on the machine and restarts the Remote Desktop
    Services service (TermService), for machines where RDP connects and hangs,
    refuses new connections, or says someone else is still signed in.

.DESCRIPTION
      1. Log off every RDP session, active or disconnected. The local console
         session and session 0 (services) are left alone.
      2. Restart TermService, then start again the services that depend on it
         (UmRdpService, the port redirector). If TermService hangs in "Stopping",
         its svchost process is ended, but only if it hosts no other service.
      3. Check that TermService is running and that RDP is listening on its port.

    Started from inside an RDP session, step 1 would log the script off along with
    everyone else. So in that case the script copies itself to
    %ProgramData%\DeepFreezeScripts, runs that copy as SYSTEM through a one-time
    scheduled task and exits. Your RDP session WILL drop. Wait about 30 seconds and
    reconnect. The result is in the log below.

    Run from SCCM / Intune (as SYSTEM), Invoke-Command, the Deep Freeze Cloud
    console or the local console, it runs directly and shows its output.

    Nothing is written to the registry, so it works the same frozen or thawed.

    Exit codes: 0 = sessions logged off, TermService running and listening
                1 = something failed (see the log)
                2 = (only when started over RDP) the SYSTEM task could not be started
    Log: %ProgramData%\DeepFreezeScripts\Logs\ResetRDP.log

.PARAMETER NoRelaunch
    Do not relaunch as SYSTEM when started from an RDP session (used internally).

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\ResetRDP.ps1
#>
# No [CmdletBinding()] on purpose: deployment consoles sometimes pass extra text as
# script arguments. A plain param block puts anything it doesn't recognise in $args.
param(
    [switch]$NoRelaunch
)

# Relaunch in 64-bit PowerShell if a 32-bit agent started us (qwinsta/logoff live in System32).
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess -and $PSCommandPath) {
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if ($NoRelaunch) { $relaunchArgs += '-NoRelaunch' }
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" @relaunchArgs
    exit $LASTEXITCODE
}

$DataDir  = Join-Path $env:ProgramData 'DeepFreezeScripts'
$LogDir   = Join-Path $DataDir 'Logs'
$LogFile  = Join-Path $LogDir 'ResetRDP.log'
$TaskName = 'DeepFreezeScripts-ResetRDP'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

$mySession = [System.Diagnostics.Process]::GetCurrentProcess().SessionId

# --- Started over RDP? Hand the work to SYSTEM, because our own session is about to go. ---
if (-not $NoRelaunch -and $env:SESSIONNAME -like 'RDP-*') {
    if (-not $PSCommandPath) {
        Write-Warning 'Cannot relaunch (script was not started from a file). Save it as a .ps1 and run it again.'
        exit 2
    }
    $scriptCopy = Join-Path $DataDir 'ResetRDP.ps1'   # SYSTEM may not be able to read a share / your profile
    try {
        Copy-Item -Path $PSCommandPath -Destination $scriptCopy -Force -ErrorAction Stop
        $taskArgs  = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptCopy`" -NoRelaunch"
        $action    = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $taskArgs
        $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
        Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    }
    catch {
        Write-Warning "Could not start the SYSTEM task: $($_.Exception.Message)"
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
        exit 2
    }
    Write-Host 'You are connected over RDP, so the reset is running as SYSTEM in the background.' -ForegroundColor Yellow
    Write-Host 'This session will be logged off in a few seconds. Wait about 30 seconds, then reconnect.' -ForegroundColor Yellow
    Write-Host "Result: $LogFile"
    exit 0
}

Start-Transcript -Path $LogFile -Append | Out-Null
if ($args.Count -gt 0) { Write-Warning "Ignoring unexpected arguments: $($args -join ' ')" }
Write-Host "Running as $([Security.Principal.WindowsIdentity]::GetCurrent().Name) in session $mySession"

$script:Failed = @()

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
            Name  = $line.Substring(1, $uPos - 1).Trim()
            User  = if ($mid.Count -gt 1) { ($mid[0..($mid.Count - 2)] -join ' ') } else { '' }
            Id    = [int]$mid[-1]
            State = ($line.Substring($sPos).Trim() -split '\s+')[0]
        }
    }
}

function Get-RdpTargets {
    # Every active RDP session (rdp-tcp#N) and every disconnected session.
    # Never: session 0, listeners, the console, or the session this script runs in.
    @(Get-Sessions | Where-Object {
        $_.Id -ne 0 -and $_.Id -ne $mySession -and $_.State -ne 'Listen' -and
        $_.Name -ne 'console' -and
        ($_.Name -like 'rdp-tcp#*' -or $_.State -eq 'Disc')
    })
}

Write-Host "`nSessions before:"
(qwinsta 2>$null) | ForEach-Object { Write-Host "  $($_.TrimEnd())" }

# --- 1. Log off RDP sessions --------------------------------------------------------------
Invoke-Step '1/3 Logging off RDP sessions' {
    $targets = Get-RdpTargets
    if ($targets.Count -eq 0) { Write-Host '  No RDP sessions to log off.'; return }
    foreach ($s in $targets) {
        Write-Host "  Logging off session $($s.Id) [$($s.State)] user '$($s.User)'"
        $out = logoff.exe $s.Id 2>&1
        if ($LASTEXITCODE -ne 0) { Write-Warning "  logoff $($s.Id) returned $LASTEXITCODE`: $out" }
    }
    # Logoff is asynchronous; give profiles up to 30 s to unload.
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-RdpTargets).Count -gt 0 -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
    $left = Get-RdpTargets
    if ($left.Count -gt 0) {
        # Not fatal: restarting TermService below drops them anyway.
        Write-Warning "  Still present after 30 s: $(($left | ForEach-Object { "$($_.Id) ($($_.User))" }) -join ', '). Continuing with the service restart."
    }
}

# --- 2. Restart TermService ------------------------------------------------------------------
Invoke-Step '2/3 Restarting Remote Desktop Services (TermService)' {
    $svc = Get-Service -Name TermService -ErrorAction Stop
    $dependents = @($svc.DependentServices | Where-Object Status -eq 'Running' | Select-Object -ExpandProperty Name)
    if ($svc.StartType -eq 'Disabled') { throw 'TermService is Disabled. RDP is turned off on this machine (see PARemoteUse.ps1).' }

    if ($svc.Status -ne 'Stopped') {
        Write-Host "  Stopping TermService$(if ($dependents) { " and $($dependents -join ', ')" })..."
        Stop-Service -Name TermService -Force -NoWait -ErrorAction SilentlyContinue
        try {
            $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
        }
        catch {
            # Hung in "Stopping": end its svchost, but only if TermService is alone in it.
            $cim  = Get-CimInstance Win32_Service -Filter "Name='TermService'"
            $pid0 = [int]$cim.ProcessId
            if ($pid0 -le 0) { throw 'TermService did not stop within 30 s and has no process ID.' }
            $shared = @(Get-CimInstance Win32_Service -Filter "ProcessId=$pid0" | Where-Object Name -ne 'TermService')
            if ($shared.Count -gt 0) {
                throw "TermService did not stop within 30 s and shares svchost $pid0 with $($shared.Name -join ', '); not ending it. Reboot the machine."
            }
            Write-Warning "  TermService hung while stopping; ending its svchost process ($pid0)."
            Stop-Process -Id $pid0 -Force -ErrorAction Stop
            $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(15))
        }
    }

    Write-Host '  Starting TermService...'
    Start-Service -Name TermService -ErrorAction Stop
    $svc.WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
    foreach ($d in $dependents) {
        Write-Host "  Starting $d..."
        Start-Service -Name $d -ErrorAction Stop
    }
}

# --- 3. Verify ---------------------------------------------------------------------------------
Invoke-Step '3/3 Checking that RDP is listening' {
    $port = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name PortNumber -ErrorAction SilentlyContinue).PortNumber
    if (-not $port) { $port = 3389 }
    if ((Get-Service TermService).Status -ne 'Running') { throw 'TermService is not running.' }
    $deny = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections
    if ($deny -eq 1) { Write-Warning '  Remote Desktop is turned OFF in System Properties (fDenyTSConnections = 1).' }

    # The listener can take a few seconds to come up after the service starts.
    $deadline = (Get-Date).AddSeconds(20)
    do {
        $listening = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
        if (-not $listening) { Start-Sleep -Seconds 2 }
    } while (-not $listening -and (Get-Date) -lt $deadline)
    if (-not $listening) { throw "Nothing is listening on TCP $port." }
    Write-Host "  TermService running; listening on TCP $port."
}

Write-Host "`nSessions after:"
(qwinsta 2>$null) | ForEach-Object { Write-Host "  $($_.TrimEnd())" }

# Remove the one-time task if this run came from it.
if ($NoRelaunch) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue }

if ($script:Failed.Count -gt 0) {
    Write-Warning "`n$($script:Failed.Count) step(s) failed: $($script:Failed -join '; ')"
    $exitCode = 1
}
else {
    Write-Host "`nRDP sessions cleared and Remote Desktop Services restarted." -ForegroundColor Green
    $exitCode = 0
}
Stop-Transcript | Out-Null
exit $exitCode
