// SPDX-License-Identifier: Apache-2.0
//
// burrow-scenarios: runs every scenario in docs/scenarios.md, again and
// again until the program stops crashing, and reports what Safe Mode
// suspected and turned off each time, against the scenario's known cause.
//
//   burrow-scenarios <programs> [<details.json>]
//       On a jailbroken device, as root, with burrowd and Burrow's loader:
//       the system writes the crash reports and burrowd handles them.
//   burrow-scenarios --test <programs> <loader> <tweaks> <scratch>
//       On macOS, for the tests: the test loader loads the tweaks into the
//       programs, and Safe Mode runs in this process. Fails when a scenario
//       does not end the way its row below expects.
//
// <programs> holds the scenario programs, scenario-<scenario>.

#import <Foundation/Foundation.h>

#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <math.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

#import "crash_analysis.h"
#import "crash_log.h"
#import "crash_report.h"
#import "packages.h"
#import "safe_mode.h"
#import "service.h"
#import "tweak_filters.h"

extern char **environ;

typedef struct {
    const char *name;
    const char *what;
    // The tweaks that cause the crash, separated by spaces; empty when the
    // program does. For a package, all its tweaks; for two tweaks that
    // crash only together, both.
    const char *cause;
    // What Burrow does today, which the tests on macOS check: the suspect
    // at the first crash (empty for none), what is off at the end ("*" for
    // every tweak), and whether the program stops crashing.
    const char *suspect;
    const char *off;
    BOOL stops;
} Scenario;

static const Scenario scenarios[] = {
    { "own-crash", "A tweak's hook crashes in its own code", "ScenarioOwnCrash", "ScenarioOwnCrash", "ScenarioOwnCrash",
      YES },
    { "exception", "A tweak's hook gives Foundation nil, and Foundation throws", "ScenarioThrows", "ScenarioThrows",
      "ScenarioThrows", YES },
    { "load-crash", "A tweak crashes while it is being loaded", "ScenarioLoadCrash", "ScenarioLoadCrash",
      "ScenarioLoadCrash", YES },
    { "suite", "One part of a package of two crashes", "ScenarioSuite ScenarioSuiteHelper", "ScenarioSuiteHelper",
      "ScenarioSuite ScenarioSuiteHelper", YES },
    { "library", "A tweak's own library, outside the tweak folder, crashes", "ScenarioKit", "ScenarioKit", "ScenarioKit",
      YES },
    { "shared-hook", "Two tweaks hook one method, and the inner hook crashes", "ScenarioHookFirst", "ScenarioHookFirst",
      "ScenarioHookFirst", YES },
    { "combination", "Two tweaks crash only together", "ScenarioTagger ScenarioTagReader", "ScenarioTagReader",
      "ScenarioTagReader", YES },
    { "late-crash", "A tweak leaves a bad value, and the program crashes later in its own code", "ScenarioLateCrash", "",
      "*", YES },
    { "flaky", "A tweak crashes at two different places", "ScenarioFlaky", "ScenarioFlaky", "*", YES },
    { "other-tweak", "A tweak passes nil to a method, and another tweak's hook of it crashes", "ScenarioCaller",
      "ScenarioFormatter", "ScenarioCaller ScenarioFormatter", YES },
    { "shared-hook-argument", "The outer of two hooks passes a broken object, and the inner hook crashes",
      "ScenarioHookSecond", "ScenarioHookFirst", "ScenarioHookFirst ScenarioHookSecond", YES },
    { "host-bug", "The program crashes in its own code, below a tweak's hook", "", "", "*", NO },
    { "host-broken-object", "The program passes a broken object, and a tweak's hook touches it first", "",
      "ScenarioBystander", "ScenarioBystander *", NO },
};

// Every scenario tweak, loaded in every scenario program.
static NSArray<NSString *> *all_tweaks(void) {
    return @[
        @"ScenarioBystander", @"ScenarioIdle", @"ScenarioOwnCrash", @"ScenarioThrows", @"ScenarioLoadCrash",
        @"ScenarioSuite", @"ScenarioSuiteHelper", @"ScenarioKit", @"ScenarioHookFirst", @"ScenarioHookSecond",
        @"ScenarioLateCrash", @"ScenarioCaller", @"ScenarioFormatter", @"ScenarioTagger", @"ScenarioTagReader",
        @"ScenarioFlaky"
    ];
}

static const NSUInteger MaxRuns = 10;

