// SPDX-License-Identifier: Apache-2.0
//
// Safe Mode tests:
//
//   safemode-tests <dir>
//
// <dir> is the test set from scripts/build-loader-tests.sh. The first part
// handles hand-written crash reports from safemode-fixtures/. The second
// part crashes crash-target for real, with test tweaks that crash when
// they load, and handles the crash reports the system writes.

#import <Foundation/Foundation.h>

#import "crash_json.h"
#import "crash_log.h"
#import "crash_report.h"
#import "packages.h"
#import "inspect.h"
#import "safe_mode.h"
#import "service.h"
#import "state.h"
#import "tweak_filters.h"

#include "jbroot.h"
#include "objc_signing.h"

#include <errno.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <limits.h>
#include <math.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static unsigned checks;
static unsigned failures;

#define CHECK(condition)                                                                 \
    do {                                                                                 \
        checks++;                                                                        \
        if (!(condition)) {                                                              \
            failures++;                                                                  \
            fprintf(stderr, "[safemode] line %d: %s\n", __LINE__, #condition);         \
        }                                                                                \
    } while (0)

static NSString *const RealRoot = @"/private/preboot/0A1B2C/dopamine-XYZ/procursus";

static BurrowCrashReport *fixture(NSString *dir, NSString *name) {
    NSError *error = nil;
    BurrowCrashReport *report =
        [BurrowCrashReport reportWithContentsOfFile:[dir stringByAppendingPathComponent:name] error:&error];
    if (!report) {
        fprintf(stderr, "[safemode] %s: %s\n", name.UTF8String, error.localizedDescription.UTF8String);
    }
    return report;
}

static BurrowSafeModeAction handle(BurrowSafeMode *safe_mode, NSString *dir, NSString *name, NSDictionary **event) {
    BurrowSafeModeAction action = BurrowSafeModeIgnored;
    BurrowCrashReport *report = fixture(dir, name);
    NSError *error = nil;
    if (!report || ![safe_mode handleReport:report name:name action:&action event:event error:&error]) {
        fprintf(stderr, "[safemode] %s was not handled: %s\n", name.UTF8String,
                error.localizedDescription.UTF8String ?: "no report");
        return (BurrowSafeModeAction)-1;
    }
    return action;
}

static NSDictionary *read_plist(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    return data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL] : nil;
}

static void write_plist(id plist, NSString *path) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:NULL];
    [data writeToFile:path atomically:YES];
}

// A copy of a fixture as another crash of the same kind: a new incident, a
// given time after the original, and any other text replaced.
static NSString *repeat_fixture(NSString *fixtures, NSString *name, NSString *directory, NSTimeInterval later,
                                NSDictionary<NSString *, NSString *> *replacements) {
    static unsigned copies;
    copies++;
    NSMutableString *text = [[NSString stringWithContentsOfFile:[fixtures stringByAppendingPathComponent:name]
                                                       encoding:NSUTF8StringEncoding
                                                          error:NULL] mutableCopy];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:-5 * 3600];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSSS Z";
    NSString *stamp = [formatter stringFromDate:[fixture(fixtures, name).date dateByAddingTimeInterval:later]];
    NSDictionary<NSString *, NSString *> *fields = @{
        @"\"timestamp\":\"[^\"]*\"" : [NSString stringWithFormat:@"\"timestamp\":\"%@\"", stamp],
        @"\"captureTime\" *: *\"[^\"]*\"" : [NSString stringWithFormat:@"\"captureTime\": \"%@\"", stamp],
        @"\"incident_id\":\"[^\"]*\"" :
            [NSString stringWithFormat:@"\"incident_id\":\"22222222-2222-3333-4444-%012u\"", copies],
    };
    for (NSString *pattern in fields) {
        NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
        [expression replaceMatchesInString:text
                                   options:0
                                     range:NSMakeRange(0, text.length)
                              withTemplate:[NSRegularExpression escapedTemplateForString:fields[pattern]]];
    }
    for (NSString *original in replacements) {
        CHECK([text rangeOfString:original].location != NSNotFound);
        [text replaceOccurrencesOfString:original
                              withString:replacements[original]
                                 options:0
                                   range:NSMakeRange(0, text.length)];
    }
    NSString *copy = [NSString stringWithFormat:@"%@-%u.ips", name.stringByDeletingPathExtension, copies];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    CHECK([text writeToFile:[directory stringByAppendingPathComponent:copy] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    return copy;
}

static void test_fixtures(NSString *fixtures, NSString *scratch) {
    NSString *settings = [scratch stringByAppendingPathComponent:@"loader.plist"];
    NSString *state = [scratch stringByAppendingPathComponent:@"safe-mode.plist"];
    write_plist(@{ @"DisabledTweaks" : @[ @"Old" ], @"DisabledInProcesses" : @{ @"com.apple.springboard" : @[ @"Baz" ] } },
                settings);
    BurrowSafeMode *safe_mode = [[BurrowSafeMode alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject/"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]
                    settingsPath:settings
                       statePath:state];

    // Reading a report.
    BurrowCrashReport *segv = fixture(fixtures, @"segv.ips");
    CHECK(segv.isCrash);
    CHECK([segv.processName isEqualToString:@"SpringBoard"]);
    CHECK([segv.bundleIdentifier isEqualToString:@"com.apple.springboard"]);
    CHECK([segv.signalName isEqualToString:@"SIGSEGV"]);
    CHECK(segv.crashedThreadFrames.count == 3);
    CHECK(segv.images.count == 13);
    CHECK([segv.mainImageUUID isEqual:segv.images.firstObject.uuid]);
    CHECK(segv.date && fabs(segv.date.timeIntervalSince1970 - 1794964211.0) < 1.0);
    NSString *malformed = [fixtures stringByAppendingPathComponent:@"malformed.ips"];
    CHECK([BurrowCrashReport reportWithContentsOfFile:malformed error:NULL] == nil);
    CHECK(segv.burrowLoadingTweak == nil);
    CHECK(!segv.isWatchdogKill && segv.terminationCode == nil);
    CHECK(!segv.isPointerAuthenticationFailure);

    // A pointer authentication failure: EXC_BAD_ACCESS with code 0x105,
    // which the report calls UNKNOWN_0x105.
    BurrowCrashReport *pac = fixture(fixtures, @"pac-fail.ips");
    CHECK(pac.isPointerAuthenticationFailure && [pac.signalName isEqualToString:@"SIGBUS"]);
    BurrowCrashAnalysis *pac_analysis = [[[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]] analyzeReport:pac];
    CHECK([pac_analysis.culprit isEqualToString:@"Foo"]);
    CHECK([pac_analysis.reason hasPrefix:@"EXC_BAD_ACCESS (SIGBUS, pointer authentication failure) in Foo.dylib"]);

    // A watchdog kill: no thread marked, the main thread stuck under a tweak.
    BurrowCrashReport *watchdog = fixture(fixtures, @"watchdog.ips");
    CHECK(watchdog.isCrash && watchdog.isWatchdogKill);
    CHECK([watchdog.terminationNamespace isEqualToString:@"FRONTBOARD"]);
    CHECK([watchdog.terminationReason hasPrefix:@"scene-create watchdog transgression"]);
    CHECK(watchdog.crashedThreadFrames.count == 6);
    BurrowCrashAnalysis *hang = [[[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]] analyzeReport:watchdog];
    CHECK([hang.culprit isEqualToString:@"Hangs"]);

    // A policy kill: FrontBoard ended the process for drawing while the
    // phone was locked. Not the watchdog and not a fault, so the reason
    // gives the system's words and no place.
    BurrowCrashReport *killed = fixture(fixtures, @"system-kill.ips");
    CHECK(killed.isCrash && killed.isKilledBySystem && !killed.isWatchdogKill);
    CHECK([killed.terminationExplanation isEqualToString:@"Process detected doing insecure drawing while in secure mode"]);
    CHECK(!watchdog.isKilledBySystem && !segv.isKilledBySystem);
    BurrowCrashAnalysis *killed_analysis = [[[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]] analyzeReport:killed];
    CHECK(killed_analysis.culprit == nil && [killed_analysis.tweaks containsObject:@"Foo"]);
    CHECK([killed_analysis.reason
        isEqualToString:@"killed by FrontBoard (0x2bad45ec: Process detected doing insecure drawing while in secure mode)"]);
    CHECK([hang.reason hasPrefix:@"killed by the watchdog for not responding in Hangs.dylib"]);

    // RootHide keeps its jailbreak root among the apps, in
    // /var/containers/Bundle/Application/.jbroot-*. A crash in one of its
    // libraries, called by a tweak, points to the tweak, as on rootless.
    NSString *jbroot = @"/private/var/containers/Bundle/Application/.jbroot-0123456789ABCDEF";
    BurrowCrashAnalysis *roothide = [[[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ [jbroot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ [jbroot substringFromIndex:@"/private".length], jbroot ]]
        analyzeReport:fixture(fixtures, @"roothide-library.ips")];
    CHECK([roothide.culprit isEqualToString:@"Foo"]);
    CHECK([roothide.reason isEqualToString:@"EXC_BAD_ACCESS (SIGSEGV) in Foo.dylib (-[FooView tintFromSettings] + 40)"]);

    // A crash in the Objective-C runtime while Burrow's loader opened a
    // tweak: the loader names the thread after it.
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject" ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]];
    BurrowCrashReport *load_crash = fixture(fixtures, @"load-crash.ips");
    CHECK([load_crash.crashedThreadName isEqualToString:@"Burrow: loading Gamma"]);
    CHECK([load_crash.burrowLoadingTweak isEqualToString:@"Gamma"]);
    BurrowCrashAnalysis *loading = [analyzer analyzeReport:load_crash];
    CHECK([loading.tweaks isEqualToArray:@[ @"Gamma" ]]);
    CHECK([loading.culprit isEqualToString:@"Gamma"]);
    CHECK([loading.tweakPaths[@"Gamma"] isEqualToString:@"/var/jb/usr/lib/TweakInject/Gamma.dylib"]);
    CHECK([loading.reason isEqualToString:@"EXC_BAD_ACCESS (SIGBUS, pointer authentication failure) while Gamma was being loaded in dyld "
                                          @"(dyld4::APIs::dlopen_from(char const*, int, void*) + 8)"]);

    // An exception thrown by a tweak's initializer, as dyld on macOS 27
    // reports it: dyld catches it and calls abort_report_np, so no frame of
    // the tweak and no exception backtrace is left. The thread's name still
    // says which tweak the loader was opening.
    BurrowCrashReport *initializer = fixture(fixtures, @"load-initializer.ips");
    CHECK([initializer.burrowLoadingTweak isEqualToString:@"Delta"]);
    CHECK(initializer.lastExceptionFrames.count == 0 && initializer.uncaughtExceptionName == nil);
    BurrowCrashAnalysis *threw = [[[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]] analyzeReport:initializer];
    CHECK([threw.tweaks isEqualToArray:@[ @"Delta" ]]);
    CHECK([threw.culprit isEqualToString:@"Delta"]);
    CHECK(threw.culpritFrame == nil);
    CHECK([threw.reason hasPrefix:@"EXC_CRASH (SIGABRT) while Delta was being loaded in libdyld.dylib "
                                  @"(dyld4::LibSystemHelpers::callInitializer("]);

    // Foo's package installs a second tweak, FooHelper, and a library
    // outside the tweak directory.
    NSString *dpkg = [scratch stringByAppendingPathComponent:@"fixtures-dpkg"];
    [[NSFileManager defaultManager] createDirectoryAtPath:[dpkg stringByAppendingPathComponent:@"info"]
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    [@"/var/jb/usr/lib/TweakInject/Foo.dylib\n/var/jb/usr/lib/TweakInject/Foo.plist\n"
     @"/var/jb/usr/lib/TweakInject/FooHelper.dylib\n/var/jb/usr/lib/libfoo.dylib\n"
        writeToFile:[dpkg stringByAppendingPathComponent:@"info/com.example.foo.list"]
         atomically:YES
           encoding:NSUTF8StringEncoding
              error:NULL];
    [@"/var/jb/usr/lib/TweakInject/Bar.dylib\n" writeToFile:[dpkg stringByAppendingPathComponent:@"info/com.example.bar.list"]
                                                 atomically:YES
                                                   encoding:NSUTF8StringEncoding
                                                      error:NULL];
    [@"Package: com.example.foo\nStatus: install ok installed\nVersion: 1.2\n\n"
     @"Package: com.example.bar\nStatus: install ok installed\nVersion: 2.0\n"
        writeToFile:[dpkg stringByAppendingPathComponent:@"status"]
         atomically:YES
           encoding:NSUTF8StringEncoding
              error:NULL];
    safe_mode.packages = [[BurrowPackageIndex alloc] initWithDpkgDirectory:dpkg];
    NSString *repeats = [scratch stringByAppendingPathComponent:@"repeats"];
    NSDictionary *springboard_before = read_plist(settings);

    // One crash at a tweak only makes it suspected: nothing is turned off.
    NSDictionary *event = nil;
    CHECK(handle(safe_mode, fixtures, @"segv.ips", &event) == BurrowSafeModeSuspected);
    CHECK(event == nil);
    CHECK([read_plist(settings) isEqual:springboard_before]);

    // The same report again counts once.
    CHECK(handle(safe_mode, fixtures, @"segv.ips", &event) == BurrowSafeModeAlreadyHandled);
    CHECK(event == nil);

    // A crash at another place in the same tweak is not the same crash, and
    // the same crash in another process does not count either.
    NSDictionary *moved = @{ @"\"imageOffset\": 16256" : @"\"imageOffset\": 16320" };
    NSDictionary *moved_again = @{ @"\"imageOffset\": 16256" : @"\"imageOffset\": 16384" };
    NSDictionary *other_process = @{ @"\"com.apple.springboard\"" : @"\"com.example.board\"" };
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"segv.ips", repeats, 150, moved), &event) ==
          BurrowSafeModeSuspected);
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"segv.ips", repeats, 400, @{}), &event) ==
          BurrowSafeModeSuspected);
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"segv.ips", repeats, 500, other_process), &event) ==
          BurrowSafeModeSuspected);
    CHECK([read_plist(settings) isEqual:springboard_before]);

    // The same crash, at the same place, a third time within ten minutes:
    // Foo's package is turned off in that process, FooHelper with it.
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"segv.ips", repeats, 550, @{}), &event) ==
          BurrowSafeModeTurnedOffTweak);
    CHECK([event[BurrowSafeModeEventTweak] isEqualToString:@"Foo"]);
    CHECK([event[BurrowSafeModeEventProcess] isEqualToString:@"com.apple.springboard"]);
    CHECK([event[BurrowSafeModeEventPackage] isEqualToString:@"com.example.foo"]);
    CHECK([event[BurrowSafeModeEventReason]
        isEqualToString:@"crashed 3 times within 10 minutes, each time EXC_BAD_ACCESS (SIGSEGV) in Foo.dylib "
                        @"(-[FooView layoutSubviews] + 16)"]);
    CHECK([[BurrowSafeMode describeEvent:event]
        isEqualToString:@"turned off Foo in com.apple.springboard: crashed 3 times within 10 minutes, each time "
                        @"EXC_BAD_ACCESS (SIGSEGV) in Foo.dylib (-[FooView layoutSubviews] + 16)"]);
    NSDictionary *helper = safe_mode.events.lastObject;
    CHECK([helper[BurrowSafeModeEventTweak] isEqualToString:@"FooHelper"]);
    CHECK([helper[BurrowSafeModeEventPackage] isEqualToString:@"com.example.foo"]);
    CHECK([helper[BurrowSafeModeEventSuspect] isEqualToString:@"Foo"]);
    CHECK([event[BurrowSafeModeEventSuspect] isEqualToString:@"Foo"]);
    CHECK([helper[BurrowSafeModeEventReason]
        hasPrefix:@"in the same package as Foo (com.example.foo), and the process crashed 3 times"]);
    NSDictionary *loader = read_plist(settings);
    CHECK([loader[@"DisabledTweaks"] isEqual:@[ @"Old" ]]);
    CHECK([loader[@"DisabledInProcesses"][@"com.apple.springboard"] isEqual:(@[ @"Baz", @"Foo", @"FooHelper" ])]);
    CHECK(loader[@"DisabledInProcesses"][@"com.example.board"] == nil);

    // Three crashes of one process within two minutes, at three places,
    // turn every tweak off in it.
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"segv.ips", repeats, 1000, moved), &event) ==
          BurrowSafeModeSuspected);
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"segv.ips", repeats, 1050, @{}), &event) ==
          BurrowSafeModeSuspected);
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"segv.ips", repeats, 1100, moved_again), &event) ==
          BurrowSafeModeTurnedOffAll);
    CHECK([event[BurrowSafeModeEventTweak] isEqualToString:@"*"]);
    CHECK([event[BurrowSafeModeEventReason]
        isEqualToString:@"crashed 3 times within 120 seconds, and not at the same place every time"]);
    CHECK([[safe_mode turnOnTweak:@"*" inProcess:@"com.apple.springboard" error:NULL]
        isEqualToArray:@[ @"com.apple.springboard" ]]);

    // What a crash points to. An uncaught exception points to the tweak that
    // threw it, past a library from the jailbreak.
    BurrowCrashAnalyzer *pointer = [[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject/"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]];
    CHECK(handle(safe_mode, fixtures, @"exception.ips", &event) == BurrowSafeModeSuspected);
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"exception.ips", repeats, 60, @{}), &event) ==
          BurrowSafeModeSuspected);
    // A third time within two minutes: the same crash comes first.
    CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"exception.ips", repeats, 120, @{}), &event) ==
          BurrowSafeModeTurnedOffTweak);
    CHECK([event[BurrowSafeModeEventTweak] isEqualToString:@"Bar"]);
    CHECK([event[BurrowSafeModeEventPackage] isEqualToString:@"com.example.bar"]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:@[ @"Bar" ]]);
    BurrowCrashAnalysis *thrown = [pointer analyzeReport:fixture(fixtures, @"exception.ips")];
    CHECK([thrown.culprit isEqualToString:@"Bar"]);
    CHECK([thrown.reason
        isEqualToString:@"uncaught NSRangeException (*** -[__NSArrayM objectAtIndex:]: index 5 beyond bounds "
                        @"[0 .. 2]) in Bar.dylib + 0x1a2c"]);

    // Newer reports put the exception in exceptionReason. The abort and
    // throw machinery above the tweak does not count towards the limit.
    CHECK(handle(safe_mode, fixtures, @"exception-reason.ips", &event) == BurrowSafeModeSuspected);
    BurrowCrashAnalysis *reasoned = [pointer analyzeReport:fixture(fixtures, @"exception-reason.ips")];
    CHECK([reasoned.culprit isEqualToString:@"Foo"]);
    CHECK([reasoned.reason
        isEqualToString:@"uncaught NSInvalidArgumentException (+[NSObject fooMissing]: unrecognized selector sent to "
                        @"class 0x1f0a) in Foo.dylib (-[FooController viewDidLoad] + 4)"]);

    // Older reports keep an uncaught exception's backtrace without its name.
    CHECK(handle(safe_mode, fixtures, @"exception-unnamed.ips", &event) == BurrowSafeModeSuspected);
    CHECK([[pointer analyzeReport:fixture(fixtures, @"exception-unnamed.ips")].reason
        isEqualToString:@"an uncaught exception (SIGABRT) in Bar.dylib + 0x1a2c"]);

    // With no tweak on the stacks, an uncaught exception is placed where it
    // was thrown, past the frames that throw it or forward a message no
    // method answers. Its crashed thread only rethrows it from the run loop,
    // the same for every exception.
    BurrowCrashReport *gesture = fixture(fixtures, @"exception-system.ips");
    CHECK([gesture.crashedThreadFrames[9].symbol isEqualToString:@"CFRunLoopRunSpecific"]);
    BurrowCrashAnalysis *untouched = [pointer analyzeReport:gesture];
    CHECK(untouched.culprit == nil);
    CHECK([untouched.reason
        isEqualToString:@"an uncaught exception (SIGABRT) in UIKitCore "
                        @"(-[UIGestureRecognizer _internalShouldReceiveTouch:forEvent:recognizerView:] + 192)"]);
    // iOS 26 names -[NSObject doesNotRecognizeSelector:] after the method
    // that follows it: that frame, at its very start, throws too.
    NSString *ios26 = repeat_fixture(fixtures, @"exception-system.ips", repeats, 0, @{
        @"+[NSObject(NSObject) _copyDescription]" : @"+[NSObject(NSObject) instanceMethodSignatureForSelector:]"
    });
    CHECK([[pointer analyzeReport:fixture(repeats, ios26)].reason isEqualToString:untouched.reason]);
    BurrowCrashAnalysis *observer = [pointer analyzeReport:fixture(fixtures, @"exception-observer.ips")];
    CHECK(observer.culprit == nil);
    CHECK([observer.reason isEqualToString:@"an uncaught exception (SIGABRT) in CoreFoundation "
                                           @"(__CFNOTIFICATIONCENTER_IS_CALLING_OUT_TO_AN_OBSERVER__ + 148)"]);

    // A repeated crash at a tweak no package lists turns off that tweak
    // alone. The crashes are more than two minutes apart, so the loop rule
    // does not act first.
    NSDictionary *lonely = @{
        @"\"/var/jb/usr/lib/TweakInject/Bar.dylib\"" : @"\"/var/jb/usr/lib/TweakInject/Lonely.dylib\"",
        @"\"Bar.dylib\"" : @"\"Lonely.dylib\"",
    };
    for (NSTimeInterval later = 100; later <= 400; later += 150) {
        BurrowSafeModeAction repeated =
            handle(safe_mode, repeats, repeat_fixture(fixtures, @"exception-unnamed.ips", repeats, later, lonely), &event);
        CHECK(repeated == (later < 400 ? BurrowSafeModeSuspected : BurrowSafeModeTurnedOffTweak));
    }
    CHECK([event[BurrowSafeModeEventTweak] isEqualToString:@"Lonely"]);
    CHECK(event[BurrowSafeModeEventPackage] == nil);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.third"] isEqual:@[ @"Lonely" ]]);

    // No suspect when the app's own code or too many frames come first.
    CHECK(handle(safe_mode, fixtures, @"app-fault.ips", &event) == BurrowSafeModeNoCulprit);
    CHECK(event == nil);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:@[ @"Bar" ]]);
    CHECK(handle(safe_mode, fixtures, @"deep.ips", &event) == BurrowSafeModeNoCulprit);

    // Reports Safe Mode does not act on.
    CHECK(handle(safe_mode, fixtures, @"no-tweaks.ips", &event) == BurrowSafeModeIgnored);
    CHECK(handle(safe_mode, fixtures, @"hang.ips", &event) == BurrowSafeModeIgnored);
    // The system's policy kills, three within a second as launchd starts
    // the process again, with a tweak loaded and no suspect: not counted.
    for (NSNumber *later in @[ @0, @0.3, @0.6 ]) {
        CHECK(handle(safe_mode, repeats, repeat_fixture(fixtures, @"system-kill.ips", repeats, later.doubleValue, @{}),
                     &event) == BurrowSafeModeIgnored);
    }
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:@[ @"Bar" ]]);

    // Three crashes in two minutes with no suspect turn every tweak off in
    // that process. The deep crash was half an hour earlier.
    CHECK(handle(safe_mode, fixtures, @"loop1.ips", &event) == BurrowSafeModeNoCulprit);
    CHECK(handle(safe_mode, fixtures, @"loop2.ips", &event) == BurrowSafeModeNoCulprit);
    CHECK(handle(safe_mode, fixtures, @"loop3.ips", &event) == BurrowSafeModeTurnedOffAll);
    CHECK([event[BurrowSafeModeEventTweak] isEqualToString:@"*"]);
    CHECK([event[BurrowSafeModeEventProcess] isEqualToString:@"backboardd"]);
    CHECK([event[BurrowSafeModeEventReason]
        isEqualToString:@"crashed 3 times within 120 seconds, and no tweak was suspected"]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"backboardd"] isEqual:@[ @"*" ]]);

    // Foo, FooHelper, every tweak in SpringBoard and back on, Bar, Lonely
    // and every tweak in backboardd.
    NSArray *events = safe_mode.events;
    CHECK(events.count == 7);
    CHECK([events.firstObject[BurrowSafeModeEventTweak] isEqualToString:@"Foo"]);
    CHECK([events.lastObject[BurrowSafeModeEventTweak] isEqualToString:@"*"]);

    // Turning tweaks back on, wherever they are off or in one process,
    // leaves the rest of the settings alone.
    NSError *enable_error = nil;
    NSArray<NSString *> *changed = [safe_mode turnOnTweak:@"Foo" inProcess:nil error:&enable_error];
    CHECK([changed containsObject:@"com.apple.springboard"]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.apple.springboard"] isEqual:(@[ @"Baz", @"FooHelper" ])]);
    CHECK([[safe_mode turnOnTweak:@"FooHelper" inProcess:@"com.apple.springboard" error:&enable_error] count] == 1);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.apple.springboard"] isEqual:@[ @"Baz" ]]);
    changed = [safe_mode turnOnTweak:@"*" inProcess:@"backboardd" error:&enable_error];
    CHECK([changed isEqualToArray:@[ @"backboardd" ]]);
    CHECK(read_plist(settings)[@"DisabledInProcesses"][@"backboardd"] == nil);
    CHECK([[safe_mode turnOnTweak:@"Bar" inProcess:@"backboardd" error:&enable_error] count] == 0);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:@[ @"Bar" ]]);
    CHECK([read_plist(settings)[@"DisabledTweaks"] isEqual:@[ @"Old" ]]);
    NSDictionary *back_on = safe_mode.events.lastObject;
    CHECK([[BurrowSafeMode describeEvent:back_on]
        isEqualToString:@"turned every tweak back on in backboardd with burrowctl enable"]);

    // Turning a tweak off by hand, in one process or everywhere, as a
    // package manager does with burrowctl disable.
    BOOL off_changed = NO;
    CHECK([safe_mode turnOffTweak:@"Foo" inProcess:@"com.example.app" changed:&off_changed error:&enable_error]);
    CHECK(off_changed);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:(@[ @"Bar", @"Foo" ])]);
    CHECK([safe_mode.events.lastObject[BurrowSafeModeEventAction] isEqualToString:@"off"]);
    CHECK([[BurrowSafeMode describeEvent:safe_mode.events.lastObject]
        isEqualToString:@"turned Foo off in com.example.app with burrowctl disable"]);
    NSUInteger event_count = safe_mode.events.count;
    CHECK([safe_mode turnOffTweak:@"Foo" inProcess:@"com.example.app" changed:&off_changed error:&enable_error]);
    CHECK(!off_changed);
    CHECK(safe_mode.events.count == event_count);
    CHECK([safe_mode turnOffTweak:@"Foo" inProcess:nil changed:&off_changed error:&enable_error]);
    CHECK(off_changed);
    CHECK([read_plist(settings)[@"DisabledTweaks"] isEqual:(@[ @"Old", @"Foo" ])]);
    CHECK([[BurrowSafeMode describeEvent:safe_mode.events.lastObject]
        isEqualToString:@"turned Foo off everywhere with burrowctl disable"]);
    // Off everywhere already covers each process.
    CHECK([safe_mode turnOffTweak:@"Foo" inProcess:@"com.apple.springboard" changed:&off_changed error:&enable_error]);
    CHECK(!off_changed);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.apple.springboard"] isEqual:@[ @"Baz" ]]);
    // A tweak that is off everywhere comes back on everywhere first, and
    // then everywhere it was turned off.
    CHECK([safe_mode turnOnTweak:@"Foo" inProcess:@"com.example.app" error:&enable_error] == nil);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:(@[ @"Bar", @"Foo" ])]);
    changed = [safe_mode turnOnTweak:@"Foo" inProcess:nil error:&enable_error];
    CHECK([changed isEqualToArray:(@[ @"com.example.app", @"*" ])]);
    CHECK([read_plist(settings)[@"DisabledTweaks"] isEqual:@[ @"Old" ]]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:@[ @"Bar" ]]);
    CHECK([[BurrowSafeMode describeEvent:safe_mode.events.lastObject]
        isEqualToString:@"turned Foo back on everywhere with burrowctl enable"]);
    // Process "*" is DisabledTweaks alone, both ways: turning a tweak back on
    // there leaves the processes where it is off alone.
    CHECK([safe_mode turnOffTweak:@"Foo" inProcess:@"com.example.app" changed:&off_changed error:&enable_error]);
    CHECK([safe_mode turnOffTweak:@"Foo" inProcess:@"*" changed:&off_changed error:&enable_error]);
    CHECK(off_changed);
    CHECK([read_plist(settings)[@"DisabledTweaks"] isEqual:(@[ @"Old", @"Foo" ])]);
    changed = [safe_mode turnOnTweak:@"Foo" inProcess:@"*" error:&enable_error];
    CHECK([changed isEqualToArray:@[ @"*" ]]);
    CHECK([read_plist(settings)[@"DisabledTweaks"] isEqual:@[ @"Old" ]]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:(@[ @"Bar", @"Foo" ])]);
    changed = [safe_mode turnOnTweak:@"Foo" inProcess:@"com.example.app" error:&enable_error];
    CHECK([changed isEqualToArray:@[ @"com.example.app" ]]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:@[ @"Bar" ]]);
    // A tweak and a process must be named.
    CHECK(![safe_mode turnOffTweak:@"" inProcess:@"com.example.app" changed:&off_changed error:&enable_error]);
    CHECK(![safe_mode turnOffTweak:@"Foo" inProcess:@"" changed:&off_changed error:&enable_error]);
    CHECK([BurrowSafeMode settingsAreValid:read_plist(settings)]);
    CHECK(![BurrowSafeMode settingsAreValid:@{ @"DisabledInProcesses" : @{ @"com.example.app" : @"Foo" } }]);

    // Settings that are not valid are left alone.
    NSString *broken = [scratch stringByAppendingPathComponent:@"broken.plist"];
    write_plist(@[ @"not", @"a", @"dictionary" ], broken);
    NSData *before = [NSData dataWithContentsOfFile:broken];
    BurrowSafeMode *careful = [[BurrowSafeMode alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject" ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]
                    settingsPath:broken
                       statePath:[scratch stringByAppendingPathComponent:@"broken-state.plist"]];
    BurrowSafeModeAction action = BurrowSafeModeIgnored;
    NSError *error = nil;
    CHECK(![careful handleReport:fixture(fixtures, @"exception.ips") name:@"exception.ips" action:&action event:NULL
                           error:&error]);
    CHECK(error != nil);
    CHECK([[NSData dataWithContentsOfFile:broken] isEqual:before]);
}

