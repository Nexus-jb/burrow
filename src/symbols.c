// SPDX-License-Identifier: Apache-2.0
//
// Image and symbol lookup through dyld's image list and each image's
// LC_SYMTAB, written from the Mach-O file format documentation.

#include "symbols.h"

#include "pac.h"

#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <uuid/uuid.h>

enum { MAX_SECTIONS = 256 };

#ifndef MH_DYLIB_IN_CACHE
#define MH_DYLIB_IN_CACHE 0x80000000u
#endif

static bool same_file(const char *a, const char *b) {
    char resolved_a[PATH_MAX];
    char resolved_b[PATH_MAX];
    return realpath(a, resolved_a) && realpath(b, resolved_b) && strcmp(resolved_a, resolved_b) == 0;
}

const void *burrow_image_named(const char *path) {
    if (!path) {
        return NULL;
    }
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strcmp(name, path) == 0) {
            return _dyld_get_image_header(i);
        }
    }
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && same_file(name, path)) {
            return _dyld_get_image_header(i);
        }
    }
    return NULL;
}

static bool image_slide(const void *image, intptr_t *slide) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        if (_dyld_get_image_header(i) == image) {
            *slide = _dyld_get_image_vmaddr_slide(i);
            return true;
        }
    }
    return false;
}

// What one image's load commands say about its symbols.
struct image_layout {
    const struct symtab_command *symtab;
    const struct segment_command_64 *linkedit;
    const uint8_t *uuid;
    // The flags of each section, by the one-based number nlist entries use.
    uint32_t section_flags[MAX_SECTIONS];
};

static bool read_layout(const struct mach_header_64 *header, struct image_layout *layout) {
    memset(layout, 0, sizeof *layout);
    if (header->magic != MH_MAGIC_64) {
        return false;
    }
    unsigned section_number = 0;
    const uint8_t *cursor = (const uint8_t *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmd == LC_SYMTAB) {
            layout->symtab = (const struct symtab_command *)command;
        } else if (command->cmd == LC_UUID) {
            layout->uuid = ((const struct uuid_command *)command)->uuid;
        } else if (command->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
            if (strncmp(segment->segname, SEG_LINKEDIT, sizeof segment->segname) == 0) {
                layout->linkedit = segment;
            }
            const struct section_64 *sections = (const struct section_64 *)(segment + 1);
            for (uint32_t s = 0; s < segment->nsects; s++) {
                section_number++;
                if (section_number < MAX_SECTIONS) {
                    layout->section_flags[section_number] = sections[s].flags;
                }
            }
        }
        cursor += command->cmdsize;
    }
    return true;
}

// The address a defined nlist entry names, as a signed function pointer
// when it is in code.
static void *symbol_address(const struct image_layout *layout, const struct nlist_64 *symbol, intptr_t slide) {
    uintptr_t address = (uintptr_t)(symbol->n_value + (uint64_t)slide);
    // n_sect is one byte, so it always indexes the table.
    uint32_t flags = layout->section_flags[symbol->n_sect];
    if (flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)) {
        return burrow_function_pointer(address);
    }
    return (void *)address;
}

static bool is_definition(const struct nlist_64 *symbol) {
    return !(symbol->n_type & N_STAB) && (symbol->n_type & N_TYPE) == N_SECT;
}

// Searches one image's symbol table.
static void *find_in_image(const struct mach_header_64 *header, intptr_t slide, const char *name) {
    struct image_layout layout;
    if (!read_layout(header, &layout) || !layout.symtab || !layout.linkedit) {
        return NULL;
    }
    const struct symtab_command *symtab = layout.symtab;
    const struct segment_command_64 *linkedit = layout.linkedit;
    const uintptr_t linkedit_base = (uintptr_t)(linkedit->vmaddr + (uint64_t)slide - linkedit->fileoff);
    const struct nlist_64 *symbols = (const struct nlist_64 *)(linkedit_base + symtab->symoff);
    const char *strings = (const char *)(linkedit_base + symtab->stroff);
    for (uint32_t i = 0; i < symtab->nsyms; i++) {
        const struct nlist_64 *symbol = &symbols[i];
        if (!is_definition(symbol)) {
            continue;
        }
        uint32_t offset = symbol->n_un.n_strx;
        if (offset == 0 || offset >= symtab->strsize || strcmp(strings + offset, name) != 0) {
            continue;
        }
        return symbol_address(&layout, symbol, slide);
    }
    return NULL;
}

