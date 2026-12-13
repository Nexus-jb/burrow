// SPDX-License-Identifier: Apache-2.0
//
// Memory primitives for Darwin (iOS and macOS).
//
// When the jailbreak offers hooking libraries a way to change code
// (jailbreak_memory.h), as Dopamine does from iOS 26, Burrow writes code
// through it.
//
// Otherwise code pages are made writable with VM_PROT_COPY, which gives the
// process a private copy of the page. On a jailbroken device the jailbreak
// allows the modified page to run; Burrow does not work around code signing
// itself. While a code page is writable it is not executable. Between the
// two protection changes, only code in this file runs, and the protection
// changes are made with the Mach trap directly, so patching a function that
// shares a page with mach_vm_protect cannot fault. Before it first changes a
// page this way, Burrow tries it on a page of its own that nothing runs: if
// the system refuses to make that page executable again, as iOS 26 does,
// Burrow writes no code rather than leave a function it cannot run.

#if !defined(__arm64__) && !defined(__aarch64__)
#error "Burrow supports arm64 only."
#endif

#include "memory.h"

#include "jailbreak_memory.h"

#include <dlfcn.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define LOWEST_ADDRESS ((uintptr_t)1 << 20)
#define HIGHEST_ADDRESS ((uintptr_t)1 << 47)

// _kernelrpc_mach_vm_protect_trap
#define MACH_VM_PROTECT_TRAP (-14)

size_t burrow_page_size(void) {
    return (size_t)vm_page_size;
}

static kern_return_t raw_vm_protect(mach_port_t task, uintptr_t address, size_t size, vm_prot_t protection) {
    register uintptr_t x0 __asm__("x0") = task;
    register uintptr_t x1 __asm__("x1") = address;
    register uintptr_t x2 __asm__("x2") = size;
    register uintptr_t x3 __asm__("x3") = 0;  // set_maximum
    register uintptr_t x4 __asm__("x4") = (uintptr_t)protection;
    register intptr_t x16 __asm__("x16") = MACH_VM_PROTECT_TRAP;
    __asm__ volatile("svc #0x80"
                     : "+r"(x0), "+r"(x1)
                     : "r"(x2), "r"(x3), "r"(x4), "r"(x16)
                     : "memory", "cc");
    return (kern_return_t)x0;
}

#ifdef BURROW_TESTING
static atomic_bool raw_execute_fails;
#endif

// raw_vm_protect, where a test can make changes to an executable protection
// report a failure, as they fail on iOS 26.
static kern_return_t raw_protect(mach_port_t task, uintptr_t address, size_t size, vm_prot_t protection) {
    kern_return_t result = raw_vm_protect(task, address, size, protection);
#ifdef BURROW_TESTING
    // The change is made, so that the test process keeps running.
    if ((protection & VM_PROT_EXECUTE) && atomic_load(&raw_execute_fails)) {
        result = KERN_PROTECTION_FAILURE;
    }
#endif
    return result;
}

// The jailbreak's way to change code.

typedef const struct burrow_jailbreak_memory_hooks *(*jailbreak_lookup)(uint32_t version);

static pthread_once_t lookup_once = PTHREAD_ONCE_INIT;
static jailbreak_lookup lookup;

static void find_lookup(void) {
    lookup = (jailbreak_lookup)dlsym(RTLD_DEFAULT, BURROW_JAILBREAK_MEMORY_LOOKUP);
}

static const struct burrow_jailbreak_memory_hooks *usable(const struct burrow_jailbreak_memory_hooks *table) {
    if (!table || table->version != BURROW_JAILBREAK_MEMORY_VERSION || table->size < sizeof *table ||
        !table->patch_code || !table->protect) {
        return NULL;
    }
    return table;
}

// Asked each time rather than kept: the jailbreak answers NULL until it is
// ready.
static const struct burrow_jailbreak_memory_hooks *find_jailbreak_hooks(void) {
    pthread_once(&lookup_once, find_lookup);
    return lookup ? usable(lookup(BURROW_JAILBREAK_MEMORY_VERSION)) : NULL;
}

#ifdef BURROW_TESTING
static _Atomic(const struct burrow_jailbreak_memory_hooks *) test_hooks;
static atomic_bool test_hooks_set;

const struct burrow_jailbreak_memory_hooks *burrow_find_jailbreak_memory_hooks(void) {
    return find_jailbreak_hooks();
}

