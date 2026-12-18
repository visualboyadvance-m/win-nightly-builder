import-module -force "$psscriptroot/vbam-builder.psm1"

# Temporary files under the tree Defender excludes; see set-buildtemp.
set-buildtemp

# builder.yml's build-jobs.nightly, for vcpkg here and for ninja below; see
# set-buildjobs.
$build_jobs = set-buildjobs nightly

#$erroractionpreference = 'stop'
$progresspreference    = 'silentlycontinue'

$stage_dir = join-path $env:TEMP vbam-nightly-build

$force_build = $args | ?{ $_ -match '^--?f' }

$build_triplets = resolve-triplets @args | ?{
    ($_ -in 'x64-windows-static','x86-mingw-static','arm64-windows-static') -or
    ($_ -in (get-androidtriplets))
}

# Which checkout a triplet builds out of. Android gets one of its own: what
# decides whether there is anything to build is the checkout's HEAD against
# origin/master, and a run that builds then advances HEAD to match, so out of a
# shared checkout the first run to finish tells every later one that nothing
# changed -- an Android nightly following a Windows one would find its APKs
# perpetually stale and never rebuild them. Answered per triplet rather than
# once for the run, so a set holding both kinds gets both checkouts.
function get-tripletrepo($triplet) {
    join-path (get-reposroot) $(
	if ($triplet -in (get-androidtriplets)) { 'visualboyadvance-m-nightly-android' }
	else                                { 'visualboyadvance-m-nightly' }
    )
}

# The commit a checkout last built and published in full, kept inside its .git
# directory where no pull, reset or clean touches it. See where the plan reads
# it.
function get-lastbuiltfile($repo_path) {
    join-path $repo_path '.git/vbam-nightly-built'
}

function get-lastbuilt($repo_path) {
    $file = get-lastbuiltfile $repo_path

    if (test-path $file) {
	"$(gc $file -ea ignore | select -first 1)".trim()
    }
}

function set-lastbuilt($repo_path, [string]$commit) {
    set-content -encoding ascii (get-lastbuiltfile $repo_path) $commit
}

# On Windows this is the grep.exe from Git for Windows, spelled with the
# extension so it is not taken for a PowerShell command; elsewhere it is the
# binary's own path, resolved rather than named because a grep function in the
# profile shadows the name. -commandtype application is what skips that
# function, and the path it returns cannot be shadowed again at call time.
# Behind a variable because the Android builds run on Linux and macOS.
$grep = if ($iswindows) { 'grep.exe' } else {
    (get-command -commandtype application grep -ea stop | select -first 1).source
}

# Write date and time for beginning of check/build.
date

# What produced nothing publishable, and what went wrong for each: a triplet
# that would not build or stage, or a checkout that could not be fetched.
#
# A failure takes its own triplet out of the run and nothing else: the rest are
# still built, staged and published, since one broken toolchain should not cost
# a night's nightlies for every other architecture. What it must not do is pass
# unmentioned, so each one is named again at the end, where the run also stops
# calling itself successful.
#
# Declared before the plan is drawn up, because the first thing that can fail
# is the fetch the plan is drawn from.
$build_failures = @()

# What to build, as one entry per triplet naming the checkout it comes out of
# and whether that checkout has anything but translations to offer. Each
# checkout is fetched and asked once, however many triplets it carries.
$plan = @()

