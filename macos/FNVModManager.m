#import "FNVModManager.h"
#import "FNVOptions.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include "shims.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------------------------------------
// Stage 2 of the native mod manager: archive install, modlist persistence, conflict reporting,
// plugin (load order) management and the runtime VFS configuration handed to the game host.
// Stage 1 (host side) is shims_files.c: an ascending-priority read overlay over Data/ plus a
// copy-on-write redirect for writes into the manager's overwrite directory.
// ---------------------------------------------------------------------------------------------

static NSString *const kFNVModRowDragType = @"com.macbeth.modmanager.modrow";
static NSString *const kFNVPluginRowDragType = @"com.macbeth.modmanager.pluginrow";

#pragma mark - Paths & constants

static NSArray<NSString *> *FNVKnownDataDirNames(void) {
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @[@"textures", @"meshes", @"sound", @"music", @"menus", @"scripts", @"shaders",
                  @"video", @"strings", @"interface", @"lodsettings", @"distantlod", @"facegen",
                  @"config", @"nvse", @"fose", @"obse", @"skse", @"trees", @"grass", @"lsdata",
                  @"seq", @"dialogueviews"];
    });
    return names;
}

static NSArray<NSString *> *FNVKnownDataExtensions(void) {
    static NSArray<NSString *> *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ exts = @[@"esm", @"esp", @"bsa", @"bsl"]; });
    return exts;
}

static NSArray<NSString *> *FNVArchiveExtensions(void) {
    return @[@"zip", @"7z", @"rar", @"tar", @"gz", @"tgz", @"xz", @"bz2"];
}

static BOOL FNVIsSkyrim(NSString *gameDir) {
    return gameDir.length > 0 && [gameDir caseInsensitiveCompare:@"Skyrim"] == NSOrderedSame;
}

static BOOL FNVIsOblivion(NSString *gameDir) {
    return gameDir.length > 0 && [gameDir caseInsensitiveCompare:@"Oblivion"] == NSOrderedSame;
}

static BOOL FNVIsFallout3(NSString *gameDir) {
    return gameDir.length > 0 && [gameDir caseInsensitiveCompare:@"Fallout3"] == NSOrderedSame;
}

// Archive invalidation defaults on for the Gamebryo titles, off for Skyrim's more modern pipeline.
static BOOL FNVDefaultArchiveInvalidation(NSString *gameDir) {
    return !FNVIsSkyrim(gameDir);
}

static NSString *FNVMasterPluginForGameDir(NSString *gameDir) {
    if (FNVIsOblivion(gameDir)) return @"Oblivion.esm";
    if (FNVIsSkyrim(gameDir)) return @"Skyrim.esm";
    if (FNVIsFallout3(gameDir)) return @"Fallout3.esm";
    return @"FalloutNV.esm";
}

// plugins.txt locations. Oblivion is read from the first existing file and written to all three.
static NSArray<NSString *> *FNVPluginFilePaths(NSString *gameDir, NSURL *userDir) {
    NSString *base = userDir.path ?: @"";
    if (FNVIsOblivion(gameDir)) {
        return @[
            [base stringByAppendingPathComponent:@"LocalAppData/Oblivion/Plugins.txt"],
            [base stringByAppendingPathComponent:@"My Games/Oblivion/Plugins.txt"],
            [base stringByAppendingPathComponent:@"Oblivion/Plugins.txt"],
        ];
    }
    NSString *dir = [base stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"LocalAppData/%@", gameDir ?: @"FalloutNV"]];
    return @[[dir stringByAppendingPathComponent:@"plugins.txt"]];
}

static NSString *FNVExistingPluginFilePath(NSString *gameDir, NSURL *userDir) {
    NSArray<NSString *> *paths = FNVPluginFilePaths(gameDir, userDir);
    for (NSString *path in paths) {
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) return path;
    }
    return paths.firstObject;
}

static NSString *FNVMainIniPath(NSString *gameDir, NSURL *userDir) {
    NSString *leaf = FNVIsOblivion(gameDir) ? @"Oblivion.ini" : @"FALLOUT.INI";
    NSString *dir = [(userDir.path ?: @"") stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"My Games/%@", gameDir ?: @"FalloutNV"]];
    for (NSString *candidate in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
        if ([candidate caseInsensitiveCompare:leaf] == NSOrderedSame) {
            return [dir stringByAppendingPathComponent:candidate];
        }
    }
    return [dir stringByAppendingPathComponent:leaf];
}

static BOOL FNVIsDirectory(NSString *path) {
    BOOL isDir = NO;
    if (path.length == 0) return NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && isDir;
}

static BOOL FNVFileExists(NSString *path) {
    return path.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:path];
}

static BOOL FNVArrayContainsCaseInsensitive(NSArray<NSString *> *array, NSString *value) {
    for (NSString *item in array) {
        if ([item caseInsensitiveCompare:value] == NSOrderedSame) return YES;
    }
    return NO;
}

static NSString *FNVSanitizeIdentifier(NSString *raw) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
            c == '.' || c == '_' || c == '-') {
            [out appendFormat:@"%C", c];
        } else {
            [out appendString:@"_"];
        }
    }
    while ([out hasPrefix:@"."]) [out deleteCharactersInRange:NSMakeRange(0, 1)];
    return out.length ? out : @"mod";
}

#pragma mark - modlist.json

static NSDictionary *FNVLoadModlist(NSString *path) {
    NSData *data = path.length ? [NSData dataWithContentsOfFile:path] : nil;
    if (data.length == 0) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

static NSArray<NSDictionary *> *FNVJSONModArray(NSDictionary *json) {
    id mods = json[@"mods"];
    if (![mods isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (id item in (NSArray *)mods) {
        if ([item isKindOfClass:NSDictionary.class]) [out addObject:item];
    }
    return out;
}

static NSArray<NSString *> *FNVJSONStringArray(NSDictionary *json, NSString *key) {
    id list = json[key];
    if (![list isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id item in (NSArray *)list) {
        if ([item isKindOfClass:NSString.class] && [item length] > 0) [out addObject:item];
    }
    return out;
}

static BOOL FNVModlistArchiveInvalidation(NSDictionary *json, NSString *gameDir) {
    id value = json[@"archiveInvalidation"];
    if ([value isKindOfClass:NSNumber.class]) return [value boolValue];
    return FNVDefaultArchiveInvalidation(gameDir);
}

#pragma mark - plugins.txt

// Plain or "*"-prefixed plugin names, one per line, comments ignored. Order preserved.
static NSArray<NSString *> *FNVReadPluginNames(NSString *path) {
    NSString *text = path.length ? [NSString stringWithContentsOfFile:path
                                                            encoding:NSISOLatin1StringEncoding
                                                               error:NULL]
                                 : nil;
    if (text.length == 0) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        if ([line hasPrefix:@"*"]) line = [line substringFromIndex:1];
        line = line.lastPathComponent;
        if (line.length == 0) continue;
        if (FNVArrayContainsCaseInsensitive(out, line)) continue;
        [out addObject:line];
    }
    return out;
}

static void FNVWritePluginNames(NSString *gameDir, NSURL *userDir, NSArray<NSString *> *names) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *body = [[names componentsJoinedByString:@"\r\n"] stringByAppendingString:@"\r\n"];
    NSData *data = [body dataUsingEncoding:NSISOLatin1StringEncoding];
    for (NSString *path in FNVPluginFilePaths(gameDir, userDir)) {
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES
                       attributes:nil
                            error:NULL];
        if (![data writeToFile:path atomically:YES]) {
            // Fall back to UTF-8 for exotic host filesystems.
            [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        }
    }
}

#pragma mark - File enumeration helpers

static void FNVEnumerateFiles(NSString *root, void (^block)(NSString *relPath, NSString *fullPath)) {
    if (!FNVIsDirectory(root) || !block) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:root];
    for (NSString *rel in en) {
        if ([[rel lastPathComponent] isEqualToString:@".DS_Store"]) continue;
        if ([[rel pathComponents] containsObject:@"__MACOSX"]) {
            [en skipDescendants];
            continue;
        }
        BOOL isDir = NO;
        NSString *full = [root stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) block(rel, full);
    }
}

static BOOL FNVTreeContainsDLL(NSString *root) {
    __block BOOL found = NO;
    FNVEnumerateFiles(root, ^(NSString *relPath, NSString *fullPath) {
        (void)fullPath;
        if (found) return;
        if ([[relPath pathExtension] caseInsensitiveCompare:@"dll"] == NSOrderedSame) found = YES;
    });
    return found;
}

static NSMutableArray<NSString *> *FNVContentEntries(NSString *dir) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *leaf in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
        if ([leaf isEqualToString:@".DS_Store"] || [leaf isEqualToString:@"__MACOSX"]) continue;
        [out addObject:leaf];
    }
    return out;
}

static BOOL FNVDirHasKnownDataContent(NSString *dir) {
    for (NSString *leaf in FNVContentEntries(dir)) {
        NSString *full = [dir stringByAppendingPathComponent:leaf];
        if (FNVIsDirectory(full)) {
            if ([FNVKnownDataDirNames() containsObject:leaf.lowercaseString]) return YES;
        } else if ([FNVKnownDataExtensions() containsObject:leaf.pathExtension.lowercaseString]) {
            return YES;
        }
    }
    return NO;
}

// MO2-style smart root: unwrap Data/ and single wrapper folders (up to 3 levels) until known
// Data content sits at the root of what we install.
static NSString *FNVNormalizeDataRoot(NSString *root) {
    NSString *cur = root;
    for (int level = 0; level < 3; level++) {
        NSArray<NSString *> *entries = FNVContentEntries(cur);
        NSString *dataDir = nil;
        for (NSString *leaf in entries) {
            NSString *full = [cur stringByAppendingPathComponent:leaf];
            if ([leaf.lowercaseString isEqualToString:@"data"] && FNVIsDirectory(full)) {
                dataDir = full;
                break;
            }
        }
        if (dataDir) {
            cur = dataDir;
            continue;
        }
        if (!FNVDirHasKnownDataContent(cur) && entries.count == 1) {
            NSString *only = [cur stringByAppendingPathComponent:entries[0]];
            if (FNVIsDirectory(only)) {
                cur = only;
                continue;
            }
        }
        break;
    }
    return cur;
}

#pragma mark - FOMOD detection

static NSString *FNVFindCaseInsensitiveChild(NSString *dir, NSString *name) {
    for (NSString *leaf in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]) {
        if ([leaf caseInsensitiveCompare:name] == NSOrderedSame) {
            return [dir stringByAppendingPathComponent:leaf];
        }
    }
    return nil;
}

