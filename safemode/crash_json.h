// SPDX-License-Identifier: Apache-2.0
//
// The crash log as burrowctl json gives it to package managers: the crashes
// with a suspect, so that a package manager can show them and, with
// the person's consent, send one to the tweak's developer, and the crashes
// with none, only to show. Nothing here leaves the device. See
// docs/safe-mode.md.

#import <Foundation/Foundation.h>

#import "crash_log.h"
#import "crash_report.h"

NS_ASSUME_NONNULL_BEGIN

// At most this many frames are given for a crash.
extern const NSUInteger BurrowCrashJSONFrameLimit;
// An uncaught exception's message is cut to this many characters.
extern const NSUInteger BurrowCrashJSONMessageLimit;

// One crash log entry as JSON. report is the kept copy of its crash report,
// read again for the exception and the frames; without it they are null and
// empty. Images are named by file name, never by path.
NSDictionary *BurrowCrashJSONEntry(NSDictionary *entry, BurrowCrashReport *_Nullable report);

// The newest entries with a suspect, newest first, at most limit.
NSArray<NSDictionary *> *BurrowCrashJSONEntries(BurrowCrashLog *log, NSUInteger limit);

// The newest entries with no suspect, newest first, at most limit: crashes
// of processes with tweaks loaded where no tweak's code was to blame. Their
// tweak is null, and their tweaks are every tweak that was loaded.
NSArray<NSDictionary *> *BurrowCrashJSONEntriesWithoutSuspect(BurrowCrashLog *log, NSUInteger limit);

NS_ASSUME_NONNULL_END
