#requires -Modules Pester

<#
.SYNOPSIS
    Pester tests for builder.yml and the module code that reads it.

.DESCRIPTION
    Run with ./run-tests.ps1, or on their own:

        ./run-tests.ps1 -tests ./builder-config.tests.ps1

    The lists the module builds from builder.yml are checked against what the
    module hard-coded before the file existed, for every platform and
    architecture, so moving a list into the file -- or editing one there --
    cannot change what a builder builds without a test saying so. The rest
    feeds the reader broken files and checks it says what is wrong.
#>

$script:vbam = import-module "$PSScriptRoot/vbam-builder.psm1" -force -passthru

beforeall {
    $script:vbam   = get-module vbam-builder
    # builder.yml alone: a local-build.yml on the machine running the tests
    # is that machine's business, and the shared lists are what is checked.
    $script:config = read-builderconfig (get-builderconfigpath) -nolocal

    $script:temp_dir = join-path ([IO.Path]::GetTempPath()) "builder-config-tests-$PID"
    ni -it dir $script:temp_dir -force | out-null

    function script:lists($platform, $arch) {
        get-builderlists -config $script:config -platform $platform -arch $arch
    }

    # A builder.yml made of the real one with some of it replaced, read the way
    # the module reads one.
    function script:read_yml([string]$text) {
        $file = join-path $script:temp_dir "$([guid]::NewGuid()).yml"
        [IO.File]::WriteAllText($file, $text)
        read-builderconfig $file
    }

    # With LF endings whatever the checkout has, so the tests' (?m)$ anchors
    # match on Windows too.
    function script:real_yml { [IO.File]::ReadAllText((get-builderconfigpath)) -replace "`r`n", "`n" }

    # What the module's lists were before builder.yml, written out by hand
    # from the code that made them.
    $script:common_qt = 'core','gui','widgets','opengl','network','thread','freetype','harfbuzz',
                        'png','jpeg','pcre2','doubleconversion','async-io'

    function script:common_ports([string[]]$qt) {
        'zlib','bzip2','liblzma[tools]','lua','pthreads','curl[core,openssl]','expat',
        'sdl3[vulkan,libusb]','faudio','gettext-libintl',"qtbase[$($qt -join ',')]",'qttools',
        'nanosvg','wxwidgets[core]','openal-soft','ffmpeg[x264,x265]'
    }

    $script:android_qt    = @($script:common_qt | ?{ $_ -ne 'network' }) + 'egl','gles2','testlib'
    $script:android_ports = @('vulkan') + @(common_ports $script:android_qt | %{
                                if ($_ -like 'sdl3*') { 'sdl3[vulkan]' } else { $_ } })
}

afterall {
    if ($script:temp_dir) { ri -r -fo $script:temp_dir -ea ignore }
}

describe 'builder.yml' {

    it 'parses, and has every section the module reads' {
        foreach ($key in 'triplets','android-triplets','primary-triplet','msvc-toolkits','port-features',
                         'targets','dep-ports','skip-ports','host-dep-ports','overlay-ports',
                         'master-overlay-ports','build-jobs','port-fixer') {
            $script:config.contains($key) | should -betrue -because "$key is read by the module"
        }
    }

    it 'is the file the module loaded' {
        get-builderconfigpath | should -be (join-path (split-path $script:vbam.path) 'builder.yml')
    }

    it 'quotes every port spec that carries features' {
        # Unquoted, one on a line of its own parses, and one inside a [ ] list
        # is a syntax error; the file says to quote them all.
        $unquoted = @(gc (get-builderconfigpath) | ?{ $_ -notmatch '^\s*#' -and
                                                      $_ -match "(^|[\s,\[])[a-z0-9-]+\[[a-z0-9,-]+\]" -and
                                                      $_ -notmatch "'[a-z0-9-]+\[[a-z0-9,-]+\]'" })
        $unquoted | should -benullorempty
    }
}

