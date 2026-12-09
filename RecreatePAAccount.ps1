#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Deletes the local kiosk account (default: PA) together with its profile, creates it
    again as a fresh local account and sets it up to log on automatically. Only changes
    the machine when Deep Freeze reports it THAWED.

.DESCRIPTION
    For a machine where the kiosk account is broken in a way you can't fix remotely,
    for example WINSelect shows as enabled but PA still gets a normal desktop while the
    same setup works on every other device. A new account with a new, empty profile is
    the remote equivalent of "delete the user and start over".

    ======================================================================
                                 WARNING
    ======================================================================
    * EVERYTHING in the PA profile is deleted (C:\Users\PA: desktop, documents,
      browser data, app settings). There is no undo.
    * Any session PA has open is LOGGED OFF. Do not run this from inside a PA
      session (the script refuses). If you reach this PC only by RDP as PA,
      make sure another way in works first (Deep Freeze Cloud console, or
      another admin account); after the run the new PA has the same RDP group
      membership as before, but its password is the one you give here.
    ======================================================================

    What happens when it runs:
      1. Reads the Deep Freeze state. Frozen = stop, nothing changed (exit 3).
         A frozen machine would bring the old account back at the next restart.
      2. Works out the password for the new account: -Password, -BlankPassword, or
         (neither given) the password the current autologon uses, if autologon is set
         up for this account.
      3. Records the old account's SID and local group memberships.
      4. Turns autologon off (or Windows would log PA straight back on), logs off
         every PA session and waits for the profile to unload.
      5. Deletes the profile through Win32_UserProfile (the same as System Properties >
         User Profiles > Delete), removes stale ProfileList entries for that SID
         (including ".bak" keys, a classic cause of TEMP profiles), and renames a
         leftover C:\Users\PA folder so the new profile gets C:\Users\PA, not
         C:\Users\PA.<COMPUTER>.
      6. Deletes the account, creates it again (password never expires, user can't
         change it), and adds it back to its old groups, EXCEPT Administrators unless
         -Administrator is given. Kiosk accounts should be standard users, and kiosk
         software often leaves administrators unrestricted.
      7. Sets Winlogon autologon for the new account and reads it back.
      8. Restarts with a 2-minute warning (-Restart), or tells you to restart.
         The new profile is built at the first logon after the restart, so the
         first logon takes a minute or two.

    Autologon password storage:
      Default: an LSA secret (the same way Sysinternals Autologon stores it). The
        password is NOT in the registry in readable form; only SYSTEM can read it.
      -PlaintextPassword: in the registry value Winlogon\DefaultPassword, which any
        local administrator (and tools that read the registry) can read. Use it only
        if the LSA method does not work on a machine.
      A blank password is always written as an empty DefaultPassword (nothing to hide).
      Either way, whoever logs on as PA gets in without a password: autologon is only
      as safe as the restrictions on the account.

    Exit codes: 0 = account recreated and autologon set (restart to apply)
                1 = failed (the log says at which step; see notes there)
                3 = machine FROZEN, nothing changed
    Log: %ProgramData%\DeepFreezeScripts\Logs\RecreatePAAccount.log
         (the password is never written to the log)

.PARAMETER UserName
    Local account to recreate. Defaults to 'PA'.