void burrow_set_jailbreak_memory_hooks(const struct burrow_jailbreak_memory_hooks *table) {
    atomic_store(&test_hooks, table);
    atomic_store(&test_hooks_set, true);
}

void burrow_use_jailbreak_memory_lookup(void) {
    atomic_store(&test_hooks_set, false);
}

static const struct burrow_jailbreak_memory_hooks *jailbreak_hooks(void) {
    return atomic_load(&test_hooks_set) ? usable(atomic_load(&test_hooks)) : find_jailbreak_hooks();
}
#else
static const struct burrow_jailbreak_memory_hooks *jailbreak_hooks(void) {
    return find_jailbreak_hooks();
}
#endif

// A page of Burrow's own code that nothing runs, to try changing a code page
// on before changing one that holds a function.
#define PROBE_SIZE 16384
__asm__(".section __TEXT,__burrow_probe,regular,pure_instructions\n"
        ".p2align 14\n"
        ".globl _burrow_probe_page\n"
        ".private_extern _burrow_probe_page\n"
        "_burrow_probe_page:\n"
        ".space 16384\n"
        ".text\n");
extern const unsigned char burrow_probe_page[PROBE_SIZE];

enum { PROBE_UNKNOWN, PROBE_WORKS, PROBE_FAILS };
static pthread_mutex_t probe_lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_int probe_result = PROBE_UNKNOWN;

static bool find_mapping(uintptr_t address, uintptr_t *start, uintptr_t *end, vm_prot_t *prot);

// Makes the probe page writable, writes the same word back, and makes it
// executable again, as burrow_write_code does.
static bool probe(void) {
    const size_t page = burrow_page_size();
    const uintptr_t address = (uintptr_t)burrow_probe_page;
    uintptr_t start, end;
    vm_prot_t prot;
    if (page > PROBE_SIZE || (address & (page - 1)) != 0) {
        // Never on the devices Burrow supports, whose pages are 16 KiB.
        return true;
    }
    if (!find_mapping(address, &start, &end, &prot) || !(prot & VM_PROT_EXECUTE)) {
        return false;
    }
    const mach_port_t task = mach_task_self();
    if (raw_protect(task, address, page, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) {
        return false;
    }
    volatile uint32_t *word = (volatile uint32_t *)address;
    *word = *word;
    return raw_protect(task, address, page, prot) == KERN_SUCCESS;
}

// Whether Burrow can change code pages itself in this process.
static bool raw_code_writes_work(void) {
    int result = atomic_load(&probe_result);
    if (result == PROBE_UNKNOWN) {
        pthread_mutex_lock(&probe_lock);
        result = atomic_load(&probe_result);
        if (result == PROBE_UNKNOWN) {
            result = probe() ? PROBE_WORKS : PROBE_FAILS;
            atomic_store(&probe_result, result);
        }
        pthread_mutex_unlock(&probe_lock);
    }
    return result == PROBE_WORKS;
}

#ifdef BURROW_TESTING
bool burrow_raw_code_writes_work(void) {
    return raw_code_writes_work();
}

void burrow_set_raw_execute_failure(bool fail_execute) {
    pthread_mutex_lock(&probe_lock);
    atomic_store(&raw_execute_fails, fail_execute);
    atomic_store(&probe_result, PROBE_UNKNOWN);
    pthread_mutex_unlock(&probe_lock);
}
#endif

static int portable_protection(vm_prot_t prot) {
    return ((prot & VM_PROT_READ) ? BURROW_PROT_READ : 0) |
           ((prot & VM_PROT_WRITE) ? BURROW_PROT_WRITE : 0) |
           ((prot & VM_PROT_EXECUTE) ? BURROW_PROT_EXEC : 0);
}

// Finds the innermost mapping that contains `address`.
static bool find_mapping(uintptr_t address, uintptr_t *start, uintptr_t *end, vm_prot_t *prot) {
    natural_t depth = 0;
    for (;;) {
        vm_address_t at = (vm_address_t)address;
        vm_size_t size = 0;
        struct vm_region_submap_info_64 info;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &at, &size, &depth, (vm_region_recurse_info_t)&info,
                                 &count) != KERN_SUCCESS) {
            return false;
        }
        if (at > address) {
            return false;
        }
        if (info.is_submap) {
            depth++;
            continue;
        }
        *start = at;
        *end = at + size;
        *prot = info.protection;
        return true;
    }
}

