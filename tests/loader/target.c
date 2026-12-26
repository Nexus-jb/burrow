// SPDX-License-Identifier: Apache-2.0
//
// The process that the loader tests load the loader into:
//
//   loader-target <loader>
//
// It prints the test tweaks whose constructors ran, in order, on one line.
// Built twice: as loader-target, which has the Objective-C class
// BurrowLoaderPlainClass and does not use Foundation, and as LoaderTarget
// inside LoaderTarget.app, which has a bundle identifier and uses
// Foundation, like an app.
//
// It exits with 77 when the system will not map the loader's code from
// where it is: on iOS 18.1.1 with RootHide, none from /tmp, where the tests
// build their stand-in roots.
//
// It closes the loader once it has run, as Dopamine's systemhook does.
//
// For the tests of SpringBoard's safe mode, BURROW_TEST_THEN says what it
// does after it prints: wait waits for a signal, kill-itself sends itself
// SIGSEGV with kill(), as a Safe Mode button does, raise-itself with
// raise(), fault reads from an address that is not mapped, and
// kill-from-thread sends itself SIGSEGV with kill() from another thread,
// which blocks it, so that the kernel gives it to the main thread while it
// runs its own code after a page fault, as on iOS 16.3.1.

#include <dlfcn.h>
#include <mach/mach_time.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <signal.h>
#include <sys/mman.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char loaded[4096];

// Called by each test tweak's constructor.
__attribute__((visibility("default"))) void burrow_loader_record(const char *name);

void burrow_loader_record(const char *name) {
    size_t used = strlen(loaded);
    snprintf(loaded + used, sizeof loaded - used, "%s%s", used ? " " : "", name);
}

// The other thread of kill-from-thread: it blocks SIGSEGV, so that the
// kernel cannot give it the signal, and sends it once the main thread
// spins.
static void *send_from_thread(void *unused) {
    (void)unused;
    sigset_t segv;
    sigemptyset(&segv);
    sigaddset(&segv, SIGSEGV);
    pthread_sigmask(SIG_BLOCK, &segv, NULL);
    usleep(300000);
    kill(getpid(), SIGSEGV);
    return NULL;
}

// The main thread of kill-from-thread: a page fault, then its own code
// only, with no system call, for five seconds at most.
static int spin_after_page_fault(void) {
    volatile char *page = mmap(NULL, 16384, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    pthread_t sender;
    if (page == MAP_FAILED || pthread_create(&sender, NULL, send_from_thread, NULL) != 0) {
        return 5;
    }
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    uint64_t limit = mach_absolute_time() + 5000000000ull * timebase.denom / timebase.numer;
    page[0] = 1;
    while (mach_absolute_time() < limit) {
    }
    return 3;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: %s <loader>\n", argv[0]);
        return 2;
    }
#ifndef BURROW_LOADER_APP
    Class plain = objc_allocateClassPair(objc_getClass("NSObject"), "BurrowLoaderPlainClass", 0);
    if (!plain) {
        fprintf(stderr, "cannot create BurrowLoaderPlainClass\n");
        return 3;
    }
    objc_registerClassPair(plain);
#endif
    // NAME=VALUE for the target to set before it opens the loader.
    const char *variable = getenv("BURROW_TEST_SET_VARIABLE");
    if (variable) {
        char name[64];
        const char *equals = strchr(variable, '=');
        if (equals && (size_t)(equals - variable) < sizeof name) {
            memcpy(name, variable, (size_t)(equals - variable));
            name[equals - variable] = '\0';
            setenv(name, equals + 1, 1);
        }
    }
    void *handle = dlopen(argv[1], RTLD_NOW);
    if (!handle) {
        const char *error = dlerror();
        fprintf(stderr, "%s\n", error);
        return error && strstr(error, "sandbox blocked mmap") ? 77 : 4;
    }
    // As Dopamine's systemhook does: the loader has run, and nothing keeps
    // it loaded but itself.
    dlclose(handle);
    printf("%s\n", loaded);
    fflush(stdout);
    const char *then = getenv("BURROW_TEST_THEN");
    if (then && strcmp(then, "kill-itself") == 0) {
        kill(getpid(), SIGSEGV);
    } else if (then && strcmp(then, "raise-itself") == 0) {
        raise(SIGSEGV);
    } else if (then && strcmp(then, "fault") == 0) {
        volatile int *nowhere = (volatile int *)(uintptr_t)16;
        return *nowhere;
    } else if (then && strcmp(then, "kill-from-thread") == 0) {
        return spin_after_page_fault();
    }
    if (then && strcmp(then, "wait") == 0) {
        for (;;) {
            pause();
        }
    }
    return then && strcmp(then, "kill-itself") == 0 ? 3 : 0;
}
