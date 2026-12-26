// SPDX-License-Identifier: Apache-2.0
//
// The tweak loader. When it is loaded into a process, it loads each tweak
// from the tweak directory whose filter matches the process, unless the
// user has turned that tweak off for the process.
//
// Filters use the Cydia Substrate format: foo.plist beside foo.dylib holds
// a dictionary whose Filter key lists the bundles, classes, executables and
// CoreFoundation versions the tweak is meant for. They are combined the way
// ElleKit combines them, since rootless tweaks are made and tested with
// it. A tweak without a filter is not loaded. A tweak whose property list sets
// IsTweakManager, such as one that turns tweaks off per app, is loaded
// before every other tweak, and only when another tweak is loaded too.
// Like ElleKit's loader, this one opens the old arm64e ABI shim, when it is
// installed, after the tweak managers and before the other tweaks: tweaks
// built with the arm64e ABI from before iOS 14 crash without it. Without the
// shim, it skips such tweaks in arm64e processes. It also skips, in arm64e
// processes, a tweak whose arm64e Objective-C metadata (its classes or
// constant strings) is not signed, which would crash the process as it loads
// or as it first uses a constant string (objc_signing.h).
//
// In SpringBoard it also keeps ElleKit's safe mode, which tools such as
// Safe Mode buttons in Control Center rely on: while ElleKit's file
// /var/mobile/.eksafemode is there, SpringBoard starts without tweaks.
// SIGSEGV sent to SpringBoard on purpose asks for it, as a Safe Mode button
// does with kill() from inside SpringBoard and `killall -SEGV SpringBoard`
// from outside: the loader's handler makes the file and ends SpringBoard
// with SIGKILL, so that it starts again once, in safe mode. A fault, and raise() after
// one, end SpringBoard as before. When the handler misses a request, such
// as when a tweak replaced it, burrowd makes the file from the crash
// report. A normal restart (SIGTERM or SIGINT) of SpringBoard in safe mode
// removes the file, as do burrowd's alert and burrowctl exit-safe-mode.

#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <libkern/OSByteOrder.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <os/log.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/ucontext.h>
#include <unistd.h>
#ifndef BURROW_LOADER_TESTING
#include <notify.h>
#endif

#include "jbroot.h"
#include "objc_signing.h"
#include "pac.h"

enum {
    MAX_PROPERTY_LIST_SIZE = 1024 * 1024,
    MAX_TWEAKS = 4096,
    MAX_NAME_LENGTH = 255,
    MAX_BUNDLE_DEPTH = 4,
};

static const char TWEAK_SUFFIX[] = ".dylib";

struct process {
    CFStringRef executable;         // The last component of the executable's path.
    CFStringRef bundle_identifier;  // NULL when the process has none.
    // Whether CoreFoundation's bundle functions are safe here (see
    // core_foundation_came_first). When they are not, the identifiers of
    // the loaded bundles are read once into loaded_bundles.
    bool bundle_functions;
    CFMutableSetRef loaded_bundles;
};

// Property list helpers.

static bool has_type(CFTypeRef value, CFTypeID type) {
    return value && CFGetTypeID(value) == type;
}

static bool is_string(CFTypeRef value) {
    return has_type(value, CFStringGetTypeID());
}

static bool is_array(CFTypeRef value) {
    return has_type(value, CFArrayGetTypeID());
}

static bool is_dictionary(CFTypeRef value) {
    return has_type(value, CFDictionaryGetTypeID());
}

static bool array_contains(CFArrayRef array, CFStringRef value) {
    CFIndex count = CFArrayGetCount(array);
    for (CFIndex i = 0; i < count; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(array, i);
        if (is_string(item) && CFEqual(item, value)) {
            return true;
        }
    }
    return false;
}

// Reads a property list in any format CoreFoundation reads: XML, binary or
// OpenStep. On failure returns NULL and sets *error to an errno value.
static CFPropertyListRef read_property_list(const char *path, int *error) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        *error = errno;
        return NULL;
    }
    struct stat info;
    if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) || info.st_size > MAX_PROPERTY_LIST_SIZE) {
        close(fd);
        *error = EINVAL;
        return NULL;
    }
    size_t size = (size_t)info.st_size;
    UInt8 *bytes = malloc(size ? size : 1);
    if (!bytes) {
        close(fd);
        *error = ENOMEM;
        return NULL;
    }
    size_t used = 0;
    while (used < size) {
        ssize_t count = read(fd, bytes + used, size - used);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count <= 0) {
            break;
        }
        used += (size_t)count;
    }
    close(fd);

    CFDataRef data = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, bytes, (CFIndex)used, kCFAllocatorMalloc);
    if (!data) {
        free(bytes);
        *error = ENOMEM;
        return NULL;
    }
    CFPropertyListRef list = CFPropertyListCreateWithData(kCFAllocatorDefault, data, kCFPropertyListImmutable, NULL, NULL);
    CFRelease(data);
    *error = list ? 0 : EINVAL;
    return list;
}

// Filters. Each kind of filter matches when any one of its entries matches.

