# How Safe Mode and the crash log work

Safe Mode is experimental. For each crash of a process with tweaks loaded,
it finds the tweak the crash points to, the suspect. One crash does not show
that the suspect caused it: tweaks hook busy code, work together, and run
into bugs of the system and of each other. So one crash only makes a tweak
suspected, and Safe Mode turns tweaks off in a process only when it keeps
crashing: the same crash, at the same place in the same tweak, three times
within ten minutes, or three crashes within two minutes with no clear
suspect. The one exception is a process the watchdog killed while Burrow's
loader was opening a tweak: what hung is known, so the first such hang is
enough. It turns off the suspect's whole package in that process only, and
records why. The crash log keeps every crash of a process with tweaks
loaded, with the suspect and the package it came from. The code is in
`safemode/`:

| File | Contents |
| ---- | -------- |
| `crash_report.m` | Reads crash reports |
| `crash_analysis.m` | Finds the tweaks in a report and the suspect, for both of the others |
| `safe_mode.m` | Counts repeated crashes and turns tweaks off |
| `crash_log.m` | Keeps the crash log |
| `crash_json.m` | Gives the crash log to package managers in `burrowctl json` |
| `packages.m` | Finds the package that installed a tweak in the dpkg database |

All of it runs outside the crashing process, so nothing is added to the
processes tweaks are loaded into, and the crash reporters of apps keep
working.

[accuracy.md](accuracy.md) measures how often the suspect is the tweak at
fault, on public crash reports, on scenarios with known causes
([scenarios.md](scenarios.md)) and on real devices.

## Where the information comes from

iOS and macOS write a crash report for every crash: an `.ips` file with a
JSON header line and a JSON body. Safe Mode reads:

- the process name, its bundle identifier and the time;
- the exception type and signal, and an uncaught exception's name and
  reason when the report has them (reports from iOS 16 do not);
- the crashed thread's frames and, for an uncaught Objective-C exception,
  the backtrace where it was thrown;
- the path and UUID of each image on the threads' stacks. Reports list only
  those images, not everything the process loaded;
- the name of the crashed thread, which says when Burrow's loader was
  opening a tweak (below);
- why the system ended the process, when it did (`termination`). A
  watchdog kill, code `0x8badf00d`, means the process stopped responding.
  Such a report marks no thread, so the main thread, the one that hung, is
  read as the crashed thread: a tweak stuck on it, such as one that waits
  for the screen while its constructor runs, is suspected like a crashing
  one.

When the watchdog kills SpringBoard for not responding, the system writes
no crash report but a stackshot (bug type 409, termination namespace
`WATCHDOG`): the threads of every process, with no image paths. Safe Mode
reads only one thing from it: the name of the hung process's main thread
(below). Other stackshots are not read.

Reports hide parts of some paths, such as `/Users/USER/*/Foo.dylib`, so
Safe Mode recognizes tweaks by UUID: it reads the UUIDs of every tweak in
the tweak directory and matches them against the report's images. A path
inside the tweak directory is a second way to recognize one.

## Tweaks with no code on a stack

A crash can have no tweak code on any stack, though tweaks were loaded: a
crash in Apple's code drawing a tweak's settings, or one on memory a tweak
freed earlier. Such a report lists no tweak at all. To count these crashes,
burrowd also reads each tweak's filter, the way Burrow's loader does (see
[loader.md](loader.md)), and the loader settings, which turn tweaks off. A
tweak counts as loaded when its filter surely matched the crashed process:

- by `Executables`, the name of the process's executable;
- by `Bundles`, the process's own bundle identifier, or the bundle of an
  image the report lists or of a library the executable loads directly,
  also in lower case as in the loader;
- with `CoreFoundationVersion`, when present, matched as the loader does.

A filter that matches only by `Classes`, or by a bundle the process loaded
some other way, cannot be checked once the process is gone, so its tweak is
not counted. A tweak manager counts only with another tweak. Tweaks found
this way are never suspected: no frame of theirs is in the report. They
make the crash one with tweaks loaded, so it is logged, and three of them
within two minutes turn every tweak off in that process (below).