.PARAMETER Password
    Password for the new account. If left out (and -BlankPassword isn't given) the
    script reuses the password the current autologon uses for this account.

.PARAMETER BlankPassword
    Create the account with no password (as PARemoteUse.ps1 allows for RDP).

.PARAMETER PlaintextPassword
    Store the autologon password in the registry instead of an LSA secret.

.PARAMETER Administrator
    Also add the new account to Administrators (it is left out by default).

.PARAMETER Restart
    Restart the machine with a 2-minute warning when done.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RecreatePAAccount.ps1 -Restart
    Recreates PA with the password autologon already uses, then restarts.
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RecreatePAAccount.ps1 -Password 'S0mething!' -Restart
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RecreatePAAccount.ps1 -BlankPassword
#>
# No [CmdletBinding()] on purpose: deployment consoles sometimes pass extra text as
# script arguments. A plain param block puts anything it doesn't recognise in $args.
param(
    [string]$UserName = 'PA',
    [string]$Password,
    [switch]$BlankPassword,
    [switch]$PlaintextPassword,
    [switch]$Administrator,
    [switch]$Restart
)

# The LocalAccounts cmdlets exist only in 64-bit PowerShell: relaunch if a 32-bit agent
# started us. The password goes to the child in an environment variable, not on its
# command line, so it doesn't show up in process listings.
$PwEnv = 'DFS_RECREATE_PA_PW'
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess -and $PSCommandPath) {
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-UserName', $UserName)
    # An empty environment variable can't exist, so an empty -Password travels as -BlankPassword.
    if ($PSBoundParameters.ContainsKey('Password')) {
        if ($Password -eq '') { $relaunchArgs += '-BlankPassword' }
        else { [Environment]::SetEnvironmentVariable($PwEnv, $Password, 'Process') }
    }
    foreach ($sw in 'BlankPassword', 'PlaintextPassword', 'Administrator', 'Restart') {
        if ((Get-Variable $sw -ValueOnly).IsPresent) { $relaunchArgs += "-$sw" }
    }
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" @relaunchArgs
    $code = $LASTEXITCODE
    [Environment]::SetEnvironmentVariable($PwEnv, $null, 'Process')
    exit $code
}
$passwordGiven = $PSBoundParameters.ContainsKey('Password')
$fromEnv = [Environment]::GetEnvironmentVariable($PwEnv, 'Process')
if (-not $passwordGiven -and $null -ne $fromEnv) { $Password = $fromEnv; $passwordGiven = $true }
[Environment]::SetEnvironmentVariable($PwEnv, $null, 'Process')

$LogDir      = Join-Path $env:ProgramData 'DeepFreezeScripts\Logs'
$WinlogonKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$ProfileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
$AdminsSid   = 'S-1-5-32-544'
$UsersSid    = 'S-1-5-32-545'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'RecreatePAAccount.log') -Append | Out-Null
if ($args.Count -gt 0) { Write-Warning "Ignoring unexpected arguments: $($args -join ' ')" }

function Stop-Script([int]$Code) {
    Stop-Transcript | Out-Null
    exit $Code
}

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

# --- LSA secret access (the "DefaultPassword" secret Winlogon reads for autologon) ---
try {
Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DfsLsaSecret {
    [StructLayout(LayoutKind.Sequential)]
    struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }

    [StructLayout(LayoutKind.Sequential)]
    struct LSA_OBJECT_ATTRIBUTES {
        public int Length; public IntPtr RootDirectory; public IntPtr ObjectName;
        public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService;
    }

    [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr SystemName, ref LSA_OBJECT_ATTRIBUTES ObjectAttributes, uint DesiredAccess, out IntPtr PolicyHandle);
    [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr PolicyHandle, ref LSA_UNICODE_STRING KeyName, IntPtr PrivateData);
    [DllImport("advapi32.dll")] static extern uint LsaRetrievePrivateData(IntPtr PolicyHandle, ref LSA_UNICODE_STRING KeyName, out IntPtr PrivateData);
    [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr PolicyHandle);
    [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr Buffer);

    const uint POLICY_ALL_ACCESS = 0x000F0FFF;
    const uint STATUS_OBJECT_NAME_NOT_FOUND = 0xC0000034;

    static LSA_UNICODE_STRING Make(string s) {
        LSA_UNICODE_STRING u = new LSA_UNICODE_STRING();
        u.Buffer = Marshal.StringToHGlobalUni(s);
        u.Length = (ushort)(s.Length * 2);
        u.MaximumLength = (ushort)((s.Length + 1) * 2);
        return u;
    }

    static IntPtr Open() {
        LSA_OBJECT_ATTRIBUTES oa = new LSA_OBJECT_ATTRIBUTES();
        oa.Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES));
        IntPtr h;
        uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, POLICY_ALL_ACCESS, out h);
        if (st != 0) throw new Exception(String.Format("LsaOpenPolicy failed, NTSTATUS 0x{0:X8}", st));
        return h;
    }

    // value == null deletes the secret.
    public static void Store(string name, string value) {
        IntPtr h = Open();
        LSA_UNICODE_STRING key = Make(name);
        LSA_UNICODE_STRING data = new LSA_UNICODE_STRING();
        IntPtr pData = IntPtr.Zero;
        try {
            if (value != null) {
                data = Make(value);
                pData = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(LSA_UNICODE_STRING)));
                Marshal.StructureToPtr(data, pData, false);
            }
            uint st = LsaStorePrivateData(h, ref key, pData);
            if (st != 0 && !(value == null && st == STATUS_OBJECT_NAME_NOT_FOUND))
                throw new Exception(String.Format("LsaStorePrivateData failed, NTSTATUS 0x{0:X8}", st));
        } finally {
            if (pData != IntPtr.Zero) Marshal.FreeHGlobal(pData);
            if (data.Buffer != IntPtr.Zero) Marshal.FreeHGlobal(data.Buffer);
            Marshal.FreeHGlobal(key.Buffer);
            LsaClose(h);
        }
    }

    // Returns null when the secret doesn't exist.
    public static string Retrieve(string name) {
        IntPtr h = Open();
        LSA_UNICODE_STRING key = Make(name);
        IntPtr p = IntPtr.Zero;
        try {
            uint st = LsaRetrievePrivateData(h, ref key, out p);
            if (st == STATUS_OBJECT_NAME_NOT_FOUND) return null;
            if (st != 0) throw new Exception(String.Format("LsaRetrievePrivateData failed, NTSTATUS 0x{0:X8}", st));
            LSA_UNICODE_STRING u = (LSA_UNICODE_STRING)Marshal.PtrToStructure(p, typeof(LSA_UNICODE_STRING));
            if (u.Buffer == IntPtr.Zero || u.Length == 0) return "";
            return Marshal.PtrToStringUni(u.Buffer, u.Length / 2);
        } finally {
            if (p != IntPtr.Zero) LsaFreeMemory(p);
            Marshal.FreeHGlobal(key.Buffer);
            LsaClose(h);
        }
    }
}
'@
}
catch {
    Write-Warning "Could not load the LSA helper: $($_.Exception.Message). No change made."
    Stop-Script 1
}

