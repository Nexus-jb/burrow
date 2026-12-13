// SPDX-License-Identifier: Apache-2.0
//
// Tests of how Burrow writes code on Darwin (src/memory_darwin.c): through
// the jailbreak's way to change code when it offers one, as Dopamine does
// from iOS 26 (src/jailbreak_memory.h), and by itself only once its probe
// found that the system makes a changed page executable again.
//
// The jailbreak's way is replaced here by a table that counts its calls and
// passes them on: to the jailbreak's own table when there is one, and
// otherwise to a copy of the page made executable again, as Burrow itself
// would.

#include <burrow/burrow.h>

#include "internal.h"
#include "jailbreak_memory.h"
#include "memory.h"
#include "pac.h"

#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef uint64_t (*fn)(uint64_t);

uint64_t t_plain(uint64_t);
uint64_t t_adr(uint64_t);
uint64_t t_adrp(uint64_t);
uint64_t t_ldr_x(uint64_t);
uint64_t t_ldr_w(uint64_t);
uint64_t t_chain(uint64_t);
uint64_t t_foreign(uint64_t);
uint64_t t_duplicate(uint64_t);
uint64_t t_memory(uint64_t);

static const char *current;
static int failures;
static int checks;

#define CHECK(condition)                                                                   \
    do {                                                                                   \
        checks++;                                                                          \
        if (!(condition)) {                                                                \
            failures++;                                                                    \
            fprintf(stderr, "[memory] %s: line %d: %s\n", current, __LINE__, #condition); \
        }                                                                                  \
    } while (0)

static const uint64_t inputs[] = { 0, 3, 100 };
#define INPUT_COUNT (sizeof inputs / sizeof inputs[0])

static uintptr_t address_of(fn function) {
    return burrow_code_address((const void *)function);
}

// The table under test.

static const struct burrow_jailbreak_memory_hooks *jailbreak;
static int patch_calls;
static int protect_calls;
static int fail_patch_call;  // The call that fails, counted from 1; 0: none.
static bool fail_protect;
static bool misaligned;
static uintptr_t last_address;
static size_t last_size;

// A copy of each page, made executable again, as a jailbreak without its
// own way allows.
static kern_return_t copy_pages(void *address, const void *data, size_t size) {
    const uintptr_t page = vm_page_size;
    const uintptr_t first = (uintptr_t)address & ~(page - 1);
    const uintptr_t last = ((uintptr_t)address + size - 1) & ~(page - 1);
    kern_return_t result = KERN_SUCCESS;
    for (uintptr_t at = first; at <= last && result == KERN_SUCCESS; at += page) {
        result = vm_protect(mach_task_self(), at, page, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    }
    if (result == KERN_SUCCESS) {
        memcpy(address, data, size);
    }
    for (uintptr_t at = first; at <= last; at += page) {
        kern_return_t restored = vm_protect(mach_task_self(), at, page, false, VM_PROT_READ | VM_PROT_EXECUTE);
        if (result == KERN_SUCCESS) {
            result = restored;
        }
    }
    sys_icache_invalidate(address, size);
    return result;
}

static kern_return_t counted_patch(void *address, const void *data, size_t size) {
    patch_calls++;
    last_address = (uintptr_t)address;
    last_size = size;
    if (((uintptr_t)address & 3) || (size & 3)) {
        misaligned = true;
        return KERN_INVALID_ARGUMENT;
    }
    if (fail_patch_call && patch_calls == fail_patch_call) {
        return KERN_FAILURE;
    }
    return jailbreak ? jailbreak->patch_code(address, data, size) : copy_pages(address, data, size);
}

static kern_return_t counted_protect(mach_port_t task, mach_vm_address_t address, mach_vm_size_t size,
                                     boolean_t set_maximum, vm_prot_t protection) {
    protect_calls++;
    if (fail_protect) {
        return KERN_PROTECTION_FAILURE;
    }
    return jailbreak ? jailbreak->protect(task, address, size, set_maximum, protection)
                     : vm_protect(task, (vm_address_t)address, (vm_size_t)size, set_maximum, protection);
}

static struct burrow_jailbreak_memory_hooks counted = {
    BURROW_JAILBREAK_MEMORY_VERSION,
    sizeof(struct burrow_jailbreak_memory_hooks),
    counted_patch,
    counted_protect,
};

static void reset_counts(void) {
    patch_calls = 0;
    protect_calls = 0;
    fail_patch_call = 0;
    fail_protect = false;
    misaligned = false;
}

// A target's results and first words, to compare after a failed hook.
struct snapshot {
    uint64_t results[INPUT_COUNT];
    uint32_t words[4];
};

static void take(fn target, struct snapshot *snapshot) {
    for (size_t i = 0; i < INPUT_COUNT; i++) {
        snapshot->results[i] = target(inputs[i]);
    }
    memcpy(snapshot->words, (const void *)address_of(target), sizeof snapshot->words);
}

static bool unchanged(fn target, const struct snapshot *before) {
    if (memcmp(before->words, (const void *)address_of(target), sizeof before->words) != 0) {
        return false;
    }
    for (size_t i = 0; i < INPUT_COUNT; i++) {
        if (target(inputs[i]) != before->results[i]) {
            return false;
        }
    }
    return true;
}

static fn plain_original;
static uint64_t plain_replacement(uint64_t x) {
    return plain_original(x) * 2 + 1;
}

static fn other_original;
static uint64_t other_replacement(uint64_t x) {
    return other_original(x) * 3;
}

static burrow_status hook(fn target, uint64_t (*replacement)(uint64_t), fn *original) {
    *original = NULL;
    return burrow_hook_function((void *)address_of(target), (void *)address_of(replacement), (void **)original);
}

// Hooks go through the jailbreak's way when it offers one.
static void test_jailbreak_way(void) {
    current = "the jailbreak's way";
    burrow_set_jailbreak_memory_hooks(&counted);
    reset_counts();
    struct snapshot before;
    take(t_plain, &before);
    CHECK(hook(t_plain, plain_replacement, &plain_original) == BURROW_OK);
    CHECK(patch_calls >= 1);
    CHECK(protect_calls >= 1);
    CHECK(!misaligned);
    for (size_t i = 0; i < INPUT_COUNT; i++) {
        CHECK(plain_original && plain_original(inputs[i]) == before.results[i]);
        CHECK(t_plain(inputs[i]) == before.results[i] * 2 + 1);
    }
}

// A word the jailbreak cannot write: the words written before it are put
// back, and the target runs as before.
static void test_jailbreak_failure(void) {
    current = "a word the jailbreak cannot write";
    static const struct burrow_test_options four_words = { false, 4, false };
    burrow_set_test_options(&four_words);
    burrow_set_jailbreak_memory_hooks(&counted);
    reset_counts();
    struct snapshot before;
    take(t_adr, &before);
    // The last word is written first, and the next one fails.
    fail_patch_call = 2;
    CHECK(hook(t_adr, other_replacement, &other_original) == BURROW_ERR_PROTECTION);
    CHECK(patch_calls >= 3);
    CHECK(unchanged(t_adr, &before));

    current = "trampolines the jailbreak cannot make executable";
    reset_counts();
    fail_protect = true;
    take(t_adrp, &before);
    CHECK(hook(t_adrp, other_replacement, &other_original) == BURROW_ERR_PROTECTION);
    CHECK(patch_calls == 0);
    CHECK(unchanged(t_adrp, &before));
    burrow_set_test_options(NULL);
}

// Bytes at any address: the jailbreak writes whole words, with the
// neighbors' bytes as they were.
static void test_jailbreak_memory(void) {
    current = "bytes through the jailbreak";
    burrow_set_jailbreak_memory_hooks(&counted);
    reset_counts();
    const uintptr_t at = address_of(t_memory) + 5;
    uint8_t before[12];
    memcpy(before, (const void *)(at - 5), sizeof before);
    const uint8_t bytes[3] = { 0xAA, 0xBB, 0xCC };
    CHECK(burrow_write_memory(at, bytes, sizeof bytes));
    CHECK(patch_calls == 1 && !misaligned);
    CHECK(last_address == at - 1 && last_size == 4);
    uint8_t after[12];
    memcpy(after, (const void *)(at - 5), sizeof after);
    CHECK(memcmp(after, before, 5) == 0);
    CHECK(memcmp(after + 5, bytes, sizeof bytes) == 0);
    CHECK(memcmp(after + 8, before + 8, 4) == 0);
    CHECK(burrow_write_memory(at, before + 5, sizeof bytes));
    CHECK(t_memory(1) == 2);

    current = "bytes the jailbreak cannot write";
    reset_counts();
    fail_patch_call = 1;
    CHECK(!burrow_write_memory(at, bytes, sizeof bytes));
    memcpy(after, (const void *)(at - 5), sizeof after);
    CHECK(memcmp(after, before, sizeof before) == 0);
    CHECK(t_memory(1) == 2);
}

// A table Burrow does not know is not used.
static void test_unknown_tables(void) {
    struct burrow_jailbreak_memory_hooks tables[3] = { counted, counted, counted };
    tables[0].version = BURROW_JAILBREAK_MEMORY_VERSION + 1;
    tables[1].size = 8;
    tables[2].patch_code = NULL;
    const fn targets[3] = { t_ldr_x, t_chain, t_foreign };
    const bool raw = burrow_raw_code_writes_work();
    for (size_t i = 0; i < 3; i++) {
        current = i == 0 ? "a later version" : i == 1 ? "a shorter table" : "a table without a function";
        burrow_set_jailbreak_memory_hooks(&tables[i]);
        reset_counts();
        struct snapshot before;
        take(targets[i], &before);
        burrow_status status = hook(targets[i], other_replacement, &other_original);
        CHECK(patch_calls == 0 && protect_calls == 0);
        if (raw) {
            CHECK(status == BURROW_OK);
            CHECK(targets[i](3) == before.results[1] * 3);
        } else {
            CHECK(status == BURROW_ERR_PROTECTION);
            CHECK(unchanged(targets[i], &before));
        }
    }
}

// Without the jailbreak's way, Burrow writes code itself only when its probe
// found that a changed page becomes executable again. Where it does not, as
// on iOS 26, the target is left as it was.
static void test_probe(void) {
    current = "a system that refuses";
    burrow_set_jailbreak_memory_hooks(NULL);
    burrow_set_raw_execute_failure(true);
    CHECK(!burrow_raw_code_writes_work());
    struct snapshot before;
    take(t_ldr_w, &before);
    CHECK(hook(t_ldr_w, other_replacement, &other_original) == BURROW_ERR_PROTECTION);
    CHECK(unchanged(t_ldr_w, &before));
    const uint32_t nop = 0xD503201Fu;
    CHECK(!burrow_write_memory(address_of(t_ldr_w), &nop, sizeof nop));
    CHECK(unchanged(t_ldr_w, &before));

    current = "this system";
    burrow_set_raw_execute_failure(false);
    const bool raw = burrow_raw_code_writes_work();
    take(t_duplicate, &before);
    burrow_status status = hook(t_duplicate, other_replacement, &other_original);
    if (raw) {
        CHECK(status == BURROW_OK);
        CHECK(t_duplicate(3) == before.results[1] * 3);
    } else {
        CHECK(status == BURROW_ERR_PROTECTION);
        CHECK(unchanged(t_duplicate, &before));
    }
    printf("[memory] this system %s changed code pages to Burrow\n", raw ? "allows" : "does not allow");
}

static void report_crash(int signal_number) {
    char line[128] = "[memory] crashed in ";
    size_t length = strlen(line);
    for (const char *c = current ? current : "setup"; *c && length < sizeof line - 16; c++) {
        line[length++] = *c;
    }
    line[length++] = ' ';
    line[length++] = '(';
    line[length++] = (char)('0' + signal_number / 10 % 10);
    line[length++] = (char)('0' + signal_number % 10);
    line[length++] = ')';
    line[length++] = '\n';
    (void)!write(STDERR_FILENO, line, length);
    _exit(128 + signal_number);
}

int main(void) {
    static const int signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP };
    for (size_t i = 0; i < sizeof signals / sizeof signals[0]; i++) {
        signal(signals[i], report_crash);
    }
    jailbreak = burrow_find_jailbreak_memory_hooks();
    printf("[memory] the jailbreak %s a way to change code\n", jailbreak ? "offers" : "does not offer");

    test_jailbreak_way();
    test_jailbreak_failure();
    test_jailbreak_memory();
    test_unknown_tables();
    test_probe();

    if (failures) {
        fprintf(stderr, "[memory] %d of %d checks failed\n", failures, checks);
        return 1;
    }
    printf("[memory] %d checks passed\n", checks);
    return 0;
}