foreach ($repo_path in @($build_triplets | %{ get-tripletrepo $_ } | select -unique)) {
    $repo_name = split-path -leaf $repo_path
    $forced    = [bool]$force_build

    if (-not (test-path $repo_path)) {
	pushd (get-reposroot)

	git clone https://github.com/visualboyadvance-m/visualboyadvance-m.git $repo_name

	popd

	$forced = $true
    }

    # The lock covers the fetch, the decision made from what it brought in, and
    # the pull that acts on it. update-checkout is no use here: the pull is
    # conditional -- a run that finds nothing worth building leaves HEAD where
    # it is so the next one sees the change again -- and another run pulling in
    # between would decide this one's question for it.
    $repo_lock = lock-git $repo_path

    pushd $repo_path

    git fetch --all --prune

    # A fetch that fails leaves origin/master where it was, and the comparison
    # below then reads as "nothing new". When the disk filled on 2026-11-13
    # that is exactly what happened: "fatal: unable to write loose object file:
    # No space left on device", then "INFO: No changes to build", a line no
    # different from a quiet night's, and a nightly silently skipped. What this
    # checkout should have built cannot be known from here, so the run drops it
    # and says why.
    if ($LASTEXITCODE -ne 0) {
	$build_failures += "${repo_name}: git fetch exited $LASTEXITCODE"
	write-warning "${repo_name}: git fetch exited $LASTEXITCODE, skipping it"
	popd
	unlock-git $repo_lock
	continue
    }
    git submodule update --init --recursive
    git submodule update

    # Compared against the commit this checkout last built and published, not
    # against HEAD. The pull below moves HEAD before anything is compiled, so
    # with HEAD as the answer a run that died part way -- killed, rebooted, or
    # one whose triplets failed to build or upload -- left the next one
    # believing the commit had gone out: on 2026-12-04 a nightly stopped at
    # 12:34 and its successor said "No changes to build" with nothing
    # published. HEAD is the fallback for a checkout with no record yet, or one
    # whose recorded commit history no longer has.
    $base = $(git rev-parse --short HEAD)
    $built = get-lastbuilt $repo_path

    if ($built) {
	git cat-file -e "${built}^{commit}" 2>$null

	if ($LASTEXITCODE -eq 0) { $base = $built }
    }

    $current = $(git rev-parse --short origin/master)

    $sources_changed = $(
	git diff --name-only "${base}..${current}" `
	    | & $grep -cE 'cmake|CMake|\.(c|cpp|java|h|in|xrc|xml|rc|cmd|xpm|ico|icns|png|svg)$' `
    )

    $translations_changed = $(
	git diff --name-only "${base}..${current}" `
	    | & $grep -cE 'po/wxvbam/.*\.po$' `
    )

    # -f means build the lot, which is more than not skipping.
    #
    # $forced used to gate only the branch below that skips a checkout with
    # nothing worth building, and left this alone -- so a run forced against a
    # checkout whose only new commits touched .po files still took the
    # translations path: one triplet instead of the ones asked for,
    # TRANSLATIONS_ONLY=TRUE handed to cmake, and translations.zip as the only
    # artifact. Someone asking for a full build of a named triplet got a
    # translations build of whichever triplet happened to sort first.
    $translations_only = (-not $forced) -and `
			 ($sources_changed      -eq 0) -and `
			 ($translations_changed -gt 0)

    if ((-not $forced) -and `
	($sources_changed -eq 0) -and `
	(-not $translations_only)) {
	"INFO: No changes to build in ${repo_name}."
	popd
	unlock-git $repo_lock
	continue
    }

    if ($translations_only) {
	"INFO: Building translations.zip only in ${repo_name}."
    }

    git pull --rebase

    # What this run builds, recorded once everything from this checkout is
    # published.
    $commit = $(git rev-parse HEAD)

    popd

    unlock-git $repo_lock

    $repo_triplets = @($build_triplets | ?{ (get-tripletrepo $_) -eq $repo_path })

    # translations.zip does not depend on the architecture, so one build of it
    # is all a checkout needs however many triplets asked for it.
    if ($translations_only) {
	$repo_triplets = @($repo_triplets | select -first 1)
    }

    $plan += @($repo_triplets | %{
	@{ triplet = $_; repo = $repo_path; translations_only = $translations_only
	   commit = $commit; staged = @() }
    })
}

if (-not $plan) {
    'INFO: No changes to build.'
    return
}

# Held for as long as this run is compiling, so the daily vcpkg upgrade is not
# removing packages out of the installed tree while a build links against them.
#
# They overlap by design: the upgrade starts at 21:00 and the nightly at 23:00,
# and the upgrade regularly runs past midnight. It rebuilds wxwidgets one
# triplet at a time and `vcpkg upgrade` removes a package before it rebuilds
# it, so there is a window per triplet where the headers are simply not there.
# Both passes work through the triplets in much the same order, so the window
# lands on whichever sorts last: on 2026-10-09 the upgrade reached `Removing
# wxwidgets:arm64-windows-static` while this script was compiling against it,
# and 451 targets in, every wx include stopped resolving at once.
#
# The same locks vcpkg-daily.ps1 holds while it installs, and the ones
# update-repos.ps1 checks before pulling a checkout -- one answer to "is a run
# working out of this tree", asked by everything that would disturb one.
#
# Every tree, not just the default: x64-windows-static builds under v143 and so
# reads out of vcpkg-v143/installed, which locking the default checkout alone
# left exposed to exactly the above. get-vcpkgtrees fixes the order.
#
# Taken after the plan, so a night with nothing to build does not sit here
# waiting for an upgrade whose packages it was never going to touch. Eight
# hours because four was not enough -- the 2026-10-16 upgrade outlasted it and
# this script went ahead unlocked at 03:01 -- and lock-git warns and
# returns null rather than throwing when it times out, which leaves a timeout
# exactly where this script was before any of this: racing, but saying so.
#
# Only one direction. An upgrade starting while a nightly holds these asks
# without waiting and goes ahead regardless, by the semantics that task was
# given -- which would need a nightly still running at 21:00 the next evening
# to matter.
$vcpkg_tree_locks = @(get-vcpkgtrees | %{
    lock-git $_ -timeout_seconds 28800 -kind 'inuse'
})

