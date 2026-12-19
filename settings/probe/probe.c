// SPDX-License-Identifier: Apache-2.0
//
// A diagnostic library for the Settings app, used while building Burrow
// Settings. It records the view controllers that Settings shows, the
// PSListController subclasses it has, and the classes of the images that
// make up Settings, so that we know where a Tweaks row can go on each iOS
// version. It changes nothing in Settings. It is not shipped.
//
// The record goes to /var/mobile/Documents/burrow-settings-probe.log, or,
// if Settings may not write there, to its temporary directory.

#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

static FILE *probe_log;

static void open_log(void) {
    const char *paths[] = {"/var/mobile/Documents/burrow-settings-probe.log",
                           "/var/mobile/Library/Logs/burrow-settings-probe.log"};
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]) && !probe_log; i++) {
        probe_log = fopen(paths[i], "a");
    }
    if (!probe_log) {
        const char *tmp = getenv("TMPDIR");
        char path[1024];
        snprintf(path, sizeof(path), "%s/burrow-settings-probe.log", tmp ? tmp : "/tmp");
        probe_log = fopen(path, "a");
        os_log(OS_LOG_DEFAULT, "BurrowSettingsProbe: writing to %{public}s", path);
    }
}

static void say(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void say(const char *format, ...) {
    char line[2048];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(line, sizeof(line), format, arguments);
    va_end(arguments);
    if (probe_log) {
        fprintf(probe_log, "%s\n", line);
        fflush(probe_log);
    }
    os_log(OS_LOG_DEFAULT, "BurrowSettingsProbe: %{public}s", line);
}

// Objective-C messages from C.
static id send(id object, const char *selector) {
    if (!object) {
        return NULL;
    }
    SEL sel = sel_registerName(selector);
    if (!class_respondsToSelector(object_getClass(object), sel)) {
        return NULL;
    }
    return ((id(*)(id, SEL))objc_msgSend)(object, sel);
}

static long send_long(id object, const char *selector) {
    if (!object) {
        return -1;
    }
    SEL sel = sel_registerName(selector);
    if (!class_respondsToSelector(object_getClass(object), sel)) {
        return -1;
    }
    return ((long (*)(id, SEL))objc_msgSend)(object, sel);
}

static id send_index(id object, const char *selector, long index) {
    SEL sel = sel_registerName(selector);
    if (!object || !class_respondsToSelector(object_getClass(object), sel)) {
        return NULL;
    }
    return ((id(*)(id, SEL, long))objc_msgSend)(object, sel, index);
}

// The text of an NSString, or "-".
static const char *text(id string) {
    if (!string) {
        return "-";
    }
    Class string_class = objc_getClass("NSString");
    SEL kind = sel_registerName("isKindOfClass:");
    if (!((bool (*)(id, SEL, Class))objc_msgSend)(string, kind, string_class)) {
        return "(not a string)";
    }
    const char *utf8 = ((const char *(*)(id, SEL))objc_msgSend)(string, sel_registerName("UTF8String"));
    return utf8 ? utf8 : "-";
}

static bool inherits_from(Class cls, const char *name) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        if (strcmp(class_getName(c), name) == 0) {
            return true;
        }
    }
    return false;
}

static void chain_of(Class cls, char *out, size_t size) {
    out[0] = 0;
    int depth = 0;
    for (Class c = cls; c && depth < 10; c = class_getSuperclass(c), depth++) {
        if (depth) {
            strlcat(out, " < ", size);
        }
        strlcat(out, class_getName(c), size);
    }
}

static void describe(id controller, const char *what) {
    Class cls = object_getClass(controller);
    char chain[1024];
    chain_of(cls, chain, sizeof(chain));
    const char *image = class_getImageName(cls);
    say("%s: %s", what, chain);
    say("  image: %s", image ? image : "-");
    say("  title: %s", text(send(controller, "title")));
    id navigation = send(controller, "navigationController");
    if (navigation) {
        id stack = send(navigation, "viewControllers");
        long count = send_long(stack, "count");
        say("  navigation: %s, %ld deep", class_getName(object_getClass(navigation)), count);
        for (long i = 0; i < count && i < 8; i++) {
            id item = send_index(stack, "objectAtIndex:", i);
            say("    %ld. %s", i, item ? class_getName(object_getClass(item)) : "-");
        }
    }
    id split = send(controller, "splitViewController");
    if (split) {
        say("  split view: %s", class_getName(object_getClass(split)));
    }
    if (inherits_from(cls, "PSListController")) {
        // Specifiers are loaded by the time a list appears.
        id specifiers = send(controller, "specifiers");
        long count = send_long(specifiers, "count");
        say("  specifiers: %ld", count);
        for (long i = 0; i < count && i < 80; i++) {
            id specifier = send_index(specifiers, "objectAtIndex:", i);
            id name = send(specifier, "name");
            id identifier = send(specifier, "identifier");
            long cell = send_long(specifier, "cellType");
            id detail = send(specifier, "detailControllerClass");
            say("    %ld. [%ld] %s (%s)%s%s", i, cell, text(name), text(identifier), detail ? " -> " : "",
                detail ? class_getName((Class)detail) : "");
        }
    }
}

