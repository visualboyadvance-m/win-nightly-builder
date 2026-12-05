#requires -Modules Pester

<#
.SYNOPSIS
    Pester tests for update-masteroverlayport and what it is built from.

.DESCRIPTION
    Run with ./run-tests.ps1, or on their own:

        ./run-tests.ps1 -tests ./master-overlay-port.tests.ps1

    The update is run for real against a throwaway overlay: a bare repository
    standing in for the overlay's origin and a clone of it standing in for the
    checkout, with a port whose portfile carries the pins. GitHub and the build
    are mocked -- the upstream commit, the submodule commits, the archive
    hashes and the version come from the tests, and the test build and the
    fixer do whatever a test needs of them, the fixer committing in the
    worktree as Claude Code would. Everything git does is real: the worktree,
    the commits, the push and its races, the failure branch.

    invoke-portfixer is tested on its own against a fake fixer executable, and
    test-overlayport against a mocked vcpkg.
#>

$script:vbam = import-module "$PSScriptRoot/vbam-builder.psm1" -force -passthru

beforeall {
    $script:vbam = get-module vbam-builder

    $script:saved_temp = $env:TEMP
    $script:saved_tmp  = $env:TMP

    $script:root = join-path ([IO.Path]::GetTempPath()) "master-port-tests-$PID"
    ni -it dir $script:root -force | out-null
    $script:root = (resolve-path $script:root).providerpath

    # get-masterportdir works under TEMP, so the worktrees and logs land in
    # here and go with it.
    $env:TEMP = $env:TMP = join-path $script:root 'temp'
    ni -it dir $env:TEMP -force | out-null

    # git, quietly and without stopping on what it says on stderr.
    function script:g {
        $erroractionpreference = 'continue'
        git @args 2>&1 | %{ "$_" }
    }

    function script:sha([string]$seed) {
        -join ([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($seed)) |
               %{ $_.tostring('x2') })
    }

    $script:old_sha     = sha 'old'
    $script:new_sha     = sha 'new'
    $script:old_sub_sha = sha 'old-sub'
    $script:new_sub_sha = sha 'new-sub'

    # A portfile pinned the way the wxwidgets one is, and a manifest whose
    # version is <upstream>-<n>.
    function script:portfile([string]$ref, [string]$sub_ref) {
        @(
            '# the pins'
            "set(FAKE_REF        $ref)"
            "set(FAKE_SHA512     hash-of-$ref)"
            "set(SUB_REF         $sub_ref)"
            "set(SUB_SHA512      hash-of-$sub_ref)"
            ''
            'vcpkg_from_github(OUT_SOURCE_PATH SOURCE_PATH REPO fake/fake REF ${FAKE_REF} SHA512 ${FAKE_SHA512})'
        ) -join "`n"
    }

    function script:manifest([string]$version) {
        @(
            '{'
            '  "name": "fakeport",'
            "  `"version`": `"$version`","
            '  "port-version": 7,'
            '  "dependencies": ['
            '    { "name": "zlib", "version>=": "1.3" }'
            '  ]'
            '}'
        ) -join "`n"
    }

    # A fresh origin and checkout for each test: a bare repository with the
    # port at the old pins, and a clone of it.
    function script:new_overlay {
        $case = join-path $script:root ([guid]::NewGuid().tostring('n').substring(0, 8))

        $script:origin  = join-path $case 'origin.git'
        $script:overlay = join-path $case 'overlay'
        $seed           = join-path $case 'seed'

        g init -q --bare -b master $script:origin | out-null
        g init -q -b master $seed | out-null

        foreach ($repo in @($seed)) { set_identity $repo }

        ni -it dir (join-path $seed 'fakeport') -force | out-null
        [IO.File]::WriteAllText((join-path $seed 'fakeport/portfile.cmake'), (portfile $script:old_sha $script:old_sub_sha) + "`n")
        [IO.File]::WriteAllText((join-path $seed 'fakeport/vcpkg.json'), (manifest '1.0.0-3') + "`n")

        g -C $seed add -A | out-null
        g -C $seed commit -q -m 'fakeport at the old pins' | out-null
        g -C $seed remote add origin $script:origin | out-null
        g -C $seed push -q origin master | out-null

        g clone -q $script:origin $script:overlay | out-null
        set_identity $script:overlay

        $script:entry = [PSCustomObject]@{
            Port           = 'fakeport'
            Overlay        = $script:overlay
            Upstream       = 'https://github.com/fake/fake'
            Branch         = 'main'
            RefVar         = 'FAKE_REF'
            Sha512Var      = 'FAKE_SHA512'
            Submodules     = @([PSCustomObject]@{ Path = 'ext/sub'; Upstream = 'https://github.com/fake/sub'
                                                  RefVar = 'SUB_REF'; Sha512Var = 'SUB_SHA512' })
            VersionFile    = 'version.h'
            VersionPattern = 'VERSION "([\d.]+)"'
            Spec           = 'fakeport[core]'
        }
    }

    # Commits made here are the tests' own: no signing, whatever the global
    # configuration says, and an identity of their own.
    function script:set_identity([string]$repo) {
        g -C $repo config user.name 'Test Builder' | out-null
        g -C $repo config user.email 'builder@example.invalid' | out-null
        g -C $repo config commit.gpgsign false | out-null
        g -C $repo config tag.gpgsign false | out-null
    }

    # What origin's master holds, by file.
    function script:origin_file([string]$path) {
        g -C $script:origin show "master:$path"
    }

    function script:origin_log { @(g -C $script:origin log --format=%s master) }

    # The fixer is mocked wherever it runs, but the update looks for its
    # command first, so it names one every machine running these has.
    $script:fixer = [PSCustomObject]@{ Command = 'git'; Attempts = 2; TimeoutMinutes = 1; Model = '' }

    # A test build result, as test-overlayport gives one.
    function script:result([bool]$ok, [switch]$deps_missing) {
        [PSCustomObject]@{
            Success     = $ok
            DepsMissing = [bool]$deps_missing
            Spec        = 'fakeport[core]'
            Triplet     = 'x64-windows-static'
            Log         = join-path $env:TEMP 'build.log'
            BuildTrees  = join-path $env:TEMP 'buildtrees/fakeport'
        }
    }
}

