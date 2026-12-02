#import "FNVModlistIO.h"

#include <CommonCrypto/CommonCrypto.h>

#include <stdio.h>

// ---------------------------------------------------------------------------------------------
// Phase 3B: portable .macbethlist.json export/import and an ARM64 compatibility inspector for
// Wabbajack (.wabbajack) packages and Nexus Collections (collection.json).
//
// Everything here is synchronous and offline. Archive containers are unpacked with
// /usr/bin/bsdtar (libarchive) into a scratch directory that is always removed again.
// ---------------------------------------------------------------------------------------------

static NSString *const kFNVModlistErrorDomain = @"FNVModlistIO";
static NSString *const kFNVModlistFormat = @"macbeth-modlist";
static const NSInteger kFNVModlistFormatVersion = 1;

static NSError *FNVModlistError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:kFNVModlistErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"unknown error"}];
}

#pragma mark - Small JSON helpers

static NSString *FNVMLString(id value, NSString *fallback) {
    if ([value isKindOfClass:NSString.class]) {
        NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:
                              NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length) return text;
    }
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value stringValue];
    return fallback;
}

static NSInteger FNVMLInteger(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value integerValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value integerValue];
    return 0;
}

static BOOL FNVMLBool(id value, BOOL fallback) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value boolValue];
    if ([value isKindOfClass:NSString.class]) {
        NSString *lower = [(NSString *)value lowercaseString];
        if ([lower isEqualToString:@"true"] || [lower isEqualToString:@"yes"]) return YES;
        if ([lower isEqualToString:@"false"] || [lower isEqualToString:@"no"]) return NO;
    }
    return fallback;
}

static NSDictionary *FNVMLDictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? (NSDictionary *)value : nil;
}

static NSArray *FNVMLArray(id value) {
    return [value isKindOfClass:NSArray.class] ? (NSArray *)value : nil;
}

static NSArray<NSString *> *FNVMLStringArray(id value) {
    NSArray *array = FNVMLArray(value);
    if (!array) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id item in array) {
        NSString *text = FNVMLString(item, nil);
        if (text.length) [out addObject:text];
    }
    return out;
}

// Case-insensitive dictionary lookup (collections and Wabbajack files are hand-edited often).
static id FNVMLValueIgnoringCase(NSDictionary *dictionary, NSString *key) {
    if (![dictionary isKindOfClass:NSDictionary.class] || key.length == 0) return nil;
    id direct = dictionary[key];
    if (direct) return direct;
    for (id candidate in dictionary) {
        if (![candidate isKindOfClass:NSString.class]) continue;
        if ([(NSString *)candidate caseInsensitiveCompare:key] == NSOrderedSame) return dictionary[candidate];
    }
    return nil;
}

#pragma mark - Models

@implementation FNVModlistEntry
@end

@implementation FNVModlistDocument
@end

@implementation FNVExternalModItem
@end

@implementation FNVExternalModlistReport
@end

#pragma mark - ARM64 compatibility rules

// Windows-only native code: x86 DLLs, script extenders, memory/tick fixers, injectors and
// GPU-level post-processors. Matched as case-insensitive substrings against the mod name; the
// archive name is only checked for bare Windows binaries ("Texture-Pack-ENB.7z" is a mislabel
// trap, while "just-a-dll.dll" is not).
static NSArray<NSString *> *FNVX86DllKeywords(void) {
    static NSArray<NSString *> *keywords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keywords = @[
            @"nvse", @"xnvse", @"fose", @"obse", @"xobse", @"skse", @"jip ln", @"johnnyguitar",
            @"stewie", @"nvtf", @"tick fix", @"nvhr", @"heap replacer", @"crash logger",
            @"enbseries", @"enb binary", @"reshade", @"dxvk", @"d3d9.dll", @"command extender",
            @"knvse", @"showoff", @"engine fixes", @"address library", @"mcm helper", @"skyui",
            @"obge", @"4gb patch", @"mod limit fix", @"script extender", @"dll plugin",
        ];
    });
    return keywords;
}