static NSDictionary *record(BurrowCrashLog *log, NSString *dir, NSString *name) {
    NSString *path = [dir stringByAppendingPathComponent:name];
    NSData *data = [NSData dataWithContentsOfFile:path];
    BurrowCrashReport *report = data ? [BurrowCrashReport reportWithData:data error:NULL] : nil;
    NSDictionary *entry = nil;
    NSError *error = nil;
    if (!report || ![log recordReport:report data:data name:name entry:&entry error:&error]) {
        fprintf(stderr, "[safemode] %s was not recorded: %s\n", name.UTF8String,
                error.localizedDescription.UTF8String ?: "no report");
    }
    return entry;
}

// The scenario benchmark copies the crash log before it runs and puts it
// back afterwards: its own crashes go, with their copies; the entries they
// pushed out come back, with theirs; crashes of other programs meanwhile
// stay.
static void test_crash_log_restore(NSString *fixtures, NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]];
    NSString *reports = [scratch stringByAppendingPathComponent:@"restore-reports"];
    NSString *directory = [scratch stringByAppendingPathComponent:@"restore-log"];
    NSString *copy = [scratch stringByAppendingPathComponent:@"restore-copy"];
    BurrowCrashLog *log = [[BurrowCrashLog alloc] initWithDirectory:directory analyzer:analyzer packages:nil];
    log.maximumEntries = 3;
    NSDictionary *first = record(log, reports, repeat_fixture(fixtures, @"segv.ips", reports, 10, @{}));
    NSDictionary *second = record(log, reports, repeat_fixture(fixtures, @"exception.ips", reports, 20, @{}));
    CHECK(first != nil && second != nil);
    NSError *error = nil;
    CHECK([log copyToDirectory:copy error:&error]);
    CHECK(![log copyToDirectory:copy error:&error] && error != nil);

    // Crashes of a scenario program fill the log and push out both entries
    // and their copies; a crash of another program comes in between.
    NSDictionary *scenario = @{ @"\"procName\": \"Example\"" : @"\"procName\": \"scenario-demo\"" };
    CHECK(record(log, reports, repeat_fixture(fixtures, @"exception.ips", reports, 30, scenario)) != nil);
    NSDictionary *meanwhile = record(log, reports, repeat_fixture(fixtures, @"exception.ips", reports, 40, @{}));
    CHECK(meanwhile != nil);
    CHECK(record(log, reports, repeat_fixture(fixtures, @"exception.ips", reports, 50, scenario)) != nil);
    CHECK(record(log, reports, repeat_fixture(fixtures, @"exception.ips", reports, 60, scenario)) != nil);
    CHECK(log.entries.count == 3);
    CHECK(![files fileExistsAtPath:[log pathOfReportInEntry:first]]);
    CHECK(![files fileExistsAtPath:[log pathOfReportInEntry:second]]);

    BOOL (^scenarios)(NSDictionary *) = ^BOOL(NSDictionary *entry) {
        return [entry[BurrowCrashLogProcess] hasPrefix:@"scenario-"];
    };
    NSUInteger dropped = 0;
    CHECK([log restoreCopyInDirectory:copy dropping:scenarios dropped:&dropped error:&error]);
    // The first scenario crash had already been pushed out by the others.
    CHECK(dropped == 2);
    NSArray *incidents = @[ first[BurrowCrashLogIncident], second[BurrowCrashLogIncident], meanwhile[BurrowCrashLogIncident] ];
    CHECK([[log.entries valueForKey:BurrowCrashLogIncident] isEqualToArray:incidents]);
    for (NSDictionary *entry in log.entries) {
        CHECK([files fileExistsAtPath:[log pathOfReportInEntry:entry]]);
    }
    CHECK([files contentsOfDirectoryAtPath:[directory stringByAppendingPathComponent:@"reports"] error:NULL].count == 3);

    // Putting it back again changes nothing; without a copy, nothing is done.
    CHECK([log restoreCopyInDirectory:copy dropping:scenarios dropped:&dropped error:&error] && dropped == 0);
    CHECK([[log.entries valueForKey:BurrowCrashLogIncident] isEqualToArray:incidents]);
    error = nil;
    CHECK(![log restoreCopyInDirectory:[scratch stringByAppendingPathComponent:@"no-copy"]
                              dropping:scenarios
                               dropped:&dropped
                                 error:&error]);
    CHECK(error != nil && log.entries.count == 3);

    // A log that was never written copies to an empty one, which puts back
    // nothing but the later entries that stay.
    BurrowCrashLog *fresh = [[BurrowCrashLog alloc] initWithDirectory:[scratch stringByAppendingPathComponent:@"restore-fresh"]
                                                             analyzer:analyzer
                                                             packages:nil];
    NSString *fresh_copy = [scratch stringByAppendingPathComponent:@"restore-fresh-copy"];
    CHECK([fresh copyToDirectory:fresh_copy error:&error]);
    CHECK(record(fresh, reports, repeat_fixture(fixtures, @"exception.ips", reports, 70, scenario)) != nil);
    CHECK([fresh restoreCopyInDirectory:fresh_copy dropping:scenarios dropped:&dropped error:&error] && dropped == 1);
    CHECK(fresh.entries.count == 0);

    // The log keeps its entries in the order it got them, so a report read
    // late comes after newer crashes. Putting the log back keeps that order.
    BurrowCrashLog *ordered = [[BurrowCrashLog alloc] initWithDirectory:[scratch stringByAppendingPathComponent:@"restore-ordered"]
                                                               analyzer:analyzer
                                                               packages:nil];
    NSString *ordered_copy = [scratch stringByAppendingPathComponent:@"restore-ordered-copy"];
    NSDictionary *newer = record(ordered, reports, repeat_fixture(fixtures, @"exception.ips", reports, 200, @{}));
    NSDictionary *older = record(ordered, reports, repeat_fixture(fixtures, @"exception.ips", reports, 100, @{}));
    CHECK(newer != nil && older != nil);
    CHECK([ordered copyToDirectory:ordered_copy error:&error]);
    CHECK(record(ordered, reports, repeat_fixture(fixtures, @"exception.ips", reports, 300, scenario)) != nil);
    NSDictionary *later = record(ordered, reports, repeat_fixture(fixtures, @"exception.ips", reports, 400, @{}));
    CHECK(later != nil);
    CHECK([ordered restoreCopyInDirectory:ordered_copy dropping:scenarios dropped:&dropped error:&error] && dropped == 1);
    NSArray *order = @[ newer[BurrowCrashLogIncident], older[BurrowCrashLogIncident], later[BurrowCrashLogIncident] ];
    CHECK([[ordered.entries valueForKey:BurrowCrashLogIncident] isEqualToArray:order]);
}

