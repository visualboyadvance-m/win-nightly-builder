# One-time setup for a builder, the things the scheduled jobs rely on but do not
# do for themselves. Run once after installing the machine; safe to run again,
# since everything here checks or sets a value rather than adding to one.
#
#     ./setup.ps1            everything this platform needs
#     ./setup.ps1 -modules   only the PowerShell modules
#
# On every platform it installs the PowerShell modules the scripts need and
# registers the jobs that keep the builder itself up to date. On Windows it
# also makes the VM settings the tasks rely on, and asks for elevation to do
# so; a reboot afterwards picks up the page file.
#
# It does not register the nightly or the vcpkg daily. Which of those a machine
# runs, and with which triplets, is a choice made per machine -- see
# register-nightly-task.ps1 and its -intel and -arm64 variants, and
# register-vcpkg-task.ps1 -- and registering one where another already runs
# makes two builds race for one checkout.
#
# vbam-builder.psm1 runs `setup.ps1 -modules` by itself when it is loaded
# without the YAML module, so a builder that predates builder.yml installs it
# on its next run.

param(
    [switch]$modules
)

$erroractionpreference = 'stop'
$progresspreference    = 'silentlycontinue'

# Windows PowerShell does not have OS automatic variables.
if (-not (test-path variable:global:iswindows)) {
    $global:IsWindows = $true
    $global:IsLinux   = $false
    $global:IsMacOS   = $false
}

# ── elevation ────────────────────────────────────────────────────────
#
# On Windows the whole of this runs elevated, in Windows PowerShell.
#
# Elevated because the VM settings and the module installs both write to the
# machine. Windows PowerShell because that is what the scheduled tasks run:
# it reads its modules from C:\Program Files\WindowsPowerShell\Modules, which
# pwsh reads as well, while a module pwsh installs for all users goes under
# C:\Program Files\PowerShell, which Windows PowerShell never looks in. So
# installing from Windows PowerShell is the one way both editions see the same
# modules.
#
# Anywhere else only what writes to the machine is elevated, through sudo:
# the module install, and on macOS the launchd daemons. The Linux jobs are the
# user's own systemd units, and setting them up as root would set them up for
# root; the macOS daemons run as the user too, by their UserName.