// A short, user-facing explanation per keyword family.
static NSString *FNVX86DllExplanation(NSString *keyword) {
    if ([keyword isEqualToString:@"nvse"] || [keyword isEqualToString:@"xnvse"] ||
        [keyword isEqualToString:@"fose"] || [keyword isEqualToString:@"obse"] ||
        [keyword isEqualToString:@"xobse"] || [keyword isEqualToString:@"skse"] ||
        [keyword isEqualToString:@"script extender"]) {
        return @"Ships a Windows x86 script extender (or a plugin for one). MacBeth uses its own "
               @"native runtime, so the .dll is skipped; assets and .esp/.esm plugins still install.";
    }
    if ([keyword isEqualToString:@"enbseries"] || [keyword isEqualToString:@"enb binary"] ||
        [keyword isEqualToString:@"reshade"] || [keyword isEqualToString:@"dxvk"] ||
        [keyword isEqualToString:@"d3d9.dll"]) {
        return @"Replaces or wraps the Windows Direct3D 9 d3d9.dll. MacBeth renders through Metal "
               @"instead, so the DLL cannot be loaded (its shaders/INI presets are inert).";
    }
    if ([keyword isEqualToString:@"tick fix"] || [keyword isEqualToString:@"nvhr"] ||
        [keyword isEqualToString:@"heap replacer"] || [keyword isEqualToString:@"4gb patch"] ||
        [keyword isEqualToString:@"mod limit fix"] || [keyword isEqualToString:@"address library"] ||
        [keyword isEqualToString:@"engine fixes"] || [keyword isEqualToString:@"crash logger"]) {
        return @"Patches x86 engine memory layout (heap/tick/address/limit fix). Not applicable to "
               @"the native ARM64 runtime; safe to keep on disk but it will not load.";
    }
    return @"Contains a Windows x86 .dll plugin/injector that cannot run natively on ARM64 macOS; "
           @"loose files and .esp/.esm plugins from the same archive still work.";
}

#pragma mark - Archive helpers

static NSArray<NSString *> *FNVMLArchiveExtensions(void) {
    return @[@"zip", @"7z", @"rar", @"tar", @"gz", @"tgz", @"xz", @"bz2", @"zipx", @"wabbajack"];
}

static BOOL FNVMLFileExists(NSString *path) {
    if (path.length == 0) return NO;
    BOOL isDir = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && !isDir;
}

// Regular, non-hidden files directly inside dir (sorted for deterministic output).
static NSArray<NSString *> *FNVMLFileNamesInDirectory(NSString *dir) {
    if (dir.length == 0) return @[];
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *leaf in entries ?: @[]) {
        if ([leaf hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:leaf];
        BOOL isDir = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        [out addObject:leaf];
    }
    return [out sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
}

static BOOL FNVMLIsArchiveName(NSString *name) {
    NSString *ext = name.pathExtension.lowercaseString;
    if (ext.length == 0) return NO;
    return [FNVMLArchiveExtensions() containsObject:ext];
}

// Unpacks an archive into a fresh scratch directory using /usr/bin/bsdtar (libarchive). Returns the
// scratch path (caller removes it) or nil when extraction failed.
static NSString *FNVMLUnpackArchive(NSString *archivePath, NSString **outFailure) {
    if (!FNVMLFileExists(archivePath)) {
        if (outFailure) *outFailure = @"archive not found";
        return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *scratch = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"macbeth-modlist-%@", NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:scratch withIntermediateDirectories:YES attributes:nil error:NULL];

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/bsdtar"];
    task.arguments = @[@"-xf", archivePath, @"-C", scratch];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSError *launchError = nil;
    if (![task launchAndReturnError:&launchError]) {
        if (outFailure) *outFailure = launchError.localizedDescription ?: @"could not launch bsdtar";
        [fm removeItemAtPath:scratch error:NULL];
        return nil;
    }
    NSData *output = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0) {
        if (outFailure) {
            NSString *text = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
            *outFailure = text.length ? text : @"bsdtar could not unpack the archive";
        }
        [fm removeItemAtPath:scratch error:NULL];
        return nil;
    }
    return scratch;
}

// Depth-first search for the first regular file whose lowercase name matches one of `names`.
static NSString *FNVMLFindFileNamed(NSString *root, NSArray<NSString *> *names) {
    if (root.length == 0) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger guard = 0;
    while (queue.count && guard++ < 20000) {
        NSString *dir = queue.firstObject;
        [queue removeObjectAtIndex:0];
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:NULL];
        entries = [(entries ?: @[]) sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
        for (NSString *leaf in entries) {
            NSString *full = [dir stringByAppendingPathComponent:leaf];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:full isDirectory:&isDir]) continue;
            if (isDir) {
                [queue addObject:full];
                continue;
            }
            for (NSString *wanted in names) {
                if ([leaf caseInsensitiveCompare:wanted] == NSOrderedSame) return full;
            }
        }
    }
    return nil;
}

static id FNVMLJSONObjectAtPath(NSString *path, NSError **outError) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) {
        if (outError) *outError = FNVModlistError(4, [NSString stringWithFormat:
            @"%@ is empty or unreadable", path.lastPathComponent]);
        return nil;
    }
    NSError *jsonError = nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (!json) {
        if (outError) *outError = FNVModlistError(5, [NSString stringWithFormat:
            @"%@ is not valid JSON: %@", path.lastPathComponent,
            jsonError.localizedDescription ?: @"unknown parse error"]);
        return nil;
    }
    return json;
}

