// SPDX-License-Identifier: Apache-2.0

#import "crash_analysis.h"

#import "tweak_filters.h"

#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <string.h>

// Frames from the crash site down that may belong to the system, Burrow or
// libraries from the jailbreak before the tweak that called them. Beyond
// this, a tweak frame is too far from the crash to suspect. Frames in the
// crash machinery (abort, exception throwing) do not count.
static const NSUInteger MaxSkippedFrames = 12;
static const NSUInteger MaxReasonLength = 300;

typedef NS_ENUM(NSInteger, BurrowImageKind) {
    BurrowImageUnknown,
    BurrowImageSystem,
    BurrowImageJailbreak,
    BurrowImageTweak,
    BurrowImageOther,
};

static NSString *without_trailing_slash(NSString *path) {
    while (path.length > 1 && [path hasSuffix:@"/"]) {
        path = [path substringToIndex:path.length - 1];
    }
    return path;
}

// The UUIDs of every architecture slice in a Mach-O file.
static void add_slice_uuids(NSData *data, uint64_t offset, NSMutableArray<NSUUID *> *uuids) {
    const uint8_t *bytes = data.bytes;
    if (offset > data.length || data.length - offset < sizeof(struct mach_header_64)) {
        return;
    }
    struct mach_header header;
    memcpy(&header, bytes + offset, sizeof header);
    uint64_t cursor = offset;
    if (header.magic == MH_MAGIC_64) {
        cursor += sizeof(struct mach_header_64);
    } else if (header.magic == MH_MAGIC) {
        cursor += sizeof(struct mach_header);
    } else {
        return;
    }
    uint64_t end = cursor + header.sizeofcmds;
    if (end > data.length) {
        return;
    }
    for (uint32_t i = 0; i < header.ncmds && end - cursor >= sizeof(struct load_command); i++) {
        struct load_command command;
        memcpy(&command, bytes + cursor, sizeof command);
        if (command.cmdsize < sizeof command || command.cmdsize > end - cursor) {
            return;
        }
        if (command.cmd == LC_UUID && command.cmdsize >= sizeof(struct uuid_command)) {
            struct uuid_command uuid;
            memcpy(&uuid, bytes + cursor, sizeof uuid);
            [uuids addObject:[[NSUUID alloc] initWithUUIDBytes:uuid.uuid]];
        }
        cursor += command.cmdsize;
    }
}

static NSArray<NSUUID *> *uuids_of_file(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];
    NSMutableArray<NSUUID *> *uuids = [NSMutableArray array];
    if (data.length < sizeof(struct fat_header)) {
        return uuids;
    }
    const uint8_t *bytes = data.bytes;
    struct fat_header fat;
    memcpy(&fat, bytes, sizeof fat);
    uint32_t magic = OSSwapBigToHostInt32(fat.magic);
    if (magic != FAT_MAGIC && magic != FAT_MAGIC_64) {
        add_slice_uuids(data, 0, uuids);
        return uuids;
    }
    // Fat headers are big-endian.
    uint32_t count = OSSwapBigToHostInt32(fat.nfat_arch);
    size_t entry = magic == FAT_MAGIC ? sizeof(struct fat_arch) : sizeof(struct fat_arch_64);
    for (uint32_t i = 0; i < count && i < 32; i++) {
        uint64_t at = sizeof fat + (uint64_t)i * entry;
        if (at + entry > data.length) {
            break;
        }
        uint64_t offset;
        if (magic == FAT_MAGIC) {
            struct fat_arch arch;
            memcpy(&arch, bytes + at, sizeof arch);
            offset = OSSwapBigToHostInt32(arch.offset);
        } else {
            struct fat_arch_64 arch;
            memcpy(&arch, bytes + at, sizeof arch);
            offset = OSSwapBigToHostInt64(arch.offset);
        }
        add_slice_uuids(data, offset, uuids);
    }
    return uuids;
}

