# One-time settings for a builder VM, the ones the tasks rely on but do not
# make for themselves. Run elevated, once, after installing Windows, then run
# the register-*.ps1 scripts. Safe to run again: everything here sets a value
# rather than adding to one.
#
# A reboot afterwards picks up the page file.

$erroractionpreference = 'stop'

$admin = ([security.principal.windowsprincipal][security.principal.windowsidentity]::getcurrent()).isinrole(
    [security.principal.windowsbuiltinrole]::administrator)

if (-not $admin) { throw 'setup.ps1 must be run elevated.' }

# 8 GB fixed page file. Parallel builds (cl.exe, LTO links, Qt's moc and rcc
# all at once) run out of commit before they run out of RAM, and a
# system-managed file grows too late to help.
'Page file: 8192 MB fixed on C:'

$cs = get-ciminstance win32_computersystem
if ($cs.automaticmanagedpagefile) {
    set-ciminstance -inputobject $cs -property @{ automaticmanagedpagefile = $false }
}

$pf = get-ciminstance win32_pagefilesetting -filter "name='C:\\pagefile.sys'"
if (-not $pf) {
    $pf = new-ciminstance -classname win32_pagefilesetting -property @{ name = 'C:\pagefile.sys' }
}
set-ciminstance -inputobject $pf -property @{ initialsize = [uint32]8192; maximumsize = [uint32]8192 }

# No lock screen and no locking. The VM logs on by itself (autologon) and is
# reached over RDP and ssh; a lock only gets in the way of the console.
'Lock screen: off'

$k = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization'
ni $k -force -ea ignore > $null
sp $k NoLockScreen 1 -type dword

sp 'HKCU:\Control Panel\Desktop' ScreenSaveActive    '0'
sp 'HKCU:\Control Panel\Desktop' ScreenSaverIsSecure '0'

powercfg /setacvalueindex SCHEME_CURRENT SUB_NONE CONSOLELOCK 0
powercfg /setdcvalueindex SCHEME_CURRENT SUB_NONE CONSOLELOCK 0
powercfg /setactive SCHEME_CURRENT

# Task history. Off by default, and without it a task's past runs are only its
# last result: there is no telling when a run started, ended, or was killed.
'Task Scheduler history: on, 50 MB'

wevtutil sl Microsoft-Windows-TaskScheduler/Operational /e:true /ms:52428800

# Windows restarts for updates whenever one is ready, which took down the vcpkg
# daily on 2026-11-23. With autologon someone is always logged on, so this stops
# those restarts entirely; register-weekly-reboot.ps1 registers the task that
# does them instead, when nothing is building.
'Windows Update: no automatic restarts while logged on'

$k = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
ni $k -force -ea ignore > $null
sp $k NoAutoRebootWithLoggedOnUsers 1 -type dword

# Defender scans every file opened or written, and a build opens and writes a
# great many: the vcpkg trees, the nightly checkout, and the mingw toolchains'
# headers. Downloads into vcpkg/downloads are no longer scanned, but vcpkg
# rejects any whose SHA512 differs from the one the port records.
'Defender: excluding C:\source\repos and C:\msys64'

add-mppreference -exclusionpath 'C:\source\repos', 'C:\msys64'

# WSL ends the distro about 15 seconds after the last wsl.exe client exits,
# systemd and lingering or not, and a tmux server started over ssh goes with it
# when the ssh session closes. Never idle out the distro or the VM.
'WSL: no idle timeout'

$wslconfig = "$env:USERPROFILE/.wslconfig"

if (test-path $wslconfig) {
    "  $wslconfig exists, leaving it alone; it should have:"
    "    [general] instanceIdleTimeout=-1"
    "    [wsl2]    vmIdleTimeout=-1"
}
else {
    @'
[general]
# Keep the distro running when the last wsl.exe client exits, so that a tmux
# server started over ssh survives the ssh session.
instanceIdleTimeout=-1

[wsl2]
# And keep the VM running when no distro is.
vmIdleTimeout=-1
'@ | set-content -encoding ascii $wslconfig
}

'DONE! Reboot to apply the page file.'
