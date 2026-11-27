#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Removes only the modern Microsoft apps: new Teams, new Outlook, the M365 hub, 
    and Copilot in Windows.
.DESCRIPTION
    This script specifically targets and uninstalls several modern Windows apps
    related to the Microsoft 365 ecosystem. It does NOT uninstall the core 
    Microsoft 365 Apps suite (Word, Excel, classic Outlook, etc.).
.NOTES
    Author: Kevin Phillips
    Version: 6.0 - Modern Apps Only Edition
#>

# --- Main Script ---

# 1. Check for administrative privileges
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning "This script must be run as an Administrator. Please re-launch with 'Run as Administrator'."
    Start-Sleep -Seconds 5
    Exit
}

Write-Host "Starting removal of modern Microsoft apps..." -ForegroundColor Cyan
Write-Host "This will NOT remove the main Office 365 suite (Word, Excel, etc.)."

# 2. Remove Modern Windows Apps
Write-Host "Searching for and removing apps (Teams, Outlook, Hub, Copilot)..." -ForegroundColor Green

# Remove New Microsoft Teams
try {
    if ($pkg = Get-AppxPackage -AllUsers *MSTeams*) {
        Write-Host "  - Removing new Teams app..." -ForegroundColor Yellow
        $pkg | Remove-AppxPackage -AllUsers -ErrorAction Stop
    } else {
        Write-Host "  - New Teams app not found."
    }
} catch {
    Write-Warning "Could not remove the new Teams app."
}

# Remove New Outlook for Windows
try {
    if ($pkg = Get-AppxPackage -AllUsers *Microsoft.OutlookForWindows*) {
        Write-Host "  - Removing new Outlook app..." -ForegroundColor Yellow
        $pkg | Remove-AppxPackage -AllUsers -ErrorAction Stop
    } else {
        Write-Host "  - New Outlook app not found."
    }
} catch {
    Write-Warning "Could not remove the new Outlook app."
}

# Remove the Microsoft 365 / Office Hub App
try {
    if ($pkg = Get-AppxPackage -AllUsers *Microsoft.MicrosoftOfficeHub*) {
        Write-Host "  - Removing Microsoft 365 hub app..." -ForegroundColor Yellow
        $pkg | Remove-AppxPackage -AllUsers -ErrorAction Stop
    } else {
        Write-Host "  - Microsoft 365 hub app not found."
    }
} catch {
    Write-Warning "Could not remove the Microsoft 365 hub app."
}

# Remove the Copilot in Windows App
try {
    if ($pkg = Get-AppxPackage -AllUsers *Microsoft.Windows.Copilot*) {
        Write-Host "  - Removing Copilot in Windows app..." -ForegroundColor Yellow
        $pkg | Remove-AppxPackage -AllUsers -ErrorAction Stop
    } else {
        Write-Host "  - Copilot in Windows app not found."
    }
} catch {
    Write-Warning "Could not remove the Copilot in Windows app."
}


Write-Host "-----------------------------------------------------------------" -ForegroundColor Green
Write-Host "Success: The removal of the targeted modern apps is complete."
Write-Host "-----------------------------------------------------------------"