static NSString *shortened(NSString *text) {
    if (text.length <= MaxReasonLength) {
        return text;
    }
    return [[text substringToIndex:MaxReasonLength - 3] stringByAppendingString:@"..."];
}

static NSSet<NSString *> *crash_machinery(void) {
    static NSSet<NSString *> *machinery;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        machinery = [NSSet setWithArray:@[
            @"/usr/lib/system/libsystem_kernel.dylib", @"/usr/lib/system/libsystem_pthread.dylib",
            @"/usr/lib/system/libsystem_c.dylib", @"/usr/lib/libc++abi.dylib", @"/usr/lib/libobjc.A.dylib"
        ]];
    });
    return machinery;
}

// Whether a frame of an uncaught exception's backtrace only throws it, or
// forwards a message that no method answers to the method that throws:
// the code that went wrong is below these frames. Without symbols, only the
// crash machinery's own images can be told apart.
static BOOL throws_exception(BurrowCrashFrame *frame) {
    if (frame.image.path && [crash_machinery() containsObject:frame.image.path]) {
        return YES;
    }
    NSString *symbol = frame.symbol;
    if (!symbol.length) {
        return NO;
    }
    static NSSet<NSString *> *throwing;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        throwing = [NSSet setWithArray:@[
            @"__exceptionPreprocess", @"_CFThrowFormattedException", @"___forwarding___", @"_CF_forwarding_prep_0",
            @"_CF_forwarding_prep_1", @"-[NSException raise]", @"+[NSException raise:format:]",
            @"+[NSException raise:format:arguments:]",
            // How the reports of iOS 16 name -[NSObject doesNotRecognizeSelector:].
            @"+[NSObject(NSObject) _copyDescription]"
        ]];
    });
    if ([throwing containsObject:symbol] || [symbol hasSuffix:@" doesNotRecognizeSelector:]"] ||
        [symbol hasPrefix:@"-[NSAssertionHandler handleFailureIn"]) {
        return YES;
    }
    // A return address at the very start of a function comes after a call
    // that never returns, the last one of the function before it, and the
    // report names the function after it. In CoreFoundation that call
    // throws: -[NSObject doesNotRecognizeSelector:] reads as
    // +[NSObject(NSObject) _copyDescription] + 0 on iOS 16 and as
    // +[NSObject(NSObject) instanceMethodSignatureForSelector:] + 0 on iOS 26.
    NSString *image = frame.image.name ?: frame.image.path.lastPathComponent;
    return frame.symbolOffset == 0 && [image isEqualToString:@"CoreFoundation"];
}

static NSString *location_of(BurrowCrashFrame *frame) {
    NSString *image = frame.image.name ?: frame.image.path.lastPathComponent ?: @"?";
    return frame.symbol.length ? [NSString stringWithFormat:@"%@ (%@ + %llu)", image, frame.symbol, frame.symbolOffset]
                               : [NSString stringWithFormat:@"%@ + 0x%llx", image, frame.imageOffset];
}

// Whether Burrow's loader is on the crashed thread.
static BOOL crashed_in_loader(BurrowCrashReport *report) {
    for (BurrowCrashFrame *frame in report.crashedThreadFrames) {
        NSString *name = frame.image.name ?: frame.image.path.lastPathComponent;
        // Burrow's loader, or the build of it that the tests load.
        if ([name isEqualToString:@"BurrowLoader.dylib"] || [name isEqualToString:@"BurrowLoaderTesting.dylib"]) {
            return YES;
        }
    }
    return NO;
}

