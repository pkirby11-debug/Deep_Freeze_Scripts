# AGGRESSIVE OneDrive Removal Script for Windows 11
# This script is designed to prevent OneDrive from reinstalling itself after a reboot.

# Step 1: Check for Administrator privileges
Write-Host "Checking for Administrator privileges..." -ForegroundColor Yellow
if (-Not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning "This script must be run as Administrator. Please re-launch PowerShell with 'Run as administrator'."
    Start-Sleep -Seconds 5
    exit
}
Write-Host "Administrator privileges confirmed." -ForegroundColor Green

# Step 2: Set policy via registry to disable OneDrive integration
Write-Host "Applying registry policy to disable OneDrive..." -ForegroundColor Yellow
$policyPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive"
if (-not (Test-Path $policyPath)) {
    New-Item -Path $policyPath -Force | Out-Null
}
Set-ItemProperty -Path $policyPath -Name "DisableFileSyncNGSC" -Value 1 -Type DWord -Force
Write-Host "Registry policy applied." -ForegroundColor Green

# Step 3: Terminate any running OneDrive processes
Write-Host "Attempting to stop the OneDrive process..." -ForegroundColor Yellow
Get-Process -Name "OneDrive" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Write-Host "OneDrive process terminated." -ForegroundColor Green

# Step 4: Run the standard OneDrive uninstaller
Write-Host "Running the standard OneDrive uninstaller..." -ForegroundColor Yellow
$uninstallerPath = ""
if (Test-Path "$env:SystemRoot\SysWOW64\OneDriveSetup.exe") {
    $uninstallerPath = "$env:SystemRoot\SysWOW64\OneDriveSetup.exe"
}
elseif (Test-Path "$env:SystemRoot\System32\OneDriveSetup.exe") {
    $uninstallerPath = "$env:SystemRoot\System32\OneDriveSetup.exe"
}

if ($uninstallerPath) {
    Start-Process $uninstallerPath -ArgumentList "/uninstall /silent" -Wait
    Write-Host "Standard uninstall command executed." -ForegroundColor Green
} else {
    Write-Host "Standard uninstaller not found, it may have already been removed."
}

# Step 5: Remove the OneDrive Appx package for all users
Write-Host "Removing the OneDrive Appx package..." -ForegroundColor Yellow
Get-AppxPackage -AllUsers -Name "Microsoft.OneDriveSync" | Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
Get-AppxProvisionedPackage -Online | Where-Object { $_.PackageName -like "*OneDrive*" } | Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue
Write-Host "Appx package removal command executed." -ForegroundColor Green

# Step 6: Unregister OneDrive scheduled tasks
Write-Host "Removing OneDrive scheduled tasks..." -ForegroundColor Yellow
Get-ScheduledTask | Where-Object { $_.TaskName -like "*OneDrive*" } | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "Scheduled tasks removed." -ForegroundColor Green

# Step 7: Final cleanup of leftover folders and registry keys
Write-Host "Performing final cleanup of folders and registry..." -ForegroundColor Yellow
Remove-Item -Path "$env:LOCALAPPDATA\Microsoft\OneDrive" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "$env:PROGRAMDATA\Microsoft OneDrive" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "C:\OneDriveTemp" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "HKCU:\Software\Microsoft\OneDrive" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{018D5C66-4533-4307-9B53-224DE2ED1FE6}" -Recurse -Force -ErrorAction SilentlyContinue

Write-Host "`nAll removal steps completed." -ForegroundColor Cyan
Write-Host "A SYSTEM REBOOT IS ESSENTIAL to finalize the changes." -ForegroundColor Red