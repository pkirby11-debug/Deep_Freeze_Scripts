#requires -RunAsAdministrator

#================================================================
#                         SECURITY WARNING
#================================================================
# This script configures the system to allow Remote Desktop
# access for accounts with BLANK passwords. This creates a
# SIGNIFICANT SECURITY VULNERABILITY and is strongly discouraged
# for any production or internet-facing machine.
#================================================================

# --- Script Logic ---

# 1. Enable Remote Desktop Connections
try {
    Write-Host "1/6: Enabling Remote Desktop connections..."
    Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name "fDenyTSConnections" -Value 0 -Force -ErrorAction Stop
    Write-Host "[SUCCESS] Remote Desktop is now enabled." -ForegroundColor Green
}
catch {
    Write-Error "Failed to enable Remote Desktop. Please ensure you are running this script as an Administrator."
    Write-Error $_
    exit 1
}

# 2. Disable Network Level Authentication (NLA)
try {
    Write-Host "2/6: Disabling Network Level Authentication (NLA)..."
    $nlaPath = "HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"
    Set-ItemProperty -Path $nlaPath -Name "UserAuthentication" -Value 0 -Force -ErrorAction Stop
    Write-Host "[SUCCESS] NLA has been disabled." -ForegroundColor Green
}
catch {
    Write-Error "Failed to disable NLA."
    Write-Error $_
    exit 1
}

# 3. Enable Firewall Rule for RDP
try {
    Write-Host "3/6: Enabling the 'Remote Desktop' firewall rule..."
    Enable-NetFirewallRule -DisplayGroup "Remote Desktop" -ErrorAction Stop
    Write-Host "[SUCCESS] Firewall rule for RDP has been enabled." -ForegroundColor Green
}
catch {
    Write-Error "Failed to enable the firewall rule."
    Write-Error $_
    exit 1
}

# 4. Ensure the Remote Desktop Service is Running
try {
    Write-Host "4/6: Checking the Remote Desktop Service status..."
    $serviceName = "TermService"
    if ((Get-Service -Name $serviceName).Status -ne 'Running') {
        Start-Service -Name $serviceName
        Write-Host "[SUCCESS] The Remote Desktop Service has been started." -ForegroundColor Green
    } else {
        Write-Host "[INFO] The Remote Desktop Service is already running." -ForegroundColor Cyan
    }
}
catch {
    Write-Error "Failed to start the Remote Desktop Service."
    Write-Error $_
}

# 5. Allow blank password logon via RDP
try {
    Write-Host "5/6: Configuring policy to allow blank password logons..."
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa"
    Set-ItemProperty -Path $regPath -Name "LimitBlankPasswordUse" -Value 0 -Force -ErrorAction Stop
    Write-Host "[SUCCESS] Policy updated successfully." -ForegroundColor Green
}
catch {
    Write-Error "Failed to modify the registry for blank passwords."
    Write-Error $_
}

# 6. Add the user 'PA' to the 'Remote Desktop Users' group
try {
    Write-Host "6/6: Adding user 'PA' to the 'Remote Desktop Users' group..."
    $userName = "PA"
    $groupName = "Remote Desktop Users"
    Add-LocalGroupMember -Group $groupName -Member $userName -ErrorAction Stop
    Write-Host "[SUCCESS] User '$userName' was added to the '$groupName' group." -ForegroundColor Green
}
catch {
    Write-Error "Failed to add user '$userName' to the group."
    Write-Error "Please ensure the user account '$userName' exists on this computer."
    Write-Error $_
}

Write-Host "✅ Script finished. The computer should now be ready for RDP connections."