// The shared cache keeps the symbols its images do not export (static
// functions and variables, Objective-C methods) out of the images, in a
// file of its own next to the cache. Substrate's MSFindSymbol finds them,
// and tweaks and the jailbreaks' own hooks rely on it: RootHide's launchd
// asserts on IOSurface's __iosService, and Dopamine's cfprefsd and lsd
// hooks look up CoreFoundation's and CoreServices' private functions.
// dyld reads that file for symbolication through its introspection
// interface (mach-o/dyld_introspection.h, iOS 15 and later), so Burrow asks
// dyld rather than reading the cache's format itself. Where the interface
// or the file is missing, or a sandbox keeps the file closed, the symbol is
// not found, as before.
typedef void *burrow_dyld_process;
typedef void *burrow_dyld_snapshot;
typedef void *burrow_dyld_cache;
typedef void *burrow_dyld_image;

static struct {
    burrow_dyld_process (*create_process)(void);
    burrow_dyld_snapshot (*create_snapshot)(burrow_dyld_process, kern_return_t *);
    burrow_dyld_cache (*shared_cache)(burrow_dyld_snapshot);
    void (*for_each_image)(burrow_dyld_cache, void (^)(burrow_dyld_image));
    bool (*image_uuid)(burrow_dyld_image, uuid_t *);
    bool (*local_symbols)(burrow_dyld_image, void (^)(const void *, uint64_t, const char *));
    burrow_dyld_process process;
    burrow_dyld_snapshot snapshot;
    burrow_dyld_cache cache;
} cache_symbols;
static pthread_once_t cache_symbols_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t cache_symbols_lock = PTHREAD_MUTEX_INITIALIZER;

// Takes a snapshot of this process's images once: the shared cache does
// not change while the process runs, and dyld's image handles live as long
// as the snapshot.
static void open_cache_symbols(void) {
    cache_symbols.create_process = (burrow_dyld_process (*)(void))dlsym(RTLD_DEFAULT,
                                                                          "dyld_process_create_for_current_task");
    cache_symbols.create_snapshot = (burrow_dyld_snapshot (*)(burrow_dyld_process, kern_return_t *))dlsym(
        RTLD_DEFAULT, "dyld_process_snapshot_create_for_process");
    cache_symbols.shared_cache = (burrow_dyld_cache (*)(burrow_dyld_snapshot))dlsym(
        RTLD_DEFAULT, "dyld_process_snapshot_get_shared_cache");
    cache_symbols.for_each_image = (void (*)(burrow_dyld_cache, void (^)(burrow_dyld_image)))dlsym(
        RTLD_DEFAULT, "dyld_shared_cache_for_each_image");
    cache_symbols.image_uuid = (bool (*)(burrow_dyld_image, uuid_t *))dlsym(RTLD_DEFAULT, "dyld_image_copy_uuid");
    cache_symbols.local_symbols = (bool (*)(burrow_dyld_image, void (^)(const void *, uint64_t, const char *)))dlsym(
        RTLD_DEFAULT, "dyld_image_local_nlist_content_4Symbolication");
    if (!cache_symbols.create_process || !cache_symbols.create_snapshot || !cache_symbols.shared_cache ||
        !cache_symbols.for_each_image || !cache_symbols.image_uuid || !cache_symbols.local_symbols) {
        return;
    }
    cache_symbols.process = cache_symbols.create_process();
    if (!cache_symbols.process) {
        return;
    }
    kern_return_t result = KERN_FAILURE;
    cache_symbols.snapshot = cache_symbols.create_snapshot(cache_symbols.process, &result);
    if (cache_symbols.snapshot && result == KERN_SUCCESS) {
        cache_symbols.cache = cache_symbols.shared_cache(cache_symbols.snapshot);
    }
}

