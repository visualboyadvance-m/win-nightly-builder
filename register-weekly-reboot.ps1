import-module -force "$psscriptroot/vbam-builder.psm1"

$erroractionpreference = 'stop'

$taskname = 'VBAM Weekly Reboot'
$runat    = '07:00'
$day      = 'Sunday'

# 07:00 is the quiet end of the day: the nightly is long done and the 08:00
# upgrades have not started. A daily that runs past it is waited for; see
# weekly-reboot.ps1.
$trigger = new-scheduledtasktrigger -at $runat -weekly -daysofweek $day

if (-not (test-path "$(get-root)/logs")) { ni -it dir "$(get-root)/logs" > $null }

$action  = get-taskaction -noprofile -script weekly-reboot.ps1 -log weekly-reboot.log

$principal = new-scheduledtaskprincipal `
    -userid $env:USERNAME `
    -logontype s4u `
    -runlevel highest

# Left to the default three-day limit, a wait for a stuck build would hold the
# task, and IgnoreNew would skip next week's run. The script gives up at 12:30
# on its own; this is the backstop.
$settings = new-scheduledtasksettingsset -executiontimelimit '06:00:00'

register-scheduledtask -force `
    -taskname $taskname `
    -trigger $trigger -action $action `
    -principal $principal `
    -settings $settings `
    -ea stop | out-null

"Task '$taskname' successfully registered to run weekly on $day at $runat."
