// SPDX-License-Identifier: Apache-2.0

#import "state.h"

#include "jbroot.h"

#include <errno.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

NSString *BurrowJailbreakRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char path[PATH_MAX];
        if (burrow_jailbreak_root(path, sizeof path)) {
            root = @(path);
        }
    });
    return root;
}

NSString *BurrowJailbreakPath(NSString *path) {
    NSString *root = BurrowJailbreakRoot();
    if (!root) {
        // Programs check BurrowJailbreakRoot() before they get here.
        fprintf(stderr, "Burrow cannot find the jailbreak root.\n");
        abort();
    }
    return [root stringByAppendingString:path];
}

NSString *BurrowDisplayPath(NSString *path) {
    NSString *root = BurrowJailbreakRoot();
    if (!root) {
        return nil;
    }
#ifdef BURROW_ROOTHIDE
    NSString *shown = @"";
#else
    NSString *shown = root;
#endif
    char resolved[PATH_MAX];
    NSString *real = realpath(root.fileSystemRepresentation, resolved) ? @(resolved) : root;
    for (NSString *prefix in @[ [root stringByAppendingString:@"/"], [real stringByAppendingString:@"/"] ]) {
        if ([path hasPrefix:prefix]) {
            return [NSString stringWithFormat:@"%@/%@", shown, [path substringFromIndex:prefix.length]];
        }
    }
    return nil;
}

NSString *BurrowSystemLoaderPath(void) {
    return BurrowJailbreakPath(@"/usr/lib/TweakLoader.dylib");
}

NSString *BurrowSystemEnginePath(void) {
    return BurrowJailbreakPath(@"/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate");
}

NSString *BurrowLoaderPath(void) {
    return BurrowJailbreakPath(@"/usr/lib/burrow/BurrowLoader.dylib");
}

NSString *BurrowEnginePath(void) {
    return BurrowJailbreakPath(@"/usr/lib/burrow/CydiaSubstrate.framework/CydiaSubstrate");
}

NSString *BurrowDaemonPIDPath(void) {
    return BurrowJailbreakPath(@"/var/lib/burrow/burrowd.pid");
}

NSString *BurrowDaemonStatisticsPath(void) {
    return BurrowJailbreakPath(@"/var/lib/burrow/burrowd.plist");
}

NSString *BurrowTrialPath(void) {
    return BurrowJailbreakPath(@"/var/lib/burrow/trial.plist");
}

NSString *BurrowGuardPath(void) {
    return BurrowJailbreakPath(@"/var/lib/burrow/guard.plist");
}

NSString *BurrowTweaksOffPath(void) {
    // Beside the loader settings: every process that loads tweaks can read
    // that directory.
    return BurrowJailbreakPath(@"/etc/burrow/tweaks-off");
}

const NSTimeInterval BurrowTrialLength = 15 * 60;

static NSError *state_error(NSString *description) {
    return [NSError errorWithDomain:@"BurrowState" code:1 userInfo:@{ NSLocalizedDescriptionKey : description }];
}

BOOL BurrowStartTrial(NSError **error) {
    for (NSString *link in @[ BurrowSystemLoaderPath(), BurrowSystemEnginePath() ]) {
        if (lutimes(link.fileSystemRepresentation, NULL) != 0) {
            if (error) {
                *error = state_error([NSString stringWithFormat:@"%@: %s", link, strerror(errno)]);
            }
            return NO;
        }
    }
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:BurrowTrialLength];
    if (![@{ @"Until" : until } writeToFile:BurrowTrialPath() atomically:YES]) {
        if (error) {
            *error = state_error([NSString stringWithFormat:@"%@ cannot be written", BurrowTrialPath()]);
        }
        return NO;
    }
    return YES;
}

BOOL BurrowTurnTweaksOff(NSString *reason, NSError **error) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *marker = BurrowTweaksOffPath();
    [files createDirectoryAtPath:marker.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES
                         attributes:nil
                              error:NULL];
    // The marker first: it is what keeps tweaks out.
    if (![[NSData data] writeToFile:marker atomically:YES]) {
        if (error) {
            *error = state_error([NSString stringWithFormat:@"%@ cannot be written", marker]);
        }
        return NO;
    }
    [@{ @"Date" : [NSDate date], @"Reason" : reason } writeToFile:BurrowGuardPath() atomically:YES];
    [files removeItemAtPath:BurrowTrialPath() error:NULL];
    return YES;
}

BOOL BurrowTurnTweaksBackOn(NSError **error) {
    NSString *marker = BurrowTweaksOffPath();
    if (unlink(marker.fileSystemRepresentation) != 0 && errno != ENOENT) {
        if (error) {
            *error = state_error([NSString stringWithFormat:@"%@ cannot be removed: %s", marker, strerror(errno)]);
        }
        return NO;
    }
    [[NSFileManager defaultManager] removeItemAtPath:BurrowGuardPath() error:NULL];
    return BurrowStartTrial(error);
}

NSDictionary *BurrowTweaksOffRecord(void) {
    if (![[NSFileManager defaultManager] fileExistsAtPath:BurrowTweaksOffPath()]) {
        return nil;
    }
    NSDictionary *record = [NSDictionary dictionaryWithContentsOfFile:BurrowGuardPath()];
    return record ?: @{};
}

static NSString *real_path(NSString *path) {
    char resolved[PATH_MAX];
    return realpath(path.fileSystemRepresentation, resolved) ? @(resolved) : nil;
}

NSString *BurrowOwnerOfFile(NSString *path) {
    NSString *target = real_path(path);
    if (!target) {
        return @"none";
    }
    for (NSString *burrow in @[ BurrowLoaderPath(), BurrowEnginePath() ]) {
        if ([target isEqualToString:real_path(burrow) ?: @""]) {
            return @"Burrow";
        }
    }
    if ([target.lowercaseString containsString:@"ellekit"]) {
        return @"ElleKit";
    }
    return target;
}

NSDate *BurrowLoaderActiveSince(void) {
    if (![BurrowOwnerOfFile(BurrowSystemLoaderPath()) isEqualToString:@"Burrow"]) {
        return nil;
    }
    struct stat info;
    if (lstat(BurrowSystemLoaderPath().fileSystemRepresentation, &info) != 0) {
        return nil;
    }
    return [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)info.st_mtimespec.tv_sec];
}

NSDate *BurrowEngineActiveSince(void) {
    if (![BurrowOwnerOfFile(BurrowSystemEnginePath()) isEqualToString:@"Burrow"]) {
        return nil;
    }
    struct stat info;
    if (lstat(BurrowSystemEnginePath().fileSystemRepresentation, &info) != 0) {
        return nil;
    }
    return [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)info.st_mtimespec.tv_sec];
}

pid_t BurrowDaemonPID(void) {
    NSString *text = [NSString stringWithContentsOfFile:BurrowDaemonPIDPath() encoding:NSUTF8StringEncoding error:NULL];
    pid_t pid = (pid_t)text.intValue;
    // EPERM: the process exists but belongs to another user.
    return pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) ? pid : 0;
}

BOOL BurrowTweakInjectionOffInRoot(NSString *root) {
    NSString *marker = [root stringByAppendingPathComponent:@"basebin/.safe_mode"];
    return [[NSFileManager defaultManager] fileExistsAtPath:marker];
}

BOOL BurrowTweakInjectionOff(void) {
    NSString *root = BurrowJailbreakRoot();
    return root ? BurrowTweakInjectionOffInRoot(root) : NO;
}
