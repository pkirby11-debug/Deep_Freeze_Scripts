#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs Windows updates during the Deep Freeze maintenance window, from a weekly
    scheduled task, instead of the Faronics Windows Update service. Updates only when
    Deep Freeze reports the machine THAWED.

.DESCRIPTION
    Run it ONCE (from the Deep Freeze Cloud console, SCCM, Intune or by hand) while the
    machine is THAWED. With no parameters it INSTALLS itself:

      - copies itself to %ProgramData%\DeepFreezeScripts\WindowsUpdateMaintenance.ps1
      - creates the scheduled task "DeepFreezeScripts-WindowsUpdate" (runs as SYSTEM):
        weekly on -DayOfWeek at -StartTime, then every hour for -WindowHours

    A frozen machine would lose the task at its next restart, so installing refuses
    to run while frozen (exit 3). Install again any time to change the schedule.

    Each time the task runs (-Run):
      1. Checks it is inside the window, and that Deep Freeze reports THAWED. If the
         machine is frozen it does nothing: updates would be wiped at the next restart.
      2. If a restart is already pending, restarts first.
      3. Updates Defender definitions, then searches Windows Update for security and
         quality updates, downloads and installs them. Skipped: feature upgrades
         (e.g. a new 26H2 -> 27H2 version), preview updates and drivers.
      4. Restarts only if an update needs it, with a 2-minute warning. The next hourly
         run picks up whatever became available after the restart.
         At most -MaxRebootsPerWindow restarts per window, so a broken update can't
         loop the machine.

    SET UP THE DEEP FREEZE SIDE TO MATCH:
      - Deep Freeze Cloud maintenance: weekly, same day. Start it about 30 minutes
        BEFORE -StartTime (so the machine is thawed when the task fires) and end it at
        least 1 hour AFTER -StartTime + -WindowHours (so the last restart finishes
        before Deep Freeze freezes the machine).
          Defaults: task Wed 22:30 + 4 h  ->  Deep Freeze window Wed 22:00 to Thu 04:00
      - Turn OFF the Faronics Windows Update task, so the two don't fight.

    Exit codes (install): 0 = task created, 1 = failed, 3 = machine FROZEN (not installed)
    Exit codes (-Run):    0 = up to date / installed, no restart needed
                          1 = something failed (see the log)
                          3 = skipped: frozen, Deep Freeze state unknown, or outside the window
                          5 = updates installed, restarting
    Log: %ProgramData%\DeepFreezeScripts\Logs\WindowsUpdateMaintenance.log

.PARAMETER DayOfWeek
    Day the window starts. Default Wednesday (the day after Patch Tuesday).

.PARAMETER StartTime
    Time the task first runs, 24-hour HH:mm. Default 22:30.

.PARAMETER WindowHours
    How long after StartTime the task keeps running hourly. Default 4.

.PARAMETER MaxRebootsPerWindow
    Most restarts this script will do in one window. Default 3.

.PARAMETER Run
    Do the updates now (what the scheduled task calls).

.PARAMETER Force
    With -Run: ignore the time window (for testing). Still requires THAWED.

.PARAMETER Uninstall
    Remove the scheduled task and the script copy.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateMaintenance.ps1
    Installs the weekly task with the defaults (Wednesday 22:30, 4 hours).
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateMaintenance.ps1 -DayOfWeek Thursday -StartTime 23:00 -WindowHours 3
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateMaintenance.ps1 -Run -Force
    Updates right now (machine must be thawed). Use it to test.
#>
# No [CmdletBinding()] on purpose: deployment consoles sometimes pass extra text as
# script arguments. A plain param block puts anything it doesn't recognise in $args.
param(
    [ValidateSet('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday')]
    [string]$DayOfWeek = 'Wednesday',
    [string]$StartTime = '22:30',
    [ValidateRange(1, 12)][int]$WindowHours = 4,
    [ValidateRange(1, 10)][int]$MaxRebootsPerWindow = 3,
    [switch]$Run,
    [switch]$Force,
    [switch]$Uninstall
)

# Windows Update COM and HKLM live in 64-bit space: relaunch if a 32-bit agent started us.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess -and $PSCommandPath) {
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath,
                      '-DayOfWeek', $DayOfWeek, '-StartTime', $StartTime,
                      '-WindowHours', $WindowHours, '-MaxRebootsPerWindow', $MaxRebootsPerWindow)
    if ($Run)       { $relaunchArgs += '-Run' }
    if ($Force)     { $relaunchArgs += '-Force' }
    if ($Uninstall) { $relaunchArgs += '-Uninstall' }
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" @relaunchArgs
    exit $LASTEXITCODE
}

$DataDir    = Join-Path $env:ProgramData 'DeepFreezeScripts'
$LogDir     = Join-Path $DataDir 'Logs'
$ScriptCopy = Join-Path $DataDir 'WindowsUpdateMaintenance.ps1'
$StateFile  = Join-Path $DataDir 'WindowsUpdateMaintenance.state.json'
$TaskName   = 'DeepFreezeScripts-WindowsUpdate'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'WindowsUpdateMaintenance.log') -Append | Out-Null
if ($args.Count -gt 0) { Write-Warning "Ignoring unexpected arguments: $($args -join ' ')" }

