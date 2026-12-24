# Moving from ElleKit to Burrow

Burrow takes ElleKit's place. Its package provides what ElleKit's provides,
`mobilesubstrate` and `org.coolstar.libhooker`, and conflicts with ElleKit,
so installing Burrow removes ElleKit and keeps every tweak that depends on
it. From then on Burrow's loader picks the tweaks for each process and
Burrow's engine hooks for them. No tweak needs to be rebuilt, and you can
go back at any time.

The first half of this guide is for users; the second, for tweak
developers.

## Before you start

- Dopamine or RootHide Dopamine on iOS 15 or later, on an A12 chip or
  newer. Burrow relies on the jailbreak to load `usr/lib/TweakLoader.dylib`
  from its root into every new process, as both do, and the package does
  not install where Dopamine's marker, `.installed_dopamine`, is missing. On
  RootHide every `/var/jb` path below is the same path in its hidden root.
- Optionally, with ElleKit still installed, look at what your tweaks need.
  Burrow's engine has the Cydia Substrate, libhooker and libblackjack
  functions that [api.md](api.md) lists, but not `libsubstitute`'s: a tweak
  that links `libsubstitute` does not load under Burrow. Once Burrow is
  installed, `burrowctl check` as root reads every tweak and lists:
  - the hooking functions they use, and whether Burrow's engine has each
    one;
  - tweaks built with the old arm64e ABI, which need the old ABI shim
    (`/var/jb/usr/lib/ellekit/OldABI.dylib`) under Burrow, as under ElleKit;
  - tweaks whose filters give two `CoreFoundationVersion` numbers, which
    neither ElleKit nor Burrow loads;
  - tweaks, the libraries they load, and settings bundles whose arm64e
    Objective-C metadata is not signed. The arm64e ABI signs the `isa`
    pointer of each class and constant string (`@"..."`). The Objective-C
    runtime checks a class's while dyld loads the library, and
    CoreFoundation a string's when it is used, so such a file crashes every
    arm64e process that loads it, under any loader. Burrow's loader skips
    such a tweak in arm64e processes.

## Installing Burrow

Install the `com.nexusjb.burrow` package with your package manager. The
package manager shows that ElleKit is removed; confirm. Then restart
SpringBoard, so that it loads with Burrow. New processes get their tweaks
from Burrow; running ones keep theirs until they restart.

What the package does:

- Its preinst checks the chip and the jailbreak. When
  `Library/MobileSubstrate/DynamicLibraries` is a directory, its files move
  into `usr/lib/TweakInject` first, as ElleKit's package does it. An older
  Burrow that diverted ElleKit's files has its links and diversions taken
  away.
- It owns the files the jailbreak and the tweaks use, as ElleKit's package
  did: `usr/lib/TweakLoader.dylib` leads to Burrow's loader;
  `Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate`,
  `usr/lib/libsubstrate.dylib`, `usr/lib/libhooker.dylib` and
  `usr/lib/libblackjack.dylib` lead to Burrow's engine; and
  `Library/MobileSubstrate/DynamicLibraries` leads to `usr/lib/TweakInject`.
- Safe Mode and per-app settings work from the start: in Codling, you can
  turn a tweak off in one app.

## The guard

There is no other loader for Burrow to go back to, so when Burrow fails,
it turns every tweak off instead, and the device keeps working without
tweaks:

- for 15 minutes after each install and update of Burrow, when SpringBoard
  crashes twice, or a process crashes outside any library, as in a hook's
  trampoline;
- at any time, when a process crashes inside Burrow's loader or engine with
  no tweak suspected.

The loader looks for the guard's marker, `/var/jb/etc/burrow/tweaks-off`,
before anything else, so while it is there none of Burrow's code that
crashed runs again. The guard then restarts SpringBoard, which comes back
without tweaks. `burrowctl status` and Codling's Burrow screen say when
and why. To turn the tweaks back on, as root:

```sh
burrowctl resume
```