static NSString *FNVFomodConfigInDirectory(NSString *dir) {
    NSString *fomod = FNVFindCaseInsensitiveChild(dir, @"fomod");
    if (!FNVIsDirectory(fomod)) return nil;
    NSString *config = FNVFindCaseInsensitiveChild(fomod, @"ModuleConfig.xml");
    return FNVFileExists(config) ? config : nil;
}

// fomod/ModuleConfig.xml at the top level, or inside a single wrapper directory.
static NSString *FNVDetectFomod(NSString *root) {
    NSString *config = FNVFomodConfigInDirectory(root);
    if (config) return config;
    NSArray<NSString *> *entries = FNVContentEntries(root);
    if (entries.count == 1 && FNVIsDirectory([root stringByAppendingPathComponent:entries[0]])) {
        return FNVFomodConfigInDirectory([root stringByAppendingPathComponent:entries[0]]);
    }
    return nil;
}

#pragma mark - Archive extraction

static BOOL FNVRunTask(NSString *launchPath, NSArray<NSString *> *args, NSString **output) {
    if (!FNVFileExists(launchPath)) {
        if (output) *output = [NSString stringWithFormat:@"%@ not found", launchPath];
        return NO;
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:launchPath];
    task.arguments = args;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        if (output) *output = error.localizedDescription ?: @"launch failed";
        return NO;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (output) {
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        *output = text.length ? text : @"";
    }
    return task.terminationStatus == 0;
}

static NSArray<NSString *> *FNVExtractorSearchDirs(void) {
    return @[@"/opt/homebrew/bin", @"/opt/local/bin", @"/usr/local/bin", @"/usr/bin"];
}

static NSString *FNVFindTool(NSString *name) {
    for (NSString *dir in FNVExtractorSearchDirs()) {
        NSString *candidate = [dir stringByAppendingPathComponent:name];
        if (FNVFileExists(candidate)) return candidate;
    }
    return nil;
}

static BOOL FNVDirectoryIsEmpty(NSString *dir) {
    return [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL].count == 0;
}

static BOOL FNVExtractArchive(NSString *archive, NSString *destination, NSString **failure) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *errors = [NSMutableArray array];

    // 1. libarchive: handles zip, tar, tar.gz, tar.xz, tar.bz2 and most plain archives.
    NSString *bsdtar = @"/usr/bin/bsdtar";
    NSString *output = nil;
    if (FNVRunTask(bsdtar, @[@"-xf", archive, @"-C", destination], &output) &&
        !FNVDirectoryIsEmpty(destination)) {
        return YES;
    }
    if (output.length) [errors addObject:[NSString stringWithFormat:@"bsdtar: %@", output]];

    // 2. 7-Zip / unar for RAR5 and solid archives.
    for (NSString *name in @[@"7zz", @"7z"]) {
        NSString *tool = FNVFindTool(name);
        if (!tool) continue;
        [fm removeItemAtPath:destination error:NULL];
        [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *outArg = [@"-o" stringByAppendingString:destination];
        if (FNVRunTask(tool, @[@"x", @"-y", outArg, archive], &output) &&
            !FNVDirectoryIsEmpty(destination)) {
            return YES;
        }
        if (output.length) [errors addObject:[NSString stringWithFormat:@"%@: %@", name, output]];
    }
    NSString *unar = FNVFindTool(@"unar");
    if (unar) {
        [fm removeItemAtPath:destination error:NULL];
        [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];
        if (FNVRunTask(unar, @[@"-q", @"-o", destination, archive], &output) &&
            !FNVDirectoryIsEmpty(destination)) {
            return YES;
        }
        if (output.length) [errors addObject:[NSString stringWithFormat:@"unar: %@", output]];
    }
    if (failure) {
        NSString *detail = errors.count ? [errors componentsJoinedByString:@"\n\n"] : @"no extractor produced any files";
        *failure = detail;
    }
    return NO;
}

#pragma mark - TES4 plugin header parsing

typedef struct {
    int valid;
    int isMaster;
    char author[256];
    char description[1024];
    char **masters;
    int masterCount;
    int masterCapacity;
} FNVTes4Meta;