if ($iswindows) {
    $admin = ([security.principal.windowsprincipal][security.principal.windowsidentity]::getcurrent()).isinrole(
        [security.principal.windowsbuiltinrole]::administrator)

    if (-not $admin -or $PSVersionTable.PSEdition -eq 'Core') {
        $winps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

        $arguments = @('-noprofile', '-executionpolicy', 'bypass', '-file', $PSCommandPath)

        if ($modules) { $arguments += '-modules' }

        # pwsh's module directories, which Windows PowerShell would otherwise
        # inherit and try to load PowerShellGet out of: see the note on the
        # same thing in vcpkg-daily.ps1. An elevated start gets a fresh
        # environment and does not need this; a direct one does.
        $saved_path = $env:PSModulePath

        $env:PSModulePath = @($env:PSModulePath -split ';' | ?{
            $_ -and $_ -notmatch '\\PowerShell\\(\d[^\\]*\\)?Modules\\?$' -and
                    $_ -notmatch '\\microsoft\.powershell_[^\\]+\\Modules\\?$'
        }) -join ';'

        try {
            if ($admin) {
                & $winps @arguments
                $code = $lastexitcode
            }
            else {
                "Asking for elevation to run $PSCommandPath$(if ($modules) { ' -modules' })."

                # start-process joins its arguments with spaces and quotes
                # none of them, so the path is quoted here; the call above
                # passes each argument as it is.
                $quoted = @($arguments | %{ if ($_ -match '\s') { "`"$_`"" } else { $_ } })

                $proc = start-process $winps -argumentlist $quoted -verb runas -wait -passthru
                $code = $proc.ExitCode
            }
        }
        finally {
            $env:PSModulePath = $saved_path
        }

        if ($code -ne 0) { throw "setup.ps1 failed in Windows PowerShell (exit code $code)." }

        return
    }

    # Started directly in Windows PowerShell from a pwsh prompt the process has
    # pwsh's module path, which the filter above is for. Apply it here too.
    $env:PSModulePath = @($env:PSModulePath -split ';' | ?{
        $_ -and $_ -notmatch '\\PowerShell\\(\d[^\\]*\\)?Modules\\?$' -and
                $_ -notmatch '\\microsoft\.powershell_[^\\]+\\Modules\\?$'
    }) -join ';'
}

# ── PowerShell modules ───────────────────────────────────────────────
#
# powershell-yaml is how vbam-builder.psm1 reads builder.yml, on every
# platform. ThreadJob is what the daily packs and uploads with: built into
# pwsh, a gallery module for Windows PowerShell, which is what the Windows
# tasks run. It ships under two names; the daily takes either.
#
# Pester runs the *.tests.ps1, which are written for Pester 5 and later.
# Windows ships Pester 3.4 with Windows PowerShell, which cannot run them, and
# signed by a different certificate than the gallery's, so installing over it
# needs -SkipPublisherCheck.

$MIN_PESTER = [version]'5.0'

function get-missingmodules {
    @(
        if (-not (get-module -listavailable powershell-yaml)) { 'powershell-yaml' }

        if (-not (get-module -listavailable pester | ?{ $_.version -ge $script:MIN_PESTER })) { 'Pester' }

        if ($PSVersionTable.PSEdition -ne 'Core' -and
            -not (get-module -listavailable microsoft.powershell.threadjob, threadjob)) {
            'Microsoft.PowerShell.ThreadJob'
        }
    )
}

function install-gallerymodules([string[]]$names, [string]$scope) {
    if ($PSVersionTable.PSEdition -ne 'Core') {
        # The gallery refuses anything older than TLS 1.2, which Windows
        # PowerShell does not offer unless asked; and PowerShellGet 1.0 cannot
        # install anything until it has the NuGet provider, which it would
        # otherwise stop to ask about.
        [net.servicepointmanager]::securityprotocol = `
            [net.servicepointmanager]::securityprotocol -bor [net.securityprotocoltype]::tls12

        if (-not (get-packageprovider -listavailable nuget -ea ignore | ?{ $_.version -ge [version]'2.8.5.201' })) {
            install-packageprovider nuget -minimumversion 2.8.5.201 -scope $scope -force | out-null
        }
    }

    foreach ($name in $names) {
        "Installing the PowerShell module $name for $(if ($scope -eq 'AllUsers') { 'all users' } else { 'this user' })."

        if (get-command install-module -ea ignore) {
            $extra = @{}

            if ($name -eq 'Pester') { $extra.SkipPublisherCheck = $true }

            install-module $name -repository psgallery -scope $scope -force @extra
        }
        else {
            install-psresource $name -repository psgallery -scope $scope -trustrepository
        }
    }
}

$missing = get-missingmodules

if (-not $missing) {
    'PowerShell modules: all installed.'
}
elseif ($iswindows -or "$(id -u)" -eq '0') {
    install-gallerymodules $missing 'AllUsers'
}
else {
    # sudo for all users, asking for a password when there is someone to ask;
    # a job with no terminal gets -n, which fails at once rather than waiting.
    # Failing that, for this user alone, which needs no elevation and is all
    # the builder's own jobs need.
    $installed = $false

    if (get-command sudo -ea ignore) {
        $sudo_args = @()

        if ([console]::isinputredirected) { $sudo_args += '-n' }

        $sudo_args += (get-process -id $PID).path, '-noprofile', '-file', $PSCommandPath, '-modules'

        "Asking sudo to install $($missing -join ', ') for all users."

        & sudo @sudo_args

        $installed = $lastexitcode -eq 0 -and -not (get-missingmodules)
    }

    if (-not $installed) {
        install-gallerymodules (get-missingmodules) 'CurrentUser'
    }
}

$still_missing = get-missingmodules

if ($still_missing) { throw "Could not install the PowerShell module(s): $($still_missing -join ', ')." }

if ($modules) { return }

# ── Windows VM settings ──────────────────────────────────────────────

if ($iswindows) {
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

    # Task history. Off by default, and without it a task's past runs are only
    # its last result: there is no telling when a run started, ended, or was
    # killed.
    'Task Scheduler history: on, 50 MB'

    wevtutil sl Microsoft-Windows-TaskScheduler/Operational /e:true /ms:52428800

    # Windows restarts for updates whenever it has installed one, which took
    # down the vcpkg daily on 2026-11-23. NoAutoRebootWithLoggedOnUsers was
    # meant to stop that and does not on this Windows: alone it was ignored on
    # 2026-12-08, and with the scheduled installs (AUOptions 4) it is
    # documented to need, Windows installed KB5143579 at the 03:00 install time
    # on 2026-12-11 and restarted for it at 03:18 with the autologon user
    # logged on. So Windows only downloads updates (AUOptions 3), and
    # weekly-reboot.ps1, which register-weekly-reboot.ps1 registers, installs
    # them and restarts when nothing is building.
    'Windows Update: download only; the weekly reboot task installs and restarts'

    $k = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    ni $k -force -ea ignore > $null
    sp $k NoAutoUpdate                  0 -type dword
    sp $k AUOptions                     3 -type dword
    sp $k NoAutoRebootWithLoggedOnUsers 1 -type dword

    # What the scheduled installs had set.
    foreach ($name in 'ScheduledInstallDay', 'ScheduledInstallTime', 'AlwaysAutoRebootAtScheduledTime') {
        remove-itemproperty $k $name -ea ignore
    }

    # The Visual Studio installer keeps every package it downloads, 6.9 GB of
    # them here on 2026-12-26. Without them a repair or a new workload
    # downloads what it needs again. weekly-cleanup.ps1 clears what is already
    # cached.
    'Visual Studio installer: do not keep downloaded packages'

    $k = 'HKLM:\SOFTWARE\Policies\Microsoft\VisualStudio\Setup'
    ni $k -force -ea ignore > $null
    sp $k KeepDownloadedPayloads 0 -type dword

    # Defender scans every file opened or written, and a build opens and writes
    # a great many: the vcpkg trees, the nightly checkout, and the mingw
    # toolchains' headers. Downloads into vcpkg/downloads are no longer scanned,
    # but vcpkg rejects any whose SHA512 differs from the one the port records.
    'Defender: excluding C:\source\repos and C:\msys64'

    add-mppreference -exclusionpath 'C:\source\repos', 'C:\msys64'

    # WSL ends the distro about 15 seconds after the last wsl.exe client exits,
    # systemd and lingering or not, and a tmux server started over ssh goes with
    # it when the ssh session closes. Never idle out the distro or the VM.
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
}

# Install one of the launchd/ templates as a system daemon, filled in for
# $user and this checkout, and (re)load it. A daemon, under /Library, so the
# job runs with nobody logged in; the template's UserName runs it as $user. Its
# file has to be root's and not writable by anyone else, or launchd refuses it.
# Unchanged and loaded already, it is left alone.
function install-launchddaemon([string]$label, [string]$user) {
    $template = join-path $PSScriptRoot "launchd/$label.plist"
    $target   = "/Library/LaunchDaemons/$label.plist"

    $xml = { param($v) [security.securityelement]::escape($v) }

    $plist = (get-content -raw $template).
        replace('@USER@', (& $xml $user)).
        replace('@HOME@', (& $xml $env:HOME)).
        replace('@REPO@', (& $xml $PSScriptRoot))

    $loaded = $false
    & sudo launchctl print "system/$label" *> $null
    if ($lastexitcode -eq 0) { $loaded = $true }

    if ($loaded -and (test-path $target) -and (get-content -raw $target) -ceq $plist) {
        "launchd: $label is installed and loaded already."
        return
    }

    $tmp = [io.path]::gettempfilename()
    [io.file]::writealltext($tmp, $plist)

    try {
        & sudo install -m 644 -o root -g wheel $tmp $target
        if ($lastexitcode -ne 0) { throw "Could not install $target." }
    }
    finally { remove-item $tmp -force -ea ignore }

    if ($loaded) { & sudo launchctl bootout "system/$label" *> $null }

    & sudo launchctl bootstrap system $target
    if ($lastexitcode -ne 0) { throw "Could not load $target." }

    "launchd: $label installed and loaded."
}

# ── jobs ─────────────────────────────────────────────────────────────
#
# Everything but the nightly and the daily; see the top of this file.
#
# On Windows, scheduled tasks, each registered by its own script. MSYS2, scoop,
# winget and Visual Studio exist only there, and the weekly reboot is there
# because Windows Update's restarts are turned off above. The weekly cleanup is
# there for the caches those leave. Elsewhere the
# builder's own job is the hourly pull of the checkouts: a systemd user timer
# on Linux, from the units in systemd/, and a launchd daemon on macOS, from the
# templates in launchd/. On Linux setup also keeps the journal on disk and
# installs system timers, from systemd/system/, that trim it and, where / is
# btrfs, balance and defragment it.

if ($iswindows) {
    foreach ($script in 'register-update-repos-task.ps1', 'register-msys2-update-task.ps1',
                        'register-update-scoop.ps1', 'register-update-winget-user.ps1',
                        'register-update-winget.ps1', 'register-update-vs.ps1', 'register-weekly-reboot.ps1',
                        'register-weekly-cleanup.ps1') {
        & (join-path $PSScriptRoot $script)
    }
}
elseif ($islinux) {
    $unit_dir = join-path $env:HOME '.config/systemd/user'

    ni -it dir $unit_dir -force -ea ignore | out-null

    # A user's units stop when the user's last session ends, unless the user
    # lingers; a builder nobody is logged in to has to.
    if ("$(loginctl show-user $env:USER -p Linger --value 2>$null)" -ne 'yes') {
        loginctl enable-linger $env:USER

        if ($lastexitcode -ne 0) {
            write-warning "could not enable lingering for $env:USER; the timers run only while $env:USER is logged in"
        }
    }

    # Install a timer from systemd/ and its service as the user's own units,
    # and enable it.
    function install-usertimer([string]$name) {
        foreach ($unit in "$name.service", "$name.timer") {
            copy-item (join-path $PSScriptRoot "systemd/$unit") $script:unit_dir -force
        }

        systemctl --user daemon-reload
        systemctl --user enable --now "$name.timer"

        if ($lastexitcode -ne 0) { throw "Could not enable $name.timer." }

        "systemd: user timer $name.timer enabled."
    }

    install-usertimer vbam-update-repos

    # The machine's own upkeep, as system units from systemd/system/: they run
    # as root, so they go in /etc/systemd/system, through sudo. A unit that is
    # there already and unchanged is left alone.
    function install-systemtimer([string]$name) {
        $changed = $false

        foreach ($unit in "$name.service", "$name.timer") {
            $source = join-path $PSScriptRoot "systemd/system/$unit"
            $target = "/etc/systemd/system/$unit"

            if ((test-path $target) -and (get-content -raw $target) -ceq (get-content -raw $source)) { continue }

            & sudo install -m 644 -o root -g root $source $target
            if ($lastexitcode -ne 0) { throw "Could not install $target." }

            $changed = $true
        }

        if ($changed) { & sudo systemctl daemon-reload }

        & sudo systemctl enable --now "$name.timer"
        if ($lastexitcode -ne 0) { throw "Could not enable $name.timer." }

        "systemd: system timer $name.timer enabled."
    }

    # The journal on disk, under /var/log/journal, rather than in /run, where
    # it is lost at every boot: Storage=auto, the default, keeps it in /run
    # unless /var/log/journal already exists. vbam-journal-vacuum keeps it to
    # 500 MB.
    $journald_conf = '/etc/systemd/journald.conf.d/90-vbam-builder.conf'
    $journald_text = "[Journal]`nStorage=persistent`n"

    if (-not (test-path $journald_conf) -or (get-content -raw $journald_conf) -cne $journald_text) {
        $tmp = [io.path]::gettempfilename()
        [io.file]::writealltext($tmp, $journald_text)

        try {
            & sudo install -d -m 755 /etc/systemd/journald.conf.d
            & sudo install -m 644 -o root -g root $tmp $journald_conf
            if ($lastexitcode -ne 0) { throw "Could not install $journald_conf." }
        }
        finally { remove-item $tmp -force -ea ignore }

        & sudo systemctl restart systemd-journald
        if ($lastexitcode -ne 0) { throw 'Could not restart systemd-journald.' }

        # Moves what is in /run so far to /var/log/journal.
        & sudo journalctl --flush

        'journald: the journal is kept on disk.'
    }
    else {
        'journald: the journal is kept on disk already.'
    }

    install-systemtimer vbam-journal-vacuum

    $btrfs_root = (get-command btrfs -ea ignore) -and "$(findmnt -no FSTYPE / 2>$null)".trim() -eq 'btrfs'

    if ($btrfs_root) {
        install-systemtimer vbam-btrfs-balance
        install-systemtimer vbam-btrfs-defrag
    }

    # These jobs ran from cron before systemd. Take those lines out, or each
    # job runs twice. As on macOS, a machine whose crontab ran the daily, the
    # Android daily, the Android nightly or the transifex pull keeps running it,
    # from a timer now: setup does not decide which machines run those, but it
    # does not take one away either. The replacement is installed first, so
    # the job is never left without one. Commented-out lines are left alone.
    $from_cron = [ordered]@{
        '/win-nightly-builder/update-repos\.(ps1|sh)\b'                 = $null
        '/win-nightly-builder/vcpkg-daily\.(ps1|sh)\b(?!.*--android)'   = 'vbam-vcpkg-daily'
        '/win-nightly-builder/vcpkg-daily\.(ps1|sh)\b.*--android'       = 'vbam-vcpkg-daily-android'
        '/win-nightly-builder/build-nightly\.(ps1|sh)\b.*--android'     = 'vbam-nightly-android'
        '/vbam-tx-updater/tx-pull\b'                                    = 'vbam-tx-pull'
        '\bjournalctl\b.*--vacuum-size'                                 = $null
    }

    if ($btrfs_root) {
        $from_cron['\bbtrfs\s+filesystem\s+(balance|defrag)\b'] = $null
    }

    $crontab = @(crontab -l 2>$null | ?{ $_ -ne $null })

    $replaced = @($crontab | ?{
        $line = $_
        $line -notmatch '^\s*#' -and @($from_cron.keys | ?{ $line -match $_ })
    })

    if ($replaced) {
        foreach ($pattern in $from_cron.keys) {
            $timer = $from_cron[$pattern]

            if ($timer -and ($replaced -match $pattern)) { install-usertimer $timer }
        }

        $backup = join-path $env:HOME "logs/crontab.bak-$(get-date -format yyyyMMdd-HHmmss)"
        ni -it dir (split-path $backup) -force -ea ignore | out-null
        $crontab | set-content $backup

        $kept = @($crontab | ?{ $_ -notin $replaced })

        if ($kept) { $kept | crontab - } else { crontab -r }

        if ($lastexitcode -ne 0) { throw 'Could not take the old jobs out of the crontab.' }

        "crontab: removed $($replaced.count) line(s) for jobs systemd runs now; the old crontab is in $backup."
    }
}
elseif ($ismacos) {
    $user = "$(id -un)"

    ni -it dir (join-path $env:HOME 'logs') -force -ea ignore | out-null

    install-launchddaemon -label org.visualboyadvance-m.update-repos -user $user

    # These jobs ran from cron, through the .sh wrappers, before launchd. Take
    # those lines out, or each job runs twice. A machine whose crontab ran the
    # daily keeps running it, as a daemon now: setup does not decide which
    # machines run the daily, but it does not take one away either.
    $crontab = @(crontab -l 2>$null | ?{ $_ -ne $null })
    $kept    = @($crontab | ?{ $_ -notmatch '/win-nightly-builder/(update-repos|vcpkg-daily)\.sh\b' })

    if ($crontab -match '/win-nightly-builder/vcpkg-daily\.sh\b') {
        install-launchddaemon -label org.visualboyadvance-m.vcpkg-daily -user $user
    }

    if ($kept.count -ne $crontab.count) {
        if ($kept) { $kept | crontab - } else { crontab -r }

        if ($lastexitcode -ne 0) { throw 'Could not take the old jobs out of the crontab.' }

        "crontab: removed $($crontab.count - $kept.count) line(s) for jobs launchd runs now."
    }

    # Some Macs ran the same jobs, and the nightly, as LaunchAgents in the
    # user's ~/Library/LaunchAgents, under labels of their own. An agent runs
    # only while its user is logged in. Each one found is replaced by its
    # daemon, the same way as the crontab lines above: the daily and the
    # nightly only where an agent ran them. The daemon goes in first, so the
    # job is never left without one.
    $agents = @{
        '/win-nightly-builder/update-repos\.sh\b' = 'org.visualboyadvance-m.update-repos'
        '/win-nightly-builder/vcpkg-daily\.sh\b'  = 'org.visualboyadvance-m.vcpkg-daily'
        '/mac-nightly-builder/builder\b'          = 'org.visualboyadvance-m.nightly-mac'
    }

    $uid = "$(id -u)"

    foreach ($file in @(get-childitem (join-path $env:HOME 'Library/LaunchAgents') -filter *.plist -ea ignore)) {
        $agent = (plutil -convert json -o - $file.fullname 2>$null) | convertfrom-json -ea ignore

        if (-not $agent -or $agent.Label -like 'org.visualboyadvance-m.*') { continue }

        $command = @($agent.ProgramArguments) + @($agent.Program) -join ' '
        $daemon  = $agents.keys | ?{ $command -match $_ } | %{ $agents[$_] } | select -first 1

        if (-not $daemon) { continue }

        install-launchddaemon -label $daemon -user $user

        launchctl bootout "gui/$uid/$($agent.Label)" *> $null
        remove-item $file.fullname -force

        "LaunchAgent: replaced '$($agent.Label)' with $daemon."
    }

    # Every other daemon installed from a template here, the daily and the
    # nightly included, is brought up to date with its template, so a fix to one
    # reaches the machines already running it. Which of them a machine runs is
    # still decided by hand: one not installed is left out.
    foreach ($template in @(get-childitem (join-path $PSScriptRoot 'launchd') -filter *.plist)) {
        if (test-path "/Library/LaunchDaemons/$($template.name)") {
            install-launchddaemon -label $template.basename -user $user
        }
    }
}

if ($iswindows) { 'DONE! Reboot to apply the page file.' } else { 'DONE!' }
