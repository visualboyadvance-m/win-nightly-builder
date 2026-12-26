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


# ── builder.yml ──────────────────────────────────────────────────────
#
# The triplets, the port lists and the master overlay ports are read from
# builder.yml next to this module, where the reasons for what is in them are
# kept. VBAM_BUILDER_CONFIG names another file, which is what the tests use.
#
# What follows reads the file into the same $script: variables the module has
# always had, so nothing below this section knows where they came from.

# The platform and architecture the lists are chosen for. Arm64 is the only
# architecture told apart: the Linux list keeps its native triplet by it, and
# everything else here is x64.
function get-builderplatform {
    if ($iswindows)   { 'windows' }
    elseif ($ismacos) { 'macos' }
    else              { 'linux' }
}

function get-builderarch {
    if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'Arm64') { 'arm64' } else { 'x64' }
}

# convertfrom-yaml comes from the powershell-yaml module, which neither edition
# of PowerShell ships. setup.ps1 -modules installs it, asking for elevation if
# it has to, and this runs that the first time a builder loads the module
# without it -- the same setup.ps1 a new builder is set up with, so there is
# one place that knows how.
function import-yamlmodule {
    if (get-command convertfrom-yaml -ea ignore) { return }

    if (-not (get-module -listavailable powershell-yaml)) {
        write-warning 'the powershell-yaml module is not installed; running setup.ps1 -modules to install it'

        # To the log, not to the caller: read-configfile returns what it
        # outputs, and setup.ps1's lines came back as part of the parsed
        # file, which then had none of the keys it plainly held.
        install-setupmodules | %{ write-host $_ }
    }

    import-module powershell-yaml -ea ignore

    if (-not (get-command convertfrom-yaml -ea ignore)) {
        throw ('vbam-builder needs the powershell-yaml module to read builder.yml, and it could not be ' +
               "installed; run $(join-path $PSScriptRoot 'setup.ps1') -modules")
    }
}

function install-setupmodules {
    & (join-path $PSScriptRoot 'setup.ps1') -modules
}

# Every key builder.yml may hold, by where it may appear. Anything else is a
# typo, and a typo in a list's name would otherwise be the list quietly
# missing.
$BUILDER_CONFIG_KEYS = @{
    ''                       = 'triplets','android-triplets','primary-triplet','msvc-toolkits','targets',
                               'port-features','dep-ports','skip-ports','host-dep-ports','overlay-ports',
                               'master-overlay-ports','build-jobs','port-fixer'
    'triplets'               = 'windows','linux','macos'
    'primary-triplet'        = 'windows','linux','macos'
    'port-features[].target' = 'remove','add'
    'dep-ports'              = 'common','windows','linux','macos','android'
    'dep-ports.android'      = 'add'
    'overlay-ports[]'        = 'name','directory-path'
    'master-overlay-ports[]' = 'port','overlay','upstream','branch','ref-var','sha512-var',
                               'submodules','version','spec'
    'submodules[]'           = 'path','upstream','ref-var','sha512-var'
    'version'                = 'file','pattern'
    'build-jobs'             = 'daily','nightly'
    'port-fixer'             = 'command','attempts','timeout-minutes','model'
}

# $kind names the entry in that table when $where, which the message
# gives, is not itself one -- an element of a list. $file is the file the
# message names.
function assert-configkeys($map, [string]$where, [string]$kind = $where, [string]$file = 'builder.yml') {
    if ($null -eq $map) { return }

    if ($map -isnot [System.Collections.IDictionary]) {
        throw "${file}: $(if ($where) { $where } else { 'the file' }) has to be a mapping"
    }

    # Any key at all, only the shape checked: a mapping of names.
    if ($kind -eq '__any__') { return }

    $allowed = $script:BUILDER_CONFIG_KEYS[$kind]

    foreach ($key in @($map.keys)) {
        if ("$key" -notin $allowed) {
            throw "${file}: unknown key '$key'$(if ($where) { " under $where" }); expected one of: $($allowed -join ', ')"
        }
    }
}

# One value out of the parsed file by its path of keys, or $null when any
# step of the way is missing -- indexing a missing section would throw.
function get-configvalue($map, [string[]]$keys) {
    foreach ($key in $keys) {
        if ($map -isnot [System.Collections.IDictionary] -or -not $map.contains($key)) { return $null }

        $map = $map[$key]
    }

    ,$map
}

# A list of strings out of the parsed file, whatever shape YAML gave it: a
# missing or empty entry is no strings, a lone scalar one. Unrolled like any
# other output, so callers wrap it in @().
#
# An entry that is not a scalar -- a list or a mapping where a name should be
# -- is an error rather than something to turn into a string.
function get-configlist($value, [string]$where) {
    if ($null -eq $value) { return }

    if ($value -is [string] -or $value -is [ValueType]) { return "$value" }

    if ($value -is [System.Collections.IDictionary]) {
        throw "builder.yml: $where has to be a list, not a mapping"
    }

    foreach ($item in $value) {
        if ($null -eq $item -or ($item -isnot [string] -and $item -isnot [ValueType])) {
            throw "builder.yml: $where holds something other than a name"
        }

        "$item"
    }
}

# Swap the entries a specs mapping names for the spec it gives them, matched
# on the port name alone, so 'sdl3' replaces 'sdl3[vulkan,libusb]'.
function set-portspecs([string[]]$ports, [hashtable]$specs) {
    @($ports | %{
        $name = $_ -replace '\[[^\]]+\]',''

        if ($specs -and $specs.contains($name)) { $specs[$name] } else { $_ }
    })
}

# A path from builder.yml: absolute as it stands, ~ for the home directory, and
# anything else relative to the directory this module is in -- ../vcpkg-overlay
# is the overlay checked out beside it.
function resolve-configpath([string]$path) {
    if (-not $path) { return $path }

    if ($path -match '^~[/\\]?') {
        $home_dir = $(if ($env:HOME) { $env:HOME } else { $env:USERPROFILE })

        return join-path $home_dir ($path -replace '^~[/\\]?', '')
    }

    if ([IO.Path]::IsPathRooted($path)) { return $path }

    [IO.Path]::GetFullPath((join-path $PSScriptRoot $path))
}

# One YAML file, parsed and its keys checked; the name in the messages is
# the file's own, so a mistake in local-build.yml says so.
function read-configfile([string]$path) {
    $file = split-path -leaf $path

    if (-not (test-path $path)) { throw "${file}: $path does not exist" }

    import-yamlmodule

    # convertfrom-yaml reports a syntax error as a non-terminating error and
    # returns nothing, so stop on it. YamlDotNet's own exception says what is
    # wrong and where, under the MethodInvocationException PowerShell wraps it
    # in.
    try {
        $config = convertfrom-yaml -ordered ([IO.File]::ReadAllText((convert-path $path))) -ea stop
    }
    catch {
        $e = $_.exception

        while ($e.innerexception -and $e -is [System.Management.Automation.MethodInvocationException]) { $e = $e.innerexception }

        $at = $(if ($e.psobject.properties['Start'] -and $e.Start) { " at line $($e.Start.Line), column $($e.Start.Column)" })

        throw "${file}: $path does not parse$at`: $($e.message)"
    }

    if ($null -eq $config) { throw "${file}: $path is empty" }

    assert-configkeys $config '' '' $file

    foreach ($section in 'triplets','primary-triplet','dep-ports','build-jobs','port-fixer') {
        assert-configkeys (get-configvalue $config $section) $section $section $file
    }

    assert-configkeys (get-configvalue $config 'dep-ports','android') 'dep-ports.android' 'dep-ports.android' $file

    # targets and skip-ports are mappings of names the file makes up, and so
    # is port-features, by port; each port's entry is common and the
    # platforms, and a remove and an add for each target. Which target names
    # there are is known only once a local-build.yml is merged in, so
    # get-builderlists checks those.
    foreach ($section in 'targets','skip-ports','port-features') {
        assert-configkeys (get-configvalue $config $section) $section '__any__' $file
    }

    $port_features = get-configvalue $config 'port-features'

    foreach ($name in @(if ($port_features) { $port_features.keys })) {
        assert-configkeys $port_features[$name] "port-features.$name" '__any__' $file

        foreach ($target in @($port_features[$name].keys | ?{ $_ -notin 'common','windows','linux','macos' })) {
            assert-configkeys (get-configvalue $port_features $name,$target) "port-features.$name.$target" 'port-features[].target' $file
        }
    }

    $config
}

# builder.yml with local-build.yml merged over it.
#
# local-build.yml sits next to builder.yml and is this builder's own, never
# committed: what one machine does differently -- a triplet list of its own, a
# different primary triplet, another fixer model -- without a change every
# builder pulls. It holds only what it changes. Mappings are merged key by key,
# all the way down; anything else it gives, a list or a value, replaces what
# builder.yml has there whole, so a local triplets.windows is the list that
# builder builds and not an addition to the shared one.
#
# -nolocal reads builder.yml alone, which is what the tests check the shared
# lists against.
function read-builderconfig([string]$path, [switch]$nolocal) {
    $config = read-configfile $path

    $local = join-path (split-path $path) 'local-build.yml'

    if (-not $nolocal -and (test-path $local)) {
        $config = merge-config $config (read-configfile $local)
    }

    $config
}

