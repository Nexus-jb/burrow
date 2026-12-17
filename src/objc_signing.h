// SPDX-License-Identifier: Apache-2.0
//
// Whether a library's arm64e Objective-C metadata is signed.
//
// On arm64e the compiler signs the isa pointer of every class and constant
// string (@"...") it emits (key DA, address diversity, discriminator 0x6AE1),
// and the Objective-C runtime and CoreFoundation authenticate it before using
// the object. A toolchain that builds arm64e code without signing that
// metadata makes a library that crashes every arm64e process loading it: in
// readClass, as dyld loads it, for a class; at the first message that takes a
// constant string, for a string, often in the library's own initializer.
//
// It reads only the file, with a few small reads, and only what it can
// follow: the arm64e slice with the new ABI, its __objc_classlist and
// __cfstring sections, and the chained fixups of the arm64e pointer formats.
// Anything else is "unknown". Plain C, so that the loader can use it too.

#ifndef BURROW_OBJC_SIGNING_H
#define BURROW_OBJC_SIGNING_H

#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum burrow_objc_signing {
    // No arm64e slice, no classes or constant strings, or a layout this does
    // not follow.
    BURROW_OBJC_UNKNOWN,
    BURROW_OBJC_SIGNED,
    // At least one class's or constant string's isa pointer is not signed.
    BURROW_OBJC_UNSIGNED,
};

enum {
    BURROW_SIGNING_MAX_SEGMENTS = 16,
    BURROW_SIGNING_MAX_OBJECTS = 32,
    BURROW_SIGNING_MAX_PAGE = 16384,
    BURROW_SIGNING_MAX_COMMANDS = 1 << 20,
    BURROW_SIGNING_MAX_FIXUPS = 4 << 20,
};

struct burrow_signing_segment {
    uint64_t vmaddr, vmsize, fileoff, filesize;
    // From the chained fixups; 0 when the segment has none.
    uint16_t page_size, pointer_format, page_count;
    // Offset of the page starts in the fixups.
    uint32_t page_starts;
};

struct burrow_signing_image {
    int fd;
    uint64_t slice;
    uint64_t base;
    uint32_t segment_count;
    struct burrow_signing_segment segments[BURROW_SIGNING_MAX_SEGMENTS];
    const uint8_t *fixups;
    uint32_t fixups_size;
    // One page of a segment, kept between lookups.
    uint8_t *page;
    uint32_t page_segment, page_index;
    bool page_loaded;
};

static inline uint16_t burrow_signing_u16(const uint8_t *p) {
    uint16_t value;
    memcpy(&value, p, sizeof value);
    return value;
}

static inline uint32_t burrow_signing_u32(const uint8_t *p) {
    uint32_t value;
    memcpy(&value, p, sizeof value);
    return value;
}

static inline uint64_t burrow_signing_u64(const uint8_t *p) {
    uint64_t value;
    memcpy(&value, p, sizeof value);
    return value;
}

static inline uint32_t burrow_signing_big32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static inline uint64_t burrow_signing_big64(const uint8_t *p) {
    return (uint64_t)burrow_signing_big32(p) << 32 | burrow_signing_big32(p + 4);
}

static inline bool burrow_signing_read(int fd, uint64_t offset, void *buffer, size_t size) {
    return pread(fd, buffer, size, (off_t)offset) == (ssize_t)size;
}

// The arm64e pointer formats of user space, all with a stride of 8 bytes.
static inline bool burrow_signing_arm64e_format(uint16_t format) {
    return format == 1 || format == 9 || format == 12;
}

// The segment and file offset of an address, or false.
static inline bool burrow_signing_locate(const struct burrow_signing_image *image, uint64_t address, uint32_t *segment,
                                         uint64_t *offset) {
    for (uint32_t i = 0; i < image->segment_count; i++) {
        const struct burrow_signing_segment *s = &image->segments[i];
        if (address >= s->vmaddr && address - s->vmaddr < s->filesize && address - s->vmaddr + 8 <= s->filesize) {
            *segment = i;
            *offset = address - s->vmaddr;
            return true;
        }
    }
    return false;
}

// Reads the 8 bytes at an address that a chain of fixups goes through, or
// false when no chain does.
static inline bool burrow_signing_fixup(struct burrow_signing_image *image, uint64_t address, uint64_t *raw) {
    uint32_t index;
    uint64_t offset;
    if (!burrow_signing_locate(image, address, &index, &offset)) {
        return false;
    }
    const struct burrow_signing_segment *s = &image->segments[index];
    if (!s->page_size || !burrow_signing_arm64e_format(s->pointer_format)) {
        return false;
    }
    uint32_t page = (uint32_t)(offset / s->page_size), in_page = (uint32_t)(offset % s->page_size);
    if (page >= s->page_count) {
        return false;
    }
    uint16_t start = burrow_signing_u16(image->fixups + s->page_starts + 2 * page);
    // 0xffff: no fixups on the page. 0x8000 marks several chains, which user
    // space formats do not use.
    if (start == 0xffff || (start & 0x8000)) {
        return false;
    }
    if (!image->page_loaded || image->page_segment != index || image->page_index != page) {
        uint64_t page_offset = (uint64_t)page * s->page_size;
        uint64_t length = s->filesize - page_offset < s->page_size ? s->filesize - page_offset : s->page_size;
        memset(image->page, 0, s->page_size);
        if (!burrow_signing_read(image->fd, image->slice + s->fileoff + page_offset, image->page, (size_t)length)) {
            image->page_loaded = false;
            return false;
        }
        image->page_loaded = true;
        image->page_segment = index;
        image->page_index = page;
    }
    for (uint32_t at = start, steps = 0; at + 8 <= s->page_size && steps <= s->page_size / 8; steps++) {
        uint64_t value = burrow_signing_u64(image->page + at);
        if (at == in_page) {
            *raw = value;
            return true;
        }
        uint32_t next = (uint32_t)(value >> 51 & 0x7ff);
        if (!next || at > in_page) {
            return false;
        }
        at += next * 8;
    }
    return false;
}

