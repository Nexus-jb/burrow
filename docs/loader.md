# How the tweak loader works

The loader is a small C library. When it is loaded into a process, it loads
each tweak in the tweak directory whose filter matches that process, unless
the user has turned the tweak off there. The source is `src/loader.c`.

On a rootless jailbreak the tweak directory is `/var/jb/usr/lib/TweakInject`
and the loader settings are `/var/jb/etc/burrow/loader.plist`. On RootHide
they are the same paths in its hidden root (see [RootHide](#roothide)).
The package's link at `usr/lib/TweakLoader.dylib` makes it the jailbreak's
tweak loader, as [The system's loader and engine](#the-systems-loader-and-engine)
explains.

## Filters

A tweak `Foo.dylib` comes with a filter `Foo.plist` beside it, in the format
Cydia Substrate documented. The property list may be XML, binary or
OpenStep. Its `Filter` dictionary can hold:

| Key | Matches when |
| --- | ------------ |
| `Bundles` | a bundle with one of these identifiers, or the identifier in lower case, is loaded: the app itself or a framework it uses, such as `com.apple.UIKit` |
| `Executables` | the last component of the executable's path is one of these names |
| `Classes` | one of these Objective-C classes exists in the process |
| `CoreFoundationVersion` | one number: `kCFCoreFoundationVersionNumber` is at least that number; two numbers: never (see below) |

Within one key, any entry may match. The keys combine the way ElleKit, the
tweak loader that rootless tweaks are made and tested with, combines them:

- `CoreFoundationVersion`, when present, must match;
- then any one of `Bundles`, `Classes` and `Executables` is enough.

Cydia Substrate documented that every key present must match unless `Mode`
is `Any`. Burrow follows ElleKit instead, so that tweaks load where they load
today. `Mode` is accepted and changes nothing.

A tweak is not loaded when:

- it has no filter, or its filter cannot be read;
- its `Filter` dictionary has none of `Bundles`, `Classes` and
  `Executables`, even if it has `CoreFoundationVersion`, as in ElleKit;
- its `CoreFoundationVersion` holds two numbers. Cydia Substrate documented
  them as a range, but ElleKit's loader never loads such a tweak, so none
  of them has run on a jailbreak that uses ElleKit. Burrow does the same, so
  that switching loaders does not start loading untested tweaks. Any other
  `CoreFoundationVersion` that is not one number sets no condition, as in
  ElleKit;
- the library cannot be loaded. The loader logs the reason and goes on with
  the next tweak.

Before the first tweak that is not a tweak manager, the loader opens
`/var/jb/usr/lib/ellekit/OldABI.dylib` when it is installed, as ElleKit's
loader does. Tweaks built for arm64e with the ABI from before iOS 14 crash
without it, in the Objective-C runtime, while they are loaded. Tweaks are
opened with `RTLD_LAZY`, the mode ElleKit's loader uses.
`burrowctl check` lists the tweaks, and the libraries they load, with the old
ABI, and the tweaks with two `CoreFoundationVersion` numbers.

In arm64e processes, when the shim is not installed or cannot be loaded,
the loader skips tweaks whose arm64e code uses only the old ABI and logs
why, instead of letting them crash the process. A tweak with a slice for
each ABI loads the new one and is not skipped. The tests check the reading
of the ABI from Mach-O headers.

While the loader opens a tweak, it names the thread `Burrow: loading
<tweak>` and then gives the thread its name back, so that a crash report
names the tweak even when the crash comes before any of its code runs (see
[safe-mode.md](safe-mode.md)).

Tweaks are loaded in the order of their names, compared byte by byte, so
`000First.dylib` loads before `Alpha.dylib`. Files whose names start with a
dot are skipped.

A tweak whose property list sets `IsTweakManager` to true, beside `Filter`,
is a tweak manager: a tweak that decides about other tweaks, such as one
that turns tweaks off per app. Matching tweak managers are loaded before
every other tweak, whatever their names, and only when at least one other
tweak is to be loaded.

When the environment variable `_MSSafeMode` or `_SafeMode` is `1`, the
convention from Cydia Substrate for starting a process without tweaks, the
loader loads nothing. On Dopamine the loader does not see them: its spawn
hook removes both variables from a new process's environment and injects
nothing into that process, so no tweak loader runs there at all.

## Turning tweaks off

The loader settings can only turn tweaks off; they never load a tweak that
its filter does not match. A tweak is named by its file name without
`.dylib`, and `*` stands for every tweak:

```xml
<dict>
    <key>DisabledTweaks</key>
    <array>
        <string>Foo</string>
    </array>
    <key>DisabledInProcesses</key>
    <dict>
        <key>com.example.bank</key>
        <array>
            <string>*</string>
        </array>
        <key>SpringBoard</key>
        <array>
            <string>Bar</string>
        </array>
    </dict>
</dict>
```

`DisabledTweaks` turns tweaks off in every process. `DisabledInProcesses`
turns them off in one process, named by its bundle identifier or by its
executable name.

When there are no settings, nothing is turned off. When the settings exist
but cannot be read, or a key has the wrong type, the loader loads no tweaks
at all and logs why. The settings may be what keeps tweaks out of a banking
app, so a broken file must not load them by mistake.

## Processes without CoreFoundation

Most processes load CoreFoundation themselves. In a process that does not,
such as a command-line tool, CoreFoundation comes in with the loader. In
that case CoreFoundation's bundle functions can throw an exception (seen on
macOS 15), so the loader does not call them. It reads the identifiers of the
main bundle and of the loaded bundles from their `Info.plist` files instead.
Such a process has few images, so this is quick. dyld lists images in load
order, so the loader can tell which case it is in: CoreFoundation is listed
before the loader only if the process loaded it first.

A process with no tweaks in the tweak directory costs one directory read:
the loader returns before it reads any property list.

## RootHide

RootHide keeps the jailbreak's files in a hidden directory with a random
name, `/var/containers/Bundle/Application/.jbroot-<random>`, and has no
`/var/jb`. Its jailbreak opens `usr/lib/TweakLoader.dylib` in that directory
in every new process, as a rootless Dopamine opens `/var/jb/usr/lib/TweakLoader.dylib`.

The RootHide package (`iphoneos-arm64e`) has the same files as the rootless
one, built with `BURROW_ROOTHIDE`:

- The loader, burrowd and burrowctl find the hidden root from where they
  are: the path of their own file, up to the directory named `.jbroot-`,
  first as the system opened it and then with its links followed
  (`src/jbroot.c`). Outside such a directory the loader loads nothing, and
  burrowd and burrowctl stop with a message.
- RootHide's own tools, dpkg, launchctl and the shell among them, see the
  hidden root as `/`. The package's scripts and its launch daemon therefore
  start at the hidden root, and dpkg's file lists name files from it, which
  Safe Mode reads with the hidden root put in front.
- The package's links to the loader and the engine are relative, such as
  `usr/lib/TweakLoader.dylib` to `burrow/BurrowLoader.dylib`, so that they
  do not name the hidden root.
- The hidden root is under `/var/containers/Bundle/Application`, where
  iOS lets no program change a link or a file there without the entitlement
  `com.apple.private.security.storage.AppBundles`, root's included, so
  `burrowd` and `burrowctl` carry it, as RootHide's own tools do: they mark
  the guard's marker and the trial there.

The tests run the RootHide loader in a stand-in hidden root, and the package
index on a copy of one. The `burrow-tests` package for RootHide hands the
test programs real paths through RootHide's `jbroot` command. On both test
devices,
iOS 16.3.1 with rootless Dopamine and iOS 18.1.1 with RootHide, the system
mapped no code from `/tmp`, where the stand-in root is; there the loader
tests report those checks as skipped. The macOS tests
in CI run them, and the device check is Burrow's loader in the real hidden
root.

## The system's loader and engine

The Burrow package replaces ElleKit. It owns the files the jailbreak and
the tweaks use, as ElleKit's package did, and conflicts with ElleKit, so
that one of them is installed at a time:

- `/var/jb/usr/lib/TweakLoader.dylib`, which the jailbreak loads into every
  new process, is a link to `/var/jb/usr/lib/burrow/BurrowLoader.dylib`;
- `/var/jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate` and
  `libsubstrate.dylib`, `libhooker.dylib` and `libblackjack.dylib` in
  `/var/jb/usr/lib` are links to
  `/var/jb/usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate`, the
  engine. `libsubstitute` is not provided;
- `/var/jb/Library/MobileSubstrate/DynamicLibraries` is a link to the tweak
  directory, `/var/jb/usr/lib/TweakInject`.

On RootHide they are the same files in its hidden root, and the links are
relative. The package's preinst refuses a jailbreak without Dopamine's
marker, `.installed_dopamine`, since Burrow relies on the jailbreak to load
`TweakLoader.dylib`, and takes away the links and diversions of an older
Burrow that installed beside ElleKit.

### The guard

There is no other loader to go back to, so burrowd guards Burrow by turning
every tweak off: it makes the marker `/var/jb/etc/burrow/tweaks-off`, which
the loader looks for before it does anything else, and records when and
why. It does so:

- at any time, when a process crashes with Burrow's loader on the crashed
  thread and no suspect. A crash with a suspect, such as a tweak crashing
  in its constructor while the loader opens it, is that tweak's, and Safe
  Mode handles it instead;
- at any time, when a process crashes with Burrow's engine on the crashed
  thread and no suspect;
- during the 15 minute trial after each install and update of the package,
  when SpringBoard crashes twice, or a process crashes outside any image,
  as in the trampoline of a hook.

Then it restarts SpringBoard. SpringBoard comes back from a crash in about
a second, before the system has written the crash report that burrowd
reads, so the SpringBoard running when the guard acts loaded its tweaks;
restarted, it comes back without them. Other processes that already run
keep their tweaks until they start again.

`burrowctl status` shows the guard's reason, and `burrowctl resume` as root
takes the marker away and starts a new trial. Removing the package takes
the marker away too.

### SpringBoard's safe mode

Tools that offer a Safe Mode, such as buttons in Control Center, rely on
ElleKit's safe mode, and Burrow keeps it in SpringBoard:

- SpringBoard sent SIGSEGV on purpose is a request for safe mode, not a
  crash: by SpringBoard itself with `kill()`, as a Safe Mode button in
  Control Center does, since Control Center's modules run inside
  SpringBoard, or by another process, as `killall -SEGV SpringBoard` does.
  The loader's SIGSEGV handler in SpringBoard takes it: it makes ElleKit's
  file `/var/mobile/.eksafemode`, saying who sent the signal, and ends
  SpringBoard with SIGKILL, as a package manager's restart does, so that it
  starts again at once, in safe mode, and no crash report is written.
  After a clean exit launchd starts SpringBoard only when something asks
  for it, which took about 45 seconds on iOS 26.0. The kernel says nothing of who sent a SIGSEGV,
  so the handler goes by where the thread stopped: a fault names itself in
  the exception state (a data or instruction abort, or a pointer
  authentication failure), and a signal that arrives as a system call
  returns says svc there, with the call's number in x16: kill() is a Safe
  Mode button, pthread_kill() is raise(), as a crash reporter uses after it
  caught a fault, and any other call means another process sent it. A
  fault and raise() go back to what SIGSEGV did before, and end
  SpringBoard as without Burrow. A request can also arrive while a thread
  runs its own code, with an older exception state: on iOS 16.3.1 the
  kernel gave a Control Center button's `kill()` to another thread, whose
  state named a page fault. The signal information sorts these out: every
  SIGSEGV fault, on an address that is not mapped or not allowed, comes
  marked `SEGV_MAPERR` or `SEGV_ACCERR`, and a signal sent with `kill()`
  is neither, so it is taken as a request, from SpringBoard or another
  process, which the kernel does not say for SIGSEGV. Dopamine's
  systemhook closes the loader as soon as it has run, and dyld then
  unloads it, so in SpringBoard the loader keeps itself loaded before it
  catches a signal; a handler left in an unloaded loader would crash
  SpringBoard outside any image. When it cannot stay loaded, it catches
  nothing.
- When a tweak replaced the handler, burrowd takes the request from the
  crash report: EXC_CRASH (SIGSEGV), with the sender in its termination
  (`byProc`, `byPid`) and, when SpringBoard sent it, `__kill` on top of the
  crashed thread and no `_sigtramp` beneath. It neither logs it nor counts
  it for Safe Mode or the guard, makes the file and ends SpringBoard with
  SIGKILL, since it came back from the signal with its tweaks before the
  report was written: SpringBoard restarts twice then. A report of
  SpringBoard ended by burrowd itself is no crash either.
- While the file is there, the loader loads no tweaks into SpringBoard, and
  tweaks still load into every other process. The file is ElleKit's own, so
  tools that make or remove it work with Burrow too.
- burrowd shows an alert, Safe Mode, with Exit Safe Mode, which removes the
  file and restarts SpringBoard with its tweaks. So do `burrowctl
  exit-safe-mode` and a normal restart, SIGTERM or SIGINT, of SpringBoard in
  safe mode. SIGKILL, which no handler sees, keeps safe mode.

ElleKit also starts safe mode when SpringBoard crashes, and when volume up
is held as SpringBoard starts. Burrow leaves crashes to Safe Mode, which
turns off only the tweak it suspects, in the process that crashed.

`burrowctl check` reads the symbols each tweak, and each library it loads,
imports from the engine's libraries, and looks each one up in Burrow's
engine.

The results below are from before Burrow replaced ElleKit, when it
installed beside ElleKit and diverted ElleKit's loader and engine files to
put links to its own in their places, which is how the package's links
work now.

Device results with Burrow's engine in ElleKit's place:

| Device | Chip | iOS | Jailbreak | Build | Result |
| ------ | ---- | --- | --------- | ----- | ------ |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader | 0.0.0~dev.79 | `burrowctl check`: 20 tweaks; 14 of them import 4 symbols from the engine, and Burrow's engine has all four |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader | 0.0.0~dev.80 | `burrowctl engine burrow` and a respring: SpringBoard ran, and the trial ended without the guard going back |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.81 | `burrowctl loaded SpringBoard` after a respring: Burrow's engine mapped, with the ten tweaks, eight of which link the engine. Before the respring it showed no engine: the package had been reinstalled while SpringBoard ran, and a replaced file has no path left in the process, which `loaded` now explains |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.81 | Settings ran with Burrow's engine and PreferenceLoader, and showed the tweaks' settings; MessageDateTime worked in Messages |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.82 | `burrow-tests`: every suite passed for arm64 and arm64e (loader 33, Safe Mode 171) |
| iPhone XS Max | A12 | 18.1.1 | RootHide Dopamine, Burrow's loader | 0.0.0~dev.126 | `burrowctl check`: 7 tweaks; 4 of them import 4 symbols from the engine, and Burrow's engine has all four. `sudo burrowctl engine burrow` and a respring: `burrowctl loaded SpringBoard` showed Burrow's loader and engine, with Choicy, CepheiSpringBoard, ChoicySB and EasySwipe, and EasySwipe worked. The 15 minute trial ended without the guard going back |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.126 | The first rootless run with the RootHide changes. `burrowctl loaded SpringBoard`: Burrow's loader and engine, with 13 tweaks. `burrow-tests`: every suite passed for arm64 and arm64e (loader 34, with the 3 checks in a stand-in hidden root skipped; Safe Mode 294) |
| iPhone XS Max | A12 | 18.1.1 | RootHide Dopamine, Burrow's loader and engine | 0.0.0~dev.126 | The first userspace boots with Burrow's engine in place and tweak injection on, when jailbreaking again and when turning tweak injection back on: each time launchd stopped at the first app launch, in RootHide's `fix__iosConnect`, which asserts that `MSFindSymbol` finds IOSurface's `__iosService` and `__iosConnect`, and the device restarted. Jailbreaking with tweak injection off worked. With ElleKit's loader and engine, the same userspace reboot went through. See the shared cache's symbols in hooking.md |
| iPhone XS Max | A12 | 18.1.1 | RootHide Dopamine, Burrow's loader and engine | 0.0.0~dev.133 | `burrow-tests`: the six shared cache symbols the jailbreaks' hooks use were found, at ElleKit's addresses, for arm64 and arm64e. Then `burrowctl loader burrow`, `burrowctl engine burrow` and a userspace reboot with tweak injection on: launchd went through the first app launch, and `burrowctl loaded SpringBoard` showed Burrow's loader and engine with Choicy, CepheiSpringBoard and ChoicySB |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.133 | `burrow-tests`: all passed; the six shared cache symbols found at ElleKit's addresses for arm64 and arm64e |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.228 | The first build with Xcode 27.1 (#56), installed over dev.218, then a respring: `burrowctl loaded SpringBoard` showed Burrow's loader and engine with 25 tweaks |

Device results with Burrow's loader in ElleKit's place:

| Device | Chip | iOS | Jailbreak | Build | Result |
| ------ | ---- | --- | --------- | ----- | ------ |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, ElleKit | 0.0.0~dev.54 | SpringBoard crashed in the Objective-C runtime while Burrow's loader opened a tweak; the guard went back to ElleKit's loader within seconds. The likely cause: a tweak built with the old arm64e ABI, which ElleKit's loader opens the OldABI shim for |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, ElleKit | 0.0.0~dev.68 | After the loader opened the shim like ElleKit's and that tweak was rebuilt with the current ABI, SpringBoard ran with Burrow's loader, with the ten tweaks ElleKit's loader loads into it |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader | 0.0.0~dev.72 | `burrow-tests probe`: Safe Mode turned the probe tweak off in the probe and `burrowctl enable` turned it back on, but the guard also went back to ElleKit's loader, since the crash had Burrow's loader on the stack. The guard now leaves crashes with a tweak to blame to Safe Mode |
| iPhone XS Max | A12 | 18.1.1 | RootHide Dopamine, ElleKit | 0.0.0~dev.126 | `sudo burrowctl loader burrow` and a respring: SpringBoard ran with Burrow's loader and the four tweaks Choicy, CepheiSpringBoard, ChoicySB and EasySwipe, a rootless tweak converted by RootHide Patcher with its compatibility layer, and EasySwipe worked. The 15 minute trial ended without the guard going back, and Safe Mode turned nothing off. With 0.0.0~dev.125, burrowctl could not make the link in the hidden root and put ElleKit's loader back |

## Testing

`make test-loader` (macOS) and the device package run `tests/loader_tests.c`.
`scripts/build-loader-tests.sh` builds a test set: a test build of the
loader that takes its paths from the environment, seventeen test tweaks with
filters from `tests/loader/TweakInject`, and two targets:

- `loader-target`: no bundle, the Objective-C class `BurrowLoaderPlainClass`,
  and no CoreFoundation of its own;
- `LoaderTarget.app`: the bundle identifier
  `com.nexusjb.burrow-tests.loader-target`, and it uses Foundation like an
  app.

Each test tweak tells the target when its constructor runs. The test program
runs both targets under eleven settings files and the two safe mode
variables, which the target sets itself before it opens the loader since
Dopamine removes them on spawn, and checks which tweaks loaded and in what order. Among the test tweaks are one with no filter, one with an
unreadable filter, one with an empty filter, one that is not a library, a
tweak manager whose name sorts last, a filter matched by either of two
keys, a bundle identifier in another case, a filter with only
`CoreFoundationVersion`, one with a `CoreFoundationVersion` range that
includes the running version, a stand-in for the old ABI shim, and filters in OpenStep format and with `Mode` set
to `Any`.

Device results (the 26 checks of 0.0.0~dev.48 ran on CI only):

| Device | Chip | iOS | Jailbreak | Build | Result |
| ------ | ---- | --- | --------- | ----- | ------ |
| iPhone 14 Pro Max | A16 (arm64 and arm64e tests) | 16.3.1 | Dopamine, rootless | 0.0.0~dev.31 | All 20 loader checks passed for both architectures, with every other suite |
| iPhone 14 Pro Max | A16 (arm64 and arm64e tests) | 16.3.1 | Dopamine, rootless, Burrow's loader as the tweak loader | 0.0.0~dev.70 | 29 of 33 loader checks passed for both architectures. The four safe mode cases failed because Dopamine removed the variables before the target started; the tests now have the target set them itself |
| iPhone XS Max | A12 (arm64 and arm64e tests) | 18.1.1 | RootHide Dopamine, ElleKit | 0.0.0~dev.125 | 34 loader checks passed for both architectures; the 3 in a stand-in hidden root were skipped, since the system mapped no code from `/tmp`. The substrate checks passed with the sample tweak given Burrow's framework, and every other suite passed |
| iPhone 14 Pro Max | A16 (arm64 and arm64e tests) | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.126 | 34 loader checks passed for both architectures; the 3 in a stand-in hidden root were skipped, since the system mapped no code from `/tmp` here too. Every other suite passed |
