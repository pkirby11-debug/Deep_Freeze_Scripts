#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Completely removes Faronics WINSelect (silent uninstall, then a cleanup of every
    leftover it can find) without touching Deep Freeze or any other Faronics product.
    Only changes the machine when Deep Freeze reports it THAWED.

.DESCRIPTION
    For a machine where WINSelect says "Enabled" but enforces nothing (right-click,
    Task Manager and so on all still work for PA) and a normal uninstall/reinstall
    didn't fix it. After this script and a restart, the machine is as if WINSelect
    had never been installed, so a fresh install starts clean.

    It starts with a report you can compare against a working machine:
    Windows edition, version and build (with UBR), the WINSelect version(s)
    registered, and every WINSelect component it found. A WINSelect build that
    doesn't support the Windows build is a common cause of "enabled but nothing is
    blocked". -ReportOnly stops after the report (no change, works while frozen).

    What it removes (only items whose name or path contains "WINSelect"/"WinSel";
    anything that also looks like Deep Freeze, DFServ, DFC, the Faronics Cloud agent
    or another Faronics product is skipped and logged):
      1. Running WINSelect processes are stopped.
      2. Silent uninstall of every registered WINSelect product:
         msiexec /x {ProductCode} /qn /norestart (10-minute limit). An installer
         that isn't MSI is not run (it may wait for input); the cleanup below covers it.
      3. WINSelect services and drivers: stopped and deleted. A driver name is also
         taken out of any device class UpperFilters/LowerFilters list FIRST.
         (A deleted keyboard/mouse filter left in that list = no keyboard or
         mouse after the restart.)
      4. Folders: Program Files, Program Files (x86), ProgramData, every user's
         AppData, Start Menu and the install folder the uninstall entry names.
         Only the WINSelect folder is removed, never the parent Faronics folder
         (Deep Freeze lives there). Locked files are deleted at the next restart.
      5. Registry: HKLM\SOFTWARE\Faronics\WINSelect (both 32 and 64-bit views),
         its Uninstall entry, its Windows Installer registration if msiexec
         couldn't remove it, Run/RunOnce values, Image File Execution Options
         debuggers, and a Winlogon Shell/Userinit that points at WINSelect
         (put back to explorer.exe / userinit.exe).
      6. Every user's registry (loaded, or NTUSER.DAT loaded temporarily, plus the
         Default profile): Software\Faronics\WINSelect, Run values, a per-user Shell.
         Explorer/System lockdown policies (NoViewContextMenu, DisableTaskMgr...)
         are LISTED; -ClearUserPolicies also deletes them.
      7. Scheduled tasks and Startup shortcuts that point at WINSelect.
      8. A second look for anything still left, then -Restart or a reminder.

    Exit codes: 0 = WINSelect removed (or not installed). Restart to finish.
                1 = something could not be removed (the log lists each item)
                3 = machine FROZEN, nothing changed (-ReportOnly still reports)
    Log: %ProgramData%\DeepFreezeScripts\Logs\UninstallWINSelect.log

.PARAMETER ReportOnly
    Report Windows build, WINSelect version and what would be removed. Change nothing.

.PARAMETER ClearUserPolicies
    Also delete the usual kiosk lockdown policy values from every user's registry.
    Leave it off if those users get policies from something other than WINSelect.

.PARAMETER Restart
    Restart with a 2-minute warning when done (needed to finish removing drivers
    and locked files). Keep the machine thawed until it has restarted.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\UninstallWINSelect.ps1 -ReportOnly
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\UninstallWINSelect.ps1 -Restart
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\UninstallWINSelect.ps1 -ClearUserPolicies -Restart
#>
# No [CmdletBinding()] on purpose: deployment consoles sometimes pass extra text as
# script arguments. A plain param block puts anything it doesn't recognise in $args.
param(
    [switch]$ReportOnly,
    [switch]$ClearUserPolicies,
    [switch]$Restart
)

# HKLM\SOFTWARE and Program Files must be the 64-bit ones: relaunch if a 32-bit agent started us.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess -and $PSCommandPath) {
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    foreach ($sw in 'ReportOnly', 'ClearUserPolicies', 'Restart') {
        if ((Get-Variable $sw -ValueOnly).IsPresent) { $relaunchArgs += "-$sw" }
    }
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" @relaunchArgs
    exit $LASTEXITCODE
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'UninstallWINSelect.log') -Append | Out-Null
if ($args.Count -gt 0) { Write-Warning "Ignoring unexpected arguments: $($args -join ' ')" }

# What counts as WINSelect, and what must never be touched even if it matches.
$Include = 'WIN\s*Select|WinSel'
$Exclude = 'Deep\s*Freeze|DFServ|DF5Serv|DFC\.exe|FrzState|DFAgent|Faronics\s*(Cloud|Core|Anti|Insight|Power|Data|Device|Anti-Executable|Imaging|System\s*Profiler)|FWAService|FWASvc|\\FWA\\'

