#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Makes Google Chrome the default browser and removes Chrome's first-run,
    sign-in and "make default" prompts, so Chrome simply opens.

.DESCRIPTION
    Windows 10/11 block scripts from changing a user's default browser directly
    (the per-user choice is hash-protected). This script uses the supported
    enterprise method instead:

      1. Default browser
         - Writes a default-app-associations XML (http, https, .htm, .html, etc.
           -> Chrome) to %ProgramData%\DeepFreezeScripts.
         - Sets the "Set a default associations configuration file" policy to it.
           On DOMAIN-JOINED PCs Windows applies it at every sign-in, for every user.
           Windows IGNORES this policy on standalone (workgroup) PCs; on Entra-joined
           PCs it must come from Intune instead.
         - Also imports it with DISM. This works on any PC, but only for profiles
           created AFTER the script runs. Existing users keep their current default:
           on a workgroup PC, set it once by hand (Settings > Apps > Default apps)
           while thawed.

      2. Chrome first run and sign-in
         - Chrome policies (HKLM\SOFTWARE\Policies\Google\Chrome): sign-in off,
           sync off, sign-in interception off, profile picker off, promo/"what's new"
           tabs off, Privacy Sandbox prompt off, usage-stats prompt off, and
           "make Chrome default" check off (Windows handles that now).
         - initial_preferences / master_preferences next to chrome.exe: skip the
           first-run UI, no default-browser prompt, no import.
         - Drops the "First Run" marker into every existing profile and the Default
           (new-user) profile, so the welcome screen never shows.

      3. Edge
         - Stops Edge asking to be made the default browser.

    Users must sign out and back in (or reboot) for the default browser to switch.
    The Chrome first-run / sign-in settings (step 2) work on every PC.

    Run while the machine is THAWED. A frozen machine undoes every change at reboot.
    If Deep Freeze's DFC.exe is found, the script checks this and warns.

    Exit codes: 0 = all steps succeeded
                1 = Chrome not installed, or one or more steps failed
                3 = all steps succeeded, but the machine is FROZEN (changes will revert)
    Log: %ProgramData%\DeepFreezeScripts\Logs\ChromeDefaultBrowser.log
#>

# Policies and the Chrome folder live in 64-bit HKLM / Program Files: relaunch if a 32-bit agent started us.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$DataDir = Join-Path $env:ProgramData 'DeepFreezeScripts'
$LogDir  = Join-Path $DataDir 'Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'ChromeDefaultBrowser.log') -Append | Out-Null

if ($args.Count -gt 0) {
    Write-Warning "Ignoring unexpected arguments: $($args -join ' ')"
}

$AssocXml     = Join-Path $DataDir 'ChromeDefaultAssociations.xml'
$ChromePolicy = 'HKLM:\SOFTWARE\Policies\Google\Chrome'
$EdgePolicy   = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
$SystemPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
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

function Set-RegDword {
    param([string]$Path, [string]$Name, [int]$Value)
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force -ErrorAction Stop | Out-Null }
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType DWord -Force -ErrorAction Stop | Out-Null
    Write-Host "  $Name = $Value"
}

# Writes the "First Run" marker into a Chrome User Data folder.
function Set-FirstRunMarker {
    param([string]$ProfileRoot)
    $userData = Join-Path $ProfileRoot 'AppData\Local\Google\Chrome\User Data'
    New-Item -ItemType Directory -Path $userData -Force -ErrorAction Stop | Out-Null
    $marker = Join-Path $userData 'First Run'
    if (-not (Test-Path $marker)) { New-Item -ItemType File -Path $marker -Force -ErrorAction Stop | Out-Null }
    Write-Host "  $marker"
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

# --- Find Chrome (system-wide install) ----------------------------------------------
$chromeExe = @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
               "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe") |
             Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $chromeExe) {
    Write-Warning 'Google Chrome (system-wide install) was not found in Program Files. Install Chrome Enterprise first.'
    Stop-Transcript | Out-Null
    exit 1
}
$chromeDir = Split-Path $chromeExe -Parent
Write-Host "Chrome found: $chromeExe" -ForegroundColor Green

