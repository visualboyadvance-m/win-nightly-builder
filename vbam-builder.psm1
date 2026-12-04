[system.globalization.cultureinfo]::currentculture = 'en-US'

[console]::outputencoding = [console]::inputencoding = `
    $outputencoding = new-object system.text.utf8encoding

# Windows PowerShell does not have OS automatic variables.
if (-not (test-path variable:global:iswindows)) {
    $global:IsWindows = $false
    $global:IsLinux   = $false
    $global:IsMacOS   = $false

    if (get-command get-cimsession -ea ignore) {
        $global:IsWindows = $true
    }
    elseif (test-path /System/Library/Extensions) {
        $global:IsMacOS   = $true
    }
    else {
        $global:IsLinux   = $true
    }
}

# Every variable at this scope is read as $script:NAME from the functions
# below, never as $NAME. Variable names are case insensitive, and a function
# of this module's reads an unqualified name out of the scope of whichever of
# its own functions called it, so a $triplets or a $dep_ports held anywhere
# down that chain is what such a read gives back in place of the module's own.
# A caller outside the module cannot do it -- a module has a session state of
# its own -- and no parameter here is named after one of these any more, the
# two that were being $run_triplets and $for_triplets now. The qualification
# is the half of it that a later parameter name cannot undo.
$ROOT           = $(if ($iswindows) { if ((hostname) -match '^win[-_]?builder') { '' } else { $env:USERPROFILE } } else { $env:HOME })

$REPOS_ROOT     = $ROOT + '/source/repos'

# The ports the binary packages are built from, and the features they are built
# with. The features have to be the ones VCPKG_DEPS in the emulator's top-level
# CMakeLists.txt asks for: nothing in a package's name records which features
# went into it, so a consumer that asks for one this list did not build gets a
# package silently short of it, and one that asks for a port whose defaults
# this list turned off ([core]) rebuilds it from source to add them. Ports
# named here and not there are the other way round -- extra features on things
# wxWidgets only pulls in transitively -- and cost the consumer nothing.
#
# Nothing is named here merely to keep it upgraded. x264, x265 and openssl
# were, and tiff and vulkan-headers on Linux: vcpkg upgrade rebuilds the
# packages it is given and their dependents, never their already-installed
# dependencies, so a port that only ever arrived transitively stayed at
# whatever version first got installed -- x265 sat at 4.1 while the overlay was
# at 4.3, and each overlay bump rebuilt ffmpeg against the stale copy.
# vcpkg-daily.ps1 now takes every out-of-date package out before it builds
# anything (see remove-stalepackages), and install --recurse brings a missing
# dependency back at the current version, so they come back current unnamed --
# and are packaged and published all the same, the packing step taking
# everything installed rather than the names on this list.
#
# What the emulator links out of Qt, named outright instead of taking vcpkg's
# default feature set. `core` is the token that turns the defaults off; every
# other name here has to earn its place.
#
# src/qt/CMakeLists.txt asks find_package for Core, Gui, Widgets, OpenGL,
# OpenGLWidgets, Network and PrintSupport; src/wx wants Core, Gui, Widgets,
# PrintSupport and, under ENABLE_GLES, OpenGLWidgets. PrintSupport has no
# feature of its own -- it arrives with widgets -- and OpenGLWidgets arrives
# with opengl. freetype, harfbuzz, png and jpeg are what draws that GUI's text
# and icons; pcre2, doubleconversion, thread and async-io are QtCore's own.
#
# What is deliberately not here, each checked against the source first:
#
#   sql, sql-sqlite, sql-psql  the emulator opens no database. sql-psql is also
#                              how libpq got into the graph, and libpq does not
#                              compile under the clang the mingw triplets use:
#                              PostgreSQL maps sigsetjmp onto __builtin_setjmp,
#                              whose void** argument clang 16 and later reject
#                              outright rather than warn about.
#   testlib                    Qt6::Test appears in one comment and nowhere else.
#   concurrent, dnslookup      no QtConcurrent, QFuture or QDnsLookup anywhere.
#   sessionmanager             no QSessionManager. Linux takes it anyway, under
#                              xcb-sm, which asks for it by name.
#   openssl, brotli            the only sockets are the plain QTcpSocket of the
#                              GDB remote and the link cable. No TLS, no
#                              QNetworkAccessManager, so nothing to decompress.
#   zstd                       nothing compresses a resource with it.
#   icu                        a very large port Qt wants for collation that
#                              nothing here asks for -- and the one that cannot
#                              cross-build to i686 at all; see $XP_SKIP_PORTS.
$QT_FEATURES = 'core','gui','widgets','opengl','network','thread','freetype','harfbuzz','png','jpeg','pcre2','doubleconversion','async-io'

# The set before any host's desktop additions, and what Android is built from.
# $COMMON_DEP_PORTS exists for the same reason and a few lines further down:
# Android is a cross target, and what a host adds for its own desktop is not
# merely useless there but unbuildable -- an Android Qt asked for xcb and
# fontconfig is a Qt asked to draw through an X server the device has not got.
$COMMON_QT_FEATURES = $QT_FEATURES

# The platform's own additions, named here for the same reason the rest is:
# vcpkg rejects a feature whose platform expression excludes the triplet, so
# each of these can only be asked for where it applies. windeployqt is what
# puts the Qt DLLs beside the executable; the X11 and fontconfig set is how Qt
# opens a window on Linux at all, and leaving it out builds a Qt that cannot.
if ($iswindows) {
    $QT_FEATURES += 'windeployqt'
}
elseif ($islinux) {
    $QT_FEATURES += 'dbus','egl','fontconfig','xcb','xcb-sm','xcb-xlib','xrender'
}

# qtbase and qttools are what ENABLE_QT adds to VCPKG_DEPS -- the Qt 6
# frontend's whole dependency, with qttools there for lrelease and lupdate --
# and qttools is named bare because that is how the emulator asks for it. They
# were built for the Android triplets alone until now, wxQt being the wx
# backend there, which left every desktop triplet with no package to restore:
# a build with ENABLE_QT=ON found no Qt for its triplet and compiled one from
# source before it could start.
#
# They go ahead of wxwidgets rather than at the end because the Android list is
# built from this one and wx links Qt on that target; see the ordering note in
# vcpkg-daily.ps1, which installs and upgrades these in the order given.
#
# qtbase is named with its features rather than bare, and $QT_FEATURES just
# above is where they are chosen and why.
#
# curl and expat are the online updater's libraries: expat parses the appcast
# and curl is its HTTP client where the OS's own is not used. The emulator
# names expat for every target and curl only for the XP triplet, Android and
# Linux: on the other Windows triplets and on macOS wxSparkle downloads
# through wxWebRequest or the OS itself (WinHTTP, NSURLSession), and
# get-depports takes curl back out of their lists. What a triplet stops
# asking for is removed from the trees and the server by the orphan pass in
# vcpkg-daily.ps1 -- curl, and the openssl that came in under it.
#
# curl asks for [core,openssl]: one TLS backend, rather than a backend added
# to the port's defaults. Naming a feature does not displace them, and curl's
# default feature is ssl, which resolves to sspi -- schannel -- on Windows, so
# curl[openssl] had compiled both backends into every Windows package and left
# curl's own ordering to pick between them. core turns the defaults off.
#
# OpenSSL is also what the XP triplet needs, the one that cannot take
# schannel at all: XP's stops at TLS 1.0 and SHA-1 certificates, so a curl
# built on it reaches nothing on today's web. OpenSSL brings its own TLS, and
# wxSparkle gives it the CA certificates it embeds.
$DEP_PORTS      = echo zlib bzip2 'liblzma[tools]' lua pthreads 'curl[core,openssl]' expat 'sdl3[vulkan,libusb]' faudio gettext-libintl "qtbase[$($QT_FEATURES -join ',')]" qttools nanosvg 'wxwidgets[core]' openal-soft 'ffmpeg[x264,x265]'

# Ports the XP target never gets, whatever the rest of the host list holds.
#
# Qt 6 requires Windows 10 1809 or later -- no version of it has ever run on
# XP -- so a Qt package built for this triplet could not be used by anything,
# and that alone is the reason this list exists.
#
# It could not be built either, which is how the problem announced itself.
# qtbase took icu among its default features, and vcpkg's icu port cannot
# reach i686 from an x86_64 host: its configure stops at "Cross compiling but
# no --with-cross-build option specified", the port withholding that option on
# purpose for a mingw target on a Windows host, because the Windows pkgdata
# writes paths mingw's bash does not read. Moving qtbase and qttools into the
# common list on 2026-11-12 asked for them here for the first time, and every
# daily between then and 2026-11-17 failed on them. That half is history now:
# icu is not in $QT_FEATURES, so nothing asks i686 to build it.
$XP_SKIP_PORTS  = 'qtbase','qttools'

# Ports the Windows triplets other than XP's and the macOS ones never get: the
# updater's HTTP client, which they have from wxWebRequest or the OS. See the
# note above $DEP_PORTS.
$NO_CURL_PORTS  = 'curl'

# The set before any host's desktop additions. $ANDROID_DEP_PORTS is built from
# this rather than from $DEP_PORTS, which by then carries GTK, X11 and friends.
$COMMON_DEP_PORTS = $DEP_PORTS

if ($islinux) {
    $DEP_PORTS  = @('gtk3[wayland]') + $DEP_PORTS
}

if ($iswindows) {
    $DEP_PORTS  = @('vulkan') + $DEP_PORTS
} elseif ($islinux) {
    # vulkan-headers is not named although the loader needs a matching one --
    # 1.4.357 headers under a 1.4.363 loader fail its CMake -- for the reason
    # the note above $DEP_PORTS gives.
    $DEP_PORTS  = @('vulkan') + @('vulkan-loader[wayland,xlib,xcb]') + $DEP_PORTS
} elseif ($ismacos) {
    $DEP_PORTS  = @('vulkan-headers') + @('moltenvk') + $DEP_PORTS
}

$DEP_PORT_NAMES = $DEP_PORTS -replace '\[[^\]]+\]',''

# Android is a cross target, not a host, and the desktop pieces the host list
# adds above are not merely useless in an APK but unbuildable: both gtk3 and
# vulkan-loader declare `supports: !android`, and asking for them anyway --
# which --allow-unsupported does -- drags the whole X11 stack behind them for a
# triplet that has no X server. The vulkan port is fine: it gates the loader on
# !android by itself, leaving the headers, which is all the NDK needs.
#
# Qt used to be the other direction, named here and nowhere else. It is in the
# common list now, for the desktop Qt frontend, and Android takes it from there
# -- wxQt is still the wx backend on this target, and the target's copy is
# still what gets the *host* Qt built, since vcpkg records qtbase:<host> as a
# host dependency of qtbase:*-android and both moc and androiddeployqt run on
# the build machine.
#
# SDL3 drops its libusb feature here: on Android the HID backend is the Java one
# under org/libsdl/app, which the APK carries itself, and the feature only turns
# on SDL_HIDAPI_LIBUSB. The port is not platform-gated, so asking for it builds
# libusb for a target that never links it.
#
# Qt is swapped the same way, and for the same kind of reason. This target
# draws through GLES rather than desktop GL, so it wants egl and gles2; it
# links no QTcpSocket, so network goes. concurrent is left unnamed although
# the Android build has it: the port asks for qtbase[concurrent,thread] of
# itself on this platform, so naming it would only repeat the port.
#
# testlib is here although the emulator links no QTest: wxQt does. Its CMake
# asks find_package for Qt6 Test, which wxUIActionSimulator is built on, and
# the wxwidgets port does not declare a qtbase dependency to say so. Trimming
# testlib out of the Android set made wxwidgets fail on every Android triplet
# whose Qt was rebuilt trimmed.
#
# Built from $COMMON_QT_FEATURES, never from $QT_FEATURES: by here the latter
# carries whatever the running host added for its own desktop -- windeployqt
# on Windows, the X11 and fontconfig set on Linux -- and Android wants none of
# it. Taking the wrong one asked an Android Qt for xcb, and for egl twice.
$ANDROID_QT_FEATURES = @($COMMON_QT_FEATURES | ?{ $_ -ne 'network' }) +
                       @('egl', 'gles2', 'testlib')

$ANDROID_DEP_PORTS = @('vulkan') +
                     ($COMMON_DEP_PORTS `
                         -replace '^sdl3\[.*\]$', 'sdl3[vulkan]' `
                         -replace '^qtbase\[.*\]$', "qtbase[$($ANDROID_QT_FEATURES -join ',')]")

$ANDROID_DEP_PORT_NAMES = $ANDROID_DEP_PORTS -replace '\[[^\]]+\]',''

# Build tooling, wanted on the machine doing the building and nowhere else.
# glslang[tools] is the glslangValidator and spirv-remap executables. The
# emulator's shaders are compiled during its build, by a binary that has to run
# on the build machine, so what a cross target wants is the *host* copy -- a
# target-architecture build of it is a compiler the builder cannot run, and on
# Android a shader compiler shipped in an APK that nothing would execute.
# Naming it here is what gets it built and published for every host triplet the
# platform defines, so a consumer restoring the packages finds the tools sitting
# there instead of compiling glslang from source.
#
# The [tools] feature is the whole point of asking for it: the libraries arrive
# transitively under the ports that link them, and only this feature installs
# the executables.
$HOST_DEP_PORTS = @('glslang[tools]')

$HOST_DEP_PORT_NAMES = $HOST_DEP_PORTS -replace '\[[^\]]+\]',''

# Every port name any list can name, for validating --packages/--skip-packages.
$ALL_DEP_PORT_NAMES = @($DEP_PORT_NAMES) + @($ANDROID_DEP_PORT_NAMES) + @($HOST_DEP_PORT_NAMES) |
                      select-object -unique

$TRIPLETS       = if ($iswindows) {
		      'x86-mingw-static','x64-mingw-static',(echo x64 x86 arm64 | %{ "$_-windows" } | %{ $_,"$_-static" }) | echo
		  } elseif ($islinux) {
		      # Native only: vcpkg's linux triplets name a target architecture
		      # but no toolchain, so building the other one would need a cross
		      # compiler and a full sysroot. Build whichever the host already is.
		      if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'Arm64') {
			  'arm64-linux'
		      } else {
			  'x64-linux'
		      }
		  } elseif ($ismacos) {
		      'x64-osx','arm64-osx'
		  }

# One per APK published on https://nightly.visualboyadvance-m.org/ --
# visualboyadvance-m-{arm64,arm,x86_64,x86,riscv64}.apk.  These are cross
# builds, only set up on Linux and macOS, and they roughly double the work, so
# they are opt-in via --android rather than part of $TRIPLETS.
$ANDROID_TRIPLETS = 'arm64-android','arm-neon-android','x64-android','x86-android','riscv64-android'

# The toolkits beside the default one. Each gets a vcpkg tree of its own next to
# the default checkout -- v143 installs into vcpkg-v143 beside it -- so
# this is also the list get-vcpkgtrees builds the lock set from, and the two
# must not be able to disagree about what trees exist.
$TOOLKITS       = @('v143')

# The triplets that can host a build on this platform: the plain OS ones, with
# neither -static nor mingw, which are the triplets vcpkg builds host tools
# for. On Windows that is every architecture's own machine -- x64-windows,
# x86-windows, arm64-windows -- and not only the one this builder happens to
# run on, since an Android build can be hosted on any of them.
$HOST_TRIPLETS = @($TRIPLETS | ?{ $_ -match '^[^-]+-(windows|linux|osx)$' })

if ($iswindows) {
    $git_bin_dir   = '/progra~1/git/cmd'
    $cmake_bin_dir = '/progra~1/cmake/bin'

    if ((test-path $git_bin_dir)   -and ($env:Path -notmatch '[/\\]git[/\\]cmd')) {
        $env:Path += ';' + (resolve-path $git_bin_dir).path
    }

    if ((test-path $cmake_bin_dir) -and ($env:Path -notmatch '[/\\]cmake[/\\]bin')) {
        $env:Path = (resolve-path $cmake_bin_dir).path + ';' + $env:Path
    }
}

if (-not $env:VCPKG_ROOT) {
    $env:VCPKG_ROOT = join-path $REPOS_ROOT vcpkg
}

set-alias -force vcpkg (join-path $env:VCPKG_ROOT $(if ($iswindows) { 'vcpkg.exe' } else { 'vcpkg' }))

# Point TEMP and TMP at a directory under the source tree, for this process
# and everything it starts.
#
# Defender has C:\source\repos and C:\msys64 excluded, and was still busy
# through every build: what a build writes outside the trees goes to TEMP --
# gcc's and lto1's .s and .o for every LTO partition, cl's and link's
# temporaries, the zips the daily packs, 400 MB of qtbase among them, which
# Defender opens up and scans member by member, and the nightly's staging.
# Excluding TEMP itself would also stop it scanning what downloads and
# installers leave there, which is what it is most for. A directory of the
# builder's own under the tree that is already excluded keeps the build's
# files out and everything else in.
#
# Called at the top of a build script rather than when the module loads, so
# that an interactive session importing the module keeps its own TEMP.
function set-buildtemp {
    if (-not $iswindows) { return }

    $dir = join-path $script:REPOS_ROOT '.tmp'

    if (-not (test-path $dir)) { ni -it dir $dir -force | out-null }

    $env:TEMP = $env:TMP = (resolve-path $dir).providerpath
}

# Run vcpkg without letting a progress line abort the caller.
#
# Windows PowerShell -- what the scheduled tasks run -- turns a native
# command's redirected stderr into a NativeCommandError record, and the tasks
# redirect all of it with `*>>`, so under an erroractionpreference of stop
# anything vcpkg says on stderr is terminating however harmless it is. "note:
# waiting to take filesystem lock..." ended a nightly after fifty-four lines of
# log, with nothing built and nothing uploaded, because another vcpkg happened
# to be holding the tree.
#
# Redirecting does not help: 2>&1 and 2>$null both raise the record before
# disposing of it. Lowering the preference does, and a function is where it can
# be lowered without leaking -- a foreach-object block runs in the caller's
# scope and would leave the setting behind. What is left to judge a run by is
# the exit status, which the engine leaves in $LASTEXITCODE for the caller.
function invoke-vcpkg {
    $erroractionpreference = 'continue'

    vcpkg @args
}

# Run git without letting a progress line abort the caller.
#
# The same shape as invoke-vcpkg above and the same reason. git reports what it
# does on stderr -- "From github.com:..." on a fetch that brought something in,
# "To github.com:..." and the ref update on every successful push -- Windows
# PowerShell turns a native command's redirected stderr into an error record,
# and the caller's erroractionpreference of stop makes the first one
# terminating. The 2026-09-20 nightly died ten seconds in exactly there, on the
# overlay pull, having built and published nothing: another builder had pushed
# that day's ffmpeg commits, so for once the pull had something to say.
#
# Setting the preference is only half of it. At continue the record is not
# terminating, but it is still a record, so the log gets six lines of
# CategoryInfo and FullyQualifiedErrorId wrapped around one line of "From
# github.com:microsoft/vcpkg" -- which is how the nightly fetch has looked
# every run since 09-14. Piping 2>&1 through a string conversion flattens the
# records back into the plain lines git wrote, so what git said is kept and
# the framing around it goes.
#
# 2>$null would silence it just as well at continue, and --quiet would stop
# git saying it at all, but both throw the fetch summary away with the noise,
# and it is worth having in the log. Neither of those helps a caller left at
# stop, either: the record is raised before the redirection discards it, which
# is the trap the sftp upload in vcpkg-daily.ps1 documents. Only --quiet
# escapes that, by leaving nothing on stderr to make a record from -- and this
# function's own preference is what makes the difference here.
#
# $lastexitcode is what says whether git worked; the pipe does not disturb it.
function invoke-git {
    $erroractionpreference = 'continue'

    git @args 2>&1 | %{ "$_" }
}

# The overlay repo, used on every platform.
$OVERLAY_PORTS  = join-path $REPOS_ROOT vcpkg-overlay

if (-not $env:VCPKG_OVERLAY_PORTS) {
    $env:VCPKG_OVERLAY_PORTS = $OVERLAY_PORTS
}

# The overlay's triplets directory holds riscv64-android, which vcpkg itself has
# no triplet for.  On Windows enter-buildenv points VCPKG_OVERLAY_TRIPLETS at a
# per-toolkit directory instead, so leave it alone there.
if ((-not $iswindows) -and (-not $env:VCPKG_OVERLAY_TRIPLETS)) {
    $env:VCPKG_OVERLAY_TRIPLETS = join-path $OVERLAY_PORTS 'triplets/community'
}

if (($islinux -or $ismacos) -and (-not $env:TEMP)) { $env:TEMP = '/tmp' }

$path_sep = [system.io.path]::pathseparator

$script:saved_env = [ordered]@{}

function save-env {
    $script:saved_env.clear()

    gci env: | %{ $script:saved_env[$_.name] = $_.value }
}

function restore-env {
    if (-not $script:saved_env.count) { return }

    ri -force env:*

    $script:saved_env.getenumerator() | %{
	si -path env:$($_.key) -value $_.value
    }
}

$script:vsenv_state = $null
$script:vsenv_vcpkg_in_path = $null

if ($iswindows) {
    # Load VS env only once.
    :OUTER foreach ($vs_year in '18','2022','2019','2017') {
        foreach ($vs_type in 'preview','buildtools','community') {
            foreach ($x86 in '',' (x86)') {
                $vs_path="/program files${x86}/microsoft visual studio/${vs_year}/${vs_type}/common7/tools"

                if (test-path $vs_path) {
                    break OUTER
                }
                else {
                    $vs_path=$null
                }
            }
        }
    }

    if ($vs_path) {
        $default_arch = $env:PROCESSOR_ARCHITECTURE.tolower()
        $vcvarsall = resolve-path "$vs_path/../../VC/Auxiliary/Build/vcvarsall.bat"

        function set-vsenv {
            param($arch, $toolkit, [switch]$unload)

            # These are semicolon-separated list vars that vcvarsall prepends to.
            $list_vars = 'PATH','INCLUDE','LIB','LIBPATH','EXTERNAL_INCLUDE'

            # Capture current list var values BEFORE unloading.  For
            # LIB/INCLUDE/LIBPATH this preserves user additions (e.g. vcpkg)
            # that were appended after the previous set-vsenv call.
            $pre_unload = @{}
            foreach ($lv in $list_vars) {
                $pre_unload[$lv] = (get-item -literalpath "env:$lv" -ea ignore).value
            }

            # Grab the record of what vcvarsall added last session before we clear state.
            $prev_additions = if ($script:vsenv_state) { $script:vsenv_state.vcvarsall_additions } else { $null }

            # Regex matching VS/SDK/WinKits/.NET/.NET-adjacent PATH entries added by
            # vcvarsall, used to strip the inherited PATH when starting a new shell
            # that already has a set-vsenv'd PATH from its parent process, and to strip
            # any that are left in PATH when unloading.
            $vs_strip_re = '[/\\]Microsoft Visual Studio[/\\]|[/\\]Microsoft SDKs[/\\]|[/\\]Windows Kits[/\\](?:[^/\\]+[/\\](?:bin|lib|include|UnionMetadata|References)[/\\]|NETFXSDK[/\\])|[/\\]Microsoft\.NET[/\\]|[/\\]HTML Help Workshop'

            # Unload previous set-vsenv state.
            if ($script:vsenv_state) {
                # Restore PATH and list vars (INCLUDE, LIB, LIBPATH).
                $script:vsenv_state.saved_lists.getenumerator() | %{
                    # For PATH subtract what vcvarsall added instead of
                    # restoring the saved baseline, which would also discard
                    # entries added to PATH since. Also strip any VS entries
                    # that are not in the record, e.g. ones inherited from a
                    # parent shell.
                    if ($_.key -ieq 'PATH' -and $prev_additions -and
                        $prev_additions['PATH']) {

                        $added = $prev_additions['PATH']

                        $env:Path = (($env:Path -split $script:path_sep |
                            %{ $_.trim() } | ?{
                                $_ -and $_ -inotmatch $vs_strip_re -and
                                    -not $added[$_.trimend('/\')]
                            }) -join $script:path_sep)
                    }
                    elseif ($null -ne $_.value) {
                        set-item -literalpath "env:$($_.key)" $_.value
                    } else {
                        remove-item -literalpath "env:$($_.key)" -ea ignore
                    }
                }

                # Restore previous env var values.
                $script:vsenv_state.vars.getenumerator() | %{
                    if ($null -ne $_.value) {
                        set-item -literalpath "env:$($_.key)" $_.value
                    } else {
                        remove-item -literalpath "env:$($_.key)" -ea ignore
                    }
                }

                $script:vsenv_state = $null
            }

            if ($unload) { return }

            # Strip stale VCPKG_ROOT from PATH if it changed since last set-vsenv
            # call — must happen before $post_unload_path AND before vcvarsall
            # (which inherits $env:Path) so neither sees the old entry.
            $vcpkg_root_trimmed = if ($env:VCPKG_ROOT) { $env:VCPKG_ROOT.trimend('/\') } else { $null }
            if ($script:vsenv_vcpkg_in_path -and $vcpkg_root_trimmed -and
                $script:vsenv_vcpkg_in_path -ine $vcpkg_root_trimmed) {
                $env:Path = ($env:Path -split $script:path_sep | ?{
                    $_.trim().trimend('/\') -ine $script:vsenv_vcpkg_in_path
                }) -join $script:path_sep
            }

            # PATH baseline: strip VS-adjacent entries, normalize and dedup.
            $post_unload_dedup = @{}
            $post_unload_path = ($env:Path -split $script:path_sep | %{ $_.trim().trimend('/\') } | ?{
                $_ -and $_ -inotmatch $vs_strip_re -and -not $post_unload_dedup[$_] -and ($post_unload_dedup[$_] = $true)
            }) -join $script:path_sep

            # Ensure VCPKG_ROOT is in the baseline so -unload preserves it.
            if ($vcpkg_root_trimmed -and -not $post_unload_dedup[$vcpkg_root_trimmed]) {
                $post_unload_path += $script:path_sep + $vcpkg_root_trimmed
            }
            $script:vsenv_vcpkg_in_path = $vcpkg_root_trimmed

            if (-not $arch) { $arch = $script:default_arch }

            # Normalize x64/amd64 synonyms before comparing to default_arch.
            $canon_arch = if ($arch -ieq 'x64') { 'amd64' }
                          elseif ($arch -ieq 'amd64') { 'x64' }
                          else { $arch }

            $vcvars_args = @($(if ($canon_arch -ieq $script:default_arch -or $arch -ieq $script:default_arch) {
                $arch
            } else {
                "${script:default_arch}_${arch}"
            }))

            if ($toolkit) {
                # Convert vXYZ (e.g. v143, v145) to an exact installed MSVC version.
                # vcvarsall -vcvars_ver needs a numeric prefix. VS2022 ships v143 as both
                # MSVC 14.3x and 14.4x, so "14.3" would silently miss 14.4x installs.
                # We scan VC\Tools\MSVC\ for the latest version in the expected range.
                if ($toolkit -match '^v(\d{2})(\d+)$') {
                    $tk_major = [int]$matches[1]  # 14
                    $tk_gen   = [int]$matches[2]  # 3 for v143
                    $lower = $tk_gen * 10       # v143 → 30
                    $upper = $tk_gen * 10 + 20  # v143 → 50 (exclusive)
                    $msvc_base = (resolve-path (join-path (split-path $script:vcvarsall.path -parent) '../../Tools/MSVC') -ea ignore).path
                    $best = if ($msvc_base) {
                        get-childitem $msvc_base -directory |
                            ?{ $_.name -match '^(\d+)\.(\d+)\.' -and
                               [int]$matches[1] -eq $tk_major -and
                               [int]$matches[2] -ge $lower -and
                               [int]$matches[2] -lt $upper } |
                            sort name | select -last 1
                    }
                    $toolkit = if ($best) { $best.name } else { "$tk_major.$tk_gen" }
                }
                $vcvars_args += "-vcvars_ver=$toolkit"
            }

            $saved_vcpkg_root = $env:VCPKG_ROOT

            $list_vars | ?{ $_ -ine 'PATH' } | %{ remove-item -literalpath "env:$_" -ea ignore }

            $vcvars_cmd = "$script:vcvarsall $($vcvars_args -join ' ')"
            write-verbose "set-vsenv: $vcvars_cmd"

            $output = cmd /c "`"$script:vcvarsall`" $($vcvars_args -join ' ') && set" 2>&1

            if ($lastexitcode) {
                write-error "vcvarsall.bat failed with exit code $lastexitcode" -ea stop
            }

            # Print vcvarsall banner/status lines (not VAR=value lines) as verbose.
            $output | ?{ $_ -and $_ -notmatch '^[A-Za-z_][A-Za-z_0-9]*=' } | %{
                write-verbose "vcvarsall: $_"
            }

            # saved_lists is the clean baseline restored on next unload.
            # PATH: use post-unload (no VS entries).
            # LIB/INCLUDE/LIBPATH: start from pre-unload (which has user additions
            # like vcpkg), then subtract what vcvarsall added last time so that
            # arch-specific VS/WinKits entries don't carry over across arch switches.
            $saved_lists = @{}
            $saved_lists['PATH'] = $post_unload_path
            foreach ($lv in $list_vars | ?{ $_ -ine 'PATH' }) {
                $val = $pre_unload[$lv]
                $saved_lists[$lv] = if ($val -and $prev_additions -and $prev_additions[$lv]) {
                    $added = $prev_additions[$lv]
                    $clean = $val -split $script:path_sep | %{ $_.trim().trimend('/\') } | ?{
                        $_ -and -not $added[$_]
                    }
                    if ($clean) { $clean -join $script:path_sep }
                } else {
                    $val
                }
            }

            # Rewrite vcpkg LIB/INCLUDE entries to the target architecture.
            # e.g. .../installed/x64-windows-static/lib -> .../arm64-windows-static/lib
            if ($env:VCPKG_ROOT) {
                $vcpkg_arch     = if ($arch -iin @('x64', 'amd64')) { 'x64' } else { $arch }
                $vcpkg_root_norm = ($env:VCPKG_ROOT -replace '[/\\]+', '\').trimend('\')
                $vcpkg_root_re   = [regex]::Escape($vcpkg_root_norm)
                foreach ($lv in @('LIB', 'INCLUDE')) {
                    $val = $saved_lists[$lv]
                    if (-not $val) { continue }
                    $saved_lists[$lv] = ($val -split $script:path_sep | %{
                        $e = $_ -replace '[/\\]+', '\'
                        if ($e -imatch "^${vcpkg_root_re}\\installed\\[^\\]+-windows(-static)?\\(lib|include)$") {
                            "$env:VCPKG_ROOT/installed/${vcpkg_arch}-windows$($matches[1])/$($matches[2])"
                        } else { $_ }
                    }) -join $script:path_sep
                }
            }

            $state = @{
                saved_lists         = $saved_lists
                vars                = @{}
                vcvarsall_additions = @{}
            }

            $output | ?{ $_ -match '^([^=]+)=(.*)$' } | %{
                $name  = $matches[1]
                $value = $matches[2]

                if ($list_vars -icontains $name) {
                    # Record everything vcvarsall outputs for LIB/INCLUDE/LIBPATH so
                    # the next call can subtract these arch-specific entries from pre_unload.
                    if ($name -ine 'PATH') {
                        $vc_set = @{}
                        $value -split $script:path_sep | %{
                            $n = ($_ -replace '[/\\]{2,}', '\').trim().trimend('\')
                            if ($n) { $vc_set[$n] = $true }
                        }
                        $state.vcvarsall_additions[$name] = $vc_set
                    }

                    $saved = $state.saved_lists[$name]
                    # saved is the user baseline; split into entries for merging.
                    # Strip VS/SDK/WinKits/.NET paths that may have leaked in.
                    $saved_entries = @($saved -split $script:path_sep | %{ $_.trim().trimend('/\') } | ?{
                        $_ -and $_ -inotmatch $vs_strip_re
                    })
                    # Build a set of all saved entry identities: both resolved path and
                    # raw string, so deduplication works whether or not the directory
                    # exists.  Entries are pre-normalized (trimmed, no trailing slash).
                    $seen = @{}
                    $saved_entries | %{
                        $rp = (resolve-path $_ -ea ignore).path
                        if ($rp) { $seen[$rp.trim().trimend('/\')] = $true }
                        $seen[$_] = $true
                    }
                    $new_entries = @($value -split $script:path_sep | %{ ($_ -replace '[/\\]{2,}', '\').trim().trimend('/\') } | ?{
                        if (-not $_) { return $false }
                        $rp    = (resolve-path $_ -ea ignore).path
                        $check = if ($rp) { $rp.trim().trimend('/\') } else { $_ }
                        -not $seen[$check]
                    })
                    # Replace VS-bundled vcpkg (...\VC\vcpkg) with $env:VCPKG_ROOT.
                    if ($name -ieq 'PATH' -and $env:VCPKG_ROOT) {
                        $new_entries = @($new_entries | %{
                            if ($_ -imatch '[/\\]VC[/\\]vcpkg$') { $env:VCPKG_ROOT } else { $_ }
                        })
                    }
                    if ($name -ieq 'PATH') {
                        # Record the entries appended to PATH, so the unload
                        # above can subtract exactly these on the next call.
                        # VCPKG_ROOT is part of the baseline, not an addition.
                        $vc_set = @{}
                        $new_entries | ?{ $_ -ine $vcpkg_root_trimmed } | %{
                            $n = $_.trim().trimend('/\')
                            if ($n) { $vc_set[$n] = $true }
                        }
                        $state.vcvarsall_additions['PATH'] = $vc_set
                    }
                    # PATH: append VS entries after base entries.
                    # LIB/INCLUDE/LIBPATH: VS entries first, user additions after.
                    $all_entries = if ($name -ieq 'PATH') {
                        @($saved_entries) + @($new_entries)
                    } else {
                        @($new_entries) + @($saved_entries)
                    }
                    # Final deduplication pass (first occurrence wins).
                    $dedup_seen = @{}
                    $all_entries = @($all_entries | ?{ -not $dedup_seen[$_] -and ($dedup_seen[$_] = $true) })
                    if ($all_entries) {
                        set-item -literalpath "env:$name" ($all_entries -join $script:path_sep)
                    }
                }
                elseif ($name -like '__VSCMD_PREINIT_*') {
                    # vcvarsall records pre-call values of VS vars as __VSCMD_PREINIT_*
                    # when it finds them already set (e.g. inherited from a parent shell).
                    # set-vsenv manages its own state so these are unnecessary; discard them.
                    remove-item -literalpath "env:$name" -ea ignore
                }
                elseif ($name -ine 'VCPKG_ROOT') {
                    # VCPKG_ROOT is managed separately via $saved_vcpkg_root; excluding it
                    # here prevents the unload phase from clobbering it between set-vsenv calls.
                    $current = (get-item -literalpath "env:$name" -ea ignore).value

                    # `set` lists the whole environment, not just what vcvarsall
                    # changed, and what it merely passed through is the caller's,
                    # not something to put back on the next call. Recording those
                    # too made every variable the caller sets before calling this
                    # one revert to its value of the previous call: enter-buildenv
                    # points VCPKG_OVERLAY_TRIPLETS at triplets-v143 and then calls
                    # this, which put back the triplets-default of the pass before,
                    # so every v143 package was built with the newest toolset.
                    if ($current -ceq $value) { return }

                    $state.vars[$name] = $current
                    set-item -literalpath "env:$name" $value
                }
            }

            if ($saved_vcpkg_root) {
                $env:VCPKG_ROOT = $saved_vcpkg_root
            }

            if ($toolkit -and -not $env:VCToolsVersion) {
                write-warning "set-vsenv: toolset '$toolkit' was not selected by vcvarsall. Run with -verbose to see vcvarsall output."
            }

            $script:vsenv_state = $state
        }
    }
}

# vcpkg-list and vcpkg-mkpkg live in their own repo.
# enter-buildenv pulls them in, once per session.
# One updater per checkout at a time.
#
# The tasks overlap by design -- update-repos runs on the hour, the nightlies
# at 23:00, the vcpkg upgrade at 21:00 -- and a manual run lands wherever it
# lands, so two of them regularly work on the same checkout at once. git locks
# refs/remotes/origin/<branch>, so the loser of that race reports "unable to
# update local ref". FETCH_HEAD has no lock on it at all: two fetches interleave
# their writes, git pull then finds more than one line in it that is not marked
# not-for-merge, and refuses with "fatal: Cannot rebase onto multiple branches".
# Nothing is damaged, but the run that lost the race does not get the update it
# asked for, and says so in a page of error formatting.
#
# A lock file rather than a named mutex: a Global\ mutex wants a privilege a
# non-elevated manual run has not got, and Windows releases an exclusively
# opened file when the process holding it exits, so a nightly killed mid-fetch
# cannot wedge every run after it.
#
# Keyed on the resolved path, so two spellings of one checkout share a lock, and
# kept in TEMP, which is per-user and therefore the same directory for the tasks
# -- they run as this user under s4u -- and for a manual run.
# The lock files this session has made, for remove-gitlocks below to clear out.
$script:git_lock_files = [System.Collections.Generic.HashSet[string]]::new(
    [StringComparer]::OrdinalIgnoreCase)

# $kind names which lock is wanted, and two of them exist.
#
# "git" is the default and the original: held across one git operation, so two
# runs cannot fetch the same checkout at once.
#
# "inuse" is held by a run across everything it does with a checkout, which for
# a nightly is hours. update-repos pulls the vcpkg tree every hour, and a pull
# landing mid-run moves the ports underneath it: a host tool that was current
# when update-hosttools looked is stale an hour later, and the next install
# that wants it rebuilds it and every dependent across every triplet in one
# plan, under whichever environment that pass happens to have. That is how
# ffmpeg:x86-mingw-static came out built with cl.exe on 09-22.
#
# The two must not be the same lock. A run holding "git" for its whole duration
# would block its own update-vcpkg, which takes "git" for each pull it makes.
#
# A timeout of 0 or less asks once and gives up, which is what a caller wanting
# to skip a busy checkout rather than wait out a nightly passes.
# Where a checkout's lock of the given kind lives. One definition, so that
# test-gitlock below and lock-git cannot disagree about it.
function get-gitlockpath([string]$path, [string]$kind = 'git') {
    $full = $(if ($resolved = resolve-path $path -ea ignore) { $resolved.path } else { $path })
    $key  = $full.Replace('/', '\').TrimEnd('\').ToLower()
    $hash = [BitConverter]::ToString(
	[Security.Cryptography.SHA256]::Create().ComputeHash(
	    [Text.Encoding]::UTF8.GetBytes($key))).Replace('-', '').Substring(0, 16)


    join-path ([IO.Path]::GetTempPath()) "vbam-$kind-$hash.lock"
}

# Whether this process is already holding that lock, so it never goes asking
# for one it has and waits on itself.
function test-gitlock([string]$path, [string]$kind = 'git') {
    $script:git_lock_files.Contains((get-gitlockpath $path $kind))
}

function lock-git([string]$path, [int]$timeout_seconds = 1800, [string]$kind = 'git') {
    $full      = $(if ($resolved = resolve-path $path -ea ignore) { $resolved.path } else { $path })
    $lock_path = get-gitlockpath $path $kind
    $deadline  = (get-date).AddSeconds($timeout_seconds)
    $waited    = $false

    while ($true) {
	try {
	    $lock = [IO.File]::Open($lock_path, [IO.FileMode]::OpenOrCreate,
				    [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)

	    [void]$script:git_lock_files.Add($lock_path)

	    return $lock
	}
	catch [IO.IOException] {
	    # Asked not to wait: the caller has somewhere else to be, and a
	    # warning about it would be one an hourly task repeats all night.
	    if ($timeout_seconds -le 0) { return $null }

	    # Waiting for ever is worse than racing: a nightly that never
	    # finishes would take every run after it down with it.
	    if ((get-date) -ge $deadline) {
		write-warning "waited $timeout_seconds s for another run to finish with $full, going ahead without the lock"
		return $null
	    }

	    if (-not $waited) {
		$waited = $true
		write-warning "another run is working on $full, waiting for it to finish..."
	    }

	    start-sleep -milliseconds 500
	}
    }
}

# Every vcpkg tree this builder installs into: the default checkout and one
# beside it per toolkit.
#
# A build reads headers and libraries out of installed/ under one of these, and
# `vcpkg upgrade` removes a package before it rebuilds it, so a run compiling
# against a tree another run is installing into can watch its includes vanish
# mid-link -- which is what happened to arm64-windows-static on 2026-10-09.
# Locking the default tree alone left x64-windows-static exposed to the same
# thing, that one building under v143.
#
# Always in the same order, so two runs asking for the whole set take them in
# the same sequence and cannot each end up holding what the other waits for.
function get-vcpkgtrees() {
    $root = join-path $script:REPOS_ROOT vcpkg

    @($root) + @($script:TOOLKITS | ?{ $_ } | sort-object | %{ "$root-$_" })
}

# Below this many gigabytes free, a run says so before it starts.
#
# Not a limit anyone chose by measuring: it is a few times what one night's
# builds need, picked so the warning comes while there is still room to act.
$LOW_DISK_GB = 50

# Free space on the volume holding $path, in gigabytes, or $null where the
# question cannot be answered -- a path on no volume this process can see, or
# a platform where DriveInfo declines. A caller that cannot get a number
# carries on: this is here to explain a failure, never to cause one.
function get-freespace([string]$path) {
    try {
	$root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($path))

	if (-not $root) { return $null }

	$drive = [IO.DriveInfo]::new($root)

	# A volume that is not there answers 0 bytes free rather than throwing,
	# and 0 would read as a disk about to fill instead of a question with no
	# answer -- a warning on every run, about nothing.
	if (-not $drive.IsReady) { return $null }

	[math]::Round($drive.AvailableFreeSpace / 1GB, 1)
    }
    catch {
	$null
    }
}

# One line in the log saying how much room there is, and a warning when there
# is little.
#
# A disk that fills does not announce itself. It surfaces as whatever the next
# write happened to be -- a linker saying "final link failed", a git fetch that
# wrote no object and so found nothing new, a copy into the staging directory
# that threw -- each of them looking like a fault in the thing that reported
# it. Between 2026-11-10 and 2026-11-14 that cost five nights of nightlies, a
# half-applied checkout in the vcpkg tree and four days of x86 and arm64
# builds, and nothing in any log said "the disk is full" until someone went
# looking. So every run now records the number it started with.
function show-freespace([string]$path) {
    $free = get-freespace $path

    if ($null -eq $free) { return }

    "INFO: $free GB free on $([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($path)))"

    if ($free -lt $script:LOW_DISK_GB) {
	write-warning ("only $free GB free, under the $script:LOW_DISK_GB GB this expects to " +
		       "have room to work in; a run that fills the disk fails in " +
		       "whatever it was writing at the time, which is rarely where " +
		       "the problem is")
    }
}

function unlock-git($lock) {
    if (-not $lock) { return }

    $lock_file = $lock.Name

    $lock.Dispose()

    # Where the lock files actually get cleared: releasing is the one point
    # that is reached on every path, the callers all releasing in a finally.
    # remove-gitlocks below is a sweep for what a caller did not get to.
    #
    # Deleting is safe only because the handle is opened with FileShare.None:
    # Windows refuses to delete a file another process still holds open, so the
    # delete can succeed only while nobody has the lock. A waiter that took it
    # between the Dispose above and this line keeps it, and the delete fails --
    # which is the right outcome, hence -ea ignore. If it could delete a held
    # lock, the next caller would create a fresh file of the same name and come
    # away holding a second exclusive lock on the same checkout.
    remove-item $lock_file -force -ea ignore

    [void]$script:git_lock_files.Remove($lock_file)
}

# The sweep for locks unlock-git did not get to, on the same terms: a
# delete that fails is a lock somebody else is holding, which is the one to
# leave alone.
function remove-gitlocks {
    foreach ($lock_file in @($script:git_lock_files)) {
        remove-item $lock_file -force -ea ignore

        if (-not (test-path $lock_file)) { [void]$script:git_lock_files.Remove($lock_file) }
    }
}

# remove-module, which is also what an import-module -force does to the copy it
# replaces. It is the only teardown hook that runs: PowerShell.Exiting and
# AppDomain.ProcessExit were both tried here and neither fires for
# `powershell.exe -File` or `-Command`, which is how every task starts, so
# nothing runs at the end of a run and unlock-git has to do the work.
# Nothing runs if the process is killed either, and nothing can -- what is left
# behind is an empty file the next run opens again, so the cost of that is nil.
$ExecutionContext.SessionState.Module.OnRemove = { remove-gitlocks }

# Bring a checkout up to date, cloning it first if it is not there, with the
# lock above held for the whole of it so that two runs queue instead of racing.
#
# Only a clean master checkout is touched. A rebase onto a dirty tree fails
# anyway, and a checkout parked on another branch is somebody working in it, not
# something to drag forward underneath them.
#
# Callers that need a wider critical section than one update -- build-nightly
# decides whether to build from what the fetch brought in and only then pulls,
# and the wxwidgets bump commits and pushes -- take lock-git themselves.
function update-checkout {
    param(
	[parameter(mandatory)][string]$path,
	[string]$origin,
	[switch]$submodules
    )

    # git says everything it does on stderr, "From github.com:..." included, and
    # Windows PowerShell turns a native command's redirected stderr into a
    # NativeCommandError that erroractionpreference stop makes terminating. See
    # invoke-vcpkg above. The exit status is what says whether git worked.
    #
    # Belt and braces now that the calls below go through invoke-git, which sets
    # the same preference and flattens the record back into the line git wrote
    # rather than leaving the log to wrap it in CategoryInfo. Left here for the
    # git that gets added next without anyone thinking about stderr.
    #
    # The two exceptions are the rev-parse and the status below, whose output
    # is read rather than logged. invoke-git merges stderr into what it returns,
    # which is the last thing either wants: a stray warning would be taken for
    # the branch name, and the [-1] on the rev-parse is there because that has
    # happened.
    $erroractionpreference = 'continue'

    $lock = lock-git $path

    try {
	if (-not (test-path $path)) {
	    if (-not $origin) {
		write-warning "no checkout at $path and no origin to clone it from"
		return
	    }

	    $parent = split-path -parent $path

	    if ($parent -and -not (test-path $parent)) { ni -it dir $parent -force | out-null }

	    invoke-git clone $origin $path

	    if ($lastexitcode -ne 0) {
		write-warning "cloning $origin into ${path}: git exited $lastexitcode"
		return
	    }
	}

	pushd $path

	try {
	    # A directory that is there with no repository in it gets adopted
	    # rather than cloned over the top, which is how a toolkit tree made
	    # by hand picks up its history.
	    if (-not (test-path .git)) {
		if (-not $origin) {
		    write-warning "no repository in $path and no origin to point one at"
		    return
		}

		invoke-git init
		invoke-git remote add origin $origin
		invoke-git fetch --all --prune
		invoke-git reset --hard origin/master
		invoke-git branch --set-upstream-to=origin/master master
	    }

	    # Last line, so a stray warning from git cannot be mistaken for the branch.
	    $branch = @(git rev-parse --abbrev-ref HEAD)[-1]

	    if ($branch -ne 'master') {
		write-warning "Skipping '$path', on branch '$branch' rather than 'master'."
		return
	    }

	    if (git status --porcelain) {
		write-warning "Skipping '$path', working tree is not clean."
		return
	    }

	    invoke-git fetch --all --prune
	    invoke-git pull --rebase

	    if ($lastexitcode -ne 0) {
		write-warning "Updating '$path' failed, git pull exited with $lastexitcode."
		return
	    }

	    if ($submodules) {
		invoke-git submodule update --init --recursive
		invoke-git submodule update
	    }
	}
	finally { popd }
    }
    finally { unlock-git $lock }
}
function update-binpkgmodule {
    update-checkout "$script:REPOS_ROOT/vcpkg-binpkg-prototype" `
	-origin git@github.com:rkitover/vcpkg-binpkg-prototype

    import-module -global -force "$script:REPOS_ROOT/vcpkg-binpkg-prototype/vcpkg-binpkg.psm1"
}

# Whether bootstrap could replace the exe if it were run. Absent is writable:
# putting it there for the first time is what a bootstrap is for.
function test-vcpkgwritable([string]$vcpkg_dir) {
    $exe = join-path $vcpkg_dir $(if ($iswindows) { 'vcpkg.exe' } else { 'vcpkg' })

    if (-not (test-path $exe)) { return $true }

    try {
        $handle = [IO.File]::Open($exe, [IO.FileMode]::Open,
                                  [IO.FileAccess]::Write, [IO.FileShare]::None)
        $handle.Dispose()

        $true
    }
    catch { $false }
}

function update-vcpkg([alias('tk')][string]$toolkit = '') {
    # bootstrap-vcpkg's download chatter goes to stderr; see invoke-vcpkg above. A
    # tree that cannot be bootstrapped is not a reason to abandon the run, the
    # exe already on disk still builds. The checkouts look after themselves --
    # update-checkout relaxes the preference of its own.
    $erroractionpreference = 'continue'

    $vcpkg_dir = if ($toolkit) { $env:VCPKG_ROOT.TrimEnd('/\') + "-$toolkit" } else { $env:VCPKG_ROOT }

    # A checkout another run is building out of is left exactly where it is.
    #
    # Pulling moves the ports tree under that run: a host tool current when it
    # looked goes stale mid-build, and the next install wanting it drags every
    # dependent across every triplet into one plan, under whichever environment
    # that pass happens to have. Not being able to take the lock is the answer
    # rather than something to wait out -- waiting only moves the tree later in
    # their build instead of earlier.
    #
    # Asked for and let go rather than held: holding it for the length of a
    # build is what the caller does. This process holding it already is the
    # ordinary case, and must not be made to queue behind itself.
    if (test-gitlock $vcpkg_dir 'inuse') {
        $may_update = $true
    }
    else {
        $probe      = lock-git $vcpkg_dir -timeout_seconds 0 -kind 'inuse'
        $may_update = [bool]$probe

        unlock-git $probe
    }

    if ($may_update) {
        update-checkout $vcpkg_dir -origin git@github.com:microsoft/vcpkg
    }
    else {
        write-warning "another run is building out of $vcpkg_dir; leaving it at the commit it has"
    }

    # bootstrap replaces vcpkg.exe, and it cannot while another run is using
    # that tree: Windows holds a running executable's image open, and a
    # bootstrap already in flight has the file open to write it. The download
    # then fails on a file it cannot open and says so in a page of error
    # formatting, having interrupted nothing but itself. Ask whether the file
    # can be written before trying, and leave the bootstrap to the run that can.
    if (test-vcpkgwritable $vcpkg_dir) {
        pushd $vcpkg_dir

        if ($iswindows) { ./bootstrap-vcpkg.bat }
        else            { ./bootstrap-vcpkg.sh }

        popd
    }
    else {
        write-warning "vcpkg in $vcpkg_dir is in use, leaving the bootstrap to the run that has it"
    }

    if (-not $islinux) {
        update-checkout $env:VCPKG_OVERLAY_PORTS `
            -origin git@github.com:visualboyadvance-m/vcpkg-overlay
    }
}

$script:current_arch      = $null
$script:current_toolchain = $null
$script:current_toolkit   = $null
$script:updated_toolkits  = @{}
$script:updated_binpkg    = $false

function update-vcpkgroot([string]$old_root, [string]$new_root) {
    # Both scopes. The global one is what the scripts see; the module's own is
    # what the functions in this file resolve, and they do not see the global
    # one, so rebinding only there left everything inside the module running
    # whichever exe was bound at import. Under a toolkit that is not merely the
    # wrong binary but the wrong tree: vcpkg detects its root from where it
    # sits, says it is "ignoring mismatched VCPKG_ROOT environment value
    # C:\source\repos\vcpkg-v143", and reads ports and installed packages from
    # the default checkout instead of v143's.
    $vcpkg_exe = join-path $new_root $(if ($iswindows) { 'vcpkg.exe' } else { 'vcpkg' })

    set-alias -force -scope global vcpkg $vcpkg_exe
    set-alias -force -scope script vcpkg $vcpkg_exe

    if (-not $old_root -or $old_root -ieq $new_root) { return }

    $old_re = [regex]::Escape(($old_root -replace '[/\\]+', '\').trimend('\'))

    foreach ($lv in 'LIB', 'INCLUDE') {
        $val = (get-item -literalpath "env:$lv" -ea ignore).value
        if (-not $val) { continue }
        set-item -literalpath "env:$lv" (
            ($val -split $script:path_sep | %{
                $e = $_ -replace '[/\\]+', '\'
                if ($e -imatch "^${old_re}(?=[/\\])") { $new_root + ($e -replace "^${old_re}", '') }
                else { $_ }
            }) -join $script:path_sep
        )
    }
}

function enter-buildenv([alias('t')][string]$triplet, [alias('tk')][string]$toolkit = '') {
    # Before the early return below: the packaging commands are wanted on every
    # platform, and off Windows this is the only part of the setup that runs.
    if (-not $script:updated_binpkg) {
        $script:updated_binpkg = $true
        update-binpkgmodule
    }

    if (-not $iswindows) { return }

    $triplet -match '^([^-]+)-([^-]+)' | out-null
    $arch      = $matches[1]
    $toolchain = $matches[2]

    if (-not $script:updated_toolkits[$toolkit]) {
        $script:updated_toolkits[$toolkit] = $true
        update-vcpkg $toolkit
    }

    if (($arch -eq $script:current_arch) -and ($toolchain -eq $script:current_toolchain) -and ($toolkit -eq $script:current_toolkit)) { return }

    $script:current_arch      = $arch
    $script:current_toolchain = $toolchain
    $script:current_toolkit   = $toolkit

    restore-env
    save-env

    $old_vcpkg_root = $env:VCPKG_ROOT
    if ($toolkit) { $env:VCPKG_ROOT = $env:VCPKG_ROOT.TrimEnd('/\') + "-$toolkit" }
    update-vcpkgroot $old_vcpkg_root $env:VCPKG_ROOT

    # Each toolkit's directory holds a triplet that pins its toolset; the
    # default one's holds the arm64 pair, which name the newest toolset that
    # has an ARM64 compiler in it rather than letting vcpkg take the newest
    # there is. Both directories override only the triplets they name and the
    # rest come from the vcpkg tree as before.
    $env:VCPKG_OVERLAY_TRIPLETS = $env:VCPKG_OVERLAY_PORTS +
        $(if ($toolkit) { "/triplets-$toolkit" } else { '/triplets-default' })

    if ($triplet -match 'mingw') {
	if ($arch -eq 'x86') {
	    $env:Path = 'c:/msys64/mingw32/bin;' + $env:Path
	}
	elseif ($arch -eq 'x64') {
	    $env:Path = 'c:/msys64/clang64/bin;' + $env:Path
	}
    }
    else { # MSVC
	set-vsenv $arch $toolkit
    }
}

function exit-buildenv {
    $old_vcpkg_root = $env:VCPKG_ROOT
    restore-env
    update-vcpkgroot $old_vcpkg_root $env:VCPKG_ROOT
    $script:vsenv_state       = $null
    $script:current_arch      = $null
    $script:current_toolchain = $null
    $script:current_toolkit   = $null
    $script:updated_toolkits.clear()
    # $script:updated_binpkg is deliberately not reset: an imported module is
    # not part of the environment restore-env puts back, so a later
    # enter-buildenv would only re-clone and re-import what is already here.
}

# The triplets a run is for: the ones its arguments name, or the platform's own
# list when they name none, with the host triplet moved to the front.
#
# Resolve rather than get, because what comes back is worked out -- the
# arguments are read, --toolkit and --android decide what the set means, and
# every triplet in it is checked against what this platform builds -- rather
# than looked up.
function resolve-triplets {
    if ($myinvocation.expectinginput) { $args = @($input) }

    $toolkit     = ''
    $android     = $false
    $triplet_args = @()
    for ($i = 0; $i -lt $args.count; $i++) {
        if     ($args[$i] -match '^--?android$')                             { $android = $true }
        elseif ($args[$i] -match '^--?toolkit=(.+)')                         { $toolkit = $matches[1] }
        elseif ($args[$i] -match '^--?toolkit$'  -and $i+1 -lt $args.count) { $toolkit = $args[++$i] }
        elseif ($args[$i] -match '^--?triplets?=(.+)')                       { $triplet_args = @($matches[1] -split '[,\s]+' | ?{ $_ }) }
        elseif ($args[$i] -match '^--?triplets?$') {
            while ($i+1 -lt $args.count -and $args[$i+1] -notmatch '^-') { $triplet_args += $args[++$i] -split '[,\s]+' | ?{ $_ } }
        }
        # -f/--force is the callers' own: vcpkg-daily.ps1 and build-nightly.ps1
        # each read it off their $args and then forward the lot here, so accept
        # and ignore it rather than making every caller filter it out first.
        elseif ($args[$i] -match '^--?f(orce)?$')                            { }
        else {
            # Anything else is a mistake, not something to drop. This loop used
            # to ignore what it did not recognize, so "--tolkit v143" left the
            # toolkit unset and every x86/x64 Windows triplet kept its default
            # pair -- the run built both toolsets, twice the work asked for,
            # and said nothing about why.
            write-error ("resolve-triplets: unknown argument '" + $args[$i] + "'; expected --triplets, --toolkit, --android or --force") -ea stop
        }
    }

    $requested_triplets = $triplet_args | %{ $_.tolower() } | %{
        if ($_ -match '^(x[86][64]|arm64)$') {
            "$_-windows-static"
        }
        elseif ($_ -match '^(x[86]|[64])-mingw$') {
            "$_-mingw-static"
        }
        else {
            $_
        }
    } | select -unique

    # Which triplets a toolkit other than the default is defined for. The
    # filter just below and the assignment further down both need to agree on
    # that, so say it once.
    $toolkit_triplet_re = '^x(64|86)-windows(-static)?$'

    if (-not $requested_triplets) {
        # --toolkit on its own means "the triplets that toolkit is for", not
        # "all of them, built with it". A mingw or arm64 triplet has no v143
        # to select, and building one under a toolkit that does not apply to
        # it is never what was meant.
        $requested_triplets = if ($toolkit) {
            @($script:TRIPLETS | ?{ $_ -match $toolkit_triplet_re })
        } else {
            $script:TRIPLETS
        }
    }

    if ($android) {
        if (-not ($islinux -or $ismacos)) {
            write-error 'the Android triplets are only built on Linux and macOS' -ea stop
        }

        $requested_triplets = @($requested_triplets) + @($script:ANDROID_TRIPLETS) | select -unique
    }

    # The host triplet goes first, whatever order it was named in.
    #
    # A cross build takes part of itself from the host -- moc, rcc and
    # androiddeployqt run on the build machine, so qtbase:<host> is a host
    # dependency of qtbase:<target> -- and vcpkg installs a host dependency
    # with the port's *default* features, not with anything $DEP_PORTS says.
    # install then treats a package as satisfied once one of that name is
    # installed for the triplet, never comparing features, so whichever pass
    # reaches the host copy first decides what it holds until someone removes
    # it by hand.
    #
    # Built after the two mingw passes, as it was, qtbase:x64-windows came out
    # with the entire default feature set -- icu, libpq, openssl, testlib --
    # and the trimmed request on its own pass read as already installed and
    # changed nothing. Built first, the list's own spec is what lands, and the
    # cross passes find it there and leave it alone.
    $host_t = get-hosttriplet

    if ("$host_t" -in @($requested_triplets)) {
	$requested_triplets = @($host_t) + @($requested_triplets | ?{ $_ -ne $host_t })
    }

    # Every triplet actually about to be built has to support the toolkit that
    # was asked for. Naming one that does not is a mistake worth stopping on
    # rather than building under a toolkit that means nothing to it: only the
    # default list is filtered above, on the grounds that naming triplets says
    # which are wanted, so this is where an explicit --triplets gets checked.
    if ($toolkit) {
        $unsupported = @($requested_triplets | ?{ $_ -notmatch $toolkit_triplet_re })

        if ($unsupported) {
            write-error ("resolve-triplets: toolkit '" + $toolkit + "' does not apply to: " + ($unsupported -join ', ')) -ea stop
        }
    }

    foreach ($t in $requested_triplets) {
        $tks = if ($toolkit) {
            @($toolkit)
        } elseif ($t -match $toolkit_triplet_re) {
            @('') + $script:TOOLKITS
        } else {
            @('')
        }
        $obj = [PSCustomObject]@{ Triplet = $t; Toolkits = $tks }
        $obj | add-member -membertype scriptmethod -name ToString -value { $this.Triplet } -force
        $obj
    }
}

# The port list a triplet wants: Android takes the cross list, everything else
# the host's own, the XP target the host's own without libusb or Qt, and the
# other Windows triplets and macOS the host's own without curl.
# Callers pass the triplet object or its name.
#
# libusb arrives as SDL3's libusb feature and nothing else asks for it. It
# imports CancelIoEx and the condition variable API statically, all four of
# them Vista or later, and a static import of a function the system has not got
# stops the binary loading at all rather than failing when it is called -- so
# the XP build died on startup naming CancelIoEx. They are the only
# Vista-or-later imports in the whole link. Without the feature SDL keeps its
# native Windows HID backend, so the raw USB path goes and controller support
# stays.
#
# The emulator's own CMakeLists drops it for the same triplet, from
# VBAM_TARGET_WINXP. Both have to agree: this list is what the builder
# pre-builds and publishes, and that one is what a build asks vcpkg for.
function get-depports([alias('t')][string]$triplet = '') {
    if ($triplet -match '-android$') { return $script:ANDROID_DEP_PORTS }

    if ($triplet -match '^x86-mingw') {
	$ports = $script:DEP_PORTS -replace '^sdl3\[.*\]$', 'sdl3[vulkan]'

	# Matched on the port name alone: the list holds names, and an entry here
	# may carry a feature set -- qtbase does -- which would never equal one.
	return @($ports | ?{ ($_ -replace '\[[^\]]+\]','') -notin $script:XP_SKIP_PORTS })
    }

    # The other Windows triplets and macOS have no curl: the updater downloads
    # through wxWebRequest or the OS there. See the note above $DEP_PORTS.
    if ($triplet -match '-(windows|mingw|osx)') {
	return @($script:DEP_PORTS | ?{ ($_ -replace '\[[^\]]+\]','') -notin $script:NO_CURL_PORTS })
    }

    $script:DEP_PORTS
}

# The host tooling a triplet wants: $HOST_DEP_PORTS for a triplet that can host
# a build, nothing for anything else. A target triplet -- -static, mingw,
# android -- gets none of it: the tools run on the builder, which is the host
# triplet's copy, and building them for the target would be building a compiler
# for the wrong machine. Kept apart from get-depports because that list is what
# a build *links*, which every triplet needs a copy of.
function get-hostdepports([alias('t')][string]$triplet = '') {
    if ("$triplet" -in $script:HOST_TRIPLETS) { $script:HOST_DEP_PORTS } else { @() }
}

# Plans already read, keyed by triplet, host triplet and the tree they came
# from. See get-hostports below.
$script:host_plans = @{}

# vcpkg's own install plan for one triplet, as the lines vcpkg prints it in,
# worked out without building anything.
#
# Every reader of a plan goes through here, so the overlay triplets, the empty
# install root and the caching are settled in one place rather than once per
# caller.
#
# A triplet vcpkg cannot plan is a warning and an empty plan, not the end of a
# nightly: riscv64-android is the one that can go missing. A caller that needs
# the plan to be right about something decides for itself what to do without
# one -- repair-corefeatures leaves every feature set alone rather than
# narrow one on a guess.
function get-installplan([alias('t')][string]$triplet, [alias('ht')][string]$host_triplet,
                          [scriptblock]$plan_for = $null) {
    # The plan is captured with 2>&1 so a failure can be reported with what
    # vcpkg said about it. Under Windows PowerShell -- which is what the
    # scheduled task runs -- a native command's redirected stderr becomes an
    # error record, and the caller's erroractionpreference of stop turns the
    # first one of those into a terminating error, so a triplet vcpkg merely
    # grumbled about would take the whole nightly down instead of the warning
    # below. This is scoped to the function and restored on the way out.
    $erroractionpreference = 'continue'

    # The same plan answers every question asked about a triplet -- the host
    # ports, -Tools, the feature sets -- and a host triplet is asked about once
    # per toolkit, so read vcpkg once and keep it. The tree it was read from is
    # part of the key: on Windows every toolkit has its own, and VCPKG_ROOT is
    # what enter-buildenv moves.
    $key = "$triplet|$host_triplet|$env:VCPKG_ROOT|$env:VCPKG_OVERLAY_PORTS"

    if ((-not $plan_for) -and $script:host_plans.contains($key)) {
        return $script:host_plans[$key]
    }

    # riscv64-android has no triplet in vcpkg itself, only in the overlay, and
    # on Windows VCPKG_OVERLAY_TRIPLETS points at the per-toolkit directory
    # instead. Name the overlay's own triplets directory for the plan so all
    # five Android triplets resolve on every platform: vcpkg reads this
    # alongside the environment, and repeating a directory it already has
    # changes nothing.
    $overlay_triplets = join-path `
        $(if ($env:VCPKG_OVERLAY_PORTS) { $env:VCPKG_OVERLAY_PORTS } else { $script:OVERLAY_PORTS }) `
        'triplets/community'

    $overlay_args = if (test-path $overlay_triplets) { @('--overlay-triplets', $overlay_triplets) } else { @() }

    # Planned against an install root of its own, which stays empty because
    # --dry-run never writes packages into one. vcpkg leaves an already
    # installed package out of a plan entirely unless it was named on the
    # command line -- it treats one as satisfied whatever version it is -- so
    # read against the real tree this returns everything that is missing today
    # and nothing that was built yesterday. The host Qt would then drop out of
    # the port list the run after it was first built, stop being upgraded by
    # name, and sit at that version for good. Against an empty root the answer
    # is the whole set every time, which is the question being asked: what does
    # a build of this put where.
    $plan_root = join-path $env:TEMP 'vbam-host-plan-root'

    $default_plan_for = {
        param($t)

        $ports = @(get-depports $t)

        vcpkg install --dry-run @overlay_args --x-install-root=$plan_root `
            --triplet $t --host-triplet $host_triplet `
            --allow-unsupported --recurse @ports 2>&1
    }

    $plan = & $(if ($plan_for) { $plan_for } else { $default_plan_for }) $triplet

    # One triplet vcpkg cannot plan is not worth failing a nightly over, and
    # the host set barely differs between Android architectures, so the others
    # cover it. Name the triplet anyway, so one that quietly stops resolving is
    # still visible in the log.
    if ($lastexitcode -ne 0) {
        write-warning ("could not compute the install plan for $triplet on ${host_triplet}: " +
                       ((@($plan | %{ "$_" }) -join "`n").trim()))
        return @()
    }

    if (-not $plan_for) { $script:host_plans[$key] = $plan }

    $plan
}

# What vcpkg would install for each port of a triplet's list: port name to the
# feature set it works out, core included. A plan it cannot compute gives
# nothing back.
#
# That set and the one the port list names are not the same, and the
# difference is not a mistake in the list. A port's features depend on other
# features of the same port -- qtbase's async-io asks for future, xcb asks for
# xkbcommon-x11 and xlib, xcb-sm asks for sessionmanager -- and a port can ask
# for features of itself per platform: qtbase declares qtbase[concurrent,thread]
# on android and qtbase[cups,thread] on osx. vcpkg installs the closure of all
# that and records the closure as what is installed, so a list naming the
# features the build actually wants can never equal what ends up on disk.
#
# repair-corefeatures compared the two and found qtbase widened on every
# triplet of every run: it removed it, vcpkg reinstalled the same closure, and
# the next run found the same difference again. On 2026-11-22 that was twelve
# qtbase and qttools rebuilt three times over on posixsh alone -- and since a
# removal crosses triplets, one false positive on the host triplet took all
# five Android copies with it each time.
#
# The closure comes from vcpkg rather than from reading the port's vcpkg.json
# here so that the feature graph and the platform gates are read the way the
# build itself reads them.
#
# platform-default-features is kept in the set rather than dropped: it is how a
# plan says the port's defaults are still on, which means what gets installed
# is not what the plan lists. A caller comparing against an installed set has
# to leave such a port alone, and this is what tells it to.
function get-plannedfeatures([alias('t')][string]$triplet, [alias('ht')][string]$host_triplet,
                          [scriptblock]$plan_for = $null) {
    $features = @{}

    foreach ($line in @(get-installplan $triplet $host_triplet $plan_for)) {
        # "  * qtbase[core,gui]:arm64-android@6.11.2#2", with " -- <port dir>"
        # after the version for an overlay port.
        if ("$line" -notmatch '^\s*\*?\s*([^\s:\[\]]+)(?:\[([^\]]*)\])?:([^\s@]+)@') { continue }

        if ($matches[3] -ne $triplet) { continue }

        $fs = @(@('core') + @($matches[2] -split ',' | %{ $_.trim() } | ?{ $_ }))

        $features[$matches[1]] = @($fs | sort-object -unique)
    }

    $features
}

# The host packages a build of $for_triplets puts on $host_triplet, as vcpkg
# install specs: the port name plus whatever features the plan asks for. Every
# triplet is planned with its own port list and the results are unioned, so
# asking about all five Android triplets at once gives the set any of them
# needs.
#
# Two things want this. A host triplet builds the Android host halves: moc, rcc
# and androiddeployqt run on the build machine, so vcpkg builds qtbase and
# qttools for the host while building them for the target. The desktop list
# names those two itself now, so a host triplet has them whether or not it ever
# builds for Android; what is still only visible here is the rest of what the
# cross plan puts on the host -- icu, which arrives under qtbase to cross-build
# its data, and the script ports.
# The Android targets themselves are built on Linux and macOS under --android;
# these are the host halves of that build, wanted on every host the platform
# defines whether or not that host ever builds the targets. A cross-compiled
# target wants the same for the machine it is cross-compiled *for*: an
# arm64-windows-static build hosted on an arm64 machine needs vcpkg-cmake,
# pkgconf and the rest built for arm64-windows.
#
# The set comes out of vcpkg's own install plan rather than a list here, so the
# ports tree's host edges, features and platform gates are read the way the
# build itself reads them, the whole graph is covered rather than the named
# ports alone -- icu arrives under qtbase and asks for icu on the host to
# cross-build its data, and nobody names icu -- and a new host dependency
# arrives on its own. --dry-run computes that plan without building anything
# and without an NDK, which is what makes this usable on a host that has
# neither.
#
# -Tools narrows the answer to the build tooling among those packages: the
# ports the plan puts on the host and nowhere else, which are there to build
# with rather than to link against -- vcpkg-cmake and the other script ports,
# pkgconf, ffmpeg-bin2c. They are wanted in the build like the rest, and wanted
# out of any `vcpkg upgrade`, which rebuilds the named port and every installed
# package that depends on it: everything declares the script ports as host
# dependencies, so upgrading one by name on a host triplet rebuilds that whole
# tree, ports no list names any more included. A leftover sdl2 on the macOS
# builder was rebuilt that way, from a faudio that has since moved to SDL3.
#
# $plan_for is where the plan comes from, one triplet at a time. It is a
# parameter so the parsing below can be checked against a captured plan
# without a vcpkg to run; nothing but the tests passes it, and a plan it
# supplies is never cached.
function get-hostports([string[]]$for_triplets, [alias('ht')][string]$host_triplet,
                        [scriptblock]$plan_for = $null, [switch]$Tools) {
    $features     = [ordered]@{}
    # Ports the plan puts on some triplet other than the host's: what the build
    # links against rather than what it builds with. -Tools is everything in
    # $features that never turns up here.
    $target_ports = @{}

    foreach ($t in $for_triplets) {
        foreach ($line in @(get-installplan $t $host_triplet $plan_for)) {
            # "  * icu[core,tools]:x64-windows@78.3#2", with " -- <port dir>"
            # after the version for an overlay port. Both the packages the plan
            # would build and the ones it reports already installed are wanted:
            # naming an installed one is what keeps it upgraded and packaged.
            if ("$line" -notmatch '^\s*\*?\s*([^\s:\[\]]+)(?:\[([^\]]*)\])?:([^\s@]+)@') { continue }

            $port = $matches[1]
            $fs   = @($matches[2] -split ',' | %{ $_.trim() } | ?{ $_ })

            if ($matches[3] -ne $host_triplet) { $target_ports[$port] = $true; continue }

            if (-not $features.contains($port)) { $features[$port] = [ordered]@{} }

            # "core" in a plan means the port's default features were turned
            # off, and "platform-default-features" is how it writes the ones it
            # kept. Neither belongs in a spec installed on its own here: what
            # is wanted is the port's own defaults plus the extras the Android
            # plan named -- icu's tools, say -- so that a port some other list
            # already asked for only ever gains a feature, where a spec
            # carrying core would take that list's features back off it.
            foreach ($f in @($fs | ?{ $_ -notin 'core','platform-default-features' })) {
                $features[$port][$f] = $true
            }
        }
    }

    foreach ($port in $features.keys) {
        if ($Tools -and $target_ports.contains($port)) { continue }

        if ($features[$port].count) { "$port[$(@($features[$port].keys) -join ',')]" } else { $port }
    }
}

# The build tooling every triplet's ports declare as a host dependency --
# ffmpeg-bin2c, pkgconf, the vcpkg-* script ports -- brought up to date on the
# host triplet before any target pass can be the one that does it.
#
# Third in the series that update-port in vcpkg-daily.ps1 and the sweep at the
# foot of build-deps.ps1 begin. Those two keep a cross-triplet plan out of
# `vcpkg upgrade`; this keeps one out of `vcpkg install`. A host tool going out
# of date is enough to get there: ffmpeg-bin2c carries ffmpeg's own version, so
# an ffmpeg bump moves it, and then the first `install --recurse` that wants an
# ffmpeg has to rebuild the tool -- which means removing and rebuilding every
# installed package that depends on it, across every triplet, in one plan.
# `vcpkg remove --dry-run --recurse ffmpeg-bin2c:x64-windows` names them: every
# ffmpeg there is.
#
# That plan then builds under whichever single environment the pass that
# triggered it happened to have set. A windows triplet survives that, vcpkg
# running vcvars for those itself, but a mingw triplet gets none: its
# VCPKG_ENV_PASSTHROUGH is PATH alone, so the compiler is whatever the ambient
# PATH holds. Reached from an MSVC pass, mingw.cmake's find_program for the
# mingw gcc misses, CMake falls back to cl.exe without a word, and the link
# dies on kernel32.lib because LIB is not passed through either. That is
# ffmpeg:x86-mingw-static and ffmpeg:x64-mingw-static on 2026-09-19 -- and
# since the rebuild removes before it builds, both were left uninstalled rather
# than merely stale.
#
# Doing it here builds the tools and nothing else. The dependents their rebuild
# displaces come out removed, with no compiler involved in removing them, and
# each triplet's own pass reinstalls its own copy under its own environment,
# which is the only place a mingw one can come out right.
# Whether a run covers everything, which is what makes refreshing a shared host
# tool safe to do: see update-hosttools below.
#
# Naming a package or a triplet narrows it. The order the triplets arrive in
# does not matter, only the set.
#
# $script:TRIPLETS rather than $TRIPLETS, for the reason given at the top of
# this file. It matters more here than anywhere: read the caller's triplets
# as the platform's and every narrowed run compares equal to itself and comes
# out whole, which is the answer that lets a refresh take 39 packages out of a
# run that is building one.
#
# An --android run is whole too, being the platform's list and the Android
# targets on top of it: it puts back everything a refresh displaces and more.
# Without that, a stale host tool on Linux could never be refreshed at all.
# $TRIPLETS there is a single triplet, so a plain run has no cross triplet and
# update-hosttools returns before it looks, while an --android run has them and
# was not whole -- the two conditions a refresh needs could not both hold, and
# dbus, gperf, libmount, zstd and the four vcpkg-* script ports sat out of date
# on posixsh for weeks, warned about nightly and never refreshed.
function test-wholerun([string[]]$run_triplets,
                      [string[]]$packages = @(), [string[]]$skip_packages = @()) {
    if ($packages -or $skip_packages) { return $false }

    $run = @($run_triplets)

    foreach ($whole in @($script:TRIPLETS), @(@($script:TRIPLETS) + @($script:ANDROID_TRIPLETS))) {
        if (-not (compare-object $run @($whole))) { return $true }
    }

    $false
}

# -WholeRun says the caller is going to rebuild everything this removal
# displaces. Without it a stale tool is reported and left alone, because the
# cure is worse than the disease: refreshing one takes out every installed
# package that depends on it, across every triplet, and only a run that is
# building the lot puts them back. `--triplets x86-mingw-static --packages
# sdl3` removed 39 packages for eight triplets and then rebuilt one, which is
# the same shape as the failure this function exists to prevent.
function update-hosttools([string[]]$run_triplets, [alias('ht')][string]$host_triplet, [alias('tk')][string]$toolkit,
                            [switch]$WholeRun) {
    if (-not $host_triplet) { return }

    # -Tools is "on the host and nowhere else", so the host triplet's own plan
    # cannot answer it: every line of that plan is on the host, which would
    # hand back the whole dep list and have this install the tree the pass
    # below is about to install anyway. Ask about the triplets that are not it
    # -- they are the ones whose packages carry a host dependency that can
    # widen a plan -- and where the run has none, there is nothing to widen to.
    $cross = @($run_triplets | ?{ "$_" -ne $host_triplet })

    if (-not $cross) { return }

    $tools = @(get-hostports $cross $host_triplet -Tools)

    if (-not $tools) { return }

    "Refreshing the host tooling on $host_triplet$(if ($toolkit) { " ($toolkit)" }): $($tools -join ', ')"

    enter-buildenv $host_triplet $toolkit

    foreach ($tool in $tools) {
        $name = $tool -replace '\[[^\]]+\]',''

        # Ask upgrade whether the tool is out of date, and ask it in the only
        # way that gets a truthful answer.
        #
        # This used to be a plain install, which is no answer at all: install
        # asks whether a package of the name is present for the triplet and
        # never which version it is, so every tool came back "already
        # installed" and the whole function did nothing. The 09-22 nightly then
        # rebuilt ffmpeg, libusb and sdl3 across all eight triplets in one plan
        # off a stale pkgconf, under an x86 MSVC environment, and both mingw
        # ffmpegs came out compiled with cl.exe and died on kernel32.lib -- the
        # exact thing this function exists to prevent.
        #
        # upgrade is a dry run unless told otherwise, so this builds nothing.
        $plan = @(invoke-vcpkg --triplet $host_triplet --host-triplet $host_triplet upgrade `
                      --no-binarycaching --allow-unsupported $name 2>&1 | %{ "$_" })

        # The tool itself, not merely something in its plan: a dependent that
        # is out of date on its own account is its own triplet's business, and
        # only the tool moving is what takes every triplet down with it.
        $stale = @($plan | ?{ $_ -match ('^\s*\*?\s*' + [regex]::escape($name) +
                                         '(\[[^\]]*\])?:' + [regex]::escape($host_triplet) + '@') })

        if (-not $stale) { continue }

        if (-not $WholeRun) {
            write-warning ("host tool $name is out of date on $host_triplet. Refreshing it " +
                           "removes every installed package that depends on it, across every " +
                           "triplet, and this run is not building those back -- so it is left " +
                           "alone. Run without --triplets or --packages to refresh it.")
            continue
        }

        "Host tool $name is out of date on $host_triplet; dropping its dependents and rebuilding it."

        # remove and reinstall rather than upgrade. upgrade would rebuild every
        # dependent here and now, under this one environment, which is the
        # thing being avoided; remove takes them out with no compiler involved
        # at all, and each triplet's own pass reinstalls its own copy under its
        # own environment -- the only place a mingw one comes out right.
        #
        # For a script port everything declares, that is close to the whole
        # tree. It is also the work an upgrade of it would have done anyway,
        # only now spread across the passes that can each do it correctly.
        invoke-vcpkg --triplet $host_triplet remove --recurse "${name}:$host_triplet"

        invoke-vcpkg --triplet $host_triplet --host-triplet $host_triplet install `
            --no-binarycaching --allow-unsupported --recurse --keep-going $tool
    }
}

# The installed packages `vcpkg update` reports as differing from their ports,
# as "<port>:<triplet>", out of lines like
#
#     pcre2:x64-windows                                 10.49#2 -> 10.49#3
#
# Taken apart here rather than where it is read so it can be tested without a
# vcpkg to run.
function get-stalespecs([string[]]$lines) {
    foreach ($line in $lines) {
        if ("$line" -match '^\s+([^\s:\[\]]+)(?:\[[^\]]*\])?:(\S+)\s+\S+\s+->\s+\S+') {
            "$($matches[1]):$($matches[2])"
        }
    }
}

# The packages `vcpkg remove --dry-run --recurse` says it would take out, as
# "<port>:<triplet>", out of
#
#     The following packages will be removed:
#         pcre2:x64-windows
#       * qtbase:x64-windows
#
# Only that section: a spec that is not installed comes back indented the same
# way under "The following packages are not installed:", and is nothing to
# remove.
function get-removalspecs([string[]]$lines) {
    $in_removed = $false

    foreach ($line in $lines) {
        if ("$line" -match '^\S') {
            $in_removed = "$line" -match 'will be removed:'
            continue
        }

        if ($in_removed -and "$line" -match '^\s+\*?\s*([^\s:\[\]]+)(?:\[[^\]]*\])?:([^\s@]+)\s*$') {
            "$($matches[1]):$($matches[2])"
        }
    }
}

# The dependency graph `vcpkg depend-info --format=list` prints, as port name
# to the names of the ports it depends on, out of lines like
#
#     qtbase[gui, pcre2]: double-conversion, pcre2, qtbase:host, zlib
#     pcre2[platform-default-features, jit]:host: vcpkg-cmake:host
#
# Port names only, triplets folded together: a host node and a target node of
# the same port are one port here, and a dependency on the host copy is a
# dependency on the port. That is the question asked of it -- what has to be
# rebuilt when a port moves -- and the answer to it crosses triplets the same
# way: pcre2 on the host rebuilds the host Qt, which rebuilds every cross Qt.
function get-dependgraph([string[]]$lines, [hashtable]$graph = @{}) {
    foreach ($line in $lines) {
        # The node is everything before the first ": " that is outside its
        # feature brackets; the features can hold ", " but no colon.
        if ("$line" -notmatch '^([^\s:\[\]]+)(?:\[[^\]]*\])?(?::host)?:(?:\s+(.*))?$') { continue }

        $port = $matches[1]
        $deps = @("$($matches[2])" -split ',' | %{ ($_.trim() -replace '\[[^\]]*\]','') -replace ':host$','' } | ?{ $_ })

        if (-not $graph.contains($port)) { $graph[$port] = @{} }

        foreach ($d in $deps) { $graph[$port][$d] = $true }
    }

    $graph
}

# $roots and every port in $graph that depends on one of them, directly or
# through others.
function get-dependents([hashtable]$graph, [string[]]$roots) {
    $found   = @{}
    $pending = [system.collections.generic.queue[string]]::new()

    foreach ($r in $roots) { if (-not $found.contains($r)) { $found[$r] = $true; $pending.enqueue($r) } }

    while ($pending.count) {
        $port = $pending.dequeue()

        foreach ($node in $graph.keys) {
            if (-not $found.contains($node) -and $graph[$node].contains($port)) {
                $found[$node] = $true
                $pending.enqueue($node)
            }
        }
    }

    @($found.keys | sort-object)
}

# Every package in a `vcpkg depend-info --format=list` closure, as
# "<port>:<triplet>": the same lines get-dependgraph reads, with the triplets
# kept rather than folded away.
#
# get-dependgraph folds them because the question it answers -- what has to be
# rebuilt when a port moves -- crosses triplets. Whether a package is still
# wanted does not: cairo:x64-linux is gtk3's and cairo:arm64-android was nobody's,
# and a graph with the triplets folded would have kept both. depend-info writes
# a node on the host as "<port>:host" and one on the target bare, so each maps
# back to the triplet it was asked about.
#
# Only lines that read as a graph line in full: vcpkg's warnings come through
# 2>&1 as "warning: vcpkg-tool-meson is only supported on 'native', ...", which
# the shape alone takes for a node called "warning". Every dependency has to be
# a port name for the line to count.
function get-dependspecs([string[]]$lines, [alias('t')][string]$triplet, [alias('ht')][string]$host_triplet) {
    $name_re = '[a-z0-9]+(?:-[a-z0-9]+)*'
    $specs   = [ordered]@{}

    foreach ($line in $lines) {
        if ("$line" -notmatch "^($name_re)(?:\[[^\]]*\])?(:host)?:(?:\s+(.*))?$") { continue }

        $node = "$($matches[1])$($matches[2])"
        $deps = @(("$($matches[3])" -replace '\[[^\]]*\]','') -split ',' | %{ $_.trim() } | ?{ $_ })

        if (@($deps | ?{ $_ -notmatch "^$name_re(:host)?$" })) { continue }

        foreach ($n in @($node) + $deps) {
            $spec = if ($n -match '^(.+):host$') { "$($matches[1]):$host_triplet" } else { "${n}:$triplet" }

            $specs[$spec] = $true
        }
    }

    @($specs.keys)
}

# Installed packages nothing depends on any more, taken out.
#
# A port leaves the graph when the emulator stops asking for it or a port that
# brought it in stops needing it -- faudio moving from SDL2 to SDL3, Qt losing
# its SQL drivers -- and nothing ever removed what it left behind. vcpkg upgrade
# kept those packages current, the packing pass kept publishing them, and a
# consumer restoring a triplet downloaded them for nothing: on 2026-12-02 the
# server held 58 packages no builder wanted, icu, libpq, sqlite3 and an sdl2
# among them, some untouched since August.
#
# $wanted is every "<port>:<triplet>" the run's installs reach, from
# get-dependspecs over each of them. An installed package for one of $triplets
# that is not in it goes, with whatever --recurse takes along -- but only when
# all of that is unwanted too. A wanted package can still be built against an
# unwanted one, one built with a feature the lists have since dropped, and
# removing the dependency would take it out with nothing to put it back; that
# is left installed and reported, for the repair of feature sets to deal with.
#
# A package of a triplet not in $triplets is some other run's business: the
# Android packages on a builder whose run does not build them, say. The run
# knows nothing of what those want.
#
# $vcpkg runs vcpkg, and is a parameter only so the tests can stand in for it.
function remove-orphanpackages([hashtable]$wanted, [string[]]$triplets, [alias('tk')][string]$toolkit,
                               [scriptblock]$vcpkg = { invoke-vcpkg @args }) {
    $label = "$(if ($toolkit) { " ($toolkit)" })"

    $is_orphan = {
        param($spec)
        (($spec -split ':', 2)[1] -in $triplets) -and (-not $wanted.contains($spec))
    }.GetNewClosure()

    # "curl[core,openssl]:x64-linux  8.23.0  ...": one line per feature as well
    # as the package, so the same spec comes up more than once.
    $installed = @(& $vcpkg list 2>&1 | %{
        if ("$_" -match '^([^\s:\[\]]+)(?:\[[^\]]*\])?:(\S+)\s') { "$($matches[1]):$($matches[2])" }
    } | select-object -unique)

    $orphans = @($installed | ?{ & $is_orphan $_ })

    if (-not $orphans) { return }

    "No longer depended on$label`: $($orphans -join ', ')"

    $removed = @{}

    foreach ($spec in $orphans) {
        if ($removed.contains($spec)) { continue }

        $plan = @(get-removalspecs @(& $vcpkg remove --dry-run --recurse $spec 2>&1 | %{ "$_" }))

        if (-not $plan) { continue }

        $kept = @($plan | ?{ -not (& $is_orphan $_) })

        if ($kept) {
            write-warning ("leaving $spec installed$label`: removing it takes $($kept -join ', ') " +
                           "with it, which the run still wants.")
            continue
        }

        & $vcpkg remove --recurse $spec | out-host

        if ($lastexitcode -ne 0) {
            write-warning "vcpkg remove of $spec exited $lastexitcode; it stays installed and published"
            continue
        }

        $plan | %{ $removed[$_] = $true }
    }

    if ($removed.count) {
        "Removed $($removed.count) package(s) nothing depends on$label`: $(@($removed.keys | sort-object) -join ', ')"
    }
}

# Of the packages a server directory holds, the ones to delete: those $keep does
# not name. $keep is what the directory's triplet wants, together with whatever
# is still installed for it -- a package left installed because a wanted one is
# built against it has to stay published beside that one, or a consumer restoring
# the wanted package finds a dependency missing and prunes it.
#
# A directory losing more than $max_share of what it holds is not something a
# port leaving the graph does; it is a wanted set that came out wrong, and acting
# on it would empty the directory. Say so and delete nothing.
function get-remoteorphans([string[]]$remote, [string[]]$keep, [string]$label = '', [double]$max_share = 0.5) {
    $orphans = @($remote | ?{ $_ -notin $keep } | sort-object)

    if (-not $orphans) { return }

    if ((-not $keep) -or ($orphans.count -gt $max_share * @($remote).count)) {
        write-warning ("not deleting $($orphans.count) of the $(@($remote).count) package(s) in $label`: " +
                       "that many looks like a mistake in what the run wants rather than ports leaving it.")
        return
    }

    $orphans
}

# Out-of-date packages taken out before any pass builds, so that each one and
# everything built on it is compiled once, by the pass it belongs to.
#
# Each pass upgrades its own list by name, in an order that puts a port's
# dependencies first -- which orders the dependencies within a triplet and
# nothing else. vcpkg upgrade rebuilds the port it is given and every installed
# package that depends on it, across triplets, and every cross-built Qt depends
# on the host one for moc and rcc. So a dependency going out of date on the
# host, named or not, rebuilds every triplet's Qt whenever its upgrade comes
# round, and the passes that built their Qt before then have built it twice.
# pcre2 is named by nobody and was upgraded by the host-tools half of a cross
# pass; on 2026-11-24 its 10.49#2 -> #3 rebuilt qtbase and qttools for every
# triplet a second time, after each pass had already built its own against the
# old pcre2, and under the MSVC environment of whichever pass got there, which
# is how qtbase:x64-mingw-static came to be configured with cl.exe. A named
# port that is stale on several triplets does the same: the host copy's
# upgrade rebuilds every Qt, then each triplet's own upgrade rebuilds its own
# again.
#
# update-hosttools above solved the same problem for the shared tooling, and
# this is its approach applied to everything else. remove --recurse takes the
# stale package and its dependents out with no compiler involved, and each
# triplet's own pass installs its own copies back under its own environment:
# install --recurse brings a missing dependency in at the current version
# before what needs it, so everything comes back built once, against the
# dependencies it is going to keep, and the upgrades in the passes find
# nothing left to do.
#
# Only where the run puts everything back. A removal reaching a package the run
# does not build would leave it deleted with nothing to reinstall it -- the 39
# packages `--triplets x86-mingw-static --packages sdl3` once took out. The run
# builds the triplets in $run_triplets; of those, only the ports in $ports when
# it is narrowed to them (--packages, which vcpkg-daily.ps1 widens to all their
# dependents, so a removal inside it is one the run rebuilds), and none in
# $exclude (--skip-packages). A package whose removal would reach past that is
# left installed and reported, and the per-pass upgrades see to it as before.
# Packages no list wants any longer go with their dependency and do not come
# back, as they do under update-hosttools.
#
# $vcpkg runs vcpkg, and is a parameter only so the tests can stand in for it.
function remove-stalepackages([string[]]$run_triplets, [alias('tk')][string]$toolkit,
                              [string[]]$ports = @(), [string[]]$exclude = @(),
                              [scriptblock]$vcpkg = { invoke-vcpkg @args }) {
    $label = "$(if ($toolkit) { " ($toolkit)" })"

    # Whole names: x64-windows is not x64-windows-static. Not the host triplet
    # unless the run names it -- a run of one cross triplet reinstalls only
    # the host packages that triplet needs.
    $rebuilt = @($run_triplets | %{ "$_" })

    $is_rebuilt = {
        param($spec)
        $name, $triplet = $spec -split ':', 2
        ($triplet -in $rebuilt) -and ((-not $ports) -or ($name -in $ports)) -and ($name -notin $exclude)
    }.GetNewClosure()

    # A stale package the run does not build is some other run's business.
    $stale = @(get-stalespecs @(& $vcpkg update 2>&1 | %{ "$_" }) | ?{ & $is_rebuilt $_ })

    if (-not $stale) { return }

    "Out of date$label`: $($stale -join ', ')"

    $removed = @{}

    foreach ($spec in $stale) {
        if ($removed.contains($spec)) { continue }

        $plan = @(get-removalspecs @(& $vcpkg remove --dry-run --recurse $spec 2>&1 | %{ "$_" }))

        # Already gone, taken out with something removed before it.
        if (-not $plan) { continue }

        $outside = @($plan | ?{ -not (& $is_rebuilt $_) })

        if ($outside) {
            write-warning ("leaving $spec installed$label`: removing it takes $($outside -join ', ') " +
                           "with it, which this run does not build. The per-pass upgrades rebuild it as before.")
            continue
        }

        "Removing $spec$label and its $($plan.count - 1) dependent(s), for their triplets' passes to rebuild once."

        & $vcpkg remove --recurse $spec | out-host

        if ($lastexitcode -ne 0) {
            write-warning "vcpkg remove of $spec exited $lastexitcode; the per-pass upgrades will have to deal with it"
            continue
        }

        $plan | %{ $removed[$_] = $true }
    }

    if ($removed.count) {
        "Removed $($removed.count) package(s)$label; each triplet's pass installs its own back."
    }
}

# Keep the logs of a failed build where the next run cannot write over them.
#
# vcpkg names its build logs for the port and triplet alone --
# buildtrees/<port>/install-<triplet>-dbg-out.log and the rest -- so the next
# run to build that pair replaces them. A failure looked at the morning after
# is therefore a failure whose logs belong to the build that worked:
# qtbase:x64-windows failed on four consecutive nights, and by the time anyone
# read them, 09-27's successful build had overwritten the lot.
#
# Copy them out under the date instead, which is what makes the log directory
# cumulative rather than a window one run deep.
function save-buildlogs([string]$port, [alias('t')][string]$triplet, [alias('tk')][string]$toolkit = '') {
    # Nothing here may take the run down. It is called from the failure path,
    # which is the worst place to turn one problem into two, and it did: the
    # 09-28 nightly died at the first build it went to report, because $ROOT
    # is empty on the builder -- where the logs live at /logs -- and join-path
    # refuses an empty component. The paths below are built by interpolation
    # for that reason, the way get-taskaction builds the log path it redirects to.
    $erroractionpreference = 'continue'

    $src = join-path $env:VCPKG_ROOT "buildtrees/$port"

    if (-not (test-path $src)) { return }

    # The triplet has to end where the name does. "x64-windows" otherwise
    # matches every x64-windows-static log as well, and the archive for one
    # failure fills up with another triplet's build.
    $re = '(^|[-_])' + [regex]::escape($triplet) + '(-dbg|-rel|-out|-err|\.)'

    $logs = @(gci $src -file -ea ignore | ?{ $_.Name -match $re })

    if (-not $logs) { return }

    $dest = "$script:ROOT/logs/build-failures/$(get-date -format 'yyyy-MM-dd')/$port-$triplet" +
            $(if ($toolkit) { "-$toolkit" })

    try {
        ni -it dir $dest -force -ea ignore | out-null

        $logs | %{ copy-item -literalpath $_.FullName -destination $dest -force -ea ignore }

        "Kept $($logs.count) build log(s) for ${port}:$triplet under $dest"
    }
    catch {
        write-warning "could not keep the build logs for ${port}:${triplet}: $($_.exception.message)"
    }
}

# The names and modification times sftp reports for a directory, as
# "<port>" -> [datetime], read out of an "ls -l" listing.
#
# Taken apart here rather than where it is fetched so it can be tested without
# a server. sftp formats the listing itself, from the mtime the protocol gives
# it as seconds since the epoch, through the client's own localtime -- so the
# times come back on the builder's clock however the server's is set, and want
# no timezone correction.
#
# What it cannot give is the year for anything recent, or seconds for anything
# at all: the format is "Sep 21 14:25" inside six months and "Sep 21  2025"
# outside it. The year is inferred, and a line that will not parse is left out
# altogether, which reads downstream as "no idea when, so publish it" -- the
# safe way round.
function convertfrom-sftplisting([string[]]$lines, [datetime]$now = (get-date)) {
    $listing = @{}

    foreach ($line in @($lines)) {
        # The mode is read as ten characters of anything rather than as
        # permission bits: the nightly server masks them, sending "-rw-******"
        # and a "?" where the link count goes. Only the leading character is
        # load bearing, and it is the one that says directory.
        if ("$line" -notmatch ('^(?<perm>[-dl]\S{9})\s+\S+\s+\S+\s+\S+\s+' +
                               '(?<size>\d+)\s+(?<mon>[A-Za-z]{3})\s+(?<day>\d{1,2})\s+' +
                               '(?<tm>\d{1,2}:\d{2}|\d{4})\s+(?<name>.+?)\s*$')) { continue }

        # Directories are the per-toolkit subdirectories; only files are packages.
        if ($matches.perm.StartsWith('d')) { continue }

        # All of it off this match before anything else matches: the next -match
        # replaces $matches, and reading the date out of it afterwards gets
        # nulls.
        $name = $matches.name
        $mon  = $matches.mon
        $day  = $matches.day
        $tm   = $matches.tm

        if ($name -notmatch '^([^_\s]+)_[^_\s]+_[^_\s]+\.zip$') { continue }

        $port = $matches[1]

        $stamp = $null

        try {
            if ($tm -match '^\d{4}$') {
                $stamp = [datetime]::ParseExact("$mon $day $tm", 'MMM d yyyy',
                                                [cultureinfo]::InvariantCulture)
            }
            else {
                $stamp = [datetime]::ParseExact("$mon $day $($now.Year) $tm", 'MMM d yyyy H:mm',
                                                [cultureinfo]::InvariantCulture)

                # No year in the listing, so it is this one unless that puts the
                # file in the future, which means it is last year's.
                if ($stamp -gt $now.AddDays(1)) { $stamp = $stamp.AddYears(-1) }
            }
        }
        catch {
            # A month name the invariant culture does not know, most likely,
            # which leaves this entry with no time and the caller republishing.
            continue
        }

        $listing[$port] = $stamp
    }

    $listing
}

# What the server holds in one package directory, as convertfrom-sftplisting gives
# it back. An empty answer covers a directory that is empty, missing or
# unreadable alike, and all three read the same way downstream: publish it.
#
# In its own scope for the erroractionpreference, for the reason the upload
# pass in vcpkg-daily.ps1 gives at length: sftp says hello on stderr, Windows
# PowerShell turns a native command's redirected stderr into a record, and stop
# would make the greeting fatal.
function get-remotepackages([string]$remote_dir) {
    $lines = & {
        $erroractionpreference = 'continue'

        @('ls -l' | sftp "sftpuser@nightly.visualboyadvance-m.org:nightly.visualboyadvance-m.org/$remote_dir" 2>$null)
    }

    convertfrom-sftplisting @($lines | %{ "$_" })
}

# Whether a package built at $built wants publishing over what the server has.
#
# Missing from the listing, or built since the copy up there was put, and it
# goes. sftp reports minutes and no seconds, so a copy uploaded in the same
# minute as the build can read as older than it; $slack covers that truncation
# and nothing else, an actual rebuild being nowhere near that close.
function test-publishneeded([hashtable]$remote, [string]$port, [datetime]$built,
                                  [timespan]$slack = [timespan]::FromMinutes(2)) {
    if ((-not $remote) -or (-not $remote.contains($port))) { return $true }

    $built -gt ($remote[$port] + $slack)
}

# What the tree has installed, and a stamp per package that moves whenever
# vcpkg writes that package again: "<port>:<triplet>" -> stamp.
#
# vcpkg owns one <port>_<version>_<triplet>.list per installed package -- the
# files it put in the tree -- and writes it afresh every time it installs that
# package. A rebuild removes the package and installs it again, so the stamp
# moves even where the version does not, which is the case a version comparison
# cannot see: a port-version bump, or a dependency whose ABI moved, rebuilds a
# port at the same version. Snapshot this before the builds, read it again
# after, and the difference is what the run actually built.
#
# The info directory rather than the status database's Abi: field or the
# per-port share/<port>/vcpkg_abi_info.txt. Either would be the more direct
# answer and neither is there for every package -- of the 307 installed on this
# builder 68 carry no Abi: and 32 have no vcpkg_abi_info.txt -- where every
# installed package has a .list, that being how vcpkg knows what to delete.
function get-packagestamps([string]$vcpkg_root = '') {
    if (-not $vcpkg_root) { $vcpkg_root = $env:VCPKG_ROOT }

    $stamps = @{}
    $info   = join-path $vcpkg_root 'installed/vcpkg/info'

    if (-not (test-path $info)) { return $stamps }

    foreach ($f in @(gci $info -filter '*.list' -file -ea ignore)) {
        # Port names and triplets carry no underscore and a version can, so
        # take the two ends and leave whatever is in the middle.
        if ($f.Name -notmatch '^([^_]+)_.*_([^_]+)\.list$') { continue }

        $stamps["$($matches[1]):$($matches[2])"] = [string]$f.LastWriteTimeUtc.Ticks
    }

    $stamps
}

function get-hosttriplet {
    $arch = switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
        'Arm64' { 'arm64' }
        'X64'   { 'x64' }
        default { 'x64' }
    }
    if ($iswindows) { "$arch-windows" }
    elseif ($islinux) { "$arch-linux" }
    elseif ($ismacos) { "$arch-osx" }
}

# Every register-*.ps1 wants the same action: Windows PowerShell running one of
# the scripts next to this module, with everything it prints appended to a log
# under $ROOT/logs. $script is a bare file name, resolved against this module's
# own directory, which is where those scripts live.
#
# Two things this gets right that the nine hand-written copies of it did not:
#
# A terminating error unwinds past the redirection and is reported on the
# process's own stderr, which the task scheduler throws away. A month of vcpkg
# runs dying on their first download left nothing in the log but the line they
# printed before it, and a bare 1 as the task's last result. Catch it inside the
# redirected scriptblock so the error text goes to the log with everything else,
# and exit non-zero by hand, since the catch has swallowed the failure.
#
# Windows PowerShell's redirection operators write through out-file, whose
# default encoding is UTF-16. Moving the tasks off pwsh therefore turned the
# logs into half a file of UTF-8 followed by half a file of UTF-16, which
# nothing reads as one thing. out-file's default parameter values reach the
# operator too, so set the encoding there. .NET writes the BOM only at position
# zero, so appending to an existing log does not sprinkle more through it.
#
# A script that fails by saying so and calling exit 1 -- build-nightly.ps1 and
# vcpkg-daily.ps1 both do, after running everything else they could -- lost
# that status on the way out: the exit leaves the script, not powershell.exe,
# and -command then ends on a scriptblock that returned normally, so the task
# recorded 0. The nightlies of 2026-11-23, 11-24 and 11-27 failed
# x86-mingw-static and all three show as successful. Check $? after the call:
# it is false after a script that exited non-zero and, unlike $LASTEXITCODE,
# not left over from some native command the script ran and got past.
function get-taskaction {
    param(
	[parameter(mandatory)][string]$script,
	[parameter(mandatory)][string]$log,
	# Appended to the script invocation verbatim, e.g. '--triplets x64-windows-static'.
	[string]$arguments = '',
	[switch]$noprofile
    )

    $script_path = join-path $PSScriptRoot $script

    new-scheduledtaskaction `
	-execute "$env:systemroot\System32\WindowsPowerShell\v1.0\powershell.exe" `
	-argument (
	    "$(if ($noprofile) { '-noprofile ' })-executionpolicy remotesigned -command " +
	    """`$PSDefaultParameterValues['out-file:encoding'] = 'utf8'; " +
	    "& { try { & '$script_path'$(if ($arguments) { " $arguments" }); if (-not `$?) { exit 1 } } " +
	    "catch { write-output (`$_ | out-string); write-output `$_.scriptstacktrace; exit 1 } }""" +
	    " *>> $script:ROOT/logs/$log")
}

# What the module knows, as functions.
#
# These were exported variables, which is no way to hand anyone a value:
# export-modulemember -variable writes the name into whatever scope ran the
# import, so importing this module replaced a caller's $root with the
# builder's and a caller's $triplets with the platform's list, case
# insensitively and without a word said. A function cannot do that to anyone.
#
# Inside the module they stay variables, read as $script:NAME for the reason
# the top of this file gives.
#
# get-buildhosts rather than get-hosttriplets, which would be one character
# from get-hosttriplet while answering with a different set of triplets. The
# port lists need no name of their own: get-depports with no triplet is the
# host's whole list, and get-depports with an android one is the android
# list.
function get-root              { $script:ROOT }
function get-reposroot         { $script:REPOS_ROOT }
function get-triplets          { $script:TRIPLETS }
function get-androidtriplets   { $script:ANDROID_TRIPLETS }
function get-buildhosts        { $script:HOST_TRIPLETS }
function get-toolkits          { $script:TOOLKITS }
function get-overlayports      { $script:OVERLAY_PORTS }
function get-lowdiskgb         { $script:LOW_DISK_GB }
function get-qtfeatures        { $script:QT_FEATURES }
function get-commonqtfeatures  { $script:COMMON_QT_FEATURES }
function get-androidqtfeatures { $script:ANDROID_QT_FEATURES }
function get-xpskipports       { $script:XP_SKIP_PORTS }
function get-portnames         { $script:DEP_PORT_NAMES }
function get-androidportnames  { $script:ANDROID_DEP_PORT_NAMES }
function get-allportnames      { $script:ALL_DEP_PORT_NAMES }
function get-hosttools         { $script:HOST_DEP_PORTS }
function get-hosttoolnames     { $script:HOST_DEP_PORT_NAMES }

# Short names for a prompt, where a name is being typed rather than read. A
# script keeps the full one: it is read far more often than it is written, and
# an initialism is no use to someone reading it for the first time.
#
# The verb's initial and the noun's, from the words the name spells out:
# get-hostdepports is ghdp. None of these is a name either edition of
# PowerShell already has -- get-packagestamps would be gps, which is
# Get-Process, so it is gpstamp.
set-alias -force ebe     enter-buildenv
set-alias -force xbe     exit-buildenv
set-alias -force rt      resolve-triplets
set-alias -force ght     get-hosttriplet
set-alias -force gdp     get-depports
set-alias -force ghdp    get-hostdepports
set-alias -force ghp     get-hostports
set-alias -force gpf     get-plannedfeatures
set-alias -force uht     update-hosttools
set-alias -force gpstamp get-packagestamps
set-alias -force sbl     save-buildlogs
set-alias -force cfsl    convertfrom-sftplisting
set-alias -force tpn     test-publishneeded
set-alias -force grp     get-remotepackages
set-alias -force twr     test-wholerun
set-alias -force gglp    get-gitlockpath
set-alias -force tgl     test-gitlock
set-alias -force gvt     get-vcpkgtrees
set-alias -force gfs     get-freespace
set-alias -force sfs     show-freespace
set-alias -force gta     get-taskaction
set-alias -force iv      invoke-vcpkg
set-alias -force ig      invoke-git
set-alias -force uco     update-checkout
set-alias -force lkg     lock-git
set-alias -force ulg     unlock-git
set-alias -force gr      get-root
set-alias -force grr     get-reposroot
set-alias -force gt      get-triplets
set-alias -force gat     get-androidtriplets
set-alias -force gbh     get-buildhosts
set-alias -force gtk     get-toolkits
set-alias -force gqf     get-qtfeatures

export-modulemember -function enter-buildenv,exit-buildenv,resolve-triplets,get-hosttriplet, `
		              get-depports,get-hostdepports,get-hostports,get-plannedfeatures, `
		              update-hosttools,remove-stalepackages,get-dependgraph,get-dependents, `
		              get-dependspecs,remove-orphanpackages,get-remoteorphans, `
		              get-packagestamps,save-buildlogs, `
		              convertfrom-sftplisting,test-publishneeded,get-remotepackages, `
		              test-wholerun,get-gitlockpath,test-gitlock,get-vcpkgtrees, `
		              get-freespace,show-freespace,get-taskaction,invoke-vcpkg,invoke-git,set-buildtemp, `
		              update-checkout,lock-git,unlock-git, `
		              get-root,get-reposroot,get-triplets,get-androidtriplets,get-buildhosts, `
		              get-toolkits,get-overlayports,get-lowdiskgb, `
		              get-qtfeatures,get-commonqtfeatures,get-androidqtfeatures, `
		              get-xpskipports,get-portnames,get-androidportnames,get-allportnames, `
		              get-hosttools,get-hosttoolnames `
		    -alias vcpkg,ebe,xbe,rt,ght,gdp,ghdp,ghp,gpf,uht,gpstamp,sbl,cfsl,tpn, `
		           grp,twr,gglp,tgl,gvt,gfs,sfs,gta,iv,ig,uco,lkg,ulg, `
		           gr,grr,gt,gat,gbh,gtk,gqf
