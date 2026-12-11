# Install Windows updates and restart the builder for them, at a time we choose.
#
# Windows itself only downloads updates here: setup.ps1 sets Automatic Updates
# to AUOptions 3, download and notify. Left to install them, it restarts for
# them whenever it likes and takes whatever is running with it -- the vcpkg
# daily, ten hours in, on 2026-11-23. NoAutoRebootWithLoggedOnUsers was meant
# to stop that and did not: alone, Windows restarted on 2026-12-08; with the
# scheduled installs (AUOptions 4) it is documented to need, Windows installed
# KB5143579 at the 03:00 install time on 2026-12-11 and restarted at 03:18,
# the autologon user logged on throughout. A restart is only ever the
# consequence of an install, so this does both -- once a week, and only when
# nothing is building.
#
# Does nothing when there is nothing to install and no restart pending. A
# restart with nothing to apply buys nothing and costs the WSL/tmux sessions.
#
# The daily can run past this task's start, so wait for the builds to finish,
# up to the deadline. Past it the noon tasks and the 13:00 daily are due, and
# the updates wait a week rather than take one of them down.

param(
    [timespan]$poll = '00:10:00',
    [datetime]$deadline = (get-date).date.addhours(12).addminutes(30),
    # Report what would happen, install and restart nothing.
    [switch]$whatif
)

$erroractionpreference = 'stop'

date

function test-rebootpending {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
    )
    foreach ($key in $keys) { if (test-path $key) { $key } }
}

# What would be killed by a restart now: any builder task running except this
# one, and any build a person started by hand.
function get-busy {
    get-scheduledtask -taskpath '\' |
        ? { $_.taskname -match '^(VBAM|MSYS2) ' -and $_.taskname -ne 'VBAM Weekly Reboot' -and $_.state -eq 'Running' } |
        % { "task: $($_.taskname)" }

    get-process -name vcpkg, ninja, msbuild, cmake -ea ignore |
        % { "process: $($_.name) ($($_.id))" }
}

# The updates Windows has found and not installed: software only, so no
# driver arrives unasked, and none a person has hidden.
function get-pendingupdates($session) {
    $searcher = $session.createupdatesearcher()
    @($searcher.search("IsInstalled=0 and IsHidden=0 and Type='Software'").updates)
}

$session = new-object -comobject Microsoft.Update.Session
$updates = @(get-pendingupdates $session)
$pending = @(test-rebootpending)

if (-not $updates -and -not $pending) {
    'No updates to install and no restart pending, nothing to do.'
    return
}

$updates | % { "To install: $($_.title)" }
if ($pending) { "Restart pending: $($pending -join ', ')" }

while ($busy = @(get-busy)) {
    if ((get-date) -ge $deadline) {
        "Still busy at the $($deadline.tostring('HH:mm')) deadline, leaving it for next week:"
        $busy | % { "  $_" }
        return
    }

    "Waiting for:"
    $busy | % { "  $_" }

    if ($whatif) { return }

    sleep -seconds $poll.totalseconds
}

if ($whatif) {
    'Idle, would install the updates and restart now.'
    return
}

if ($updates) {
    $collection = new-object -comobject Microsoft.Update.UpdateColl

    foreach ($update in $updates) {
        if (-not $update.eulaaccepted) { $update.accepteula() }
        $collection.add($update) > $null
    }

    'Downloading.'
    $downloader = $session.createupdatedownloader()
    $downloader.updates = $collection
    $downloader.download() > $null

    'Installing.'
    $installer = $session.createupdateinstaller()
    $installer.updates = $collection
    $result = $installer.install()

    # OperationResultCode: 2 succeeded, 3 with errors, 4 failed, 5 aborted.
    for ($i = 0; $i -lt $collection.count; $i++) {
        "  $($collection.item($i).title): $($result.getupdateresult($i).resultcode)"
    }

    if ($result.rebootrequired) { $pending += 'the installer' }
}

$pending += @(test-rebootpending)

if (-not $pending) {
    'Installed, no restart needed.'
    return
}

'Restarting.'

restart-computer -force