function Get-Winlogon([string]$Name) {
    (Get-ItemProperty -Path $WinlogonKey -Name $Name -ErrorAction SilentlyContinue).$Name
}

function Get-UserSessionIds([string]$Name) {
    # Process owners are "COMPUTER\PA". Session 0 is services, never a user session.
    $want = "$env:COMPUTERNAME\$Name"
    @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue |
      Where-Object { $_.UserName -and $_.UserName -ieq $want -and $_.SessionId -ne 0 } |
      Select-Object -ExpandProperty SessionId -Unique)
}

# ==========================================================================================
# 1. Checks
# ==========================================================================================
Write-Host "Recreate '$UserName' account started $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') on $env:COMPUTERNAME"
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
Write-Host "Running as: $me"
$dfState = Get-DeepFreezeState
Write-Host "Deep Freeze state: $dfState"

if ($dfState -eq 'Frozen') {
    Write-Warning "Machine is FROZEN: the old account would come back at the next restart. No change made. Thaw it (or run this in the maintenance window) and run again."
    Stop-Script 3
}
if ($dfState -eq 'Unknown') {
    Write-Warning 'Deep Freeze is installed but its state could not be read. Continuing; if the machine is frozen the changes will be undone at restart.'
}
if ($me -ieq "$env:COMPUTERNAME\$UserName") {
    Write-Warning "This script is running inside the '$UserName' session, which it has to log off. Run it from the Deep Freeze Cloud console (SYSTEM) or another admin account. No change made."
    Stop-Script 1
}
if ($BlankPassword -and $passwordGiven -and $Password) {
    Write-Warning 'Give either -Password or -BlankPassword, not both. No change made.'
    Stop-Script 1
}

# ==========================================================================================
# 2. Password for the new account
# ==========================================================================================
$autoUser = Get-Winlogon 'DefaultUserName'
$autoOn   = Get-Winlogon 'AutoAdminLogon'
Write-Host "Current autologon: AutoAdminLogon=$autoOn DefaultUserName=$autoUser DefaultDomainName=$(Get-Winlogon 'DefaultDomainName')"

