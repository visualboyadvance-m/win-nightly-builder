import-module -force "$psscriptroot/vbam-builder.psm1"

# Temporary files under the tree Defender excludes; see set-buildtemp.
set-buildtemp

$erroractionpreference = 'stop'
$progresspreference    = 'silentlycontinue'

# Only Windows PowerShell's own module directories, when this is Windows
# PowerShell.
#
# Started from a pwsh 7 prompt -- `powershell ./vcpkg-daily.ps1` -- the
# process inherits pwsh's PSModulePath, which lists PowerShell 7's module
# directories ahead of Windows PowerShell's. This session gets by on modules
# already loaded, but each packing thread job autoloads what it calls, finds
# PowerShell 7's Microsoft.PowerShell.Utility first, cannot load it, and stops
# on "The term 'new-temporaryfile' is not recognized": a run on 2026-12-01
# built all twelve wxwidgets packages and published none of them. The
# scheduled tasks never see this; Task Scheduler gives them the machine's path.
if ($PSVersionTable.PSEdition -ne 'Core') {
    $env:PSModulePath = @($env:PSModulePath -split ';' | ?{
        $_ -and $_ -notmatch '\\PowerShell\\(\d[^\\]*\\)?Modules\\?$' -and
                $_ -notmatch '\\microsoft\.powershell_[^\\]+\\Modules\\?$'
    }) -join ';'
}

# start-threadjob is built into PowerShell 7 but is a gallery module for Windows
# PowerShell, which is what the scheduled tasks run. Say so here rather than
# after a night of building, which is where the first packing job would find out.
if (-not (get-command start-threadjob -ea ignore)) {
    # The gallery ships it under both names depending on the version.
    import-module microsoft.powershell.threadjob -ea ignore
    import-module threadjob -ea ignore

    if (-not (get-command start-threadjob -ea ignore)) {
        write-error "start-threadjob is not available: install-module threadjob -scope allusers"
    }
}

# One staging tree per run, under a shared root.
#
# It was a single directory, cleared at the start of every run -- which makes
# starting a run the act of deleting whatever another one has packed and not
# yet put. The 09-21 nightly did that to a manual run: it began at 21:00:31,
# found everything already built, cleared the tree, and the run that had packed
# into it failed on the first directory it reached that was no longer there,
# seven triplets having gone up already and the rest never going up at all.
# Git operations are locked for parallel runs; this is the other thing two runs
# share.
$stage_root = "$env:TEMP/vbam-daily-packages"
$stage_dir  = "$stage_root/$PID"

# $script:packages and $script:skip_packages wherever a function reads these,
# the same rule vbam-builder.psm1's header sets out and for the sharper reason:
# add-packunit takes a $packages of its own, and a function reads an
# unqualified name out of the scope of whichever function called it. Read
# these unqualified and the filters are one call away from being a pack unit's
# package list rather than what the run was asked to build.
$packages          = $null
$skip_packages     = @()
$disable_wx_update = $false
$filtered_args     = @()
for ($i = 0; $i -lt $args.count; $i++) {
    if     ($args[$i] -match '^--?packages?=(.+)')          { $packages      = @($matches[1] -split '[,\s]+' | ?{ $_ }) }
    elseif ($args[$i] -match '^--?packages?$')              {
        $packages = @()
        while ($i+1 -lt $args.count -and $args[$i+1] -notmatch '^-') { $packages += $args[++$i] -split '[,\s]+' | ?{ $_ } }
    }
    elseif ($args[$i] -match '^--?skip[-_]?packages?=(.+)')    { $skip_packages = @($matches[1] -split '[,\s]+' | ?{ $_ }) }
    elseif ($args[$i] -match '^--?skip[-_]?packages?$')        {
        $skip_packages = @()
        while ($i+1 -lt $args.count -and $args[$i+1] -notmatch '^-') { $skip_packages += $args[++$i] -split '[,\s]+' | ?{ $_ } }
    }
    elseif ($args[$i] -match '^--?disable[-_]?wx[-_]?update$') { $disable_wx_update = $true }
    else   { $filtered_args += $args[$i] }
}

$force_build = if ($filtered_args[0] -match '^--?f') { $true} else { $false }

$build_triplets = resolve-triplets @filtered_args

# --packages is checked further down, against the dependency graph rather
# than the lists: see $package_closure.
if ($skip_packages) {
    $unknown = $skip_packages | ?{ $_ -notin (get-allportnames) }
    if ($unknown) { write-error "Unknown skip package(s): $($unknown -join ', ')" -ea stop }
}

# Which ports a triplet wants is a property of the triplet, not of the host:
# an Android triplet takes the cross list, everything else the host's own, plus
# the build tooling in $HOST_DEP_PORTS for a triplet that can host a build --
# glslang's compilers run on the builder, so only the host triplets get a copy.
# The --packages/--skip-packages filters then apply to whichever list that is.
function get-selectedports([alias('t')][string]$triplet) {
    @(@(get-depports $triplet) + @(get-hostdepports $triplet) | ?{ test-portwanted $_ })
}

# Whether the --packages and --skip-packages filters keep a list entry.
# --packages keeps the entries in $package_closure: the packages it names and
# everything depending on them, worked out below.
function test-portwanted([string]$spec) {
    $name = $spec -replace '\[[^\]]+\]',''

    if ($null -ne $script:package_closure -and $name -notin $script:package_closure) { return $false }
    if ($script:skip_packages -and $name -in $script:skip_packages) { return $false }

    $true
}

# The host halves of the Android cross builds, for a triplet that can host one.
# The targets themselves are built on Linux and macOS under --android and take
# their host tools from the machine doing the building; this is that same set of
# packages, built and published for every host this platform defines, so an
# Android build hosted on any of them -- x64-windows, arm64-windows and
# x86-windows on Windows, whichever of them this builder itself runs on -- can
# fetch its Qt tools instead of compiling them. No desktop build asks for any of
# it, which is why a default run has to name them.
function get-androidhostports([alias('t')][string]$triplet, [switch]$All) {
    if ("$triplet" -notin (get-buildhosts)) { return @() }

    $ports = @(get-hostports (get-androidtriplets) $triplet)

    # A port the triplet's own list already names keeps that list's spec: its
    # features are the ones the emulator's CMakeLists asks for, and naming one
    # port twice with two feature sets only has vcpkg rebuild it back and forth.
    $own   = @(@(get-depports $triplet) + @(get-hostdepports $triplet)) -replace '\[[^\]]+\]',''
    $ports = $ports | ?{ ($_ -replace '\[[^\]]+\]','') -notin $own }

    # The same filters the triplet's own list gets: these are part of what a
    # host triplet builds, so --packages/--skip-packages select within them too.
    # -All skips them, for the graph the --packages check is made against.
    if (-not $All) { $ports = $ports | ?{ test-portwanted $_ } }

    @($ports)
}

# Of the Android host halves just added to a triplet, the ones to keep out of
# the by-name upgrades.
#
# vcpkg upgrade rebuilds the port it is given and every installed package that
# depends on it, across triplets, and that cuts two ways here.
#
# The build tooling -- vcpkg-cmake and the other script ports, pkgconf,
# ffmpeg-bin2c -- is declared as a host dependency by every port there is, so
# upgrading one of those by name for a host triplet rebuilds that entire tree,
# ports no list names any more included. A leftover sdl2 on the macOS builder,
# from a faudio that has since moved to SDL3, was rebuilt and republished every
# night that way.
#
# The rest of them -- the host Qt and what it is built against -- have the
# installed Android targets downstream: qtbase:arm64-android needs
# qtbase:x64-linux so that moc and androiddeployqt can run, so upgrading the
# host copy rebuilds every Android package that was cross-built against it, in
# a run that never asked for Android. Where those packages are installed, leave
# that to the --android run: it rebuilds them anyway, and it upgrades these same
# halves itself through the cross pass below. Where none is installed -- every
# Windows builder, the Android triplets being built only on Linux and macOS --
# there is nothing downstream to drag in and only the tooling is held back.
#
# Held back from the upgrades only. They are installed and packaged either way,
# which is what a host that has never built them needs.
function get-heldbackports([alias('t')][string]$triplet, [string[]]$added) {
    if (-not $added) { return @() }

    if (@(vcpkg-list | ?{ $_ -match ':[^\s]+-android(\s|$)' })) { return $added }

    @(@(get-hostports (get-androidtriplets) $triplet -Tools) -replace '\[[^\]]+\]','' | ?{ $_ -in $added })
}

# --packages takes any port the run's dependency graph holds, named by a list
# or not -- openssl, pcre2, x265 -- and selects it with everything that depends
# on it.
#
# It used to take only the names on the lists and select only those. That
# missed both ways: a port arriving under another (openssl under curl) could
# not be asked for at all, and a named one was rebuilt without what is built
# on it -- `--packages openssl` would have left curl and wxwidgets linking the
# copy it replaced, unpublished as rebuilt. vcpkg upgrade does rebuild
# dependents, but a dependent that is not selected is not packaged, and since
# the removal of stale packages up front only works within what the run
# rebuilds, a run that rebuilds dependents has to select them.
#
# The graph is vcpkg's own, from depend-info over each triplet's whole list,
# with triplets folded into port names: a dependency of the host copy is a
# dependency of the port. The selection is then every list entry the closure
# holds; a port no list names is not added to any list, the entries depending
# on it bring it in with install --recurse, and each pass upgrades it by name
# before building on it.
$package_closure = $null

