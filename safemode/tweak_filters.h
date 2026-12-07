// SPDX-License-Identifier: Apache-2.0
//
// Which tweaks Burrow's loader loaded into a crashed process, worked out
// from the tweaks' filters. Crash reports list only the images on the
// threads' stacks, so a crash with no tweak code on any stack names no tweak
// at all, though tweaks were loaded. This reads each filter the way the
// loader does (src/loader.c), but from outside the process, after it ended.
// So it counts only what surely matched there: the executable's name, the
// process's bundle identifier, and the bundles of the libraries the report
// lists or the executable loads directly. A filter that matches only by
// class, or by a bundle loaded some other way, is not counted.

#import <Foundation/Foundation.h>

#import "crash_report.h"

NS_ASSUME_NONNULL_BEGIN

@interface BurrowTweakFilters : NSObject

// directory holds the tweaks and their filters; settingsPath is the loader's
// settings, which turn tweaks off. Both are read when first needed.
- (instancetype)initWithTweakDirectory:(NSString *)directory settingsPath:(nullable NSString *)settingsPath;

// The tweaks whose filters surely matched the report's process and that the
// settings left on there, sorted by name. A tweak manager counts only with
// another tweak, as the loader loads it only then.
- (NSArray<NSString *> *)tweaksLoadedInReport:(BurrowCrashReport *)report;

// Where a tweak is on disk.
- (NSString *)pathOfTweak:(NSString *)name;

@end

NS_ASSUME_NONNULL_END