if ($BlankPassword -or ($passwordGiven -and $Password -eq '')) {
    $newPassword = ''
    Write-Host 'Password: blank (as requested).'
}
elseif ($passwordGiven) {
    $newPassword = $Password
    Write-Host 'Password: from -Password.'
}
else {
    # Reuse what autologon has now, but only if autologon is for this account.
    $newPassword = $null
    if ($autoUser -ieq $UserName) {
        $regPw = Get-ItemProperty -Path $WinlogonKey -Name 'DefaultPassword' -ErrorAction SilentlyContinue
        if ($regPw) {
            $newPassword = [string]$regPw.DefaultPassword
            Write-Host 'Password: reusing the current autologon password (registry DefaultPassword).'
        }
        else {
            try { $newPassword = [DfsLsaSecret]::Retrieve('DefaultPassword') } catch { Write-Warning "Could not read the autologon LSA secret: $($_.Exception.Message)" }
            if ($null -ne $newPassword) { Write-Host 'Password: reusing the current autologon password (LSA secret).' }
        }
    }
    if ($null -eq $newPassword) {
        Write-Warning "No -Password or -BlankPassword given and no current autologon password for '$UserName' was found. Run again with -Password '...' (or -BlankPassword). No change made."
        Stop-Script 1
    }
    if ($newPassword -eq '') { Write-Host '  (the current autologon password is blank)' }
}

# ==========================================================================================
# 3. Record the old account
# ==========================================================================================
$oldUser    = Get-LocalUser -Name $UserName -ErrorAction SilentlyContinue
$oldSid     = $null
$oldGroups  = @()
if ($oldUser) {
    $oldSid = $oldUser.SID.Value
    Write-Host "`nExisting account '$UserName': SID $oldSid, enabled=$($oldUser.Enabled), last logon $($oldUser.LastLogon)"
    try {
        $oldGroups = @(Get-CimInstance Win32_UserAccount -Filter "LocalAccount=True AND SID='$oldSid'" -ErrorAction Stop |
                       Get-CimAssociatedInstance -ResultClassName Win32_Group -ErrorAction Stop |
                       Where-Object { $_.LocalAccount } |
                       Select-Object Name, SID)
    }
    catch { Write-Warning "Could not read group memberships: $($_.Exception.Message)" }
    Write-Host "Member of: $(if ($oldGroups) { ($oldGroups.Name) -join ', ' } else { '(none found)' })"
}
else {
    Write-Host "`nNo local account '$UserName' exists; it will be created."
}

# Profile(s) for this SID, plus any folder or ProfileList entry that still claims C:\Users\<name>.
$profiles = @()
if ($oldSid) { $profiles = @(Get-CimInstance Win32_UserProfile -Filter "SID='$oldSid'" -ErrorAction SilentlyContinue) }
foreach ($p in $profiles) { Write-Host "Profile: $($p.LocalPath) (loaded=$($p.Loaded), last used $($p.LastUseTime))" }
$wasAdmin = [bool]($oldGroups | Where-Object { $_.SID -eq $AdminsSid })

# ==========================================================================================
# 4. Autologon off, log PA off
# ==========================================================================================
try {
    Write-Host "`nTurning autologon off while the account is replaced..."
    Set-ItemProperty -Path $WinlogonKey -Name 'AutoAdminLogon' -Value '0' -Type String -ErrorAction Stop

    $sessions = @(Get-UserSessionIds $UserName)
    foreach ($id in $sessions) {
        Write-Host "Logging off '$UserName' session $id..."
        & logoff.exe $id 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "logoff.exe $id returned $LASTEXITCODE" }
    }
    if ($sessions.Count -eq 0) { Write-Host "No '$UserName' sessions are open." }

    # The profile hive stays loaded for a little while after logoff.
    if ($oldSid) {
        $deadline = (Get-Date).AddSeconds(90)
        do {
            $loaded = @(Get-CimInstance Win32_UserProfile -Filter "SID='$oldSid'" -ErrorAction SilentlyContinue | Where-Object Loaded)
            $stillOn = @(Get-UserSessionIds $UserName)
            if ($loaded.Count -eq 0 -and $stillOn.Count -eq 0) { break }
            Start-Sleep -Seconds 3
        } while ((Get-Date) -lt $deadline)
        if ($loaded.Count -gt 0 -or $stillOn.Count -gt 0) {
            throw "the '$UserName' profile is still loaded 90 seconds after logoff (a service or process is holding it). Restart the machine (thawed) and run this again before PA logs on; autologon is now OFF, so it won't."
        }
    }
}
catch {
    Write-Warning "Could not log '$UserName' off: $($_.Exception.Message)"
    Stop-Script 1
}