if ($packages) {
    $graph = @{}

    foreach ($t in $build_triplets) {
        enter-buildenv $t @($t.toolkits)[0]

        $specs = @(get-depports $t) + @(get-hostdepports $t) + @(get-androidhostports $t -All)

        $lines = @(invoke-vcpkg depend-info @specs --triplet $t --host-triplet (get-hosttriplet) `
                       --format=list 2>&1 | %{ "$_" })

        if ($lastexitcode -ne 0) {
            write-error ("could not read the dependency graph for ${t}: " +
                         (($lines | select-object -last 5) -join "`n")) -ea stop
        }

        $graph = get-dependgraph $lines $graph
    }

    exit-buildenv

    $unknown = @($packages | ?{ -not $graph.contains($_) })
    if ($unknown) {
        write-error ("Unknown package(s): $($unknown -join ', '): not in the dependency graph of " +
                     "$(@($build_triplets) -join ', ')") -ea stop
    }

    $package_closure = @(get-dependents $graph $packages)

    "INFO: --packages $($packages -join ',') selects these with their dependents: $($package_closure -join ', ')"
}

$selected_port_names = @($build_triplets | %{ get-selectedports $_ }) -replace '\[[^\]]+\]','' | select-object -unique

# Whether this run is going to rebuild everything, which decides whether the
# shared host tooling may be refreshed. Refreshing one of those removes every
# installed package that depends on it across every triplet, and only a run
# building the lot puts them back; a run narrowed to a package or a triplet
# would leave the rest deleted.
$whole_run = test-wholerun @($build_triplets | %{ "$_" }) $packages $skip_packages


"INFO: vcpkg packages upgrade started on $(date)."
show-freespace (get-reposroot)

# set-content ends lines the way the platform does, so a Windows builder
# rewriting a port file turns every line of it CRLF: the whole file reads as
# changed, and the overlay ends up carrying both endings depending on which
# builder got to the update first. Write LF whatever the platform, which is
# what the overlay's files are.
function set-contentlf([string]$path, [string[]]$lines) {
    [io.file]::WriteAllText((convert-path $path), (($lines -join "`n") + "`n"))
}

# Replace the value in a `set(NAME value)` line, leaving the spacing that lines
# the values up alone. By name, so the order the pins sit in does not matter and
# nothing here has to count lines in the portfile.
function set-cmakevar([string[]]$lines, [string]$name, [string]$value) {
    @($lines | %{
        $_ -replace ('^(\s*set\(' + [regex]::escape($name) + '\s+)\S+(\).*)$'),
                    ('${1}' + $value + '${2}')
    })
}

# The commit a wxWidgets commit records for one of its submodules.
#
# The submodule is a gitlink, so the source archive has an empty directory
# where it should be and the commit lives only in the tree. ls-remote cannot
# read a tree, so this asks the API, which answers for a public repository
# without a token.
function get-wxsubmodulesha([string]$wx_sha, [string]$path) {
    $url = "https://api.github.com/repos/wxWidgets/wxWidgets/contents/$path" + "?ref=$wx_sha"

    try {
        $info = (iwr -usebasicparsing $url).content | convertfrom-json
    }
    catch {
        write-warning "could not read $path at ${wx_sha}: $($_.exception.message)"
        return $null
    }

    if ($info.type -ne 'submodule' -or $info.sha -notmatch '^[0-9a-f]{40}$') {
        write-warning "$path at $wx_sha is not a submodule pointer"
        return $null
    }

    $info.sha
}

# --disable-wx-update builds the wxwidgets port exactly as the overlay has
# it, instead of first moving its pins to today's upstream master. Wanted
# when the overlay is carrying a change being tested, or pinned to a commit
# on purpose: the update below rewrites WX_REF and the two submodule pins
# and commits the result, so an ordinary run would quietly replace what is
# being built and push that.
if ($disable_wx_update -and 'wxwidgets' -in $selected_port_names) {
    "INFO: --disable-wx-update given, leaving the wxwidgets port at its current pins."
}