// What happened, without where.
static NSString *what_happened(BurrowCrashReport *report) {
    NSString *what;
    if (report.isWatchdogKill) {
        what = @"killed by the watchdog for not responding";
    } else if (report.isKilledBySystem) {
        NSString *by = [report.terminationNamespace isEqualToString:@"RUNNINGBOARD"] ? @"RunningBoard" : @"FrontBoard";
        NSMutableArray<NSString *> *details = [NSMutableArray array];
        if (report.terminationCode) {
            [details addObject:[NSString stringWithFormat:@"0x%llx", report.terminationCode.unsignedLongLongValue]];
        }
        if (report.terminationExplanation) {
            [details addObject:report.terminationExplanation];
        }
        what = details.count ? [NSString stringWithFormat:@"killed by %@ (%@)", by, [details componentsJoinedByString:@": "]]
                             : [@"killed by " stringByAppendingString:by];
    } else if (report.uncaughtExceptionName.length) {
        what = report.uncaughtExceptionReason.length
                   ? [NSString stringWithFormat:@"uncaught %@ (%@)", report.uncaughtExceptionName,
                                                report.uncaughtExceptionReason]
                   : [@"uncaught " stringByAppendingString:report.uncaughtExceptionName];
    } else if (report.lastExceptionFrames.count) {
        // Reports from iOS 16 and earlier keep the backtrace of an uncaught
        // exception but not its name.
        what = [NSString stringWithFormat:@"an uncaught exception (%@)", report.signalName ?: report.exceptionType ?: @"abort"];
    } else if (report.exceptionType.length) {
        NSMutableArray<NSString *> *details = [NSMutableArray array];
        if (report.signalName.length) {
            [details addObject:report.signalName];
        }
        if (report.isPointerAuthenticationFailure) {
            [details addObject:@"pointer authentication failure"];
        }
        what = details.count ? [NSString stringWithFormat:@"%@ (%@)", report.exceptionType,
                                                         [details componentsJoinedByString:@", "]]
                             : report.exceptionType;
    } else {
        what = @"a crash";
    }
    return what;
}

@interface BurrowCrashAnalysis ()
@property (nonatomic, readwrite, copy) NSArray<NSString *> *tweaks;
@property (nonatomic, readwrite, copy) NSDictionary<NSString *, NSString *> *tweakPaths;
@property (nonatomic, readwrite, copy, nullable) NSString *culprit;
@property (nonatomic, readwrite, nullable) BurrowCrashFrame *culpritFrame;
@property (nonatomic, readwrite, copy) NSString *reason;
@end

@implementation BurrowCrashAnalysis
@end

@implementation BurrowCrashAnalyzer {
    NSArray<NSString *> *_tweakDirectories;
    NSArray<NSString *> *_jailbreakRoots;
    NSDictionary<NSUUID *, NSString *> *_tweakUUIDs;
    NSDictionary<NSString *, NSString *> *_tweakPaths;
}

- (instancetype)initWithTweakDirectories:(NSArray<NSString *> *)tweakDirectories
                          jailbreakRoots:(NSArray<NSString *> *)jailbreakRoots {
    self = [super init];
    if (self) {
        NSMutableArray *directories = [NSMutableArray array];
        for (NSString *directory in tweakDirectories) {
            [directories addObject:without_trailing_slash(directory)];
        }
        NSMutableArray *roots = [NSMutableArray array];
        for (NSString *root in jailbreakRoots) {
            [roots addObject:without_trailing_slash(root)];
        }
        _tweakDirectories = directories;
        _jailbreakRoots = roots;
        _tweakUUIDs = [self readTweakUUIDs];
    }
    return self;
}

// Every tweak in the tweak directories, by the UUIDs of its slices.
- (NSDictionary<NSUUID *, NSString *> *)readTweakUUIDs {
    NSMutableDictionary<NSUUID *, NSString *> *tweaks = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *paths = [NSMutableDictionary dictionary];
    NSFileManager *files = [NSFileManager defaultManager];
    for (NSString *directory in _tweakDirectories) {
        for (NSString *name in [files contentsOfDirectoryAtPath:directory error:NULL]) {
            if ([name hasPrefix:@"."] || ![name.pathExtension isEqualToString:@"dylib"]) {
                continue;
            }
            NSString *path = [directory stringByAppendingPathComponent:name];
            NSString *tweak = name.stringByDeletingPathExtension;
            for (NSUUID *uuid in uuids_of_file(path)) {
                tweaks[uuid] = tweak;
            }
            if (!paths[tweak]) {
                paths[tweak] = path;
            }
        }
    }
    _tweakPaths = paths;
    return tweaks;
}