static NSArray<NSString *> *words(const char *text) {
    NSArray *parts = [@(text) componentsSeparatedByString:@" "];
    return [parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
}

static NSString *program_name(const Scenario *scenario) {
    return [@"scenario-" stringByAppendingString:@(scenario->name)];
}

#pragma mark Running a program

// Runs a scenario program and returns whether a signal ended it.
static BOOL run_program(NSString *path, NSArray<NSString *> *arguments, NSDictionary<NSString *, NSString *> *variables,
                        BOOL *ran) {
    *ran = NO;
    NSMutableArray<NSString *> *environment = [NSMutableArray array];
    for (char **entry = environ; *entry; entry++) {
        NSString *text = @(*entry);
        NSString *name = [text componentsSeparatedByString:@"="].firstObject;
        if (!variables[name]) {
            [environment addObject:text];
        }
    }
    for (NSString *name in variables) {
        [environment addObject:[NSString stringWithFormat:@"%@=%@", name, variables[name]]];
    }
    NSMutableArray<NSString *> *all = [NSMutableArray arrayWithObject:path];
    [all addObjectsFromArray:arguments];
    char **argv = calloc(all.count + 1, sizeof *argv);
    char **envp = calloc(environment.count + 1, sizeof *envp);
    for (NSUInteger i = 0; i < all.count; i++) {
        argv[i] = (char *)all[i].fileSystemRepresentation;
    }
    for (NSUInteger i = 0; i < environment.count; i++) {
        envp[i] = (char *)environment[i].UTF8String;
    }
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    pid_t pid;
    int spawned = posix_spawn(&pid, argv[0], &actions, NULL, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    free(argv);
    free(envp);
    if (spawned != 0) {
        fprintf(stderr, "burrow-scenarios: cannot run %s: %s\n", path.fileSystemRepresentation, strerror(spawned));
        return NO;
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
    }
    *ran = YES;
    return WIFSIGNALED(status);
}

#pragma mark Where Safe Mode runs

// What one run of a program came to.
@interface ScenarioRun : NSObject
@property (nonatomic) BOOL crashed;
@property (nonatomic) BOOL logged;
@property (nonatomic, copy) NSString *suspect;
@property (nonatomic, copy) NSString *reason;
@property (nonatomic, copy) NSString *safeMode;
@property (nonatomic, copy) NSArray<NSString *> *off;
@end

@implementation ScenarioRun
@end

static NSDictionary *read_plist(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    id plist = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL] : nil;
    return [plist isKindOfClass:[NSDictionary class]] ? plist : @{};
}

// What Safe Mode did with one crash, from the events it recorded for it.
static NSString *describe_action(BurrowSafeMode *safe_mode, NSString *process, NSDate *since, NSString *suspect) {
    NSMutableArray<NSString *> *turned_off = [NSMutableArray array];
    for (NSDictionary *event in safe_mode.events) {
        NSDate *date = event[BurrowSafeModeEventDate];
        if (event[BurrowSafeModeEventAction] || ![event[BurrowSafeModeEventProcess] isEqual:process] ||
            ![date isKindOfClass:[NSDate class]] || [date compare:since] == NSOrderedAscending) {
            continue;
        }
        [turned_off addObject:event[BurrowSafeModeEventTweak]];
    }
    if ([turned_off containsObject:@"*"]) {
        return @"turned off every tweak";
    }
    if (turned_off.count) {
        return [@"turned off " stringByAppendingString:[turned_off componentsJoinedByString:@", "]];
    }
    return suspect ? @"suspected only" : @"no suspect";
}

@interface ScenarioSystem : NSObject
@property (nonatomic, strong) BurrowSafeMode *safeMode;
@property (nonatomic, copy) NSString *settingsPath;
- (ScenarioRun *)runProgram:(NSString *)program number:(NSUInteger)number;
@end

@implementation ScenarioSystem

// The tweaks off in a process, "*" for all of them.
- (NSArray<NSString *> *)offIn:(NSString *)process {
    NSArray *list = read_plist(self.settingsPath)[@"DisabledInProcesses"][process];
    return [list isKindOfClass:[NSArray class]] ? [list sortedArrayUsingSelector:@selector(compare:)] : @[];
}

- (BOOL)turnBackOnIn:(NSString *)process {
    for (NSString *tweak in [self offIn:process]) {
        NSError *error = nil;
        if (![self.safeMode turnOnTweak:tweak inProcess:process error:&error]) {
            fprintf(stderr, "burrow-scenarios: cannot turn %s back on in %s: %s\n", tweak.UTF8String, process.UTF8String,
                    error.localizedDescription.UTF8String);
            return NO;
        }
    }
    return YES;
}

- (ScenarioRun *)runProgram:(NSString *)program number:(NSUInteger)number {
    (void)program;
    (void)number;
    [self doesNotRecognizeSelector:_cmd];
    return nil;
}

@end

// On a device: the system writes the crash report, and burrowd logs it and
// hands it to Safe Mode.
@interface DeviceSystem : ScenarioSystem
@property (nonatomic, copy) NSString *programs;
@property (nonatomic, strong) BurrowServicePaths *paths;
@property (nonatomic, strong) BurrowCrashLog *log;
@property (nonatomic, strong) NSMutableSet<NSString *> *seen;
@end

@implementation DeviceSystem

- (instancetype)initWithPrograms:(NSString *)programs {
    self = [super init];
    if (self) {
        _programs = [programs copy];
        _paths = [BurrowServicePaths systemPaths];
        BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc] initWithTweakDirectories:@[] jailbreakRoots:@[]];
        _log = [[BurrowCrashLog alloc] initWithDirectory:_paths.crashLogDirectory analyzer:analyzer packages:nil];
        self.safeMode = [[BurrowSafeMode alloc] initWithTweakDirectories:_paths.tweakDirectories
                                                          jailbreakRoots:_paths.jailbreakRoots
                                                            settingsPath:_paths.settingsPath
                                                               statePath:_paths.safeModeStatePath];
        self.settingsPath = _paths.settingsPath;
        _seen = [NSMutableSet set];
        for (NSDictionary *entry in _log.entries) {
            if (entry[BurrowCrashLogIncident]) {
                [_seen addObject:entry[BurrowCrashLogIncident]];
            }
        }
    }
    return self;
}

