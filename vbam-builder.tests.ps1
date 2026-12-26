#requires -Modules Pester

<#
.SYNOPSIS
    Pester tests for the set-vsenv function in vbam-builder.psm1.

.DESCRIPTION
    Run with:

        pwsh -noprofile -command 'invoke-pester ./vbam-builder.tests.ps1 -output detailed'

    vcvarsall.bat is mocked, so these tests do not need a working Visual
    Studio installation, but set-vsenv itself is only defined when one is
    found, so everything is skipped when it is not.
#>

# ── the module has to be loaded at discovery time for -skip ─────────
# -disablenamechecking is not among these: every name the module exports is
# verb-noun with an approved verb now, so there is nothing to warn about.
$script:vbam = import-module "$PSScriptRoot/vbam-builder.psm1" -force -passthru

$script:has_vsenv = [bool](& $script:vbam { get-command set-vsenv -ea ignore })

beforeall {
    # ── snapshot environment so tests cannot pollute each other ──────
    $script:env_snap = @{}
    gci env: | %{ $script:env_snap[$_.name] = $_.value }

    # ── temp directory for the mock vcvarsall and test files ─────────
    $script:temp_dir = join-path ([system.io.path]::gettemppath()) `
        "vbam-builder-tests-$PID"
    ni -itemtype directory $script:temp_dir -force | out-null

    # ── mock vcvarsall.bat ──────────────────────────────────────────
    # Calls a generated response.bat that sets env vars and echoes
    # banner lines, so the subsequent `&& set` (from set-vsenv) outputs
    # the correct merged environment.
    $script:mock_vcvarsall = join-path $script:temp_dir 'vcvarsall.bat'
    $script:mock_response  = join-path $script:temp_dir 'vcvarsall_response.bat'
    $script:mock_exitcode  = join-path $script:temp_dir 'vcvarsall_exitcode.txt'
    $script:mock_args_log  = join-path $script:temp_dir 'vcvarsall_args.txt'

    @"
@echo off
echo %* > "$($script:mock_args_log)"
if not exist "$($script:mock_exitcode)" goto :RUN
set /p EXITCODE=<"$($script:mock_exitcode)"
if not "%EXITCODE%"=="0" exit /b %EXITCODE%
:RUN
if exist "$($script:mock_response)" call "$($script:mock_response)"
"@ | set-content $script:mock_vcvarsall -encoding ascii

    # $DEP_PORTS holds install specs, and one carrying a feature set --
    # qtbase does -- is not equal to its own bare name. Compare on the name.
    function script:port_names($ports) { @(@($ports) -replace '\[[^\]]+\]', '') }

    function script:set_mock_output {
        param([string[]]$lines = @(), [int]$exit_code = 0)

        if ($lines) {
            # Convert response lines into a bat file: VAR=value lines
            # become `set` commands, non-VAR lines become `echo` commands.
            $bat = @('@echo off') + @($lines | %{
                if ($_ -match '^[A-Za-z_][A-Za-z_0-9]*=') { "set `"$_`"" }
                else { "echo $_" }
            })
            $bat | set-content $script:mock_response -encoding ascii
        }
        elseif (test-path $script:mock_response) {
            ri $script:mock_response
        }
        "$exit_code" | set-content $script:mock_exitcode -encoding ascii
    }

    function script:get_mock_args {
        if (test-path $script:mock_args_log) {
            (gc $script:mock_args_log -raw).trim()
        }
    }

    # ── build a standard mock vcvarsall response for a given arch ───
    function script:new_vcvarsall_response {
        param(
            [string]$arch          = 'x64',
            [string]$vs_root       = 'C:\Program Files\Microsoft Visual Studio\18\Community',
            [string]$sdk_bin       = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0',
            [string]$tools_version = '14.50.35717'
        )

        $host_arch = 'x64'

        $target_arch = if ($arch -iin 'x64','amd64') { 'x64' }
                       elseif ($arch -ieq 'x86')     { 'x86' }
                       elseif ($arch -ieq 'arm64')    { 'arm64' }
                       else { $arch }

        $msvc_bin = "$vs_root\VC\Tools\MSVC\$tools_version\bin\Host${host_arch}\${target_arch}"

        $vs_path_entries = @(
            $msvc_bin
            "$vs_root\Common7\IDE\VC\VCPackages"
            "$vs_root\Common7\IDE\CommonExtensions\Microsoft\TestWindow"
            "$vs_root\MSBuild\Current\bin\Roslyn"
            'C:\Program Files (x86)\Microsoft SDKs\Windows\v10.0A\bin\NETFX 4.8 Tools\x64'
            'C:\Program Files (x86)\HTML Help Workshop'
            "$sdk_bin\${target_arch}"
            'C:\Program Files (x86)\Windows Kits\10\bin\x64'
            "$vs_root\MSBuild\Current\Bin\amd64"
            'C:\WINDOWS\Microsoft.NET\Framework64\v4.0.30319'
            "$vs_root\Common7\IDE"
            "$vs_root\Common7\Tools"
            "$vs_root\VC\vcpkg"
        )

        # Use %Path% so cmd.exe expands the actual inherited PATH at
        # runtime — this respects any stripping set-vsenv does before launch.
        $vs_path_joined = $vs_path_entries -join ';'

        @(
            "[vcvarsall.bat] Environment initialized for: '${target_arch}'"
            "Path=%Path%;$vs_path_joined"
            "INCLUDE=$vs_root\VC\Tools\MSVC\$tools_version\include;$sdk_bin\..\..\..\include\10.0.26100.0\ucrt;$sdk_bin\..\..\..\include\10.0.26100.0\shared;$sdk_bin\..\..\..\include\10.0.26100.0\um"
            "LIB=$vs_root\VC\Tools\MSVC\$tools_version\lib\${target_arch};$sdk_bin\..\..\..\lib\10.0.26100.0\ucrt\${target_arch};$sdk_bin\..\..\..\lib\10.0.26100.0\um\${target_arch}"
            "LIBPATH=$vs_root\VC\Tools\MSVC\$tools_version\lib\${target_arch}"
            "EXTERNAL_INCLUDE=$vs_root\VC\Tools\MSVC\$tools_version\include"
            "VSINSTALLDIR=$vs_root\"
            "VCToolsVersion=$tools_version"
            "VSCMD_ARG_HOST_ARCH=$host_arch"
            "VSCMD_ARG_TGT_ARCH=$target_arch"
            "__VSCMD_PREINIT_PATH=$env:Path"
        )
    }

    # ── module internals ────────────────────────────────────────────
    # set-vsenv and the env helpers are private to the module, so they are
    # called in its session state.
    $script:vbam = get-module vbam-builder

    function script:set-vsenv     { & $script:vbam { set-vsenv @args }     @args }
    function script:save-env  { & $script:vbam { save-env }  }
    function script:restore-env { & $script:vbam { restore-env } }

    function script:get_vsenv_state {
        & $script:vbam { $script:vsenv_state }
    }

    function script:get_vsenv_vcpkg_in_path {
        & $script:vbam { $script:vsenv_vcpkg_in_path }
    }

    function script:reset_vsenv {
        try { set-vsenv -unload } catch {}
        & $script:vbam {
            $script:vsenv_state = $null
            $script:vsenv_vcpkg_in_path = $null
        }
    }

    function script:invoke_vsenv {
        param([string]$arch = 'x64', [string]$toolkit, [string[]]$extra_lines = @())

        $response = new_vcvarsall_response -arch $arch
        if ($extra_lines) { $response = $response + $extra_lines }
        set_mock_output -lines $response
        if ($toolkit) { set-vsenv $arch $toolkit }
        else          { set-vsenv $arch }
    }

    # ── inject the mock vcvarsall into the module ───────────────────
    # No $has_vsenv check here, that is set during discovery and is not
    # visible in this scope, and the describe below is skipped anyway.
    & $script:vbam {
        $script:vcvarsall = resolve-path $args[0]
    } $script:mock_vcvarsall
}

afterall {
    ri env:* -force -ea ignore
    $script:env_snap.getenumerator() | %{
        si -literalpath "env:$($_.key)" $_.value
    }

    if ($script:temp_dir -and (test-path $script:temp_dir)) {
        ri $script:temp_dir -recurse -force -ea ignore
    }
}

