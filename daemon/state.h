// SPDX-License-Identifier: Apache-2.0
//
// What is installed and active on the jailbreak: which tweak loader
// and hooking engine the system uses, whether burrowd runs, and the guard.
//
// The Burrow package replaces ElleKit: the files the jailbreak and the
// tweaks use, usr/lib/TweakLoader.dylib and the hooking engine's
// CydiaSubstrate, libsubstrate, libhooker and libblackjack, are its links to
// Burrow's loader and engine. The guard has no other loader to go back to,
// so when Burrow fails it turns every tweak off instead.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The jailbreak root: /var/jb on a rootless jailbreak; on RootHide, the
// hidden root this program is installed in (src/jbroot.h). nil when it
// cannot be found, which a program checks before it uses the paths below.
NSString *_Nullable BurrowJailbreakRoot(void);

// path, written from the jailbreak root (such as @"/usr/lib/TweakInject"),
// as a path on disk.
NSString *BurrowJailbreakPath(NSString *path);

// A path on disk inside the jailbreak root, written the way people see it:
// under /var/jb on a rootless jailbreak, from the hidden root on RootHide
// (as its dpkg lists show it). nil for a path outside the jailbreak root.
NSString *_Nullable BurrowDisplayPath(NSString *path);

NSString *BurrowSystemLoaderPath(void);      // what the jailbreak loads into every process
NSString *BurrowSystemEnginePath(void);      // what tweaks link against
NSString *BurrowLoaderPath(void);            // Burrow's loader
NSString *BurrowEnginePath(void);            // Burrow as CydiaSubstrate
NSString *BurrowDaemonPIDPath(void);
NSString *BurrowDaemonStatisticsPath(void);  // what burrowd has read, written after each look
NSString *BurrowTrialPath(void);             // when the guard's trial ends: Until (NSDate)
NSString *BurrowGuardPath(void);             // when the guard turned every tweak off: Date, Reason
NSString *BurrowTweaksOffPath(void);         // the guard's marker, which Burrow's loader checks first

// How long after an install or an upgrade the guard watches SpringBoard most
// closely.
extern const NSTimeInterval BurrowTrialLength;

// Starts the guard's trial, after each install and upgrade of the package
// and when tweaks are turned back on: from now on, crash reports count for
// the guard, and until BurrowTrialLength from now SpringBoard crashing twice
// turns every tweak off. It sets the time of the system's loader and engine
// links to now, which is when Burrow's loader and engine count as active.
BOOL BurrowStartTrial(NSError **error);

// The guard's way out: makes the marker, so that Burrow's loader loads no
// tweak into new processes, and records when and why. The trial ends.
BOOL BurrowTurnTweaksOff(NSString *reason, NSError **error);

// Takes the marker and the record away, and starts a new trial.
BOOL BurrowTurnTweaksBackOn(NSError **error);

// When and why the guard turned every tweak off (Date, Reason), while the
// marker is there; nil otherwise.
NSDictionary *_Nullable BurrowTweaksOffRecord(void);

// "Burrow", "ElleKit", "none", or the path the file resolves to.
NSString *BurrowOwnerOfFile(NSString *path);

// When Burrow's loader became the system's tweak loader, or nil.
NSDate *_Nullable BurrowLoaderActiveSince(void);

// When Burrow's engine became the system's hooking engine, or nil.
NSDate *_Nullable BurrowEngineActiveSince(void);

// The running burrowd's process ID, or 0.
pid_t BurrowDaemonPID(void);

// Whether tweak injection is off in Dopamine: its marker, basebin/.safe_mode
// in the jailbreak root, which Dopamine makes when tweak injection is turned
// off in its settings and after a userspace panic. While it is there, no
// process loads the system's tweak loader, whichever loader that is, until
// tweak injection is turned back on and the userspace reboots.
BOOL BurrowTweakInjectionOffInRoot(NSString *root);
BOOL BurrowTweakInjectionOff(void);

NS_ASSUME_NONNULL_END