// burrowd logs the scenario programs' crashes like any other, and the log
// keeps 50 entries. So the benchmark copies the log first and puts it back
// when it ends: without its own crashes, and with the entries they pushed
// out. The system's reports of the scenario programs go too, or burrowd
// would log them again when it starts.
- (NSString *)crashLogCopy {
    return [self.paths.crashLogDirectory stringByAppendingString:@"-before-scenarios"];
}

- (BOOL)copyCrashLog {
    if ([[NSFileManager defaultManager] fileExistsAtPath:self.crashLogCopy] && ![self restoreCrashLog]) {
        return NO;
    }
    NSError *error = nil;
    if (![self.log copyToDirectory:self.crashLogCopy error:&error]) {
        fprintf(stderr, "burrow-scenarios: cannot copy the crash log: %s\n", error.localizedDescription.UTF8String);
        return NO;
    }
    return YES;
}

- (BOOL)restoreCrashLog {
    NSFileManager *files = [NSFileManager defaultManager];
    if (![files fileExistsAtPath:self.crashLogCopy]) {
        return YES;
    }
    for (NSString *directory in self.paths.reportDirectories) {
        for (NSString *name in [files contentsOfDirectoryAtPath:directory error:NULL]) {
            if ([name hasPrefix:@"scenario-"] && [name hasSuffix:@".ips"]) {
                [files removeItemAtPath:[directory stringByAppendingPathComponent:name] error:NULL];
            }
        }
    }
    NSUInteger dropped = 0;
    NSError *error = nil;
    if (![self.log restoreCopyInDirectory:self.crashLogCopy
                                 dropping:^BOOL(NSDictionary *entry) {
                                     id process = entry[BurrowCrashLogProcess];
                                     return [process isKindOfClass:[NSString class]] && [process hasPrefix:@"scenario-"];
                                 }
                                  dropped:&dropped
                                    error:&error]) {
        fprintf(stderr, "burrow-scenarios: cannot put the crash log back from %s: %s\n", self.crashLogCopy.UTF8String,
                error.localizedDescription.UTF8String);
        return NO;
    }
    [files removeItemAtPath:self.crashLogCopy error:NULL];
    printf("The crash log is back as it was before the scenarios, without their %lu crashes.\n",
           (unsigned long)dropped);
    return YES;
}