#pragma mark - IO

@interface FNVModlistIO (FNVModlistPrivate)
+ (FNVExternalModlistReport *)inspectCollectionJSON:(NSDictionary *)json
                                            gameDir:(NSString *)gameDir
                                       downloadsDir:(NSURL *)downloadsDir;
+ (FNVExternalModlistReport *)inspectWabbajackJSON:(NSDictionary *)json
                                          gameDir:(NSString *)gameDir
                                     downloadsDir:(NSURL *)downloadsDir;
+ (void)finalizeReport:(FNVExternalModlistReport *)report downloadsDir:(NSURL *)downloadsDir;
+ (void)removeScratchDirectories:(NSArray<NSString *> *)paths;
@end

@implementation FNVModlistIO

#pragma mark SHA-256

+ (NSString *)sha256ForFileAtPath:(NSString *)path {
    if (path.length == 0) return nil;
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] || isDir) return nil;

    FILE *file = fopen(path.fileSystemRepresentation, "rb");
    if (!file) return nil;

    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    unsigned char buffer[64 * 1024];
    size_t got = 0;
    while ((got = fread(buffer, 1, sizeof buffer, file)) > 0) {
        CC_SHA256_Update(&context, buffer, (CC_LONG)got);
    }
    BOOL readFailed = (ferror(file) != 0);
    fclose(file);
    if (readFailed) return nil;

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);

    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

#pragma mark Portable modlist export / import

+ (NSData *)exportModlistDocument:(FNVModlistDocument *)doc outError:(NSError **)outError {
    if (outError) *outError = nil;
    if (!doc) {
        if (outError) *outError = FNVModlistError(6, @"No modlist document to export.");
        return nil;
    }

    NSMutableArray<NSDictionary *> *mods = [NSMutableArray array];
    for (FNVModlistEntry *entry in doc.mods ?: @[]) {
        if (![entry isKindOfClass:FNVModlistEntry.class]) continue;
        NSMutableDictionary *item = [NSMutableDictionary dictionary];
        item[@"id"] = entry.identifier ?: @"";
        item[@"name"] = entry.name.length ? entry.name : (entry.identifier ?: @"");
        item[@"enabled"] = @(entry.enabled);
        item[@"archive"] = entry.archive ?: @"";
        item[@"archiveSha256"] = entry.archiveSha256 ?: @"";
        item[@"nexusModId"] = @(entry.nexusModId);
        item[@"nexusFileId"] = @(entry.nexusFileId);
        item[@"version"] = entry.version ?: @"";
        item[@"author"] = entry.author ?: @"";
        item[@"hasX86Dll"] = @(entry.hasX86Dll);
        if (entry.fomodChoices.count > 0) item[@"fomodChoices"] = entry.fomodChoices;
        [mods addObject:item];
    }

    NSMutableDictionary *json = [@{
        @"format": kFNVModlistFormat,
        @"version": @(doc.version > 0 ? doc.version : kFNVModlistFormatVersion),
        @"gameDir": doc.gameDir ?: @"",
        @"profileName": doc.profileName ?: @"",
        @"exportedAt": doc.exportedAt ?: @"",
        @"archiveInvalidation": @(doc.archiveInvalidation),
        @"mods": mods,
        @"plugins": doc.plugins ?: @[],
        @"manualPlugins": doc.manualPlugins ?: @[],
    } mutableCopy];
    if (doc.reshadePreset.length > 0) json[@"reshadePreset"] = doc.reshadePreset;

    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&jsonError];
    if (!data) {
        if (outError) *outError = FNVModlistError(7, [NSString stringWithFormat:
            @"Could not serialize the modlist: %@", jsonError.localizedDescription ?: @"unknown error"]);
        return nil;
    }
    return data;
}