$script:Failures = New-Object System.Collections.Generic.List[string]
$script:Removed  = New-Object System.Collections.Generic.List[string]
$script:OnReboot = New-Object System.Collections.Generic.List[string]

function Stop-Script([int]$Code) {
    Stop-Transcript | Out-Null
    exit $Code
}

function Test-IsWinSelect([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    if ($Text -notmatch $Include) { return $false }
    if ($Text -match $Exclude) { Write-Warning "  skipped (looks like another Faronics product): $Text"; return $false }
    return $true
}

function Format-Code([int64]$Code) {
    # Show both forms: msiexec returns decimal (1603, 3010); NTSTATUS/HRESULT read as hex.
    '{0} (0x{1:X8})' -f $Code, ($Code -band 0xFFFFFFFFL)
}

function Add-Removed([string]$What)  { $script:Removed.Add($What);  Write-Host "  removed: $What" -ForegroundColor Green }
function Add-Failure([string]$What)  { $script:Failures.Add($What); Write-Warning "  FAILED: $What" }
function Write-Plan([string]$What)   { Write-Host "  would remove: $What" -ForegroundColor Yellow }

# Returns Frozen, Thawed, NotInstalled or Unknown. (Same check as WindowsUpdateMaintenance.ps1.)
function Get-DeepFreezeState {
    $dfc = @("$env:SystemRoot\SysWOW64\DFC.exe", "$env:SystemRoot\System32\DFC.exe") |
           Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($dfc) {
        & $dfc get /ISFROZEN *> $null
        switch ($LASTEXITCODE) { 1 { return 'Frozen' } 0 { return 'Thawed' } default { return 'Unknown' } }
    }
    if (Get-Service -Name DFServ -ErrorAction SilentlyContinue) { return 'Unknown' }   # Deep Freeze present, no DFC
    return 'NotInstalled'
}

# Delete-at-restart for files Windows won't let go of.
try {
Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DfsPendingDelete {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool MoveFileEx(string existing, string replacement, int flags);
    public static int Schedule(string path) {
        // 4 = MOVEFILE_DELAY_UNTIL_REBOOT; a null target means delete.
        return MoveFileEx(path, null, 4) ? 0 : Marshal.GetLastWin32Error();
    }
}
'@
} catch { Write-Warning "Delete-at-restart helper not available: $($_.Exception.Message)" }

function Remove-PathCompletely([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if ($ReportOnly) { Write-Plan $Path; return }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $Path)) { Add-Removed $Path; return }

    # Something is locked: queue what's left (files first, then folders deepest first).
    $left = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue)
    $files = @($left | Where-Object { -not $_.PSIsContainer } | ForEach-Object FullName)
    $dirs  = @($left | Where-Object { $_.PSIsContainer } | ForEach-Object FullName | Sort-Object Length -Descending)
    if ((Get-Item -LiteralPath $Path -Force).PSIsContainer) { $dirs += $Path } else { $files += $Path }
    $bad = 0
    foreach ($p in @($files) + @($dirs)) {
        $err = 1
        try { $err = [DfsPendingDelete]::Schedule($p) } catch { }
        if ($err -ne 0) { $bad++ }
    }
    if ($bad -eq 0) {
        $script:OnReboot.Add($Path)
        Write-Host "  in use, deleted at restart: $Path ($($files.Count) file(s))" -ForegroundColor Yellow
    }
    else { Add-Failure "$Path ($bad item(s) could not be deleted or queued for restart)" }
}

function Remove-RegKey([string]$Key) {
    if (-not (Test-Path -LiteralPath $Key)) { return }
    if ($ReportOnly) { Write-Plan $Key; return }
    try { Remove-Item -LiteralPath $Key -Recurse -Force -ErrorAction Stop; Add-Removed $Key }
    catch { Add-Failure "$Key : $($_.Exception.Message)" }
}

function Remove-RegValue([string]$Key, [string]$Name) {
    if ($ReportOnly) { Write-Plan "$Key : $Name"; return }
    try { Remove-ItemProperty -LiteralPath $Key -Name $Name -Force -ErrorAction Stop; Add-Removed "$Key : $Name" }
    catch { Add-Failure "$Key : $Name : $($_.Exception.Message)" }
}