static bool core_foundation_matches(CFArrayRef bounds, struct process *process) {
    (void)process;
    // As ElleKit's loader treats the key, so that switching loaders changes
    // nothing about which tweaks load. One number: the version must be at
    // least that number. Two numbers, the first a number: ElleKit's loader
    // never loads the tweak, so no tweak with such a filter has run under
    // it; Burrow's loader does not load it either. Anything else sets no
    // condition.
    CFIndex count = CFArrayGetCount(bounds);
    if (count != 1 && count != 2) {
        return true;
    }
    CFTypeRef first = CFArrayGetValueAtIndex(bounds, 0);
    double bound;
    if (!has_type(first, CFNumberGetTypeID()) || !CFNumberGetValue((CFNumberRef)first, kCFNumberDoubleType, &bound)) {
        return true;
    }
    return count == 1 && kCFCoreFoundationVersionNumber >= bound;
}

static bool executables_match(CFArrayRef executables, struct process *process) {
    return array_contains(executables, process->executable);
}

static bool classes_match(CFArrayRef classes, struct process *process) {
    (void)process;
    CFIndex count = CFArrayGetCount(classes);
    for (CFIndex i = 0; i < count; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(classes, i);
        char name[MAX_NAME_LENGTH + 1];
        if (is_string(item) && CFStringGetCString((CFStringRef)item, name, sizeof name, kCFStringEncodingUTF8) &&
            objc_lookUpClass(name) != Nil) {
            return true;
        }
    }
    return false;
}

// Bundles without CoreFoundation's bundle functions.

static bool has_bundle_extension(const char *name) {
    static const char *const extensions[] = { ".app", ".appex", ".framework", ".bundle", ".xpc" };
    size_t length = strlen(name);
    for (size_t i = 0; i < sizeof extensions / sizeof extensions[0]; i++) {
        size_t extension = strlen(extensions[i]);
        if (length > extension && strcmp(name + length - extension, extensions[i]) == 0) {
            return true;
        }
    }
    return false;
}

// Finds the bundle that holds the file at path: the nearest enclosing
// directory, at most MAX_BUNDLE_DEPTH levels up, with a bundle extension.
// This covers X.app/X, X.framework/X and the macOS layouts
// X.app/Contents/MacOS/X and X.framework/Versions/A/X.
static bool enclosing_bundle(const char *path, char bundle[PATH_MAX]) {
    size_t length = strlen(path);
    if (length >= PATH_MAX) {
        return false;
    }
    memcpy(bundle, path, length + 1);
    for (int level = 0; level < MAX_BUNDLE_DEPTH; level++) {
        char *slash = strrchr(bundle, '/');
        if (!slash || slash == bundle) {
            return false;
        }
        *slash = '\0';
        const char *name = strrchr(bundle, '/');
        if (has_bundle_extension(name ? name + 1 : bundle)) {
            return true;
        }
    }
    return false;
}

static CFStringRef read_bundle_identifier(const char *bundle) {
    static const char *const places[] = { "Info.plist", "Contents/Info.plist", "Resources/Info.plist" };
    for (size_t i = 0; i < sizeof places / sizeof places[0]; i++) {
        char path[PATH_MAX];
        int length = snprintf(path, sizeof path, "%s/%s", bundle, places[i]);
        if (length < 0 || (size_t)length >= sizeof path) {
            continue;
        }
        int error;
        CFPropertyListRef info = read_property_list(path, &error);
        if (!info) {
            continue;
        }
        CFStringRef identifier = NULL;
        if (is_dictionary(info)) {
            CFTypeRef value = CFDictionaryGetValue((CFDictionaryRef)info, CFSTR("CFBundleIdentifier"));
            if (is_string(value)) {
                identifier = (CFStringRef)CFRetain(value);
            }
        }
        CFRelease(info);
        if (identifier) {
            return identifier;
        }
    }
    return NULL;
}

static CFStringRef identifier_of_file(const char *path) {
    char bundle[PATH_MAX];
    return enclosing_bundle(path, bundle) ? read_bundle_identifier(bundle) : NULL;
}

static CFMutableSetRef read_loaded_bundles(void) {
    CFMutableSetRef identifiers = CFSetCreateMutable(kCFAllocatorDefault, 0, &kCFTypeSetCallBacks);
    if (!identifiers) {
        return NULL;
    }
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        CFStringRef identifier = name ? identifier_of_file(name) : NULL;
        if (identifier) {
            CFSetAddValue(identifiers, identifier);
            CFRelease(identifier);
        }
    }
    return identifiers;
}

static bool is_core_foundation(const char *path) {
    return strstr(path, "/CoreFoundation.framework/") != NULL;
}

// CoreFoundation's bundle functions are safe when the process loaded
// CoreFoundation itself. When CoreFoundation came in with the loader, as in
// a command-line tool, they can throw (seen on macOS 15). dyld lists images
// in load order, and CoreFoundation loaded with the loader comes after it.
static bool core_foundation_came_first(void) {
    Dl_info self;
    if (!dladdr((const void *)burrow_code_address((const void *)core_foundation_came_first), &self)) {
        return false;
    }
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        if (_dyld_get_image_header(i) == self.dli_fbase) {
            return false;
        }
        const char *name = _dyld_get_image_name(i);
        if (name && is_core_foundation(name)) {
            return true;
        }
    }
    return false;
}