afterall {
    $env:TEMP = $script:saved_temp
    $env:TMP  = $script:saved_tmp

    if ($script:root) { ri -r -fo $script:root -ea ignore }
}

describe 'portfile and manifest helpers' {

    it 'get-cmakevar reads a set() by name, aligned or not' {
        $lines = @('set(WX_REF        abc123)', 'set(WX_SHA512 def456)', '  set(OTHER x)')

        & $script:vbam { get-cmakevar @args } $lines 'WX_REF'    | should -be 'abc123'
        & $script:vbam { get-cmakevar @args } $lines 'WX_SHA512' | should -be 'def456'
        & $script:vbam { get-cmakevar @args } $lines 'OTHER'     | should -be 'x'
        & $script:vbam { get-cmakevar @args } $lines 'MISSING'   | should -benullorempty
    }

    it 'get-cmakevar does not take a name that only starts the same' {
        & $script:vbam { get-cmakevar @args } @('set(WX_REF_OLD abc)') 'WX_REF' | should -benullorempty
    }

    it 'set-cmakevar replaces the value and keeps the alignment' {
        & $script:vbam { set-cmakevar @args } @('set(WX_REF        abc123)', 'x') 'WX_REF' 'fff' |
            should -be @('set(WX_REF        fff)', 'x')
    }

    it 'update-portversion starts the count again for a new upstream version' {
        & $script:vbam { update-portversion @args } @('  "version": "3.9.0-4",') '3.9.1' |
            should -be @('  "version": "3.9.1-1",')
    }

    it 'update-portversion counts up for the same upstream version' {
        & $script:vbam { update-portversion @args } @('  "version": "3.9.0-4",') '3.9.0' |
            should -be @('  "version": "3.9.0-5",')
    }

    it 'update-portversion counts up and keeps the version when none was read' {
        & $script:vbam { update-portversion @args } @('  "version": "3.9.0-4",') $null |
            should -be @('  "version": "3.9.0-5",')
    }

    it 'update-portversion touches only the first version key' {
        $lines = @('{', '  "version": "1.0-1",', '  "x": { "version": "2.0-1" }', '}')

        & $script:vbam { update-portversion @args } $lines '1.0' |
            should -be @('{', '  "version": "1.0-2",', '  "x": { "version": "2.0-1" }', '}')
    }

    it 'update-portversion leaves a version without a count alone' {
        & $script:vbam { update-portversion @args } @('  "version": "3.9.0",') '3.9.1' |
            should -be @('  "version": "3.9.0",')
    }

    it 'get-githubrepo takes owner/repo from the URL forms builder.yml allows' {
        & $script:vbam { get-githubrepo 'https://github.com/wxWidgets/wxWidgets' }     | should -be 'wxWidgets/wxWidgets'
        & $script:vbam { get-githubrepo 'https://github.com/wxWidgets/wxWidgets.git' } | should -be 'wxWidgets/wxWidgets'
        & $script:vbam { get-githubrepo 'https://example.com/a/b' }                    | should -benullorempty
    }

    it 'set-contentlf writes LF whatever the platform' {
        $file = join-path $script:root 'lf.txt'
        set-contentlf $file @('a', 'b')

        [IO.File]::ReadAllText($file) | should -beexactly "a`nb`n"
    }
}

describe 'get-upstreamhead' {

    it 'resolves a branch of a local repository to its commit' {
        new_overlay

        $head = "$(g -C $script:overlay rev-parse HEAD)".trim()

        # The function appends .git to the upstream, as for GitHub.
        & $script:vbam { get-upstreamhead @args } ($script:origin -replace '\.git$', '') 'master' | should -be $head
    }

    it 'gives nothing for a branch that is not there' {
        new_overlay

        & $script:vbam { get-upstreamhead @args } ($script:origin -replace '\.git$', '') 'no-such-branch' |
            should -benullorempty
    }
}

