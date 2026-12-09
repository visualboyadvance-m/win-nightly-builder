# Restart the builder for Windows Update, at a time we choose.
#
# NoAutoRebootWithLoggedOnUsers keeps Windows from restarting on its own while
# the autologon user is logged on, which is always. Before it was set, Windows
# restarted whenever an update was ready and took whatever was running with it:
# on 2026-11-23 that was the vcpkg daily, ten hours in. It takes effect only
# with scheduled installs, AUOptions 4, which setup.ps1 sets beside it: alone it
# was ignored, and Windows restarted on 2026-12-08. Updates still install,
# but what they replace is not in use until a restart, so this does the restart
# instead -- once a week, and only when nothing is building.
#
# Restarts only when Windows says one is pending. A restart with nothing to
# apply buys nothing and costs the WSL/tmux sessions.
#
# The daily can run past this task's start, so wait for the builds to finish,
# up to the deadline. Past it the noon tasks and the 13:00 daily are due, and
# the restart waits a week rather than take one of them down.

param(
    [timespan]$poll = '00:10:00',
    [datetime]$deadline = (get-date).date.addhours(12).addminutes(30),
    # Report what would happen, restart nothing.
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

$pending = @(test-rebootpending)

if (-not $pending) {
    'No restart pending, nothing to do.'
    return
}

"Restart pending: $($pending -join ', ')"

while ($busy = @(get-busy)) {
    if ((get-date) -ge $deadline) {
        "Still busy at the $($deadline.tostring('HH:mm')) deadline, not restarting this week:"
        $busy | % { "  $_" }
        return
    }

    "Waiting for:"
    $busy | % { "  $_" }

    if ($whatif) { return }

    sleep -seconds $poll.totalseconds
}

if ($whatif) {
    'Idle, would restart now.'
    return
}

'Idle, restarting.'

restart-computer -force