if (-not $disable_wx_update -and 'wxwidgets' -in $selected_port_names) {
    # Which commit master is at, rather than what master.tar.gz happens to
    # contain.
    #
    # The archive of a branch is regenerated for whatever that branch points
    # at when it is asked for, so a SHA512 taken here was only true until the
    # next commit landed upstream -- and the port is not built until hours
    # later. On 2026-09-28 master moved in between and every triplet failed on
    # "download had an unexpected hash" before a single file was compiled. The
    # archive of a commit is the same bytes every time, so pinning the port to
    # one makes the pair it records stay true.
    #
    # lexilla and scintilla are pinned with it, to the commits wxWidgets itself
    # records for them, so a pin left a few days behind master is still a set
    # that goes together -- rather than an old wxWidgets built against whatever
    # those two branches reached today, which is a combination nobody has built.
    #
    # ls-remote rather than the API for master: no token, no rate limit, and
    # git is already here. --heads keeps a tag of the same name out of it.
    $wx_sha = @(invoke-git ls-remote --heads https://github.com/wxWidgets/wxWidgets.git master |
                %{ ($_ -split '\s+')[0] } | ?{ $_ -match '^[0-9a-f]{40}$' })

    if ($lastexitcode -ne 0 -or -not $wx_sha) {
        write-error "could not resolve the wxWidgets master commit; leaving the port alone"
    }

    $wx_sha = $wx_sha[0]

    $overlay_dir = $(if ($env:VCPKG_OVERLAY_PORTS) { $env:VCPKG_OVERLAY_PORTS } else { (get-overlayports) })

    # Held for the pull, the commit and the push together rather than through
    # update-checkout, which is one update and would let another run in
    # between this one reading the portfile and pushing its rewrite of it. The
    # --autostash is why this could not use it in any case: the whole point here
    # is a tree with a local edit in it.
    $overlay_lock = lock-git $overlay_dir

    pushd $overlay_dir

    # Every builder runs this, so pick up whichever one got here first: the hash
    # check below then sees its commit and there is nothing left to do.
    invoke-git pull --rebase --autostash

    if (-not ((gc wxwidgets/portfile.cmake) -match ("set\(WX_REF\s+" + $wx_sha))) {
        # Downloaded only once there is something to record. Most nights
        # another builder has already pushed this commit, or master has not
        # moved at all, and neither wants twenty megabytes fetched to find out.
        # All three or none. Moving wxWidgets and leaving the submodules where
        # they were is the mismatch this pinning exists to stop, so a submodule
        # that cannot be resolved abandons the update and leaves the port at the
        # consistent set it already had.
        $lexilla_sha   = get-wxsubmodulesha $wx_sha 'src/stc/lexilla'
        $scintilla_sha = get-wxsubmodulesha $wx_sha 'src/stc/scintilla'

        if (-not $lexilla_sha -or -not $scintilla_sha) {
            write-warning 'leaving the wxwidgets port at its current pins'
        }
        else {

        $temp_dir = "$env:TEMP/wx-port-temp"

        ni -it dir $temp_dir -ea ignore | out-null

        # Not curl: Windows PowerShell aliases that to invoke-webrequest, which
        # has no -LO, so this died on a parameter it never saw the moment the
        # scheduled tasks moved off pwsh. invoke-webrequest is the one spelling
        # both shells agree on. Absolute paths, since -outfile resolves against
        # the process directory and not the PowerShell one.
        function get-sha512([string]$url, [string]$into) {
            iwr -usebasicparsing $url -outfile $into

            (get-filehash -a sha512 $into).hash.tolower()
        }

        $new_wx_hash = get-sha512 `
            "https://github.com/wxWidgets/wxWidgets/archive/$wx_sha.tar.gz" "$temp_dir/wx.tar.gz"
        $new_lexilla_hash = get-sha512 `
            "https://github.com/wxWidgets/lexilla/archive/$lexilla_sha.tar.gz" "$temp_dir/lexilla.tar.gz"
        $new_scintilla_hash = get-sha512 `
            "https://github.com/wxWidgets/scintilla/archive/$scintilla_sha.tar.gz" "$temp_dir/scintilla.tar.gz"

        ri -r -fo $temp_dir

        # Six values rewritten together: a commit says which source and a hash
        # says the bytes it arrives as, and any one of them out of step with
        # the rest is a port that cannot build.
        $wx_portfile = @(gc wxwidgets/portfile.cmake)

        foreach ($pin in @(
            @{ Name = 'WX_REF';           Value = $wx_sha },
            @{ Name = 'WX_SHA512';        Value = $new_wx_hash },
            @{ Name = 'LEXILLA_REF';      Value = $lexilla_sha },
            @{ Name = 'LEXILLA_SHA512';   Value = $new_lexilla_hash },
            @{ Name = 'SCINTILLA_REF';    Value = $scintilla_sha },
            @{ Name = 'SCINTILLA_SHA512'; Value = $new_scintilla_hash })) {

            $wx_portfile = set-cmakevar $wx_portfile $pin.Name $pin.Value
        }

        set-contentlf wxwidgets/portfile.cmake $wx_portfile

        # Read at the pinned commit, not at master, or the version recorded
        # here can be one from a commit the port does not build.
        #
        # Matched on the #define itself, within its line. The content is one
        # string, so the old '.*wxVERSION_STRING\D+([\d.]+)' could run across
        # lines, and once upstream added a comment naming wxVERSION_STRING
        # above the #define it took the comment and ran on to the 3 of
        # wxMAJOR_VERSION: on 2026-12-03 the port's version became "3-1".
        $wx_master_ver = (
            iwr -usebasicparsing "https://raw.githubusercontent.com/wxWidgets/wxWidgets/$wx_sha/include/wx/version.h" | % content |
            sls '(?m)^[ \t]*#[ \t]*define[ \t]+wxVERSION_STRING[ \t]+wxT\("wxWidgets[ \t]+(\d+(?:\.\d+)+)' | select -first 1
        ).matches.groups[1].value

        # Better the port keep the version it has than take one nothing
        # parsed.
        if (-not $wx_master_ver) {
            write-warning 'could not read wxVERSION_STRING from version.h; keeping the port version'

            $wx_master_ver = ((gc -raw wxwidgets/vcpkg.json) -replace '(?s).*"version": "([^-"]+)-.*', '$1')
        }

        set-contentlf wxwidgets/vcpkg.json `
            @(gc wxwidgets/vcpkg.json | %{
                $(if ($_ -match '^(  "version": ")([^-]+)-(\d+)(".*)') {
                    $matches.1 + $wx_master_ver + '-' +
                    $(if ($matches.2 -ne $wx_master_ver) { 1 } `
                      else { [convert]::toint32($matches.3) + 1 }) +
                    $matches.4 } `
                else { $_ }) })

        invoke-git commit -a -m "wxwidgets: update master commit + bump ver" --signoff

        if ($lastexitcode -ne 0) {
            write-error 'failed to commit the wxwidgets port update in the overlay'
        }
        else {
            # Another builder can still have pushed between the pull above and
            # here, which leaves a non-fast-forward. Rebase onto it and retry
            # rather than failing the nightly over a lost race.
            $pushed = $false

            foreach ($try in 1..3) {
                invoke-git push

                if ($lastexitcode -eq 0) { $pushed = $true; break }

                "INFO: push rejected, rebasing onto the remote and retrying ($try)."
                invoke-git pull --rebase --autostash
            }

            if (-not $pushed) {
                write-error 'failed to push the wxwidgets port update to the overlay'
            }
        }
        }
    }

    popd

    unlock-git $overlay_lock
}

# Every upgrade in this script goes through here so that none of them can go
# out bare. A `vcpkg upgrade` with no port named ignores --triplet and plans a
# rebuild of every triplet in the installed tree, all of which then build under
# whichever single environment happens to be set at the time: that is how
# zlib:x86-mingw-static came to be compiled with MSVC and die on kernel32.lib.
# upgrade removes a package before it rebuilds it, so the failure left the port
# uninstalled rather than merely stale. PowerShell drops an empty string
# argument to a native command instead of passing it, so one blank entry in a
# port list is all it would take to get there.
function update-port([alias('t')][string]$triplet, [alias('ht')][string]$host_triplet, [string]$port) {
    if (-not $port) {
        write-error "refusing to run 'vcpkg upgrade' with no port named (triplet $triplet)"
    }

    invoke-vcpkg --triplet $triplet --host-triplet $host_triplet upgrade `
        --no-binarycaching --allow-unsupported --no-dry-run --keep-going $port
}

# Put back the feature set a [core,...] spec asked for, wherever vcpkg has
# widened it.
#
# vcpkg upgrade reinstalls a port with the features it finds installed, and for
# one it is rebuilding as somebody else's dependent rather than one it was told
# to upgrade, it asks for `default` on top of them: create_install_info in
# vcpkg's dependencies.cpp adds FeatureNameDefault whenever the request type is
# not USER_REQUESTED. So `vcpkg upgrade openssl` on a triplet whose curl links
# OpenSSL rebuilds curl[core,openssl] as curl[core,openssl,ssl,sspi] -- curl's
# default ssl feature resolving to sspi, schannel, which is the backend
# [core,openssl] exists to keep out. Every command succeeded, the run said
# nothing, and the package published for that triplet was multissl.
#
# Only a spec naming core is checked: core is how a port says it wants none of
# its defaults, so what is installed can be held to a known set. A spec without
# it -- sdl3[vulkan,libusb] -- means "the defaults and these as well", which
# cannot be told apart from a set vcpkg has widened.
#
# The known set is the one vcpkg plans for the triplet, from get-plannedfeatures,
# and not the spec itself. A port's features pull in other features of the same
# port, so what a correct install puts on disk is the closure of the spec
# rather than the spec -- and held to the spec, qtbase came out widened on
# every triplet of every run, was removed and rebuilt, and came back the same.
# get-plannedfeatures has the whole story.
#
# What is checked against it is the extras alone. A feature the plan asks for
# and the tree has not got needs no remove: vcpkg adds one to an installed
# package where it stands.
#
# This runs where the packages are made rather than where they are built,
# because that is the last point at which anything can still widen one: the
# host refresh at the top of a triplet's build and the host-dep pass at the
# bottom both upgrade ports belonging to a triplet other than the one being
# built, so a triplet put right during its own build can be widened again by
# the next one's.
#
# vcpkg cannot narrow an installed feature set -- an install of a subset is
# already satisfied -- so the repair is a remove and a fresh install. The
# remove is --recurse, and putting back whatever that takes with it, in
# whichever triplet it lands, is this function's to do.
#
# The packages it rebuilt are added to $rebuilt and the ones it could not put
# right to $unrepaired, both as "<port>:<triplet>": the first so the caller can
# re-read what it knows about when each package was installed, the second so it
# can keep those out of what it publishes. Qualified because neither set is
# confined to the triplet being repaired. Lists rather than a return value
# because vcpkg's own output is this function's output: collecting a return
# value here would swallow the whole repair build into it instead of letting it
# reach the run's log.
# Every package installed, for every triplet, as the spec that would put it
# back, keyed "<port>:<triplet>": curl becomes curl[core,openssl]. vcpkg list
# gives a package a line of its own and each of its features another, so a spec
# has to be gathered across lines rather than read off one of them.
#
# Every triplet rather than the one being repaired, because a removal is not
# confined to one. qtbase on a host triplet is a host dependency of every cross
# target's qtbase, so removing it takes the targets' copies with it: read per
# triplet, those casualties are invisible, and the restore leaves them out.
# That is how macmini-intel lost qtbase:arm64-osx to an x64-osx repair, and
# posixsh lost qtbase:x86-android -- and with it wxwidgets:x86-android, which
# needs Qt to configure at all.
#
# core is always in it. These specs are used to reinstall exactly what was
# there, and a bare name asks for the port's default features instead -- which
# is the widening this whole pass exists to undo.
function get-installedspecs([string[]]$listing) {
    $names = @{}
    $feats = @{}

    foreach ($line in $listing) {
        if ($line -match '^([^\s\[:]+):(\S+)\s+\d') {
            $names["$($matches[1]):$($matches[2])"] = $true
        }
        elseif ($line -match '^([^\s\[:]+)\[([^\]]+)\]:(\S+)(\s|$)') {
            $key         = "$($matches[1]):$($matches[3])"
            $feats[$key] = @($feats[$key]) + $matches[2]
        }
    }

    $specs = @{}

    foreach ($key in $names.keys) {
        $name        = ($key -split ':')[0]
        $set         = @(@('core') + @($feats[$key] | ?{ $_ }) | sort-object -unique)
        $specs[$key] = "$name[$($set -join ',')]"
    }

    $specs
}

# What to put a removed package back as: for the port being repaired, the spec
# the casualty's own triplet asks for, and otherwise exactly what was installed.
#
# It matters because a removal crosses triplets. qtbase on the host triplet is
# a host dependency of every cross target's qtbase, so repairing the host's
# takes all five Android copies with it -- and putting those back as they were
# puts the widening back with them, for each target's own repair to remove and
# rebuild a second time. On 2026-12-01 posixsh built qtbase and qttools twice
# for arm-neon, arm64, riscv64 and x64 Android, and three times for x86-android:
# once in its own repair, once when the host's restore brought it back wide,
# and once more when its repair came round again.
#
# The port being repaired and no other. This pass has established that that one
# is installed wider than its triplet wants, and a list spec is a narrowing of
# what was found; a different port is one nothing here has looked at, whose
# planned set may be wider than any list says -- a feature can arrive because
# something that depends on it asks -- and the pass that owns it will narrow it
# if it needs narrowing. wxwidgets taken out under curl goes back as it was.
$list_specs = @{}

function get-restorespec([string]$key, [string]$installed, [string]$port) {
    $name, $for_triplet = $key -split ':', 2

    if ($name -ne $port) { return $installed }

    if (-not $script:list_specs.contains($for_triplet)) {
        $map = @{}

        foreach ($listed in @(get-depports $for_triplet) + @(get-hostdepports $for_triplet)) {
            if (($listed -match '^([^\[]+)\[([^\]]+)\]$') -and
                (($matches[2] -split ',') -contains 'core')) {
                $map[$matches[1]] = $listed
            }
        }

        $script:list_specs[$for_triplet] = $map
    }

    $spec = $script:list_specs[$for_triplet][$name]

    if (-not $spec) { return $installed }

    # And only ever as a narrowing. A list spec asking for a feature the package
    # was not installed with is a list that does not describe this triplet --
    # the desktop list read for a triplet nobody here builds -- and installing
    # from it would put back something other than what was taken.
    $want = @($spec      -replace '^[^\[]+\[','' -replace '\]$','' -split ',')
    $have = @($installed -replace '^[^\[]+\[','' -replace '\]$','' -split ',')

    if (@($want | ?{ $_ -notin $have })) { return $installed }

    $spec
}

function repair-corefeatures([alias('t')][string]$triplet, [alias('ht')][string]$host_triplet, [string[]]$wanted,
                               [System.Collections.Generic.List[string]]$unrepaired,
                               [System.Collections.Generic.List[string]]$rebuilt) {
    $specs = @(get-depports $triplet) + @(get-hostdepports $triplet) | ?{ $_ -match '\[' }
    $specs = @($specs | ?{ ($_ -split '[\[\],]') -contains 'core' })

    if (-not $specs) { return }

    # What each of those ports is to be measured against: the feature set vcpkg
    # works out for this triplet, not the one the list above names. They are
    # different sets and neither is wrong -- see get-plannedfeatures, which is
    # also where the cost of getting this backwards is written down.
    $planned = get-plannedfeatures $triplet $host_triplet

    # No plan is no grounds for removing anything. vcpkg has already said why
    # in a warning of its own; narrowing a feature set on a guess would remove
    # a package, and everything that depends on it across every triplet, to put
    # back a set nothing confirmed.
    if (-not $planned.count) {
        write-warning "no install plan for $triplet; leaving its feature sets as they are"
        return
    }

    $listing = @(vcpkg-list)
    $trip_re = [regex]::escape($triplet)

    foreach ($spec in $specs) {
        $spec -match '^([^\[]+)\[([^\]]+)\]$' | out-null

        $name = $matches[1]

        if ($wanted -and ($name -notin $wanted)) { continue }

        $want = @($planned["$name"])

        # A port the plan never names is not one this triplet installs, and one
        # whose defaults the plan kept has a feature set the plan does not
        # list. Neither is something to narrow.
        if ((-not $want) -or ('platform-default-features' -in $want)) { continue }

        $name_re = [regex]::escape($name)
        $core_re = '^' + $name_re + ':' + $trip_re + '\s+\d'
        $feat_re = '^' + $name_re + '\[([^\]]+)\]:' + $trip_re + '(\s|$)'

        $installed = $false
        $have      = @('core')

        foreach ($line in $listing) {
            if ($line -match $core_re) { $installed = $true }
            elseif ($line -match $feat_re) { $have += $matches[1] }
        }

        # Not installed at all is the build's business, not this one's: the
        # diff after the port loop has already said so.
        if (-not $installed) { continue }

        $have = @($have | sort-object -unique)

        # Only a feature that is installed and should not be is this pass's to
        # fix, which is why this is the extras rather than any difference. A
        # feature the plan asks for and the tree has not got is the install's
        # business: vcpkg widens an installed package where it stands, without
        # removing anything, so the pass below would be a remove and a rebuild
        # to reach what the next install reaches anyway.
        $extra = @($have | ?{ $_ -notin $want })

        if (-not $extra) { continue }

        write-warning ("${name}:${triplet} is installed as $name[$($have -join ',')]" +
                       " rather than $name[$($want -join ',')]; rebuilding it")

        # --recurse, and put back whatever that takes with it, in whatever
        # triplet it lands in.
        #
        # vcpkg will not remove a package another installed one depends on, and
        # on every platform but Windows and macOS wxwidgets depends on curl --
        # the one port this pass has to narrow. A bare remove exited 1 there
        # and the repair gave up, so curl stayed as it was, went unpublished,
        # and came back a build failure on every run after.
        #
        # Removing the dependents is the only way vcpkg offers to change an
        # installed feature set, so putting them back is this pass's to do: a
        # run that only meant to narrow curl would otherwise leave the machine
        # with no wxwidgets at all. What went is read off the listing either
        # side of the remove rather than out of the removal plan, so the set is
        # whatever vcpkg actually took, however deep the closure ran and
        # whichever triplets it ran through.
        $qualified = "${name}:$triplet"
        $before    = get-installedspecs $listing

        invoke-vcpkg --triplet $triplet --host-triplet $host_triplet remove --recurse $name

        if ($LASTEXITCODE -ne 0) {
            write-warning "${qualified}: vcpkg remove exited $LASTEXITCODE; leaving it unpublished"
            $unrepaired.Add($qualified)
            continue
        }

        $after   = get-installedspecs @(vcpkg-list)
        $removed = @($before.keys | ?{ ($_ -ne $qualified) -and (-not $after.contains($_)) } | sort-object)

        if ($removed) {
            "Putting back what removing $qualified took with it: $($removed -join ', ')"
        }

        # The port itself at the spec that was asked for; everything else
        # exactly as it was installed. One install per triplet, because a spec
        # carries no triplet of its own and --triplet takes one.
        #
        # The host triplet goes first where the removal reached it, for the
        # reason resolve-triplets orders a run that way: a cross target installed
        # first pulls its host dependency in on its own, and vcpkg gives a host
        # dependency the port's default features -- the widening this pass
        # exists to undo, reintroduced by the repair for it.
        $restore = @{ "$triplet" = @($spec) }

        foreach ($key in $removed) {
            $t           = ($key -split ':')[1]
            $restore[$t] = @($restore[$t]) + (get-restorespec $key $before[$key] $name)
        }

        $order = @(@($host_triplet, $triplet) + @($restore.keys | sort-object)) |
                     ?{ $restore.contains("$_") } | select-object -unique

        foreach ($t in $order) {
            $t_specs = @($restore[$t])

            invoke-vcpkg --triplet $t --host-triplet $host_triplet install `
                --no-binarycaching --allow-unsupported --recurse --keep-going @t_specs

            if ($LASTEXITCODE -ne 0) {
                write-warning "${qualified}: vcpkg install for $t exited $LASTEXITCODE"
            }
        }

        $final_listing = @(vcpkg-list)
        $final         = get-installedspecs $final_listing
        $restored      = @(@($qualified) + $removed)
        $missing       = @($restored | ?{ -not $final.contains($_) })

        # A dependent that was taken out and did not come back is worse than
        # the widening this was repairing, so say which, by name and triplet.
        foreach ($pkg in $missing) {
            write-warning "$pkg did not come back from the $qualified repair; leaving it unpublished"
            $unrepaired.Add($pkg)
        }

        # The dependents were rebuilt along with it, and a rebuilt package is
        # one the server's copy is now older than.
        foreach ($pkg in @($restored | ?{ $_ -notin $missing })) { $rebuilt.Add($pkg) }

        # Repairing one port moves what is installed, and the next spec's
        # check reads this same listing.
        $listing = $final_listing
    }
}