# $over merged into $base, neither changed: mappings key by key and
# recursively, everything else from $over where it has the key.
#
# Assigned rather than returned where a value may be a list, since a list
# returned from a function is unrolled on the way out.
function merge-config($base, $over) {
    $merged = [ordered]@{}

    foreach ($key in @($base.keys)) { $merged[$key] = $base[$key] }

    foreach ($key in @($over.keys)) {
        if ($merged[$key] -is [System.Collections.IDictionary] -and $over[$key] -is [System.Collections.IDictionary]) {
            $merged[$key] = merge-config $merged[$key] $over[$key]
        }
        else {
            $merged[$key] = $over[$key]
        }
    }

    $merged
}

# Everything the module keeps from builder.yml, for one platform and
# architecture: the lists the rest of this module reads as $script:NAME.
#
# A function of its arguments alone, so the tests can ask what Linux or macOS
# would get from a Windows builder. How the lists are put together is here;
# what is in them, and why, is in builder.yml.
function get-builderlists {
    param(
        [parameter(mandatory)]$config,
        [validateset('windows','linux','macos')][string]$platform = (get-builderplatform),
        [validateset('x64','arm64')][string]$arch = (get-builderarch)
    )

    $lists = [ordered]@{}

    # The targets, a name to the triplet patterns it covers. android is built
    # in, the cross target with a port list of its own.
    $lists.TARGETS = get-targetconfig (get-configvalue $config 'targets')

    # Each port-features entry's features: for the desktop, common and then
    # this platform's additions; for Android, the common set with its remove
    # and add, never a platform's; for any other target, the platform's set
    # with that target's remove and add.
    $desktop = @{}
    $android = @{}
    $per_target = @{}

    foreach ($t in @($lists.TARGETS.keys)) { $per_target[$t] = @{} }

    $port_features = get-configvalue $config 'port-features'

    foreach ($name in @(if ($port_features) { $port_features.keys })) {
        $where  = "port-features.$name"
        $common = @(get-configlist (get-configvalue $port_features $name,'common') "$where.common")

        $desktop[$name] = @($common) + @(get-configlist (get-configvalue $port_features $name,$platform) "$where.$platform")

        $remove = @(get-configlist (get-configvalue $port_features $name,'android','remove') "$where.android.remove")
        $android[$name] = @($common | ?{ $_ -notin $remove }) +
                          @(get-configlist (get-configvalue $port_features $name,'android','add') "$where.android.add")

        foreach ($key in @($port_features[$name].keys)) {
            if ($key -in 'common','windows','linux','macos','android') { continue }

            if (-not $lists.TARGETS.contains($key)) {
                throw ("builder.yml: unknown key '$key' under $where; expected common, windows, linux, " +
                       "macos, android or a target: $(@($lists.TARGETS.keys) -join ', ')")
            }

            $remove = @(get-configlist (get-configvalue $port_features $name,$key,'remove') "$where.$key.remove")
            $per_target[$key][$name] = @($desktop[$name] | ?{ $_ -notin $remove }) +
                                       @(get-configlist (get-configvalue $port_features $name,$key,'add') "$where.$key.add")
        }
    }

    # A list's entries with the features port-features gives them. A port it
    # covers has to be named bare, or there would be two feature lists for it
    # and no saying which wins.
    $with_features = {
        param([string[]]$ports, [hashtable]$features, [string]$where)

        @($ports | %{
            $name = $_ -replace '\[[^\]]+\]',''

            if (-not $features.contains($name)) { return $_ }

            if ($_ -ne $name) {
                throw "builder.yml: name $name bare in $where; its features come from port-features"
            }

            if (@($features[$name])) { "$name[$(@($features[$name]) -join ',')]" } else { $name }
        })
    }

    $common = @(get-configlist (get-configvalue $config 'dep-ports','common') 'dep-ports.common')

    if (-not $common) { throw 'builder.yml: dep-ports.common is empty' }

    $lists.COMMON_DEP_PORTS = & $with_features $common $desktop 'dep-ports.common'

    $lists.DEP_PORTS = @(& $with_features @(get-configlist (get-configvalue $config 'dep-ports',$platform) "dep-ports.$platform") `
                             $desktop "dep-ports.$platform") + @($lists.COMMON_DEP_PORTS)

    $lists.ANDROID_DEP_PORTS = @(& $with_features @(get-configlist (get-configvalue $config 'dep-ports','android','add') 'dep-ports.android.add') `
                                     $android 'dep-ports.android.add') +
                               @(& $with_features $common $android 'dep-ports.common')

    $lists.HOST_DEP_PORTS = @(& $with_features @(get-configlist (get-configvalue $config 'host-dep-ports') 'host-dep-ports') `
                                  $desktop 'host-dep-ports')

    # The specs get-depports swaps in for a target's triplets, a target to a
    # port name to its spec.
    $lists.TARGET_SPECS = @{}

    foreach ($t in @($per_target.keys)) {
        $lists.TARGET_SPECS[$t] = @{}

        foreach ($name in @($per_target[$t].keys)) {
            $features = @($per_target[$t][$name])
            $lists.TARGET_SPECS[$t][$name] = $(if ($features) { "$name[$($features -join ',')]" } else { $name })
        }
    }

    # Qt's, which the module has always kept on their own.
    $lists.COMMON_QT_FEATURES  = @(get-configlist (get-configvalue $port_features 'qtbase','common') 'port-features.qtbase.common')
    $lists.QT_FEATURES         = @($desktop['qtbase'])
    $lists.ANDROID_QT_FEATURES = @($android['qtbase'])

    # The ports each target's triplets go without, a target to port names.
    $lists.SKIP_PORTS = @{}

    $skip = get-configvalue $config 'skip-ports'

    foreach ($t in @(if ($skip) { $skip.keys })) {
        if ($t -ne 'android' -and -not $lists.TARGETS.contains($t)) {
            throw "builder.yml: skip-ports names $t, which is not android or a target: $(@($lists.TARGETS.keys) -join ', ')"
        }

        $lists.SKIP_PORTS[$t] = @(get-configlist $skip[$t] "skip-ports.$t")
    }

    $lists.DEP_PORT_NAMES         = @($lists.DEP_PORTS)         -replace '\[[^\]]+\]',''
    $lists.ANDROID_DEP_PORT_NAMES = @($lists.ANDROID_DEP_PORTS) -replace '\[[^\]]+\]',''
    $lists.HOST_DEP_PORT_NAMES    = @($lists.HOST_DEP_PORTS)    -replace '\[[^\]]+\]',''

    # Every port name any list can name, for validating --packages/--skip-packages.
    $lists.ALL_DEP_PORT_NAMES = @(@($lists.DEP_PORT_NAMES) + @($lists.ANDROID_DEP_PORT_NAMES) +
                                  @($lists.HOST_DEP_PORT_NAMES) | select-object -unique)

    # Linux builds its native triplet only; see the note in builder.yml.
    $triplets = @(get-configlist (get-configvalue $config 'triplets',$platform) "triplets.$platform")

    if ($platform -eq 'linux') { $triplets = @($triplets | ?{ $_ -match "^$arch-" }) }

    if (-not $triplets) { throw "builder.yml: triplets.$platform has no triplet for $arch" }

    $lists.TRIPLETS         = $triplets
    $lists.ANDROID_TRIPLETS = @(get-configlist (get-configvalue $config 'android-triplets') 'android-triplets')
    $lists.TOOLKITS         = @(get-configlist (get-configvalue $config 'msvc-toolkits') 'msvc-toolkits')

    # The triplets that can host a build on this platform: the plain OS ones,
    # with neither -static nor mingw, which are the triplets vcpkg builds host
    # tools for. On Windows that is every architecture's own machine --
    # x64-windows, x86-windows, arm64-windows -- and not only the one this
    # builder happens to run on, since an Android build can be hosted on any of
    # them.
    $lists.HOST_TRIPLETS = @($triplets | ?{ $_ -match '^[^-]+-(windows|linux|osx)$' })

    # The primary triplet, or the host's own where this builder does not build
    # the one named.
    $primary = "$(get-configvalue $config 'primary-triplet',$platform)"

    if (-not $primary -or $primary -notin $triplets) {
        $primary = "$arch-$(@{ windows = 'windows'; linux = 'linux'; macos = 'osx' }[$platform])"
    }

    $lists.PRIMARY_TRIPLET = $primary

    # The overlays by name; the first is the one the builds use.
    $lists.OVERLAYS = get-overlayconfig (get-configvalue $config 'overlay-ports')

    $lists.OVERLAY_PORTS = @($lists.OVERLAYS.values)[0]

    $lists.MASTER_OVERLAY_PORTS = @(get-masteroverlayconfig (get-configvalue $config 'master-overlay-ports') $lists.OVERLAYS)

    # 0, or the key left out, is no limit.
    $jobs = get-configvalue $config 'build-jobs'

    $lists.BUILD_JOBS = [ordered]@{}

    foreach ($run in 'daily','nightly') {
        $value = $(if ($jobs) { $jobs[$run] })

        if ($null -eq $value -or "$value" -eq '') { $lists.BUILD_JOBS[$run] = 0; continue }

        if ("$value" -notmatch '^\d+$') {
            throw "builder.yml: build-jobs.$run has to be a whole number of jobs, 0 for no limit, not '$value'"
        }

        $lists.BUILD_JOBS[$run] = [int]"$value"
    }

    $fixer = get-configvalue $config 'port-fixer'

    $lists.PORT_FIXER = [PSCustomObject]@{
        Command        = $(if ($fixer -and $fixer['command']) { "$($fixer['command'])" } else { 'claude' })
        Attempts       = $(if ($fixer -and $null -ne $fixer['attempts']) { [int]$fixer['attempts'] } else { 3 })
        TimeoutMinutes = $(if ($fixer -and $fixer['timeout-minutes']) { [double]$fixer['timeout-minutes'] } else { 240 })
        Model          = $(if ($fixer -and $fixer['model']) { "$($fixer['model'])" } else { '' })
    }

    $lists
}

# targets, as an ordered name -> triplet patterns, each pattern checked.
function get-targetconfig($targets) {
    $checked = [ordered]@{}

    foreach ($name in @(if ($targets) { $targets.keys })) {
        if ($name -eq 'android') {
            throw 'builder.yml: android is a target already, the cross target; give targets another name'
        }

        $patterns = @(get-configlist $targets[$name] "targets.$name")

        if (-not $patterns) { throw "builder.yml: targets.$name names no triplets" }

        foreach ($pattern in $patterns) {
            try   { [void][regex]::new($pattern) }
            catch { throw "builder.yml: targets.$name has $pattern, which is not a valid regex: $($_.exception.message)" }
        }

        $checked[$name] = $patterns
    }

    $checked
}

# The targets a triplet is in, in builder.yml's order: android for an Android
# triplet, and every target one of whose patterns it matches.
function get-triplettargets([alias('t')][string]$triplet) {
    if ($triplet -match '-android$') { 'android' }

    foreach ($name in @($script:TARGETS.keys)) {
        if (@($script:TARGETS[$name] | ?{ $triplet -match $_ })) { $name }
    }
}

# overlay-ports, as an ordered name -> directory, the directories resolved.
function get-overlayconfig($entries) {
    if ($null -eq $entries -or $entries -is [System.Collections.IDictionary] -or $entries -is [string]) {
        throw 'builder.yml: overlay-ports has to be a list of overlays, each with a name and a directory-path'
    }

    $overlays = [ordered]@{}
    $i        = 0

    foreach ($entry in $entries) {
        $where = "overlay-ports[$i]"

        assert-configkeys $entry $where 'overlay-ports[]'

        foreach ($required in 'name','directory-path') {
            if (-not $entry[$required]) { throw "builder.yml: $where has no $required" }
        }

        $name = "$($entry['name'])"

        if ($overlays.contains($name)) { throw "builder.yml: overlay-ports names $name twice" }

        $overlays[$name] = resolve-configpath "$($entry['directory-path'])"

        $i++
    }

    if (-not $overlays.count) { throw 'builder.yml: overlay-ports is empty' }

    $overlays
}

# The master-overlay-ports entries, checked and with their paths resolved.
function get-masteroverlayconfig($entries, $overlays) {
    if ($null -eq $entries) { return }

    if ($entries -is [System.Collections.IDictionary] -or $entries -is [string]) {
        throw 'builder.yml: master-overlay-ports has to be a list of ports'
    }

    $i = 0

    foreach ($entry in $entries) {
        $where = "master-overlay-ports[$i]"

        assert-configkeys $entry $where 'master-overlay-ports[]'

        foreach ($required in 'port','upstream','branch','ref-var','sha512-var') {
            if (-not $entry[$required]) { throw "builder.yml: $where has no $required" }
        }

        if ("$($entry['upstream'])" -notmatch '^https://github\.com/[^/]+/[^/]+?(\.git)?/?$') {
            throw "builder.yml: $where.upstream has to be a https://github.com/<owner>/<repo> URL"
        }

        $submodules = @()
        $j = 0

        foreach ($sub in @($entry['submodules'] | ?{ $null -ne $_ })) {
            $sub_where = "$where.submodules[$j]"

            assert-configkeys $sub $sub_where 'submodules[]'

            foreach ($required in 'path','upstream','ref-var','sha512-var') {
                if (-not $sub[$required]) { throw "builder.yml: $sub_where has no $required" }
            }

            if ("$($sub['upstream'])" -notmatch '^https://github\.com/[^/]+/[^/]+?(\.git)?/?$') {
                throw "builder.yml: $sub_where.upstream has to be a https://github.com/<owner>/<repo> URL"
            }

            $submodules += [PSCustomObject]@{
                Path      = "$($sub['path'])"
                Upstream  = "$($sub['upstream'])" -replace '(\.git)?/?$',''
                RefVar    = "$($sub['ref-var'])"
                Sha512Var = "$($sub['sha512-var'])"
            }

            $j++
        }

        $overlay = @($overlays.values)[0]

        if ($entry['overlay']) {
            if (-not $overlays.contains("$($entry['overlay'])")) {
                throw "builder.yml: $where.overlay names $($entry['overlay']), which is not in overlay-ports"
            }

            $overlay = $overlays["$($entry['overlay'])"]
        }

        $version = $entry['version']

        if ($null -ne $version) {
            assert-configkeys $version "$where.version" 'version'

            if (-not $version['file'] -or -not $version['pattern']) {
                throw "builder.yml: $where.version needs both file and pattern"
            }

            try   { [void][regex]::new("$($version['pattern'])") }
            catch { throw "builder.yml: $where.version.pattern is not a valid regex: $($_.exception.message)" }
        }

        [PSCustomObject]@{
            Port           = "$($entry['port'])"
            Overlay        = $overlay
            Upstream       = "$($entry['upstream'])" -replace '(\.git)?/?$',''
            Branch         = "$($entry['branch'])"
            RefVar         = "$($entry['ref-var'])"
            Sha512Var      = "$($entry['sha512-var'])"
            Submodules     = $submodules
            VersionFile    = $(if ($version) { "$($version['file'])" })
            VersionPattern = $(if ($version) { "$($version['pattern'])" })
            Spec           = $(if ($entry['spec']) { "$($entry['spec'])" })
        }

        $i++
    }
}

# local-build.yml is read from beside it; see read-builderconfig.
$BUILDER_CONFIG_PATH = $(if ($env:VBAM_BUILDER_CONFIG) { $env:VBAM_BUILDER_CONFIG } else { join-path $PSScriptRoot 'builder.yml' })

$BUILDER_CONFIG = read-builderconfig $BUILDER_CONFIG_PATH

$builder_lists = get-builderlists $BUILDER_CONFIG

# Every list in it as the $script: variable the module has always had. The
# loop variable is a name no function uses, since it stays at script scope for
# them to read by mistake; see the note at the top of the file.
foreach ($builder_list_name in @($builder_lists.keys)) {
    set-variable -scope script -name $builder_list_name -value $builder_lists[$builder_list_name]
}

remove-variable builder_lists, builder_list_name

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
# On Linux and macOS the reason is space rather than Defender: /tmp is a tmpfs
# in RAM on posixsh.org, with systemd's per-user quota of 80% of it, and the
# daily's staging alone reaches 6.5 GB. The Android daily of 2026-12-09 failed
# to pack x86-android on "Disk quota exceeded" there, and starved the host's
# VMs of memory. Only TEMP and TMP move. The run locks do not follow them:
# get-lockdir keeps those where every other run, manual or scheduled, looks for
# them.
#
# Called at the top of a build script rather than when the module loads, so
# that an interactive session importing the module keeps its own TEMP.
function set-buildtemp {
    $dir = join-path $script:REPOS_ROOT '.tmp'

    if (-not (test-path $dir)) { ni -it dir $dir -force | out-null }

    $env:TEMP = $env:TMP = (resolve-path $dir).providerpath
}

# Limit the compile jobs this run starts to what builder.yml's build-jobs
# gives $run, daily or nightly, by setting VCPKG_MAX_CONCURRENCY for it and
# everything it starts. Returns the limit, 0 for none, for the nightly to give
# ninja as well.
#
# Called at the top of a build script, before the first enter-buildenv: on
# Windows that saves the environment the build is restored to, and a variable
# set after it would not survive the first restore. Not when the module loads,
# so that an interactive session keeps whatever it has.
function set-buildjobs([validateset('daily','nightly')][string]$run) {
    $jobs = $script:BUILD_JOBS[$run]

    if ($jobs -gt 0) { $env:VCPKG_MAX_CONCURRENCY = "$jobs" }

    $jobs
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

# No vcpkg telemetry. Each vcpkg command starts a detached
# `vcpkg z-upload-metrics` on its way out, and that child inherits the open
# installed/vcpkg/vcpkg-running.lock and keeps holding it until the upload is
# done. So the run's next vcpkg command waits on the lock -- every command of
# every daily did, a moment at a time -- and when an upload is slow it gives up
# with "failed to take lock, another vcpkg may be running against the same
# directory" and the port fails: 2 of them on 2026-12-20 and 13 on 12-23 on
# the Intel Mac mini, with nothing else running vcpkg there.
$env:VCPKG_DISABLE_METRICS = '1'

# The overlay repo, used on every platform. $OVERLAY_PORTS is builder.yml's
# overlay-ports.
if (-not $env:VCPKG_OVERLAY_PORTS) {
    $env:VCPKG_OVERLAY_PORTS = $OVERLAY_PORTS
}

# The overlay's triplets directory holds the Android triplets: riscv64-android,
# which vcpkg itself has no triplet for, and the other four, which turn off C++
# module scanning that CMake 4.5 gets wrong for the NDK.  On Windows enter-buildenv points VCPKG_OVERLAY_TRIPLETS at a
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

            # Without NoDefaultCurrentDirectoryInExePath. VsDevCmd.bat cds into
            # the Visual Studio Installer directory and runs vswhere.exe from
            # there by bare name, which that variable forbids, so with it set
            # vcvarsall prints "'vswhere.exe' is not recognized" -- on stderr,
            # which the scripts' erroractionpreference makes fatal. Claude Code
            # sets it in the shells it runs commands in, so this is what the
            # port fixer's test builds died on, and the variable's own value
            # comes back for everything else once cmd has run.
            $saved_nodefault = $env:NoDefaultCurrentDirectoryInExePath
            $env:NoDefaultCurrentDirectoryInExePath = $null

            try {
                $output = cmd /c "`"$script:vcvarsall`" $($vcvars_args -join ' ') && set" 2>&1
            }
            finally {
                $env:NoDefaultCurrentDirectoryInExePath = $saved_nodefault
            }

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

    join-path (get-lockdir) "vbam-$kind-$hash.lock"
}