static uint32_t FNVReadU32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t FNVReadU16(const unsigned char *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static void FNVFreeTes4Meta(FNVTes4Meta *meta) {
    if (!meta) return;
    for (int i = 0; i < meta->masterCount; i++) free(meta->masters[i]);
    free(meta->masters);
    memset(meta, 0, sizeof *meta);
}

static void FNVAppendMaster(FNVTes4Meta *meta, const char *src, size_t len) {
    if (meta->masterCount == meta->masterCapacity) {
        int next = meta->masterCapacity ? meta->masterCapacity * 2 : 8;
        char **grown = realloc(meta->masters, (size_t)next * sizeof *grown);
        if (!grown) return;
        meta->masters = grown;
        meta->masterCapacity = next;
    }
    size_t copy = strnlen(src, len);
    char *name = malloc(copy + 1);
    if (!name) return;
    memcpy(name, src, copy);
    name[copy] = 0;
    meta->masters[meta->masterCount++] = name;
}

// Parses the first TES4 record of an .esm/.esp: master flag, MAST list, CNAM author, SNAM
// description. `oblivionHeader` selects the 20-byte record header fallback when the HEDR probe
// is inconclusive (24 bytes for Fallout 3 / New Vegas / Skyrim).
static int FNVParseTes4(const char *path, int oblivionHeader, FNVTes4Meta *meta) {
    if (!path || !meta) return 0;
    memset(meta, 0, sizeof *meta);
    FILE *file = fopen(path, "rb");
    if (!file) return 0;
    unsigned char header[32] = {0};
    size_t got = fread(header, 1, sizeof header, file);
    if (got < 24 || memcmp(header, "TES4", 4) != 0) {
        fclose(file);
        return 0;
    }
    uint32_t dataSize = FNVReadU32(header + 4);
    uint32_t flags = FNVReadU32(header + 8);
    meta->isMaster = (flags & 0x01u) ? 1 : 0;

    int headerSize = oblivionHeader ? 20 : 24;
    if (got >= 28 && memcmp(header + 20, "HEDR", 4) == 0) headerSize = 20;
    else if (got >= 32 && memcmp(header + 24, "HEDR", 4) == 0) headerSize = 24;

    const size_t cap = 8u * 1024u * 1024u;
    size_t want = dataSize < cap ? dataSize : cap;
    unsigned char *buf = malloc(want ? want : 1);
    if (!buf) {
        fclose(file);
        return 0;
    }
    if (fseek(file, headerSize, SEEK_SET) != 0 ||
        fread(buf, 1, want, file) != want) {
        // Truncated or unreadable subrecord stream: keep what the header told us.
        free(buf);
        fclose(file);
        meta->valid = 1;
        return 1;
    }
    fclose(file);

    long long pos = 0;
    const long long end = (long long)want;
    uint32_t pendingLen = 0;
    while (pos + 6 <= end) {
        const unsigned char *sub = buf + pos;
        char type[5] = {(char)sub[0], (char)sub[1], (char)sub[2], (char)sub[3], 0};
        uint32_t subLen = FNVReadU16(sub + 4);
        pos += 6;
        if (memcmp(type, "XXXX", 4) == 0) {
            if (pos + 4 <= end) {
                pendingLen = FNVReadU32(buf + pos);
                pos += 4;
            }
            continue;
        }
        if (pendingLen) {
            subLen = pendingLen;
            pendingLen = 0;
        }
        if (pos + (long long)subLen > end) subLen = (uint32_t)(end - pos);
        const unsigned char *data = buf + pos;
        if (memcmp(type, "MAST", 4) == 0 && subLen > 0) {
            FNVAppendMaster(meta, (const char *)data, subLen);
        } else if (memcmp(type, "CNAM", 4) == 0 && subLen > 0) {
            size_t copy = strnlen((const char *)data, subLen);
            if (copy >= sizeof meta->author) copy = sizeof meta->author - 1;
            memcpy(meta->author, data, copy);
            meta->author[copy] = 0;
        } else if (memcmp(type, "SNAM", 4) == 0 && subLen > 0) {
            size_t copy = strnlen((const char *)data, subLen);
            if (copy >= sizeof meta->description) copy = sizeof meta->description - 1;
            memcpy(meta->description, data, copy);
            meta->description[copy] = 0;
        }
        pos += subLen;
        if (pendingLen == 0 && subLen == 0) {
            // Zero-length subrecord: keep walking, the loop guard handles the end of the block.
            continue;
        }
    }
    free(buf);
    meta->valid = 1;
    return 1;
}

#pragma mark - Model objects

@interface FNVTes4Info : NSObject
@property (nonatomic) BOOL isMaster;
@property (nonatomic, copy) NSArray<NSString *> *masters;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *summary;
@end

@implementation FNVTes4Info
@end

static FNVTes4Info *FNVReadPluginInfo(NSString *path, BOOL oblivionHeader) {
    FNVTes4Info *info = [[FNVTes4Info alloc] init];
    FNVTes4Meta meta;
    if (!FNVParseTes4(path.fileSystemRepresentation, oblivionHeader ? 1 : 0, &meta)) {
        info.masters = @[];
        return info;
    }
    info.isMaster = meta.isMaster != 0;
    NSMutableArray<NSString *> *masters = [NSMutableArray array];
    for (int i = 0; i < meta.masterCount; i++) {
        NSString *name = @(meta.masters[i]).lastPathComponent;
        if (name.length) [masters addObject:name];
    }
    info.masters = masters;
    info.author = meta.author[0] ? @(meta.author) : @"";
    info.summary = meta.description[0] ? @(meta.description) : @"";
    FNVFreeTes4Meta(&meta);
    return info;
}

@interface FNVModEntry : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *archive;
@property (nonatomic, copy) NSString *installedAt;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL hasX86Dll;
// Transient conflict counters (recomputed on every refresh).
@property (nonatomic) NSInteger overwriteCount;
@property (nonatomic) NSInteger overwrittenCount;
@end

@implementation FNVModEntry
@end

@interface FNVPluginRow : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *origin;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL pinned;      // base master: always enabled, cannot move/uncheck
@property (nonatomic) BOOL manual;
@property (nonatomic) BOOL missing;     // listed in plugins.txt but not provided by any source
@property (nonatomic, copy) NSString *note;      // validation tooltip
@property (nonatomic, copy) NSString *path;      // absolute resolve path (empty: not found)
@end

@implementation FNVPluginRow
@end

#pragma mark - Manager window controller

@interface FNVModManagerWindow : NSObject <NSWindowDelegate, NSDraggingDestination, NSTableViewDataSource, NSTableViewDelegate>
@end

@interface FNVModManagerWindow ()
@property (nonatomic, copy) NSString *gameDir;
@property (nonatomic, strong) NSURL *gameRoot;
@property (nonatomic, strong) NSURL *userDir;
@property (nonatomic, copy) NSString *storageRoot;
@property (nonatomic, copy) NSString *modsDir;
@property (nonatomic, copy) NSString *overwriteDir;
@property (nonatomic, copy) NSString *modlistPath;
@property (nonatomic, strong) NSMutableArray<FNVModEntry *> *mods;
@property (nonatomic, strong) NSMutableArray<NSString *> *manualPlugins;
@property (nonatomic, strong) NSMutableArray<FNVPluginRow *> *plugins;
@property (nonatomic) BOOL archiveInvalidation;
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSTableView *modsTable;
@property (nonatomic, strong) NSTableView *pluginsTable;
@property (nonatomic, strong) NSTextField *summaryLabel;
@property (nonatomic, strong) NSButton *archiveInvalidationCheck;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *conflictOwners;
@property (nonatomic, strong) NSMutableDictionary<NSString *, FNVModEntry *> *modsById;
@property (nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *modFileLists;
@property (nonatomic, strong) NSMutableDictionary<NSString *, FNVTes4Info *> *pluginInfoCache;
@property (nonatomic) NSInteger renameRow;
@end

@implementation FNVModManagerWindow

#pragma mark Lifecycle

- (instancetype)initWithGameDir:(NSString *)gameDir gameRoot:(NSURL *)gameRoot userDir:(NSURL *)userDir {
    self = [super init];
    if (!self) return nil;
    _gameDir = [gameDir copy] ?: @"FalloutNV";
    _gameRoot = gameRoot ?: [FNVModManager defaultGameRootForGameDir:_gameDir];
    _userDir = userDir ?: [FNVModManager defaultUserDirForGameDir:_gameDir];
    NSURL *storage = [FNVModManager modsStorageRootForGameDir:_gameDir];
    _storageRoot = storage.path;
    _modsDir = [_storageRoot stringByAppendingPathComponent:@"mods"];
    _overwriteDir = [_storageRoot stringByAppendingPathComponent:@"overwrite"];
    _modlistPath = [_storageRoot stringByAppendingPathComponent:@"modlist.json"];
    _mods = [NSMutableArray array];
    _manualPlugins = [NSMutableArray array];
    _plugins = [NSMutableArray array];
    _conflictOwners = [NSMutableDictionary dictionary];
    _modsById = [NSMutableDictionary dictionary];
    _modFileLists = [NSMutableArray array];
    _pluginInfoCache = [NSMutableDictionary dictionary];
    _renameRow = -1;
    _archiveInvalidation = FNVDefaultArchiveInvalidation(_gameDir);
    [self loadState];
    return self;
}

- (NSWindow *)makeWindow {
    NSRect frame = NSMakeRect(0, 0, 900, 560);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                              NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    window.title = [NSString stringWithFormat:@"%@ — Mods", self.gameDir];
    window.minSize = NSMakeSize(760, 460);
    window.releasedWhenClosed = NO;
    window.delegate = self;
    self.window = window;
    // Accept archives dropped anywhere on the manager window, not just on the mods table.
    [window registerForDraggedTypes:@[NSPasteboardTypeFileURL]];

    NSView *content = window.contentView;
    content.autoresizesSubviews = YES;

    // --- top bar ------------------------------------------------------------------------------
    NSView *topBar = [[NSView alloc] initWithFrame:NSMakeRect(0, frame.size.height - 44, frame.size.width, 44)];
    topBar.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:topBar];

    NSButton *installButton = [NSButton buttonWithTitle:@"+ Install Archive..." target:self action:@selector(installArchiveClicked:)];
    installButton.frame = NSMakeRect(16, 7, 160, 30);
    installButton.toolTip = @"Install a mod archive (.zip, .7z, .rar, .tar, .tar.gz, .tar.xz, .tar.bz2)";
    [topBar addSubview:installButton];

    NSButton *removeButton = [NSButton buttonWithTitle:@"Remove" target:self action:@selector(removeModClicked:)];
    removeButton.frame = NSMakeRect(184, 7, 90, 30);
    [topBar addSubview:removeButton];

    NSButton *refreshButton = [NSButton buttonWithTitle:@"Refresh" target:self action:@selector(refreshClicked:)];
    refreshButton.frame = NSMakeRect(282, 7, 90, 30);
    [topBar addSubview:refreshButton];

    NSTextField *summary = [NSTextField labelWithString:@""];
    summary.frame = NSMakeRect(392, 13, frame.size.width - 392 - 16, 18);
    summary.alignment = NSTextAlignmentRight;
    summary.textColor = NSColor.secondaryLabelColor;
    summary.font = [NSFont systemFontOfSize:12];
    summary.autoresizingMask = NSViewWidthSizable | NSViewMinXMargin;
    [topBar addSubview:summary];
    self.summaryLabel = summary;

    NSBox *topSeparator = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 1)];
    topSeparator.boxType = NSBoxSeparator;
    topSeparator.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [topBar addSubview:topSeparator];

    // --- bottom bar ---------------------------------------------------------------------------
    NSView *bottomBar = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 44)];
    bottomBar.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [content addSubview:bottomBar];

    NSBox *bottomSeparator = [[NSBox alloc] initWithFrame:NSMakeRect(0, 43, frame.size.width, 1)];
    bottomSeparator.boxType = NSBoxSeparator;
    bottomSeparator.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [bottomBar addSubview:bottomSeparator];

    NSButton *archiveCheck = [NSButton checkboxWithTitle:@"Auto Archive Invalidation" target:self action:@selector(archiveInvalidationToggled:)];
    archiveCheck.frame = NSMakeRect(16, 12, 220, 20);
    archiveCheck.state = self.archiveInvalidation ? NSControlStateValueOn : NSControlStateValueOff;
    archiveCheck.toolTip = @"Loose mod files override vanilla BSAs and older archive entries (bInvalidateOlderFiles).";
    [bottomBar addSubview:archiveCheck];
    self.archiveInvalidationCheck = archiveCheck;

    NSButton *exploreButton = [NSButton buttonWithTitle:@"Explore Game Data" target:self action:@selector(exploreGameDataClicked:)];
    exploreButton.frame = NSMakeRect(250, 8, 160, 30);
    exploreButton.autoresizingMask = NSViewMinXMargin;
    [bottomBar addSubview:exploreButton];

    NSButton *openModsButton = [NSButton buttonWithTitle:@"Open Mods Folder" target:self action:@selector(openModsFolderClicked:)];
    openModsButton.frame = NSMakeRect(418, 8, 160, 30);
    openModsButton.autoresizingMask = NSViewMinXMargin;
    [bottomBar addSubview:openModsButton];

    NSButton *doneButton = [NSButton buttonWithTitle:@"Done" target:self action:@selector(doneClicked:)];
    doneButton.frame = NSMakeRect(frame.size.width - 16 - 100, 8, 100, 30);
    doneButton.keyEquivalent = @"\r";
    doneButton.autoresizingMask = NSViewMinXMargin;
    [bottomBar addSubview:doneButton];

    // --- split view ---------------------------------------------------------------------------
    CGFloat splitHeight = frame.size.height - 44 - 44;
    NSSplitView *split = [[NSSplitView alloc] initWithFrame:NSMakeRect(0, 44, frame.size.width, splitHeight)];
    split.vertical = YES;
    split.dividerStyle = NSSplitViewDividerStyleThin;
    split.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [content addSubview:split];

    NSView *leftPane = [self makeModsPane:NSMakeRect(0, 0, 470, splitHeight)];
    NSView *rightPane = [self makePluginsPane:NSMakeRect(0, 0, frame.size.width - 470 - 1, splitHeight)];
    [split addSubview:leftPane];
    [split addSubview:rightPane];
    [split setHoldingPriority:260 forSubviewAtIndex:0];
    [split adjustSubviews];

    [self reloadMods];
    [self reloadPlugins];
    [window center];
    return window;
}

- (NSView *)makeModsPane:(NSRect)frame {
    NSView *pane = [[NSView alloc] initWithFrame:frame];
    pane.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSTextField *title = [NSTextField labelWithString:@"Mods — Priority Order (bottom / higher # wins)"];
    title.frame = NSMakeRect(12, frame.size.height - 26, frame.size.width - 24, 18);
    title.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    title.textColor = NSColor.secondaryLabelColor;
    title.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [pane addSubview:title];

    NSTableView *table = [self makeTableWithColumns:@[
        @[@"check", @"✓", @34.0],
        @[@"index", @"#", @34.0],
        @[@"name", @"Mod Name", @250.0],
        @[@"status", @"Status", @100.0],
    ]];
    table.tag = 1;
    table.allowsMultipleSelection = NO;
    [table registerForDraggedTypes:@[kFNVModRowDragType, NSPasteboardTypeFileURL]];
    [table setDraggingSourceOperationMask:NSDragOperationMove forLocal:YES];
    [table setDraggingSourceOperationMask:NSDragOperationCopy forLocal:NO];
    self.modsTable = table;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 40, frame.size.width - 24, frame.size.height - 26 - 40 - 6)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = table;
    table.autoresizingMask = NSViewWidthSizable;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [pane addSubview:scroll];

    NSButton *up = [NSButton buttonWithTitle:@"Move Up" target:self action:@selector(moveModUpClicked:)];
    up.frame = NSMakeRect(12, 6, 100, 28);
    up.autoresizingMask = NSViewMaxYMargin;
    [pane addSubview:up];

    NSButton *down = [NSButton buttonWithTitle:@"Move Down" target:self action:@selector(moveModDownClicked:)];
    down.frame = NSMakeRect(118, 6, 110, 28);
    down.autoresizingMask = NSViewMaxYMargin;
    [pane addSubview:down];

    NSTextField *hint = [NSTextField labelWithString:@"Drag to reorder · drop an archive to install"];
    hint.frame = NSMakeRect(238, 12, frame.size.width - 250, 16);
    hint.font = [NSFont systemFontOfSize:10];
    hint.textColor = NSColor.tertiaryLabelColor;
    hint.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [pane addSubview:hint];

    [table setMenu:[self makeModsMenu]];
    return pane;
}

