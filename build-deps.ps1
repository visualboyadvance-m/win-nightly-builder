import-module -force $psscriptroot/vbam-builder.psm1

# Temporary files under the tree Defender excludes; see set-buildtemp.
set-buildtemp

$erroractionpreference = 'stop'
$progresspreference    = 'silentlycontinue'

$build_triplets = resolve-triplets @args

$repo_path = join-path (get-reposroot) visualboyadvance-m

update-checkout $repo_path -submodules `
    -origin git@github.com:visualboyadvance-m/visualboyadvance-m

$host_tools_done = @{}

foreach ($triplet in $build_triplets) {
    foreach ($tk in $triplet.toolkits) {
        enter-buildenv $triplet $tk

        # Once per toolkit, ahead of the installs below, for the reason
        # update-hosttools gives: the `--recurse` on the install is what lets
        # a stale host tool take every triplet's copy of its dependents with
        # it, under this pass's single environment.
        if (-not $host_tools_done["$tk"]) {
            $host_tools_done["$tk"] = $true

            # -WholeRun only when no triplet was named: see update-hosttools.
            update-hosttools $build_triplets (get-hosttriplet) $tk `
                -WholeRun:(test-wholerun @($build_triplets | %{ "$_" }))

            # Then everything else that is out of date, for the reason
            # vcpkg-daily.ps1 does it: each package and what is built on it
            # comes back once, from its own triplet's pass below, rather than
            # once there and again when an upgrade on another triplet reaches
            # it. Only what these triplets rebuild is removed.
            remove-stalepackages @($build_triplets | %{ "$_" }) $tk

            # update-hosttools leaves the environment on the host triplet.
            enter-buildenv $triplet $tk
        }

        # An Android triplet takes the cross list; GTK and the X11/Wayland
        # Vulkan loader the host list carries do not build for it.
        $ports = get-depports $triplet

        invoke-vcpkg --triplet $triplet install --no-binarycaching --recurse --keep-going $ports --allow-unsupported

        # Whatever is still out of date for this triplet -- what the removal
        # above had to leave because it reaches a triplet this run does not
        # build -- before the emulator is built against it. This was a sweep
        # after every triplet had been built, which built each one against the
        # stale copies and only then replaced them.
        #
        # Every package installed for the triplet named, with this triplet's
        # environment set: an upgrade with no port named ignores --triplet and
        # plans a rebuild of every triplet in the tree under this one
        # environment, which is how the mingw ports once came out compiled
        # with MSVC and died on kernel32.lib. Feature rows --
        # "bzip2[tool]:x86-mingw-static" -- carry no version, so the digit in
        # the pattern leaves them out and this stays port names.
        $installed = @(vcpkg-list | ?{ $_ -match (":$triplet" + '\s+\d') } |
                       %{ $_ -replace ':.*','' } | ?{ $_ } | select-object -unique)

        if ($installed) {
            invoke-vcpkg --triplet $triplet upgrade --no-binarycaching --no-dry-run --allow-unsupported @installed
        }

        $build_dir = join-path $repo_path build-$triplet

        ni -it dir $build_dir   -ea ignore | out-null
        ri -r -fo  $build_dir/* -ea ignore

        pushd $build_dir

        cmake .. -DCMAKE_BUILD_TYPE=Release -DVCPKG_TARGET_TRIPLET="$triplet" -DUPSTREAM_RELEASE=TRUE -G Ninja
        ninja

        popd
    }
}

exit-buildenv

'Finished building and upgrading all dependencies and testing the build for all triplets, please check the log for any issues.'
