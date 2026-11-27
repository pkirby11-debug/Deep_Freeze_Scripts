#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Enables Remote Desktop for the local 'PA' account, including blank-password logon.

.DESCRIPTION
    ======================================================================
                              SECURITY WARNING
    ======================================================================
    This script turns OFF Network Level Authentication and allows accounts
    with BLANK passwords to log on over RDP. That is a significant security
    exposure. Only use it on isolated machines where this is an accepted risk.
    ======================================================================

    Steps:
      1. Enable Remote Desktop connections
      2. Disable Network Level Authentication (NLA)
      3. Enable the Remote Desktop firewall rules
      4. Make sure the Remote Desktop service is running
      5. Allow blank-password logon over the network
      6. Add the user to Remote Desktop Users

    Every step runs even if an earlier one fails, and the result is summarised.
    Groups and firewall rules are looked up by SID / resource ID, so non-English
    Windows builds work too.

    Exit codes: 0 = all steps succeeded, 1 = one or more steps failed.
    Log: %ProgramData%\DeepFreezeScripts\Logs\PARemoteUse.log

.PARAMETER UserName
    Local account to grant RDP access. Defaults to 'PA'.
#>
[CmdletBinding()]
param(
    [string]$UserName = 'PA'
)

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'PARemoteUse.log') -Append | Out-Null

$TsKey    = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$RdpTcp   = "$TsKey\WinStations\RDP-Tcp"
$LsaKey   = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'
$script:Failed = @()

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

Invoke-Step '1/6 Enabling Remote Desktop connections' {
    Set-ItemProperty -Path $TsKey -Name 'fDenyTSConnections' -Value 0 -Type DWord -ErrorAction Stop
}

Invoke-Step '2/6 Disabling Network Level Authentication' {
    Set-ItemProperty -Path $RdpTcp -Name 'UserAuthentication' -Value 0 -Type DWord -ErrorAction Stop
}

Invoke-Step '3/6 Enabling Remote Desktop firewall rules' {
    # '@FirewallAPI.dll,-28752' is the language-independent ID of the "Remote Desktop" rule group.
    Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop
}

Invoke-Step '4/6 Starting the Remote Desktop service' {
    $svc = Get-Service -Name 'TermService' -ErrorAction Stop
    if ($svc.Status -ne 'Running') { Start-Service -Name 'TermService' -ErrorAction Stop }
    else { Write-Host 'Already running.' }
}

Invoke-Step '5/6 Allowing blank-password network logons' {
    Set-ItemProperty -Path $LsaKey -Name 'LimitBlankPasswordUse' -Value 0 -Type DWord -ErrorAction Stop
}

Invoke-Step "6/6 Adding '$UserName' to Remote Desktop Users" {
    $user  = Get-LocalUser -Name $UserName -ErrorAction Stop
    $group = Get-LocalGroup -SID 'S-1-5-32-555' -ErrorAction Stop   # Builtin\Remote Desktop Users
    try {
        Add-LocalGroupMember -Group $group -Member $user -ErrorAction Stop
    }
    catch [Microsoft.PowerShell.Commands.MemberExistsException] {
        Write-Host "'$UserName' is already a member."
    }
}

if ($script:Failed.Count -eq 0) {
    Write-Host "`nAll steps succeeded. The computer is ready for RDP connections." -ForegroundColor Green
    $exitCode = 0
}
else {
    Write-Warning "`n$($script:Failed.Count) step(s) failed: $($script:Failed -join '; ')"
    $exitCode = 1
}
Stop-Transcript | Out-Null
exit $exitCode
