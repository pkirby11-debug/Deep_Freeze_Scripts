#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Removes the modern Microsoft apps: new Teams, Teams (personal), new Outlook,
    the Microsoft 365 hub, and Copilot.

.DESCRIPTION
    Removes each app for all current users AND removes the provisioned package so it
    is not installed for new user profiles (the previous version only did current users).
    Does NOT touch the Microsoft 365 Apps suite (Word, Excel, classic Outlook, etc.).

    Exit codes: 0 = success, 1 = one or more removals failed.
    Log: %ProgramData%\DeepFreezeScripts\Logs\MSAppRemoval.log

.NOTES
    Original author: Kevin Phillips
    Version 7.0 - Added provisioned-package removal, current Copilot package name,
                  Teams (personal), logging, exit codes, 64-bit relaunch.
#>

if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'MSAppRemoval.log') -Append | Out-Null

# Display name -> package name pattern
$Targets = [ordered]@{
    'New Teams'            = 'MSTeams'
    'Teams (personal)'     = 'MicrosoftTeams'
    'New Outlook'          = 'Microsoft.OutlookForWindows'
    'Microsoft 365 hub'    = 'Microsoft.MicrosoftOfficeHub'
    'Copilot'              = 'Microsoft.Copilot'
    'Copilot (legacy)'     = 'Microsoft.Windows.Copilot'
}

$failures = 0
try {
    Write-Host 'Removing modern Microsoft apps (Office suite is NOT affected)...' -ForegroundColor Cyan
    $provisioned = Get-AppxProvisionedPackage -Online

    foreach ($app in $Targets.GetEnumerator()) {
        Write-Host "`n$($app.Key) [$($app.Value)]" -ForegroundColor Cyan

        $installed = Get-AppxPackage -AllUsers -Name $app.Value -ErrorAction SilentlyContinue
        if (-not $installed) { Write-Host ' - Not installed.' }
        foreach ($pkg in $installed) {
            try {
                Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop
                Write-Host " - Removed $($pkg.PackageFullName)" -ForegroundColor Green
            }
            catch {
                Write-Warning " - Could not remove $($pkg.PackageFullName): $($_.Exception.Message)"
                $failures++
            }
        }

        foreach ($pkg in ($provisioned | Where-Object DisplayName -eq $app.Value)) {
            try {
                Remove-AppxProvisionedPackage -Online -PackageName $pkg.PackageName -ErrorAction Stop | Out-Null
                Write-Host " - Removed provisioned package (new users)" -ForegroundColor Green
            }
            catch {
                Write-Warning " - Could not remove provisioned package: $($_.Exception.Message)"
                $failures++
            }
        }
    }
}
catch {
    Write-Warning "Unexpected error: $($_.Exception.Message)"
    $failures++
}
finally {
    Write-Host "`nFinished with $failures failure(s)." -ForegroundColor Cyan
    Stop-Transcript | Out-Null
}
exit ([int]($failures -gt 0))