# The directory the run locks live in: the same one for every run, whatever
# TEMP it has.
#
# GetTempPath() alone is not that on Windows, where it reads TMP, and
# set-buildtemp moves TMP into the source tree for a build run and not for
# update-repos. From 2026-12-01 to 2026-12-23 the daily and the nightly took
# their locks under C:\source\repos\.tmp and update-repos looked for them in
# AppData\Local\Temp, so the hourly pull never once skipped a tree a run was
# building out of, and on 12-20 it raced the daily's pull of vcpkg-overlay into
# "Cannot rebase onto multiple branches". The TEMP saved in the user's
# environment is what every process of this user starts with, and nothing a
# run sets for itself changes it. Elsewhere there is no such thing, and
# GetTempPath() reads TMPDIR, which set-buildtemp leaves alone.
function get-lockdir {
    if ($iswindows -or $env:OS -eq 'Windows_NT') {
	$saved = [Environment]::GetEnvironmentVariable('TEMP', 'User')

	if ($saved) {
	    $saved = [Environment]::ExpandEnvironmentVariables($saved)

	    if (test-path -pathtype container $saved) { return $saved }
	}
    }

    [IO.Path]::GetTempPath()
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

# Empty what vcpkg leaves behind in a tree once its builds are done: the build
# directories under buildtrees and the staged packages under packages.
#
# Nothing reads either after a build. The packages are packed from installed/,
# and the one thing kept from buildtrees, a failed build's logs, is copied out by
# save-buildlogs in the run that failed. Left alone they came to 285 GB across
# the two trees here on 2026-12-26 -- qtbase alone 62 GB, a debug and a release
# tree for each triplet -- against 89 GB free.
#
# The log files at the top of each buildtrees/<port> stay: they are small, and
# they are what says how the last build of that port went.
#
# Only for a tree nothing is building in. The caller holds that tree's "inuse"
# lock, or has found it free; a build directory removed under a running build
# takes the build with it.
#
# Returns the gigabytes freed.
function clear-vcpkgscratch([string]$root) {
    $erroractionpreference = 'continue'

    $before = get-freespace $root
    $dirs   = @()

    $buildtrees = join-path $root 'buildtrees'

    if (test-path $buildtrees) {
	$dirs += @(gci $buildtrees -directory -force -ea ignore | %{ gci $_.FullName -directory -force -ea ignore })
    }

    $packages = join-path $root 'packages'

    if (test-path $packages) {
	$dirs += @(gci $packages -directory -force -ea ignore)
    }

    foreach ($dir in $dirs) {
	if ($iswindows -or $env:OS -eq 'Windows_NT') {
	    # rd rather than remove-item: several times faster over a Qt build
	    # tree, and with the \\?\ prefix it gets past MAX_PATH, which the
	    # wxWidgets and Qt build trees do not stay under.
	    cmd /c "rd /s /q `"\\?\$($dir.FullName)`"" 2>&1 | out-null
	}
	else {
	    /bin/rm -rf $dir.FullName 2>&1 | out-null
	}
    }

    $after = get-freespace $root

    if ($null -eq $before -or $null -eq $after) { return 0 }

    [math]::Max(0, [math]::Round($after - $before, 1))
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
# the host's own, and then each target the triplet is in -- see targets in
# builder.yml -- swaps in its features and takes out its skip-ports: XP
# without libusb or Qt, the Windows triplets other than XP's and macOS without
# curl. Callers pass the triplet object or its name. Why each of those is what
# it is, is in builder.yml.
#
# The XP list has to agree with the emulator's own CMakeLists, which drops the
# same things for the same triplet, from VBAM_TARGET_WINXP: this list is what
# the builder pre-builds and publishes, and that one is what a build asks vcpkg
# for.
function get-depports([alias('t')][string]$triplet = '') {
    $ports = $(if ($triplet -match '-android$') { $script:ANDROID_DEP_PORTS } else { $script:DEP_PORTS })

    foreach ($target in @(get-triplettargets $triplet)) {
        if ($script:TARGET_SPECS.contains($target)) {
            $ports = set-portspecs $ports $script:TARGET_SPECS[$target]
        }

        # Matched on the port name alone: the list holds specs, and an entry
        # may carry a feature set -- qtbase does -- which would never equal one.
        if ($script:SKIP_PORTS[$target]) {
            $ports = @($ports | ?{ ($_ -replace '\[[^\]]+\]','') -notin $script:SKIP_PORTS[$target] })
        }
    }

    @($ports)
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

    # riscv64-android has no triplet in vcpkg itself, only in the overlay, the
    # overlay overrides vcpkg's other Android triplets, and on Windows VCPKG_OVERLAY_TRIPLETS points at the per-toolkit directory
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

# ── master overlay ports ────────────────────────────────────────────
#
# An overlay port pinned to a commit on an upstream branch -- wxwidgets, at
# wxWidgets master -- moved to that branch's current commit by every daily,
# tried on the primary triplet before it is published, and handed to Claude
# Code to fix when that build fails. builder.yml's master-overlay-ports says
# which ports and where their pins are.
#
# Everything here that prints does it with write-host, because the callers keep
# what these functions return -- a status, a build result -- and plain output
# would land in that instead of in the log. The scheduled tasks redirect every
# stream, write-host's included, so the log has all of it either way.

# git, with what it says sent to the log rather than returned.
function invoke-gitlog {
    invoke-git @args | %{ write-host $_ }
}

# set-content ends lines the way the platform does, so a Windows builder
# rewriting a port file turns every line of it CRLF: the whole file reads as
# changed, and the overlay ends up carrying both endings depending on which
# builder got to the update first. Write LF whatever the platform, which is
# what the overlay's files are.
#
# The path is resolved against PowerShell's location, which .NET does not
# know about, and need not exist yet.
function set-contentlf([string]$path, [string[]]$lines) {
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)

    [io.file]::WriteAllText($full, (($lines -join "`n") + "`n"))
}

# The value in a `set(NAME value)` line of a portfile, or $null.
function get-cmakevar([string[]]$lines, [string]$name) {
    foreach ($line in $lines) {
        if ($line -match ('^\s*set\(' + [regex]::escape($name) + '\s+([^\s)]+)\s*\)')) { return $matches[1] }
    }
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

# A port's vcpkg.json with its version moved on: "version" is <upstream>-<n>,
# n starting again at 1 when the upstream version changes and counting up
# otherwise, so every update is a new version. With no upstream version -- none
# configured, or none read -- the one there is kept and n still counts up. Only
# the first "version" key is touched, which in a port's manifest is the port's
# own.
function update-portversion([string[]]$lines, [string]$upstream_version) {
    $done = $false

    @($lines | %{
        if (-not $done -and $_ -match '^(\s*"version"\s*:\s*")([^"-]+)-(\d+)(".*)$') {
            $done    = $true
            $version = $(if ($upstream_version) { $upstream_version } else { $matches[2] })
            $n       = $(if ($matches[2] -ne $version) { 1 } else { [int]$matches[3] + 1 })

            $matches[1] + $version + '-' + $n + $matches[4]
        }
        else { $_ }
    })
}

# The owner/repo of a GitHub URL.
function get-githubrepo([string]$url) {
    if ($url -match '^https://github\.com/([^/]+/[^/]+?)(\.git)?/?$') { $matches[1] }
}

# The commit a branch of an upstream repository is at, or $null.
#
# Which commit, rather than what <branch>.tar.gz happens to contain. The archive
# of a branch is regenerated for whatever that branch points at when it is asked
# for, so a SHA512 taken here was only true until the next commit landed
# upstream -- and the port is not built until hours later. On 2026-09-28 master
# moved in between and every triplet failed on "download had an unexpected
# hash" before a single file was compiled. The archive of a commit is the same
# bytes every time, so pinning the port to one makes the pair it records stay
# true.
#
# ls-remote rather than the API: no token, no rate limit, and git is already
# here. --heads keeps a tag of the same name out of it.
function get-upstreamhead([string]$upstream, [string]$branch) {
    $sha = @(invoke-git ls-remote --heads "$upstream.git" $branch |
             %{ ($_ -split '\s+')[0] } | ?{ $_ -match '^[0-9a-f]{40}$' })

    if ($lastexitcode -ne 0 -or -not $sha) { return $null }

    $sha[0]
}

# The commit an upstream commit records for one of its submodules, or $null.
#
# The submodule is a gitlink, so the source archive has an empty directory
# where it should be and the commit lives only in the tree. ls-remote cannot
# read a tree, so this asks the API, which answers for a public repository
# without a token.
function get-submodulesha([string]$upstream, [string]$sha, [string]$path) {
    $url = "https://api.github.com/repos/$(get-githubrepo $upstream)/contents/$path" + "?ref=$sha"

    try {
        $info = (iwr -usebasicparsing $url).content | convertfrom-json
    }
    catch {
        write-warning "could not read $path at ${sha}: $($_.exception.message)"
        return $null
    }

    if ($info.type -ne 'submodule' -or $info.sha -notmatch '^[0-9a-f]{40}$') {
        write-warning "$path at $sha is not a submodule pointer"
        return $null
    }

    $info.sha
}

# The SHA512 of an upstream commit's source archive, which is what vcpkg checks
# the download against; $null if it could not be fetched.
#
# Not curl: Windows PowerShell aliases that to invoke-webrequest, which has no
# -LO, so this died on a parameter it never saw the moment the scheduled tasks
# moved off pwsh. invoke-webrequest is the one spelling both shells agree on.
# An absolute path, since -outfile resolves against the process directory and
# not the PowerShell one.
function get-archivesha512([string]$upstream, [string]$sha, [string]$dir) {
    ni -it dir $dir -force -ea ignore | out-null

    $file = join-path (convert-path $dir) "$sha.tar.gz"

    try {
        iwr -usebasicparsing "$upstream/archive/$sha.tar.gz" -outfile $file

        (get-filehash -a sha512 $file).hash.tolower()
    }
    catch {
        write-warning "could not download $upstream/archive/$sha.tar.gz: $($_.exception.message)"
        $null
    }
    finally {
        ri $file -force -ea ignore
    }
}

# The version upstream gives at a commit: the first group of the pattern,
# matched against the file at that commit. Read at the pinned commit, not at
# the branch, or the version recorded can be one from a commit the port does
# not build. $null if it could not be read.
function get-upstreamversion([string]$upstream, [string]$sha, [string]$file, [string]$pattern) {
    $url = "https://raw.githubusercontent.com/$(get-githubrepo $upstream)/$sha/$file"

    try {
        $content = (iwr -usebasicparsing $url).content
    }
    catch {
        write-warning "could not read $url`: $($_.exception.message)"
        return $null
    }

    $match = [regex]::match("$content", $pattern)

    if ($match.success -and $match.groups.count -gt 1 -and $match.groups[1].value) { $match.groups[1].value }
}

# Where a master overlay port's update is worked on: the worktree it is made
# in, the test build's trees and logs, and what the fixer is given and says.
# Under TEMP, which set-buildtemp keeps inside the tree Defender leaves alone.
# Short, because the test build's buildtrees go under it and wxWidgets' paths
# are long already.
function get-masterportdir([string]$port) {
    join-path ([IO.Path]::GetFullPath($env:TEMP)) "mp-$port"
}

# The spec the port is tried with on a triplet: builder.yml's, else what that
# triplet's list asks for, else the port bare.
function get-masterportspec($entry, [string]$triplet) {
    if ($entry.Spec) { return $entry.Spec }

    $spec = @(@(get-depports $triplet) + @(get-hostdepports $triplet) |
              ?{ ($_ -replace '\[[^\]]+\]','') -eq $entry.Port }) | select-object -first 1

    if ($spec) { $spec } else { $entry.Port }
}

# Build a port out of an overlay on one triplet, against what is already
# installed for that triplet, and say whether it built.
#
# vcpkg install, never with --recurse: without it vcpkg will not take out and
# rebuild a package already installed, so the port is the one package it can
# build and nothing it depends on is touched. A dry run first says whether it
# would build anything but the port. If it would, the tree is missing what the
# port builds on -- a builder that has not built the triplet yet -- which is
# nothing a change to the port could fix, and is reported as DepsMissing
# rather than built.
#
# Where it installs is the difference between the two ways this is used.
#
# -intree installs into the tree itself, the port taken out of it first:
# update-masteroverlayport's builds, so that the update that passes is the
# package the tree has and the daily, finding it current, does not build it
# again. Under the tree's "inuse" lock, which a nightly building out of the
# tree holds, so a build does not watch the port vanish from under it. A build
# that fails leaves the tree without the port, and the daily's own install puts
# back whatever the overlay then pins.
#
# Without it -- the fixer's builds, through test-overlay-port.ps1 -- it
# installs into an install root of its own made from the tree's (see
# new-testinstallroot), and the tree is left exactly as it was found, however
# many tries a fix takes.
#
# A binary cache would have let the second kind be restored into the tree
# instead, but the trees have no ABIs to key one on: the daily installs with
# --no-binarycaching, which records none, and wxwidgets and most of what it
# builds on have none.
#
# The buildtrees and packages go under the port's own directory either way,
# where a failed build's logs stay for the fixer instead of colliding with the
# daily building the same port later.
#
# The overlay is swapped in through VCPKG_OVERLAY_PORTS only after
# enter-buildenv, which points the overlay triplets at the main overlay's
# triplet directories by way of that variable. The default toolkit's tree:
# that is the one a triplet without a toolkit asked for builds in.
#
# -noupdate leaves the vcpkg and overlay checkouts alone, which enter-buildenv
# otherwise pulls on its first call in a process. That is for the helper script
# the fixer runs, a process of its own each time, under a daily that has
# already pulled them.
#
# Returns Success, the log of vcpkg's output, and where vcpkg's own logs are.
function test-overlayport {
    param(
        [parameter(mandatory)][string]$port,
        [parameter(mandatory)][string]$overlay,
        [string]$triplet = $script:PRIMARY_TRIPLET,
        [string]$spec,
        [string]$work_dir,
        [string]$log,
        [switch]$intree,
        [switch]$noupdate
    )

    if (-not $spec)     { $spec     = get-masterportspec ([PSCustomObject]@{ Port = $port; Spec = $null }) $triplet }
    if (-not $work_dir) { $work_dir = get-masterportdir $port }

    $work_dir = [IO.Path]::GetFullPath($work_dir)

    ni -it dir $work_dir -force -ea ignore | out-null

    $buildtrees = join-path $work_dir 'buildtrees'
    $packages   = join-path $work_dir 'packages'
    $scratch    = join-path $work_dir 'installed'

    if (-not $log) { $log = join-path $work_dir 'build.log' }

    $log = [IO.Path]::GetFullPath($log)

    # A fresh start each time: the logs left in buildtrees are what the fixer
    # reads, and one left over from an earlier build would be read as this one.
    foreach ($dir in $buildtrees, $packages, $scratch) {
        if (test-path $dir) { ri -r -fo $dir -ea ignore }
    }

    $saved_overlay = $env:VCPKG_OVERLAY_PORTS
    $ok            = $false
    $deps_missing  = $false
    $lines         = @()
    $lock          = $null

    try {
        if ($noupdate) { $script:updated_toolkits[''] = $true }

        # What it prints -- the pulls -- to the log, not into what this
        # returns.
        enter-buildenv $triplet '' | %{ write-host $_ }

        $env:VCPKG_OVERLAY_PORTS = $overlay

        $host_triplet = get-hosttriplet

        $common = @('--triplet', $triplet, '--host-triplet', $host_triplet, '--allow-unsupported',
                    "--x-buildtrees-root=$buildtrees", "--x-packages-root=$packages")

        if ($intree) {
            $lock = lock-git $env:VCPKG_ROOT -kind 'inuse'
        }
        else {
            new-testinstallroot -from (join-path $env:VCPKG_ROOT 'installed') -to $scratch `
                -triplets @($triplet, $host_triplet) -port $port -triplet $triplet

            $common += "--x-install-root=$scratch"
        }

        # With the port still in the tree, the plan for an -intree build is of
        # what else is missing, which is the question.
        $plan  = @(invoke-vcpkg install $spec @common --dry-run 2>&1 | %{ "$_" })
        $extra = @(get-plannedbuilds $plan | ?{ $_ -ne $port })

        if ($extra) {
            $deps_missing = $true
            $lines        = @($plan)

            write-host ("INFO: $triplet does not have what $port builds on installed: building $spec " +
                        "here would build $($extra -join ', ') too.")
        }
        else {
            if ($intree) {
                write-host "INFO: taking ${port}:$triplet out of $env:VCPKG_ROOT to install the update in its place."

                invoke-vcpkg remove "${port}:$triplet" 2>&1 | %{ write-host "$_" }

                # Something installed depends on it, and without --recurse
                # vcpkg will not take it out. Installing over it would find it
                # installed and build nothing, so build where it is not: the
                # daily rebuilds it, and what depends on it, in the tree.
                if ($lastexitcode -ne 0) {
                    write-host "INFO: ${port}:$triplet could not be taken out of the tree; building it apart instead."

                    $intree = $false

                    unlock-git $lock
                    $lock = $null

                    new-testinstallroot -from (join-path $env:VCPKG_ROOT 'installed') -to $scratch `
                        -triplets @($triplet, $host_triplet) -port $port -triplet $triplet

                    $common += "--x-install-root=$scratch"
                }
            }

            write-host ("INFO: building $spec for $triplet from $overlay into " +
                        "$(if ($intree) { $env:VCPKG_ROOT } else { $scratch }); output in $log")

            # Into the log as it goes, not only at the end: a build is long,
            # and one that hangs should say how far it got.
            $lines = @(invoke-vcpkg install $spec @common 2>&1 | %{ $line = "$_"; write-host $line; $line })

            $ok = $lastexitcode -eq 0
        }

        [IO.File]::WriteAllLines($log, [string[]]$lines)
    }
    finally {
        unlock-git $lock

        $env:VCPKG_OVERLAY_PORTS = $saved_overlay

        exit-buildenv

        # Links into the real tree and a copy of its database, of no use to
        # anyone once the build is over.
        if (test-path $scratch) { ri -r -fo $scratch -ea ignore }
    }

    write-host "INFO: $spec for $triplet $(if ($ok) { 'built' } elseif ($deps_missing) { 'was not built' } else { 'failed to build' })."

    [PSCustomObject]@{
        Success     = $ok
        DepsMissing = $deps_missing
        Spec        = $spec
        Triplet     = $triplet
        Log         = $log
        BuildTrees  = join-path $buildtrees $port
    }
}