static BOOL has_any_prefix(NSString *path, NSArray<NSString *> *prefixes) {
    for (NSString *prefix in prefixes) {
        if ([path hasPrefix:prefix]) {
            return YES;
        }
    }
    return NO;
}

- (BurrowImageKind)kindOfImage:(BurrowCrashImage *)image
                      inReport:(BurrowCrashReport *)report
                         tweak:(NSString **)tweak {
    if (!image) {
        return BurrowImageUnknown;
    }
    NSString *path = image.path ?: @"";
    NSString *name = image.uuid ? _tweakUUIDs[image.uuid] : nil;
    if (!name && [path.pathExtension isEqualToString:@"dylib"] &&
        [_tweakDirectories containsObject:path.stringByDeletingLastPathComponent]) {
        name = path.lastPathComponent.stringByDeletingPathExtension;
    }
    if (name) {
        if (tweak) {
            *tweak = name;
        }
        return BurrowImageTweak;
    }
    static NSArray<NSString *> *system;
    static NSArray<NSString *> *apps;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        system = @[ @"/System/", @"/usr/lib/", @"/usr/libexec/", @"/Applications/", @"/private/preboot/Cryptexes/",
                    @"/Developer/", @"/Library/Apple/" ];
        apps = @[ @"/private/var/containers/Bundle/Application/", @"/var/containers/Bundle/Application/" ];
    });
    if (has_any_prefix(path, system)) {
        return BurrowImageSystem;
    }
    BOOL main = (image.uuid && [image.uuid isEqual:report.mainImageUUID]) ||
                (path.length && [path isEqualToString:report.processPath]);
    if (main) {
        return BurrowImageOther;
    }
    // Before the apps: RootHide keeps its jailbreak root among them, in
    // /var/containers/Bundle/Application/.jbroot-*.
    for (NSString *root in _jailbreakRoots) {
        if ([path hasPrefix:[root stringByAppendingString:@"/"]]) {
            return BurrowImageJailbreak;
        }
    }
    if (has_any_prefix(path, apps)) {
        return BurrowImageOther;
    }
    // A path the report hid, or one Safe Mode cannot place.
    return BurrowImageUnknown;
}

// Walks frames from the crash site. The first tweak found is the suspect,
// unless the process's own code or too many other frames come first.
- (NSString *)culpritInFrames:(NSArray<BurrowCrashFrame *> *)frames
                     inReport:(BurrowCrashReport *)report
                        frame:(BurrowCrashFrame **)found {
    NSSet<NSString *> *machinery = crash_machinery();
    NSUInteger skipped = 0;
    for (BurrowCrashFrame *frame in frames) {
        if (frame.image.path && [machinery containsObject:frame.image.path]) {
            continue;
        }
        NSString *tweak = nil;
        switch ([self kindOfImage:frame.image inReport:report tweak:&tweak]) {
        case BurrowImageTweak:
            if (found) {
                *found = frame;
            }
            return tweak;
        case BurrowImageOther:
            // The app's own code is closer to the crash than any tweak.
            return nil;
        case BurrowImageSystem:
        case BurrowImageJailbreak:
        case BurrowImageUnknown:
            break;
        }
        if (++skipped > MaxSkippedFrames) {
            return nil;
        }
    }
    return nil;
}