+ (FNVModlistDocument *)parseModlistData:(NSData *)data outError:(NSError **)outError {
    if (outError) *outError = nil;
    if (data.length == 0) {
        if (outError) *outError = FNVModlistError(8, @"The modlist file is empty.");
        return nil;
    }

    NSError *jsonError = nil;
    id json = [NSJSONSerialization JSONObjectWithData:data
                                              options:NSJSONReadingAllowFragments
                                                error:&jsonError];
    NSDictionary *root = FNVMLDictionary(json);
    if (!root) {
        if (outError) *outError = FNVModlistError(9, [NSString stringWithFormat:
            @"The modlist file is not a JSON object: %@", jsonError.localizedDescription ?: @"invalid JSON"]);
        return nil;
    }

    NSString *format = FNVMLString(FNVMLValueIgnoringCase(root, @"format"), @"");
    if (format.length > 0 && [format caseInsensitiveCompare:kFNVModlistFormat] != NSOrderedSame) {
        if (outError) *outError = FNVModlistError(10, [NSString stringWithFormat:
            @"Unsupported modlist format “%@” (expected “%@”).", format, kFNVModlistFormat]);
        return nil;
    }
    NSArray *rawMods = FNVMLArray(FNVMLValueIgnoringCase(root, @"mods"));
    if (!rawMods) {
        if (outError) *outError = FNVModlistError(11, @"The modlist has no “mods” array.");
        return nil;
    }

    FNVModlistDocument *doc = [[FNVModlistDocument alloc] init];
    doc.format = format.length ? format : kFNVModlistFormat;
    doc.version = FNVMLInteger(FNVMLValueIgnoringCase(root, @"version"));
    if (doc.version <= 0) doc.version = kFNVModlistFormatVersion;
    doc.gameDir = FNVMLString(FNVMLValueIgnoringCase(root, @"gameDir"), @"");
    doc.profileName = FNVMLString(FNVMLValueIgnoringCase(root, @"profileName"), @"");
    doc.exportedAt = FNVMLString(FNVMLValueIgnoringCase(root, @"exportedAt"), @"");
    doc.archiveInvalidation = FNVMLBool(FNVMLValueIgnoringCase(root, @"archiveInvalidation"), YES);

    NSMutableArray<FNVModlistEntry *> *mods = [NSMutableArray array];
    for (id rawItem in rawMods) {
        NSDictionary *item = FNVMLDictionary(rawItem);
        if (!item) continue;
        FNVModlistEntry *entry = [[FNVModlistEntry alloc] init];
        entry.identifier = FNVMLString(FNVMLValueIgnoringCase(item, @"id"), @"");
        entry.name = FNVMLString(FNVMLValueIgnoringCase(item, @"name"), @"");
        if (entry.identifier.length == 0) entry.identifier = entry.name;
        if (entry.identifier.length == 0) continue;
        if (entry.name.length == 0) entry.name = entry.identifier;
        entry.enabled = FNVMLBool(FNVMLValueIgnoringCase(item, @"enabled"), YES);
        entry.archive = FNVMLString(FNVMLValueIgnoringCase(item, @"archive"), @"");
        NSString *sha = FNVMLString(FNVMLValueIgnoringCase(item, @"archiveSha256"), @"");
        entry.archiveSha256 = [sha lowercaseString];
        entry.nexusModId = FNVMLInteger(FNVMLValueIgnoringCase(item, @"nexusModId"));
        entry.nexusFileId = FNVMLInteger(FNVMLValueIgnoringCase(item, @"nexusFileId"));
        entry.version = FNVMLString(FNVMLValueIgnoringCase(item, @"version"), @"");
        entry.author = FNVMLString(FNVMLValueIgnoringCase(item, @"author"), @"");
        entry.hasX86Dll = FNVMLBool(FNVMLValueIgnoringCase(item, @"hasX86Dll"), NO);
        NSDictionary *choices = FNVMLDictionary(FNVMLValueIgnoringCase(item, @"fomodChoices"));
        entry.fomodChoices = choices.count ? choices : nil;
        [mods addObject:entry];
    }

    doc.mods = mods;
    doc.plugins = FNVMLStringArray(FNVMLValueIgnoringCase(root, @"plugins"));
    doc.manualPlugins = FNVMLStringArray(FNVMLValueIgnoringCase(root, @"manualPlugins"));
    doc.reshadePreset = FNVMLString(FNVMLValueIgnoringCase(root, @"reshadePreset"), @"");
    return doc;
}

+ (NSString *)locateLocalArchiveForEntry:(FNVModlistEntry *)entry downloadsDir:(NSURL *)downloadsDir {
    NSString *dir = downloadsDir.path;
    if (!entry || dir.length == 0) return nil;

    NSArray<NSString *> *files = FNVMLFileNamesInDirectory(dir);
    if (files.count == 0) return nil;

    NSString *wanted = entry.archive.lastPathComponent;
    if (wanted.length) {
        for (NSString *leaf in files) {
            if ([leaf caseInsensitiveCompare:wanted] == NSOrderedSame) {
                return [dir stringByAppendingPathComponent:leaf];
            }
        }
        // Nexus archives often differ only in their version suffix: compare stems as a fallback.
        NSString *stem = wanted.stringByDeletingPathExtension;
        if (stem.length) {
            for (NSString *leaf in files) {
                if ([leaf.stringByDeletingPathExtension caseInsensitiveCompare:stem] == NSOrderedSame) {
                    return [dir stringByAppendingPathComponent:leaf];
                }
            }
        }
    }

    NSString *sha = [entry.archiveSha256 lowercaseString];
    if (sha.length == 64) {
        for (NSString *leaf in files) {
            if (!FNVMLIsArchiveName(leaf)) continue;
            NSString *full = [dir stringByAppendingPathComponent:leaf];
            if ([[self sha256ForFileAtPath:full] caseInsensitiveCompare:sha] == NSOrderedSame) return full;
        }
    }
    return nil;
}