- (NSView *)makePluginsPane:(NSRect)frame {
    NSView *pane = [[NSView alloc] initWithFrame:frame];
    pane.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSTextField *title = [NSTextField labelWithString:@"Plugins — Load Order (plugins.txt)"];
    title.frame = NSMakeRect(12, frame.size.height - 26, frame.size.width - 24, 18);
    title.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    title.textColor = NSColor.secondaryLabelColor;
    title.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [pane addSubview:title];

    NSTableView *table = [self makeTableWithColumns:@[
        @[@"check", @"✓", @30.0],
        @[@"index", @"Index", @46.0],
        @[@"name", @"Plugin", @190.0],
        @[@"origin", @"Origin", @120.0],
    ]];
    table.tag = 2;
    table.allowsMultipleSelection = NO;
    [table registerForDraggedTypes:@[kFNVPluginRowDragType]];
    [table setDraggingSourceOperationMask:NSDragOperationMove forLocal:YES];
    self.pluginsTable = table;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 40, frame.size.width - 24, frame.size.height - 26 - 40 - 6)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = table;
    table.autoresizingMask = NSViewWidthSizable;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [pane addSubview:scroll];

    NSButton *up = [NSButton buttonWithTitle:@"Move Up" target:self action:@selector(movePluginUpClicked:)];
    up.frame = NSMakeRect(12, 6, 100, 28);
    up.autoresizingMask = NSViewMaxYMargin;
    [pane addSubview:up];

    NSButton *down = [NSButton buttonWithTitle:@"Move Down" target:self action:@selector(movePluginDownClicked:)];
    down.frame = NSMakeRect(118, 6, 110, 28);
    down.autoresizingMask = NSViewMaxYMargin;
    [pane addSubview:down];

    NSButton *addManual = [NSButton buttonWithTitle:@"+ Add Manual..." target:self action:@selector(addManualPluginClicked:)];
    addManual.frame = NSMakeRect(234, 6, 150, 28);
    addManual.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    addManual.toolTip = @"Add a plugin filename (for example CustomMod.esp) that is not part of a managed archive.";
    [pane addSubview:addManual];

    [table setMenu:[self makePluginsMenu]];
    return pane;
}

- (NSTableView *)makeTableWithColumns:(NSArray<NSArray *> *)columns {
    NSTableView *table = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    table.usesAlternatingRowBackgroundColors = YES;
    table.rowHeight = 22;
    table.allowsColumnReordering = NO;
    table.allowsColumnResizing = YES;
    table.dataSource = self;
    table.delegate = self;
    table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    table.autoresizingMask = NSViewWidthSizable;
    for (NSArray *spec in columns) {
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:spec[0]];
        column.title = spec[1];
        column.width = [spec[2] doubleValue];
        column.minWidth = 26;
        [table addTableColumn:column];
    }
    if (columns.count > 0) table.headerView = [[NSTableHeaderView alloc] init];
    return table;
}

#pragma mark State

- (void)loadState {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:self.modsDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:self.overwriteDir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSDictionary *json = FNVLoadModlist(self.modlistPath) ?: @{};
    self.archiveInvalidation = FNVModlistArchiveInvalidation(json, self.gameDir);

    [self.mods removeAllObjects];
    [self.modsById removeAllObjects];
    for (NSDictionary *item in FNVJSONModArray(json)) {
        NSString *identifier = item[@"id"];
        if (![identifier isKindOfClass:NSString.class] || identifier.length == 0) continue;
        FNVModEntry *entry = [[FNVModEntry alloc] init];
        entry.identifier = identifier;
        NSString *name = item[@"name"];
        entry.name = [name isKindOfClass:NSString.class] && name.length ? name : identifier;
        NSString *archive = item[@"archive"];
        entry.archive = [archive isKindOfClass:NSString.class] ? archive : @"";
        NSString *stamp = item[@"installedAt"];
        entry.installedAt = [stamp isKindOfClass:NSString.class] ? stamp : @"";
        entry.enabled = item[@"enabled"] ? [item[@"enabled"] boolValue] : YES;
        entry.hasX86Dll = item[@"hasX86Dll"] ? [item[@"hasX86Dll"] boolValue] : NO;
        [self.mods addObject:entry];
        self.modsById[identifier.lowercaseString] = entry;
    }

    [self.manualPlugins removeAllObjects];
    [self.manualPlugins addObjectsFromArray:FNVJSONStringArray(json, @"manualPlugins")];
}

- (void)saveState {
    NSMutableArray<NSDictionary *> *mods = [NSMutableArray array];
    for (FNVModEntry *entry in self.mods) {
        [mods addObject:@{
            @"id": entry.identifier ?: @"",
            @"name": entry.name ?: entry.identifier ?: @"",
            @"enabled": @(entry.enabled),
            @"archive": entry.archive ?: @"",
            @"installedAt": entry.installedAt ?: @"",
            @"hasX86Dll": @(entry.hasX86Dll),
        }];
    }
    NSDictionary *json = @{
        @"version": @1,
        @"archiveInvalidation": @(self.archiveInvalidation),
        @"mods": mods,
        @"manualPlugins": self.manualPlugins ?: @[],
    };
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&error];
    if (!data) {
        fprintf(stderr, "[modmgr] could not serialize modlist: %s\n",
                error.localizedDescription.UTF8String ?: "unknown error");
        return;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:self.storageRoot
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    if (![data writeToFile:self.modlistPath atomically:YES]) {
        fprintf(stderr, "[modmgr] could not write %s\n", self.modlistPath.UTF8String);
    }
}

- (void)savePluginOrder {
    NSMutableArray<NSString *> *enabled = [NSMutableArray array];
    for (FNVPluginRow *row in self.plugins) {
        if (row.enabled) [enabled addObject:row.name];
    }
    if (enabled.count == 0) [enabled addObject:FNVMasterPluginForGameDir(self.gameDir)];
    FNVWritePluginNames(self.gameDir, self.userDir, enabled);
}

- (NSArray<NSString *> *)enabledPluginNames {
    NSMutableArray<NSString *> *enabled = [NSMutableArray array];
    for (FNVPluginRow *row in self.plugins) {
        if (row.enabled) [enabled addObject:row.name];
    }
    return enabled;
}

#pragma mark Refresh

- (FNVModEntry *)modAtRow:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.mods.count) return nil;
    return self.mods[(NSUInteger)row];
}

- (FNVPluginRow *)pluginAtRow:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.plugins.count) return nil;
    return self.plugins[(NSUInteger)row];
}

- (void)reloadMods {
    [self recomputeConflicts];
    [self.modsTable reloadData];
    [self updateSummary];
}

- (void)updateSummary {
    NSUInteger active = 0;
    for (FNVModEntry *entry in self.mods) {
        if (entry.enabled) active++;
    }
    NSUInteger pluginCount = 0;
    for (FNVPluginRow *row in self.plugins) {
        if (row.enabled) pluginCount++;
    }
    self.summaryLabel.stringValue = [NSString stringWithFormat:@"%lu mods (%lu active) · %lu plugins",
                                     (unsigned long)self.mods.count, (unsigned long)active,
                                     (unsigned long)pluginCount];
}

- (NSString *)modPathForEntry:(FNVModEntry *)entry {
    return [self.modsDir stringByAppendingPathComponent:entry.identifier];
}

// Index relative lowercased file paths across enabled mods. Index 0 is the lowest priority and the
// last entry the highest, matching host_vfs_add_mod_dir().
- (void)recomputeConflicts {
    [self.conflictOwners removeAllObjects];
    [self.modFileLists removeAllObjects];
    for (FNVModEntry *entry in self.mods) {
        entry.overwriteCount = 0;
        entry.overwrittenCount = 0;
    }

    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *owners = [NSMutableDictionary dictionary];
    NSMutableArray<NSArray<NSString *> *> *lists = [NSMutableArray arrayWithCapacity:self.mods.count];
    for (NSUInteger index = 0; index < self.mods.count; index++) {
        FNVModEntry *entry = self.mods[index];
        if (!entry.enabled || !FNVIsDirectory([self modPathForEntry:entry])) {
            [lists addObject:@[]];
            continue;
        }
        NSMutableArray<NSString *> *files = [NSMutableArray array];
        FNVEnumerateFiles([self modPathForEntry:entry], ^(NSString *relPath, NSString *fullPath) {
            (void)fullPath;
            [files addObject:relPath];
        });
        [lists addObject:files];
        for (NSString *rel in files) {
            NSString *key = rel.lowercaseString;
            NSMutableArray<NSNumber *> *list = owners[key];
            if (!list) {
                list = [NSMutableArray array];
                owners[key] = list;
            }
            [list addObject:@(index)];
        }
    }

    for (NSUInteger index = 0; index < lists.count; index++) {
        FNVModEntry *entry = self.mods[index];
        for (NSString *rel in lists[index]) {
            NSArray<NSNumber *> *list = owners[rel.lowercaseString];
            if (list.count < 2) continue;
            for (NSNumber *owner in list) {
                NSUInteger other = owner.unsignedIntegerValue;
                if (other == index) continue;
                if (other < index) entry.overwriteCount++;
                else entry.overwrittenCount++;
            }
        }
    }

    self.modFileLists = lists;
    for (NSString *key in owners) {
        self.conflictOwners[key] = owners[key];
    }
}

- (void)reloadPlugins {
    [self rebuildPluginRows];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
}

- (FNVTes4Info *)pluginInfoForPath:(NSString *)path {
    if (path.length == 0) return nil;
    NSString *key = path.lowercaseString;
    FNVTes4Info *cached = self.pluginInfoCache[key];
    if (cached) return cached;
    FNVTes4Info *info = FNVReadPluginInfo(path, FNVIsOblivion(self.gameDir));
    self.pluginInfoCache[key] = info;
    return info;
}