// Every class of the images whose path has one of the words, and every
// PSListController subclass in the process.
static void dump_classes(const char *when) {
    say("== classes (%s)", when);
    const char *words[] = {"Preferences", "Settings", "PreferencesUI"};
    uint32_t images = _dyld_image_count();
    for (uint32_t i = 0; i < images; i++) {
        const char *path = _dyld_get_image_name(i);
        bool wanted = false;
        for (size_t w = 0; w < sizeof(words) / sizeof(words[0]); w++) {
            if (strstr(path, words[w])) {
                wanted = true;
            }
        }
        if (!wanted) {
            continue;
        }
        unsigned int count = 0;
        const char **names = objc_copyClassNamesForImage(path, &count);
        say("image %s: %u classes", path, count);
        for (unsigned int c = 0; c < count; c++) {
            say("  class %s", names[c]);
        }
        free(names);
    }
    int total = objc_getClassList(NULL, 0);
    Class *classes = calloc((size_t)total, sizeof(Class));
    total = objc_getClassList(classes, total);
    say("== PSListController subclasses");
    for (int i = 0; i < total; i++) {
        if (inherits_from(classes[i], "PSListController")) {
            const char *image = class_getImageName(classes[i]);
            say("  %s (%s)", class_getName(classes[i]), image ? image : "-");
        }
    }
    free(classes);
    const char *known[] = {"PSUIPrefsListController", "PSGGeneralController", "PSListController",
                           "PSRootController",        "PreferencesAppController", "PSSpecifier",
                           "PSSplitViewController",   "PSUIAppsListController"};
    for (size_t k = 0; k < sizeof(known) / sizeof(known[0]); k++) {
        say("class %s: %s", known[k], objc_getClass(known[k]) ? "present" : "absent");
    }
}

static void (*original_view_did_appear)(id, SEL, bool);
static void probe_view_did_appear(id self, SEL cmd, bool animated) {
    original_view_did_appear(self, cmd, animated);
    describe(self, "appeared");
    static bool dumped;
    if (!dumped) {
        dumped = true;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            dump_classes("3 seconds after the first screen");
        });
    }
}

static void (*original_push)(id, SEL, id, bool);
static void probe_push(id self, SEL cmd, id controller, bool animated) {
    say("push onto %s: %s", class_getName(object_getClass(self)),
        controller ? class_getName(object_getClass(controller)) : "-");
    original_push(self, cmd, controller, animated);
}

static void (*original_show_detail)(id, SEL, id, id);
static void probe_show_detail(id self, SEL cmd, id controller, id sender) {
    say("show detail in %s: %s", class_getName(object_getClass(self)),
        controller ? class_getName(object_getClass(controller)) : "-");
    original_show_detail(self, cmd, controller, sender);
}

static id (*original_root_specifiers)(id, SEL);
static id probe_root_specifiers(id self, SEL cmd) {
    id specifiers = original_root_specifiers(self, cmd);
    static int calls;
    if (calls++ < 3) {
        say("-[%s specifiers]: %ld", class_getName(object_getClass(self)), send_long(specifiers, "count"));
    }
    return specifiers;
}

static void replace(const char *class_name, const char *selector, IMP replacement, IMP *original) {
    Class cls = objc_getClass(class_name);
    Method method = cls ? class_getInstanceMethod(cls, sel_registerName(selector)) : NULL;
    if (!method) {
        say("cannot watch -[%s %s]: not found", class_name, selector);
        return;
    }
    // Only the class's own method, so that a subclass's override is not
    // replaced with its superclass's.
    if (!class_addMethod(cls, sel_registerName(selector), method_getImplementation(method),
                         method_getTypeEncoding(method))) {
        method = class_getInstanceMethod(cls, sel_registerName(selector));
    } else {
        method = class_getInstanceMethod(cls, sel_registerName(selector));
    }
    *original = method_setImplementation(method, replacement);
    say("watching -[%s %s]", class_name, selector);
}

__attribute__((constructor)) static void start(void) {
    open_log();
    char version[64] = "?", machine[64] = "?";
    size_t size = sizeof(version);
    sysctlbyname("kern.osproductversion", version, &size, NULL, 0);
    size = sizeof(machine);
    sysctlbyname("hw.machine", machine, &size, NULL, 0);
    time_t now = time(NULL);
    char date[64];
    strftime(date, sizeof(date), "%Y-%m-%d %H:%M:%S", localtime(&now));
    say("==== Burrow Settings probe, %s, %s, iOS %s, pid %d, %s", date, machine, version, getpid(),
        _dyld_get_image_name(0));
    replace("UIViewController", "viewDidAppear:", (IMP)probe_view_did_appear, (IMP *)&original_view_did_appear);
    replace("UINavigationController", "pushViewController:animated:", (IMP)probe_push, (IMP *)&original_push);
    replace("UISplitViewController", "showDetailViewController:sender:", (IMP)probe_show_detail,
            (IMP *)&original_show_detail);
    if (objc_getClass("PSUIPrefsListController")) {
        replace("PSUIPrefsListController", "specifiers", (IMP)probe_root_specifiers,
                (IMP *)&original_root_specifiers);
    } else {
        say("PSUIPrefsListController is not loaded yet");
    }
}
