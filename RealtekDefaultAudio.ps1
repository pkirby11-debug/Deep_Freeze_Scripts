#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Makes the Realtek audio device the default playback device and checks that it can play sound.

.DESCRIPTION
    For "no sound" tickets on PA machines. Over RDP you only see "Remote Audio", so this
    script checks the machine's real (console) audio and fixes what it can:

      1. Windows Audio services (Audiosrv, AudioEndpointBuilder) and the Realtek
         Audio Universal Service: set to Automatic and started.
      2. The Realtek device in Device Manager: present, using the Realtek driver (not the
         generic Microsoft "High Definition Audio Device"), enabled, no error code.
      3. Lists every playback device Windows knows about and which one is the default.
      4. Picks the Realtek playback device (Speakers / Headphones preferred over Digital
         Output / S/PDIF / HDMI, which always look "connected" but usually go nowhere),
         enables it if it was disabled in the Sound control panel, and makes it the default
         for all three roles (Console, Multimedia, Communications).
      5. Unmutes it and raises the volume (and any silent left/right channel) to at least
         -MinimumVolume percent.
      6. Optional (-PlayTestSound): plays a Windows sound and reads the Realtek peak meter
         to confirm the audio signal actually reaches the device. Off by default, because
         someone may be standing next to the machine.

    RUNNING IT OVER RDP
    An RDP session gets its own virtual audio devices, so from inside one the Realtek
    device is invisible. When the script sees it is in an RDP session, it copies itself to
    %ProgramData%\DeepFreezeScripts, runs that copy as SYSTEM through a one-time scheduled
    task (which sees the real devices), shows you that run's output and removes the task.
    Running it from SCCM / Intune (as SYSTEM) or with Invoke-Command from your own PC
    works directly.

    Windows keeps the default playback device and volume in HKLM, so on a FROZEN machine
    the fix lasts only until the next reboot. Thaw first if you want it to stick.

    Exit codes: 0 = Realtek is the default, unmuted, and a speaker/headphone is detected
                1 = failed (no Realtek device, driver problem, or the default could not be set)
                3 = everything succeeded, but the machine is FROZEN (reverts at reboot)
                4 = Realtek is set up, but nothing is plugged into its jack (check the
                    speaker cable / that it is in the green rear jack)
    Log: %ProgramData%\DeepFreezeScripts\Logs\RealtekDefaultAudio.log

.PARAMETER DeviceNamePattern
    Regex matched against the audio device / adapter name. Default 'Realtek'.

.PARAMETER EndpointName
    Regex for a specific playback device to prefer, e.g. 'Speakers' or 'Headphones'.
    By default analog outputs are preferred, then whichever is connected.

.PARAMETER MinimumVolume
    Volume (percent) to raise the device to if it is lower. Default 50. 0 leaves volume alone.

.PARAMETER PlayTestSound
    Play a Windows sound and confirm the signal reaches the Realtek device.

.PARAMETER NoRelaunch
    Do not relaunch as SYSTEM when started from an RDP session (used internally).

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\RealtekDefaultAudio.ps1

.EXAMPLE
    # From your own PC, no RDP needed:
    Invoke-Command -ComputerName PA-PC01 -FilePath .\RealtekDefaultAudio.ps1 -ArgumentList 'Realtek','',50
#>
param(
    [string]$DeviceNamePattern = 'Realtek',
    [string]$EndpointName = '',
    [ValidateRange(0, 100)][int]$MinimumVolume = 50,
    [switch]$PlayTestSound,
    [switch]$NoRelaunch
)

# Core Audio COM objects and HKLM live in 64-bit space: relaunch if a 32-bit agent started us.
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess -and $PSCommandPath) {
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath,
                      '-DeviceNamePattern', $DeviceNamePattern, '-MinimumVolume', $MinimumVolume)
    if ($EndpointName)  { $relaunchArgs += @('-EndpointName', $EndpointName) }
    if ($PlayTestSound) { $relaunchArgs += '-PlayTestSound' }
    if ($NoRelaunch)    { $relaunchArgs += '-NoRelaunch' }
    & "$env:SystemRoot\SysNative\WindowsPowerShell\v1.0\powershell.exe" @relaunchArgs
    exit $LASTEXITCODE
}