# Build and generate binary packages

ni -it dir $stage_root -ea ignore | out-null

# What earlier runs left behind, taking only the trees whose run is gone: a
# directory named for a live pid belongs to a run still working and is the
# thing this whole arrangement exists to leave alone. A name that is not a pid
# at all is debris from before this was per-run -- the triplet directories the
# single tree held -- and goes.
#
# The cast is checked before get-process sees it. A null id is a parameter
# binding failure, which -ea ignore does not cover, so handing it one would
# take the run down on exactly that leftover debris.
gci $stage_root -directory -ea ignore | ?{
    $owner = $_.Name -as [int]

    (-not $owner) -or -not (get-process -id $owner -ea ignore)
} | %{ ri -r -fo $_.FullName -ea ignore }

ri -r -fo  $stage_dir -ea ignore
ni -it dir $stage_dir -ea ignore | out-null

pushd $stage_dir

# What to pack, once every build is done: one entry per triplet and toolkit,
# holding the packages that belong in that directory. The target pass and any
# host-dep pass that lands on the same pair merge into one entry, so a
# directory is packed once with everything in it rather than once per pass.
#
# It is the upload list too. $extra_triplets and $added_target_hosts used to
# work that out separately -- a host triplet no target of the run covered had
# to be added to the upload set by hand and remembered per toolkit -- and a
# pack unit says both at once: a pair with packages in it is a pair with a
# directory to put.
$pack_units         = [ordered]@{}
# Toolkits update-hosttools has already run for.
$host_tools_done    = @{}
# When each toolkit's tree last had every package written, read once at packing
# time and compared against the server. See get-packagestamps.
$stamps             = @{}
# Packages the server already has the current build of.
$unchanged_count    = 0
$throttle           = [System.Environment]::ProcessorCount
$binpkg_module      = $null
# Ports whose packaging was skipped, filled in by the packing jobs below.
$pack_failures      = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
# Ports that never came out of the build at all.
$build_failures     = @()

# Record packages against the triplet and toolkit they were built for, for the
# one packing pass further down to work through.
function add-packunit([alias('t')][string]$triplet, [alias('tk')][string]$toolkit, [string[]]$packages) {
    if (-not $packages) { return }

    $key = "$triplet|$toolkit"

    if (-not $script:pack_units.contains($key)) {
        $script:pack_units[$key] = [PSCustomObject]@{
            Triplet  = $triplet
            Toolkit  = $toolkit
            Packages = @()
        }
    }

    $unit          = $script:pack_units[$key]
    $unit.Packages = @(@($unit.Packages) + @($packages) | select-object -unique)
}

# What the run installs, per toolkit tree: every install below records the
# triplet, host triplet and specs it hands vcpkg, and the closure of those is
# what the tree should hold once the run is through. See remove-orphanpackages.
#
# Recorded where the installs happen rather than worked out again from the
# lists, so the two cannot disagree: whatever decides what a pass installs --
# the Android host halves, a cross target's host deps, the toolkit -- decides
# what is wanted by the same stroke.
$wanted_roots = [ordered]@{}

function add-wantedroot([alias('t')][string]$triplet, [alias('ht')][string]$host_triplet,
                        [alias('tk')][string]$toolkit, [string[]]$specs) {
    if (-not $specs) { return }

    if (-not $script:wanted_roots.contains("$toolkit")) {
        $script:wanted_roots["$toolkit"] = [System.Collections.Generic.List[object]]::new()
    }

    $script:wanted_roots["$toolkit"].Add([PSCustomObject]@{
        Triplet = $triplet
        Host    = $host_triplet
        Specs   = @($specs)
    })
}

