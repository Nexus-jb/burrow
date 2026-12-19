// SPDX-License-Identifier: Apache-2.0

#import "safe_mode.h"

#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <sys/file.h>
#include <unistd.h>

NSString *const BurrowSafeModeEventDate = @"Date";
NSString *const BurrowSafeModeEventProcess = @"Process";
NSString *const BurrowSafeModeEventTweak = @"Tweak";
NSString *const BurrowSafeModeEventReason = @"Reason";
NSString *const BurrowSafeModeEventReport = @"Report";
NSString *const BurrowSafeModeEventAction = @"Action";
NSString *const BurrowSafeModeEventPackage = @"Package";
NSString *const BurrowSafeModeEventSuspect = @"Suspect";

static NSString *const BurrowSafeModeErrorDomain = @"BurrowSafeMode";
static NSString *const AllTweaks = @"*";

// A crash points to a tweak, but one crash does not show that the tweak
// caused it: tweaks hook busy code, work together, and crash code of
// others. Safe Mode acts only when the same crash comes this many times in
// a process within the window: the same suspect, at the same place.
static const NSUInteger SuspectRepeats = 3;
static const NSTimeInterval SuspectWindow = 600;
// The repeated-crash rule: this many crashes of one process within the
// window, with tweaks loaded and no repeated suspect, turn every tweak off
// there.
static const NSUInteger RepeatedCrashes = 3;
static const NSTimeInterval RepeatedCrashWindow = 120;
static const NSTimeInterval KeptCrashAge = 600;
static const NSUInteger KeptCrashes = 100;
static const NSUInteger KeptEvents = 100;
static const NSUInteger KeptIncidents = 200;

static NSError *safe_mode_error(NSString *description) {
    return [NSError errorWithDomain:BurrowSafeModeErrorDomain
                               code:1
                           userInfo:@{ NSLocalizedDescriptionKey : description }];
}

static id typed(id value, Class type) {
    return [value isKindOfClass:type] ? value : nil;
}

// The same rules as the loader: a dictionary whose DisabledTweaks is an
// array and whose DisabledInProcesses maps names to arrays.
static BOOL settings_are_valid(id settings) {
    NSDictionary *dictionary = typed(settings, [NSDictionary class]);
    if (!dictionary) {
        return NO;
    }
    id everywhere = dictionary[@"DisabledTweaks"];
    if (everywhere && !typed(everywhere, [NSArray class])) {
        return NO;
    }
    id processes = dictionary[@"DisabledInProcesses"];
    if (!processes) {
        return YES;
    }
    if (!typed(processes, [NSDictionary class])) {
        return NO;
    }
    for (id list in [processes allValues]) {
        if (!typed(list, [NSArray class])) {
            return NO;
        }
    }
    return YES;
}

@implementation BurrowSafeMode {
    BurrowCrashAnalyzer *_analyzer;
    NSString *_settingsPath;
    NSString *_statePath;
}

- (instancetype)initWithTweakDirectories:(NSArray<NSString *> *)tweakDirectories
                          jailbreakRoots:(NSArray<NSString *> *)jailbreakRoots
                            settingsPath:(NSString *)settingsPath
                               statePath:(NSString *)statePath {
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc] initWithTweakDirectories:tweakDirectories
                                                                           jailbreakRoots:jailbreakRoots];
    return [self initWithAnalyzer:analyzer settingsPath:settingsPath statePath:statePath];
}

- (instancetype)initWithAnalyzer:(BurrowCrashAnalyzer *)analyzer
                    settingsPath:(NSString *)settingsPath
                       statePath:(NSString *)statePath {
    self = [super init];
    if (self) {
        _analyzer = analyzer;
        _settingsPath = [settingsPath copy];
        _statePath = [statePath copy];
    }
    return self;
}

// Where a crash points: the suspect's image and the offset in it, or that
// Burrow's loader was opening the suspect. Two crashes at the same place
// are the same crash.
static NSString *crash_site(NSString *suspect, BurrowCrashFrame *frame) {
    if (!frame) {
        return [suspect stringByAppendingString:@" while loading"];
    }
    return [NSString stringWithFormat:@"%@+0x%llx", frame.image.name ?: suspect, frame.imageOffset];
}

