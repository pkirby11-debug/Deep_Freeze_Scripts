#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs a Windows product key and activates Windows.
    (PowerShell replacement for InstallKey.bat.)

.DESCRIPTION
    Uses the Windows licensing WMI classes directly instead of calling slmgr.vbs
    three times, so every step returns a real success/failure.

    Changes from the old batch file:
      * Skips everything if Windows is already activated with this key, so it is
        safe to re-run (e.g. every time a Deep Freeze machine is thawed).
      * No separate "uninstall key" step. Installing a new key replaces the old one;
        the old /upk step could leave a machine with NO key if the install then failed.
      * No 'pause' at the end, so it won't hang an unattended deployment.
      * Returns a proper exit code.

    Exit codes: 0 = activated (or already activated), 1 = key install failed,
                2 = key installed but activation failed (e.g. no network).
    Log: %ProgramData%\DeepFreezeScripts\Logs\InstallKey.log

.PARAMETER ProductKey
    The 25-character product key (XXXXX-XXXXX-XXXXX-XXXXX-XXXXX).
#>
[CmdletBinding()]
param(
    [ValidatePattern('^([A-Z0-9]{5}-){4}[A-Z0-9]{5}$')]
    [string]$ProductKey = 'KVNFG-KGMB2-67K6Q-7P3CT-RRG44'
)

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'InstallKey.log') -Append | Out-Null

$WindowsAppId = '55c92734-d682-4d71-983e-d6ec3f16059f'   # Windows licensing ApplicationID
$Partial      = $ProductKey.Substring($ProductKey.Length - 5)

function Get-WindowsLicense {
    Get-CimInstance -ClassName SoftwareLicensingProduct `
        -Filter "ApplicationID='$WindowsAppId' AND PartialProductKey IS NOT NULL" -ErrorAction Stop |
        Where-Object { -not $_.LicenseIsAddon } |
        Select-Object -First 1
}

$exitCode = 0
try {
    $current = Get-WindowsLicense
    if ($current -and $current.PartialProductKey -eq $Partial -and $current.LicenseStatus -eq 1) {
        Write-Host "Windows is already activated with key ending in $Partial. Nothing to do." -ForegroundColor Green
    }
    else {
        if ($current) { Write-Host "Current key ends in $($current.PartialProductKey) (LicenseStatus $($current.LicenseStatus))." }

        # Step 1: Install the key (replaces the existing one)
        Write-Host "`nStep 1: Installing product key ending in $Partial..." -ForegroundColor Cyan
        $service = Get-CimInstance -ClassName SoftwareLicensingService -ErrorAction Stop
        try {
            Invoke-CimMethod -InputObject $service -MethodName InstallProductKey -Arguments @{ ProductKey = $ProductKey } -ErrorAction Stop | Out-Null
            Invoke-CimMethod -InputObject $service -MethodName RefreshLicenseStatus -ErrorAction Stop | Out-Null
            Write-Host 'Product key installed.' -ForegroundColor Green
        }
        catch {
            throw [System.Exception]::new("Key install failed: $($_.Exception.Message)")
        }

        # Step 2: Activate
        Write-Host "`nStep 2: Activating Windows..." -ForegroundColor Cyan
        $license = Get-WindowsLicense
        try {
            Invoke-CimMethod -InputObject $license -MethodName Activate -ErrorAction Stop | Out-Null
            Invoke-CimMethod -InputObject $service -MethodName RefreshLicenseStatus -ErrorAction SilentlyContinue | Out-Null
        }
        catch {
            Write-Warning "Activation failed: $($_.Exception.Message)"
            $exitCode = 2
        }

        $license = Get-WindowsLicense
        if ($license.LicenseStatus -eq 1) {
            Write-Host "Windows is activated ($($license.Name))." -ForegroundColor Green
            $exitCode = 0
        }
        elseif ($exitCode -eq 0) {
            Write-Warning "Activation did not complete. LicenseStatus = $($license.LicenseStatus)."
            $exitCode = 2
        }
    }
}
catch {
    Write-Warning $_.Exception.Message
    $exitCode = 1
}
finally {
    Stop-Transcript | Out-Null
}
exit $exitCode