describe 'get-builderlists: the lists match what the module had' {

    context 'Windows' {
        beforeall { $script:l = lists windows x64 }

        it 'has the eight Windows triplets, XP first' {
            $script:l.TRIPLETS | should -be @('x86-mingw-static','x64-mingw-static','x64-windows',
                                              'x64-windows-static','x86-windows','x86-windows-static',
                                              'arm64-windows','arm64-windows-static')
        }

        it 'hosts on the three plain Windows triplets' {
            $script:l.HOST_TRIPLETS | should -be @('x64-windows','x86-windows','arm64-windows')
        }

        it 'has windeployqt among the Qt features' {
            $script:l.QT_FEATURES | should -be (@($script:common_qt) + 'windeployqt')
        }

        it 'puts vulkan in front of the common list' {
            $script:l.DEP_PORTS | should -be (@('vulkan') + @(common_ports $script:l.QT_FEATURES))
        }

        it 'is the same on arm64' {
            (lists windows arm64).TRIPLETS | should -be $script:l.TRIPLETS
            (lists windows arm64).DEP_PORTS | should -be $script:l.DEP_PORTS
        }

        it 'tries master updates on x64-windows-static' {
            $script:l.PRIMARY_TRIPLET | should -be 'x64-windows-static'
        }
    }

    context 'Linux' {
        it 'builds only the native triplet' {
            (lists linux x64).TRIPLETS   | should -be @('x64-linux')
            (lists linux arm64).TRIPLETS | should -be @('arm64-linux')
        }

        it 'hosts on the native triplet' {
            (lists linux x64).HOST_TRIPLETS   | should -be @('x64-linux')
            (lists linux arm64).HOST_TRIPLETS | should -be @('arm64-linux')
        }

        it 'has the X11 and fontconfig set among the Qt features' {
            (lists linux x64).QT_FEATURES |
                should -be (@($script:common_qt) + 'dbus','egl','fontconfig','xcb','xcb-sm','xcb-xlib')
        }

        it 'puts vulkan, the loader and gtk3 in front of the common list, in that order' {
            $l = lists linux x64
            $l.DEP_PORTS | should -be (@('vulkan','vulkan-loader[wayland,xlib,xcb]','gtk3[wayland]') +
                                       @(common_ports $l.QT_FEATURES))
        }

        it 'falls back to the host triplet where the primary one is not built' {
            (lists linux x64).PRIMARY_TRIPLET   | should -be 'x64-linux'
            (lists linux arm64).PRIMARY_TRIPLET | should -be 'arm64-linux'
        }
    }

    context 'macOS' {
        beforeall { $script:l = lists macos arm64 }

        it 'builds both architectures' {
            $script:l.TRIPLETS      | should -be @('x64-osx','arm64-osx')
            $script:l.HOST_TRIPLETS | should -be @('x64-osx','arm64-osx')
        }

        it 'adds nothing to the Qt features' {
            $script:l.QT_FEATURES | should -be $script:common_qt
        }

        it 'puts the Vulkan headers and MoltenVK in front of the common list' {
            $script:l.DEP_PORTS | should -be (@('vulkan-headers','moltenvk') + @(common_ports $script:common_qt))
        }

        it 'tries master updates on arm64-osx' {
            $script:l.PRIMARY_TRIPLET | should -be 'arm64-osx'
        }
    }

    context 'every platform' {
        it 'gives <platform> the same Android lists, built from the common set' -testcases @(
            @{ platform = 'windows' }, @{ platform = 'linux' }, @{ platform = 'macos' }
        ) {
            param($platform)

            $l = lists $platform x64

            $l.ANDROID_QT_FEATURES | should -be $script:android_qt
            $l.ANDROID_DEP_PORTS   | should -be $script:android_ports
            $l.ANDROID_TRIPLETS    | should -be @('arm64-android','arm-neon-android','x64-android',
                                                  'x86-android','riscv64-android')
        }

        it 'gives <platform> the shared lists' -testcases @(
            @{ platform = 'windows' }, @{ platform = 'linux' }, @{ platform = 'macos' }
        ) {
            param($platform)

            $l = lists $platform x64

            $l.COMMON_QT_FEATURES | should -be $script:common_qt
            $l.HOST_DEP_PORTS     | should -be @('glslang[tools]')
            $l.SKIP_PORTS['xp']      | should -be @('qtbase','qttools','vulkan','openal-soft')
            $l.SKIP_PORTS['os-http'] | should -be @('curl')
            $l.TOOLKITS           | should -be @('v143')
            $l.TARGET_SPECS['xp']['sdl3'] | should -be 'sdl3[vulkan]'
        }

        it 'names every port once in the name lists' {
            $l = lists linux x64

            $l.DEP_PORT_NAMES | should -be @($l.DEP_PORTS -replace '\[[^\]]+\]','')
            $l.ALL_DEP_PORT_NAMES | should -be @(@($l.DEP_PORT_NAMES) + @($l.ANDROID_DEP_PORT_NAMES) +
                                                 @($l.HOST_DEP_PORT_NAMES) | select-object -unique)
            $l.ALL_DEP_PORT_NAMES | should -contain 'glslang'
            $l.ALL_DEP_PORT_NAMES | should -contain 'gtk3'
        }
    }

    context 'the running module' {
        it 'took its lists from builder.yml for this host' {
            $l = get-builderlists -config (read-builderconfig (get-builderconfigpath))

            get-triplets     | should -be $l.TRIPLETS
            get-buildhosts   | should -be $l.HOST_TRIPLETS
            get-depports     | should -be $l.DEP_PORTS
            get-qtfeatures   | should -be $l.QT_FEATURES
            get-overlayports | should -be $l.OVERLAY_PORTS
        }

        it 'gives XP its specs and skips through get-depports' {
            $xp = @(get-depports 'x86-mingw-static')

            $xp | should -contain 'sdl3[vulkan]'
            $xp | should -not -contain 'sdl3[vulkan,libusb]'
            @($xp -replace '\[[^\]]+\]','') | should -not -contain 'qtbase'
        }
    }
}