# Held for as long as this run is building, so update-repos leaves the ports
# tree alone while it does.
#
# That task pulls every checkout hourly, and a pull landing mid-run moves the
# ports underneath the build: the host tools live in this tree, so one going
# out of date at 22:00 is one update-hosttools looked at and passed at 21:00,
# and the next install that wants it drags every dependent across every triplet
# into a single plan under whichever environment that pass has. update-repos
# asks for this lock without waiting and skips the checkout when a run has it.
#
# It is also what build-nightly.ps1 waits on before it compiles, so this run is
# not removing a package out of installed/ while that one links against it.
# That wants every tree this installs into rather than the default checkout
# alone -- a v143 pass installs into vcpkg-v143 -- so take the set, in the
# order get-vcpkgtrees gives it, the same order the nightly asks in.
#
# Only vcpkg's own trees. The overlay is pulled hourly too and moving it mid-run
# is its own kind of wrong -- half the triplets built against one version of a
# port and half against the next -- but it holds no host tools, so it cannot
# produce the cross-triplet plan this is about.
#
# Released after the packing pass below. Not in a finally: Windows closes an
# exclusively opened file when the process holding it goes, so a run that dies
# releases it on the way out, which is the case that matters.
$vcpkg_tree_locks = @(get-vcpkgtrees | %{
    [PSCustomObject]@{ Path = $_; Lock = lock-git $_ -timeout_seconds 0 -kind 'inuse' }
})

foreach ($held in @($vcpkg_tree_locks | ?{ -not $_.Lock })) {
    write-warning ("another run is building out of $($held.Path). This one builds against the tree " +
                   "as it stands and will not update it, and update-vcpkg says the same.")
}

foreach ($triplet in $build_triplets) {
    foreach ($tk in $triplet.toolkits) {
        enter-buildenv $triplet $tk

        if (-not $binpkg_module) { $binpkg_module = (get-module vcpkg-binpkg).path }
        $host_t = get-hosttriplet

        # Once per toolkit, before the first install of that toolkit's tree:
        # the tooling is shared by every triplet in it, so whichever pass comes
        # first is the one that has to get there ahead of the widening.
        if (-not $host_tools_done["$tk"]) {
            $host_tools_done["$tk"] = $true

            update-hosttools $build_triplets $host_t $tk -WholeRun:$whole_run

            # Then everything else that is out of date, so that each package
            # and what is built on it is compiled once, by its own triplet's
            # pass, rather than once there and again when an upgrade on
            # another triplet reaches it. See remove-stalepackages.
            # Within the selection: --packages widened to its dependents is
            # what the run rebuilds, so a removal inside it comes back.
            remove-stalepackages $build_triplets $tk -ports @($package_closure) -exclude $skip_packages

            # update-hosttools leaves the environment on the host triplet.
            enter-buildenv $triplet $tk
        }

        $build_ports = @(get-selectedports $triplet)

        # The default toolkit only. What these packages provide is build tools
        # -- moc, rcc, androiddeployqt -- that nothing links against, so which
        # toolset built them changes nothing about what they do, and a second
        # copy under v143 would only be another Qt build.
        #
        # Inside the toolkit loop even so: the set comes out of a vcpkg install
        # plan, and enter-buildenv has just pointed VCPKG_ROOT at the tree
        # that plan should be read from.
        $android_host = @(if (-not $tk) { get-androidhostports $triplet })

        if ($android_host) {
            "Adding the Android host deps to ${triplet}: $($android_host -join ', ')"
        }

        $build_ports      = $build_ports + $android_host
        $build_port_names = @($build_ports -replace '\[[^\]]+\]','')

        add-wantedroot "$triplet" $host_t $tk $build_ports

        # Some of what that added is built and packaged but not upgraded by
        # name; see above. Only what it added -- a port the triplet's own list
        # names is upgraded by name as it always was.
        $held_back          = @(get-heldbackports $triplet @($android_host -replace '\[[^\]]+\]',''))
        $upgrade_port_names = @($build_port_names | ?{ $_ -notin $held_back })

        # vcpkg install treats a dependency as satisfied when a package of that
        # name is installed for that triplet: it never compares what is
        # installed against the ports tree. A cross build therefore configures
        # against whatever host copy happens to be there, however stale --
        # qtbase:arm64-android 6.11.2 against a host qtbase left at 6.11.1
        # fails Qt6CoreTools' version check and never configures.
        #
        # The host-dep pass further down cannot fix that: it derives host deps
        # from the target packages that are *installed*, and the port needing
        # the host refresh is exactly the one that fails to install, so it is
        # never in that list and the host copy is never revisited. Refresh the
        # host copies of what we are about to build before building it, and
        # only those already installed for the host triplet, so this stays an
        # upgrade of what the host has and never drags in a new desktop stack.
        if ("$host_t" -and "$host_t" -ne "$triplet") {
            $host_installed = @(vcpkg-list | ?{ $_ -match (":$host_t" + '\s+\d') } | %{ $_ -replace ':.*','' })

            foreach ($port in @($build_port_names | ?{ $_ -in $host_installed })) {
                update-port $host_t $host_t $port
            }
        }

        # A port --packages names that no list does, upgraded by name before
        # anything is built on it. The entries depending on it are selected
        # and bring it in, but install takes an installed copy as it finds it;
        # this is what moves it, and the upgrade rebuilds those entries with
        # it, so the installs below find them current. Where the removal up
        # front already took it, there is nothing installed to upgrade and the
        # installs build it fresh.
        if ($packages) {
            $installed_here = @(vcpkg-list | ?{ $_ -match (":$triplet" + '\s+\d') } | %{ $_ -replace ':.*','' })

            foreach ($port in @($packages | ?{ $_ -notin $build_port_names -and $_ -in $installed_here })) {
                update-port $triplet $host_t $port

                if ($LASTEXITCODE -ne 0) {
                    write-warning "${port}:${triplet}: vcpkg upgrade exited $LASTEXITCODE"
                }
            }
        }

        # What failed in this pass, keyed by port so the diff below does not
        # report the same one twice under a different wording.
        $failed_ports = @{}

        # Upgrade each port as soon as it has been installed, rather than
        # sweeping the whole list once the list is through. install only asks
        # whether a package of that name is present for the triplet and never
        # which version it is, so a port whose ABI has moved comes back
        # "already installed" and every port installed after it links that
        # stale copy; the sweep at the end then rebuilt it and dragged all of
        # them along behind it as dependents. Upgrading in place means the next
        # port in the list installs against the copy it is going to keep, and
        # $DEP_PORTS is ordered so a port's dependencies come before it.
        foreach ($port in $build_ports) {
            invoke-vcpkg --triplet $triplet --host-triplet $host_t install --no-binarycaching --allow-unsupported --recurse --keep-going $port

            # vcpkg's own exit status, which nothing here used to read.
            #
            # The diff further down catches a port that failed to build by
            # noticing it is not installed afterwards, and that is blind to
            # exactly the case where an older copy is already in the tree: the
            # install fails, the stale package stays installed and listed, and
            # the run packages and publishes it as the build that was asked
            # for. That is how `--triplet x86-mingw-static --package wxwidgets`
            # came back clean on 2026-09-30 having built nothing at all --
            # another vcpkg held the installed-tree lock, so every install
            # exited 1 without starting, and the wxwidgets already sitting
            # there answered for it.
            $install_code = $LASTEXITCODE
            $port_name    = $port -replace '\[[^\]]+\]',''

            if ($install_code -ne 0) {
                $failed_ports[$port_name] = $true
                write-warning "${port_name}:${triplet}: vcpkg install exited $install_code"
                continue
            }

            if ($port_name -in $upgrade_port_names) {
                update-port $triplet $host_t $port_name

                if ($LASTEXITCODE -ne 0) {
                    $failed_ports[$port_name] = $true
                    write-warning "${port_name}:${triplet}: vcpkg upgrade exited $LASTEXITCODE"
                }
            }
        }

        $installed_names = @(vcpkg-list | ?{ $_ -match (":$triplet" + '\s+\d') } | %{ $_ -replace ':.*','' })

        # A port that failed to build was never installed, so vcpkg-list does
        # not mention it, so the packing pipeline below never sees it: no
        # package, and no failing job to warn from either. Nothing downstream
        # can tell that apart from a port that was never asked for, which is
        # how a failed ffmpeg:x86-mingw-static went out as a clean run. Diff
        # what was asked for against what came out installed and say the
        # difference out loud.
        foreach ($missing in @($build_port_names | ?{ $_ -notin $installed_names })) {
            if (-not $failed_ports.contains($missing)) {
                write-warning "${missing}:$triplet did not build, nothing to package"
            }

            $failed_ports[$missing] = $true
        }

        foreach ($failed in @($failed_ports.keys)) {
            $build_failures += "${failed}:$triplet$(if ($tk) { " ($tk)" })"

            # Before the next run builds that pair and writes over them.
            save-buildlogs $failed "$triplet" $tk
        }

        # Everything installed for the pair, not only the ports this run was
        # told to build.
        #
        # vcpkg upgrade rebuilds the port it is given together with every
        # installed package that depends on it, so a narrowed run builds more
        # than it names: --packages openssl moves openssl from 3.6.5 to 4.1.0
        # and recompiles curl, libpq and wxwidgets against it. Packing
        # $build_port_names alone published the two that were named and left
        # the rest on the server as the copies built against 3.6.5 -- a
        # published wxwidgets linking one OpenSSL next to a published openssl
        # that is another, which is the pair a consumer restores and links
        # together.
        #
        # Widening it costs nothing that was not already being spent. The stamp
        # comparison further down is what decides a package is worth uploading,
        # and it drops every one whose build has not moved since the copy on
        # the server was put, so the packages this adds are packed only when
        # something has actually rebuilt them. A whole run has always handed
        # this same set over for exactly that reason.
        #
        # A port whose build failed is not packaged from whatever copy of it
        # happens to be left in the tree, however well that copy lists.
        add-packunit "$triplet" $tk @($installed_names | ?{ -not $failed_ports.contains($_) })

        # For cross-compiling triplets, build the host-tool dependencies for
        # the target architecture's native host triplet (e.g. arm64-windows for
        # an arm64-windows-static target) so they are usable on the target
        # machine.
        #
        # Once per toolkit, not once for the default one. Which toolset built a
        # script port changes nothing about what it does, which is the reason
        # this used to run under the default toolkit alone -- but that is a fact
        # about the tools, not about the consumer. A VS2022 user restores from
        # vcpkg/<triplet>/v143 and finds no host deps sitting there at all, so
        # vcpkg-instpkg prunes the target packages that name them, and the build
        # compiles the lot from source having downloaded the packages that were
        # supposed to spare it that. They have to be published under every
        # toolkit that has packages of its own to go with them.
        $is_android = "$triplet" -in (get-androidtriplets)

        if ($is_android) {
            # Android is never a host. Nothing on the device runs moc or
            # androiddeployqt, so there is no "<target arch>-<host os>" machine
            # to build host tools for -- deriving one the way the branch below
            # does would cross-build a Linux host's tool closure, X11 and all,
            # for an arm64-linux nobody consumes. The host tools an Android
            # build needs are the ones on the machine doing the building, so
            # stay on the host triplet.
            #
            # A host triplet in this run has already built these from its own
            # list. Doing it again here is what covers the run that builds the
            # Android targets and no host triplet at all.
            $target_host_t = "$host_t"
        }
        elseif ((($triplet.ToString() -split '-')[0]) -eq 'x86') {
            # x86 is a target, not a machine. Deriving x86-windows the way the
            # branch below does builds and publishes a tool closure for a
            # 32-bit Windows build host, and there is no such builder: an x86
            # build is done on an x64 one, against x64-windows host tools,
            # which is what --host-triplet has been telling vcpkg all along.
            # So the host half of an x86 target belongs under x64-windows,
            # where the consumer of an x86 package will look for it -- and
            # under each toolkit, since a VS2022 user restoring
            # x86-windows-static/v143 needs x64-windows/v143 to go with it.
            $target_host_t = "$host_t"
        }
        else {
            # Derive the native host triplet for the target arch: same OS as
            # the build host but the target's own architecture.
            $target_arch   = ($triplet.ToString() -split '-')[0]
            $host_os       = ($host_t -split '-')[1]
            $target_host_t = "$target_arch-$host_os"
        }

        # Nothing to do when that machine is the triplet itself. A plain host
        # triplet stands in for its own machine -- arm64-windows is what an
        # arm64-windows build is hosted on, x64-osx what an x64-osx build is --
        # and its own pass above has just built it from the list that pins its
        # features. Asking the plan about it would match every line of that
        # plan, target and host triplet being one string by then, and hand back
        # the whole target graph as host deps with every [core] pin stripped
        # back to the port's defaults.
        if (-not $packages -and $host_t -and ("$target_host_t" -ne "$triplet") -and
            ($is_android -or (($triplet -split '-')[0] -ne ($host_t -split '-')[0]))) {
            # The question the host triplets' own lists answer above, asked of
            # this target: what would building it put on that host? vcpkg's plan
            # answers it for the whole graph, so the host deps of ports nobody
            # names are in it -- icu arrives under qtbase and asks for icu on
            # the host to cross-build its data -- which is what the walk over
            # every installed package here used to be for.
            #
            # It also makes what to build and what to publish one list. A
            # consumer restoring the host Qt needs what that Qt was built
            # against -- libb2, md4c, double-conversion, egl, libpq, sqlite3 --
            # or vcpkg-instpkg prunes it as incomplete, prunes the target Qt
            # that names it, and the build compiles Qt from source for both.
            # Those arrived as dependencies of the direct host deps and were
            # never published, since only the direct set was packaged.
            $host_ports      = @(get-hostports $triplet $target_host_t)
            $host_port_names = @($host_ports -replace '\[[^\]]+\]','')
            # Built and packaged, never upgraded by name, for the reason the
            # Android host halves above are not.
            $th_tools        = @(get-hostports $triplet $target_host_t -Tools) -replace '\[[^\]]+\]',''

            if ($host_ports) {
                "Building host deps for $target_host_t$(if ($tk) { " ($tk)" }) (cross target: $triplet): $($host_ports -join ', ')"

                add-wantedroot $target_host_t $host_t $tk $host_ports

                enter-buildenv $target_host_t $tk

                # Interleaved for the reason the target ports above are.
                foreach ($dep in $host_ports) {
                    invoke-vcpkg --triplet $target_host_t --host-triplet $host_t install --no-binarycaching --allow-unsupported --recurse --keep-going $dep

                    $dep_name = $dep -replace '\[[^\]]+\]',''

                    if ($dep_name -notin $th_tools) {
                        update-port $target_host_t $host_t $dep_name
                    }
                }

                $th_installed = @(vcpkg-list | ?{ $_ -match (":$target_host_t" + '\s+\d') } | %{ $_ -replace ':.*','' })

                # Same silent gap as the target packing above: a host dep that
                # failed to build just is not in the list.
                foreach ($missing in @($host_port_names | ?{ $_ -notin $th_installed })) {
                    $build_failures += "${missing}:$target_host_t$(if ($tk) { " ($tk)" })"
                    write-warning "${missing}:$target_host_t did not build, nothing to package"

                    save-buildlogs $missing "$target_host_t" $tk
                }

                add-packunit $target_host_t $tk @($th_installed | ?{ $_ -in $host_port_names })
            }
        }
    }
}