static bool bundle_loaded_exactly(CFStringRef identifier, struct process *process) {
    if (process->bundle_identifier && CFEqual(identifier, process->bundle_identifier)) {
        return true;
    }
    if (process->bundle_functions) {
        return CFBundleGetBundleWithIdentifier(identifier) != NULL;
    }
    if (!process->loaded_bundles) {
        process->loaded_bundles = read_loaded_bundles();
    }
    return process->loaded_bundles && CFSetContainsValue(process->loaded_bundles, identifier);
}

// As in ElleKit, an identifier also matches in lower case, so a filter
// for com.apple.SpringBoard finds com.apple.springboard.
static bool bundle_loaded(CFStringRef identifier, struct process *process) {
    if (bundle_loaded_exactly(identifier, process)) {
        return true;
    }
    CFMutableStringRef lower = CFStringCreateMutableCopy(kCFAllocatorDefault, 0, identifier);
    if (!lower) {
        return false;
    }
    CFStringLowercase(lower, NULL);
    bool found = !CFEqual(lower, identifier) && bundle_loaded_exactly(lower, process);
    CFRelease(lower);
    return found;
}

// A bundle matches when it is loaded in the process: the app itself or any
// framework it uses, such as com.apple.UIKit.
static bool bundles_match(CFArrayRef bundles, struct process *process) {
    CFIndex count = CFArrayGetCount(bundles);
    for (CFIndex i = 0; i < count; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(bundles, i);
        if (is_string(item) && bundle_loaded((CFStringRef)item, process)) {
            return true;
        }
    }
    return false;
}

// The keys combine as in ElleKit: CoreFoundationVersion, when present,
// must match; then any one of Executables, Classes and Bundles is enough.
// Mode is accepted and changes nothing, since one key is always enough. A
// filter with none of those three keys matches nothing.
static bool filter_matches(CFDictionaryRef filter, struct process *process) {
    CFTypeRef versions = CFDictionaryGetValue(filter, CFSTR("CoreFoundationVersion"));
    if (versions && !(is_array(versions) && core_foundation_matches((CFArrayRef)versions, process))) {
        return false;
    }
    const struct {
        CFStringRef key;
        bool (*matches)(CFArrayRef, struct process *);
    } kinds[] = {
        // The cheapest checks first.
        { CFSTR("Executables"), executables_match },
        { CFSTR("Classes"), classes_match },
        { CFSTR("Bundles"), bundles_match },
    };
    for (size_t i = 0; i < sizeof kinds / sizeof kinds[0]; i++) {
        CFTypeRef value = CFDictionaryGetValue(filter, kinds[i].key);
        if (value && is_array(value) && kinds[i].matches((CFArrayRef)value, process)) {
            return true;
        }
    }
    return false;
}

static bool tweak_matches(const char *filter_path, const char *name, struct process *process, bool *manager) {
    *manager = false;
    int error;
    CFPropertyListRef list = read_property_list(filter_path, &error);
    if (!list) {
        if (error != ENOENT) {
            os_log_error(OS_LOG_DEFAULT, "Burrow: the filter of %{public}s cannot be read", name);
        }
        return false;
    }
    bool matches = false;
    if (is_dictionary(list)) {
        CFTypeRef filter = CFDictionaryGetValue((CFDictionaryRef)list, CFSTR("Filter"));
        matches = is_dictionary(filter) && filter_matches((CFDictionaryRef)filter, process);
        CFTypeRef flag = CFDictionaryGetValue((CFDictionaryRef)list, CFSTR("IsTweakManager"));
        *manager = has_type(flag, CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)flag);
    }
    CFRelease(list);
    return matches;
}

// Loader settings, written by the package manager. They can only turn
// tweaks off:
//
//   DisabledTweaks        array of tweak names, off in every process
//   DisabledInProcesses   dictionary from a bundle identifier or an
//                         executable name to an array of tweak names
//
// The name "*" stands for every tweak.

enum settings_state {
    SETTINGS_ABSENT,
    SETTINGS_VALID,
    SETTINGS_INVALID,
};

static bool settings_are_valid(CFTypeRef settings) {
    if (!is_dictionary(settings)) {
        return false;
    }
    CFTypeRef everywhere = CFDictionaryGetValue((CFDictionaryRef)settings, CFSTR("DisabledTweaks"));
    if (everywhere && !is_array(everywhere)) {
        return false;
    }
    CFTypeRef processes = CFDictionaryGetValue((CFDictionaryRef)settings, CFSTR("DisabledInProcesses"));
    if (!processes) {
        return true;
    }
    if (!is_dictionary(processes)) {
        return false;
    }
    CFIndex count = CFDictionaryGetCount((CFDictionaryRef)processes);
    if (count == 0) {
        return true;
    }
    CFTypeRef *values = malloc((size_t)count * sizeof *values);
    if (!values) {
        return false;
    }
    CFDictionaryGetKeysAndValues((CFDictionaryRef)processes, NULL, values);
    bool valid = true;
    for (CFIndex i = 0; i < count && valid; i++) {
        valid = is_array(values[i]);
    }
    free(values);
    return valid;
}

