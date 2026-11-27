#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Completely uninstalls the Configuration Manager (SCCM / MECM) client.

.DESCRIPTION
    1. Runs 'ccmsetup.exe /uninstall' and waits for it (and any child ccmsetup
       processes) to finish, with a timeout.
    2. Stops and deletes leftover client services.
    3. Removes the client's WMI namespaces (root\ccm, root\cimv2\sms).
    4. Removes leftover folders and files.
    5. Removes leftover registry keys and the SMS certificates (so a future
       reinstall gets a fresh identity instead of a duplicate GUID).

    A restart is recommended afterwards.
    Exit codes: 0 = completed, 1 = unexpected error.
    Log: %ProgramData%\DeepFreezeScripts\Logs\SCCMClientRemoval.log

.NOTES
    Original author: Kevin Phillips (v1.0, 2025-09-18)
    Version 2.0 - Waits for ccmsetup properly, deletes services, removes WMI
                  namespaces and SMS certificates, 64-bit relaunch so registry
                  cleanup hits the real (non-WOW6432Node) keys, logging.
#>

# From 32-bit PowerShell, HKLM:\SOFTWARE\Microsoft\CCM would redirect to WOW6432Node
# and the real keys would never be removed. Relaunch in 64-bit.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'SCCMClientRemoval.log') -Append | Out-Null

$UninstallTimeoutMinutes = 15

$Services = 'CcmExec', 'ccmsetup', 'smstsmgr', 'CmRcService'
$Folders  = "$env:windir\CCM", "$env:windir\ccmsetup", "$env:windir\ccmcache"
$Files    = "$env:windir\SMSCFG.ini", "$env:windir\SMS*.mif"
$RegKeys  = 'HKLM:\SOFTWARE\Microsoft\CCM',
            'HKLM:\SOFTWARE\Microsoft\CCMSetup',
            'HKLM:\SOFTWARE\Microsoft\SMS'

$exitCode = 0
try {
    # 1. Official uninstaller --------------------------------------------------------
    $ccmSetup = Join-Path $env:windir 'ccmsetup\ccmsetup.exe'
    if (Test-Path $ccmSetup) {
        Write-Host 'Running ccmsetup.exe /uninstall...' -ForegroundColor Cyan
        $p = Start-Process -FilePath $ccmSetup -ArgumentList '/uninstall' -Wait -PassThru
        Write-Host "ccmsetup exited with code $($p.ExitCode)."

        # ccmsetup can hand off to a child process; wait for all of them to finish.
        $deadline = (Get-Date).AddMinutes($UninstallTimeoutMinutes)
        while ((Get-Process -Name 'ccmsetup' -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
        }
        if (Get-Process -Name 'ccmsetup' -ErrorAction SilentlyContinue) {
            Write-Warning "ccmsetup still running after $UninstallTimeoutMinutes minutes; continuing with cleanup."
        }
    }
    else {
        Write-Host 'ccmsetup.exe not found; doing manual cleanup only.' -ForegroundColor Yellow
    }

    # 2. Services --------------------------------------------------------------------
    Write-Host "`nRemoving leftover services..." -ForegroundColor Cyan
    foreach ($name in $Services) {
        if (Get-Service -Name $name -ErrorAction SilentlyContinue) {
            Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
            & sc.exe delete $name | Out-Null
            Write-Host " - Stopped and deleted service $name"
        }
    }
    Get-Process -Name 'CcmExec', 'CmRcService' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

    # 3. WMI namespaces --------------------------------------------------------------
    Write-Host "`nRemoving WMI namespaces..." -ForegroundColor Cyan
    foreach ($ns in @(@{ Parent = 'root'; Name = 'ccm' }, @{ Parent = 'root\cimv2'; Name = 'sms' })) {
        $inst = Get-CimInstance -Namespace $ns.Parent -ClassName '__Namespace' -Filter "Name='$($ns.Name)'" -ErrorAction SilentlyContinue
        if ($inst) {
            $inst | Remove-CimInstance -ErrorAction SilentlyContinue
            Write-Host " - Removed $($ns.Parent)\$($ns.Name)"
        }
    }

    # 4. Folders and files -----------------------------------------------------------
    Write-Host "`nRemoving leftover folders and files..." -ForegroundColor Cyan
    foreach ($path in $Folders + $Files) {
        Get-Item -Path $path -Force -ErrorAction SilentlyContinue | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $_.FullName) { Write-Warning " - Could not fully remove $($_.FullName)" }
            else { Write-Host " - Removed $($_.FullName)" }
        }
    }

    # 5. Registry and certificates ---------------------------------------------------
    Write-Host "`nRemoving leftover registry keys and certificates..." -ForegroundColor Cyan
    foreach ($key in $RegKeys) {
        if (Test-Path $key) {
            Remove-Item -Path $key -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host " - Removed $key"
        }
    }
    if (Test-Path 'Cert:\LocalMachine\SMS') {
        Get-ChildItem 'Cert:\LocalMachine\SMS' | Remove-Item -Force -ErrorAction SilentlyContinue
        Write-Host ' - Removed SMS certificates'
    }

    Write-Host "`nSCCM client removal complete. A restart is recommended." -ForegroundColor Green
}
catch {
    Write-Warning "Unexpected error: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    Stop-Transcript | Out-Null
}
exit $exitCode