- (void)rebuildPluginRows {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *master = FNVMasterPluginForGameDir(self.gameDir);

    NSMutableDictionary<NSString *, NSString *> *originByKey = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *pathByKey = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *discovered = [NSMutableArray array];

    void (^addDiscovered)(NSString *, NSString *) = ^(NSString *path, NSString *origin) {
        NSString *name = path.lastPathComponent;
        if (name.length == 0) return;
        NSString *key = name.lowercaseString;
        if (!pathByKey[key]) {
            [discovered addObject:name];
        }
        pathByKey[key] = path;
        originByKey[key] = origin;
    };

    // Vanilla Data/ first.
    NSString *dataDir = [self.gameRoot.path stringByAppendingPathComponent:@"Data"];
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:dataDir error:NULL]) {
        NSString *ext = leaf.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
            addDiscovered([dataDir stringByAppendingPathComponent:leaf], @"Base Game");
        }
    }
    // Enabled mods, ascending priority: only top-level Data/ plugins are loaded by the engine.
    for (FNVModEntry *entry in self.mods) {
        if (!entry.enabled) continue;
        NSString *root = [self modPathForEntry:entry];
        if (!FNVIsDirectory(root)) continue;
        NSString *label = entry.name.length ? entry.name : entry.identifier;
        for (NSString *leaf in [fm contentsOfDirectoryAtPath:root error:NULL]) {
            NSString *fullPath = [root stringByAppendingPathComponent:leaf];
            if (FNVIsDirectory(fullPath)) continue;
            NSString *ext = leaf.pathExtension.lowercaseString;
            if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
                addDiscovered(fullPath, label);
            }
        }
    }
    // Runtime overwrite folder (top-level only).
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:self.overwriteDir error:NULL]) {
        NSString *fullPath = [self.overwriteDir stringByAppendingPathComponent:leaf];
        if (FNVIsDirectory(fullPath)) continue;
        NSString *ext = leaf.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
            addDiscovered(fullPath, @"Overwrite");
        }
    }
    for (NSString *manual in self.manualPlugins) {
        NSString *key = manual.lowercaseString;
        if (!pathByKey[key]) {
            [discovered addObject:manual];
            pathByKey[key] = @"";
        }
        originByKey[key] = @"Manual";
    }

    NSArray<NSString *> *existing = FNVReadPluginNames(FNVExistingPluginFilePath(self.gameDir, self.userDir));
    NSMutableArray<FNVPluginRow *> *rows = [NSMutableArray array];

    FNVPluginRow *(^makeRow)(NSString *, NSString *, BOOL, BOOL) = ^FNVPluginRow *(NSString *name, NSString *origin, BOOL enabled, BOOL manual) {
        FNVPluginRow *row = [[FNVPluginRow alloc] init];
        row.name = name;
        row.origin = origin ?: @"";
        row.enabled = enabled;
        row.manual = manual;
        row.path = pathByKey[name.lowercaseString] ?: @"";
        return row;
    };

    // Base master is always index 00 and cannot be unchecked.
    FNVPluginRow *masterRow = makeRow(master, originByKey[master.lowercaseString] ?: @"Base Game", YES,
                                     FNVArrayContainsCaseInsensitive(self.manualPlugins, master));
    masterRow.pinned = YES;
    [rows addObject:masterRow];

    NSMutableSet<NSString *> *seen = [NSMutableSet setWithObject:master.lowercaseString];
    for (NSString *name in existing) {
        NSString *key = name.lowercaseString;
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        NSString *origin = originByKey[key];
        BOOL found = origin != nil;
        FNVPluginRow *row = makeRow(name, found ? origin : @"Missing", YES,
                                    FNVArrayContainsCaseInsensitive(self.manualPlugins, name));
        row.missing = !found;
        [rows addObject:row];
    }
    for (NSString *name in discovered) {
        NSString *key = name.lowercaseString;
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        BOOL manual = FNVArrayContainsCaseInsensitive(self.manualPlugins, name);
        FNVPluginRow *row = makeRow(name, originByKey[key] ?: (manual ? @"Manual" : @"Base Game"), manual, manual);
        [rows addObject:row];
    }

    self.plugins = rows;
    [self.pluginInfoCache removeAllObjects];
}

- (void)validatePlugins {
    NSString *master = FNVMasterPluginForGameDir(self.gameDir);
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (FNVPluginRow *row in self.plugins) {
        row.note = nil;
        if (row.enabled) [order addObject:row.name];
    }

    for (FNVPluginRow *row in self.plugins) {
        if (row.missing) {
            row.note = [NSString stringWithFormat:@"%@ is listed in plugins.txt but the file was not found in Data/, a mod, or overwrite/.", row.name];
            continue;
        }
        if (!row.enabled || [row.name caseInsensitiveCompare:master] == NSOrderedSame) continue;
        FNVTes4Info *info = [self pluginInfoForPath:row.path];
        if (!info) continue;
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        NSInteger rowIndex = -1;
        for (NSUInteger i = 0; i < order.count; i++) {
            if ([order[i] caseInsensitiveCompare:row.name] == NSOrderedSame) {
                rowIndex = (NSInteger)i;
                break;
            }
        }
        for (NSString *required in info.masters) {
            if ([required caseInsensitiveCompare:master] == NSOrderedSame) continue;
            NSInteger idx = -1;
            for (NSUInteger i = 0; i < order.count; i++) {
                if ([order[i] caseInsensitiveCompare:required] == NSOrderedSame) {
                    idx = (NSInteger)i;
                    break;
                }
            }
            if (idx < 0) {
                [missing addObject:[NSString stringWithFormat:@"%@ (missing or disabled)", required]];
            } else if (rowIndex >= 0 && idx > rowIndex) {
                [missing addObject:[NSString stringWithFormat:@"%@ (loaded after it)", required]];
            }
        }
        if (missing.count) {
            row.note = [NSString stringWithFormat:@"Missing master%@: %@", missing.count > 1 ? @"s" : @"",
                        [missing componentsJoinedByString:@", "]];
        } else if (info.author.length || info.summary.length) {
            NSMutableString *tip = [NSMutableString string];
            if (info.author.length) [tip appendFormat:@"Author: %@", info.author];
            if (info.summary.length) {
                if (tip.length) [tip appendString:@"\n"];
                [tip appendString:info.summary];
            }
            row.note = tip;
        }
    }
}

#pragma mark Table data source / delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return (NSInteger)(tableView == self.modsTable ? self.mods.count : self.plugins.count);
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    NSString *identifier = tableColumn.identifier;
    BOOL isMods = (tableView == self.modsTable);

    if ([identifier isEqualToString:@"check"]) {
        NSButton *check = [NSButton checkboxWithTitle:@"" target:self
                                               action:isMods ? @selector(modEnabledToggled:) : @selector(pluginEnabledToggled:)];
        check.tag = row;
        check.allowsMixedState = NO;
        if (isMods) {
            FNVModEntry *entry = [self modAtRow:row];
            check.state = entry.enabled ? NSControlStateValueOn : NSControlStateValueOff;
        } else {
            FNVPluginRow *plugin = [self pluginAtRow:row];
            check.state = plugin.enabled ? NSControlStateValueOn : NSControlStateValueOff;
            check.enabled = !plugin.pinned;
        }
        return check;
    }

    if (isMods) {
        FNVModEntry *entry = [self modAtRow:row];
        if (!entry) return [NSTextField labelWithString:@""];
        if ([identifier isEqualToString:@"index"]) {
            NSTextField *label = [NSTextField labelWithString:[NSString stringWithFormat:@"%ld", (long)row]];
            label.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
            label.textColor = NSColor.secondaryLabelColor;
            return label;
        }
        if ([identifier isEqualToString:@"name"]) {
            NSTextField *label = [NSTextField labelWithString:entry.name ?: entry.identifier];
            label.lineBreakMode = NSLineBreakByTruncatingMiddle;
            if (!entry.enabled) label.textColor = NSColor.tertiaryLabelColor;
            NSMutableArray<NSString *> *tips = [NSMutableArray array];
            if (entry.archive.length) [tips addObject:[NSString stringWithFormat:@"Archive: %@", entry.archive]];
            if (entry.installedAt.length) [tips addObject:[NSString stringWithFormat:@"Installed: %@", entry.installedAt]];
            [tips addObject:[NSString stringWithFormat:@"Priority %ld of %lu (higher wins conflicts)",
                             (long)row, (unsigned long)self.mods.count]];
            label.toolTip = [tips componentsJoinedByString:@"\n"];
            return label;
        }
        // status
        NSMutableString *status = [NSMutableString string];
        if (entry.overwriteCount > 0 && entry.overwrittenCount > 0) [status appendString:@"◆ "];
        else if (entry.overwriteCount > 0) [status appendString:@"▲ "];
        else if (entry.overwrittenCount > 0) [status appendString:@"▼ "];
        if (entry.hasX86Dll) [status appendString:@"⚠️ DLL"];
        NSTextField *label = [NSTextField labelWithString:status];
        label.font = [NSFont systemFontOfSize:11];
        NSMutableArray<NSString *> *tips = [NSMutableArray array];
        if (entry.overwriteCount) [tips addObject:[NSString stringWithFormat:@"Overwrites %ld file(s) from lower-priority mods", (long)entry.overwriteCount]];
        if (entry.overwrittenCount) [tips addObject:[NSString stringWithFormat:@"%ld file(s) are overridden by higher-priority mods", (long)entry.overwrittenCount]];
        if (entry.hasX86Dll) [tips addObject:@"Contains Windows x86 .dll plugins that cannot load natively on Apple silicon"];
        label.toolTip = tips.count ? [tips componentsJoinedByString:@"\n"] : nil;
        if (entry.hasX86Dll) label.textColor = NSColor.systemOrangeColor;
        return label;
    }

    FNVPluginRow *plugin = [self pluginAtRow:row];
    if (!plugin) return [NSTextField labelWithString:@""];
    if ([identifier isEqualToString:@"index"]) {
        NSString *text = @"—";
        if (plugin.enabled) {
            NSInteger hex = 0;
            for (FNVPluginRow *candidate in self.plugins) {
                if (candidate == plugin) break;
                if (candidate.enabled) hex++;
            }
            text = hex <= 0xFE ? [NSString stringWithFormat:@"%02lX", (long)hex] : @"—";
        }
        NSTextField *label = [NSTextField labelWithString:text];
        label.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
        label.textColor = plugin.enabled ? NSColor.labelColor : NSColor.tertiaryLabelColor;
        return label;
    }
    if ([identifier isEqualToString:@"name"]) {
        NSTextField *label = [NSTextField labelWithString:plugin.name];
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        label.toolTip = plugin.note;
        if (plugin.note.length &&
            ([plugin.note hasPrefix:@"Missing master"] || plugin.missing)) {
            label.textColor = NSColor.systemRedColor;
        } else if (!plugin.enabled) {
            label.textColor = NSColor.tertiaryLabelColor;
        }
        return label;
    }
    NSTextField *label = [NSTextField labelWithString:plugin.origin ?: @""];
    label.font = [NSFont systemFontOfSize:11];
    label.textColor = plugin.enabled ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

- (id<NSPasteboardWriting>)tableView:(NSTableView *)tableView pasteboardWriterForRow:(NSInteger)row {
    BOOL isMods = (tableView == self.modsTable);
    if (!isMods) {
        FNVPluginRow *plugin = [self pluginAtRow:row];
        if (!plugin || plugin.pinned) return nil;
    }
    NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
    [item setString:[NSString stringWithFormat:@"%ld", (long)row]
            forType:isMods ? kFNVModRowDragType : kFNVPluginRowDragType];
    return item;
}

