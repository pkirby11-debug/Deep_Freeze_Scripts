#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Read-only report for machines that freeze, drop off the console or restart on
    their own. Shows who or what restarted the machine, and what went wrong around it.

.DESCRIPTION
    Makes NO changes. Reads the event logs for the last few days and the machine's
    current state, then prints one report to the console (so it shows in the Deep
    Freeze Cloud / SCCM / Intune script output) and saves it to a file.

      - Restart timeline: every boot and shutdown, WHO started each restart (process,
        user and reason: Windows Update, Deep Freeze, a person...), unexpected
        shutdowns (hang + power button, power loss) and blue screens
      - How long each boot took
      - Windows Update installs and failures
      - Disk / storage-controller errors, hardware (WHEA) errors, low-memory events
      - Services that crashed, failed or timed out at start (Deep Freeze agent included)
      - Sleep / wake and network connect / disconnect
      - Application hangs
      - Now: model, RAM, disk type and health, free space, uptime, pending restart,
        BitLocker, Deep Freeze state and services, CPU / memory load, busiest processes
      - A "Findings" list at the top that points out what looks wrong

    IMPORTANT: on a FROZEN machine the event logs reset at every restart, so the
    events from before a hang are gone after a power cycle. Run this while the
    machine is THAWED (or right after it comes back from a hang it had while thawed).

    Exit code: 0 = report produced. 1 = the script itself failed.
    Logs: %ProgramData%\DeepFreezeScripts\Logs\HangDiagnostics.log   (transcript, appended)
          %ProgramData%\DeepFreezeScripts\Logs\HangDiagnostics_<PC>_<date>.txt (this report)

.PARAMETER Days
    How many days of event logs to read. Default 7.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\HangDiagnostics.ps1
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\HangDiagnostics.ps1 -Days 14
#>
# No [CmdletBinding()] on purpose: deployment consoles sometimes pass extra text as
# script arguments. A plain param block puts anything it doesn't recognise in $args.
param(
    [int]$Days = 7
)

# Relaunch in 64-bit PowerShell if a 32-bit agent started us (event logs, storage cmdlets).
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess -and $PSCommandPath) {
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Days $Days
    exit $LASTEXITCODE
}

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'HangDiagnostics.log') -Append | Out-Null
if ($args.Count -gt 0) { Write-Warning "Ignoring unexpected arguments: $($args -join ' ')" }