static CFDictionaryRef read_settings(const char *path, enum settings_state *state) {
    int error;
    CFPropertyListRef settings = read_property_list(path, &error);
    if (!settings) {
        *state = error == ENOENT ? SETTINGS_ABSENT : SETTINGS_INVALID;
        return NULL;
    }
    if (!settings_are_valid(settings)) {
        CFRelease(settings);
        *state = SETTINGS_INVALID;
        return NULL;
    }
    *state = SETTINGS_VALID;
    return (CFDictionaryRef)settings;
}

static bool listed(CFTypeRef list, CFStringRef tweak) {
    return is_array(list) && (array_contains((CFArrayRef)list, tweak) || array_contains((CFArrayRef)list, CFSTR("*")));
}

static bool turned_off(CFDictionaryRef settings, CFStringRef tweak, struct process *process) {
    if (!settings) {
        return false;
    }
    if (listed(CFDictionaryGetValue(settings, CFSTR("DisabledTweaks")), tweak)) {
        return true;
    }
    CFTypeRef processes = CFDictionaryGetValue(settings, CFSTR("DisabledInProcesses"));
    if (!is_dictionary(processes)) {
        return false;
    }
    if (process->bundle_identifier &&
        listed(CFDictionaryGetValue((CFDictionaryRef)processes, process->bundle_identifier), tweak)) {
        return true;
    }
    return listed(CFDictionaryGetValue((CFDictionaryRef)processes, process->executable), tweak);
}

// The process.

static bool describe_process(struct process *process) {
    char path[PATH_MAX];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) != 0) {
        return false;
    }
    const char *slash = strrchr(path, '/');
    process->executable = CFStringCreateWithCString(kCFAllocatorDefault, slash ? slash + 1 : path, kCFStringEncodingUTF8);
    if (!process->executable) {
        return false;
    }
    process->loaded_bundles = NULL;
    process->bundle_functions = core_foundation_came_first();
    if (process->bundle_functions) {
        CFBundleRef bundle = CFBundleGetMainBundle();
        CFStringRef identifier = bundle ? CFBundleGetIdentifier(bundle) : NULL;
        process->bundle_identifier = identifier ? (CFStringRef)CFRetain(identifier) : NULL;
    } else {
        process->bundle_identifier = identifier_of_file(path);
    }
    return true;
}

static void forget_process(struct process *process) {
    CFRelease(process->executable);
    if (process->bundle_identifier) {
        CFRelease(process->bundle_identifier);
    }
    if (process->loaded_bundles) {
        CFRelease(process->loaded_bundles);
    }
}

// The tweak directory.

static int compare_names(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

// Returns the names of the tweaks in directory, without the .dylib suffix,
// sorted byte by byte. Hidden files are skipped.
static size_t list_tweaks(const char *directory, char ***names) {
    *names = NULL;
    DIR *dir = opendir(directory);
    if (!dir) {
        return 0;
    }
    size_t count = 0;
    size_t capacity = 0;
    const size_t suffix_length = sizeof TWEAK_SUFFIX - 1;
    struct dirent *entry;
    while ((entry = readdir(dir)) && count < MAX_TWEAKS) {
        size_t length = strlen(entry->d_name);
        if (entry->d_name[0] == '.' || length <= suffix_length || length > MAX_NAME_LENGTH ||
            strcmp(entry->d_name + length - suffix_length, TWEAK_SUFFIX) != 0) {
            continue;
        }
        if (count == capacity) {
            size_t grown = capacity ? capacity * 2 : 32;
            char **larger = realloc(*names, grown * sizeof *larger);
            if (!larger) {
                break;
            }
            *names = larger;
            capacity = grown;
        }
        char *name = strndup(entry->d_name, length - suffix_length);
        if (!name) {
            break;
        }
        (*names)[count++] = name;
    }
    closedir(dir);
    if (count > 1) {
        qsort(*names, count, sizeof **names, compare_names);
    }
    return count;
}

// Whether a tweak is to be loaded here, and whether it is a tweak manager.
static bool should_load(const char *directory, const char *name, CFDictionaryRef settings, struct process *process,
                        bool *manager) {
    *manager = false;
    CFStringRef tweak = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    if (!tweak) {
        return false;
    }
    bool off = turned_off(settings, tweak, process);
    CFRelease(tweak);
    if (off) {
        os_log_info(OS_LOG_DEFAULT, "Burrow: %{public}s is turned off here", name);
        return false;
    }
    char path[PATH_MAX];
    int length = snprintf(path, sizeof path, "%s/%s.plist", directory, name);
    return length > 0 && (size_t)length < sizeof path && tweak_matches(path, name, process, manager);
}

// cpusubtype of an arm64e slice: the subtype in the low byte and, from the
// iOS 14 ABI on, a flag for its versioned pointer authentication.
enum {
    SUBTYPE_ARM64E = 2,
    SUBTYPE_PTRAUTH_ABI = (int)0x80000000,
};

#if defined(__arm64e__) || defined(BURROW_LOADER_TESTING)
// Whether a library's arm64e code uses only the ABI from before iOS 14. A
// library with a slice for each ABI loads the new one.
static bool uses_old_arm64e_abi(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return false;
    }
    uint8_t head[4096];
    ssize_t got = read(fd, head, sizeof head);
    close(fd);
    if (got < (ssize_t)sizeof(struct mach_header_64)) {
        return false;
    }
    uint32_t magic;
    memcpy(&magic, head, sizeof magic);
    if (magic == MH_MAGIC_64) {
        struct mach_header_64 header;
        memcpy(&header, head, sizeof header);
        return header.cputype == CPU_TYPE_ARM64 && (header.cpusubtype & 0xff) == SUBTYPE_ARM64E &&
               !(header.cpusubtype & SUBTYPE_PTRAUTH_ABI);
    }
    // Fat headers are big-endian; both entry layouts start with the CPU type
    // and subtype.
    magic = OSSwapBigToHostInt32(magic);
    if (magic != FAT_MAGIC && magic != FAT_MAGIC_64) {
        return false;
    }
    struct fat_header fat;
    memcpy(&fat, head, sizeof fat);
    uint32_t count = OSSwapBigToHostInt32(fat.nfat_arch);
    size_t entry = magic == FAT_MAGIC ? sizeof(struct fat_arch) : sizeof(struct fat_arch_64);
    bool old = false;
    for (uint32_t i = 0; i < count && sizeof fat + (i + 1) * entry <= (size_t)got; i++) {
        uint32_t words[2];
        memcpy(words, head + sizeof fat + i * entry, sizeof words);
        uint32_t type = OSSwapBigToHostInt32(words[0]), subtype = OSSwapBigToHostInt32(words[1]);
        if (type != (uint32_t)CPU_TYPE_ARM64 || (subtype & 0xff) != SUBTYPE_ARM64E) {
            continue;
        }
        if (subtype & (uint32_t)SUBTYPE_PTRAUTH_ABI) {
            return false;
        }
        old = true;
    }
    return old;
}
#endif