# The ports an install plan says it will build, by name, out of
#
#     The following packages will be built and installed:
#         wxwidgets[core]:x64-windows-static@3.9.0-4#18 -- C:\...\wxwidgets
#       * zlib:x64-windows-static@1.3.1
#
# and nothing a plan says about packages already installed.
function get-plannedbuilds([string[]]$lines) {
    $in_built = $false

    foreach ($line in $lines) {
        if ($line -match '^The following packages will be (re)?built and installed:') { $in_built = $true; continue }

        if ($in_built) {
            if ($line -match '^\s+\*?\s*([^\s\[:*]+)(\[[^\]]*\])?:\S+') { $matches[1]; continue }

            $in_built = $false
        }
    }
}

# An install root for a test build: the tree's own, without the port.
#
# A copy of the tree's database -- installed/vcpkg, a few megabytes -- and hard
# links to every file installed for the triplets the build reads, the target
# and the host, so it takes seconds rather than copying gigabytes. Then the port
# is removed from it, which is what vcpkg build needs and what keeps the old
# port's headers out of the new one's way. Removing unlinks the link and leaves
# the tree's own file alone, and nothing else vcpkg does to an install root
# writes into a file it did not make; the database, which it rewrites, is the
# one thing copied.
#
# Where the filesystem has no hard links, the files are copied instead.
function new-testinstallroot {
    param(
        [parameter(mandatory)][string]$from,
        [parameter(mandatory)][string]$to,
        [string[]]$triplets,
        [string]$port,
        [string]$triplet
    )

    $seps = [char[]]@('/', '\')
    $from = [IO.Path]::GetFullPath($from).TrimEnd($seps)
    $to   = [IO.Path]::GetFullPath($to).TrimEnd($seps)

    # The clearing and the remove below must never reach the tree itself:
    # neither the same directory nor one inside the other.
    $sep = [IO.Path]::DirectorySeparatorChar

    if ($to -ieq $from -or "$to$sep".StartsWith("$from$sep", 'OrdinalIgnoreCase') -or
                           "$from$sep".StartsWith("$to$sep", 'OrdinalIgnoreCase')) {
        throw "new-testinstallroot: $to is the tree's own install root, or overlaps it"
    }

    if (test-path $to) { ri -r -fo $to }

    ni -it dir $to -force | out-null

    if (test-path (join-path $from 'vcpkg')) {
        copy-item -recurse (join-path $from 'vcpkg') $to
    }

    foreach ($t in @($triplets | ?{ $_ } | select-object -unique)) {
        $src = join-path $from $t

        if (-not (test-path $src)) { continue }

        $src = (resolve-path $src).providerpath

        foreach ($file in [IO.Directory]::GetFiles($src, '*', 'AllDirectories')) {
            $target = join-path (join-path $to $t) $file.Substring($src.Length + 1)
            $dir    = [IO.Path]::GetDirectoryName($target)

            if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }

            try   { new-item -itemtype hardlink -path $target -value $file -ea stop | out-null }
            catch { [IO.File]::Copy($file, $target) }
        }
    }

    if ($port -and $triplet) {
        $lines = @(invoke-vcpkg remove "${port}:$triplet" --recurse "--x-install-root=$to" 2>&1 | %{ "$_" })

        if ($lastexitcode -ne 0) { $lines | %{ write-host $_ } }
    }
}