#pragma mark Compatibility analysis

+ (FNVModCompatStatus)analyzeCompatibilityForModName:(NSString *)name
                                          archiveName:(NSString *)archiveName
                                               reason:(NSString **)outReason {
    NSString *haystack = [(name ?: @"") lowercaseString];

    for (NSString *keyword in FNVX86DllKeywords()) {
        if (![haystack containsString:keyword]) continue;
        if (outReason) *outReason = FNVX86DllExplanation(keyword);
        return FNVModCompatWarningX86Dll;
    }

    // A download that *is* a Windows binary (no archive wrapper) can never be installed.
    NSString *ext = archiveName.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"dll"] || [ext isEqualToString:@"exe"] || [ext isEqualToString:@"asi"]) {
        if (outReason) *outReason = @"The download is a bare Windows binary; nothing can be installed.";
        return FNVModCompatWarningX86Dll;
    }

    if (outReason) *outReason = @"Assets, loose files and .esp/.esm plugins only — works natively.";
    return FNVModCompatCompatible;
}

#pragma mark External modlist inspection

+ (FNVExternalModlistReport *)inspectCollectionJSON:(NSDictionary *)json
                                             gameDir:(NSString *)gameDir
                                        downloadsDir:(NSURL *)downloadsDir {
    NSDictionary *root = json;
    NSDictionary *nested = FNVMLDictionary(FNVMLValueIgnoringCase(root, @"collection"));
    if (nested && FNVMLArray(FNVMLValueIgnoringCase(nested, @"mods"))) root = nested;

    NSDictionary *info = FNVMLDictionary(FNVMLValueIgnoringCase(root, @"info")) ?: @{};
    FNVExternalModlistReport *report = [[FNVExternalModlistReport alloc] init];
    report.sourceFormat = @"Nexus Collection";
    report.title = FNVMLString(FNVMLValueIgnoringCase(info, @"name"), @"Nexus Collection");
    report.author = FNVMLString(FNVMLValueIgnoringCase(info, @"author"), @"");
    report.version = FNVMLString(FNVMLValueIgnoringCase(info, @"version"), @"");
    report.game = FNVMLString(FNVMLValueIgnoringCase(info, @"domainName"), gameDir ?: @"");
    report.summary = FNVMLString(FNVMLValueIgnoringCase(info, @"summary"), @"");

    NSMutableArray<FNVExternalModItem *> *items = [NSMutableArray array];
    NSArray *rawMods = FNVMLArray(FNVMLValueIgnoringCase(root, @"mods")) ?: @[];
    NSUInteger index = 0;
    for (id rawMod in rawMods) {
        index++;
        NSDictionary *mod = FNVMLDictionary(rawMod);
        if (!mod) continue;
        NSDictionary *source = FNVMLDictionary(FNVMLValueIgnoringCase(mod, @"source")) ?: @{};

        FNVExternalModItem *item = [[FNVExternalModItem alloc] init];
        item.name = FNVMLString(FNVMLValueIgnoringCase(mod, @"name"),
                                [NSString stringWithFormat:@"Mod %lu", (unsigned long)index]);
        item.author = FNVMLString(FNVMLValueIgnoringCase(mod, @"author"), @"");
        item.version = FNVMLString(FNVMLValueIgnoringCase(mod, @"version"), @"");
        item.nexusDomain = FNVMLString(FNVMLValueIgnoringCase(source, @"domainName"),
                                       report.game ?: @"");
        item.nexusModId = FNVMLInteger(FNVMLValueIgnoringCase(source, @"modId"));
        item.nexusFileId = FNVMLInteger(FNVMLValueIgnoringCase(source, @"fileId"));
        item.archiveName = FNVMLString(FNVMLValueIgnoringCase(source, @"logicalFilename"), @"");
        item.directURL = FNVMLString(FNVMLValueIgnoringCase(source, @"url"), @"");
        [items addObject:item];
    }

    report.items = items;
    [self finalizeReport:report downloadsDir:downloadsDir];
    return report;
}