bool burrow_query_region(uintptr_t address, struct burrow_region *region) {
    uintptr_t start, end;
    vm_prot_t prot;
    if (!find_mapping(address, &start, &end, &prot)) {
        return false;
    }
    // A few following mappings are enough: callers read at most a few
    // hundred bytes past the address.
    uintptr_t next_start, next_end;
    vm_prot_t next_prot;
    for (int i = 0; i < 4 && find_mapping(end, &next_start, &next_end, &next_prot) && next_start == end &&
                    next_prot == prot;
         i++) {
        end = next_end;
    }
    region->start = start;
    region->end = end;
    region->prot = portable_protection(prot);
    return true;
}

void *burrow_map_near(uintptr_t near, uint64_t max_distance, size_t size) {
    if (max_distance == 0) {
        void *memory = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        return memory == MAP_FAILED ? NULL : memory;
    }

    struct burrow_gaps gaps;
    burrow_gaps_init(&gaps, near, max_distance, size, burrow_page_size(), LOWEST_ADDRESS, HIGHEST_ADDRESS);
    uintptr_t cursor = gaps.low;
    while (cursor < gaps.high) {
        vm_address_t at = (vm_address_t)cursor;
        vm_size_t region_size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &at, &region_size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &count, &object);
        uintptr_t gap_end = kr == KERN_SUCCESS ? (uintptr_t)at : gaps.high;
        if (gap_end > cursor) {
            burrow_gaps_consider(&gaps, cursor, gap_end);
        }
        if (kr != KERN_SUCCESS || (uintptr_t)at + region_size <= cursor) {
            break;
        }
        cursor = (uintptr_t)at + region_size;
    }

    for (size_t i = 0; i < gaps.count; i++) {
        vm_address_t at = (vm_address_t)gaps.address[i];
        if (vm_allocate(mach_task_self(), &at, size, VM_FLAGS_FIXED) == KERN_SUCCESS) {
            return (void *)at;
        }
    }
    return NULL;
}

void burrow_unmap(void *address, size_t size) {
    munmap(address, size);
}