// Where a rebase points, or false for a bind.
static inline bool burrow_signing_target(const struct burrow_signing_image *image, uint16_t format, uint64_t raw,
                                         uint64_t *address) {
    if (raw >> 62 & 1) {
        return false;
    }
    if (raw >> 63) {
        *address = image->base + (raw & 0xffffffff);
    } else {
        uint64_t target = raw & 0x7ffffffffffULL;
        // DYLD_CHAINED_PTR_ARM64E holds an address; the user space formats
        // an offset from the image's start.
        *address = format == 1 ? target : image->base + target;
    }
    return true;
}

static inline bool burrow_signing_load_fixups(struct burrow_signing_image *image) {
    const uint8_t *f = image->fixups;
    uint32_t size = image->fixups_size;
    if (size < 28) {
        return false;
    }
    uint32_t starts = burrow_signing_u32(f + 4);
    if (starts > size - 4) {
        return false;
    }
    uint32_t count = burrow_signing_u32(f + starts);
    if (count > image->segment_count || (uint64_t)starts + 4 + 4ULL * count > size) {
        return false;
    }
    for (uint32_t i = 0; i < count; i++) {
        uint32_t info = burrow_signing_u32(f + starts + 4 + 4 * i);
        if (!info) {
            continue;
        }
        uint64_t at = (uint64_t)starts + info;
        if (at + 22 > size) {
            return false;
        }
        struct burrow_signing_segment *s = &image->segments[i];
        s->page_size = burrow_signing_u16(f + at + 4);
        s->pointer_format = burrow_signing_u16(f + at + 6);
        s->page_count = burrow_signing_u16(f + at + 20);
        s->page_starts = (uint32_t)(at + 22);
        if (!s->page_size || s->page_size > BURROW_SIGNING_MAX_PAGE || s->page_size % 8 ||
            at + 22 + 2ULL * s->page_count > size) {
            return false;
        }
    }
    return true;
}