# {12345678-ABCD-EF01-2345-6789ABCDEF01} -> the "packed" form Windows Installer uses as a key name.
function ConvertTo-PackedGuid([string]$Guid) {
    $g = $Guid.Trim('{}').Replace('-', '').ToUpper()
    if ($g.Length -ne 32) { return $null }
    $rev = { param($s) -join ($s.ToCharArray()[($s.Length - 1)..0]) }
    $out = (& $rev $g.Substring(0, 8)) + (& $rev $g.Substring(8, 4)) + (& $rev $g.Substring(12, 4))
    for ($i = 16; $i -lt 32; $i += 2) { $out += "$($g[$i + 1])$($g[$i])" }
    $out
}

# Folder from a service ImagePath / command line ("C:\x\y.exe" -arg, \SystemRoot\..., \??\C:\...).
function Get-ExePath([string]$CommandLine) {
    if (-not $CommandLine) { return $null }
    $c = $CommandLine.Trim()
    if ($c.StartsWith('"')) { $end = $c.IndexOf('"', 1); $c = if ($end -gt 1) { $c.Substring(1, $end - 1) } else { $c.Trim('"') } }
    elseif ($c -match '^(.+?\.(exe|sys|dll))\b') { $c = $Matches[1] }
    $c = $c -replace '^\\\?\?\\', '' -replace '^\\SystemRoot\\', "$env:SystemRoot\" -replace '^System32\\', "$env:SystemRoot\System32\"
    [Environment]::ExpandEnvironmentVariables($c)
}

# ==========================================================================================
# Report
# ==========================================================================================
Write-Host "Uninstall WINSelect started $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') on $env:COMPUTERNAME$(if ($ReportOnly) { ' (REPORT ONLY)' })"
Write-Host "Running as: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
$dfState = Get-DeepFreezeState
Write-Host "Deep Freeze state: $dfState"

$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
Write-Host "Windows: $($os.Caption) $($cv.DisplayVersion) build $($cv.CurrentBuild).$($cv.UBR) ($($os.OSArchitecture)), installed $($os.InstallDate), last boot $($os.LastBootUpTime)"

# Registered products (machine-wide in both views, and per-user installs of loaded hives).
$uninstallRoots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
) + @(Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue |
      Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' } |
      ForEach-Object { "Registry::HKEY_USERS\$($_.PSChildName)\Software\Microsoft\Windows\CurrentVersion\Uninstall" })
$products = @()
foreach ($root in $uninstallRoots) {
    foreach ($k in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
        if (-not (Test-IsWinSelect "$($p.DisplayName)")) { continue }
        $code = $null
        if ($k.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') { $code = $k.PSChildName }
        elseif ("$($p.UninstallString)" -match '(?i)msiexec.*?(\{[0-9A-F-]{36}\})') { $code = $Matches[1] }
        $products += [pscustomobject]@{
            Name = $p.DisplayName; Version = $p.DisplayVersion; Key = $k.PSPath; ProductCode = $code
            InstallLocation = $p.InstallLocation; UninstallString = $p.UninstallString; InstallDate = $p.InstallDate
        }
    }
}
Write-Host "`nWINSelect products registered: $($products.Count)" -ForegroundColor Cyan
foreach ($p in $products) {
    Write-Host "  $($p.Name)  version $($p.Version)  installed $($p.InstallDate)"
    Write-Host "    product code: $(if ($p.ProductCode) { $p.ProductCode } else { '(not MSI)' })  uninstall: $($p.UninstallString)"
    if ($p.InstallLocation) { Write-Host "    location: $($p.InstallLocation)" }
}

# Services and drivers.
$services = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue) + @(Get-CimInstance Win32_SystemDriver -ErrorAction SilentlyContinue)
$wsServices = @($services | Where-Object { Test-IsWinSelect "$($_.Name) $($_.DisplayName) $($_.PathName) $($_.Description)" })
Write-Host "`nWINSelect services/drivers: $($wsServices.Count)" -ForegroundColor Cyan
foreach ($s in $wsServices) { Write-Host "  $($s.Name) [$($s.CreationClassName -replace 'Win32_','')] '$($s.DisplayName)' state=$($s.State) start=$($s.StartMode) path=$($s.PathName)" }

# Processes.
$wsProcs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID -and (Test-IsWinSelect "$($_.ProcessName) $($_.Path) $($_.Description)") })
Write-Host "`nWINSelect processes running: $($wsProcs.Count)" -ForegroundColor Cyan
foreach ($pr in $wsProcs) { Write-Host "  $($pr.ProcessName) (PID $($pr.Id), session $($pr.SessionId)) $($pr.Path)  file version $($pr.MainModule.FileVersion)" }

