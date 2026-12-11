// SPDX-License-Identifier: Apache-2.0
//
// Safe Mode: reads crash reports and finds the tweak each crash points to,
// the suspect. One crash only makes a tweak suspected: Safe Mode turns
// tweaks off in a process only when it crashes again and again, at the same
// place in the same tweak, or with no clear suspect, or when the watchdog
// killed it while Burrow's loader was opening a tweak. See docs/safe-mode.md.

#import <Foundation/Foundation.h>

#import "crash_analysis.h"
#import "crash_report.h"
#import "packages.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, BurrowSafeModeAction) {
    // Not a crash, or no tweak was loaded in the process.
    BurrowSafeModeIgnored,
    // The report was handled before, or what it would turn off is off
    // already.
    BurrowSafeModeAlreadyHandled,
    // No tweak was suspected. The crash counts towards the repeated-crash
    // rule.
    BurrowSafeModeNoCulprit,
    // The suspect's tweaks were turned off in the process: the same crash
    // came again and again, or the process hung while a tweak was loaded.
    BurrowSafeModeTurnedOffTweak,
    // The process crashed again and again with no clear suspect, so every
    // tweak was turned off in it.
    BurrowSafeModeTurnedOffAll,
    // A tweak is suspected, but the crash has not come often enough for
    // Safe Mode to act. Nothing was turned off.
    BurrowSafeModeSuspected,
};

// Event keys: what Safe Mode did and why.
extern NSString *const BurrowSafeModeEventDate;     // NSDate
extern NSString *const BurrowSafeModeEventProcess;  // bundle identifier or executable name
extern NSString *const BurrowSafeModeEventTweak;    // tweak name, or "*" for every tweak
extern NSString *const BurrowSafeModeEventReason;   // one line for people
extern NSString *const BurrowSafeModeEventReport;   // the crash report's file name
extern NSString *const BurrowSafeModeEventPackage;  // the suspect's package, when known
extern NSString *const BurrowSafeModeEventSuspect;  // the tweak the repeated crash pointed to
// "on" when a tweak was turned back on, "off" when someone turned it off;
// absent when Safe Mode turned it off.
extern NSString *const BurrowSafeModeEventAction;

@interface BurrowSafeMode : NSObject

// tweakDirectories and jailbreakRoots list each directory under every path
// a crash report may use for it, such as /var/jb and its real path.
// settingsPath is the loader settings file; statePath keeps Safe Mode's
// events and recent crashes.
- (instancetype)initWithTweakDirectories:(NSArray<NSString *> *)tweakDirectories
                          jailbreakRoots:(NSArray<NSString *> *)jailbreakRoots
                            settingsPath:(NSString *)settingsPath
                               statePath:(NSString *)statePath;

// The same, sharing an analyzer with the crash log.
- (instancetype)initWithAnalyzer:(BurrowCrashAnalyzer *)analyzer
                    settingsPath:(NSString *)settingsPath
                       statePath:(NSString *)statePath;

// Finds the packages of tweaks, so that Safe Mode turns off every tweak of
// the suspect's package together. Without it, the suspect alone.
@property (nonatomic, strong, nullable) BurrowPackageIndex *packages;

// The tweak a crash points to, or nil.
- (nullable NSString *)culpritOfReport:(BurrowCrashReport *)report frame:(BurrowCrashFrame *_Nullable *_Nullable)frame;

// Handles one crash report, or a hang while Burrow's loader was opening a
// tweak (see BurrowCrashReport's hungWhileLoading): updates the loader
// settings and records an event for each tweak turned off. *event is the
// suspect's event, or the one for every tweak. On failure returns NO and
// changes nothing.
- (BOOL)handleReport:(BurrowCrashReport *)report
                name:(NSString *)name
              action:(BurrowSafeModeAction *)action
               event:(NSDictionary *_Nullable *_Nullable)event
               error:(NSError **)error;

// Turns a tweak back on in one process, by taking it off the process's list
// in the loader settings; with process "*", by taking it off DisabledTweaks
// only; with process nil, both, wherever it is off. Tweak "*" undoes "every
// tweak". Records an event for each process, with "*" for DisabledTweaks.
// Returns the processes it changed, which may be none, or nil on failure,
// as when the tweak is off everywhere and process names one process.
- (nullable NSArray<NSString *> *)turnOnTweak:(NSString *)tweak
                                    inProcess:(nullable NSString *)process
                                        error:(NSError **)error;

// Turns a tweak off in one process, by adding it to the process's list in
// the loader settings, or everywhere with process nil or "*", by adding it
// to DisabledTweaks; tweak "*" stands for every tweak. Records an event when it
// changes something. Sets *changed to NO when the tweak was already off
// there. On failure returns NO and changes nothing.
- (BOOL)turnOffTweak:(NSString *)tweak
           inProcess:(nullable NSString *)process
             changed:(nullable BOOL *)changed
               error:(NSError **)error;

// Every recorded event, oldest first.
- (NSArray<NSDictionary *> *)events;

+ (NSString *)describeEvent:(NSDictionary *)event;

// Whether loader settings read from a file follow the loader's rules: a
// dictionary whose DisabledTweaks is an array and whose DisabledInProcesses
// maps names to arrays.
+ (BOOL)settingsAreValid:(nullable id)settings;

@end

NS_ASSUME_NONNULL_END
