// SPDX-License-Identifier: Apache-2.0
//
// Finds the tweaks in a crash report and the one the crash points to, the
// suspect. A suspect is where the crash happened, not proof of its cause.
// Safe Mode and the crash log both use it. See docs/safe-mode.md.

#import <Foundation/Foundation.h>

#import "crash_report.h"

NS_ASSUME_NONNULL_BEGIN

@interface BurrowCrashAnalysis : NSObject
// The tweaks in the process, sorted by name: those on the threads' stacks,
// the only images reports list, the tweak Burrow's loader was opening, and,
// with the analyzer's filters, those whose filters surely matched.
@property (nonatomic, readonly, copy) NSArray<NSString *> *tweaks;
// Where each of those tweaks is on disk, when known.
@property (nonatomic, readonly, copy) NSDictionary<NSString *, NSString *> *tweakPaths;
// The suspect, or nil. (The name is kept for compatibility.)
@property (nonatomic, readonly, copy, nullable) NSString *culprit;
@property (nonatomic, readonly, nullable) BurrowCrashFrame *culpritFrame;
// One line for people: what happened and where.
@property (nonatomic, readonly, copy) NSString *reason;
@end

@class BurrowTweakFilters;

@interface BurrowCrashAnalyzer : NSObject

// With filters, a report's tweaks include those the loader loaded by their
// filters, though no image of theirs is in the report. Nil by default.
@property (nonatomic, strong, nullable) BurrowTweakFilters *filters;

// tweakDirectories and jailbreakRoots list each directory under every path
// a crash report may use for it, such as /var/jb and its real path.
- (instancetype)initWithTweakDirectories:(NSArray<NSString *> *)tweakDirectories
                          jailbreakRoots:(NSArray<NSString *> *)jailbreakRoots;

- (BurrowCrashAnalysis *)analyzeReport:(BurrowCrashReport *)report;

@end

NS_ASSUME_NONNULL_END
