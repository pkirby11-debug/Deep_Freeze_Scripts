#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Switches to the High Performance power plan, sets the monitor to turn off after
    10 minutes and disables sleep (AC and battery).

.DESCRIPTION
    Many newer machines (especially Modern Standby laptops) don't expose the High
    Performance plan, which made the old 'powercfg /setactive' silently fail. This
    version creates the plan from the built-in template if it is missing, and still
    applies the timeouts to whatever plan is active if High Performance can't be used.
    Every powercfg call is checked.

    Exit codes: 0 = success, 1 = one or more settings failed.
    Log: %ProgramData%\DeepFreezeScripts\Logs\HighPerformancePower.log
#>

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'HighPerformancePower.log') -Append | Out-Null

$HighPerformanceGuid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$MonitorMinutes      = 10
$SleepMinutes        = 0      # 0 = Never
$failures            = 0

function Invoke-PowerCfg {
    param([Parameter(Mandatory)][string[]]$Arguments, [Parameter(Mandatory)][string]$Description)
    $output = & powercfg.exe @Arguments 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "[OK]   $Description" -ForegroundColor Green
        return $true
    }
    Write-Warning "[FAIL] $Description (exit $LASTEXITCODE): $output"
    return $false
}

try {
    # Create the High Performance plan from the template if this machine doesn't list it.
    if (-not ((powercfg.exe /list) -match $HighPerformanceGuid)) {
        Write-Host 'High Performance plan not present; creating it from the built-in template...'
        $null = Invoke-PowerCfg -Arguments '/duplicatescheme', $HighPerformanceGuid, $HighPerformanceGuid `
                                -Description 'Create High Performance plan'
    }

    if (-not (Invoke-PowerCfg -Arguments '/setactive', $HighPerformanceGuid -Description 'Activate High Performance plan')) {
        Write-Warning 'Could not activate High Performance (common on Modern Standby devices). Applying timeouts to the current plan.'
        $failures++
    }

    $settings = @(
        @{ Args = '/change', 'monitor-timeout-ac', $MonitorMinutes; Desc = "Monitor off after $MonitorMinutes min (AC)" }
        @{ Args = '/change', 'monitor-timeout-dc', $MonitorMinutes; Desc = "Monitor off after $MonitorMinutes min (battery)" }
        @{ Args = '/change', 'standby-timeout-ac', $SleepMinutes;   Desc = 'Sleep = Never (AC)' }
        @{ Args = '/change', 'standby-timeout-dc', $SleepMinutes;   Desc = 'Sleep = Never (battery)' }
    )
    foreach ($s in $settings) {
        if (-not (Invoke-PowerCfg -Arguments ([string[]]$s.Args) -Description $s.Desc)) { $failures++ }
    }

    $active = (powercfg.exe /getactivescheme) -join ' '
    Write-Host "`nActive plan: $active" -ForegroundColor Cyan
}
catch {
    Write-Warning "Unexpected error: $($_.Exception.Message)"
    $failures++
}
finally {
    Stop-Transcript | Out-Null
}
exit ([int]($failures -gt 0))