describe 'master-overlay-ports' {

    it 'lists wxwidgets with its two submodules, in the overlay' {
        $wx = @(get-masteroverlayports | ?{ $_.Port -eq 'wxwidgets' })

        $wx.count | should -be 1
        $wx[0].Overlay   | should -be (get-overlayports)
        $wx[0].Upstream  | should -be 'https://github.com/wxWidgets/wxWidgets'
        $wx[0].Branch    | should -be 'master'
        $wx[0].RefVar    | should -be 'WX_REF'
        $wx[0].Sha512Var | should -be 'WX_SHA512'
        @($wx[0].Submodules.Path) | should -be @('src/stc/lexilla','src/stc/scintilla')
        @($wx[0].Submodules.RefVar) | should -be @('LEXILLA_REF','SCINTILLA_REF')
    }

    it 'names pins the overlay portfile really has' {
        $wx       = get-masteroverlayports | ?{ $_.Port -eq 'wxwidgets' }
        $portfile = join-path $wx.Overlay 'wxwidgets/portfile.cmake'

        if (-not (test-path $portfile)) { set-itresult -skipped -because "no overlay checkout at $($wx.Overlay)"; return }

        $lines = @(gc $portfile)

        foreach ($var in @($wx.RefVar, $wx.Sha512Var) + @($wx.Submodules | %{ $_.RefVar, $_.Sha512Var })) {
            & $script:vbam { get-cmakevar @args } $lines $var | should -not -benullorempty -because "$var is set() in the portfile"
        }
    }

    it 'reads the wx version off the #define and not the comment above it' {
        # On 2026-12-03 upstream put a comment naming wxVERSION_STRING above the
        # #define, and a pattern that could run across lines took the 3 of
        # wxMAJOR_VERSION from it.
        $wx = get-masteroverlayports | ?{ $_.Port -eq 'wxwidgets' }

        $header = @(
            '/*  Bump wxVERSION_STRING with this.  */'
            '#define wxMAJOR_VERSION      3'
            '#define wxMINOR_VERSION      9'
            '#define wxVERSION_STRING   wxT("wxWidgets 3.9.0")'
        ) -join "`n"

        [regex]::match($header, $wx.VersionPattern).groups[1].value | should -be '3.9.0'
    }

    it 'finds the overlay beside the module, as ../vcpkg-overlay' {
        $module_dir = split-path $script:vbam.path

        (get-builderlists -config $script:config -platform windows -arch x64).OVERLAY_PORTS |
            should -be ([IO.Path]::GetFullPath((join-path $module_dir '../vcpkg-overlay')))
    }

    it 'takes an absolute directory-path as it is' {
        $abs = [IO.Path]::GetFullPath($script:temp_dir)
        $yml = (real_yml) -replace '(?m)^    directory-path: \.\./vcpkg-overlay$', "    directory-path: '$abs'"

        (get-builderlists -config (read_yml $yml) -platform windows -arch x64).OVERLAY_PORTS | should -be $abs
    }

    it 'gives a master overlay port the overlay it names, the first by default' {
        $yml = (real_yml) -replace '(?m)^overlay-ports:$', @"
overlay-ports:
  - name:           other
    directory-path: /elsewhere/other
"@
        $l = get-builderlists -config (read_yml $yml) -platform windows -arch x64

        # The first is what the builds use; wxwidgets names vcpkg-overlay.
        $l.OVERLAY_PORTS | should -be '/elsewhere/other'
        @($l.OVERLAYS.keys) | should -be @('other', 'vcpkg-overlay')
        $l.MASTER_OVERLAY_PORTS[0].Overlay | should -be $l.OVERLAYS['vcpkg-overlay']

        $yml = $yml -replace '(?m)^    overlay:    vcpkg-overlay$', ''
        (get-builderlists -config (read_yml $yml) -platform windows -arch x64).MASTER_OVERLAY_PORTS[0].Overlay |
            should -be '/elsewhere/other'
    }

    it 'rejects a master overlay port naming an overlay that is not there' {
        $yml = (real_yml) -replace '(?m)^    overlay:    vcpkg-overlay$', '    overlay:    nowhere'

        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*overlay names nowhere, which is not in overlay-ports*'
    }

    it 'rejects overlay-ports that is not a list of named directories' {
        $yml = (real_yml) -replace '(?ms)^overlay-ports:.*?directory-path: \.\./vcpkg-overlay$', 'overlay-ports: ../vcpkg-overlay'
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } | should -throw '*overlay-ports has to be a list*'

        $yml = (real_yml) -replace '(?m)^    directory-path: \.\./vcpkg-overlay$', ''
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } | should -throw '*overlay-ports`[0`] has no directory-path*'

        $yml = (real_yml) -replace '(?m)^    directory-path: \.\./vcpkg-overlay$', "    directory-path: ../vcpkg-overlay`n  - name: vcpkg-overlay`n    directory-path: /x"
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } | should -throw '*names vcpkg-overlay twice*'
    }

    it 'takes the port fixer settings' {
        $fixer = get-portfixer

        $fixer.Command        | should -be 'claude'
        $fixer.Attempts       | should -be 3
        $fixer.TimeoutMinutes | should -be 240
        $fixer.Model          | should -be ''
    }
}