function Stop-Script([int]$Code) {
    Stop-Transcript | Out-Null
    exit $Code
}

# Returns Frozen, Thawed, NotInstalled or Unknown.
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

try {
    $startSpan = [TimeSpan]::Parse($StartTime)
    if ($startSpan -lt [TimeSpan]::Zero -or $startSpan.TotalHours -ge 24) { throw 'out of range' }
}
catch {
    Write-Warning "StartTime '$StartTime' is not a valid 24-hour time (HH:mm)."
    Stop-Script 1
}

$dfState = Get-DeepFreezeState
Write-Host "Deep Freeze state: $dfState"

# ==========================================================================================
# Uninstall
# ==========================================================================================
if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item $ScriptCopy, $StateFile -Force -ErrorAction SilentlyContinue
    Write-Host "Removed scheduled task '$TaskName' and the script copy." -ForegroundColor Green
    if ($dfState -eq 'Frozen') { Write-Warning 'Machine is FROZEN: the task comes back at the next restart. Run this again while thawed.'; Stop-Script 3 }
    Stop-Script 0
}

# ==========================================================================================
# Install (default)
# ==========================================================================================
if (-not $Run) {
    if ($dfState -eq 'Frozen') {
        Write-Warning 'Machine is FROZEN: a scheduled task created now would be gone after the next restart. Thaw it (or put it in maintenance) and run this again.'
        Stop-Script 3
    }
    if ($dfState -eq 'Unknown') { Write-Warning 'Could not read the Deep Freeze state. Installing anyway; if the machine is frozen, the task will disappear at the next restart.' }
    try {
        if (-not $PSCommandPath) { throw 'Script was not started from a file; save it as a .ps1 and run it again.' }
        if ($PSCommandPath -ne $ScriptCopy) {
            Copy-Item -Path $PSCommandPath -Destination $ScriptCopy -Force -ErrorAction Stop
        }

        $first = (Get-Date).Date + $startSpan
        $taskArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptCopy`" -Run " +
                    "-DayOfWeek $DayOfWeek -StartTime $StartTime -WindowHours $WindowHours -MaxRebootsPerWindow $MaxRebootsPerWindow"
        $action  = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $taskArgs
        $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $DayOfWeek -At $first
        # Repeat hourly through the window, so updates that appear after a restart get installed too.
        $trigger.Repetition = (New-ScheduledTaskTrigger -Once -At $first -RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Hours $WindowHours)).Repetition
        $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
        # No StartWhenAvailable on purpose: a missed window must not run later, outside maintenance.
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -WakeToRun `
                        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3)
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
            -Description 'Installs Windows updates during the Deep Freeze maintenance window (only when thawed). From DeepFreezeScripts.' `
            -Force -ErrorAction Stop | Out-Null

        $next = (Get-ScheduledTaskInfo -TaskName $TaskName).NextRunTime
        $end  = $startSpan.Add([TimeSpan]::FromHours($WindowHours))
        Write-Host "`nScheduled task '$TaskName' created." -ForegroundColor Green
        Write-Host "  Runs every $DayOfWeek at $StartTime, then hourly for $WindowHours h. Next run: $next"
        Write-Host ("  Deep Freeze maintenance should be: {0} {1:hh\:mm} to {2:hh\:mm} or later (crosses midnight if the end is earlier)." -f
                    $DayOfWeek, $startSpan.Subtract([TimeSpan]::FromMinutes(30)), $end.Add([TimeSpan]::FromHours(1)))
        Write-Host '  Turn OFF the Faronics Windows Update task in the console.'
        if ($dfState -ne 'NotInstalled') {
            Write-Host '  The machine must stay thawed until Deep Freeze freezes it normally, or the task is lost.' -ForegroundColor Yellow
        }
        Stop-Script 0
    }
    catch {
        Write-Warning "Install failed: $($_.Exception.Message)"
        Stop-Script 1
    }
}

# ==========================================================================================
# Run (from the scheduled task)
# ==========================================================================================
Write-Host "Update run started $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') as $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"

# --- 1. Window and Deep Freeze checks -----------------------------------------------------
$now = Get-Date
$windowStart = $now.Date + $startSpan
if ($windowStart -gt $now) { $windowStart = $windowStart.AddDays(-1) }
while ($windowStart.DayOfWeek.ToString() -ne $DayOfWeek) { $windowStart = $windowStart.AddDays(-1) }
$windowEnd = $windowStart.AddHours($WindowHours).AddMinutes(10)   # small grace for the last hourly run
if (-not $Force -and $now -gt $windowEnd) {
    Write-Host "Outside the maintenance window ($windowStart to $windowEnd). Nothing to do."
    Stop-Script 3
}
if ($dfState -eq 'Frozen') {
    Write-Warning 'Machine is FROZEN: updates would be wiped at the next restart. Skipping. (Is the Deep Freeze maintenance window lined up with this task?)'
    Stop-Script 3
}
if ($dfState -eq 'Unknown') {
    Write-Warning 'Deep Freeze is installed but its state could not be read. Skipping to be safe.'
    Stop-Script 3
}

