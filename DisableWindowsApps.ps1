<#
.SYNOPSIS
    Uninstalls Phone Link, Cross-Device Experience, Xbox components, and Windows Terminal for all current and future users.

.NOTES
    Author: Gemini
    Version: 3.1
    - Added removal for the '*crossdevice*' package to more thoroughly disable Mobile Devices functionality.
    - Edge removal steps are not included.
    - The removal function handles both current user packages and provisioned packages for new users.
#>

# ---------------------------------------------------------------------------------------------
# 0. Ensure script is running in a 64-bit process
# ---------------------------------------------------------------------------------------------
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64') {
    Write-Warning "Restarting script in 64-bit PowerShell process..."
    & "$env:SystemRoot\sysnative\WindowsPowerShell\v1.0\powershell.exe" -ExecutionPolicy Bypass -File $MyInvocation.MyCommand.Path
    Exit
}

# ---------------------------------------------------------------------------------------------
# 1. Check for Administrative Privileges
# ---------------------------------------------------------------------------------------------
Write-Host "Step 1: Checking for administrative privileges..." -ForegroundColor Cyan
if (-NOT ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Error "This script must be run as an Administrator."
    if ($Host.Name -eq "ConsoleHost") {
        Write-Host "Press any key to exit..."
        $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyUp") | Out-Null
    }
    Exit
}
Write-Host "Success: Running with administrative privileges in a 64-bit process." -ForegroundColor Green

# ---------------------------------------------------------------------------------------------
# 2. Function to Remove AppX Packages (for current and future users)
# ---------------------------------------------------------------------------------------------
function Remove-AppXPackageByName {
    param(
        [string]$AppName,
        [string]$PackageNameFilter,
        [string]$ExcludeFilter = $null
    )
    Write-Host "`nProcessing $AppName..." -ForegroundColor Cyan
    
    # ---- Remove the package for all current users ----
    try {
        $packages = Get-AppxPackage -AllUsers -Name $PackageNameFilter
        if ($ExcludeFilter) {
            $packages = $packages | Where-Object { $_.Name -notlike $ExcludeFilter }
        }
        if ($packages) {
            foreach ($package in $packages) {
                Write-Host " - Found package for current users: $($package.Name). Removing..."
                Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop
                Write-Host "   - Successfully removed $($package.Name)." -ForegroundColor Green
            }
        } else {
            Write-Host " - No packages found for current users. Skipping." -ForegroundColor Yellow
        }
    } catch {
        Write-Error "Failed to remove a package for current users. Error: $_"
    }

    # ---- Remove the provisioned package to prevent installation for new users ----
    try {
        $provisionedPackages = Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -like $PackageNameFilter }
         if ($ExcludeFilter) {
            $provisionedPackages = $provisionedPackages | Where-Object { $_.DisplayName -notlike $ExcludeFilter }
        }
        if ($provisionedPackages) {
            foreach ($package in $provisionedPackages) {
                Write-Host " - Found provisioned package for new users: $($package.DisplayName). Removing..."
                Remove-AppxProvisionedPackage -PackageName $package.PackageName -Online -ErrorAction Stop
                Write-Host "   - Successfully removed provisioned package." -ForegroundColor Green
            }
        } else {
            Write-Host " - No provisioned packages found. Skipping." -ForegroundColor Yellow
        }
    } catch {
        Write-Error "Failed to remove a provisioned package. Error: $_"
    }
}

# ---------------------------------------------------------------------------------------------
# 3. Uninstall Target Applications
# ---------------------------------------------------------------------------------------------
Remove-AppXPackageByName -AppName "Phone Link (and Mobile Devices)" -PackageNameFilter "*YourPhone*"
Remove-AppXPackageByName -AppName "Cross-Device Experience" -PackageNameFilter "*crossdevice*" # <-- This is the new line you requested
Remove-AppXPackageByName -AppName "Windows Terminal" -PackageNameFilter "*WindowsTerminal*"
Remove-AppXPackageByName -AppName "Xbox Components" -PackageNameFilter "*Xbox*" -ExcludeFilter "Microsoft.XboxIdentityProvider"

Write-Host "`nScript finished." -ForegroundColor Green
if ($Host.Name -eq "ConsoleHost") {
    Write-Host "Press any key to exit..."
    $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyUp") | Out-Null
}