describe 'read-builderconfig: a broken builder.yml says what is wrong' {

    it 'rejects an unknown top-level key' {
        { read_yml ((real_yml) + "`ntriplet: [x64-linux]`n") } | should -throw "*unknown key 'triplet'*"
    }

    it 'rejects an unknown key inside a section' {
        $yml = (real_yml) -replace '(?m)^  macos:\s+\[vulkan-headers, moltenvk\]$', '  mac: [vulkan-headers]'
        { read_yml $yml } | should -throw "*unknown key 'mac' under dep-ports*"
    }

    it 'rejects an unknown key in a master overlay port' {
        $yml = (real_yml) -replace '(?m)^    branch:     master$', '    brnach:     master'
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw "*unknown key 'brnach' under master-overlay-ports``[0``]*"
    }

    it 'reports a YAML syntax error with where it is' {
        { read_yml "triplets:`n  windows: [x64-windows, curl[core]]`n" } | should -throw '*does not parse at line 2*'
    }

    it 'rejects a list where a name belongs' {
        $yml = (real_yml) -replace '(?m)^    - lua$', '    - [lua, luajit]'
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*dep-ports.common holds something other than a name*'
    }

    it 'rejects qtbase with features of its own' {
        $yml = (real_yml) -replace '(?m)^    - qtbase$', "    - 'qtbase[core]'"
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*name qtbase bare*'
    }

    it 'rejects a master overlay port with no upstream' {
        $yml = (real_yml) -replace '(?m)^    upstream:   https://github.com/wxWidgets/wxWidgets$', ''
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*master-overlay-ports`[0`] has no upstream*'
    }

    it 'rejects an upstream that is not on GitHub' {
        $yml = (real_yml) -replace '(?m)https://github.com/wxWidgets/wxWidgets$', 'https://gitlab.com/wx/wx'
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*https://github.com/<owner>/<repo>*'
    }

    it 'rejects a version pattern that is not a regex' {
        $yml = (real_yml) -replace "(?m)^      pattern: '.*'$", "      pattern: '(unclosed'"
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*version.pattern is not a valid regex*'
    }

    it 'rejects a platform with no triplets for this architecture' {
        $yml = (real_yml) -replace '(?m)^    - arm64-linux$', ''
        { get-builderlists -config (read_yml $yml) -platform linux -arch arm64 } |
            should -throw '*triplets.linux has no triplet for arm64*'
    }

    it 'rejects an empty file' {
        { read_yml '' } | should -throw '*is empty*'
    }

    it 'rejects a file that is not there' {
        { read-builderconfig (join-path $script:temp_dir 'nope.yml') } | should -throw '*does not exist*'
    }

    it 'fails the import of the module itself on a broken file' {
        $file = join-path $script:temp_dir 'broken.yml'
        [IO.File]::WriteAllText($file, "nonsense: 1`n")

        $shell = (get-process -id $PID).path
        $out   = & $shell -noprofile -command "`$env:VBAM_BUILDER_CONFIG = '$file'; import-module '$($script:vbam.path)'" 2>&1 | out-string

        $out | should -match "unknown key 'nonsense'"
    }

    it 'loads another file named by VBAM_BUILDER_CONFIG' {
        $file = join-path $script:temp_dir 'other.yml'
        [IO.File]::WriteAllText($file, ((real_yml) -replace '(?m)^  - v143$', '  - v142'))

        $shell = (get-process -id $PID).path
        $out   = & $shell -noprofile -command "`$env:VBAM_BUILDER_CONFIG = '$file'; import-module '$($script:vbam.path)'; get-toolkits" 2>&1 | out-string

        $out.trim() | should -be 'v142'
    }
}