// A directory under its real path, when it exists.
static NSString *directory_key(NSString *path) {
    NSString *directory = path.stringByDeletingLastPathComponent;
    char resolved[PATH_MAX];
    return realpath(directory.fileSystemRepresentation, resolved) ? @(resolved) : directory;
}

// The suspect and every other tweak its package installed in the same
// directory, sorted, and the package's identifier. Tweaks of one package
// often work together, so they are turned off together.
- (NSArray<NSString *> *)tweaksOfPackageOf:(NSString *)suspect path:(NSString *)path package:(NSString **)package {
    *package = nil;
    NSDictionary *owner = path ? [self.packages packageForLibrary:path] : nil;
    NSString *identifier = owner[BurrowPackageIdentifier];
    if (!identifier) {
        return @[ suspect ];
    }
    *package = identifier;
    NSString *directory = directory_key(path);
    NSMutableSet<NSString *> *tweaks = [NSMutableSet setWithObject:suspect];
    for (NSString *library in [self.packages librariesOfPackage:identifier]) {
        if ([directory_key(library) isEqualToString:directory]) {
            [tweaks addObject:library.lastPathComponent.stringByDeletingPathExtension];
        }
    }
    return [tweaks.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

- (NSString *)culpritOfReport:(BurrowCrashReport *)report frame:(BurrowCrashFrame **)frame {
    BurrowCrashAnalysis *analysis = [_analyzer analyzeReport:report];
    if (frame) {
        *frame = analysis.culpritFrame;
    }
    return analysis.culprit;
}

#pragma mark Files

- (int)lock:(NSError **)error {
    NSString *path = [_settingsPath stringByAppendingString:@".lock"];
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0 || flock(fd, LOCK_EX) != 0) {
        if (fd >= 0) {
            close(fd);
        }
        if (error) {
            *error = safe_mode_error([NSString stringWithFormat:@"cannot lock %@", path]);
        }
        return -1;
    }
    return fd;
}

- (NSMutableDictionary *)readSettings:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfFile:_settingsPath];
    if (!data) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:_settingsPath]) {
            if (error) {
                *error = safe_mode_error(@"the loader settings cannot be read");
            }
            return nil;
        }
        return [NSMutableDictionary dictionary];
    }
    id settings = [NSPropertyListSerialization propertyListWithData:data
                                                            options:NSPropertyListMutableContainersAndLeaves
                                                             format:NULL
                                                              error:NULL];
    if (!settings_are_valid(settings)) {
        // The loader loads nothing while the settings are broken; Safe Mode
        // leaves them for the person to fix.
        if (error) {
            *error = safe_mode_error(@"the loader settings are not valid, so Safe Mode leaves them alone");
        }
        return nil;
    }
    return settings;
}

- (NSMutableDictionary *)readState {
    NSData *data = [NSData dataWithContentsOfFile:_statePath];
    id state = data ? [NSPropertyListSerialization propertyListWithData:data
                                                                options:NSPropertyListMutableContainersAndLeaves
                                                                 format:NULL
                                                                  error:NULL]
                    : nil;
    NSMutableDictionary *dictionary = typed(state, [NSMutableDictionary class]) ?: [NSMutableDictionary dictionary];
    for (NSString *key in @[ @"Events", @"Crashes", @"Handled" ]) {
        if (!typed(dictionary[key], [NSMutableArray class])) {
            dictionary[key] = [NSMutableArray array];
        }
    }
    return dictionary;
}

- (BOOL)write:(id)plist to:(NSString *)path error:(NSError **)error {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:error];
    return data && [data writeToFile:path options:NSDataWritingAtomic error:error];
}

- (NSArray<NSDictionary *> *)events {
    NSMutableArray *events = [NSMutableArray array];
    for (id event in [self readState][@"Events"]) {
        if (typed(event, [NSDictionary class])) {
            [events addObject:event];
        }
    }
    return events;
}

#pragma mark Handling

// Adds tweak to the process's list; returns NO if it was already there.
static BOOL turn_off(NSMutableDictionary *settings, NSString *process, NSString *tweak) {
    NSMutableDictionary *processes = settings[@"DisabledInProcesses"];
    if (!processes) {
        processes = [NSMutableDictionary dictionary];
        settings[@"DisabledInProcesses"] = processes;
    }
    NSMutableArray *list = processes[process];
    if (!list) {
        list = [NSMutableArray array];
        processes[process] = list;
    }
    if ([list containsObject:tweak] || [list containsObject:AllTweaks]) {
        return NO;
    }
    [list addObject:tweak];
    return YES;
}

