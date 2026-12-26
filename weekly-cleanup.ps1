# Clear out what the builder's tools leave behind on Windows, once a week.
#
# - vcpkg's buildtrees and packages, for any tree no run is building in. The
#   daily clears its own trees when it is done (see clear-vcpkgscratch); this
#   catches what the nightly, test-overlay-port and manual runs leave.
# - scoop's old app versions and its download cache. scoop update keeps both.
# - MSYS2's pacman package cache. pacman -Syu keeps every package it downloads.
# - Visual Studio's download cache, which setup.ps1 also tells the installer
#   not to keep (KeepDownloadedPayloads). A repair or a new workload downloads
#   what it needs again.
# - Files in TEMP older than -days, in the user's TEMP, Windows' and the
#   builder's own under the source tree (see set-buildtemp).
# - The Delivery Optimization cache.
# - Superseded Windows components, through DISM's StartComponentCleanup. Without
#   /ResetBase, so installed updates can still be uninstalled.
#
# Each step goes ahead whatever happened to the one before it, and says how
# much it freed.

param(
    # How old a file in TEMP has to be to go.
    [int]$days = 7
)

import-module -force "$psscriptroot/vbam-builder.psm1"

$erroractionpreference = 'continue'
$progresspreference    = 'silentlycontinue'

date
show-freespace (get-reposroot)

$drive = (get-reposroot)

function invoke-step([string]$name, [scriptblock]$step) {
    "== $name"

    $before = get-freespace $script:drive

    try   { & $step }
    catch { write-warning "${name}: $($_.exception.message)" }

    $after = get-freespace $script:drive

    if ($null -ne $before -and $null -ne $after) {
        "   $([math]::Max(0, [math]::Round($after - $before, 1))) GB freed"
    }
}

invoke-step 'vcpkg buildtrees and packages' {
    foreach ($tree in @(get-vcpkgtrees)) {
        if (-not (test-path $tree)) { continue }

        $lock = lock-git $tree -timeout_seconds 0 -kind 'inuse'

        if (-not $lock) {
            "   skipping ${tree}: a run is building in it"
            continue
        }

        try   { "   ${tree}: $(clear-vcpkgscratch $tree) GB" }
        finally { unlock-git $lock }
    }
}

invoke-step 'scoop: old versions and download cache' {
    if (-not (get-command scoop -ea ignore)) { '   no scoop'; return }

    scoop cleanup * --cache 2>&1 | %{ "   $_" }
    scoop cache rm * 2>&1 | %{ "   $_" }
}

invoke-step 'MSYS2: pacman package cache' {
    $bash = "$env:SystemDrive/msys64/usr/bin/bash.exe"

    if (-not (test-path $bash)) { '   no MSYS2'; return }

    & $bash -lc 'pacman -Scc --noconfirm' 2>&1 | %{ "   $_" }
}

invoke-step 'Visual Studio download cache' {
    $cache = "$env:ProgramData/Microsoft/VisualStudio/Packages"

    if (-not (test-path $cache)) { '   no cache'; return }

    # The installer reads and writes the cache while it runs: the nightly
    # update at 08:00, or someone modifying the installation.
    $installer = get-process setup, vs_installer, vs_installershell, vs_installerservice, vs_community `
                     -ea ignore

    if ($installer) { '   skipping: the Visual Studio installer is running'; return }

    # The directories starting with _ are the installer's own: _Instances is
    # what vswhere, and so every build, finds Visual Studio through.
    gci $cache -directory -force | ?{ $_.Name -notlike '_*' } | %{
        cmd /c "rd /s /q `"\\?\$($_.FullName)`"" 2>&1 | out-null
    }
}

invoke-step "TEMP: files older than $days days" {
    $cutoff = (get-date).AddDays(-$days)

    foreach ($dir in @(get-lockdir), "$env:SystemRoot\Temp", (join-path (get-reposroot) '.tmp')) {
        if (-not (test-path $dir)) { continue }

        # The run locks are left alone whatever their age: deleting one in use
        # fails anyway, and they are empty.
        gci $dir -recurse -file -force -ea ignore |
            ?{ $_.LastWriteTime -lt $cutoff -and $_.Name -notlike 'vbam-*.lock' } |
            remove-item -force -ea ignore

        # Then the directories that left empty, deepest first.
        gci $dir -recurse -directory -force -ea ignore |
            sort-object { $_.FullName.Length } -descending |
            ?{ $_.LastWriteTime -lt $cutoff -and -not (gci $_.FullName -force -ea ignore | select-object -first 1) } |
            remove-item -force -ea ignore
    }
}

invoke-step 'Delivery Optimization cache' {
    if (get-command delete-deliveryoptimizationcache -ea ignore) {
        delete-deliveryoptimizationcache -force
    }
}

invoke-step 'Windows component store' {
    dism.exe /online /cleanup-image /startcomponentcleanup /norestart 2>&1 |
        ?{ $_ -match '\S' -and $_ -notmatch '^\s*\[[ =]*\d' } | %{ "   $_" }
}

show-freespace (get-reposroot)