// Hangs: the watchdog killed a process while Burrow's loader was opening a
// tweak. For SpringBoard the system writes a stackshot, not a crash report;
// for an app, a crash report with code 0x8badf00d. What hung is known, so
// Safe Mode acts on the first one.
static void test_hangs(NSString *fixtures, NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *directory = [scratch stringByAppendingPathComponent:@"hangs"];
    NSString *dpkg = [directory stringByAppendingPathComponent:@"dpkg"];
    [files createDirectoryAtPath:[dpkg stringByAppendingPathComponent:@"info"]
        withIntermediateDirectories:YES
                         attributes:nil
                              error:NULL];
    [@"/var/jb/usr/lib/TweakInject/Foo.dylib\n/var/jb/usr/lib/TweakInject/Foo.plist\n"
     @"/var/jb/usr/lib/TweakInject/FooHelper.dylib\n"
        writeToFile:[dpkg stringByAppendingPathComponent:@"info/com.example.foo.list"]
         atomically:YES
           encoding:NSUTF8StringEncoding
              error:NULL];
    [@"Package: com.example.foo\nStatus: install ok installed\nVersion: 1.2\n"
        writeToFile:[dpkg stringByAppendingPathComponent:@"status"]
         atomically:YES
           encoding:NSUTF8StringEncoding
              error:NULL];
    NSString *settings = [directory stringByAppendingPathComponent:@"loader.plist"];
    write_plist(@{ @"DisabledTweaks" : @[] }, settings);
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]];
    BurrowPackageIndex *packages = [[BurrowPackageIndex alloc] initWithDpkgDirectory:dpkg];
    BurrowSafeMode *safe_mode =
        [[BurrowSafeMode alloc] initWithAnalyzer:analyzer
                                    settingsPath:settings
                                       statePath:[directory stringByAppendingPathComponent:@"safe-mode.plist"]];
    safe_mode.packages = packages;
    NSString *copies = [directory stringByAppendingPathComponent:@"copies"];

    // A stackshot holds every process. Only the main thread of the one that
    // hung counts: not backboardd's, though its name is Burrow's too.
    BurrowCrashReport *stuck = fixture(fixtures, @"hang-loading.ips");
    CHECK(stuck && !stuck.isCrash && stuck.isHang && stuck.isWatchdogKill);
    CHECK([stuck.processName isEqualToString:@"SpringBoard"]);
    CHECK([stuck.bundleIdentifier isEqualToString:@"com.apple.springboard"]);
    CHECK([stuck.deviceModel isEqualToString:@"iPhone15,3"]);
    CHECK(stuck.date && fabs(stuck.date.timeIntervalSince1970 - 1794969600.0) < 1.0);
    CHECK([stuck.terminationNamespace isEqualToString:@"WATCHDOG"]);
    CHECK([stuck.terminationReason hasPrefix:@"(1 monitored services unresponsive)"]);
    CHECK([stuck.crashedThreadName isEqualToString:@"Burrow: loading Foo"]);
    CHECK([stuck.burrowLoadingTweak isEqualToString:@"Foo"]);
    CHECK(stuck.hungWhileLoading);
    CHECK(stuck.crashedThreadFrames.count == 0 && stuck.images.count == 0);
    BurrowCrashAnalysis *analysis = [analyzer analyzeReport:stuck];
    CHECK([analysis.tweaks isEqualToArray:@[ @"Foo" ]]);
    CHECK([analysis.culprit isEqualToString:@"Foo"]);
    CHECK([analysis.reason isEqualToString:@"killed by the watchdog for not responding while Foo was being loaded"]);

    // The first hang turns off the tweak's package in that process.
    NSDictionary *event = nil;
    CHECK(handle(safe_mode, fixtures, @"hang-loading.ips", &event) == BurrowSafeModeTurnedOffTweak);
    CHECK([event[BurrowSafeModeEventTweak] isEqualToString:@"Foo"]);
    CHECK([event[BurrowSafeModeEventProcess] isEqualToString:@"com.apple.springboard"]);
    CHECK([event[BurrowSafeModeEventPackage] isEqualToString:@"com.example.foo"]);
    CHECK([[BurrowSafeMode describeEvent:event]
        isEqualToString:@"turned off Foo in com.apple.springboard: the process was killed by the watchdog for not "
                        @"responding while Foo was being loaded"]);
    CHECK([safe_mode.events.lastObject[BurrowSafeModeEventReason]
        isEqualToString:@"in the same package as Foo (com.example.foo), and the process was killed by the watchdog "
                        @"for not responding while Foo was being loaded"]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.apple.springboard"] isEqual:(@[ @"Foo", @"FooHelper" ])]);
    CHECK(handle(safe_mode, fixtures, @"hang-loading.ips", &event) == BurrowSafeModeAlreadyHandled);
    // SpringBoard starts again before burrowd reads the report, so the next
    // hang can still come: it changes nothing.
    CHECK(handle(safe_mode, copies, repeat_fixture(fixtures, @"hang-loading.ips", copies, 60, @{}), &event) ==
          BurrowSafeModeAlreadyHandled);
    CHECK(safe_mode.events.count == 2);

    // Hangs that do not say what hung are ignored, as before: one while no
    // tweak was being loaded, one in a stackshot with two processes of that
    // name, and a stackshot for something other than the watchdog.
    NSDictionary *unnamed = @{ @"\"name\" : \"Burrow: loading Foo\", " : @"" };
    NSDictionary *twice = @{ @"\"procname\" : \"backboardd\"" : @"\"procname\" : \"SpringBoard\"" };
    NSDictionary *other = @{ @"\"namespace\" : \"WATCHDOG\"" : @"\"namespace\" : \"RUNNINGBOARD\"" };
    for (NSDictionary *replacements in @[ unnamed, twice, other ]) {
        NSString *name = repeat_fixture(fixtures, @"hang-loading.ips", copies, 120, replacements);
        BurrowCrashReport *report = fixture(copies, name);
        CHECK(report && !report.hungWhileLoading && report.burrowLoadingTweak == nil);
        CHECK(report.isHang == (replacements != other));
        CHECK(handle(safe_mode, copies, name, &event) == BurrowSafeModeIgnored);
    }
    // A stackshot that cannot be read is a report Safe Mode leaves alone.
    NSData *broken = [@"{\"bug_type\":\"409\",\"name\":\"SpringBoard\"}\nnot JSON" dataUsingEncoding:NSUTF8StringEncoding];
    BurrowCrashReport *unreadable = [BurrowCrashReport reportWithData:broken error:NULL];
    CHECK(unreadable && !unreadable.isHang && !unreadable.hungWhileLoading);

    // The crash log keeps the hang, with the tweak and its package.
    BurrowCrashLog *log = [[BurrowCrashLog alloc] initWithDirectory:[directory stringByAppendingPathComponent:@"crash-log"]
                                                           analyzer:analyzer
                                                           packages:packages];
    NSDictionary *entry = record(log, fixtures, @"hang-loading.ips");
    CHECK([[BurrowCrashLog describeEntry:entry]
        isEqualToString:@"com.apple.springboard: suspected Foo (com.example.foo 1.2): killed by the watchdog for not "
                        @"responding while Foo was being loaded"]);
    CHECK(record(log, copies, repeat_fixture(fixtures, @"hang-loading.ips", copies, 180, unnamed)) == nil);

    // An app's crash report from the watchdog, with the main thread stuck in
    // Hangs.dylib while the loader opened it.
    NSDictionary *app_loading = @{
        @"\"queue\": \"com.apple.main-thread\"" : @"\"name\": \"Burrow: loading Hangs\", \"queue\": \"com.apple.main-thread\""
    };
    NSString *app_hang = repeat_fixture(fixtures, @"watchdog.ips", copies, 0, app_loading);
    CHECK(fixture(copies, app_hang).isCrash && fixture(copies, app_hang).hungWhileLoading);
    CHECK(handle(safe_mode, copies, app_hang, &event) == BurrowSafeModeTurnedOffTweak);
    CHECK([event[BurrowSafeModeEventTweak] isEqualToString:@"Hangs"]);
    CHECK([event[BurrowSafeModeEventReason]
        hasPrefix:@"the process was killed by the watchdog for not responding while Hangs was being loaded in Hangs.dylib"]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.example.app"] isEqual:@[ @"Hangs" ]]);

    // burrowd hands a new stackshot to Safe Mode.
    NSString *reports = [directory stringByAppendingPathComponent:@"reports"];
    repeat_fixture(fixtures, @"hang-loading.ips", reports, 300, @{ @"Burrow: loading Foo" : @"Burrow: loading Bar" });
    BurrowServicePaths *paths = [[BurrowServicePaths alloc] init];
    paths.reportDirectories = @[ reports ];
    paths.tweakDirectories = @[ @"/var/jb/usr/lib/TweakInject" ];
    paths.jailbreakRoots = @[ @"/var/jb", RealRoot ];
    paths.dpkgDirectory = dpkg;
    paths.settingsPath = [directory stringByAppendingPathComponent:@"service-loader.plist"];
    paths.safeModeStatePath = [directory stringByAppendingPathComponent:@"service-safe-mode.plist"];
    paths.crashLogDirectory = [directory stringByAppendingPathComponent:@"service-crashes"];
    BurrowService *service = [[BurrowService alloc] initWithPaths:paths];
    service.safeModeSince = stuck.date;
    CHECK([service scan] == 1);
    CHECK([read_plist(paths.settingsPath)[@"DisabledInProcesses"] isEqual:(@{ @"com.apple.springboard" : @[ @"Bar" ] })]);
    CHECK([service.statistics[@"Crashes"] integerValue] == 0);
}

// On Dopamine, packages list their tweaks under
// Library/MobileSubstrate/DynamicLibraries, a link to usr/lib/TweakInject,
// where the loader finds them.
static void test_package_links(NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *root = [scratch stringByAppendingPathComponent:@"package-links"];
    NSString *inject = [root stringByAppendingPathComponent:@"usr/lib/TweakInject"];
    NSString *substrate = [root stringByAppendingPathComponent:@"Library/MobileSubstrate"];
    NSString *dynamic = [substrate stringByAppendingPathComponent:@"DynamicLibraries"];
    NSString *info = [root stringByAppendingPathComponent:@"dpkg/info"];
    for (NSString *directory in @[ inject, substrate, info ]) {
        [files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    CHECK([files createSymbolicLinkAtPath:dynamic withDestinationPath:@"../../usr/lib/TweakInject" error:NULL]);
    [@"tweak" writeToFile:[inject stringByAppendingPathComponent:@"Baz.dylib"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [@"tweak" writeToFile:[root stringByAppendingPathComponent:@"usr/lib/Qux.dylib"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    // Qux's and Lone's tweaks are links to libraries that other packages
    // list. Qux's package lists its link; nothing lists Lone's.
    [@"tweak" writeToFile:[root stringByAppendingPathComponent:@"usr/lib/Lone.dylib"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    for (NSString *tweak in @[ @"Qux", @"Lone" ]) {
        NSString *target = [@"../" stringByAppendingString:[tweak stringByAppendingString:@".dylib"]];
        CHECK([files createSymbolicLinkAtPath:[inject stringByAppendingPathComponent:[tweak stringByAppendingString:@".dylib"]]
                          withDestinationPath:target
                                        error:NULL]);
    }
    NSDictionary<NSString *, NSString *> *lists = @{
        @"com.example.baz" : [@[ [dynamic stringByAppendingPathComponent:@"Baz.dylib"],
                                 [dynamic stringByAppendingPathComponent:@"Baz.plist"],
                                 [dynamic stringByAppendingPathComponent:@"Gone.dylib"] ] componentsJoinedByString:@"\n"],
        @"com.example.qux" : [dynamic stringByAppendingPathComponent:@"Qux.dylib"],
        @"com.example.quxlib" : [root stringByAppendingPathComponent:@"usr/lib/Qux.dylib"],
        @"com.example.lonelib" : [root stringByAppendingPathComponent:@"usr/lib/Lone.dylib"],
    };
    NSMutableString *status = [NSMutableString string];
    for (NSString *package in lists) {
        [[lists[package] stringByAppendingString:@"\n"] writeToFile:[info stringByAppendingPathComponent:[package stringByAppendingString:@".list"]]
                                                          atomically:YES
                                                            encoding:NSUTF8StringEncoding
                                                               error:NULL];
        [status appendFormat:@"Package: %@\nStatus: install ok installed\nVersion: 1.0\n\n", package];
    }
    [status writeToFile:[root stringByAppendingPathComponent:@"dpkg/status"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    BurrowPackageIndex *packages = [[BurrowPackageIndex alloc] initWithDpkgDirectory:[root stringByAppendingPathComponent:@"dpkg"]];
    // Listed under the link, found under the directory the loader reads.
    CHECK([[packages packageForLibrary:[inject stringByAppendingPathComponent:@"Baz.dylib"]][BurrowPackageIdentifier]
        isEqualToString:@"com.example.baz"]);
    CHECK([[packages packageForLibrary:[dynamic stringByAppendingPathComponent:@"Baz.dylib"]][BurrowPackageIdentifier]
        isEqualToString:@"com.example.baz"]);
    // A removed library is still found through its directory.
    CHECK([[packages packageForLibrary:[inject stringByAppendingPathComponent:@"Gone.dylib"]][BurrowPackageIdentifier]
        isEqualToString:@"com.example.baz"]);
    // A tweak that is a link belongs to the package that lists the link, and
    // its target to the package that lists the target.
    CHECK([[packages packageForLibrary:[inject stringByAppendingPathComponent:@"Qux.dylib"]][BurrowPackageIdentifier]
        isEqualToString:@"com.example.qux"]);
    CHECK([[packages packageForLibrary:[root stringByAppendingPathComponent:@"usr/lib/Qux.dylib"]][BurrowPackageIdentifier]
        isEqualToString:@"com.example.quxlib"]);
    // A link no package lists belongs to the package of the file it leads to.
    CHECK([[packages packageForLibrary:[inject stringByAppendingPathComponent:@"Lone.dylib"]][BurrowPackageIdentifier]
        isEqualToString:@"com.example.lonelib"]);
    CHECK([packages packageForLibrary:[inject stringByAppendingPathComponent:@"Other.dylib"]] == nil);
    CHECK([packages packageForLibrary:@""] == nil);
}

// RootHide's dpkg lists files from its hidden root, as /usr/lib/...; the
// index finds them on disk under the root it is given.
static void test_package_list_root(NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *root = [scratch stringByAppendingPathComponent:@"list-root/.jbroot-0123456789ABCDEF"];
    NSString *dpkg = [root stringByAppendingPathComponent:@"var/lib/dpkg"];
    NSString *inject = [root stringByAppendingPathComponent:@"usr/lib/TweakInject"];
    for (NSString *directory in @[ [dpkg stringByAppendingPathComponent:@"info"], inject ]) {
        [files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    [@"/.\n/usr\n/usr/lib\n/usr/lib/TweakInject\n/usr/lib/TweakInject/Hidden.dylib\n"
        writeToFile:[dpkg stringByAppendingPathComponent:@"info/com.example.hidden.list"]
         atomically:YES
           encoding:NSUTF8StringEncoding
              error:NULL];
    [@"Package: com.example.hidden\nStatus: install ok installed\nVersion: 3.0\n\n"
        writeToFile:[dpkg stringByAppendingPathComponent:@"status"]
         atomically:YES
           encoding:NSUTF8StringEncoding
              error:NULL];
    NSString *library = [inject stringByAppendingPathComponent:@"Hidden.dylib"];
    [@"" writeToFile:library atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    BurrowPackageIndex *hidden = [[BurrowPackageIndex alloc] initWithDpkgDirectory:dpkg listRoot:root];
    CHECK([[hidden packageForLibrary:library][BurrowPackageVersion] isEqualToString:@"3.0"]);
    // The same file by its real path, as crash reports name it.
    char resolved[PATH_MAX];
    CHECK(realpath(library.fileSystemRepresentation, resolved) &&
          [[hidden packageForLibrary:@(resolved)][BurrowPackageIdentifier] isEqualToString:@"com.example.hidden"]);
    // Read as paths on disk, the list names no file here.
    BurrowPackageIndex *plain = [[BurrowPackageIndex alloc] initWithDpkgDirectory:dpkg];
    CHECK([plain packageForLibrary:library] == nil);
}

static void test_crash_log(NSString *fixtures, NSString *dpkg, NSString *scratch) {
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]];
    BurrowPackageIndex *packages = [[BurrowPackageIndex alloc] initWithDpkgDirectory:dpkg];
    CHECK([[packages packageForLibrary:@"/var/jb/usr/lib/TweakInject/Foo.dylib"]
        isEqual:(@{ BurrowPackageIdentifier : @"com.example.foo", BurrowPackageName : @"Foo", BurrowPackageVersion : @"1.2" })]);
    CHECK([[packages packageForLibrary:@"/var/jb/usr/lib/TweakInject/Bar.dylib"][BurrowPackageVersion] isEqualToString:@"2.0-1"]);
    CHECK([packages packageForLibrary:@"/var/jb/usr/lib/TweakInject/Old.dylib"] == nil);
    CHECK([packages packageForLibrary:@"/var/jb/usr/lib/TweakInject/Foo.plist"] == nil);

    NSString *directory = [scratch stringByAppendingPathComponent:@"crash-log"];
    BurrowCrashLog *log = [[BurrowCrashLog alloc] initWithDirectory:directory analyzer:analyzer packages:packages];

    // A crash with a suspect names it and its package.
    NSDictionary *entry = record(log, fixtures, @"segv.ips");
    CHECK([entry[BurrowCrashLogTweak] isEqualToString:@"Foo"]);
    CHECK([entry[BurrowCrashLogTweaks] isEqual:(@[ @"Bar", @"Foo" ])]);
    CHECK([entry[BurrowCrashLogPackages][@"Foo"][BurrowPackageIdentifier] isEqualToString:@"com.example.foo"]);
    CHECK([entry[BurrowCrashLogPackages][@"Bar"][BurrowPackageIdentifier] isEqualToString:@"com.example.bar"]);
    CHECK([entry[BurrowCrashLogDevice] isEqualToString:@"iPhone15,3"]);
    CHECK([entry[BurrowCrashLogOSVersion] isEqualToString:@"iPhone OS 16.3.1 (20D67)"]);
    CHECK([[BurrowCrashLog describeEntry:entry]
        isEqualToString:@"com.apple.springboard: suspected Foo (com.example.foo 1.2): EXC_BAD_ACCESS (SIGSEGV) in Foo.dylib "
                        @"(-[FooView layoutSubviews] + 16)"]);
    NSData *original = [NSData dataWithContentsOfFile:[fixtures stringByAppendingPathComponent:@"segv.ips"]];
    CHECK([[NSData dataWithContentsOfFile:[log pathOfReportInEntry:entry]] isEqual:original]);

    // A crash with tweaks loaded but none to blame is recorded too.
    entry = record(log, fixtures, @"app-fault.ips");
    CHECK(entry != nil && entry[BurrowCrashLogTweak] == nil);
    CHECK([entry[BurrowCrashLogReason] hasPrefix:@"EXC_BAD_ACCESS (SIGSEGV) in Example (-[ExampleModel load]"]);
    CHECK([[BurrowCrashLog describeEntry:entry] hasPrefix:@"com.example.app: no tweak suspected (loaded: Bar, Foo): "]);

    // Skipped: the same crash again, a crash without tweaks, a hang.
    CHECK(record(log, fixtures, @"segv.ips") == nil);
    CHECK(record(log, fixtures, @"no-tweaks.ips") == nil);
    CHECK(record(log, fixtures, @"hang.ips") == nil);
    CHECK(log.entries.count == 2);

    // The oldest entries go first, with their copies.
    NSString *first_copy = [log pathOfReportInEntry:log.entries.firstObject];
    log.maximumEntries = 2;
    CHECK(record(log, fixtures, @"exception.ips") != nil);
    CHECK(log.entries.count == 2);
    CHECK([log.entries.firstObject[BurrowCrashLogProcess] isEqualToString:@"Example"]);
    CHECK(![[NSFileManager defaultManager] fileExistsAtPath:first_copy]);
}

// The crash log as burrowctl json gives it: crashes with a suspect,
// newest first, with the exception, the frames by file name, and nothing
// that names a path; and apart from them, those with none.
static void test_crash_json(NSString *fixtures, NSString *dpkg, NSString *scratch) {
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc]
        initWithTweakDirectories:@[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ]
                  jailbreakRoots:@[ @"/var/jb", RealRoot ]];
    BurrowPackageIndex *packages = [[BurrowPackageIndex alloc] initWithDpkgDirectory:dpkg];
    BurrowCrashLog *log = [[BurrowCrashLog alloc] initWithDirectory:[scratch stringByAppendingPathComponent:@"crash-json"]
                                                           analyzer:analyzer
                                                           packages:packages];
    CHECK(BurrowCrashJSONEntries(log, 10).count == 0);
    NSDictionary *segv = record(log, fixtures, @"segv.ips");
    CHECK(record(log, fixtures, @"app-fault.ips") != nil);
    NSDictionary *thrown = record(log, fixtures, @"exception.ips");

    NSArray<NSDictionary *> *crashes = BurrowCrashJSONEntries(log, 10);
    CHECK([NSJSONSerialization isValidJSONObject:crashes]);
    // The crash with no suspect is left out; the newest comes first.
    CHECK(crashes.count == (thrown[BurrowCrashLogTweak] ? 2u : 1u));
    NSDictionary *first = crashes.lastObject;
    CHECK([first[@"tweak"] isEqualToString:@"Foo"]);
    CHECK([first[@"process"] isEqualToString:segv[BurrowCrashLogProcess]]);
    CHECK([first[@"bundleIdentifier"] isEqualToString:@"com.apple.springboard"]);
    CHECK([first[@"incident"] isEqualToString:segv[BurrowCrashLogIncident]]);
    // The kept copy, by its file name, which burrowctl report writes out
    // whole; a name the log does not hold, or a path, gives nothing.
    CHECK([first[@"report"] isEqualToString:segv[BurrowCrashLogReport]]);
    NSString *kept = [log pathOfReportNamed:first[@"report"]];
    CHECK([[NSData dataWithContentsOfFile:kept]
        isEqual:[NSData dataWithContentsOfFile:[fixtures stringByAppendingPathComponent:@"segv.ips"]]]);
    CHECK([log pathOfReportNamed:@"none.ips"] == nil);
    CHECK([log pathOfReportNamed:@""] == nil);
    CHECK([log pathOfReportNamed:[@"../reports/" stringByAppendingString:first[@"report"]]] == nil);
    CHECK([log pathOfReportNamed:@"../crashes.plist"] == nil);
    CHECK([log pathOfReportNamed:@".."] == nil);
    CHECK([first[@"tweaks"] isEqual:(@[ @"Bar", @"Foo" ])]);
    CHECK([first[@"packages"][@"Foo"] isEqual:(@{ @"package" : @"com.example.foo", @"name" : @"Foo", @"version" : @"1.2" })]);
    CHECK([first[@"system"] isEqualToString:@"iPhone OS 16.3.1 (20D67)"]);
    CHECK([first[@"device"] isEqualToString:@"iPhone15,3"]);
    CHECK([first[@"reason"] isEqualToString:segv[BurrowCrashLogReason]]);
    CHECK([first[@"date"] isKindOfClass:[NSString class]]);
    CHECK([first[@"exception"][@"type"] isEqualToString:@"EXC_BAD_ACCESS"]);
    CHECK([first[@"exception"][@"signal"] isEqualToString:@"SIGSEGV"]);
    CHECK([first[@"exception"][@"subtype"] hasPrefix:@"KERN_INVALID_ADDRESS"]);
    CHECK(first[@"exception"][@"name"] == [NSNull null]);
    NSArray<NSDictionary *> *frames = first[@"frames"];
    CHECK(frames.count == 3);
    CHECK([frames.firstObject[@"image"] isEqualToString:@"Foo.dylib"]);
    CHECK([frames.firstObject[@"symbol"] isEqualToString:@"-[FooView layoutSubviews]"]);
    CHECK([frames.firstObject[@"symbolOffset"] isEqual:@16]);
    CHECK([frames.firstObject[@"offset"] isEqual:@16256]);
    for (NSDictionary *frame in frames) {
        CHECK(frame[@"image"] == [NSNull null] || ![frame[@"image"] containsString:@"/"]);
    }
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:crashes options:0 error:NULL];
    NSString *text = [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding];
    CHECK(text && ![text containsString:@"preboot"] && ![text containsString:@"TweakInject"]);
    CHECK(BurrowCrashJSONEntries(log, 1).count == 1);
    CHECK(BurrowCrashJSONEntries(log, 0).count == 0);

    // The crashes with no suspect come apart, in the same form, with a
    // null tweak and every tweak that was loaded.
    NSArray<NSDictionary *> *unsuspected = BurrowCrashJSONEntriesWithoutSuspect(log, 10);
    CHECK([NSJSONSerialization isValidJSONObject:unsuspected]);
    CHECK(unsuspected.count == (thrown[BurrowCrashLogTweak] ? 1u : 2u));
    NSDictionary *fault = unsuspected.lastObject;
    CHECK(fault[@"tweak"] == [NSNull null]);
    CHECK([fault[@"process"] isEqualToString:@"Example"]);
    CHECK([fault[@"bundleIdentifier"] isEqualToString:@"com.example.app"]);
    CHECK([fault[@"tweaks"] isKindOfClass:[NSArray class]]);
    CHECK([fault[@"reason"] hasPrefix:@"EXC_BAD_ACCESS (SIGSEGV) in Example"]);
    CHECK([fault[@"frames"] count] == 3);
    for (NSDictionary *entry in unsuspected) {
        CHECK(entry[@"tweak"] == [NSNull null]);
    }
    for (NSDictionary *entry in crashes) {
        CHECK([entry[@"tweak"] isKindOfClass:[NSString class]]);
    }
    CHECK(BurrowCrashJSONEntriesWithoutSuspect(log, 1).count == 1);
    CHECK(BurrowCrashJSONEntriesWithoutSuspect(log, 0).count == 0);

    // An uncaught exception gives where it was thrown, and its name and
    // message, cut to the limit.
    if (thrown[BurrowCrashLogTweak]) {
        NSDictionary *latest = crashes.firstObject;
        CHECK([latest[@"exception"][@"type"] isEqualToString:@"EXC_CRASH"]);
        CHECK([latest[@"frames"] count] == 7);
    }

    // Many frames are cut to the limit, and a long message too.
    NSData *data = [NSData dataWithContentsOfFile:[fixtures stringByAppendingPathComponent:@"segv.ips"]];
    NSString *whole = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSRange newline = [whole rangeOfString:@"\n"];
    NSMutableDictionary *body = [NSJSONSerialization
        JSONObjectWithData:[[whole substringFromIndex:NSMaxRange(newline)] dataUsingEncoding:NSUTF8StringEncoding]
                   options:NSJSONReadingMutableContainers
                     error:NULL];
    NSMutableDictionary *thread = body[@"threads"][[body[@"faultingThread"] unsignedIntegerValue]];
    NSMutableArray *many = [NSMutableArray array];
    for (NSUInteger i = 0; i < 60; i++) {
        [many addObject:[thread[@"frames"] firstObject]];
    }
    thread[@"frames"] = many;
    NSData *rebuilt = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    NSMutableData *ips = [[[whole substringToIndex:NSMaxRange(newline)] dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [ips appendData:rebuilt];
    BurrowCrashReport *deep = [BurrowCrashReport reportWithData:ips error:NULL];
    CHECK(deep != nil);
    NSDictionary *cut = BurrowCrashJSONEntry(segv, deep);
    CHECK([cut[@"frames"] count] == BurrowCrashJSONFrameLimit);

    // Clearing forgets every entry and deletes the copies, and only those.
    NSString *crash_dir = [scratch stringByAppendingPathComponent:@"crash-json"];
    NSString *kept_copy = [log pathOfReportInEntry:segv];
    CHECK([[NSFileManager defaultManager] fileExistsAtPath:kept_copy]);
    NSString *neighbour = [crash_dir stringByAppendingPathComponent:@"other.plist"];
    [[@"keep" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:neighbour atomically:YES];
    NSUInteger cleared = 0;
    NSError *clear_error = nil;
    CHECK([log clearEntries:&cleared error:&clear_error]);
    CHECK(cleared == 3);
    CHECK(log.entries.count == 0);
    CHECK(![[NSFileManager defaultManager] fileExistsAtPath:kept_copy]);
    CHECK([[NSFileManager defaultManager] fileExistsAtPath:neighbour]);
    CHECK(BurrowCrashJSONEntries(log, 10).count == 0);
    CHECK(BurrowCrashJSONEntriesWithoutSuspect(log, 10).count == 0);
    CHECK([log clearEntries:&cleared error:&clear_error] && cleared == 0);
    // A crash after the clear is logged as before.
    CHECK(record(log, fixtures, @"segv.ips") != nil);
    CHECK(log.entries.count == 1);
    // A log that was never written clears to nothing.
    BurrowCrashLog *empty = [[BurrowCrashLog alloc] initWithDirectory:[scratch stringByAppendingPathComponent:@"no-log"]
                                                             analyzer:analyzer
                                                             packages:nil];
    CHECK([empty clearEntries:&cleared error:NULL] && cleared == 0);

    // Without the copy of its report, an entry still gives what the log
    // knows.
    NSDictionary *bare = BurrowCrashJSONEntry(segv, nil);
    CHECK(bare[@"exception"] == [NSNull null] && [bare[@"frames"] count] == 0);
    CHECK([bare[@"tweak"] isEqualToString:@"Foo"]);
    CHECK([NSJSONSerialization isValidJSONObject:BurrowCrashJSONEntry(@{}, nil)]);
}

// The burrowd service: every report once, Safe Mode only from a date on.
static void test_service(NSString *fixtures, NSString *dpkg, NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *reports = [scratch stringByAppendingPathComponent:@"service-reports"];
    [files createDirectoryAtPath:reports withIntermediateDirectories:YES attributes:nil error:NULL];
    // Copies keep the fixture's date; the system writes a report as the
    // crash happens.
    void (^add)(NSString *) = ^(NSString *name) {
        NSString *copy = [reports stringByAppendingPathComponent:name];
        [files copyItemAtPath:[fixtures stringByAppendingPathComponent:name] toPath:copy error:NULL];
        [files setAttributes:@{ NSFileModificationDate : [NSDate date] } ofItemAtPath:copy error:NULL];
    };
    for (NSString *name in @[ @"segv.ips", @"exception.ips", @"app-fault.ips", @"no-tweaks.ips", @"hang.ips",
                              @"malformed.ips" ]) {
        add(name);
    }
    // A broken report that has not changed for a while is given up on.
    [files setAttributes:@{ NSFileModificationDate : [NSDate dateWithTimeIntervalSinceNow:-3600] }
            ofItemAtPath:[reports stringByAppendingPathComponent:@"malformed.ips"]
                   error:NULL];

    // A directory this process may not read, as the system's crash reports
    // are to a program in RootHide's sandbox. Root reads it anyway.
    NSString *closed = [scratch stringByAppendingPathComponent:@"closed-reports"];
    NSString *missing = [scratch stringByAppendingPathComponent:@"no-such-directory"];
    [files createDirectoryAtPath:closed withIntermediateDirectories:YES attributes:nil error:NULL];
    chmod(closed.fileSystemRepresentation, 0);

    BurrowServicePaths *paths = [[BurrowServicePaths alloc] init];
    paths.reportDirectories = @[ reports, missing, closed ];
    paths.tweakDirectories = @[ @"/var/jb/usr/lib/TweakInject", [RealRoot stringByAppendingString:@"/usr/lib/TweakInject"] ];
    CHECK([paths.filterDirectory isEqualToString:@"/var/jb/usr/lib/TweakInject"]);
    // The filters of the tweaks installed on a test device would name them
    // in reports that have none, so the filters come from a directory of
    // the test's own.
    NSString *filters = [scratch stringByAppendingPathComponent:@"service-filters"];
    [files createDirectoryAtPath:filters withIntermediateDirectories:YES attributes:nil error:NULL];
    paths.filterDirectory = filters;
    paths.jailbreakRoots = @[ @"/var/jb", RealRoot ];
    paths.dpkgDirectory = dpkg;
    paths.settingsPath = [scratch stringByAppendingPathComponent:@"service-loader.plist"];
    paths.safeModeStatePath = [scratch stringByAppendingPathComponent:@"service-safe-mode.plist"];
    paths.crashLogDirectory = [scratch stringByAppendingPathComponent:@"service-crashes"];
    BurrowService *service = [[BurrowService alloc] initWithPaths:paths];

    // Safe Mode off: the crashes are logged, the settings stay untouched.
    CHECK([service scan] == 3);
    CHECK([service scan] == 0);
    CHECK(![files fileExistsAtPath:paths.settingsPath]);
    NSDictionary *directories = service.statistics[@"Directories"];
    CHECK([directories[reports] integerValue] == 6);
    CHECK([directories[missing] integerValue] == BurrowReportDirectoryMissing);
    if (geteuid() != 0) {
        CHECK([directories[closed] integerValue] == BurrowReportDirectoryUnreadable);
    }
    chmod(closed.fileSystemRepresentation, 0755);

    // Safe Mode on from a date: only later crashes count, and the third of
    // the same crash turns its suspect's package off.
    service.safeModeSince = fixture(fixtures, @"exception.ips").date;
    add(@"exception-reason.ips");
    CHECK([service scan] == 1);
    CHECK(![files fileExistsAtPath:paths.settingsPath]);
    repeat_fixture(fixtures, @"exception-reason.ips", reports, 60, @{});
    repeat_fixture(fixtures, @"exception-reason.ips", reports, 200, @{});
    CHECK([service scan] == 2);
    NSDictionary *settings = read_plist(paths.settingsPath);
    CHECK([settings[@"DisabledInProcesses"] isEqual:(@{ @"com.example.other" : @[ @"Foo" ] })]);
    NSDictionary *event = [[BurrowSafeMode alloc] initWithAnalyzer:[[BurrowCrashAnalyzer alloc] initWithTweakDirectories:@[]
                                                                                                         jailbreakRoots:@[]]
                                                      settingsPath:paths.settingsPath
                                                         statePath:paths.safeModeStatePath]
                              .events.lastObject;
    CHECK([event[BurrowSafeModeEventPackage] isEqualToString:@"com.example.foo"]);

    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc] initWithTweakDirectories:@[] jailbreakRoots:@[]];
    NSArray *entries = [[BurrowCrashLog alloc] initWithDirectory:paths.crashLogDirectory analyzer:analyzer packages:nil].entries;
    CHECK(entries.count == 6);
    NSUInteger springboard = [entries indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger position, BOOL *stop) {
        (void)position;
        (void)stop;
        return [entry[BurrowCrashLogBundleIdentifier] isEqual:@"com.apple.springboard"];
    }];
    CHECK(springboard != NSNotFound &&
          [entries[springboard][BurrowCrashLogPackages][@"Foo"][BurrowPackageVersion] isEqualToString:@"1.2"]);

    // Reports read long after they were written, as after an update of
    // Burrow, are logged, but Safe Mode does not count them. The same crash
    // loop read as it happens turns every tweak off.
    for (NSNumber *later in @[ @0, @40, @70 ]) {
        NSString *stale = repeat_fixture(fixtures, @"loop1.ips", reports, later.doubleValue, @{});
        [files setAttributes:@{ NSFileModificationDate : [NSDate dateWithTimeIntervalSinceNow:-3600] }
                ofItemAtPath:[reports stringByAppendingPathComponent:stale]
                       error:NULL];
    }
    CHECK([service scan] == 3);
    CHECK(read_plist(paths.settingsPath)[@"DisabledInProcesses"][@"backboardd"] == nil);
    for (NSNumber *later in @[ @600, @640, @670 ]) {
        repeat_fixture(fixtures, @"loop1.ips", reports, later.doubleValue, @{});
    }
    CHECK([service scan] == 3);
    CHECK([read_plist(paths.settingsPath)[@"DisabledInProcesses"][@"backboardd"] isEqual:@[ @"*" ]]);

    // A tweak with no code on the stack is named from its filter, read from
    // the filter directory.
    [[NSData data] writeToFile:[filters stringByAppendingPathComponent:@"Quiet.dylib"] atomically:YES];
    write_plist(@{ @"Filter" : @{ @"Executables" : @[ @"Example" ] } },
                [filters stringByAppendingPathComponent:@"Quiet.plist"]);
    repeat_fixture(fixtures, @"no-tweaks.ips", reports, 900, @{});
    CHECK([service scan] == 1);
    entries = [[BurrowCrashLog alloc] initWithDirectory:paths.crashLogDirectory analyzer:analyzer packages:nil].entries;
    NSUInteger quiet = [entries indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger position, BOOL *stop) {
        (void)position;
        (void)stop;
        return [entry[BurrowCrashLogTweaks] containsObject:@"Quiet"];
    }];
    CHECK(quiet != NSNotFound && [entries[quiet][BurrowCrashLogProcess] isEqualToString:@"Example"]);

    // Burrow's own tests crash programs through the tests' build of the
    // loader and handle the reports themselves: burrowd leaves them out of
    // the crash log and Safe Mode, three times in a row. The same crash
    // through the installed loader is logged.
    NSDictionary *before = read_plist(paths.settingsPath);
    NSDictionary *testing = @{ @"BurrowLoader.dylib" : @"BurrowLoaderTesting.dylib" };
    for (NSNumber *later in @[ @1000, @1010, @1020 ]) {
        repeat_fixture(fixtures, @"load-crash.ips", reports, later.doubleValue, testing);
    }
    CHECK([service scan] == 0);
    CHECK([read_plist(paths.settingsPath) isEqual:before]);
    NSUInteger logged = [[BurrowCrashLog alloc] initWithDirectory:paths.crashLogDirectory analyzer:analyzer packages:nil]
                            .entries.count;
    CHECK(logged == entries.count);
    repeat_fixture(fixtures, @"load-crash.ips", reports, 1100, @{});
    CHECK([service scan] == 1);
    CHECK([[BurrowCrashLog alloc] initWithDirectory:paths.crashLogDirectory analyzer:analyzer packages:nil].entries.count ==
          logged + 1);
}

// The fixture's report with some text replaced.
static BurrowCrashReport *variant(NSString *fixtures, NSString *name, NSDictionary<NSString *, NSString *> *changes) {
    NSMutableString *text = [[NSString stringWithContentsOfFile:[fixtures stringByAppendingPathComponent:name]
                                                       encoding:NSUTF8StringEncoding
                                                          error:NULL] mutableCopy];
    for (NSString *original in changes) {
        CHECK([text rangeOfString:original].location != NSNotFound);
        [text replaceOccurrencesOfString:original withString:changes[original] options:0 range:NSMakeRange(0, text.length)];
    }
    return [BurrowCrashReport reportWithData:[text dataUsingEncoding:NSUTF8StringEncoding] error:NULL];
}

// SpringBoard sent SIGSEGV on purpose, by another process, as killall does,
// or by itself with kill(), as a Safe Mode button in Control Center does: a
// request for ElleKit's safe mode, which the service hands to burrowd and
// neither logs nor counts as a crash.
static void test_springboard_safe_mode_request(NSString *fixtures, NSString *dpkg, NSString *scratch) {
    BurrowCrashReport *request = fixture(fixtures, @"springboard-safe-mode.ips");
    CHECK([request.terminatingProcess isEqualToString:@"killall"]);
    CHECK([request.terminatingPID isEqualToNumber:@1234]);
    CHECK([request.pid isEqualToNumber:@4321]);
    CHECK(request.isSpringBoardSafeModeRequest);
    // A fault, another signal or another process are crashes.
    CHECK(!fixture(fixtures, @"guard-springboard-1.ips").isSpringBoardSafeModeRequest);
    CHECK(!variant(fixtures, @"springboard-safe-mode.ips", @{ @"\"signal\": \"SIGSEGV\"" : @"\"signal\": \"SIGABRT\"" })
               .isSpringBoardSafeModeRequest);
    CHECK(!variant(fixtures, @"springboard-safe-mode.ips", @{
               @"\"type\": \"EXC_CRASH\"" : @"\"type\": \"EXC_BAD_ACCESS\"",
           }).isSpringBoardSafeModeRequest);
    CHECK(!variant(fixtures, @"springboard-safe-mode.ips", @{
               @"\"procName\": \"SpringBoard\"" : @"\"procName\": \"Example\"",
               @"com.apple.springboard" : @"com.example.app",
               @"\"name\":\"SpringBoard\"" : @"\"name\":\"Example\"",
               @"\"app_name\":\"SpringBoard\"" : @"\"app_name\":\"Example\"",
           }).isSpringBoardSafeModeRequest);
    // Without the sender's number, its name, when it is not SpringBoard's.
    CHECK(variant(fixtures, @"springboard-safe-mode.ips", @{ @",\n    \"byPid\": 1234" : @"" })
              .isSpringBoardSafeModeRequest);
    // A report that names no sender is a crash.
    CHECK(!variant(fixtures, @"springboard-safe-mode.ips", @{
               @",\n    \"byProc\": \"killall\",\n    \"byPid\": 1234" : @"",
           }).isSpringBoardSafeModeRequest);
    // SpringBoard sending it itself, but not with kill() on top of the
    // crashed thread, as a crash reporter raising a fault's signal again
    // does, is a crash.
    CHECK(!variant(fixtures, @"springboard-safe-mode.ips", @{ @"\"byPid\": 1234" : @"\"byPid\": 4321" })
               .isSpringBoardSafeModeRequest);
    CHECK(!variant(fixtures, @"springboard-safe-mode.ips", @{
               @",\n    \"byPid\": 1234" : @"",
               @"\"byProc\": \"killall\"" : @"\"byProc\": \"SpringBoard\"",
           }).isSpringBoardSafeModeRequest);

    // A Safe Mode button in Control Center: SpringBoard called kill() on
    // itself from a block on its main queue, as PowerSelector's report on
    // iOS 26.0 shows.
    BurrowCrashReport *itself = fixture(fixtures, @"springboard-safe-mode-itself.ips");
    CHECK([itself.terminatingProcess isEqualToString:@"SpringBoard"]);
    CHECK([itself.terminatingPID isEqualToNumber:itself.pid]);
    CHECK([itself.crashedThreadFrames.firstObject.symbol isEqualToString:@"__kill"]);
    CHECK(itself.isSpringBoardSafeModeRequest);
    CHECK(variant(fixtures, @"springboard-safe-mode-itself.ips", @{ @",\n    \"byPid\": 4321" : @"" })
              .isSpringBoardSafeModeRequest);
    // raise(), a kill() in a signal handler, a __kill of another library, a
    // fault, or no sender: crashes.
    CHECK(!variant(fixtures, @"springboard-safe-mode-itself.ips", @{ @"\"symbol\": \"__kill\"" : @"\"symbol\": \"__pthread_kill\"" })
               .isSpringBoardSafeModeRequest);
    CHECK(!variant(fixtures, @"springboard-safe-mode-itself.ips", @{
               @"\"imageOffset\": 256,\n          \"imageIndex\": 1" :
                   @"\"imageOffset\": 256,\n          \"symbol\": \"_sigtramp\",\n          \"imageIndex\": 1",
           }).isSpringBoardSafeModeRequest);
    CHECK(!variant(fixtures, @"springboard-safe-mode-itself.ips", @{ @"\"imageIndex\": 2" : @"\"imageIndex\": 0" })
               .isSpringBoardSafeModeRequest);
    CHECK(!variant(fixtures, @"springboard-safe-mode-itself.ips", @{
               @"\"type\": \"EXC_CRASH\"" : @"\"type\": \"EXC_BAD_ACCESS\"",
           }).isSpringBoardSafeModeRequest);
    CHECK(!variant(fixtures, @"springboard-safe-mode-itself.ips", @{
               @",\n    \"byProc\": \"SpringBoard\",\n    \"byPid\": 4321" : @"",
           }).isSpringBoardSafeModeRequest);

    NSFileManager *files = [NSFileManager defaultManager];
    NSString *reports = [scratch stringByAppendingPathComponent:@"request-reports"];
    [files createDirectoryAtPath:reports withIntermediateDirectories:YES attributes:nil error:NULL];
    BurrowServicePaths *paths = [[BurrowServicePaths alloc] init];
    paths.reportDirectories = @[ reports ];
    paths.tweakDirectories = @[ @"/var/jb/usr/lib/TweakInject" ];
    paths.jailbreakRoots = @[ @"/var/jb", RealRoot ];
    paths.dpkgDirectory = dpkg;
    paths.settingsPath = [scratch stringByAppendingPathComponent:@"request-loader.plist"];
    paths.safeModeStatePath = [scratch stringByAppendingPathComponent:@"request-safe-mode.plist"];
    paths.crashLogDirectory = [scratch stringByAppendingPathComponent:@"request-crashes"];
    BurrowService *service = [[BurrowService alloc] initWithPaths:paths];
    NSDate *since = [request.date dateByAddingTimeInterval:-60];
    service.safeModeSince = since;
    service.guardSince = since;
    service.guardTrialUntil = [since dateByAddingTimeInterval:3600];
    // Written now, as the system writes a report.
    void (^add)(NSString *, NSDate *, NSString *) = ^(NSString *name, NSDate *written, NSString *from) {
        NSString *copy = [reports stringByAppendingPathComponent:name];
        [files copyItemAtPath:[fixtures stringByAppendingPathComponent:from] toPath:copy error:NULL];
        [files setAttributes:@{ NSFileModificationDate : written } ofItemAtPath:copy error:NULL];
    };
    add(@"request-1.ips", [NSDate date], @"springboard-safe-mode.ips");
    CHECK([service scan] == 0);
    CHECK([service.springBoardSafeModeRequest isEqualToString:@"SpringBoard was sent SIGSEGV by killall"]);
    CHECK([service.statistics[@"Crashes"] integerValue] == 0);
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc] initWithTweakDirectories:@[] jailbreakRoots:@[]];
    CHECK([[BurrowCrashLog alloc] initWithDirectory:paths.crashLogDirectory analyzer:analyzer packages:nil].entries.count ==
          0);
    [service resetSpringBoardSafeModeRequest];
    CHECK(service.springBoardSafeModeRequest == nil);
    // burrowd's own restart of SpringBoard is no crash either.
    BurrowCrashReport *restart = variant(fixtures, @"springboard-safe-mode.ips", @{
        @"\"byProc\": \"killall\"" : @"\"byProc\": \"burrowd\"",
        @"\"signal\": \"SIGSEGV\"" : @"\"signal\": \"SIGKILL\"",
    });
    CHECK(restart.isEndedByBurrowd && !restart.isSpringBoardSafeModeRequest);
    CHECK(!request.isEndedByBurrowd && !fixture(fixtures, @"guard-springboard-1.ips").isEndedByBurrowd);
    NSString *restartText = [[NSString stringWithContentsOfFile:[fixtures stringByAppendingPathComponent:@"springboard-safe-mode.ips"]
                                                       encoding:NSUTF8StringEncoding
                                                          error:NULL]
        stringByReplacingOccurrencesOfString:@"\"byProc\": \"killall\""
                                  withString:@"\"byProc\": \"burrowd\""];
    restartText = [restartText stringByReplacingOccurrencesOfString:@"\"signal\": \"SIGSEGV\""
                                                         withString:@"\"signal\": \"SIGKILL\""];
    NSString *restartCopy = [reports stringByAppendingPathComponent:@"restart.ips"];
    [restartText writeToFile:restartCopy atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [service scan];
    CHECK(service.springBoardSafeModeRequest == nil);
    CHECK([service.statistics[@"Crashes"] integerValue] == 0);
    CHECK(service.guardReason == nil);

    // A press of a Safe Mode button in the trial is no second SpringBoard
    // crash.
    add(@"request-2.ips", [NSDate date], @"springboard-safe-mode-itself.ips");
    [service scan];
    CHECK([service.springBoardSafeModeRequest
        isEqualToString:@"SpringBoard sent itself SIGSEGV, as a Safe Mode button in Control Center does"]);
    CHECK([service.statistics[@"Crashes"] integerValue] == 0);
    CHECK(service.guardReason == nil);
    [service resetSpringBoardSafeModeRequest];
    // An old report, as burrowd finds when it starts, asks for nothing.
    add(@"request-3.ips", [NSDate dateWithTimeIntervalSinceNow:-3600], @"springboard-safe-mode-itself.ips");
    [service scan];
    CHECK(service.springBoardSafeModeRequest == nil);
}

// The guard: SpringBoard crashing twice in the trial, or any crash inside
// Burrow's loader, and only after Burrow's loader took over.
static void test_guard(NSString *fixtures, NSString *dpkg, NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *reports = [scratch stringByAppendingPathComponent:@"guard-reports"];
    [files createDirectoryAtPath:reports withIntermediateDirectories:YES attributes:nil error:NULL];
    void (^add)(NSString *) = ^(NSString *name) {
        [files copyItemAtPath:[fixtures stringByAppendingPathComponent:name]
                       toPath:[reports stringByAppendingPathComponent:name]
                        error:NULL];
    };
    BurrowServicePaths *paths = [[BurrowServicePaths alloc] init];
    paths.reportDirectories = @[ reports ];
    paths.tweakDirectories = @[ @"/var/jb/usr/lib/TweakInject" ];
    paths.jailbreakRoots = @[ @"/var/jb", RealRoot ];
    paths.dpkgDirectory = dpkg;
    paths.settingsPath = [scratch stringByAppendingPathComponent:@"guard-loader.plist"];
    paths.safeModeStatePath = [scratch stringByAppendingPathComponent:@"guard-safe-mode.plist"];
    paths.crashLogDirectory = [scratch stringByAppendingPathComponent:@"guard-crashes"];

    NSDate *switched = [fixture(fixtures, @"guard-springboard-1.ips").date dateByAddingTimeInterval:-60];
    BurrowService *service = [[BurrowService alloc] initWithPaths:paths];
    service.guardSince = switched;
    service.guardTrialUntil = [switched dateByAddingTimeInterval:15 * 60];
    add(@"guard-springboard-1.ips");
    [service scan];
    CHECK(service.guardReason == nil);
    add(@"guard-springboard-2.ips");
    [service scan];
    CHECK([service.guardReason isEqualToString:@"SpringBoard crashed 2 times soon after Burrow started loading the tweaks"]);
    [service resetGuard];
    CHECK(service.guardReason == nil);
    add(@"guard-loader.ips");
    [service scan];
    CHECK([service.guardReason isEqualToString:@"Preferences crashed inside Burrow's loader"]);
    // A crash with a suspect is the tweak's, even with Burrow's loader
    // on the stack: Safe Mode handles it, and the guard does not go back.
    [service resetGuard];
    add(@"load-crash.ips");
    [service scan];
    CHECK(service.guardReason == nil);

    // Crashes from before Burrow's loader took over do not count.
    BurrowService *later = [[BurrowService alloc] initWithPaths:paths];
    later.guardSince = [switched dateByAddingTimeInterval:3600];
    later.guardTrialUntil = [later.guardSince dateByAddingTimeInterval:15 * 60];
    [later scan];
    CHECK(later.guardReason == nil);
}

// The engine's guard: the same reports, and crashes inside Burrow's engine
// or outside any image.
static void test_engine_guard(NSString *fixtures, NSString *dpkg, NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSDate *switched = [fixture(fixtures, @"guard-springboard-1.ips").date dateByAddingTimeInterval:-60];
    // A service reading its own copy of the given reports, with the engine's
    // trial ending trial seconds after the switch.
    BurrowService * (^service_for)(NSString *, NSArray<NSString *> *, NSTimeInterval) =
        ^(NSString *name, NSArray<NSString *> *names, NSTimeInterval trial) {
            NSString *reports = [scratch stringByAppendingPathComponent:name];
            [files createDirectoryAtPath:reports withIntermediateDirectories:YES attributes:nil error:NULL];
            for (NSString *report in names) {
                [files copyItemAtPath:[fixtures stringByAppendingPathComponent:report]
                               toPath:[reports stringByAppendingPathComponent:report]
                                error:NULL];
            }
            NSString *state = [scratch stringByAppendingPathComponent:[name stringByAppendingString:@"-state"]];
            BurrowServicePaths *paths = [[BurrowServicePaths alloc] init];
            paths.reportDirectories = @[ reports ];
            paths.tweakDirectories = @[ @"/var/jb/usr/lib/TweakInject" ];
            paths.jailbreakRoots = @[ @"/var/jb", RealRoot ];
            paths.dpkgDirectory = dpkg;
            paths.settingsPath = [state stringByAppendingString:@"-loader.plist"];
            paths.safeModeStatePath = [state stringByAppendingString:@"-safe-mode.plist"];
            paths.crashLogDirectory = [state stringByAppendingString:@"-crashes"];
            BurrowService *service = [[BurrowService alloc] initWithPaths:paths];
            service.engineGuardSince = switched;
            service.engineTrialUntil = [switched dateByAddingTimeInterval:trial];
            return service;
        };

    BurrowService *springboard =
        service_for(@"engine-springboard", @[ @"guard-springboard-1.ips", @"guard-springboard-2.ips" ], 15 * 60);
    [springboard scan];
    CHECK([springboard.engineGuardReason
        isEqualToString:@"SpringBoard crashed 2 times soon after Burrow started loading the tweaks"]);
    CHECK(springboard.guardReason == nil);
    [springboard resetEngineGuard];
    CHECK(springboard.engineGuardReason == nil);

    BurrowService *inside = service_for(@"engine-inside", @[ @"engine-crash.ips" ], 0);
    [inside scan];
    CHECK([inside.engineGuardReason isEqualToString:@"Preferences crashed inside Burrow's hooking engine"]);

    BurrowService *outside = service_for(@"engine-outside", @[ @"trampoline-crash.ips" ], 15 * 60);
    [outside scan];
    CHECK([outside.engineGuardReason
        isEqualToString:@"Preferences crashed outside any image, as in a hook's trampoline, soon after Burrow "
                        @"started loading the tweaks"]);
    // After the trial, a crash outside any image does not count.
    BurrowService *after = service_for(@"engine-after", @[ @"trampoline-crash.ips" ], 60);
    [after scan];
    CHECK(after.engineGuardReason == nil);
}

// A thin 64-bit Mach-O library with the given cpusubtype and load
// commands, each a command number and its string.
static NSData *macho_library(uint32_t subtype, NSArray<NSArray *> *commands) {
    NSMutableData *body = [NSMutableData data];
    for (NSArray *command in commands) {
        uint32_t cmd = [command[0] unsignedIntValue];
        const char *text = [command[1] UTF8String];
        uint32_t fixed = cmd == LC_RPATH ? sizeof(struct rpath_command) : sizeof(struct dylib_command);
        uint32_t size = (uint32_t)((fixed + strlen(text) + 1 + 7) & ~(size_t)7);
        NSMutableData *one = [NSMutableData dataWithLength:size];
        uint32_t words[3] = { cmd, size, fixed };
        memcpy(one.mutableBytes, words, sizeof words);
        memcpy((char *)one.mutableBytes + fixed, text, strlen(text));
        [body appendData:one];
    }
    struct mach_header_64 header = { MH_MAGIC_64, CPU_TYPE_ARM64, (cpu_subtype_t)subtype, MH_DYLIB,
                                     (uint32_t)commands.count, (uint32_t)body.length, 0, 0 };
    NSMutableData *data = [NSMutableData dataWithBytes:&header length:sizeof header];
    [data appendData:body];
    return data;
}

// A thin arm64 library that imports malloc from libSystem and two hooking
// functions from CydiaSubstrate, through its symbol table.
static NSData *macho_importer(void) {
    const char *libraries[] = { "/usr/lib/libSystem.B.dylib", "@rpath/CydiaSubstrate.framework/CydiaSubstrate" };
    NSMutableData *commands = [NSMutableData data];
    for (int i = 0; i < 2; i++) {
        uint32_t size = (uint32_t)((sizeof(struct dylib_command) + strlen(libraries[i]) + 1 + 7) & ~(size_t)7);
        NSMutableData *command = [NSMutableData dataWithLength:size];
        uint32_t words[3] = { LC_LOAD_DYLIB, size, sizeof(struct dylib_command) };
        memcpy(command.mutableBytes, words, sizeof words);
        memcpy((char *)command.mutableBytes + sizeof(struct dylib_command), libraries[i], strlen(libraries[i]));
        [commands appendData:command];
    }
    static const char strings[] = "\0_MSHookFunction\0_malloc\0_MSHookMessageEx\0";
    uint32_t start = (uint32_t)(sizeof(struct mach_header_64) + commands.length + sizeof(struct symtab_command));
    struct symtab_command symtab = { LC_SYMTAB, sizeof symtab, start, 3,
                                     start + 3 * (uint32_t)sizeof(struct nlist_64), sizeof strings };
    [commands appendBytes:&symtab length:sizeof symtab];
    struct nlist_64 symbols[3] = {
        { .n_un.n_strx = 1, .n_type = N_UNDF | N_EXT, .n_desc = 2 << 8 },
        { .n_un.n_strx = 17, .n_type = N_UNDF | N_EXT, .n_desc = 1 << 8 },
        { .n_un.n_strx = 25, .n_type = N_UNDF | N_EXT, .n_desc = 2 << 8 },
    };
    struct mach_header_64 header = { MH_MAGIC_64, CPU_TYPE_ARM64, 0, MH_DYLIB, 3, (uint32_t)commands.length, 0, 0 };
    NSMutableData *data = [NSMutableData dataWithBytes:&header length:sizeof header];
    [data appendData:commands];
    [data appendBytes:symbols length:sizeof symbols];
    [data appendBytes:strings length:sizeof strings];
    return data;
}

// A crash with no tweak code on any stack, as reports from iOS 15 and later
// list only the images on the threads' stacks: the tweaks the loader surely
// loaded are found by their filters, and Safe Mode counts the crash.
static void test_tweak_filters(NSString *fixtures, NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *root = [scratch stringByAppendingPathComponent:@"filters-root"];
    NSString *tweaks = [root stringByAppendingPathComponent:@"var/jb/usr/lib/TweakInject"];
    NSString *app = [root stringByAppendingPathComponent:@"Applications/Preferences.app"];
    NSString *kit = [root stringByAppendingPathComponent:@"System/Library/Frameworks/ExampleKit.framework"];
    NSString *listed = [root stringByAppendingPathComponent:@"System/Library/PrivateFrameworks/Preferences.framework"];
    for (NSString *directory in @[ tweaks, app, kit, listed ]) {
        [files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    // The executable loads ExampleKit directly; the report lists the
    // Preferences framework, which is on the crashed thread.
    CHECK([macho_library(0, @[
        @[ @(LC_LOAD_DYLIB), [kit stringByAppendingPathComponent:@"ExampleKit"] ],
        @[ @(LC_LOAD_WEAK_DYLIB), @"/System/Library/Frameworks/Missing.framework/Missing" ],
        @[ @(LC_LOAD_DYLIB), @"@rpath/Private.framework/Private" ],
    ]) writeToFile:[app stringByAppendingPathComponent:@"Preferences"] atomically:YES]);
    write_plist(@{ @"CFBundleIdentifier" : @"com.example.kit" }, [kit stringByAppendingPathComponent:@"Info.plist"]);
    write_plist(@{ @"CFBundleIdentifier" : @"com.example.preferences-framework" },
                [listed stringByAppendingPathComponent:@"Info.plist"]);
    CHECK([BurrowLinkedLibraries([app stringByAppendingPathComponent:@"Preferences"]) isEqual:(@[
        [kit stringByAppendingPathComponent:@"ExampleKit"], @"/System/Library/Frameworks/Missing.framework/Missing",
        @"@rpath/Private.framework/Private"
    ])]);

    NSDictionary<NSString *, NSDictionary *> *lists = @{
        @"ByBundle" : @{ @"Filter" : @{ @"Bundles" : @[ @"com.apple.Preferences" ] } },
        @"ByExecutable" : @{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ] } },
        @"ByLinkedFramework" : @{ @"Filter" : @{ @"Bundles" : @[ @"com.example.kit" ] } },
        @"ByListedImage" : @{ @"Filter" : @{ @"Bundles" : @[ @"com.example.preferences-framework" ] } },
        @"InLowerCase" : @{ @"Filter" : @{ @"Bundles" : @[ @"Com.Example.Kit" ] } },
        @"OldEnough" : @{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ], @"CoreFoundationVersion" : @[ @0 ] } },
        @"TooNew" : @{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ], @"CoreFoundationVersion" : @[ @1e9 ] } },
        @"TwoBounds" : @{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ], @"CoreFoundationVersion" : @[ @0, @1e9 ] } },
        @"ByClass" : @{ @"Filter" : @{ @"Classes" : @[ @"PSTableCell" ] } },
        @"Elsewhere" : @{ @"Filter" : @{ @"Bundles" : @[ @"com.apple.springboard" ], @"Executables" : @[ @"SpringBoard" ] } },
        @"OffHere" : @{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ] } },
        @"OffByName" : @{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ] } },
        @"OffEverywhere" : @{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ] } },
        @"Manager" : @{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ] }, @"IsTweakManager" : @YES },
        @"NoFilter" : @{ @"Bundles" : @[ @"com.apple.Preferences" ] },
    };
    for (NSString *name in lists) {
        [[NSData data] writeToFile:[tweaks stringByAppendingPathComponent:[name stringByAppendingString:@".dylib"]]
                        atomically:YES];
        write_plist(lists[name], [tweaks stringByAppendingPathComponent:[name stringByAppendingString:@".plist"]]);
    }
    // A filter with no tweak beside it.
    write_plist(@{ @"Filter" : @{ @"Executables" : @[ @"Preferences" ] } },
                [tweaks stringByAppendingPathComponent:@"Orphan.plist"]);
    NSString *settings = [root stringByAppendingPathComponent:@"loader.plist"];
    write_plist(@{
        @"DisabledTweaks" : @[ @"OffEverywhere" ],
        @"DisabledInProcesses" : @{ @"com.apple.Preferences" : @[ @"OffHere" ], @"Preferences" : @[ @"OffByName" ] }
    },
                settings);

    NSString *reports = [scratch stringByAppendingPathComponent:@"filters-reports"];
    NSDictionary *here = @{ @"/ROOT" : root };
    NSString *first = repeat_fixture(fixtures, @"stackless.ips", reports, 0, here);
    BurrowCrashReport *report = fixture(reports, first);
    NSArray *expected =
        @[ @"ByBundle", @"ByExecutable", @"ByLinkedFramework", @"ByListedImage", @"InLowerCase", @"Manager", @"OldEnough" ];
    BurrowTweakFilters *filters = [[BurrowTweakFilters alloc] initWithTweakDirectory:tweaks settingsPath:settings];
    CHECK([[filters tweaksLoadedInReport:report] isEqual:expected]);
    CHECK([[filters pathOfTweak:@"ByBundle"] isEqualToString:[tweaks stringByAppendingPathComponent:@"ByBundle.dylib"]]);
    // Without settings nothing is turned off; settings that cannot be read
    // make the loader load nothing.
    NSArray *all = [[[[BurrowTweakFilters alloc] initWithTweakDirectory:tweaks
                                                           settingsPath:[root stringByAppendingPathComponent:@"none.plist"]]
        tweaksLoadedInReport:report] copy];
    CHECK(all.count == expected.count + 3 && [all containsObject:@"OffHere"] && [all containsObject:@"OffByName"] &&
          [all containsObject:@"OffEverywhere"]);
    NSString *broken = [root stringByAppendingPathComponent:@"broken.plist"];
    write_plist(@{ @"DisabledTweaks" : @"OffEverywhere" }, broken);
    CHECK([[[BurrowTweakFilters alloc] initWithTweakDirectory:tweaks settingsPath:broken] tweaksLoadedInReport:report]
              .count == 0);
    // A tweak manager is loaded only with another tweak.
    NSString *alone = [root stringByAppendingPathComponent:@"ManagerOnly"];
    [files createDirectoryAtPath:alone withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *name in @[ @"Manager", @"ByClass" ]) {
        for (NSString *extension in @[ @"dylib", @"plist" ]) {
            NSString *file = [name stringByAppendingPathExtension:extension];
            [files copyItemAtPath:[tweaks stringByAppendingPathComponent:file]
                           toPath:[alone stringByAppendingPathComponent:file]
                            error:NULL];
        }
    }
    CHECK([[[BurrowTweakFilters alloc] initWithTweakDirectory:alone settingsPath:settings] tweaksLoadedInReport:report]
              .count == 0);

    // The analyzer: no tweak without the filters, as before; with them, the
    // tweaks and no suspect.
    BurrowCrashAnalyzer *analyzer =
        [[BurrowCrashAnalyzer alloc] initWithTweakDirectories:@[ tweaks ]
                                               jailbreakRoots:@[ [root stringByAppendingPathComponent:@"var/jb"] ]];
    CHECK([analyzer analyzeReport:report].tweaks.count == 0);
    analyzer.filters = filters;
    BurrowCrashAnalysis *analysis = [analyzer analyzeReport:report];
    CHECK([analysis.tweaks isEqual:expected]);
    CHECK(analysis.culprit == nil);
    CHECK([analysis.tweakPaths[@"ByExecutable"]
        isEqualToString:[tweaks stringByAppendingPathComponent:@"ByExecutable.dylib"]]);
    CHECK([analysis.reason
        isEqualToString:@"EXC_BAD_ACCESS (SIGSEGV) in Preferences (-[PSTableCell refreshCellContentsWithSpecifier:] + 624)"]);

    // Safe Mode: three such crashes within two minutes turn every tweak off
    // in Settings. After that no tweak is loaded there, and a crash is left
    // alone.
    BurrowSafeMode *safe_mode =
        [[BurrowSafeMode alloc] initWithAnalyzer:analyzer
                                    settingsPath:settings
                                       statePath:[root stringByAppendingPathComponent:@"safe-mode.plist"]];
    NSDictionary *event = nil;
    CHECK(handle(safe_mode, reports, first, &event) == BurrowSafeModeNoCulprit);
    CHECK(handle(safe_mode, reports, repeat_fixture(fixtures, @"stackless.ips", reports, 16, here), &event) ==
          BurrowSafeModeNoCulprit);
    CHECK(handle(safe_mode, reports, repeat_fixture(fixtures, @"stackless.ips", reports, 34, here), &event) ==
          BurrowSafeModeTurnedOffAll);
    CHECK([event[BurrowSafeModeEventProcess] isEqualToString:@"com.apple.Preferences"]);
    CHECK([event[BurrowSafeModeEventReason]
        isEqualToString:@"crashed 3 times within 120 seconds, and no tweak was suspected"]);
    CHECK([read_plist(settings)[@"DisabledInProcesses"][@"com.apple.Preferences"] containsObject:@"*"]);
    CHECK([filters tweaksLoadedInReport:report].count == 0);
    CHECK(handle(safe_mode, reports, repeat_fixture(fixtures, @"stackless.ips", reports, 50, here), &event) ==
          BurrowSafeModeIgnored);
}

