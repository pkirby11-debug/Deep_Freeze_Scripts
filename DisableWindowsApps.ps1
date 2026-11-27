#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Removes Phone Link, Cross-Device Experience, Xbox components and Windows Terminal
    for all current users and for any new user profiles.

.DESCRIPTION
    For each target the script removes the installed package for every user AND the
    provisioned package, so the app does not come back for new profiles.
    Packages Windows marks as NonRemovable (e.g. Xbox Game Callable UI) are skipped
    instead of throwing an error on every run.

    Runs unattended: no "press any key" prompts.
    Exit codes: 0 = success, 1 = one or more removals failed.
    Log: %ProgramData%\DeepFreezeScripts\Logs\DisableWindowsApps.log

.NOTES
    Version 4.0 - Cleaned up for unattended deployment (no prompts, exit codes,
                  logging, NonRemovable handling, 64-bit relaunch passes exit code).
#>

# AppX cmdlets and HKLM\SOFTWARE paths do not work correctly from 32-bit PowerShell,
# which some deployment agents use. Relaunch in 64-bit and pass the exit code back.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'DisableWindowsApps.log') -Append | Out-Null

$script:Failures = 0

function Remove-AppxEverywhere {
    param(
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$NameFilter,
        [string[]]$Exclude = @()
    )
    Write-Host "`nProcessing $AppName ($NameFilter)..." -ForegroundColor Cyan

    # Installed packages (all users)
    $packages = Get-AppxPackage -AllUsers -Name $NameFilter -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notin $Exclude }
    if (-not $packages) { Write-Host ' - Not installed for any user.' -ForegroundColor Yellow }
    foreach ($pkg in $packages) {
        if ($pkg.NonRemovable) {
            Write-Host " - $($pkg.Name) is a protected system package. Skipping." -ForegroundColor Yellow
            continue
        }
        try {
            Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop
            Write-Host " - Removed $($pkg.Name)." -ForegroundColor Green
        }
        catch {
            Write-Warning " - Failed to remove $($pkg.Name): $($_.Exception.Message)"
            $script:Failures++
        }
    }

    # Provisioned packages (new user profiles)
    $provisioned = Get-AppxProvisionedPackage -Online |
        Where-Object { $_.DisplayName -like $NameFilter -and $_.DisplayName -notin $Exclude }
    if (-not $provisioned) { Write-Host ' - Not provisioned for new users.' -ForegroundColor Yellow }
    foreach ($pkg in $provisioned) {
        try {
            Remove-AppxProvisionedPackage -Online -PackageName $pkg.PackageName -ErrorAction Stop | Out-Null
            Write-Host " - Removed provisioned package $($pkg.DisplayName)." -ForegroundColor Green
        }
        catch {
            Write-Warning " - Failed to remove provisioned $($pkg.DisplayName): $($_.Exception.Message)"
            $script:Failures++
        }
    }
}

try {
    Remove-AppxEverywhere -AppName 'Phone Link (Mobile Devices)' -NameFilter '*YourPhone*'
    Remove-AppxEverywhere -AppName 'Cross-Device Experience'     -NameFilter '*CrossDevice*'
    Remove-AppxEverywhere -AppName 'Windows Terminal'            -NameFilter '*WindowsTerminal*'
    Remove-AppxEverywhere -AppName 'Xbox components'             -NameFilter '*Xbox*' -Exclude 'Microsoft.XboxIdentityProvider'
}
catch {
    Write-Warning "Unexpected error: $($_.Exception.Message)"
    $script:Failures++
}
finally {
    Write-Host "`nFinished with $script:Failures failure(s)." -ForegroundColor Cyan
    Stop-Transcript | Out-Null
}
exit ([int]($script:Failures -gt 0))