bool burrow_seal(void *address, size_t size) {
    const struct burrow_jailbreak_memory_hooks *jailbreak = jailbreak_hooks();
    if (jailbreak) {
        if (jailbreak->protect(mach_task_self(), (mach_vm_address_t)(uintptr_t)address, size, false,
                               VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
            return false;
        }
    } else if (mprotect(address, size, PROT_READ | PROT_EXEC) != 0) {
        return false;
    }
    sys_icache_invalidate(address, size);
    return true;
}

// Writes code through the jailbreak, a word at a time from the last word to
// the first, as the raw path does. If a word fails, the words already
// written are put back.
static bool jailbreak_write_code(const struct burrow_jailbreak_memory_hooks *jailbreak, uintptr_t address,
                                 const uint32_t *words, size_t count) {
    uint32_t saved[8];
    uint32_t copy[8];
    memcpy(saved, (const void *)address, 4 * count);
    memcpy(copy, words, 4 * count);
    for (size_t i = count; i-- > 0;) {
        if (jailbreak->patch_code((void *)(address + 4 * i), &copy[i], 4) != KERN_SUCCESS) {
            for (size_t j = i; j < count; j++) {
                if (memcmp((const void *)(address + 4 * j), &saved[j], 4) != 0) {
                    jailbreak->patch_code((void *)(address + 4 * j), &saved[j], 4);
                }
            }
            return false;
        }
    }
    return true;
}

bool burrow_write_code(uintptr_t address, const uint32_t *words, size_t count) {
    enum { MAX_WORDS = 8 };
    if (count == 0 || count > MAX_WORDS) {
        return false;
    }
    const size_t page = burrow_page_size();
    const uintptr_t first = address & ~(uintptr_t)(page - 1);
    const uintptr_t last = (address + 4 * count - 1) & ~(uintptr_t)(page - 1);
    const size_t pages = (last - first) / page + 1;
    if (pages > 2) {
        return false;
    }

    vm_prot_t restore[2];
    for (size_t i = 0; i < pages; i++) {
        uintptr_t start, end;
        if (!find_mapping(first + i * page, &start, &end, &restore[i]) || !(restore[i] & VM_PROT_READ)) {
            return false;
        }
    }
    const struct burrow_jailbreak_memory_hooks *jailbreak = jailbreak_hooks();
    if (jailbreak) {
        return jailbreak_write_code(jailbreak, address, words, count);
    }
    if (!raw_code_writes_work()) {
        return false;
    }
    uint32_t copy[MAX_WORDS];
    for (size_t i = 0; i < count; i++) {
        copy[i] = words[i];
    }
    const mach_port_t task = mach_task_self();

    // From here until the protections are restored, nothing outside this
    // function may run: the pages being written are not executable.
    size_t changed = 0;
    while (changed < pages &&
           raw_protect(task, first + changed * page, page, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) ==
               KERN_SUCCESS) {
        changed++;
    }
    bool ok = changed == pages;
    if (ok) {
        volatile uint32_t *code = (volatile uint32_t *)address;
        for (size_t i = count; i-- > 0;) {
            code[i] = copy[i];
        }
    }
    for (size_t i = 0; i < changed; i++) {
        if (raw_protect(task, first + i * page, page, restore[i]) != KERN_SUCCESS) {
            ok = false;
        }
    }
    sys_icache_invalidate((void *)address, 4 * count);
    return ok;
}

// Writes memory through the jailbreak, which writes whole words: the words
// around the bytes are written with what they hold. If it fails, what it
// held is written back.
static bool jailbreak_write_memory(const struct burrow_jailbreak_memory_hooks *jailbreak, uintptr_t address,
                                   const void *data, size_t size) {
    const uintptr_t start = address & ~(uintptr_t)3;
    const uintptr_t end = (address + size + 3) & ~(uintptr_t)3;
    const size_t length = end - start;
    unsigned char *saved = malloc(length);
    unsigned char *words = malloc(length);
    bool ok = saved && words;
    if (ok) {
        memcpy(saved, (const void *)start, length);
        memcpy(words, saved, length);
        memcpy(words + (address - start), data, size);
        ok = jailbreak->patch_code((void *)start, words, length) == KERN_SUCCESS;
        if (!ok && memcmp((const void *)start, saved, length) != 0) {
            jailbreak->patch_code((void *)start, saved, length);
        }
    }
    free(saved);
    free(words);
    return ok;
}

bool burrow_write_memory(uintptr_t address, const void *data, size_t size) {
    if (size == 0) {
        return true;
    }
    const size_t page = burrow_page_size();
    const uintptr_t first = address & ~(uintptr_t)(page - 1);
    const uintptr_t last = (address + size - 1) & ~(uintptr_t)(page - 1);
    const size_t pages = (last - first) / page + 1;
    if (pages > BURROW_WRITE_MAX_PAGES || address + size < address) {
        return false;
    }

    vm_prot_t restore[BURROW_WRITE_MAX_PAGES];
    bool writable = true;
    bool readable = true;
    for (size_t i = 0; i < pages; i++) {
        uintptr_t start, end;
        if (!find_mapping(first + i * page, &start, &end, &restore[i])) {
            return false;
        }
        writable = writable && (restore[i] & VM_PROT_WRITE);
        readable = readable && (restore[i] & VM_PROT_READ);
    }
    // Code goes through the jailbreak when it offers a way.
    const struct burrow_jailbreak_memory_hooks *jailbreak = writable ? NULL : jailbreak_hooks();
    if (jailbreak) {
        return readable && jailbreak_write_memory(jailbreak, address, data, size);
    }
    if (!writable && !raw_code_writes_work()) {
        return false;
    }
    // The source may be on one of the pages being changed, so copy it
    // first.
    unsigned char *copy = malloc(size);
    if (!copy) {
        return false;
    }
    memcpy(copy, data, size);
    const mach_port_t task = mach_task_self();

    size_t changed = 0;
    while (changed < pages &&
           raw_protect(task, first + changed * page, page, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) ==
               KERN_SUCCESS) {
        changed++;
    }
    bool ok = changed == pages;
    if (ok) {
        volatile unsigned char *target = (volatile unsigned char *)address;
        for (size_t i = 0; i < size; i++) {
            target[i] = copy[i];
        }
    }
    for (size_t i = 0; i < changed; i++) {
        if (raw_protect(task, first + i * page, page, restore[i]) != KERN_SUCCESS) {
            ok = false;
        }
    }
    sys_icache_invalidate((void *)address, size);
    free(copy);
    return ok;
}