# Version of the files on disk, in case the registered version is out of step with them.
$baseDirs = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) | Where-Object { $_ } | Select-Object -Unique
$folders = New-Object System.Collections.Generic.List[string]
foreach ($b in $baseDirs) {
    foreach ($fd in @(Get-ChildItem -LiteralPath (Join-Path $b 'Faronics') -Directory -Force -ErrorAction SilentlyContinue)) {
        if (Test-IsWinSelect $fd.FullName) { $folders.Add($fd.FullName) }
    }
    foreach ($fd in @(Get-ChildItem -LiteralPath $b -Directory -Force -ErrorAction SilentlyContinue)) {
        if (Test-IsWinSelect $fd.Name) { $folders.Add($fd.FullName) }
    }
}
foreach ($p in $products) {
    $loc = "$($p.InstallLocation)".Trim('"').TrimEnd('\')
    if ($loc -and (Test-IsWinSelect (Split-Path $loc -Leaf)) -and (Test-Path -LiteralPath $loc)) { $folders.Add($loc) }
}
foreach ($s in $wsServices) {
    $exe = Get-ExePath $s.PathName
    if ($exe) {
        $dir = Split-Path $exe -Parent
        if ($dir -and (Test-IsWinSelect (Split-Path $dir -Leaf))) { $folders.Add($dir) }
    }
}
$folders = @($folders | Sort-Object -Unique)
Write-Host "`nWINSelect folders: $($folders.Count)" -ForegroundColor Cyan
foreach ($f in $folders) {
    Write-Host "  $f"
    foreach ($exe in @(Get-ChildItem -LiteralPath $f -Filter *.exe -Recurse -Force -ErrorAction SilentlyContinue | Select-Object -First 6)) {
        Write-Host "    $($exe.Name)  $($exe.VersionInfo.FileVersion)"
    }
}

# ==========================================================================================
# Stop here when frozen or report-only
# ==========================================================================================
if ($dfState -eq 'Frozen' -and -not $ReportOnly) {
    Write-Warning 'Machine is FROZEN: WINSelect would be back after the next restart. No change made. Thaw it (or run this in the maintenance window) and run again. (-ReportOnly works while frozen.)'
    Stop-Script 3
}
if ($dfState -eq 'Unknown' -and -not $ReportOnly) {
    Write-Warning 'Deep Freeze is installed but its state could not be read. Continuing; if the machine is frozen the changes will be undone at restart.'
}

if ($ReportOnly) { Write-Host "`nREPORT ONLY: listing what a real run would remove." -ForegroundColor Yellow }

# ==========================================================================================
# 1. Stop processes
# ==========================================================================================
Write-Host "`n[1] Processes" -ForegroundColor Cyan
foreach ($pr in $wsProcs) {
    if ($ReportOnly) { Write-Plan "process $($pr.ProcessName) (PID $($pr.Id))"; continue }
    try { Stop-Process -Id $pr.Id -Force -ErrorAction Stop; Write-Host "  stopped $($pr.ProcessName) (PID $($pr.Id))" }
    catch { Write-Warning "  could not stop $($pr.ProcessName) (PID $($pr.Id)): $($_.Exception.Message)" }
}

# ==========================================================================================
# 2. Silent uninstall
# ==========================================================================================
Write-Host "`n[2] Uninstall" -ForegroundColor Cyan
if ($products.Count -eq 0) { Write-Host '  nothing registered.' }
foreach ($p in $products) {
    if (-not $p.ProductCode) {
        Write-Warning "  '$($p.Name)' has no MSI product code; its installer is not run (it may wait for input). The cleanup below removes it."
        continue
    }
    if ($ReportOnly) { Write-Plan "msiexec /x $($p.ProductCode) /qn /norestart  ($($p.Name) $($p.Version))"; continue }
    $msiLog = Join-Path $LogDir "UninstallWINSelect-msi-$($p.ProductCode.Trim('{}')).log"
    Write-Host "  msiexec /x $($p.ProductCode) /qn /norestart  (msi log: $msiLog)"
    try {
        $proc = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -PassThru -WindowStyle Hidden `
                -ArgumentList @('/x', $p.ProductCode, '/qn', '/norestart', 'REBOOT=ReallySuppress', '/l*v', "`"$msiLog`"")
        if (-not $proc.WaitForExit(600000)) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            Write-Warning '  msiexec still running after 10 minutes (probably waiting for a password or prompt); stopped it. Cleaning up by hand instead.'
            continue
        }
        $code = $proc.ExitCode
        switch ($code) {
            0       { Write-Host "  uninstalled, exit $(Format-Code $code)" -ForegroundColor Green }
            3010    { Write-Host "  uninstalled, restart required, exit $(Format-Code $code)" -ForegroundColor Green }
            1641    { Write-Host "  uninstalled, restart started by installer, exit $(Format-Code $code)" -ForegroundColor Green }
            1605    { Write-Host "  Windows Installer says it isn't installed, exit $(Format-Code $code); cleaning up the registration by hand." }
            default { Write-Warning "  msiexec failed, exit $(Format-Code $code). Common: 1603 = the uninstall itself failed (WINSelect may block removal while enabled). Cleaning up by hand instead; details in $msiLog" }
        }
    }
    catch { Write-Warning "  could not run msiexec: $($_.Exception.Message). Cleaning up by hand instead." }
}