On an iPhone 14 Pro Max with iOS 16.3.1, turning on a Lynx 2 option crashed
Settings in `-[PSTableCell refreshCellContentsWithSpecifier:]`, four times
within a minute. The reports listed no tweak, so Safe Mode had ignored
them. With the filters, the same crashes listed the six tweaks loaded in
Settings, Lynx among them, and Safe Mode turned every tweak off there.

Some tweaks are still missed: in SpringBoard, Lynx 2's filter names
`com.apple.UIKit`, which SpringBoard loads through its private
SpringBoard framework, not directly, so Lynx was not listed among the
tweaks loaded there. Every tweak matched by `com.apple.springboard` was.

## What Burrow's loader leaves in a report

While Burrow's loader opens a tweak, it names the thread
`Burrow: loading <tweak>`, and reports keep the name of every thread. A
crash in dyld or the Objective-C runtime while a tweak was opened, before
any of its code ran, therefore names that tweak, though no tweak is on a
stack. Such a crash is how a tweak built with the old arm64e ABI fails
without the shim (see [loader.md](loader.md)). It is also how an exception
thrown by a tweak's constructor looks on macOS 27: dyld catches it and calls
`abort_report_np`, so the report has neither the tweak's frames nor the
exception's backtrace, and only the thread's name says which tweak it was.
Thread names are cut at 63 bytes; a cut name is completed from the tweak
directory when only one tweak starts with it.

## Hangs while a tweak loads

A tweak whose constructor waits, such as for an answer from a server, keeps
the process from starting. The watchdog kills it after a timeout, 60
seconds for SpringBoard, and it starts again and hangs again. On Dopamine,
when SpringBoard has not answered the watchdog for 180 seconds, the
jailbreak turns off every tweak and restarts userspace: three hangs are
enough. Counting to three, as for crashes, would be too late.

So when the watchdog killed a process while its hung thread was named
`Burrow: loading <tweak>`, Safe Mode acts on the first report. It reads the
name from a SpringBoard stackshot, or from an app's crash report with code
`0x8badf00d`. The suspect is a tweak on the hung thread's stack, when the
report lists one, or else the tweak being loaded, and Safe Mode turns off
its package in that process, as below. The name is known only while a
tweak loads, so other hangs are ignored, as are stackshots with two
processes of that name.

On an iPhone 14 Pro Max with iOS 16.3.1 and Dopamine, the beta of a tweak
waited for the network in its constructor. Two stackshots a minute apart
named SpringBoard's main thread `Burrow: loading <the tweak>`, and then
Dopamine turned every tweak off. With this rule, the same beta installed
again hung SpringBoard twice: SpringBoard starts again before burrowd reads
the first report, so a second hang comes before the tweak is off. Safe Mode
turned the tweak off from the first report, the next start loaded the other
28 tweaks, and tweak injection stayed on: two hangs stay under Dopamine's
180 seconds.

A message in a library's `__DATA,__crash_info` section would not do: the
crash reporter of macOS 14 and later leaves out the messages of libraries
outside the shared cache, as the tests showed on macOS 15.

## The suspect

Safe Mode walks the frames from the crash site down, first in the backtrace
of an uncaught exception, then in the crashed thread:

- The first tweak found is the suspect.
- If the process's own code comes first (its main executable, or an app in
  the app container), the crash is the app's own, and no tweak is suspected.
- Without a tweak on the stacks, a crash on the thread where Burrow's loader
  was opening a tweak points to that tweak, and its reason says so.
- Frames from the system, from Burrow and from other libraries of the
  jailbreak are passed over, but at most 12 of them. On RootHide the
  jailbreak's libraries are in its hidden root, among the apps, and are
  passed over too. A tweak further from
  the crash is not suspected: a tweak that hooks a busy method appears in
  many backtraces without causing the crash. Frames in the crash machinery
  (`abort`, `libc++abi`, `libobjc`) do not count.

A suspect is where a crash happened, not proof of who caused it: another
tweak may have left bad state behind, or the system may have changed under
a tweak that was right before. That is why one crash changes nothing.

## When Safe Mode acts

Safe Mode remembers the crashes of the last ten minutes: the process, named
by its bundle identifier or, without one, its executable name; the
suspect; and the place, the suspect's image and the offset in it (or that
Burrow's loader was opening it). Then:

- **The same crash three times within ten minutes**: the same process, the
  same suspect, the same place. Safe Mode turns off the suspect and every
  other tweak its package installed in the same directory, in that process
  only, by adding them to `DisabledInProcesses` in the loader settings (see
  [loader.md](loader.md)). The tweaks of one package often work together,
  so one of them alone off can leave the rest broken. The package comes
  from the dpkg database; a tweak no package lists is turned off alone.
- **A hang while a tweak was being loaded**, once (above): Safe Mode turns
  off the suspect's package in that process at once.
- **Three crashes of the process within two minutes**, with no crash
  repeated at the same place, or with no suspect at all: Safe Mode turns
  every tweak off in that process (`*`). This is the safety net for crash
  loops it cannot explain, such as SpringBoard crashing on every start.
- Otherwise it changes nothing: the crash is in the crash log, and its
  suspect is only suspected.

Crashes at different places in a tweak, or in different processes, do not
add up. Once Safe Mode turned tweaks off in a process, it forgets that
process's crashes and counts again.

Reports from processes with no tweak loaded, neither in the report nor by
the filters, and reports that are not crashes (memory reports, and hangs
other than those above), are ignored. Each report is handled once.

So are the system's policy kills: FrontBoard or RunningBoard ending a
process with SIGKILL for what it did rather than for a fault, other than
the watchdog, such as drawing while the phone was locked (`0x2bad45ec`) or
holding a file lock in the background (`0xdead10cc`). One moment can give
several, as launchd starts the process again and it is killed again: three
such kills of `ReplayKitAngel` within half a second, while the phone was
locked, once turned every tweak off there. The crash log keeps them, with
the system's words as the reason, such as "killed by FrontBoard (0x2bad45ec:
Process detected doing insecure drawing while in secure mode)", and no
place unless a tweak was running there.

Safe Mode stops crashes while they keep happening. burrowd reads a new
report within seconds; one it reads more than 10 minutes after it was
written is logged, but Safe Mode does not count it. Such reports come from
before an update of Burrow that counts more crashes: when finding tweaks by
their filters came in, a day-old crash loop of `replaykitangel` would
otherwise have turned every tweak off there.

## What it records

Each change is recorded as an event for each tweak turned off, with the
date, the process, the tweak (or `*`), the package when it is known, the
report's file name, and a reason people can read, such as:

```
turned off Foo in com.apple.springboard: crashed 3 times within 10 minutes, each time EXC_BAD_ACCESS (SIGSEGV) in Foo.dylib (-[FooView layoutSubviews] + 16)
turned off FooHelper in com.apple.springboard: in the same package as Foo (com.example.foo), and the process crashed 3 times within 10 minutes, each time EXC_BAD_ACCESS (SIGSEGV) in Foo.dylib (-[FooView layoutSubviews] + 16)
turned off every tweak in backboardd: crashed 3 times within 120 seconds, and no tweak was suspected
turned off Foo in com.apple.springboard: the process was killed by the watchdog for not responding while Foo was being loaded
```

A reason says where the crash happened: in the suspect's code; or else,
for an uncaught exception, where it was thrown, past the frames that throw
it or forward a message no method answers (`__exceptionPreprocess`,
`doesNotRecognizeSelector:`, `___forwarding___`, and a CoreFoundation
frame at the very start of a function, which is how the reports of iOS 16
and iOS 26 name `doesNotRecognizeSelector:`); or else at the first
frame of the crashed thread past the crash machinery. The crashed thread of
an uncaught exception only rethrows it from the run loop
(`CFRunLoopRunSpecific`), the same for every exception, so two different
bugs would read alike there.

It says what happened as the report does, with one addition: an
`EXC_BAD_ACCESS` whose code is `EXC_ARM_PAC_FAIL` (0x105), which reports
call `UNKNOWN_0x105`, reads "EXC_BAD_ACCESS (SIGBUS, pointer authentication
failure)". A signed pointer failed its check: on arm64e, a corrupted
pointer, or metadata that a library's toolchain did not sign
(`burrowctl check` lists such libraries).

The events are for the package manager to show, next to a way to turn the
tweak back on. `burrowctl enable TWEAK [PROCESS]` turns a tweak back on, in
one process as Safe Mode named it; with `*` as the process, in
`DisabledTweaks` alone; or, without a process, wherever it is off. A tweak
that is off everywhere has to come back on everywhere before it can come
back on in one process, since the settings can only turn tweaks off.
`burrowctl disable TWEAK [PROCESS]` turns a tweak off by hand, in one
process, or everywhere without a process or with `*`. Both record an event; `burrowctl
status` counts only Safe Mode's own:

```
turned Foo back on in com.apple.springboard with burrowctl enable
turned Foo off in com.example.bank with burrowctl disable
turned Foo off everywhere with burrowctl disable
```

Codling shows the tweaks, the settings and these events with `burrowctl
json`, which prints one JSON object: the loader and engine in use, the
guard's trial, `replacesElleKit` (true: there is no loader to switch to),
`tweaksOff` with when and why the guard turned every tweak off (or null),
whether the settings are valid, `DisabledTweaks` and
`DisabledInProcesses`, every tweak with its filter and package, and the
events, each with the package Safe Mode turned off when it knows it, and
the suspect the repeated crash pointed to, which is the same for every
tweak of a package turned off together. Its `format` changes only when a key changes its meaning.

The last 100 events are kept.

Safe Mode changes the loader settings under an exclusive lock on
`<settings>.lock`, and anything else that writes them must take the same
lock. If the settings exist but are not valid, Safe Mode leaves them alone:
the loader already loads nothing until they are fixed.

## The crash log

Safe Mode only acts when it must. The crash log records every crash of a
process with tweaks loaded, also when no tweak was suspected, so the person
and later the tweak's developer can see what happened. Each entry holds:

- the date, the process and its bundle identifier;
- the suspect, if any, and every tweak that was loaded;
- for each of those tweaks, the package that installed it and its version,
  from the dpkg database (`/var/jb/var/lib/dpkg` on a rootless jailbreak,
  `var/lib/dpkg` in the hidden root on RootHide, whose lists name files
  from that root);
- the same one-line reason Safe Mode uses;
- the system version and the device model;
- a copy of the crash report, because the system deletes old ones.

For example:

```
com.apple.springboard: suspected Foo (com.example.foo 1.2): EXC_BAD_ACCESS (SIGSEGV) in Foo.dylib (-[FooView layoutSubviews] + 16)
com.example.app: no tweak suspected (loaded: Bar, Foo): EXC_BAD_ACCESS (SIGSEGV) in Example (-[ExampleModel load] + 0)
```

The log keeps the 50 newest entries and deletes the copies of older ones,
and `burrowctl clear-crashes` empties it when the person asks.
Each crash is recorded once. Nothing leaves the device by itself.
`burrowctl json` gives the ten newest crashes with a suspect to the
package manager in `crashes`, with the exception and the crashed thread's
frames, each image named by its file name and never by its path
(`crash_json.m`). A package manager may send one to the tweak's developer,
only with the person's consent; Codling's `docs/reports.md` describes how
it does. The ten newest crashes with no suspect come in
`crashesWithoutSuspect`, in the same form with a null `tweak` and every
tweak that was loaded in `tweaks`: a package manager shows them, so that
the person sees every crash Burrow logged, but sends them to no one, since
no developer is to blame. Each crash names its kept copy in `report`, a
file name, and `burrowctl report NAME` writes that whole report out, so
that the person can share it where they choose: it holds more than a
package manager sends a developer.

## Running it

The Burrow package runs `burrowd`, a launch daemon. It watches
`/var/mobile/Library/Logs/CrashReporter`, where the system writes the crash
reports of every process, root's included, and hands every new report to
the crash log. On its first start it reads the reports already there.
It leaves out the crashes of Burrow's own tests: their programs load the
tests' build of the loader, `BurrowLoaderTesting.dylib`, which is never in
a real process, and the tests hand those reports to a Safe Mode and a crash
log of their own. So the real crashes of the Safe Mode tests change neither
the person's crash log nor Safe Mode. `burrow-tests probe`, `springboard`
and `scenarios` crash programs through the installed loader on purpose, for
`burrowd` to see.
On RootHide, a program without the entitlements
`com.apple.private.security.no-container` and
`com.apple.private.security.no-sandbox` runs in a sandbox that keeps it
from that directory, root's included, so `burrowd` and `burrowctl` carry
them (`daemon/burrowd.entitlements`). `burrowctl status` tells a directory
that is missing from one that `burrowd` may not read.