// Seconds to wait before a run, while Safe Mode still counts an earlier
// run's crashes of a scenario program: it counts crashes for 10 minutes.
- (NSTimeInterval)waitBeforeRunning {
    NSTimeInterval wait = 0;
    for (NSDictionary *crash in read_plist(self.paths.safeModeStatePath)[@"Crashes"]) {
        NSDate *date = [crash isKindOfClass:[NSDictionary class]] ? crash[@"Date"] : nil;
        if ([date isKindOfClass:[NSDate class]] && [crash[@"Process"] hasPrefix:@"scenario-"]) {
            wait = MAX(wait, 600 + date.timeIntervalSinceNow);
        }
    }
    return wait;
}

// The system's reports of a program, by file name.
- (NSSet<NSString *> *)reportsOf:(NSString *)program {
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    NSString *prefix = [program stringByAppendingString:@"-"];
    for (NSString *directory in self.paths.reportDirectories) {
        for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:NULL]) {
            if ([name hasPrefix:prefix] && [name hasSuffix:@".ips"]) {
                [names addObject:[directory stringByAppendingPathComponent:name]];
            }
        }
    }
    return names;
}

// With every tweak off, burrowd leaves a crash alone. But the system writes
// its report a moment after the program ends, and once the tweaks are back
// on for the next scenario, burrowd would read it as a crash with every
// tweak loaded, after the crash log was put back. So the runner waits for
// that report, up to 30 seconds, and removes it first.
- (void)removeReportOf:(NSString *)program besides:(NSSet<NSString *> *)earlier {
    for (int attempt = 0; attempt < 60; attempt++) {
        for (NSString *path in [self reportsOf:program]) {
            if (![earlier containsObject:path]) {
                [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
                return;
            }
        }
        usleep(500000);
    }
}

- (ScenarioRun *)runProgram:(NSString *)program number:(NSUInteger)number {
    ScenarioRun *run = [[ScenarioRun alloc] init];
    BOOL all_off_before = [[self offIn:program] containsObject:@"*"];
    NSSet<NSString *> *earlier = [self reportsOf:program];
    NSDate *start = [NSDate date];
    BOOL ran = NO;
    run.crashed = run_program([self.programs stringByAppendingPathComponent:program], @[],
                              @{ @"BURROW_SCENARIO_LAUNCH" : [NSString stringWithFormat:@"%lu", (unsigned long)number] },
                              &ran);
    if (!ran) {
        return nil;
    }
    // With every tweak off, burrowd neither logs the crash nor hands it to
    // Safe Mode.
    if (!run.crashed || all_off_before) {
        if (run.crashed) {
            [self removeReportOf:program besides:earlier];
        }
        run.off = [self offIn:program];
        run.safeMode = run.crashed ? @"every tweak was off" : @"";
        return run;
    }
    NSDictionary *found = nil;
    for (int attempt = 0; attempt < 90 && !found; attempt++) {
        sleep(1);
        for (NSDictionary *entry in self.log.entries) {
            NSString *incident = entry[BurrowCrashLogIncident];
            NSDate *date = entry[BurrowCrashLogDate];
            if ([entry[BurrowCrashLogProcess] isEqual:program] && incident && ![self.seen containsObject:incident] &&
                [date isKindOfClass:[NSDate class]] && [date timeIntervalSinceDate:start] > -5) {
                [self.seen addObject:incident];
                found = entry;
                break;
            }
        }
    }
    if (!found) {
        run.safeMode = @"burrowd did not log the crash within 90 seconds";
        run.off = [self offIn:program];
        return run;
    }
    run.logged = YES;
    run.suspect = found[BurrowCrashLogTweak];
    run.reason = found[BurrowCrashLogReason];
    // burrowd logs a crash, then hands it to Safe Mode, which notes it as
    // handled.
    for (int attempt = 0; attempt < 30; attempt++) {
        NSArray *handled = read_plist(self.paths.safeModeStatePath)[@"Handled"];
        if ([handled isKindOfClass:[NSArray class]] && [handled containsObject:found[BurrowCrashLogIncident]]) {
            break;
        }
        usleep(500000);
    }
    run.safeMode = describe_action(self.safeMode, program, [found[BurrowCrashLogDate] dateByAddingTimeInterval:-1],
                                   run.suspect);
    run.off = [self offIn:program];
    return run;
}

@end

// On macOS, for the tests: the test loader loads the tweaks, and Safe Mode
// runs here, as burrowd would run it.
@interface TestSystem : ScenarioSystem
@property (nonatomic, copy) NSString *programs;
@property (nonatomic, copy) NSString *loader;
@property (nonatomic, copy) NSString *tweaks;
@property (nonatomic, copy) NSString *statePath;
@property (nonatomic, strong) BurrowPackageIndex *packages;
@property (nonatomic, strong) BurrowCrashAnalyzer *analyzer;
@property (nonatomic, strong) NSMutableSet<NSString *> *seen;
@end

@implementation TestSystem

// A dpkg database for the scenario packages, from packages.txt next to the
// programs: one package per line, its identifier, then its tweaks and
// lib:<library> for a library it installs beside the tweak directory.
static BOOL write_dpkg_database(NSString *list, NSString *tweaks, NSString *dpkg) {
    NSString *text = [NSString stringWithContentsOfFile:list encoding:NSUTF8StringEncoding error:NULL];
    if (!text) {
        return NO;
    }
    NSString *info = [dpkg stringByAppendingPathComponent:@"info"];
    [[NSFileManager defaultManager] createDirectoryAtPath:info withIntermediateDirectories:YES attributes:nil error:NULL];
    NSMutableString *status = [NSMutableString string];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *fields = words(line.UTF8String);
        if (!fields.count || [fields.firstObject hasPrefix:@"#"]) {
            continue;
        }
        NSString *package = fields.firstObject;
        [status appendFormat:@"Package: %@\nStatus: install ok installed\nArchitecture: iphoneos-arm64\nVersion: 1.0\n\n",
                             package];
        NSMutableString *files = [NSMutableString stringWithFormat:@"/.\n%@\n", tweaks];
        for (NSString *item in [fields subarrayWithRange:NSMakeRange(1, fields.count - 1)]) {
            if ([item hasPrefix:@"lib:"]) {
                [files appendFormat:@"%@\n", [tweaks.stringByDeletingLastPathComponent
                                                 stringByAppendingPathComponent:[item substringFromIndex:4]]];
            } else {
                [files appendFormat:@"%@/%@.dylib\n%@/%@.plist\n", tweaks, item, tweaks, item];
            }
        }
        [files writeToFile:[info stringByAppendingPathComponent:[package stringByAppendingString:@".list"]]
                atomically:YES
                  encoding:NSUTF8StringEncoding
                     error:NULL];
    }
    return [status writeToFile:[dpkg stringByAppendingPathComponent:@"status"]
                    atomically:YES
                      encoding:NSUTF8StringEncoding
                         error:NULL];
}