+ (FNVExternalModlistReport *)inspectWabbajackJSON:(NSDictionary *)json
                                           gameDir:(NSString *)gameDir
                                      downloadsDir:(NSURL *)downloadsDir {
    FNVExternalModlistReport *report = [[FNVExternalModlistReport alloc] init];
    report.sourceFormat = @"Wabbajack";
    report.title = FNVMLString(FNVMLValueIgnoringCase(json, @"Name"), @"Wabbajack Modlist");
    report.author = FNVMLString(FNVMLValueIgnoringCase(json, @"Author"), @"");
    report.version = FNVMLString(FNVMLValueIgnoringCase(json, @"Version"), @"");
    report.game = FNVMLString(FNVMLValueIgnoringCase(json, @"GameType"), gameDir ?: @"");
    report.summary = FNVMLString(FNVMLValueIgnoringCase(json, @"Description"), @"");

    NSMutableArray<FNVExternalModItem *> *items = [NSMutableArray array];
    NSMutableArray<NSString *> *patchedArchives = [NSMutableArray array];
    NSInteger patchDirectives = 0;

    for (id rawDirective in FNVMLArray(FNVMLValueIgnoringCase(json, @"Directives")) ?: @[]) {
        NSDictionary *directive = FNVMLDictionary(rawDirective);
        if (!directive) continue;
        NSString *type = FNVMLString(FNVMLValueIgnoringCase(directive, @"$type"), @"");
        if (![type containsString:@"PatchedFromArchive"]) continue;
        patchDirectives++;
        for (NSString *key in @[@"ArchiveName", @"PatchFileName", @"Target", @"To", @"From"]) {
            NSString *value = FNVMLString(FNVMLValueIgnoringCase(directive, key), @"");
            if (value.length && ![patchedArchives containsObject:value]) [patchedArchives addObject:value];
        }
    }

    for (id rawArchive in FNVMLArray(FNVMLValueIgnoringCase(json, @"Archives")) ?: @[]) {
        NSDictionary *archive = FNVMLDictionary(rawArchive);
        if (!archive) continue;
        NSDictionary *state = FNVMLDictionary(FNVMLValueIgnoringCase(archive, @"State")) ?: @{};

        FNVExternalModItem *item = [[FNVExternalModItem alloc] init];
        NSString *archiveName = FNVMLString(FNVMLValueIgnoringCase(archive, @"Name"), @"");
        item.archiveName = archiveName;
        item.name = FNVMLString(FNVMLValueIgnoringCase(state, @"Name"),
                                archiveName.length ? archiveName.stringByDeletingPathExtension : @"Archive");
        item.author = FNVMLString(FNVMLValueIgnoringCase(state, @"Author"), @"");
        item.version = FNVMLString(FNVMLValueIgnoringCase(state, @"Version"), @"");
        item.nexusDomain = FNVMLString(FNVMLValueIgnoringCase(state, @"GameName"), @"");
        item.nexusModId = FNVMLInteger(FNVMLValueIgnoringCase(state, @"ModID"));
        item.nexusFileId = FNVMLInteger(FNVMLValueIgnoringCase(state, @"FileID"));
        item.directURL = FNVMLString(FNVMLValueIgnoringCase(state, @"Url"), @"");
        [items addObject:item];
    }

    report.items = items;
    [self finalizeReport:report downloadsDir:downloadsDir];
    report.patchWarningCount = patchDirectives;

    // Archives rewritten by a binary patch directive cannot be reproduced byte-for-byte on macOS.
    if (patchedArchives.count) {
        for (FNVExternalModItem *item in report.items) {
            if (![patchedArchives containsObject:item.archiveName] &&
                ![patchedArchives containsObject:item.name]) {
                continue;
            }
            if (item.compatibility != FNVModCompatCompatible) continue;
            item.compatibility = FNVModCompatWarningPatchOrTool;
            item.compatReason = @"A Wabbajack PatchedFromArchive directive rewrites this archive "
                                @"byte-for-byte; the patch cannot be applied on macOS, so install "
                                @"the original download instead.";
            if (report.compatibleCount > 0) report.compatibleCount--;
            report.incompatibleCount++;
        }
    }
    return report;
}

