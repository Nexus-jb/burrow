# How accurate Safe Mode's suspects are

For each crash, Safe Mode names a suspect: the tweak the crash points to
(see [safe-mode.md](safe-mode.md)). Where a crash happens is not always who
caused it. Tweaks hook the same code and run into each other's bugs, and a
tweak can leave bad state behind that crashes an app later. So Safe Mode
turns a tweak off only when the same crash comes back, at the same place,
three times within ten minutes. It then turns off that tweak's whole
package, in that process only.

This page measures how often the suspect is the tweak at fault, in three
ways:

1. Crash reports that people posted in public GitHub issues, where the
   cause was later confirmed.
2. Scenarios whose cause is known, because their tweaks were written to
   cause it.
3. Crashes on the author's own devices.

Safe Mode is experimental. This page gives every result, the misses
included, and the numbers change as more crashes are checked.

## The short answer

- **Public reports, iOS 15 and later:** 49 crashes had a confirmed tweak
  cause. Burrow named the tweak at fault in 32, another tweak in 2, and no
  tweak in 15. When it named a tweak, it was right 32 times out of 34.
  Another 8 crashes had a cause that was not a tweak, and Burrow named no
  tweak for any of them.
- **Scenarios:** in 11 crashes a tweak caused, the first suspect was right
  in 8, wrong in 2 and missing in 1. Every time, the tweak at fault was off
  at the end, and in 7 it was the only tweak off. The results were the same
  on macOS and on four devices: iOS 16, 17, 18 and 26, rootless and
  RootHide.
- **On the author's devices:** 8 crashes had their suspect confirmed and
  none was wrong. Two misses (rows 9 and 14 below) and one wrong action,
  on kills by the system that were not crashes (row 27), were found this
  way and fixed.
- **With no suspect:** Safe Mode does what classic safe modes do, in one
  process only. After three crashes within two minutes, it turns off every
  tweak in the process that keeps crashing.

## 1. Public crash reports

### How

A GitHub search found issues opened since iOS 15's release (September
2021) that hold crash reports from jailbroken devices, about 750 in all.
A workflow (`study/` on the `study/public-crash-reports-*` branches) then:

1. fetched each issue, its comments and attachments on a GitHub runner;
2. ran Burrow's analyzer on every report, unchanged, the same code burrowd
   runs;
3. encrypted the results.

The reports belong to the people who posted them, so they are not
republished; this page links each issue instead.

A cause counts only when it was confirmed without reading the same crash:

- **fixed:** the tweak's developer fixed it, or an update of the tweak
  stopped it;
- **isolated:** the person who reported the crash stopped it by removing
  the tweak, one of its options, or a version of it;
- **developer:** the tweak's own developer said the tweak causes it, for
  example on an iOS version the tweak does not support.

A cause named only by reading the crash report does not count. Each bug
counts once. Two kinds of report are left out:

- reports with no tweak loaded;
- reports of a crash inside dyld while a tweak was being opened. Burrow
  names those from its own loader, and these reports do not have it.

Most issues had no confirmed cause, or no report at all. Those are not
counted either.

### Results

| | Crashes | Tweak at fault named | Another tweak named | No tweak named |
| --- | --- | --- | --- | --- |
| Caused by a tweak | 49 | 32 | 2 | 15 |
| Not caused by a tweak | 8 | | 0 | 8 |

The two wrong suspects are the case where a tweak breaks state and another
tweak's hook is where the crash happens:

- **Triggr** left a button press unreleased, and SpringBoard crashed later
  in BarXSBoard's hook.
- **TrollPad**'s rotation hook crashed SpringBoard in Lynx's code. This may
  be the same bug as TrollPad #20 below, which counts as no suspect. Both
  are kept.

Each wrong suspect would be turned off only after the same crash three
times. The scenarios below show what happens next.

Most of the 15 crashes with no suspect fall into three groups:

- **No tweak code on the crashing thread.** The crash is in the app's own
  code or in Apple's code, after a tweak's change (YouTube, Spotify,
  Instagram, Brave).