static NSString *real_path(NSString *path) {
    char resolved[PATH_MAX];
    return realpath(path.fileSystemRepresentation, resolved) ? @(resolved) : path;
}

- (instancetype)initWithPrograms:(NSString *)programs
                          loader:(NSString *)loader
                          tweaks:(NSString *)tweaks
                         scratch:(NSString *)scratch {
    self = [super init];
    if (self) {
        _programs = [programs copy];
        _loader = [loader copy];
        _tweaks = real_path(tweaks);
        _seen = [NSMutableSet set];
        NSFileManager *files = [NSFileManager defaultManager];
        [files removeItemAtPath:scratch error:NULL];
        [files createDirectoryAtPath:scratch withIntermediateDirectories:YES attributes:nil error:NULL];
        self.settingsPath = [scratch stringByAppendingPathComponent:@"loader.plist"];
        NSString *dpkg = [scratch stringByAppendingPathComponent:@"dpkg"];
        if (!write_dpkg_database([programs stringByAppendingPathComponent:@"packages.txt"], _tweaks, dpkg)) {
            fprintf(stderr, "burrow-scenarios: cannot read %s/packages.txt\n", programs.fileSystemRepresentation);
            return nil;
        }
        _statePath = [scratch stringByAppendingPathComponent:@"state.plist"];
        _packages = [[BurrowPackageIndex alloc] initWithDpkgDirectory:dpkg];
        [self readAgain];
    }
    return self;
}

// As burrowd does for each scan: the filters read the settings once, and
// Safe Mode changes them.
- (void)readAgain {
    self.analyzer = [[BurrowCrashAnalyzer alloc] initWithTweakDirectories:@[ self.tweaks ]
                                                           jailbreakRoots:@[ self.tweaks.stringByDeletingLastPathComponent ]];
    self.analyzer.filters = [[BurrowTweakFilters alloc] initWithTweakDirectory:self.tweaks settingsPath:self.settingsPath];
    self.safeMode = [[BurrowSafeMode alloc] initWithAnalyzer:self.analyzer
                                                settingsPath:self.settingsPath
                                                   statePath:self.statePath];
    self.safeMode.packages = self.packages;
}