// Fills per-item verdicts, local-archive matches and the report totals.
+ (void)finalizeReport:(FNVExternalModlistReport *)report downloadsDir:(NSURL *)downloadsDir {
    NSInteger compatible = 0;
    NSInteger incompatible = 0;
    NSInteger local = 0;
    NSInteger patch = 0;

    for (FNVExternalModItem *item in report.items) {
        NSString *reason = nil;
        item.compatibility = [self analyzeCompatibilityForModName:item.name
                                                      archiveName:item.archiveName
                                                           reason:&reason];
        item.compatReason = reason ?: @"";

        if (item.archiveName.length && downloadsDir.path.length) {
            FNVModlistEntry *probe = [[FNVModlistEntry alloc] init];
            probe.archive = item.archiveName;
            probe.name = item.name;
            NSString *cached = [self locateLocalArchiveForEntry:probe downloadsDir:downloadsDir];
            if (cached.length) {
                item.localArchivePath = cached;
                local++;
            }
        }

        switch (item.compatibility) {
            case FNVModCompatCompatible:
                compatible++;
                break;
            case FNVModCompatWarningPatchOrTool:
                patch++;
                incompatible++;
                break;
            case FNVModCompatWarningX86Dll:
            default:
                incompatible++;
                break;
        }
    }

    report.totalCount = (NSInteger)report.items.count;
    report.compatibleCount = compatible;
    report.incompatibleCount = incompatible;
    report.localAvailableCount = local;
    if (report.patchWarningCount < patch) report.patchWarningCount = patch;
}

+ (FNVExternalModlistReport *)inspectExternalModlistAtURL:(NSURL *)url
                                                  gameDir:(NSString *)gameDir
                                             downloadsDir:(NSURL *)downloadsDir
                                                 outError:(NSError **)outError {
    if (outError) *outError = nil;
    NSString *path = url.path;
    if (path.length == 0 || !FNVMLFileExists(path)) {
        if (outError) *outError = FNVModlistError(12, @"The selected modlist file does not exist.");
        return nil;
    }

    NSString *ext = path.pathExtension.lowercaseString;
    NSMutableArray<NSString *> *scratchDirs = [NSMutableArray array];

    // 1. A Wabbajack package is always a container: unpack and read the inner "modlist" JSON.
    if ([ext isEqualToString:@"wabbajack"]) {
        NSString *failure = nil;
        NSString *scratch = FNVMLUnpackArchive(path, &failure);
        if (!scratch) {
            if (outError) *outError = FNVModlistError(13, [NSString stringWithFormat:
                @"Could not unpack %@: %@", path.lastPathComponent, failure ?: @"unknown error"]);
            return nil;
        }
        [scratchDirs addObject:scratch];
        NSString *inner = FNVMLFindFileNamed(scratch, @[@"modlist", @"modlist.json"]);
        if (!inner) {
            [self removeScratchDirectories:scratchDirs];
            if (outError) *outError = FNVModlistError(14,
                @"The .wabbajack package does not contain a “modlist” file.");
            return nil;
        }
        NSError *jsonError = nil;
        NSDictionary *json = FNVMLDictionary(FNVMLJSONObjectAtPath(inner, &jsonError));
        if (!json) {
            [self removeScratchDirectories:scratchDirs];
            if (outError) *outError = jsonError;
            return nil;
        }
        FNVExternalModlistReport *report = [self inspectWabbajackJSON:json gameDir:gameDir
                                                         downloadsDir:downloadsDir];
        [self removeScratchDirectories:scratchDirs];
        return report;
    }

    // 2. Plain JSON: distinguish a Nexus Collection from a raw Wabbajack modlist by its keys.
    NSData *data = [NSData dataWithContentsOfFile:path];
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    NSDictionary *dictionary = FNVMLDictionary(json);
    if (dictionary) {
        if (FNVMLArray(FNVMLValueIgnoringCase(dictionary, @"Archives")) ||
            FNVMLArray(FNVMLValueIgnoringCase(dictionary, @"Directives"))) {
            return [self inspectWabbajackJSON:dictionary gameDir:gameDir downloadsDir:downloadsDir];
        }
        if (FNVMLArray(FNVMLValueIgnoringCase(dictionary, @"mods"))) {
            return [self inspectCollectionJSON:dictionary gameDir:gameDir downloadsDir:downloadsDir];
        }
        if (outError) *outError = FNVModlistError(15,
            @"Unrecognized modlist JSON: expected Nexus Collection (info + mods) or Wabbajack "
            @"(Archives/Directives) keys.");
        return nil;
    }

    // 3. Any other container (.7z/.zip/...): unpack and look for collection.json or the modlist.
    NSString *failure = nil;
    NSString *scratch = FNVMLUnpackArchive(path, &failure);
    if (!scratch) {
        if (outError) *outError = FNVModlistError(16, [NSString stringWithFormat:
            @"Could not unpack %@: %@", path.lastPathComponent, failure ?: @"unknown error"]);
        return nil;
    }
    [scratchDirs addObject:scratch];

    NSDictionary *collectionJSON = nil;
    NSString *collectionPath = FNVMLFindFileNamed(scratch, @[@"collection.json"]);
    if (collectionPath) {
        NSError *jsonError = nil;
        collectionJSON = FNVMLDictionary(FNVMLJSONObjectAtPath(collectionPath, &jsonError));
        if (!collectionJSON) {
            [self removeScratchDirectories:scratchDirs];
            if (outError) *outError = jsonError;
            return nil;
        }
    }

    if (collectionJSON) {
        FNVExternalModlistReport *report = [self inspectCollectionJSON:collectionJSON
                                                               gameDir:gameDir
                                                          downloadsDir:downloadsDir];
        [self removeScratchDirectories:scratchDirs];
        return report;
    }

    NSString *modlistPath = FNVMLFindFileNamed(scratch, @[@"modlist", @"modlist.json"]);
    if (modlistPath) {
        NSError *jsonError = nil;
        NSDictionary *modlistJSON = FNVMLDictionary(FNVMLJSONObjectAtPath(modlistPath, &jsonError));
        if (!modlistJSON) {
            [self removeScratchDirectories:scratchDirs];
            if (outError) *outError = jsonError;
            return nil;
        }
        FNVExternalModlistReport *report = [self inspectWabbajackJSON:modlistJSON
                                                              gameDir:gameDir
                                                         downloadsDir:downloadsDir];
        [self removeScratchDirectories:scratchDirs];
        return report;
    }

    [self removeScratchDirectories:scratchDirs];
    if (outError) *outError = FNVModlistError(17, [NSString stringWithFormat:
        @"%@ contains neither collection.json nor a Wabbajack modlist.", path.lastPathComponent]);
    return nil;
}