static void keep_last(NSMutableArray *list, NSUInteger count) {
    if (list.count > count) {
        [list removeObjectsInRange:NSMakeRange(0, list.count - count)];
    }
}

- (BOOL)handleReport:(BurrowCrashReport *)report
                name:(NSString *)name
              action:(BurrowSafeModeAction *)action
               event:(NSDictionary **)event
               error:(NSError **)error {
    *action = BurrowSafeModeIgnored;
    if (event) {
        *event = nil;
    }
    NSString *process = report.bundleIdentifier ?: report.processName;
    // Of hangs, only those while Burrow's loader was opening a tweak.
    if (!(report.isCrash || report.hungWhileLoading) || !process.length) {
        return YES;
    }
    // The system's policy kills are not faults of the code, and one moment
    // can give several, as launchd starts the process again and it is
    // killed again: the crash log keeps them, Safe Mode does not count them.
    if (report.isKilledBySystem) {
        return YES;
    }
    BurrowCrashAnalysis *analysis = [_analyzer analyzeReport:report];
    if (!analysis.tweaks.count) {
        return YES;
    }
    int lock = [self lock:error];
    if (lock < 0) {
        return NO;
    }
    BOOL handled = [self handleLockedReport:report
                                     analysis:analysis
                                         name:name
                                      process:process
                                       action:action
                                        event:event
                                        error:error];
    close(lock);
    return handled;
}