- (NSDragOperation)tableView:(NSTableView *)tableView
                validateDrop:(id<NSDraggingInfo>)info
                 proposedRow:(NSInteger)row
       proposedDropOperation:(NSTableViewDropOperation)dropOperation {
    (void)dropOperation;
    BOOL isMods = (tableView == self.modsTable);
    NSString *rowType = isMods ? kFNVModRowDragType : kFNVPluginRowDragType;
    NSPasteboard *pasteboard = info.draggingPasteboard;

    if ([info draggingSource] != tableView) {
        if ([pasteboard availableTypeFromArray:@[NSPasteboardTypeFileURL]]) {
            return NSDragOperationCopy;   // archive dropped from Finder
        }
        return NSDragOperationNone;
    }
    if (![pasteboard availableTypeFromArray:@[rowType]]) return NSDragOperationNone;
    if (!isMods && row < 1) return NSDragOperationNone;   // keep the base master pinned at 0
    [tableView setDropRow:row dropOperation:NSTableViewDropAbove];
    return NSDragOperationMove;
}

- (BOOL)tableView:(NSTableView *)tableView
       acceptDrop:(id<NSDraggingInfo>)info
              row:(NSInteger)row
    dropOperation:(NSTableViewDropOperation)dropOperation {
    (void)dropOperation;
    BOOL isMods = (tableView == self.modsTable);
    NSPasteboard *pasteboard = info.draggingPasteboard;

    if ([info draggingSource] != tableView) {
        NSArray<NSURL *> *urls = [pasteboard readObjectsForClasses:@[NSURL.class]
                                                           options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
        BOOL installed = NO;
        for (NSURL *url in urls) {
            NSString *ext = url.pathExtension.lowercaseString;
            if ([FNVArchiveExtensions() containsObject:ext] || [ext isEqualToString:@"gz"] ||
                [ext isEqualToString:@"xz"] || [ext isEqualToString:@"bz2"]) {
                installed = [self installArchiveAtURL:url] || installed;
            }
        }
        if (installed) {
            [self reloadMods];
            [self reloadPlugins];
        }
        return installed;
    }

    NSString *rowType = isMods ? kFNVModRowDragType : kFNVPluginRowDragType;
    NSString *value = [pasteboard stringForType:rowType];
    if (!value) return NO;
    NSInteger source = value.integerValue;
    NSInteger destination = row;
    if (source < destination) destination -= 1;

    if (isMods) {
        if (source < 0 || source >= (NSInteger)self.mods.count) return NO;
        if (destination < 0) destination = 0;
        if (destination >= (NSInteger)self.mods.count) destination = (NSInteger)self.mods.count - 1;
        if (destination == source) return NO;
        FNVModEntry *entry = self.mods[(NSUInteger)source];
        [self.mods removeObjectAtIndex:(NSUInteger)source];
        [self.mods insertObject:entry atIndex:(NSUInteger)destination];
        [self saveState];
        [self reloadMods];
        [self reloadPlugins];
        [self.modsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)destination]
                    byExtendingSelection:NO];
        return YES;
    }

    if (source < 1 || source >= (NSInteger)self.plugins.count) return NO;
    if (destination < 1) destination = 1;
    if (destination >= (NSInteger)self.plugins.count) destination = (NSInteger)self.plugins.count - 1;
    if (destination == source) return NO;
    FNVPluginRow *plugin = self.plugins[(NSUInteger)source];
    if (plugin.pinned) return NO;
    [self.plugins removeObjectAtIndex:(NSUInteger)source];
    [self.plugins insertObject:plugin atIndex:(NSUInteger)destination];
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
    [self.pluginsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)destination]
                    byExtendingSelection:NO];
    return YES;
}

#pragma mark Mod actions

- (void)modEnabledToggled:(NSButton *)sender {
    FNVModEntry *entry = [self modAtRow:sender.tag];
    if (!entry) return;
    entry.enabled = (sender.state == NSControlStateValueOn);
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
}

- (void)pluginEnabledToggled:(NSButton *)sender {
    FNVPluginRow *row = [self pluginAtRow:sender.tag];
    if (!row) return;
    if (row.pinned) {
        sender.state = NSControlStateValueOn;
        return;
    }
    row.enabled = (sender.state == NSControlStateValueOn);
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
}

- (void)installArchiveClicked:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = YES;
    panel.message = @"Choose one or more mod archives to install.";
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    for (NSString *ext in [FNVArchiveExtensions() arrayByAddingObjectsFromArray:@[@"gz", @"xz", @"bz2"]]) {
        UTType *type = [UTType typeWithFilenameExtension:ext];
        if (type && ![types containsObject:type]) [types addObject:type];
    }
    if (types.count) panel.allowedContentTypes = types;
    if ([panel runModal] != NSModalResponseOK) return;
    BOOL installed = NO;
    for (NSURL *url in panel.URLs) {
        installed = [self installArchiveAtURL:url] || installed;
    }
    if (installed) {
        [self reloadMods];
        [self reloadPlugins];
    }
}