describe 'update-masteroverlayport' {

    beforeeach {
        new_overlay

        mock -modulename vbam-builder get-upstreamhead    { $script:new_sha }
        mock -modulename vbam-builder get-submodulesha    { $script:new_sub_sha }
        mock -modulename vbam-builder get-archivesha512   { "hash-of-$sha" }
        mock -modulename vbam-builder get-upstreamversion { '1.1.0' }
        mock -modulename vbam-builder test-overlayport    { result $true }
    }

    it 'publishes an update that builds' {
        update-masteroverlayport $script:entry -triplet 'x64-windows-static' -fixer $script:fixer |
            should -be 'updated'

        $portfile = @(origin_file 'fakeport/portfile.cmake')

        & $script:vbam { get-cmakevar @args } $portfile 'FAKE_REF'    | should -be $script:new_sha
        & $script:vbam { get-cmakevar @args } $portfile 'FAKE_SHA512' | should -be "hash-of-$($script:new_sha)"
        & $script:vbam { get-cmakevar @args } $portfile 'SUB_REF'     | should -be $script:new_sub_sha
        & $script:vbam { get-cmakevar @args } $portfile 'SUB_SHA512'  | should -be "hash-of-$($script:new_sub_sha)"

        (origin_file 'fakeport/vcpkg.json') -join "`n" | should -match '"version": "1.1.0-1"'
        (origin_log)[0] | should -be 'fakeport: update master commit + bump ver'

        # Signed off, as every commit is.
        (g -C $script:origin log -1 --format=%B master) -join "`n" | should -match 'Signed-off-by: Test Builder'
    }

    it 'tries it on the triplet given, with the spec builder.yml gives, in the worktree' {
        update-masteroverlayport $script:entry -triplet 'x64-windows-static' -fixer $script:fixer | out-null

        should -invoke -modulename vbam-builder test-overlayport -times 1 -exactly -parameterfilter {
            $port -eq 'fakeport' -and $triplet -eq 'x64-windows-static' -and $spec -eq 'fakeport[core]' -and
            $overlay -like '*mp-fakeport*overlay'
        }
    }

    it 'builds the update before publishing it, from a worktree and not the checkout' {
        mock -modulename vbam-builder test-overlayport {
            # When the build runs, the update is committed in the worktree and
            # nowhere else.
            $script:seen_in_worktree = & $script:vbam { get-cmakevar @args } @(gc (join-path $overlay 'fakeport/portfile.cmake')) 'FAKE_REF'
            $script:seen_in_checkout = & $script:vbam { get-cmakevar @args } @(gc (join-path $script:overlay 'fakeport/portfile.cmake')) 'FAKE_REF'
            $script:seen_on_origin   = & $script:vbam { get-cmakevar @args } @(origin_file 'fakeport/portfile.cmake') 'FAKE_REF'
            result $true
        }

        update-masteroverlayport $script:entry -fixer $script:fixer | out-null

        $script:seen_in_worktree | should -be $script:new_sha
        $script:seen_in_checkout | should -be $script:old_sha
        $script:seen_on_origin   | should -be $script:old_sha
    }

    it 'builds into the tree, so the daily finds the update installed' {
        $script:builds = 0

        mock -modulename vbam-builder test-overlayport { $script:builds++; result ($script:builds -gt 1) }
        mock -modulename vbam-builder invoke-portfixer { $true }

        update-masteroverlayport $script:entry -triplet x64-windows-static -fixer $script:fixer 6>$null | out-null

        # Its own builds, the first and the one after the fix, all -intree.
        should -invoke -modulename vbam-builder test-overlayport -times 2 -exactly -parameterfilter { $intree }
        should -invoke -modulename vbam-builder test-overlayport -times 0 -exactly -parameterfilter { -not $intree }
    }

    it 'brings the checkout up to the update once it is published' {
        update-masteroverlayport $script:entry -fixer $script:fixer | out-null

        & $script:vbam { get-cmakevar @args } @(gc (join-path $script:overlay 'fakeport/portfile.cmake')) 'FAKE_REF' |
            should -be $script:new_sha
    }

    it 'takes the worktree away afterwards' {
        update-masteroverlayport $script:entry -fixer $script:fixer | out-null

        test-path (join-path $env:TEMP 'mp-fakeport/overlay') | should -befalse
        @(g -C $script:overlay worktree list).count | should -be 1
    }

    it 'does nothing when the port is already at the branch commit' {
        mock -modulename vbam-builder get-upstreamhead { $script:old_sha }

        update-masteroverlayport $script:entry -fixer $script:fixer | should -be 'current'

        @(origin_log).count | should -be 1
        should -invoke -modulename vbam-builder get-archivesha512 -times 0 -exactly
        should -invoke -modulename vbam-builder test-overlayport  -times 0 -exactly
    }

    it 'counts the version up when upstream gives the same one' {
        mock -modulename vbam-builder get-upstreamversion { '1.0.0' }

        update-masteroverlayport $script:entry -fixer $script:fixer | out-null

        (origin_file 'fakeport/vcpkg.json') -join "`n" | should -match '"version": "1.0.0-4"'
    }

    it 'keeps the version and counts up when none can be read' {
        mock -modulename vbam-builder get-upstreamversion { $null }

        update-masteroverlayport $script:entry -fixer $script:fixer 3>$null | out-null

        (origin_file 'fakeport/vcpkg.json') -join "`n" | should -match '"version": "1.0.0-4"'
    }

    it 'publishes without building when told not to test' {
        update-masteroverlayport $script:entry -notest -fixer $script:fixer | should -be 'updated'

        should -invoke -modulename vbam-builder test-overlayport -times 0 -exactly
        (origin_log)[0] | should -be 'fakeport: update master commit + bump ver'
    }

    it 'publishes untried when the triplet has nothing installed to build against' {
        mock -modulename vbam-builder test-overlayport { result $false -deps_missing }
        mock -modulename vbam-builder invoke-portfixer { $true }

        update-masteroverlayport $script:entry -fixer $script:fixer 3>$null | should -be 'updated'

        should -invoke -modulename vbam-builder invoke-portfixer -times 0 -exactly
        (origin_log)[0] | should -be 'fakeport: update master commit + bump ver'
    }

    it 'has a failed build fixed, and publishes the fix with the update' {
        $script:builds = 0

        mock -modulename vbam-builder test-overlayport {
            $script:builds++
            result ($script:builds -gt 1)
        }

        # What Claude Code would do: change the port, commit, push.
        mock -modulename vbam-builder invoke-portfixer {
            [IO.File]::WriteAllText((join-path $worktree 'fakeport/fix.patch'), "the fix`n")
            g -C $worktree add -A | out-null
            g -C $worktree commit -q -s -m 'fakeport: fix the build' | out-null
            g -C $worktree push -q origin HEAD:master | out-null
            $true
        }

        update-masteroverlayport $script:entry -fixer $script:fixer | should -be 'updated'

        (origin_log)[0..1] | should -be @('fakeport: fix the build', 'fakeport: update master commit + bump ver')
        should -invoke -modulename vbam-builder invoke-portfixer -times 1 -exactly -parameterfilter {
            $attempt -eq 1 -and $old_sha -eq $script:old_sha -and $new_sha -eq $script:new_sha -and
            $remote -eq 'origin' -and $branch -eq 'master' -and -not $result.Success
        }
        should -invoke -modulename vbam-builder test-overlayport -times 2 -exactly
    }

    it 'publishes a fix the fixer committed but did not push' {
        $script:builds = 0

        mock -modulename vbam-builder test-overlayport { $script:builds++; result ($script:builds -gt 1) }

        mock -modulename vbam-builder invoke-portfixer {
            [IO.File]::WriteAllText((join-path $worktree 'fakeport/fix.patch'), "the fix`n")
            g -C $worktree add -A | out-null
            g -C $worktree commit -q -s -m 'fakeport: fix the build' | out-null
            $true
        }

        update-masteroverlayport $script:entry -fixer $script:fixer | should -be 'updated'

        (origin_log)[0] | should -be 'fakeport: fix the build'
    }

    it 'drops the update when no fix builds, and keeps it on a branch' {
        mock -modulename vbam-builder test-overlayport { result $false }

        mock -modulename vbam-builder invoke-portfixer {
            [IO.File]::WriteAllText((join-path $worktree "fakeport/try-$attempt.patch"), "attempt $attempt`n")
            g -C $worktree add -A | out-null
            g -C $worktree commit -q -m "fakeport: attempt $attempt" | out-null
            $true
        }

        update-masteroverlayport $script:entry -fixer $script:fixer 3>$null | should -be 'failed'

        # Nothing published: origin is where it was.
        @(origin_log) | should -be @('fakeport at the old pins')

        # Every attempt the configuration allows, each built again.
        should -invoke -modulename vbam-builder invoke-portfixer -times 2 -exactly
        should -invoke -modulename vbam-builder test-overlayport -times 3 -exactly

        # The update and both attempts kept for a person.
        @(g -C $script:overlay log --format=%s master-update-failed/fakeport)[0..2] |
            should -be @('fakeport: attempt 2', 'fakeport: attempt 1', 'fakeport: update master commit + bump ver')

        # And the checkout left at the pins it had.
        & $script:vbam { get-cmakevar @args } @(gc (join-path $script:overlay 'fakeport/portfile.cmake')) 'FAKE_REF' |
            should -be $script:old_sha
    }

    it 'warns that the update was dropped' {
        mock -modulename vbam-builder test-overlayport { result $false }
        mock -modulename vbam-builder invoke-portfixer { $false }

        update-masteroverlayport $script:entry -triplet x64-windows-static -fixer $script:fixer -warningvariable warnings 3>$null | out-null

        ($warnings -join "`n") | should -match 'does not build on x64-windows-static after 2 fix attempt'
        ($warnings -join "`n") | should -match 'master-update-failed/fakeport'
    }

    it 'drops the update at once when there is no fixer to run' {
        mock -modulename vbam-builder test-overlayport { result $false }

        # The real invoke-portfixer, looking for a command that is not there.
        $absent = [PSCustomObject]@{ Command = 'no-such-fixer-anywhere'; Attempts = 3; TimeoutMinutes = 1; Model = '' }

        mock -modulename vbam-builder invoke-portfixer { $true }

        update-masteroverlayport $script:entry -fixer $absent 3>$null | should -be 'failed'

        should -invoke -modulename vbam-builder test-overlayport -times 1 -exactly
        should -invoke -modulename vbam-builder invoke-portfixer -times 0 -exactly
        @(origin_log) | should -be @('fakeport at the old pins')
    }

    it 'skips the update when a submodule cannot be resolved' {
        mock -modulename vbam-builder get-submodulesha { $null }

        update-masteroverlayport $script:entry -fixer $script:fixer 3>$null | should -be 'skipped'

        @(origin_log) | should -be @('fakeport at the old pins')
        should -invoke -modulename vbam-builder get-archivesha512 -times 0 -exactly
    }

    it 'skips the update when an archive cannot be downloaded' {
        mock -modulename vbam-builder get-archivesha512 { $null }

        update-masteroverlayport $script:entry -fixer $script:fixer 3>$null | should -be 'skipped'

        @(origin_log) | should -be @('fakeport at the old pins')
        should -invoke -modulename vbam-builder test-overlayport -times 0 -exactly
    }

    it 'skips the update when the branch cannot be resolved' {
        mock -modulename vbam-builder get-upstreamhead { $null }

        update-masteroverlayport $script:entry -fixer $script:fixer 3>$null | should -be 'skipped'

        @(origin_log) | should -be @('fakeport at the old pins')
    }

    it 'skips a portfile that does not set the commit it names' {
        $entry = $script:entry.psobject.copy()
        $entry.RefVar = 'NOT_THERE_REF'

        update-masteroverlayport $entry -fixer $script:fixer 3>$null | should -be 'skipped'

        @(origin_log) | should -be @('fakeport at the old pins')
    }

    it 'takes it that another builder published the same update first' {
        mock -modulename vbam-builder test-overlayport {
            # While this one builds, another builder publishes the same pins.
            $other = join-path (split-path $script:overlay) 'other'
            g clone -q $script:origin $other | out-null
            set_identity $other
            [IO.File]::WriteAllText((join-path $other 'fakeport/portfile.cmake'),
                                    (portfile $script:new_sha $script:new_sub_sha) + "`n")
            g -C $other commit -q -a -m 'fakeport: the other builder' | out-null
            g -C $other push -q origin master | out-null
            result $true
        }

        update-masteroverlayport $script:entry -fixer $script:fixer | should -be 'updated'

        @(origin_log) | should -be @('fakeport: the other builder', 'fakeport at the old pins')
    }

    it 'rebases onto something else pushed meanwhile and publishes' {
        mock -modulename vbam-builder test-overlayport {
            $other = join-path (split-path $script:overlay) 'other'
            g clone -q $script:origin $other | out-null
            set_identity $other
            [IO.File]::WriteAllText((join-path $other 'README'), "unrelated`n")
            g -C $other add -A | out-null
            g -C $other commit -q -m 'something else' | out-null
            g -C $other push -q origin master | out-null
            result $true
        }

        update-masteroverlayport $script:entry -fixer $script:fixer | should -be 'updated'

        @(origin_log) | should -be @('fakeport: update master commit + bump ver', 'something else', 'fakeport at the old pins')
    }

    it 'gives up on a push that will not rebase' {
        mock -modulename vbam-builder test-overlayport {
            # Another change to the same lines, with different pins.
            $other = join-path (split-path $script:overlay) 'other'
            g clone -q $script:origin $other | out-null
            set_identity $other
            [IO.File]::WriteAllText((join-path $other 'fakeport/portfile.cmake'),
                                    (portfile (sha 'third') (sha 'third-sub')) + "`n")
            g -C $other commit -q -a -m 'fakeport: somebody else' | out-null
            g -C $other push -q origin master | out-null
            result $true
        }

        update-masteroverlayport $script:entry -fixer $script:fixer 3>$null | should -be 'failed'

        @(origin_log)[0] | should -be 'fakeport: somebody else'
    }

    it 'recovers from a worktree a killed run left behind' {
        $stale = join-path $env:TEMP 'mp-fakeport/overlay'
        g -C $script:overlay worktree add -q --detach $stale | out-null
        [IO.File]::WriteAllText((join-path $stale 'leftover'), 'x')

        update-masteroverlayport $script:entry -fixer $script:fixer | should -be 'updated'

        (origin_log)[0] | should -be 'fakeport: update master commit + bump ver'
        @(g -C $script:origin ls-tree --name-only master) | should -not -contain 'leftover'
    }
}