// Reading what a process has loaded, on this very process, and reading
// arm64e ABIs, linked libraries and imports from Mach-O headers.
static void test_inspect(NSString *scratch) {
    NSString *importer = [scratch stringByAppendingPathComponent:@"Importer.dylib"];
    [macho_importer() writeToFile:importer atomically:YES];
    NSDictionary *imports = BurrowImportedSymbols(importer, @[ @"CydiaSubstrate", @"libhooker.dylib" ]);
    CHECK([imports isEqualToDictionary:(@{
        @"@rpath/CydiaSubstrate.framework/CydiaSubstrate" : @[ @"MSHookFunction", @"MSHookMessageEx" ]
    })]);
    CHECK(BurrowImportedSymbols(importer, @[ @"libhooker.dylib" ]).count == 0);

    // A tweak that loads a library through its run path; that library loads
    // another next to it, and a system library that is left out.
    NSString *lib = [scratch stringByAppendingPathComponent:@"lib"];
    [[NSFileManager defaultManager] createDirectoryAtPath:lib withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *tweak = [scratch stringByAppendingPathComponent:@"Linked.dylib"];
    NSString *dependency = [lib stringByAppendingPathComponent:@"Dependency.dylib"];
    NSString *deeper = [lib stringByAppendingPathComponent:@"Deeper.dylib"];
    [macho_library(0x80000002u, @[ @[ @(LC_RPATH), @"/nonexistent" ], @[ @(LC_RPATH), @"@loader_path/lib" ],
                                   @[ @(LC_LOAD_DYLIB), @"@rpath/Dependency.dylib" ],
                                   @[ @(LC_LOAD_DYLIB), @"@rpath/Missing.dylib" ] ]) writeToFile:tweak atomically:YES];
    [macho_library(2, @[ @[ @(LC_LOAD_DYLIB), @"/usr/lib/libSystem.B.dylib" ],
                         @[ @(LC_LOAD_WEAK_DYLIB), @"@loader_path/Deeper.dylib" ],
                         @[ @(LC_LOAD_DYLIB), @"@executable_path/Elsewhere.dylib" ] ]) writeToFile:dependency atomically:YES];
    [macho_library(0x80000002u, @[ @[ @(LC_LOAD_DYLIB), @"@rpath/Dependency.dylib" ] ]) writeToFile:deeper atomically:YES];
    NSArray<NSString *> *libraries = BurrowJailbreakLibraries(tweak, @[ scratch ]);
    CHECK([libraries isEqualToArray:(@[ dependency, deeper ])]);
    CHECK([BurrowArm64eABI(dependency) isEqualToString:@"old"]);
    CHECK(BurrowJailbreakLibraries(tweak, @[ @"/nonexistent" ]).count == 0);

    uint8_t thin[32] = { 0 };
    uint32_t magic = MH_MAGIC_64, type = CPU_TYPE_ARM64;
    memcpy(thin, &magic, 4);
    memcpy(thin + 4, &type, 4);
    uint32_t subtypes[] = { 2, 0x80000002u, 0x81000002u, 0 };
    NSString *expected[] = { @"old", @"new", @"new", @"" };
    for (size_t i = 0; i < 4; i++) {
        memcpy(thin + 8, &subtypes[i], 4);
        NSString *path = [scratch stringByAppendingPathComponent:[NSString stringWithFormat:@"abi-%zu.dylib", i]];
        [[NSData dataWithBytes:thin length:sizeof thin] writeToFile:path atomically:YES];
        NSString *abi = BurrowArm64eABI(path);
        CHECK(expected[i].length ? [abi isEqualToString:expected[i]] : abi == nil);
    }
    // A fat file: an arm64 slice and an old arm64e slice, big-endian.
    uint8_t fat[8 + 2 * 20] = { 0 };
    uint32_t big[] = { OSSwapHostToBigInt32(FAT_MAGIC), OSSwapHostToBigInt32(2) };
    memcpy(fat, big, 8);
    uint32_t arm64[] = { OSSwapHostToBigInt32(CPU_TYPE_ARM64), OSSwapHostToBigInt32(0) };
    uint32_t arm64e[] = { OSSwapHostToBigInt32(CPU_TYPE_ARM64), OSSwapHostToBigInt32(2) };
    memcpy(fat + 8, arm64, 8);
    memcpy(fat + 28, arm64e, 8);
    NSString *fat_path = [scratch stringByAppendingPathComponent:@"abi-fat.dylib"];
    [[NSData dataWithBytes:fat length:sizeof fat] writeToFile:fat_path atomically:YES];
    CHECK([BurrowArm64eABI(fat_path) isEqualToString:@"old"]);
    CHECK(BurrowIsMachO(fat_path) && BurrowIsMachO(tweak) && BurrowIsMachO(NSBundle.mainBundle.executablePath));
    NSString *picture = [scratch stringByAppendingPathComponent:@"picture.png"];
    [[NSData dataWithBytes:"\x89PNG\r\n\x1a\n" length:8] writeToFile:picture atomically:YES];
    NSString *tiny = [scratch stringByAppendingPathComponent:@"tiny"];
    [[NSData dataWithBytes:"\xcf\xfa" length:2] writeToFile:tiny atomically:YES];
    CHECK(!BurrowIsMachO(picture) && !BurrowIsMachO(tiny));
    CHECK(!BurrowIsMachO([scratch stringByAppendingPathComponent:@"none"]));

    NSString *name = NSProcessInfo.processInfo.processName;
    CHECK([BurrowProcessesNamed(name.length > 16 ? [name substringToIndex:16] : name) containsObject:@(getpid())]);
    NSArray<NSString *> *mapped = BurrowMappedFiles(getpid());
    NSString *executable = NSProcessInfo.processInfo.arguments.firstObject.lastPathComponent;
    NSUInteger found = [mapped indexOfObjectPassingTest:^BOOL(NSString *path, NSUInteger position, BOOL *stop) {
        (void)position;
        (void)stop;
        return [path.lastPathComponent isEqualToString:executable];
    }];
    CHECK(found != NSNotFound);
}

// What the guard does to SpringBoard after it turns every tweak off: this
// program, started again to wait, stands in for SpringBoard.
static void test_ask_to_quit(NSString *scratch) {
    NSString *me = NSBundle.mainBundle.executablePath;
    NSDate *before = [NSDate date];
    usleep(2000);
    char *argv[] = { (char *)me.fileSystemRepresentation, (char *)"--wait-for-signal", NULL };
    pid_t waiter = 0;
    CHECK(posix_spawn(&waiter, argv[0], NULL, NULL, argv, environ) == 0);
    if (waiter <= 0) {
        return;
    }
    // Started after the date: left running.
    CHECK(BurrowAskToQuit(me, before).count == 0);
    // Another file with the same name, and a path with no file: nothing.
    NSString *other = [scratch stringByAppendingPathComponent:me.lastPathComponent];
    [[NSData data] writeToFile:other atomically:YES];
    CHECK(BurrowAskToQuit(other, [NSDate dateWithTimeIntervalSinceNow:1]).count == 0);
    CHECK(BurrowAskToQuit([scratch stringByAppendingPathComponent:@"none"], [NSDate dateWithTimeIntervalSinceNow:1])
              .count == 0);
    // Started before the date: asked to quit with SIGTERM, and this process,
    // the same program, is not.
    NSArray<NSNumber *> *asked = BurrowAskToQuit(me, [NSDate dateWithTimeIntervalSinceNow:1]);
    CHECK([asked isEqualToArray:@[ @(waiter) ]]);
    if (![asked containsObject:@(waiter)]) {
        kill(waiter, SIGKILL);
    }
    int status = 0;
    while (waitpid(waiter, &status, 0) < 0 && errno == EINTR) {
    }
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGTERM);
}

