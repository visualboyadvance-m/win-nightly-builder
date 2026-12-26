# win-nightly-builder

The scripts that build [visualboyadvance-m](https://github.com/visualboyadvance-m/visualboyadvance-m)'s
nightly builds and the vcpkg binary packages they and its developers build
against, and publish both to <https://nightly.visualboyadvance-m.org/>.

Despite the name it runs on Windows, Linux and macOS. On Windows the jobs are
scheduled tasks; on Linux they are systemd user units; on macOS, launchd
daemons.

Everything is PowerShell: Windows PowerShell 5.1 for the scheduled tasks on
Windows, PowerShell 7 (`pwsh`) everywhere else. The shared code is the module
`vbam-builder.psm1`. Every script imports it, and its comments say why things
are done the way they are.

## Layout

The module finds everything relative to a root directory:

| Platform | Root |
|----------|------|
| Windows, host named `win-builder*` | the drive root, so `C:\source\repos`, `C:\logs` |
| Windows, other hosts | `%USERPROFILE%` |
| Linux, macOS | `$HOME` |

Under the root:

- `source/repos/` holds the checkouts: this repo, `vcpkg`, `vcpkg-overlay`
  and `visualboyadvance-m`. On Windows there is also a `vcpkg-<toolkit>` tree
  for each MSVC toolkit in `msvc-toolkits:`.
- `logs/` holds one log per job, appended to by each run.

## Setup

```powershell
./setup.ps1            # everything this platform needs
./setup.ps1 -modules   # only the PowerShell modules
```

`setup.ps1` is safe to run again. It does the following:

- **Installs the PowerShell modules:** `powershell-yaml` and Pester 5 or later
  everywhere, and `ThreadJob` for Windows PowerShell, which doesn't have it
  built in. Windows PowerShell comes with Pester 3.4, which can't run the
  tests.
  - On Windows it relaunches itself elevated, in Windows PowerShell, so the
    modules go under `C:\Program Files\WindowsPowerShell\Modules`, where both
    editions find them.
  - On Linux and macOS it installs them for all users through `sudo`, or for
    the current user if `sudo` can't be used.
- **Makes the VM settings the tasks rely on** (Windows only). A reboot
  afterwards picks up the page file.
- **Registers the maintenance jobs:** everything in the [table below](#the-jobs)
  except the nightly and the daily.
- **Moves old cron jobs and LaunchAgents to launchd daemons** (macOS only).
  It removes the crontab lines for `update-repos.sh` and `vcpkg-daily.sh`, and
  the LaunchAgents in `~/Library/LaunchAgents` that ran those or the
  `mac-nightly-builder` builder. If one of them ran the daily or the nightly,
  it installs that job's daemon in its place, so the machine keeps running it.
  Every daemon already installed is brought up to date with its template.
- **Keeps the machine itself in order, and moves old cron jobs to systemd
  timers** (Linux only). See [Linux: systemd units](#linux-systemd-units).

The nightly and the daily are left out on purpose. Which of them a machine
runs, and for which triplets, is decided per machine, and two of them on one
checkout race each other. Register them by hand (see [Registering the nightly
and the daily](#registering-the-nightly-and-the-daily)).

The module runs `setup.ps1 -modules` by itself when it is loaded without the
YAML module.

## builder.yml

`builder.yml` says what gets built. The module reads it when it loads, and an
unknown key or a malformed value is an error that stops the run. The file's
own comments explain why each list holds what it does. In outline:

| Key | What it holds |
|-----|---------------|
| `triplets:` | The triplets each platform (`windows`, `linux`, `macos`) builds, in build order. The host triplet is always moved first. Linux keeps only the triplet that matches the host's architecture. |
| `android-triplets:` | The Android cross triplets. They are built only with `--android`, on Linux and macOS. |
| `primary-triplet:` | Per platform, the triplet a master overlay port update is test-built on before it's published. The package from that build is installed into that triplet's vcpkg tree. If this host doesn't build the named triplet, the host triplet is used instead. |
| `msvc-toolkits:` | The MSVC toolkits besides the default one. Each has its own vcpkg tree (`vcpkg-v143`). |
| `targets:` | Named groups of triplets, each a list of regexes matched against the triplet name. A triplet is in every target one of whose patterns it matches. `android` is built in. |
| `port-features:` | Ports whose features differ by target. `common` applies everywhere. `windows`, `linux` and `macos` add features on that platform. `android` and any target from `targets:` take `remove:`/`add:` lists. |
| `dep-ports:` | The ports packaged for every triplet (`common`), the ones each platform puts in front of them (`windows`, `linux`, `macos`), and Android's additions (`android: add:`). |
| `skip-ports:` | Ports a target's triplets never get, keyed by target or `android`. |
| `host-dep-ports:` | Build tools, built only for the triplets that can host a build. |
| `overlay-ports:` | The overlay repos. Each has a `name:` and a `directory-path:`, which can be absolute, start with `~`, or be relative to this directory. The first is the one builds use; `VCPKG_OVERLAY_PORTS` overrides it. |
| `master-overlay-ports:` | Overlay ports pinned to a commit on an upstream branch and moved to its head by every daily. See [Master overlay ports](#master-overlay-ports). |
| `build-jobs:` | How many compile jobs the `daily` and the `nightly` may run at once: vcpkg's, through `VCPKG_MAX_CONCURRENCY`, and the nightly's ninja. `0` leaves them at the default, the core count plus one. |
| `port-fixer:` | The Claude Code command that fixes a master port update that doesn't build: `command`, `attempts`, `timeout-minutes` and `model`. |

Quote any port spec that has features, as in `'liblzma[tools]'`. An unquoted
one parses on a line of its own but is a syntax error inside `[ ]`.

`VBAM_BUILDER_CONFIG` names a different file to read instead. The tests use
this.

### local-build.yml

A builder that needs something different keeps it in `local-build.yml`, in
the same directory as `builder.yml`. The file is git-ignored and holds only
what it changes.

It is merged into `builder.yml` key by key, all the way down:

- A mapping is merged with the one it overrides.
- A list or a scalar replaces the one it overrides, whole.

For example, this changes exactly two values:

```yaml
primary-triplet:
  windows: x64-windows
port-fixer:
  model: opus
```

A `triplets: windows:` list in `local-build.yml`, by contrast, would replace
that machine's whole list of Windows triplets.

The merged result is checked like `builder.yml` itself, so a typo in either
file is an error.

## Scripts

Every script that builds takes the triplet options below, read by
`resolve-triplets` in the module. Options are spelled with one dash or two,
and any other argument is an error.

| Option | Meaning |
|--------|---------|
| `--triplets t1 t2 …`, `--triplets=t1,t2` | Build only these triplets. `x64` stands for `x64-windows-static`, and `x64-mingw` for `x64-mingw-static`. |
| `--toolkit v143` | Build with that MSVC toolkit instead of the default. With no `--triplets`, this means every triplet the toolkit applies to. |
| `--android` | Build the Android triplets instead (Linux and macOS). |
| `-f`, `--force` | Build even when nothing has changed. |

### vcpkg-daily.ps1

The daily. For each triplet, it does the following:

1. Pulls vcpkg and the overlay.
2. Updates the master overlay ports.
3. Removes out-of-date packages and installs or upgrades the `dep-ports` and
   `host-dep-ports`.
4. Packs everything installed and uploads the packages to the server.
5. Removes packages from the trees and the server that no triplet asks for
   any more.

```powershell
./vcpkg-daily.ps1
./vcpkg-daily.ps1 --triplets x64-windows-static --packages wxwidgets
./vcpkg-daily.ps1 --android
```

Besides the triplet options, it takes these:

| Option | Meaning |
|--------|---------|
| `--packages p1 p2 …`, `--packages=p1,p2` | Only these ports, and everything that depends on them. |
| `--skip-packages p1 …`, `--skip-packages=p1,p2` | Leave these ports out. |
| `--disable-master-update` | Don't update the master overlay ports this run. `--disable-wx-update` is the older spelling. |

A master overlay port whose update fails is reported at the end of the run,
and the run then fails.

Once the packages are packed, the daily empties `buildtrees` and `packages` in
each vcpkg tree it holds the lock for, keeping the log files at the top of each
`buildtrees/<port>`. Nothing reads them after a build: the packages are packed
from `installed`, and a failed build's logs are copied to `logs/build-failures`
during the run.

### build-nightly.ps1

The nightly. It does the following:

1. Pulls `visualboyadvance-m`.
2. Compares it against the last commit it built and published in full.
3. If anything changed, or with `--force`, builds the emulator for each
   triplet and uploads the result.

It builds only `x64-windows-static`, `x86-mingw-static`,
`arm64-windows-static`, and the Android triplets under `--android`. Android
uses a checkout of its own.

### build-deps.ps1

This does what the daily does for each triplet, without packing or uploading:

1. Updates the host tools.
2. Installs and upgrades the dep ports.
3. Builds the emulator against them, as a check.

It takes the triplet options.

### download-packages.ps1

For each triplet, this configures the emulator with
`-DVCPKG_SOURCE_PACKAGES=FALSE`, which downloads the published binary packages
instead of building them. Use it to check that what was published restores.
It takes the triplet options.

### test-overlay-port.ps1

This builds one overlay port on one triplet, against what that triplet already
has installed, and exits 0 if the port builds. The port fixer runs it after
each change; it works the same way by hand:

```powershell
./test-overlay-port.ps1 -port wxwidgets
./test-overlay-port.ps1 -port wxwidgets -overlay C:/source/repos/.tmp/mp-wxwidgets/overlay
```

| Parameter | Meaning |
|-----------|---------|
| `-port` | The port to build. Required. |
| `-overlay` | The overlay directory to take it from. Defaults to `VCPKG_OVERLAY_PORTS`, then the first entry in `overlay-ports:`. |
| `-triplet` | The triplet. Defaults to `primary-triplet:`. |
| `-spec` | What to build, with features. Defaults to what the triplet's port list asks for. |
| `-update` | Pull the vcpkg and overlay checkouts first. Without it they are left as they are. |

### update-repos.ps1

This pulls the builder's checkouts under `source/repos` that are on a clean
`master`. It skips any checkout a build is using rather than waiting for it,
and runs hourly. `mac-nightly-builder`, `orgsite` (the website) and
`vbam-tx-updater` are pulled only where they are checked out.

### weekly-reboot.ps1 (Windows)

This installs Windows updates and restarts the machine for them. `setup.ps1`
sets Windows Update to download only, because Windows restarted for updates
mid-build whatever it was told. Once no build is running, this installs what
was downloaded and restarts if an update needs it or a restart is pending.
It waits for running builds until the deadline, then gives up until next
week. With nothing to install and no restart pending, it does nothing.

| Parameter | Meaning |
|-----------|---------|
| `-poll` | How often to check for running builds. Default `00:10:00`. |
| `-deadline` | When to stop waiting. Default 12:30 today. |
| `-whatif` | Report what would happen, and install and restart nothing. |

### weekly-cleanup.ps1 (Windows)

This frees disk space that the tools leave taken. Each step reports what it
freed, and a step that fails doesn't stop the rest:

- vcpkg's `buildtrees` and `packages`, in any tree no run is building in.
  This covers what the nightly, `test-overlay-port.ps1` and manual runs leave.
- scoop's old app versions and download cache.
- MSYS2's pacman package cache.
- Visual Studio's download cache, unless the installer is running. `setup.ps1`
  also sets the `KeepDownloadedPayloads` policy to 0, so the installer stops
  keeping what it downloads.
- Files older than a week in the user's TEMP, Windows' TEMP and
  `source/repos/.tmp`.
- The Delivery Optimization cache.
- Superseded Windows components (DISM `/StartComponentCleanup`, without
  `/ResetBase`, so installed updates can still be uninstalled).

| Parameter | Meaning |
|-----------|---------|
| `-days` | How old a file in TEMP has to be to be deleted. Default 7. |

### update-vs.ps1, update-winget.ps1, update-winget-user.ps1, update-scoop.ps1, msys2-update.ps1 (Windows)

These upgrade the build tools: Visual Studio, winget packages, scoop packages,
and MSYS2 (`pacman -Syu`). They take no options.

winget refuses to upgrade the user's portable packages, such as ccache and
ninja, from an elevated process. So `update-winget.ps1` runs elevated and
upgrades the rest, its log saying "not permitted from an administrator context"
for each portable package with an upgrade, and then starts the task for
`update-winget-user.ps1`, which upgrades only the portable ones and is not
elevated.

### run-tests.ps1

This runs the Pester tests in a clean session, under whichever PowerShell
starts it, and exits with the number of failures.

```powershell
pwsh       ./run-tests.ps1
powershell ./run-tests.ps1
./run-tests.ps1 -tests ./builder-config.tests.ps1
./run-tests.ps1 -filter '*VCPKG_ROOT*'
```

| Parameter | Meaning |
|-----------|---------|
| `-tests` | The test files. Default `*.tests.ps1`. |
| `-filter` | A wildcard matched against each test's full name. |
| `-output` | Pester's verbosity: `none`, `normal`, `detailed` (the default) or `diagnostic`. |

The test files:

- `vbam-builder.tests.ps1` covers the module.
- `builder-config.tests.ps1` covers reading `builder.yml` and
  `local-build.yml`, and the lists built from them.
- `master-overlay-port.tests.ps1` covers the master port updater, against a
  local git origin and a stand-in `claude`.

## Master overlay ports

Every daily calls `update-masteroverlayport` for each `master-overlay-ports:`
entry (today, `wxwidgets` following wxWidgets `master`). For each port it does
the following:

1. Reads the upstream branch's head, the commits upstream pins its submodules
   to, the archive hashes and the upstream version.
2. If those differ from the port's pins, writes the new ones into the port's
   `portfile.cmake` and `vcpkg.json` in a git worktree of the overlay, and
   commits.
3. Builds the port on the primary triplet, installing it into that triplet's
   real vcpkg tree, so the daily doesn't build it again.
4. If the build fails, runs Claude Code in batch mode in the worktree, up to
   `port-fixer: attempts` times. The prompt has the failure and the log, and
   tells Claude to fix the port, check the fix with `test-overlay-port.ps1`,
   and commit. The build is then tried again.
5. Once the build passes, pushes the update to the overlay's branch. If the
   push is rejected, it rebases and pushes again. If another builder has
   already pushed the same pins, the update counts as done.
6. If the build never passes, leaves the port at its old pins and saves the
   attempt on the branch `master-update-failed/<port>` for a person to look at.

Claude is run as follows:

- The command is `claude -p --dangerously-skip-permissions`, since nobody is
  there to answer a prompt.
- It runs under the builder's own account and Claude Code login.
- It is stopped after `timeout-minutes`.
- The command is looked up on `PATH` and in `~/.local/bin`.
- Leave `port-fixer: model` empty to use the CLI's default model.

## The jobs

All times are local to the machine. Logs go to `<root>/logs/`.

### Windows: scheduled tasks

Each is registered by its `register-*.ps1` script. The tasks run as the
current user, logged on or not (S4U), with highest privileges, in Windows
PowerShell.

| Task | Script | When | Log | Registered by |
|------|--------|------|-----|---------------|
| VBAM Hourly Update Repos | `update-repos.ps1` | hourly | `update-repos.log` | `register-update-repos-task.ps1` (setup) |
| VBAM Visual Studio Nightly Upgrade | `update-vs.ps1` | 08:00 | `update-vs.log` | `register-update-vs.ps1` (setup) |
| VBAM winget Nightly Upgrade | `update-winget.ps1` | 09:00 | `update-winget.log` | `register-update-winget.ps1` (setup) |
| VBAM winget User Nightly Upgrade (not elevated) | `update-winget-user.ps1` | after the one above | `update-winget-user.log` | `register-update-winget-user.ps1` (setup) |
| VBAM scoop Nightly Upgrade | `update-scoop.ps1` | 10:00 | `update-scoop.log` | `register-update-scoop.ps1` (setup) |
| MSYS2 Daily Update | `msys2-update.ps1` | 12:00 | `msys2-update.log` | `register-msys2-update-task.ps1` (setup) |
| VBAM vcpkg Daily Upgrade | `vcpkg-daily.ps1` | 13:00 | `vcpkg-daily.log` | `register-vcpkg-task.ps1` |
| VBAM Nightly | `build-nightly.ps1` | 23:00 | `build-nightly.log` | `register-nightly-task.ps1` |
| VBAM Nightly Intel | `build-nightly.ps1 --triplets x64-windows-static x86-mingw-static` | 23:00 | `build-nightly-intel.log` | `register-nightly-intel-task.ps1` |
| VBAM Nightly ARM64 | `build-nightly.ps1 --triplets arm64-windows-static` | 23:00 | `build-nightly-arm64.log` | `register-nightly-arm64-task.ps1` |
| VBAM Weekly Cleanup | `weekly-cleanup.ps1` | Sundays 05:00 | `weekly-cleanup.log` | `register-weekly-cleanup.ps1` (setup) |
| VBAM Weekly Reboot | `weekly-reboot.ps1` | Sundays 07:00 | `weekly-reboot.log` | `register-weekly-reboot.ps1` (setup) |

"(setup)" means `setup.ps1` registers the task.

The order of the day matters. The tool upgrades finish before the daily starts
at 13:00, and the x86 MinGW builds use MSYS2's compiler, so the daily mustn't
start while MSYS2 is upgrading. The daily is meant to finish before the
nightly at 23:00. When it doesn't, the nightly waits on the vcpkg trees'
locks.

### Linux: systemd units

The builder's jobs are systemd user units, in `systemd/`. Install them into
`~/.config/systemd/user/` and enable the timers. `setup.ps1` does this for
`vbam-update-repos` and turns on lingering, so the units run without anyone
logged in.

| Timer | Runs | When | Log |
|-------|------|------|-----|
| `vbam-update-repos.timer` | `update-repos.ps1` | hourly | `update-repos.log` |
| `vbam-vcpkg-daily.timer` | `vcpkg-daily.ps1` | 09:00 | `vcpkg-daily.log` |
| `vbam-vcpkg-daily-android.timer` | `vcpkg-daily.ps1 --android` | 13:00 | `vcpkg-daily-android.log` |
| `vbam-nightly-android.timer` | `build-nightly.ps1 --android` | 23:00 | `build-nightly-android.log` |
| `vbam-tx-pull.timer` | `vbam-tx-updater/tx-pull` | hourly | `tx-updater.log` |

The three builds run at `Nice=19` and best-effort I/O priority 7, as
`nice -n 19 ionice -c 2 -n 7` ran them from cron. `vbam-tx-pull` runs only
where there is a checkout of `vbam-tx-updater`, which pushes the translations
from Transifex.

Enable a timer by hand like this:

```sh
cp systemd/vbam-vcpkg-daily.{service,timer} ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now vbam-vcpkg-daily.timer
```

The Android units set `ANDROID_HOME`, `ANDROID_NDK_HOME` and `JAVA_HOME`
themselves. A builder whose NDK or JDK is not the one they name puts its own
in `~/.config/vbam-builder/android.env`, which both units read and which
overrides them:

```sh
ANDROID_NDK_HOME=/home/me/Android/Sdk/ndk/29.0.14206865
ANDROID_NDK_ROOT=/home/me/Android/Sdk/ndk/29.0.14206865
JAVA_HOME=/usr/lib64/jvm/java-21-openjdk
```

`setup.ps1` also looks after the machine itself, with system units from
`systemd/system/` that it installs in `/etc/systemd/system` through `sudo`.
Their output goes to the journal.

| Timer | Runs | When |
|-------|------|------|
| `vbam-journal-vacuum.timer` | `journalctl --vacuum-size=500M` | daily |
| `vbam-btrfs-balance.timer` | `btrfs filesystem balance start -dusage=5 -musage=5 /` | daily, where `/` is btrfs |
| `vbam-btrfs-defrag.timer` | `btrfs filesystem defrag /` | daily, where `/` is btrfs |

It keeps the journal on disk, with `Storage=persistent` in
`/etc/systemd/journald.conf.d/90-vbam-builder.conf`.

It moves old cron jobs to the timers above. It removes the crontab lines that
ran `update-repos`, the vcpkg daily, the Android daily, the Android nightly,
`tx-pull`, the journal vacuum and the btrfs jobs, and keeps a copy of the old
crontab in `~/logs/crontab.bak-<time>`. If the crontab ran the daily, the
Android jobs or `tx-pull`, it installs that job's timer first, so the machine
keeps running it.

### macOS: launchd daemons

The job definitions are in `launchd/`. Each file is a template: `@USER@`,
`@HOME@` and `@REPO@` (this checkout) are filled in when it is installed.

The jobs are installed in `/Library/LaunchDaemons` rather than as
LaunchAgents, so they run with nobody logged in, like the Windows tasks and
the Linux units. Each one's `UserName` key runs it as the builder's user, not
as root.

Each daemon sets the environment the scripts need, because launchd starts a
job with almost none:

- `PATH`, covering Nix, Homebrew and MacPorts;
- `LC_ALL=C` and `TZ=UTC`;
- for the Android jobs, `ANDROID_HOME` and `ANDROID_NDK_HOME` under
  `~/Library/Android/sdk`, and `JAVA_HOME` from `/usr/libexec/java_home`.
  Keep the NDK version in the plist in step with the installed one.

Output is appended to `~/logs/`. `setup.ps1` installs and loads
`org.visualboyadvance-m.update-repos`.

| Daemon | Runs | When | Log |
|--------|------|------|-----|
| `org.visualboyadvance-m.update-repos` | `update-repos.ps1` | hourly | `update-repos.log` |
| `org.visualboyadvance-m.vcpkg-daily` | `vcpkg-daily.ps1` | 09:00 | `vcpkg-daily.log` |
| `org.visualboyadvance-m.vcpkg-daily-android` | `vcpkg-daily.ps1 --android` | 13:00 | `vcpkg-daily-android.log` |
| `org.visualboyadvance-m.nightly-android` | `build-nightly.ps1 --android` | 23:00 | `build-nightly-android.log` |
| `org.visualboyadvance-m.nightly-mac` | `../mac-nightly-builder/builder` | 23:00 | `builder.log` |

The macOS nightly is the `builder` script of the `mac-nightly-builder`
checkout next to this one. It writes and rotates `builder.log` itself, and
runs under a zsh login shell. Its daemon sets `SessionCreate`, so the job gets
a security session of its own with the user's keychain search list; without
it, codesign can't find the signing identity in the login keychain.
`update-repos.ps1` pulls that checkout on the machines that have it.

The notarization step reads the `AC_PASSWORD` notarytool profile. By default
`notarytool store-credentials` keeps it in the data protection keychain, which
only a logged-in session has, so the daemon can't read it there. Store it in
the login keychain file instead, once, from a logged-in session:

```sh
xcrun notarytool store-credentials AC_PASSWORD --apple-id <Apple ID> \
    --team-id <team ID> --keychain ~/Library/Keychains/login.keychain-db
```

The times are the Mac's local time. A run missed while the Mac was asleep
starts when it wakes.

To install one by hand, fill in the template, install it owned by root, and
load it:

```sh
label=org.visualboyadvance-m.vcpkg-daily
repo=$HOME/source/repos/win-nightly-builder
mkdir -p ~/logs
sed -e "s|@USER@|$(id -un)|g" -e "s|@HOME@|$HOME|g" -e "s|@REPO@|$repo|g" \
    "$repo/launchd/$label.plist" > /tmp/$label.plist
sudo install -m 644 -o root -g wheel /tmp/$label.plist /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/$label.plist
```

launchd refuses a daemon whose file isn't owned by root or is writable by
anyone else, which is why the file goes through `install`.

After editing an installed plist, unload it and load it again:

```sh
sudo launchctl bootout system/$label
sudo launchctl bootstrap system /Library/LaunchDaemons/$label.plist
```

These commands check on a daemon, run it now, and remove it:

```sh
sudo launchctl print system/$label       # its state, last exit status and schedule
sudo launchctl kickstart system/$label   # run it now
sudo launchctl bootout system/$label && sudo rm /Library/LaunchDaemons/$label.plist
```

`update-repos.sh` and `vcpkg-daily.sh` are the old cron wrappers. Nothing runs
them once `setup.ps1` has moved a machine to launchd; they're kept so a Mac
still on cron keeps working until then.

## Registering the nightly and the daily

On Windows, run one nightly script, the one for the triplets this machine
builds, and `register-vcpkg-task.ps1`, from an elevated prompt. All three
nightly tasks start at 23:00 and pull the same checkout. Register only one of
them per machine: if two are registered, whichever pulls first leaves the
other nothing to build.

On Linux, enable the daily and nightly timers as shown above. On macOS,
install the daemons for the daily and nightly jobs this machine runs, as shown
above.