#ifdef BURROW_LOADER_TESTING
// Test builds only: lets the loader tests check the ABI reading.
__attribute__((visibility("default"))) bool burrow_loader_uses_old_arm64e_abi(const char *path);
bool burrow_loader_uses_old_arm64e_abi(const char *path) {
    return uses_old_arm64e_abi(path);
}
#endif

static void open_tweak(const char *directory, const char *name, bool old_abi_shim_loaded) {
    char path[PATH_MAX];
    int length = snprintf(path, sizeof path, "%s/%s%s", directory, name, TWEAK_SUFFIX);
    if (length < 0 || (size_t)length >= sizeof path) {
        return;
    }
#if defined(__arm64e__)
    // Without the shim, such a tweak crashes this process in the Objective-C
    // runtime while it loads; skipping it keeps the process running.
    if (!old_abi_shim_loaded && uses_old_arm64e_abi(path)) {
        os_log_error(OS_LOG_DEFAULT,
                     "Burrow: %{public}s is built with the old arm64e ABI and the OldABI shim is not installed, "
                     "so it is not loaded",
                     name);
        return;
    }
    // The Objective-C runtime authenticates each class's isa as dyld loads
    // the tweak, and CoreFoundation a constant string's when it is used; an
    // unsigned one crashes this process.
    if (burrow_arm64e_objc_signing(path) == BURROW_OBJC_UNSIGNED) {
        os_log_error(OS_LOG_DEFAULT,
                     "Burrow: %{public}s has arm64e Objective-C metadata that is not signed, which crashes the "
                     "process, so it is not loaded",
                     name);
        return;
    }
#else
    (void)old_abi_shim_loaded;
#endif
    // Crash reports name each thread but list only the images on the
    // threads' stacks. Naming the thread after the tweak while it opens
    // names the tweak in a crash in dyld or the Objective-C runtime, before
    // any of its code runs. (Messages in a library's __crash_info section
    // would not do: the crash reporter of macOS 14 and later leaves out
    // those of libraries outside the shared cache.)
    char previous[64] = "";
    pthread_getname_np(pthread_self(), previous, sizeof previous);
    char loading[64];
    snprintf(loading, sizeof loading, "Burrow: loading %s", name);
    pthread_setname_np(loading);
    // The same mode as ElleKit's loader, which tweaks are tested with.
    void *handle = dlopen(path, RTLD_LAZY);
    pthread_setname_np(previous);
    if (handle) {
        os_log_info(OS_LOG_DEFAULT, "Burrow: loaded %{public}s", name);
    } else {
        const char *reason = dlerror();
        os_log_error(OS_LOG_DEFAULT, "Burrow: %{public}s cannot be loaded: %{public}s", name,
                     reason ? reason : "unknown error");
    }
}

static void free_names(char **names, size_t count) {
    for (size_t i = 0; i < count; i++) {
        free(names[i]);
    }
    free(names);
}