// SpringBoard's safe mode, as burrowd starts it and burrowctl and burrowd's
// alert see it and leave it: this program, started again to wait, stands in
// for SpringBoard.
static void test_springboard_safe_mode(NSString *scratch) {
    NSString *file = [scratch stringByAppendingPathComponent:@".eksafemode"];
    CHECK(BurrowSpringBoardSafeMode(file) == nil);
    CHECK([@"SpringBoard was sent SIGSEGV\n" writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSDictionary *state = BurrowSpringBoardSafeMode(file);
    CHECK([state[@"Reason"] isEqualToString:@"SpringBoard was sent SIGSEGV"]);
    CHECK([state[@"Date"] isKindOfClass:[NSDate class]] && fabs([state[@"Date"] timeIntervalSinceNow]) < 60);
    // A file another tool made empty still means safe mode.
    CHECK([[NSData data] writeToFile:file atomically:YES]);
    CHECK([BurrowSpringBoardSafeMode(file)[@"Reason"] isEqualToString:@""]);

    NSString *me = NSBundle.mainBundle.executablePath;
    char *argv[] = { (char *)me.fileSystemRepresentation, (char *)"--wait-for-signal", NULL };
    pid_t waiter = 0;
    CHECK(posix_spawn(&waiter, argv[0], NULL, NULL, argv, environ) == 0);
    if (waiter <= 0) {
        return;
    }
    usleep(100000);
    NSError *error = nil;
    CHECK(BurrowLeaveSpringBoardSafeMode(file, me, &error));
    CHECK(![[NSFileManager defaultManager] fileExistsAtPath:file]);
    int status = 0;
    while (waitpid(waiter, &status, 0) < 0 && errno == EINTR) {
    }
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGTERM);
    // Not in safe mode: nothing to remove, and that is no failure.
    CHECK(BurrowLeaveSpringBoardSafeMode(file, [scratch stringByAppendingPathComponent:@"none"], &error));

    // Starting it writes the reason and ends SpringBoard with SIGKILL.
    CHECK(posix_spawn(&waiter, argv[0], NULL, NULL, argv, environ) == 0);
    if (waiter <= 0) {
        return;
    }
    usleep(100000);
    CHECK(BurrowEnterSpringBoardSafeMode(file, me, @"SpringBoard was sent SIGSEGV by killall", &error));
    CHECK([BurrowSpringBoardSafeMode(file)[@"Reason"] isEqualToString:@"SpringBoard was sent SIGSEGV by killall"]);
    while (waitpid(waiter, &status, 0) < 0 && errno == EINTR) {
    }
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    unlink(file.fileSystemRepresentation);
}

// A thin arm64e library with two classes, laid out as a linker does: the
// class list in __DATA_CONST, the classes in __DATA, and chained fixups in
// the given pointer format for both. Each class's isa is an authenticated
// rebase with the arm64e ABI's key and discriminator, or a plain one. With
// string set, __DATA also holds a constant string whose isa, a bind to
// __CFConstantStringClassReference, is signed (1) or not (2).
static NSMutableData *arm64e_objc(BOOL signed_isa, uint16_t format, const char *list_name, int string) {
    NSMutableData *data = [NSMutableData dataWithLength:0xc000 + 96];
    uint8_t *bytes = data.mutableBytes;
    struct mach_header_64 header = { MH_MAGIC_64, CPU_TYPE_ARM64, (cpu_subtype_t)0x80000002, MH_DYLIB, 4, 472, 0, 0 };
    memcpy(bytes, &header, sizeof header);
    uint32_t at = sizeof header;
    struct {
        const char *name, *sections[2];
        uint64_t address, addresses[2], sizes[2];
    } segments[3] = {
        { "__TEXT", { NULL, NULL }, 0, { 0, 0 }, { 0, 0 } },
        { "__DATA_CONST", { list_name, NULL }, 0x4000, { 0x4000, 0 }, { 16, 0 } },
        { "__DATA", { "__objc_data", "__cfstring" }, 0x8000, { 0x8000, 0x8100 }, { 0x50, string ? 32 : 0 } },
    };
    for (int i = 0; i < 3; i++) {
        uint32_t count = segments[i].sections[1] ? 2 : segments[i].sections[0] ? 1 : 0;
        struct segment_command_64 segment = { LC_SEGMENT_64, 72 + 80 * count, { 0 }, segments[i].address, 0x4000,
                                              segments[i].address, 0x4000, i ? 3 : 5, i ? 3 : 5, count, 0 };
        strncpy(segment.segname, segments[i].name, sizeof segment.segname);
        for (uint32_t k = 0; k < count; k++) {
            const char *name = segments[i].sections[k];
            struct section_64 section = { { 0 }, { 0 }, segments[i].addresses[k], segments[i].sizes[k],
                                          (uint32_t)segments[i].addresses[k], 3, 0, 0, 0, 0, 0, 0 };
            memcpy(section.sectname, name, strlen(name) < 16 ? strlen(name) : 16);
            strncpy(section.segname, segments[i].name, sizeof section.segname);
            memcpy(bytes + at + sizeof segment + 80 * k, &section, sizeof section);
        }
        memcpy(bytes + at, &segment, sizeof segment);
        at += segment.cmdsize;
    }
    uint32_t fixups_command[4] = { 0x80000034, 16, 0xc000, 96 };
    memcpy(bytes + at, fixups_command, sizeof fixups_command);
    // The class list: two plain rebases, to the classes at 0x8000 and 0x8028.
    uint64_t entries[2] = { 0x8000 | 1ULL << 51, 0x8028 };
    memcpy(bytes + 0x4000, entries, sizeof entries);
    // Each class's isa, to its metaclass; the next one is 5 words further,
    // then the string's 27 words further.
    uint64_t targets[2] = { 0x8050, 0x8078 }, next[2] = { 5, string ? 27 : 0 };
    for (int i = 0; i < 2; i++) {
        uint64_t raw = targets[i] | next[i] << 51;
        if (signed_isa) {
            raw |= 0x6ae1ULL << 32 | 1ULL << 48 | 2ULL << 49 | 1ULL << 63;
        }
        memcpy(bytes + 0x8000 + 0x28 * i, &raw, sizeof raw);
    }
    if (string) {
        // A bind to the first import, the last fixup of the chain.
        uint64_t raw = 1ULL << 62;
        if (string == 1) {
            raw |= 0x6ae1ULL << 32 | 1ULL << 48 | 2ULL << 49 | 1ULL << 63;
        }
        memcpy(bytes + 0x8100, &raw, sizeof raw);
    }
    // The fixups: a header, the starts in the image (three segments, none
    // for __TEXT) and the starts in each data segment, one page each.
    uint8_t *fixups = bytes + 0xc000;
    uint32_t fixups_header[7] = { 0, 32, 96, 96, 0, 1, 0 };
    memcpy(fixups, fixups_header, sizeof fixups_header);
    uint32_t image_starts[4] = { 3, 0, 16, 40 };
    memcpy(fixups + 32, image_starts, sizeof image_starts);
    for (int i = 0; i < 2; i++) {
        uint8_t *starts = fixups + 32 + image_starts[2 + i];
        uint32_t size = 24;
        uint16_t page_size = 0x4000, page_count = 1, first = 0;
        uint64_t segment_offset = 0x4000 * (uint64_t)(i + 1);
        memcpy(starts, &size, 4);
        memcpy(starts + 4, &page_size, 2);
        memcpy(starts + 6, &format, 2);
        memcpy(starts + 8, &segment_offset, 8);
        memcpy(starts + 20, &page_count, 2);
        memcpy(starts + 22, &first, 2);
    }
    return data;
}

static enum burrow_objc_signing class_signing(NSString *scratch, NSString *name, NSData *data) {
    NSString *path = [scratch stringByAppendingPathComponent:name];
    [data writeToFile:path atomically:YES];
    return burrow_arm64e_objc_signing(path.fileSystemRepresentation);
}

// A library whose arm64e classes or constant strings are not signed crashes
// every arm64e process that loads it; burrowctl check names it, and the
// loader skips it.
static void test_class_signing(NSString *scratch) {
    CHECK(class_signing(scratch, @"signed.dylib", arm64e_objc(YES, 12, "__objc_classlist", 0)) == BURROW_OBJC_SIGNED);
    CHECK(class_signing(scratch, @"unsigned.dylib", arm64e_objc(NO, 12, "__objc_classlist", 0)) == BURROW_OBJC_UNSIGNED);
    // DYLD_CHAINED_PTR_ARM64E and DYLD_CHAINED_PTR_ARM64E_USERLAND too; not
    // DYLD_CHAINED_PTR_64, which is no arm64e format.
    CHECK(class_signing(scratch, @"arm64e-format.dylib", arm64e_objc(NO, 1, "__objc_classlist", 0)) == BURROW_OBJC_UNSIGNED);
    CHECK(class_signing(scratch, @"userland.dylib", arm64e_objc(NO, 9, "__objc_classlist", 0)) == BURROW_OBJC_UNSIGNED);
    CHECK(class_signing(scratch, @"format-64.dylib", arm64e_objc(NO, 2, "__objc_classlist", 0)) == BURROW_OBJC_UNKNOWN);
    CHECK(class_signing(scratch, @"no-classes.dylib", arm64e_objc(NO, 12, "__objc_catlist", 0)) == BURROW_OBJC_UNKNOWN);
    // Constant strings: signed classes with an unsigned string, as a
    // toolchain that signs only classes leaves them, are unsigned; so is an
    // unsigned string with no classes.
    CHECK(class_signing(scratch, @"strings.dylib", arm64e_objc(YES, 12, "__objc_classlist", 1)) == BURROW_OBJC_SIGNED);
    CHECK(class_signing(scratch, @"unsigned-string.dylib", arm64e_objc(YES, 12, "__objc_classlist", 2)) ==
          BURROW_OBJC_UNSIGNED);
    CHECK(class_signing(scratch, @"only-string.dylib", arm64e_objc(NO, 12, "__objc_catlist", 2)) == BURROW_OBJC_UNSIGNED);
    CHECK(class_signing(scratch, @"only-signed-string.dylib", arm64e_objc(NO, 12, "__objc_catlist", 1)) ==
          BURROW_OBJC_SIGNED);

    // Only the arm64e slice with the new ABI counts: an arm64 library, or one
    // with the old ABI, is unknown.
    NSMutableData *arm64 = arm64e_objc(NO, 12, "__objc_classlist", 0);
    uint32_t subtypes[2] = { 0, 2 };
    for (int i = 0; i < 2; i++) {
        memcpy((uint8_t *)arm64.mutableBytes + 8, &subtypes[i], 4);
        CHECK(class_signing(scratch, @"other-slice.dylib", arm64) == BURROW_OBJC_UNKNOWN);
    }
    // A fat file: an arm64 slice, then the arm64e slice with unsigned classes.
    NSData *thin = arm64e_objc(NO, 12, "__objc_classlist", 0);
    NSMutableData *fat = [NSMutableData dataWithLength:0x14000 + thin.length];
    uint32_t fat_words[12] = { OSSwapHostToBigInt32(FAT_MAGIC), OSSwapHostToBigInt32(2),
                               OSSwapHostToBigInt32(CPU_TYPE_ARM64), 0, OSSwapHostToBigInt32(0x4000),
                               OSSwapHostToBigInt32((uint32_t)arm64.length), OSSwapHostToBigInt32(14),
                               OSSwapHostToBigInt32(CPU_TYPE_ARM64), OSSwapHostToBigInt32(0x80000002),
                               OSSwapHostToBigInt32(0x14000), OSSwapHostToBigInt32((uint32_t)thin.length),
                               OSSwapHostToBigInt32(14) };
    memcpy(fat.mutableBytes, fat_words, sizeof fat_words);
    memcpy((uint8_t *)fat.mutableBytes + 0x4000, arm64.bytes, arm64.length);
    memcpy((uint8_t *)fat.mutableBytes + 0x14000, thin.bytes, thin.length);
    CHECK(class_signing(scratch, @"fat.dylib", fat) == BURROW_OBJC_UNSIGNED);

    // What cannot be followed is unknown: a page with no fixups, a cut file,
    // a missing one.
    NSMutableData *no_starts = arm64e_objc(NO, 12, "__objc_classlist", 0);
    uint16_t none = 0xffff;
    memcpy((uint8_t *)no_starts.mutableBytes + 0xc000 + 32 + 40 + 22, &none, 2);
    CHECK(class_signing(scratch, @"no-starts.dylib", no_starts) == BURROW_OBJC_UNKNOWN);
    NSData *cut = [arm64e_objc(NO, 12, "__objc_classlist", 0) subdataWithRange:NSMakeRange(0, 0xc000 + 40)];
    CHECK(class_signing(scratch, @"cut.dylib", cut) == BURROW_OBJC_UNKNOWN);
    CHECK(burrow_arm64e_objc_signing([scratch stringByAppendingPathComponent:@"missing.dylib"].fileSystemRepresentation) ==
          BURROW_OBJC_UNKNOWN);

    // This program's own classes, as the compiler emitted them: signed in an
    // arm64e build; an arm64 build has no arm64e slice.
    enum burrow_objc_signing own = burrow_arm64e_objc_signing(NSBundle.mainBundle.executablePath.fileSystemRepresentation);
#if defined(__arm64e__)
    CHECK(own == BURROW_OBJC_SIGNED);
#else
    CHECK(own == BURROW_OBJC_UNKNOWN);
#endif
}

#pragma mark Real crashes

// Runs crash-target and returns what it printed. *crashed is set when a
// signal ended it. What it prints while crashing on purpose is dropped.
static NSString *run_target(NSString *target, NSString *loader, BOOL *crashed) {
    *crashed = NO;
    int fds[2];
    if (pipe(fds) != 0) {
        return nil;
    }
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclose(&actions, fds[0]);
    posix_spawn_file_actions_addclose(&actions, fds[1]);
    char *argv[] = { (char *)target.fileSystemRepresentation, (char *)loader.fileSystemRepresentation, NULL };
    pid_t pid;
    int spawned = posix_spawn(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[1]);
    if (spawned != 0) {
        close(fds[0]);
        fprintf(stderr, "[safemode] cannot run %s: %s\n", argv[0], strerror(spawned));
        return nil;
    }
    NSFileHandle *reader = [[NSFileHandle alloc] initWithFileDescriptor:fds[0] closeOnDealloc:YES];
    NSData *output = [reader readDataToEndOfFile];
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
    }
    *crashed = WIFSIGNALED(status);
    NSString *text = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding] ?: @"";
    return [text stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
}

static NSArray<NSString *> *report_directories(void) {
    NSString *home = NSHomeDirectory();
    return @[
        [home stringByAppendingPathComponent:@"Library/Logs/CrashReporter"],
        [home stringByAppendingPathComponent:@"Library/Logs/DiagnosticReports"],
        @"/var/mobile/Library/Logs/CrashReporter",
        @"/Library/Logs/DiagnosticReports",
    ];
}

// Waits for the system to write a crash report for process.
static NSString *wait_for_report(NSString *process, NSDate *since, NSMutableSet *seen) {
    NSFileManager *files = [NSFileManager defaultManager];
    for (int attempt = 0; attempt < 180; attempt++) {
        for (NSString *dir in report_directories()) {
            for (NSString *name in [files contentsOfDirectoryAtPath:dir error:NULL]) {
                if (![name hasSuffix:@".ips"] || !([name hasPrefix:[process stringByAppendingString:@"-"]] ||
                                                   [name hasPrefix:[process stringByAppendingString:@"."]])) {
                    continue;
                }
                NSString *path = [dir stringByAppendingPathComponent:name];
                NSDate *modified = [files attributesOfItemAtPath:path error:NULL].fileModificationDate;
                if ([seen containsObject:path] || [modified compare:[since dateByAddingTimeInterval:-2]] == NSOrderedAscending) {
                    continue;
                }
                [seen addObject:path];
                return path;
            }
        }
        usleep(500000);
    }
    fprintf(stderr, "[safemode] no crash report for %s appeared in:\n", process.UTF8String);
    for (NSString *dir in report_directories()) {
        fprintf(stderr, "[safemode]   %s\n", dir.UTF8String);
    }
    return nil;
}

