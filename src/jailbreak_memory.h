// SPDX-License-Identifier: Apache-2.0
//
// The way a jailbreak offers hooking libraries to change code where the
// process cannot do it itself.
//
// From iOS 26 the kernel no longer makes a code page executable again once
// the process has written to it. Dopamine 3 changes such pages through its
// hookd daemon, and publishes that to hooking libraries in every process as
// jb_get_memory_hooks, found with dlsym (version 1, described in Dopamine's
// libjailbreak/src/memory_hooks.h). Burrow uses it when the jailbreak
// provides it, and otherwise changes the page itself.

#ifndef BURROW_JAILBREAK_MEMORY_H
#define BURROW_JAILBREAK_MEMORY_H

#include <mach/mach.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define BURROW_JAILBREAK_MEMORY_LOOKUP "jb_get_memory_hooks"
#define BURROW_JAILBREAK_MEMORY_VERSION 1

struct burrow_jailbreak_memory_hooks {
    uint32_t version;
    uint32_t size;
    // Writes size bytes at address, both multiples of four, in this process,
    // and leaves the pages executable. A failure may leave part written.
    kern_return_t (*patch_code)(void *address, const void *data, size_t size);
    // mach_vm_protect, which can also make changed pages executable.
    kern_return_t (*protect)(mach_port_t task, mach_vm_address_t address, mach_vm_size_t size,
                             boolean_t set_maximum, vm_prot_t protection);
};

#ifdef BURROW_TESTING
// What the jailbreak provides, as Burrow finds it with dlsym; NULL when it
// provides nothing usable.
const struct burrow_jailbreak_memory_hooks *burrow_find_jailbreak_memory_hooks(void);

// Burrow uses table instead of what dlsym finds; NULL makes it change pages
// itself. burrow_use_jailbreak_memory_lookup goes back to dlsym.
void burrow_set_jailbreak_memory_hooks(const struct burrow_jailbreak_memory_hooks *table);
void burrow_use_jailbreak_memory_lookup(void);

// Whether Burrow can change a code page itself, as found by its probe. With
// fail_execute, every change it makes itself to an executable protection
// fails, as on iOS 26; either way the probe runs again.
bool burrow_raw_code_writes_work(void);
void burrow_set_raw_execute_failure(bool fail_execute);
#endif

#endif