Safe Mode acts only once Burrow's loader is the one loading tweaks: before
that, turning a tweak off in Burrow's settings would change nothing. It
then handles crashes from the moment Burrow's loader took over, never older
ones.

`burrowctl` shows the state:

```
burrowctl status       the tweak loader and hooking engine in use, whether
                       tweak injection is on in Dopamine, burrowd, the
                       reports it has read, the crash log and Safe Mode
burrowctl crashes [N]  the N newest crashes with tweaks loaded (10)
burrowctl clear-crashes
                       forget the crash log and delete its copies of the
                       crash reports (root only). Safe Mode's settings and
                       events stay, and burrowd does not log the same
                       crashes again
burrowctl events       what Safe Mode turned off, and why
burrowctl enable TWEAK [PROCESS]
                       turn a tweak back on, in PROCESS or everywhere
                       (root only)
burrowctl disable TWEAK [PROCESS]
                       turn a tweak off, in PROCESS or everywhere (root
                       only; Burrow's loader reads it)
burrowctl json         the state above, the loader settings, the tweaks,
                       the events and the newest crashes with a suspect,
                       as JSON for package managers
burrowctl why NAME     the newest crash report of the process NAME, among
                       the system's and the crash log's copies (or a
                       report file): the exception, the tweaks found, the
                       suspect, the tweak Burrow's loader was opening,
                       the images on the stacks that are not Apple's, and
                       the crashed thread
burrowctl report NAME  the whole crash report the crash log keeps as NAME,
                       as `report` in burrowctl json names it
burrowctl tweaks       every tweak: its package, what its filter is for,
                       the running processes it is in (past ten, how many,
                       with the ones its filter names and the latest
                       started), its crashes in the crash log and how many
                       came after Burrow's loader took over, and where it
                       is turned off (root, to read every process)
burrowctl loaded NAME  the tweak loader, hooking engine and tweaks in the
                       running process NAME. Burrow's loader is not mapped
                       once the jailbreak closes it; a process started after
                       Burrow was installed is shown as loaded by it. A tweak that is a
                       link to a library elsewhere, such as
                       CepheiSpringBoard.dylib, is found by that library.
                       The jailbreak's other code in the process is listed,
                       and its data files (a theme's pictures, fonts) are
                       only counted
burrowctl check        the hooking engine's symbols the tweaks and their
                       libraries use, and whether Burrow's engine has them;
                       the tweaks and the libraries they load that use the
                       old arm64e ABI, whether the OldABI shim is
                       installed, the tweaks with a CoreFoundationVersion
                       range, and the tweak managers; the tweaks, libraries
                       and settings bundles whose arm64e Objective-C
                       metadata (classes, constant strings) is not signed,
                       which crash every arm64e process that loads them
burrowctl resume       turn every tweak back on after the guard turned them
                       off, and start a new 15 minute trial (root only)
burrowctl trial        start the guard's trial; the package runs it after
                       each install and update (root only)
```

