# Upgrades the system's winget packages, from an elevated task.
#
# winget refuses to upgrade the user's portable packages, such as ccache and
# ninja, from an elevated process: it says the operation "is not permitted from
# an administrator context" (0x8a15007d) and goes on to the next package. That
# is expected in the log. update-winget-user.ps1 upgrades them, in a task of its
# own that is not elevated and that this one starts when it is done.

date

'UPDATING winget'

winget upgrade --all

$user_task = 'VBAM winget User Nightly Upgrade'

if (get-scheduledtask $user_task -ea ignore) {
    "Starting the task '$user_task' for the portable packages."

    start-scheduledtask $user_task -ea stop
}
else {
    write-error "The task '$user_task' is not registered, so the portable packages were not upgraded. Run register-update-winget-user.ps1."
    exit 1
}

'DONE!'
