// SPDX-License-Identifier: Apache-2.0
//
// The scenario tweaks (see docs/scenarios.md). This file is built once per
// tweak, with TWEAK naming which one, for example -DTWEAK=OWN_CRASH for
// ScenarioOwnCrash.dylib. Every tweak's filter matches every scenario
// program, so each scenario runs with all of them loaded, as on a device
// with many tweaks; each tweak acts only in the scenarios it is part of,
// which it tells from the program's name, and stays idle in the others.
//
// The tweaks hook the program's methods with the Objective-C runtime, as
// hooking libraries do for methods, so their code is on the stack the way
// a real tweak's is. No tail calls, so that every hook keeps its frame.

#include <objc/message.h>
#include <objc/runtime.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define BYSTANDER 1
#define IDLE 2
#define OWN_CRASH 3
#define THROWS 4
#define LOAD_CRASH 5
#define SUITE 6
#define SUITE_HELPER 7
#define KIT 8
#define HOOK_FIRST 9
#define HOOK_SECOND 10
#define LATE_CRASH 11
#define CALLER 12
#define FORMATTER 13
#define TAGGER 14
#define TAG_READER 15
#define FLAKY 16

#ifndef TWEAK
#error "TWEAK must name the tweak to build"
#endif

#define HOOK __attribute__((noinline, disable_tail_calls))

typedef id (*title_function)(id, SEL, id);
typedef void (*run_function)(id, SEL);

__attribute__((unused)) static int in_scenario(const char *name) {
    const char *prefix = "scenario-";
    const char *program = getprogname();
    return strncmp(program, prefix, strlen(prefix)) == 0 && strcmp(program + strlen(prefix), name) == 0;
}

// Replaces one of the program's methods and returns the one it replaced.
__attribute__((unused)) static IMP hook(const char *selector, IMP replacement) {
    Class host = objc_getClass("BurrowScenarioHost");
    Method method = host ? class_getInstanceMethod(host, sel_registerName(selector)) : NULL;
    return method ? method_setImplementation(method, replacement) : NULL;
}

__attribute__((unused)) static unsigned long length_of(id object) {
    return ((unsigned long (*)(id, SEL))objc_msgSend)(object, sel_registerName("length"));
}

__attribute__((unused)) static HOOK void write_to_null(void) {
    volatile int *volatile nowhere = NULL;
    *nowhere = 1;
}

// The address of a thing that is not an object.
#define BROKEN_OBJECT ((id)(uintptr_t)0x10)

// The key two tweaks share: a selector is the same pointer in every image.
#define TAG_KEY ((const void *)sel_registerName("burrowScenarioTag"))

__attribute__((unused)) static title_function original_title;
__attribute__((unused)) static run_function original_run;

#if TWEAK == BYSTANDER
// In every scenario: hooks -run and only calls the original. In
// "host-broken-object" it also reads the item's length before the program
// does, as a tweak that logs its argument would.
static HOOK void run_hook(id self, SEL command) {
    original_run(self, command);
}