static void load_tweaks(const char *directory, const char *settings_path, const char *old_abi_shim) {
    char **names;
    size_t count = list_tweaks(directory, &names);
    struct process process;
    if (count == 0 || !describe_process(&process)) {
        free_names(names, count);
        return;
    }
    enum settings_state state;
    CFDictionaryRef settings = read_settings(settings_path, &state);
    if (state == SETTINGS_INVALID) {
        // The settings may turn tweaks off for this process, such as a
        // banking app. Loading nothing keeps that promise.
        os_log_error(OS_LOG_DEFAULT, "Burrow: %{public}s cannot be read, so no tweaks are loaded", settings_path);
    } else {
        enum { SKIP, LOAD, LOAD_FIRST };
        unsigned char *plan = calloc(count, 1);
        bool others = false;
        for (size_t i = 0; plan && i < count; i++) {
            bool manager;
            if (should_load(directory, names[i], settings, &process, &manager)) {
                plan[i] = manager ? LOAD_FIRST : LOAD;
                others = others || !manager;
            }
        }
        // Tweak managers first, and only for the sake of other tweaks; then
        // the old ABI shim; then the other tweaks.
        bool shim_loaded = false;
        for (int pass = LOAD_FIRST; plan && others && pass >= LOAD; pass--) {
            if (pass == LOAD && old_abi_shim && access(old_abi_shim, F_OK) == 0) {
                shim_loaded = dlopen(old_abi_shim, RTLD_LAZY) != NULL;
                if (!shim_loaded) {
                    const char *reason = dlerror();
                    os_log_error(OS_LOG_DEFAULT, "Burrow: the old ABI shim cannot be loaded: %{public}s",
                                 reason ? reason : "unknown error");
                }
            }
            for (size_t i = 0; i < count; i++) {
                if (plan[i] == pass) {
                    open_tweak(directory, names[i], shim_loaded);
                }
            }
        }
        free(plan);
    }
    if (settings) {
        CFRelease(settings);
    }
    forget_process(&process);
    free_names(names, count);
}

// The Substrate convention for starting a process without tweaks.
static bool safe_mode_requested(void) {
    const char *names[] = { "_MSSafeMode", "_SafeMode" };
    for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
        const char *value = getenv(names[i]);
        if (value && atoi(value) == 1) {
            return true;
        }
    }
    return false;
}

// SpringBoard's safe mode (see the top of this file).

// ElleKit's safe mode file: in /var/mobile itself, not in the jailbreak
// root, where ElleKit and the tools that know it look for it.
#define SPRINGBOARD_SAFE_MODE_FILE "/var/mobile/.eksafemode"
#define SPRINGBOARD_PATH "/System/Library/CoreServices/SpringBoard.app/SpringBoard"
#ifndef BURROW_LOADER_TESTING
// Posted when SpringBoard starts in safe mode, for burrowd's alert.
#define SPRINGBOARD_SAFE_MODE_NOTIFICATION "com.nexusjb.burrow.springboard-safe-mode"
#endif

// The file's path, for the signal handlers, which may only use what is
// ready before they run.
static char safe_mode_file[PATH_MAX];

// What SIGSEGV did before the loader's handler, to give a fault back to.
static struct sigaction before_request;

// XNU's numbers for kill() and pthread_kill() (bsd/kern/syscalls.master),
// which stay in x16 after the system call.
enum {
    SYSCALL_KILL = 37,
    SYSCALL_PTHREAD_KILL = 328,
    // The exception class of svc in ESR: the last time the thread entered
    // the kernel, it made a system call.
    EXCEPTION_CLASS_SVC64 = 0x15,
};

// A trial build's record of each SIGSEGV that reaches SpringBoard's
// handler, to find what a Safe Mode button sends on iOS 16. Only calls
// that are safe in a signal handler.
#define SIGNAL_RECORD "/var/mobile/Library/Logs/burrow-safe-mode-trial.log"

static void record_text(int fd, const char *text) {
    size_t length = strlen(text);
    while (length > 0) {
        ssize_t written = write(fd, text, length);
        if (written <= 0) {
            return;
        }
        text += written;
        length -= (size_t)written;
    }
}

static void record_number(int fd, const char *name, uint64_t value) {
    char text[40];
    size_t used = 0;
    text[used++] = ' ';
    for (const char *c = name; *c && used < 16; c++) {
        text[used++] = *c;
    }
    text[used++] = '=';
    text[used++] = '0';
    text[used++] = 'x';
    char digits[16];
    int count = 0;
    do {
        digits[count++] = "0123456789abcdef"[value & 0xf];
        value >>= 4;
    } while (value && count < 16);
    while (count > 0) {
        text[used++] = digits[--count];
    }
    text[used] = '\0';
    record_text(fd, text);
}

static void record_signal(const char *what, siginfo_t *info, void *context) {
    int fd = open(SIGNAL_RECORD, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) {
        return;
    }
    record_text(fd, what);
    record_number(fd, "pid", (uint64_t)getpid());
    record_number(fd, "main", (uint64_t)pthread_main_np());
    if (info) {
        record_number(fd, "code", (uint64_t)(int64_t)info->si_code);
        record_number(fd, "sender", (uint64_t)(int64_t)info->si_pid);
        record_number(fd, "addr", (uint64_t)(uintptr_t)info->si_addr);
    }
#if defined(__arm64__)
    const ucontext_t *state = context;
    if (state && state->uc_mcontext) {
        record_number(fd, "esr", state->uc_mcontext->__es.__esr);
        record_number(fd, "far", state->uc_mcontext->__es.__far);
        record_number(fd, "x16", state->uc_mcontext->__ss.__x[16]);
        record_number(fd, "pc", (uint64_t)__darwin_arm_thread_state64_get_pc(state->uc_mcontext->__ss));
    }
#else
    (void)context;
#endif
    record_text(fd, "\n");
    close(fd);
}

static void write_reason(const char *reason) {
    int fd = open(safe_mode_file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd >= 0) {
        size_t length = strlen(reason);
        while (length > 0) {
            ssize_t written = write(fd, reason, length);
            if (written <= 0) {
                break;
            }
            reason += written;
            length -= (size_t)written;
        }
        close(fd);
    }
}

