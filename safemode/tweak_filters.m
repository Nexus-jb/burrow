// SPDX-License-Identifier: Apache-2.0

#import "tweak_filters.h"

#import "inspect.h"
#import "safe_mode.h"

#include <CoreFoundation/CoreFoundation.h>

// As in the loader.
static NSString *const TweakSuffix = @".dylib";
static const NSUInteger MaxTweaks = 4096;
static const NSUInteger MaxBundleDepth = 4;

static BOOL is_number(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFNumberGetTypeID();
}

static BOOL is_true(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() && [value boolValue];
}

static id read_property_list(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    return data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL] : nil;
}

static BOOL has_bundle_extension(NSString *name) {
    for (NSString *extension in @[ @".app", @".appex", @".framework", @".bundle", @".xpc" ]) {
        if (name.length > extension.length && [name hasSuffix:extension]) {
            return YES;
        }
    }
    return NO;
}

// The bundle that holds a file, as the loader finds it: the nearest
// enclosing directory, at most MaxBundleDepth levels up, with a bundle
// extension.
static NSString *enclosing_bundle(NSString *path) {
    NSString *bundle = path;
    for (NSUInteger level = 0; level < MaxBundleDepth; level++) {
        bundle = bundle.stringByDeletingLastPathComponent;
        if (bundle.length <= 1) {
            return nil;
        }
        if (has_bundle_extension(bundle.lastPathComponent)) {
            return bundle;
        }
    }
    return nil;
}

// The CoreFoundationVersion key, as the loader reads it: one number is a
// lowest version; two numbers never match; anything else sets no condition.
// A value that is not an array never matches.
static BOOL core_foundation_matches(id bounds) {
    if (![bounds isKindOfClass:[NSArray class]]) {
        return NO;
    }
    NSArray *array = bounds;
    if (array.count != 1 && array.count != 2) {
        return YES;
    }
    if (!is_number(array.firstObject)) {
        return YES;
    }
    return array.count == 1 && kCFCoreFoundationVersionNumber >= [array.firstObject doubleValue];
}

static BOOL listed(id list, NSString *tweak) {
    return [list isKindOfClass:[NSArray class]] && ([list containsObject:tweak] || [list containsObject:@"*"]);
}

@implementation BurrowTweakFilters {
    NSString *_directory;
    NSString *_settingsPath;
    // Each tweak with a filter: Name, Filter and Manager.
    NSArray<NSDictionary *> *_tweaks;
    // Bundle paths to their identifiers, or NSNull when they have none.
    NSMutableDictionary<NSString *, id> *_identifiers;
}

- (instancetype)initWithTweakDirectory:(NSString *)directory settingsPath:(NSString *)settingsPath {
    self = [super init];
    if (self) {
        _directory = [directory copy];
        _settingsPath = [settingsPath copy];
        _identifiers = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSString *)pathOfTweak:(NSString *)name {
    return [_directory stringByAppendingPathComponent:[name stringByAppendingString:TweakSuffix]];
}

- (NSArray<NSDictionary *> *)tweaks {
    if (_tweaks) {
        return _tweaks;
    }
    NSMutableArray<NSDictionary *> *tweaks = [NSMutableArray array];
    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:_directory error:NULL];
    NSUInteger count = 0;
    for (NSString *file in [files sortedArrayUsingSelector:@selector(compare:)]) {
        if ([file hasPrefix:@"."] || file.length <= TweakSuffix.length || ![file hasSuffix:TweakSuffix]) {
            continue;
        }
        if (++count > MaxTweaks) {
            break;
        }
        NSString *name = [file substringToIndex:file.length - TweakSuffix.length];
        id list = read_property_list([_directory stringByAppendingPathComponent:[name stringByAppendingString:@".plist"]]);
        id filter = [list isKindOfClass:[NSDictionary class]] ? list[@"Filter"] : nil;
        if (![filter isKindOfClass:[NSDictionary class]]) {
            // Without a filter the loader does not load a tweak.
            continue;
        }
        [tweaks addObject:@{ @"Name" : name, @"Filter" : filter, @"Manager" : @(is_true(list[@"IsTweakManager"])) }];
    }
    _tweaks = tweaks;
    return _tweaks;
}

- (id)identifierOfBundle:(NSString *)bundle {
    id identifier = _identifiers[bundle];
    if (identifier) {
        return identifier;
    }
    identifier = [NSNull null];
    for (NSString *place in @[ @"Info.plist", @"Contents/Info.plist", @"Resources/Info.plist" ]) {
        id info = read_property_list([bundle stringByAppendingPathComponent:place]);
        id value = [info isKindOfClass:[NSDictionary class]] ? info[@"CFBundleIdentifier"] : nil;
        if ([value isKindOfClass:[NSString class]]) {
            identifier = value;
            break;
        }
    }
    _identifiers[bundle] = identifier;
    return identifier;
}

// The bundles surely loaded in the report's process: its own, those of the
// images the report lists, and those of the libraries its executable loads
// directly. Libraries loaded through others, or with dlopen, are not known.
- (NSSet<NSString *> *)bundlesLoadedInReport:(BurrowCrashReport *)report {
    NSMutableSet<NSString *> *identifiers = [NSMutableSet set];
    if (report.bundleIdentifier.length) {
        [identifiers addObject:report.bundleIdentifier];
    }
    NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
    for (BurrowCrashImage *image in report.images) {
        if (image.path.length) {
            [paths addObject:image.path];
        }
    }
    if (report.processPath.length) {
        for (NSString *library in BurrowLinkedLibraries(report.processPath)) {
            if ([library hasPrefix:@"/"]) {
                [paths addObject:library];
            }
        }
    }
    for (NSString *path in paths) {
        NSString *bundle = enclosing_bundle(path);
        id identifier = bundle ? [self identifierOfBundle:bundle] : nil;
        if ([identifier isKindOfClass:[NSString class]]) {
            [identifiers addObject:identifier];
        }
    }
    return identifiers;
}

// The keys combine as in the loader: CoreFoundationVersion, when present,
// must match; then Executables or Bundles is enough. Classes cannot be
// checked once the process is gone.
- (BOOL)filter:(NSDictionary *)filter
    matchesExecutable:(NSString *)executable
              bundles:(NSSet<NSString *> * (^)(void))bundles {
    id versions = filter[@"CoreFoundationVersion"];
    if (versions && !core_foundation_matches(versions)) {
        return NO;
    }
    id executables = filter[@"Executables"];
    if ([executables isKindOfClass:[NSArray class]] && [executables containsObject:executable]) {
        return YES;
    }
    id wanted = filter[@"Bundles"];
    if (![wanted isKindOfClass:[NSArray class]]) {
        return NO;
    }
    NSSet<NSString *> *loaded = bundles();
    for (id identifier in wanted) {
        // As in the loader, an identifier also matches in lower case.
        if ([identifier isKindOfClass:[NSString class]] &&
            ([loaded containsObject:identifier] || [loaded containsObject:[identifier lowercaseString]])) {
            return YES;
        }
    }
    return NO;
}

- (NSArray<NSString *> *)tweaksLoadedInReport:(BurrowCrashReport *)report {
    NSString *executable = report.processPath.lastPathComponent.length ? report.processPath.lastPathComponent
                                                                         : report.processName;
    if (!executable.length || !self.tweaks.count) {
        return @[];
    }
    // Settings that cannot be read make the loader load nothing.
    NSDictionary *settings = nil;
    if (_settingsPath.length && [[NSFileManager defaultManager] fileExistsAtPath:_settingsPath]) {
        settings = read_property_list(_settingsPath);
        if (![BurrowSafeMode settingsAreValid:settings]) {
            return @[];
        }
    }
    NSDictionary *processes = settings[@"DisabledInProcesses"];
    __block NSSet<NSString *> *loaded = nil;
    NSSet<NSString *> * (^bundles)(void) = ^NSSet<NSString *> *(void) {
        if (!loaded) {
            loaded = [self bundlesLoadedInReport:report];
        }
        return loaded;
    };
    NSMutableArray<NSString *> *tweaks = [NSMutableArray array];
    NSMutableArray<NSString *> *managers = [NSMutableArray array];
    for (NSDictionary *tweak in self.tweaks) {
        NSString *name = tweak[@"Name"];
        if (listed(settings[@"DisabledTweaks"], name) ||
            (report.bundleIdentifier && listed(processes[report.bundleIdentifier], name)) ||
            listed(processes[executable], name)) {
            continue;
        }
        if (![self filter:tweak[@"Filter"] matchesExecutable:executable bundles:bundles]) {
            continue;
        }
        if ([tweak[@"Manager"] boolValue]) {
            [managers addObject:name];
        } else {
            [tweaks addObject:name];
        }
    }
    if (tweaks.count) {
        [tweaks addObjectsFromArray:managers];
    }
    return [tweaks sortedArrayUsingSelector:@selector(compare:)];
}

@end