- (void)alertInstallFailure:(NSString *)archiveName detail:(NSString *)detail {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Could not extract %@", archiveName];
    alert.informativeText = [NSString stringWithFormat:
        @"No installed extractor understood this archive.\n\n"
        @"Install a modern extractor and try again:\n"
        @"    brew install sevenzip\n"
        @"    sudo port install p7zip\n\n"
        @"7-Zip and unar handle RAR5 and solid archives; bsdtar covers zip and tar variants.\n\n"
        @"Extractor output:\n%@", detail.length > 1600 ? [detail substringToIndex:1600] : detail];
    alert.alertStyle = NSAlertStyleWarning;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

- (BOOL)installArchiveAtURL:(NSURL *)url {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"macbeth-mod-%@", NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:temp withIntermediateDirectories:YES attributes:nil error:NULL];

    NSString *failure = nil;
    if (!FNVExtractArchive(url.path, temp, &failure)) {
        [self alertInstallFailure:url.lastPathComponent detail:failure ?: @"unknown error"];
        [fm removeItemAtPath:temp error:NULL];
        return NO;
    }

    NSString *contentRoot = FNVNormalizeDataRoot(temp);

    // Phase 1 FOMOD handling: point out that guided installs arrive in Phase 2 and let the user
    // pick the subfolder to install.
    NSString *fomodConfig = FNVDetectFomod(temp);
    if (fomodConfig) {
        NSString *container = fomodConfig.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        NSMutableArray<NSString *> *choices = [NSMutableArray array];
        BOOL rootHasAssets = FNVDirHasKnownDataContent(container);
        if (rootHasAssets) [choices addObject:@". (archive root)"];
        for (NSString *leaf in FNVContentEntries(container)) {
            NSString *full = [container stringByAppendingPathComponent:leaf];
            if ([leaf.lowercaseString isEqualToString:@"fomod"]) continue;
            if (FNVIsDirectory(full)) [choices addObject:leaf];
        }
        if (choices.count == 0) [choices addObject:@". (archive root)"];

        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"%@ is a FOMOD installer", url.lastPathComponent];
        alert.informativeText = @"Guided FOMOD wizard support (component selection, option pages and "
                                @"conditional installs) arrives in Phase 2. For now pick the folder to "
                                @"install; the archive's FOMOD metadata is ignored.";
        NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 320, 26) pullsDown:NO];
        [popup addItemsWithTitles:choices];
        alert.accessoryView = popup;
        [alert addButtonWithTitle:@"Install Selected"];
        [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal] != NSAlertFirstButtonReturn) {
            [fm removeItemAtPath:temp error:NULL];
            return NO;
        }
        NSString *picked = popup.titleOfSelectedItem;
        if (picked.length && ![picked hasPrefix:@"."]) {
            NSString *candidate = [container stringByAppendingPathComponent:picked];
            if (FNVIsDirectory(candidate)) contentRoot = FNVNormalizeDataRoot(candidate);
        } else {
            contentRoot = FNVNormalizeDataRoot(container);
        }
    }

    BOOL hasDll = FNVTreeContainsDLL(contentRoot);

    // Unique identifier derived from the archive name.
    NSString *archiveBase = url.lastPathComponent.stringByDeletingPathExtension;
    if ([archiveBase.pathExtension.lowercaseString isEqualToString:@"tar"]) {
        archiveBase = archiveBase.stringByDeletingPathExtension;   // foo.tar.gz / foo.tar.xz
    }
    NSString *base = FNVSanitizeIdentifier(archiveBase.length ? archiveBase : @"mod");
    NSString *identifier = base;
    for (int suffix = 2; FNVFileExists([self.modsDir stringByAppendingPathComponent:identifier]); suffix++) {
        identifier = [NSString stringWithFormat:@"%@-%d", base, suffix];
        if (suffix > 9999) break;
    }
    NSString *destination = [self.modsDir stringByAppendingPathComponent:identifier];
    [fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:NULL];

    // Each mod directory (<storage>/mods/<id>/) represents the virtual Data/ root directly,
    // so top-level files (.esp/.esm/.bsa) and subdirs (textures/, meshes/, ...) copy straight in.
    BOOL copied = NO;
    NSMutableArray<NSString *> *installedPlugins = [NSMutableArray array];
    for (NSString *leaf in FNVContentEntries(contentRoot)) {
        if (fomodConfig && [leaf.lowercaseString isEqualToString:@"fomod"]) continue;
        NSString *from = [contentRoot stringByAppendingPathComponent:leaf];
        NSString *to = [destination stringByAppendingPathComponent:leaf];
        NSError *error = nil;
        if ([fm copyItemAtPath:from toPath:to error:&error]) {
            copied = YES;
            if (!FNVIsDirectory(to)) {
                NSString *ext = leaf.pathExtension.lowercaseString;
                if ([ext isEqualToString:@"esm"] || [ext isEqualToString:@"esp"]) {
                    [installedPlugins addObject:leaf];
                }
            }
        } else {
            fprintf(stderr, "[modmgr] install: could not copy %s: %s\n", from.UTF8String,
                    error.localizedDescription.UTF8String ?: "unknown error");
        }
    }
    if (!copied) {
        [fm removeItemAtPath:destination error:NULL];
        [fm removeItemAtPath:temp error:NULL];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"Nothing to install in %@", url.lastPathComponent];
        alert.informativeText = @"The archive did not contain any Data files after normalisation.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return NO;
    }

    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    FNVModEntry *entry = [[FNVModEntry alloc] init];
    entry.identifier = identifier;
    entry.name = archiveBase.length ? archiveBase : identifier;
    entry.archive = url.lastPathComponent;
    entry.installedAt = [formatter stringFromDate:NSDate.date];
    entry.enabled = YES;
    entry.hasX86Dll = hasDll;
    [self.mods addObject:entry];
    self.modsById[identifier.lowercaseString] = entry;

    if (hasDll) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"%@ ships Windows plugins", entry.name];
        alert.informativeText = @"This mod contains x86 .dll files (NVSE/FOSE/OBSE/SKSE plugins or "
                                @"native code). Windows binaries cannot run natively on ARM64 macOS, "
                                @"but its assets, .esp/.esm plugins and loose files still load normally.";
        alert.alertStyle = NSAlertStyleInformational;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    }

    [fm removeItemAtPath:temp error:NULL];
    [self saveState];

    // Auto-enable any top-level .esm/.esp plugins shipped by the newly installed mod,
    // placing masters after existing masters and regular plugins after existing enabled plugins.
    if (installedPlugins.count > 0) {
        [self rebuildPluginRows];
        [installedPlugins sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            BOOL aMaster = ([a.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame);
            BOOL bMaster = ([b.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame);
            if (aMaster != bMaster) return aMaster ? NSOrderedAscending : NSOrderedDescending;
            return [a caseInsensitiveCompare:b];
        }];
        for (NSString *pluginName in installedPlugins) {
            NSInteger curIdx = -1;
            for (NSUInteger i = 0; i < self.plugins.count; i++) {
                if ([self.plugins[i].name caseInsensitiveCompare:pluginName] == NSOrderedSame) {
                    curIdx = (NSInteger)i;
                    break;
                }
            }
            if (curIdx < 0) continue;
            FNVPluginRow *row = self.plugins[(NSUInteger)curIdx];
            if (row.enabled) continue;
            row.enabled = YES;

            BOOL isMaster = ([row.name.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame);
            if (!isMaster && row.path.length > 0) {
                isMaster = [self pluginInfoForPath:row.path].isMaster;
            }
            NSUInteger targetIdx = 1;
            for (NSUInteger i = 0; i < self.plugins.count; i++) {
                FNVPluginRow *other = self.plugins[i];
                if (other == row || !other.enabled) continue;
                if (isMaster) {
                    BOOL otherMaster = other.pinned ||
                        ([other.name.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame) ||
                        (other.path.length > 0 && [self pluginInfoForPath:other.path].isMaster);
                    if (otherMaster) targetIdx = i + 1;
                } else {
                    targetIdx = i + 1;
                }
            }
            if ((NSUInteger)curIdx > targetIdx) {
                [self.plugins removeObjectAtIndex:(NSUInteger)curIdx];
                [self.plugins insertObject:row atIndex:targetIdx];
            }
        }
        [self savePluginOrder];
    }

    fprintf(stderr, "[modmgr] installed %s -> %s (dll=%d, plugins=%lu)\n",
            url.lastPathComponent.UTF8String, identifier.UTF8String,
            hasDll ? 1 : 0, (unsigned long)installedPlugins.count);
    return YES;
}

- (void)removeModClicked:(id)sender {
    (void)sender;
    NSInteger row = self.modsTable.clickedRow;
    if (row < 0) row = self.modsTable.selectedRow;
    FNVModEntry *entry = [self modAtRow:row];
    if (!entry) return;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Remove %@?", entry.name];
    alert.informativeText = @"The extracted files are deleted from the mods folder. The original archive "
                            @"is not touched.";
    [alert addButtonWithTitle:@"Remove"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    [NSFileManager.defaultManager removeItemAtPath:[self modPathForEntry:entry] error:NULL];
    [self.modsById removeObjectForKey:entry.identifier.lowercaseString];
    [self.mods removeObject:entry];
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
}

- (void)refreshClicked:(id)sender {
    (void)sender;
    [self loadState];
    [self.archiveInvalidationCheck setState:self.archiveInvalidation ? NSControlStateValueOn : NSControlStateValueOff];
    [self.pluginInfoCache removeAllObjects];
    [self.conflictOwners removeAllObjects];
    [self reloadMods];
    [self reloadPlugins];
}

- (void)archiveInvalidationToggled:(NSButton *)sender {
    self.archiveInvalidation = (sender.state == NSControlStateValueOn);
    [self saveState];
}

- (void)exploreGameDataClicked:(id)sender {
    (void)sender;
    NSString *dataDir = [self.gameRoot.path stringByAppendingPathComponent:@"Data"];
    NSURL *url = [NSURL fileURLWithPath:FNVIsDirectory(dataDir) ? dataDir : self.gameRoot.path isDirectory:YES];
    [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)openModsFolderClicked:(id)sender {
    (void)sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:self.storageRoot isDirectory:YES]];
}

- (void)doneClicked:(id)sender {
    (void)sender;
    [self saveState];
    [self savePluginOrder];
    [self.window performClose:nil];
}

#pragma mark Rename

- (void)beginRenameForRow:(NSInteger)row {
    FNVModEntry *entry = [self modAtRow:row];
    if (!entry) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Rename mod";
    alert.informativeText = @"Display name shown in this list only.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.stringValue = entry.name ?: entry.identifier;
    alert.accessoryView = field;
    [alert addButtonWithTitle:@"Rename"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *name = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (name.length == 0) return;
    entry.name = name;
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
}

#pragma mark Plugin actions

- (void)moveModUpClicked:(id)sender {
    (void)sender;
    NSInteger row = self.modsTable.selectedRow;
    if (row <= 0 || row >= (NSInteger)self.mods.count) return;
    [self.mods exchangeObjectAtIndex:(NSUInteger)row withObjectAtIndex:(NSUInteger)(row - 1)];
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
    [self.modsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(row - 1)]
                byExtendingSelection:NO];
}

- (void)moveModDownClicked:(id)sender {
    (void)sender;
    NSInteger row = self.modsTable.selectedRow;
    if (row < 0 || row + 1 >= (NSInteger)self.mods.count) return;
    [self.mods exchangeObjectAtIndex:(NSUInteger)row withObjectAtIndex:(NSUInteger)(row + 1)];
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
    [self.modsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(row + 1)]
                byExtendingSelection:NO];
}

- (void)movePluginUpClicked:(id)sender {
    (void)sender;
    NSInteger row = self.pluginsTable.selectedRow;
    if (row <= 1 || row >= (NSInteger)self.plugins.count) return;
    FNVPluginRow *row0 = [self pluginAtRow:row - 1];
    if (row0.pinned) return;
    [self.plugins exchangeObjectAtIndex:(NSUInteger)row withObjectAtIndex:(NSUInteger)(row - 1)];
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
    [self.pluginsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(row - 1)]
                  byExtendingSelection:NO];
}

- (void)movePluginDownClicked:(id)sender {
    (void)sender;
    NSInteger row = self.pluginsTable.selectedRow;
    if (row < 1 || row + 1 >= (NSInteger)self.plugins.count) return;
    [self.plugins exchangeObjectAtIndex:(NSUInteger)row withObjectAtIndex:(NSUInteger)(row + 1)];
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
    [self.pluginsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(row + 1)]
                  byExtendingSelection:NO];
}

