#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Adds a local user (default: PA) to the local Administrators group.

.DESCRIPTION
    Looks the Administrators group up by its well-known SID (S-1-5-32-544), so it
    works on non-English builds of Windows too. Safe to run repeatedly: if the user
    is already a member, the script reports that and exits successfully.

    Exit codes: 0 = success / already a member, 1 = failure.
    Log: %ProgramData%\DeepFreezeScripts\Logs\Admin.log

.PARAMETER UserName
    Local account to add. Defaults to 'PA'.
#>
[CmdletBinding()]
param(
    [string]$UserName = 'PA'
)

$LogDir = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'Admin.log') -Append | Out-Null

$exitCode = 0
try {
    $group = Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop   # Builtin\Administrators
    $user  = Get-LocalUser -Name $UserName -ErrorAction SilentlyContinue

    if (-not $user) {
        Write-Warning "User '$UserName' does not exist on this machine."
        $exitCode = 1
    }
    else {
        try {
            Add-LocalGroupMember -Group $group -Member $user -ErrorAction Stop
            Write-Host "Success: '$UserName' added to '$($group.Name)'." -ForegroundColor Green
        }
        catch [Microsoft.PowerShell.Commands.MemberExistsException] {
            Write-Host "Note: '$UserName' is already a member of '$($group.Name)'." -ForegroundColor Cyan
        }
    }
}
catch {
    Write-Warning "Unexpected error: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    Stop-Transcript | Out-Null
}
exit $exitCode
