// SPDX-License-Identifier: Apache-2.0
//
// The program the scenario tweaks are loaded into (see docs/scenarios.md).
// It is installed once per scenario, as scenario-<scenario>, so that
// each scenario is a process of its own for Safe Mode, and the tweaks tell
// from the program's name what to do.
//
// Run with no arguments on a device, where the jailbreak loads the tweak
// loader. The tests on macOS run it with the loader to open:
//
//   scenario-<scenario> <loader>
//
// Built without ARC: one scenario hands a method an object that is not one,
// which ARC would retain before the call.

#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

@interface BurrowScenarioHost : NSObject
@property (nonatomic, copy) NSString *title;
// Item is never nil, and it is always a string.
- (NSString *)titleForItem:(NSString *)item;
- (void)run;
@end

static int is_scenario(const char *name) {
    const char *prefix = "scenario-";
    const char *program = getprogname();
    return strncmp(program, prefix, strlen(prefix)) == 0 && strcmp(program + strlen(prefix), name) == 0;
}

// The program's own bug in "host-bug".
__attribute__((noinline, disable_tail_calls)) static void host_bug(void) {
    volatile int *volatile nowhere = NULL;
    *nowhere = 1;
}

@implementation BurrowScenarioHost

// Built with optimizations, it ends in a tail call, as optimized apps'
// methods often do: its own frame is gone from the stack by the time
// Foundation uses the item, so a crash there shows the caller's frame. The
// tests on macOS check the scenarios that depend on it.
- (NSString *)titleForItem:(NSString *)item {
    return [@"Item " stringByAppendingString:item];
}

- (void)run {
    self.title = @"Burrow scenarios";
    // The program's own bug in "host-broken-object": an object that is not one.
    NSString *item = is_scenario("host-broken-object") ? (NSString *)(uintptr_t)0x10 : @"one";
    NSString *title = [self titleForItem:item];
    if (is_scenario("host-bug")) {
        host_bug();
    }
    printf("%s, %lu\n", title.UTF8String, (unsigned long)self.title.length);
}

- (void)dealloc {
    [_title release];
    [super dealloc];
}

@end

int main(int argc, char **argv) {
    if (argc == 2 && !dlopen(argv[1], RTLD_NOW)) {
        fprintf(stderr, "%s\n", dlerror());
        return 4;
    }
    @autoreleasepool {
        BurrowScenarioHost *host = [[BurrowScenarioHost alloc] init];
        [host run];
        [host release];
    }
    printf("burrow-scenario: finished without crashing\n");
    return 0;
}