// SIGSEGV in SpringBoard. A fault stops the thread at the instruction that
// faulted, and the exception state names the fault (a data or instruction
// abort, or a pointer authentication failure). A signal that was sent
// arrives as the thread leaves the kernel, and when it had entered the
// kernel with a system call, as a thread waiting for events or calling
// kill() has, the exception state says svc. So svc there means the signal
// was sent, never a fault. kill() is a Safe Mode button inside SpringBoard,
// pthread_kill() is raise(), as a crash reporter uses after it caught a
// fault, and anything else came from another process.
//
// A signal sent while the thread ran its own code has an older exception
// state, as a Safe Mode button in Control Center found on iOS 16.3.1: the
// kernel gave its kill() to another thread, whose exception state named a
// page fault. The signal information tells it apart: the kernel marks a
// fault on an address that is not mapped or not allowed, as every SIGSEGV
// fault is, SEGV_MAPERR or SEGV_ACCERR, and a signal sent with kill()
// neither (XNU's sendsig() takes the code from the fault). It is a request
// too, from SpringBoard itself or another process, which the kernel does
// not say for SIGSEGV.
static void safe_mode_request(int signal_number, siginfo_t *info, void *context) {
    record_signal("SIGSEGV", info, context);
    sigaction(SIGSEGV, &before_request, NULL);
#if defined(__arm64__)
    const ucontext_t *state = context;
    uint32_t exception_class = state && state->uc_mcontext ? (state->uc_mcontext->__es.__esr >> 26) & 0x3f : 0;
    if (exception_class == EXCEPTION_CLASS_SVC64) {
        uint64_t call = state->uc_mcontext->__ss.__x[16];
        if (call == SYSCALL_PTHREAD_KILL) {
            // Blocked until the handler returns, then as it was.
            raise(signal_number);
            return;
        }
        write_reason(call == SYSCALL_KILL
                         ? "SpringBoard sent itself SIGSEGV, as a Safe Mode button in Control Center does\n"
                         : "SpringBoard was sent SIGSEGV by another process\n");
        // As a package manager's restart does: launchd starts SpringBoard
        // again at once after a signal, but after a clean exit only when
        // something asks for it, which took 45 seconds on iOS 26.0. No
        // crash report is written for SIGKILL.
        kill(getpid(), SIGKILL);
        _exit(1);
    }
#else
    (void)context;
#endif
    if (info && info->si_code != SEGV_MAPERR && info->si_code != SEGV_ACCERR) {
        write_reason("SpringBoard was sent SIGSEGV on purpose, as a Safe Mode button does\n");
        kill(getpid(), SIGKILL);
        _exit(1);
    }
    // A fault: the instruction runs again and faults as before.
    (void)signal_number;
}

// The jailbreak may close the loader as soon as it has run, as Dopamine's
// systemhook does, and dyld then unloads it: a signal handler of its own
// would then point at nothing, and the signal would crash SpringBoard
// outside any image. So before it catches a signal, the loader keeps itself
// loaded for good.
static bool keep_loaded(void) {
    Dl_info info;
    if (!dladdr((const void *)burrow_code_address((const void *)keep_loaded), &info) || !info.dli_fname) {
        return false;
    }
    return dlopen(info.dli_fname, RTLD_NOW | RTLD_NOLOAD | RTLD_NODELETE) != NULL;
}

// Whether the handler is still the loader's later on, or a tweak replaced
// it.
static void record_handler(void *when) {
    struct sigaction now;
    if (sigaction(SIGSEGV, NULL, &now) != 0) {
        return;
    }
    int fd = open(SIGNAL_RECORD, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        record_text(fd, now.sa_sigaction == safe_mode_request ? "handler ours" : "handler other");
        record_number(fd, "after", (uint64_t)(uintptr_t)when);
        record_number(fd, "pid", (uint64_t)getpid());
        record_number(fd, "now", (uint64_t)(uintptr_t)now.sa_sigaction);
        record_text(fd, "\n");
        close(fd);
    }
}

static void catch_safe_mode_requests(void) {
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_sigaction = safe_mode_request;
    action.sa_flags = SA_SIGINFO;
    sigemptyset(&action.sa_mask);
    sigaction(SIGSEGV, &action, &before_request);
    int fd = open(SIGNAL_RECORD, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        record_text(fd, "caught");
        record_number(fd, "pid", (uint64_t)getpid());
        record_number(fd, "before", (uint64_t)(uintptr_t)before_request.sa_sigaction);
        record_number(fd, "flags", (uint64_t)before_request.sa_flags);
        record_text(fd, "\n");
        close(fd);
    }
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0),
                     (void *)(uintptr_t)20, record_handler);
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0),
                     (void *)(uintptr_t)90, record_handler);
}

// Whether this process is the program at path. The names are compared
// first, so that in every other process the paths are not resolved.
static bool is_program(const char *path) {
    char executable[PATH_MAX], resolved[PATH_MAX], wanted[PATH_MAX];
    uint32_t size = sizeof executable;
    if (!path || _NSGetExecutablePath(executable, &size) != 0) {
        return false;
    }
    const char *name = strrchr(executable, '/');
    const char *wanted_name = strrchr(path, '/');
    if (strcmp(name ? name + 1 : executable, wanted_name ? wanted_name + 1 : path) != 0) {
        return false;
    }
    return realpath(executable, resolved) && realpath(path, wanted) && strcmp(resolved, wanted) == 0;
}

// SIGTERM or SIGINT in SpringBoard in safe mode: a normal restart, which
// leaves safe mode, as in ElleKit.
static void leave_safe_mode(int signal_number, siginfo_t *info, void *context) {
    (void)info;
    (void)context;
    unlink(safe_mode_file);
    raise(signal_number);
}

static void catch_signal(int signal_number, void (*handler)(int, siginfo_t *, void *)) {
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_sigaction = handler;
    action.sa_flags = SA_SIGINFO | SA_RESETHAND | SA_NODEFER;
    sigemptyset(&action.sa_mask);
    sigaction(signal_number, &action, NULL);
}

// Whether SpringBoard starts without tweaks: in SpringBoard, at springboard,
// while the safe mode file is there. SpringBoard also takes requests for it
// from then on. In any other process, false, and nothing changes.
static bool springboard_safe_mode(const char *springboard, const char *file) {
    // SpringBoard first: other processes, such as sandboxed apps, never
    // look for the file.
    if (!file || strlen(file) >= sizeof safe_mode_file || !is_program(springboard)) {
        return false;
    }
    memcpy(safe_mode_file, file, strlen(file) + 1);
    // Without its handlers, burrowd's report path and its alert still
    // enter and leave safe mode.
    bool kept = keep_loaded();
    if (kept) {
        catch_safe_mode_requests();
    } else {
        os_log_error(OS_LOG_DEFAULT, "Burrow: cannot keep the loader loaded; SpringBoard's signals are left alone");
    }
    if (access(file, F_OK) != 0) {
        return false;
    }
    if (kept) {
        catch_signal(SIGTERM, leave_safe_mode);
        catch_signal(SIGINT, leave_safe_mode);
    }
#ifndef BURROW_LOADER_TESTING
    notify_post(SPRINGBOARD_SAFE_MODE_NOTIFICATION);
#endif
    os_log(OS_LOG_DEFAULT, "Burrow: SpringBoard is in safe mode; no tweaks loaded");
    return true;
}

#ifndef BURROW_LOADER_TESTING
// out = root followed by path, when it fits.
static bool join_path(char out[PATH_MAX], const char *root, const char *path) {
    int length = snprintf(out, PATH_MAX, "%s%s", root, path);
    return length > 0 && length < PATH_MAX;
}
#endif

// Whether burrowd's guard has turned every tweak off: it makes the marker
// file after a crash inside Burrow, or when SpringBoard keeps crashing soon
// after Burrow is installed, and burrowctl resume removes it. The loader
// looks for it before it reads anything else, so that while it is there not
// even the loader's own code that crashed runs again.
static bool turned_off_by_guard(const char *marker) {
    return marker && access(marker, F_OK) == 0;
}

__attribute__((constructor)) static void burrow_loader_start(void) {
    if (safe_mode_requested()) {
        return;
    }
#ifdef BURROW_LOADER_TESTING
    // Test builds only: the loader tests choose the paths.
    const char *directory = getenv("BURROW_TEST_TWEAK_DIRECTORY");
    const char *settings = getenv("BURROW_TEST_LOADER_SETTINGS");
    const char *old_abi_shim = getenv("BURROW_TEST_OLD_ABI_SHIM");
    if (turned_off_by_guard(getenv("BURROW_TEST_TWEAKS_OFF")) ||
        springboard_safe_mode(getenv("BURROW_TEST_SPRINGBOARD"), getenv("BURROW_TEST_SAFE_MODE_FILE")) ||
        !directory || !settings) {
        return;
    }
#else
    // /var/jb, or the hidden root on RootHide. Without it there is nothing
    // to load.
    char root[PATH_MAX];
    char marker[PATH_MAX], directory[PATH_MAX], settings[PATH_MAX], old_abi_shim[PATH_MAX];
    if (!burrow_jailbreak_root(root, sizeof root)) {
        os_log_error(OS_LOG_DEFAULT, "Burrow: cannot find the jailbreak root; no tweaks loaded");
        return;
    }
    if (!join_path(marker, root, "/etc/burrow/tweaks-off")) {
        os_log_error(OS_LOG_DEFAULT, "Burrow: the jailbreak root's path is too long; no tweaks loaded");
        return;
    }
    if (turned_off_by_guard(marker) || springboard_safe_mode(SPRINGBOARD_PATH, SPRINGBOARD_SAFE_MODE_FILE)) {
        return;
    }
    // The shim's path is where the old ABI shim's package puts it, as for
    // ElleKit's loader.
    if (!join_path(directory, root, "/usr/lib/TweakInject") || !join_path(settings, root, "/etc/burrow/loader.plist") ||
        !join_path(old_abi_shim, root, "/usr/lib/ellekit/OldABI.dylib")) {
        os_log_error(OS_LOG_DEFAULT, "Burrow: the jailbreak root's path is too long; no tweaks loaded");
        return;
    }
#endif
    load_tweaks(directory, settings, old_abi_shim);
}
