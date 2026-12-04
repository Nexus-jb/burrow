// SPDX-License-Identifier: Apache-2.0
//
// BurrowSpringBoardProbe: a test tweak for checking Safe Mode in SpringBoard
// on a device. The test package puts it in the system's tweak directory with
// a filter for SpringBoard. It does nothing until "sudo burrow-tests
// springboard" arms it: the command writes BurrowSpringBoardProbe.armed next
// to this library as root, posts NOTIFICATION, and removes the file again.
// Then, five seconds later, the tweak crashes SpringBoard in its own code,
// at the same place every time, so that the crash points to it. Safe Mode
// turns it off on the third such crash within ten minutes. Only root can arm
// it, an armed file older than two minutes is ignored, and each arming
// crashes SpringBoard once.

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <limits.h>
#include <notify.h>
#include <stdbool.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif
#ifndef ptrauth_strip
#define ptrauth_strip(value, key) (value)
#endif

#define NOTIFICATION "com.nexusjb.burrow-tests.crash-springboard"

// No tail calls, so the tweak's frames stay on the stack, as in real tweaks.
__attribute__((noinline, disable_tail_calls, visibility("default"))) void burrow_springboard_probe_crash(void);

__attribute__((disable_tail_calls)) void burrow_springboard_probe_crash(void) {
    volatile int *volatile target = 0;
    *target = 1;
}

static bool armed(void) {
    Dl_info info;
    bool (*function)(void) = armed;
    void *self = ptrauth_strip(*(void **)&function, ptrauth_key_function_pointer);
    if (!dladdr(self, &info) || !info.dli_fname) {
        return false;
    }
    const char *slash = strrchr(info.dli_fname, '/');
    if (!slash) {
        return false;
    }
    static const char name[] = "BurrowSpringBoardProbe.armed";
    char path[PATH_MAX];
    size_t directory = (size_t)(slash - info.dli_fname) + 1;
    if (directory + sizeof name > sizeof path) {
        return false;
    }
    memcpy(path, info.dli_fname, directory);
    memcpy(path + directory, name, sizeof name);
    struct stat file;
    if (stat(path, &file) != 0 || file.st_uid != 0) {
        return false;
    }
    time_t age = time(NULL) - file.st_mtime;
    return age >= 0 && age <= 120;
}

__attribute__((constructor)) static void watch(void) {
    int token;
    notify_register_dispatch(NOTIFICATION, &token, dispatch_get_main_queue(), ^(int received) {
        (void)received;
        if (!armed()) {
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            burrow_springboard_probe_crash();
        });
    });
}