"INFO: Build started on $(date)."
show-freespace (get-reposroot)

foreach ($item in $plan) {
    $triplet   = $item.triplet
    $build_dir = "$($item.repo)/build-$triplet"

    ri -r -fo  $build_dir -ea ignore
    ni -it dir $build_dir | out-null

    pushd $build_dir

    if ($triplet -match 'x64-windows') {
	enter-buildenv $triplet v143
    }
    else {
	enter-buildenv $triplet
    }

    $translations_only_str = if ($item.translations_only) `
	{ 'TRUE' } else { 'FALSE' };

    if ($triplet -in (get-androidtriplets)) {
	# The NDK toolchain file the vcpkg triplet chainloads selects the
	# compiler, so naming one here would only fight it. ANDROID_HOME and
	# ANDROID_NDK_HOME come from the environment; the project derives
	# ANDROID_ABI and the API level from the triplet.
	& cmake .. -DVCPKG_TARGET_TRIPLET="$triplet" -DCMAKE_BUILD_TYPE=Release -DUPSTREAM_RELEASE=TRUE `
		   -DTRANSLATIONS_ONLY="$translations_only_str" -DBUILD_TESTING=FALSE -DNIGHTLY_BUILD=TRUE `
		   -G Ninja
    }
    else {
	# The C and the C++ compiler are named separately because on mingw they
	# are not the same program. gcc compiles a .cpp happily but is not a
	# C++ driver: it does not link the C++ runtime, and it is the driver
	# that runs the LTO link for the Windows XP release build. cl is both.
	if ($triplet -match 'mingw') {
	    $c_compiler   = 'gcc'
	    $cxx_compiler = 'g++'
	}
	else {
	    $c_compiler   = (get-command cl).source
	    $cxx_compiler = $c_compiler
	}

	& cmake .. -DVCPKG_TARGET_TRIPLET="$triplet" -DCMAKE_BUILD_TYPE=Release -DUPSTREAM_RELEASE=TRUE `
		   -DTRANSLATIONS_ONLY="$translations_only_str" -DBUILD_TESTING=FALSE -DNIGHTLY_BUILD=TRUE `
		   -DCMAKE_C_COMPILER="$c_compiler" -DCMAKE_CXX_COMPILER="$cxx_compiler" `
		   -G Ninja
    }

    # cmake's own exit status, read before anything else can overwrite it.
    #
    # A configure that fails writes no build.ninja, and running ninja only when
    # that file is there turned a failed configure into a silent no-op: no
    # binary, an empty staging directory, nothing to upload, no upload left to
    # fail, and "Build successful!" at the end of it. The XP nightly went out
    # like that on 2026-09-30 having stopped at "Could NOT find Gettext".
    $configure_code = $LASTEXITCODE

    if ($configure_code -ne 0) {
	$build_failures += "${triplet}: cmake configure exited $configure_code"
	write-warning "${triplet}: cmake configure exited $configure_code, skipping it"
	$item.failed = $true
	popd
	continue
    }

    # A configure that claims success and leaves no build file behind is not a
    # state to run ninja from, and not one to publish from either.
    if (-not (test-path build.ninja)) {
	$build_failures += "${triplet}: cmake wrote no build.ninja"
	write-warning "${triplet}: cmake wrote no build.ninja, skipping it"
	$item.failed = $true
	popd
	continue
    }

    if ($build_jobs -gt 0) { ninja -j $build_jobs } else { ninja }

    if ($LASTEXITCODE -ne 0) {
	$build_failures += "${triplet}: ninja exited $LASTEXITCODE"
	write-warning "${triplet}: ninja exited $LASTEXITCODE, nothing to publish"
	$item.failed = $true
    }

    popd
}

exit-buildenv

# Nothing below this reads a vcpkg tree: what is left is staging the artifacts
# the builds produced and sending them up.
$vcpkg_tree_locks | %{ unlock-git $_ }

ri -r -fo  $stage_dir -ea ignore
ni -it dir $stage_dir | out-null