- **Code outside the tweak folder.** The tweak's code is in a settings
  bundle or a library of its own (MacStatusBar&Dock, the settings of Lynx 2
  and Quart17).
- **The tweak is not on the stack at all** (IMRead, TrollPad #20).

Safe Mode then turns off every tweak in that process after three crashes
within two minutes.

On iOS 14 and older, from the first study's sample: 17 crashes. The suspect
was right in 7, wrong in 3, and missing in 6. One crash was not caused by a
tweak, and no tweak was named.

### Every crash counted, iOS 15 and later

| Issue | iOS | Process | Cause | Confirmed by | Suspect | Result |
| ----- | --- | ------- | ----- | ------------ | ------- | ------ |
| [Jond-ie/triggr#9](https://github.com/Jond-ie/triggr/issues/9) | 17 | SpringBoard | Triggr + TriggrRelay | fixed | BarXSBoard | **wrong** |
| [khanhduytran0/TrollPad#17](https://github.com/khanhduytran0/TrollPad/issues/17) | 16 | SpringBoard | TrollPad | isolated | Lynx | **wrong** |
| [3h6-1/IMRead#11](https://github.com/3h6-1/IMRead/issues/11) | 15 | SpringBoard | IMRead | isolated | none | none |
| [BesiktasliSeba/MacStatusBarAndDock#12](https://github.com/BesiktasliSeba/MacStatusBarAndDock/issues/12) | 16 | SpringBoard | MacDock + MacStatusBar | fixed | none | none |
| [BesiktasliSeba/MacStatusBarAndDock#23](https://github.com/BesiktasliSeba/MacStatusBarAndDock/issues/23) | 17 | SpringBoard | MacDock + MacStatusBar | fixed | none | none |
| [BesiktasliSeba/MacStatusBarAndDock#27](https://github.com/BesiktasliSeba/MacStatusBarAndDock/issues/27) | 17 | Preferences | MacDock + MacStatusBar | fixed | none | none |
| [EolnMsuk/AntiDarkSword#4](https://github.com/EolnMsuk/AntiDarkSword/issues/4) | 16 | Client | AntiDarkSwordUI | fixed | none | none |
| [faroukbmiled/RyukGram#100](https://github.com/faroukbmiled/RyukGram/issues/100) | 16 | Instagram | RyukGram | fixed | none | none |
| [Galactic-Dev/iSponsorBlock#118](https://github.com/Galactic-Dev/iSponsorBlock/issues/118) | 15 | YouTube | iSponsorBlock | fixed | none | none |
| [Gu3hi/Quart17#2](https://github.com/Gu3hi/Quart17/issues/2) | 17 | Preferences | Quart17 | fixed | none | none |
| [khanhduytran0/TrollPad#20](https://github.com/khanhduytran0/TrollPad/issues/20) | 16 | SpringBoard | TrollPad | isolated | none | none |
| [MTACS/Lynx2#335](https://github.com/MTACS/Lynx2/issues/335) | 15 | SpringBoard | Lynx | fixed | none | none |
| [MTACS/Lynx2#363](https://github.com/MTACS/Lynx2/issues/363) | 16 | Preferences | Lynx | fixed | none | none |
| [PoomSmart/Return-YouTube-Dislikes#82](https://github.com/PoomSmart/Return-YouTube-Dislikes/issues/82) | 16 | YouTube | YouTubeDislikesReturn | fixed | none | none |
| [PoomSmart/Return-YouTube-Dislikes#85](https://github.com/PoomSmart/Return-YouTube-Dislikes/issues/85) | 17 | YouTube | YouTubeDislikesReturn | isolated | none | none |
| [whoeevee/EeveeSpotifyReborn#45](https://github.com/whoeevee/EeveeSpotifyReborn/issues/45) | 15 | Spotify | EeveeSpotify | developer | none | none |
| [Yves000/NextUp3#5](https://github.com/Yves000/NextUp3/issues/5) | 16 | Spotify | NextUp3 | developer | none | none |
| [acquitelol/flora#30](https://github.com/acquitelol/flora/issues/30) | 16 | Preferences | Fiona | isolated | Fiona | right |
| [dayanch96/YTMusicUltimate#340](https://github.com/dayanch96/YTMusicUltimate/issues/340) | 16 | YouTubeMusic | YTMusicUltimate | developer | YTMusicUltimate | right |
| [donato-fiore/TrollDecrypt#20](https://github.com/donato-fiore/TrollDecrypt/issues/20) | 16 | TrollDecrypt | Shadow | isolated | Shadow | right |
| [Janisbtw/Glance#15](https://github.com/Janisbtw/Glance/issues/15) | 16 | SpringBoard | Flora | isolated | Flora | right |
| [Janisbtw/Glance#4](https://github.com/Janisbtw/Glance/issues/4) | 16 | SpringBoard | Glance | fixed | Glance | right |
| [level3tjg/RedditFilter#19](https://github.com/level3tjg/RedditFilter/issues/19) | 15 | RedditApp | RedditFilter | fixed | RedditFilter | right |
| [level3tjg/TwitchAdBlock#27](https://github.com/level3tjg/TwitchAdBlock/issues/27) | 15 | Twitch | TwitchAdBlock | fixed | TwitchAdBlock | right |
| [MatoiDev/Witcher#4](https://github.com/MatoiDev/Witcher/issues/4) | 15 | SpringBoard | Witcher | fixed | Witcher | right |
| [miki-fp/griddy#11](https://github.com/miki-fp/griddy/issues/11) | 16 | SpringBoard | Griddy | developer | Griddy | right |
| [MiRO92/uYou-for-YouTube#297](https://github.com/MiRO92/uYou-for-YouTube/issues/297) | 15 | YouTube | aaaSnowBoardUISB + uYou | isolated | aaaSnowBoardUISB | right |
| [MTACS/Lynx2#212](https://github.com/MTACS/Lynx2/issues/212) | 16 | SpringBoard | Lynx | isolated | Lynx | right |
| [MTACS/Lynx2#358](https://github.com/MTACS/Lynx2/issues/358) | 16 | SpringBoard | Lynx | isolated | Lynx | right |
| [MTACS/Lynx2#394](https://github.com/MTACS/Lynx2/issues/394) | 16 | SpringBoard | Lynx | isolated | Lynx | right |
| [MTACS/Lynx2#434](https://github.com/MTACS/Lynx2/issues/434) | 16 | SpringBoard | Lynx | isolated | Lynx | right |
| [MTACS/Vitreux#12](https://github.com/MTACS/Vitreux/issues/12) | 16 | SpringBoard | Vitreux | isolated | Vitreux | right |
| [MTACS/Vitreux#16](https://github.com/MTACS/Vitreux/issues/16) | 15 | SpringBoard | Vitreux | isolated | Vitreux | right |
| [opa334/CCSupport#19](https://github.com/opa334/CCSupport/issues/19) | 17 | Preferences | CCSupport | developer | CCSupport | right |
| [opa334/Choicy#62](https://github.com/opa334/Choicy/issues/62) | 18 | Files | Choicy | fixed | Choicy | right |
| [opa334/Dopamine#644](https://github.com/opa334/Dopamine/issues/644) | 15 | SpringBoard | DebugOpenCVWithDopamine | developer | DebugOpenCVWithDopamine | right |
| [palera1n/palera1n#672](https://github.com/palera1n/palera1n/issues/672) | 16 | Loader | Shadow | isolated | Shadow | right |
| [pookjw/DynamicAlert#4](https://github.com/pookjw/DynamicAlert/issues/4) | 16 | SpringBoard | DynamicAlertSpringBoard | developer | DynamicAlertSpringBoard | right |
| [PoomSmart/EmojiPort-PE#18](https://github.com/PoomSmart/EmojiPort-PE/issues/18) | 16 | Preferences | PreferenceLoader | isolated | PreferenceLoader | right |
| [PoomSmart/Return-YouTube-Music-Dislikes#3](https://github.com/PoomSmart/Return-YouTube-Music-Dislikes/issues/3) | 16 | YouTubeMusic | ReturnYouTubeMusicDislikes | developer | ReturnYouTubeMusicDislikes | right |
| [PoomSmart/YTMABConfig#2](https://github.com/PoomSmart/YTMABConfig/issues/2) | 16 | YouTubeMusic | YTMABConfig | developer | YTMABConfig | right |
| [ren7995/Atria#16](https://github.com/ren7995/Atria/issues/16) | 15 | SpringBoard | Atria + Zenith | isolated | Zenith | right |
| [RUGMJ/pinnacle#47](https://github.com/RUGMJ/pinnacle/issues/47) | 16 | SpringBoard | Pinnacle + Everest | isolated | Everest | right |
| [s-gdn/Atria-iOS17#1](https://github.com/s-gdn/Atria-iOS17/issues/1) | 26 | SpringBoard | Atria | developer | Atria | right |
| [sergealagon/Immortalizer#15](https://github.com/sergealagon/Immortalizer/issues/15) | 18 | SpringBoard | Immortalizer | isolated | Immortalizer | right |
| [shalamand3r/DateLyrics#1](https://github.com/shalamand3r/DateLyrics/issues/1) | 16 | Music | DateLyrics | isolated | DateLyrics | right |
| [therealhoodboy/coreux#6](https://github.com/therealhoodboy/coreux/issues/6) | 16 | SpringBoard | CC26 | developer | CC26 | right |
| [winaviation-tweaks/liquidass#108](https://github.com/winaviation-tweaks/liquidass/issues/108) | 16 | backboardd | liquidass + LiquidAssBackboardd | isolated | liquidass | right |
| [winaviation-tweaks/liquidass#71](https://github.com/winaviation-tweaks/liquidass/issues/71) | 16 | backboardd | LiquidAssBackboardd | isolated | LiquidAssBackboardd | right |
| [emexlab/FridaCodeManager#11](https://github.com/emexlab/FridaCodeManager/issues/11) | 16 | swifty | not a tweak | fixed | none | right: none |
| [Jond-ie/triggr#7](https://github.com/Jond-ie/triggr/issues/7) | 17 | TriggrApp | not a tweak | fixed | none | right: none |
| [level3tjg/RedditFilter#21](https://github.com/level3tjg/RedditFilter/issues/21) | 17 | RedditApp | not a tweak | developer | none | right: none |
| [opa334/Dopamine#393](https://github.com/opa334/Dopamine/issues/393) | 16 | MobilePhone | not a tweak | fixed | none | right: none |
| [owngoal-dev/Xrash#5](https://github.com/owngoal-dev/Xrash/issues/5) | 18 | Xrash | not a tweak | fixed | none | right: none |
| [roothide/Bootstrap#309](https://github.com/roothide/Bootstrap/issues/309) | 16 | MobileSMS | not a tweak | fixed | none | right: none |
| [saihgupr/remotecompanion#240](https://github.com/saihgupr/remotecompanion/issues/240) | 17 | RemoteCompanion | not a tweak | fixed | none | right: none |
| [Torrekie/Battman#9](https://github.com/Torrekie/Battman/issues/9) | 16 | Battman | not a tweak | fixed | none | right: none |

## 2. Scenarios with known causes

[scenarios.md](scenarios.md) describes them. There are 13 programs, each
run with the same 16 test tweaks loaded. The runner runs each program
again and again, until it stops crashing. The system writes the crash
reports, and burrowd handles them as it would any app's. The same table
comes from `sudo burrow-tests scenarios` on a device and from `make
test-scenarios` on macOS.

| Scenario | Cause | First suspect | Off at the end | Then |
| -------- | ----- | ------------- | -------------- | ---- |
| own-crash | OwnCrash | OwnCrash | OwnCrash | runs |
| exception | Throws | Throws | Throws | runs |
| load-crash | LoadCrash | LoadCrash | LoadCrash | runs |
| suite | Suite's package | SuiteHelper | Suite, SuiteHelper | runs |
| library | Kit | Kit | Kit | runs |
| shared-hook | HookFirst | HookFirst | HookFirst | runs |
| combination | Tagger with TagReader | TagReader | TagReader | runs |
| late-crash | LateCrash | none | every tweak | runs |
| flaky | Flaky | Flaky | every tweak | runs |
| other-tweak | Caller | **Formatter** | Formatter, Caller | runs |
| shared-hook-argument | HookSecond | **HookFirst** | HookFirst, HookSecond | runs |
| host-bug | the program | none | every tweak | still crashes |
| host-broken-object | the program | **Bystander** | every tweak | still crashes |

In `other-tweak` and `shared-hook-argument`, the crash happens in an
innocent tweak's code, and Safe Mode turns that tweak off after the third
crash. The bug is still there, and it now crashes in a way that shows the
tweak at fault. Three crashes later Safe Mode turns that one off too, and
the program runs, with one innocent tweak off. `flaky` crashes at two
places in turn. Safe Mode counts the same crash only at the same place, so
it falls back to turning off every tweak. When the program itself is at
fault, no tweak setting stops the crash.

Run so far on:

| Where | Result |
| ----- | ------ |
| macOS 15 and 26 (CI) | every scenario as in the table |
| iPhone 14 Pro Max, iOS 16.3.1, Dopamine rootless | every scenario as in the table, in about 5 minutes: with Burrow 0.1.0~rc.8 on 2026-12-15, and again with dev.252 (built with Xcode 27) on 2026-12-19. Each scenario ended the same way, with the same suspects and the same tweaks off; only the place given for `late-crash` changed, from CoreFoundation's exception to the program's own code (#51) |
| iPhone XS Max, iOS 18.1.1, RootHide Dopamine | every scenario as in the table, with dev.257 on 2026-12-19: run by run the same suspects, Safe Mode actions and tweaks off as on the iPhone 14 Pro Max. The crash log after the run was the same as before it. iOS 18's reports also give the uncaught exception and its message, so the log says more for 3 scenarios |
| iPhone 11 Pro Max, iOS 26.0, Dopamine rootless | every scenario as in the table, with dev.262 on 2026-12-19: run by run the same as on the other two devices. The crash log after the run held the same entries as before it, with one reported late in another place (fixed in #71). late-crash was placed in CoreFoundation instead of the program's code (fixed in #73) |
| iPad (8th generation), iPadOS 17.5.1, Dopamine rootless | every scenario as in the table, with dev.272 on 2026-12-19: run by run the same as on the three iPhones. The crash log after the run was the same as before it |

On all four devices, with iOS 16, 17, 18 and 26, rootless and RootHide,
every run of every scenario ended the same way: the same suspect, the same
action of Safe Mode and the same tweaks off. Only the wording of some
reasons differs, since newer reports give the uncaught exception and its
message.

## 3. Crashes on the author's devices

Two kinds of crash were checked on the author's devices:

- crashes that came in normal use;
- known bugs of outdated or public tweaks, installed on purpose.

The test devices are an iPhone 14 Pro Max (iOS 16.3.1), an iPad (iPadOS
17.5.1), an iPhone XS Max (iOS 18.1.1, RootHide) and an iPhone 11 Pro Max
(iOS 26.0). To check a suspect, its package was turned off in that process
only, and the same thing was done again. Several of the tweaks are the
author's own (Ultra Team), so their causes were confirmed in their code.

| Row | Date | App | Suspect | Result | Cause |
| --- | ---- | --- | ------- | ------ | ----- |
| 5 | 2026-12-04 | X | UltraSocial | pending | one crash, not yet checked |
| 6 | 2026-12-05 | SpringBoard | Ultra Stardust | right | its own bug, fixed by its developer |
| 7 | 2026-12-07 | Settings (iPad) | none | none | Lynx 2's "Use custom scaling" (MTACS/Lynx2#440); the crash is in Apple's settings code |
| 8 | 2026-12-07 | backboardd | none | none | LiquidAss 0.1.0b; crashes in QuartzCore, never three within two minutes, so Safe Mode did not act |
| 9 | 2026-12-07 | Settings | none | **missed** | the same Lynx 2 bug; Safe Mode ignored the crashes, fixed in #43 |
| 10, 11 | 2026-12-07 | Settings, SpringBoard | none | none | the same bug with #43: every tweak turned off in Settings, then in SpringBoard |
| 12 | 2026-12-08 | SpringBoard | DynamicAlertSpringBoard | right | DynamicAlert does not support iOS 16 (pookjw/DynamicAlert#4) |
| 13 | 2026-12-11 | SpringBoard | UltraControl | right | its own bug; turned off in SpringBoard only, and the fix was running 26 minutes later |
| 14 | 2026-12-11 | SpringBoard | none | **missed** | UltraLiveWidgets hung while loading; hangs were ignored, fixed in #44 |
| 15 | 2026-12-11 | SpringBoard | UltraLiveWidgets | right | the same hang with #44: turned off at the first hang, and 28 other tweaks kept loading |
| 16 | 2026-12-11 | X | UltraSocial | right | its video download button, confirmed by its developer |
| 17 | 2026-12-15 | mediaserverd | AudioRecorder | unknown | one crash that did not come back |
| 18 | 2026-12-16 | NewTerm | none | none | UltraKeys 0.1.0~beta1, the author's keyboard tweak: a gesture delegate that does not answer a selector, thrown in UIKit; two crashes, so Safe Mode did not act |
| 19 | 2026-12-16 | Spotlight | none | none | the same UltraKeys bug; every tweak turned off in Spotlight only, and the crash stopped |
| 20 | 2026-12-16 | Settings | none | none | the same bug; every tweak turned off in Settings only |
| 21 | 2026-12-16 | Settings | none | none | Ultra Live Widgets' settings bundle, outside the tweak folder; every tweak turned off in Settings |
| 22 | 2026-12-15 | Pinterest's extension | none | right (no tweak) | dyld stopped it at launch: it needs SwiftData, from iOS 17 |
| 23 | 2026-12-17 | SpringBoard | UltraIsland | right | beta1 was built with unsigned Objective-C class metadata, so it failed pointer authentication as it loaded; led to #59 and #60, which skip such tweaks |
| 24 | 2026-12-17 | SpringBoard | UltraIsland | right | beta2: unsigned constant strings, in its constructor; led to #61 |
| 25 | 2026-12-17 | SpringBoard | UltraIsland | right | beta3: an unsigned isa that its code writes into blocks, as a phone call came in; one crash |
| 26 | 2026-12-17 | Settings | none | none | UltraIsland beta2's settings bundle (unsigned constant strings), outside the tweak folder; one crash |
| 27 | 2026-12-18 | ReplayKitAngel | none | **wrong action** | not a crash: FrontBoard killed it three times in half a second for drawing while the phone was locked (0x2bad45ec), and Safe Mode turned every tweak off there; fixed in #65 |
| 28 | 2026-12-18 | Settings | none | none | LiquidGlass3D's settings bundle, built with unsigned class metadata; the loader skips the tweak itself (#60) |

On iOS 26 (iPhone 11 Pro Max, Dopamine 3), `burrow-tests springboard`
crashed SpringBoard three times. Safe Mode turned off the test tweak in
SpringBoard only, and SpringBoard kept running.

## What Safe Mode does not see yet

- **Tweaks that load through another library.** A tweak whose filter
  matches only a framework that the process loads indirectly, for example
  Lynx 2's `com.apple.UIKit` filter in SpringBoard, is not counted as
  loaded.
- **Code outside the tweak folder.** A crash in a tweak's settings bundle,
  or in its own library when no tweak code is below it on the stack, has
  no suspect.
- **Settings bundles built without signed metadata.** PreferenceLoader
  loads them, not Burrow's loader, so one still crashes Settings as its
  page opens (rows 26 and 28). `burrowctl check` lists them.
- **Unsigned pointers that code writes.** `burrowctl check` and the loader
  read the signing of the metadata in a tweak's data. An isa that the
  compiler writes unsigned in code, as for some blocks (row 25), is not
  seen until it crashes.
- **Crashes at different places.** A tweak that crashes at a different
  place each time is suspected each time, but Safe Mode falls back to
  turning off every tweak in that process.
- **Hangs.** They count only while Burrow's loader is opening a tweak.
- **The sample.** Public crash reports with a confirmed cause are few.
  These numbers will move as more crashes are checked.
