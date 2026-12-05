# Build one overlay port on one triplet, against what that triplet already has
# installed, and exit 0 if it built. A wrapper around test-overlayport in
# vbam-builder.psm1, which says how.
#
# This is the command the port fixer is told to run after each change it makes
# to a master overlay port, and it works by hand just as well:
#
#     ./test-overlay-port.ps1 -port wxwidgets
#     ./test-overlay-port.ps1 -port wxwidgets -overlay C:/source/repos/.tmp/mp-wxwidgets/overlay
#
# -overlay is the overlay to take the port from, the configured one by default;
# -triplet the triplet, builder.yml's primary-triplet by default; -spec what to
# build, with features, by default whatever the triplet's port list asks for.
#
# The vcpkg and overlay checkouts are left as they are, unless -update is given:
# the daily that starts the fixer has just pulled them, and a pull in the
# middle of a fix would move the ports it is fixing against.

param(
    [parameter(mandatory)][string]$port,
    [string]$overlay,
    [string]$triplet,
    [string]$spec,
    [switch]$update
)

import-module -force "$psscriptroot/vbam-builder.psm1"

set-buildtemp

$erroractionpreference = 'stop'
$progresspreference    = 'silentlycontinue'

if (-not $overlay) {
    $overlay = $(if ($env:VCPKG_OVERLAY_PORTS) { $env:VCPKG_OVERLAY_PORTS } else { get-overlayports })
}

if (-not (test-path (join-path $overlay "$port/portfile.cmake"))) {
    write-error "there is no port $port in $overlay"
}

$params = @{ port = $port; overlay = (resolve-path $overlay).path; noupdate = (-not $update) }

if ($triplet) { $params.triplet = $triplet }
if ($spec)    { $params.spec    = $spec }

$result = test-overlayport @params

if ($result.Success) { exit 0 }

"FAILED: see $($result.Log) and $($result.BuildTrees)"

exit 1