static HOOK id title_hook(id self, SEL command, id item) {
    unsigned long length = length_of(item);
    (void)length;
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    original_run = (run_function)hook("run", (IMP)run_hook);
    if (in_scenario("host-broken-object")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == IDLE
// Loaded in every scenario, and does nothing.
__attribute__((constructor)) static void start(void) {
}

#elif TWEAK == OWN_CRASH
// "own-crash": its hook writes through a null pointer.
static HOOK id title_hook(id self, SEL command, id item) {
    write_to_null();
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("own-crash")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == THROWS
// "exception": its hook adds nil to an array, and Foundation throws.
static HOOK id title_hook(id self, SEL command, id item) {
    id list = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSMutableArray"), sel_registerName("array"));
    ((void (*)(id, SEL, id))objc_msgSend)(list, sel_registerName("addObject:"), nil);
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("exception")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == LOAD_CRASH
// "load-crash": crashes in its constructor, while the loader opens it.
__attribute__((constructor, disable_tail_calls)) static void start(void) {
    if (in_scenario("load-crash")) {
        write_to_null();
    }
}

#elif TWEAK == SUITE
// "suite": the main part of a package of two. It hooks -run and calls the
// original; its helper, ScenarioSuiteHelper, crashes.
static HOOK void run_hook(id self, SEL command) {
    original_run(self, command);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("suite")) {
        original_run = (run_function)hook("run", (IMP)run_hook);
    }
}

#elif TWEAK == SUITE_HELPER
// "suite": the second part of ScenarioSuite's package, which crashes.
static HOOK id title_hook(id self, SEL command, id item) {
    write_to_null();
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("suite")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == KIT
// "library": its hook calls its own library, libScenarioKit.dylib, which
// its package installs outside the tweak directory, and which crashes.
extern unsigned long scenario_kit_measure(const char *text);

static HOOK id title_hook(id self, SEL command, id item) {
    unsigned long measured = scenario_kit_measure(NULL);
    (void)measured;
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("library")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == HOOK_FIRST
// "shared-hook" and "shared-hook-argument": the first of two tweaks that
// hook -titleForItem:. In "shared-hook" its hook writes through a null
// pointer; in "shared-hook-argument" it reads the item's length, which is
// fine with the strings the program passes.
static HOOK id title_hook(id self, SEL command, id item) {
    if (in_scenario("shared-hook")) {
        write_to_null();
    } else {
        unsigned long length = length_of(item);
        (void)length;
    }
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("shared-hook") || in_scenario("shared-hook-argument")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == HOOK_SECOND
// "shared-hook" and "shared-hook-argument": the second tweak that hooks
// -titleForItem:. It hooks it when -run starts, after every tweak was
// loaded, so its hook comes first and calls ScenarioHookFirst's. In
// "shared-hook-argument" it passes on an object that is not one.
static HOOK id title_hook(id self, SEL command, id item) {
    return original_title(self, command, in_scenario("shared-hook-argument") ? BROKEN_OBJECT : item);
}

static HOOK void run_hook(id self, SEL command) {
    if (!original_title) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
    original_run(self, command);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("shared-hook") || in_scenario("shared-hook-argument")) {
        original_run = (run_function)hook("run", (IMP)run_hook);
    }
}

#elif TWEAK == LATE_CRASH
// "late-crash": its hook sets the program's title to a number, and returns.
// The program crashes later, in its own code, when it asks the title for
// its length.
static HOOK id title_hook(id self, SEL command, id item) {
    id number = ((id (*)(id, SEL, int))objc_msgSend)((id)objc_getClass("NSNumber"), sel_registerName("numberWithInt:"), 42);
    ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setTitle:"), number);
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("late-crash")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == CALLER
// "other-tweak": when -run starts, it asks the program for the title of a
// nil item, which the method does not take. ScenarioFormatter's hook of the
// method is what crashes.
static HOOK void run_hook(id self, SEL command) {
    id title = ((id (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("titleForItem:"), nil);
    (void)title;
    original_run(self, command);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("other-tweak")) {
        original_run = (run_function)hook("run", (IMP)run_hook);
    }
}

#elif TWEAK == FORMATTER
// "other-tweak": its hook measures the item's text, trusting that the item
// is never nil, as the method promises.
static HOOK id title_hook(id self, SEL command, id item) {
    const char *text = ((const char *(*)(id, SEL))objc_msgSend)(item, sel_registerName("UTF8String"));
    size_t length = strlen(text);
    (void)length;
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("other-tweak")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == TAGGER
// "combination": tags the program's object with a number when -run starts.
// Alone, nothing goes wrong.
static HOOK void run_hook(id self, SEL command) {
    id number = ((id (*)(id, SEL, int))objc_msgSend)((id)objc_getClass("NSNumber"), sel_registerName("numberWithInt:"), 7);
    objc_setAssociatedObject(self, TAG_KEY, number, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    original_run(self, command);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("combination")) {
        original_run = (run_function)hook("run", (IMP)run_hook);
    }
}

#elif TWEAK == TAG_READER
// "combination": reads the same tag, expecting a string. Alone, it finds no
// tag and nothing goes wrong; with ScenarioTagger, the program throws.
static HOOK id title_hook(id self, SEL command, id item) {
    id tag = objc_getAssociatedObject(self, TAG_KEY);
    if (tag) {
        unsigned long length = length_of(tag);
        (void)length;
    }
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("combination")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#elif TWEAK == FLAKY
// "flaky": crashes at one place on odd runs and another on even ones; the
// runner numbers the runs in BURROW_SCENARIO_LAUNCH.
static HOOK void crash_on_odd_runs(void) {
    volatile int *volatile nowhere = NULL;
    *nowhere = 1;
}

static HOOK void crash_on_even_runs(void) {
    volatile int *volatile nowhere = NULL;
    *nowhere = 2;
}

static HOOK id title_hook(id self, SEL command, id item) {
    const char *launch = getenv("BURROW_SCENARIO_LAUNCH");
    if (launch && atoi(launch) % 2 == 0) {
        crash_on_even_runs();
    } else {
        crash_on_odd_runs();
    }
    return original_title(self, command, item);
}

__attribute__((constructor)) static void start(void) {
    if (in_scenario("flaky")) {
        original_title = (title_function)hook("titleForItem:", (IMP)title_hook);
    }
}

#else
#error "unknown TWEAK"
#endif
