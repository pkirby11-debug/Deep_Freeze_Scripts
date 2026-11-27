#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Aggressive OneDrive removal for Windows 10/11 that keeps OneDrive from coming back.

.DESCRIPTION
    1. Sets the DisableFileSyncNGSC policy.
    2. Stops OneDrive.
    3. Runs every OneDrive uninstaller it can find (inbox + machine-wide install).
    4. Removes the OneDrive AppX / provisioned package.
    5. Removes the "OneDriveSetup" Run entry from the Default User profile - this is
       what reinstalls OneDrive for every new profile, which matters a lot on
       Deep Freeze machines where profiles get recreated.
    6. Removes the OneDrive Run entry and Explorer sidebar entry from every user hive.
    7. Removes OneDrive scheduled tasks.
    8. Cleans leftover folders for every user profile (the old version only cleaned the
       account running the script, which is SYSTEM when deployed).

    A reboot is required afterwards.
    Exit codes: 0 = completed. Individual cleanup steps are best-effort.
    Log: %ProgramData%\DeepFreezeScripts\Logs\OneDriveRemoval.log
#>

if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'OneDriveRemoval.log') -Append | Out-Null

$OneDriveClsid = '{018D5C66-4533-4307-9B53-224DE2ED1FE6}'
$RunKeyPath    = 'Software\Microsoft\Windows\CurrentVersion\Run'

function Write-Step([string]$Message) { Write-Host "`n$Message" -ForegroundColor Cyan }

$exitCode = 0
try {
    # 1. Policy ------------------------------------------------------------------
    Write-Step '1/8 Applying DisableFileSyncNGSC policy...'
    $policyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive'
    New-Item -Path $policyPath -Force | Out-Null
    New-ItemProperty -Path $policyPath -Name 'DisableFileSyncNGSC' -Value 1 -PropertyType DWord -Force | Out-Null

    # 2. Stop processes -----------------------------------------------------------
    Write-Step '2/8 Stopping OneDrive...'
    Get-Process -Name 'OneDrive', 'OneDriveSetup' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

    # 3. Uninstallers -------------------------------------------------------------
    Write-Step '3/8 Running OneDrive uninstallers...'
    $uninstallers = @(
        @{ Path = "$env:SystemRoot\SysWOW64\OneDriveSetup.exe"; Args = '/uninstall' }
        @{ Path = "$env:SystemRoot\System32\OneDriveSetup.exe"; Args = '/uninstall' }
    )
    # Machine-wide (per-machine) installs live under Program Files\Microsoft OneDrive\<version>\
    foreach ($root in @(${env:ProgramFiles}, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
        Get-ChildItem -Path (Join-Path $root 'Microsoft OneDrive\*\OneDriveSetup.exe') -ErrorAction SilentlyContinue |
            ForEach-Object { $uninstallers += @{ Path = $_.FullName; Args = '/uninstall /allusers' } }
    }
    $ranOne = $false
    foreach ($u in $uninstallers) {
        if (Test-Path $u.Path) {
            Write-Host " - $($u.Path) $($u.Args)"
            $p = Start-Process -FilePath $u.Path -ArgumentList "$($u.Args) /silent" -Wait -PassThru -WindowStyle Hidden
            Write-Host "   exit code $($p.ExitCode)"
            $ranOne = $true
        }
    }
    if (-not $ranOne) { Write-Host ' - No uninstaller found (already removed).' }

    # 4. AppX ----------------------------------------------------------------------
    Write-Step '4/8 Removing OneDrive AppX packages...'
    Get-AppxPackage -AllUsers -Name '*OneDrive*' -ErrorAction SilentlyContinue |
        ForEach-Object { Remove-AppxPackage -Package $_.PackageFullName -AllUsers -ErrorAction SilentlyContinue }
    Get-AppxProvisionedPackage -Online | Where-Object DisplayName -like '*OneDrive*' |
        ForEach-Object { Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction SilentlyContinue | Out-Null }

    # 5. Default User profile (stops reinstall for new profiles) -------------------
    Write-Step '5/8 Removing OneDriveSetup from the Default User profile...'
    $defaultHive = Join-Path $env:SystemDrive 'Users\Default\NTUSER.DAT'
    if (Test-Path $defaultHive) {
        & reg.exe load 'HKU\DF_DefaultUser' $defaultHive | Out-Null
        if ($LASTEXITCODE -eq 0) {
            & reg.exe delete "HKU\DF_DefaultUser\$RunKeyPath" /v 'OneDriveSetup' /f 2>$null | Out-Null
            [GC]::Collect(); [GC]::WaitForPendingFinalizers()
            & reg.exe unload 'HKU\DF_DefaultUser' | Out-Null
            Write-Host ' - Default User profile updated.'
        }
        else { Write-Warning ' - Could not load the Default User hive.' }
    }

    # 6. Every loaded user hive ----------------------------------------------------
    Write-Step '6/8 Cleaning OneDrive entries for logged-on/loaded users...'
    if (-not (Test-Path 'HKU:\')) { New-PSDrive -Name HKU -PSProvider Registry -Root HKEY_USERS | Out-Null }
    Get-ChildItem 'HKU:\' | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' } | ForEach-Object {
        $sidRoot = "HKU:\$($_.PSChildName)"
        Remove-ItemProperty -Path "$sidRoot\$RunKeyPath" -Name 'OneDrive', 'OneDriveSetup' -ErrorAction SilentlyContinue
        Remove-Item -Path "$sidRoot\Software\Microsoft\OneDrive" -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Path "$sidRoot\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\$OneDriveClsid" -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Hide OneDrive from the Explorer navigation pane machine-wide (64- and 32-bit views).
    foreach ($clsidPath in "Registry::HKEY_CLASSES_ROOT\CLSID\$OneDriveClsid", "Registry::HKEY_CLASSES_ROOT\WOW6432Node\CLSID\$OneDriveClsid") {
        if (Test-Path $clsidPath) {
            New-ItemProperty -Path $clsidPath -Name 'System.IsPinnedToNameSpaceTree' -Value 0 -PropertyType DWord -Force | Out-Null
        }
    }

    # 7. Scheduled tasks -----------------------------------------------------------
    Write-Step '7/8 Removing OneDrive scheduled tasks...'
    Get-ScheduledTask -TaskName '*OneDrive*' -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host " - $($_.TaskName)"
        Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
    }

    # 8. Leftover folders ----------------------------------------------------------
    Write-Step '8/8 Removing leftover folders...'
    $folders = @(
        "$env:ProgramData\Microsoft OneDrive",
        "$env:SystemDrive\OneDriveTemp"
    )
    Get-ChildItem -Path (Join-Path $env:SystemDrive 'Users') -Directory -Force -ErrorAction SilentlyContinue |
        ForEach-Object { $folders += Join-Path $_.FullName 'AppData\Local\Microsoft\OneDrive' }
    foreach ($f in $folders) {
        if (Test-Path $f) {
            Remove-Item -Path $f -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path $f) { Write-Warning " - Could not fully remove $f (files in use?)" }
            else { Write-Host " - Removed $f" }
        }
    }

    Write-Host "`nAll removal steps completed. A REBOOT IS REQUIRED." -ForegroundColor Yellow
}
catch {
    Write-Warning "Unexpected error: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    Stop-Transcript | Out-Null
}
exit $exitCode
