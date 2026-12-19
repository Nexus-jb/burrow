# The scenario benchmark

Safe Mode names a suspect from where a crash happened (see
[safe-mode.md](safe-mode.md)). Where a crash happened is not always who
caused it: a tweak can crash in another tweak's code, two tweaks can crash
only together, and a tweak can leave bad state behind that crashes the app
later in the app's own code. The scenario benchmark measures what Safe Mode
does in each of these cases, with crashes whose cause is known because the
tweaks were written to cause them.

Each scenario is a small program, `scenario-<scenario>`, with 16 test tweaks
loaded into it. Every tweak's filter matches every scenario program, so each
crash happens among many tweaks, as on a real device; each tweak acts only
in the scenarios it is part of and stays idle in the others. The tweaks
hook the program's methods with the Objective-C runtime, as hooking
libraries do, so their code is on the stacks where a real tweak's would be.
Each tweak is a package of its own, except `ScenarioSuite`, which is two.

The runner runs each program again and again, until it stops crashing or
crashes with every tweak off, at most 10 times. It records the suspect of
each crash, what Safe Mode turned off, and whether the program then ran,
and compares that with the known cause.

## The scenarios

The last three columns are what Burrow does today, which the tests on
macOS check: the suspect at the first crash, what is off at the end, and
whether the program then runs.

| Scenario | What happens | Cause | Suspect | Off at the end | Runs |
| -------- | ------------ | ----- | ------- | -------------- | ---- |
| `own-crash` | A tweak's hook crashes in its own code | OwnCrash | OwnCrash | OwnCrash | yes |
| `exception` | A tweak's hook gives Foundation nil, and Foundation throws | Throws | Throws | Throws | yes |
| `load-crash` | A tweak crashes while it is being loaded | LoadCrash | LoadCrash | LoadCrash | yes |
| `suite` | One part of a package of two crashes | Suite's package | SuiteHelper | Suite, SuiteHelper | yes |
| `library` | A tweak's own library, outside the tweak folder, crashes | Kit | Kit | Kit | yes |
| `shared-hook` | Two tweaks hook one method, and the inner hook crashes | HookFirst | HookFirst | HookFirst | yes |
| `combination` | Two tweaks crash only together | Tagger with TagReader | TagReader | TagReader | yes |
| `late-crash` | A tweak leaves a bad value, and the program crashes later in its own code | LateCrash | none | every tweak | yes |
| `flaky` | A tweak crashes at two different places | Flaky | Flaky | every tweak | yes |
| `other-tweak` | A tweak passes nil to a method, and another tweak's hook of it crashes | Caller | Formatter | Formatter, then Caller | yes |
| `shared-hook-argument` | The outer of two hooks passes a broken object, and the inner hook crashes | HookSecond | HookFirst | HookFirst, then HookSecond | yes |
| `host-bug` | The program crashes in its own code, below a tweak's hook | the program | none | every tweak | no |
| `host-broken-object` | The program passes a broken object, and a tweak's hook touches it first | the program | Bystander | Bystander, then every tweak | no |

What the rows show:

- When the tweak that crashes is the cause, Safe Mode names it and turns off
  its package only, in that program only, after the third crash. That
  holds for a crash in Foundation, while loading, in a part of a package,
  and in a tweak's own library outside the tweak folder.
- When the crash is in an innocent tweak's code, Safe Mode names that tweak
  (`other-tweak`, `shared-hook-argument`, `host-broken-object`) and, after
  the third crash, turns it off. With it gone, the same bug crashes in
  Foundation, called straight from the tweak at fault, since the program's
  method ends in a tail call (see `tests/scenarios/host.m`); Safe Mode
  names that tweak, and three crashes later turns it off too, and the
  program runs. The innocent tweak stays off until someone turns it back
  on. In `host-broken-object` the fault is the program's, so every tweak
  goes off in the end and the crash stays.
- With no tweak on the stacks (`late-crash`, `host-bug`), Safe Mode names
  no one, and after three crashes within two minutes turns every tweak off
  in that program.
- A tweak that crashes at different places (`flaky`) is suspected each
  time, but Safe Mode counts the same crash only at the same place, so it
  turns every tweak off in that program instead of only that tweak.
- When the program itself is at fault, no tweak setting stops the crash.

`ScenarioBystander` hooks `-run` in every scenario and only calls the
original, so it is on the stack below most crashes; it is suspected only in
`host-broken-object`, where its hook is the first code to touch the broken
object.

## Running it on a device

The [device test package](../README.md) carries the benchmark. With
Burrow's loader in use, as root:

```sh
sudo burrow-tests scenarios
```

It installs the scenario packages, `com.nexusjb.scenario.*`, runs the 13
scenarios, which takes about 10 minutes, prints one result per scenario and
a summary, and writes every run's details as JSON to
`/var/mobile/Documents/burrow-scenarios-<date>.json`. It turns every
scenario tweak back on after each scenario; Safe Mode's events stay in its
log. A scenario that ends unlike in the tests on macOS is marked `[!]`.

Safe Mode counts crashes for ten minutes, so a run soon after another that
stopped halfway says how long to wait. To remove the scenario packages:

```sh
sudo burrow-tests scenarios remove
```

The crashes are real: the system writes the reports and burrowd handles
them as it handles any app's. The scenario programs and tweaks crash only
in the scenario programs.

The crash log keeps 50 entries, and a run adds about as many, so the
benchmark copies the log before its first scenario and puts it back after
the last: without the scenario programs' crashes and their reports, with
the entries they pushed out, and with any crash of another app in between,
each where the log had it.
A run that is stopped halfway leaves the copy, and the next run or
`sudo burrow-tests scenarios remove` puts it back. Safe Mode's events of the
scenarios stay.

A crash with every tweak off is left alone by burrowd, but the system
writes its report a moment after the program ends. The runner waits for
that report, up to 30 seconds, and removes it before it turns the tweaks
back on: otherwise burrowd reads it later as a crash with every tweak
loaded. On the iPhone 14 Pro Max on 2026-12-19, before this wait, the last
crash of `host-broken-object` came into the crash log that way, after the
log was put back. With the wait, on the iPhone XS Max with RootHide on the
same day, the crash log after the run was the same as before it, line for
line.

## Running it on macOS

`make test-scenarios` builds the same programs and tweaks for macOS and
runs them with the test build of the loader. Safe Mode runs in the runner,
reading the system's crash reports as burrowd would, with a dpkg database
made from `tests/scenarios/packages.txt`. The test fails when a scenario
does not end the way its row above says, so a change to how Safe Mode names
a suspect shows here.

## Sources

| File | Contents |
| ---- | -------- |
| `tests/scenarios/host.m` | The scenario program |
| `tests/scenarios/tweak.c` | The scenario tweaks, built once per tweak |
| `tests/scenarios/kit.c` | `libScenarioKit.dylib`, ScenarioKit's own library |
| `tests/scenarios/packages.txt` | The scenario packages and their tweaks |
| `tests/scenarios/runner.m` | The runner, and the scenarios with their causes and expected results |
| `scripts/build-scenarios.sh` | Builds all of it for macOS or a device |
| `scripts/package-scenarios.sh` | One `.deb` per scenario package |