The state lives in `/var/jb/var/lib/burrow` (on RootHide, `var/lib/burrow`
in its hidden root): `crashes/` for the crash log,
`safe-mode.plist` for Safe Mode, `burrowd.plist` for what burrowd has
read, `trial.plist` for the end of the guard's trial and `guard.plist` for
when and why it turned every tweak off. The guard's marker is
`/var/jb/etc/burrow/tweaks-off`, beside the loader settings
([loader.md](loader.md#the-guard)).

## Testing

`make test-safemode` (macOS) and the device package run
`tests/safemode_tests.m`. It has two parts:

- Hand-written reports in `tests/safemode/fixtures`: a crash in a tweak, an
  uncaught exception thrown by a tweak through a jailbreak library, a crash
  in a jailbreak library in RootHide's hidden root, both exception formats, a crash in the app's own code, a tweak frame too deep
  to suspect, a crash loop, a process without tweaks, a hang report, a
  SpringBoard stackshot from the watchdog while a tweak loaded, a
  broken report, the same report twice, and settings that are not valid.
  Copies of them, with new incidents and times, are the same crash again:
  one crash changes nothing; the third at the same place turns off the
  suspect's package, a second tweak of it included, and a tweak no package
  lists alone; crashes at other places or in other processes do not add
  up; and three crashes at three places within two minutes turn every
  tweak off. The stackshot turns off the loading tweak's package at once;
  one without the name, with two processes of that name or not from the
  watchdog changes nothing, and an app's watchdog report with the name
  acts at once too.
- A crash in Settings with no tweak on any stack, and a tweak directory and
  loader settings made for it: the tweaks found by their filters (by
  executable, by the process's bundle, by a library the executable loads,
  by an image the report lists, in lower case, by CoreFoundation version),
  none for a filter by class, a tweak turned off, a tweak manager alone or
  settings that are not valid; then three such crashes within two minutes
  turn every tweak off in Settings, and a fourth is ignored.
- The crash log with the same reports and a small dpkg database in
  `tests/safemode/dpkg`: the tweak and package names, the kept copy, the
  skipped reports, and the oldest entries going first.
- The burrowd service with the same reports: each report handled once,
  Safe Mode only for crashes after the date it was turned on, and a crash
  loop logged but not counted when its reports are read an hour after they
  were written.
- Real crashes: `crash-target` loads three test tweaks through the test
  build of the loader. `SegvTweak` writes through a null pointer and
  `ThrowTweak` throws an uncaught exception; `Innocent` does nothing. The
  test crashes each tweak three times, waits for the system's crash
  reports and hands them to Safe Mode and the crash log. It checks that the
  first two crashes only make the crashing tweak suspected, that the third
  turns it off and `Innocent` stays on, and that the log names the crashing
  tweak and its package. On a jailbroken device that is the test package
  itself, read from the real dpkg database; for Safe Mode, each test tweak
  is given a package of its own. The test deletes the reports it made.
  When a crash or its report does not come, the real crash checks stop
  there, since each check counts on the crashes before it. On an iPhone XS
  Max with iOS 18.1.1, on the third run of the tests within 15 minutes,
  `crash-target` crashed 12 times and the system wrote reports for 2 of
  those crashes: it can stop writing reports for a program that crashed
  many times in a short while, so the test then says to wait and run it
  again.

Device results:

| Device | Chip | iOS | Jailbreak | Build | Result |
| ------ | ---- | --- | --------- | ----- | ------ |
| iPhone 14 Pro Max | A16 (arm64 and arm64e tests) | 16.3.1 | Dopamine, rootless | 0.0.0~dev.39 | All 63 checks passed for both architectures, with real crash reports from iOS |
| iPhone 14 Pro Max | A16 (arm64 and arm64e tests) | 16.3.1 | Dopamine, rootless | 0.0.0~dev.42 | All 94 checks passed for both architectures; the crash log named each crashing tweak and its package from the device's dpkg database |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, ElleKit loading tweaks | 0.0.0~dev.48 | burrowd read the device's 123 crash reports; `burrow-tests probe` crashed the probe through ElleKit, and burrowd logged the crash within seconds, blaming the probe tweak and naming its package |
| iPhone XS Max | A12 (arm64 and arm64e tests) | 18.1.1 | RootHide Dopamine, ElleKit loading tweaks | 0.0.0~dev.125 | All 295 checks passed for both architectures, with real crash reports and the switch tests through RootHide's dpkg-divert. `burrow-tests probe`: burrowd logged the crash, blaming the probe tweak and naming its package. Until dev.123, burrowd and the tests ran in RootHide's sandbox and could not read the crash reports |
| iPhone 14 Pro Max | A16 (arm64 and arm64e tests) | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.126 | All 294 checks passed for both architectures. `burrow-tests probe`: burrowd, which now carries the entitlements added for RootHide on rootless too, logged the crash, blaming the probe tweak and naming its package |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.142 | `sudo burrow-tests springboard`: SpringBoard crashed in `BurrowSpringBoardProbe.dylib` (`burrow_springboard_probe_crash + 16`). Safe Mode blamed the probe, named its package, and turned it off in `com.apple.springboard` within the same minute; the other tweaks kept loading. Codling listed it under Turned Off by Safe Mode; Turn Back On and a SpringBoard restart loaded it again |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.1.0~rc.1, then burrow-tests 0.0.0~dev.151 | With 0.1.0~rc.1, `burrow-tests probe` failed: "the probe tweak was not loaded", since Safe Mode had turned it off in `burrow-crash-probe` after earlier runs. With dev.151, `sudo burrow-tests probe` turned it back on first; the probe crashed, and burrowd logged the crash and blamed the probe tweak |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.165, burrow-tests 0.0.0~dev.169 | Repeated crashes only. `sudo burrow-tests probe`: three crashes, each only suspected until the third turned off the probe's package, `BurrowCrashProbe` and `BurrowSpringBoardProbe`, in `burrow-crash-probe` only. `sudo burrow-tests springboard`, three times: after the first two SpringBoard crashes nothing was turned off; the third turned the package off in `com.apple.springboard`, and the other tweaks kept loading. Codling listed the package as one row and turned both tweaks back on together |
| iPhone XS Max | A12 | 18.1.1 | RootHide Dopamine, Burrow's loader | 0.0.0~dev.169 | `sudo burrow-tests probe`: three crashes, each suspected, with the package read from RootHide's dpkg database; the third turned off both tweaks of the package in `burrow-crash-probe`, found through the hidden root |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.1.0~rc.5, then 0.0.0~dev.180 | Lynx 2 2.5.4, App Switcher > Use custom scaling (a known bug of the tweak). With rc.5, Settings crashed 4 times within a minute and Safe Mode did nothing: the reports listed no tweak. With dev.180, the Settings crashes listed CCSupport, CarBridge, Lynx, PreferenceLoader, SimpleActivationActions and UltraThemes by their filters, and at the third Safe Mode turned every tweak off in `com.apple.Preferences`. SpringBoard then crashed 3 times within two minutes (an uncaught exception, no tweak on the stacks), and Safe Mode turned every tweak off in `com.apple.springboard`; the phone kept working without tweaks there. After Lynx was removed, Turn Every Tweak Back On and a SpringBoard restart loaded every tweak again |
| iPhone 14 Pro Max | A16 | 16.3.1 | Dopamine, rootless, Burrow's loader and engine | 0.0.0~dev.187 | A tweak beta that waits for the network in its constructor, installed again on purpose. SpringBoard hung twice, a minute apart, and the watchdog wrote a stackshot each time. Safe Mode turned the tweak off in `com.apple.springboard` from the first: "the process was killed by the watchdog for not responding while <the tweak> was being loaded". The next start loaded the other 28 tweaks, and tweak injection stayed on in Dopamine. The two stackshots the same beta caused 3 hours before, read for the first time, were logged but not counted |

`burrow-tests probe` checks burrowd itself on a device with the Burrow
package installed. The test package puts the tweak `BurrowCrashProbe` in the
system's tweak directory, with a filter for `burrow-crash-probe` only. The
command runs that program: the tweak loader in use, whichever it is, loads
the tweak, the tweak crashes the program, and the command waits for burrowd
to log the crash with the probe tweak as the suspect. It does that three
times. With Burrow's loader, Safe Mode then turns the probe off in
`burrow-crash-probe` after the third crash, as it should, and the command
waits for that too; the next run finds nothing to crash. `sudo burrow-tests
probe` turns the probe back on first; without root, the command says so
instead of waiting.

`sudo burrow-tests springboard` checks Safe Mode in SpringBoard, where it
matters most. The test package also puts `BurrowSpringBoardProbe` in the
tweak directory, with a filter for SpringBoard. It does nothing until the
command arms it: the command writes `BurrowSpringBoardProbe.armed` next to
the tweak as root, posts a notification, and removes the file again. The
tweak then crashes SpringBoard in its own code a few seconds later, once.
Only root can arm it, and an armed file older than two minutes is ignored.
Run the command three times within ten minutes, each time after SpringBoard
has restarted. After the first two crashes, the probe is only suspected and
keeps loading. After the third, Safe Mode should turn it off in SpringBoard
only, while the other tweaks keep loading; Codling shows the crashes and
the probe under Turned Off by Safe Mode, where it can be turned back on.

## When Dopamine loads no tweaks

Dopamine loads the system's tweak loader into every process only while
tweak injection is on. It turns it off when you turn it off in its settings,
and by itself after a userspace panic, and marks that with `basebin/.safe_mode`
in the jailbreak root. Then no tweak loads, whichever loader is in place,
until tweak injection is turned back on and the userspace reboots.
`burrowctl status` says so on its own line, `burrowctl loaded` names no
loader instead of guessing that Burrow's ran and closed, and `burrowctl json`
gives `"tweakInjection": "off"`.

