#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Removes Microsoft Edge's first-run, sign-in, sync, import and promo pop-ups,
    so Edge simply opens.

.DESCRIPTION
    Writes machine-wide Edge policies (HKLM\SOFTWARE\Policies\Microsoft\Edge).
    They apply to every user, existing and new, the next time Edge starts. No
    per-profile work is needed. Every policy used here also works on standalone
    (workgroup) PCs that are not domain-joined or enrolled in Intune.

    What goes away:
      - The "Welcome to Microsoft Edge" first-run screens and splash screen
      - Sign-in and sync prompts
      - "Import your data from Chrome" at first run and on later launches
      - "Restore pages?" after Deep Freeze reboots (Edge treats them as a crash)
      - Asking to be made the default browser
      - Recommendations, promo tabs, Rewards, shopping pop-ups, the text-selection mini menu
      - The sidebar, and the MSN news feed on the new tab page

    Edge shows "Your browser is managed by your organization" in its menu
    afterwards. That's expected when policies are set.

    Run while the machine is THAWED. A frozen machine undoes every change at reboot.

    Exit codes: 0 = all steps succeeded
                1 = one or more steps failed
                3 = all steps succeeded, but the machine is FROZEN (changes will revert)
    Log: %ProgramData%\DeepFreezeScripts\Logs\EdgeFirstRunRemoval.log
#>

if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'EdgeFirstRunRemoval.log') -Append | Out-Null

if ($args.Count -gt 0) {
    Write-Warning "Ignoring unexpected arguments: $($args -join ' ')"
}

$EdgePolicy    = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
$script:Failed = @()
$isFrozen      = $false

function Invoke-Step {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Action)
    Write-Host "`n$Name..." -ForegroundColor Cyan
    try {
        & $Action
        Write-Host '[SUCCESS]' -ForegroundColor Green
    }
    catch {
        Write-Warning "[FAILED] $($_.Exception.Message)"
        $script:Failed += $Name
    }
}

function Set-EdgePolicy {
    param([string]$Name, [int]$Value)
    if (-not (Test-Path $EdgePolicy)) { New-Item -Path $EdgePolicy -Force -ErrorAction Stop | Out-Null }
    New-ItemProperty -Path $EdgePolicy -Name $Name -Value $Value -PropertyType DWord -Force -ErrorAction Stop | Out-Null
    Write-Host "  $Name = $Value"
}

# --- Deep Freeze state (informational) ----------------------------------------------
$dfc = @("$env:SystemRoot\SysWOW64\DFC.exe", "$env:SystemRoot\System32\DFC.exe") |
       Where-Object { Test-Path $_ } | Select-Object -First 1
if ($dfc) {
    & $dfc get /ISFROZEN *> $null
    if ($LASTEXITCODE -eq 1) {
        $isFrozen = $true
        Write-Warning 'Deep Freeze reports this machine is FROZEN. Changes will be lost at the next reboot. Thaw it and run again.'
    }
    elseif ($LASTEXITCODE -eq 0) { Write-Host 'Deep Freeze reports this machine is thawed.' -ForegroundColor Green }
    else { Write-Host "Could not determine Deep Freeze state (DFC exit $LASTEXITCODE)." }
}
else {
    Write-Host 'DFC.exe not found; skipping the frozen/thawed check.'
}

# --- 1. First run --------------------------------------------------------------------
Invoke-Step '1/4 First-run experience, import and restore prompts' {
    Set-EdgePolicy 'HideFirstRunExperience'   1  # No welcome screens / splash
    Set-EdgePolicy 'AutoImportAtFirstRun'     4  # 4 = don't import, skip the import page
    Set-EdgePolicy 'ImportOnEachLaunch'       0  # No "import from other browsers" prompt later
    Set-EdgePolicy 'HideRestoreDialogEnabled' 1  # No "Restore pages?" after a Deep Freeze reboot
    Set-EdgePolicy 'DefaultBrowserSettingEnabled' 0  # Never ask to be the default browser
}

# --- 2. Sign-in and sync -------------------------------------------------------------
Invoke-Step '2/4 Sign-in and sync' {
    Set-EdgePolicy 'BrowserSignin' 0  # 0 = sign-in disabled
    Set-EdgePolicy 'SyncDisabled'  1
}

# --- 3. Recommendations and promotions -----------------------------------------------
Invoke-Step '3/4 Recommendations, promos, Rewards and shopping pop-ups' {
    Set-EdgePolicy 'ShowRecommendationsEnabled'                      0
    Set-EdgePolicy 'SpotlightExperiencesAndRecommendationsEnabled'  0
    Set-EdgePolicy 'PersonalizationReportingEnabled'                0
    Set-EdgePolicy 'PromotionalTabsEnabled'                          0
    Set-EdgePolicy 'ShowMicrosoftRewards'                            0
    Set-EdgePolicy 'EdgeShoppingAssistantEnabled'                    0
    Set-EdgePolicy 'QuickSearchShowMiniMenu'                         0  # Pop-up menu when selecting text
}

# --- 4. Clutter ----------------------------------------------------------------------
Invoke-Step '4/4 Sidebar and new tab page news feed' {
    Set-EdgePolicy 'HubsSidebarEnabled'       0
    Set-EdgePolicy 'NewTabPageContentEnabled' 0  # No MSN news feed on the new tab page
}

# --- Summary --------------------------------------------------------------------------
Write-Host "`nClose and reopen Edge (or sign out) for the changes to take effect. Check them at edge://policy." -ForegroundColor Yellow

if ($script:Failed.Count -gt 0) {
    Write-Warning "`n$($script:Failed.Count) step(s) failed: $($script:Failed -join '; ')"
    $exitCode = 1
}
elseif ($isFrozen) {
    Write-Warning "`nAll steps succeeded, but the machine is FROZEN: the changes will revert at reboot."
    $exitCode = 3
}
else {
    Write-Host "`nAll steps succeeded." -ForegroundColor Green
    $exitCode = 0
}
Stop-Transcript | Out-Null
exit $exitCode
