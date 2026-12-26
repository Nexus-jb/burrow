# Burrow

A modern, open-source tweak injection platform for jailbroken iOS.

**Website:** [codling.app](https://codling.app)

> **Status: release candidates.** Version 0.1.0 release candidates run on the
> devices listed under [Supported jailbreaks](#supported-jailbreaks). Version
> 1.0 will follow a closed and a public beta.

Burrow loads tweaks into apps and system processes on jailbroken iPhones and
iPads. It is designed as a drop-in replacement for the injection libraries
tweaks already use: tweaks built against the Cydia Substrate or libhooker APIs
should run on Burrow without being rebuilt. Its package takes ElleKit's
place: installing Burrow removes ElleKit and keeps your tweaks, and
installing ElleKit again removes Burrow.

Burrow and Codling are funded by [Ultra Team](https://x.com/nexusrepo). No
donations, no ads, no tracking. Ultra Team is committed to maintaining them for
at least ten years.

## What Burrow is built to do

The features below are the goals for version 1.0. Each one ships only when it
works on real devices.

- **Fast, reliable hooking** of C functions and Objective-C methods on arm64
  and arm64e, including pointer authentication.
- **Compatibility with existing tweaks** through the Substrate API
  (`MSHookFunction`, `MSHookMessageEx`, `MSFindSymbol`, `MSGetImageByName`) and
  the libhooker API.
- **Filter-based loading** from `usr/lib/TweakInject` in the jailbreak root
  (`/var/jb`, or RootHide's hidden root), using the same
  property list filters tweaks ship today (bundles, executables and classes).
- **Per-app control**, so you can turn tweaks off for a single app, such as a
  banking app.
- **Safe Mode (experimental).** Each crash shows the tweak it points to, as a
  suspect only. When the same crash keeps coming back in a process, Burrow
  turns off that tweak's package in that process only, and tells you which
  and why; a crash loop with no clear suspect turns off every tweak there.
  A process that stops responding while a tweak loads has that tweak's
  package turned off at once, before the jailbreak turns off every tweak.
  [docs/accuracy.md](docs/accuracy.md) measures how often the suspect is the
  tweak at fault.
- **A guard.** If Burrow itself crashes, or SpringBoard crashes twice in the
  15 minutes after Burrow is installed or updated, Burrow turns every tweak
  off until you turn them back on and restarts SpringBoard without them, so
  the device keeps working.
- **ElleKit's safe mode for SpringBoard.** A Safe Mode button, or `killall
  -SEGV SpringBoard`, restarts SpringBoard without tweaks, with an alert to
  leave it, as with ElleKit.
- **Crash attribution.** Burrow records which tweak was involved in a crash, so
  that [Codling](https://github.com/codling-app/codling) can send the report to the
  tweak's developer, only with your consent.
- **A small footprint.** The core is written in C and ARM64 assembly, so no
  extra language runtime is loaded into every process.

## Supported jailbreaks

| Scheme   | Package architecture | Examples                             |
| -------- | -------------------- | ------------------------------------ |
| rootless | `iphoneos-arm64`     | Dopamine                             |
| roothide | `iphoneos-arm64e`    | Dopamine (RootHide)                  |

iOS 15 and later. Rootful jailbreaks are not planned for 1.0.
[docs/loader.md](docs/loader.md#roothide) explains what differs on RootHide.
Burrow relies on the jailbreak to load `usr/lib/TweakLoader.dylib` from its
root into every new process, as Dopamine and RootHide Dopamine do; the
package does not install on a jailbreak without Dopamine's marker,
`.installed_dopamine`.

The release candidates run on these devices, and `burrow-tests` passes on
each. They installed beside ElleKit, with Burrow's loader and hooking engine
in its place; the package that replaces ElleKit is checked on the devices as
the table in [docs/migrating-from-ellekit.md](docs/migrating-from-ellekit.md)
records. On the iPhone XS Max and the iPhone 14 Pro Max they are also tested
through a userspace reboot with Burrow's loader and hooking engine, and with
a tweak that crashes SpringBoard on purpose (`sudo burrow-tests
springboard`):

| Device                | Chip | iOS           | Jailbreak             |
| --------------------- | ---- | ------------- | --------------------- |
| iPhone XS Max         | A12  | 18.1.1        | RootHide              |
| iPhone 14 Pro Max     | A16  | 16.3.1        | Dopamine (rootless)   |
| iPad (8th generation) | A12  | iPadOS 17.5.1 | Dopamine 3 (rootless) |
| iPhone 11 Pro Max     | A13  | 26.0          | Dopamine 3 (rootless) |

From iOS 26 the kernel no longer makes a code page executable again once
the process has written to it, so Burrow writes code through Dopamine 3's
`hookd` ([docs/hooking.md](docs/hooking.md)). On the iPhone 11 Pro Max,
`burrow-tests` passes, SpringBoard runs with Burrow's loader and hooking
engine, and Safe Mode turned off the SpringBoard test tweak after its third
crash.

Devices with an Apple A12 chip or newer: iPhone XS, iPhone XR and later,
and the iPads with an A12 chip or newer.
These are the arm64e chips, with pointer authentication. The package
refuses to install on older chips. Burrow is still built for arm64 as well,
because apps that are built for arm64 run as arm64 on these devices too, and
tweaks are loaded into them.

## Building

The hooking engine builds with `make` on macOS or Linux and runs its tests on
arm64:

```sh
make          # build/libburrow.a
make test     # all tests (arm64 macOS or Linux)
```

On another Linux machine, the tests can run under QEMU:

```sh
make test CC=aarch64-linux-gnu-gcc RUN="qemu-aarch64 -L /usr/aarch64-linux-gnu"
```

To run the tests on a jailbroken iPhone, build the test package on a Mac
with Xcode, ldid and dpkg, install it, and run `burrow-tests` on the device:

```sh
make ios-tests-package PACKAGE_VERSION=0.0.0~dev.1
```

### Packages for a device

Every CI run builds two packages for a jailbroken device, each for rootless
jailbreaks (`iphoneos-arm64`) and for RootHide (`iphoneos-arm64e`). The
release candidates are on the
[Releases](https://github.com/codling-app/burrow/releases) page.

- `com.nexusjb.burrow`, Burrow itself. It replaces ElleKit: it provides
  `mobilesubstrate` and `org.coolstar.libhooker`, conflicts with ElleKit, and
  its links make Burrow's loader and hooking engine the system's. Its daemon
  keeps the crash log and runs Safe Mode and the guard. Run
  `burrowctl status` to see what it does, and `sudo burrowctl resume` to turn
  the tweaks back on after the guard turned them off.
- `com.nexusjb.burrow-tests`, the tests. Run `burrow-tests` to run them all,
  `sudo burrow-tests probe` to check the daemon, or
  `sudo burrow-tests springboard` to watch Safe Mode turn off a tweak that
  crashes SpringBoard, or `sudo burrow-tests scenarios` to run the
  [scenario benchmark](docs/scenarios.md).

To build them on a Mac with Xcode, ldid and dpkg:

```sh
make ios-tests-package burrow-package PACKAGE_VERSION=0.0.0~dev.1
```

If you use ElleKit, [docs/migrating-from-ellekit.md](docs/migrating-from-ellekit.md)
explains what changes when Burrow takes its place, and how to go back. If you make tweaks,
[docs/api.md](docs/api.md) explains Burrow's functions and what Burrow does
with your tweak.

[docs/hooking.md](docs/hooking.md) explains how hooks are installed and which
rules keep them safe. [docs/loader.md](docs/loader.md) explains how the loader
picks the tweaks for each process, and [docs/safe-mode.md](docs/safe-mode.md)
how Safe Mode and the crash log find the tweak behind a crash.
[docs/compatibility.md](docs/compatibility.md) lists the tweaks that work
with Burrow on a device. Release packages will be built on GitHub Actions,
signed, and published with build provenance attestations.

## Contributing

Contributions are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md)
first.

## Security

Burrow runs inside almost every process on the device. Please report
vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).

## License

Burrow is licensed under the [Apache License 2.0](LICENSE). The names "Burrow"
and "Codling" and their logos are not covered by the license (see
[NOTICE](NOTICE)).

Burrow is an independent project. It is not affiliated with or endorsed by the
authors of Cydia Substrate, libhooker or ElleKit.