# ==========================================================================================
# 5. Delete the profile
# ==========================================================================================
$expectedPath = Join-Path (Split-Path $env:PUBLIC -Parent) $UserName   # C:\Users\PA
try {
    foreach ($p in $profiles) {
        Write-Host "Deleting profile $($p.LocalPath)..."
        Remove-CimInstance -InputObject $p -ErrorAction Stop
    }
    # ProfileList leftovers for this SID (".bak" keys make Windows hand out TEMP profiles).
    if ($oldSid) {
        foreach ($k in @(Get-ChildItem $ProfileList -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like "$oldSid*" })) {
            Write-Host "Removing ProfileList entry $($k.PSChildName)"
            Remove-Item -Path $k.PSPath -Recurse -Force -ErrorAction Stop
        }
    }
    # Entries from earlier attempts that point at C:\Users\PA but belong to no account.
    foreach ($k in @(Get-ChildItem $ProfileList -ErrorAction SilentlyContinue)) {
        $path = (Get-ItemProperty $k.PSPath -Name ProfileImagePath -ErrorAction SilentlyContinue).ProfileImagePath
        if (-not $path -or $path -notmatch ('\\' + [regex]::Escape($UserName) + '(\.[^\\]+)?$')) { continue }
        $sidText = $k.PSChildName -replace '\.bak$', ''
        $owner = $null
        try { $owner = (New-Object Security.Principal.SecurityIdentifier $sidText).Translate([Security.Principal.NTAccount]).Value } catch { }
        if ($owner) { continue }   # belongs to a real account: leave it
        Write-Host "Removing orphaned ProfileList entry $($k.PSChildName) -> $path"
        Remove-Item -Path $k.PSPath -Recurse -Force -ErrorAction Stop
    }
    # A folder left behind (locked files, earlier failed delete) would push the new profile to PA.<COMPUTER>.
    if (Test-Path $expectedPath) {
        Remove-Item -Path $expectedPath -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $expectedPath) {
            $aside = "$expectedPath.old-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
            Rename-Item -Path $expectedPath -NewName (Split-Path $aside -Leaf) -ErrorAction Stop
            Write-Warning "Some files in $expectedPath could not be deleted; the folder was renamed to $aside. Delete it later."
        }
    }
    Write-Host 'Profile removed.' -ForegroundColor Green
}
catch {
    Write-Warning "Could not delete the profile: $($_.Exception.Message). The account was NOT deleted; autologon is OFF. Restart the machine (thawed) and run this again."
    Stop-Script 1
}

# ==========================================================================================
# 6. Delete and recreate the account
# ==========================================================================================
try {
    if ($oldUser) {
        Write-Host "Deleting account '$UserName'..."
        Remove-LocalUser -SID $oldSid -ErrorAction Stop
    }
    Write-Host "Creating account '$UserName'..."
    $common = @{
        Name                     = $UserName
        FullName                 = $UserName
        Description              = "Kiosk autologon account (recreated $(Get-Date -Format 'yyyy-MM-dd'))"
        AccountNeverExpires      = $true
        UserMayNotChangePassword = $true
        ErrorAction              = 'Stop'
    }
    if ($newPassword -eq '') {
        $newUser = New-LocalUser @common -NoPassword
    }
    else {
        $sec = ConvertTo-SecureString -String $newPassword -AsPlainText -Force
        $newUser = New-LocalUser @common -Password $sec -PasswordNeverExpires
    }
    # -NoPassword can't be combined with -PasswordNeverExpires; set it for every case here.
    Set-LocalUser -SID $newUser.SID -PasswordNeverExpires $true -ErrorAction Stop
    Enable-LocalUser -SID $newUser.SID -ErrorAction Stop
    Write-Host "Created '$UserName' (new SID $($newUser.SID.Value))." -ForegroundColor Green
}
catch {
    Write-Warning "Could not recreate the account: $($_.Exception.Message). Autologon is OFF. Fix the cause and run this again (it creates the account if it's missing)."
    Stop-Script 1
}

