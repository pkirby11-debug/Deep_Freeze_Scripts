# Deep Freeze Scripts

PowerShell scripts for preparing Deep Freeze machines. Run them while the machine is **thawed** so that changes survive a reboot.

| Script | What it does |
|---|---|
| `Admin.ps1` | Adds the local `PA` account to Administrators |
| `PARemoteUse.ps1` | Enables RDP for `PA`, disables NLA, allows blank-password logons (**see the security warning in the script**) |
| `DisableWindowsApps.ps1` | Removes Phone Link, Cross-Device, Xbox and Windows Terminal (current and new users) |
| `MSAppRemoval.ps1` | Removes new Teams, Teams (personal), new Outlook, the M365 hub and Copilot (current and new users) |
| `OneDriveRemoval.ps1` | Removes OneDrive and blocks it from reinstalling for new profiles |
| `SCCMClientRemoval.ps1` | Fully removes the Configuration Manager client |
| `RemoteAccessHardening.ps1` | Fixes remote sessions that connect then drop instantly (off-site machines): WDDM off for RDP, RDP TCP-only + keep-alives, stay awake on AC, Modern Standby off. Reboot afterwards. Exit `3` = applied but machine is frozen |
| `HighPerformancePower.ps1` | High Performance plan, monitor off after 10 min, never sleep |
| `Set-CentralTime.ps1` | Sets Central Time, syncs the clock and installs a daily sync task |
| `InstallKey.ps1` | Installs the Windows product key and activates (replaces `InstallKey.bat`) |
| `ChromeDefaultBrowser.ps1` | Removes Chrome's first-run, sign-in and "make default" prompts, and makes Chrome the default browser. **Default browser: domain-joined PCs get it at every sign-in; on standalone PCs only profiles created afterwards get it.** Exit `3` = applied but machine is frozen |
| `EdgeFirstRunRemoval.ps1` | Removes Edge's first-run screens, sign-in/sync prompts, import prompts, "Restore pages?" after reboots, default-browser nag, promos, sidebar and news feed (all users, works on standalone PCs). Exit `3` = applied but machine is frozen |
| `RealtekDefaultAudio.ps1` | For "no sound" tickets: checks the audio services and the Realtek driver, makes the Realtek output (Speakers, not Digital Output) the default playback device, unmutes it and sets volume to at least 50%. **Started over RDP, it reruns itself as SYSTEM so it can see the real hardware.** `-PlayTestSound` confirms the signal reaches the device. Exit `4` = nothing plugged into the jack, `3` = machine is frozen |
| `ResetRDP.ps1` | Logs off every RDP session (active and disconnected, never the console) and restarts Remote Desktop Services, then checks RDP is listening again. **Started over RDP, it reruns itself as SYSTEM and your session drops; reconnect after ~30 s.** No registry changes, so it works frozen or thawed |
| `HangDiagnostics.ps1` | **Read-only.** For machines that freeze, drop off the console or restart by themselves: a report of who/what restarted the machine (Windows Update, Deep Freeze, a person), unexpected restarts, blue screens, boot times, update installs/failures, disk/hardware/memory errors, service failures, sleep and network drops, plus current RAM, disk, free space and Deep Freeze state, with a Findings list at the top. **Frozen machines lose their event logs at restart: run it thawed.** Takes `-Days` (default 7) |
| `WindowsUpdateMaintenance.ps1` | Replaces the Faronics Windows Update task. **Run once while thawed:** it creates a weekly SYSTEM scheduled task (default Wed 22:30, hourly for 4 h). Each run checks Deep Freeze is **thawed** (does nothing if frozen), updates Defender definitions, installs security/quality updates (no feature upgrades, previews or drivers) and restarts only when needed, at most 3 times per window. Line the Deep Freeze maintenance window up with it (default Wed 22:00 to Thu 04:00). `-Run -Force` updates now for testing, `-Uninstall` removes it. Exit `3` = frozen / skipped, `5` = restarting |
| `DisableModernStandby.ps1` | Turns off Modern Standby (S0 Low Power Idle) with `PlatformAoAcOverride = 0` and checks `powercfg /a` before and after. **Makes no change while frozen** (exit `3`). Needs a restart while still thawed; run it again afterwards to confirm S0 is gone (exit `1` if Windows ignores the override). `-Restart` restarts with a 2-minute warning, `-Revert` gives Modern Standby back |
| `RecreatePAAccount.ps1` | For a kiosk account that's broken beyond remote repair (e.g. WINSelect enabled but `PA` gets a normal desktop): logs `PA` off, **deletes its profile and the account**, creates it again (password never expires, standard user, old group memberships restored except Administrators) and sets Winlogon autologon. Password from `-Password`, `-BlankPassword`, or reused from the current autologon; stored as an LSA secret unless `-PlaintextPassword`. **Profile data is lost. Don't run it from a PA session.** Makes no change while frozen (exit `3`). `-Restart` restarts with a 2-minute warning |
| `UninstallWINSelect.ps1` | For WINSelect showing "Enabled" but blocking nothing: reports the Windows build and WINSelect version, then silently uninstalls WINSelect (`msiexec /x`) and removes every leftover: processes, services and drivers (taken out of keyboard/mouse filter lists first), Program Files/ProgramData/AppData folders, `HKLM\SOFTWARE\Faronics\WINSelect` (32 and 64-bit), Windows Installer registration, Run keys, a WINSelect Winlogon shell, every user's hive (offline profiles loaded temporarily), scheduled tasks and shortcuts. **Only touches items named WINSelect; Deep Freeze and other Faronics products are skipped.** Locked files go at restart. `-ReportOnly` changes nothing (works frozen), `-ClearUserPolicies` also deletes Explorer/System lockdown policies. Makes no change while frozen (exit `3`). `-Restart` restarts with a 2-minute warning |

## Conventions shared by every script

- **Must run elevated** (`#Requires -RunAsAdministrator`). Running as SYSTEM from a deployment tool is fine.
- **No prompts.** Nothing waits for a key press, so the scripts can run unattended.
- **Exit codes.** `0` = success, non-zero = failure (`InstallKey.ps1` returns `2` when the key was installed but activation failed). Deployment consoles can report these.
- **Logs** go to `%ProgramData%\DeepFreezeScripts\Logs\<ScriptName>.log`. New runs are appended to the same log.
- **64-bit.** Scripts that touch AppX packages or `HKLM\SOFTWARE` relaunch themselves in 64-bit PowerShell if a 32-bit agent starts them.

## Running manually

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\OneDriveRemoval.ps1
```

`Admin.ps1` and `PARemoteUse.ps1` take `-UserName`. `InstallKey.ps1` takes `-ProductKey`. `RemoteAccessHardening.ps1` takes `-SkipModernStandby`. `RealtekDefaultAudio.ps1` takes `-EndpointName`, `-MinimumVolume` and `-PlayTestSound`. `HangDiagnostics.ps1` takes `-Days`. `DisableModernStandby.ps1` takes `-Restart` and `-Revert`. `RecreatePAAccount.ps1` takes `-UserName`, `-Password`, `-BlankPassword`, `-PlaintextPassword`, `-Administrator` and `-Restart`. `UninstallWINSelect.ps1` takes `-ReportOnly`, `-ClearUserPolicies` and `-Restart`. `WindowsUpdateMaintenance.ps1` takes `-DayOfWeek`, `-StartTime`, `-WindowHours`, `-MaxRebootsPerWindow`, `-Run`, `-Force` and `-Uninstall`.