# Anything the uninstall started back up (or a watchdog restarted) goes again.
if (-not $ReportOnly) {
    Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.Id -ne $PID -and (Test-IsWinSelect "$($_.ProcessName) $($_.Path)") } |
        ForEach-Object { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }
}

# ==========================================================================================
# 3. Services and drivers
# ==========================================================================================
Write-Host "`n[3] Services and drivers" -ForegroundColor Cyan
$services = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue) + @(Get-CimInstance Win32_SystemDriver -ErrorAction SilentlyContinue)
$wsServices = @($services | Where-Object { Test-IsWinSelect "$($_.Name) $($_.DisplayName) $($_.PathName) $($_.Description)" })
if ($wsServices.Count -eq 0) { Write-Host '  none left.' }
$svcNames = @($wsServices | ForEach-Object Name)

# Filter lists first, or a removed keyboard/mouse filter driver leaves the device dead at boot.
if ($svcNames.Count -gt 0) {
    $filterKeys = @('HKLM:\SYSTEM\CurrentControlSet\Control\Class') |
        ForEach-Object { Get-ChildItem -LiteralPath $_ -ErrorAction SilentlyContinue }
    foreach ($ck in $filterKeys) {
        foreach ($vn in 'UpperFilters', 'LowerFilters') {
            $val = (Get-ItemProperty -LiteralPath $ck.PSPath -Name $vn -ErrorAction SilentlyContinue).$vn
            if (-not $val) { continue }
            $keep = @($val | Where-Object { $svcNames -notcontains $_ })
            if ($keep.Count -eq @($val).Count) { continue }
            $desc = "$($ck.PSChildName) $vn : $($val -join ',') -> $($keep -join ',')"
            if ($ReportOnly) { Write-Plan "filter entry $desc"; continue }
            try {
                if ($keep.Count -gt 0) { Set-ItemProperty -LiteralPath $ck.PSPath -Name $vn -Value ([string[]]$keep) -Type MultiString -ErrorAction Stop }
                else { Remove-ItemProperty -LiteralPath $ck.PSPath -Name $vn -ErrorAction Stop }
                Add-Removed "filter entry $desc"
            }
            catch { Add-Failure "filter entry $desc : $($_.Exception.Message)" }
        }
    }
}

foreach ($s in $wsServices) {
    $exe = Get-ExePath $s.PathName
    if ($ReportOnly) { Write-Plan "service/driver $($s.Name) ($exe)"; continue }
    & sc.exe config $s.Name start= disabled 2>&1 | Out-Null
    if ($s.State -ne 'Stopped') {
        & sc.exe stop $s.Name 2>&1 | Out-Null
        Start-Sleep -Seconds 3
    }
    $out = & sc.exe delete $s.Name 2>&1
    $code = $LASTEXITCODE
    # 1072 = marked for deletion (finishes at restart). 1060 = already gone.
    if ($code -eq 0 -or $code -eq 1072 -or $code -eq 1060) { Add-Removed "service/driver $($s.Name) (sc delete exit $(Format-Code $code))" }
    else {
        # sc can't delete a service whose key WINSelect protected; remove the key directly.
        $svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.Name)"
        try { Remove-Item -LiteralPath $svcKey -Recurse -Force -ErrorAction Stop; Add-Removed "service/driver key $svcKey (sc delete exit $(Format-Code $code))" }
        catch { Add-Failure "service/driver $($s.Name): sc delete exit $(Format-Code $code) $out; $($_.Exception.Message)" }
    }
    # Binary outside the WINSelect folder (drivers sit in System32\drivers): remove it too.
    if ($exe -and (Test-Path -LiteralPath $exe) -and (Test-IsWinSelect "$($s.Name) $exe")) {
        $inFolder = $folders | Where-Object { $exe.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }
        if (-not $inFolder) { Remove-PathCompletely $exe }
    }
}