$DataDir = Join-Path $env:ProgramData 'DeepFreezeScripts'
$LogDir  = Join-Path $DataDir 'Logs'
$LogFile = Join-Path $LogDir 'RealtekDefaultAudio.log'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

# ------------------------------------------------------------------------------------
# Core Audio interop (no external modules, so it works on locked-down machines).
# IPolicyConfig is the same undocumented interface the Sound control panel uses to set
# the default device; it has been stable from Windows 7 through Windows 11.
# Written for the C# 5 compiler that Windows PowerShell 5.1 uses.
# ------------------------------------------------------------------------------------
$coreAudioSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace DeepFreezeScripts.Audio
{
    public enum EDataFlow { Render = 0, Capture = 1, All = 2 }
    public enum ERole { Console = 0, Multimedia = 1, Communications = 2 }

    [StructLayout(LayoutKind.Sequential)]
    public struct PropertyKey
    {
        public Guid FormatId;
        public int PropertyId;
        public PropertyKey(Guid formatId, int propertyId) { FormatId = formatId; PropertyId = propertyId; }
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct PropVariant
    {
        public ushort vt;
        public ushort reserved1, reserved2, reserved3;
        public IntPtr data1;
        public IntPtr data2;
    }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(EDataFlow dataFlow, int stateMask, out IMMDeviceCollection devices);
        [PreserveSig] int GetDefaultAudioEndpoint(EDataFlow dataFlow, ERole role, out IMMDevice device);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
        [PreserveSig] int RegisterEndpointNotificationCallback(IntPtr client);
        [PreserveSig] int UnregisterEndpointNotificationCallback(IntPtr client);
    }

    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceCollection
    {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int Item(int index, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object instance);
        [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int state);
    }

    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore
    {
        [PreserveSig] int GetCount(out int count);
        [PreserveSig] int GetAt(int index, out PropertyKey key);
        [PreserveSig] int GetValue(ref PropertyKey key, out PropVariant value);
        [PreserveSig] int SetValue(ref PropertyKey key, ref PropVariant value);
        [PreserveSig] int Commit();
    }

    // Only the last two methods are called; the others are declared to keep the vtable order.
    [ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPolicyConfig
    {
        [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr format);
        [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, int isDefault, IntPtr format);
        [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id);
        [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr endpointFormat, IntPtr mixFormat);
        [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, int isDefault, IntPtr defaultPeriod, IntPtr minPeriod);
        [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr period);
        [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr mode);
        [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr mode);
        [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fxStore, IntPtr key, IntPtr value);
        [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fxStore, IntPtr key, IntPtr value);
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, ERole role);
        [PreserveSig] int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string id, int visible);
    }

    [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioEndpointVolume
    {
        [PreserveSig] int RegisterControlChangeNotify(IntPtr notify);
        [PreserveSig] int UnregisterControlChangeNotify(IntPtr notify);
        [PreserveSig] int GetChannelCount(out int count);
        [PreserveSig] int SetMasterVolumeLevel(float levelDb, ref Guid context);
        [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid context);
        [PreserveSig] int GetMasterVolumeLevel(out float levelDb);
        [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
        [PreserveSig] int SetChannelVolumeLevel(int channel, float levelDb, ref Guid context);
        [PreserveSig] int SetChannelVolumeLevelScalar(int channel, float level, ref Guid context);
        [PreserveSig] int GetChannelVolumeLevel(int channel, out float levelDb);
        [PreserveSig] int GetChannelVolumeLevelScalar(int channel, out float level);
        [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid context);
        [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
    }

    [ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioMeterInformation
    {
        [PreserveSig] int GetPeakValue(out float peak);
    }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorComObject { }
    [ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")] class PolicyConfigComObject { }

    public class Endpoint
    {
        public string Name { get; set; }          // "Speakers (Realtek(R) Audio)"
        public string Description { get; set; }   // "Speakers"
        public string Adapter { get; set; }       // "Realtek(R) Audio"
        public string State { get; set; }
        public int StateCode { get; set; }
        public bool IsDefault { get; set; }
        public bool IsDefaultComms { get; set; }
        public string Id { get; set; }
    }

    public class VolumeInfo
    {
        public float Master { get; set; }
        public bool Muted { get; set; }
        public float[] Channels { get; set; }
    }

    public static class CoreAudio
    {
        public const int StateActive = 1, StateDisabled = 2, StateNotPresent = 4, StateUnplugged = 8;
        const int ClsctxAll = 23;

        static readonly Guid DevPropGuid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0");
        static readonly PropertyKey KeyFriendlyName = new PropertyKey(DevPropGuid, 14);
        static readonly PropertyKey KeyDeviceDesc = new PropertyKey(DevPropGuid, 2);
        static readonly PropertyKey KeyInterfaceName = new PropertyKey(new Guid("026E516E-B814-414B-83CD-856D6FEF4822"), 2);

        [DllImport("ole32.dll")] static extern int PropVariantClear(ref PropVariant value);
        [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);

        public static bool IsRemoteSession() { return GetSystemMetrics(0x1000) != 0; }   // SM_REMOTESESSION

        static void Check(int hr, string what)
        {
            if (hr != 0) throw new COMException(what + " failed (HRESULT 0x" + hr.ToString("X8") + ")", hr);
        }

        static IMMDeviceEnumerator NewEnumerator() { return (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject(); }

        static string StateName(int state)
        {
            switch (state)
            {
                case StateActive: return "Active";
                case StateDisabled: return "Disabled";
                case StateNotPresent: return "NotPresent";
                case StateUnplugged: return "Unplugged";
                default: return "Unknown(" + state + ")";
            }
        }

        static string ReadString(IPropertyStore store, PropertyKey key)
        {
            PropVariant value;
            if (store.GetValue(ref key, out value) != 0) return null;
            try { return value.vt == 31 ? Marshal.PtrToStringUni(value.data1) : null; }   // VT_LPWSTR
            finally { PropVariantClear(ref value); }
        }

        static string DefaultId(IMMDeviceEnumerator enumerator, ERole role)
        {
            IMMDevice device;
            if (enumerator.GetDefaultAudioEndpoint(EDataFlow.Render, role, out device) != 0 || device == null) return null;
            string id;
            return device.GetId(out id) == 0 ? id : null;
        }

        public static List<Endpoint> GetPlaybackEndpoints()
        {
            IMMDeviceEnumerator enumerator = NewEnumerator();
            string defaultId = DefaultId(enumerator, ERole.Multimedia);
            string commsId = DefaultId(enumerator, ERole.Communications);

            IMMDeviceCollection collection;
            Check(enumerator.EnumAudioEndpoints(EDataFlow.Render, 0xF, out collection), "EnumAudioEndpoints");
            int count;
            Check(collection.GetCount(out count), "IMMDeviceCollection.GetCount");

            List<Endpoint> result = new List<Endpoint>();
            for (int i = 0; i < count; i++)
            {
                IMMDevice device;
                if (collection.Item(i, out device) != 0 || device == null) continue;

                string id;
                int state;
                if (device.GetId(out id) != 0) continue;
                device.GetState(out state);

                Endpoint ep = new Endpoint();
                ep.Id = id;
                ep.StateCode = state;
                ep.State = StateName(state);
                ep.IsDefault = (id == defaultId);
                ep.IsDefaultComms = (id == commsId);

                IPropertyStore store;
                if (device.OpenPropertyStore(0, out store) == 0 && store != null)   // STGM_READ
                {
                    ep.Name = ReadString(store, KeyFriendlyName);
                    ep.Description = ReadString(store, KeyDeviceDesc);
                    ep.Adapter = ReadString(store, KeyInterfaceName);
                }
                result.Add(ep);
            }
            return result;
        }

        public static void SetDefault(string id, ERole role)
        {
            IPolicyConfig policy = (IPolicyConfig)new PolicyConfigComObject();
            Check(policy.SetDefaultEndpoint(id, role), "SetDefaultEndpoint(" + role + ")");
        }

        // Same as Enable/Disable in the Sound control panel.
        public static void SetEnabled(string id, bool enabled)
        {
            IPolicyConfig policy = (IPolicyConfig)new PolicyConfigComObject();
            Check(policy.SetEndpointVisibility(id, enabled ? 1 : 0), "SetEndpointVisibility");
        }

        static object Activate(string id, Guid iid)
        {
            IMMDevice device;
            Check(NewEnumerator().GetDevice(id, out device), "GetDevice");
            object instance;
            Check(device.Activate(ref iid, ClsctxAll, IntPtr.Zero, out instance), "IMMDevice.Activate");
            return instance;
        }

        static IAudioEndpointVolume Volume(string id)
        {
            return (IAudioEndpointVolume)Activate(id, typeof(IAudioEndpointVolume).GUID);
        }

        public static VolumeInfo GetVolume(string id)
        {
            IAudioEndpointVolume vol = Volume(id);
            VolumeInfo info = new VolumeInfo();
            float level;
            bool muted;
            int channels;
            Check(vol.GetMasterVolumeLevelScalar(out level), "GetMasterVolumeLevelScalar");
            Check(vol.GetMute(out muted), "GetMute");
            Check(vol.GetChannelCount(out channels), "GetChannelCount");
            info.Master = level;
            info.Muted = muted;
            info.Channels = new float[channels];
            for (int c = 0; c < channels; c++)
            {
                float ch;
                Check(vol.GetChannelVolumeLevelScalar(c, out ch), "GetChannelVolumeLevelScalar");
                info.Channels[c] = ch;
            }
            return info;
        }

        public static void SetMute(string id, bool mute)
        {
            Guid context = Guid.Empty;
            Check(Volume(id).SetMute(mute, ref context), "SetMute");
        }

        public static void SetMasterVolume(string id, float level)
        {
            Guid context = Guid.Empty;
            Check(Volume(id).SetMasterVolumeLevelScalar(level, ref context), "SetMasterVolumeLevelScalar");
        }

        public static void SetChannelVolume(string id, int channel, float level)
        {
            Guid context = Guid.Empty;
            Check(Volume(id).SetChannelVolumeLevelScalar(channel, level, ref context), "SetChannelVolumeLevelScalar");
        }

        public static float GetPeak(string id)
        {
            IAudioMeterInformation meter = (IAudioMeterInformation)Activate(id, typeof(IAudioMeterInformation).GUID);
            float peak;
            Check(meter.GetPeakValue(out peak), "GetPeakValue");
            return peak;
        }
    }
}
'@
if (-not ('DeepFreezeScripts.Audio.CoreAudio' -as [type])) {
    Add-Type -TypeDefinition $coreAudioSource -Language CSharp -ErrorAction Stop
}
$Core = [DeepFreezeScripts.Audio.CoreAudio]

# ------------------------------------------------------------------------------------
# Started from an RDP session? Re-run as SYSTEM, which sees the physical audio devices.
# ------------------------------------------------------------------------------------
if (-not $NoRelaunch -and ($Core::IsRemoteSession() -or $env:SESSIONNAME -like 'RDP-*')) {
    Write-Host 'This is an RDP session: it only sees "Remote Audio", not the Realtek device.' -ForegroundColor Yellow
    if (-not $PSCommandPath) {
        Write-Warning 'Cannot relaunch (script was not started from a file). Save it as a .ps1 and run it again, or run it via SCCM / Invoke-Command.'
        exit 1
    }

    Write-Host 'Running it again as SYSTEM through a one-time scheduled task...' -ForegroundColor Cyan
    $taskName   = 'DeepFreezeScripts-RealtekDefaultAudio'
    $scriptCopy = Join-Path $DataDir 'RealtekDefaultAudio.ps1'   # SYSTEM may not be able to read a share / your profile
    if ($PSCommandPath -ne $scriptCopy) { Copy-Item -LiteralPath $PSCommandPath -Destination $scriptCopy -Force }

    $taskArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptCopy`" -NoRelaunch " +
                "-DeviceNamePattern `"$DeviceNamePattern`" -MinimumVolume $MinimumVolume"
    if ($EndpointName)  { $taskArgs += " -EndpointName `"$EndpointName`"" }
    if ($PlayTestSound) { $taskArgs += ' -PlayTestSound' }

    $linesBefore = if (Test-Path $LogFile) { @(Get-Content -LiteralPath $LogFile).Count } else { 0 }
    try {
        $action    = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $taskArgs
        $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop

        # 267009 = task is running, 267011 = task has not run yet
        $deadline = (Get-Date).AddMinutes(5)
        do {
            Start-Sleep -Seconds 2
            $info = Get-ScheduledTaskInfo -TaskName $taskName
            $task = Get-ScheduledTask -TaskName $taskName
        } while (($task.State -eq 'Running' -or $info.LastTaskResult -in 267009, 267011) -and (Get-Date) -lt $deadline)
        $childExit = [int]$info.LastTaskResult
    }
    catch {
        Write-Warning "Could not run the SYSTEM task: $($_.Exception.Message)"
        $childExit = 1
    }
    finally {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    }

    if (Test-Path $LogFile) {
        Write-Host "`n----- Output of the SYSTEM run -----"
        Get-Content -LiteralPath $LogFile | Select-Object -Skip $linesBefore | Write-Host
        Write-Host '----- End -----'
    }
    Write-Host "`nSYSTEM run finished with exit code $childExit. Log: $LogFile"
    exit $childExit
}

# ------------------------------------------------------------------------------------
# Main run
# ------------------------------------------------------------------------------------
Start-Transcript -Path $LogFile -Append | Out-Null
if ($args.Count -gt 0) { Write-Warning "Ignoring unexpected arguments: $($args -join ' ')" }

$script:Failed = @()
$isFrozen      = $false
$nothingPlugged = $false
$target        = $null
$digitalPattern = 'Digital|S/?PDIF|Optical|HDMI|DisplayPort'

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

function Get-RealtekEndpoints {
    $Core::GetPlaybackEndpoints() | Where-Object {
        $_.StateCode -ne $Core::StateNotPresent -and ($_.Adapter -match $DeviceNamePattern -or $_.Name -match $DeviceNamePattern)
    }
}

function Show-Endpoints {
    $all = @($Core::GetPlaybackEndpoints())
    $all | Where-Object StateCode -ne $Core::StateNotPresent |
        Format-Table @{n='Default'; e={ if ($_.IsDefault) { '*' } else { '' } }}, Name, State, Adapter -AutoSize |
        Out-String -Width 200 | Write-Host
    $ghosts = @($all | Where-Object StateCode -eq $Core::StateNotPresent).Count
    if ($ghosts) { Write-Host "($ghosts old/not-present playback devices hidden - normal after driver updates.)" }
}

Write-Host "Computer: $env:COMPUTERNAME   Running as: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"

# --- Deep Freeze state ---------------------------------------------------------------
$dfc = @("$env:SystemRoot\SysWOW64\DFC.exe", "$env:SystemRoot\System32\DFC.exe") |
       Where-Object { Test-Path $_ } | Select-Object -First 1
if ($dfc) {
    & $dfc get /ISFROZEN *> $null
    if ($LASTEXITCODE -eq 1) {
        $isFrozen = $true
        Write-Warning 'Deep Freeze reports this machine is FROZEN. The default device and volume will revert at the next reboot.'
    }
    elseif ($LASTEXITCODE -eq 0) { Write-Host 'Deep Freeze reports this machine is thawed.' -ForegroundColor Green }
    else { Write-Host "Could not determine Deep Freeze state (DFC exit $LASTEXITCODE)." }
}

# --- 1. Services -----------------------------------------------------------------------
Invoke-Step '1/6 Checking the Windows Audio services' {
    foreach ($name in 'AudioEndpointBuilder', 'Audiosrv', 'RtkAudioUniversalService') {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $svc) {
            if ($name -eq 'RtkAudioUniversalService') { continue }   # only present with newer (UAD) Realtek drivers
            throw "Service '$name' is missing."
        }
        if ($svc.StartType -ne 'Automatic') {
            Write-Host "  $name start type was $($svc.StartType); setting to Automatic."
            Set-Service -Name $name -StartupType Automatic -ErrorAction Stop
        }
        if ($svc.Status -ne 'Running') {
            Write-Host "  $name was $($svc.Status); starting it."
            Start-Service -Name $name -ErrorAction Stop
        }
        Write-Host "  $name : Running"
    }
}

# --- 2. Realtek device in Device Manager ---------------------------------------------
Invoke-Step '2/6 Checking the Realtek device in Device Manager' {
    $media = @(Get-PnpDevice -Class MEDIA -PresentOnly -ErrorAction SilentlyContinue)
    $realtek = @($media | Where-Object { $_.FriendlyName -match $DeviceNamePattern -or $_.Manufacturer -match $DeviceNamePattern })

    if (-not $realtek) {
        $media | ForEach-Object { Write-Host "  Found: $($_.FriendlyName) [$($_.Status)]" }
        if ($media | Where-Object FriendlyName -match '^High Definition Audio Device') {
            throw 'No Realtek device, but a generic "High Definition Audio Device" is present: the Realtek driver is not loaded (Windows fell back to the Microsoft driver). Reinstall the Realtek driver.'
        }
        throw "No device matching '$DeviceNamePattern' found under 'Sound, video and game controllers'."
    }

    foreach ($dev in $realtek) {
        $version = (Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion' -ErrorAction SilentlyContinue).Data
        $problem = (Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction SilentlyContinue).Data
        Write-Host "  $($dev.FriendlyName)  Status: $($dev.Status)  Driver: $version"

        if ($dev.Status -ne 'OK') {
            if ($problem -eq 22) {   # CM_PROB_DISABLED
                Write-Host '  Device was disabled in Device Manager; enabling it.'
                Enable-PnpDevice -InstanceId $dev.InstanceId -Confirm:$false -ErrorAction Stop
            }
            else {
                throw "$($dev.FriendlyName) reports problem code $problem (Device Manager error). Reinstall the driver or reboot."
            }
        }
    }
}

# --- 3. Current playback devices -------------------------------------------------------
Invoke-Step '3/6 Listing playback devices (* = current default)' {
    $realtekEndpoints = @(Get-RealtekEndpoints)
    if (-not $realtekEndpoints) {
        Write-Host '  No Realtek playback devices are visible; restarting the audio services and looking again.'
        Restart-Service -Name 'AudioEndpointBuilder' -Force -ErrorAction Stop   # also restarts Audiosrv
        Start-Service -Name 'Audiosrv' -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    }
    Show-Endpoints
}

# --- 4. Pick the Realtek output and make it the default ---------------------------------
Invoke-Step '4/6 Making the Realtek device the default' {
    $candidates = @(Get-RealtekEndpoints)
    if (-not $candidates) { throw "Windows lists no playback device for '$DeviceNamePattern'." }

    # Preference: -EndpointName match, then analog over digital/HDMI, then connected, then "Speakers".
    $script:target = $candidates | Sort-Object `
        @{ e = { if ($EndpointName -and ($_.Name -match $EndpointName -or $_.Description -match $EndpointName)) { 0 } else { 1 } } },
        @{ e = { if ($_.Name -match $digitalPattern) { 1 } else { 0 } } },
        @{ e = { switch ($_.StateCode) { 1 { 0 } 8 { 1 } 2 { 2 } default { 3 } } } },
        @{ e = { if ($_.Description -match 'Speaker') { 0 } else { 1 } } } |
        Select-Object -First 1
    Write-Host "  Chosen: $($target.Name)  [$($target.State)]"

    if ($target.StateCode -eq $Core::StateDisabled) {
        Write-Host '  It was disabled in the Sound control panel; enabling it.'
        $Core::SetEnabled($target.Id, $true)
        Start-Sleep -Seconds 2
        $script:target = Get-RealtekEndpoints | Where-Object Id -eq $target.Id
        Write-Host "  Now: $($target.State)"
    }

    if ($target.StateCode -eq $Core::StateUnplugged) {
        $script:nothingPlugged = $true
        Write-Warning 'Windows sees NOTHING plugged into this output (jack detection). Check that the speakers are powered and plugged into the green rear jack (front-panel jacks are often not connected).'
    }

    foreach ($role in [DeepFreezeScripts.Audio.ERole]::Console, [DeepFreezeScripts.Audio.ERole]::Multimedia, [DeepFreezeScripts.Audio.ERole]::Communications) {
        try { $Core::SetDefault($target.Id, $role) }
        catch {
            if ($nothingPlugged) { Write-Host "  Could not set it as default while unplugged ($role): $($_.Exception.Message)"; continue }
            throw
        }
    }

    $now = Get-RealtekEndpoints | Where-Object Id -eq $target.Id
    if ($now.IsDefault -and $now.IsDefaultComms) { Write-Host '  Confirmed: it is now the default (and default communications) device.' }
    elseif (-not $nothingPlugged) { throw 'Windows still reports another device as the default.' }
}

# --- 5. Mute / volume ----------------------------------------------------------------
Invoke-Step '5/6 Checking mute and volume' {
    if (-not $target) { throw 'Skipped: no Realtek device was chosen.' }
    if ($target.StateCode -ne $Core::StateActive) { Write-Host '  Skipped: the device is not active.'; return }

    $vol = $Core::GetVolume($target.Id)
    $chText = ($vol.Channels | ForEach-Object { '{0:P0}' -f $_ }) -join ', '
    Write-Host ("  Before: volume {0:P0}, muted: {1}, channels: {2}" -f $vol.Master, $vol.Muted, $chText)

    if ($vol.Muted) { $Core::SetMute($target.Id, $false); Write-Host '  Unmuted.' }
    if ($MinimumVolume -gt 0) {
        $min = $MinimumVolume / 100
        if ($vol.Master -lt $min) { $Core::SetMasterVolume($target.Id, [single]$min); Write-Host "  Raised volume to $MinimumVolume%." }
        # A channel stuck at 0 (balance slid fully left/right) is silent even with the master up.
        for ($c = 0; $c -lt $vol.Channels.Count; $c++) {
            if ($vol.Channels[$c] -lt 0.05) {
                $Core::SetChannelVolume($target.Id, $c, [single]1.0)
                Write-Host "  Channel $c was silent; reset its balance."
            }
        }
    }

    $vol = $Core::GetVolume($target.Id)
    Write-Host ("  After:  volume {0:P0}, muted: {1}" -f $vol.Master, $vol.Muted)
    if ($vol.Muted) { throw 'Device is still muted.' }
}

# --- 6. Optional test sound ----------------------------------------------------------
if ($PlayTestSound) {
    Invoke-Step '6/6 Playing a test sound and reading the Realtek level meter' {
        if (-not $target -or $target.StateCode -ne $Core::StateActive) { Write-Host '  Skipped: the device is not active.'; return }
        $wav = @('Alarm01.wav', 'Windows Notify System Generic.wav', 'tada.wav', 'Windows Ding.wav') |
               ForEach-Object { Join-Path "$env:SystemRoot\Media" $_ } | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $wav) { Write-Host '  No Windows sound files found; skipped.'; return }

        $player = New-Object System.Media.SoundPlayer $wav
        $peak = 0
        try {
            $player.Play()
            for ($i = 0; $i -lt 30; $i++) {
                Start-Sleep -Milliseconds 100
                $p = $Core::GetPeak($target.Id)
                if ($p -gt $peak) { $peak = $p }
            }
        }
        finally { $player.Stop(); $player.Dispose() }

        if ($peak -gt 0.001) {
            Write-Host ("  Signal reached the Realtek device (peak {0:P0}). If nobody hears it, the problem is the speakers/cable/power." -f $peak) -ForegroundColor Green
        }
        else {
            Write-Host '  No signal measured. Inconclusive when running as SYSTEM - ask the user to try a sound or video.'
        }
    }
}
else {
    Write-Host "`n6/6 Test sound skipped (add -PlayTestSound to play one)."
}

# --- Summary -------------------------------------------------------------------------
Write-Host "`nPlayback devices now:"
try { Show-Endpoints } catch { Write-Warning $_.Exception.Message }

if ($script:Failed.Count -gt 0) {
    Write-Warning "$($script:Failed.Count) step(s) failed: $($script:Failed -join '; ')"
    $exitCode = 1
}
elseif ($nothingPlugged) {
    Write-Warning 'Realtek is configured, but nothing is plugged into its output. Have someone check the speaker cable and power.'
    $exitCode = 4
}
elseif ($isFrozen) {
    Write-Warning 'All steps succeeded, but the machine is FROZEN: the default device and volume revert at reboot.'
    $exitCode = 3
}
else {
    Write-Host 'All steps succeeded: Realtek is the default playback device and is unmuted.' -ForegroundColor Green
    $exitCode = 0
}
Stop-Transcript | Out-Null
exit $exitCode
