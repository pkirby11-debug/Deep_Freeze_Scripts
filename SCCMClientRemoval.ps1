<#
.SYNOPSIS
    This script completely uninstalls the SCCM (Configuration Manager) client.

.DESCRIPTION
    The script automates the process of running the native SCCM uninstaller,
    then performs a cleanup of residual services, files, folders, and registry keys
    to ensure a thorough removal. It must be run with administrative privileges.

.NOTES
    Author: Kevin Phillips
    Version: 1.0
    Date: 2025-09-18
#>

#================================================================================
# PRE-FLIGHT CHECKS
#================================================================================

# Check for administrative privileges
Write-Host "Checking for administrator privileges..." -ForegroundColor Yellow
if (-NOT ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning "This script must be run with Administrator privileges. Please right-click the script and select 'Run with PowerShell'."
    Start-Sleep -Seconds 10
    Exit
}
Write-Host "Administrator privileges confirmed." -ForegroundColor Green

#================================================================================
# MAIN SCRIPT BODY
#================================================================================

try {
    # Step 1: Run the official SCCM client uninstaller
    $CcmSetupPath = Join-Path -Path $env:windir -ChildPath "ccmsetup\ccmsetup.exe"

    if (Test-Path $CcmSetupPath) {
        Write-Host "Starting SCCM client uninstallation process..." -ForegroundColor Yellow
        Start-Process -FilePath $CcmSetupPath -ArgumentList "/uninstall" -Wait -Verbose
        Write-Host "SCCM uninstaller has finished." -ForegroundColor Green
    } else {
        Write-Host "ccmsetup.exe not found. Proceeding with manual cleanup..." -ForegroundColor Yellow
    }

    # Step 2: Stop related services (if they still exist)
    Write-Host "Stopping any remaining SCCM services..." -ForegroundColor Yellow
    $Services = @("CcmExec", "ccmsetup")
    foreach ($Service in $Services) {
        if (Get-Service -Name $Service -ErrorAction SilentlyContinue) {
            Stop-Service -Name $Service -Force -ErrorAction SilentlyContinue
            Write-Host "Service '$Service' has been stopped." -ForegroundColor Green
        }
    }

    # Step 3: Remove residual files and folders
    Write-Host "Deleting residual SCCM folders and files..." -ForegroundColor Yellow
    $FoldersToRemove = @(
        "$env:windir\CCM",
        "$env:windir\ccmsetup",
        "$env:windir\CCMCache"
    )
    $FileToRemove = "$env:windir\smscfg.ini"

    foreach ($Folder in $FoldersToRemove) {
        if (Test-Path $Folder) {
            Remove-Item -Path $Folder -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "Removed folder: $Folder" -ForegroundColor Green
        }
    }

    if (Test-Path $FileToRemove) {
        Remove-Item -Path $FileToRemove -Force -ErrorAction SilentlyContinue
        Write-Host "Removed file: $FileToRemove" -ForegroundColor Green
    }

    # Step 4: Remove residual registry keys
    Write-Host "Deleting residual SCCM registry keys..." -ForegroundColor Yellow
    $RegistryKeys = @(
        "HKLM:\SOFTWARE\Microsoft\CCM",
        "HKLM:\SOFTWARE\Microsoft\CCMSetup",
        "HKLM:\SOFTWARE\Microsoft\SMS"
    )

    foreach ($Key in $RegistryKeys) {
        if (Test-Path $Key) {
            Remove-Item -Path $Key -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "Removed registry key: $Key" -ForegroundColor Green
        }
    }

    Write-Host "`nSCCM client uninstallation and cleanup complete." -ForegroundColor Cyan
    Write-Host "A computer restart is recommended to finalize the process." -ForegroundColor Cyan

}
catch {
    Write-Error "An unexpected error occurred: $_"
    Start-Sleep -Seconds 10
}