# Where the fixer's command is, or $null: on PATH, or else in ~/.local/bin,
# which is where Claude Code's own installer puts claude on every platform. A
# shell profile is what usually puts that directory on PATH, and the scheduled
# tasks run without one -- the daily found no claude there while every prompt
# did.
function get-fixercommand($fixer) {
    $found = @(get-command $fixer.Command -commandtype application -ea ignore)[0]

    if ($found) { return $found.source }

    $home_dir = $(if ($env:HOME) { $env:HOME } else { $env:USERPROFILE })

    if (-not $home_dir -or [IO.Path]::IsPathRooted($fixer.Command)) { return $null }

    foreach ($name in @($fixer.Command) + @(if ($iswindows) { "$($fixer.Command).exe", "$($fixer.Command).cmd" })) {
        $candidate = join-path (join-path $home_dir '.local/bin') $name

        if (test-path $candidate -pathtype leaf) { return (resolve-path $candidate).providerpath }
    }

    $null
}

# What the fixer is told. Everything it needs is in here: it starts with no
# memory of anything, and nobody is there to answer a question.
function get-portfixerprompt {
    param(
        [parameter(mandatory)]$entry,
        [parameter(mandatory)][string]$worktree,
        [parameter(mandatory)]$result,
        [string]$old_sha,
        [string]$new_sha,
        [string]$remote = 'origin',
        [string]$branch = 'master',
        [int]$attempt = 1,
        [int]$attempts = 1
    )

    $shell  = (get-process -id $PID).path
    $script = join-path $PSScriptRoot 'test-overlay-port.ps1'
    $port   = $entry.Port

    $build = "& `"$shell`" -noprofile -executionpolicy bypass -file `"$script`" -port $port " +
             "-overlay `"$worktree`" -triplet $($result.Triplet) -spec `"$($result.Spec)`""

    $earlier = $(if ($attempt -gt 1) {
        "`nEarlier attempts at this did not leave a passing build. What they committed is in the history; " +
        "keep what is right in it and fix the rest.`n"
    })

    @"
You are running unattended on a build machine, started by the daily vcpkg builder, to fix the vcpkg overlay port ``$port``, which no longer builds. Nobody is watching: do not ask questions. Fix it, or end by explaining why you could not.

## What changed

The builder moved ``$port`` from $($entry.Upstream) $($entry.Branch) commit $old_sha to $new_sha. The upstream changes are at $($entry.Upstream)/compare/$old_sha...$new_sha. That update is the last commit in this repository; keep it.

## Where

The current directory, $worktree, is a git worktree of the overlay repository $($entry.Overlay), detached at that commit. The port is in ``$port/``. Change what the port needs -- its patches, portfile.cmake, vcpkg.json -- and nothing outside ``$port/`` unless the fix really needs it. A patch that no longer applies, or that upstream has made unnecessary, is the usual cause: rework it against the new upstream source, keeping what it is for, in the same format as the port's other patch files. Upstream's source at the new commit is under $($result.BuildTrees) once a build has extracted it, and on GitHub.

## The failed build

$($result.Spec) for $($result.Triplet). vcpkg's output is in $($result.Log), and its own logs are in $($result.BuildTrees).

Build again after each change with exactly this PowerShell command, which exits 0 only when the build succeeds (from a POSIX shell, run it through powershell or pwsh with -command):

    $build

It builds the port against the dependencies already installed, in a scratch install root, and changes nothing in the vcpkg trees. Do not run vcpkg install, remove or upgrade yourself, and do not change the vcpkg trees under $($script:REPOS_ROOT): other builds use them.

## When the build passes

1. Commit your change with ``git commit -s``. The message is "$port`: <what you fixed>", then a paragraph saying what broke and why the fix is right, then the trailer line ``Assisted-By: <your model's name, e.g. Claude Opus 5.5> <noreply@anthropic.com>``. Never a Co-Authored-By trailer.
2. Push it with the update commit under it: ``git push $remote HEAD:$branch``. If that is rejected, ``git pull --rebase $remote $branch``, build again, and push again.

Never push anything the build has not passed. If you cannot make it pass, leave your work unpushed and end by saying what is wrong.
$earlier
This is attempt $attempt of $attempts.
"@
}