static NSArray<NSString *> *report_directories(void) {
    NSString *home = NSHomeDirectory();
    return @[
        [home stringByAppendingPathComponent:@"Library/Logs/DiagnosticReports"],
        @"/Library/Logs/DiagnosticReports",
    ];
}

// Waits for the system to write the crash report of a run, and reads it.
- (BurrowCrashReport *)reportOf:(NSString *)process since:(NSDate *)since name:(NSString **)name {
    NSFileManager *files = [NSFileManager defaultManager];
    for (int attempt = 0; attempt < 180; attempt++) {
        for (NSString *directory in report_directories()) {
            for (NSString *file in [files contentsOfDirectoryAtPath:directory error:NULL]) {
                if (![file hasSuffix:@".ips"] || ![file hasPrefix:[process stringByAppendingString:@"-"]]) {
                    continue;
                }
                NSString *path = [directory stringByAppendingPathComponent:file];
                NSDate *modified = [files attributesOfItemAtPath:path error:NULL].fileModificationDate;
                if ([self.seen containsObject:path] ||
                    [modified compare:[since dateByAddingTimeInterval:-2]] == NSOrderedAscending) {
                    continue;
                }
                for (int read = 0; read < 20; read++) {
                    BurrowCrashReport *report = [BurrowCrashReport reportWithContentsOfFile:path error:NULL];
                    if (report.isCrash && report.crashedThreadFrames.count) {
                        [self.seen addObject:path];
                        *name = file;
                        return report;
                    }
                    usleep(500000);
                }
            }
        }
        usleep(500000);
    }
    return nil;
}

- (ScenarioRun *)runProgram:(NSString *)program number:(NSUInteger)number {
    ScenarioRun *run = [[ScenarioRun alloc] init];
    BOOL all_off_before = [[self offIn:program] containsObject:@"*"];
    NSDate *start = [NSDate date];
    BOOL ran = NO;
    run.crashed = run_program([self.programs stringByAppendingPathComponent:program], @[ self.loader ], @{
        @"BURROW_SCENARIO_LAUNCH" : [NSString stringWithFormat:@"%lu", (unsigned long)number],
        @"BURROW_TEST_TWEAK_DIRECTORY" : self.tweaks,
        @"BURROW_TEST_LOADER_SETTINGS" : self.settingsPath,
    },
                              &ran);
    if (!ran) {
        return nil;
    }
    if (!run.crashed || all_off_before) {
        run.off = [self offIn:program];
        run.safeMode = run.crashed ? @"every tweak was off" : @"";
        return run;
    }
    NSString *name = nil;
    BurrowCrashReport *report = [self reportOf:program since:start name:&name];
    if (!report) {
        run.safeMode = @"no crash report appeared within 90 seconds";
        run.off = [self offIn:program];
        return run;
    }
    run.logged = YES;
    [self readAgain];
    BurrowCrashAnalysis *analysis = [self.analyzer analyzeReport:report];
    run.suspect = analysis.culprit;
    run.reason = analysis.reason;
    BurrowSafeModeAction action;
    NSError *error = nil;
    if (![self.safeMode handleReport:report name:name action:&action event:NULL error:&error]) {
        run.safeMode = [@"Safe Mode failed: " stringByAppendingString:error.localizedDescription ?: @"?"];
    } else {
        run.safeMode = describe_action(self.safeMode, program, [report.date dateByAddingTimeInterval:-1] ?: start,
                                       run.suspect);
    }
    run.off = [self offIn:program];
    return run;
}

@end

#pragma mark Scoring

static NSString *short_name(NSString *tweak) {
    return [tweak hasPrefix:@"Scenario"] ? [tweak substringFromIndex:8] : tweak;
}

static NSString *short_list(NSArray<NSString *> *tweaks) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *tweak in tweaks) {
        [names addObject:[tweak isEqualToString:@"*"] ? @"every tweak" : short_name(tweak)];
    }
    return names.count ? [names componentsJoinedByString:@", "] : @"nothing";
}

static NSString *device_model(void) {
    char model[64] = "";
    size_t size = sizeof model;
    if (sysctlbyname("hw.machine", model, &size, NULL, 0) != 0) {
        return @"unknown";
    }
    return @(model);
}

