<#
.SYNOPSIS
    Sets Central Time, syncs clock, and installs itself as a daily task.

.DESCRIPTION
    This script acts as an installer. It:
    1. Creates a permanent script file at C:\Scripts\Set-CentralTime.ps1.
    2. Runs that script immediately to fix the time.
    3. Schedules that script to run daily at 12:30 AM.
#>

# 1. Check for Administrator privileges
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning "This script requires Administrator privileges."
    Write-Warning "Please right-click PowerShell and select 'Run as Administrator'."
    break
}

try {
    # --- CONFIGURATION ---
    $InstallDir  = "C:\Scripts"
    $InstallFile = "$InstallDir\Set-CentralTime.ps1"
    $TaskName    = "DailyCentralTimeSync"
    $TaskTime    = "12:30AM"

    # --- 2. DEFINE THE PERMANENT SCRIPT CONTENT ---
    # This code block is what gets written to C:\Scripts\Set-CentralTime.ps1
    $ScriptContent = @'
    try {
        $TargetTimeZone = "Central Standard Time"
        Write-Host "Setting Time Zone to $TargetTimeZone..." -ForegroundColor Cyan
        Set-TimeZone -Id $TargetTimeZone -ErrorAction Stop
        
        Write-Host "Restarting Windows Time Service..." -ForegroundColor Cyan
        Restart-Service w32time -Force -ErrorAction Stop
        
        Write-Host "Synchronizing time..." -ForegroundColor Cyan
        $syncResult = w32tm /resync
        
        if ($LASTEXITCODE -eq 0) {
            Write-Host "Success. Current Time: $(Get-Date)" -ForegroundColor Green
        } else {
            Write-Error "Time sync failed. Service may be unstable."
        }
    } catch {
        Write-Error "Error during time sync: $_"
    }
'@

    # --- 3. CREATE THE LOCAL FILE ---
    Write-Host "Checking installation directory ($InstallDir)..." -ForegroundColor Cyan
    if (-not (Test-Path -Path $InstallDir)) {
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    }

    Write-Host "Creating permanent script file at $InstallFile..." -ForegroundColor Cyan
    Set-Content -Path $InstallFile -Value $ScriptContent
    Write-Host "Script file created successfully." -ForegroundColor Green

    # --- 4. RUN IMMEDIATELY ---
    Write-Host "`nRunning the script now to set time..." -ForegroundColor Yellow
    & $InstallFile

    # --- 5. SCHEDULE THE TASK ---
    Write-Host "`nUpdating Scheduled Task..." -ForegroundColor Cyan
    
    # Remove old task if exists
    $existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existingTask) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false }

    # Create new task
    $Action = New-ScheduledTaskAction -Execute "PowerShell.exe" -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstallFile`""
    $Trigger = New-ScheduledTaskTrigger -Daily -At $TaskTime
    $Principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    
    Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Principal $Principal -Description "Syncs Central Time daily at $TaskTime" | Out-Null
    
    Write-Host "Task '$TaskName' scheduled for $TaskTime daily." -ForegroundColor Green

} catch {
    Write-Error "An installation error occurred: $_"
}