# Start the fixer on a port that failed to build, and wait for it to finish
# or time out. Says whether it ran to the end and exited 0, which is only that
# it thinks it is done: the caller builds the port again to find out.
#
# Claude Code in batch mode, -p, with the prompt on stdin, in the worktree,
# under the account the builder runs as -- its login is whatever that account
# has. --dangerously-skip-permissions because a permission prompt in a
# scheduled task is a session that waits for nobody until it times out.
#
# Started with nothing of a Claude Code session the builder may itself be
# running in: CLAUDECODE makes the CLI refuse to start as a nested session,
# and the rest would point it at the parent's ports and settings.
function invoke-portfixer {
    param(
        [parameter(mandatory)]$entry,
        [parameter(mandatory)][string]$worktree,
        [parameter(mandatory)]$result,
        [string]$old_sha,
        [string]$new_sha,
        [string]$remote = 'origin',
        [string]$branch = 'master',
        [int]$attempt = 1,
        $fixer = $script:PORT_FIXER
    )

    $exe = get-fixercommand $fixer

    if (-not $exe) {
        write-warning "$($fixer.Command) is not installed here, so nothing can fix $($entry.Port)"
        return $false
    }

    $work_dir = get-masterportdir $entry.Port

    ni -it dir $work_dir -force -ea ignore | out-null

    $prompt_file = join-path $work_dir "fixer-$attempt-prompt.md"
    $out_file    = join-path $work_dir "fixer-$attempt-out.txt"
    $err_file    = join-path $work_dir "fixer-$attempt-err.txt"

    $prompt = get-portfixerprompt -entry $entry -worktree $worktree -result $result `
                  -old_sha $old_sha -new_sha $new_sha -remote $remote -branch $branch `
                  -attempt $attempt -attempts $fixer.Attempts

    [IO.File]::WriteAllText($prompt_file, $prompt)

    $fixer_args = @('-p', '--dangerously-skip-permissions', '--output-format', 'text')

    if ($fixer.Model) { $fixer_args += '--model', $fixer.Model }

    write-host ("INFO: starting $($fixer.Command) to fix $($entry.Port), attempt $attempt of " +
                "$($fixer.Attempts), for up to $($fixer.TimeoutMinutes) minutes; prompt in $prompt_file")

    $scrubbed = @{}

    foreach ($var in @(gci env: | ?{ $_.name -match '^CLAUDE_?CODE' -or $_.name -eq 'CLAUDECODE' })) {
        $scrubbed[$var.name] = $var.value
        ri "env:$($var.name)"
    }

    try {
        $proc = start-process -filepath $exe -argumentlist $fixer_args -workingdirectory $worktree `
                    -redirectstandardinput $prompt_file -redirectstandardoutput $out_file `
                    -redirectstandarderror $err_file -nonewwindow -passthru

        # Windows PowerShell only fills in ExitCode for a process whose handle
        # was asked for while it ran.
        [void]$proc.Handle
    }
    finally {
        $scrubbed.getenumerator() | %{ set-item "env:$($_.key)" $_.value }
    }

    $finished = $proc.WaitForExit([int][math]::min([int]::maxvalue, [double]$fixer.TimeoutMinutes * 60000))

    if (-not $finished) {
        write-warning "$($fixer.Command) was still running after $($fixer.TimeoutMinutes) minutes; stopping it"

        if ($iswindows) { taskkill /t /f /pid $proc.Id 2>&1 | out-null }
        else            { $proc.Kill($true) }

        $proc.WaitForExit(60000) | out-null
    }

    foreach ($file in $out_file, $err_file) {
        if (test-path $file) { gc $file | %{ write-host "$($fixer.Command): $_" } }
    }

    $ok = $finished -and $proc.ExitCode -eq 0

    if ($finished -and -not $ok) { write-warning "$($fixer.Command) exited with $($proc.ExitCode)" }

    $ok
}