# Group memberships: always Users; the old groups except Administrators; Administrators only on request.
$groupSids = @($UsersSid) + @($oldGroups | Where-Object { $_.SID -ne $AdminsSid } | ForEach-Object { $_.SID })
if ($Administrator) { $groupSids += $AdminsSid }
$groupFailures = 0
foreach ($gsid in ($groupSids | Select-Object -Unique)) {
    try {
        $g = Get-LocalGroup -SID $gsid -ErrorAction Stop
        try {
            Add-LocalGroupMember -Group $g -Member $newUser -ErrorAction Stop
            Write-Host "  added to $($g.Name)"
        }
        catch [Microsoft.PowerShell.Commands.MemberExistsException] { Write-Host "  already in $($g.Name)" }
    }
    catch {
        Write-Warning "  could not add to group $gsid : $($_.Exception.Message)"
        $groupFailures++
    }
}
if ($wasAdmin -and -not $Administrator) {
    Write-Warning "The old '$UserName' was in Administrators; the new one is a STANDARD user (kiosk software may not restrict admins). Add -Administrator if it must be an admin."
}

# ==========================================================================================
# 7. Autologon
# ==========================================================================================
try {
    Write-Host "`nSetting autologon for '$UserName'..."
    Set-ItemProperty -Path $WinlogonKey -Name 'DefaultUserName'   -Value $UserName          -Type String -ErrorAction Stop
    Set-ItemProperty -Path $WinlogonKey -Name 'DefaultDomainName' -Value $env:COMPUTERNAME  -Type String -ErrorAction Stop
    # A count makes Windows turn autologon off again after that many logons.
    Remove-ItemProperty -Path $WinlogonKey -Name 'AutoLogonCount' -ErrorAction SilentlyContinue

    if ($newPassword -eq '' -or $PlaintextPassword) {
        Set-ItemProperty -Path $WinlogonKey -Name 'DefaultPassword' -Value $newPassword -Type String -ErrorAction Stop
        try { [DfsLsaSecret]::Store('DefaultPassword', $null) } catch { Write-Warning "Could not clear the old LSA secret: $($_.Exception.Message)" }
        Write-Host "  password: $(if ($newPassword -eq '') { 'blank' } else { 'registry DefaultPassword (plain text)' })"
    }
    else {
        # Winlogon only falls back to the LSA secret when the registry value is absent.
        [DfsLsaSecret]::Store('DefaultPassword', $newPassword)
        Remove-ItemProperty -Path $WinlogonKey -Name 'DefaultPassword' -ErrorAction SilentlyContinue
        if ([DfsLsaSecret]::Retrieve('DefaultPassword') -ne $newPassword) { throw 'the LSA secret did not read back correctly' }
        Write-Host '  password: LSA secret (not readable in the registry)'
    }
    Set-ItemProperty -Path $WinlogonKey -Name 'AutoAdminLogon' -Value '1' -Type String -ErrorAction Stop

    $checkOn   = Get-Winlogon 'AutoAdminLogon'
    $checkUser = Get-Winlogon 'DefaultUserName'
    if ($checkOn -ne '1' -or $checkUser -ine $UserName) { throw "read back AutoAdminLogon=$checkOn DefaultUserName=$checkUser" }
    Write-Host "  AutoAdminLogon=1 DefaultUserName=$checkUser DefaultDomainName=$(Get-Winlogon 'DefaultDomainName')" -ForegroundColor Green
}
catch {
    Write-Warning "The account was recreated but autologon could not be set: $($_.Exception.Message). Run again with the same password (or -PlaintextPassword)."
    Stop-Script 1
}

# ==========================================================================================
# 8. Done
# ==========================================================================================
Write-Host "`nDone. '$UserName' is a new account with no profile yet; it is built at the first logon after a RESTART (takes a minute or two)." -ForegroundColor Green
if ($dfState -ne 'NotInstalled') { Write-Host 'Keep the machine thawed until it has restarted and PA has logged on once, then check the kiosk and freeze it.' -ForegroundColor Yellow }
if ($groupFailures -gt 0) { Write-Warning "$groupFailures group membership(s) could not be restored (see above)." }
if ($Restart) {
    Write-Host 'Restarting in 2 minutes.' -ForegroundColor Yellow
    # p:2:4 = Operating System: Reconfiguration (Planned). Shows up as such in HangDiagnostics.
    & shutdown.exe /r /t 120 /d p:2:4 /c "The kiosk account was recreated. This PC restarts in 2 minutes."
    if ($LASTEXITCODE -ne 0) { Write-Warning "shutdown.exe failed (exit $LASTEXITCODE). Restart the machine yourself." }
}
else {
    Write-Host 'Restart the machine (while thawed) to log the new account on.' -ForegroundColor Yellow
}
Stop-Script $(if ($groupFailures -gt 0) { 1 } else { 0 })