+ (void)removeScratchDirectories:(NSArray<NSString *> *)paths {
    for (NSString *path in paths) {
        if (path.length) [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
    }
}

#pragma mark Report formatting

+ (NSString *)formatExternalReport:(FNVExternalModlistReport *)report {
    if (!report) return @"No modlist inspected.";

    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"%@ · %@\n", report.sourceFormat ?: @"Modlist", report.title ?: @"(untitled)"];
    NSMutableArray<NSString *> *meta = [NSMutableArray array];
    if (report.author.length) [meta addObject:[NSString stringWithFormat:@"by %@", report.author]];
    if (report.version.length) [meta addObject:[NSString stringWithFormat:@"v%@", report.version]];
    if (report.game.length) [meta addObject:[NSString stringWithFormat:@"game %@", report.game]];
    if (meta.count) [text appendFormat:@"%@\n", [meta componentsJoinedByString:@" · "]];
    if (report.summary.length) {
        NSString *summary = report.summary;
        if (summary.length > 600) summary = [[summary substringToIndex:600] stringByAppendingString:@"…"];
        [text appendFormat:@"\n%@\n", summary];
    }

    [text appendFormat:@"\n%ld mods · %ld compatible · %ld need attention · %ld cached locally\n",
        (long)report.totalCount, (long)report.compatibleCount, (long)report.incompatibleCount,
        (long)report.localAvailableCount];
    if (report.patchWarningCount > 0) {
        [text appendFormat:@"%ld binary patch directive(s) — those archives cannot be reproduced "
                           @"byte-for-byte on macOS\n", (long)report.patchWarningCount];
    }

    NSUInteger cached = 0;
    for (FNVExternalModItem *item in report.items ?: @[]) {
        if (item.localArchivePath.length) cached++;
    }
    if (cached > 0) {
        [text appendFormat:@"\nReady to install from Downloads/ (%lu):\n", (unsigned long)cached];
        for (FNVExternalModItem *item in report.items) {
            if (!item.localArchivePath.length) continue;
            [text appendFormat:@"  %@  ←  %@\n", item.name ?: @"",
                               item.localArchivePath.lastPathComponent];
        }
    }

    [text appendString:@"\n"];
    for (FNVExternalModItem *item in report.items ?: @[]) {
        NSString *badge = @"  OK   ";
        if (item.compatibility == FNVModCompatWarningX86Dll) badge = @" X86   ";
        else if (item.compatibility == FNVModCompatWarningPatchOrTool) badge = @" PATCH ";
        NSString *detail = item.archiveName.length ? item.archiveName : (item.version ?: @"");
        [text appendFormat:@"[%@] %@", badge, item.name ?: @"(unnamed)"];
        if (detail.length) [text appendFormat:@"  (%@)", detail];
        if (item.localArchivePath.length) [text appendString:@"  [cached]"];
        [text appendString:@"\n"];
        if (item.compatibility != FNVModCompatCompatible && item.compatReason.length) {
            [text appendFormat:@"          %@\n", item.compatReason];
        }
    }

    if (report.totalCount == 0) [text appendString:@"(the list contains no downloadable mods)\n"];
    return text;
}

@end