try {
    if ($Days -lt 1) { $Days = 7 }
    $Start    = (Get-Date).AddDays(-$Days)
    $Report   = New-Object System.Collections.Generic.List[string]
    $Findings = New-Object System.Collections.Generic.List[string]
    $Timeline = New-Object System.Collections.Generic.List[object]

    function Add-Line([string]$Text = '') { $Report.Add($Text) }
    function Short([string]$Text, [int]$Max = 180) {
        if (-not $Text) { return '' }
        $t = ($Text -replace '\s+', ' ').Trim()
        if ($t.Length -gt $Max) { $t.Substring(0, $Max) + '...' } else { $t }
    }
    function Get-EventData($Event, [string]$Name) {
        $d = ([xml]$Event.ToXml()).Event.EventData.Data | Where-Object { $_.Name -eq $Name }
        if ($d) { $d.'#text' }
    }

    # Runs one event query; "no events found" is normal and returns nothing.
    function Find-Events([hashtable]$Filter) {
        $Filter['StartTime'] = $Start
        try { @(Get-WinEvent -FilterHashtable $Filter -ErrorAction Stop) }
        catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*' -and
                $_.Exception.Message -notlike '*No events were found*' -and
                $_.Exception.Message -notlike '*not an event log*' -and
                $_.Exception.Message -notlike '*not an event provider*' -and
                $_.Exception.Message -notlike '*do not write events*' -and
                $_.Exception.Message -notlike '*no event log*') {
                Write-Warning "Event query failed ($($Filter['LogName']) $($Filter['ProviderName'])): $($_.Exception.Message)"
            }
            @()
        }
    }

    function Add-Timeline([string]$Category, $Events, [scriptblock]$Describe) {
        foreach ($e in $Events) {
            $text = $null
            try { $text = if ($Describe) { & $Describe $e } else { Short $e.Message } }
            catch { $text = "(could not read event $($e.Id): $($_.Exception.Message)) $(Short $e.Message 120)" }
            if (-not $text) { $text = "(event $($e.Id) from $($e.ProviderName), no message text)" }
            $Timeline.Add([pscustomobject]@{ Time = $e.TimeCreated; Category = $Category; Id = $e.Id; Text = $text })
        }
    }

    # ======================================================================================
    # Event logs
    # ======================================================================================

    # --- Restarts / shutdowns ------------------------------------------------------------
    $boots      = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-General'; Id = 12 }
    $shutdowns  = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-General'; Id = 13 }
    $initiated  = Find-Events @{ LogName = 'System'; ProviderName = 'User32'; Id = 1074 }
    $kp41       = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41 }
    $ev6008     = Find-Events @{ LogName = 'System'; ProviderName = 'EventLog'; Id = 6008 }
    $bugchecks  = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WER-SystemErrorReporting'; Id = 1001 }

    Add-Timeline 'BOOT'     $boots     { param($e) 'Windows started' }
    Add-Timeline 'SHUTDOWN' $shutdowns { param($e) 'Windows shut down cleanly' }
    Add-Timeline 'RESTART BY' $initiated {
        param($e)
        $p = $e.Properties
        # 0 process, 2 reason, 4 restart/power off, 5 comment, 6 user
        $proc = Split-Path -Leaf ([string]$p[0].Value)
        $cmt  = if ($p.Count -gt 5 -and $p[5].Value) { " | comment: $(Short $p[5].Value 80)" } else { '' }
        "$($p[4].Value) started by $proc as $($p[6].Value) | reason: $(Short $p[2].Value 90)$cmt"
    }
    Add-Timeline 'UNEXPECTED' $kp41   { param($e) 'Kernel-Power 41: restarted WITHOUT a clean shutdown (hang then power button / reset, power loss or crash)' }
    Add-Timeline 'UNEXPECTED' $ev6008 { param($e) Short $e.Message }
    Add-Timeline 'BLUESCREEN' $bugchecks { param($e) Short $e.Message 220 }

    # --- Boot duration -------------------------------------------------------------------
    $bootPerf = Find-Events @{ LogName = 'Microsoft-Windows-Diagnostics-Performance/Operational'; Id = 100 }
    $slowBoots = 0
    Add-Timeline 'BOOT TIME' $bootPerf {
        param($e)
        $ms = [double](Get-EventData $e 'BootTime')
        if ($ms -gt 180000) { $script:slowBoots++ }
        'Boot took {0:N0} s' -f ($ms / 1000)
    }

    # --- Windows Update ------------------------------------------------------------------
    $wuOk   = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient'; Id = 19 }
    $wuFail = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient'; Id = 20 }
    Add-Timeline 'UPDATE OK'   $wuOk   { param($e) 'Installed: ' + (Short (Get-EventData $e 'updateTitle') 150) }
    Add-Timeline 'UPDATE FAIL' $wuFail { param($e) "Failed ($(Get-EventData $e 'errorCode')): " + (Short (Get-EventData $e 'updateTitle') 130) }

    # --- Disk, hardware, memory ----------------------------------------------------------
    $diskProviders = 'disk', 'Ntfs', 'Microsoft-Windows-Ntfs', 'volmgr', 'storahci', 'stornvme', 'iaStorA', 'iaStorAC', 'iaStorAVC', 'iaStorV', 'Microsoft-Windows-StorPort'
    $disk = @()
    foreach ($prov in $diskProviders) {
        $disk += Find-Events @{ LogName = 'System'; ProviderName = $prov; Level = 1, 2, 3 }
    }
    # Ntfs 98 is just "volume is healthy"; StorPort warnings are mostly noise unless reset/timeouts.
    $disk = @($disk | Where-Object { -not ($_.ProviderName -like '*Ntfs' -and $_.Id -eq 98) })
    $whea   = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger' }
    $lowMem = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Resource-Exhaustion-Detector'; Id = 2004 }
    Add-Timeline 'DISK'     $disk   { param($e) "$($e.ProviderName) $($e.Id): $(Short $e.Message 150)" }
    Add-Timeline 'HARDWARE' $whea   { param($e) "WHEA $($e.Id): $(Short $e.Message 150)" }
    Add-Timeline 'LOW MEM'  $lowMem { param($e) Short $e.Message 200 }

    # --- Services ------------------------------------------------------------------------
    $svcFail = Find-Events @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7000, 7009, 7011, 7022, 7023, 7024, 7031, 7034 }
    Add-Timeline 'SERVICE' $svcFail { param($e) Short $e.Message 200 }

    # --- Sleep / wake --------------------------------------------------------------------
    $sleep = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 42, 506, 507 }
    $wake  = Find-Events @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1 }
    Add-Timeline 'SLEEP' $sleep {
        param($e)
        switch ($e.Id) { 42 { 'Entering sleep' } 506 { 'Entering Modern Standby' } 507 { 'Leaving Modern Standby' } }
    }
    Add-Timeline 'WAKE' $wake { param($e) 'Woke up: ' + (Short ((Get-EventData $e 'WakeSourceText')) 80) }

    # --- Network -------------------------------------------------------------------------
    $net = Find-Events @{ LogName = 'Microsoft-Windows-NetworkProfile/Operational'; Id = 10000, 10001 }
    Add-Timeline 'NETWORK' $net {
        param($e)
        $name = Get-EventData $e 'Name'
        if ($e.Id -eq 10000) { "Connected to network '$name'" } else { "DISCONNECTED from network '$name'" }
    }

    # --- Crashes (which program and module; covers svchost-hosted services too) -----------
    $crashes = Find-Events @{ LogName = 'Application'; ProviderName = 'Application Error'; Id = 1000 }
    Add-Timeline 'CRASH' $crashes {
        param($e)
        $p = $e.Properties
        # 0 app, 3 faulting module, 6 exception code
        $code = $p[6].Value
        $code = if ($code -is [string]) { $code.Trim() -replace '^0x', '' } else { '{0:x8}' -f [int64]$code }
        $hint = switch ($code.ToLower()) {
            'c0000374' { ' = heap corruption' }
            'c0000005' { ' = access violation' }
            'c0000409' { ' = stack buffer overrun / fail-fast' }
            'e0434352' { ' = .NET exception' }
            default    { '' }
        }
        "$($p[0].Value) crashed in $($p[3].Value) (exception 0x$code$hint)"
    }

    # --- Application hangs ---------------------------------------------------------------
    $hangs = Find-Events @{ LogName = 'Application'; ProviderName = 'Application Hang'; Id = 1002 }
    Add-Timeline 'APP HANG' $hangs { param($e) "Not responding: $($e.Properties[0].Value)" }

    # ======================================================================================
    # Current state
    # ======================================================================================
    $cs   = Get-CimInstance Win32_ComputerSystem
    $os   = Get-CimInstance Win32_OperatingSystem
    $bios = Get-CimInstance Win32_BIOS
    $cpu  = @(Get-CimInstance Win32_Processor)
    $ramGB    = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    $freeRamGB = [math]::Round($os.FreePhysicalMemory * 1KB / 1GB, 1)
    $uptime   = (Get-Date) - $os.LastBootUpTime
    $sysDrive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'"
    $freeGB   = [math]::Round($sysDrive.FreeSpace / 1GB, 1)
    $sizeGB   = [math]::Round($sysDrive.Size / 1GB, 1)
    $cpuLoad  = [math]::Round(($cpu | Measure-Object LoadPercentage -Average).Average)

    $disks = @()
    try { $disks = @(Get-PhysicalDisk -ErrorAction Stop) } catch { }

    # Deep Freeze state
    $dfState = 'unknown (DFC.exe not found)'
    $dfc = @("$env:SystemRoot\SysWOW64\DFC.exe", "$env:SystemRoot\System32\DFC.exe") |
           Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($dfc) {
        & $dfc get /ISFROZEN *> $null
        $dfState = switch ($LASTEXITCODE) { 1 { 'FROZEN' } 0 { 'Thawed' } default { "unknown (DFC exit $LASTEXITCODE)" } }
    }
    $dfServices = @(Get-Service | Where-Object { $_.Name -match '^DFServ|Faronics' -or $_.DisplayName -match 'Faronics|Deep ?Freeze' })

    # Pending restart
    $pending = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $pending += 'Windows servicing (CBS)' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $pending += 'Windows Update' }
    if ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations) { $pending += 'file rename operations' }

    # BitLocker
    $bitlocker = 'unknown'
    try {
        $bl = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
        $bitlocker = "$($bl.ProtectionStatus) ($($bl.VolumeStatus))"
    } catch { $bitlocker = 'not available on this edition / not queried' }

    $topCpu = Get-Process | Sort-Object CPU -Descending | Select-Object -First 8
    $topMem = Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 8

    # ======================================================================================
    # Findings
    # ======================================================================================
    $unexpected = $kp41.Count + $ev6008.Count

    # A restart was ordered but Windows didn't start again within 15 minutes: hung while
    # shutting down (or it came back FROZEN and the evidence was wiped later).
    $bootTimes = @($boots | ForEach-Object TimeCreated)
    foreach ($r in $initiated) {
        $next = $bootTimes | Where-Object { $_ -gt $r.TimeCreated } | Sort-Object | Select-Object -First 1
        $gap  = if ($next) { $next - $r.TimeCreated } else { (Get-Date) - $r.TimeCreated }
        if ($gap.TotalMinutes -gt 15 -and $r.TimeCreated -lt $os.LastBootUpTime) {
            $who = Split-Path -Leaf ([string]$r.Properties[0].Value)
            $Findings.Add(("Restart ordered by {0} at {1:yyyy-MM-dd HH:mm} but Windows did not start again until {2}. The machine hung while shutting down, or came back FROZEN and lost the logs. Look at what was logged just after {1:HH:mm}." -f
                $who, $r.TimeCreated, $(if ($next) { '{0:yyyy-MM-dd HH:mm} ({1:N0} h later)' -f $next, $gap.TotalHours } else { 'now' })))
        }
    }

    # Service events that are normal on every boot / shutdown; left in the timeline, not counted.
    $svcNoise = 'system shutdown is in progress|Platform License Manager|Downloaded Maps Manager'
    $svcReal  = @($svcFail | Where-Object { $_.Message -notmatch $svcNoise })
    if ($dfState -eq 'FROZEN') {
        $Findings.Add("Machine is FROZEN: the event logs only go back to the last restart ($($os.LastBootUpTime)). Thaw it and run again after the next hang.")
    }
    if ($unexpected -gt 0) {
        $Findings.Add("$unexpected unexpected restart(s) (no clean shutdown). The machine hung and was power-cycled, lost power, or crashed. See UNEXPECTED in the timeline.")
    }
    if ($bugchecks.Count -gt 0) { $Findings.Add("$($bugchecks.Count) blue screen(s). The stop code is in the BLUESCREEN lines.") }
    if ($initiated.Count -gt 0) {
        $byWho = $initiated | Group-Object { Split-Path -Leaf ([string]$_.Properties[0].Value) } |
                 ForEach-Object { "$($_.Name) x$($_.Count)" }
        $Findings.Add("Restarts started by: $($byWho -join ', '). (TrustedInstaller / MoUsoCoreWorker / wuauclt = Windows Update; DF* / Faronics = Deep Freeze; winlogon / explorer = a person.)")
    }
    if ($slowBoots -gt 0) { $Findings.Add("$slowBoots boot(s) took more than 3 minutes. The machine is unreachable during that time; usually updates, a slow disk or a service timing out.") }
    if ($wuOk.Count -gt 0) { $Findings.Add("$($wuOk.Count) update(s) installed in the last $Days days. Updates installing during a thaw cause extra, long restarts.") }
    if ($wuFail.Count -gt 0) { $Findings.Add("$($wuFail.Count) update install failure(s). Updates that fail and retry keep the machine busy and restarting.") }
    if ($pending.Count -gt 0) { $Findings.Add("A restart is PENDING ($($pending -join ', ')). The next restart may take a long time while it finishes installing.") }
    if ($disk.Count -gt 0) { $Findings.Add("$($disk.Count) disk / storage error(s) or warning(s). Freezes with disk errors usually mean a failing drive or cable.") }
    if ($whea.Count -gt 0) { $Findings.Add("$($whea.Count) hardware (WHEA) error(s): CPU, memory or PCIe trouble.") }
    if ($lowMem.Count -gt 0) { $Findings.Add("$($lowMem.Count) low-memory event(s): Windows ran out of memory (the offending process is named in LOW MEM).") }
    if ($ramGB -lt 7.5) { $Findings.Add("Only $ramGB GB RAM. Windows 10/11 with updates + Defender + Deep Freeze is sluggish below 8 GB.") }
    if ($freeGB -lt 15) { $Findings.Add("Only $freeGB GB free on $env:SystemDrive. Updates and Deep Freeze need room; low space causes hangs.") }
    $hdd = @($disks | Where-Object { $_.MediaType -eq 'HDD' })
    if ($hdd.Count -gt 0) { $Findings.Add("Spinning hard drive ($($hdd.FriendlyName -join ', ')). Updates on an HDD can make the machine unresponsive for long stretches.") }
    $unhealthy = @($disks | Where-Object { $_.HealthStatus -and $_.HealthStatus -ne 'Healthy' })
    if ($unhealthy.Count -gt 0) { $Findings.Add("Disk health is NOT Healthy: $(($unhealthy | ForEach-Object { "$($_.FriendlyName)=$($_.HealthStatus)" }) -join ', ').") }
    $dfSvcFail = @($svcReal | Where-Object { $_.Message -match 'Faronics|Deep ?Freeze|DFServ|FWUSvc|FWASvc|FAVE|USEngine' })
    if ($dfSvcFail.Count -gt 0) { $Findings.Add("$($dfSvcFail.Count) Deep Freeze / Faronics service failure(s) or timeout(s). A hung or crashed Faronics service can block maintenance, updates and the console.") }
    $stopped = @($dfServices | Where-Object { $_.Status -ne 'Running' -and $_.StartType -ne 'Disabled' })
    if ($stopped.Count -gt 0) { $Findings.Add("Faronics service(s) not running right now: $($stopped.Name -join ', ').") }
    $otherSvc = @($svcReal | Where-Object { $dfSvcFail -notcontains $_ })
    if ($otherSvc.Count -gt 0) { $Findings.Add("$($otherSvc.Count) other service crash / start failure(s) (routine boot noise not counted). See SERVICE in the timeline.") }
    $crashGroups = $crashes | Group-Object { $_.Properties[0].Value } | Sort-Object Count -Descending
    if ($crashes.Count -gt 0) { $Findings.Add("$($crashes.Count) program crash(es): $(($crashGroups | Select-Object -First 4 | ForEach-Object { "$($_.Name) x$($_.Count)" }) -join ', ').") }
    if (($sleep | Where-Object Id -in 42, 506).Count -gt 0) { $Findings.Add("The machine went to sleep / Modern Standby. It is unreachable while asleep (RemoteAccessHardening.ps1 turns this off; run it THAWED).") }
    $disc = @($net | Where-Object Id -eq 10001)
    if ($disc.Count -gt 2) { $Findings.Add("Network dropped $($disc.Count) times. Check the adapter's power saving, the cable / Wi-Fi, or the switch port.") }
    if ($hangs.Count -gt 5) { $Findings.Add("$($hangs.Count) application hangs. Most frequent: $(($hangs | Group-Object { $_.Properties[0].Value } | Sort-Object Count -Descending | Select-Object -First 3 | ForEach-Object { "$($_.Name) x$($_.Count)" }) -join ', ').") }
    if ($cpuLoad -gt 80) { $Findings.Add("CPU is at $cpuLoad% right now. See the busiest processes below.") }
    if ($Findings.Count -eq 0) { $Findings.Add('Nothing obvious in the last ' + $Days + ' days. If it hung while FROZEN and was power-cycled, the evidence was wiped: catch it while thawed.') }

    # ======================================================================================
    # Report
    # ======================================================================================
    Add-Line "===== Hang diagnostics: $env:COMPUTERNAME  ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))  last $Days days ====="
    Add-Line
    Add-Line '--- FINDINGS ---'
    $i = 0
    foreach ($f in $Findings) { $i++; Add-Line "$i. $f" }
    Add-Line
    Add-Line '--- MACHINE ---'
    Add-Line "Model:        $($cs.Manufacturer) $($cs.Model)  (BIOS $($bios.SMBIOSBIOSVersion))"
    Add-Line "Windows:      $($os.Caption) $($os.Version) build $((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').DisplayVersion)"
    Add-Line "Last boot:    $($os.LastBootUpTime)  (up $([math]::Floor($uptime.TotalHours)) h $($uptime.Minutes) m)"
    Add-Line "CPU:          $($cpu[0].Name.Trim())  load now $cpuLoad%"
    Add-Line "RAM:          $ramGB GB total, $freeRamGB GB free"
    Add-Line "System drive: $env:SystemDrive $freeGB GB free of $sizeGB GB"
    foreach ($d in $disks) {
        Add-Line ("Disk:         {0}  {1}  {2:N0} GB  health {3}" -f $d.FriendlyName, $d.MediaType, ($d.Size / 1GB), $d.HealthStatus)
    }
    Add-Line "Deep Freeze:  $dfState"
    foreach ($s in $dfServices) { Add-Line "  service $($s.Name) ($($s.DisplayName)): $($s.Status), $($s.StartType)" }
    Add-Line "Pending restart: $(if ($pending) { $pending -join ', ' } else { 'no' })"
    Add-Line "BitLocker ($env:SystemDrive): $bitlocker"
    Add-Line
    Add-Line '--- BUSIEST PROCESSES (CPU seconds since they started) ---'
    foreach ($p in $topCpu) { Add-Line ("  {0,-30} pid {1,-6} cpu {2,8:N0} s   mem {3,6:N0} MB" -f $p.ProcessName, $p.Id, $p.CPU, ($p.WorkingSet64 / 1MB)) }
    Add-Line '--- LARGEST PROCESSES (memory) ---'
    foreach ($p in $topMem) { Add-Line ("  {0,-30} pid {1,-6} mem {2,6:N0} MB" -f $p.ProcessName, $p.Id, ($p.WorkingSet64 / 1MB)) }
    Add-Line
    Add-Line "--- TIMELINE (oldest first; app hangs and network events included) ---"
    foreach ($t in ($Timeline | Sort-Object Time)) {
        Add-Line ("{0:yyyy-MM-dd HH:mm:ss}  {1,-11} {2}" -f $t.Time, $t.Category, $t.Text)
    }
    Add-Line
    Add-Line '===== end ====='

    $reportFile = Join-Path $LogDir ("HangDiagnostics_{0}_{1:yyyyMMdd-HHmm}.txt" -f $env:COMPUTERNAME, (Get-Date))
    $Report | Set-Content -Path $reportFile -Encoding UTF8
    $Report | ForEach-Object { Write-Output $_ }
    Write-Output "Report saved to $reportFile"
    $exitCode = 0
}
catch {
    Write-Warning "Diagnostics failed: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    $exitCode = 1
}
Stop-Transcript | Out-Null
exit $exitCode
