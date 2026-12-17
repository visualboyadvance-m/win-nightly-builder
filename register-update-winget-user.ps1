import-module -force "$psscriptroot/vbam-builder.psm1"

$erroractionpreference = 'stop'

$taskname = 'VBAM winget User Nightly Upgrade'

if (-not (test-path "$(get-root)/logs")) { ni -it dir "$(get-root)/logs" > $null }

$action  = get-taskaction -script update-winget-user.ps1 -log update-winget-user.log

# Not elevated: winget refuses to upgrade portable packages from an elevated
# process.
$principal = new-scheduledtaskprincipal `
    -userid $env:USERNAME `
    -logontype interactive `
    -runlevel limited

# No trigger: update-winget.ps1 starts this when it is done.
register-scheduledtask -force `
    -taskname $taskname `
    -action $action `
    -principal $principal `
    -ea stop | out-null

"Task '$taskname' successfully registered to run after the system winget upgrade."