# ==========================================================================================
# 4. Folders
# ==========================================================================================
Write-Host "`n[4] Folders" -ForegroundColor Cyan
$profileDirs = @(Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue | Where-Object { -not $_.Special -and $_.LocalPath } | ForEach-Object LocalPath)
$profileDirs += Join-Path (Split-Path $env:PUBLIC -Parent) 'Default'
$profileDirs += $env:PUBLIC
$userBases = foreach ($pd in $profileDirs) {
    "$pd\AppData\Local", "$pd\AppData\Roaming", "$pd\AppData\LocalLow", "$pd\AppData\Roaming\Microsoft\Windows\Start Menu\Programs", "$pd\Desktop"
}
$userBases += "$env:ProgramData\Microsoft\Windows\Start Menu\Programs"
$allFolders = New-Object System.Collections.Generic.List[string]
$folders | ForEach-Object { $allFolders.Add($_) }
foreach ($ub in $userBases) {
    foreach ($fd in @(Get-ChildItem -LiteralPath (Join-Path $ub 'Faronics') -Force -ErrorAction SilentlyContinue)) {
        if (Test-IsWinSelect $fd.Name) { $allFolders.Add($fd.FullName) }
    }
    foreach ($fd in @(Get-ChildItem -LiteralPath $ub -Force -ErrorAction SilentlyContinue)) {
        if (Test-IsWinSelect $fd.Name) { $allFolders.Add($fd.FullName) }   # folders and .lnk shortcuts
    }
}
$allFolders = @($allFolders | Sort-Object -Unique)
if ($allFolders.Count -eq 0) { Write-Host '  none found.' }
foreach ($f in $allFolders) { Remove-PathCompletely $f }

# ==========================================================================================
# 5. Machine registry
# ==========================================================================================
Write-Host "`n[5] Machine registry" -ForegroundColor Cyan
foreach ($sw in 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node') {
    foreach ($k in @(Get-ChildItem -LiteralPath "$sw\Faronics" -ErrorAction SilentlyContinue)) {
        if (Test-IsWinSelect $k.PSChildName) { Remove-RegKey $k.PSPath }
    }
    foreach ($k in @(Get-ChildItem -LiteralPath $sw -ErrorAction SilentlyContinue)) {
        if (Test-IsWinSelect $k.PSChildName) { Remove-RegKey $k.PSPath }
    }
    foreach ($run in 'Run', 'RunOnce', 'RunOnceEx') {
        $rk = "$sw\Microsoft\Windows\CurrentVersion\$run"
        $props = Get-ItemProperty -LiteralPath $rk -ErrorAction SilentlyContinue
        if (-not $props) { continue }
        foreach ($v in $props.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }) {
            if (Test-IsWinSelect "$($v.Name) $($v.Value)") { Remove-RegValue $rk $v.Name }
        }
    }
    # Image File Execution Options: kiosk tools sometimes "block" apps with a Debugger value.
    foreach ($k in @(Get-ChildItem -LiteralPath "$sw\Microsoft\Windows NT\CurrentVersion\Image File Execution Options" -ErrorAction SilentlyContinue)) {
        $dbg = (Get-ItemProperty -LiteralPath $k.PSPath -Name Debugger -ErrorAction SilentlyContinue).Debugger
        if ($dbg -and (Test-IsWinSelect $dbg)) { Remove-RegValue $k.PSPath 'Debugger' }
    }
}

# Winlogon Shell / Userinit pointing at WINSelect (kiosk shell replacement).
$wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$wlp = Get-ItemProperty -LiteralPath $wl -ErrorAction SilentlyContinue
Write-Host "  Winlogon Shell=$($wlp.Shell)  Userinit=$($wlp.Userinit)"
foreach ($pair in @(@('Shell', 'explorer.exe'), @('Userinit', "$env:SystemRoot\system32\userinit.exe,"))) {
    $cur = $wlp.($pair[0])
    if ($cur -and (Test-IsWinSelect $cur)) {
        if ($ReportOnly) { Write-Plan "Winlogon $($pair[0]) '$cur' -> '$($pair[1])'"; continue }
        try { Set-ItemProperty -LiteralPath $wl -Name $pair[0] -Value $pair[1] -Type String -ErrorAction Stop; Add-Removed "Winlogon $($pair[0]) '$cur' (now '$($pair[1])')" }
        catch { Add-Failure "Winlogon $($pair[0]) : $($_.Exception.Message)" }
    }
}

# Uninstall entries, and the Windows Installer registration if msiexec didn't take it away.
foreach ($p in $products) {
    if ($p.ProductCode -and -not $ReportOnly) {
        $packed = ConvertTo-PackedGuid $p.ProductCode
        $stillThere = $packed -and (Test-Path "HKLM:\SOFTWARE\Classes\Installer\Products\$packed")
        if ($stillThere) {
            Write-Host "  Windows Installer still lists $($p.ProductCode) (packed $packed); removing its registration so a reinstall starts clean."
            Remove-RegKey "HKLM:\SOFTWARE\Classes\Installer\Products\$packed"
            Remove-RegKey "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18\Products\$packed"
            foreach ($uf in @(Get-ChildItem 'HKLM:\SOFTWARE\Classes\Installer\UpgradeCodes' -ErrorAction SilentlyContinue)) {
                $vals = Get-ItemProperty -LiteralPath $uf.PSPath -ErrorAction SilentlyContinue
                if ($vals -and $vals.PSObject.Properties.Name -contains $packed) { Remove-RegValue $uf.PSPath $packed }
            }
        }
    }
    Remove-RegKey $p.Key
}