- (BurrowCrashAnalysis *)analyzeReport:(BurrowCrashReport *)report {
    BurrowCrashAnalysis *analysis = [[BurrowCrashAnalysis alloc] init];
    NSMutableSet<NSString *> *tweaks = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSString *> *paths = [NSMutableDictionary dictionary];
    for (BurrowCrashImage *image in report.images) {
        NSString *tweak = nil;
        if ([self kindOfImage:image inReport:report tweak:&tweak] == BurrowImageTweak) {
            [tweaks addObject:tweak];
            // Found by path: name it under the first tweak directory, the
            // way the package manager lists it.
            NSString *path = _tweakPaths[tweak]
                                 ?: [_tweakDirectories.firstObject stringByAppendingPathComponent:image.path.lastPathComponent];
            if (path && !paths[tweak]) {
                paths[tweak] = path;
            }
        }
    }
    // The tweak Burrow's loader was opening. Thread names are cut at 63
    // bytes, so a long name is completed from the tweak directory.
    NSString *opening = report.burrowLoadingTweak;
    if (opening && !_tweakPaths[opening]) {
        NSArray<NSString *> *longer = [_tweakPaths.allKeys
            filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"self BEGINSWITH %@", opening]];
        opening = longer.count == 1 ? longer.firstObject : opening;
    }
    if (opening) {
        [tweaks addObject:opening];
        if (!paths[opening]) {
            paths[opening] = _tweakPaths[opening]
                                 ?: [_tweakDirectories.firstObject
                                        stringByAppendingPathComponent:[opening stringByAppendingPathExtension:@"dylib"]];
        }
    }
    // Tweaks with no code on any stack are not in the report: their filters
    // say they were loaded.
    for (NSString *tweak in [self.filters tweaksLoadedInReport:report]) {
        [tweaks addObject:tweak];
        if (!paths[tweak]) {
            paths[tweak] = _tweakPaths[tweak] ?: [self.filters pathOfTweak:tweak];
        }
    }
    analysis.tweaks = [tweaks.allObjects sortedArrayUsingSelector:@selector(compare:)];
    analysis.tweakPaths = paths;

    // Where an uncaught exception was thrown says more than where the
    // process stopped.
    BurrowCrashFrame *frame = nil;
    NSString *culprit = [self culpritInFrames:report.lastExceptionFrames inReport:report frame:&frame];
    if (!culprit) {
        culprit = [self culpritInFrames:report.crashedThreadFrames inReport:report frame:&frame];
    }
    // A crash in dyld or the Objective-C runtime while Burrow's loader opened
    // a tweak, before any of its code ran: that tweak is the suspect. So is
    // the tweak being opened when the process stopped responding, with no
    // other tweak on the hung thread; a hang stackshot lists no frames.
    BOOL loading = NO;
    if (!culprit && opening && (crashed_in_loader(report) || report.hungWhileLoading)) {
        culprit = opening;
        frame = nil;
        loading = YES;
    }
    // A hang while a tweak was being opened says so, wherever it stopped.
    loading = loading || report.hungWhileLoading;
    analysis.culprit = culprit;
    analysis.culpritFrame = culprit ? frame : nil;

    // Where it happened: the suspect; or else where an uncaught exception
    // was thrown, since its crashed thread only rethrows it from the run
    // loop, the same for every exception; or else the first frame of the
    // crashed thread past the crash machinery.
    BurrowCrashFrame *where = analysis.culpritFrame;
    for (BurrowCrashFrame *candidate in report.lastExceptionFrames) {
        if (where) {
            break;
        }
        if (!throws_exception(candidate)) {
            where = candidate;
        }
    }
    for (BurrowCrashFrame *candidate in report.crashedThreadFrames) {
        if (where) {
            break;
        }
        if (!(candidate.image.path && [crash_machinery() containsObject:candidate.image.path])) {
            where = candidate;
        }
    }
    // Where a process the system killed was waiting says nothing, unless a
    // tweak was running there.
    if (report.isKilledBySystem && !analysis.culprit) {
        where = nil;
    }
    NSString *what = what_happened(report);
    if (loading) {
        what = [NSString stringWithFormat:@"%@ while %@ was being loaded", what, opening];
    }
    analysis.reason = shortened(where ? [NSString stringWithFormat:@"%@ in %@", what, location_of(where)] : what);
    return analysis;
}

@end