# ════════════════════════════════════════════════════════════════════════
#  set-vsenv
# ════════════════════════════════════════════════════════════════════════
describe 'set-vsenv' -skip:(-not $script:has_vsenv) {

    beforeall {
        $script:vsenv_env_snap = @{}
        gci env: | %{ $script:vsenv_env_snap[$_.name] = $_.value }
    }

    beforeeach {
        ri env:* -force -ea ignore
        $script:vsenv_env_snap.getenumerator() | %{
            si -literalpath "env:$($_.key)" $_.value
        }
        reset_vsenv
    }

    # ── Initial Load ────────────────────────────────────────────────
    describe 'Initial Load' {

        it 'adds VS tool paths to $env:Path' {
            invoke_vsenv -arch x64
            $env:Path | should -match 'Microsoft Visual Studio'
            $env:Path | should -match 'MSVC'
        }

        it 'sets INCLUDE from vcvarsall output' {
            invoke_vsenv -arch x64
            $env:INCLUDE | should -not -benullorempty
            $env:INCLUDE | should -match 'MSVC'
        }

        it 'sets LIB from vcvarsall output' {
            invoke_vsenv -arch x64
            $env:LIB | should -not -benullorempty
            $env:LIB | should -match 'MSVC'
        }

        it 'sets LIBPATH from vcvarsall output' {
            invoke_vsenv -arch x64
            $env:LIBPATH | should -not -benullorempty
        }

        it 'sets EXTERNAL_INCLUDE from vcvarsall output' {
            invoke_vsenv -arch x64
            $env:EXTERNAL_INCLUDE | should -not -benullorempty
        }

        it 'sets scalar env vars like VSINSTALLDIR' {
            invoke_vsenv -arch x64
            $env:VSINSTALLDIR | should -not -benullorempty
            $env:VSINSTALLDIR | should -match 'Microsoft Visual Studio'
        }

        it 'records vsenv_state' {
            invoke_vsenv -arch x64
            $state = get_vsenv_state
            $state | should -not -benullorempty
            $state.saved_lists | should -not -benullorempty
            $state.vars | should -not -benullorempty
        }

        it 'appends VS entries AFTER baseline PATH entries' {
            $first_baseline = ($env:Path -split ';')[0]
            invoke_vsenv -arch x64
            $entries = $env:Path -split ';'
            $base_idx = [array]::indexof($entries, $first_baseline)
            $vs_idx = 0
            for ($i = 0; $i -lt $entries.count; $i++) {
                if ($entries[$i] -match 'Microsoft Visual Studio') { $vs_idx = $i; break }
            }
            $vs_idx | should -begreaterthan $base_idx
        }

        it 'uses default arch when none specified' {
            set_mock_output -lines (new_vcvarsall_response -arch x64)
            set-vsenv
            get_mock_args | should -not -benullorempty
        }
    }

    # ── Unload ──────────────────────────────────────────────────────
    describe 'Unload' {

        it 'removes the VS entries from PATH' {
            $baseline = $env:Path
            invoke_vsenv -arch x64
            $env:Path | should -not -be $baseline
            set-vsenv -unload
            $env:Path | should -not -match '\\Microsoft Visual Studio\\'
        }

        it 'restores INCLUDE to pre-vsenv value' {
            $before = $env:INCLUDE
            invoke_vsenv -arch x64
            set-vsenv -unload
            $env:INCLUDE | should -be $before
        }

        it 'restores LIB to pre-vsenv value' {
            $before = $env:LIB
            invoke_vsenv -arch x64
            set-vsenv -unload
            $env:LIB | should -be $before
        }

        it 'removes env vars that did not exist before set-vsenv' {
            ri env:VSINSTALLDIR -ea ignore
            invoke_vsenv -arch x64
            $env:VSINSTALLDIR | should -not -benullorempty
            set-vsenv -unload
            $env:VSINSTALLDIR | should -benullorempty
        }

        it 'clears vsenv_state to null' {
            invoke_vsenv -arch x64
            get_vsenv_state | should -not -benullorempty
            set-vsenv -unload
            get_vsenv_state | should -benullorempty
        }

        it 'is idempotent' {
            invoke_vsenv -arch x64
            set-vsenv -unload
            { set-vsenv -unload } | should -not -throw
        }
    }

    # ── Session PATH Additions ──────────────────────────────────────
    # set-vsenv subtracts the entries vcvarsall added rather than restoring
    # the PATH baseline it captured when it loaded, so entries added to
    # PATH in between are kept.
    describe 'Session PATH Additions' {

        it 'keeps an entry added after the load across a reload' {
            $new_dir = join-path $script:temp_dir 'added-by-hand'

            invoke_vsenv -arch x64
            $env:Path = $new_dir + ';' + $env:Path

            invoke_vsenv -arch x64

            ($env:Path -split ';') | should -contain $new_dir
        }

        it 'keeps an entry added after the load across an arch switch' {
            $new_dir = join-path $script:temp_dir 'added-before-switch'

            invoke_vsenv -arch x64
            $env:Path = $new_dir + ';' + $env:Path

            invoke_vsenv -arch arm64

            ($env:Path -split ';') | should -contain $new_dir
            $env:Path | should -match 'arm64'
        }

        it 'keeps an entry added after the load across an unload' {
            $new_dir = join-path $script:temp_dir 'added-before-unload'

            invoke_vsenv -arch x64
            $env:Path = $new_dir + ';' + $env:Path

            set-vsenv -unload

            ($env:Path -split ';') | should -contain $new_dir
            $env:Path | should -not -match '\\Microsoft Visual Studio\\'
        }

        it 'records the PATH entries vcvarsall added' {
            invoke_vsenv -arch x64

            $added = (get_vsenv_state).vcvarsall_additions['PATH']

            $added | should -not -benullorempty
            $added['C:\Program Files\Microsoft Visual Studio\18\Community\Common7\IDE'] |
                should -betrue
        }

        it 'does not record VCPKG_ROOT as an addition' {
            $env:VCPKG_ROOT = join-path $script:temp_dir 'vcpkg-additions'
            ni -itemtype directory $env:VCPKG_ROOT -force | out-null

            invoke_vsenv -arch x64

            $added = (get_vsenv_state).vcvarsall_additions['PATH']

            $added[$env:VCPKG_ROOT.trimend('/\')] | should -not -betrue
        }

        it 'still strips VS entries inherited from a parent shell' {
            # Entries that vcvarsall did not add in this session are not in
            # the record, so unloading falls back to matching them.
            invoke_vsenv -arch x64
            $env:Path = 'C:\Program Files\Microsoft Visual Studio\18\Community\Inherited;' +
                $env:Path

            set-vsenv -unload

            $env:Path | should -not -match '\\Microsoft Visual Studio\\'
        }

        it 'does not duplicate entries across repeated loads' {
            # The first load also absorbs any VS entries inherited from a
            # parent shell, so compare once the environment has settled.
            invoke_vsenv -arch x64
            invoke_vsenv -arch x64
            $once = $env:Path

            invoke_vsenv -arch x64
            invoke_vsenv -arch x64

            $env:Path | should -be $once

            $entries = $env:Path -split ';' | ? length | %{ $_.trimend('/\') }
            ($entries | select -unique).count | should -be $entries.count
        }
    }

    # ── Unload then Reload ──────────────────────────────────────────
    describe 'Unload then Reload' {

        it 'produces identical VS entries to a fresh load' {
            invoke_vsenv -arch x64
            $first_vs = ($env:Path -split ';') | ? { $_ -match 'Microsoft Visual Studio' }

            set-vsenv -unload
            invoke_vsenv -arch x64
            $reload_vs = ($env:Path -split ';') | ? { $_ -match 'Microsoft Visual Studio' }

            ($reload_vs -join ';') | should -be ($first_vs -join ';')
        }

        it 'does not accumulate entries' {
            invoke_vsenv -arch x64
            $first_count = ($env:Path -split ';').count

            set-vsenv -unload
            invoke_vsenv -arch x64
            ($env:Path -split ';').count | should -be $first_count
        }
    }

    # ── Architecture Switching ──────────────────────────────────────
    describe 'Architecture Switching' {

        it 'switches from x64 to arm64 with cross-compile syntax' {
            invoke_vsenv -arch x64
            invoke_vsenv -arch arm64
            get_mock_args | should -match 'arm64'
            $env:Path | should -match 'arm64'
        }

        it 'switches from x64 to x86' {
            invoke_vsenv -arch x64
            invoke_vsenv -arch x86
            $env:Path | should -match 'x86'
        }

        it 'preserves user INCLUDE additions across arch switch' {
            invoke_vsenv -arch x64
            $env:INCLUDE += ';C:\Users\custom\include'
            invoke_vsenv -arch arm64
            $env:INCLUDE | should -match 'custom\\include'
        }

        it 'does not accumulate stale entries across rapid switches' {
            invoke_vsenv -arch x64
            invoke_vsenv -arch arm64
            invoke_vsenv -arch x86
            invoke_vsenv -arch x64

            $entries = $env:Path -split ';'
            ($entries | ? { $_ -match 'HostX64\\arm64' }) | should -benullorempty
            ($entries | ? { $_ -match 'HostX64\\x86' })   | should -benullorempty
        }

        it 'treats x64 and amd64 as synonyms' {
            invoke_vsenv -arch x64
            $env:Path | should -match 'HostX64\\x64'

            reset_vsenv
            ri env:* -force -ea ignore
            $script:vsenv_env_snap.getenumerator() | %{
                si -literalpath "env:$($_.key)" $_.value
            }

            invoke_vsenv -arch amd64
            $env:Path | should -match 'HostX64\\x64'
        }
    }

    # ── VCPKG_ROOT Handling ─────────────────────────────────────────
    describe 'VCPKG_ROOT Handling' {

        beforeeach {
            $script:mock_vcpkg_root = join-path $script:temp_dir 'vcpkg'
            ni -itemtype directory $script:mock_vcpkg_root -force | out-null
            $env:VCPKG_ROOT = $script:mock_vcpkg_root
        }

        it 'preserves VCPKG_ROOT value across set-vsenv load' {
            $before = $env:VCPKG_ROOT
            invoke_vsenv -arch x64
            $env:VCPKG_ROOT | should -be $before
        }

        it 'includes VCPKG_ROOT in PATH after load' {
            invoke_vsenv -arch x64
            $entries = $env:Path -split ';' | %{ $_.trimend('/\') }
            $entries | should -contain $script:mock_vcpkg_root.trimend('/\')
        }

        it 'keeps VCPKG_ROOT in PATH after unload' {
            invoke_vsenv -arch x64
            set-vsenv -unload
            $entries = $env:Path -split ';' | %{ $_.trimend('/\') }
            $entries | should -contain $script:mock_vcpkg_root.trimend('/\')
        }

        it 'replaces VS-bundled VC\vcpkg with VCPKG_ROOT' {
            invoke_vsenv -arch x64
            $vc_vcpkg = ($env:Path -split ';') | ? { $_ -match '[/\\]VC[/\\]vcpkg$' }
            $vc_vcpkg | should -benullorempty
        }

        context 'VCPKG_ROOT changes between calls' {

            it 'strips old VCPKG_ROOT and adds new one' {
                invoke_vsenv -arch x64
                set-vsenv -unload

                $new_root = join-path $script:temp_dir 'vcpkg-v143'
                ni -itemtype directory $new_root -force | out-null
                $env:VCPKG_ROOT = $new_root

                invoke_vsenv -arch x64

                $entries = $env:Path -split ';' | %{ $_.trimend('/\') }
                $entries | should -contain $new_root.trimend('/\')
                $entries | should -not -contain $script:mock_vcpkg_root.trimend('/\')
            }

            it 'updates vsenv_vcpkg_in_path tracking variable' {
                invoke_vsenv -arch x64
                get_vsenv_vcpkg_in_path | should -be $script:mock_vcpkg_root.trimend('/\')

                set-vsenv -unload
                $new_root = join-path $script:temp_dir 'vcpkg-new'
                ni -itemtype directory $new_root -force | out-null
                $env:VCPKG_ROOT = $new_root

                invoke_vsenv -arch x64
                get_vsenv_vcpkg_in_path | should -be $new_root.trimend('/\')
            }

            it 'handles change without intermediate unload' {
                invoke_vsenv -arch x64

                $new_root = join-path $script:temp_dir 'vcpkg-direct'
                ni -itemtype directory $new_root -force | out-null
                $env:VCPKG_ROOT = $new_root

                invoke_vsenv -arch x64

                $entries = $env:Path -split ';' | %{ $_.trimend('/\') }
                $entries | should -contain $new_root.trimend('/\')
                ($entries | ? { $_ -ieq $script:mock_vcpkg_root.trimend('/\') }) |
                    should -benullorempty
            }
        }

        context 'VCPKG_ROOT is unset' {
            it 'does not error when VCPKG_ROOT is null' {
                ri env:VCPKG_ROOT -ea ignore
                { invoke_vsenv -arch x64 } | should -not -throw
            }
        }

        context 'vcpkg LIB/INCLUDE arch rewriting' {
            it 'rewrites vcpkg triplet paths on arch switch' {
                $env:LIB     = "$($script:mock_vcpkg_root)/installed/x64-windows-static/lib"
                $env:INCLUDE = "$($script:mock_vcpkg_root)/installed/x64-windows-static/include"

                invoke_vsenv -arch x64
                invoke_vsenv -arch arm64

                $env:LIB     | should -match 'arm64-windows-static'
                $env:INCLUDE | should -match 'arm64-windows-static'
            }
        }
    }

    # ── PATH Deduplication ──────────────────────────────────────────
    describe 'PATH Deduplication' {

        it 'deduplicates entries differing only by trailing backslash' {
            $d = join-path $script:temp_dir 'dedup-test'
            ni -itemtype directory $d -force | out-null
            $env:Path = "${d}\;${d};$env:Path"

            invoke_vsenv -arch x64

            $found = ($env:Path -split ';') | ? { $_.trimend('/\') -ieq $d.trimend('/\') }
            $found.count | should -be 1
        }

        it 'deduplicates case-insensitively' {
            $d = join-path $script:temp_dir 'CaseTest'
            ni -itemtype directory $d -force | out-null
            $env:Path = "$($d.tolower());$($d.toupper());$env:Path"

            invoke_vsenv -arch x64

            $found = ($env:Path -split ';') | ? { $_.trimend('/\') -ieq $d.trimend('/\') }
            $found.count | should -be 1
        }

        it 'normalizes double backslashes from vcvarsall output' {
            $response = new_vcvarsall_response -arch x64
            $response = $response | %{
                if ($_ -match '^Path=') { $_ -replace 'Common7\\IDE', 'Common7\\\\IDE' }
                else { $_ }
            }
            set_mock_output -lines $response
            set-vsenv x64

            ($env:Path -split ';') | ? { $_ -match '\\\\' } | should -benullorempty
        }

        it 'keeps first occurrence for duplicates' {
            $first_baseline = ($env:Path -split ';' | ? { $_ })[0]
            invoke_vsenv -arch x64
            ($env:Path -split ';')[0] | should -be $first_baseline
        }
    }

    # ── List Var Management ─────────────────────────────────────────
    describe 'List Var Management' {

        it 'prepends vcvarsall entries BEFORE user entries for INCLUDE/LIB' {
            $env:INCLUDE = 'C:\Users\custom\include'
            invoke_vsenv -arch x64

            $entries = $env:INCLUDE -split ';'
            $custom_idx = [array]::indexof($entries, 'C:\Users\custom\include')
            $msvc_idx = 0
            for ($i = 0; $i -lt $entries.count; $i++) {
                if ($entries[$i] -match 'MSVC') { $msvc_idx = $i; break }
            }
            $msvc_idx | should -belessthan $custom_idx
        }

        it 'records vcvarsall_additions for non-PATH list vars' {
            invoke_vsenv -arch x64
            $state = get_vsenv_state
            $state.vcvarsall_additions | should -not -benullorempty
            $state.vcvarsall_additions['INCLUDE'] | should -not -benullorempty
            $state.vcvarsall_additions['LIB'] | should -not -benullorempty
        }

        it 'subtracts previous vcvarsall additions on arch switch' {
            invoke_vsenv -arch x64
            $env:INCLUDE += ';C:\Users\custom\include'
            invoke_vsenv -arch arm64

            # user addition survives the arch switch
            $env:INCLUDE | should -match 'custom\\include'
            # LIB has arch-specific paths (lib\arm64 vs lib\x64)
            $env:LIB | should -match 'arm64'
        }
    }

    # ── vs_strip_re Pattern ─────────────────────────────────────────
    describe 'vs_strip_re Pattern' {

        beforeall {
            $script:vs_strip_re = '[/\\]Microsoft Visual Studio[/\\]|[/\\]Microsoft SDKs[/\\]|[/\\]Windows Kits[/\\](?:[^/\\]+[/\\](?:bin|lib|include|UnionMetadata|References)[/\\]|NETFXSDK[/\\])|[/\\]Microsoft\.NET[/\\]|[/\\]HTML Help Workshop'
        }

        it 'strips \Microsoft Visual Studio\ paths' {
            'C:\Program Files\Microsoft Visual Studio\2022\Community\VC' |
                should -match $script:vs_strip_re
        }

        it 'strips \Microsoft SDKs\ paths' {
            'C:\Program Files (x86)\Microsoft SDKs\Windows\v10.0A' |
                should -match $script:vs_strip_re
        }

        it 'strips Windows Kits SDK bin paths' {
            'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64' |
                should -match $script:vs_strip_re
        }

        it 'does NOT strip Windows Performance Toolkit' {
            'C:\Program Files (x86)\Windows Kits\10\Windows Performance Toolkit' |
                should -not -match $script:vs_strip_re
        }

        it 'strips NETFXSDK under Windows Kits' {
            'C:\Program Files (x86)\Windows Kits\NETFXSDK\4.8' |
                should -match $script:vs_strip_re
        }

        it 'strips \Microsoft.NET\ paths' {
            'C:\WINDOWS\Microsoft.NET\Framework64\v4.0.30319' |
                should -match $script:vs_strip_re
        }

        it 'strips HTML Help Workshop' {
            'C:\Program Files (x86)\HTML Help Workshop' |
                should -match $script:vs_strip_re
        }

        it 'does NOT match PowerShell paths' {
            'C:\Program Files\PowerShell\7' | should -not -match $script:vs_strip_re
        }

        it 'does NOT match Git paths' {
            'C:\Program Files\Git\cmd' | should -not -match $script:vs_strip_re
        }

        it 'handles forward slash separators' {
            'C:/Program Files/Microsoft Visual Studio/2022/Community' |
                should -match $script:vs_strip_re
        }
    }

    # ── __VSCMD_PREINIT_* Handling ──────────────────────────────────
    describe '__VSCMD_PREINIT_* Handling' {

        it 'discards __VSCMD_PREINIT_* from vcvarsall output' {
            invoke_vsenv -arch x64
            $env:__VSCMD_PREINIT_PATH | should -benullorempty
        }

        it 'removes pre-existing __VSCMD_PREINIT_* vars' {
            $env:__VSCMD_PREINIT_PATH = 'C:\old\path'
            invoke_vsenv -arch x64
            $env:__VSCMD_PREINIT_PATH | should -benullorempty
        }
    }

    # ── Variables vcvarsall passes through unchanged ────────────────
    describe 'Caller variables' {

        it 'does not record a variable vcvarsall did not change' {
            $env:VCPKG_OVERLAY_TRIPLETS = 'C:\overlay\triplets-default'
            invoke_vsenv -arch x64

            (get_vsenv_state).vars.containskey('VCPKG_OVERLAY_TRIPLETS') | should -befalse
        }

        it 'keeps a variable set between two loads' {
            # What enter-buildenv does: point the overlay triplets at the
            # toolkit's directory, then load that toolkit's environment.
            $env:VCPKG_OVERLAY_TRIPLETS = 'C:\overlay\triplets-default'
            invoke_vsenv -arch x64

            $env:VCPKG_OVERLAY_TRIPLETS = 'C:\overlay\triplets-v143'
            invoke_vsenv -arch x64 -toolkit v143

            $env:VCPKG_OVERLAY_TRIPLETS | should -be 'C:\overlay\triplets-v143'
        }

        it 'still restores a variable vcvarsall changed' {
            $env:VSINSTALLDIR = 'C:\before\'
            invoke_vsenv -arch x64
            $env:VSINSTALLDIR | should -not -be 'C:\before\'

            set-vsenv -unload
            $env:VSINSTALLDIR | should -be 'C:\before\'
        }
    }

    # ── VCPKG_ROOT exclusion from state.vars ────────────────────────
    describe 'VCPKG_ROOT state management' {

        it 'does not store VCPKG_ROOT in state.vars' {
            $env:VCPKG_ROOT = join-path $script:temp_dir 'vcpkg'
            ni -itemtype directory $env:VCPKG_ROOT -force | out-null
            invoke_vsenv -arch x64

            $state = get_vsenv_state
            $state.vars.containskey('VCPKG_ROOT') | should -befalse
        }

        it 'preserves VCPKG_ROOT after vcvarsall might overwrite it' {
            $original = join-path $script:temp_dir 'my-vcpkg'
            ni -itemtype directory $original -force | out-null
            $env:VCPKG_ROOT = $original

            $response = new_vcvarsall_response -arch x64
            $response += 'VCPKG_ROOT=C:\Different\vcpkg'
            set_mock_output -lines $response
            set-vsenv x64

            $env:VCPKG_ROOT | should -be $original
        }
    }

    # ── Error Handling ──────────────────────────────────────────────
    describe 'Error Handling' {
        it 'throws when vcvarsall exits nonzero' {
            set_mock_output -lines @() -exit_code 1
            { set-vsenv x64 } | should -throw '*vcvarsall*'
        }
    }

    # ── NoDefaultCurrentDirectoryInExePath ──────────────────────────
    describe 'NoDefaultCurrentDirectoryInExePath' {
        # Claude Code sets it in the shells it runs commands in, and with it
        # set VsDevCmd.bat cannot run vswhere.exe from the directory it cds
        # into, so a test build started by the port fixer died in vcvarsall.

        beforeeach { reset_vsenv }
        aftereach  { $env:NoDefaultCurrentDirectoryInExePath = $null; reset_vsenv }

        it 'runs vcvarsall without it' {
            $env:NoDefaultCurrentDirectoryInExePath = '1'

            # What vcvarsall saw, handed back as a variable set-vsenv applies.
            invoke_vsenv x64 -extra_lines @('SEEN_NODEFAULT=[%NoDefaultCurrentDirectoryInExePath%]')

            $env:SEEN_NODEFAULT | should -be '[]'
        }

        it 'leaves it as it was once vcvarsall has run' {
            $env:NoDefaultCurrentDirectoryInExePath = '1'

            invoke_vsenv x64

            $env:NoDefaultCurrentDirectoryInExePath | should -be '1'
        }

        it 'does not set it where it was not set' {
            $env:NoDefaultCurrentDirectoryInExePath = $null

            invoke_vsenv x64

            $env:NoDefaultCurrentDirectoryInExePath | should -benullorempty
        }
    }

    # ── Verbose Output ──────────────────────────────────────────────
    describe 'Verbose Output' {

        it 'emits the vcvarsall command line via write-verbose' {
            set_mock_output -lines (new_vcvarsall_response -arch x64)
            $verbose = & $script:vbam {
                $VerbosePreference = 'Continue'; set-vsenv x64
            } 4>&1
            $verbose | ? { $_ -match '^set-vsenv:' } | should -not -benullorempty
        }

        it 'emits vcvarsall banner lines as verbose' {
            set_mock_output -lines (new_vcvarsall_response -arch x64)
            $verbose = & $script:vbam {
                $VerbosePreference = 'Continue'; set-vsenv x64
            } 4>&1
            $verbose | ? { $_ -match 'vcvarsall:' } | should -not -benullorempty
        }
    }

    # ── Toolkit Selection ───────────────────────────────────────────
    describe 'Toolkit Selection' {

        beforeall {
            $script:mock_msvc_base = join-path $script:temp_dir 'MockVS\VC\Tools\MSVC'
            ni -itemtype directory $script:mock_msvc_base -force | out-null
            '14.30.30705','14.40.33807','14.42.34433','14.50.35717' | %{
                ni -itemtype directory (join-path $script:mock_msvc_base $_) -force | out-null
            }

            $script:mock_vcvarsall_dir = join-path $script:temp_dir 'MockVS\VC\Auxiliary\Build'
            ni -itemtype directory $script:mock_vcvarsall_dir -force | out-null
            copy-item $script:mock_vcvarsall (join-path $script:mock_vcvarsall_dir 'vcvarsall.bat')

            & $script:vbam {
                $script:vcvarsall = resolve-path $args[0]
            } (join-path $script:mock_vcvarsall_dir 'vcvarsall.bat')
        }

        afterall {
            & $script:vbam {
                $script:vcvarsall = resolve-path $args[0]
            } $script:mock_vcvarsall
        }

        it 'selects latest version in range for v143 (14.3x-14.4x)' {
            $response = new_vcvarsall_response -arch x64 -tools_version '14.42.34433'
            $response += 'VCToolsVersion=14.42.34433'
            set_mock_output -lines $response

            set-vsenv x64 v143

            get_mock_args | should -match '14\.42\.34433'
        }

        it 'selects 14.50 for v145' {
            $response = new_vcvarsall_response -arch x64 -tools_version '14.50.35717'
            $response += 'VCToolsVersion=14.50.35717'
            set_mock_output -lines $response

            set-vsenv x64 v145

            get_mock_args | should -match '14\.50\.35717'
        }

        it 'passes exact version string without scanning' {
            $response = new_vcvarsall_response -arch x64 -tools_version '14.30.30705'
            $response += 'VCToolsVersion=14.30.30705'
            set_mock_output -lines $response

            set-vsenv x64 '14.30.30705'

            get_mock_args | should -match '14\.30\.30705'
        }

        it 'emits warning when toolkit produces no VCToolsVersion' {
            $response = @(
                '[vcvarsall.bat] Environment initialized'
                'Path=%Path%'
                'INCLUDE=C:\dummy\include'
            )
            set_mock_output -lines $response

            # clear VCToolsVersion so the warning triggers
            ri env:VCToolsVersion -ea ignore

            $output = set-vsenv x64 v143 3>&1
            $warnings = @($output | ?{ $_ -is [System.Management.Automation.WarningRecord] })

            $warnings | should -not -benullorempty
        }
    }

    # ── Build Env Lifecycle ─────────────────────────────────────────
    # enter-buildenv calls restore-env, which replaces the environment
    # wholesale while a vsenv_state from the previous build is still set.
    describe 'Build Env Lifecycle' {

        it 'does not accumulate entries across builds' {
            $marker = join-path $script:temp_dir 'pristine-marker'
            $env:Path = $marker + ';' + $env:Path
            save-env

            invoke_vsenv -arch x64
            $first = ($env:Path -split ';').count

            foreach ($build in 1..3) {
                restore-env
                save-env
                invoke_vsenv -arch x64

                ($env:Path -split ';').count | should -be $first
                ($env:Path -split ';') | should -contain $marker
            }
        }

        it 'keeps a restored environment clean of the previous build' {
            $marker = join-path $script:temp_dir 'pristine-marker-2'
            $env:Path = $marker + ';' + $env:Path
            save-env

            invoke_vsenv -arch arm64
            restore-env
            save-env
            invoke_vsenv -arch x64

            $entries = $env:Path -split ';'
            ($entries | ? { $_ -match 'HostX64\\arm64' }) | should -benullorempty
            $entries | should -contain $marker
        }
    }
}

# ── resolve-triplets argument parsing ───────────────────────────────────
#
# No Visual Studio needed: resolve-triplets only reads its arguments and
# $TRIPLETS, so this runs everywhere the module loads.

describe 'resolve-triplets' {

    it 'builds the host triplet before anything else' {
        # vcpkg installs a host dependency with the port's default features,
        # and install never compares the features of a package already there.
        # Whichever pass reaches the host copy first decides what it holds, so
        # its own pass has to be the first one.
        $out = @(resolve-triplets | %{ "$_" })

        $out[0] | should -be (get-hosttriplet)
    }

    it 'puts it first however the triplets were named' {
        $out = @(resolve-triplets --triplets "x64-windows-static,$(get-hosttriplet)" | %{ "$_" })

        $out[0] | should -be (get-hosttriplet)
    }

    describe 'toolkit selection' {

        it 'builds only the named toolkit with --toolkit' {
            $a = @('--triplets', 'x64-windows-static,x86-windows', '--toolkit', 'v143')
            $out = resolve-triplets @a
            @($out).count | should -be 2
            @($out | %{ $_.Toolkits }) | should -be @('v143', 'v143')
        }

        it 'accepts the --toolkit=<value> spelling too' {
            $a = @('--triplets', 'x64-windows-static', '--toolkit=v143')
            (resolve-triplets @a).Toolkits | should -be @('v143')
        }

        it 'keeps the default pair when no toolkit is asked for' {
            # An x86/x64 Windows triplet is built twice, once per toolset.
            $a = @('--triplets', 'x64-windows-static')
            (resolve-triplets @a).Toolkits | should -be @('', 'v143')
        }

        it 'gives other triplets a single default toolkit' {
            $a = @('--triplets', 'arm64-windows-static')
            (resolve-triplets @a).Toolkits | should -be @('')
        }

        # -skip off Windows: with no triplet named, resolve-triplets falls back to
        # the platform's default list, and only the Windows one has triplets a
        # toolkit applies to. On Linux and macOS these select nothing, so two
        # of them failed and the third passed for saying nothing.
        it 'takes --toolkit alone to mean the triplets that toolkit is for' -skip:(-not $IsWindows) {
            # Not "every default triplet, built with v143": the mingw and
            # arm64 ones have no v143 to select.
            $a = @('--toolkit', 'v143')
            @(resolve-triplets @a | %{ "$_" }) | should -be @(
                'x64-windows', 'x64-windows-static', 'x86-windows', 'x86-windows-static'
            )
        }

        it 'gives each of those only the named toolkit' -skip:(-not $IsWindows) {
            $a = @('--toolkit', 'v143')
            $out = resolve-triplets @a
            @($out | %{ $_.Toolkits }) | should -be @('v143', 'v143', 'v143', 'v143')
        }

        it 'leaves no mingw or arm64 triplet in a --toolkit-only selection' -skip:(-not $IsWindows) {
            $a = @('--toolkit', 'v143')
            @(resolve-triplets @a | %{ "$_" }) | should -not -contain 'x86-mingw-static'
            @(resolve-triplets @a | %{ "$_" }) | should -not -contain 'arm64-windows-static'
        }

        it 'allows an explicit --triplets that does support the toolkit' {
            $a = @('--triplets', 'x86-windows', '--toolkit', 'v143')
            @(resolve-triplets @a | %{ "$_" }) | should -be @('x86-windows')
        }

        it 'rejects a named triplet the toolkit does not apply to' {
            # The default list is filtered instead, but naming one outright
            # is a mistake: there is no v143 to build arm64 with.
            $a = @('--triplets', 'arm64-windows-static', '--toolkit', 'v143')
            { resolve-triplets @a } |
                should -throw -expectedmessage "*toolkit 'v143' does not apply to: arm64-windows-static*"
        }

        it 'names every unsupported triplet, not just the first' {
            $a = @('--triplets', 'arm64-windows-static,x86-mingw-static', '--toolkit', 'v143')
            { resolve-triplets @a } |
                should -throw -expectedmessage '*arm64-windows-static, x86-mingw-static*'
        }

        it 'rejects a mixed list containing an unsupported triplet' {
            $a = @('--triplets', 'x64-windows,arm64-windows', '--toolkit', 'v143')
            { resolve-triplets @a } | should -throw -expectedmessage '*does not apply to: arm64-windows*'
        }
    }

    describe 'triplet selection' {

        it 'splits a comma separated --triplets' {
            $a = @('--triplets', 'x64-windows-static,x86-windows')
            @(resolve-triplets @a | %{ "$_" }) | should -be @('x64-windows-static', 'x86-windows')
        }

        it 'takes --triplets as separate words' {
            $a = @('--triplets', 'x64-windows-static', 'x86-windows')
            @(resolve-triplets @a | %{ "$_" }) | should -be @('x64-windows-static', 'x86-windows')
        }

        it 'falls back to the platform list when none are named' {
            # get-triplets is that list. The module keeps it in a variable it
            # no longer hands out, so this is the only way to ask for it, and
            # resolve-triplets is what a caller wanting the run's own set
            # goes through.
            #
            # The same set, in the same order, except that the host triplet is
            # moved to the front -- see 'builds the host triplet before
            # anything else' above for why it has to be.
            $expected = get-triplets
            $host_t   = get-hosttriplet
            $expected = @($host_t) + @($expected | ?{ $_ -ne $host_t })

            @(resolve-triplets | %{ "$_" }) | should -be @($expected)
        }

        it 'falls back to it past a caller of its own holding a $triplets' {
            # Names are case insensitive and a module function reads an
            # unqualified one out of the scope of whichever of its own
            # functions called it, so a $triplets held there is what an
            # unqualified $TRIPLETS gives back, and a run of everything comes
            # out narrowed to whatever that caller was holding. The shadowing
            # has to happen inside the module: a caller outside it reads
            # nothing of the module's, so it cannot show this either way.
            $got = & $script:vbam {
                & { param([string[]]$triplets) @(resolve-triplets | %{ "$_" }) } @(get-hosttriplet)
            }

            @($got) | should -be @(resolve-triplets | %{ "$_" })
        }
    }

    describe 'unknown arguments' {

        # These used to be dropped in silence, so "--tolkit v143" left the
        # toolkit unset and the run built both toolsets -- twice the work
        # asked for, with nothing said about why.

        it 'rejects a misspelled option' {
            $a = @('--triplets', 'x64-windows-static', '--tolkit', 'v143')
            { resolve-triplets @a } | should -throw -expectedmessage "*unknown argument '--tolkit'*"
        }

        it 'rejects a bare argument that is not attached to --triplets' {
            { resolve-triplets 'x64-windows-static' } |
                should -throw -expectedmessage "*unknown argument 'x64-windows-static'*"
        }

        it 'names the expected options in the error' {
            { resolve-triplets '--nonsense' } | should -throw -expectedmessage '*--triplets, --toolkit, --android or --force*'
        }

        it 'accepts -f, which the callers read themselves and forward' {
            # vcpkg-daily.ps1 and build-nightly.ps1 both take -f/--force off
            # their own $args and then pass everything through to here.
            $a = @('-f', '--triplets', 'x64-windows-static')
            { resolve-triplets @a } | should -not -throw
        }

        it 'accepts --force as well' {
            $a = @('--force', '--triplets', 'x64-windows-static')
            (resolve-triplets @a).Toolkits | should -be @('', 'v143')
        }

        it 'does not treat --android as unknown' -skip:(-not $IsWindows) {
            # On Windows it is refused, but for being the wrong platform
            # rather than for being unrecognized.
            { resolve-triplets '--android' } | should -throw -expectedmessage '*only built on Linux and macOS*'
        }
    }
}

# ── $HOST_TRIPLETS ──────────────────────────────────────────────────
#
# The hosts an Android cross build can be hosted on, which is also what
# get-hostports below is asked about, one at a time.

describe 'get-buildhosts' {

    it 'is the plain OS triplets of this platform' {
        # No -static and no mingw: those are targets, not machines vcpkg
        # builds host tools for.
        $expected = (get-triplets) | ?{ $_ -notmatch '(-static|mingw)' }
        (get-buildhosts) | should -be @($expected)
    }

    it 'names every Windows architecture, not just this builder' -skip:(-not $IsWindows) {
        # The point of the list: an Android build hosted on an arm64 or x86
        # Windows machine wants host Qt packages too, and neither is the
        # architecture the nightly runs on.
        (get-buildhosts) | should -be @('x64-windows', 'x86-windows', 'arm64-windows')
    }

    it 'is drawn from the triplets this platform builds' {
        $platform_triplets = get-triplets
        (get-buildhosts) | %{ $_ | should -bein $platform_triplets }
    }
}

# ── get-hostdepports ────────────────────────────────────
#
# The build tooling a triplet gets a copy of: the host triplets and nothing
# else. vcpkg-daily.ps1 adds it to each triplet's own port list.

describe 'get-depports' {

    it 'gives an ordinary triplet the host list with libusb' {
        @(get-depports 'x64-windows-static' | ?{ $_ -like 'sdl3*' }) |
            should -be @('sdl3[vulkan,libusb]')
    }

    it 'drops libusb for the XP target' {
        # libusb imports CancelIoEx and the condition variable API statically,
        # all four Vista or later, and a static import of a function the system
        # has not got stops the binary loading rather than failing when called.
        # SDL3's libusb feature is the only thing that asks for it.
        @(get-depports 'x86-mingw-static' | ?{ $_ -like 'sdl3*' }) |
            should -be @('sdl3[vulkan]')
    }

    it 'leaves the 64 bit mingw triplet alone' {
        # Only the 32 bit mingw build targets XP.
        @(get-depports 'x64-mingw-static' | ?{ $_ -like 'sdl3*' }) |
            should -be @('sdl3[vulkan,libusb]')
    }

    it 'drops the skipped ports for the XP target' {
        # Qt 6 wants Windows 10 1809 or later, so a Qt package for the XP
        # triplet could not be used by anything that runs there; the emulator
        # builds neither Vulkan nor OpenAL Soft into it. See skip-ports.
        $xp = port_names (get-depports 'x86-mingw-static')

        foreach ($port in (get-skipports xp)) { $xp | should -not -contain $port }
    }

    it 'keeps the skipped ports everywhere else' {
        # The skipped ports this host's lists hold: vulkan is in the Windows
        # and Linux lists and not the macOS one, which has vulkan-headers and
        # moltenvk in its place.
        foreach ($port in (get-skipports xp | ?{ $_ -in (get-portnames) })) {
            port_names (get-depports 'x64-windows-static') | should -contain $port
            port_names (get-depports 'x64-mingw-static')   | should -contain $port
        }
    }

    # The triplets whose updater downloads through libcurl: XP's, Android's
    # and Linux's. The other Windows triplets and macOS use wxWebRequest or
    # the OS. Named outright rather than taken from get-triplets, which only
    # holds the running host's. In a beforeall, so the tests see them.
    beforeall {
        $script:curl_triplets   = @('x86-mingw-static', 'x64-linux', 'arm64-linux', 'arm64-android', 'x64-android')
        $script:nocurl_triplets = @('x64-mingw-static', 'x64-windows', 'x64-windows-static', 'x86-windows',
                                    'x86-windows-static', 'arm64-windows', 'arm64-windows-static',
                                    'x64-osx', 'arm64-osx')
    }

    it 'gives the curl triplets an OpenSSL-only curl' {
        # [core,openssl], not [openssl]: a feature is added to the port's
        # defaults rather than put in their place, and curl's default feature
        # is ssl, which resolves to sspi -- schannel -- on Windows. So
        # curl[openssl] built both backends in and left curl's own ordering to
        # pick between them. core turns the defaults off.
        #
        # OpenSSL suits the XP triplet in particular, whose schannel stops at
        # TLS 1.0 and SHA-1 chains: OpenSSL brings its own TLS, and wxSparkle
        # gives it the CA certificates it embeds.
        foreach ($t in $script:curl_triplets) {
            @(get-depports $t | ?{ $_ -like 'curl*' }) |
                should -be @('curl[core,openssl]')
        }
    }

    it 'gives the other Windows triplets and macOS no curl' {
        # wxSparkle downloads through wxWebRequest or WinHTTP/NSURLSession
        # there, and the emulator stops asking for curl. The orphan pass takes
        # it, and the openssl under it, out of the trees and off the server.
        foreach ($t in $script:nocurl_triplets) {
            port_names (get-depports $t) | should -not -contain 'curl'
        }
    }

    it 'gives every triplet an expat' {
        # expat parses the appcast, which every target's updater reads.
        # openssl comes in under curl[core,openssl] where there is a curl and
        # is packaged with everything else installed, so it needs no name of
        # its own.
        foreach ($t in @(get-triplets) + @(get-androidtriplets) + $script:nocurl_triplets) {
            port_names (get-depports $t) | should -contain 'expat'
        }
    }

    it 'drops nothing else from the XP list' {
        # The rewrite must touch the sdl3 entry and the skipped ports and no
        # others: everything else the XP build links is what every other
        # Windows triplet links.
        $xp   = @(get-depports 'x86-mingw-static')
        $full = @(get-depports 'x64-windows-static')

        # (and curl, which the XP triplet has and the others do not)
        $xp = @($xp | ?{ $_ -notlike 'curl*' })

        # Only the skipped ports this host's lists hold come off; see above.
        $skipped = @(get-skipports xp | ?{ $_ -in (get-portnames) })

        $xp.Count | should -be ($full.Count - $skipped.Count)

        @($xp | ?{ $_ -notlike 'sdl3*' }) |
            should -be @($full | ?{ $_ -notlike 'sdl3*' -and
                                    ($_ -replace '\[[^\]]+\]', '') -notin (get-skipports xp) })
    }

    it 'leaves icu out of every list' {
        # icu is not in $QT_FEATURES, so nothing pulls it in and nothing has to
        # name it. It was named once, with its tools, because qtbase took it as
        # a default feature and icu's data step runs an icupkg that the port
        # only builds when the tools feature is asked for -- and on the XP
        # target it could not be built at all, icu's configure stopping at
        # "Cross compiling but no --with-cross-build option specified".
        foreach ($t in @('x86-mingw-static', 'x64-mingw-static',
                         'x64-windows-static', 'arm64-android')) {
            @(get-depports $t | ?{ $_ -like 'icu*' }) | should -beNullOrEmpty
        }
    }

    it 'still gives an Android triplet the cross list' {
        @(get-depports 'arm64-android' | ?{ $_ -like 'sdl3*' }) |
            should -be @('sdl3[vulkan]')
    }

    it 'gives a desktop triplet the Qt ports' {
        # ENABLE_QT asks vcpkg for qtbase and qttools. They were built for
        # Android alone once, which left a desktop Qt build compiling Qt from
        # source for want of a package to restore.
        #
        # x86-mingw-static was in this list and is not any more: it is the XP
        # target, and Qt 6 starts at Windows 10 1809. See skip-ports in builder.yml.
        foreach ($t in @('x64-windows', 'x64-windows-static', 'x64-mingw-static')) {
            $ports = port_names (get-depports $t)

            $ports | should -contain 'qtbase'
            $ports | should -contain 'qttools'
        }
    }

    it 'names the Qt ports once on Android, before wxwidgets' {
        # Android takes them from the common list now rather than naming them
        # itself, and wx links Qt on that target, so they have to come first:
        # vcpkg-daily.ps1 upgrades each port as it installs it, and a
        # dependency upgraded afterwards drags its dependents along behind it.
        $ports = port_names (get-depports 'arm64-android')

        @($ports | ?{ $_ -eq 'qtbase'  }).Count | should -be 1
        @($ports | ?{ $_ -eq 'qttools' }).Count | should -be 1

        $ports.IndexOf('qtbase')  | should -belessthan $ports.IndexOf('wxwidgets')
        $ports.IndexOf('qttools') | should -belessthan $ports.IndexOf('wxwidgets')
    }
}

describe 'Qt feature sets' {
    it 'turns the port default feature set off' {
        # `core` is the token that does it. Without it every name below is an
        # addition to vcpkg's defaults rather than the whole of what gets
        # built, and the ports this list exists to exclude come back.
        (get-qtfeatures)        | should -contain 'core'
        (get-androidqtfeatures) | should -contain 'core'
    }

    it 'names what the Qt frontend links' {
        # src/qt/CMakeLists.txt asks find_package for Core, Gui, Widgets,
        # OpenGL, OpenGLWidgets, Network and PrintSupport. PrintSupport has no
        # feature of its own and arrives with widgets; OpenGLWidgets arrives
        # with opengl.
        foreach ($f in 'gui', 'widgets', 'opengl', 'network') {
            (get-qtfeatures) | should -contain $f
        }
    }

    it 'leaves out everything nothing links' {
        # Each of these was checked against the emulator's source before it
        # came out. sql-psql is the one that mattered: it brings in libpq,
        # which does not compile under the clang the mingw triplets use.
        foreach ($f in 'sql', 'sql-psql', 'sql-sqlite', 'icu', 'openssl',
                       'testlib', 'concurrent', 'dnslookup', 'sessionmanager',
                       'brotli', 'zstd') {
            (get-qtfeatures)        | should -not -contain $f
        }
        foreach ($f in 'sql', 'sql-psql', 'sql-sqlite', 'icu', 'openssl',
                       'concurrent', 'dnslookup', 'sessionmanager',
                       'brotli', 'zstd') {
            (get-androidqtfeatures) | should -not -contain $f
        }
    }

    it 'gives Android the Qt Test that wxQt links' {
        # wxQt's build/cmake/toolkit.cmake asks find_package for Qt6 Test, and
        # the wxwidgets port does not declare it, so it has to be named here.
        (get-androidqtfeatures) | should -contain 'testlib'
    }

    it 'gives Android GLES instead of the desktop extras' {
        # src/wx links Core, Gui, Widgets, PrintSupport and, under ENABLE_GLES,
        # OpenGLWidgets. It opens no socket, and windeployqt is a Windows tool
        # that belongs to the host copy of Qt, which is the one that runs.
        (get-androidqtfeatures) | should -contain 'egl'
        (get-androidqtfeatures) | should -contain 'gles2'

        (get-androidqtfeatures) | should -not -contain 'network'
        (get-androidqtfeatures) | should -not -contain 'windeployqt'
    }

    it 'asks the platform for what only the platform has' {
        # vcpkg rejects a feature whose platform expression excludes the
        # triplet, so these can only be named where they apply.
        if ($iswindows) {
            (get-qtfeatures) | should -contain 'windeployqt'
            (get-qtfeatures) | should -not -contain 'xcb'
        }
        elseif ($islinux) {
            # Without these Qt builds a copy that cannot open a window.
            foreach ($f in 'xcb', 'xcb-sm', 'xcb-xlib', 'fontconfig') {
                (get-qtfeatures) | should -contain $f
            }
            (get-qtfeatures) | should -not -contain 'windeployqt'
        }
    }

    it 'keeps the host desktop features out of the Android list' {
        # Why $ANDROID_QT_FEATURES is built from $COMMON_QT_FEATURES and not
        # from $QT_FEATURES: the latter carries whatever the running host added
        # for its own desktop by then. Built from the wrong one, an Android Qt
        # was asked for xcb, xcb-sm, xcb-xlib, xrender, fontconfig and dbus on
        # a Linux builder -- an X11 Qt for a device with no X server.
        foreach ($f in 'windeployqt', 'xcb', 'xcb-sm', 'xcb-xlib', 'xrender',
                       'fontconfig', 'dbus') {
            (get-androidqtfeatures) | should -not -contain $f
        }
    }

    it 'names no feature twice' {
        # The same mistake put egl in the Android list twice, once from the
        # Linux desktop additions and once as Android's own.
        foreach ($set in (get-qtfeatures), (get-commonqtfeatures), (get-androidqtfeatures)) {
            @($set).Count | should -be @($set | select -unique).Count
        }
    }

    it 'adds nothing to Android beyond GLES and what wxQt needs' {
        # Everything Android asks for is either the common set, the two
        # features that make it draw through GLES, or testlib for wxQt.
        foreach ($f in (get-androidqtfeatures)) {
            if ($f -in 'egl', 'gles2', 'testlib') { continue }

            (get-commonqtfeatures) | should -contain $f
        }
    }

    it 'gives every triplet the same trimmed spec' {
        # No triplet is exempt. The packages published for a desktop host
        # carry what the emulator links, the same as the cross targets do,
        # and the host copy gets that set by being built before the passes
        # that would otherwise pull it in with the port's defaults.
        foreach ($t in (get-triplets)) {
            $qt = @(get-depports $t | ?{ $_ -like 'qtbase*' })

            # x86-mingw-static is the XP target and gets no Qt at all.
            if (-not $qt) { continue }

            $qt | should -be @("qtbase[$($(get-qtfeatures) -join ',')]")
        }
    }

    it 'reaches the port lists as one spec per triplet' {
        $desktop = @(get-depports 'x64-mingw-static' | ?{ $_ -like 'qtbase*' })
        $android = @(get-depports 'arm64-android'    | ?{ $_ -like 'qtbase*' })

        $desktop | should -be @("qtbase[$($(get-qtfeatures) -join ',')]")
        $android | should -be @("qtbase[$($(get-androidqtfeatures) -join ',')]")
    }
}

describe 'get-hostdepports' {

    it 'gives the host tooling to a triplet that can host a build' {
        foreach ($t in (get-buildhosts)) {
            @(get-hostdepports $t) | should -be @(get-hosttools)
        }
    }

    it 'answers past a caller of its own holding a $host_triplets' {
        # The same shadowing as the platform list, one list along: a function
        # in the module holding an empty $host_triplets would make every
        # triplet a cross target, and leave the builder without the tooling it
        # builds with.
        $got = & $script:vbam {
            & { param([string[]]$host_triplets) @(get-hostdepports (get-hosttriplet)) } @()
        }

        @($got) | should -be @(get-hosttools)
    }

    it 'names glslang with its tools feature' {
        # The executables are the point; the libraries arrive transitively
        # under the ports that link them.
        (get-hosttools) | should -contain 'glslang[tools]'
    }

    it 'gives a cross target none of it' {
        # A shader compiler built for the target is one the builder cannot
        # run. -static, mingw and android are targets, not machines.
        foreach ($t in @('x64-windows-static', 'x86-mingw-static', 'arm64-android')) {
            @(get-hostdepports $t) | should -be @()
        }
    }

    it 'gives nothing for no triplet at all' {
        @(get-hostdepports) | should -be @()
    }

    it 'is included in the names --packages accepts' {
        # vcpkg-daily.ps1 validates --packages/--skip-packages against this,
        # and these ports are part of what a host triplet builds.
        foreach ($n in @(get-hosttoolnames)) { $n | should -bein (get-allportnames) }
    }

    it 'is not in the list every triplet links' {
        # Kept out of get-depports: that list is what a build links, which every
        # triplet needs its own copy of.
        foreach ($n in @(get-hosttoolnames)) {
            $n | should -not -bein (get-portnames)
            $n | should -not -bein (get-androidportnames)
        }
    }
}

# ── get-hostports plan parsing ─────────────────────────────────────
#
# The install plans are fed in rather than run: what is under test is the
# reading of them, and a real plan needs a vcpkg, a ports tree and an
# overlay.

describe 'get-hostports' {

    # $LASTEXITCODE is how the real plan source reports failure, so a stand-in
    # has to set it too -- otherwise whatever ran last in the session decides
    # whether the plan counts as one.
    function script:plan_source([hashtable]$plans, [hashtable]$codes = @{}) {
        {
            param($t)

            $global:LASTEXITCODE = $(if ($codes.contains($t)) { $codes[$t] } else { 0 })

            if ($plans.contains($t)) { $plans[$t] } else { $plans['*'] }
        }.GetNewClosure()
    }

    it 'takes the host packages and leaves the target ones' {
        $plan = @(
            'Computing installation plan...'
            'The following packages will be built and installed:'
            '  * zlib:x64-windows@1.3.2#2'
            '  * qtbase[core,gui]:arm64-android@6.11.2#2'
            '    qttools:arm64-android@6.11.2#2'
            'Additional packages (*) will be modified to complete this operation.'
        )
        get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $plan }) |
            should -be @('zlib')
    }

    it 'does not take a triplet whose name merely starts with the host one' {
        # x64-windows-static is a different triplet, and its packages are not
        # the host's.
        $plan = @('  * openssl:x64-windows-static@3.6.4', '  * zlib:x64-windows@1.3.2#2')
        get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $plan }) |
            should -be @('zlib')
    }

    it 'keeps the features the plan asks for' {
        $plan = @('  * icu[core,tools]:x64-windows@78.3#2')
        get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $plan }) |
            should -be @('icu[tools]')
    }

    it 'drops core and platform-default-features' {
        # Both mean "about the defaults", and a spec installed on its own here
        # wants the port's defaults plus the extras, never fewer: another list
        # may already have asked for this port with features of its own.
        $plan = @('  * pcre2[core,jit,platform-default-features]:x64-windows@10.47#1')
        get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $plan }) |
            should -be @('pcre2[jit]')
    }

    it 'reads an overlay port, which the plan follows with its directory' {
        $plan = @('  * qtbase[core,dbus]:x64-windows@6.11.2#2 -- C:\src\vcpkg-overlay\qtbase')
        get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $plan }) |
            should -be @('qtbase[dbus]')
    }

    it 'reads the already installed section too' {
        # An installed host package is still wanted by name: that is what
        # keeps it upgraded and packaged with the rest.
        $plan = @('The following packages are already installed:', '    expat:x64-windows@2.8.3')
        get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $plan }) |
            should -be @('expat')
    }

    it 'plans every triplet it is given' {
        # One plan per triplet, each with its own port list: that is what makes
        # the Android host set the union over all five.
        $asked = [collections.generic.list[string]]::new()
        $src   = { param($t) $global:LASTEXITCODE = 0; $asked.add($t); @() }.GetNewClosure()
        get-hostports (get-androidtriplets) 'x64-windows' $src | out-null
        $asked | should -be (get-androidtriplets)
    }

    it 'unions the features every triplet asked for' {
        $plans = @{
            'arm64-android' = @('  * qtbase[core,gui]:x64-windows@6.11.2')
            '*'             = @('  * qtbase[core,widgets]:x64-windows@6.11.2')
        }
        get-hostports (get-androidtriplets) 'x64-windows' (plan_source $plans) |
            should -be @('qtbase[gui,widgets]')
    }

    it 'lists a package once however many triplets named it' {
        $plan = @('  * zlib:x64-windows@1.3.2#2')
        @(get-hostports (get-androidtriplets) 'x64-windows' (plan_source @{ '*' = $plan })).count |
            should -be 1
    }

    it 'skips a triplet vcpkg could not plan, and keeps the rest' {
        # riscv64-android has no triplet outside the overlay, so one that
        # cannot be planned is a warning, not the end of the nightly.
        $plans = @{
            'riscv64-android' = @('error: could not find triplet riscv64-android')
            '*'               = @('  * zlib:x64-windows@1.3.2#2')
        }
        $src = plan_source $plans @{ 'riscv64-android' = 1 }
        get-hostports (get-androidtriplets) 'x64-windows' $src 3>$null | should -be @('zlib')
    }

    it 'says which triplet it could not plan' {
        $plans = @{ 'riscv64-android' = @('error: no such triplet'); '*' = @() }
        $src   = plan_source $plans @{ 'riscv64-android' = 1 }
        $warnings = @(get-hostports (get-androidtriplets) 'x64-windows' $src 3>&1 |
            ?{ $_ -is [management.automation.warningrecord] })
        "$warnings" | should -belike '*riscv64-android*x64-windows*no such triplet*'
    }

    it 'calls the plan source again rather than caching a supplied one' {
        # The real source is read once per triplet and kept -- the same plan
        # answers -Tools -- but a plan handed in here is never cached, or one
        # test would be answering the next one's question.
        $calls = 0
        $src   = { param($t) $global:LASTEXITCODE = 0; $script:calls++; @('  * zlib:x64-windows@1.3.2') }
        get-hostports 'arm64-android' 'x64-windows' $src | out-null
        get-hostports 'arm64-android' 'x64-windows' $src | out-null
        $script:calls | should -be 2
    }

    describe '-Tools' {

        # What a plan puts on the host and nowhere else is there to build with:
        # the script ports, pkgconf, ffmpeg-bin2c. Those must stay out of a
        # vcpkg upgrade, which would rebuild every installed package that
        # depends on them -- which is all of them.
        # In a beforeall, not beside the describe: a variable assigned in a
        # block body is set during discovery, and the it blocks run later
        # without it.
        beforeall {
            $host_plan = @(
                'The following packages will be built and installed:'
                '  * qtbase[core,gui]:arm64-android@6.11.2'
                '  * qtbase[core,gui]:x64-windows@6.11.2'
                '  * dbus:x64-windows@1.16.2#5'
                '  * vcpkg-cmake:x64-windows@2025-08-07'
                '  * zlib:arm64-android@1.3.2#2'
            )
        }

        it 'leaves the tooling in the full answer' {
            get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $host_plan }) |
                should -be @('qtbase[gui]', 'dbus', 'vcpkg-cmake')
        }

        it 'narrows to what the plan puts on the host alone' {
            get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $host_plan }) -Tools |
                should -be @('dbus', 'vcpkg-cmake')
        }

        it 'does not call a port a tool for being on the host under another name' {
            # qtbase is built for the host and for the target, so it is a
            # library the cross build needs a host copy of, not tooling.
            get-hostports 'arm64-android' 'x64-windows' (plan_source @{ '*' = $host_plan }) -Tools |
                should -not -contain 'qtbase[gui]'
        }

        it 'calls everything tooling when nothing is built for the target' {
            # Which is a cross-compiled Windows target: its host side is the
            # build tools and nothing else.
            $native = @('  * pkgconf:arm64-windows@3.0.3', '  * vcpkg-make:arm64-windows@2026-07-09')
            get-hostports 'arm64-windows-static' 'arm64-windows' (plan_source @{ '*' = $native }) -Tools |
                should -be @('pkgconf', 'vcpkg-make')
        }
    }

    it 'returns nothing when no plan mentions the host triplet' {
        # Which is how a triplet that needs nothing on the host -- a native
        # build -- comes out.
        @(get-hostports 'x64-windows' 'x64-windows' (plan_source @{ '*' = @('  * zlib:x64-windows-static@1.3.2') })) |
            should -be @()
    }
}

describe 'get-packagestamps' {

    beforeeach {
        $script:tree = join-path $script:temp_dir "stamps-$([guid]::NewGuid())"
        $script:info = join-path $script:tree 'installed/vcpkg/info'
        ni -itemtype directory $script:info -force | out-null
    }

    afterEach {
        ri -r -fo $script:tree -ea ignore
    }

    # The name vcpkg gives the file, and the only thing the stamp is read off.
    function script:touch_list([string]$name, [datetime]$when = (get-date)) {
        $path = join-path $script:info $name
        set-content -literalpath $path -value 'x'
        (gi -literalpath $path).LastWriteTimeUtc = $when.ToUniversalTime()
    }

    it 'keys a package by port and triplet, leaving the version out' {
        # The version is in the file name and deliberately not in the key: a
        # port rebuilt at a new version is the same package to everything
        # downstream, which wants to know that it moved, not what it moved to.
        touch_list 'zlib_1.3.2_x64-windows.list'

        @((get-packagestamps $script:tree).keys) | should -be @('zlib:x64-windows')
    }

    it 'reads a version carrying an underscore of its own' {
        # Port names and triplets have none, so the ends are what identify the
        # package and the middle is whatever the version happens to be.
        touch_list 'foo_1_2_3_x86-mingw-static.list'

        @((get-packagestamps $script:tree).keys) | should -be @('foo:x86-mingw-static')
    }

    it 'moves the stamp when a package is rebuilt at the same version' {
        # Which is the case a version comparison cannot see: a port-version
        # bump, or a dependency whose ABI moved, rebuilds a port at the same
        # version and so under the same file name.
        touch_list 'zlib_1.3.2_x64-windows.list' ([datetime]'2026-09-19T21:00:00Z')
        $before = (get-packagestamps $script:tree)['zlib:x64-windows']

        touch_list 'zlib_1.3.2_x64-windows.list' ([datetime]'2026-09-20T21:00:00Z')
        $after = (get-packagestamps $script:tree)['zlib:x64-windows']

        $after | should -not -be $before
    }

    it 'ignores anything that is not a .list' {
        touch_list 'zlib_1.3.2_x64-windows.list'
        set-content -literalpath (join-path $script:info 'zlib_1.3.2_x64-windows.list.aux') -value 'x'

        @((get-packagestamps $script:tree).keys) | should -be @('zlib:x64-windows')
    }

    it 'returns nothing for a tree with no installed directory' {
        @((get-packagestamps (join-path $script:temp_dir 'no-such-tree')).keys) | should -be @()
    }
}

describe 'convertfrom-sftplisting' {

    it 'reads the name and time of each package' {
        $l = convertfrom-sftplisting @(
            '-rw-rw-r--    1 1001     1001     12345678 Sep 21 14:25 ffmpeg_9.0.2_x64-windows.zip'
        ) ([datetime]'2026-09-28T10:00:00')

        $l['ffmpeg'] | should -be ([datetime]'2026-09-21T14:25:00')
    }

    it 'reads the shape the nightly server actually sends' {
        # It masks the permission bits and does not report a link count, so
        # the mode is taken as ten characters of anything and only its first
        # one, the directory flag, is read. Synthetic listings with tidy
        # "-rw-rw-r--" modes and numeric link counts all parsed happily while
        # every real line was dropped.
        $l = convertfrom-sftplisting @(
            'Changing to: /nightly.visualboyadvance-m.org/vcpkg/x64-windows'
            'sftp> ls -l'
            '-rw-******    ? 1016     1016      2610458 Sep 21 23:34 brotli_1.2.0_x64-windows.zip'
            '-rw-******    ? 1016     1016        11393 Mar 20  2026 dirent_1.26_x64-windows.zip'
            'drwx------    ? 1016     1016         4096 Sep 21 23:34 v143'
        ) ([datetime]'2026-09-28T10:00:00')

        @($l.keys | sort-object) | should -be @('brotli', 'dirent')
        $l['brotli'] | should -be ([datetime]'2026-09-21T23:34:00')
    }

    it 'skips the banner, directories and anything not a package' {
        # sftp greets on stderr and echoes the prompt, and a toolkit
        # subdirectory sits in the same listing as the packages.
        $l = convertfrom-sftplisting @(
            'Connected to nightly.visualboyadvance-m.org.'
            'sftp> ls -l'
            'drwxrwxr-x    2 1001     1001         4096 Sep 21 14:25 v143'
            '-rw-rw-r--    1 1001     1001         4096 Sep 21 14:25 notapackage.txt'
            '-rw-rw-r--    1 1001     1001     12345678 Sep 21 14:25 lua_5.4.8_x64-windows.zip'
        ) ([datetime]'2026-09-28T10:00:00')

        @($l.keys) | should -be @('lua')
    }

    it 'takes the year from a listing old enough to carry one' {
        $l = convertfrom-sftplisting @(
            '-rw-rw-r--    1 1001     1001       345678 Dec 30  2025 zlib_1.3.2_x64-windows.zip'
        ) ([datetime]'2026-09-28T10:00:00')

        $l['zlib'] | should -be ([datetime]'2025-12-30T00:00:00')
    }

    it 'puts a recent month that has not happened yet in the previous year' {
        # No year in the listing under six months old, so December read in
        # September is last December, not one three months away.
        $l = convertfrom-sftplisting @(
            '-rw-rw-r--    1 1001     1001       345678 Dec 30 11:00 zlib_1.3.2_x64-windows.zip'
        ) ([datetime]'2026-09-28T10:00:00')

        $l['zlib'].Year | should -be 2025
    }

    it 'leaves out an entry whose date it cannot read' {
        # A month name from some other locale, say. Left out here reads
        # downstream as "no idea when", which republishes -- the safe way.
        $l = convertfrom-sftplisting @(
            '-rw-rw-r--    1 1001     1001       345678 Mmm 30 11:00 zlib_1.3.2_x64-windows.zip'
        ) ([datetime]'2026-09-28T10:00:00')

        @($l.keys) | should -be @()
    }
}

describe 'test-publishneeded' {

    it 'leaves a package the server has a later copy of' {
        test-publishneeded @{ 'ffmpeg' = [datetime]'2026-09-21T14:25:00' } 'ffmpeg' ([datetime]'2026-09-20T09:00:00') |
            should -be $false
    }

    it 'publishes one built since the copy up there was put' {
        test-publishneeded @{ 'ffmpeg' = [datetime]'2026-09-21T14:25:00' } 'ffmpeg' ([datetime]'2026-09-28T09:00:00') |
            should -be $true
    }

    it 'publishes one the server does not have at all' {
        # The self-healing case: an upload that failed, or a run that died
        # before it got there.
        test-publishneeded @{ 'ffmpeg' = [datetime]'2026-09-21T14:25:00' } 'lua' ([datetime]'2026-09-20T09:00:00') |
            should -be $true
    }

    it 'publishes everything when the listing is empty' {
        # An empty, missing or unreadable directory all arrive as no listing.
        test-publishneeded @{} 'ffmpeg' ([datetime]'2026-09-20T09:00:00') |
            should -be $true
    }

    it 'does not republish over the minute sftp rounds away' {
        # The listing carries no seconds, so a copy put in the same minute as
        # the build reads as older than it.
        test-publishneeded @{ 'lua' = [datetime]'2026-09-28T09:30:00' } 'lua' `
            ([datetime]'2026-09-28T09:30:40') | should -be $false
    }
}

describe 'save-buildlogs' {

    it 'survives the empty $ROOT the builder actually has' {
        # $ROOT is "" on win_builder, where the logs live at /logs, and the
        # first version of this reached for join-path, which refuses an empty
        # component. That killed the 09-28 nightly at the first build it went
        # to report -- on the failure path, where turning one problem into two
        # is worst. The earlier test overrode $ROOT with a temp directory and
        # so never saw it.
        $vbam = get-module vbam-builder
        $saved = & $vbam { $script:ROOT }

        # A buildtree of its own, under a port name nothing can collide with.
        $port = 'zz-archive-regression-test'
        $fake = join-path $script:temp_dir "vcpkgroot-$([guid]::NewGuid())"
        $bt   = join-path $fake "buildtrees/$port"
        ni -itemtype directory $bt -force | out-null
        'log' | set-content (join-path $bt 'install-x64-windows-dbg-out.log')

        $saved_vcpkg = $env:VCPKG_ROOT
        $env:VCPKG_ROOT = $fake

        try {
            & $vbam { $script:ROOT = '' }

            { save-buildlogs $port 'x64-windows' } | should -not -throw
        }
        finally {
            & $vbam { $script:ROOT = $args[0] } $saved
            $env:VCPKG_ROOT = $saved_vcpkg
            ri -r -fo $fake -ea ignore
            ri -r -fo "/logs/build-failures/$(get-date -format 'yyyy-MM-dd')/$port-x64-windows" -ea ignore
        }
    }

    it 'does not throw for a port with no buildtree' {
        $saved_vcpkg = $env:VCPKG_ROOT
        $env:VCPKG_ROOT = $script:temp_dir

        try   { { save-buildlogs 'nosuchport' 'x64-windows' } | should -not -throw }
        finally { $env:VCPKG_ROOT = $saved_vcpkg }
    }
}

describe 'test-wholerun' {

    it 'calls a default run whole' {
        test-wholerun @(get-triplets) | should -be $true
    }

    it 'does not call a run narrowed to one triplet whole' {
        # `--triplets x86-mingw-static --packages sdl3` refreshed a stale host
        # tool, which removed 39 packages across eight triplets, and then
        # rebuilt one. A refresh only puts things back when the run builds them.
        test-wholerun @('x86-mingw-static') | should -be $false
    }

    it 'does not call a run narrowed to one package whole' {
        test-wholerun @(get-triplets) @('sdl3') | should -be $false
    }

    it 'does not call a run with --skip-packages whole' {
        test-wholerun @(get-triplets) @() @('ffmpeg') | should -be $false
    }

    it 'ignores the order the triplets come in' {
        test-wholerun @((get-triplets) | sort-object) | should -be $true
    }

    it 'calls an --android run whole' {
        # The platform's list plus the Android targets is more than the list,
        # not less, so it puts back everything a refresh displaces. On Linux
        # it is the only run that can: $TRIPLETS is one triplet there, a plain
        # run has no cross triplet for update-hosttools to look at, and when
        # this answered $false the two conditions a refresh needs could never
        # both hold.
        test-wholerun @(@(get-triplets) + @(get-androidtriplets)) | should -be $true
    }

    it 'ignores the order an --android run names them in' {
        test-wholerun @(@(@(get-triplets) + @(get-androidtriplets)) | sort-object) |
            should -be $true
    }

    it 'does not call the Android triplets on their own whole' {
        # --triplets with the Android list names a cross set that leaves the
        # platform's own triplets out, and a refresh displaces those too.
        test-wholerun @(get-androidtriplets) | should -be $false
    }

    it 'does not call an --android run narrowed by a triplet whole' {
        test-wholerun @(@((get-triplets) | select-object -skip 1) + @(get-androidtriplets)) |
            should -be $false
    }

    it 'does not call an --android run narrowed by a package whole' {
        test-wholerun @(@(get-triplets) + @(get-androidtriplets)) @('sdl3') | should -be $false
    }

    it 'does not call a subset whole even when it is all but one' {
        test-wholerun @((get-triplets) | select-object -skip 1) | should -be $false
    }

    it 'is not fooled by a parameter that shadows the platform list' {
        # PowerShell variable names are case insensitive, so a parameter named
        # $triplets is the same variable as $TRIPLETS, and a module function
        # reads an unqualified name out of the scope of whichever of its own
        # functions called it. Read that way, this one would get the argument
        # back, every subset would compare equal to itself, and a run of one
        # triplet would come out whole -- which is the answer that lets a
        # refresh take 39 packages out of a run building one.
        #
        # Hence a caller inside the module: one outside reads none of the
        # module's variables, so it cannot shadow them and cannot show this.
        # The name is the point of this test and the only one left in the
        # tree, the module's own parameters being $run_triplets and
        # $for_triplets so that no function of its own can do it.
        $got = & $script:vbam {
            & { param([string[]]$triplets) test-wholerun $triplets } @('x86-mingw-static')
        }

        $got | should -be $false
    }
}

describe 'get-vcpkgtrees' {

    it 'names the default checkout first' {
        # Both scripts take these in the order they come back, so the order is
        # the whole reason two runs asking for the set cannot deadlock.
        @(get-vcpkgtrees)[0] | should -be (join-path (get-reposroot) vcpkg)
    }

    it 'names one tree per toolkit beside it' {
        $paths = @(get-vcpkgtrees)
        $root  = join-path (get-reposroot) vcpkg

        $paths.count | should -be (1 + @((get-toolkits) | ?{ $_ }).count)

        foreach ($tk in @((get-toolkits) | ?{ $_ })) {
            $paths | should -contain "$root-$tk"
        }
    }

    it 'gives every tree a lock of its own' {
        # One lock standing in for two trees would be a lock that serialises
        # builds it has no business serialising, and worse, a tree left open.
        $locks = @(get-vcpkgtrees | %{ get-gitlockpath $_ 'inuse' })

        @($locks | select-object -unique).count | should -be $locks.count
    }

    it 'is the list resolve-triplets builds its toolkits from' -skip:(-not $IsWindows) {
        # The two read the same $TOOLKITS so they cannot drift: a toolkit that
        # gets a tree but no triplets, or triplets but no lock, is the bug this
        # is here to catch.
        $tks = @((resolve-triplets --triplets x64-windows-static).Toolkits | ?{ $_ })

        $tks | should -be @((get-toolkits) | ?{ $_ })
    }
}

describe 'get-gitlockpath' {

    beforeall {
        $script:saved_temp = $env:TEMP
        $script:saved_tmp  = $env:TMP
    }

    aftereach {
        $env:TEMP = $script:saved_temp
        $env:TMP  = $script:saved_tmp
    }

    it 'does not move with set-buildtemp' {
        # update-repos never calls set-buildtemp and the daily and the nightly
        # do. A lock that followed TEMP put the two sides in different
        # directories, and the hourly pull ran straight through every build
        # from 2026-12-01 to 2026-12-23.
        $before = get-gitlockpath $script:temp_dir 'inuse'

        $env:TEMP = $env:TMP = join-path $script:temp_dir 'buildtemp'

        get-gitlockpath $script:temp_dir 'inuse' | should -be $before
    }
}

describe 'clear-vcpkgscratch' {

    it 'empties the build directories and packages and keeps the logs' {
        $root = join-path $script:temp_dir "scratch-$([guid]::NewGuid())"

        foreach ($dir in 'buildtrees/qtbase/x64-windows-rel/sub', 'buildtrees/qtbase/src/a.clean',
                         'packages/qtbase_x64-windows/lib', 'installed/x64-windows/lib') {
            ni -it dir (join-path $root $dir) -force | out-null
        }

        foreach ($file in 'buildtrees/qtbase/x64-windows-rel/sub/x.obj', 'buildtrees/qtbase/install-x64-windows-rel-out.log',
                          'packages/qtbase_x64-windows/lib/q.lib', 'installed/x64-windows/lib/q.lib') {
            set-content (join-path $root $file) 'x'
        }

        clear-vcpkgscratch $root | out-null

        test-path (join-path $root 'buildtrees/qtbase/x64-windows-rel')                | should -befalse
        test-path (join-path $root 'buildtrees/qtbase/src')                            | should -befalse
        test-path (join-path $root 'packages/qtbase_x64-windows')                      | should -befalse
        test-path (join-path $root 'buildtrees/qtbase/install-x64-windows-rel-out.log') | should -betrue
        test-path (join-path $root 'installed/x64-windows/lib/q.lib')                  | should -betrue

        ri -r -fo $root -ea ignore
    }
}

describe 'lock-git kinds' {

    beforeeach {
        $script:lock_tree = join-path $script:temp_dir "locktree-$([guid]::NewGuid())"
        ni -itemtype directory $script:lock_tree -force | out-null
    }

    afterEach {
        ri -r -fo $script:lock_tree -ea ignore
    }

    it 'refuses a second holder of the same kind' {
        # The file is opened with no sharing, so this holds within one process
        # as well as across two, which is what makes it testable here.
        $first = lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse'
        $first | should -not -be $null

        lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse' | should -be $null

        unlock-git $first
    }

    it 'lets the two kinds be held at once' {
        # The point of having two. A run holds "inuse" for hours, and its own
        # update-vcpkg takes "git" for each pull it makes inside that; one lock
        # for both would have the run waiting on itself.
        $inuse = lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse'
        $git   = lock-git $script:lock_tree -timeout_seconds 0 -kind 'git'

        $inuse | should -not -be $null
        $git   | should -not -be $null

        unlock-git $git
        unlock-git $inuse
    }

    it 'gives the lock up again when released' {
        $first = lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse'
        unlock-git $first

        $again = lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse'
        $again | should -not -be $null

        unlock-git $again
    }

    it 'returns at once rather than waiting when asked not to' {
        # update-repos is hourly and a nightly runs for hours: waiting would
        # stall the task behind it for the rest of the night.
        $held = lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse'

        $sw = [diagnostics.stopwatch]::StartNew()
        lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse' | out-null
        $sw.Stop()

        $sw.Elapsed.TotalSeconds | should -belessthan 2

        unlock-git $held
    }

    it 'knows when this process is the holder' {
        # update-vcpkg asks this before probing, so a run holding the in-use
        # lock for the length of its build does not queue behind itself.
        test-gitlock $script:lock_tree 'inuse' | should -be $false

        $mine = lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse'

        test-gitlock $script:lock_tree 'inuse' | should -be $true

        unlock-git $mine

        test-gitlock $script:lock_tree 'inuse' | should -be $false
    }

    it 'answers separately for the two kinds' {
        $git = lock-git $script:lock_tree -timeout_seconds 0 -kind 'git'

        test-gitlock $script:lock_tree 'git'   | should -be $true
        test-gitlock $script:lock_tree 'inuse' | should -be $false

        unlock-git $git
    }

    it 'derives the same path that acquiring uses' {
        # Two spellings of one checkout are one lock, and the file the helper
        # names is the file acquiring creates -- if those drifted apart,
        # test-gitlock would answer about a lock nobody takes.
        $a = get-gitlockpath $script:lock_tree 'inuse'
        $b = get-gitlockpath ($script:lock_tree + '') 'inuse'

        $a | should -be $b

        $mine = lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse'

        (test-path $a) | should -be $true

        unlock-git $mine
    }

    it 'locks each checkout on its own' {
        $other = join-path $script:temp_dir "locktree-other-$([guid]::NewGuid())"
        ni -itemtype directory $other -force | out-null

        $a = lock-git $script:lock_tree -timeout_seconds 0 -kind 'inuse'
        $b = lock-git $other            -timeout_seconds 0 -kind 'inuse'

        $b | should -not -be $null

        unlock-git $a
        unlock-git $b
        ri -r -fo $other -ea ignore
    }
}

describe 'get-freespace' {

    it 'answers with a positive number for a path that exists' {
        $free = get-freespace (get-reposroot)

        $free | should -not -be $null
        $free | should -begreaterthan 0
    }

    it 'answers $null rather than throwing for a volume there is none of' -skip:(-not $IsWindows) {
        # The callers log what this returns and carry on either way. A run must
        # not die reporting its disk, which is the one thing it is doing when
        # the disk is the problem.
        get-freespace 'Q:\no\such\volume' | should -be $null
    }
}

describe 'show-freespace' {

    it 'records the number and the volume it is for' {
        $out = @(show-freespace (get-reposroot) 3>$null)

        ($out -join "`n") | should -match 'INFO: [0-9.]+ GB free on '
    }

    it 'says nothing at all when there is no number to be had' -skip:(-not $IsWindows) {
        @(show-freespace 'Q:\no\such\volume' 3>$null) | should -benullorempty
    }
}


# ── get-plannedfeatures ────────────────────────────────────────────────
#
# What a port list names and what vcpkg installs for it are different sets,
# and this is the one that answers "has something widened this package".
# Plans are fed in here for the reason they are fed into get-hostports: what
# is under test is the reading of one.

describe 'get-plannedfeatures' {

    function script:feature_plan([string[]]$plan, [int]$code = 0) {
        {
            param($t)

            $global:LASTEXITCODE = $code
            $plan
        }.GetNewClosure()
    }

    it 'reads the feature set the plan worked out' {
        # qtbase[async-io] asks for qtbase[future], and on android the port
        # asks for qtbase[concurrent,thread] of itself. None of that is in the
        # list the build hands vcpkg, and all of it ends up installed.
        $plan = @('  * qtbase[async-io,concurrent,core,future,thread]:arm64-android@6.11.3#1')

        (get-plannedfeatures 'arm64-android' 'x64-windows' (feature_plan $plan))['qtbase'] |
            should -be @('async-io', 'concurrent', 'core', 'future', 'thread')
    }

    it 'gives a port the plan names without features its core alone' {
        $plan = @('    zlib:arm64-android@1.3.2')

        (get-plannedfeatures 'arm64-android' 'x64-windows' (feature_plan $plan))['zlib'] |
            should -be @('core')
    }

    it 'answers for the triplet asked about and no other' {
        # A plan covers the host triplet as well, and a host package is not
        # what an installed set for this triplet is measured against.
        $plan = @('  * icu[core,tools]:x64-windows@78.3#2',
                  '  * zlib:arm64-android@1.3.2')
        $got  = get-plannedfeatures 'arm64-android' 'x64-windows' (feature_plan $plan)

        @($got.keys) | should -be @('zlib')
    }

    it 'reads an overlay port, which carries its directory after the version' {
        $plan = @('  * qtbase[core,gui]:arm64-android@6.11.3 -- /home/u/vcpkg-overlay/qtbase')

        (get-plannedfeatures 'arm64-android' 'x64-windows' (feature_plan $plan))['qtbase'] |
            should -be @('core', 'gui')
    }

    it 'keeps platform-default-features, which says the defaults are still on' {
        # The set installed for such a port is not the set the plan lists, so
        # the caller has to be able to tell and leave it alone.
        $plan = @('  * sdl3[core,platform-default-features,vulkan]:arm64-android@3.2.4')

        (get-plannedfeatures 'arm64-android' 'x64-windows' (feature_plan $plan))['sdl3'] |
            should -contain 'platform-default-features'
    }

    it 'gives nothing back when vcpkg could not plan the triplet' {
        # Not an empty answer to be acted on: repair-corefeatures reads this
        # as "no grounds to remove anything" rather than "narrow everything".
        $got = get-plannedfeatures 'riscv64-android' 'x64-windows' `
                   (feature_plan @('error: no such triplet') 1) 3>$null

        $got.count | should -be 0
    }

    it 'says which triplet it could not plan' {
        $warnings = @(get-plannedfeatures 'riscv64-android' 'x64-windows' `
                          (feature_plan @('error: no such triplet') 1) 3>&1 |
                              ?{ $_ -is [management.automation.warningrecord] })

        "$warnings" | should -belike '*riscv64-android*x64-windows*no such triplet*'
    }
}


# repair-corefeatures lives in vcpkg-daily.ps1 rather than the module, and
# that script does a run's worth of work when it is dot-sourced, so the
# function is lifted out of it by its own parser and the vcpkg commands it
# drives are stubbed. What is being tested is the reading of a feature set and
# the decision to rebuild, not vcpkg.
describe 'repair-corefeatures' {

    beforeall {
        $daily = join-path $PSScriptRoot 'vcpkg-daily.ps1'
        $ast   = [System.Management.Automation.Language.Parser]::ParseFile(
                     $daily, [ref]$null, [ref]$null)

        # repair-corefeatures calls get-installedspecs and get-restorespec,
        # so all three come over.
        foreach ($name in 'get-installedspecs', 'get-restorespec', 'repair-corefeatures') {
            $fn = $ast.FindAll({
                      param($n)
                      $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                      $n.Name -eq $name
                  }.GetNewClosure(), $true)[0]

            $fn | should -not -benullorempty

            . ([scriptblock]::Create($fn.Extent.Text))
        }

        function get-depports([string]$t) {
            @('zlib', 'curl[core,openssl]', 'openssl', 'expat',
              'sdl3[vulkan,libusb]', 'wxwidgets[core]')
        }
        function get-hostdepports([string]$t) { @('glslang[tools]') }
        # The feature sets vcpkg plans for the triplet, which is what an
        # installed one is measured against. The default is the stub list
        # above taken at its word -- ports whose features pull in nothing
        # else -- so a test names this only where that is the point.
        function get-plannedfeatures([string]$t, [string]$ht) { $script:planned }
        # The repair reads the tree three times -- before the remove, after it
        # to see what went, and after the install to see what came back -- so
        # the stub answers in that order. A test that gives one listing is
        # describing a tree nothing moved in and gets it every time.
        function vcpkg-list {
            $script:list_call++

            switch ($script:list_call) {
                1       { $script:listing }
                2       { $script:listing_after }
                default { $script:listing_final }
            }
        }
        function invoke-vcpkg {
            $script:calls += ,@($args)
            $global:LASTEXITCODE = $script:rc
            "vcpkg said something about $($args[-1])"
        }

        # vcpkg list prints the core line with a version and each installed
        # feature on a line of its own without one.
        function listing([string[]]$features, [string]$triplet = 'x86-mingw-static') {
            @("curl:${triplet}   8.23.0   A library for transferring data with URLs") +
            @($features | %{ "curl[$_]:${triplet}   a feature" }) +
            @("wxwidgets:${triplet}   3.3.1   a GUI toolkit")
        }

        function enforce([string[]]$listing, [string[]]$wanted = @('curl','openssl','expat'),
                         [int]$rc = 0, [string[]]$after, [string[]]$final,
                         [hashtable]$planned) {
            $script:listing       = $listing
            $script:listing_after = $(if ($PSBoundParameters.ContainsKey('after')) { $after } else { $listing })
            $script:listing_final = $(if ($PSBoundParameters.ContainsKey('final')) { $final } else { $script:listing_after })
            $script:list_call     = 0
            $script:calls         = @()
            $script:rc            = $rc
            $script:planned       = $(if ($PSBoundParameters.ContainsKey('planned')) { $planned }
                                      else { @{ 'curl' = @('core','openssl'); 'wxwidgets' = @('core') } })
            # get-restorespec caches each triplet's list specs; a test starts
            # with nothing cached.
            $script:list_specs    = @{}
            $script:bad      = [System.Collections.Generic.List[string]]::new()
            $script:repaired = [System.Collections.Generic.List[string]]::new()

            $script:emitted = @(repair-corefeatures 'x86-mingw-static' 'x64-windows' `
                                    $wanted $script:bad $script:repaired 3>$null)
        }

        # The warnings alone, for a test about what the pass said rather than
        # what it did.
        function enforce_warnings([string[]]$listing, [hashtable]$planned) {
            $script:listing       = $listing
            $script:listing_after = $listing
            $script:listing_final = $listing
            $script:list_call     = 0
            $script:calls         = @()
            $script:rc            = 0
            $script:planned       = $planned
            $script:list_specs    = @{}
            $script:bad      = [System.Collections.Generic.List[string]]::new()
            $script:repaired = [System.Collections.Generic.List[string]]::new()

            @(repair-corefeatures 'x86-mingw-static' 'x64-windows' `
                  @('curl','openssl','expat') $script:bad $script:repaired 3>&1 |
                      ?{ $_ -is [management.automation.warningrecord] } | %{ "$_" })
        }

        # The remove and install, as "<verb>:<last argument>".
        function commands {
            @($script:calls | %{ ($_ | ?{ $_ -in 'remove','install' }) + ':' + $_[-1] })
        }

        # curl with a dependent that has a feature of its own. wxwidgets
        # depends on curl everywhere but Windows and macOS, which is what makes
        # a bare remove exit 1 there.
        function listing_with_dependent([string[]]$features, [string]$triplet = 'x86-mingw-static') {
            @("curl:${triplet}   8.23.0   A library for transferring data with URLs") +
            @($features | %{ "curl[$_]:${triplet}   a feature" }) +
            @("wxwidgets:${triplet}   3.3.5   a GUI toolkit") +
            @("wxwidgets[sound]:${triplet}   a feature")
        }

        # Every port spec the install was given, in the order it got them.
        function install_specs {
            @($script:calls | ?{ $_ -contains 'install' } | %{ @($_ | ?{ $_ -match '\[' }) })
        }

        # The triplet each install was told to install for, in order. A repair
        # that crossed triplets runs one install per triplet.
        function install_triplets {
            @($script:calls | ?{ $_ -contains 'install' } |
                  %{ $_[[array]::indexof([object[]]$_, '--triplet') + 1] })
        }
    }

    it 'rebuilds a port vcpkg upgrade widened' {
        # vcpkg upgrade asks for a dependent's default features on top of the
        # ones installed, so an openssl upgrade turned curl[core,openssl] into
        # curl[core,openssl,ssl,sspi] -- ssl resolving to sspi, schannel, the
        # backend [core,openssl] exists to keep out.
        enforce (listing @('openssl','ssl','sspi'))

        commands | should -be @('remove:curl', 'install:curl[core,openssl]')
        $script:bad | should -benullorempty
    }

    it 'names what it rebuilt, so the caller can re-read the install stamps' {
        # $stamps is read once per toolkit and kept, so a triplet earlier in
        # the same one has usually read it before this rebuild -- with the time
        # of the build the rebuild replaced, which is older than the copy on
        # the server. The repaired package then looks unchanged and is never
        # published, which is what left a multissl curl up for
        # x86-mingw-static.
        enforce (listing @('openssl','ssl','sspi'))

        @($script:repaired) | should -be @('curl:x86-mingw-static')
    }

    it 'does not name a rebuild that failed' {
        enforce (listing @('openssl','ssl','sspi')) @('curl','openssl','expat') 1

        $script:repaired | should -benullorempty
    }

    it 'leaves a port that already has the feature set asked for' {
        enforce (listing @('openssl'))

        commands | should -benullorempty
    }

    it 'leaves a feature the port asked for of itself' {
        # qtbase[async-io] asks for qtbase[future], and the android port asks
        # for qtbase[concurrent,thread]; the list names none of them, vcpkg
        # installs all of them, and held to the list qtbase came out widened
        # on every triplet of every run -- removed, rebuilt, and found the
        # same way by the run after. Measured against the plan there is
        # nothing here to repair.
        enforce (listing @('openssl','ssl')) -planned @{ 'curl' = @('core','openssl','ssl') }

        commands | should -benullorempty
    }

    it 'narrows to the planned set rather than to the spec' {
        # ssl is planned and sspi is not, so this is still a widening -- and
        # the install asks for the spec, which vcpkg expands to the plan again.
        enforce (listing @('openssl','ssl','sspi')) -planned @{ 'curl' = @('core','openssl','ssl') }

        commands | should -be @('remove:curl', 'install:curl[core,openssl]')
    }

    it 'leaves a port the plan asks more of than the tree has' {
        # Nothing to remove to get there: vcpkg adds a feature to an installed
        # package where it stands, so the run's own install covers this.
        enforce (listing @()) -planned @{ 'curl' = @('core','openssl') }

        commands | should -benullorempty
    }

    it 'leaves a port whose defaults the plan kept' {
        # platform-default-features means the installed set is the defaults
        # and these, which cannot be told apart from a set vcpkg widened.
        enforce (listing @('openssl','ssl','sspi')) `
            -planned @{ 'curl' = @('core','openssl','platform-default-features') }

        commands | should -benullorempty
    }

    it 'leaves a port the plan never names' {
        enforce (listing @('openssl','ssl','sspi')) -planned @{ 'wxwidgets' = @('core') }

        commands | should -benullorempty
    }

    it 'touches nothing at all when there is no plan' {
        # A removal crosses triplets and takes every dependent with it. Doing
        # that on a feature set nothing confirmed is worse than leaving a
        # widened package up for a day.
        enforce (listing @('openssl','ssl','sspi')) -planned @{}

        commands             | should -benullorempty
        $script:bad          | should -benullorempty
        @($script:repaired)  | should -benullorempty
    }

    it 'says it had no plan to go on' {
        enforce_warnings (listing @('openssl','ssl','sspi')) @{} |
            should -belike '*no install plan for x86-mingw-static*'
    }

    it 'leaves a port with no feature lines at all' {
        # wxwidgets[core] is core and nothing else, which is what an installed
        # wxwidgets with no feature lines is.
        enforce (listing @('openssl')) @('curl','wxwidgets')

        commands | should -benullorempty
    }

    it 'says nothing about a port this unit is not publishing' {
        enforce (listing @('openssl','ssl','sspi')) @('openssl','expat')

        commands | should -benullorempty
    }

    it 'reads only the triplet it was given' {
        enforce (listing @('openssl','ssl','sspi') 'x64-windows')

        commands | should -benullorempty
    }

    it 'leaves a port that is not installed to the build to report' {
        enforce @()

        commands | should -benullorempty
        $script:bad | should -benullorempty
    }

    it 'does not install over a remove that failed' {
        # Publishing nothing beats publishing the wrong thing, so the port is
        # named for the caller to drop instead.
        enforce (listing @('openssl','ssl','sspi')) @('curl','openssl','expat') 1

        commands | should -be @('remove:curl')
        @($script:bad) | should -be @('curl:x86-mingw-static')
    }

    it 'takes the dependents out with it and puts them back as they were' {
        # wxwidgets depends on curl off Windows and macOS, so the remove has to
        # be --recurse -- and then nothing but this pass is going to reinstall
        # the wxwidgets it just deleted. Its own features come back with it:
        # a bare name would ask for the port's defaults, which is the widening
        # the pass exists to undo.
        enforce (listing_with_dependent @('openssl','ssl','sspi')) `
            -after @() -final (listing_with_dependent @('openssl'))

        commands      | should -be @('remove:curl', 'install:wxwidgets[core,sound]')
        install_specs | should -be @('curl[core,openssl]', 'wxwidgets[core,sound]')
    }

    it 'names the dependents it rebuilt along with the port' {
        # They were rebuilt, so the server's copies of them are out of date
        # too, and the caller re-reads the install stamps on the strength of
        # this list.
        enforce (listing_with_dependent @('openssl','ssl','sspi')) `
            -after @() -final (listing_with_dependent @('openssl'))

        @($script:repaired) | should -be @('curl:x86-mingw-static', 'wxwidgets:x86-mingw-static')
        $script:bad         | should -benullorempty
    }

    it 'reports a dependent that did not come back' {
        # Worse than the widening it was repairing: the package is simply gone.
        # Say which one rather than leaving the run to publish around it.
        enforce (listing_with_dependent @('openssl','ssl','sspi')) `
            -after @() `
            -final @('curl:x86-mingw-static   8.23.0   a library',
                     'curl[openssl]:x86-mingw-static   a feature')

        @($script:bad)      | should -be @('wxwidgets:x86-mingw-static')
        @($script:repaired) | should -be @('curl:x86-mingw-static')
    }

    it 'puts back what the remove took from another triplet' {
        # A removal is not confined to the triplet it was asked for: qtbase on
        # a host triplet is a host dependency of every cross target's qtbase,
        # so --recurse takes the targets' copies with it. Read per triplet
        # those casualties are invisible and the restore leaves them out,
        # which is how macmini-intel finished a run with no qtbase for
        # arm64-osx at all, and posixsh with none for x86-android -- and so no
        # wxwidgets there either, since wx needs Qt to configure.
        #
        # The host triplet is installed first for the reason resolve-triplets
        # orders a run that way: a cross target installed first pulls its host
        # dependency in on its own, with the port's default features.
        enforce @('curl:x86-mingw-static   8.23.0   a library',
                  'curl[openssl]:x86-mingw-static   a feature',
                  'curl[ssl]:x86-mingw-static   a feature',
                  'qtbase:x64-windows   6.11.3   Qt',
                  'qtbase[network]:x64-windows   a feature') `
            -after @() `
            -final @('curl:x86-mingw-static   8.23.0   a library',
                     'curl[openssl]:x86-mingw-static   a feature',
                     'qtbase:x64-windows   6.11.3   Qt',
                     'qtbase[network]:x64-windows   a feature')

        install_specs       | should -be @('qtbase[core,network]', 'curl[core,openssl]')
        install_triplets    | should -be @('x64-windows', 'x86-mingw-static')
        @($script:repaired) | should -be @('curl:x86-mingw-static', 'qtbase:x64-windows')
        $script:bad         | should -benullorempty
    }

    it 'puts the same port on another triplet back at its list spec' {
        # The restore is the other half of the widening. A removal crossing
        # triplets used to put each casualty back exactly as it was found,
        # widening included, leaving that triplet's own repair to remove and
        # rebuild it a second time -- posixsh built Qt twice for four Android
        # triplets and three times for x86-android on 2026-12-01 that way.
        #
        # The list's spec is what that triplet's build pass asked for and what
        # its own repair would reinstall, so putting it back at that leaves
        # the repair nothing to do. The host triplet is installed first, hence
        # the order.
        enforce @('curl:x86-mingw-static   8.23.0   a library',
                  'curl[openssl]:x86-mingw-static   a feature',
                  'curl[ssl]:x86-mingw-static   a feature',
                  'curl:x64-windows   8.23.0   a library',
                  'curl[openssl]:x64-windows   a feature',
                  'curl[ssl]:x64-windows   a feature') `
            -after @() `
            -final @('curl:x86-mingw-static   8.23.0   a library',
                     'curl[openssl]:x86-mingw-static   a feature',
                     'curl:x64-windows   8.23.0   a library',
                     'curl[openssl]:x64-windows   a feature')

        install_specs    | should -be @('curl[core,openssl]', 'curl[core,openssl]')
        install_triplets | should -be @('x64-windows', 'x86-mingw-static')
    }

    it 'leaves a port other than the one being repaired as it was' {
        # wxwidgets came out under curl. Nothing here has measured it against
        # anything, and its planned set can be wider than the list says, so the
        # pass that owns it is the one to narrow it.
        enforce (listing_with_dependent @('openssl','ssl','sspi')) `
            -after @() -final (listing_with_dependent @('openssl'))

        install_specs | should -be @('curl[core,openssl]', 'wxwidgets[core,sound]')
    }

    it 'leaves a port no list names at what was installed' {
        # qtbase is on no list the stub hands out, so there is no spec to
        # narrow to and the installed one is the only truth about it.
        enforce @('curl:x86-mingw-static   8.23.0   a library',
                  'curl[openssl]:x86-mingw-static   a feature',
                  'curl[ssl]:x86-mingw-static   a feature',
                  'qtbase:x64-windows   6.11.3   Qt',
                  'qtbase[network]:x64-windows   a feature') `
            -after @() `
            -final @('curl:x86-mingw-static   8.23.0   a library',
                     'curl[openssl]:x86-mingw-static   a feature',
                     'qtbase:x64-windows   6.11.3   Qt',
                     'qtbase[network]:x64-windows   a feature')

        install_specs | should -be @('qtbase[core,network]', 'curl[core,openssl]')
    }

    it 'narrows only, never asks for a feature that was not installed' {
        # The list spec is read for whatever triplet the removal landed in,
        # and a triplet nobody here builds gets the desktop list by default.
        # curl[core,openssl] over a package installed as curl[core] would have
        # the restore build something other than what it took.
        enforce @('curl:x86-mingw-static   8.23.0   a library',
                  'curl[openssl]:x86-mingw-static   a feature',
                  'curl[ssl]:x86-mingw-static   a feature',
                  'curl:x64-windows   8.23.0   a library') `
            -after @() `
            -final @('curl:x86-mingw-static   8.23.0   a library',
                     'curl[openssl]:x86-mingw-static   a feature',
                     'curl:x64-windows   8.23.0   a library')

        install_specs    | should -be @('curl[core]', 'curl[core,openssl]')
        install_triplets | should -be @('x64-windows', 'x86-mingw-static')
    }

    it 'asks for nothing but the port when the remove took nothing with it' {
        # Windows and macOS, where nothing installed depends on curl.
        enforce @('curl:x86-mingw-static   8.23.0   a library',
                  'curl[openssl]:x86-mingw-static   a feature',
                  'curl[ssl]:x86-mingw-static   a feature') `
            -after @() `
            -final @('curl:x86-mingw-static   8.23.0   a library',
                     'curl[openssl]:x86-mingw-static   a feature')

        install_specs | should -be @('curl[core,openssl]')
    }

    it "lets vcpkg's own output through to the run's log" {
        # The ports it could not repair go in a list rather than coming back as
        # a return value for this reason: collecting a return value would take
        # the whole repair build into it, and the log would lose it.
        enforce (listing @('openssl','ssl','sspi'))

        $script:emitted.Count | should -be 2
    }
}

# ── how a file reads the variables it keeps ─────────────────────────
#
# The shadowing tests above take a list and check the answer, which is what a
# reader wants to see the hazard in. This is the rule itself, over every file
# here and every variable one of them keeps, because the next one of these
# will be written by someone who has not read them.

describe 'script scope reads' {

    beforeall {
        # Names the language keeps. $_ and $matches are its to set, and a
        # preference variable is meant to be read out of the caller's scope --
        # a function setting $erroractionpreference for what it calls is this
        # same mechanism, used on purpose.
        $script:automatic = @(
            '_','psitem','args','input','matches','this','error','null','true','false',
            'lastexitcode','psboundparameters','psscriptroot','pscommandpath','pscmdlet',
            'myinvocation','pwd','host','pid','home','foreach','switch','ofs','profile',
            'executioncontext','iswindows','islinux','ismacos','psversiontable','shellid',
            'erroractionpreference','progresspreference','outputencoding','psdefaultparametervalues',
            'informationpreference','verbosepreference','warningpreference','debugpreference',
            'confirmpreference','whatifpreference')

        function script:is_in_function($node) {
            while ($node = $node.parent) {
                if ($node -is [management.automation.language.functiondefinitionast]) { return $true }
            }

            $false
        }

        # Every name a scope introduces: what it assigns, what it loops over
        # and what it takes as a parameter.
        function script:bound_names($ast, [switch]$nested) {
            $assigned = @($ast.findall({
                param($n)

                $n -is [management.automation.language.assignmentstatementast] -and
                    $n.left -is [management.automation.language.variableexpressionast]
            }, $true) | ?{ $nested -or -not (is_in_function $_) } |
                %{ $_.left.variablepath.userpath })

            $looped = @($ast.findall({
                param($n) $n -is [management.automation.language.foreachstatementast]
            }, $true) | ?{ $nested -or -not (is_in_function $_) } |
                %{ $_.variable.variablepath.userpath })

            $taken = @($ast.findall({
                param($n) $n -is [management.automation.language.parameterast]
            }, $true) | ?{ $nested -or -not (is_in_function $_) } |
                %{ $_.name.variablepath.userpath })

            @(@($assigned) + @($looped) + @($taken) | ?{ $_ } | %{ $_.tolower() } | sort-object -unique)
        }
    }

    it 'reads what <_> keeps at script scope as $script:' -foreach @(
            gci (join-path (split-path $script:vbam.path) '*') -include '*.ps1','*.psm1' |
                %{ $_.name } | sort-object) {

        $path   = join-path (split-path $script:vbam.path) $_
        $errors = $null
        $ast    = [management.automation.language.parser]::parsefile($path, [ref]$null, [ref]$errors)

        # Reading the file is half of what this does, so a file that does not
        # parse fails here rather than quietly having nothing to look at.
        @($errors) | should -be @()

        $kept = @(bound_names $ast | ?{ $_ -notin $script:automatic })

        $unqualified = foreach ($f in $ast.findall({
                param($n) $n -is [management.automation.language.functiondefinitionast] }, $true)) {

            # A name the function takes, sets or loops over is its own,
            # whatever the file calls something of the same name.
            $own = @(bound_names $f -nested) +
                   @(@($f.parameters) | ?{ $_ } | %{ $_.name.variablepath.userpath.tolower() })

            $f.body.findall({
                param($n) $n -is [management.automation.language.variableexpressionast]
            }, $true) | ?{
                $_.variablepath.isunqualified -and
                    ($_.variablepath.userpath.tolower() -in $kept) -and
                    ($_.variablepath.userpath.tolower() -notin $own)
            } | %{ "$($f.name) line $($_.extent.startlinenumber): `$$($_.variablepath.userpath)" }
        }

        @($unqualified) | should -be @()
    }

    it 'exports no variables of its own' {
        # The other half of the same thing, and the half $script: cannot fix:
        # export-modulemember -variable does not hand a value to a caller, it
        # writes the name into whatever scope ran the import. Importing this
        # module used to replace a caller's $root with the builder's and a
        # caller's $triplets with the platform list, case insensitively and
        # without a word. What it has to say now, it says through get-root,
        # get-triplets and the rest.
        @($script:vbam.exportedvariables.keys) | should -be @()
    }

    it 'exports every function of its own that the scripts call' {
        # vcpkg-daily.ps1 died at its first step under --packages on
        # 2026-12-01 calling get-dependgraph, which the module defined and
        # the tests reached from inside it, but never exported.
        $defined = @(
            [management.automation.language.parser]::parsefile(
                "$PSScriptRoot/vbam-builder.psm1", [ref]$null, [ref]$null
            ).findall({ $args[0] -is [management.automation.language.functiondefinitionast] }, $true) |
            %{ $_.name }
        )

        $missing = foreach ($script in gci "$PSScriptRoot/*.ps1" -exclude '*.tests.ps1') {
            $ast = [management.automation.language.parser]::parsefile($script.fullname, [ref]$null, [ref]$null)

            # A script's own functions shadow the module's names, so leave those out.
            $own = @($ast.findall({ $args[0] -is [management.automation.language.functiondefinitionast] }, $true) |
                     %{ $_.name })

            $ast.findall({ $args[0] -is [management.automation.language.commandast] }, $true) |
                %{ $_.getcommandname() } |
                ?{ $_ -and $_ -in $defined -and $_ -notin $own -and
                   -not $script:vbam.exportedfunctions.containskey($_) } |
                %{ "$($script.name): $_" }
        }

        @($missing | select-object -unique) | should -be @()
    }
}

describe 'remove-stalepackages' {
    beforeall {
        # vcpkg's own output, captured from the v143 tree on 2026-12-01.
        $script:update_out = @(
            'Using local port versions. To update the local ports, use `git pull`.'
            'The following packages differ from their port versions:'
            "`tegl-registry:x64-windows-static  2025-05-27 -> 2026-11-06"
            "`topengl-registry:x86-windows-static 2026-01-26 -> 2026-08-03"
            "`tpcre2:x64-windows               10.49#2 -> 10.49#3"
        )

        # What a stand-in vcpkg knows: which packages are installed, and which
        # each one's removal takes with it. It answers update from $stale and
        # remove --dry-run from what is still installed, and records the real
        # removals.
        function script:fake_vcpkg([string[]]$stale, [hashtable]$dependents, [string[]]$installed) {
            $state = @{ installed = [system.collections.generic.list[string]]$installed; removed = @() }

            $vcpkg = {
                $global:LASTEXITCODE = 0

                if ($args[0] -eq 'update') {
                    'The following packages differ from their port versions:'
                    $stale | %{ "`t$_    1.0 -> 1.1" }
                    return
                }

                $spec = $args[-1]

                if ($spec -notin $state.installed) {
                    'The following packages are not installed:'
                    "    $spec"
                    return
                }

                $plan = @($spec) + @($dependents[$spec] | ?{ $_ -in $state.installed })

                if ($args -contains '--dry-run') {
                    'The following packages will be removed:'
                    "    $spec"
                    $plan | select -skip 1 | %{ "  * $_" }
                    'warning: Additional packages (*) need to be removed to complete this operation.'
                    return
                }

                $state.removed += $spec
                $plan | %{ [void]$state.installed.remove($_) }
            }.GetNewClosure()

            @{ vcpkg = $vcpkg; state = $state }
        }

        function script:run_remove($fake, [string[]]$triplets, [string[]]$ports = @(), [string[]]$exclude = @()) {
            & $script:vbam {
                param($t, $v, $p, $x)
                remove-stalepackages $t '' -ports $p -exclude $x -vcpkg $v
            } $triplets $fake.vcpkg $ports $exclude 3>&1 | out-string
        }
    }

    it 'reads the stale packages out of vcpkg update' {
        & $script:vbam { param($l) get-stalespecs $l } $script:update_out |
            should -be @('egl-registry:x64-windows-static', 'opengl-registry:x86-windows-static', 'pcre2:x64-windows')
    }

    it 'reads what remove --dry-run would take, dependents included' {
        $out = @(
            'The following packages will be removed:'
            '    pcre2:x64-windows'
            '  * qtbase:x64-windows-static'
            '  * qttools:x64-windows'
            'warning: Additional packages (*) need to be removed to complete this operation.'
        )
        & $script:vbam { param($l) get-removalspecs $l } $out |
            should -be @('pcre2:x64-windows', 'qtbase:x64-windows-static', 'qttools:x64-windows')
    }

    it 'reads nothing to remove when the package is not installed' {
        # vcpkg lists it indented just like a removal, under another heading.
        $out = @('The following packages are not installed:', '    zzzz:x64-windows')
        & $script:vbam { param($l) get-removalspecs $l } $out | should -be $null
    }

    it 'removes a stale dependency with its dependents across triplets' {
        # The pcre2 of 2026-11-24: the host copy going stale takes every
        # triplet's Qt with it, which the passes then build once each.
        $fake = fake_vcpkg @('pcre2:x64-windows') `
            @{ 'pcre2:x64-windows' = @('qtbase:x64-windows', 'qtbase:x64-mingw-static') } `
            @('pcre2:x64-windows', 'qtbase:x64-windows', 'qtbase:x64-mingw-static', 'zlib:x64-windows')

        run_remove $fake @('x64-mingw-static', 'x64-windows') | out-null

        $fake.state.removed   | should -be @('pcre2:x64-windows')
        $fake.state.installed | should -be @('zlib:x64-windows')
    }

    it 'does not remove again what an earlier removal already took' {
        $fake = fake_vcpkg @('pcre2:x64-windows', 'qtbase:x64-windows') `
            @{ 'pcre2:x64-windows' = @('qtbase:x64-windows') } `
            @('pcre2:x64-windows', 'qtbase:x64-windows')

        run_remove $fake @('x64-windows') | out-null

        $fake.state.removed | should -be @('pcre2:x64-windows')
    }

    it 'leaves a package installed when its removal reaches a triplet the run does not build' {
        # Nothing in the run would put qtbase:arm64-windows back.
        $fake = fake_vcpkg @('pcre2:x64-windows') `
            @{ 'pcre2:x64-windows' = @('qtbase:arm64-windows') } `
            @('pcre2:x64-windows', 'qtbase:arm64-windows')

        $out = run_remove $fake @('x64-windows')

        $fake.state.removed | should -be @()
        $out | should -match 'leaving pcre2:x64-windows installed'
    }

    it 'leaves the stale packages of triplets outside the run to their own runs' {
        $fake = fake_vcpkg @('pcre2:arm64-windows') @{} @('pcre2:arm64-windows')

        $out = run_remove $fake @('x64-windows')

        $fake.state.removed | should -be @()
        $out | should -not -match 'leaving'
    }

    it 'removes within the ports a narrowed run builds' {
        # --packages pcre2, widened to its dependents, rebuilds qtbase too.
        $fake = fake_vcpkg @('pcre2:x64-windows') `
            @{ 'pcre2:x64-windows' = @('qtbase:x64-windows') } `
            @('pcre2:x64-windows', 'qtbase:x64-windows')

        run_remove $fake @('x64-windows') -ports @('pcre2', 'qtbase') | out-null

        $fake.state.removed | should -be @('pcre2:x64-windows')
    }

    it 'leaves a package installed when its removal reaches past the ports the run builds' {
        # --packages sdl3 rebuilds sdl3, not whatever a removal took with it.
        $fake = fake_vcpkg @('pcre2:x64-windows') `
            @{ 'pcre2:x64-windows' = @('qtbase:x64-windows') } `
            @('pcre2:x64-windows', 'qtbase:x64-windows')

        $out = run_remove $fake @('x64-windows') -ports @('pcre2')

        $fake.state.removed | should -be @()
        $out | should -match 'leaving pcre2:x64-windows installed'
    }

    it 'leaves the stale packages of ports outside the selection alone' {
        $fake = fake_vcpkg @('zlib:x64-windows') @{} @('zlib:x64-windows')

        run_remove $fake @('x64-windows') -ports @('sdl3') | should -be ''
        $fake.state.removed | should -be @()
    }

    it 'does not remove what --skip-packages skips, or takes it along' {
        $fake = fake_vcpkg @('x265:x64-windows', 'ffmpeg:x64-windows') `
            @{ 'x265:x64-windows' = @('ffmpeg:x64-windows') } `
            @('x265:x64-windows', 'ffmpeg:x64-windows')

        $out = run_remove $fake @('x64-windows') -exclude @('ffmpeg')

        $fake.state.removed | should -be @()
        $out | should -match 'leaving x265:x64-windows installed'
    }

    it 'does nothing when nothing is stale' {
        $fake = fake_vcpkg @() @{} @('zlib:x64-windows')

        run_remove $fake @('x64-windows') | should -be ''
        $fake.state.removed | should -be @()
    }
}

describe 'get-dependgraph' {
    beforeall {
    # vcpkg depend-info --format=list, captured from the v143 tree.
    $script:depend_out = @(
        'vcpkg-cmake:host: '
        'egl-registry: '
        'pcre2[platform-default-features, jit]:host: vcpkg-cmake:host, vcpkg-cmake-config:host'
        'qtbase[async-io, gui, pcre2]:host: pcre2:host, vcpkg-cmake:host, zlib:host'
        'opengl-registry: egl-registry'
        'curl[openssl]: openssl, vcpkg-cmake:host, zlib'
        'qtbase[gui, doubleconversion, pcre2, thread]: double-conversion, pcre2, qtbase:host, zlib'
    )
    }

    it 'reads ports and their dependencies, features and triplets folded away' {
        $g = & $script:vbam { param($l) get-dependgraph $l } $script:depend_out
        @($g['qtbase'].keys | sort-object) | should -be @('double-conversion', 'pcre2', 'qtbase', 'vcpkg-cmake', 'zlib')
        @($g['curl'].keys | sort-object)   | should -be @('openssl', 'vcpkg-cmake', 'zlib')
        $g.contains('egl-registry')        | should -be $true
        $g['egl-registry'].count           | should -be 0
    }

    it 'takes the dependents of a port, through others and across host edges' {
        # pcre2 on the host rebuilds the host Qt, which every cross Qt builds on.
        $deps = & $script:vbam {
            param($l)
            get-dependents (get-dependgraph $l) @('pcre2')
        } $script:depend_out
        $deps | should -be @('pcre2', 'qtbase')
    }

    it 'takes a port that only arrives under another' {
        $deps = & $script:vbam {
            param($l)
            get-dependents (get-dependgraph $l) @('openssl')
        } $script:depend_out
        $deps | should -be @('curl', 'openssl')
    }

    it 'adds nothing to a port nothing depends on' {
        $deps = & $script:vbam {
            param($l)
            get-dependents (get-dependgraph $l) @('curl')
        } $script:depend_out
        $deps | should -be @('curl')
    }
}

describe 'get-dependspecs' {
    beforeall {
        function script:dependspecs([string[]]$lines, [string]$t, [string]$ht) {
            & $script:vbam { param($l, $t, $ht) get-dependspecs $l $t $ht } $lines $t $ht
        }
    }

    it 'keeps each node on the triplet depend-info reached it on' {
        # depend-info for arm64-android hosted on x64-linux, as posixsh prints it.
        $out = @(
            'vcpkg-cmake:host: '
            'zlib:host: vcpkg-cmake:host, vcpkg-cmake-config:host'
            'pcre2[platform-default-features, jit]:host: vcpkg-cmake:host, vcpkg-cmake-config:host'
            'zlib: vcpkg-cmake:host, vcpkg-cmake-config:host'
            'qtbase[gui, pcre2]: pcre2, qtbase:host, zlib'
        )

        # Sorted ordinally. sort-object's culture order is not the same in the
        # two editions, even for the invariant culture: .NET Framework's
        # ignores the hyphen, and puts vcpkg-cmake: after vcpkg-cmake-config:,
        # which failed this under Windows PowerShell.
        $specs = [string[]]@(dependspecs $out 'arm64-android' 'x64-linux')
        [array]::sort($specs, [stringcomparer]::ordinal)

        $specs | should -be @(
            'pcre2:arm64-android', 'pcre2:x64-linux', 'qtbase:arm64-android', 'qtbase:x64-linux',
            'vcpkg-cmake-config:x64-linux', 'vcpkg-cmake:x64-linux', 'zlib:arm64-android', 'zlib:x64-linux'
        )
    }

    it 'takes host and target as one triplet when they are the same' {
        @(dependspecs @('libpng: zlib, vcpkg-cmake:host') 'x64-osx' 'x64-osx' | sort-object) |
            should -be @('libpng:x64-osx', 'vcpkg-cmake:x64-osx', 'zlib:x64-osx')
    }

    it 'does not read a warning vcpkg wrote among the graph lines as a node' {
        # From macmini-intel on 2026-12-02: the prototype of this took
        # "warning" for a port, and the rest of the sentence for its
        # dependencies.
        $out = @(
            "warning: vcpkg-tool-meson is only supported on 'native', which does not match arm64-osx. This usually means that there are known build failures, or runtime problems, when building other platforms. Proceeding anyway due to ``--allow-unsupported``."
            'zlib: vcpkg-cmake:host'
        )

        @(dependspecs $out 'arm64-osx' 'x64-osx' | sort-object) | should -be @('vcpkg-cmake:x64-osx', 'zlib:arm64-osx')
    }
}

describe 'remove-orphanpackages' {
    beforeall {
        # A stand-in vcpkg knowing what is installed and what each removal
        # takes with it. It answers list, remove --dry-run from what is still
        # installed, and records the real removals.
        function script:orphan_vcpkg([string[]]$installed, [hashtable]$dependents = @{}) {
            $state = @{ installed = [system.collections.generic.list[string]]$installed; removed = @() }

            $vcpkg = {
                $global:LASTEXITCODE = 0

                if ($args[0] -eq 'list') {
                    foreach ($spec in $state.installed) {
                        $spec_parts = $spec -split ':', 2
                        "${spec}                              1.0#1      A port."
                        # The feature lines list prints beside the package.
                        "$($spec_parts[0])[core]:$($spec_parts[1])                                       A port."
                    }
                    return
                }

                $spec = $args[-1]

                if ($spec -notin $state.installed) {
                    'The following packages are not installed:'
                    "    $spec"
                    return
                }

                $plan = @($spec) + @($dependents[$spec] | ?{ $_ -in $state.installed })

                if ($args -contains '--dry-run') {
                    'The following packages will be removed:'
                    "    $spec"
                    $plan | select -skip 1 | %{ "  * $_" }
                    return
                }

                $state.removed += $spec
                $plan | %{ [void]$state.installed.remove($_) }
            }.GetNewClosure()

            @{ vcpkg = $vcpkg; state = $state }
        }

        function script:run_orphans($fake, [string[]]$wanted, [string[]]$triplets) {
            $w = @{}
            $wanted | %{ $w[$_] = $true }

            & $script:vbam {
                param($w, $t, $v)
                remove-orphanpackages $w $t '' -vcpkg $v
            } $w $triplets $fake.vcpkg 3>&1 | out-string
        }
    }

    it 'removes what the graph no longer reaches' {
        # The sdl2 left on x64-linux after faudio moved to SDL3.
        $fake = orphan_vcpkg @('sdl2:x64-linux', 'sdl3:x64-linux', 'faudio:x64-linux')

        $out = run_orphans $fake @('sdl3:x64-linux', 'faudio:x64-linux') @('x64-linux')

        $fake.state.removed   | should -be @('sdl2:x64-linux')
        $fake.state.installed | should -be @('sdl3:x64-linux', 'faudio:x64-linux')
        $out | should -match 'Removed 1 package\(s\) nothing depends on: sdl2:x64-linux'
    }

    it 'takes along what only an orphan needed' {
        # lz4 was libpq's, and libpq nobody's: removing lz4 takes libpq,
        # and libpq is not removed a second time.
        $fake = orphan_vcpkg @('lz4:x64-osx', 'libpq:x64-osx', 'zlib:x64-osx') `
            @{ 'lz4:x64-osx' = @('libpq:x64-osx') }

        run_orphans $fake @('zlib:x64-osx') @('x64-osx') | out-null

        $fake.state.removed   | should -be @('lz4:x64-osx')
        $fake.state.installed | should -be @('zlib:x64-osx')
    }

    it 'reaches across triplets when the whole removal is unwanted' {
        # icu:x64-osx is the host copy the arm64-osx one was cross-built with.
        $fake = orphan_vcpkg @('icu:x64-osx', 'icu:arm64-osx') @{ 'icu:x64-osx' = @('icu:arm64-osx') }

        run_orphans $fake @() @('x64-osx', 'arm64-osx') | out-null

        $fake.state.installed | should -be @()
    }

    it 'leaves an orphan installed when a wanted package is built against it' {
        # qtbase built with a feature the lists dropped still links libpq.
        $fake = orphan_vcpkg @('libpq:x64-linux', 'qtbase:x64-linux') @{ 'libpq:x64-linux' = @('qtbase:x64-linux') }

        $out = run_orphans $fake @('qtbase:x64-linux') @('x64-linux')

        $fake.state.removed | should -be @()
        $out | should -match 'leaving libpq:x64-linux installed: removing it takes qtbase:x64-linux'
    }

    it 'leaves an orphan installed when its removal reaches a triplet the run does not cover' {
        $fake = orphan_vcpkg @('icu:x64-osx', 'icu:arm64-android') @{ 'icu:x64-osx' = @('icu:arm64-android') }

        $out = run_orphans $fake @() @('x64-osx')

        $fake.state.removed | should -be @()
        $out | should -match 'leaving icu:x64-osx installed'
    }

    it 'leaves the packages of triplets outside the run alone' {
        # The Android packages on a builder whose run does not build them.
        $fake = orphan_vcpkg @('cairo:arm64-android', 'zlib:x64-osx')

        run_orphans $fake @('zlib:x64-osx') @('x64-osx') | should -be ''
        $fake.state.removed | should -be @()
    }

    it 'tells x64-windows from x64-windows-static' {
        $fake = orphan_vcpkg @('zlib:x64-windows', 'zlib:x64-windows-static')

        run_orphans $fake @('zlib:x64-windows-static') @('x64-windows-static') | should -be ''
        $fake.state.removed | should -be @()
    }

    it 'does nothing when everything installed is wanted' {
        $fake = orphan_vcpkg @('zlib:x64-linux')

        run_orphans $fake @('zlib:x64-linux', 'sdl3:x64-linux') @('x64-linux') | should -be ''
        $fake.state.removed | should -be @()
    }
}

describe 'get-remoteorphans' {
    beforeall {
        function script:remote_orphans([string[]]$remote, [string[]]$keep) {
            & $script:vbam { param($r, $k) get-remoteorphans $r $k 'vcpkg/x64-linux' } $remote $keep 3>&1
        }
    }

    it 'names what the directory holds that the run does not keep' {
        remote_orphans @('sdl2', 'sdl3', 'zlib', 'faudio', 'icu') @('sdl3', 'zlib', 'faudio') |
            should -be @('icu', 'sdl2')
    }

    it 'names nothing when everything is kept' {
        remote_orphans @('sdl3', 'zlib') @('sdl3', 'zlib', 'faudio') | should -be $null
    }

    it 'deletes nothing when more than half the directory would go' {
        $out = @(remote_orphans @('a', 'b', 'c', 'd', 'e') @('a', 'b'))

        $out.count | should -be 1
        "$($out[0])" | should -match 'not deleting 3 of the 5 package\(s\) in vcpkg/x64-linux'
    }

    it 'deletes nothing when the run keeps nothing at all' {
        "$(remote_orphans @('a') @())" | should -match 'not deleting 1 of the 1'
    }
}

# Runs the command line a task would run, under the Windows PowerShell the
# tasks use, with each test script in place of the real one.
# Scheduled tasks are Windows': off it new-scheduledtaskaction does not exist.
describe 'get-taskaction' -skip:(-not $iswindows) {
    beforeall {
        $script:ta_dir = join-path ([system.io.path]::gettemppath()) "vbam-taskaction-tests-$PID"
        ni -itemtype directory "$script:ta_dir/logs" -force | out-null

        function invoke-taskaction([string]$body) {
            $script_path = join-path $script:ta_dir 'task.ps1'
            set-content -literalpath $script_path $body

            $action = & $script:vbam {
                param($root)
                $saved = $script:ROOT
                $script:ROOT = $root
                try     { get-taskaction -noprofile -script placeholder.ps1 -log task.log }
                finally { $script:ROOT = $saved }
            } $script:ta_dir

            $arguments = $action.arguments.replace((join-path (split-path $script:vbam.path) 'placeholder.ps1'), $script_path)

            # The command line as one string, the way the task scheduler hands
            # it over, rather than split into arguments again here.
            (start-process $action.execute $arguments -wait -passthru -nonewwindow).exitcode
        }
    }

    afterall {
        ri -r -fo $script:ta_dir -ea ignore
    }

    it 'exits 1 when the script says it failed and exits 1' {
        invoke-taskaction "'built the rest'`nwrite-error 'nightly failed'`nexit 1" | should -be 1
    }

    it 'exits 1 when the script throws' {
        invoke-taskaction "throw 'boom'" | should -be 1
    }

    it 'exits 0 when the script succeeds after a native command failed' {
        invoke-taskaction "cmd /c exit 3`n'carried on'" | should -be 0
    }

    it 'writes what the script printed to the log' {
        invoke-taskaction "'hello from the task'" | out-null
        get-content "$script:ta_dir/logs/task.log" -raw | should -match 'hello from the task'
    }
}

# vim:set sw=4 et:
