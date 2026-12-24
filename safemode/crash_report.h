// SPDX-License-Identifier: Apache-2.0
//
// Reads the crash reports that iOS and macOS write for every crash: .ips
// files, a JSON header line followed by a JSON body.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// A loaded image. Crash reports may hide part of a path, as in
// "/Users/USER/*/Foo.dylib", so the UUID is what identifies an image.
@interface BurrowCrashImage : NSObject
@property (nonatomic, readonly, copy, nullable) NSString *path;
@property (nonatomic, readonly, copy, nullable) NSString *name;
@property (nonatomic, readonly, copy, nullable) NSUUID *uuid;
@end

@interface BurrowCrashFrame : NSObject
@property (nonatomic, readonly, nullable) BurrowCrashImage *image;
@property (nonatomic, readonly) unsigned long long imageOffset;
@property (nonatomic, readonly, copy, nullable) NSString *symbol;
@property (nonatomic, readonly) unsigned long long symbolOffset;
@end

@interface BurrowCrashReport : NSObject

+ (nullable instancetype)reportWithData:(NSData *)data error:(NSError **)error;
+ (nullable instancetype)reportWithContentsOfFile:(NSString *)path error:(NSError **)error;

// True for crash reports (bug type 309). Other .ips files, such as hang
// and memory reports, are not crashes.
@property (nonatomic, readonly) BOOL isCrash;
// True for the stackshot the system writes when a watchdog kills a process
// for not responding (bug type 409, termination namespace WATCHDOG), as it
// does for SpringBoard: a hang, not a crash. A stackshot holds every
// process; of the hung one, only its main thread's name is read, into
// crashedThreadName and burrowLoadingTweak.
@property (nonatomic, readonly) BOOL isHang;
@property (nonatomic, readonly, copy) NSString *processName;
@property (nonatomic, readonly, copy, nullable) NSString *bundleIdentifier;
@property (nonatomic, readonly, copy, nullable) NSString *processPath;
// The UUID of the main executable.
@property (nonatomic, readonly, copy, nullable) NSUUID *mainImageUUID;
@property (nonatomic, readonly, copy, nullable) NSString *incident;
// Such as "iPhone OS 16.3.1 (20D67)" and "iPhone15,3".
@property (nonatomic, readonly, copy, nullable) NSString *osVersion;
@property (nonatomic, readonly, copy, nullable) NSString *deviceModel;
@property (nonatomic, readonly, copy, nullable) NSDate *date;
@property (nonatomic, readonly, copy, nullable) NSString *exceptionType;
@property (nonatomic, readonly, copy, nullable) NSString *signalName;
// Such as "KERN_INVALID_ADDRESS at 0x0000000000000010".
@property (nonatomic, readonly, copy, nullable) NSString *exceptionSubtype;
// An EXC_BAD_ACCESS whose code is EXC_ARM_PAC_FAIL (0x105): a signed
// pointer failed its authentication. Reports name the code UNKNOWN_0x105.
@property (nonatomic, readonly) BOOL isPointerAuthenticationFailure;
// Why the system ended the process, when it did: the namespace (such as
// FRONTBOARD), the code (0x8badf00d for the watchdog) and the first reason.
@property (nonatomic, readonly, copy, nullable) NSString *terminationNamespace;
@property (nonatomic, readonly, nullable) NSNumber *terminationCode;
@property (nonatomic, readonly, copy, nullable) NSString *terminationReason;
// The watchdog killed the process for not responding: a hang, not a crash.
// True for crash reports with code 0x8badf00d and for hang stackshots.
@property (nonatomic, readonly) BOOL isWatchdogKill;
// A process the system ended for what it did rather than for a fault:
// FrontBoard or RunningBoard sent it SIGKILL for a reason other than the
// watchdog, such as drawing while the phone was locked (0x2bad45ec) or
// holding a file lock in the background (0xdead10cc).
@property (nonatomic, readonly) BOOL isKilledBySystem;
// Who sent the signal that ended the process, as the report's termination
// names it ("byProc", "byPid"): another process, as `killall` does, or the
// process itself. pid is the process that ended.
@property (nonatomic, readonly, copy, nullable) NSString *terminatingProcess;
@property (nonatomic, readonly, nullable) NSNumber *terminatingPID;
@property (nonatomic, readonly, nullable) NSNumber *pid;
// SpringBoard ended by SIGSEGV sent on purpose: by another process, as
// `killall -SEGV SpringBoard` does, or by SpringBoard itself with kill(), as
// a Safe Mode button in Control Center does (it runs inside SpringBoard).
// ElleKit's request for its safe mode, not a crash (src/loader.c).
@property (nonatomic, readonly) BOOL isSpringBoardSafeModeRequest;
// Ended by a signal burrowd sent, as when it restarts SpringBoard for the
// guard or for safe mode: not a crash.
@property (nonatomic, readonly) BOOL isEndedByBurrowd;
// What the system said, such as "Process detected doing insecure drawing
// while in secure mode": the explanation in the first termination reason,
// or that reason itself.
@property (nonatomic, readonly, copy, nullable) NSString *terminationExplanation;
// The uncaught exception's name and reason, when the crash was one.
@property (nonatomic, readonly, copy, nullable) NSString *uncaughtExceptionName;
@property (nonatomic, readonly, copy, nullable) NSString *uncaughtExceptionReason;
@property (nonatomic, readonly, copy) NSArray<BurrowCrashFrame *> *crashedThreadFrames;
// Where an uncaught exception was thrown; empty for other crashes.
@property (nonatomic, readonly, copy) NSArray<BurrowCrashFrame *> *lastExceptionFrames;
// The images on the threads' stacks. Reports list only those, not every
// image loaded.
@property (nonatomic, readonly, copy) NSArray<BurrowCrashImage *> *images;
@property (nonatomic, readonly, copy, nullable) NSString *crashedThreadName;
// The tweak Burrow's loader was opening on the crashed thread, which it
// names "Burrow: loading <tweak>" meanwhile; nil otherwise.
@property (nonatomic, readonly, copy, nullable) NSString *burrowLoadingTweak;
// The watchdog killed the process while Burrow's loader was opening
// burrowLoadingTweak on the thread that stopped responding.
@property (nonatomic, readonly) BOOL hungWhileLoading;

@end

NS_ASSUME_NONNULL_END
