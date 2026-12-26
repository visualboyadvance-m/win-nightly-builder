import-module -force "$psscriptroot/vbam-builder.psm1"

$erroractionpreference = 'stop'

$taskname = 'VBAM Weekly Cleanup'
$runat    = '05:00'
$day      = 'Sunday'

# Ahead of the weekly reboot at 07:00, which waits for this to finish, so that
# DISM's component cleanup is not running when the updates are installed. The
# nightly is usually done by 05:00; a tree it is still building in is skipped.
$trigger = new-scheduledtasktrigger -at $runat -weekly -daysofweek $day

if (-not (test-path "$(get-root)/logs")) { ni -it dir "$(get-root)/logs" > $null }

$action  = get-taskaction -noprofile -script weekly-cleanup.ps1 -log weekly-cleanup.log

# Elevated for DISM, Windows' TEMP and the Visual Studio cache; as the user, for
# scoop and the user's TEMP.
$principal = new-scheduledtaskprincipal `
    -userid $env:USERNAME `
    -logontype s4u `
    -runlevel highest

$settings = new-scheduledtasksettingsset -executiontimelimit '04:00:00'

register-scheduledtask -force `
    -taskname $taskname `
    -trigger $trigger -action $action `
    -principal $principal `
    -settings $settings `
    -ea stop | out-null

"Task '$taskname' successfully registered to run weekly on $day at $runat."