- (BOOL)handleLockedReport:(BurrowCrashReport *)report
                  analysis:(BurrowCrashAnalysis *)analysis
                      name:(NSString *)name
                   process:(NSString *)process
                    action:(BurrowSafeModeAction *)action
                     event:(NSDictionary **)event
                     error:(NSError **)error {
    NSMutableDictionary *state = [self readState];
    NSMutableArray *handled = state[@"Handled"];
    if (report.incident && [handled containsObject:report.incident]) {
        *action = BurrowSafeModeAlreadyHandled;
        return YES;
    }
    NSMutableDictionary *settings = [self readSettings:error];
    if (!settings) {
        return NO;
    }
    NSDate *date = report.date ?: [NSDate date];
    NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
    BOOL changed = NO;

    NSMutableArray *crashes = state[@"Crashes"];
    NSIndexSet *old = [crashes indexesOfObjectsPassingTest:^BOOL(id entry, NSUInteger position, BOOL *stop) {
        (void)position;
        (void)stop;
        // Reports can come out of order: crashes after this one stay.
        NSDate *when = typed(typed(entry, [NSDictionary class])[@"Date"], [NSDate class]);
        return !when || [date timeIntervalSinceDate:when] > KeptCrashAge;
    }];
    [crashes removeObjectsAtIndexes:old];
    NSString *suspect = analysis.culprit;
    NSString *site = suspect ? crash_site(suspect, analysis.culpritFrame) : nil;
    NSMutableDictionary *crash = [NSMutableDictionary dictionaryWithDictionary:@{ @"Process" : process, @"Date" : date }];
    if (suspect) {
        crash[@"Suspect"] = suspect;
        crash[@"Site"] = site;
    }
    [crashes addObject:crash];
    keep_last(crashes, KeptCrashes);
    NSUInteger recent = 0;
    NSUInteger same = 0;
    for (NSDictionary *entry in crashes) {
        NSTimeInterval age = [date timeIntervalSinceDate:entry[@"Date"]];
        if (![entry[@"Process"] isEqual:process] || age < 0) {
            continue;
        }
        if (age <= RepeatedCrashWindow) {
            recent++;
        }
        if (suspect && age <= SuspectWindow && [entry[@"Suspect"] isEqual:suspect] && [entry[@"Site"] isEqual:site]) {
            same++;
        }
    }
    void (^forget)(void) = ^{
        NSIndexSet *mine = [crashes indexesOfObjectsPassingTest:^BOOL(id entry, NSUInteger position, BOOL *stop) {
            (void)position;
            (void)stop;
            return [entry[@"Process"] isEqual:process];
        }];
        [crashes removeObjectsAtIndexes:mine];
    };

    // The watchdog killed the process while Burrow's loader was opening a
    // tweak: what hung is known, and every hang lasts the watchdog's whole
    // timeout, so Safe Mode acts on the first one. Waiting for three would
    // be too late on Dopamine, which turns off every tweak when SpringBoard
    // has not answered its watchdog for 180 seconds.
    BOOL hung = suspect && report.hungWhileLoading;
    if (suspect && (hung || same >= SuspectRepeats)) {
        NSString *package = nil;
        NSArray<NSString *> *tweaks = [self tweaksOfPackageOf:suspect
                                                         path:analysis.tweakPaths[suspect]
                                                      package:&package];
        NSString *repeated = hung ? [@"was " stringByAppendingString:analysis.reason]
                                  : [NSString stringWithFormat:@"crashed %lu times within %.0f minutes, each time %@",
                                                               (unsigned long)same, SuspectWindow / 60, analysis.reason];
        for (NSString *tweak in tweaks) {
            if (!turn_off(settings, process, tweak)) {
                continue;
            }
            changed = YES;
            NSString *reason = [tweak isEqualToString:suspect]
                                   ? (hung ? [@"the process " stringByAppendingString:repeated] : repeated)
                                   : [NSString stringWithFormat:@"in the same package as %@ (%@), and the process %@",
                                                                suspect, package, repeated];
            NSMutableDictionary *record = [NSMutableDictionary dictionaryWithDictionary:@{
                BurrowSafeModeEventDate : date,
                BurrowSafeModeEventProcess : process,
                BurrowSafeModeEventTweak : tweak,
                BurrowSafeModeEventReason : reason,
                BurrowSafeModeEventReport : name,
                BurrowSafeModeEventSuspect : suspect,
            }];
            if (package) {
                record[BurrowSafeModeEventPackage] = package;
            }
            [records addObject:record];
        }
        forget();
        *action = changed ? BurrowSafeModeTurnedOffTweak : BurrowSafeModeAlreadyHandled;
    } else if (recent >= RepeatedCrashes) {
        changed = turn_off(settings, process, AllTweaks);
        forget();
        *action = changed ? BurrowSafeModeTurnedOffAll : BurrowSafeModeAlreadyHandled;
        if (changed) {
            NSString *reason = suspect ? [NSString stringWithFormat:@"crashed %lu times within %.0f seconds, "
                                                                    @"and not at the same place every time",
                                                                    (unsigned long)recent, RepeatedCrashWindow]
                                       : [NSString stringWithFormat:@"crashed %lu times within %.0f seconds, "
                                                                    @"and no tweak was suspected",
                                                                    (unsigned long)recent, RepeatedCrashWindow];
            [records addObject:@{
                BurrowSafeModeEventDate : date,
                BurrowSafeModeEventProcess : process,
                BurrowSafeModeEventTweak : AllTweaks,
                BurrowSafeModeEventReason : reason,
                BurrowSafeModeEventReport : name,
            }];
        }
    } else {
        *action = suspect ? BurrowSafeModeSuspected : BurrowSafeModeNoCulprit;
    }

    if (changed && ![self write:settings to:_settingsPath error:error]) {
        *action = BurrowSafeModeIgnored;
        return NO;
    }
    if (report.incident) {
        [handled addObject:report.incident];
        keep_last(handled, KeptIncidents);
    }
    if (records.count) {
        NSMutableArray *events = state[@"Events"];
        [events addObjectsFromArray:records];
        keep_last(events, KeptEvents);
    }
    if (event) {
        // The suspect's event, when its package's tweaks were turned off.
        *event = records.firstObject;
        for (NSDictionary *record in records) {
            if ([record[BurrowSafeModeEventTweak] isEqual:suspect]) {
                *event = record;
            }
        }
    }
    return [self write:state to:_statePath error:error];
}

- (void)recordTweak:(NSString *)tweak inProcesses:(NSArray<NSString *> *)processes action:(NSString *)action {
    NSMutableDictionary *state = [self readState];
    for (NSString *name in processes) {
        [state[@"Events"] addObject:@{
            BurrowSafeModeEventDate : [NSDate date],
            BurrowSafeModeEventProcess : name,
            BurrowSafeModeEventTweak : tweak,
            BurrowSafeModeEventReason : [@"with burrowctl " stringByAppendingString:
                                                             [action isEqualToString:@"on"] ? @"enable" : @"disable"],
            BurrowSafeModeEventAction : action,
        }];
    }
    keep_last(state[@"Events"], KeptEvents);
    // The settings changed; the event is only a record.
    [self write:state to:_statePath error:NULL];
}