if (-not (Test-Path 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Classes\ChromeHTML')) {
    Write-Warning 'The ChromeHTML file type is not registered machine-wide. The default-browser association may not apply until Chrome is reinstalled system-wide.'
}

# --- 1. Default browser --------------------------------------------------------------
Invoke-Step '1/5 Writing the default app associations file' {
    $xml = @'
<?xml version="1.0" encoding="UTF-8"?>
<DefaultAssociations>
  <Association Identifier=".htm"   ProgId="ChromeHTML" ApplicationName="Google Chrome" />
  <Association Identifier=".html"  ProgId="ChromeHTML" ApplicationName="Google Chrome" />
  <Association Identifier=".shtml" ProgId="ChromeHTML" ApplicationName="Google Chrome" />
  <Association Identifier=".xht"   ProgId="ChromeHTML" ApplicationName="Google Chrome" />
  <Association Identifier=".xhtml" ProgId="ChromeHTML" ApplicationName="Google Chrome" />
  <Association Identifier="http"   ProgId="ChromeHTML" ApplicationName="Google Chrome" />
  <Association Identifier="https"  ProgId="ChromeHTML" ApplicationName="Google Chrome" />
</DefaultAssociations>
'@
    Set-Content -Path $AssocXml -Value $xml -Encoding UTF8 -Force -ErrorAction Stop
    Write-Host "  Wrote $AssocXml"
}

Invoke-Step '2/5 Applying the associations (policy for every sign-in + DISM for new profiles)' {
    if (-not (Test-Path $SystemPolicy)) { New-Item -Path $SystemPolicy -Force -ErrorAction Stop | Out-Null }
    New-ItemProperty -Path $SystemPolicy -Name 'DefaultAssociationsConfiguration' -Value $AssocXml `
        -PropertyType String -Force -ErrorAction Stop | Out-Null
    Write-Host "  DefaultAssociationsConfiguration = $AssocXml"

    $out = & dism.exe /Online /Import-DefaultAppAssociations:"$AssocXml" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "DISM import failed (exit $LASTEXITCODE): $($out -join ' ')" }
    Write-Host '  DISM import succeeded.'
}

# --- 2. Chrome policies --------------------------------------------------------------
Invoke-Step '3/5 Setting Chrome policies (no sign-in, no first-run or promo prompts)' {
    Set-RegDword $ChromePolicy 'BrowserSignin'                       0  # No "Sign in to Chrome"
    Set-RegDword $ChromePolicy 'SyncDisabled'                        1
    Set-RegDword $ChromePolicy 'SigninInterceptionEnabled'           0  # No "use this account in a new profile?" bubble
    Set-RegDword $ChromePolicy 'ProfilePickerOnStartupAvailability'  1  # Never show the profile picker
    Set-RegDword $ChromePolicy 'PromotionalTabsEnabled'              0  # No "What's new" / promo tabs
    Set-RegDword $ChromePolicy 'PrivacySandboxPromptEnabled'         0  # No "Enhanced ad privacy" dialog
    Set-RegDword $ChromePolicy 'MetricsReportingEnabled'             0  # No usage-stats question
    Set-RegDword $ChromePolicy 'DefaultBrowserSettingEnabled'        0  # No "Make Chrome default" banner; Windows handles it
}

# --- 3. Chrome initial preferences ---------------------------------------------------
Invoke-Step '4/5 Writing Chrome initial preferences and First Run markers' {
    $prefs = @'
{
  "distribution": {
    "skip_first_run_ui": true,
    "suppress_first_run_default_browser_prompt": true,
    "suppress_first_run_bubble": true,
    "import_bookmarks": false,
    "import_history": false,
    "import_home_page": false,
    "import_search_engine": false
  },
  "browser": {
    "check_default_browser": false
  },
  "sync_promo": {
    "show_on_first_run_allowed": false
  }
}
'@
    # Chrome reads "initial_preferences"; older builds read "master_preferences". Write both.
    # ASCII = no BOM, which Chrome's JSON parser requires.
    foreach ($name in 'initial_preferences', 'master_preferences') {
        $file = Join-Path $chromeDir $name
        Set-Content -Path $file -Value $prefs -Encoding Ascii -Force -ErrorAction Stop
        Write-Host "  Wrote $file"
    }

    # New users (Default profile) and every existing local profile.
    Set-FirstRunMarker "$env:SystemDrive\Users\Default"
    $skip = 'Default', 'Default User', 'Public', 'All Users'
    Get-ChildItem "$env:SystemDrive\Users" -Directory -Force -ErrorAction Stop |
        Where-Object { $skip -notcontains $_.Name -and (Test-Path (Join-Path $_.FullName 'NTUSER.DAT')) } |
        ForEach-Object { Set-FirstRunMarker $_.FullName }
}

# --- 4. Edge -------------------------------------------------------------------------
Invoke-Step '5/5 Stopping Edge from asking to be the default browser' {
    Set-RegDword $EdgePolicy 'DefaultBrowserSettingEnabled' 0
}

# --- Summary --------------------------------------------------------------------------
Write-Host "`nUsers must sign out and back in (or reboot) for Chrome to become their default browser." -ForegroundColor Yellow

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
