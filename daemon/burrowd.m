// SPDX-License-Identifier: Apache-2.0
//
// burrowd: watches the crash report directories and hands every new report
// to the crash log, to Safe Mode and to the guard. launchd starts it from
// Library/LaunchDaemons in the jailbreak root.
//
// The guard: Burrow is the only tweak loader and hooking engine, so when a
// process crashes inside Burrow with no tweak suspected, or SpringBoard
// crashes twice in the trial after an install or an upgrade, it turns every
// tweak off (BurrowTurnTweaksOff) until the user turns them back on, and
// restarts SpringBoard so it runs without them.

#import <Foundation/Foundation.h>

#import "inspect.h"
#import "service.h"
#import "state.h"

#include <fcntl.h>
#include <os/log.h>
#include <unistd.h>

// How long to wait after a directory changes: the system writes a report
// in more than one step.
static const int64_t SettleSeconds = 3;
// A full look every few minutes, for directories created after start.
static const int64_t RescanSeconds = 300;
// launchd starts SpringBoard again whenever it quits.
static NSString *const SpringBoardPath = @"/System/Library/CoreServices/SpringBoard.app/SpringBoard";

int main(void) {
    @autoreleasepool {
        if (!BurrowJailbreakRoot()) {
            os_log_error(OS_LOG_DEFAULT, "burrowd: cannot find the jailbreak root");
            return 1;
        }
        BurrowServicePaths *paths = [BurrowServicePaths systemPaths];
        [[NSFileManager defaultManager] createDirectoryAtPath:paths.crashLogDirectory
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        [[NSString stringWithFormat:@"%d\n", getpid()] writeToFile:BurrowDaemonPIDPath()
                                                          atomically:YES
                                                            encoding:NSUTF8StringEncoding
                                                               error:NULL];

        BurrowService *service = [[BurrowService alloc] initWithPaths:paths];
        dispatch_queue_t queue = dispatch_queue_create("com.nexusjb.burrowd", DISPATCH_QUEUE_SERIAL);
        void (^scan)(void) = ^{
            @autoreleasepool {
                // While every tweak is off, the guard has nothing more to do:
                // crashes then are not Burrow's.
                BOOL off = BurrowTweaksOffRecord() != nil;
                NSDate *since = off ? nil : BurrowLoaderActiveSince();
                service.safeModeSince = since;
                service.guardSince = since;
                NSDictionary *trial = [NSDictionary dictionaryWithContentsOfFile:BurrowTrialPath()];
                NSDate *until = [trial[@"Until"] isKindOfClass:[NSDate class]] ? trial[@"Until"] : nil;
                service.guardTrialUntil = until;
                NSDate *engineSince = off ? nil : BurrowEngineActiveSince();
                service.engineGuardSince = engineSince;
                service.engineTrialUntil = until;
                NSUInteger logged = [service scan];
                NSString *reason = since ? service.guardReason : nil;
                if (!reason && engineSince) {
                    reason = service.engineGuardReason;
                }
                if (reason) {
                    NSError *error = nil;
                    if (BurrowTurnTweaksOff(reason, &error)) {
                        os_log_error(OS_LOG_DEFAULT, "burrowd: turned every tweak off: %{public}@", reason);
                        // SpringBoard comes back from a crash in about a
                        // second, before its report is written, so the one
                        // running now loaded its tweaks. Restarted, it comes
                        // back without them.
                        if (BurrowAskToQuit(SpringBoardPath, [NSDate date]).count) {
                            os_log(OS_LOG_DEFAULT, "burrowd: restarted SpringBoard without tweaks");
                        }
                    } else {
                        os_log_error(OS_LOG_DEFAULT, "burrowd: cannot turn the tweaks off (%{public}@): %{public}@",
                                     reason, error.localizedDescription);
                    }
                    [service resetGuard];
                    [service resetEngineGuard];
                }
                if (logged) {
                    os_log(OS_LOG_DEFAULT, "burrowd: logged %lu crashes", (unsigned long)logged);
                }
                NSMutableDictionary *statistics = [service.statistics mutableCopy];
                statistics[@"LastScan"] = [NSDate date];
                NSData *data = [NSPropertyListSerialization dataWithPropertyList:statistics
                                                                          format:NSPropertyListXMLFormat_v1_0
                                                                         options:0
                                                                           error:NULL];
                [data writeToFile:BurrowDaemonStatisticsPath() atomically:YES];
            }
        };
        __block BOOL pending = NO;
        void (^soon)(void) = ^{
            if (pending) {
                return;
            }
            pending = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, SettleSeconds * NSEC_PER_SEC), queue, ^{
                pending = NO;
                scan();
            });
        };

        NSMutableArray *sources = [NSMutableArray array];
        for (NSString *directory in paths.reportDirectories) {
            int fd = open(directory.fileSystemRepresentation, O_EVTONLY | O_CLOEXEC);
            if (fd < 0) {
                continue;
            }
            dispatch_source_t source =
                dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd, DISPATCH_VNODE_WRITE, queue);
            dispatch_source_set_event_handler(source, soon);
            dispatch_source_set_cancel_handler(source, ^{
                close(fd);
            });
            dispatch_resume(source);
            [sources addObject:source];
        }
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, RescanSeconds * NSEC_PER_SEC),
                                  RescanSeconds * NSEC_PER_SEC, 10 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, scan);
        dispatch_resume(timer);

        dispatch_async(queue, scan);
        dispatch_main();
    }
}