# ==========================================================================================
# 6. Every user's registry
# ==========================================================================================
Write-Host "`n[6] User registry" -ForegroundColor Cyan
$lockdownValues = @{
    'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' = @(
        'NoViewContextMenu', 'NoTrayContextMenu', 'NoRun', 'NoControlPanel', 'NoDesktop', 'NoClose', 'NoLogoff',
        'NoFind', 'NoWinKeys', 'NoDrives', 'NoViewOnDrive', 'NoFolderOptions', 'NoStartMenuMorePrograms',
        'NoSetTaskbar', 'NoTrayItemsDisplay', 'NoFileMenu', 'NoNetConnectDisconnect', 'RestrictRun', 'DisallowRun',
        'NoChangeStartMenu', 'NoSMHelp', 'NoDispCPL', 'NoPropertiesMyComputer', 'NoStartMenuPinnedList')
    'Software\Microsoft\Windows\CurrentVersion\Policies\System' = @(
        'DisableTaskMgr', 'DisableRegistryTools', 'DisableLockWorkstation', 'DisableChangePassword', 'NoDispCPL', 'NoDispAppearancePage')
    'Software\Policies\Microsoft\Windows\System' = @('DisableCMD')
}
$hives = @()
foreach ($h in @(Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$|^\.DEFAULT$' })) {
    $hives += [pscustomobject]@{ Label = $h.PSChildName; Root = "Registry::HKEY_USERS\$($h.PSChildName)"; Mount = $null }
}
$loadedSids = @($hives | ForEach-Object Label)
$toLoad = @(Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue |
            Where-Object { -not $_.Special -and $_.SID -like 'S-1-5-21-*' -and $loadedSids -notcontains $_.SID } |
            ForEach-Object { [pscustomobject]@{ Label = $_.SID; Dat = Join-Path $_.LocalPath 'NTUSER.DAT' } })
$toLoad += [pscustomobject]@{ Label = 'Default profile'; Dat = Join-Path (Split-Path $env:PUBLIC -Parent) 'Default\NTUSER.DAT' }
$n = 0
foreach ($t in $toLoad) {
    if (-not (Test-Path -LiteralPath $t.Dat)) { continue }
    $mount = "DFS_WS_$n"; $n++
    & reg.exe load "HKU\$mount" "$($t.Dat)" 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { $hives += [pscustomobject]@{ Label = $t.Label; Root = "Registry::HKEY_USERS\$mount"; Mount = $mount } }
    else { Write-Warning "  could not load $($t.Dat) (exit $LASTEXITCODE); skipped." }
}

foreach ($h in $hives) {
    $who = $h.Label
    try { if ($who -like 'S-1-5-21-*') { $who = "$((New-Object Security.Principal.SecurityIdentifier $h.Label).Translate([Security.Principal.NTAccount]).Value) ($($h.Label))" } } catch { }
    Write-Host "  -- $who"
    foreach ($k in @(Get-ChildItem -LiteralPath "$($h.Root)\Software\Faronics" -ErrorAction SilentlyContinue)) {
        if (Test-IsWinSelect $k.PSChildName) { Remove-RegKey $k.PSPath }
    }
    foreach ($k in @(Get-ChildItem -LiteralPath "$($h.Root)\Software" -ErrorAction SilentlyContinue)) {
        if (Test-IsWinSelect $k.PSChildName) { Remove-RegKey $k.PSPath }
    }
    foreach ($run in 'Run', 'RunOnce') {
        $rk = "$($h.Root)\Software\Microsoft\Windows\CurrentVersion\$run"
        $props = Get-ItemProperty -LiteralPath $rk -ErrorAction SilentlyContinue
        if (-not $props) { continue }
        foreach ($v in $props.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }) {
            if (Test-IsWinSelect "$($v.Name) $($v.Value)") { Remove-RegValue $rk $v.Name }
        }
    }
    $uwl = "$($h.Root)\Software\Microsoft\Windows NT\CurrentVersion\Winlogon"
    $ushell = (Get-ItemProperty -LiteralPath $uwl -Name Shell -ErrorAction SilentlyContinue).Shell
    if ($ushell) {
        Write-Host "    per-user Shell = $ushell"
        if (Test-IsWinSelect $ushell) { Remove-RegValue $uwl 'Shell' }
    }
    foreach ($rel in $lockdownValues.Keys) {
        $pk = "$($h.Root)\$rel"
        $props = Get-ItemProperty -LiteralPath $pk -ErrorAction SilentlyContinue
        if (-not $props) { continue }
        foreach ($name in $lockdownValues[$rel]) {
            if ($props.PSObject.Properties.Name -notcontains $name) { continue }
            if ($ClearUserPolicies -and -not $ReportOnly) { Remove-RegValue $pk $name }
            else { Write-Host "    policy $rel\$name = $($props.$name)$(if (-not $ClearUserPolicies) { ' (kept; -ClearUserPolicies removes it)' })" }
        }
        foreach ($sub in 'DisallowRun', 'RestrictRun') {
            if ((Split-Path $rel -Leaf) -eq 'Explorer' -and (Test-Path -LiteralPath "$pk\$sub")) {
                if ($ClearUserPolicies -and -not $ReportOnly) { Remove-RegKey "$pk\$sub" }
                else { Write-Host "    policy list $rel\$sub present" }
            }
        }
    }
}

