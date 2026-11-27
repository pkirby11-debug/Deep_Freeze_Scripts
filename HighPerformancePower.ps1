# This script configures power settings for high performance.

# GUID for the High Performance power plan
$HighPerformanceGuid = "8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c"

# Set the active power scheme to High Performance
powercfg /setactive $HighPerformanceGuid
Write-Host "Active power plan set to High Performance."

# Set the monitor timeout to 10 minutes when plugged in (AC)
powercfg /change monitor-timeout-ac 10
Write-Host "Monitor timeout on AC power set to 10 minutes."

# Set the monitor timeout to 10 minutes on battery (DC)
powercfg /change monitor-timeout-dc 10
Write-Host "Monitor timeout on DC power set to 10 minutes."

# Set the sleep timer to 'Never' (0 minutes) when plugged in (AC)
powercfg /change standby-timeout-ac 0
Write-Host "Computer sleep on AC power set to Never."

# Set the sleep timer to 'Never' (0 minutes) on battery (DC)
powercfg /change standby-timeout-dc 0
Write-Host "Computer sleep on DC power set to Never."

Write-Host "Power settings have been successfully updated!"