describe 'get-configlist' {

    it 'gives nothing for a missing entry and one string for a scalar' {
        @(& $script:vbam { get-configlist $null 'x' }).count | should -be 0
        @(& $script:vbam { get-configlist 'zlib' 'x' })      | should -be @('zlib')
        @(& $script:vbam { get-configlist 3 'x' })           | should -be @('3')
    }

    it 'rejects a mapping' {
        { & $script:vbam { get-configlist ([ordered]@{ a = 1 }) 'x.y' } } | should -throw '*x.y has to be a list*'
    }
}

describe 'set-portspecs' {

    it 'swaps an entry by its name, whatever features it had' {
        & $script:vbam { set-portspecs @('zlib','sdl3[vulkan,libusb]','qtbase[core]') @{ sdl3 = 'sdl3[vulkan]' } } |
            should -be @('zlib','sdl3[vulkan]','qtbase[core]')
    }

    it 'leaves the list alone with no specs' {
        & $script:vbam { set-portspecs @('zlib','sdl3[vulkan]') @{} } | should -be @('zlib','sdl3[vulkan]')
    }
}

describe 'local-build.yml' {

    beforeeach {
        $script:dir = join-path $script:temp_dir "local-$([guid]::NewGuid().tostring('n').substring(0, 8))"
        ni -it dir $script:dir -force | out-null

        $script:base = join-path $script:dir 'builder.yml'
        [IO.File]::WriteAllText($script:base, (real_yml))

        function script:write_local([string]$text) {
            [IO.File]::WriteAllText((join-path $script:dir 'local-build.yml'), $text)
        }
    }

    it 'is not needed' {
        $c = read-builderconfig $script:base

        (get-builderlists -config $c -platform windows -arch x64).PRIMARY_TRIPLET | should -be 'x64-windows-static'
    }

    it 'changes the values it names and nothing beside them' {
        write_local "primary-triplet:`n  windows: x64-windows`nport-fixer:`n  model: opus`n"

        $l = get-builderlists -config (read-builderconfig $script:base) -platform windows -arch x64

        $l.PRIMARY_TRIPLET    | should -be 'x64-windows'
        $l.PORT_FIXER.Model   | should -be 'opus'
        $l.PORT_FIXER.Command | should -be 'claude'
        $l.PORT_FIXER.Attempts | should -be 3
        (get-builderlists -config (read-builderconfig $script:base) -platform macos -arch arm64).PRIMARY_TRIPLET |
            should -be 'arm64-osx'
    }

    it 'merges mappings all the way down' {
        write_local "port-features:`n  qtbase:`n    android:`n      add: [egl]`n"

        $l = get-builderlists -config (read-builderconfig $script:base) -platform windows -arch x64

        # android.add replaced, android.remove kept, the rest of qtbase's kept,
        # and sdl3's entry beside it.
        $l.ANDROID_QT_FEATURES | should -be (@($script:common_qt | ?{ $_ -ne 'network' }) + 'egl')
        $l.QT_FEATURES         | should -be (@($script:common_qt) + 'windeployqt')
        $l.DEP_PORTS           | should -contain 'sdl3[vulkan,libusb]'
    }

    it 'replaces a list whole' {
        write_local "triplets:`n  windows: [x64-windows, x64-windows-static]`n"

        $l = get-builderlists -config (read-builderconfig $script:base) -platform windows -arch x64

        $l.TRIPLETS | should -be @('x64-windows', 'x64-windows-static')
        (get-builderlists -config (read-builderconfig $script:base) -platform macos -arch x64).TRIPLETS |
            should -be @('x64-osx', 'arm64-osx')
    }

    it 'replaces the master overlay ports whole' {
        write_local "master-overlay-ports: []`n"

        @((get-builderlists -config (read-builderconfig $script:base) -platform windows -arch x64).MASTER_OVERLAY_PORTS).count |
            should -be 0
    }

    it 'is left out with -nolocal' {
        write_local "primary-triplet:`n  windows: x64-windows`n"

        (get-builderlists -config (read-builderconfig $script:base -nolocal) -platform windows -arch x64).PRIMARY_TRIPLET |
            should -be 'x64-windows-static'
    }

    it 'limits the jobs of one kind of run and not the other' {
        (get-builderlists -config (read-builderconfig $script:base) -platform linux -arch arm64).BUILD_JOBS.daily |
            should -be 0

        write_local "build-jobs:`n  daily: 4`n"

        $l = get-builderlists -config (read-builderconfig $script:base) -platform linux -arch arm64

        $l.BUILD_JOBS.daily   | should -be 4
        $l.BUILD_JOBS.nightly | should -be 0
    }

    it 'takes only a whole number of jobs' {
        write_local "build-jobs:`n  nightly: lots`n"

        { get-builderlists -config (read-builderconfig $script:base) -platform linux -arch arm64 } |
            should -throw "builder.yml: build-jobs.nightly has to be a whole number of jobs*"
    }

    it 'names itself in an unknown build-jobs key' {
        write_local "build-jobs:`n  dialy: 4`n"

        { read-builderconfig $script:base } | should -throw "local-build.yml: unknown key 'dialy' under build-jobs*"
    }

    it 'names itself in an unknown key' {
        write_local "port-fixer:`n  modle: opus`n"

        { read-builderconfig $script:base } | should -throw "local-build.yml: unknown key 'modle' under port-fixer*"
    }

    it 'names itself in a syntax error' {
        write_local "triplets: [x, y`n"

        { read-builderconfig $script:base } | should -throw 'local-build.yml: * does not parse*'
    }

    it 'leaves builder.yml as it was parsed' {
        write_local "primary-triplet:`n  windows: x64-windows`n"

        $base = read-builderconfig $script:base -nolocal
        $null = & $script:vbam { merge-config @args } $base (& $script:vbam { read-configfile @args } (join-path $script:dir 'local-build.yml'))

        $base['primary-triplet']['windows'] | should -be 'x64-windows-static'
    }

    it 'is read by the module, from beside the builder.yml it loads' {
        write_local "msvc-toolkits: [v142]`n"

        $shell = (get-process -id $PID).path
        $out   = & $shell -noprofile -command "`$env:VBAM_BUILDER_CONFIG = '$($script:base)'; import-module '$($script:vbam.path)'; get-toolkits" 2>&1 | out-string

        $out.trim() | should -be 'v142'
    }
}