# Take a worktree out of the overlay, whatever state it was left in.
function remove-overlayworktree([string]$overlay, [string]$worktree) {
    if (test-path $worktree) {
        invoke-git -C $overlay worktree remove --force $worktree | out-null

        if (test-path $worktree) { ri -r -fo $worktree -ea ignore }
    }

    invoke-git -C $overlay worktree prune | out-null
}

# Push a worktree's HEAD to the overlay's branch.
#
# Every builder runs the update, so another can have pushed between this one's
# fetch and here, which leaves a non-fast-forward. If what it pushed is this
# same commit's pins there is nothing left to publish; otherwise rebase onto
# it and try again rather than failing the daily over a lost race.
#
# Returns 'pushed', 'superseded' when another builder had already published
# the same update, or 'failed'.
function publish-overlayworktree([string]$worktree, $entry, [string]$sha, [string]$remote, [string]$branch) {
    foreach ($try in 1..3) {
        invoke-gitlog -C $worktree push $remote "HEAD:refs/heads/$branch"

        if ($lastexitcode -eq 0) { return 'pushed' }

        write-host "INFO: push rejected, fetching $remote/$branch to see why ($try)."

        invoke-gitlog -C $worktree fetch $remote

        $theirs = get-cmakevar @(invoke-git -C $worktree show "$remote/${branch}:$($entry.Port)/portfile.cmake") $entry.RefVar

        if ($theirs -eq $sha) { return 'superseded' }

        invoke-gitlog -C $worktree rebase "$remote/$branch"

        if ($lastexitcode -ne 0) {
            invoke-gitlog -C $worktree rebase --abort
            write-warning "the $($entry.Port) update does not rebase onto $remote/$branch"
            return 'failed'
        }
    }

    'failed'
}