# Every repair first, and only then the packing.
#
# These two were one loop, each unit repaired and then immediately packed. A
# repair does not stay inside its own unit, though: removing a widened port
# takes packages out of other triplets with it, and a unit already packed is
# past the point where anything it rebuilds can still be published. x64-osx's
# qtbase repair rebuilt arm64-osx's, which had been packed half an hour
# earlier, and the run finished leaving the server a qtbase older than the
# openssl beside it.
#
# Repairing the lot first costs an extra pass over the units and means every
# pack set below is weighed against a tree nothing is going to move again.
#
# The host triplet's unit first within each toolkit, for the reason
# resolve-triplets builds it first: its repair is the one that reaches the
# other triplets. Repaired in the middle of the alphabet, as x64-linux was, it
# removes and puts back Qt for every Android target -- undoing repairs the
# targets ahead of it had just done and leaving the ones behind it still to do
# theirs. Ahead of them all, with get-restorespec narrowing what it puts back,
# each target's own repair finds nothing left to fix.
$unrepaired = [System.Collections.Generic.List[string]]::new()
$rebuilt    = [System.Collections.Generic.List[string]]::new()

$host_first = @{ Expression = { "$($_.Triplet)" -ne $host_t } }

foreach ($unit in @($pack_units.values | sort-object Toolkit, $host_first, Triplet)) {
    enter-buildenv $unit.Triplet $unit.Toolkit

    $before_count = $unrepaired.Count

    repair-corefeatures $unit.Triplet $host_t @($unit.Packages) $unrepaired $rebuilt

    # Reported against the unit that was being repaired, since that is the
    # toolkit the failure happened under; the entries themselves stay bare
    # "<port>:<triplet>" for the pack sets below to match on.
    $build_failures += @($unrepaired | select-object -skip $before_count |
                             %{ "$_$(if ($unit.Toolkit) { " ($($unit.Toolkit))" })" })
}

# Named here rather than left to the pack sets to imply, because a repair
# reaches triplets nobody asked it to and this is the only place that says so.
if ($rebuilt.Count) {
    "Repaired and rebuilt: $(@($rebuilt | sort-object -unique) -join ', ')"
}

# Then out with whatever nothing depends on any more, here and on the server.
#
# After the repairs, for the reason the packing waits for them: this weighs the
# tree against what the run wants, and the repairs are the last thing to move
# it. Before the packing, so nothing removed is packed.
#
# What a tree wants is vcpkg's own dependency graph over what the run installed
# into it -- depend-info on each install add-wantedroot recorded, every node it
# reaches, on the triplet it reaches it on. A package of one of those triplets
# that the graph does not reach is one nothing asks for: the port left the lists,
# or the port that brought it in stopped needing it.
#
# A whole run only. A run narrowed by --triplets, --packages or --skip-packages
# installs part of what the tree is for, and the rest would all look unwanted.
#
# For the triplets the run installed into and no others: those are the ones
# whose every install it has seen. The plain run and the --android run on one
# builder agree about the host triplet -- each host triplet takes the Android
# host halves either way, through get-androidhostports -- so neither removes
# what the other is about to put back.
#
# A graph vcpkg cannot work out for any one install leaves that toolkit's tree
# alone: a wanted set with a hole in it would remove what is in the hole.
#
# Per toolkit, which on Windows is per tree.
$orphan_scopes = [ordered]@{}