describe 'import-yamlmodule' {

    it 'installs the YAML module when it is missing, and nothing it prints ends up in the parsed file' {
        # As on a builder that has never had it: no convertfrom-yaml, no module.
        # Missing at first, there once setup has run.
        $script:yaml_lookups = 0
        mock -modulename vbam-builder get-command {
            if ($script:yaml_lookups++) { [PSCustomObject]@{ Name = 'convertfrom-yaml' } }
        } -parameterfilter { $name -eq 'convertfrom-yaml' }
        mock -modulename vbam-builder get-module  { $null } -parameterfilter { $listavailable -and $name -eq 'powershell-yaml' }
        mock -modulename vbam-builder import-module { } -parameterfilter { $name -eq 'powershell-yaml' }
        mock -modulename vbam-builder install-setupmodules {
            'Installing the PowerShell module powershell-yaml for all users.'
            'PowerShell modules: all installed.'
        }

        # convertfrom-yaml is still there in truth, so the parse goes ahead.
        $config = & $script:vbam { read-configfile @args } (get-builderconfigpath) 6>$null 3>$null

        should -invoke -modulename vbam-builder install-setupmodules -times 1 -exactly
        $config | should -beoftype [System.Collections.Specialized.OrderedDictionary]
        $config.contains('port-features') | should -betrue
    }

    it 'does not run setup when the module is there' {
        mock -modulename vbam-builder install-setupmodules { throw 'not expected' }

        & $script:vbam { read-configfile @args } (get-builderconfigpath) | should -beoftype [System.Collections.Specialized.OrderedDictionary]
    }
}

