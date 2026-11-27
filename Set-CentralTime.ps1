#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Sets the time zone to Central, syncs the clock, and installs itself as a daily task.

.DESCRIPTION
    This script is an installer. It:
      1. Writes a small sync script to C:\Scripts\Set-CentralTime.ps1.
      2. Runs it immediately.
      3. Registers a scheduled task (SYSTEM) that runs it daily at 12:30 AM.
         The task is set to "run as soon as possible" if the machine was off or
         frozen at 12:30, and it overwrites any existing task of the same name.

    NOTE (Deep Freeze): C:\Scripts and the scheduled task only survive a reboot if
    this is run while the machine is THAWED (or C:\Scripts is on a thawed space).

    Exit codes: 0 = success, 1 = failure.
    Logs: %ProgramData%\DeepFreezeScripts\Logs\Set-CentralTime-Install.log (installer)
          %ProgramData%\DeepFreezeScripts\Logs\Set-CentralTime.log         (daily runs)
#>

$InstallDir  = 'C:\Scripts'
$InstallFile = Join-Path $InstallDir 'Set-CentralTime.ps1'
$TaskName    = 'DailyCentralTimeSync'
$TaskTime    = '12:30AM'

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'Set-CentralTime-Install.log') -Append | Out-Null

# --- Script that runs every day ---------------------------------------------------
$ScriptContent = @'
$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'Set-CentralTime.log') -Append | Out-Null

$exitCode = 0
try {
    $TargetTimeZone = 'Central Standard Time'
    if ((Get-TimeZone).Id -ne $TargetTimeZone) {
        Write-Host "Setting time zone to $TargetTimeZone..."
        Set-TimeZone -Id $TargetTimeZone -ErrorAction Stop
    }
    else { Write-Host "Time zone already $TargetTimeZone." }

    # Make sure the time service can run and is running.
    Set-Service -Name w32time -StartupType Automatic -ErrorAction Stop
    Restart-Service -Name w32time -Force -ErrorAction Stop
    Start-Sleep -Seconds 3

    Write-Host 'Synchronizing time...'
    $out = & w32tm.exe /resync /force 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host "First sync attempt failed ($out). Rediscovering time source and retrying..."
        Start-Sleep -Seconds 5
        $out = & w32tm.exe /resync /rediscover 2>&1
    }

    if ($LASTEXITCODE -eq 0) { Write-Host "Success. Current time: $(Get-Date)" }
    else { Write-Warning "Time sync failed: $out"; $exitCode = 1 }
}
catch {
    Write-Warning "Error during time sync: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    Stop-Transcript | Out-Null
}
exit $exitCode
'@

$exitCode = 0
try {
    # --- Write the local copy -------------------------------------------------------
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    Set-Content -Path $InstallFile -Value $ScriptContent -Encoding UTF8 -Force -ErrorAction Stop
    Write-Host "Wrote $InstallFile" -ForegroundColor Green

    # --- Run it now -------------------------------------------------------------------
    Write-Host "`nRunning the time sync now..." -ForegroundColor Cyan
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $InstallFile
    if ($LASTEXITCODE -ne 0) { Write-Warning 'Initial time sync reported a failure (see Set-CentralTime.log). The task will still be scheduled.' }
    else { Write-Host 'Initial time sync succeeded.' -ForegroundColor Green }

    # --- Schedule it ------------------------------------------------------------------
    Write-Host "`nRegistering scheduled task '$TaskName'..." -ForegroundColor Cyan
    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' `
                    -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstallFile`""
    $trigger   = New-ScheduledTaskTrigger -Daily -At $TaskTime
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description "Sets Central Time and syncs the clock daily at $TaskTime" -Force -ErrorAction Stop | Out-Null
    Write-Host "Task '$TaskName' scheduled daily at $TaskTime." -ForegroundColor Green
}
catch {
    Write-Warning "Installation error: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    Stop-Transcript | Out-Null
}
exit $exitCode