foreach ($h in $hives | Where-Object Mount) {
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    & reg.exe unload "HKU\$($h.Mount)" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Start-Sleep -Seconds 2; [GC]::Collect()
        & reg.exe unload "HKU\$($h.Mount)" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "  could not unload HKU\$($h.Mount) ($($h.Label)); it unloads at restart." }
    }
}

# ==========================================================================================
# 7. Scheduled tasks
# ==========================================================================================
Write-Host "`n[7] Scheduled tasks" -ForegroundColor Cyan
$tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
    Test-IsWinSelect "$($_.TaskPath)$($_.TaskName) $(($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ')"
})
if ($tasks.Count -eq 0) { Write-Host '  none found.' }
foreach ($t in $tasks) {
    if ($ReportOnly) { Write-Plan "task $($t.TaskPath)$($t.TaskName)"; continue }
    try { Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop; Add-Removed "task $($t.TaskPath)$($t.TaskName)" }
    catch { Add-Failure "task $($t.TaskPath)$($t.TaskName): $($_.Exception.Message)" }
}

# ==========================================================================================
# 8. Check and finish
# ==========================================================================================
if ($ReportOnly) {
    Write-Host "`nREPORT ONLY: nothing was changed." -ForegroundColor Yellow
    Stop-Script 0
}

Write-Host "`n[8] Second look" -ForegroundColor Cyan
$leftSvc = @((@(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue) + @(Get-CimInstance Win32_SystemDriver -ErrorAction SilentlyContinue)) |
             Where-Object { Test-IsWinSelect "$($_.Name) $($_.DisplayName) $($_.PathName)" } |
             Where-Object { $svcNames -notcontains $_.Name })   # ones marked for deletion go at restart
$leftDirs = @($allFolders | Where-Object { $d = $_; (Test-Path -LiteralPath $d) -and $script:OnReboot -notcontains $d -and -not ($script:Failures | Where-Object { $_.StartsWith($d) }) })
$leftProd = @($products | Where-Object { Test-Path -LiteralPath $_.Key })
foreach ($s in $leftSvc)  { Add-Failure "service/driver still present: $($s.Name)" }
foreach ($d in $leftDirs) { Add-Failure "still present: $d" }
foreach ($p in $leftProd) { Add-Failure "uninstall entry still present: $($p.Name)" }

Write-Host "`nSummary: $($script:Removed.Count) item(s) removed, $($script:OnReboot.Count) deleted at restart, $($script:Failures.Count) problem(s)."
if ($script:Failures.Count -gt 0) {
    Write-Warning 'Could not remove:'
    $script:Failures | ForEach-Object { Write-Warning "  $_" }
}
if ($script:Removed.Count -eq 0 -and $script:OnReboot.Count -eq 0 -and $script:Failures.Count -eq 0) {
    Write-Host 'WINSelect was not found on this machine. Nothing to do.' -ForegroundColor Green
    Stop-Script 0
}
if ($dfState -ne 'NotInstalled') {
    Write-Host 'Keep the machine THAWED through the restart (drivers and locked files are removed during it). Reinstall WINSelect, check the kiosk, then freeze.' -ForegroundColor Yellow
}
if ($Restart) {
    Write-Host 'Restarting in 2 minutes.' -ForegroundColor Yellow
    # p:4:1 = Application: Maintenance (Planned). Shows up as such in HangDiagnostics.
    & shutdown.exe /r /t 120 /d p:4:1 /c "WINSelect was removed. This PC restarts in 2 minutes to finish."
    if ($LASTEXITCODE -ne 0) { Write-Warning "shutdown.exe failed (exit $LASTEXITCODE). Restart the machine yourself." }
}
else {
    Write-Host 'Restart the machine (while thawed) to finish the removal.' -ForegroundColor Yellow
}
Stop-Script $(if ($script:Failures.Count -gt 0) { 1 } else { 0 })