describe 'port-features' {

    it 'gives a port its common features plus the platform''s' {
        $yml = (real_yml) -replace '(?m)^port-features:$', @"
port-features:
  faudio:
    common: [a]
    linux:  [b]
"@ -replace '(?m)^    - faudio$', '    - faudio'

        (get-builderlists -config (read_yml $yml) -platform linux -arch x64).DEP_PORTS   | should -contain 'faudio[a,b]'
        (get-builderlists -config (read_yml $yml) -platform windows -arch x64).DEP_PORTS | should -contain 'faudio[a]'
    }

    it 'takes android''s from the common set and a target''s from the platform''s set' {
        $yml = (real_yml) -replace '(?m)^port-features:$', @"
port-features:
  faudio:
    common:  [a, b]
    windows: [w]
    linux:   [l]
    android:
      remove: [b]
      add:    [d]
    xp:
      remove: [a]
      add:    [x]
"@
        $l = get-builderlists -config (read_yml $yml) -platform windows -arch x64

        $l.ANDROID_DEP_PORTS              | should -contain 'faudio[a,d]'
        $l.TARGET_SPECS['xp']['faudio']   | should -be 'faudio[b,w,x]'
    }

    it 'names a port bare when its features come to nothing' {
        $yml = (real_yml) -replace '(?m)^port-features:$', @"
port-features:
  faudio:
    common: [a]
    android:
      remove: [a]
"@
        (get-builderlists -config (read_yml $yml) -platform windows -arch x64).ANDROID_DEP_PORTS | should -contain 'faudio'
    }

    it 'applies to the platform lists and host-dep-ports too' {
        $yml = (real_yml) -replace '(?m)^port-features:$', @"
port-features:
  glslang:
    common: [tools, x]
  vulkan:
    common: [v]
"@ -replace "host-dep-ports: \['glslang\[tools\]'\]", 'host-dep-ports: [glslang]'

        $l = get-builderlists -config (read_yml $yml) -platform windows -arch x64

        $l.HOST_DEP_PORTS | should -be @('glslang[tools,x]')
        $l.DEP_PORTS[0]   | should -be 'vulkan[v]'
    }

    it 'rejects a port named with features of its own when port-features covers it' {
        $yml = (real_yml) -replace '(?m)^    - sdl3$', "    - 'sdl3[vulkan]'"

        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*name sdl3 bare in dep-ports.common*'
    }

    it 'rejects a target that targets does not name' {
        $yml = (real_yml) -replace '(?m)^    common: \[vulkan, libusb\]$', "    common: [vulkan, libusb]`n    win:`n      add: [x]"

        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw "*unknown key 'win' under port-features.sdl3*a target: xp, os-http*"
    }

    it 'rejects anything but remove and add for android and xp' {
        $yml = (real_yml) -replace '(?m)^      remove: \[libusb\]$', '      drop: [libusb]'

        { read_yml $yml } | should -throw "*unknown key 'drop' under port-features.sdl3.*"
    }

    it 'keeps the module''s Qt lists from qtbase''s entry' {
        $l = get-builderlists -config $script:config -platform windows -arch x64

        $l.COMMON_QT_FEATURES  | should -be $script:common_qt
        $l.QT_FEATURES         | should -be (@($script:common_qt) + 'windeployqt')
        $l.ANDROID_QT_FEATURES | should -be $script:android_qt
    }
}