if ($whole_run) {
    foreach ($tk in @($wanted_roots.keys)) {
        $roots    = @($wanted_roots[$tk])
        $wanted   = @{}
        $complete = $true

        foreach ($root in $roots) {
            enter-buildenv $root.Triplet $tk

            $lines = @(invoke-vcpkg depend-info @($root.Specs) --triplet $root.Triplet --host-triplet $root.Host `
                           --format=list 2>&1 | %{ "$_" })

            if ($lastexitcode -ne 0) {
                write-warning ("could not read the dependency graph of the $($root.Triplet) install" +
                               "$(if ($tk) { " ($tk)" }), so nothing is removed from that tree: " +
                               (($lines | select-object -last 5) -join "`n"))
                $complete = $false
                break
            }

            get-dependspecs $lines $root.Triplet $root.Host | %{ $wanted[$_] = $true }
        }

        if (-not $complete) { continue }

        $scope_triplets = @($roots | %{ $_.Triplet; $_.Host } | ?{ $_ } | select-object -unique)

        remove-orphanpackages $wanted $scope_triplets $tk

        # What is installed now, read the way remove-orphanpackages reads it.
        # The enter-buildenv above left VCPKG_ROOT on this toolkit's tree.
        $installed = @{}

        invoke-vcpkg list 2>&1 | %{
            if ("$_" -match '^([^\s:\[\]]+)(?:\[[^\]]*\])?:(\S+)\s') { $installed["$($matches[1]):$($matches[2])"] = $true }
        }

        # What the server keeps for these triplets: what the run wants, and
        # whatever is still installed -- a package remove-orphanpackages left
        # in place because a wanted one is built against it stays published
        # with it.
        $keep = @{}
        @($wanted.keys) + @($installed.keys) | %{ $keep[$_] = $true }

        $orphan_scopes[$tk] = [PSCustomObject]@{ Triplets = $scope_triplets; Keep = $keep }

        foreach ($unit in @($pack_units.values | ?{ ("$($_.Toolkit)" -eq "$tk") -and ("$($_.Triplet)" -in $scope_triplets) })) {
            $unit.Packages = @($unit.Packages | ?{ $installed.contains("${_}:$($unit.Triplet)") })
        }
    }
}

# One packing pass, now that every build is done.
#
# It used to run inside each triplet's own iteration, which packed a host
# triplet before the targets later in the run had finished adding host deps to
# it -- and packed it again for each of them, three passes over one directory
# on this builder. Waiting until the builds are through makes it one pass per
# directory, with everything that belongs in it.
#
# Sequential over pairs and parallel within one, not both: vcpkg-mkpkg reads
# the tree VCPKG_ROOT names, that is a single process-wide variable, and thread
# jobs share the process, so two pairs cannot be in flight together. Ordered by
# toolkit so enter-buildenv is moved between the two trees no more than it has
# to be.
foreach ($unit in @($pack_units.values | sort-object Toolkit, Triplet)) {
    $unit_triplet = $unit.Triplet
    $unit_tk      = $unit.Toolkit

    enter-buildenv $unit_triplet $unit_tk

    # What the repair pass could not put right, for this triplet, by bare name:
    # a package missing from the tree is one there is nothing to pack.
    $unit_unrepaired = @($unrepaired | ?{ $_ -match ":$([regex]::escape($unit_triplet))$" } |
                             %{ ($_ -split ':')[0] })

    if ($unit_unrepaired) {
        $unit.Packages = @($unit.Packages | ?{ $_ -notin $unit_unrepaired })
    }

    # Only what the server does not already have.
    #
    # Everything installed for the pair used to be packed and put every night:
    # dozens of packages re-zipped and re-uploaded to replace bytes identical
    # to the ones already up there, and since each put clears that package's
    # older versions first, a night that rebuilt one port still rewrote the
    # whole remote directory.
    #
    # The first cut at this compared the tree against a snapshot taken at the
    # start of the run, which answers "did this run build it" and not "is what
    # is published still the current build". Those differ every time a run does
    # not finish: the 09-25 and 09-27 nightlies were both killed mid-build by
    # the machine going down, and what they had built by then was installed,
    # never uploaded, and invisible to every run after -- the next snapshot
    # already contained it.
    #
    # Ask the server instead. A package wants publishing when the directory has
    # no copy of it, or when the copy up there was put before the build now
    # installed here. That is the same answer for the ordinary case and the
    # right one for the rest: an upload that failed, a run that died before it
    # got there, a directory cleared by hand. It is self-healing rather than
    # something -f has to be remembered for.
    #
    # Fetched whatever -f says, and kept on the unit: -f skips the comparison
    # below but not the listing, because the upload pass clears a package's
    # older versions before putting the new one and wants these same names to
    # do it. Reusing it there is also what keeps this to one connection a pair
    # rather than two.
    $remote = get-remotepackages "vcpkg/$(if ($unit_tk) { "$unit_triplet/$unit_tk" } else { $unit_triplet })"

    $unit | add-member -notepropertyname Remote -notepropertyvalue $remote -force

    if (-not $force_build) {
        # Read once per toolkit and kept. It used to need discarding whenever a
        # repair rebuilt something, because the repairs happened in this same
        # loop and a stamp read for an earlier triplet predated them -- which
        # left x86-mingw-static's curl put right locally and still multissl on
        # the server, reported as "already published and unchanged". Every
        # repair is through before this loop starts now, so whatever it reads
        # is current for the whole pass.
        if (-not $stamps.contains("$unit_tk")) { $stamps["$unit_tk"] = get-packagestamps }

        $built  = $stamps["$unit_tk"]
        $stale  = @()
        $fresh  = @()

        foreach ($pkg in @($unit.Packages)) {
            $key = "${pkg}:$unit_triplet"

            # No stamp means vcpkg has no record of installing it, which the
            # packing below would fail on anyway. Leave it in and let that
            # report it rather than quietly dropping it here.
            $when = if ($built.contains($key)) {
                        [datetime]::new([long]$built[$key], [datetimekind]::Utc).ToLocalTime()
                    } else { get-date }

            if (test-publishneeded $remote $pkg $when) { $fresh += $pkg } else { $stale += $pkg }
        }

        if ($stale) {
            $unchanged_count += $stale.count
            "Already published and unchanged for $unit_triplet$(if ($unit_tk) { " ($unit_tk)" }): $($stale -join ', ')"
        }

        $unit.Packages = @($fresh)
    }

    if (-not $unit.Packages) {
        "Nothing rebuilt for $unit_triplet$(if ($unit_tk) { " ($unit_tk)" }); nothing to pack."
        continue
    }

    $pkg_subdir = if ($unit_tk) { "$unit_triplet/$unit_tk" } else { $unit_triplet }

    ni -it dir $pkg_subdir -ea ignore | out-null

    $pkg_subdir_abs = join-path $stage_dir $pkg_subdir

    $unit.Packages | %{
        start-threadjob -throttlelimit $throttle -argumentlist $_ -scriptblock {
            param($_)
            # Held under another name: $_ is the error record inside the catch
            # below.
            $pkg       = $_
            $qualified = "${pkg}:$($using:unit_triplet)"
            import-module $using:binpkg_module
            set-location $using:pkg_subdir_abs
            "Packing $pkg for $($using:unit_triplet)$(if ($using:unit_tk) { " ($($using:unit_tk))" })..."
            try {
                vcpkg-mkpkg $qualified
            }
            catch {
                # A port that failed to build is not installed, so there is
                # nothing to package for it and vcpkg-mkpkg says so as a
                # terminating error -- which receive-job re-raises in the
                # parent, where erroractionpreference is stop, and one broken
                # port took the whole nightly with it. Skip that port instead:
                # the other packages for this triplet still get published, and
                # the previous version of this one stays up since nothing
                # replaces it.
                ri "${pkg}_*.zip" -fo -ea ignore
                ($using:pack_failures).Add($qualified)
                write-warning "skipping ${qualified}: packaging failed: $($_.exception.message)"
            }
        }
    } | receive-job -wait -autoremovejob
}

exit-buildenv

# The builds are done and the packages are made, so the ports tree is nobody's
# business now: let the hourly update have it back before the uploads, which
# take a while and do not touch it.
$vcpkg_tree_locks | %{ unlock-git $_.Lock }

# Packages sftp could not put, filled in by the upload jobs below.
$upload_failures = [System.Collections.Concurrent.ConcurrentBag[string]]::new()