// Reads a report, waiting while the system is still writing it.
static BurrowCrashReport *read_report(NSString *path) {
    for (int attempt = 0; attempt < 20; attempt++) {
        BurrowCrashReport *report = [BurrowCrashReport reportWithContentsOfFile:path error:NULL];
        if (report.isCrash && report.crashedThreadFrames.count) {
            return report;
        }
        usleep(500000);
    }
    return nil;
}

static NSString *real_path(NSString *path) {
    char resolved[PATH_MAX];
    return realpath(path.fileSystemRepresentation, resolved) ? @(resolved) : nil;
}

// Crashes crash-target once and checks what Safe Mode does: until the third
// crash it only suspects the tweak that crashed it, then turns that tweak off,
// and nothing else. Returns NO when there was no crash or no report to check,
// so that the crashes after it, which count on this one, are not checked.
static BOOL crash_once_and_check(BurrowSafeMode *safe_mode, BurrowCrashLog *log, NSString *package, NSString *target,
                                 NSString *loader, NSMutableSet *seen, NSString *tweak, BurrowSafeModeAction expected) {
    NSDate *start = [NSDate date];
    BOOL crashed = NO;
    run_target(target, loader, &crashed);
    CHECK(crashed);
    if (!crashed) {
        return NO;
    }
    NSString *path = wait_for_report(@"crash-target", start, seen);
    CHECK(path != nil);
    if (!path) {
        // Seen on an iPhone XS Max with iOS 18.1.1, on the third run of the
        // tests within 15 minutes: crash-target crashed 12 times, and the
        // system wrote reports for 2 of those crashes.
        fprintf(stderr, "[safemode] The system can stop writing reports for a program that crashed many times in a\n"
                        "[safemode] short while. If an earlier run passed, wait half an hour and run the tests again.\n");
        return NO;
    }
    BurrowCrashReport *report = read_report(path);
    CHECK(report != nil);
    if (!report) {
        return NO;
    }
    // The tweak crashed while the loader opened it, so the crashed thread
    // carries the loader's name for it.
    CHECK([report.burrowLoadingTweak isEqualToString:tweak]);
    if (![report.burrowLoadingTweak isEqualToString:tweak]) {
        // Show what the crash reporter wrote instead.
        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
        NSRange newline = [text rangeOfString:@"\n"];
        NSDictionary *body = newline.location == NSNotFound
                                 ? nil
                                 : [NSJSONSerialization JSONObjectWithData:[[text substringFromIndex:NSMaxRange(newline)]
                                                                              dataUsingEncoding:NSUTF8StringEncoding]
                                                                  options:0
                                                                    error:NULL];
        NSUInteger faulting = [body[@"faultingThread"] unsignedIntegerValue];
        NSArray *threads = body[@"threads"];
        NSDictionary *thread = faulting < threads.count ? threads[faulting] : nil;
        fprintf(stderr, "[safemode]   crashed thread name %s, queue %s\n",
                [thread[@"name"] description].UTF8String ?: "(none)", [thread[@"queue"] description].UTF8String ?: "(none)");
    }
    BurrowSafeModeAction action = BurrowSafeModeIgnored;
    NSDictionary *event = nil;
    NSError *error = nil;
    CHECK([safe_mode handleReport:report name:path.lastPathComponent action:&action event:&event error:&error]);
    CHECK(action == expected);
    NSString *suspect = [safe_mode culpritOfReport:report frame:NULL];
    CHECK([suspect isEqualToString:tweak]);
    if (expected == BurrowSafeModeTurnedOffTweak) {
        CHECK([event[BurrowSafeModeEventTweak] isEqualToString:tweak]);
        NSString *reason = event[BurrowSafeModeEventReason];
        CHECK([reason hasPrefix:@"crashed 3 times within 10 minutes, each time "]);
        // The tweak is named: where it crashed in its own code, or as the
        // one being loaded when nothing of it is on the stack.
        CHECK([reason containsString:tweak]);
        if (report.uncaughtExceptionName) {
            CHECK([reason containsString:report.uncaughtExceptionName]);
        }
    } else {
        CHECK(event == nil);
    }
    if (event) {
        printf("[safemode] %s\n", [BurrowSafeMode describeEvent:event].UTF8String);
    } else if (action == expected) {
        printf("[safemode] suspected %s in crash-target\n", suspect.UTF8String);
    } else {
        fprintf(stderr, "[safemode] %s: action %ld, culprit %s\n", path.lastPathComponent.UTF8String, (long)action,
                [safe_mode culpritOfReport:report frame:NULL].UTF8String ?: "none");
        for (BurrowCrashImage *image in report.images) {
            if ([image.name containsString:@"Tweak"] || [image.name containsString:@"Innocent"]) {
                fprintf(stderr, "[safemode]   image %s %s\n", image.path.UTF8String ?: "(none)",
                        image.uuid.UUIDString.UTF8String ?: "(no uuid)");
            }
        }
        fprintf(stderr, "[safemode]   exception %s, %lu exception frames\n",
                report.uncaughtExceptionName.UTF8String ?: "(none)", (unsigned long)report.lastExceptionFrames.count);
        for (BurrowCrashFrame *frame in report.crashedThreadFrames) {
            fprintf(stderr, "[safemode]   frame %s %s\n", frame.image.name.UTF8String ?: "(none)", frame.symbol.UTF8String ?: "");
        }
    }
    // The crash log names the tweak and the package that installed it.
    NSDictionary *entry = nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    CHECK(data && [log recordReport:report data:data name:path.lastPathComponent entry:&entry error:&error]);
    CHECK([entry[BurrowCrashLogTweak] isEqualToString:tweak]);
    CHECK([entry[BurrowCrashLogPackages][tweak][BurrowPackageIdentifier] isEqualToString:package]);
    CHECK([[NSData dataWithContentsOfFile:[log pathOfReportInEntry:entry]] isEqual:data]);
    if (entry) {
        printf("[crashlog] %s\n", [BurrowCrashLog describeEntry:entry].UTF8String);
    }

    // The report was made by this test; leave no trace of it.
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    return YES;
}