Then restart SpringBoard. The guard watches closely for another 15
minutes. If the tweaks keep failing, go back to ElleKit (below) and report
the crash to Burrow.

Dopamine's own way out stays too: turning tweak injection off in its
settings loads no tweak loader at all.

## Safe mode

A Safe Mode button, such as one in Control Center, or `killall -SEGV
SpringBoard`, restarts SpringBoard without tweaks, as with ElleKit, using
ElleKit's own file, `/var/mobile/.eksafemode`. An alert says so, with Exit
Safe Mode; `burrowctl exit-safe-mode` and a normal respring leave it too.
Unlike ElleKit, a SpringBoard crash does not start it: Safe Mode turns off
only the tweak it suspects, in the process that crashed.

## Checking what is in use

```sh
burrowctl status            # the loader and engine in use, Safe Mode and the guard
burrowctl loaded SpringBoard  # the loader, engine and tweaks in SpringBoard now
burrowctl tweaks            # every tweak: where it runs, its crashes, where it is off
burrowctl events            # what Safe Mode turned off, and why
burrowctl enable TWEAK      # turn a tweak back on
```

Codling's Burrow screen shows the same: the guard, Safe Mode's events, and
every tweak, with a switch for each app.

## Going back

Install the `ellekit` package. ElleKit conflicts with Burrow, so the package
manager removes Burrow and keeps your tweaks. Restart SpringBoard
afterwards. Removing Burrow without installing ElleKit leaves no tweak
loader, and the package manager also removes the tweaks that need one.

## For tweak developers

Your tweak runs on Burrow as it is. Burrow follows ElleKit wherever ElleKit
and Cydia Substrate's documentation disagree, so that tweaks load where
they load today. These are the differences you may notice.

### Loading

- **Filters** combine as in ElleKit: `CoreFoundationVersion`, when present,
  must match, and then any one of `Bundles`, `Classes` and `Executables` is
  enough. `Mode` is accepted and changes nothing.
- **The old arm64e ABI.** Burrow's loader opens the old ABI shim,
  `OldABI.dylib`, from ElleKit's path before the first tweak, as ElleKit's
  loader does. When the shim is not
  installed, Burrow skips arm64e tweaks built only with the old ABI and logs
  why, where ElleKit's loader would load them and crash. Rebuild with a
  current toolchain to drop the dependency.
- **Order.** Tweaks load in the order of their file names, compared byte by
  byte. A tweak manager (`IsTweakManager` set beside `Filter`) loads before
  the others.
- **Turning tweaks off.** Users turn a tweak off by its file name without
  `.dylib`, everywhere or in one process. Keep your file name stable between
  versions, or their settings no longer apply.
- **Safe mode variables.** `_MSSafeMode=1` or `_SafeMode=1` in a process's
  environment loads no tweaks. On Dopamine, the jailbreak itself acts on
  them before any loader runs, so nothing changes there.

### Hooking

- `MSHookFunction` and `MSHookMessageEx` behave as documented. When
  `MSHookFunction` cannot hook a function safely, it leaves it untouched,
  writes why to the system log, and sets your original pointer to the
  function itself, so calling it still works.
- The `options` of libhooker's `LHHookFunctions` and `LHPatchMemory` are
  ignored: Burrow chooses the patch itself.
- Hooks cannot be removed.
- Burrow's own functions report why a hook failed, and install a batch of
  hooks all together or not at all. [api.md](api.md) explains how to use
  them and still load under ElleKit.

### Crashes

While Burrow's loader opens your tweak, the thread is named
`Burrow: loading <tweak>`. A crash in your constructor therefore points to
your tweak even before any of its code is on the stack. Safe Mode acts only
when the same crash keeps coming back, and then turns your package off only
in the process that crashed, so a crash in one app does not take your tweak
out of SpringBoard. [safe-mode.md](safe-mode.md) explains how the suspect
is found and when Safe Mode acts.