static int run_all(ScenarioSystem *system, BOOL test, NSString *details) {
    NSMutableArray *results = [NSMutableArray array];
    NSUInteger right = 0, wrong = 0, none = 0, program_right = 0, program_wrong = 0, stopped = 0, innocent = 0,
               innocent_scenarios = 0, unexpected = 0, guilty_off = 0, alone = 0,
               count = sizeof scenarios / sizeof *scenarios;
    printf("Burrow scenario benchmark: %lu scenarios, %lu tweaks loaded in each\n", (unsigned long)count,
           (unsigned long)all_tweaks().count);
    for (NSUInteger index = 0; index < count; index++) {
        const Scenario *scenario = &scenarios[index];
        NSString *program = program_name(scenario);
        if (![system turnBackOnIn:program]) {
            return 1;
        }
        NSMutableArray<ScenarioRun *> *runs = [NSMutableArray array];
        for (NSUInteger number = 1; number <= MaxRuns; number++) {
            ScenarioRun *run = [system runProgram:program number:number];
            if (!run) {
                return 1;
            }
            [runs addObject:run];
            // It stopped crashing, or it crashes with every tweak off.
            if (!run.crashed || [run.safeMode isEqualToString:@"every tweak was off"]) {
                break;
            }
        }
        NSArray<NSString *> *cause = words(scenario->cause);
        NSString *suspect = nil;
        for (ScenarioRun *run in runs) {
            if (run.logged) {
                suspect = run.suspect;
                break;
            }
        }
        NSArray<NSString *> *off = runs.lastObject.off ?: @[];
        BOOL stops = !runs.lastObject.crashed;
        NSUInteger innocent_off = 0;
        if ([off containsObject:@"*"]) {
            innocent_off = all_tweaks().count - cause.count;
        } else {
            for (NSString *tweak in off) {
                innocent_off += ![cause containsObject:tweak];
            }
        }
        NSString *verdict;
        if (!cause.count) {
            verdict = suspect ? @"wrong" : @"right";
            if (suspect) {
                program_wrong++;
            } else {
                program_right++;
            }
        } else if (!suspect) {
            verdict = @"none";
            none++;
        } else if ([cause containsObject:suspect]) {
            verdict = @"right";
            right++;
        } else {
            verdict = @"wrong";
            wrong++;
        }
        BOOL cause_off = NO;
        for (NSString *tweak in cause) {
            cause_off = cause_off || [off containsObject:tweak] || [off containsObject:@"*"];
        }
        guilty_off += cause_off;
        alone += cause_off && innocent_off == 0;
        stopped += stops;
        innocent += innocent_off;
        innocent_scenarios += innocent_off > 0;
        NSUInteger crashes = 0;
        for (ScenarioRun *run in runs) {
            crashes += run.crashed;
        }
        NSSet *expected_off = [NSSet setWithArray:words(scenario->off)];
        BOOL as_expected = [(suspect ?: @"") isEqualToString:@(scenario->suspect)] &&
                           [[NSSet setWithArray:off] isEqualToSet:expected_off] && stops == scenario->stops;
        unexpected += !as_expected;

        printf("%2lu %s%s: suspect %s (%s)\n", (unsigned long)index + 1, scenario->name, as_expected ? "" : " [!]",
               suspect ? short_name(suspect).UTF8String : "none", verdict.UTF8String);
        printf("   off: %s; %lu crash%s, %s\n", short_list(off).UTF8String, (unsigned long)crashes,
               crashes == 1 ? "" : "es", stops ? "then it ran" : "still crashing");
        if (!as_expected && test) {
            printf("   expected suspect %s, off %s, %s\n", *scenario->suspect ? scenario->suspect : "none", scenario->off,
                   scenario->stops ? "then it runs" : "still crashing");
            for (ScenarioRun *run in runs) {
                printf("   run: %s, suspect %s, %s; %s\n", run.crashed ? "crashed" : "ran",
                       run.suspect.UTF8String ?: "none", run.safeMode.UTF8String ?: "",
                       run.reason.UTF8String ?: "");
            }
        }

        NSMutableArray *run_list = [NSMutableArray array];
        for (ScenarioRun *run in runs) {
            [run_list addObject:@{
                @"crashed" : @(run.crashed),
                @"logged" : @(run.logged),
                @"suspect" : run.suspect ?: [NSNull null],
                @"reason" : run.reason ?: [NSNull null],
                @"safeMode" : run.safeMode ?: @"",
                @"off" : run.off ?: @[],
            }];
        }
        [results addObject:@{
            @"scenario" : @(scenario->name),
            @"what" : @(scenario->what),
            @"cause" : cause.count ? cause : @"the program",
            @"suspect" : suspect ?: [NSNull null],
            @"verdict" : verdict,
            @"off" : off,
            @"innocentOff" : @(innocent_off),
            @"stopped" : @(stops),
            @"causeOff" : @(cause_off),
            @"runs" : run_list,
            @"asInTheTests" : @(as_expected),
        }];
        // Leave nothing off: the next scenario and the person's tweak
        // manager start clean. Safe Mode's events stay.
        if (![system turnBackOnIn:program]) {
            return 1;
        }
    }
    NSUInteger tweak_caused = right + wrong + none;
    printf("Suspect at the first crash, %lu crashes a tweak caused: %lu right, %lu wrong, %lu none\n",
           (unsigned long)tweak_caused, (unsigned long)right, (unsigned long)wrong, (unsigned long)none);
    printf("At the end, the tweak at fault was off in %lu of them, and the only one off in %lu\n",
           (unsigned long)guilty_off, (unsigned long)alone);
    printf("The program's own bugs: %lu with no suspect, %lu with a tweak suspected\n", (unsigned long)program_right,
           (unsigned long)program_wrong);
    printf("Stopped crashing: %lu of %lu\n", (unsigned long)stopped, (unsigned long)count);
    printf("Tweaks turned off that did not cause the crash: %lu, in %lu scenarios\n", (unsigned long)innocent,
           (unsigned long)innocent_scenarios);
    if (unexpected) {
        printf("[!] %lu scenarios ended unlike in the tests on macOS\n", (unsigned long)unexpected);
    }
    if (details) {
        NSOperatingSystemVersion version = [NSProcessInfo processInfo].operatingSystemVersion;
        NSDictionary *summary = @{
            @"device" : device_model(),
            @"system" : [NSString stringWithFormat:@"%ld.%ld.%ld", (long)version.majorVersion, (long)version.minorVersion,
                                                   (long)version.patchVersion],
            @"burrow" : [NSProcessInfo processInfo].environment[@"BURROW_VERSION"] ?: [NSNull null],
            @"date" : [[[NSISO8601DateFormatter alloc] init] stringFromDate:[NSDate date]],
            @"tweaksInEachScenario" : all_tweaks(),
            @"scenarios" : results,
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:summary
                                                       options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                         error:NULL];
        if ([json writeToFile:details atomically:YES]) {
            chmod(details.fileSystemRepresentation, 0644);
            printf("Details: %s\n", details.fileSystemRepresentation);
        } else {
            fprintf(stderr, "burrow-scenarios: cannot write %s\n", details.fileSystemRepresentation);
        }
    }
    return test && unexpected ? 1 : 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 6 && strcmp(argv[1], "--test") == 0) {
            TestSystem *system = [[TestSystem alloc] initWithPrograms:@(argv[2])
                                                               loader:@(argv[3])
                                                               tweaks:@(argv[4])
                                                              scratch:@(argv[5])];
            if (!system) {
                return 1;
            }
            int status = run_all(system, YES, [@(argv[5]) stringByAppendingPathComponent:@"details.json"]);
            printf("[scenarios] %s\n", status == 0 ? "all scenarios ended as expected" : "FAILED");
            return status;
        }
        if (argc != 2 && argc != 3) {
            fprintf(stderr, "usage: burrow-scenarios <programs> [<details.json>]\n"
                            "       burrow-scenarios --restore-crash-log\n"
                            "       burrow-scenarios --test <programs> <loader> <tweaks> <scratch>\n");
            return 2;
        }
        if (getuid() != 0) {
            fprintf(stderr, "burrow-scenarios: it turns tweaks back on between scenarios, so it needs root\n");
            return 1;
        }
        // After a run that was stopped before its end.
        if (argc == 2 && strcmp(argv[1], "--restore-crash-log") == 0) {
            return [[[DeviceSystem alloc] initWithPrograms:@""] restoreCrashLog] ? 0 : 1;
        }
        DeviceSystem *system = [[DeviceSystem alloc] initWithPrograms:@(argv[1])];
        NSTimeInterval wait = [system waitBeforeRunning];
        if (wait > 0) {
            printf("Safe Mode still counts the crashes of an earlier run for %.0f more minutes.\n"
                   "Run this again after that.\n",
                   ceil(wait / 60));
            return 1;
        }
        if (![system copyCrashLog]) {
            return 1;
        }
        int status = run_all(system, NO, argc == 3 ? @(argv[2]) : nil);
        return [system restoreCrashLog] ? status : 1;
    }
}