// Crashes crash-target three times at the same tweak. Returns NO, and stops,
// when a crash could not be checked.
static BOOL crash_and_check(BurrowSafeMode *safe_mode, BurrowCrashLog *log, NSString *package, NSString *target,
                            NSString *loader, NSMutableSet *seen, NSString *tweak) {
    for (int crash = 1; crash <= 3; crash++) {
        if (!crash_once_and_check(safe_mode, log, package, target, loader, seen, tweak,
                                  crash < 3 ? BurrowSafeModeSuspected : BurrowSafeModeTurnedOffTweak)) {
            return NO;
        }
    }
    return YES;
}

static void test_real_crashes(NSString *dir, NSString *scratch) {
    NSString *settings = [scratch stringByAppendingPathComponent:@"crash-loader.plist"];
    NSString *state = [scratch stringByAppendingPathComponent:@"crash-safe-mode.plist"];
    NSString *tweaks = [dir stringByAppendingPathComponent:@"CrashInject"];
    NSString *loader = [dir stringByAppendingPathComponent:@"BurrowLoaderTesting.dylib"];
    NSString *target = [dir stringByAppendingPathComponent:@"crash-target"];
    setenv("BURROW_TEST_TWEAK_DIRECTORY", tweaks.fileSystemRepresentation, 1);
    setenv("BURROW_TEST_LOADER_SETTINGS", settings.fileSystemRepresentation, 1);

    NSMutableArray *directories = [NSMutableArray arrayWithObject:tweaks];
    NSMutableArray *roots = [NSMutableArray array];
    if (real_path(tweaks)) {
        [directories addObject:real_path(tweaks)];
    }
    // The jailbreak this test package is installed on: RootHide's hidden
    // root holds the tests themselves, and its dpkg lists files from it.
    NSString *jailbreak = @"/var/jb";
    NSString *list_root = @"";
    char hidden[PATH_MAX];
    if (burrow_roothide_root(dir.fileSystemRepresentation, hidden, sizeof hidden)) {
        jailbreak = @(hidden);
        list_root = jailbreak;
    }
    if (real_path(jailbreak)) {
        [roots addObjectsFromArray:@[ jailbreak, real_path(jailbreak) ]];
    }
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc] initWithTweakDirectories:directories
                                                                           jailbreakRoots:roots];
    BurrowSafeMode *safe_mode = [[BurrowSafeMode alloc] initWithAnalyzer:analyzer settingsPath:settings statePath:state];

    // On a jailbroken device the test tweaks were installed by this test
    // package. Elsewhere, a dpkg database is made up for them.
    NSString *package = @"com.nexusjb.burrow-tests";
    NSString *dpkg = [jailbreak stringByAppendingPathComponent:@"var/lib/dpkg"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:[dpkg stringByAppendingPathComponent:@"status"]]) {
        package = @"com.nexusjb.crash-tests";
        list_root = @"";
        dpkg = [scratch stringByAppendingPathComponent:@"dpkg"];
        [[NSFileManager defaultManager] createDirectoryAtPath:[dpkg stringByAppendingPathComponent:@"info"]
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        NSMutableString *list = [NSMutableString string];
        for (NSString *name in @[ @"Innocent", @"SegvTweak", @"ThrowTweak" ]) {
            [list appendFormat:@"%@/%@.dylib\n", tweaks, name];
        }
        [list writeToFile:[dpkg stringByAppendingPathComponent:@"info/com.nexusjb.crash-tests.list"]
               atomically:YES
                 encoding:NSUTF8StringEncoding
                    error:NULL];
        [@"Package: com.nexusjb.crash-tests\nStatus: install ok installed\nVersion: 1.0\n"
            writeToFile:[dpkg stringByAppendingPathComponent:@"status"]
             atomically:YES
               encoding:NSUTF8StringEncoding
                  error:NULL];
    }
    // For Safe Mode, each test tweak is a package of its own, so that turning
    // off one leaves the others on.
    NSString *own = [scratch stringByAppendingPathComponent:@"own-packages"];
    [[NSFileManager defaultManager] createDirectoryAtPath:[own stringByAppendingPathComponent:@"info"]
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSMutableString *own_status = [NSMutableString string];
    for (NSString *name in @[ @"Innocent", @"SegvTweak", @"ThrowTweak" ]) {
        NSString *identifier = [@"com.nexusjb.crash-tests." stringByAppendingString:name.lowercaseString];
        [[NSString stringWithFormat:@"%@/%@.dylib\n", tweaks, name]
            writeToFile:[own stringByAppendingPathComponent:[NSString stringWithFormat:@"info/%@.list", identifier]]
             atomically:YES
               encoding:NSUTF8StringEncoding
                  error:NULL];
        [own_status appendFormat:@"Package: %@\nStatus: install ok installed\nVersion: 1.0\n\n", identifier];
    }
    [own_status writeToFile:[own stringByAppendingPathComponent:@"status"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    safe_mode.packages = [[BurrowPackageIndex alloc] initWithDpkgDirectory:own];

    BurrowCrashLog *log = [[BurrowCrashLog alloc]
        initWithDirectory:[scratch stringByAppendingPathComponent:@"crash-target-log"]
                 analyzer:analyzer
                 packages:[[BurrowPackageIndex alloc] initWithDpkgDirectory:dpkg listRoot:list_root]];

    NSMutableSet *seen = [NSMutableSet set];
    // Tweaks load by name: Innocent, then SegvTweak, then ThrowTweak.
    if (!crash_and_check(safe_mode, log, package, target, loader, seen, @"SegvTweak") ||
        !crash_and_check(safe_mode, log, package, target, loader, seen, @"ThrowTweak")) {
        // What follows counts on every crash before it.
        fprintf(stderr, "[safemode] The real crash checks stopped there.\n");
        return;
    }

    BOOL crashed = YES;
    NSString *output = run_target(target, loader, &crashed);
    CHECK(!crashed);
    CHECK([output isEqualToString:@"Innocent"]);
    NSArray *off = read_plist(settings)[@"DisabledInProcesses"][@"crash-target"];
    CHECK([off isEqual:(@[ @"SegvTweak", @"ThrowTweak" ])]);
}

// Dopamine's marker for tweak injection being off, in a stand-in root.
static void test_tweak_injection(NSString *scratch) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *root = [scratch stringByAppendingPathComponent:@"injection-root"];
    NSString *basebin = [root stringByAppendingPathComponent:@"basebin"];
    CHECK([files createDirectoryAtPath:basebin withIntermediateDirectories:YES attributes:nil error:NULL]);
    CHECK(!BurrowTweakInjectionOffInRoot(root));
    NSString *marker = [basebin stringByAppendingPathComponent:@".safe_mode"];
    CHECK([[NSData data] writeToFile:marker atomically:YES]);
    CHECK(BurrowTweakInjectionOffInRoot(root));
    CHECK([files removeItemAtPath:marker error:NULL]);
    CHECK(!BurrowTweakInjectionOffInRoot(root));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        // Started again by test_ask_to_quit, to be asked to quit.
        if (argc == 2 && strcmp(argv[1], "--wait-for-signal") == 0) {
            sleep(60);
            return 3;
        }
        if (argc != 2) {
            fprintf(stderr, "usage: %s <dir>\n", argv[0]);
            return 2;
        }
        NSString *dir = @(argv[1]);
        char scratch_template[] = "/tmp/burrow-safemode-tests.XXXXXX";
        if (!mkdtemp(scratch_template)) {
            fprintf(stderr, "[safemode] cannot create a temporary directory\n");
            return 1;
        }
        NSString *scratch = @(scratch_template);
        test_fixtures([dir stringByAppendingPathComponent:@"safemode-fixtures"], scratch);
        test_hangs([dir stringByAppendingPathComponent:@"safemode-fixtures"], scratch);
        test_package_links(scratch);
        test_package_list_root(scratch);
        test_crash_log([dir stringByAppendingPathComponent:@"safemode-fixtures"],
                       [dir stringByAppendingPathComponent:@"safemode-dpkg"], scratch);
        test_crash_log_restore([dir stringByAppendingPathComponent:@"safemode-fixtures"], scratch);
        test_crash_json([dir stringByAppendingPathComponent:@"safemode-fixtures"],
                        [dir stringByAppendingPathComponent:@"safemode-dpkg"], scratch);
        test_service([dir stringByAppendingPathComponent:@"safemode-fixtures"],
                     [dir stringByAppendingPathComponent:@"safemode-dpkg"], scratch);
        test_guard([dir stringByAppendingPathComponent:@"safemode-fixtures"],
                   [dir stringByAppendingPathComponent:@"safemode-dpkg"], scratch);
        test_springboard_safe_mode_request([dir stringByAppendingPathComponent:@"safemode-fixtures"],
                                           [dir stringByAppendingPathComponent:@"safemode-dpkg"], scratch);
        test_engine_guard([dir stringByAppendingPathComponent:@"safemode-fixtures"],
                          [dir stringByAppendingPathComponent:@"safemode-dpkg"], scratch);
        test_tweak_filters([dir stringByAppendingPathComponent:@"safemode-fixtures"], scratch);
        test_inspect(scratch);
        test_ask_to_quit(scratch);
        test_springboard_safe_mode(scratch);
        test_class_signing(scratch);
        test_tweak_injection(scratch);
        test_real_crashes(dir, scratch);
        [[NSFileManager defaultManager] removeItemAtPath:scratch error:NULL];

        if (failures) {
            fprintf(stderr, "[safemode] %u of %u checks failed\n", failures, checks);
            return 1;
        }
        printf("[safemode] %u checks passed\n", checks);
        return 0;
    }
}