- (NSArray<NSString *> *)turnOnTweak:(NSString *)tweak inProcess:(NSString *)process error:(NSError **)error {
    int lock = [self lock:error];
    if (lock < 0) {
        return nil;
    }
    NSMutableArray<NSString *> *changed = nil;
    NSMutableDictionary *settings = [self readSettings:error];
    NSMutableArray *everywhere = typed(settings[@"DisabledTweaks"], [NSMutableArray class]);
    BOOL only_everywhere = [process isEqualToString:AllTweaks];
    if (settings && process && !only_everywhere && [everywhere containsObject:tweak]) {
        if (error) {
            *error = safe_mode_error(@"it is turned off everywhere; turn it back on everywhere first");
        }
        settings = nil;
    }
    if (settings) {
        changed = [NSMutableArray array];
        NSMutableDictionary *processes = typed(settings[@"DisabledInProcesses"], [NSMutableDictionary class]);
        for (NSString *name in [processes.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            NSMutableArray *list = processes[name];
            if ((process && ![name isEqualToString:process]) || ![list containsObject:tweak]) {
                continue;
            }
            [list removeObject:tweak];
            if (!list.count) {
                [processes removeObjectForKey:name];
            }
            [changed addObject:name];
        }
        if ((!process || only_everywhere) && [everywhere containsObject:tweak]) {
            [everywhere removeObject:tweak];
            [changed addObject:AllTweaks];
        }
        if (changed.count) {
            if ([self write:settings to:_settingsPath error:error]) {
                [self recordTweak:tweak inProcesses:changed action:@"on"];
            } else {
                changed = nil;
            }
        }
    }
    close(lock);
    return changed;
}

- (BOOL)turnOffTweak:(NSString *)tweak inProcess:(NSString *)process changed:(BOOL *)changed error:(NSError **)error {
    if (changed) {
        *changed = NO;
    }
    if ([process isEqualToString:AllTweaks]) {
        process = nil;
    }
    if (!tweak.length || (process && !process.length)) {
        if (error) {
            *error = safe_mode_error(@"a tweak and a process name are needed");
        }
        return NO;
    }
    int lock = [self lock:error];
    if (lock < 0) {
        return NO;
    }
    BOOL written = NO;
    NSMutableDictionary *settings = [self readSettings:error];
    if (settings) {
        NSMutableArray *everywhere = typed(settings[@"DisabledTweaks"], [NSMutableArray class]);
        BOOL added = ![everywhere containsObject:tweak] && ![everywhere containsObject:AllTweaks];
        if (added && process) {
            added = turn_off(settings, process, tweak);
        } else if (added) {
            if (!everywhere) {
                everywhere = [NSMutableArray array];
                settings[@"DisabledTweaks"] = everywhere;
            }
            [everywhere addObject:tweak];
        }
        written = !added || [self write:settings to:_settingsPath error:error];
        if (added && written) {
            [self recordTweak:tweak inProcesses:@[ process ?: AllTweaks ] action:@"off"];
            if (changed) {
                *changed = YES;
            }
        }
    }
    close(lock);
    return written;
}

+ (NSString *)describeEvent:(NSDictionary *)event {
    NSString *tweak = event[BurrowSafeModeEventTweak];
    NSString *what = [tweak isEqual:AllTweaks] ? @"every tweak" : tweak;
    NSString *process = event[BurrowSafeModeEventProcess];
    NSString *where = [process isEqual:AllTweaks] ? @"everywhere" : [@"in " stringByAppendingString:process ?: @"?"];
    NSString *action = event[BurrowSafeModeEventAction];
    if ([action isEqual:@"on"]) {
        return [NSString stringWithFormat:@"turned %@ back on %@ %@", what, where, event[BurrowSafeModeEventReason]];
    }
    if ([action isEqual:@"off"]) {
        return [NSString stringWithFormat:@"turned %@ off %@ %@", what, where, event[BurrowSafeModeEventReason]];
    }
    return [NSString stringWithFormat:@"turned off %@ in %@: %@", what, process, event[BurrowSafeModeEventReason]];
}

+ (BOOL)settingsAreValid:(id)settings {
    return settings_are_valid(settings);
}

@end