# Move a master overlay port to its upstream branch's current commit, try it on
# the primary triplet, have it fixed if it fails, and publish it once it
# builds. The entry is one of get-masteroverlayports.
#
# The work is done in a worktree of the overlay, detached at the overlay
# branch's tip, and never in the overlay checkout itself: that is what the
# nightly and the rest of this daily build from, and an update that has not
# been shown to build has no business in it. It also keeps the overlay's lock
# down to the few git commands that touch the checkout, instead of the hours a
# build and a fix can take. The checkout is pulled once the update is pushed.
#
# The submodules are pinned with the port, to the commits upstream itself
# records for them, so a pin left a few days behind is still a set that goes
# together. All of them or none: moving the port and leaving the submodules
# where they were is the mismatch the pinning exists to stop, so a submodule
# that cannot be resolved abandons the update and leaves the port at the
# consistent set it already had.
#
# A build that fails goes to the fixer, up to builder.yml's attempts, each
# followed by a build of this function's own: the fixer pushes what it thinks
# works, and this decides whether it does. When none of them builds the update
# is dropped -- the overlay keeps the pins it had and the daily builds those --
# and the last state of the worktree is kept on the overlay branch
# master-update-failed/<port> for a person to pick up.
#
# Returns 'current' when the port is already at the branch's commit, 'updated'
# when the update was published (or another builder had just published the
# same one), 'failed' when it was dropped, and 'skipped' when it could not be
# tried at all -- the branch or a submodule unresolved, a download failing.
function update-masteroverlayport {
    param(
        [parameter(mandatory)]$entry,
        [string]$triplet = $script:PRIMARY_TRIPLET,
        # Publish without the test build, as the daily did before there was one.
        [switch]$notest,
        $fixer = $script:PORT_FIXER
    )

    $port    = $entry.Port
    $overlay = $entry.Overlay

    write-host "INFO: updating overlay port $port to $($entry.Upstream) $($entry.Branch)."

    $sha = get-upstreamhead $entry.Upstream $entry.Branch

    if (-not $sha) {
        write-warning "could not resolve $($entry.Upstream) $($entry.Branch); leaving $port alone"
        return 'skipped'
    }

    $work_dir = get-masterportdir $port
    $worktree = join-path $work_dir 'overlay'

    # The overlay checkout's own upstream branch, which is where the update
    # goes.
    $tracking = "$(invoke-git -C $overlay rev-parse --abbrev-ref --symbolic-full-name '@{u}')".trim()

    if ($lastexitcode -ne 0 -or $tracking -notmatch '^([^/]+)/(.+)$') { $tracking = 'origin/master' }

    $tracking -match '^([^/]+)/(.+)$' | out-null
    $remote = $matches[1]
    $branch = $matches[2]

    $lock = lock-git $overlay

    try {
        invoke-gitlog -C $overlay fetch $remote

        remove-overlayworktree $overlay $worktree

        ni -it dir $work_dir -force -ea ignore | out-null

        invoke-gitlog -C $overlay worktree add --detach $worktree "$remote/$branch"

        $added = $lastexitcode -eq 0
    }
    finally {
        unlock-git $lock
    }

    if (-not $added) {
        write-warning "could not make a worktree of $overlay; leaving $port alone"
        return 'skipped'
    }

    $status = 'skipped'

    try {
        $portfile_path = join-path $worktree "$port/portfile.cmake"
        $manifest_path = join-path $worktree "$port/vcpkg.json"

        $portfile = @(gc $portfile_path)
        $old_sha  = get-cmakevar $portfile $entry.RefVar

        if (-not $old_sha) {
            write-warning "$portfile_path has no set($($entry.RefVar) ...) to update; leaving $port alone"
            return $status
        }

        # Every builder runs this, so pick up whichever one got here first.
        if ($old_sha -eq $sha) {
            write-host "INFO: $port is already at $($entry.Branch) $sha."
            $status = 'current'
            return $status
        }

        # Resolved and downloaded only once there is something to record. Most
        # nights another builder has already pushed this commit, or the
        # branch has not moved at all, and neither wants twenty megabytes
        # fetched to find out.
        $pins = @([PSCustomObject]@{ Upstream = $entry.Upstream; Sha = $sha; RefVar = $entry.RefVar; Sha512Var = $entry.Sha512Var })

        foreach ($sub in @($entry.Submodules)) {
            $sub_sha = get-submodulesha $entry.Upstream $sha $sub.Path

            if (-not $sub_sha) {
                write-warning "leaving $port at its current pins"
                return $status
            }

            $pins += [PSCustomObject]@{ Upstream = $sub.Upstream; Sha = $sub_sha; RefVar = $sub.RefVar; Sha512Var = $sub.Sha512Var }
        }

        foreach ($pin in $pins) {
            $hash = get-archivesha512 $pin.Upstream $pin.Sha (join-path $work_dir 'downloads')

            if (-not $hash) {
                write-warning "leaving $port at its current pins"
                return $status
            }

            # A commit says which source and a hash says the bytes it arrives
            # as, and any one of them out of step with the rest is a port that
            # cannot build.
            $portfile = set-cmakevar $portfile $pin.RefVar    $pin.Sha
            $portfile = set-cmakevar $portfile $pin.Sha512Var $hash
        }

        set-contentlf $portfile_path $portfile

        $upstream_version = $null

        if ($entry.VersionFile) {
            $upstream_version = get-upstreamversion $entry.Upstream $sha $entry.VersionFile $entry.VersionPattern

            # Better the port keep the version it has than take one nothing
            # parsed.
            if (-not $upstream_version) {
                write-warning "could not read the version from $($entry.VersionFile); keeping the port's"
            }
        }

        set-contentlf $manifest_path (update-portversion @(gc $manifest_path) $upstream_version)

        invoke-gitlog -C $worktree commit -a --signoff -m "${port}: update master commit + bump ver"

        if ($lastexitcode -ne 0) {
            write-warning "could not commit the $port update"
            return $status
        }

        if (-not $notest) {
            $spec   = get-masterportspec $entry $triplet
            # Into the tree: the build that passes is then the package the
            # daily finds there, and does not build again.
            $result = test-overlayport -port $port -overlay $worktree -triplet $triplet -spec $spec `
                          -work_dir $work_dir -intree

            if (-not $result.Success -and $result.DepsMissing) {
                write-warning ("$triplet does not have $port's dependencies installed to test against; " +
                               "publishing the update untried, as the daily did before it tried them")
            }
            else {
                $attempt = 0

                # A builder without the fixer drops a failed update at once.
                $have_fixer = [bool](get-fixercommand $fixer)

                if (-not $result.Success -and -not $have_fixer) {
                    write-warning "$($fixer.Command) is not installed here, so nothing can fix $port"
                }

                while (-not $result.Success -and $have_fixer -and $attempt -lt $fixer.Attempts) {
                    $attempt++

                    invoke-portfixer -entry $entry -worktree $worktree -result $result `
                        -old_sha $old_sha -new_sha $sha -remote $remote -branch $branch `
                        -attempt $attempt -fixer $fixer | out-null

                    $result = test-overlayport -port $port -overlay $worktree -triplet $triplet -spec $spec `
                                  -work_dir $work_dir -log (join-path $work_dir "build-after-fix-$attempt.log") -intree
                }

                if (-not $result.Success) {
                    invoke-gitlog -C $overlay branch -f "master-update-failed/$port" (invoke-git -C $worktree rev-parse HEAD)

                    write-warning ("the $port update to $($entry.Branch) $sha does not build on $triplet" +
                                   $(if ($attempt) { " after $attempt fix attempt(s)" }) +
                                   "; keeping the pins it had. The update is on the overlay branch " +
                                   "master-update-failed/$port, and the build's logs are in $work_dir.")

                    $status = 'failed'
                    return $status
                }
            }
        }

        $published = publish-overlayworktree $worktree $entry $sha $remote $branch

        if ($published -eq 'failed') {
            write-warning "could not push the $port update to $remote/$branch"
            $status = 'failed'
            return $status
        }

        if ($published -eq 'superseded') {
            write-host "INFO: another builder published $port at $sha first."
        }
        else {
            write-host "INFO: published $port at $($entry.Branch) $sha."
        }

        $status = 'updated'

        # The checkout the builds use, brought up to what was just pushed.
        $lock = lock-git $overlay

        try {
            invoke-gitlog -C $overlay pull --rebase --autostash
        }
        finally {
            unlock-git $lock
        }

        $status
    }
    finally {
        # A failed update's worktree goes too: its commit is on the branch
        # above and its logs are not in it.
        remove-overlayworktree $overlay $worktree
    }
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
function get-overlays          { $script:OVERLAYS }
function get-lowdiskgb         { $script:LOW_DISK_GB }
function get-qtfeatures        { $script:QT_FEATURES }
function get-commonqtfeatures  { $script:COMMON_QT_FEATURES }
function get-androidqtfeatures { $script:ANDROID_QT_FEATURES }
function get-skipports([string]$target) { @($script:SKIP_PORTS[$target]) }
function get-targets           { $script:TARGETS }
function get-portnames         { $script:DEP_PORT_NAMES }
function get-androidportnames  { $script:ANDROID_DEP_PORT_NAMES }
function get-allportnames      { $script:ALL_DEP_PORT_NAMES }
function get-hosttools         { $script:HOST_DEP_PORTS }
function get-hosttoolnames     { $script:HOST_DEP_PORT_NAMES }
function get-primarytriplet    { $script:PRIMARY_TRIPLET }
function get-masteroverlayports { $script:MASTER_OVERLAY_PORTS }
function get-buildjobs         { $script:BUILD_JOBS }
function get-portfixer         { $script:PORT_FIXER }
function get-builderconfigpath { $script:BUILDER_CONFIG_PATH }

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
		              test-wholerun,get-gitlockpath,get-lockdir,test-gitlock,get-vcpkgtrees,clear-vcpkgscratch, `
		              get-freespace,show-freespace,get-taskaction,invoke-vcpkg,invoke-git,set-buildtemp,set-buildjobs, `
		              update-checkout,lock-git,unlock-git, `
		              get-root,get-reposroot,get-triplets,get-androidtriplets,get-buildhosts, `
		              get-toolkits,get-overlayports,get-overlays,get-lowdiskgb, `
		              get-qtfeatures,get-commonqtfeatures,get-androidqtfeatures, `
		              get-skipports,get-targets,get-triplettargets,get-portnames,get-androidportnames,get-allportnames, `
		              get-hosttools,get-hosttoolnames,get-primarytriplet,get-masteroverlayports, `
		              get-buildjobs,get-portfixer,get-builderconfigpath,get-builderlists,read-builderconfig, `
		              get-builderplatform,get-builderarch,update-masteroverlayport,test-overlayport, `
		              set-contentlf `
		    -alias vcpkg,ebe,xbe,rt,ght,gdp,ghdp,ghp,gpf,uht,gpstamp,sbl,cfsl,tpn, `
		           grp,twr,gglp,tgl,gvt,gfs,sfs,gta,iv,ig,uco,lkg,ulg, `
		           gr,grr,gt,gat,gbh,gtk,gqf