foreach ($item in $plan) {
    if ($item.failed) { continue }

    # The Android builds produce visualboyadvance-m-<ARCH_NAME>.apk, the native
    # ones a zip; either way the name the build chose is the name that gets
    # published.
    $artifacts = if     ($item.translations_only)             { 'translations.zip' }
		 elseif ($item.triplet -in (get-androidtriplets)) { '*.apk' }
		 else                                             { '*.zip' }

    # Resolved rather than copied blind. A build that reported success and left
    # nothing behind is the same silent hole as a configure that failed, and
    # copy-item saying "cannot find path" into a log nobody reads is not the
    # same as the run saying so at the end.
    $found = @(gci "$($item.repo)/build-$($item.triplet)/$artifacts" -ea ignore)

    if (-not $found) {
	$build_failures += "$($item.triplet): built, but left no $artifacts to publish"
	write-warning "$($item.triplet): built, but left no $artifacts to publish"
	$item.failed = $true
	continue
    }

    # A copy that cannot finish throws instead of writing an error record, so
    # nothing after it runs -- not the rest of the triplets, and not the report
    # naming them. On 2026-11-10 a full disk ended the run here, two triplets
    # into their own failures, and the only sign left was a stack trace. One
    # triplet that cannot be staged is no more fatal to the others than one
    # that cannot be built. -ea stop so that a failure which would only write
    # an error record ends up in the same place, rather than staging nothing
    # and leaving the upload to find out.
    try {
	cpi -fo $found $stage_dir -ea stop
    }
    catch {
	$build_failures += "$($item.triplet): could not stage ${artifacts}: $($_.exception.message)"
	write-warning "$($item.triplet): could not stage ${artifacts}: $($_.exception.message)"
	$item.failed = $true
	continue
    }

    $item.staged = @($found | %{ $_.name })
}

pushd $stage_dir

# sftp announces "Connected to ..." on stderr before it transfers anything.
# Windows PowerShell turns a native command's redirected stderr -- and the
# scheduled task's `*>>` redirects all of it -- into a NativeCommandError
# record, so every single upload wrapped that one line in a page of error
# formatting, and the day erroractionpreference stops being commented out at
# the top of this script it would abort the run outright.
#
# Redirecting is not the fix: 2>&1 and 2>$null both raise the record before
# disposing of it. Lowering the preference around the call is. That happens in
# a function so it is scoped and put back on the way out -- a foreach-object
# block would not do, it runs in the caller's scope and the setting would leak
# to the rest of the script. Everything sftp says that is worth reading --
# "Uploading ... to ...", "Changing mode on ..." -- is on stdout and still
# lands in the log; what is left to judge the upload by is the exit status,
# which the engine leaves in $LASTEXITCODE for the caller to read.
function send-file([string]$name) {
    $erroractionpreference = 'continue'

    ("put {0}`nchmod 664 {0}" -f $name) | sftp sftpuser@posixsh.org:nightly.visualboyadvance-m.org/ 2>$null
}

$upload_failures = @()

gci -n | %{
    send-file $_

    if ($LASTEXITCODE -ne 0) {
        $upload_failures += $_
        write-warning "sftp exited $LASTEXITCODE uploading ${_}: not published"
    }
}

popd

ri -r -fo $stage_dir

# A checkout's commit counts as built once every triplet planned from it built,
# staged and uploaded. Anything short of that leaves the record where it was,
# so the next run builds it again rather than finding nothing new.
foreach ($repo_path in @($plan | %{ $_.repo } | select -unique)) {
    $items = @($plan | ?{ $_.repo -eq $repo_path })

    $incomplete = @($items | ?{
	$_.failed -or @($_.staged | ?{ $_ -in $upload_failures }).count
    })

    if ($incomplete) {
	"INFO: $(split-path -leaf $repo_path): not everything was published; the next run builds it again."
	continue
    }

    set-lastbuilt $repo_path $items[0].commit
}

# Not "successful" when something did not go out: a nightly that says it
# published and did not is the one failure nobody goes looking for. The run
# carries on past a failed triplet, so by the time it gets here the log is
# mostly other triplets succeeding and the failure is thousands of lines back
# -- name every one of them again, and leave a non-zero status behind for
# whatever started the run.
if ($build_failures -or $upload_failures) {
    foreach ($failure in $build_failures) {
	write-warning "FAILED: $failure"
    }

    if ($upload_failures) {
	write-warning "FAILED: built but not published: $($upload_failures -join ', ')"
    }

    write-error ("nightly failed: $(@($build_failures).count) build, " +
		 "$(@($upload_failures).count) upload; see the FAILED lines above")

    exit 1
}

'INFO: Build successful!'