static inline enum burrow_objc_signing burrow_signing_of_slice(struct burrow_signing_image *image) {
    uint8_t header[32];
    if (!burrow_signing_read(image->fd, image->slice, header, sizeof header) ||
        burrow_signing_u32(header) != 0xfeedfacf) {
        return BURROW_OBJC_UNKNOWN;
    }
    uint32_t ncmds = burrow_signing_u32(header + 16), sizeofcmds = burrow_signing_u32(header + 20);
    if (!sizeofcmds || sizeofcmds > BURROW_SIGNING_MAX_COMMANDS) {
        return BURROW_OBJC_UNKNOWN;
    }
    uint8_t *commands = malloc(sizeofcmds);
    if (!commands) {
        return BURROW_OBJC_UNKNOWN;
    }
    enum burrow_objc_signing result = BURROW_OBJC_UNKNOWN;
    uint64_t list = 0, list_size = 0, strings = 0, strings_size = 0;
    uint32_t fixups_offset = 0, fixups_size = 0;
    bool base_found = false;
    if (!burrow_signing_read(image->fd, image->slice + sizeof header, commands, sizeofcmds)) {
        goto done;
    }
    for (uint32_t i = 0, at = 0; i < ncmds; i++) {
        if (at + 8 > sizeofcmds) {
            goto done;
        }
        uint32_t cmd = burrow_signing_u32(commands + at), cmdsize = burrow_signing_u32(commands + at + 4);
        if (cmdsize < 8 || cmdsize > sizeofcmds - at) {
            goto done;
        }
        const uint8_t *c = commands + at;
        if (cmd == 0x19 && cmdsize >= 72) {  // LC_SEGMENT_64
            if (image->segment_count == BURROW_SIGNING_MAX_SEGMENTS) {
                goto done;
            }
            struct burrow_signing_segment *s = &image->segments[image->segment_count++];
            memset(s, 0, sizeof *s);
            s->vmaddr = burrow_signing_u64(c + 24);
            s->vmsize = burrow_signing_u64(c + 32);
            s->fileoff = burrow_signing_u64(c + 40);
            s->filesize = burrow_signing_u64(c + 48);
            if (s->fileoff == 0 && s->filesize && !base_found) {
                image->base = s->vmaddr;
                base_found = true;
            }
            uint32_t nsects = burrow_signing_u32(c + 64);
            if (72 + 80ULL * nsects > cmdsize) {
                goto done;
            }
            for (uint32_t k = 0; k < nsects; k++) {
                const uint8_t *section = c + 72 + 80 * k;
                if (!strncmp((const char *)section, "__objc_classlist", 16)) {
                    list = burrow_signing_u64(section + 32);
                    list_size = burrow_signing_u64(section + 40);
                } else if (!strncmp((const char *)section, "__cfstring", 16)) {
                    strings = burrow_signing_u64(section + 32);
                    strings_size = burrow_signing_u64(section + 40);
                }
            }
        } else if (cmd == 0x80000034 && cmdsize >= 16) {  // LC_DYLD_CHAINED_FIXUPS
            fixups_offset = burrow_signing_u32(c + 8);
            fixups_size = burrow_signing_u32(c + 12);
        }
        at += cmdsize;
    }
    if (!base_found || (!list_size && !strings_size) || !fixups_size || fixups_size > BURROW_SIGNING_MAX_FIXUPS) {
        goto done;
    }
    uint8_t *fixups = malloc(fixups_size);
    image->page = malloc(BURROW_SIGNING_MAX_PAGE);
    if (!fixups || !image->page) {
        free(fixups);
        goto done;
    }
    image->fixups = fixups;
    image->fixups_size = fixups_size;
    if (burrow_signing_read(image->fd, image->slice + fixups_offset, fixups, fixups_size) &&
        burrow_signing_load_fixups(image)) {
        uint32_t signed_count = 0, unsigned_count = 0;
        uint64_t classes = list_size / 8 < BURROW_SIGNING_MAX_OBJECTS ? list_size / 8 : BURROW_SIGNING_MAX_OBJECTS;
        for (uint64_t j = 0; j < classes; j++) {
            uint64_t entry, isa;
            uint32_t segment;
            uint64_t offset;
            if (!burrow_signing_fixup(image, list + 8 * j, &entry) ||
                !burrow_signing_locate(image, list + 8 * j, &segment, &offset)) {
                continue;
            }
            uint64_t class_address;
            if (!burrow_signing_target(image, image->segments[segment].pointer_format, entry, &class_address) ||
                !burrow_signing_fixup(image, class_address, &isa)) {
                continue;
            }
            if (isa >> 63) {
                signed_count++;
            } else {
                unsigned_count++;
            }
        }
        // A constant string is 32 bytes, its isa first: a bind to
        // __CFConstantStringClassReference.
        uint64_t constants = strings_size / 32 < BURROW_SIGNING_MAX_OBJECTS ? strings_size / 32 : BURROW_SIGNING_MAX_OBJECTS;
        for (uint64_t j = 0; j < constants; j++) {
            uint64_t isa;
            if (!burrow_signing_fixup(image, strings + 32 * j, &isa)) {
                continue;
            }
            if (isa >> 63) {
                signed_count++;
            } else {
                unsigned_count++;
            }
        }
        result = unsigned_count ? BURROW_OBJC_UNSIGNED : signed_count ? BURROW_OBJC_SIGNED : BURROW_OBJC_UNKNOWN;
    }
    free(fixups);
    free(image->page);
    image->page = NULL;
    image->fixups = NULL;
done:
    free(commands);
    return result;
}

// The signing of a library's arm64e Objective-C metadata, from its arm64e
// slice with the new ABI (the slice an arm64e process loads).
static inline enum burrow_objc_signing burrow_arm64e_objc_signing(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return BURROW_OBJC_UNKNOWN;
    }
    struct burrow_signing_image image;
    memset(&image, 0, sizeof image);
    image.fd = fd;
    uint8_t head[4096];
    ssize_t got = read(fd, head, sizeof head);
    bool found = false;
    if (got >= 32 && burrow_signing_u32(head) == 0xfeedfacf) {
        uint32_t type = burrow_signing_u32(head + 4), subtype = burrow_signing_u32(head + 8);
        found = type == 0x0100000c && (subtype & 0xff) == 2 && (subtype & 0x80000000);
    } else if (got >= 8 && (burrow_signing_big32(head) == 0xcafebabe || burrow_signing_big32(head) == 0xcafebabf)) {
        bool wide = burrow_signing_big32(head) == 0xcafebabf;
        uint32_t count = burrow_signing_big32(head + 4);
        size_t entry = wide ? 32 : 20;
        for (uint32_t i = 0; i < count && 8 + (i + 1) * entry <= (size_t)got && !found; i++) {
            const uint8_t *arch = head + 8 + i * entry;
            uint32_t type = burrow_signing_big32(arch), subtype = burrow_signing_big32(arch + 4);
            if (type == 0x0100000c && (subtype & 0xff) == 2 && (subtype & 0x80000000)) {
                image.slice = wide ? burrow_signing_big64(arch + 8) : burrow_signing_big32(arch + 8);
                found = true;
            }
        }
    }
    enum burrow_objc_signing result = found ? burrow_signing_of_slice(&image) : BURROW_OBJC_UNKNOWN;
    close(fd);
    return result;
}

#endif