# The pairs that were packed are the pairs to upload: a directory with packages
# in it is a directory to put.
foreach ($unit in @($pack_units.values | sort-object Toolkit, Triplet)) {
    $triplet        = $unit.Triplet
    $tk             = $unit.Toolkit
    $pkg_subdir     = if ($tk) { "$triplet/$tk" } else { $triplet }
    $remote_dir     = "vcpkg/$pkg_subdir"
    $pkg_subdir_abs = join-path $stage_dir $pkg_subdir

    # What is staged is what there is to put. Asking the directory rather than
    # the bookkeeping is the whole of it: a pair the run rebuilt nothing for
    # never had a directory made, and one whose packages all failed to pack has
    # an empty one, and neither is something to open a session for.
    #
    # gci on a directory that is not there is a terminating error under this
    # script's erroractionpreference, so getting this wrong does not skip one
    # pair, it abandons every pair after it: on 09-21 x86-windows-static took
    # the four v143 directories with it, seven triplets having already gone up.
    # Reading $unit.Packages here is what did that -- it says what the packing
    # pass was asked for, which is not the same as what it produced.
    #
    # Packages recorded against a pair with nothing on disk for them is that
    # disagreement, and it goes in the failures rather than passing quietly:
    # skipping the upload is right either way, but something not having been
    # packed that this loop expected is worth saying out loud.
    $zips = @(if (test-path -literalpath $pkg_subdir_abs) {
        gci -literalpath $pkg_subdir_abs -filter '*.zip'
    })

    if (-not $zips) {
        if ($unit.Packages) {
            $upload_failures.Add("$($unit.Packages -join ', ') ($remote_dir)")
            write-warning "nothing staged under $pkg_subdir_abs, so not uploading: $($unit.Packages -join ', ')"
        }

        continue
    }

    # What is up there already, so the put below can clear the older
    # versions of it first.
    #
    # sftp writes "Connected to ..." to stderr and "Changing to: ..." plus
    # the echoed prompt to stdout, so with stderr discarded two header lines
    # arrive rather than three -- and skipping three took the first file
    # with them. That is the alphabetically first port in the directory,
    # which therefore never looked present and never had its older versions
    # removed: x64-linux collected two alsa packages that way, and a
    # consumer offered a choice of two took neither.
    #
    # Match the names instead of counting what comes before them, and ask
    # for one per line so a short name cannot share one.
    #
    # In its own scope for the erroractionpreference: the banner is on
    # stderr, Windows PowerShell turns a native command's redirected stderr
    # into a NativeCommandError, and stop makes the first one terminating,
    # so saying hello would abort the upload pass. The 2>$null does not
    # avoid that on its own -- the record is raised before it is discarded
    # -- it only keeps the banner out of the names below.
    # The names the packing pass read off the server, so the put below can
    # clear the older versions of each first.
    #
    # convertfrom-sftplisting matches package names out of the listing rather than
    # skipping a fixed number of header lines, which is what the counting it
    # replaced got wrong: sftp writes two header lines with stderr discarded
    # and not three, so skipping three ate the alphabetically first package in
    # every directory. That one never looked present, never had its older
    # versions removed, and x64-linux collected two alsa packages that way --
    # a consumer offered a choice of two took neither.
    $existing_pkgs = @($unit.Remote.Keys)

    # One sftp session per chunk of packages rather than one per package.
    # Every connection is another chance at the teardown bug handled
    # below, and a triplet has dozens of packages, so a run was doing
    # dozens of connects and disconnects where three will do.
    $upload_throttle = 3
    $chunks = @()
    $chunk_size = [math]::max(1, [math]::ceiling($zips.count / $upload_throttle))

    for ($z = 0; $z -lt $zips.count; $z += $chunk_size) {
        $chunks += ,@($zips[$z..([math]::min($z + $chunk_size - 1, $zips.count - 1))])
    }

    $chunks | %{
        start-threadjob -throttlelimit $upload_throttle -argumentlist (,$_) -scriptblock {
            param($chunk)
            $rdir = $using:remote_dir

            # sftp reads this batch a line at a time, so write LF
            # whatever the builder: add-content ends lines the platform's
            # way, and a CR riding along on a put becomes part of the
            # remote file name. set-contentlf lives in the script scope,
            # which a thread job's runspace does not see, so write inline.
            $batch = new-temporaryfile
            $batch_lines = @()
            foreach ($zip in $chunk) {
                $zip_name = $zip.Name
                $pkg      = $zip_name -replace '^([^_]+).*', '$1'
                if ($pkg -in $using:existing_pkgs) {
                    # Leading "-" so sftp keeps going: one glob that
                    # matches nothing would otherwise abandon the rest of
                    # the chunk, which now holds other packages too.
                    $batch_lines += "-rm $rdir/${pkg}_*"
                }
                # Forward slashes, which every sftp reads as a path. MSYS2's
                # takes a backslash in a batch line as an escape and drops it
                # -- "C:sourcerepos.tmp..." -- and it is the sftp a run
                # started from a bash shell finds first; Windows' own
                # OpenSSH reads either.
                $batch_lines += "put `"$($zip.FullName -replace '\\','/')`" $rdir/$zip_name"
                $batch_lines += "chmod 664 $rdir/$zip_name"
            }

            [io.file]::WriteAllText($batch.FullName, (($batch_lines -join "`n") + "`n"))

            # sftp writes to stderr in the ordinary course of working: the
            # "Connected to ..." banner up front, and on disconnect it can
            # report "close - IO is still pending on closed socket", a
            # client-side Win32 OpenSSH bug (Win32-OpenSSH#1899) emitted
            # after the transfers with an exit status of 0. Windows
            # PowerShell turns a native command's redirected stderr into an
            # error record, which receive-job re-raises in the parent where
            # erroractionpreference stop then killed the whole run -- having
            # already uploaded the files.
            #
            # Capturing it is not what avoids that: 2>&1 and 2>$null both
            # raise the record before disposing of it, and what saves this
            # call is that a thread job's runspace starts at continue rather
            # than inheriting stop. Set it here so that is a decision and
            # not a default, and judge the upload by the exit status, which
            # is what actually says whether the puts worked.
            $erroractionpreference = 'continue'

            $sftp_out  = sftp -b $batch sftpuser@nightly.visualboyadvance-m.org:nightly.visualboyadvance-m.org/ 2>&1 | out-string
            $sftp_code = $LASTEXITCODE

            remove-item $batch

            if ($sftp_code -ne 0) {
                foreach ($zip in $chunk) {
                    ($using:upload_failures).Add("$($zip.Name) ($using:remote_dir)")
                }
                write-warning "sftp exited $sftp_code uploading to $rdir; these are not published: $(($chunk | % Name) -join ', ')`n$($sftp_out.trim())"
            }
            else {
                "Uploaded $($chunk.count) package(s) to $rdir."
            }
        }
    } | receive-job -wait -autoremovejob
}

# Server directories whose packages could not all be deleted.
$cleanup_failures = @()

# The server copies of what the run no longer wants.
#
# Deleted from what the server holds rather than from what was just removed
# here: a package that left this tree in some earlier run, by hand or by a
# removal of a dependency, stayed published all the same, and that is how the
# directories came to hold 58 packages no builder wanted. Asking each directory
# finds those too.
#
# One sftp session a directory, and plain rm rather than the upload's -rm: each
# name was in the listing moments ago, so one that will not go is worth the
# session stopping and the run saying so. The next run tries again.
foreach ($tk in @($orphan_scopes.keys)) {
    $scope = $orphan_scopes[$tk]

    foreach ($t in $scope.Triplets) {
        $remote_dir = "vcpkg/$(if ($tk) { "$t/$tk" } else { $t })"
        $remote     = get-remotepackages $remote_dir

        if (-not $remote.count) { continue }

        $keep = @($scope.Keep.keys | ?{ ($_ -split ':', 2)[1] -eq $t } | %{ ($_ -split ':', 2)[0] })

        $orphans = @(get-remoteorphans @($remote.keys) $keep $remote_dir)

        if (-not $orphans) { continue }

        # LF and forward slashes, for the reasons the upload batch above gives.
        $batch = new-temporaryfile

        [io.file]::WriteAllText($batch.FullName,
            ((@($orphans | %{ "rm $remote_dir/${_}_*" }) -join "`n") + "`n"))

        # In its own scope for the erroractionpreference, as get-remotepackages
        # is: sftp says hello on stderr.
        $sftp_out = & {
            $erroractionpreference = 'continue'

            sftp -b $batch.FullName sftpuser@nightly.visualboyadvance-m.org:nightly.visualboyadvance-m.org/ 2>&1 | out-string
        }
        $sftp_code = $LASTEXITCODE

        remove-item $batch

        if ($sftp_code -ne 0) {
            $cleanup_failures += $remote_dir
            write-warning ("sftp exited $sftp_code deleting from $remote_dir what nothing depends on " +
                           "($($orphans -join ', ')); some may still be there:`n$($sftp_out.trim())")
        }
        else {
            "Deleted $($orphans.count) package(s) nothing depends on from ${remote_dir}: $($orphans -join ', ')"
        }
    }
}

popd

ri -r -fo $stage_dir

# Skipped ports are only a warning in the job that hit them, thousands of lines
# back in the log by now, so say plainly at the end what did not get published.
if ($build_failures) {
    "WARNING: did not build, no package published: $((@($build_failures) | sort-object -unique) -join ', ')"
}

if ($pack_failures.count) {
    "WARNING: packaging skipped for: $((@($pack_failures) | sort-object -unique) -join ', ')"
}

if ($upload_failures.count) {
    "WARNING: failed to upload: $((@($upload_failures) | sort-object -unique) -join ', ')"
}

if ($cleanup_failures) {
    "WARNING: failed to delete what nothing depends on from: $($cleanup_failures -join ', ')"
}

if ($unchanged_count) {
    "INFO: $unchanged_count package(s) this run did not rebuild were left published as they are; -f repacks and reuploads everything."
}

# A run that built nothing it was asked for, packaged nothing or published
# nothing is not a successful one, whatever the warnings above said: those go
# by in the log and the exit status is what the task, the cron job and the next
# command in a `;` chain actually read. The run gets this far either way --
# stopping at the first failed port would cost every triplet behind it -- so
# the failures are counted here rather than thrown when they happen.
if ($build_failures -or $pack_failures.count -or $upload_failures.count -or $cleanup_failures) {
    write-error ("vcpkg upgrade failed: $((@($build_failures) | sort-object -unique).count) build, " +
                 "$((@($pack_failures) | sort-object -unique).count) packaging, " +
                 "$((@($upload_failures) | sort-object -unique).count) upload, " +
                 "$(@($cleanup_failures).count) server cleanup; see the WARNING lines above")

    exit 1
}

'INFO: vcpkg packages upgrade successful!'

# vim:sts=4 sw=4 et:
