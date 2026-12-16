// SPDX-License-Identifier: Apache-2.0
//
// Runs Burrow's crash analyzer, unchanged, on crash reports from other
// devices. A device's tweak directories and jailbreak root are worked out
// from the paths of the images its report lists. Prints one JSON object per
// report.
//
// Usage: analyze <report.ips>...

#import <Foundation/Foundation.h>

#import "crash_analysis.h"
#import "crash_report.h"

static NSString *first_match(NSString *pattern, NSString *text, NSUInteger group) {
    NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
    NSTextCheckingResult *match = [expression firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!match || [match rangeAtIndex:group].location == NSNotFound) {
        return nil;
    }
    return [text substringWithRange:[match rangeAtIndex:group]];
}

static NSDictionary *report_body(NSString *path) {
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    NSRange newline = [text rangeOfString:@"\n"];
    if (newline.location == NSNotFound) {
        return @{};
    }
    NSData *data = [[text substringFromIndex:NSMaxRange(newline)] dataUsingEncoding:NSUTF8StringEncoding];
    id body = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [body isKindOfClass:[NSDictionary class]] ? body : @{};
}

static NSString *frame_text(BurrowCrashFrame *frame) {
    if (!frame) {
        return nil;
    }
    NSString *image = frame.image.name ?: frame.image.path.lastPathComponent ?: @"?";
    return frame.symbol.length ? [NSString stringWithFormat:@"%@ (%@ + %llu)", image, frame.symbol, frame.symbolOffset]
                               : [NSString stringWithFormat:@"%@ + 0x%llx", image, frame.imageOffset];
}

static NSDictionary *analyze(NSString *path) {
    NSError *error = nil;
    BurrowCrashReport *report = [BurrowCrashReport reportWithContentsOfFile:path error:&error];
    if (!report) {
        return @{ @"file" : path, @"error" : error.localizedDescription ?: @"unreadable" };
    }
    NSMutableOrderedSet<NSString *> *directories = [NSMutableOrderedSet orderedSet];
    NSMutableOrderedSet<NSString *> *roots = [NSMutableOrderedSet orderedSet];
    NSArray<NSString *> *rootPatterns = @[
        @"^(.*/\\.jbroot-[0-9A-Fa-f]+)/", @"^(/private/preboot/[^/]+/(?:[^/]+/)?procursus)/",
        @"^(/(?:private/)?var/jb)/", @"^(/cores/binpack)/"
    ];
    for (BurrowCrashImage *image in report.images) {
        NSString *imagePath = image.path;
        if (!imagePath.length) {
            continue;
        }
        NSString *root = first_match(
            @"^(.*)/(?:Library/MobileSubstrate/DynamicLibraries|usr/lib/TweakInject|Library/TweakInject)/[^/]+\\.dylib$",
            imagePath, 1);
        if (root) {
            [directories addObject:imagePath.stringByDeletingLastPathComponent];
            if (root.length) {
                [roots addObject:root];
            }
        }
        for (NSString *pattern in rootPatterns) {
            NSString *found = first_match(pattern, imagePath, 1);
            if (found) {
                [roots addObject:found];
            }
        }
    }
    BurrowCrashAnalyzer *analyzer = [[BurrowCrashAnalyzer alloc] initWithTweakDirectories:directories.array
                                                                           jailbreakRoots:roots.array];
    BurrowCrashAnalysis *analysis = [analyzer analyzeReport:report];
    NSDictionary *body = report_body(path);
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"file"] = path;
    result[@"process"] = report.processName;
    result[@"os"] = (id)report.osVersion ?: [NSNull null];
    result[@"crash"] = @(report.isCrash);
    result[@"converted"] = @([body[@"_converted_from_text"] boolValue]);
    result[@"unlistedTweaks"] = body[@"_unlisted_tweaks"] ?: @[];
    result[@"format"] = body[@"_format"] ?: ([body[@"_converted_from_text"] boolValue] ? @"text" : @"json");
    // The tweak the crash reporter that wrote the report blamed, if it did.
    result[@"reporterCulprit"] = body[@"_culprit"] ?: [NSNull null];
    result[@"tweakDirectories"] = directories.array;
    result[@"roots"] = roots.array;
    result[@"tweaks"] = analysis.tweaks;
    result[@"suspect"] = (id)analysis.culprit ?: [NSNull null];
    result[@"frame"] = (id)frame_text(analysis.culpritFrame) ?: [NSNull null];
    result[@"reason"] = analysis.reason;
    return result;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++) {
            NSDictionary *result = analyze([NSString stringWithUTF8String:argv[i]]);
            NSData *data = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:NULL];
            printf("%s\n", [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding].UTF8String);
        }
    }
    return 0;
}