describe 'targets and skip-ports' {

    it 'puts each triplet in its targets, in the file''s order' {
        get-triplettargets 'x86-mingw-static'     | should -be @('xp')
        get-triplettargets 'x64-mingw-static'     | should -be @('os-http')
        get-triplettargets 'arm64-windows-static' | should -be @('os-http')
        get-triplettargets 'x64-osx'              | should -be @('os-http')
        get-triplettargets 'arm64-android'        | should -be @('android')
        @(get-triplettargets 'x64-linux').count   | should -be 0
    }

    it 'gives every triplet the list the module hard-coded before' {
        # XP: libusb and Qt out, curl in. The other Windows triplets and
        # macOS: curl out. Linux and Android: curl in.
        $xp = @(get-depports 'x86-mingw-static')
        $xp | should -contain 'sdl3[vulkan]'
        $xp | should -contain 'curl[core,openssl]'
        @($xp -replace '\[[^\]]+\]','') | should -not -contain 'qtbase'

        foreach ($t in 'x64-mingw-static','x64-windows','arm64-windows-static','x64-osx') {
            @((get-depports $t) -replace '\[[^\]]+\]','') | should -not -contain 'curl' -because $t
            get-depports $t | should -contain 'sdl3[vulkan,libusb]' -because $t
        }

        foreach ($t in 'x64-linux','arm64-android') {
            get-depports $t | should -contain 'curl[core,openssl]' -because $t
        }
    }

    it 'takes a target of the file''s own, with its features and its skips' {
        $yml = (real_yml) -replace '(?m)^targets:$', "targets:`n  riscv: ['^riscv64-']" `
                          -replace '(?m)^skip-ports:$', "skip-ports:`n  riscv: [lua]" `
                          -replace '(?m)^    common: \[vulkan, libusb\]$', "    common: [vulkan, libusb]`n    riscv:`n      remove: [vulkan]"

        $l = get-builderlists -config (read_yml $yml) -platform linux -arch x64

        @($l.TARGETS.keys)              | should -be @('riscv', 'xp', 'os-http')
        $l.SKIP_PORTS['riscv']          | should -be @('lua')
        $l.TARGET_SPECS['riscv']['sdl3'] | should -be 'sdl3[libusb]'
    }

    it 'takes skip-ports for android' {
        $yml = (real_yml) -replace '(?m)^skip-ports:$', "skip-ports:`n  android: [lua]"

        (get-builderlists -config (read_yml $yml) -platform linux -arch x64).SKIP_PORTS['android'] | should -be @('lua')
    }

    it 'rejects skip-ports for a target that is not there' {
        $yml = (real_yml) -replace '(?m)^skip-ports:$', "skip-ports:`n  nowhere: [lua]"

        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*skip-ports names nowhere, which is not android or a target*'
    }

    it 'rejects a target named android' {
        $yml = (real_yml) -replace '(?m)^targets:$', "targets:`n  android: ['-android']"

        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } |
            should -throw '*android is a target already*'
    }

    it 'rejects a target with no triplets, or a pattern that is not a regex' {
        $yml = (real_yml) -replace '(?m)^targets:$', "targets:`n  empty: []"
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } | should -throw '*targets.empty names no triplets*'

        $yml = (real_yml) -replace '(?m)^targets:$', "targets:`n  broken: ['(x']"
        { get-builderlists -config (read_yml $yml) -platform windows -arch x64 } | should -throw '*targets.broken has (x, which is not a valid regex*'
    }

    it 'rejects targets or skip-ports that are not mappings' {
        { read_yml ((real_yml) -replace '(?ms)^skip-ports:.*?(?=^# Build tooling)', "skip-ports: [curl]`n`n") } |
            should -throw '*skip-ports has to be a mapping*'
    }
}
