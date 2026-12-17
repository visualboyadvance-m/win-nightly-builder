# Upgrades the user's portable winget packages, which winget refuses to do from
# an elevated process. update-winget.ps1 upgrades everything else, and starts
# the task that runs this when it is done.

date

'UPDATING winget portable packages'

$admin = ([security.principal.windowsprincipal][security.principal.windowsidentity]::getcurrent()).isinrole(
    [security.principal.windowsbuiltinrole]::administrator)

if ($admin) { throw 'This is running elevated, where winget refuses to upgrade portable packages.' }

# Only the portable ones, rather than --all: anything the elevated task could
# not upgrade would be tried again here, and stop to ask for elevation.
#
# winget records what it installed, and how, in the uninstall entry it makes.
$packages = @(gci HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall -ea ignore | %{ gp $_.pspath } |
    ?{ $_.WinGetInstallerType -eq 'portable' -and $_.WinGetPackageIdentifier } |
    %{ $_.WinGetPackageIdentifier } | sort-object -unique)

# APPINSTALLER_CLI_ERROR_UPDATE_NOT_APPLICABLE, which is what winget exits with
# for a package that is already current.
$up_to_date = 0x8a15002b

$failed = @()

foreach ($package in $packages) {
    "${package}:"

    winget upgrade --id $package --exact --source winget --disable-interactivity `
        --accept-source-agreements --accept-package-agreements

    if ($lastexitcode -notin 0, $up_to_date) { $failed += $package }
}

if ($failed) {
    write-error "Failed to upgrade: $($failed -join ', ')"
    exit 1
}

'DONE!'