static bool in_shared_cache(const struct mach_header_64 *header) {
    if (header->flags & MH_DYLIB_IN_CACHE) {
        return true;
    }
    const void *(*cache_range)(size_t *) = (const void *(*)(size_t *))dlsym(RTLD_DEFAULT, "_dyld_get_shared_cache_range");
    size_t length = 0;
    const uint8_t *start = cache_range ? (const uint8_t *)cache_range(&length) : NULL;
    return start && (const uint8_t *)header >= start && (const uint8_t *)header < start + length;
}

// Searches the symbols the shared cache keeps aside for one of its images,
// found by its UUID.
static void *find_in_cache_locals(const struct mach_header_64 *header, intptr_t slide, const char *name) {
    if (!in_shared_cache(header)) {
        return NULL;
    }
    struct image_layout layout;
    if (!read_layout(header, &layout) || !layout.uuid) {
        return NULL;
    }
    pthread_once(&cache_symbols_once, open_cache_symbols);
    if (!cache_symbols.cache) {
        return NULL;
    }
    const uint8_t *wanted = layout.uuid;
    const struct image_layout *image_layout = &layout;
    __block void *found = NULL;
    __block bool searched = false;
    pthread_mutex_lock(&cache_symbols_lock);
    cache_symbols.for_each_image(cache_symbols.cache, ^(burrow_dyld_image image) {
        if (searched) {
            return;
        }
        uuid_t uuid;
        if (!cache_symbols.image_uuid(image, &uuid) || memcmp(uuid, wanted, sizeof uuid) != 0) {
            return;
        }
        searched = true;
        cache_symbols.local_symbols(image, ^(const void *start, uint64_t count, const char *strings) {
            const struct nlist_64 *symbols = (const struct nlist_64 *)start;
            for (uint64_t i = 0; symbols && strings && i < count && !found; i++) {
                const struct nlist_64 *symbol = &symbols[i];
                if (is_definition(symbol) && symbol->n_un.n_strx != 0 &&
                    strcmp(strings + symbol->n_un.n_strx, name) == 0) {
                    found = symbol_address(image_layout, symbol, slide);
                }
            }
        });
    });
    pthread_mutex_unlock(&cache_symbols_lock);
    return found;
}

void *burrow_find_symbol(const void *image, const char *name) {
    if (!name || !*name) {
        return NULL;
    }

    // Exported symbols are found fastest by dyld. C names start with an
    // underscore that dlsym leaves out.
    if (name[0] == '_') {
        void *found = NULL;
        if (!image) {
            found = dlsym(RTLD_DEFAULT, name + 1);
        } else {
            Dl_info info;
            if (dladdr(image, &info) && info.dli_fname) {
                void *handle = dlopen(info.dli_fname, RTLD_NOLOAD | RTLD_LAZY);
                if (handle) {
                    found = dlsym(handle, name + 1);
                    // dlsym also searches the image's dependencies.
                    Dl_info owner;
                    if (found && (!dladdr((const void *)burrow_code_address(found), &owner) ||
                                  owner.dli_fbase != image)) {
                        found = NULL;
                    }
                    dlclose(handle);
                }
            }
        }
        if (found) {
            return found;
        }
    }

    if (image) {
        intptr_t slide;
        if (!image_slide(image, &slide)) {
            return NULL;
        }
        void *found = find_in_image(image, slide, name);
        return found ? found : find_in_cache_locals(image, slide, name);
    }
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        void *found = header ? find_in_image(header, _dyld_get_image_vmaddr_slide(i), name) : NULL;
        if (found) {
            return found;
        }
    }
    return NULL;
}