describe 'get-portfixerprompt' {

    beforeall {
        new_overlay

        $script:prompt = & $script:vbam { get-portfixerprompt @args } -entry $script:entry `
                             -worktree 'C:/work/overlay' -result (result $false) `
                             -old_sha $script:old_sha -new_sha $script:new_sha `
                             -remote 'origin' -branch 'master' -attempt 2 -attempts 3
    }

    it 'says what changed, with a link to the upstream changes' {
        $script:prompt | should -match ([regex]::escape("$($script:old_sha) to $($script:new_sha)"))
        $script:prompt | should -match ([regex]::escape("https://github.com/fake/fake/compare/$($script:old_sha)...$($script:new_sha)"))
    }

    it 'points at the failed build''s logs' {
        $script:prompt | should -match ([regex]::escape((result $false).Log))
        $script:prompt | should -match ([regex]::escape((result $false).BuildTrees))
    }

    it 'gives the command that builds the port again' {
        $script:prompt | should -match 'test-overlay-port\.ps1'
        $script:prompt | should -match '-port fakeport'
        $script:prompt | should -match '-triplet x64-windows-static'
        $script:prompt | should -match ([regex]::escape('-overlay "C:/work/overlay"'))
    }

    it 'asks for a signed-off commit with an Assisted-By trailer, never Co-Authored-By' {
        $script:prompt | should -match 'git commit -s'
        $script:prompt | should -match 'Assisted-By:'
        $script:prompt | should -match 'Never a Co-Authored-By'
    }

    it 'says where to push, and not before the build passes' {
        $script:prompt | should -match ([regex]::escape('git push origin HEAD:master'))
        $script:prompt | should -match 'Never push anything the build has not passed'
    }

    it 'keeps it away from the vcpkg trees' {
        $script:prompt | should -match 'Do not run vcpkg install, remove or upgrade'
    }

    it 'says which attempt this is, and that earlier ones failed' {
        $script:prompt | should -match 'attempt 2 of 3'
        $script:prompt | should -match 'Earlier attempts'
    }
}

describe 'invoke-portfixer' {

    beforeall {
        new_overlay

        # A stand-in for claude: records its arguments, its stdin and whether
        # it saw CLAUDECODE, prints a line, and exits with what FAKE_EXIT says,
        # after sleeping FAKE_SLEEP seconds.
        $script:bin = join-path $script:root 'bin'
        ni -it dir $script:bin -force | out-null

        $script:record = join-path $script:root 'fixer-record'

        if ($iswindows) {
            @"
@echo off
echo %* > "$($script:record).args"
more > "$($script:record).stdin"
if defined CLAUDECODE (echo yes> "$($script:record).nested") else (echo no> "$($script:record).nested")
echo fixed it, honest
if defined FAKE_SLEEP powershell -noprofile -command "start-sleep %FAKE_SLEEP%"
exit /b %FAKE_EXIT%
"@ | set-content (join-path $script:bin 'fake-claude.cmd') -encoding ascii
        }
        else {
            @"
#!/bin/sh
echo "`$*" > "$($script:record).args"
cat > "$($script:record).stdin"
if [ -n "`$CLAUDECODE" ]; then echo yes > "$($script:record).nested"; else echo no > "$($script:record).nested"; fi
echo fixed it, honest
[ -n "`$FAKE_SLEEP" ] && sleep "`$FAKE_SLEEP"
exit "`${FAKE_EXIT:-0}"
"@ | set-content (join-path $script:bin 'fake-claude') -encoding ascii
            chmod +x (join-path $script:bin 'fake-claude')
        }

        $script:saved_path = $env:PATH
        $env:PATH = $script:bin + [IO.Path]::PathSeparator + $env:PATH

        $script:fake = [PSCustomObject]@{ Command = 'fake-claude'; Attempts = 3; TimeoutMinutes = 1; Model = '' }
    }

    afterall {
        $env:PATH = $script:saved_path
        $env:FAKE_EXIT = $null
        $env:FAKE_SLEEP = $null
    }

    beforeeach {
        $env:FAKE_EXIT  = '0'
        $env:FAKE_SLEEP = $null
        gci "$($script:record).*" -ea ignore | ri -force
    }

    it 'runs the fixer in batch mode with every permission, the prompt on stdin, in the worktree' {
        $ok = & $script:vbam { invoke-portfixer @args } -entry $script:entry -worktree $script:overlay `
                  -result (result $false) -old_sha $script:old_sha -new_sha $script:new_sha -fixer $script:fake 6>$null

        $ok | should -betrue

        $args_seen = (gc "$($script:record).args" -raw).trim()
        $args_seen | should -match '(^| )-p( |$)'
        $args_seen | should -match '--dangerously-skip-permissions'
        $args_seen | should -not -match '--model'

        (gc "$($script:record).stdin" -raw) | should -match 'fakeport'
        (gc "$($script:record).stdin" -raw) | should -match ([regex]::escape($script:new_sha))
    }

    it 'passes the model when one is configured' {
        $with_model = $script:fake.psobject.copy()
        $with_model.Model = 'opus'

        & $script:vbam { invoke-portfixer @args } -entry $script:entry -worktree $script:overlay `
            -result (result $false) -fixer $with_model 6>$null | out-null

        (gc "$($script:record).args" -raw) | should -match '--model opus'
    }

    it 'starts it outside any Claude Code session the builder is in, and puts that back after' {
        $env:CLAUDECODE = '1'
        $env:CLAUDE_CODE_ENTRYPOINT = 'cli'

        try {
            & $script:vbam { invoke-portfixer @args } -entry $script:entry -worktree $script:overlay `
                -result (result $false) -fixer $script:fake 6>$null | out-null

            (gc "$($script:record).nested" -raw).trim() | should -be 'no'
            $env:CLAUDECODE             | should -be '1'
            $env:CLAUDE_CODE_ENTRYPOINT | should -be 'cli'
        }
        finally {
            $env:CLAUDECODE = $null
            $env:CLAUDE_CODE_ENTRYPOINT = $null
        }
    }

    it 'puts what the fixer said in the log' {
        $out = & $script:vbam { invoke-portfixer @args } -entry $script:entry -worktree $script:overlay `
                   -result (result $false) -fixer $script:fake 6>&1 | out-string

        $out | should -match 'fake-claude: fixed it, honest'
    }

    it 'says it failed when the fixer exits non-zero' {
        $env:FAKE_EXIT = '3'

        & $script:vbam { invoke-portfixer @args } -entry $script:entry -worktree $script:overlay `
            -result (result $false) -fixer $script:fake 6>$null 3>$null | should -befalse
    }

    it 'stops a fixer that runs past its time' {
        $env:FAKE_SLEEP = '60'

        $quick = $script:fake.psobject.copy()
        $quick.TimeoutMinutes = 0.05

        $timer = [Diagnostics.Stopwatch]::StartNew()

        & $script:vbam { invoke-portfixer @args } -entry $script:entry -worktree $script:overlay `
            -result (result $false) -fixer $quick 6>$null 3>$null | should -befalse

        $timer.Elapsed.TotalSeconds | should -belessthan 30
    }

    it 'says so, and does not fail, when the fixer is not installed' {
        $absent = $script:fake.psobject.copy()
        $absent.Command = 'no-such-fixer-anywhere'

        $out = @(& $script:vbam { invoke-portfixer @args } -entry $script:entry -worktree $script:overlay `
                     -result (result $false) -fixer $absent 3>&1)

        $out[-1] | should -befalse
        "$($out[0])" | should -match 'no-such-fixer-anywhere is not installed'
    }
}

describe 'test-overlayport' {

    beforeall {
        # A dry run's plan as vcpkg prints one, building the port alone or the
        # port and what it needs.
        $script:plan_port_only = @(
            'Computing installation plan...'
            'The following packages will be built and installed:'
            '    fakeport[core]:x64-windows-static@1.0.0-3 -- C:\o\fakeport'
            'Total install time: 0 ns'
        )
        $script:plan_with_deps = @(
            'The following packages will be built and installed:'
            '    fakeport[core]:x64-windows-static@1.0.0-3 -- C:\o\fakeport'
            '  * expat:x64-windows-static@2.7.3'
            '  * zlib:x64-windows-static@1.3.1'
            'Additional packages (*) will be modified to complete this operation.'
        )
    }

    beforeeach {
        $script:saved_overlay_ports = $env:VCPKG_OVERLAY_PORTS

        # A path every platform takes: join-path refuses a drive that is not there.
        $script:fake_vcpkg = join-path $script:root 'the-vcpkg'
        mock -modulename vbam-builder enter-buildenv  { $env:VCPKG_ROOT = $script:fake_vcpkg; 'pull output' }
        mock -modulename vbam-builder exit-buildenv   { }
        mock -modulename vbam-builder get-hosttriplet { 'x64-windows' }
        mock -modulename vbam-builder lock-git        { 'the lock' }
        mock -modulename vbam-builder unlock-git      { }
        mock -modulename vbam-builder new-testinstallroot { ni -it dir $to -force | out-null }

        $script:work  = join-path $script:root "work-$([guid]::NewGuid().tostring('n').substring(0, 8))"
        $script:calls = [System.Collections.Generic.List[object]]::new()
    }

    aftereach {
        $env:VCPKG_OVERLAY_PORTS = $script:saved_overlay_ports
    }

    it 'dry-runs, then installs into a root of its own, from the overlay given' {
        mock -modulename vbam-builder invoke-vcpkg {
            $script:calls.add(@($args))
            $script:overlay_seen = $env:VCPKG_OVERLAY_PORTS
            if ($args -contains '--dry-run') { $script:plan_port_only } else { 'building...' }
            $global:LASTEXITCODE = 0
        }

        $r = test-overlayport -port fakeport -overlay 'C:/the/overlay' -triplet x64-windows-static `
                 -spec 'fakeport[core]' -work_dir $script:work 6>$null

        # One object back, whatever enter-buildenv printed on the way.
        @($r).count    | should -be 1
        $r.Success     | should -betrue
        $r.DepsMissing | should -befalse
        $r.Spec        | should -be 'fakeport[core]'
        $r.BuildTrees  | should -be (join-path $script:work 'buildtrees/fakeport')

        $script:calls.count | should -be 2
        $dry, $install = $script:calls

        $dry | should -contain '--dry-run'

        $install[0..3] | should -be @('install', 'fakeport[core]', '--triplet', 'x64-windows-static')
        $install | should -contain "--x-install-root=$(join-path $script:work 'installed')"
        $install | should -contain "--x-buildtrees-root=$(join-path $script:work 'buildtrees')"
        $install | should -contain "--x-packages-root=$(join-path $script:work 'packages')"
        $install | should -not -contain '--dry-run'

        # Never --recurse, which would rebuild packages whose files are links
        # into the tree.
        $dry     | should -not -contain '--recurse'
        $install | should -not -contain '--recurse'

        $script:overlay_seen | should -be 'C:/the/overlay'

        # Against an install root of its own, made from the tree's for the
        # target and the host, without the port -- and gone afterwards. No
        # lock: the tree is not touched.
        should -invoke -modulename vbam-builder new-testinstallroot -times 1 -exactly -parameterfilter {
            $to -eq (join-path $script:work 'installed') -and $port -eq 'fakeport' -and
            $triplet -eq 'x64-windows-static' -and "$triplets" -eq 'x64-windows-static x64-windows'
        }
        test-path (join-path $script:work 'installed') | should -befalse
        should -invoke -modulename vbam-builder lock-git -times 0 -exactly

        should -invoke -modulename vbam-builder enter-buildenv -times 1 -exactly -parameterfilter {
            $triplet -eq 'x64-windows-static' -and $toolkit -eq ''
        }
        should -invoke -modulename vbam-builder exit-buildenv -times 1 -exactly
    }

    it 'installs into the tree itself with -intree, the port taken out first, under the tree''s lock' {
        mock -modulename vbam-builder invoke-vcpkg {
            $script:calls.add(@($args))
            if ($args -contains '--dry-run') { 'All requested packages are currently installed.' }
            $global:LASTEXITCODE = 0
        }

        $r = test-overlayport -port fakeport -overlay 'C:/the/overlay' -triplet x64-windows-static `
                 -spec 'fakeport[core]' -work_dir $script:work -intree 6>$null

        $r.Success | should -betrue

        $script:calls.count | should -be 3
        $dry, $remove, $install = $script:calls

        $dry     | should -contain '--dry-run'
        $remove  | should -be @('remove', 'fakeport:x64-windows-static')
        $install[0..3] | should -be @('install', 'fakeport[core]', '--triplet', 'x64-windows-static')

        # The tree's own install root, and its build trees still apart.
        @($script:calls | %{ $_ } | ?{ $_ -like '--x-install-root*' -or $_ -eq '--recurse' }) | should -benullorempty
        $install | should -contain "--x-buildtrees-root=$(join-path $script:work 'buildtrees')"

        should -invoke -modulename vbam-builder new-testinstallroot -times 0 -exactly
        should -invoke -modulename vbam-builder lock-git -times 1 -exactly -parameterfilter {
            $path -eq $script:fake_vcpkg -and $kind -eq 'inuse'
        }
        should -invoke -modulename vbam-builder unlock-git -times 1 -exactly -parameterfilter { $lock -eq 'the lock' }
    }

    it 'builds apart when the port cannot be taken out of the tree' {
        # Something depends on it, so vcpkg remove without --recurse refuses,
        # and an install over it would build nothing.
        mock -modulename vbam-builder invoke-vcpkg {
            $script:calls.add(@($args))
            $global:LASTEXITCODE = $(if ($args[0] -eq 'remove') { 1 } else { 0 })
        }

        $r = test-overlayport -port fakeport -overlay 'C:/o' -triplet x64-windows-static `
                 -work_dir $script:work -intree 6>$null

        $r.Success | should -betrue
        $script:calls[-1][0] | should -be 'install'
        $script:calls[-1] | should -contain "--x-install-root=$(join-path $script:work 'installed')"

        should -invoke -modulename vbam-builder new-testinstallroot -times 1 -exactly
        should -invoke -modulename vbam-builder unlock-git -times 1 -exactly -parameterfilter { $lock -eq 'the lock' }
    }

    it 'lets the tree''s lock go when the build throws' {
        mock -modulename vbam-builder invoke-vcpkg {
            if ($args -contains '--dry-run') { $global:LASTEXITCODE = 0; return }
            if ($args[0] -eq 'install') { throw 'vcpkg went away' }
            $global:LASTEXITCODE = 0
        }

        { test-overlayport -port fakeport -overlay 'C:/o' -work_dir $script:work -intree 6>$null } | should -throw '*went away*'

        should -invoke -modulename vbam-builder unlock-git -times 1 -exactly -parameterfilter { $lock -eq 'the lock' }
        should -invoke -modulename vbam-builder exit-buildenv -times 1 -exactly
    }

    it 'puts VCPKG_OVERLAY_PORTS back afterwards' {
        $env:VCPKG_OVERLAY_PORTS = 'C:/the/real/overlay'

        mock -modulename vbam-builder invoke-vcpkg { $global:LASTEXITCODE = 0 }

        test-overlayport -port fakeport -overlay 'C:/the/overlay' -work_dir $script:work 6>$null | out-null

        $env:VCPKG_OVERLAY_PORTS | should -be 'C:/the/real/overlay'
    }

    it 'reports a failed build, with vcpkg''s output in the log' {
        mock -modulename vbam-builder invoke-vcpkg {
            if ($args -contains '--dry-run') { $script:plan_port_only; $global:LASTEXITCODE = 0; return }
            'error: building fakeport:x64-windows-static failed with: BUILD_FAILED'
            $global:LASTEXITCODE = 1
        }

        $r = test-overlayport -port fakeport -overlay 'C:/o' -triplet x64-windows-static -work_dir $script:work 6>$null

        $r.Success     | should -befalse
        $r.DepsMissing | should -befalse
        gc $r.Log -raw | should -match 'BUILD_FAILED'
    }

    it 'does not build, or touch the tree, when the tree lacks what the port builds on' {
        mock -modulename vbam-builder invoke-vcpkg {
            $script:calls.add(@($args))
            $script:plan_with_deps
            $global:LASTEXITCODE = 0
        }

        $r = test-overlayport -port fakeport -overlay 'C:/o' -work_dir $script:work -intree 6>$null

        $r.Success     | should -befalse
        $r.DepsMissing | should -betrue
        $script:calls.count | should -be 1
        gc $r.Log -raw | should -match 'zlib:x64-windows-static'
    }

    it 'hands a plan that fails on the port itself to the build, as the port''s problem' {
        # A broken port fails the dry run too; that is for the fixer, not a
        # missing dependency.
        mock -modulename vbam-builder invoke-vcpkg {
            $script:calls.add(@($args))
            'error: fakeport/vcpkg.json: mismatched type'
            $global:LASTEXITCODE = 1
        }

        $r = test-overlayport -port fakeport -overlay 'C:/o' -work_dir $script:work 6>$null

        $r.Success     | should -befalse
        $r.DepsMissing | should -befalse
        $script:calls.count | should -be 2
    }

    it 'takes the spec from the triplet''s port list when none is given' {
        mock -modulename vbam-builder invoke-vcpkg { $script:calls.add(@($args)); $global:LASTEXITCODE = 0 }

        test-overlayport -port wxwidgets -overlay 'C:/o' -triplet x64-windows-static -work_dir $script:work 6>$null | out-null

        $script:calls[-1][1] | should -be 'wxwidgets[core]'
    }

    it 'clears what an earlier build left' {
        $old = join-path $script:work 'buildtrees/fakeport'
        ni -it dir $old -force | out-null
        [IO.File]::WriteAllText((join-path $old 'stale.log'), 'old')

        mock -modulename vbam-builder invoke-vcpkg { $global:LASTEXITCODE = 0 }

        test-overlayport -port fakeport -overlay 'C:/o' -work_dir $script:work 6>$null | out-null

        test-path (join-path $old 'stale.log') | should -befalse
    }

    it 'leaves the checkouts alone with -noupdate' {
        mock -modulename vbam-builder invoke-vcpkg { $global:LASTEXITCODE = 0 }

        & $script:vbam { $script:updated_toolkits.clear() }

        test-overlayport -port fakeport -overlay 'C:/o' -work_dir $script:work -noupdate 6>$null | out-null

        & $script:vbam { $script:updated_toolkits[''] } | should -betrue

        & $script:vbam { $script:updated_toolkits.clear() }
    }
}

describe 'get-plannedbuilds' {

    it 'names what will be built, features and versions aside' {
        & $script:vbam { get-plannedbuilds @args } @(
            'The following packages are already installed:'
            '    zlib:x64-windows-static@1.3.1'
            'The following packages will be built and installed:'
            '    wxwidgets[core]:x64-windows-static@3.9.0-4#18 -- C:\o\wxwidgets'
            '  * expat:x64-windows-static@2.7.3'
            '  * vcpkg-cmake:x64-windows@2024-04-23'
            'Additional packages (*) will be modified to complete this operation.'
        ) | should -be @('wxwidgets', 'expat', 'vcpkg-cmake')
    }

    it 'takes the section for rebuilds as well' {
        & $script:vbam { get-plannedbuilds @args } @(
            'The following packages will be rebuilt and installed:'
            '    tiff[core]:x64-windows-static@4.7.2'
        ) | should -be @('tiff')
    }

    it 'gives nothing for a plan with nothing to build' {
        @(& $script:vbam { get-plannedbuilds @args } @('All requested packages are currently installed.')).count |
            should -be 0
    }
}

describe 'new-testinstallroot' {

    beforeeach {
        $script:case = join-path $script:root "ir-$([guid]::NewGuid().tostring('n').substring(0, 8))"
        $script:from = join-path $script:case 'installed'
        $script:to   = join-path $script:case 'test-installed'

        foreach ($f in 'vcpkg/status', 'vcpkg/info/zlib_1.3_x64-windows-static.list',
                       'x64-windows-static/include/zlib.h', 'x64-windows-static/lib/zlib.lib',
                       'x64-windows/tools/tool.exe', 'arm64-windows/include/other.h') {
            $path = join-path $script:from $f
            ni -it dir (split-path $path) -force | out-null
            [IO.File]::WriteAllText($path, "original $f")
        }

        mock -modulename vbam-builder invoke-vcpkg { $script:remove_args = @($args); $global:LASTEXITCODE = 0 }
    }

    it 'links the triplets asked for and copies the database' {
        & $script:vbam { new-testinstallroot @args } -from $script:from -to $script:to `
            -triplets 'x64-windows-static','x64-windows'

        test-path (join-path $script:to 'x64-windows-static/include/zlib.h') | should -betrue
        test-path (join-path $script:to 'x64-windows/tools/tool.exe')        | should -betrue
        test-path (join-path $script:to 'vcpkg/info/zlib_1.3_x64-windows-static.list') | should -betrue

        # Only the triplets the build reads.
        test-path (join-path $script:to 'arm64-windows') | should -befalse
    }

    it 'leaves the tree alone when the copy is changed' {
        & $script:vbam { new-testinstallroot @args } -from $script:from -to $script:to -triplets 'x64-windows-static'

        # What vcpkg does to an install root: removes files, rewrites the database.
        ri (join-path $script:to 'x64-windows-static/include/zlib.h')
        [IO.File]::WriteAllText((join-path $script:to 'vcpkg/status'), 'rewritten')

        gc (join-path $script:from 'x64-windows-static/include/zlib.h') | should -be 'original x64-windows-static/include/zlib.h'
        gc (join-path $script:from 'vcpkg/status') | should -be 'original vcpkg/status'
    }

    it 'removes the port from the copy and only from the copy' {
        & $script:vbam { new-testinstallroot @args } -from $script:from -to $script:to `
            -triplets 'x64-windows-static' -port 'wxwidgets' -triplet 'x64-windows-static'

        $script:remove_args | should -be @('remove', 'wxwidgets:x64-windows-static', '--recurse',
                                           "--x-install-root=$([IO.Path]::GetFullPath($script:to))")
    }

    it 'starts again from nothing' {
        ni -it dir (join-path $script:to 'x64-windows-static/stale') -force | out-null

        & $script:vbam { new-testinstallroot @args } -from $script:from -to $script:to -triplets 'x64-windows-static'

        test-path (join-path $script:to 'x64-windows-static/stale') | should -befalse
    }

    it 'refuses to work on the tree''s own install root' {
        { & $script:vbam { new-testinstallroot @args } -from $script:from -to "$($script:from)/" `
              -triplets 'x64-windows-static' -port 'zlib' -triplet 'x64-windows-static' } |
            should -throw "*is the tree's own install root*"

        test-path (join-path $script:from 'x64-windows-static/include/zlib.h') | should -betrue
        should -invoke -modulename vbam-builder invoke-vcpkg -times 0 -exactly
    }

    it 'refuses an install root inside the tree''s, or the tree''s inside it' {
        { & $script:vbam { new-testinstallroot @args } -from $script:from -to (join-path $script:from 'x64-windows-static') `
              -triplets 'x64-windows-static' } | should -throw '*overlaps it*'

        { & $script:vbam { new-testinstallroot @args } -from $script:from -to $script:case `
              -triplets 'x64-windows-static' } | should -throw '*overlaps it*'

        test-path (join-path $script:from 'x64-windows-static/include/zlib.h') | should -betrue
    }

    it 'takes a sibling whose name starts the same as a different directory' {
        & $script:vbam { new-testinstallroot @args } -from $script:from -to "$($script:from)-test" -triplets 'x64-windows-static'

        test-path "$($script:from)-test/x64-windows-static/include/zlib.h" | should -betrue
    }
}

describe 'get-fixercommand' {

    beforeall {
        $script:saved_home = $env:HOME
        $script:saved_profile = $env:USERPROFILE
        $script:fake_home = join-path $script:root 'home'
        ni -it dir (join-path $script:fake_home '.local/bin') -force | out-null
    }

    afterall {
        $env:HOME = $script:saved_home
        $env:USERPROFILE = $script:saved_profile
    }

    beforeeach {
        $env:HOME = $script:fake_home
        $env:USERPROFILE = $script:fake_home
        gci (join-path $script:fake_home '.local/bin') | ri -force
    }

    it 'takes the command from PATH' {
        & $script:vbam { get-fixercommand @args } ([PSCustomObject]@{ Command = 'git' }) |
            should -be (@(get-command git -commandtype application)[0].source)
    }

    it 'finds it in ~/.local/bin when PATH does not have it, as in a scheduled task' {
        $name = $(if ($iswindows) { 'fixer-only-in-home.exe' } else { 'fixer-only-in-home' })
        $file = join-path $script:fake_home ".local/bin/$name"
        [IO.File]::WriteAllText($file, '')

        & $script:vbam { get-fixercommand @args } ([PSCustomObject]@{ Command = 'fixer-only-in-home' }) |
            should -be (resolve-path $file).providerpath
    }

    it 'gives nothing when it is in neither' {
        & $script:vbam { get-fixercommand @args } ([PSCustomObject]@{ Command = 'no-such-fixer-anywhere' }) |
            should -benullorempty
    }
}