# Restarts done in this window (stops a broken update from looping the machine).
$state = $null
if (Test-Path $StateFile) { try { $state = Get-Content $StateFile -Raw | ConvertFrom-Json } catch { } }
$windowKey = $windowStart.ToString('yyyy-MM-dd HH:mm')
if (-not $state -or $state.Window -ne $windowKey) { $state = [pscustomobject]@{ Window = $windowKey; Reboots = 0 } }

function Restart-ForUpdates([string]$Why) {
    if ([int]$state.Reboots -ge $MaxRebootsPerWindow) {
        Write-Warning "A restart is needed ($Why) but this window already had $($state.Reboots) restart(s) (limit $MaxRebootsPerWindow). Leaving it for Deep Freeze's end-of-maintenance restart."
        return $false
    }
    $state.Reboots = [int]$state.Reboots + 1
    $state | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
    Write-Host "Restarting in 2 minutes ($Why). Restart $($state.Reboots) of at most $MaxRebootsPerWindow this window." -ForegroundColor Yellow
    # p:2:17 = Operating System: Hot fix (Planned). Shows up as such in HangDiagnostics.
    & shutdown.exe /r /t 120 /d p:2:17 /c "Installing Windows updates (Deep Freeze maintenance window). This PC restarts in 2 minutes."
    return $true
}

function Test-PendingReboot {
    (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
    (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

# --- 2. Restart first if one is already pending --------------------------------------------
if (Test-PendingReboot) {
    Write-Host 'A restart from earlier updates is pending; restarting before installing more.'
    if (Restart-ForUpdates 'pending from earlier updates') { Stop-Script 5 }
}

$failed = $false

# --- 3a. Defender definitions ---------------------------------------------------------------
if (Get-Command Update-MpSignature -ErrorAction SilentlyContinue) {
    try {
        Update-MpSignature -ErrorAction Stop
        Write-Host "Defender definitions: $((Get-MpComputerStatus).AntivirusSignatureVersion)"
    }
    catch { Write-Host "Defender definitions not updated (Defender may be passive behind another antivirus): $($_.Exception.Message)" }
}

# --- 3b. Windows Update -------------------------------------------------------------------
$wu = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
if (-not $wu -or $wu.StartType -eq 'Disabled') {
    Write-Warning 'The Windows Update service is missing or Disabled; cannot install updates. (Did another tool disable it?)'
    Stop-Script 1
}

$rebootNeeded = $false
try {
    $session  = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'DeepFreezeScripts WindowsUpdateMaintenance'
    $searcher = $session.CreateUpdateSearcher()
    Write-Host "`nSearching for updates..."
    $result = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")

    $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($u in $result.Updates) {
        $cats = @($u.Categories | ForEach-Object { $_.Name })
        if ($cats -contains 'Upgrades')   { Write-Host "  skip (feature upgrade): $($u.Title)"; continue }
        if ($u.Title -match '\bPreview\b') { Write-Host "  skip (preview):         $($u.Title)"; continue }
        if (-not $u.EulaAccepted) { $u.AcceptEula() }
        Write-Host "  queued: $($u.Title)"
        [void]$toInstall.Add($u)
    }

    if ($toInstall.Count -eq 0) {
        Write-Host 'No updates to install.' -ForegroundColor Green
    }
    else {
        Write-Host "`nDownloading $($toInstall.Count) update(s)..."
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $toInstall
        [void]$downloader.Download()

        $ready = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($u in $toInstall) {
            if ($u.IsDownloaded) { [void]$ready.Add($u) }
            else { Write-Warning "  download failed: $($u.Title)"; $failed = $true }
        }

        if ($ready.Count -gt 0) {
            Write-Host "Installing $($ready.Count) update(s)..."
            $installer = $session.CreateUpdateInstaller()
            $installer.Updates = $ready
            $res = $installer.Install()
            $codes = @{ 0 = 'Not started'; 1 = 'In progress'; 2 = 'Succeeded'; 3 = 'Succeeded with errors'; 4 = 'FAILED'; 5 = 'Aborted' }
            for ($i = 0; $i -lt $ready.Count; $i++) {
                $r = $res.GetUpdateResult($i)
                $line = "  {0}: {1}" -f $codes[[int]$r.ResultCode], $ready.Item($i).Title
                if ($r.ResultCode -ge 4) { Write-Warning ("$line (0x{0:X8})" -f $r.HResult); $failed = $true }
                else { Write-Host $line }
            }
            $rebootNeeded = [bool]$res.RebootRequired
        }
    }
}
catch {
    Write-Warning "Windows Update failed: $($_.Exception.Message)"
    $failed = $true
}

# --- 4. Restart if needed -----------------------------------------------------------------
if ($rebootNeeded -or (Test-PendingReboot)) {
    if (Restart-ForUpdates 'updates installed') { Stop-Script 5 }
}

if ($failed) { Write-Warning 'Finished with errors (see above).'; Stop-Script 1 }
Write-Host "`nFinished: no restart needed." -ForegroundColor Green
Stop-Script 0