- (void)addManualPluginClicked:(id)sender {
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Add manual plugin";
    alert.informativeText = @"Enter a plugin filename that lives in Data/ or arrives from an external "
                            @"installer, for example CustomMod.esp.";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.placeholderString = @"CustomMod.esp";
    alert.accessoryView = field;
    [alert addButtonWithTitle:@"Add"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *name = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lastPathComponent;
    if (name.length == 0) return;
    NSString *ext = name.pathExtension.lowercaseString;
    if (![ext isEqualToString:@"esp"] && ![ext isEqualToString:@"esm"]) {
        NSAlert *warn = [[NSAlert alloc] init];
        warn.messageText = @"Plugins must end in .esp or .esm";
        [warn addButtonWithTitle:@"OK"];
        [warn runModal];
        return;
    }
    if (!FNVArrayContainsCaseInsensitive(self.manualPlugins, name)) {
        [self.manualPlugins addObject:name];
    }
    [self saveState];
    [self reloadPlugins];
    for (NSUInteger i = 0; i < self.plugins.count; i++) {
        if ([self.plugins[i].name caseInsensitiveCompare:name] == NSOrderedSame) {
            self.plugins[i].enabled = YES;
            [self savePluginOrder];
            [self validatePlugins];
            [self.pluginsTable reloadData];
            [self updateSummary];
            [self.pluginsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
            break;
        }
    }
}

- (void)removeManualPluginClicked:(id)sender {
    (void)sender;
    NSInteger row = self.pluginsTable.clickedRow;
    if (row < 0) row = self.pluginsTable.selectedRow;
    FNVPluginRow *plugin = [self pluginAtRow:row];
    if (!plugin || plugin.pinned) return;
    if (!plugin.manual) return;   // only entries added with "+ Add Manual..." are removable
    for (NSUInteger i = 0; i < self.manualPlugins.count; i++) {
        if ([self.manualPlugins[i] caseInsensitiveCompare:plugin.name] == NSOrderedSame) {
            [self.manualPlugins removeObjectAtIndex:i];
            break;
        }
    }
    plugin.enabled = NO;
    [self saveState];
    [self savePluginOrder];
    [self reloadPlugins];
}

#pragma mark Context menus

- (NSMenu *)makeModsMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Mods"];
    menu.autoenablesItems = NO;
    [menu addItemWithTitle:@"Enable / Disable" action:@selector(toggleSelectedMod:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Rename..." action:@selector(renameSelectedMod:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Move Up" action:@selector(moveModUpClicked:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Move Down" action:@selector(moveModDownClicked:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"View Conflicts..." action:@selector(viewConflictsClicked:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Reveal in Finder" action:@selector(revealSelectedMod:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Remove..." action:@selector(removeModClicked:) keyEquivalent:@""].target = self;
    return menu;
}

- (NSMenu *)makePluginsMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Plugins"];
    menu.autoenablesItems = NO;
    [menu addItemWithTitle:@"Enable / Disable" action:@selector(toggleSelectedPlugin:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Move Up" action:@selector(movePluginUpClicked:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Move Down" action:@selector(movePluginDownClicked:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Remove Manual Entry" action:@selector(removeManualPluginClicked:) keyEquivalent:@""].target = self;
    return menu;
}

- (void)toggleSelectedMod:(id)sender {
    (void)sender;
    NSInteger row = self.modsTable.clickedRow;
    if (row < 0) row = self.modsTable.selectedRow;
    FNVModEntry *entry = [self modAtRow:row];
    if (!entry) return;
    entry.enabled = !entry.enabled;
    [self saveState];
    [self reloadMods];
    [self reloadPlugins];
}

- (void)renameSelectedMod:(id)sender {
    (void)sender;
    NSInteger row = self.modsTable.clickedRow;
    if (row < 0) row = self.modsTable.selectedRow;
    [self beginRenameForRow:row];
}

- (void)toggleSelectedPlugin:(id)sender {
    (void)sender;
    NSInteger row = self.pluginsTable.clickedRow;
    if (row < 0) row = self.pluginsTable.selectedRow;
    FNVPluginRow *plugin = [self pluginAtRow:row];
    if (!plugin || plugin.pinned) return;
    plugin.enabled = !plugin.enabled;
    [self savePluginOrder];
    [self validatePlugins];
    [self.pluginsTable reloadData];
    [self updateSummary];
}

- (void)revealSelectedMod:(id)sender {
    (void)sender;
    NSInteger row = self.modsTable.clickedRow;
    if (row < 0) row = self.modsTable.selectedRow;
    FNVModEntry *entry = [self modAtRow:row];
    if (!entry) return;
    NSString *path = [self modPathForEntry:entry];
    if (FNVIsDirectory(path)) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path isDirectory:YES]]];
    }
}

- (void)viewConflictsClicked:(id)sender {
    (void)sender;
    NSInteger row = self.modsTable.clickedRow;
    if (row < 0) row = self.modsTable.selectedRow;
    FNVModEntry *entry = [self modAtRow:row];
    if (!entry) return;
    if (!entry.enabled) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"%@ is disabled", entry.name];
        alert.informativeText = @"Enable the mod to take part in conflict resolution.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }

    [self recomputeConflicts];
    NSMutableString *text = [NSMutableString string];
    NSUInteger index = [self.mods indexOfObject:entry];
    NSArray<NSString *> *files = index < self.modFileLists.count ? self.modFileLists[index] : @[];
    NSMutableArray<NSString *> *wins = [NSMutableArray array];
    NSMutableArray<NSString *> *losses = [NSMutableArray array];
    for (NSString *rel in files) {
        NSArray<NSNumber *> *owners = self.conflictOwners[rel.lowercaseString];
        if (owners.count < 2) continue;
        for (NSNumber *owner in owners) {
            NSUInteger other = owner.unsignedIntegerValue;
            if (other == index) continue;
            FNVModEntry *peer = other < self.mods.count ? self.mods[other] : nil;
            if (!peer) continue;
            if (other < index) {
                [wins addObject:[NSString stringWithFormat:@"%@  (beats “%@”)", rel, peer.name]];
            } else {
                [losses addObject:[NSString stringWithFormat:@"%@  (loses to “%@”)", rel, peer.name]];
            }
        }
    }
    [text appendFormat:@"%@ — priority %ld of %lu\n\n", entry.name, (long)row, (unsigned long)self.mods.count];
    if (wins.count == 0 && losses.count == 0) {
        [text appendString:@"No file conflicts detected for this mod.\n"];
    }
    if (wins.count) {
        [text appendFormat:@"▲ Wins over lower-priority mods (%lu)\n", (unsigned long)wins.count];
        for (NSString *line in [wins sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) {
            [text appendFormat:@"    %@\n", line];
        }
        [text appendString:@"\n"];
    }
    if (losses.count) {
        [text appendFormat:@"▼ Overridden by higher-priority mods (%lu)\n", (unsigned long)losses.count];
        for (NSString *line in [losses sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) {
            [text appendFormat:@"    %@\n", line];
        }
    }

    NSTextView *textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 560, 320)];
    textView.editable = NO;
    textView.selectable = YES;
    textView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    textView.string = text;
    textView.verticallyResizable = YES;
    textView.textContainerInset = NSMakeSize(4, 4);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 560, 320)];
    scroll.hasVerticalScroller = YES;
    scroll.documentView = textView;
    scroll.borderType = NSBezelBorder;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"File conflicts";
    alert.informativeText = @"Winning files are served from this mod; losing files are shadowed by "
                            @"higher-priority mods.";
    alert.accessoryView = scroll;
    [alert addButtonWithTitle:@"Close"];
    [alert runModal];
}

#pragma mark NSWindowDelegate & window-level archive drop

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = sender.draggingPasteboard;
    if ([pb availableTypeFromArray:@[NSPasteboardTypeFileURL]]) {
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = sender.draggingPasteboard;
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[NSURL.class]
                                               options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    BOOL installed = NO;
    for (NSURL *url in urls) {
        NSString *ext = url.pathExtension.lowercaseString;
        if ([FNVArchiveExtensions() containsObject:ext] || [ext isEqualToString:@"gz"] ||
            [ext isEqualToString:@"xz"] || [ext isEqualToString:@"bz2"]) {
            installed = [self installArchiveAtURL:url] || installed;
        }
    }
    if (installed) {
        [self reloadMods];
        [self reloadPlugins];
    }
    return installed;
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [self saveState];
    [self savePluginOrder];
    [NSApp stopModal];
}

@end

#pragma mark - Public entry points

@implementation FNVModManager

+ (NSURL *)defaultGameRootForGameDir:(NSString *)gameDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    const char *envRoot = NULL;
    if (FNVIsSkyrim(gameDir)) envRoot = getenv("SKYRIM_ROOT");
    if (!envRoot || !envRoot[0]) envRoot = getenv("FNV_ROOT");
    if (envRoot && envRoot[0]) return [NSURL fileURLWithPath:@(envRoot) isDirectory:YES];
    NSURL *bundleGameData = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"GameData"
                                                                           isDirectory:YES];
    if (bundleGameData && [fm fileExistsAtPath:bundleGameData.path]) return bundleGameData;
    return [NSURL fileURLWithPath:fm.currentDirectoryPath isDirectory:YES];
}

+ (NSURL *)defaultUserDirForGameDir:(NSString *)gameDir {
    const char *envDir = NULL;
    if (FNVIsSkyrim(gameDir)) envDir = getenv("SKYRIM_USER_DIR");
    if (!envDir || !envDir[0]) envDir = getenv("FNV_USER_DIR");
    if (envDir && envDir[0]) return [NSURL fileURLWithPath:@(envDir) isDirectory:YES];
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    NSString *base = appSupport.path ?: [@"~/Library/Application Support" stringByExpandingTildeInPath];
    NSString *path = [base stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"%@/UserDocuments", gameDir ?: @"FalloutNV"]];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

+ (NSURL *)modsStorageRootForGameDir:(NSString *)gameDir {
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    NSString *base = appSupport.path ?: [@"~/Library/Application Support" stringByExpandingTildeInPath];
    NSString *path = [base stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"MacBeth/Mods/%@", gameDir ?: @"FalloutNV"]];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

+ (void)presentFromWindow:(NSWindow *)parentWindow
                  gameDir:(NSString *)gameDir
                 gameRoot:(NSURL *)gameRoot
                  userDir:(NSURL *)userDir {
    (void)parentWindow;
    FNVModManagerWindow *controller = [[FNVModManagerWindow alloc] initWithGameDir:gameDir
                                                                         gameRoot:gameRoot
                                                                          userDir:userDir];
    NSWindow *window = [controller makeWindow];
    [window center];
    [NSApp runModalForWindow:window];
    [window orderOut:nil];
}

+ (void)applyVFSForGameDir:(NSString *)gameDir
                  gameRoot:(NSURL *)gameRoot
                   userDir:(NSURL *)userDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = gameDir.length ? gameDir : @"FalloutNV";
    NSURL *storage = [self modsStorageRootForGameDir:dir];
    NSString *modsRoot = [storage.path stringByAppendingPathComponent:@"mods"];
    NSString *overwrite = [storage.path stringByAppendingPathComponent:@"overwrite"];
    [fm createDirectoryAtPath:modsRoot withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:overwrite withIntermediateDirectories:YES attributes:nil error:NULL];

    NSDictionary *json = FNVLoadModlist([storage.path stringByAppendingPathComponent:@"modlist.json"]) ?: @{};
    BOOL looseNewer = FNVModlistArchiveInvalidation(json, dir);

    host_vfs_clear();
    host_vfs_set_overwrite_dir(overwrite.fileSystemRepresentation);

    int modCount = 0;
    for (NSDictionary *item in FNVJSONModArray(json)) {
        id enabled = item[@"enabled"];
        if ([enabled isKindOfClass:NSNumber.class] && ![enabled boolValue]) continue;
        NSString *identifier = item[@"id"];
        if (![identifier isKindOfClass:NSString.class] || identifier.length == 0) continue;
        NSString *modPath = [modsRoot stringByAppendingPathComponent:identifier];
        if (!FNVIsDirectory(modPath)) continue;
        host_vfs_add_mod_dir(modPath.fileSystemRepresentation);
        modCount++;
    }

    // Load order: keep the order recorded in plugins.txt, with the base master pinned first.
    NSString *master = FNVMasterPluginForGameDir(dir);
    NSMutableArray<NSString *> *plugins = [NSMutableArray arrayWithObject:master];
    for (NSString *name in FNVReadPluginNames(FNVExistingPluginFilePath(dir, userDir))) {
        if (!FNVArrayContainsCaseInsensitive(plugins, name)) [plugins addObject:name];
    }

    NSMutableArray<NSString *> *keepAlive = [NSMutableArray array];
    const char *names[512];
    int nameCount = 0;
    for (NSString *plugin in plugins) {
        if (nameCount >= 512) break;
        [keepAlive addObject:plugin];
        names[nameCount++] = plugin.UTF8String;
    }
    host_vfs_set_plugin_order((const char *const *)names, nameCount);
    host_vfs_set_loose_newer(looseNewer ? 1 : 0);

    if (looseNewer && !FNVIsSkyrim(dir)) {
#ifndef FNV_PROBE
        NSString *iniPath = FNVMainIniPath(dir, userDir);
        NSString *text = [NSString stringWithContentsOfFile:iniPath
                                                   encoding:NSISOLatin1StringEncoding
                                                      error:NULL];
        if (text.length) {
            NSMutableArray<NSString *> *lines =
                [[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] mutableCopy];
            FNVApplyIniSettings(lines, @{@"archive": @{
                @"binvalidateolderfiles": @[@"bInvalidateOlderFiles", @"1"],
                @"busearchives": @[@"bUseArchives", @"1"],
            }});
            [[lines componentsJoinedByString:@"\n"] writeToFile:iniPath
                                                      atomically:YES
                                                        encoding:NSISOLatin1StringEncoding
                                                           error:NULL];
        }
#endif
    }

    if (gameRoot && userDir) {
        // Nothing else to materialise: the overlay itself is configured above.
    }
    fprintf(stderr, "[modmgr] game=%s mods=%d plugins=%d loose_newer=%d\n",
            dir.UTF8String, modCount, nameCount, looseNewer ? 1 : 0);
}

@end
