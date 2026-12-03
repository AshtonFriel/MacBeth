// macos/FNVReShade.m
//
// Native ReShade runtime for MacBeth (Stages R1B / R1C / R2B-1).
//
//   ReShade .ini preset  ->  effect list (.fx)  ->  libmacbeth_reshade.dylib
//   (ReShade FX -> SPIR-V -> MSL + reflection JSON)  ->  Metal pipeline state,
//   custom render targets, external textures, samplers and $Globals uniforms.
//
// Design notes:
//  * Everything GPU related is created lazily on first use for the current
//    MTLDevice and dropped again when the device changes (swapchain reset).
//  * fnv_reshade_apply() is a no-op returning the source texture when ReShade
//    is disabled/toggled off, so the present hook pays zero GPU cost then.
//  * Compilation results are cached on disk under <root>/Cache/<sha256>.json,
//    keyed on the effect bytes, backbuffer size, preprocessor definitions,
//    bridge ABI version and the mtimes of every .fxh header, so editing a
//    header invalidates the cache.
//  * Thread safety: configure/toggle from the UI thread and apply from the
//    presenter thread are serialized through a single pthread mutex.

#import "FNVReShade.h"

#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>

#include <CommonCrypto/CommonDigest.h>
#include <ctype.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "FNVReShadeBridge.h"

// ---------------------------------------------------------------------------
// Bridge loading (lazy, once)
// ---------------------------------------------------------------------------

typedef int (*rs_bridge_version_fn)(void);
typedef FNVReShadeCompileResult *(*rs_compile_fn)(
    const char *, const char *const *, int, const char *const *, const char *const *, int);
typedef void (*rs_free_fn)(FNVReShadeCompileResult *);

// ABI v2: in-game overlay (all optional; rs_overlay_available == 1 only when
// every entry point resolved).
typedef int (*rs_overlay_init_fn)(void *);
typedef void (*rs_overlay_shutdown_fn)(void);
typedef void (*rs_overlay_set_visible_fn)(int);
typedef int (*rs_overlay_is_visible_fn)(void);
typedef void (*rs_overlay_mouse_move_fn)(float, float);
typedef void (*rs_overlay_mouse_button_fn)(int, int);
typedef void (*rs_overlay_mouse_scroll_fn)(float, float);
typedef void (*rs_overlay_key_fn)(int, int, int);
typedef void (*rs_overlay_char_fn)(unsigned int);
typedef void (*rs_overlay_render_fn)(void *, void *, void *, float, float, float, float,
                                     const FNVReShadeOverlayModel *, const FNVReShadeOverlayCallbacks *);

static rs_bridge_version_fn rs_bridge_version;
static rs_compile_fn rs_compile;
static rs_free_fn rs_free_result;
static rs_overlay_init_fn rs_overlay_init;
static rs_overlay_shutdown_fn rs_overlay_shutdown;
static rs_overlay_set_visible_fn rs_overlay_set_visible;
static rs_overlay_is_visible_fn rs_overlay_is_visible;
static rs_overlay_mouse_move_fn rs_overlay_mouse_move;
static rs_overlay_mouse_button_fn rs_overlay_mouse_button;
static rs_overlay_mouse_scroll_fn rs_overlay_mouse_scroll;
static rs_overlay_key_fn rs_overlay_key;
static rs_overlay_char_fn rs_overlay_char;
static rs_overlay_render_fn rs_overlay_render;

#define RS_BRIDGE_ABI_MIN 1
// ABI 3 adds the scene depth overlay model and depth callbacks (Stage R3B).
#define RS_BRIDGE_ABI_MAX 3

// 0 = not loaded yet, 1 = available, -1 = unavailable (do not retry).
static int rs_bridge_state;
// 1 when the bridge exports the ABI v2 overlay entry points.
static int rs_overlay_available;
// ABI of the loaded bridge (1..3); 0 until a bridge is loaded.
static int rs_bridge_abi;
static void *rs_bridge_handle;   // kept open for the process lifetime
static pthread_once_t rs_bridge_once = PTHREAD_ONCE_INIT;
static NSString *rs_string_from_env(const char *name) {
    const char *value = getenv(name);
    if (!value || value[0] == '\0') return nil;
    return [NSString stringWithUTF8String:value];
}

static void rs_try_bridge(const char *path) {
    if (!path || path[0] == '\0') return;
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        fprintf(stderr, "[reshade] dlopen('%s') failed: %s\n", path, dlerror());
        return;
    }
    rs_bridge_version_fn version_fn = (rs_bridge_version_fn)dlsym(handle, "fnv_reshade_bridge_version");
    rs_compile_fn compile_fn = (rs_compile_fn)dlsym(handle, "fnv_reshade_compile_fx");
    rs_free_fn free_fn = (rs_free_fn)dlsym(handle, "fnv_reshade_free_result");
    if (!version_fn || !compile_fn || !free_fn) {
        fprintf(stderr, "[reshade] '%s' is missing the ReShade bridge entry points\n", path);
        dlclose(handle);
        return;
    }
    const int abi = version_fn();
    if (abi < RS_BRIDGE_ABI_MIN || abi > RS_BRIDGE_ABI_MAX) {
        fprintf(stderr, "[reshade] '%s' reports bridge ABI %d (expected %d..%d)\n", path, abi,
                RS_BRIDGE_ABI_MIN, RS_BRIDGE_ABI_MAX);
        dlclose(handle);
        return;
    }

    // ABI v2 added the overlay; every entry point must resolve before the
    // overlay is advertised (the host then keeps drawing nothing instead of
    // crashing on a NULL call).
    if (abi >= 2) {
        rs_overlay_init = (rs_overlay_init_fn)dlsym(handle, "fnv_reshade_overlay_init");
        rs_overlay_shutdown = (rs_overlay_shutdown_fn)dlsym(handle, "fnv_reshade_overlay_shutdown");
        rs_overlay_set_visible = (rs_overlay_set_visible_fn)dlsym(handle, "fnv_reshade_overlay_set_visible");
        rs_overlay_is_visible = (rs_overlay_is_visible_fn)dlsym(handle, "fnv_reshade_overlay_is_visible");
        rs_overlay_mouse_move = (rs_overlay_mouse_move_fn)dlsym(handle, "fnv_reshade_overlay_mouse_move");
        rs_overlay_mouse_button = (rs_overlay_mouse_button_fn)dlsym(handle, "fnv_reshade_overlay_mouse_button");
        rs_overlay_mouse_scroll = (rs_overlay_mouse_scroll_fn)dlsym(handle, "fnv_reshade_overlay_mouse_scroll");
        rs_overlay_key = (rs_overlay_key_fn)dlsym(handle, "fnv_reshade_overlay_key");
        rs_overlay_char = (rs_overlay_char_fn)dlsym(handle, "fnv_reshade_overlay_char");
        rs_overlay_render = (rs_overlay_render_fn)dlsym(handle, "fnv_reshade_overlay_render");
        rs_overlay_available = rs_overlay_init && rs_overlay_shutdown && rs_overlay_set_visible &&
                               rs_overlay_is_visible && rs_overlay_mouse_move && rs_overlay_mouse_button &&
                               rs_overlay_mouse_scroll && rs_overlay_key && rs_overlay_char &&
                               rs_overlay_render;
        if (!rs_overlay_available) {
            fprintf(stderr, "[reshade] '%s' (ABI %d) is missing overlay entry points; overlay disabled\n",
                    path, abi);
            rs_overlay_init = NULL;
            rs_overlay_shutdown = NULL;
            rs_overlay_set_visible = NULL;
            rs_overlay_is_visible = NULL;
            rs_overlay_mouse_move = NULL;
            rs_overlay_mouse_button = NULL;
            rs_overlay_mouse_scroll = NULL;
            rs_overlay_key = NULL;
            rs_overlay_char = NULL;
            rs_overlay_render = NULL;
        }
    }

    rs_bridge_version = version_fn;
    rs_compile = compile_fn;
    rs_free_result = free_fn;
    // Never dlclose(): the compiler may keep long-lived caches, and the handle
    // intentionally lives as long as the process.
    rs_bridge_handle = handle;
    rs_bridge_abi = abi;
    rs_bridge_state = 1;
    fprintf(stderr, "[reshade] native compiler loaded from %s (ABI %d)\n", path, abi);
}

static void rs_bridge_load(void) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];

    NSString *env = rs_string_from_env("FNV_RESHADE_DYLIB");
    if (env.length > 0) [candidates addObject:env];

    NSURL *frameworks = NSBundle.mainBundle.privateFrameworksURL;
    if (frameworks) {
        [candidates addObject:[frameworks URLByAppendingPathComponent:@"libmacbeth_reshade.dylib"].path];
    }

    [candidates addObject:[[FNVReShade.rootDirectory URLByAppendingPathComponent:@"libmacbeth_reshade.dylib"] path]];
    [candidates addObject:[@"~/Library/Caches/MacBeth/reshade/libmacbeth_reshade.dylib"
                        stringByExpandingTildeInPath]];
    [candidates addObject:[@"~/Library/Caches/fnv-macos/reshade/libmacbeth_reshade.dylib"
                        stringByExpandingTildeInPath]];

    for (NSString *candidate in candidates) {
        rs_try_bridge(candidate.fileSystemRepresentation);
        if (rs_bridge_state == 1) return;
    }
    rs_bridge_state = -1;
    fprintf(stderr, "[reshade] native compiler unavailable; ReShade effects are disabled\n");
}

static BOOL rs_bridge_available(void) {
    pthread_once(&rs_bridge_once, rs_bridge_load);
    return rs_bridge_state == 1;
}

// ---------------------------------------------------------------------------
// FNVReShade directories
// ---------------------------------------------------------------------------

// Merges `source` into `destination`: copies files that are missing or whose
// contents differ, never deletes anything, recurses into subdirectories and
// returns the number of files written.
static NSInteger rs_merge_tree(NSURL *source, NSURL *destination, NSError **outError) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtURL:destination withIntermediateDirectories:YES attributes:nil error:outError]) {
        return 0;
    }
    __block NSInteger written = 0;
    NSDirectoryEnumerator<NSURL *> *enumerator =
        [fm enumeratorAtURL:source includingPropertiesForKeys:@[ NSURLIsDirectoryKey ]
                      options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
    for (NSURL *entry in enumerator) {
        NSNumber *isDirectory = nil;
        [entry getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:NULL];
        if (isDirectory.boolValue) continue;
        NSString *relative = [[entry path] substringFromIndex:[[source path] length]];
        NSURL *target = [NSURL fileURLWithPath:[destination.path stringByAppendingPathComponent:relative]];
        if ([fm fileExistsAtPath:target.path]) {
            if ([fm contentsEqualAtPath:entry.path andPath:target.path]) continue;
            if (![fm removeItemAtURL:target error:outError]) continue;
        }
        [fm createDirectoryAtURL:target.URLByDeletingLastPathComponent
     withIntermediateDirectories:YES attributes:nil error:NULL];
        if ([fm copyItemAtURL:entry toURL:target error:outError]) written++;
    }
    return written;
}

static NSError *rs_pack_error(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:NSPOSIXErrorDomain code:code
                            userInfo:@{ NSLocalizedDescriptionKey: message ?: @"Unknown error" }];
}

// Runs /usr/bin/bsdtar with the given arguments. stdout is returned in outOutput when non-NULL.
static BOOL rs_run_bsdtar(NSArray<NSString *> *arguments, NSData **outOutput, NSError **outError) {
    @try {
        NSTask *task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/bsdtar"];
        task.arguments = arguments;
        NSPipe *outPipe = [NSPipe pipe];
        NSPipe *errPipe = [NSPipe pipe];
        task.standardOutput = outPipe;
        task.standardError = errPipe;
        NSError *launchError = nil;
        if (![task launchAndReturnError:&launchError]) {
            if (outError) *outError = launchError;
            return NO;
        }
        NSData *outData = [[outPipe fileHandleForReading] readDataToEndOfFile];
        NSData *errData = [[errPipe fileHandleForReading] readDataToEndOfFile];
        [task waitUntilExit];
        if (task.terminationStatus != 0) {
            NSString *message = errData.length > 0 ? [[NSString alloc] initWithData:errData
                                                                           encoding:NSUTF8StringEncoding] : nil;
            if (outError) *outError = rs_pack_error(EIO, message.length ? message : @"bsdtar could not read the archive");
            return NO;
        }
        if (outOutput) *outOutput = outData;
        return YES;
    } @catch (NSException *exception) {
        if (outError) *outError = rs_pack_error(EIO, exception.reason);
        return NO;
    }
}

static BOOL rs_extract_archive(NSURL *archiveURL, NSURL *destination, NSError **outError) {
    return rs_run_bsdtar(@[ @"-xf", archiveURL.path, @"-C", destination.path ], NULL, outError);
}

// Entry paths listed by bsdtar -tf (directories carry a trailing slash). nil on failure.
static NSArray<NSString *> *rs_list_archive(NSURL *archiveURL, NSError **outError) {
    NSData *output = nil;
    if (!rs_run_bsdtar(@[ @"-tf", archiveURL.path ], &output, outError)) return nil;
    NSString *text = [[NSString alloc] initWithData:output ?: NSData.data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:output ?: NSData.data encoding:NSISOLatin1StringEncoding];
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if (line.length > 0) [entries addObject:line];
    }
    return entries;
}

// GitHub zips nest everything under <repo>-<ref>/; flatten one level.
static NSURL *rs_content_root(NSURL *tmpDir) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSURL *> *top = [fm contentsOfDirectoryAtURL:tmpDir includingPropertiesForKeys:@[ NSURLIsDirectoryKey ]
                                                 options:0 error:NULL];
    if (top.count == 1) {
        NSNumber *isDir = nil;
        [top[0] getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:NULL];
        if (isDir.boolValue) return top[0];
    }
    return tmpDir;
}

// Merges Shaders/, Textures/ and flat .fx/.fxh files found under root into the ReShade
// directories. Returns the number of files written; *outHadContent reports whether the tree had
// any shader/texture payload at all.
static NSInteger rs_install_shader_content(NSURL *root, BOOL *outHadContent, NSError **outError) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSURL *> *shaderDirs = [NSMutableArray array];
    NSMutableArray<NSURL *> *textureDirs = [NSMutableArray array];
    NSMutableArray<NSURL *> *flatFx = [NSMutableArray array];
    NSDirectoryEnumerator<NSURL *> *enumerator =
        [fm enumeratorAtURL:root includingPropertiesForKeys:@[ NSURLIsDirectoryKey ]
                      options:0 errorHandler:nil];
    for (NSURL *entry in enumerator) {
        NSNumber *isDir = nil;
        [entry getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:NULL];
        NSString *name = entry.lastPathComponent;
        if (isDir.boolValue) {
            if ([name caseInsensitiveCompare:@"Shaders"] == NSOrderedSame) {
                [shaderDirs addObject:entry];
                [enumerator skipDescendants];
            } else if ([name caseInsensitiveCompare:@"Textures"] == NSOrderedSame) {
                [textureDirs addObject:entry];
                [enumerator skipDescendants];
            }
        } else if ([entry.pathExtension caseInsensitiveCompare:@"fx"] == NSOrderedSame ||
                   [entry.pathExtension caseInsensitiveCompare:@"fxh"] == NSOrderedSame) {
            [flatFx addObject:entry];
        }
    }

    NSError *error = nil;
    NSInteger installed = 0;
    for (NSURL *dir in shaderDirs) installed += rs_merge_tree(dir, FNVReShade.shadersDirectory, &error);
    for (NSURL *dir in textureDirs) installed += rs_merge_tree(dir, FNVReShade.texturesDirectory, &error);
    // Flat layouts (no Shaders/ folder): keep .fx/.fxh at their relative path.
    if (shaderDirs.count == 0) {
        for (NSURL *file in flatFx) {
            NSString *relative = [[file path] substringFromIndex:[[root path] length]];
            NSURL *target = [NSURL fileURLWithPath:[FNVReShade.shadersDirectory.path stringByAppendingPathComponent:relative]];
            [fm createDirectoryAtURL:target.URLByDeletingLastPathComponent withIntermediateDirectories:YES
                          attributes:nil error:NULL];
            if ([fm fileExistsAtPath:target.path] && [fm contentsEqualAtPath:file.path andPath:target.path]) continue;
            if ([fm fileExistsAtPath:target.path]) [fm removeItemAtURL:target error:NULL];
            if ([fm copyItemAtURL:file toURL:target error:&error]) installed++;
        }
    }
    if (outHadContent) *outHadContent = shaderDirs.count > 0 || textureDirs.count > 0 || flatFx.count > 0;
    if (outError) *outError = error;
    return installed;
}

// Copies src over dst (replacing any existing file).
static BOOL rs_replace_copy(NSURL *src, NSURL *dst, NSError **outError) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:dst.path] && ![fm removeItemAtURL:dst error:outError]) return NO;
    return [fm copyItemAtURL:src toURL:dst error:outError];
}

static NSString *rs_read_text_file(NSURL *url) {
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:NULL];
    if (!data) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    return text;
}

// ReShade 3.0+ preset markers (case-insensitive): key names or a [*.fx] style section header.
static BOOL rs_text_has_reshade_markers(NSString *text) {
    if (text.length == 0) return NO;
    for (NSString *marker in @[ @"Techniques=", @"TechniqueSorting=", @"PreprocessorDefinitions=" ]) {
        if ([text rangeOfString:marker options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    for (NSString *rawLine in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [[rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] lowercaseString];
        if ([line hasPrefix:@"["] && [line hasSuffix:@".fx]"]) return YES;
    }
    return NO;
}

static BOOL rs_is_legacy_cfg_name(NSString *fileName) {
    static NSSet<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithArray:@[ @"pipeline.cfg", @"sweetfx.cfg", @"gemfx.cfg", @"mcfx.cfg", @"customfx.cfg" ]];
    });
    return [names containsObject:fileName.lowercaseString];
}

static BOOL rs_is_archive_name(NSString *fileName) {
    NSString *lower = fileName.lowercaseString;
    for (NSString *suffix in @[ @".zip", @".7z", @".rar", @".tar", @".tgz", @".tar.gz", @".tar.xz", @".tar.bz2" ]) {
        if ([lower hasSuffix:suffix]) return YES;
    }
    return NO;
}

// Classifies a list of archive entries (see FNVReShadePackageKind for the rules).
static FNVReShadePackageKind rs_classify_archive_entries(NSArray<NSString *> *entries) {
    static NSSet<NSString *> *modExtensions;
    static NSSet<NSString *> *modDirectories;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        modExtensions = [NSSet setWithArray:@[ @"esp", @"esm", @"esl", @"bsa", @"nif", @"kf", @"hkx", @"lip",
                                               @"mp3", @"wav", @"ogg", @"xwm", @"pex", @"psc", @"swf" ]];
        // "data" marks a loose Data/ tree (game assets): a Data/shaders/ folder is a game mod, not ReShade.
        modDirectories = [NSSet setWithArray:@[ @"data", @"meshes", @"sound", @"music", @"menus", @"interface",
                                                @"scripts", @"lodsettings", @"fomod" ]];
    });

    BOOL hasIni = NO, hasFx = NO, hasShaders = NO, hasLegacy = NO;
    for (NSString *entry in entries) {
        NSArray<NSString *> *parts = [entry.lowercaseString componentsSeparatedByString:@"/"];
        NSUInteger count = parts.count;
        for (NSUInteger i = 0; i < count; i++) {
            NSString *part = parts[i];
            if (part.length == 0) continue;
            if (i + 1 < count) {
                // Directory component.
                if ([modDirectories containsObject:part]) return FNVReShadePackageNone;
                if ([part isEqualToString:@"shaders"]) hasShaders = YES;
                continue;
            }
            // Leaf file.
            NSString *ext = part.pathExtension;
            if ([modExtensions containsObject:ext] || [part isEqualToString:@"moduleconfig.xml"]) {
                return FNVReShadePackageNone;
            }
            if ([ext isEqualToString:@"ini"]) hasIni = YES;
            if ([ext isEqualToString:@"fx"] || [ext isEqualToString:@"fxh"]) hasFx = YES;
            if (rs_is_legacy_cfg_name(part)) hasLegacy = YES;
        }
    }

    if (hasLegacy && !hasIni && !hasFx) return FNVReShadePackageLegacyCfg;
    if (hasIni || hasFx || hasShaders) return FNVReShadePackageArchive;
    return FNVReShadePackageNone;
}


@implementation FNVReShade

+ (NSURL *)rootDirectory {
    NSString *override = rs_string_from_env("MACBETH_RESHADE_ROOT");
    if (override.length > 0) {
        return [NSURL fileURLWithPath:override isDirectory:YES];
    }
    NSURL *base = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                         inDomains:NSUserDomainMask].firstObject;
    if (!base) base = [NSURL fileURLWithPath:[@"~/Library/Application Support" stringByExpandingTildeInPath]
                                 isDirectory:YES];
    return [[base URLByAppendingPathComponent:@"MacBeth" isDirectory:YES]
            URLByAppendingPathComponent:@"ReShade" isDirectory:YES];
}

+ (NSURL *)shadersDirectory {
    return [self.rootDirectory URLByAppendingPathComponent:@"Shaders" isDirectory:YES];
}

+ (NSURL *)texturesDirectory {
    return [self.rootDirectory URLByAppendingPathComponent:@"Textures" isDirectory:YES];
}

+ (NSURL *)cacheDirectory {
    return [self.rootDirectory URLByAppendingPathComponent:@"Cache" isDirectory:YES];
}

+ (NSURL *)presetsDirectoryForGameDir:(NSString *)gameDir {
    NSString *name = gameDir.length > 0 ? gameDir.lastPathComponent : @"Default";
    return [[self.rootDirectory URLByAppendingPathComponent:@"Presets" isDirectory:YES]
            URLByAppendingPathComponent:name isDirectory:YES];
}

+ (NSArray<NSURL *> *)availablePresetsForGameDir:(NSString *)gameDir {
    NSURL *dir = [self presetsDirectoryForGameDir:gameDir];
    NSArray<NSURL *> *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:dir
                                                             includingPropertiesForKeys:nil
                                                                                options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                  error:NULL];
    NSMutableArray<NSURL *> *presets = [NSMutableArray array];
    for (NSURL *entry in entries) {
        if ([entry.pathExtension caseInsensitiveCompare:@"ini"] == NSOrderedSame) [presets addObject:entry];
    }
    [presets sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent caseInsensitiveCompare:b.lastPathComponent];
    }];
    return presets;
}

+ (BOOL)isCompilerAvailable {
    return rs_bridge_available();
}

+ (BOOL)isOverlayAvailable {
    return rs_bridge_available() && rs_overlay_available == 1;
}

// ---- Stage R2B-1: one-click shader packs ---------------------------------

+ (NSString *)displayNameForShaderPack:(FNVReShadeShaderPack)pack {
    switch (pack) {
        case FNVReShadeShaderPackStandard: return @"Standard effects (crosire/reshade-shaders)";
        case FNVReShadeShaderPackSweetFX:  return @"SweetFX 2.0 (CeeJayDK)";
        case FNVReShadeShaderPackQUINT:    return @"qUINT (martymcmodding)";
        default:                           return @"Unknown shader pack";
    }
}

+ (NSURL *)downloadURLForShaderPack:(FNVReShadeShaderPack)pack {
    switch (pack) {
        case FNVReShadeShaderPackStandard:
            return [NSURL URLWithString:@"https://github.com/crosire/reshade-shaders/archive/refs/heads/slim.zip"];
        case FNVReShadeShaderPackSweetFX:
            return [NSURL URLWithString:@"https://github.com/CeeJayDK/SweetFX/archive/refs/heads/master.zip"];
        case FNVReShadeShaderPackQUINT:
            return [NSURL URLWithString:@"https://github.com/martymcmodding/qUINT/archive/refs/heads/master.zip"];
        default:
            return nil;
    }
}

+ (FNVReShadePackageKind)classifyFileAtURL:(NSURL *)url {
    if (!url.isFileURL) return FNVReShadePackageNone;
    NSString *fileName = url.lastPathComponent;
    if ([fileName.pathExtension caseInsensitiveCompare:@"ini"] == NSOrderedSame) {
        return rs_text_has_reshade_markers(rs_read_text_file(url)) ? FNVReShadePackageIniPreset
                                                                   : FNVReShadePackageNone;
    }
    if ([fileName.pathExtension caseInsensitiveCompare:@"cfg"] == NSOrderedSame) {
        return rs_is_legacy_cfg_name(fileName) ? FNVReShadePackageLegacyCfg : FNVReShadePackageNone;
    }
    if (rs_is_archive_name(fileName)) {
        NSArray<NSString *> *entries = rs_list_archive(url, NULL);
        if (!entries) return FNVReShadePackageNone;
        return rs_classify_archive_entries(entries);
    }
    return FNVReShadePackageNone;
}

+ (BOOL)installReShadePackageAtURL:(NSURL *)url
                          gameDir:(NSString *)gameDir
               installedPresetURL:(NSURL * _Nullable * _Nullable)outPresetURL
                   installedFiles:(NSInteger * _Nullable)outShaderFiles
                            error:(NSError * _Nullable * _Nullable)outError {
    if (outPresetURL) *outPresetURL = nil;
    if (outShaderFiles) *outShaderFiles = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!url || ![fm fileExistsAtPath:url.path]) {
        if (outError) {
            *outError = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOENT
                                        userInfo:@{ NSLocalizedDescriptionKey: @"ReShade package not found",
                                                    NSFilePathErrorKey: url.path ?: @"" }];
        }
        return NO;
    }

    FNVReShadePackageKind kind = [self classifyFileAtURL:url];
    NSURL *presetsDir = [self presetsDirectoryForGameDir:gameDir];

    if (kind == FNVReShadePackageIniPreset) {
        if (![fm createDirectoryAtURL:presetsDir withIntermediateDirectories:YES attributes:nil error:outError]) {
            return NO;
        }
        NSURL *target = [presetsDir URLByAppendingPathComponent:url.lastPathComponent];
        if (!rs_replace_copy(url, target, outError)) return NO;
        if (outPresetURL) *outPresetURL = target;
        return YES;
    }
    if (kind != FNVReShadePackageArchive) {
        if (outError) {
            *outError = rs_pack_error(ENOTSUP, kind == FNVReShadePackageLegacyCfg
                ? @"Legacy ReShade 1.x/2.x (.cfg) presets are not supported; MacBeth requires ReShade 3.0+ (.ini) presets."
                : @"The file is not a ReShade preset or shader pack.");
        }
        return NO;
    }

    NSURL *tmpDir = [fm.temporaryDirectory
        URLByAppendingPathComponent:[NSString stringWithFormat:@"fnv-reshade-package-%@", NSUUID.UUID.UUIDString]
                        isDirectory:YES];
    if (![fm createDirectoryAtURL:tmpDir withIntermediateDirectories:YES attributes:nil error:outError]) {
        return NO;
    }

    NSError *error = nil;
    NSInteger presetCount = 0;
    NSInteger shaderFiles = 0;
    NSURL *mainPreset = nil;
    BOOL ok = rs_extract_archive(url, tmpDir, &error);
    if (ok) {
        NSURL *root = rs_content_root(tmpDir);

        // Every .ini in the archive; prefer the ones carrying ReShade markers.
        NSMutableArray<NSURL *> *inis = [NSMutableArray array];
        NSDirectoryEnumerator<NSURL *> *enumerator =
            [fm enumeratorAtURL:root includingPropertiesForKeys:nil
                        options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
        for (NSURL *entry in enumerator) {
            if ([entry.pathExtension caseInsensitiveCompare:@"ini"] == NSOrderedSame) [inis addObject:entry];
        }
        NSMutableArray<NSURL *> *presets = [NSMutableArray array];
        for (NSURL *ini in inis) {
            if (rs_text_has_reshade_markers(rs_read_text_file(ini))) [presets addObject:ini];
        }
        if (presets.count == 0) [presets addObjectsFromArray:inis];
        [presets sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
            return [a.lastPathComponent caseInsensitiveCompare:b.lastPathComponent];
        }];

        if (presets.count > 0) {
            if (![fm createDirectoryAtURL:presetsDir withIntermediateDirectories:YES attributes:nil error:&error]) {
                ok = NO;
            }
        }
        for (NSURL *preset in presets) {
            if (!ok) break;
            NSURL *target = [presetsDir URLByAppendingPathComponent:preset.lastPathComponent];
            if (!rs_replace_copy(preset, target, &error)) {
                ok = NO;
                break;
            }
            if (!mainPreset) mainPreset = target;
            presetCount++;
        }

        BOOL hadContent = NO;
        NSError *shaderError = nil;
        shaderFiles = rs_install_shader_content(root, &hadContent, &shaderError);
        if (shaderError && shaderFiles == 0 && presetCount == 0) error = shaderError;
        if (ok && presetCount == 0 && shaderFiles == 0 && !hadContent) {
            error = rs_pack_error(ENODATA, @"The archive contains no ReShade presets or shaders");
            ok = NO;
        }
    }
    [fm removeItemAtURL:tmpDir error:NULL];

    if (!ok) {
        if (outError) *outError = error;
        return NO;
    }
    if (outPresetURL) *outPresetURL = mainPreset;
    if (outShaderFiles) *outShaderFiles = shaderFiles;
    return YES;
}

+ (BOOL)installShaderArchiveAtURL:(NSURL *)archiveURL
                   installedFiles:(NSInteger *)outCount
                            error:(NSError **)outError {
    if (outCount) *outCount = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!archiveURL || ![fm fileExistsAtPath:archiveURL.path]) {
        if (outError) {
            *outError = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOENT
                                     userInfo:@{ NSLocalizedDescriptionKey: @"Shader archive not found",
                                                 NSFilePathErrorKey: archiveURL.path ?: @"" }];
        }
        return NO;
    }

    NSURL *tmpDir = [fm.temporaryDirectory
        URLByAppendingPathComponent:[NSString stringWithFormat:@"fnv-reshade-pack-%@", NSUUID.UUID.UUIDString]
                     isDirectory:YES];
    if (![fm createDirectoryAtURL:tmpDir withIntermediateDirectories:YES attributes:nil error:outError]) {
        return NO;
    }

    NSError *error = nil;
    if (!rs_extract_archive(archiveURL, tmpDir, &error)) {
        [fm removeItemAtURL:tmpDir error:NULL];
        if (outError) *outError = error;
        return NO;
    }

    BOOL hadContent = NO;
    NSInteger installed = rs_install_shader_content(rs_content_root(tmpDir), &hadContent, &error);
    [fm removeItemAtURL:tmpDir error:NULL];
    if (!hadContent && !error) {
        error = rs_pack_error(ENODATA, @"The archive contains no Shaders or Textures");
    }
    if (error && installed == 0) {
        if (outError) *outError = error;
        return NO;
    }
    if (outCount) *outCount = installed;
    return YES;
}

+ (void)downloadShaderPack:(FNVReShadeShaderPack)pack
                 completion:(void (^)(BOOL ok, NSInteger installedFiles, NSError * _Nullable error))completion {
    NSURL *url = [self downloadURLForShaderPack:pack];
    if (!url) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, 0, nil); });
        return;
    }
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 120.0;
    config.timeoutIntervalForResource = 600.0;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    NSURLSessionDownloadTask *task = [session downloadTaskWithURL:url
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
            @autoreleasepool {
                NSInteger installed = 0;
                NSError *installError = error;
                BOOL ok = NO;
                if (!error && location) {
                    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
                    if (http && (http.statusCode < 200 || http.statusCode >= 300)) {
                        installError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse
                                                    userInfo:@{ NSLocalizedDescriptionKey:
                                                        [NSString stringWithFormat:@"Download failed with HTTP %ld", (long)http.statusCode] }];
                    } else {
                        // The downloaded file is removed when the handler returns, so there
                        // is no temp zip left behind on either path.
                        ok = [self installShaderArchiveAtURL:location installedFiles:&installed error:&installError];
                    }
                }
                [session finishTasksAndInvalidate];
                if (completion) {
                    dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, installed, installError); });
                }
            }
        }];
    [task resume];
}

@end

NSNotificationName const FNVReShadeOverlayVisibilityDidChangeNotification =
    @"FNVReShadeOverlayVisibilityDidChangeNotification";

// ---------------------------------------------------------------------------
// .ini preset model + parser
// ---------------------------------------------------------------------------

@interface RSPreset : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSArray<NSString *> *techniques;          // "Tech@Shader.fx" or "Tech"
@property (nonatomic, copy) NSArray<NSString *> *techniqueSorting;    // "Tech" or "Tech@Shader.fx"
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *definitions;   // name -> value
@property (nonatomic, copy) NSArray<NSString *> *effectSearchPaths;
@property (nonatomic, copy) NSArray<NSString *> *textureSearchPaths;
// lowercase effect file name (or full section name) -> uniform name -> raw value
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *sections;
@end

@implementation RSPreset

static NSString *rs_trim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSArray<NSString *> *rs_split_list(NSString *value) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *part in [value componentsSeparatedByString:@","]) {
        NSString *item = rs_trim(part);
        if (item.length > 0) [out addObject:item];
    }
    return out;
}

static NSDictionary<NSString *, NSString *> *rs_parse_definition_list(NSString *value) {
    NSMutableDictionary<NSString *, NSString *> *defs = [NSMutableDictionary dictionary];
    for (NSString *item in rs_split_list(value)) {
        NSRange eq = [item rangeOfString:@"="];
        if (eq.location == NSNotFound) {
            defs[rs_trim(item)] = @"1";
            continue;
        }
        NSString *name = rs_trim([item substringToIndex:eq.location]);
        NSString *raw = rs_trim([item substringFromIndex:eq.location + 1]);
        if (name.length > 0) defs[name] = raw;
    }
    return defs;
}

static RSPreset *rs_parse_preset(NSString *path) {
    NSError *error = nil;
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&error];
    if (!text) {
        // Windows presets are usually UTF-8, but ANSI/UTF-16 happens too.
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) {
            fprintf(stderr, "[reshade] cannot read preset '%s'\n", path.UTF8String);
            return nil;
        }
        text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        if (!text) return nil;
    }
    if (text.length > 0 && [text characterAtIndex:0] == 0xFEFF) text = [text substringFromIndex:1];

    RSPreset *preset = [RSPreset new];
    preset.path = path;

    NSMutableArray<NSString *> *techniques = [NSMutableArray array];
    NSMutableArray<NSString *> *sorting = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *definitions = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *effectPaths = [NSMutableArray array];
    NSMutableArray<NSString *> *texturePaths = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSString *> *> *sections =
        [NSMutableDictionary dictionary];

    __block NSMutableDictionary<NSString *, NSString *> *currentSection = nil;
    __block BOOL topLevel = YES;

    [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        (void)stop;
        NSString *trimmed = rs_trim(line);
        if (trimmed.length == 0) return;
        unichar first = [trimmed characterAtIndex:0];
        // Full-line comments only: ReShade values legitimately contain ';' and '#'.
        if (first == ';' || first == '#') return;

        if (first == '[') {
            NSRange close = [trimmed rangeOfString:@"]" options:NSBackwardsSearch];
            NSString *name = close.location == NSNotFound
                ? [trimmed substringFromIndex:1]
                : [trimmed substringWithRange:NSMakeRange(1, close.location - 1)];
            name = rs_trim(name);
            topLevel = NO;
            NSString *key = name.lowercaseString;
            currentSection = sections[key];
            if (!currentSection) {
                currentSection = [NSMutableDictionary dictionary];
                sections[key] = currentSection;
            }
            return;
        }

        NSRange eq = [trimmed rangeOfString:@"="];
        if (eq.location == NSNotFound) return;
        NSString *key = rs_trim([trimmed substringToIndex:eq.location]);
        NSString *value = rs_trim([trimmed substringFromIndex:eq.location + 1]);
        if (key.length == 0) return;

        if (currentSection) {
            currentSection[key] = value;
            return;
        }
        if (!topLevel) return;

        NSString *lower = key.lowercaseString;
        if ([lower isEqualToString:@"techniques"]) {
            [techniques addObjectsFromArray:rs_split_list(value)];
        } else if ([lower isEqualToString:@"techniquesorting"]) {
            [sorting addObjectsFromArray:rs_split_list(value)];
        } else if ([lower isEqualToString:@"preprocessordefinitions"]) {
            [definitions addEntriesFromDictionary:rs_parse_definition_list(value)];
        } else if ([lower isEqualToString:@"effectsearchpaths"] ||
                   [lower isEqualToString:@"effectsearchpath"]) {
            [effectPaths addObjectsFromArray:rs_split_list(value)];
        } else if ([lower isEqualToString:@"texturesearchpaths"] ||
                   [lower isEqualToString:@"texturesearchpath"]) {
            [texturePaths addObjectsFromArray:rs_split_list(value)];
        }
    }];

    preset.techniques = techniques;
    preset.techniqueSorting = sorting;
    preset.definitions = definitions;
    preset.effectSearchPaths = effectPaths;
    preset.textureSearchPaths = texturePaths;
    preset.sections = sections;
    return preset;
}

@end

// ---------------------------------------------------------------------------
// Small Metal helpers
// ---------------------------------------------------------------------------

@interface RSTexHolder : NSObject
@property (nonatomic, strong) id<MTLTexture> texture;
@property (nonatomic, strong) id<MTLTexture> srgbView;
@end

@implementation RSTexHolder
@end

static MTLPixelFormat rs_pixel_format(NSString *name) {
    static NSDictionary<NSString *, NSNumber *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"r8": @(MTLPixelFormatR8Unorm),
            @"r16f": @(MTLPixelFormatR16Float),
            @"r16": @(MTLPixelFormatR16Unorm),
            @"r32f": @(MTLPixelFormatR32Float),
            @"r32u": @(MTLPixelFormatR32Uint),
            @"r32i": @(MTLPixelFormatR32Sint),
            @"rg8": @(MTLPixelFormatRG8Unorm),
            @"rg16f": @(MTLPixelFormatRG16Float),
            @"rg16": @(MTLPixelFormatRG16Unorm),
            @"rg32f": @(MTLPixelFormatRG32Float),
            @"rgba8": @(MTLPixelFormatRGBA8Unorm),
            @"rgba16f": @(MTLPixelFormatRGBA16Float),
            @"rgba16": @(MTLPixelFormatRGBA16Unorm),
            @"rgba32f": @(MTLPixelFormatRGBA32Float),
            @"rgba32u": @(MTLPixelFormatRGBA32Uint),
            @"rgba32i": @(MTLPixelFormatRGBA32Sint),
            @"rgb10a2": @(MTLPixelFormatRGB10A2Unorm),
            @"rg11b10f": @(MTLPixelFormatRG11B10Float),
        };
    });
    NSNumber *value = map[name.lowercaseString];
    return value ? (MTLPixelFormat)value.unsignedIntegerValue : MTLPixelFormatInvalid;
}

static MTLPixelFormat rs_srgb_format(MTLPixelFormat format) {
    switch (format) {
        case MTLPixelFormatRGBA8Unorm: return MTLPixelFormatRGBA8Unorm_sRGB;
        case MTLPixelFormatBGRA8Unorm: return MTLPixelFormatBGRA8Unorm_sRGB;
        case MTLPixelFormatRGBA8Unorm_sRGB: return MTLPixelFormatRGBA8Unorm_sRGB;
        case MTLPixelFormatBGRA8Unorm_sRGB: return MTLPixelFormatBGRA8Unorm_sRGB;
        default: return MTLPixelFormatInvalid;
    }
}

static id<MTLTexture> rs_make_texture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width,
                                      NSUInteger height, NSUInteger levels, MTLTextureUsage usage,
                                      MTLStorageMode storageMode) {
    if (width == 0 || height == 0 || format == MTLPixelFormatInvalid) return nil;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                   width:width
                                                                                  height:height
                                                                               mipmapped:levels > 1];
    desc.storageMode = storageMode;
    desc.usage = usage | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    return [device newTextureWithDescriptor:desc];
}

// Returns the sRGB (or identity) view of a texture used by a srgb_texture sampler.
static id<MTLTexture> rs_srgb_view(RSTexHolder *holder) {
    id<MTLTexture> texture = holder.texture;
    if (!texture) return nil;
    MTLPixelFormat srgb = rs_srgb_format(texture.pixelFormat);
    if (srgb == MTLPixelFormatInvalid) return texture;
    if (!holder.srgbView) holder.srgbView = [texture newTextureViewWithPixelFormat:srgb];
    return holder.srgbView ?: texture;
}

static MTLBlendFactor rs_blend_factor(NSString *name) {
    static NSDictionary<NSString *, NSNumber *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"zero": @(MTLBlendFactorZero),
            @"one": @(MTLBlendFactorOne),
            @"source_color": @(MTLBlendFactorSourceColor),
            @"one_minus_source_color": @(MTLBlendFactorOneMinusSourceColor),
            @"dest_color": @(MTLBlendFactorDestinationColor),
            @"one_minus_dest_color": @(MTLBlendFactorOneMinusDestinationColor),
            @"source_alpha": @(MTLBlendFactorSourceAlpha),
            @"one_minus_source_alpha": @(MTLBlendFactorOneMinusSourceAlpha),
            @"dest_alpha": @(MTLBlendFactorDestinationAlpha),
            @"one_minus_dest_alpha": @(MTLBlendFactorOneMinusDestinationAlpha),
        };
    });
    NSNumber *value = map[name];
    return value ? (MTLBlendFactor)value.unsignedIntegerValue : MTLBlendFactorOne;
}

static MTLBlendOperation rs_blend_op(NSString *name) {
    if ([name isEqualToString:@"subtract"]) return MTLBlendOperationSubtract;
    if ([name isEqualToString:@"reverse_subtract"]) return MTLBlendOperationReverseSubtract;
    if ([name isEqualToString:@"min"]) return MTLBlendOperationMin;
    if ([name isEqualToString:@"max"]) return MTLBlendOperationMax;
    return MTLBlendOperationAdd;
}

static MTLPrimitiveType rs_primitive_type(NSString *name) {
    if ([name isEqualToString:@"point_list"]) return MTLPrimitiveTypePoint;
    if ([name isEqualToString:@"line_list"]) return MTLPrimitiveTypeLine;
    if ([name isEqualToString:@"line_strip"]) return MTLPrimitiveTypeLineStrip;
    if ([name isEqualToString:@"triangle_strip"]) return MTLPrimitiveTypeTriangleStrip;
    return MTLPrimitiveTypeTriangle;
}

static MTLSamplerAddressMode rs_address_mode(NSString *name) {
    if ([name isEqualToString:@"wrap"]) return MTLSamplerAddressModeRepeat;
    if ([name isEqualToString:@"mirror"]) return MTLSamplerAddressModeMirrorRepeat;
    if ([name isEqualToString:@"border"]) return MTLSamplerAddressModeClampToZero;
    return MTLSamplerAddressModeClampToEdge;
}

// ReShade filter modes are D3D-style names such as "min_mag_mip_linear" or
// "min_linear_mag_mip_point". Labels that are not followed by their own value
// share the next value: MIN_LINEAR_MAG_MIP_POINT means min linear, mag point,
// mip point. Parsing labels first and assigning the following value to every
// pending label reproduces that exactly.
static BOOL rs_filter_value(NSString *token, MTLSamplerMinMagFilter *out) {
    if ([token isEqualToString:@"point"]) { *out = MTLSamplerMinMagFilterNearest; return YES; }
    if ([token isEqualToString:@"linear"]) { *out = MTLSamplerMinMagFilterLinear; return YES; }
    return NO;
}

static void rs_decode_filter(NSString *filter, MTLSamplerMinMagFilter *min, MTLSamplerMinMagFilter *mag,
                             MTLSamplerMipFilter *mip) {
    *min = MTLSamplerMinMagFilterLinear;
    *mag = MTLSamplerMinMagFilterLinear;
    *mip = MTLSamplerMipFilterNotMipmapped;

    NSArray<NSString *> *tokens = [(filter ?: @"") componentsSeparatedByString:@"_"];
    NSMutableArray<NSString *> *pending = [NSMutableArray array];
    for (NSString *token in tokens) {
        MTLSamplerMinMagFilter value;
        if (!rs_filter_value(token, &value)) {
            if (token.length > 0) [pending addObject:token];
            continue;
        }
        for (NSString *label in pending) {
            if ([label isEqualToString:@"min"]) {
                *min = value;
            } else if ([label isEqualToString:@"mag"]) {
                *mag = value;
            } else if ([label isEqualToString:@"mip"]) {
                *mip = (value == MTLSamplerMinMagFilterLinear) ? MTLSamplerMipFilterLinear
                                                              : MTLSamplerMipFilterNearest;
            }
        }
        [pending removeAllObjects];
    }
}

// ---------------------------------------------------------------------------
// Effect model
// ---------------------------------------------------------------------------

@interface RSEffect : NSObject
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, copy) NSString *fileName;                          // lowercased last path component
@property (nonatomic, copy) NSString *displayName;                          // on-disk case (ReShade spells it this way)
@property (nonatomic, strong) NSDictionary *json;
@property (nonatomic, strong) NSDictionary<NSString *, NSDictionary *> *shadersByName;
@property (nonatomic, strong) NSDictionary<NSString *, NSDictionary *> *texturesByUniqueName;
@property (nonatomic, strong) NSDictionary<NSString *, NSDictionary *> *samplersByUniqueName;
@property (nonatomic, strong) NSArray<NSDictionary *> *uniforms;
@property (nonatomic, strong) NSArray<NSDictionary *> *techniques;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *overrides;  // raw uniform values
@end

@implementation RSEffect

- (instancetype)initWithURL:(NSURL *)url
                       json:(NSDictionary *)json
                  overrides:(NSDictionary<NSString *, NSString *> *)overrides {
    self = [super init];
    if (!self) return nil;
    _url = url;
    _fileName = url.lastPathComponent.lowercaseString;
    _displayName = url.lastPathComponent;
    _json = json;

    NSMutableDictionary *byName = [NSMutableDictionary dictionary];
    for (NSDictionary *shader in json[@"shaders"]) {
        NSString *name = shader[@"name"];
        if (name.length > 0) byName[name] = shader;
    }
    _shadersByName = byName;

    NSMutableDictionary *textures = [NSMutableDictionary dictionary];
    for (NSDictionary *texture in json[@"textures"]) {
        NSString *name = texture[@"unique_name"];
        if (name.length > 0) textures[name] = texture;
    }
    _texturesByUniqueName = textures;

    NSMutableDictionary *samplers = [NSMutableDictionary dictionary];
    for (NSDictionary *sampler in json[@"samplers"]) {
        NSString *name = sampler[@"unique_name"];
        if (name.length > 0) samplers[name] = sampler;
    }
    _samplersByUniqueName = samplers;

    _uniforms = json[@"uniforms"] ?: @[];
    _techniques = json[@"techniques"] ?: @[];
    _overrides = [NSMutableDictionary dictionaryWithDictionary:overrides ?: @{}];
    return self;
}

// Preset lookups use either the mangled unique name (V__Name) or the plain
// ReShade uniform name (Name, or the last namespace component).
- (NSString *)overrideForUniform:(NSDictionary *)uniform {
    NSString *unique = uniform[@"name"];
    if (![unique isKindOfClass:[NSString class]]) return nil;
    NSString *value = self.overrides[unique];
    if (value) return value;
    if ([unique hasPrefix:@"V__"]) {
        value = self.overrides[[unique substringFromIndex:3]];
        if (value) return value;
    }
    NSRange last = [unique rangeOfString:@"__" options:NSBackwardsSearch];
    if (last.location != NSNotFound) {
        value = self.overrides[[unique substringFromIndex:NSMaxRange(last)]];
        if (value) return value;
    }
    return nil;
}

@end

// ---------------------------------------------------------------------------
// Per-device GPU state
// ---------------------------------------------------------------------------

@interface RSEffectGPU : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSString *, id<MTLFunction>> *functions;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *pipelines;
@property (nonatomic, strong) NSMutableDictionary<NSString *, RSTexHolder *> *textures;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id<MTLSamplerState>> *samplers;
@property (nonatomic, strong) NSMutableData *uniformData;
@property (nonatomic, strong) NSData *uniformBase;
@property (nonatomic, strong) id<MTLBuffer> uniformBuffer;
@property (nonatomic) uint64_t uniformsFrame;   // frame token of the last update
@end

@implementation RSEffectGPU
@end

// ---------------------------------------------------------------------------
// Numeric helpers: preset value + uniform packing
// ---------------------------------------------------------------------------

// Extracts every numeric literal from a preset value string, ignoring type
// prefixes such as "float3(" (their digits are part of an identifier).
// ---------------------------------------------------------------------------
// Scene depth (Stage R3B)
// ---------------------------------------------------------------------------

// Built-in Metal for the depth normalization and DisplayDepth passes. Compiled
// once per device, lazily, on the first frame that needs it.
static NSString *const kRSDepthMSL =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct RSDepthVSOut {\n"
    "    float4 position [[position]];\n"
    "    float2 uv;\n"
    "};\n"
    "vertex RSDepthVSOut rs_depth_vs(uint vid [[vertex_id]]) {\n"
    "    float2 q = float2((vid << 1) & 2, vid & 2);\n"
    "    RSDepthVSOut o;\n"
    "    o.position = float4(q * 2.0 - 1.0, 0.0, 1.0);\n"
    "    o.position.y = -o.position.y;\n"
    "    o.uv = q;\n"
    "    return o;\n"
    "}\n"
    "fragment float4 rs_depth_norm_ss(RSDepthVSOut v [[stage_in]],\n"
    "                                 depth2d<float> src [[texture(0)]]) {\n"
    "    return float4(src.read(uint2(v.position.xy)), 0.0, 0.0, 1.0);\n"
    "}\n"
    "fragment float4 rs_depth_norm_ms(RSDepthVSOut v [[stage_in]],\n"
    "                                 depth2d_ms<float> src [[texture(0)]]) {\n"
    "    return float4(src.read(uint2(v.position.xy), 0), 0.0, 0.0, 1.0);\n"
    "}\n"
    "// opts: x = far plane, y = reversed, z = upside down, w = logarithmic.\n"
    "fragment float4 rs_depth_preview_fs(RSDepthVSOut v [[stage_in]],\n"
    "                                    texture2d<float> depth [[texture(0)]],\n"
    "                                    constant float4 &opts [[buffer(0)]]) {\n"
    "    float2 uv = v.uv;\n"
    "    if (opts.z > 0.5) uv.y = 1.0 - uv.y;\n"
    "    uint2 size = uint2(depth.get_width(), depth.get_height());\n"
    "    uint2 p = min(uint2(uv * float2(size)), size - 1u);\n"
    "    float d = depth.read(p).r;\n"
    "    if (opts.w > 0.5) d = (exp(d * log(1.01)) - 1.0) / 0.01;\n"
    "    if (opts.y > 0.5) d = 1.0 - d;\n"
    "    const float farPlane = opts.x;\n"
    "    const float z = d / max(farPlane - d * (farPlane - 1.0), 1e-6);\n"
    "    // Left half: log-scaled grayscale of the linear depth (near = dark, far = white).\n"
    "    const float g = saturate(1.0 + log2(max(z, 1.0 / 4096.0)) / 12.0);\n"
    "    // Right half: normals from the screen-space derivatives of the linear depth.\n"
    "    const float zx = dfdx(z) * farPlane;\n"
    "    const float zy = dfdy(z) * farPlane;\n"
    "    const float3 n = normalize(float3(-zx, -zy, 1.0));\n"
    "    const float3 color = v.uv.x < 0.5 ? float3(g) : 0.5 + 0.5 * n;\n"
    "    return float4(color, 1.0);\n"
    "}\n";

// Depth24Unorm_Stencil8 is deprecated by newer SDKs (Apple GPUs never create it), but
// it is still a valid pixel format that a host may pass, so it stays recognized.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static BOOL rs_is_depth_format(MTLPixelFormat format) {
    switch (format) {
        case MTLPixelFormatDepth32Float:
        case MTLPixelFormatDepth32Float_Stencil8:
        case MTLPixelFormatDepth24Unorm_Stencil8:
        case MTLPixelFormatDepth16Unorm:
            return YES;
        default:
            return NO;
    }
}

static NSString *rs_depth_format_name(MTLPixelFormat format) {
    switch (format) {
        case MTLPixelFormatDepth32Float: return @"Depth32Float";
        case MTLPixelFormatDepth32Float_Stencil8: return @"Depth32Float_Stencil8";
        case MTLPixelFormatDepth24Unorm_Stencil8: return @"Depth24Unorm_Stencil8";
        case MTLPixelFormatDepth16Unorm: return @"Depth16Unorm";
        case MTLPixelFormatR32Float: return @"R32Float";
        default: return [NSString stringWithFormat:@"format %lu", (unsigned long)format];
    }
}
#pragma clang diagnostic pop

// True when an effect declares a texture with the DEPTH semantic.
static BOOL rs_effect_declares_depth(RSEffect *effect) {
    for (NSDictionary *info in effect.texturesByUniqueName.allValues) {
        if ([info[@"semantic"] isEqualToString:@"DEPTH"]) return YES;
    }
    return NO;
}

static NSArray<NSNumber *> *rs_parse_numbers(NSString *raw) {
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    if (raw.length == 0) return out;
    const char *bytes = raw.UTF8String;
    if (!bytes) return out;
    const char *p = bytes;
    while (*p) {
        const unsigned char c = (unsigned char)*p;
        if (isalpha(c) || c == '_') {
            while (*p && (isalnum((unsigned char)*p) || *p == '_')) p++;
            continue;
        }
        if (isdigit(c) || c == '-' || c == '+' || c == '.') {
            char *end = NULL;
            double value = strtod(p, &end);
            if (end == p) {
                p++;
                continue;
            }
            [out addObject:@(value)];
            p = end;
            continue;
        }
        p++;
    }
    return out;
}

static void rs_write_scalar(NSMutableData *data, NSUInteger offset, NSString *type, double value) {
    if (offset + 4 > data.length) return;
    uint8_t *base = (uint8_t *)data.mutableBytes + offset;
    if ([type isEqualToString:@"int"]) {
        int32_t v = (int32_t)llround(value);
        memcpy(base, &v, sizeof v);
    } else if ([type isEqualToString:@"uint"]) {
        uint32_t v = (uint32_t)(value < 0 ? 0 : llround(value));
        memcpy(base, &v, sizeof v);
    } else if ([type isEqualToString:@"bool"]) {
        uint32_t v = value != 0.0 ? 1u : 0u;
        memcpy(base, &v, sizeof v);
    } else {
        float v = (float)value;
        memcpy(base, &v, sizeof v);
    }
}

// Computes the byte offset of scalar `index` inside a uniform of the given shape.
static NSUInteger rs_scalar_offset(NSUInteger base, NSUInteger rows, NSUInteger cols, NSUInteger index) {
    if (rows > 1 && cols > 1) {
        const NSUInteger column = index / rows;
        const NSUInteger row = index % rows;
        return base + column * 16u + row * 4u;
    }
    return base + index * 4u;
}

// Formats a float the way ReShade presets spell it (shortest round-trip, no
// exponent, always a decimal point) so saved values re-parse exactly.
static NSString *rs_format_float(float value) {
    if (!isfinite(value)) return @"0.0";
    for (int digits = 1; digits <= 9; digits++) {
        NSString *text = [NSString stringWithFormat:@"%.*f", digits, (double)value];
        if ((float)text.floatValue == value) {
            return text;
        }
    }
    return [NSString stringWithFormat:@"%.9f", (double)value];
}

static void rs_store_uniform(NSMutableData *data, NSDictionary *uniform, NSArray<NSNumber *> *values) {
    NSString *type = uniform[@"type"];
    if (![type isKindOfClass:[NSString class]]) type = @"float";
    const NSUInteger rows = MAX(1u, (NSUInteger)[uniform[@"rows"] unsignedIntValue]);
    const NSUInteger cols = MAX(1u, (NSUInteger)[uniform[@"cols"] unsignedIntValue]);
    const NSUInteger arrayLength = MAX(1u, (NSUInteger)[uniform[@"array_length"] unsignedIntValue]);
    const NSUInteger offset = (NSUInteger)[uniform[@"offset"] unsignedIntValue];
    const NSUInteger size = (NSUInteger)[uniform[@"size"] unsignedIntValue];
    const NSUInteger perElement = rows * cols;
    const NSUInteger elementStride = arrayLength > 1 ? size / arrayLength : 0;

    for (NSUInteger a = 0; a < arrayLength; a++) {
        const NSUInteger elementBase = offset + a * elementStride;
        for (NSUInteger i = 0; i < perElement; i++) {
            const NSUInteger source = a * perElement + i;
            const double value = source < values.count ? values[source].doubleValue : 0.0;
            rs_write_scalar(data, rs_scalar_offset(elementBase, rows, cols, i), type, value);
        }
    }
}

// ---------------------------------------------------------------------------
// Runtime
// ---------------------------------------------------------------------------

@interface RSRuntime : NSObject
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL toggled;
@property (nonatomic, copy) NSString *presetPath;
@property (nonatomic, copy) NSString *gameDir;
@property (nonatomic, strong) NSArray<NSURL *> *shaderDirs;
@property (nonatomic, strong) NSArray<NSURL *> *textureDirs;
@property (nonatomic, strong) NSArray<RSEffect *> *effects;
@property (nonatomic, strong) NSArray<NSDictionary *> *active;   // @{ @{ @"effect": RSEffect, @"technique": NSDictionary } }
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, RSEffectGPU *> *gpu;
@property (nonatomic, strong) NSMutableArray<id<MTLTexture>> *pingPong;
@property (nonatomic) NSUInteger ppWidth;
@property (nonatomic) NSUInteger ppHeight;
@property (nonatomic) MTLPixelFormat ppFormat;
@property (nonatomic) uint64_t frame;
@property (nonatomic) uint64_t frameToken;
@property (nonatomic) double elapsed;
@property (nonatomic) double lastRandom;
@property (nonatomic) int pingPongState;
@property (nonatomic) double pendingDT;
@property (nonatomic, strong) NSMutableSet<NSString *> *logged;

// ---- Stage R2B-1: live editing / overlay state -------------------------------
// Ordered catalog of every known technique (active and disabled alike). The
// entries are the same @{ effect, technique } dictionaries used by `active`;
// `active` is always the sub-sequence of enabled entries in catalog order.
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *allTechniques;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *presetDefinitions;
@property (nonatomic, strong) NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *presetSections;
@property (nonatomic) BOOL presetDirty;
@property (nonatomic, copy) NSString *statusMessage;
@property (nonatomic) uint64_t statusUntilNs;
@property (nonatomic) uint64_t bannerStartNs;
@property (nonatomic) float emaFps;
@property (nonatomic) float emaFrameMs;
@property (nonatomic) BOOL scannedShaders;

// Stage R3B: scene depth and the DisplayDepth preview.
@property (nonatomic) BOOL depthPreview;         // DisplayDepth preview is on
@property (nonatomic) BOOL depthReversed;        // RESHADE_DEPTH_INPUT_IS_REVERSED
@property (nonatomic) BOOL depthUpsideDown;      // RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN
@property (nonatomic) BOOL depthLogarithmic;     // RESHADE_DEPTH_INPUT_IS_LOGARITHMIC
@property (nonatomic) float depthFarPlane;       // RESHADE_DEPTH_LINEARIZATION_FAR_PLANE
@property (nonatomic) NSUInteger buildWidth;     // backbuffer size the effects were compiled for
@property (nonatomic) NSUInteger buildHeight;
@property (nonatomic) BOOL depthAvailable;       // the last applied frame carried a scene depth
@property (nonatomic) NSUInteger depthWidth;
@property (nonatomic) NSUInteger depthHeight;
@property (nonatomic) NSUInteger depthSamples;
@property (nonatomic, copy) NSString *depthFormatName;
@property (nonatomic, strong) id<MTLTexture> frameDepth;        // R32Float depth for the current apply
@property (nonatomic, strong) id<MTLTexture> depthNorm;         // cached normalized copy (R32Float)
@property (nonatomic, strong) id<MTLTexture> depthWhite;        // 1x1 1.0 fallback (R32Float)
@property (nonatomic, strong) id<MTLLibrary> depthLibrary;
@property (nonatomic, strong) id<MTLRenderPipelineState> depthNormSSPSO;
@property (nonatomic, strong) id<MTLRenderPipelineState> depthNormMSPSO;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *depthPreviewPSOs;

- (BOOL)configureWithGameDir:(NSString *)gameDir presetPath:(NSString *)presetPath;
- (id<MTLTexture>)applyWithDevice:(id<MTLDevice>)device
                       commandBuf:(id<MTLCommandBuffer>)cb
                        sourceTex:(id<MTLTexture>)source
                         depthTex:(id<MTLTexture>)depthTex
                               dt:(double)dt;
- (BOOL)activeUsesDepth;
- (id<MTLTexture>)prepareDepth:(id<MTLTexture>)depthTex device:(id<MTLDevice>)device
                    commandBuf:(id<MTLCommandBuffer>)cb;
- (id<MTLLibrary>)depthShaderLibrary;
- (id<MTLRenderPipelineState>)depthNormPipelineMultisample:(BOOL)multisample;
- (id<MTLRenderPipelineState>)depthPreviewPipelineForFormat:(MTLPixelFormat)format;
- (id<MTLTexture>)depthWhiteTexture;
- (BOOL)encodeDepthPreviewTo:(id<MTLTexture>)target commandBuf:(id<MTLCommandBuffer>)cb;
- (void)recompileEffectsUsingDepth;
- (void)setDepthReversed:(BOOL)reversed upsideDown:(BOOL)upsideDown logarithmic:(BOOL)logarithmic
                farPlane:(float)farPlane;

// Live editing. All of these are called with rs_lock held.
- (void)scanAvailableShaders;
- (void)rebuildActiveFromCatalog;
- (RSEffectGPU *)gpuForEffect:(RSEffect *)effect index:(NSUInteger)index;
- (NSDictionary *)techniqueEntryNamed:(NSString *)name;
- (NSDictionary *)uniformNamed:(NSString *)uniformName effectFile:(NSString *)effectFile effect:(RSEffect **)outEffect;
- (BOOL)setUniformValue:(NSDictionary *)uniform effect:(RSEffect *)effect values:(const float[4])values components:(int)components;
- (BOOL)resetUniformValue:(NSDictionary *)uniform effect:(RSEffect *)effect;
- (BOOL)savePresetToString:(NSString **)outText error:(NSString **)outError;
- (BOOL)savePreset;
- (BOOL)createPresetNamed:(NSString *)name;
- (void)reload;
- (void)setTechniqueEntryEnabled:(NSDictionary *)entry enabled:(BOOL)enabled;
- (BOOL)moveTechniqueEntry:(NSDictionary *)entry delta:(NSInteger)delta;
- (float)bannerAlphaAtNs:(uint64_t)nowNs;
@end

typedef NS_ENUM(int, RSStage) { RSStageVertex = 0, RSStageFragment = 1 };

static RSRuntime *rs_runtime;
static pthread_mutex_t rs_lock = PTHREAD_MUTEX_INITIALIZER;
static char rs_preset_path_c[4096];

static void rs_log_once(RSRuntime *rt, NSString *message) {
    if ([rt.logged containsObject:message]) return;
    [rt.logged addObject:message];
    fprintf(stderr, "[reshade] %s\n", message.UTF8String);
}

// ---- File resolution ------------------------------------------------------

static NSURL *rs_find_file_case_insensitive(NSArray<NSURL *> *dirs, NSString *fileName, NSString *extension) {
    if (fileName.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *wanted = fileName.lastPathComponent;
    for (NSURL *dir in dirs) {
        NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:dir
                                              includingPropertiesForKeys:@[ NSURLIsRegularFileKey ]
                                                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                                            errorHandler:nil];
        NSURL *best = nil;
        for (NSURL *candidate in enumerator) {
            if (extension.length > 0 &&
                [candidate.pathExtension caseInsensitiveCompare:extension] != NSOrderedSame)
                continue;
            if ([candidate.lastPathComponent caseInsensitiveCompare:wanted] == NSOrderedSame) {
                best = candidate;
                break;
            }
        }
        if (best) return best;
    }
    return nil;
}

static NSURL *rs_resolve_path(NSString *raw, NSURL *presetDir) {
    NSString *path = rs_trim(raw);
    if (path.length == 0) return nil;
    path = [path stringByExpandingTildeInPath];
    if (![path isAbsolutePath]) {
        NSURL *candidate = [FNVReShade.rootDirectory URLByAppendingPathComponent:path];
        if ([[NSFileManager defaultManager] fileExistsAtPath:candidate.path]) return candidate;
        candidate = [presetDir URLByAppendingPathComponent:path];
        if ([[NSFileManager defaultManager] fileExistsAtPath:candidate.path]) return candidate;
        return [FNVReShade.rootDirectory URLByAppendingPathComponent:path];
    }
    return [NSURL fileURLWithPath:path];
}

// ---- Cache key ------------------------------------------------------------

static void rs_append(NSMutableData *data, NSString *string) {
    NSData *bytes = [string dataUsingEncoding:NSUTF8StringEncoding];
    if (bytes.length) [data appendData:bytes];
}

static NSString *rs_cache_key(NSURL *fxURL, NSUInteger width, NSUInteger height,
                             NSDictionary<NSString *, NSString *> *definitions,
                             NSArray<NSURL *> *shaderDirs) {
    NSMutableData *material = [NSMutableData data];
    NSData *fx = [NSData dataWithContentsOfURL:fxURL];
    if (fx) [material appendData:fx];
    rs_append(material, [NSString stringWithFormat:@"|%lux%lu|", (unsigned long)width, (unsigned long)height]);
    rs_append(material, [NSString stringWithFormat:@"|abi=%d|", rs_bridge_version ? rs_bridge_version() : 0]);

    NSArray<NSString *> *names = [definitions.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in names) {
        rs_append(material, [NSString stringWithFormat:@"%@=%@;", name, definitions[name]]);
    }

    // Header mtimes: editing a .fxh must invalidate the cached module.
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *headers = [NSMutableArray array];
    for (NSURL *dir in shaderDirs) {
        NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:dir
                                              includingPropertiesForKeys:@[ NSURLContentModificationDateKey ]
                                                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                                            errorHandler:nil];
        for (NSURL *candidate in enumerator) {
            if ([candidate.pathExtension caseInsensitiveCompare:@"fxh"] != NSOrderedSame) continue;
            NSDate *mtime = nil;
            [candidate getResourceValue:&mtime forKey:NSURLContentModificationDateKey error:NULL];
            [headers addObject:[NSString stringWithFormat:@"%@=%.0f", candidate.path,
                                                          mtime ? mtime.timeIntervalSince1970 : 0.0]];
        }
    }
    [headers sortUsingSelector:@selector(compare:)];
    for (NSString *header in headers) rs_append(material, header);

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(material.bytes, (CC_LONG)material.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// ---- Image loading --------------------------------------------------------

static id<MTLTexture> rs_load_image(id<MTLDevice> device, NSURL *url, NSUInteger levels) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!source) {
        fprintf(stderr, "[reshade] cannot open texture '%s'\n", url.path.UTF8String);
        return nil;
    }
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    if (!image) {
        fprintf(stderr, "[reshade] cannot decode texture '%s'\n", url.path.UTF8String);
        return nil;
    }
    const size_t width = CGImageGetWidth(image);
    const size_t height = CGImageGetHeight(image);

    // RGBA8, top-left origin: matches both D3D9 and Metal texture layout, so no
    // Y flip is necessary.
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, width, height, 8, width * 4, space,
                                                (CGBitmapInfo)(kCGImageAlphaPremultipliedLast |
                                                               kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(space);
    if (!context) {
        CGImageRelease(image);
        return nil;
    }
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height), image);
    CGContextRelease(context);
    CGImageRelease(image);

    // replaceRegion: needs CPU-visible storage, so upload into a staging
    // texture and blit it into the private GPU-resident one.
    id<MTLTexture> staging = rs_make_texture(device, MTLPixelFormatRGBA8Unorm, width, height,
                                             levels, MTLTextureUsageShaderRead, MTLStorageModeShared);
    if (!staging) return nil;
    [staging replaceRegion:MTLRegionMake2D(0, 0, width, height)
               mipmapLevel:0
                 withBytes:pixels.bytes
               bytesPerRow:width * 4];

    id<MTLTexture> texture = rs_make_texture(device, MTLPixelFormatRGBA8Unorm, width, height,
                                             levels, MTLTextureUsageShaderRead, MTLStorageModePrivate);
    if (!texture) return staging;

    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (cb) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (blit) {
            [blit copyFromTexture:staging sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(width, height, 1)
                        toTexture:texture destinationSlice:0 destinationLevel:0
               destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
        if (levels > 1) {
            id<MTLBlitCommandEncoder> mips = [cb blitCommandEncoder];
            if (mips) {
                [mips generateMipmapsForTexture:texture];
                [mips endEncoding];
            }
        }
        [cb commit];
        [cb waitUntilCompleted];
    }
    return texture;
}

// ---- Preset / effect loading ---------------------------------------------

static NSDictionary *rs_compile_effect_json(NSURL *fxURL, NSURL *presetDir,
                                           NSUInteger width, NSUInteger height,
                                           NSDictionary<NSString *, NSString *> *definitions,
                                           NSArray<NSURL *> *shaderDirs) {
    if (!rs_bridge_available()) return nil;

    NSString *key = rs_cache_key(fxURL, width, height, definitions, shaderDirs);
    NSURL *cacheDir = FNVReShade.cacheDirectory;
    [[NSFileManager defaultManager] createDirectoryAtURL:cacheDir withIntermediateDirectories:YES
                                               attributes:nil error:NULL];
    NSURL *cacheFile = [cacheDir URLByAppendingPathComponent:[key stringByAppendingPathExtension:@"json"]];

    NSData *cached = [NSData dataWithContentsOfURL:cacheFile];
    if (cached) {
        id object = [NSJSONSerialization JSONObjectWithData:cached options:0 error:NULL];
        if ([object isKindOfClass:[NSDictionary class]]) return (NSDictionary *)object;
    }

    NSMutableDictionary<NSString *, NSString *> *macros = [NSMutableDictionary dictionaryWithDictionary:definitions];
    macros[@"BUFFER_WIDTH"] = [NSString stringWithFormat:@"%lu", (unsigned long)width];
    macros[@"BUFFER_HEIGHT"] = [NSString stringWithFormat:@"%lu", (unsigned long)height];
    macros[@"BUFFER_RCP_WIDTH"] = [NSString stringWithFormat:@"(1.0 / %lu.0)", (unsigned long)width];
    macros[@"BUFFER_RCP_HEIGHT"] = [NSString stringWithFormat:@"(1.0 / %lu.0)", (unsigned long)height];

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableArray<NSString *> *values = [NSMutableArray array];
    for (NSString *name in [macros.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [names addObject:name];
        [values addObject:macros[name]];
    }

    NSUInteger macroCount = names.count;
    const char **namePtrs = calloc(macroCount ? macroCount : 1, sizeof(char *));
    const char **valuePtrs = calloc(macroCount ? macroCount : 1, sizeof(char *));
    for (NSUInteger i = 0; i < macroCount; i++) {
        namePtrs[i] = [names[i] UTF8String];
        valuePtrs[i] = [values[i] UTF8String];
    }

    NSMutableArray<NSURL *> *includeDirs = [NSMutableArray arrayWithArray:shaderDirs];
    if (presetDir) [includeDirs addObject:presetDir];
    const char **dirPtrs = calloc(includeDirs.count ? includeDirs.count : 1, sizeof(char *));
    for (NSUInteger i = 0; i < includeDirs.count; i++) dirPtrs[i] = [includeDirs[i].path fileSystemRepresentation];

    FNVReShadeCompileResult *result = rs_compile(fxURL.path.fileSystemRepresentation,
                                                dirPtrs, (int)includeDirs.count,
                                                namePtrs, valuePtrs, (int)macroCount);
    free(namePtrs);
    free(valuePtrs);
    free(dirPtrs);

    if (!result) {
        fprintf(stderr, "[reshade] compiler returned no result for %s\n", fxURL.path.UTF8String);
        return nil;
    }

    NSDictionary *json = nil;
    if (result->ok == 1 && result->json) {
        NSData *data = [NSData dataWithBytes:result->json length:strlen(result->json)];
        id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if ([object isKindOfClass:[NSDictionary class]]) json = (NSDictionary *)object;
    }
    if (!json) {
        const char *errors = result->errors ? result->errors : "unknown compiler error";
        fprintf(stderr, "[reshade] compiling %s failed:\n%s\n", fxURL.lastPathComponent.UTF8String, errors);
        rs_free_result(result);
        return nil;
    }
    if (result->errors && result->errors[0]) {
        fprintf(stderr, "[reshade] %s: %s\n", fxURL.lastPathComponent.UTF8String, result->errors);
    }
    rs_free_result(result);

    NSData *encoded = [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL];
    if (encoded && ![encoded writeToURL:cacheFile atomically:YES]) {
        fprintf(stderr, "[reshade] could not write cache file %s\n", cacheFile.path.UTF8String);
    }
    return json;
}

// Does the given .fx text declare the technique (cheap pre-check for bare names)?
static BOOL rs_fx_mentions_technique(NSURL *fxURL, NSString *technique) {
    NSString *text = [NSString stringWithContentsOfURL:fxURL encoding:NSUTF8StringEncoding error:NULL];
    if (!text) return NO;
    NSString *needle = [NSString stringWithFormat:@"technique %@", technique];
    NSRange range = [text rangeOfString:needle options:NSCaseInsensitiveSearch];
    if (range.location != NSNotFound) return YES;
    needle = [NSString stringWithFormat:@"technique%@", technique];
    return [text rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static NSArray<NSURL *> *rs_all_fx_files(NSArray<NSURL *> *dirs) {
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSURL *dir in dirs) {
        NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:dir
                                              includingPropertiesForKeys:@[ NSURLIsRegularFileKey ]
                                                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                                            errorHandler:nil];
        NSMutableArray<NSURL *> *found = [NSMutableArray array];
        for (NSURL *candidate in enumerator) {
            if ([candidate.pathExtension caseInsensitiveCompare:@"fx"] == NSOrderedSame) [found addObject:candidate];
        }
        [found sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
            return [a.path caseInsensitiveCompare:b.path];
        }];
        [files addObjectsFromArray:found];
    }
    return files;
}

@implementation RSRuntime

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _toggled = YES;
    _gpu = [NSMutableDictionary dictionary];
    _pingPong = [NSMutableArray array];
    _effects = @[];
    _active = @[];
    _allTechniques = [NSMutableArray array];
    _shaderDirs = @[];
    _textureDirs = @[];
    _logged = [NSMutableSet set];
    _presetPath = @"";
    _presetDefinitions = @{};
    _presetSections = @{};
    _statusMessage = @"";
    _depthFarPlane = 1000.0f;
    _depthPreviewPSOs = [NSMutableDictionary dictionary];
    return self;
}

- (void)dealloc {
    _pingPong = nil;
    _gpu = nil;
}

- (void)clearGPU {
    [self.gpu removeAllObjects];
    [self.pingPong removeAllObjects];
    self.device = nil;
    self.ppWidth = self.ppHeight = 0;
    self.ppFormat = MTLPixelFormatInvalid;
    // Scene depth objects are device-bound as well.
    self.frameDepth = nil;
    self.depthNorm = nil;
    self.depthWhite = nil;
    self.depthLibrary = nil;
    self.depthNormSSPSO = nil;
    self.depthNormMSPSO = nil;
    [self.depthPreviewPSOs removeAllObjects];
    self.depthAvailable = NO;
}

- (BOOL)configureWithGameDir:(NSString *)gameDir presetPath:(NSString *)presetPath {
    [self clearGPU];
    self.enabled = NO;
    self.effects = @[];
    self.active = @[];
    self.allTechniques = [NSMutableArray array];
    self.presetPath = presetPath ?: @"";
    self.gameDir = gameDir ?: @"";
    self.presetDirty = NO;
    self.presetDefinitions = @{};
    self.presetSections = @{};
    self.scannedShaders = NO;
    self.depthReversed = NO;
    self.depthUpsideDown = NO;
    self.depthLogarithmic = NO;
    self.depthFarPlane = 1000.0f;

    // The shader/texture layout is fixed even without a preset so the overlay's
    // scanner (and a later preset switch) can use it.
    NSMutableArray<NSURL *> *shaderDirs = [NSMutableArray arrayWithObject:FNVReShade.shadersDirectory];
    NSMutableArray<NSURL *> *textureDirs = [NSMutableArray arrayWithObject:FNVReShade.texturesDirectory];
    self.shaderDirs = shaderDirs;
    self.textureDirs = textureDirs;

    // Probe the bridge unconditionally: the overlay (Shift+F2) must work even
    // when the game was launched with ReShade = Off.
    if (!rs_bridge_available()) {
        fprintf(stderr, "[reshade] configure: compiler unavailable, effects off\n");
        return NO;
    }
    if (presetPath.length == 0) {
        fprintf(stderr, "[reshade] configure: no preset selected (overlay available: %d)\n",
                rs_overlay_available);
        return NO;
    }
    NSURL *presetURL = [NSURL fileURLWithPath:presetPath];
    RSPreset *preset = rs_parse_preset(presetPath);
    if (!preset) return NO;
    self.presetDefinitions = preset.definitions;
    self.presetSections = preset.sections;

    // Scene depth options come from the preset's PreprocessorDefinitions (ReShade defaults).
    NSDictionary<NSString *, NSString *> *defs = preset.definitions;
    self.depthReversed = [defs[@"RESHADE_DEPTH_INPUT_IS_REVERSED"] integerValue] != 0;
    self.depthUpsideDown = [defs[@"RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN"] integerValue] != 0;
    self.depthLogarithmic = [defs[@"RESHADE_DEPTH_INPUT_IS_LOGARITHMIC"] integerValue] != 0;
    const float farPlane = [defs[@"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE"] floatValue];
    self.depthFarPlane = farPlane > 0.0f ? farPlane : 1000.0f;

    NSURL *presetDir = presetURL.URLByDeletingLastPathComponent;
    for (NSString *raw in preset.effectSearchPaths) {
        NSURL *dir = rs_resolve_path(raw, presetDir);
        if (dir) [shaderDirs addObject:dir];
    }
    for (NSString *raw in preset.textureSearchPaths) {
        NSURL *dir = rs_resolve_path(raw, presetDir);
        if (dir) [textureDirs addObject:dir];
    }
    self.shaderDirs = shaderDirs;
    self.textureDirs = textureDirs;

    NSUInteger width = 0, height = 0;
    // Backbuffer size comes from the preset when it pins one, else a sane default.
    // (The compiled module only depends on the size through BUFFER_* macros.)
    NSString *pinned = preset.definitions[@"BUFFER_WIDTH"];
    if (pinned) width = (NSUInteger)pinned.integerValue;
    pinned = preset.definitions[@"BUFFER_HEIGHT"];
    if (pinned) height = (NSUInteger)pinned.integerValue;
    if (width == 0 || height == 0) {
        width = 1920;
        height = 1080;
    }
    self.ppWidth = width;
    self.ppHeight = height;
    self.ppFormat = MTLPixelFormatBGRA8Unorm;
    self.buildWidth = width;
    self.buildHeight = height;

    // 1) Effects explicitly referenced as "Technique@Effect.fx".
    NSMutableArray<NSURL *> *fxFiles = [NSMutableArray array];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];
    NSMutableArray<NSString *> *bare = [NSMutableArray array];
    for (NSString *entry in preset.techniques) {
        NSRange at = [entry rangeOfString:@"@" options:NSBackwardsSearch];
        if (at.location == NSNotFound) {
            [bare addObject:entry];
            continue;
        }
        NSString *technique = rs_trim([entry substringToIndex:at.location]);
        NSString *file = rs_trim([entry substringFromIndex:at.location + 1]);
        NSURL *fxURL = rs_find_file_case_insensitive(shaderDirs, file, @"fx");
        if (!fxURL) {
            fprintf(stderr, "[reshade] effect '%s' for technique '%s' was not found\n",
                    file.UTF8String, technique.UTF8String);
            continue;
        }
        if (![seenPaths containsObject:fxURL.path]) {
            [seenPaths addObject:fxURL.path];
            [fxFiles addObject:fxURL];
        }

    }

    // 2) Effects are compiled first so bare technique names can be resolved.
    NSMutableArray<RSEffect *> *effects = [NSMutableArray array];
    NSMutableDictionary<NSString *, RSEffect *> *byFileName = [NSMutableDictionary dictionary];

    NSMutableSet<NSString *> *loadedPaths = [NSMutableSet set];
    void (^loadEffect)(NSURL *) = ^(NSURL *fxURL) {
        if ([loadedPaths containsObject:fxURL.path]) return;
        [loadedPaths addObject:fxURL.path];
        NSMutableDictionary *overrides = [NSMutableDictionary dictionaryWithDictionary:preset.sections[fxURL.lastPathComponent.lowercaseString] ?: @{}];
        NSDictionary *json = rs_compile_effect_json(fxURL, presetDir, width, height,
                                                    preset.definitions, shaderDirs);
        if (!json) return;
        RSEffect *effect = [[RSEffect alloc] initWithURL:fxURL json:json overrides:overrides];
        [effects addObject:effect];
        byFileName[effect.fileName] = effect;
        [fxFiles addObject:fxURL];
    };

    for (NSURL *fxURL in [fxFiles copy]) loadEffect(fxURL);

    if (bare.count > 0) {
        NSArray<NSURL *> *available = rs_all_fx_files(shaderDirs);
        NSMutableArray<NSString *> *unresolved = [NSMutableArray arrayWithArray:bare];
        for (NSString *technique in bare) {
            BOOL covered = NO;
            for (RSEffect *effect in effects) {
                for (NSDictionary *tech in effect.techniques) {
                    if ([tech[@"name"] caseInsensitiveCompare:technique] == NSOrderedSame) covered = YES;
                }
            }
            if (covered) continue;
            for (NSURL *candidate in available) {
                if ([seenPaths containsObject:candidate.path]) continue;
                if (!rs_fx_mentions_technique(candidate, technique)) continue;
                loadEffect(candidate);
                [unresolved removeObject:technique];
                break;
            }
        }
        // Still unresolved: fall back to compiling everything in the search path.
        for (NSString *technique in [unresolved copy]) {
            for (NSURL *candidate in available) {
                if ([seenPaths containsObject:candidate.path]) continue;
                loadEffect(candidate);
                BOOL covered = NO;
                for (RSEffect *effect in effects) {
                    for (NSDictionary *tech in effect.techniques) {
                        if ([tech[@"name"] caseInsensitiveCompare:technique] == NSOrderedSame) covered = YES;
                    }
                }
                if (covered) break;
            }
        }
    }

    // 3) No Techniques list: every technique of every loaded effect is active.
    NSMutableArray<NSDictionary *> *active = [NSMutableArray array];
    if (preset.techniques.count == 0) {
        NSArray<NSURL *> *available = rs_all_fx_files(shaderDirs);
        for (NSURL *candidate in available) loadEffect(candidate);
    }
    if (preset.techniques.count == 0) {
        for (RSEffect *effect in effects) {
            for (NSDictionary *technique in effect.techniques) {
                [active addObject:@{ @"effect": effect, @"technique": technique }];
            }
        }
    } else {
        for (NSString *entry in preset.techniques) {
            NSRange at = [entry rangeOfString:@"@" options:NSBackwardsSearch];
            NSString *technique = at.location == NSNotFound ? entry : rs_trim([entry substringToIndex:at.location]);
            RSEffect *preferred = nil;
            if (at.location != NSNotFound) {
                NSString *file = rs_trim([entry substringFromIndex:at.location + 1]).lastPathComponent.lowercaseString;
                preferred = byFileName[file];
            }
            NSDictionary *match = nil;
            RSEffect *matchEffect = nil;
            if (preferred) {
                for (NSDictionary *candidate in preferred.techniques) {
                    if ([candidate[@"name"] caseInsensitiveCompare:technique] == NSOrderedSame) {
                        match = candidate;
                        matchEffect = preferred;
                        break;
                    }
                }
            }
            if (!match) {
                for (RSEffect *effect in effects) {
                    for (NSDictionary *candidate in effect.techniques) {
                        if ([candidate[@"name"] caseInsensitiveCompare:technique] == NSOrderedSame) {
                            match = candidate;
                            matchEffect = effect;
                            break;
                        }
                    }
                    if (match) break;
                }
            }
            if (!match) {
                fprintf(stderr, "[reshade] technique '%s' was not found in any loaded effect\n",
                        technique.UTF8String);
                continue;
            }
            [active addObject:@{ @"effect": matchEffect, @"technique": match }];
        }
    }

    // 4) TechniqueSorting decides the final execution order; anything not
    //    listed keeps its declaration order and is appended at the end.
    if (preset.techniqueSorting.count > 0 && active.count > 1) {
        NSMutableArray<NSDictionary *> *ordered = [NSMutableArray array];
        NSMutableArray<NSDictionary *> *remaining = [NSMutableArray arrayWithArray:active];
        for (NSString *raw in preset.techniqueSorting) {
            NSRange at = [raw rangeOfString:@"@" options:NSBackwardsSearch];
            NSString *name = at.location == NSNotFound ? raw : rs_trim([raw substringToIndex:at.location]);
            for (NSUInteger i = 0; i < remaining.count; i++) {
                NSDictionary *tech = remaining[i][@"technique"];
                if ([tech[@"name"] caseInsensitiveCompare:name] == NSOrderedSame) {
                    [ordered addObject:remaining[i]];
                    [remaining removeObjectAtIndex:i];
                    break;
                }
            }
        }
        [ordered addObjectsFromArray:remaining];
        active = ordered;
    }

    self.effects = effects;
    self.active = active;

    // Catalog: active techniques first (in execution order), then every other
    // technique of the loaded effects (disabled, declaration order) so they can
    // be switched on from the overlay without a reload.
    NSMutableArray<NSDictionary *> *catalog = [NSMutableArray array];
    NSMutableSet<NSString *> *listed = [NSMutableSet set];
    for (NSDictionary *entry in active) {
        RSEffect *effect = entry[@"effect"];
        NSDictionary *technique = entry[@"technique"];
        [listed addObject:[NSString stringWithFormat:@"%p|%@", effect, technique[@"name"]]];
        NSMutableDictionary *marked = [entry mutableCopy];
        marked[@"enabled"] = @YES;
        [catalog addObject:[marked copy]];
    }
    for (RSEffect *effect in effects) {
        for (NSDictionary *technique in effect.techniques) {
            NSString *key = [NSString stringWithFormat:@"%p|%@", effect, technique[@"name"]];
            if ([listed containsObject:key]) continue;
            [listed addObject:key];
            [catalog addObject:@{ @"effect": effect, @"technique": technique }];
        }
    }
    self.allTechniques = catalog;

    [self rebuildActiveFromCatalog];

    fprintf(stderr, "[reshade] preset '%s': %lu effect(s), %lu active technique(s), %lu in catalog%s\n",
            presetPath.lastPathComponent.UTF8String, (unsigned long)effects.count,
            (unsigned long)self.active.count, (unsigned long)catalog.count, self.enabled ? "" : " (disabled)");

    if (self.enabled) {
        // 4 s startup banner: 3 s at full alpha, then a 1 s fade.
        self.bannerStartNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    }
    return self.enabled;
}

#pragma mark - Live editing

// `active` is derived from the catalog so edits always keep a consistent order.
- (void)rebuildActiveFromCatalog {
    NSMutableArray<NSDictionary *> *active = [NSMutableArray array];
    for (NSDictionary *entry in self.allTechniques) {
        if ([entry[@"enabled"] boolValue]) [active addObject:entry];
    }
    self.active = active;
    self.enabled = active.count > 0 && self.effects.count > 0;
}

- (float)bannerAlphaAtNs:(uint64_t)nowNs {
    if (self.bannerStartNs == 0) return 0.0f;
    const double elapsed = (double)(nowNs - self.bannerStartNs) / 1e9;
    if (elapsed < 3.0) return 1.0f;
    if (elapsed < 4.0) return (float)(4.0 - elapsed);
    return 0.0f;
}

- (NSDictionary *)techniqueEntryNamed:(NSString *)name {
    if (name.length == 0) return nil;
    for (NSDictionary *entry in self.allTechniques) {
        NSDictionary *technique = entry[@"technique"];
        if ([technique[@"name"] caseInsensitiveCompare:name] == NSOrderedSame) return entry;
    }
    return nil;
}

// Resolves a preset-style uniform reference. effectFile may be nil/empty.
- (NSDictionary *)uniformNamed:(NSString *)uniformName effectFile:(NSString *)effectFile
                        effect:(RSEffect **)outEffect {
    if (uniformName.length == 0) return nil;
    NSArray<RSEffect *> *candidates = self.effects;
    if (effectFile.length > 0) {
        NSString *wanted = effectFile.lastPathComponent.lowercaseString;
        NSMutableArray<RSEffect *> *filtered = [NSMutableArray array];
        for (RSEffect *effect in self.effects) {
            if ([effect.fileName caseInsensitiveCompare:wanted] == NSOrderedSame ||
                [effect.url.lastPathComponent caseInsensitiveCompare:wanted] == NSOrderedSame) {
                [filtered addObject:effect];
            }
        }
        if (filtered.count == 0) return nil;
        candidates = filtered;
    }
    for (RSEffect *effect in candidates) {
        for (NSDictionary *uniform in effect.uniforms) {
            NSString *unique = uniform[@"name"];
            if (![unique isKindOfClass:[NSString class]]) continue;
            if ([unique caseInsensitiveCompare:uniformName] == NSOrderedSame) {
                if (outEffect) *outEffect = effect;
                return uniform;
            }
            // ReShade writes the plain variable name; the reflection keeps the
            // mangled one (V__Name / namespace__Name).
            if ([unique hasPrefix:@"V__"] && [[unique substringFromIndex:3] caseInsensitiveCompare:uniformName] == NSOrderedSame) {
                if (outEffect) *outEffect = effect;
                return uniform;
            }
            NSRange last = [unique rangeOfString:@"__" options:NSBackwardsSearch];
            if (last.location != NSNotFound &&
                [[unique substringFromIndex:NSMaxRange(last)] caseInsensitiveCompare:uniformName] == NSOrderedSame) {
                if (outEffect) *outEffect = effect;
                return uniform;
            }
        }
    }
    return nil;
}

// Re-packs the static part of the uniform block: defaults, then overrides, into
// gpu.uniformBase (the per-frame dynamic sources are layered on top in
// updateUniforms). No shader work involved.
- (void)repackUniformBase:(RSEffectGPU *)gpu effect:(RSEffect *)effect {
    if (!gpu.uniformBase) return;
    NSMutableData *base = [NSMutableData dataWithLength:gpu.uniformBase.length];
    for (NSDictionary *uniform in effect.uniforms) {
        NSArray<NSNumber *> *values = uniform[@"default"];
        if (![values isKindOfClass:[NSArray class]]) values = @[];
        rs_store_uniform(base, uniform, values);
    }
    for (NSDictionary *uniform in effect.uniforms) {
        NSString *raw = [effect overrideForUniform:uniform];
        if (!raw) continue;
        NSArray<NSNumber *> *values = rs_parse_numbers(raw);
        if (values.count == 0) continue;
        rs_store_uniform(base, uniform, values);
    }
    gpu.uniformBase = base;
    gpu.uniformData = [base mutableCopy];
    gpu.uniformsFrame = 0;   // force the dynamic refresh on the next frame
}

- (BOOL)setUniformValue:(NSDictionary *)uniform effect:(RSEffect *)effect values:(const float[4])values components:(int)components {
    NSString *unique = uniform[@"name"];
    if (![unique isKindOfClass:[NSString class]] || components < 1) return NO;
    const int count = MIN(components, 4);
    NSString *type = uniform[@"type"];
    NSMutableArray<NSNumber *> *numbers = [NSMutableArray array];
    for (int i = 0; i < count; i++) [numbers addObject:@(values[i])];

    // Store in ReShade's textual form so the saved preset round-trips:
    //   float  -> "0.5, 0.25, 1.0"   int/uint/bool -> plain integers
    NSMutableString *raw = [NSMutableString string];
    if ([type isEqualToString:@"int"] || [type isEqualToString:@"uint"] || [type isEqualToString:@"bool"]) {
        for (NSNumber *n in numbers) {
            if (raw.length) [raw appendString:@", "];
            [raw appendFormat:@"%lld", (long long)llround(n.doubleValue)];
        }
    } else {
        for (NSNumber *n in numbers) {
            if (raw.length) [raw appendString:@", "];
            [raw appendFormat:@"%@", rs_format_float(n.floatValue)];
        }
    }
    effect.overrides[unique] = raw;
    self.presetDirty = YES;

    // Push into the already-allocated GPU block (zero recompilation). When the
    // GPU state does not exist yet the next frame builds it from overrides.
    const NSUInteger effectIndex = [self.effects indexOfObjectIdenticalTo:effect];
    if (effectIndex != NSNotFound) {
        RSEffectGPU *gpu = self.gpu[@(effectIndex)];
        if (gpu) [self repackUniformBase:gpu effect:effect];
    }
    return YES;
}

- (BOOL)resetUniformValue:(NSDictionary *)uniform effect:(RSEffect *)effect {
    NSString *unique = uniform[@"name"];
    if (![unique isKindOfClass:[NSString class]]) return NO;
    // Remove every textual alias the preset may have used for this uniform.
    BOOL removed = (effect.overrides[unique] != nil);
    [effect.overrides removeObjectForKey:unique];
    if ([unique hasPrefix:@"V__"]) {
        removed |= (effect.overrides[[unique substringFromIndex:3]] != nil);
        [effect.overrides removeObjectForKey:[unique substringFromIndex:3]];
    }
    NSRange last = [unique rangeOfString:@"__" options:NSBackwardsSearch];
    if (last.location != NSNotFound) {
        NSString *tail = [unique substringFromIndex:NSMaxRange(last)];
        removed |= (effect.overrides[tail] != nil);
        [effect.overrides removeObjectForKey:tail];
    }
    if (removed) self.presetDirty = YES;

    const NSUInteger effectIndex = [self.effects indexOfObjectIdenticalTo:effect];
    if (effectIndex != NSNotFound) {
        RSEffectGPU *gpu = self.gpu[@(effectIndex)];
        if (gpu) [self repackUniformBase:gpu effect:effect];
    }
    return YES;
}

// Compiles every .fx in shaderDirs that is not loaded yet (disk cache makes
// this cheap after the first time) and appends its techniques to the catalog
// as disabled entries.
- (void)scanAvailableShaders {
    if (!rs_bridge_available()) return;
    self.scannedShaders = YES;
    if (self.shaderDirs.count == 0) self.shaderDirs = @[ FNVReShade.shadersDirectory ];
    if (self.textureDirs.count == 0) self.textureDirs = @[ FNVReShade.texturesDirectory ];

    NSMutableSet<NSString *> *loaded = [NSMutableSet set];
    for (RSEffect *effect in self.effects) [loaded addObject:effect.url.path];

    const NSUInteger width = self.ppWidth ?: 1920;
    const NSUInteger height = self.ppHeight ?: 1080;
    NSURL *presetDir = self.presetPath.length > 0
        ? [NSURL fileURLWithPath:self.presetPath].URLByDeletingLastPathComponent : nil;
    NSMutableDictionary<NSString *, NSString *> *definitions =
        [NSMutableDictionary dictionaryWithDictionary:self.presetDefinitions];
    if (width > 0) definitions[@"BUFFER_WIDTH"] = [NSString stringWithFormat:@"%lu", (unsigned long)width];
    if (height > 0) definitions[@"BUFFER_HEIGHT"] = [NSString stringWithFormat:@"%lu", (unsigned long)height];

    NSMutableArray<RSEffect *> *effects = [NSMutableArray arrayWithArray:self.effects];
    NSMutableArray<NSDictionary *> *catalog = [NSMutableArray arrayWithArray:self.allTechniques];
    for (NSURL *fxURL in rs_all_fx_files(self.shaderDirs)) {
        if ([loaded containsObject:fxURL.path]) continue;
        [loaded addObject:fxURL.path];
        NSDictionary *json = rs_compile_effect_json(fxURL, presetDir, width, height, definitions, self.shaderDirs);
        if (!json) continue;
        NSDictionary *overrides = self.presetSections[fxURL.lastPathComponent.lowercaseString] ?: @{};
        RSEffect *effect = [[RSEffect alloc] initWithURL:fxURL json:json overrides:overrides];
        [effects addObject:effect];
        for (NSDictionary *technique in effect.techniques) {
            [catalog addObject:@{ @"effect": effect, @"technique": technique, @"enabled": @NO }];
        }
    }
    self.effects = effects;
    self.allTechniques = catalog;
    [self rebuildActiveFromCatalog];
}

- (void)reload {
    [self configureWithGameDir:self.gameDir presetPath:self.presetPath];
    if (self.scannedShaders) [self scanAvailableShaders];
}

- (void)setTechniqueEntryEnabled:(NSDictionary *)entry enabled:(BOOL)enabled {
    NSUInteger index = [self.allTechniques indexOfObjectPassingTest:
        ^BOOL(NSDictionary *candidate, NSUInteger idx, BOOL *stop) {
            (void)idx; (void)stop;
            return candidate[@"effect"] == entry[@"effect"] && candidate[@"technique"] == entry[@"technique"];
        }];
    if (index == NSNotFound) return;
    NSMutableDictionary *mutable = [self.allTechniques[index] mutableCopy];
    mutable[@"enabled"] = @(enabled);
    self.allTechniques[index] = [mutable copy];
    [self rebuildActiveFromCatalog];
    self.presetDirty = YES;
}

- (BOOL)moveTechniqueEntry:(NSDictionary *)entry delta:(NSInteger)delta {
    NSUInteger index = [self.allTechniques indexOfObjectPassingTest:
        ^BOOL(NSDictionary *candidate, NSUInteger idx, BOOL *stop) {
            (void)idx; (void)stop;
            return candidate[@"effect"] == entry[@"effect"] && candidate[@"technique"] == entry[@"technique"];
        }];
    if (index == NSNotFound) return NO;
    NSInteger target = (NSInteger)index + delta;
    if (target < 0 || target >= (NSInteger)self.allTechniques.count) return NO;
    NSDictionary *moving = self.allTechniques[index];
    [self.allTechniques removeObjectAtIndex:index];
    [self.allTechniques insertObject:moving atIndex:(NSUInteger)target];
    [self rebuildActiveFromCatalog];
    self.presetDirty = YES;
    return YES;
}

// ---- Overlay reflection helpers ------------------------------------------

static FNVReShadeUniformType rs_uniform_type(id value) {
    if (![value isKindOfClass:[NSString class]]) return FNV_RS_UNIFORM_FLOAT;
    NSString *type = value;
    if ([type isEqualToString:@"bool"]) return FNV_RS_UNIFORM_BOOL;
    if ([type isEqualToString:@"int"]) return FNV_RS_UNIFORM_INT;
    if ([type isEqualToString:@"uint"]) return FNV_RS_UNIFORM_UINT;
    return FNV_RS_UNIFORM_FLOAT;
}

static FNVReShadeUIType rs_ui_type(id value) {
    if (![value isKindOfClass:[NSString class]]) return FNV_RS_UI_DRAG;
    NSString *ui = value;
    if ([ui isEqualToString:@"slider"]) return FNV_RS_UI_SLIDER;
    if ([ui isEqualToString:@"color"]) return FNV_RS_UI_COLOR;
    if ([ui isEqualToString:@"combo"]) return FNV_RS_UI_COMBO;
    if ([ui isEqualToString:@"radio"]) return FNV_RS_UI_RADIO;
    if ([ui isEqualToString:@"input"]) return FNV_RS_UI_INPUT;
    if ([ui isEqualToString:@"bool"]) return FNV_RS_UI_BOOL;
    return FNV_RS_UI_DRAG;
}

static int rs_uniform_components(NSDictionary *uniform) {
    const NSInteger rows = MAX((NSInteger)1, [uniform[@"rows"] integerValue]);
    const NSInteger cols = MAX((NSInteger)1, [uniform[@"cols"] integerValue]);
    return (int)MIN((NSInteger)4, rows * cols);
}

// ReShade-compatible .ini: Techniques= (enabled, in execution order),
// TechniqueSorting= (the whole catalog order), PreprocessorDefinitions= and one
// [Effect.fx] section per effect that carries modified uniforms.
- (BOOL)savePresetToString:(NSString **)outText error:(NSString **)outError {
    NSMutableArray<NSString *> *techniques = [NSMutableArray array];
    NSMutableArray<NSString *> *sorting = [NSMutableArray array];
    for (NSDictionary *entry in self.allTechniques) {
        RSEffect *effect = entry[@"effect"];
        NSDictionary *technique = entry[@"technique"];
        NSString *name = technique[@"name"];
        if (name.length == 0) continue;
        NSString *qualified = [NSString stringWithFormat:@"%@%@", name, effect.fileName.length > 0
            ? [NSString stringWithFormat:@"@%@", effect.displayName ?: effect.fileName] : @""];
        [sorting addObject:qualified];
        if ([entry[@"enabled"] boolValue]) [techniques addObject:qualified];
    }

    NSMutableString *text = [NSMutableString string];
    [text appendString:@"// Written by MacBeth's native ReShade runtime\n"];
    if (techniques.count > 0) {
        [text appendFormat:@"Techniques=%@\n", [techniques componentsJoinedByString:@","]];
    }
    if (sorting.count > 0) {
        [text appendFormat:@"TechniqueSorting=%@\n", [sorting componentsJoinedByString:@","]];
    }
    NSMutableArray<NSString *> *definitions = [NSMutableArray array];
    NSArray<NSString *> *names = self.presetDefinitions.allKeys
        ? [self.presetDefinitions.allKeys sortedArrayUsingSelector:@selector(compare:)] : @[];
    for (NSString *name in names) {
        NSString *value = self.presetDefinitions[name];
        [definitions addObject:value.length > 0 ? [NSString stringWithFormat:@"%@=%@", name, value] : name];
    }
    if (definitions.count > 0) {
        [text appendFormat:@"PreprocessorDefinitions=%@\n", [definitions componentsJoinedByString:@","]];
    }

    NSMutableArray<RSEffect *> *orderedEffects = [NSMutableArray array];
    for (NSDictionary *entry in self.allTechniques) {
        RSEffect *effect = entry[@"effect"];
        if (effect.overrides.count > 0 && ![orderedEffects containsObject:effect]) [orderedEffects addObject:effect];
    }
    for (RSEffect *effect in self.effects) {
        if (effect.overrides.count > 0 && ![orderedEffects containsObject:effect]) [orderedEffects addObject:effect];
    }
    for (RSEffect *effect in orderedEffects) {
        [text appendFormat:@"\n[%@]\n", effect.displayName ?: effect.fileName];
        for (NSString *key in [effect.overrides.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            // Strip the V__ mangling: ReShade presets use the plain variable name.
            NSString *name = key;
            if ([name hasPrefix:@"V__"]) name = [name substringFromIndex:3];
            [text appendFormat:@"%@=%@\n", name, effect.overrides[key]];
        }
    }

    if (outText) *outText = text;
    return YES;
}

- (NSURL *)defaultPresetURL {
    NSURL *dir = [FNVReShade presetsDirectoryForGameDir:self.gameDir];
    return [dir URLByAppendingPathComponent:@"Default.ini"];
}

- (BOOL)savePreset {
    NSString *text = nil;
    NSString *error = nil;
    if (![self savePresetToString:&text error:&error]) {
        self.statusMessage = [NSString stringWithFormat:@"Save failed: %@", error ?: @"unknown error"];
        self.statusUntilNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 4ull * NSEC_PER_SEC;
        return NO;
    }
    NSString *path = self.presetPath.length > 0 ? self.presetPath : self.defaultPresetURL.path;
    NSError *nsError = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
     withIntermediateDirectories:YES attributes:nil error:NULL];
    if (![text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&nsError]) {
        self.statusMessage = [NSString stringWithFormat:@"Save failed: %@", nsError.localizedDescription ?: @"unknown error"];
        self.statusUntilNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 4ull * NSEC_PER_SEC;
        return NO;
    }
    if (self.presetPath.length == 0) {
        self.presetPath = path;
        snprintf(rs_preset_path_c, sizeof rs_preset_path_c, "%s", path.fileSystemRepresentation);
    }
    self.presetDirty = NO;
    self.statusMessage = [NSString stringWithFormat:@"Saved %@", path.lastPathComponent];
    self.statusUntilNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 3ull * NSEC_PER_SEC;
    return YES;
}

- (BOOL)createPresetNamed:(NSString *)name {
    NSMutableString *clean = [NSMutableString string];
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (c == '/' || c == '\\' || c == ':' || c < 0x20) c = '_';
        [clean appendFormat:@"%C", c];
    }
    NSString *trimmed = [rs_trim(clean) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) trimmed = @"New Preset";
    if ([trimmed.pathExtension caseInsensitiveCompare:@"ini"] != NSOrderedSame) trimmed = [trimmed stringByAppendingPathExtension:@"ini"];
    NSURL *url = [[FNVReShade presetsDirectoryForGameDir:self.gameDir] URLByAppendingPathComponent:trimmed];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *body = @"// Written by MacBeth's native ReShade runtime\nTechniques=\nTechniqueSorting=\n";
    if (![body writeToFile:url.path atomically:YES encoding:NSUTF8StringEncoding error:NULL]) {
        self.statusMessage = @"Could not create preset";
        self.statusUntilNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 4ull * NSEC_PER_SEC;
        return NO;
    }
    self.presetPath = url.path;
    snprintf(rs_preset_path_c, sizeof rs_preset_path_c, "%s", url.path.fileSystemRepresentation);
    [self configureWithGameDir:self.gameDir presetPath:url.path];
    self.statusMessage = [NSString stringWithFormat:@"Created %@", trimmed];
    self.statusUntilNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 3ull * NSEC_PER_SEC;
    return YES;
}

// ---- GPU state -----------------------------------------------------------

- (void)bindDevice:(id<MTLDevice>)device {
    if (self.device == device) return;
    [self clearGPU];
    self.device = device;
}

- (RSEffectGPU *)gpuForEffect:(RSEffect *)effect index:(NSUInteger)index {
    NSNumber *key = @(index);
    RSEffectGPU *gpu = self.gpu[key];
    if (gpu) return gpu;
    gpu = [RSEffectGPU new];
    gpu.functions = [NSMutableDictionary dictionary];
    gpu.pipelines = [NSMutableDictionary dictionary];
    gpu.textures = [NSMutableDictionary dictionary];
    gpu.samplers = [NSMutableDictionary dictionary];

    // MSL aligns a constant buffer struct to its largest member (at most 16
    // bytes), while the reflection reports ReShade's tight packing. Round the
    // uploaded length up so Metal's argument validation stays happy.
    const NSUInteger reflected = (NSUInteger)[effect.json[@"total_uniform_size"] unsignedIntValue];
    const NSUInteger total = ((reflected + 15u) & ~(NSUInteger)15u) ?: 16u;
    NSMutableData *base = [NSMutableData dataWithLength:MAX(total, (NSUInteger)16)];
    for (NSDictionary *uniform in effect.uniforms) {
        NSArray<NSNumber *> *values = uniform[@"default"];
        if (![values isKindOfClass:[NSArray class]]) values = @[];
        rs_store_uniform(base, uniform, values);
    }
    for (NSDictionary *uniform in effect.uniforms) {
        NSString *raw = [effect overrideForUniform:uniform];
        if (!raw) continue;
        NSArray<NSNumber *> *values = rs_parse_numbers(raw);
        if (values.count == 0) continue;
        rs_store_uniform(base, uniform, values);
    }
    gpu.uniformBase = [base copy];
    gpu.uniformData = [base mutableCopy];
    if (total > 4096) {
        gpu.uniformBuffer = [self.device newBufferWithLength:total options:MTLResourceStorageModeShared];
    }
    self.gpu[key] = gpu;
    return gpu;
}

- (RSTexHolder *)holderNamed:(NSString *)uniqueName
                     effect:(RSEffect *)effect
                        gpu:(RSEffectGPU *)gpu
                    current:(id<MTLTexture>)current {
    RSTexHolder *holder = gpu.textures[uniqueName];
    if (holder) return holder;

    NSDictionary *info = effect.texturesByUniqueName[uniqueName];
    if (!info) return nil;

    holder = [RSTexHolder new];
    NSString *semantic = info[@"semantic"];
    NSDictionary *annotations = info[@"annotations"];
    NSString *source = [annotations[@"source"] isKindOfClass:[NSString class]] ? annotations[@"source"] : nil;

    if ([semantic isEqualToString:@"COLOR"]) {
        // Bound per-pass by the caller; nothing to allocate here.
        return nil;
    }
    if ([semantic isEqualToString:@"DEPTH"]) {
        // Bound per pass from the frame's scene depth (see bindSamplers); the
        // 1.0 fallback is never stored on the slot.
        return nil;
    }

    if (source.length > 0) {
        NSMutableArray<NSURL *> *dirs = [NSMutableArray arrayWithArray:self.textureDirs];
        [dirs addObjectsFromArray:self.shaderDirs];
        NSURL *url = rs_find_file_case_insensitive(dirs, source, nil);
        if (!url) {
            rs_log_once(self, [NSString stringWithFormat:@"texture '%@' not found for effect %@",
                                                        source, effect.url.lastPathComponent]);
            return nil;
        }
        const NSUInteger levels = MAX((NSUInteger)1, (NSUInteger)[info[@"levels"] unsignedIntValue]);
        // Mip levels are generated inside the upload blit.
        holder.texture = rs_load_image(self.device, url, levels);
        if (!holder.texture) return nil;
        gpu.textures[uniqueName] = holder;
        return holder;
    }

    // Custom render target.
    MTLPixelFormat format = rs_pixel_format(info[@"format"]);
    if (format == MTLPixelFormatInvalid) {
        format = current.pixelFormat != MTLPixelFormatInvalid ? current.pixelFormat : MTLPixelFormatRGBA8Unorm;
    }
    NSUInteger width = (NSUInteger)[info[@"width"] unsignedIntValue];
    NSUInteger height = (NSUInteger)[info[@"height"] unsignedIntValue];
    if (width == 0) width = current.width ?: self.ppWidth;
    if (height == 0) height = current.height ?: self.ppHeight;
    const NSUInteger levels = MAX((NSUInteger)1, (NSUInteger)[info[@"levels"] unsignedIntValue]);
    holder.texture = rs_make_texture(self.device, format, width, height, levels,
                                     MTLTextureUsageRenderTarget, MTLStorageModePrivate);
    if (!holder.texture) {
        rs_log_once(self, [NSString stringWithFormat:@"could not allocate render target '%@' (%lux%lu)",
                                                    uniqueName, (unsigned long)width, (unsigned long)height]);
        return nil;
    }
    gpu.textures[uniqueName] = holder;
    return holder;
}

- (id<MTLSamplerState>)samplerNamed:(NSString *)uniqueName effect:(RSEffect *)effect gpu:(RSEffectGPU *)gpu {
    id<MTLSamplerState> state = gpu.samplers[uniqueName];
    if (state) return state;
    NSDictionary *info = effect.samplersByUniqueName[uniqueName];
    if (!info) return nil;

    MTLSamplerDescriptor *desc = [MTLSamplerDescriptor new];
    desc.sAddressMode = rs_address_mode(info[@"address_u"]);
    desc.tAddressMode = rs_address_mode(info[@"address_v"]);
    desc.rAddressMode = rs_address_mode(info[@"address_w"]);
    NSString *filter = [info[@"filter"] isKindOfClass:[NSString class]] ? info[@"filter"] : @"min_mag_mip_linear";
    MTLSamplerMinMagFilter minFilter, magFilter;
    MTLSamplerMipFilter mipFilter;
    rs_decode_filter(filter, &minFilter, &magFilter, &mipFilter);
    desc.minFilter = minFilter;
    desc.magFilter = magFilter;
    desc.mipFilter = mipFilter;
    desc.lodMinClamp = [info[@"min_lod"] floatValue];
    desc.lodMaxClamp = [info[@"max_lod"] floatValue];
    if (!(desc.lodMaxClamp > desc.lodMinClamp)) {
        desc.lodMinClamp = 0.0f;
        desc.lodMaxClamp = 16.0f;
    }
    desc.lodAverage = NO;
    state = [self.device newSamplerStateWithDescriptor:desc];
    if (state) gpu.samplers[uniqueName] = state;
    return state;
}

- (id<MTLFunction>)functionForShader:(NSDictionary *)shader effect:(RSEffect *)effect gpu:(RSEffectGPU *)gpu {
    NSString *entry = shader[@"msl_entry"];
    if (entry.length == 0) return nil;
    id<MTLFunction> function = gpu.functions[entry];
    if (function) return function;

    NSString *msl = shader[@"msl"];
    if (![msl isKindOfClass:[NSString class]] || msl.length == 0) return nil;

    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion2_3;
    id<MTLLibrary> library = [self.device newLibraryWithSource:msl options:options error:&error];
    if (!library) {
        rs_log_once(self, [NSString stringWithFormat:@"Metal rejected %@ of %@: %@", entry,
                                                    effect.url.lastPathComponent,
                                                    error.localizedDescription ?: @"unknown error"]);
        return nil;
    }
    function = [library newFunctionWithName:entry];
    if (!function) {
        rs_log_once(self, [NSString stringWithFormat:@"Metal library of %@ lacks '%@'",
                                                    effect.url.lastPathComponent, entry]);
        return nil;
    }
    gpu.functions[entry] = function;
    return function;
}

- (id<MTLRenderPipelineState>)pipelineForPass:(NSDictionary *)pass
                                      effect:(RSEffect *)effect
                                         gpu:(RSEffectGPU *)gpu
                                      target:(id<MTLTexture>)target
                                    sRGBView:(BOOL)sRGBView
                                       label:(NSString *)label {
    MTLPixelFormat format = target.pixelFormat;
    if (sRGBView) {
        MTLPixelFormat srgb = rs_srgb_format(format);
        if (srgb != MTLPixelFormatInvalid) format = srgb;
    }
    NSString *key = [NSString stringWithFormat:@"%@|%lu|%d", label, (unsigned long)format, sRGBView ? 1 : 0];
    id<MTLRenderPipelineState> pipeline = gpu.pipelines[key];
    if (pipeline) return pipeline == (id)[NSNull null] ? nil : pipeline;

    NSDictionary *vs = effect.shadersByName[pass[@"vs_entry"]];
    NSDictionary *ps = effect.shadersByName[pass[@"ps_entry"]];
    if (!vs || !ps) {
        rs_log_once(self, [NSString stringWithFormat:@"pass '%@' of %@ has no shader entry",
                                                    pass[@"name"] ?: @"?", effect.url.lastPathComponent]);
        gpu.pipelines[key] = (id)[NSNull null];   // negative cache
        return nil;
    }
    id<MTLFunction> vertex = [self functionForShader:vs effect:effect gpu:gpu];
    id<MTLFunction> fragment = [self functionForShader:ps effect:effect gpu:gpu];
    if (!vertex || !fragment) {
        gpu.pipelines[key] = (id)[NSNull null];   // negative cache
        return nil;
    }

    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.label = label;
    desc.vertexFunction = vertex;
    desc.fragmentFunction = fragment;

    MTLRenderPipelineColorAttachmentDescriptor *attachment = desc.colorAttachments[0];
    attachment.pixelFormat = format;

    NSArray *blendEnable = pass[@"blend_enable"];
    if (blendEnable.count > 0 && [blendEnable[0] boolValue]) {
        attachment.blendingEnabled = YES;
        NSArray *srcBlend = pass[@"src_blend"];
        NSArray *destBlend = pass[@"dest_blend"];
        NSArray *srcBlendAlpha = pass[@"src_blend_alpha"];
        NSArray *destBlendAlpha = pass[@"dest_blend_alpha"];
        NSArray *blendOp = pass[@"blend_op"];
        NSArray *blendOpAlpha = pass[@"blend_op_alpha"];
        if (srcBlend.count > 0) attachment.sourceRGBBlendFactor = rs_blend_factor(srcBlend[0]);
        if (destBlend.count > 0) attachment.destinationRGBBlendFactor = rs_blend_factor(destBlend[0]);
        if (srcBlendAlpha.count > 0) attachment.sourceAlphaBlendFactor = rs_blend_factor(srcBlendAlpha[0]);
        if (destBlendAlpha.count > 0) attachment.destinationAlphaBlendFactor = rs_blend_factor(destBlendAlpha[0]);
        if (blendOp.count > 0) attachment.rgbBlendOperation = rs_blend_op(blendOp[0]);
        if (blendOpAlpha.count > 0) attachment.alphaBlendOperation = rs_blend_op(blendOpAlpha[0]);
    }
    NSArray *writeMask = pass[@"render_target_write_mask"];
    if (writeMask.count > 0) {
        attachment.writeMask = (MTLColorWriteMask)[writeMask[0] unsignedIntValue] & MTLColorWriteMaskAll;
        if (attachment.writeMask == 0) attachment.writeMask = MTLColorWriteMaskAll;
    }

    NSError *error = nil;
    pipeline = [self.device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline) {
        rs_log_once(self, [NSString stringWithFormat:@"pipeline '%@' of %@ failed: %@", label,
                                                    effect.url.lastPathComponent,
                                                    error.localizedDescription ?: @"unknown error"]);
        gpu.pipelines[key] = (id)[NSNull null];   // negative cache
        return nil;
    }
    gpu.pipelines[key] = pipeline;
    return pipeline;
}

- (id<MTLTexture>)pingPongTextureIndex:(NSUInteger)index like:(id<MTLTexture>)source {
    const NSUInteger width = source.width;
    const NSUInteger height = source.height;
    const MTLPixelFormat format = source.pixelFormat;
    if (width != self.ppWidth || height != self.ppHeight || format != self.ppFormat ||
        self.pingPong.count < 2) {
        [self.pingPong removeAllObjects];
        self.ppWidth = width;
        self.ppHeight = height;
        self.ppFormat = format;
        for (int i = 0; i < 2; i++) {
            id<MTLTexture> texture = rs_make_texture(self.device, format, width, height, 1,
                                                     MTLTextureUsageRenderTarget, MTLStorageModePrivate);
            if (texture) [self.pingPong addObject:texture];
        }
    }
    if (self.pingPong.count < 2) return nil;
    return self.pingPong[index % 2];
}

- (void)updateUniforms:(RSEffectGPU *)gpu effect:(RSEffect *)effect dt:(double)dt {
    if (!gpu.uniformData || gpu.uniformBase.length == 0) return;
    [gpu.uniformData setData:gpu.uniformBase];
    const double clamped = fmin(fmax(dt, 0.0001), 0.25);
    self.elapsed += clamped;
    self.frame += 1;
    self.pingPongState ^= 1;
    self.lastRandom = (double)arc4random() / (double)UINT32_MAX;

    NSDateComponents *now = [[NSCalendar currentCalendar] components:
        NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay |
        NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond
        fromDate:[NSDate date]];
    const double secondsOfDay = (double)now.hour * 3600.0 + (double)now.minute * 60.0 + (double)now.second;
    NSArray<NSNumber *> *date = @[ @(now.year), @(now.month), @(now.day), @(secondsOfDay) ];

    for (NSDictionary *uniform in effect.uniforms) {
        NSDictionary *annotations = uniform[@"annotations"];
        NSString *source = [annotations[@"source"] isKindOfClass:[NSString class]] ? annotations[@"source"] : nil;
        if (source.length == 0) continue;
        NSArray<NSNumber *> *values = nil;
        if ([source isEqualToString:@"frametime"]) {
            values = @[ @(clamped * 1000.0) ];
        } else if ([source isEqualToString:@"timer"]) {
            values = @[ @(self.elapsed * 1000.0) ];
        } else if ([source isEqualToString:@"framecount"]) {
            values = @[ @(self.frame) ];
        } else if ([source isEqualToString:@"date"]) {
            values = date;
        } else if ([source isEqualToString:@"pingpong"]) {
            values = @[ @(self.pingPongState) ];
        } else if ([source isEqualToString:@"random"]) {
            values = @[ @(self.lastRandom) ];
        }
        if (values) rs_store_uniform(gpu.uniformData, uniform, values);
    }
}

- (void)applyUniforms:(id<MTLRenderCommandEncoder>)encoder
               shader:(NSDictionary *)shader
                  gpu:(RSEffectGPU *)gpu {
    if (!shader || !gpu.uniformData) return;
    const NSInteger slot = (NSInteger)[shader[@"uniform_buffer_slot"] integerValue];
    if (slot < 0) return;
    const NSUInteger length = gpu.uniformBase.length;
    if (length == 0) return;
    if (gpu.uniformBuffer) {
        memcpy(gpu.uniformBuffer.contents, gpu.uniformData.bytes, MIN(length, gpu.uniformBuffer.length));
        if ([shader[@"stage"] isEqualToString:@"vertex"]) {
            [encoder setVertexBuffer:gpu.uniformBuffer offset:0 atIndex:(NSUInteger)slot];
        } else {
            [encoder setFragmentBuffer:gpu.uniformBuffer offset:0 atIndex:(NSUInteger)slot];
        }
        return;
    }
    if ([shader[@"stage"] isEqualToString:@"vertex"]) {
        [encoder setVertexBytes:gpu.uniformData.bytes length:length atIndex:(NSUInteger)slot];
    } else {
        [encoder setFragmentBytes:gpu.uniformData.bytes length:length atIndex:(NSUInteger)slot];
    }
}

#pragma mark - Texture / sampler binding

// Binds every texture/sampler pair of a shader entry point. `fallback` supplies
// a last-resort texture for unresolved COLOR textures (the current ping-pong
// source), so a shader never samples an unbound slot.
- (void)bindSamplers:(NSArray<NSDictionary *> *)bindings
              effect:(RSEffect *)effect
                 gpu:(RSEffectGPU *)gpu
             encoder:(id<MTLRenderCommandEncoder>)encoder
             current:(id<MTLTexture>)current
               stage:(RSStage)stage
            fallback:(id<MTLTexture> *)fallback {
    for (NSDictionary *binding in bindings) {
        NSString *name = binding[@"name"];
        NSString *textureName = binding[@"texture_name"];
        if (![name isKindOfClass:[NSString class]]) continue;
        const NSInteger textureSlot = [binding[@"texture_slot"] integerValue];
        const NSInteger samplerSlot = [binding[@"sampler_slot"] integerValue];

        NSDictionary *samplerInfo = effect.samplersByUniqueName[name];
        NSString *boundTexture = textureName;
        if (boundTexture.length == 0 && samplerInfo) boundTexture = samplerInfo[@"texture_name"];

        id<MTLTexture> texture = nil;
        BOOL srgbTexture = NO;
        if (boundTexture.length > 0) {
            NSDictionary *textureInfo = effect.texturesByUniqueName[boundTexture];
            NSString *semantic = textureInfo[@"semantic"];
            BOOL isColor = [semantic isEqualToString:@"COLOR"];
            if (isColor) {
                texture = current;
            } else if ([semantic isEqualToString:@"DEPTH"]) {
                texture = self.frameDepth ?: [self depthWhiteTexture];
            } else {
                RSTexHolder *holder = [self holderNamed:boundTexture effect:effect gpu:gpu current:current];
                texture = holder.texture;
                srgbTexture = samplerInfo ? [samplerInfo[@"srgb_texture"] boolValue] : NO;
                if (texture && srgbTexture && holder) texture = rs_srgb_view(holder);
            }
        }
        if (!texture) {
            if (!*fallback) {
                *fallback = [self pingPongTextureIndex:0 like:current] ?: current;
            }
            texture = *fallback;
        }

        if (texture) {
            if (stage == RSStageVertex) {
                if (textureSlot >= 0) [encoder setVertexTexture:texture atIndex:(NSUInteger)textureSlot];
            } else {
                if (textureSlot >= 0) [encoder setFragmentTexture:texture atIndex:(NSUInteger)textureSlot];
            }
        }

        if (samplerSlot >= 0) {
            id<MTLSamplerState> sampler = [self samplerNamed:name effect:effect gpu:gpu];
            if (sampler) {
                if (stage == RSStageVertex) {
                    [encoder setVertexSamplerState:sampler atIndex:(NSUInteger)samplerSlot];
                } else {
                    [encoder setFragmentSamplerState:sampler atIndex:(NSUInteger)samplerSlot];
                }
            }
        }
    }
}

#pragma mark - Pass encoding

- (id<MTLTexture>)encodePass:(NSDictionary *)pass
                     effect:(RSEffect *)effect
                        gpu:(RSEffectGPU *)gpu
                         cb:(id<MTLCommandBuffer>)cb
                    current:(id<MTLTexture>)current
                     target:(id<MTLTexture>)target
                       tech:(NSString *)techName
                  passIndex:(NSUInteger)passIndex {
    NSDictionary *vs = effect.shadersByName[pass[@"vs_entry"]];
    NSDictionary *ps = effect.shadersByName[pass[@"ps_entry"]];
    if (!vs || !ps || !target) return target;

    const BOOL srgbWrite = [pass[@"srgb_write_enable"] boolValue];
    NSString *label = [NSString stringWithFormat:@"%@/%@#%lu", techName,
                                                       pass[@"name"] ?: @"", (unsigned long)passIndex];
    id<MTLRenderPipelineState> pipeline = [self pipelineForPass:pass effect:effect gpu:gpu target:target
                                                        sRGBView:srgbWrite label:label];
    if (!pipeline) return target;

    id<MTLTexture> attachment = target;
    if (srgbWrite) {
        MTLPixelFormat srgb = rs_srgb_format(target.pixelFormat);
        if (srgb != MTLPixelFormatInvalid) {
            id<MTLTexture> view = [target newTextureViewWithPixelFormat:srgb];
            if (view) attachment = view;
        }
    }

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = attachment;
    rp.colorAttachments[0].loadAction = [pass[@"clear_render_targets"] boolValue]
        ? MTLLoadActionClear : MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);

    NSUInteger viewportWidth = (NSUInteger)[pass[@"viewport_width"] unsignedIntValue];
    NSUInteger viewportHeight = (NSUInteger)[pass[@"viewport_height"] unsignedIntValue];
    if (viewportWidth == 0) viewportWidth = target.width;
    if (viewportHeight == 0) viewportHeight = target.height;

    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:rp];
    if (!encoder) return target;
    encoder.label = label;
    [encoder setRenderPipelineState:pipeline];
    [encoder setViewport:(MTLViewport){ 0.0, 0.0, (double)viewportWidth, (double)viewportHeight, 0.0, 1.0 }];

    id<MTLTexture> fallback = nil;
    [self bindSamplers:vs[@"samplers"] effect:effect gpu:gpu encoder:encoder
               current:current stage:RSStageVertex fallback:&fallback];
    [self bindSamplers:ps[@"samplers"] effect:effect gpu:gpu encoder:encoder
               current:current stage:RSStageFragment fallback:&fallback];

    [self applyUniforms:encoder shader:vs gpu:gpu];
    [self applyUniforms:encoder shader:ps gpu:gpu];

    NSUInteger vertexCount = (NSUInteger)[pass[@"num_vertices"] unsignedIntValue];
    if (vertexCount == 0) vertexCount = 3;
    [encoder drawPrimitives:rs_primitive_type(pass[@"primitive_topology"])
                vertexStart:0
                vertexCount:vertexCount];
    [encoder endEncoding];

    if ([pass[@"generate_mipmaps"] boolValue] && target.mipmapLevelCount > 1) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (blit) {
            [blit generateMipmapsForTexture:target];
            [blit endEncoding];
        }
    }
    return target;
}

#pragma mark - Frame submission

- (id<MTLTexture>)applyWithDevice:(id<MTLDevice>)device
                       commandBuf:(id<MTLCommandBuffer>)cb
                        sourceTex:(id<MTLTexture>)source
                         depthTex:(id<MTLTexture>)depthTex
                               dt:(double)dt {
    const BOOL effectsOn = self.enabled && self.toggled && self.active.count > 0;
    if (!effectsOn && !self.depthPreview) return source;
    if (!device || !cb || !source) return source;

    [self bindDevice:device];
    self.pendingDT = dt;
    // Overlay statistics: exponential moving averages over ~0.5 s of frames.
    if (dt > 1e-5 && dt < 1.0) {
        const float ms = (float)(dt * 1000.0);
        const float alpha = 0.08f;
        self.emaFrameMs = self.emaFrameMs > 0.0f ? self.emaFrameMs + alpha * (ms - self.emaFrameMs) : ms;
        const float fps = 1000.0f / ms;
        self.emaFps = self.emaFps > 0.0f ? self.emaFps + alpha * (fps - self.emaFps) : fps;
    }
    const uint64_t frameToken = ++self.frameToken;

    // The frame's scene depth is normalized (MSAA resolved, R32Float) before any
    // pass samples it. Without one, DEPTH bindings read the 1.0 fallback.
    self.depthAvailable = depthTex != nil;
    self.frameDepth = depthTex ? [self prepareDepth:depthTex device:device commandBuf:cb] : nil;

    id<MTLTexture> pp0 = [self pingPongTextureIndex:0 like:source];
    if (!pp0) {
        self.frameDepth = nil;
        return source;
    }
    id<MTLTexture> current = source;

    if (effectsOn) {
        // Copy the backbuffer into ping-pong[0] so the first pass never reads and
        // writes the same texture, and so COLOR==current is always valid.
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) {
            self.frameDepth = nil;
            return source;
        }
        [blit copyFromTexture:source sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(source.width, source.height, 1)
                     toTexture:pp0 destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        current = pp0;
        int writeIndex = 1;

        // self.active is already in TechniqueSorting order, so iterate it directly
        // (grouping by effect here would silently undo the preset's ordering).
        for (NSDictionary *entry in self.active) {
            RSEffect *effect = entry[@"effect"];
            NSDictionary *technique = entry[@"technique"];
            const NSUInteger effectIndex = [self.effects indexOfObjectIdenticalTo:effect];
            if (effectIndex == NSNotFound) continue;
            RSEffectGPU *gpu = [self gpuForEffect:effect index:effectIndex];
            if (!gpu) continue;

            // Dynamic uniform sources (frametime/timer/framecount/...) advance once
            // per frame, not once per pass.
            if (gpu.uniformsFrame != frameToken) {
                [self updateUniforms:gpu effect:effect dt:self.pendingDT];
                gpu.uniformsFrame = frameToken;
            }

            NSString *techName = technique[@"name"] ?: effect.fileName;
            NSUInteger passIndex = 0;
            for (NSDictionary *pass in technique[@"passes"]) {
                NSArray *targets = pass[@"render_targets"];
                NSString *targetName = targets.count > 0 ? targets[0] : nil;
                if (targets.count > 1) {
                    rs_log_once(self, [NSString stringWithFormat:
                        @"%@/%@#%lu declares %lu render targets; only the first is written",
                        techName, pass[@"name"] ?: @"", (unsigned long)passIndex,
                        (unsigned long)targets.count]);
                }
                id<MTLTexture> target = nil;
                BOOL pingPongTarget = NO;
                if (targetName.length > 0) {
                    RSTexHolder *holder = [self holderNamed:targetName effect:effect gpu:gpu current:current];
                    target = holder.texture;
                }
                if (!target) {
                    // Backbuffer pass: alternate the ping-pong textures so the pass
                    // never reads and writes the same texture.
                    target = [self pingPongTextureIndex:(NSUInteger)writeIndex like:current];
                    pingPongTarget = YES;
                }
                if (!target) { passIndex++; continue; }

                [self encodePass:pass effect:effect gpu:gpu cb:cb current:current target:target
                            tech:techName passIndex:passIndex];
                if (pingPongTarget) {
                    current = target;
                    writeIndex ^= 1;
                }
                passIndex++;
            }
        }
    }

    // DisplayDepth replaces the presented image with the depth view. It reads
    // only the depth, so it runs with or without effects and writes into the
    // ping-pong texture that is not the current one.
    if (self.depthPreview) {
        id<MTLTexture> target = [self pingPongTextureIndex:(current == pp0 ? 1 : 0) like:source];
        if (target && [self encodeDepthPreviewTo:target commandBuf:cb]) current = target;
    }
    self.frameDepth = nil;
    return current;
}

// Normalizes depthTex to R32Float and returns the texture DEPTH bindings sample.
// A single-sample R32Float that the GPU can sample is used as-is; any other
// supported depth format is copied into depthNorm, with MSAA resolved to sample 0.
- (id<MTLTexture>)prepareDepth:(id<MTLTexture>)depthTex
                        device:(id<MTLDevice>)device
                    commandBuf:(id<MTLCommandBuffer>)cb {
    self.depthWidth = depthTex.width;
    self.depthHeight = depthTex.height;
    self.depthSamples = depthTex.sampleCount;
    self.depthFormatName = rs_depth_format_name(depthTex.pixelFormat);

    if (depthTex.pixelFormat == MTLPixelFormatR32Float && depthTex.sampleCount == 1 &&
        (depthTex.usage & MTLTextureUsageShaderRead)) {
        return depthTex;
    }
    if (!rs_is_depth_format(depthTex.pixelFormat)) {
        rs_log_once(self, [NSString stringWithFormat:@"scene depth format %@ cannot be sampled as DEPTH",
                                                    self.depthFormatName]);
        return nil;
    }
    id<MTLRenderPipelineState> pso = [self depthNormPipelineMultisample:depthTex.sampleCount > 1];
    if (!pso) return nil;

    const NSUInteger width = depthTex.width;
    const NSUInteger height = depthTex.height;
    if (!self.depthNorm || self.depthNorm.width != width || self.depthNorm.height != height) {
        self.depthNorm = rs_make_texture(device, MTLPixelFormatR32Float, width, height, 1,
                                         MTLTextureUsageRenderTarget, MTLStorageModePrivate);
    }
    id<MTLTexture> out = self.depthNorm;
    if (!out) return nil;

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = out;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:rp];
    if (!encoder) return nil;
    encoder.label = @"ReShade scene depth normalize";
    [encoder setRenderPipelineState:pso];
    [encoder setViewport:(MTLViewport){ 0.0, 0.0, (double)width, (double)height, 0.0, 1.0 }];
    [encoder setFragmentTexture:depthTex atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    return out;
}

- (id<MTLLibrary>)depthShaderLibrary {
    if (self.depthLibrary) return self.depthLibrary;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion2_3;
    NSError *error = nil;
    id<MTLLibrary> library = [self.device newLibraryWithSource:kRSDepthMSL options:options error:&error];
    if (!library) {
        rs_log_once(self, [NSString stringWithFormat:@"built-in depth shaders rejected: %@",
                                                    error.localizedDescription ?: @"unknown error"]);
        return nil;
    }
    self.depthLibrary = library;
    return library;
}

- (id<MTLRenderPipelineState>)depthNormPipelineMultisample:(BOOL)multisample {
    id<MTLRenderPipelineState> cached = multisample ? self.depthNormMSPSO : self.depthNormSSPSO;
    if (cached) return cached;
    id<MTLLibrary> library = [self depthShaderLibrary];
    if (!library) return nil;

    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.label = multisample ? @"rs-depth-norm-ms" : @"rs-depth-norm-ss";
    desc.vertexFunction = [library newFunctionWithName:@"rs_depth_vs"];
    desc.fragmentFunction = [library newFunctionWithName:multisample ? @"rs_depth_norm_ms" : @"rs_depth_norm_ss"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    NSError *error = nil;
    id<MTLRenderPipelineState> pso = [self.device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pso) {
        rs_log_once(self, [NSString stringWithFormat:@"depth normalize pipeline failed: %@",
                                                    error.localizedDescription ?: @"unknown error"]);
        return nil;
    }
    if (multisample) self.depthNormMSPSO = pso;
    else self.depthNormSSPSO = pso;
    return pso;
}

- (id<MTLRenderPipelineState>)depthPreviewPipelineForFormat:(MTLPixelFormat)format {
    NSNumber *key = @(format);
    id<MTLRenderPipelineState> cached = self.depthPreviewPSOs[key];
    if (cached) return cached;
    id<MTLLibrary> library = [self depthShaderLibrary];
    if (!library) return nil;

    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.label = @"rs-depth-preview";
    desc.vertexFunction = [library newFunctionWithName:@"rs_depth_vs"];
    desc.fragmentFunction = [library newFunctionWithName:@"rs_depth_preview_fs"];
    desc.colorAttachments[0].pixelFormat = format;
    NSError *error = nil;
    id<MTLRenderPipelineState> pso = [self.device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pso) {
        rs_log_once(self, [NSString stringWithFormat:@"DisplayDepth pipeline failed: %@",
                                                    error.localizedDescription ?: @"unknown error"]);
        return nil;
    }
    self.depthPreviewPSOs[key] = pso;
    return pso;
}

// The 1x1 1.0 fallback that DEPTH bindings read when no scene depth is present.
- (id<MTLTexture>)depthWhiteTexture {
    if (!self.depthWhite) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                        width:1 height:1 mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> white = [self.device newTextureWithDescriptor:desc];
        if (white) {
            const float one = 1.0f;
            [white replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0
                       withBytes:&one bytesPerRow:sizeof(float)];
        }
        self.depthWhite = white;
    }
    return self.depthWhite;
}

// Encodes the DisplayDepth view of the frame's depth into target.
- (BOOL)encodeDepthPreviewTo:(id<MTLTexture>)target commandBuf:(id<MTLCommandBuffer>)cb {
    id<MTLRenderPipelineState> pso = [self depthPreviewPipelineForFormat:target.pixelFormat];
    id<MTLTexture> depth = self.frameDepth ?: [self depthWhiteTexture];
    if (!pso || !depth) return NO;

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:rp];
    if (!encoder) return NO;
    encoder.label = @"ReShade DisplayDepth";
    [encoder setRenderPipelineState:pso];
    [encoder setViewport:(MTLViewport){ 0.0, 0.0, (double)target.width, (double)target.height, 0.0, 1.0 }];
    [encoder setFragmentTexture:depth atIndex:0];
    const float options[4] = {
        self.depthFarPlane,
        self.depthReversed ? 1.0f : 0.0f,
        self.depthUpsideDown ? 1.0f : 0.0f,
        self.depthLogarithmic ? 1.0f : 0.0f,
    };
    [encoder setFragmentBytes:options length:sizeof options atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    return YES;
}

- (BOOL)activeUsesDepth {
    for (NSDictionary *entry in self.active) {
        if (rs_effect_declares_depth(entry[@"effect"])) return YES;
    }
    return NO;
}

// Stores the depth options and mirrors them into the PreprocessorDefinitions
// (so they persist through savePreset), then recompiles the effects that read
// DEPTH so the change shows immediately.
- (void)setDepthReversed:(BOOL)reversed upsideDown:(BOOL)upsideDown logarithmic:(BOOL)logarithmic
                farPlane:(float)farPlane {
    if (!(farPlane > 0.0f)) farPlane = 1000.0f;
    self.depthReversed = reversed;
    self.depthUpsideDown = upsideDown;
    self.depthLogarithmic = logarithmic;
    self.depthFarPlane = farPlane;

    NSMutableDictionary<NSString *, NSString *> *defs = [self.presetDefinitions mutableCopy];
    if (!defs) defs = [NSMutableDictionary dictionary];
    defs[@"RESHADE_DEPTH_INPUT_IS_REVERSED"] = reversed ? @"1" : @"0";
    defs[@"RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN"] = upsideDown ? @"1" : @"0";
    defs[@"RESHADE_DEPTH_INPUT_IS_LOGARITHMIC"] = logarithmic ? @"1" : @"0";
    defs[@"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE"] = [NSString stringWithFormat:@"%g", (double)farPlane];
    self.presetDefinitions = defs;
    self.presetDirty = YES;
    [self recompileEffectsUsingDepth];
}

// Recompiles every loaded effect that declares a DEPTH texture against the current
// preset definitions. Techniques keep their enabled state and their order; uniform
// overrides carry over; the GPU state of the replaced effects is dropped.
- (void)recompileEffectsUsingDepth {
    if (self.effects.count == 0 || self.presetPath.length == 0) return;
    NSURL *presetDir = [NSURL fileURLWithPath:self.presetPath].URLByDeletingLastPathComponent;

    NSMutableArray<RSEffect *> *effects = [self.effects mutableCopy];
    NSMutableDictionary<NSValue *, RSEffect *> *replaced = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < effects.count; i++) {
        RSEffect *old = effects[i];
        if (!rs_effect_declares_depth(old)) continue;
        NSDictionary *json = rs_compile_effect_json(old.url, presetDir, self.buildWidth, self.buildHeight,
                                                    self.presetDefinitions, self.shaderDirs);
        if (!json) continue;   // keep the previous compile on failure
        RSEffect *fresh = [[RSEffect alloc] initWithURL:old.url json:json overrides:old.overrides];
        effects[i] = fresh;
        replaced[[NSValue valueWithNonretainedObject:old]] = fresh;
        [self.gpu removeObjectForKey:@(i)];
    }
    if (replaced.count == 0) return;

    NSMutableArray<NSDictionary *> *catalog = [NSMutableArray array];
    for (NSDictionary *entry in self.allTechniques) {
        RSEffect *fresh = replaced[[NSValue valueWithNonretainedObject:entry[@"effect"]]];
        if (!fresh) {
            [catalog addObject:entry];
            continue;
        }
        NSString *name = entry[@"technique"][@"name"];
        NSDictionary *match = nil;
        for (NSDictionary *candidate in fresh.techniques) {
            if ([candidate[@"name"] isEqualToString:name]) {
                match = candidate;
                break;
            }
        }
        if (!match) continue;
        NSMutableDictionary *updated = [entry mutableCopy];
        updated[@"effect"] = fresh;
        updated[@"technique"] = match;
        [catalog addObject:updated];
    }
    self.effects = effects;
    self.allTechniques = catalog;
    [self rebuildActiveFromCatalog];
}

@end

#pragma mark - C API

static RSRuntime *rs_shared_runtime(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rs_runtime = [RSRuntime new];
    });
    return rs_runtime;
}

void fnv_reshade_configure(const char *game_dir, const char *preset_path) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        NSString *game = game_dir ? @(game_dir) : @"";
        NSString *preset = preset_path ? @(preset_path) : @"";
        [runtime configureWithGameDir:game presetPath:preset];

        snprintf(rs_preset_path_c, sizeof rs_preset_path_c, "%s", preset_path ? preset_path : "");
        pthread_mutex_unlock(&rs_lock);
    }
}

int fnv_reshade_is_enabled(void) {
    pthread_mutex_lock(&rs_lock);
    RSRuntime *runtime = rs_shared_runtime();
    const int enabled = runtime.enabled ? 1 : 0;
    pthread_mutex_unlock(&rs_lock);
    return enabled;
}

int fnv_reshade_effects_toggled(void) {
    pthread_mutex_lock(&rs_lock);
    RSRuntime *runtime = rs_shared_runtime();
    const int toggled = runtime.toggled ? 1 : 0;
    pthread_mutex_unlock(&rs_lock);
    return toggled;
}

void fnv_reshade_set_effects_toggled(int on) {
    pthread_mutex_lock(&rs_lock);
    rs_shared_runtime().toggled = on != 0;
    pthread_mutex_unlock(&rs_lock);
}

const char *fnv_reshade_active_preset_path(void) {
    // Returns a pointer to a process-wide static buffer: valid until the next
    // fnv_reshade_configure() and never freed, so it is safe to read from the
    // presenter thread without taking the runtime lock.
    return rs_preset_path_c;
}

void *fnv_reshade_apply(void *device, void *cmd_buf, void *source_tex, double dt_seconds) {
    return fnv_reshade_apply_with_depth(device, cmd_buf, source_tex, NULL, dt_seconds);
}

void *fnv_reshade_apply_with_depth(void *device, void *cmd_buf, void *source_tex, void *depth_tex,
                                   double dt_seconds) {
    id<MTLTexture> result = nil;
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        // Effects need the master toggle; the DisplayDepth preview runs on its own,
        // so the depth can be inspected with no effects active.
        if (!(runtime.enabled && runtime.toggled) && !runtime.depthPreview) {
            pthread_mutex_unlock(&rs_lock);
            return source_tex;
        }
        result = [runtime applyWithDevice:(__bridge id<MTLDevice>)device
                               commandBuf:(__bridge id<MTLCommandBuffer>)cmd_buf
                                sourceTex:(__bridge id<MTLTexture>)source_tex
                                 depthTex:(__bridge id<MTLTexture>)depth_tex
                                       dt:dt_seconds];
        pthread_mutex_unlock(&rs_lock);
    }
    if (!result) return source_tex;
    return (__bridge void *)result;
}

int fnv_reshade_needs_depth(void) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        const BOOL needs = runtime.depthPreview ||
                           (runtime.enabled && runtime.toggled && [runtime activeUsesDepth]);
        pthread_mutex_unlock(&rs_lock);
        return needs ? 1 : 0;
    }
}

int fnv_reshade_depth_preview(void) {
    pthread_mutex_lock(&rs_lock);
    const int on = rs_shared_runtime().depthPreview ? 1 : 0;
    pthread_mutex_unlock(&rs_lock);
    return on;
}

void fnv_reshade_set_depth_preview(int on) {
    pthread_mutex_lock(&rs_lock);
    rs_shared_runtime().depthPreview = on != 0;
    pthread_mutex_unlock(&rs_lock);
}

void fnv_reshade_set_depth_options(int reversed, int upside_down, int logarithmic, float far_plane) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        [rs_shared_runtime() setDepthReversed:reversed != 0 upsideDown:upside_down != 0
                                  logarithmic:logarithmic != 0 farPlane:far_plane];
        pthread_mutex_unlock(&rs_lock);
    }
}

void fnv_reshade_reset(void) {
    pthread_mutex_lock(&rs_lock);
    RSRuntime *runtime = rs_shared_runtime();
    [runtime clearGPU];
    pthread_mutex_unlock(&rs_lock);
}

#pragma mark - Overlay plumbing

// Deferred overlay action. The overlay callbacks run while rs_overlay_render()
// draws the UI; they only append here so rs_lock is never re-entered from
// inside the overlay (the model was built under the lock and released before).
typedef NS_ENUM(int, RSOverlayActionKind) {
    RSOverlayActionToggleEffects = 0,
    RSOverlayActionToggleTechnique,
    RSOverlayActionMoveTechnique,
    RSOverlayActionSetUniform,
    RSOverlayActionResetUniform,
    RSOverlayActionSelectPreset,
    RSOverlayActionSavePreset,
    RSOverlayActionNewPreset,
    RSOverlayActionReload,
    RSOverlayActionClose,
    RSOverlayActionSetDepthPreview,
    RSOverlayActionSetDepthOptions,   // values: reversed, upside_down, logarithmic, far_plane
};

typedef struct {
    RSOverlayActionKind kind;
    int index;
    int enabled;
    int direction;
    float values[4];
    int components;
    char name[128];
} RSOverlayAction;

typedef struct {
    RSOverlayAction *actions;
    int count;
    int capacity;
} RSOverlayActionQueue;

static void rs_overlay_actions_push(RSOverlayActionQueue *q, RSOverlayAction action) {
    if (q->count >= q->capacity) return;   // drop silently: a frame later the UI re-fires
    q->actions[q->count++] = action;
}

static void rs_overlay_cb_toggle_effects(void *user_data, int enabled) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionToggleEffects;
    a.enabled = enabled;
    rs_overlay_actions_push(q, a);
}

static void rs_overlay_cb_toggle_technique(void *user_data, int technique_index, int enabled) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionToggleTechnique;
    a.index = technique_index;
    a.enabled = enabled;
    rs_overlay_actions_push(q, a);
}

static void rs_overlay_cb_move_technique(void *user_data, int technique_index, int direction) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionMoveTechnique;
    a.index = technique_index;
    a.direction = direction;
    rs_overlay_actions_push(q, a);
}

static void rs_overlay_cb_set_uniform(void *user_data, int uniform_index, const float values[4], int components) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionSetUniform;
    a.index = uniform_index;
    a.components = components;
    for (int i = 0; i < 4; i++) a.values[i] = values ? values[i] : 0.0f;
    rs_overlay_actions_push(q, a);
}

static void rs_overlay_cb_reset_uniform(void *user_data, int uniform_index) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionResetUniform;
    a.index = uniform_index;
    rs_overlay_actions_push(q, a);
}

static void rs_overlay_cb_select_preset(void *user_data, int preset_index) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionSelectPreset;
    a.index = preset_index;
    rs_overlay_actions_push(q, a);
}

static void rs_overlay_cb_save_preset(void *user_data) {
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionSavePreset;
    rs_overlay_actions_push(user_data, a);
}

static void rs_overlay_cb_new_preset(void *user_data, const char *name) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionNewPreset;
    snprintf(a.name, sizeof a.name, "%s", name ? name : "");
    rs_overlay_actions_push(q, a);
}

static void rs_overlay_cb_reload(void *user_data) {
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionReload;
    rs_overlay_actions_push(user_data, a);
}

static void rs_overlay_cb_close(void *user_data) {
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionClose;
    rs_overlay_actions_push(user_data, a);
}

static void rs_overlay_cb_set_depth_preview(void *user_data, int enabled) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionSetDepthPreview;
    a.enabled = enabled;
    rs_overlay_actions_push(q, a);
}

static void rs_overlay_cb_set_depth_options(void *user_data, int reversed, int upside_down,
                                            int logarithmic, float far_plane) {
    RSOverlayActionQueue *q = user_data;
    RSOverlayAction a;
    memset(&a, 0, sizeof a);
    a.kind = RSOverlayActionSetDepthOptions;
    a.values[0] = reversed ? 1.0f : 0.0f;
    a.values[1] = upside_down ? 1.0f : 0.0f;
    a.values[2] = logarithmic ? 1.0f : 0.0f;
    a.values[3] = far_plane;
    a.components = 4;
    rs_overlay_actions_push(q, a);
}

static void rs_post_visibility_notification(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:FNVReShadeOverlayVisibilityDidChangeNotification
                                                            object:nil];
    });
}

int fnv_reshade_overlay_is_available(void) {
    return [FNVReShade isOverlayAvailable] ? 1 : 0;
}

int fnv_reshade_overlay_is_visible(void) {
    return rs_overlay_available && rs_overlay_is_visible ? rs_overlay_is_visible() : 0;
}

int fnv_reshade_overlay_wants_present(void) {
    if (!rs_overlay_available || !rs_overlay_is_visible) return 0;
    if (rs_overlay_is_visible()) return 1;
    // Banner only: cheap lock-free read of the armed timestamp (written under
    // rs_lock, read here as a single 64-bit word).
    return rs_runtime && rs_runtime.bannerStartNs != 0 ? 1 : 0;
}

void fnv_reshade_overlay_set_visible(int visible) {
    if (!rs_overlay_available || !rs_overlay_set_visible) return;
    const int before = rs_overlay_is_visible ? rs_overlay_is_visible() : 0;
    rs_overlay_set_visible(visible);
    const int after = rs_overlay_is_visible ? rs_overlay_is_visible() : 0;
    if (before != after) rs_post_visibility_notification();
}

void fnv_reshade_overlay_toggle(void) {
    if (!rs_overlay_available) return;
    fnv_reshade_overlay_set_visible(!fnv_reshade_overlay_is_visible());
}

void fnv_reshade_overlay_mouse_move(float x, float y) {
    if (rs_overlay_available && rs_overlay_mouse_move) rs_overlay_mouse_move(x, y);
}

void fnv_reshade_overlay_mouse_button(int button, int down) {
    if (rs_overlay_available && rs_overlay_mouse_button) rs_overlay_mouse_button(button, down);
}

void fnv_reshade_overlay_mouse_scroll(float dx, float dy) {
    if (rs_overlay_available && rs_overlay_mouse_scroll) rs_overlay_mouse_scroll(dx, dy);
}

void fnv_reshade_overlay_key(int mac_keycode, int down, int mods) {
    if (rs_overlay_available && rs_overlay_key) rs_overlay_key(mac_keycode, down, mods);
}

void fnv_reshade_overlay_char(unsigned int codepoint) {
    if (rs_overlay_available && rs_overlay_char) rs_overlay_char(codepoint);
}

// Owns everything the model points at for the duration of one render.
@interface RSOverlayModelOwner : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *presetNames;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *presetIndices;
@property (nonatomic, strong) NSMutableArray<NSString *> *techniqueNames;
@property (nonatomic, strong) NSMutableArray<NSString *> *techniqueFiles;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *techniqueIndex;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *techniqueEntries;
@property (nonatomic, strong) NSMutableArray<NSString *> *uniformLabels;
@property (nonatomic, strong) NSMutableArray<NSString *> *uniformCategories;
@property (nonatomic, strong) NSMutableArray<NSString *> *uniformTooltips;
@property (nonatomic, strong) NSMutableArray<NSString *> *uniformItems;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *uniformIndex;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *uniformRefs;
@property (nonatomic, strong) NSMutableArray<RSEffect *> *uniformEffects;
@property (nonatomic, copy) NSString *statusMessage;
@property (nonatomic, copy) NSString *depthFormatName;
@end

@implementation RSOverlayModelOwner
@end

// Builds the overlay model under rs_lock. Everything the C struct points to is
// retained by `owner`, which the caller keeps alive until render returns.
static void rs_build_overlay_model(RSRuntime *runtime, RSOverlayModelOwner *owner,
                                  FNVReShadeOverlayModel *model,
                                  FNVReShadeOverlayTechnique *techs, int techCapacity,
                                  FNVReShadeOverlayUniform *uniforms, int uniformCapacity) {
    memset(model, 0, sizeof *model);
    owner.presetNames = [NSMutableArray array];
    owner.presetIndices = [NSMutableArray array];
    owner.techniqueNames = [NSMutableArray array];
    owner.techniqueFiles = [NSMutableArray array];
    owner.techniqueIndex = [NSMutableArray array];
    owner.techniqueEntries = [NSMutableArray array];
    owner.uniformLabels = [NSMutableArray array];
    owner.uniformCategories = [NSMutableArray array];
    owner.uniformTooltips = [NSMutableArray array];
    owner.uniformItems = [NSMutableArray array];
    owner.uniformIndex = [NSMutableArray array];
    owner.uniformRefs = [NSMutableArray array];
    owner.uniformEffects = [NSMutableArray array];

    if (!runtime.scannedShaders) [runtime scanAvailableShaders];

    // Presets: "Off" is implicit in the overlay; list files sorted by name.
    NSArray<NSURL *> *presets = runtime.gameDir.length > 0
        ? [FNVReShade availablePresetsForGameDir:runtime.gameDir] : @[];
    for (NSURL *url in presets) {
        [owner.presetNames addObject:url.lastPathComponent];
        [owner.presetIndices addObject:@([url.path isEqualToString:runtime.presetPath])];
    }
    model->preset_count = (int)owner.presetNames.count;
    if (owner.presetNames.count > 0) {
        model->preset_names = (const char *const *)calloc(owner.presetNames.count, sizeof(char *));
        for (NSUInteger i = 0; i < owner.presetNames.count; i++) {
            ((const char **)model->preset_names)[i] = owner.presetNames[i].UTF8String;
        }
    }
    // active_preset_index: index into preset_names, or -1.
    NSInteger activeIndex = -1;
    for (NSUInteger i = 0; i < owner.presetIndices.count; i++) {
        if (owner.presetIndices[i].boolValue) { activeIndex = (NSInteger)i; break; }
    }
    model->active_preset_index = (int)activeIndex;
    owner.statusMessage = runtime.statusMessage ?: @"";
    model->active_preset_name = activeIndex >= 0 ? owner.presetNames[(NSUInteger)activeIndex].UTF8String : NULL;

    model->preset_dirty = runtime.presetDirty ? 1 : 0;
    model->effects_enabled = runtime.toggled ? 1 : 0;
    model->fps = runtime.emaFps;
    model->frame_time_ms = runtime.emaFrameMs;
    model->render_width = (int)runtime.ppWidth;
    model->render_height = (int)runtime.ppHeight;
    model->startup_banner_alpha = [runtime bannerAlphaAtNs:clock_gettime_nsec_np(CLOCK_UPTIME_RAW)];

    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    model->status_message = (runtime.statusUntilNs == 0 || now < runtime.statusUntilNs) && runtime.statusMessage.length > 0
        ? owner.statusMessage.UTF8String : NULL;

    // Techniques in catalog order, then uniforms grouped per technique.
    int techCount = 0;
    int uniformCount = 0;
    for (NSDictionary *entry in runtime.allTechniques) {
        if (techCount >= techCapacity) break;
        RSEffect *effect = entry[@"effect"];
        NSDictionary *technique = entry[@"technique"];
        NSString *name = technique[@"name"];
        if (![name isKindOfClass:[NSString class]] || name.length == 0) continue;
        FNVReShadeOverlayTechnique *t = &techs[techCount];
        memset(t, 0, sizeof *t);
        t->index = techCount;
        t->name = name.UTF8String;
        t->effect_file = effect.fileName.UTF8String;
        t->ui_label = nil;
        t->ui_tooltip = nil;
        t->enabled = [entry[@"enabled"] boolValue] ? 1 : 0;
        t->pass_count = (int)[technique[@"passes"] count];
        t->has_error = 0;
        [owner.techniqueNames addObject:name];
        [owner.techniqueFiles addObject:effect.fileName ?: @""];
        [owner.techniqueIndex addObject:@(techCount)];
        [owner.techniqueEntries addObject:entry];
        t->uniform_offset = uniformCount;

        // Uniforms: every uniform of the effect that is not a special (dynamic)
        // source; the overlay groups them by ui_category.
        for (NSDictionary *uniform in effect.uniforms) {
            if (uniformCount >= uniformCapacity) break;
            NSString *unique = uniform[@"name"];
            if (![unique isKindOfClass:[NSString class]]) continue;
            NSDictionary *annotations = uniform[@"annotations"];
            if (![annotations isKindOfClass:[NSDictionary class]]) annotations = @{};
            NSString *source = [annotations[@"source"] isKindOfClass:[NSString class]] ? annotations[@"source"] : nil;
            if (source.length > 0) continue;   // frametime/timer/... are read-only
            FNVReShadeOverlayUniform *u = &uniforms[uniformCount];
            memset(u, 0, sizeof *u);
            u->index = uniformCount;
            u->effect_file = effect.fileName.UTF8String;
            u->name = unique.UTF8String;
            NSString *label = [annotations[@"ui_label"] isKindOfClass:[NSString class]] ? annotations[@"ui_label"] : nil;
            if (label.length == 0) label = unique;
            [owner.uniformLabels addObject:label];
            u->ui_label = owner.uniformLabels.lastObject.UTF8String;
            NSString *category = [annotations[@"ui_category"] isKindOfClass:[NSString class]] ? annotations[@"ui_category"] : nil;
            [owner.uniformCategories addObject:category ?: @""];
            u->ui_category = category.length > 0 ? owner.uniformCategories.lastObject.UTF8String : NULL;
            NSString *tooltip = [annotations[@"ui_tooltip"] isKindOfClass:[NSString class]] ? annotations[@"ui_tooltip"] : nil;
            [owner.uniformTooltips addObject:tooltip ?: @""];
            u->ui_tooltip = tooltip.length > 0 ? owner.uniformTooltips.lastObject.UTF8String : NULL;
            NSString *items = [annotations[@"ui_items"] isKindOfClass:[NSString class]] ? annotations[@"ui_items"] : nil;
            [owner.uniformItems addObject:items ?: @""];
            u->ui_items = items.length > 0 ? owner.uniformItems.lastObject.UTF8String : NULL;
            u->ui_items_len = (int)strlen(u->ui_items ?: "");
            u->type = rs_uniform_type(uniform[@"type"]);
            u->ui_type = rs_ui_type(annotations[@"ui_type"]);
            const int components = rs_uniform_components(uniform);
            u->components = components;
            u->values[0] = u->values[1] = u->values[2] = u->values[3] = 0.0f;
            u->defaults[0] = u->defaults[1] = u->defaults[2] = u->defaults[3] = 0.0f;
            NSArray<NSNumber *> *defaults = uniform[@"default"];
            if ([defaults isKindOfClass:[NSArray class]]) {
                for (int i = 0; i < components && i < (int)defaults.count; i++) u->defaults[i] = defaults[i].floatValue;
            }
            // Current values: override if present, else default.
            NSArray<NSNumber *> *current = defaults;
            NSString *raw = [effect overrideForUniform:uniform];
            if (raw) {
                NSArray<NSNumber *> *parsed = rs_parse_numbers(raw);
                if (parsed.count > 0) current = parsed;
            }
            if ([current isKindOfClass:[NSArray class]]) {
                for (int i = 0; i < components && i < (int)current.count; i++) u->values[i] = current[i].floatValue;
            }
            // Range from ui_min/ui_max/ui_step.
            if ([annotations[@"ui_min"] isKindOfClass:[NSNumber class]] || [annotations[@"ui_min"] isKindOfClass:[NSString class]]) {
                u->has_range = 1;
                u->ui_min = [annotations[@"ui_min"] floatValue];
                u->ui_step = [annotations[@"ui_step"] floatValue];
                if (!(u->ui_max > u->ui_min)) u->has_range = 0;
            }
            [owner.uniformIndex addObject:@(uniformCount)];
            [owner.uniformRefs addObject:uniform];
            [owner.uniformEffects addObject:effect];
            uniformCount++;
        }
        t->uniform_count = uniformCount - t->uniform_offset;
        techCount++;
    }
    // Depth tab (ABI v3). Reported only while something wants the depth.
    const BOOL depthWanted = runtime.depthPreview ||
                             (runtime.enabled && runtime.toggled && [runtime activeUsesDepth]);
    owner.depthFormatName = runtime.depthFormatName ?: @"";
    model->depth.available = (depthWanted && runtime.depthAvailable) ? 1 : 0;
    model->depth.width = (int)runtime.depthWidth;
    model->depth.height = (int)runtime.depthHeight;
    model->depth.sample_count = (int)runtime.depthSamples;
    model->depth.format_name = owner.depthFormatName.UTF8String;
    model->depth.preview_enabled = runtime.depthPreview ? 1 : 0;
    model->depth.reversed = runtime.depthReversed ? 1 : 0;
    model->depth.upside_down = runtime.depthUpsideDown ? 1 : 0;
    model->depth.logarithmic = runtime.depthLogarithmic ? 1 : 0;
    model->depth.far_plane = runtime.depthFarPlane;

    model->techniques = techs;
    model->technique_count = techCount;
    model->uniforms = uniforms;
    model->uniform_count = uniformCount;
}

// Geometry of the last overlay frame, read back by fnv_reshade_overlay_get_metrics().
// Guarded by its own lock so the host can query it from the event thread without
// contending with rs_lock.
static pthread_mutex_t rs_overlay_metrics_lock = PTHREAD_MUTEX_INITIALIZER;
static float rs_overlay_disp_w;
static float rs_overlay_disp_h;
static int rs_overlay_tex_w;
static int rs_overlay_tex_h;

void fnv_reshade_overlay_get_metrics(float *out_disp_w, float *out_disp_h, int *out_tex_w, int *out_tex_h) {
    pthread_mutex_lock(&rs_overlay_metrics_lock);
    if (out_disp_w) *out_disp_w = rs_overlay_disp_w;
    if (out_disp_h) *out_disp_h = rs_overlay_disp_h;
    if (out_tex_w) *out_tex_w = rs_overlay_tex_w;
    if (out_tex_h) *out_tex_h = rs_overlay_tex_h;
    pthread_mutex_unlock(&rs_overlay_metrics_lock);
}

void fnv_reshade_draw_overlay(void *device, void *cmd_buf, void *target_tex,
                               float display_w, float display_h, float scale_factor, float dt_sec) {
    if (!rs_overlay_available || !rs_overlay_render) return;
    if (!device || !cmd_buf || !target_tex) return;
    // Nothing to draw? Do not even build the model.
    if (!fnv_reshade_overlay_wants_present()) return;

    // Record the geometry Dear ImGui is about to use (see fnv_reshade_overlay_get_metrics).
    {
        const NSUInteger texW = [(__bridge id<MTLTexture>)target_tex width];
        const NSUInteger texH = [(__bridge id<MTLTexture>)target_tex height];
        pthread_mutex_lock(&rs_overlay_metrics_lock);
        rs_overlay_disp_w = display_w;
        rs_overlay_disp_h = display_h;
        rs_overlay_tex_w = (int)texW;
        rs_overlay_tex_h = (int)texH;
        pthread_mutex_unlock(&rs_overlay_metrics_lock);
    }

    @autoreleasepool {
        // 1) Snapshot the runtime under the lock into host-owned storage.
        RSOverlayModelOwner *owner = [RSOverlayModelOwner new];
        FNVReShadeOverlayModel model;
        const int techCapacity = 256;
        const int uniformCapacity = 1024;
        FNVReShadeOverlayTechnique *techs = calloc((size_t)techCapacity, sizeof(FNVReShadeOverlayTechnique));
        FNVReShadeOverlayUniform *uniforms = calloc((size_t)uniformCapacity, sizeof(FNVReShadeOverlayUniform));
        if (!techs || !uniforms) { free(techs); free(uniforms); return; }

        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        rs_build_overlay_model(runtime, owner, &model, techs, techCapacity, uniforms, uniformCapacity);
        pthread_mutex_unlock(&rs_lock);

        // 2) Render without holding rs_lock; the callbacks only queue actions.
        RSOverlayActionQueue queue = { 0 };
        queue.actions = calloc(32, sizeof(RSOverlayAction));
        queue.capacity = 32;
        FNVReShadeOverlayCallbacks callbacks;
        memset(&callbacks, 0, sizeof callbacks);
        callbacks.user_data = &queue;
        callbacks.on_toggle_effects = rs_overlay_cb_toggle_effects;
        callbacks.on_toggle_technique = rs_overlay_cb_toggle_technique;
        callbacks.on_move_technique = rs_overlay_cb_move_technique;
        callbacks.on_set_uniform = rs_overlay_cb_set_uniform;
        callbacks.on_reset_uniform = rs_overlay_cb_reset_uniform;
        callbacks.on_select_preset = rs_overlay_cb_select_preset;
        callbacks.on_save_preset = rs_overlay_cb_save_preset;
        callbacks.on_new_preset = rs_overlay_cb_new_preset;
        callbacks.on_reload_shaders = rs_overlay_cb_reload;
        callbacks.on_close_overlay = rs_overlay_cb_close;
        callbacks.on_set_depth_preview = rs_overlay_cb_set_depth_preview;
        callbacks.on_set_depth_options = rs_overlay_cb_set_depth_options;

        rs_overlay_render(device, cmd_buf, target_tex, display_w, display_h, scale_factor, dt_sec, &model, &callbacks);

        // 3) Apply the queued edits with the lock held again (never from inside
        //    the overlay, so there is no way to re-enter rs_lock).
        if (queue.count > 0) {
            pthread_mutex_lock(&rs_lock);
            for (int i = 0; i < queue.count; i++) {
                const RSOverlayAction *a = &queue.actions[i];
                switch (a->kind) {
                    case RSOverlayActionToggleEffects:
                        runtime.toggled = a->enabled != 0;
                        break;
                    case RSOverlayActionToggleTechnique: {
                        NSDictionary *entry = a->index >= 0 && a->index < (int)owner.techniqueEntries.count
                            ? owner.techniqueEntries[(NSUInteger)a->index] : nil;
                        if (entry) [runtime setTechniqueEntryEnabled:entry enabled:a->enabled != 0];
                        break;
                    }
                    case RSOverlayActionMoveTechnique: {
                        NSDictionary *entry = a->index >= 0 && a->index < (int)owner.techniqueEntries.count
                            ? owner.techniqueEntries[(NSUInteger)a->index] : nil;
                        if (entry) [runtime moveTechniqueEntry:entry delta:a->direction];
                        break;
                    }
                    case RSOverlayActionSetUniform: {
                        NSDictionary *uniform = a->index >= 0 && a->index < (int)owner.uniformRefs.count
                            ? owner.uniformRefs[(NSUInteger)a->index] : nil;
                        RSEffect *effect = a->index >= 0 && a->index < (int)owner.uniformEffects.count
                            ? owner.uniformEffects[(NSUInteger)a->index] : nil;
                        if (uniform && effect) [runtime setUniformValue:uniform effect:effect values:a->values components:a->components];
                        break;
                    }
                    case RSOverlayActionResetUniform: {
                        NSDictionary *uniform = a->index >= 0 && a->index < (int)owner.uniformRefs.count
                            ? owner.uniformRefs[(NSUInteger)a->index] : nil;
                        RSEffect *effect = a->index >= 0 && a->index < (int)owner.uniformEffects.count
                            ? owner.uniformEffects[(NSUInteger)a->index] : nil;
                        if (uniform && effect) [runtime resetUniformValue:uniform effect:effect];
                        break;
                    }
                    case RSOverlayActionSelectPreset:
                        if (a->index < 0) {
                            runtime.presetPath = @"";
                            runtime.enabled = NO;
                            runtime.active = @[];
                            rs_preset_path_c[0] = '\0';
                            runtime.statusMessage = @"Preset: Off";
                        } else if (a->index < (int)owner.presetNames.count) {
                            NSURL *url = [[FNVReShade presetsDirectoryForGameDir:runtime.gameDir]
                                URLByAppendingPathComponent:owner.presetNames[(NSUInteger)a->index]];
                            [runtime configureWithGameDir:runtime.gameDir presetPath:url.path];
                            snprintf(rs_preset_path_c, sizeof rs_preset_path_c, "%s", url.path.fileSystemRepresentation);
                        }
                        break;
                    case RSOverlayActionSavePreset:
                        [runtime savePreset];
                        break;
                    case RSOverlayActionNewPreset:
                        [runtime createPresetNamed:@(a->name)];
                        break;
                    case RSOverlayActionReload:
                        [runtime reload];
                        break;
                    case RSOverlayActionSetDepthPreview:
                        runtime.depthPreview = a->enabled != 0;
                        break;
                    case RSOverlayActionSetDepthOptions:
                        [runtime setDepthReversed:a->values[0] > 0.5f upsideDown:a->values[1] > 0.5f
                                      logarithmic:a->values[2] > 0.5f farPlane:a->values[3]];
                        break;
                    case RSOverlayActionClose:
                        break;   // handled below (outside the lock)
                    default:
                        break;
                }
            }
            pthread_mutex_unlock(&rs_lock);
        }

        if (queue.actions) {
            for (int i = 0; i < queue.count; i++) {
                if (queue.actions[i].kind == RSOverlayActionClose) fnv_reshade_overlay_set_visible(0);
            }
            free(queue.actions);
        }
        free(techs);
        free(uniforms);
    }
}

#pragma mark - Live editing

int fnv_reshade_set_uniform_value(const char *effect_file, const char *uniform_name,
                                  const float values[4], int components) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        RSEffect *effect = nil;
        NSDictionary *uniform = [runtime uniformNamed:@(uniform_name ? uniform_name : "")
                                           effectFile:effect_file ? @(effect_file) : nil
                                               effect:&effect];
        const BOOL ok = uniform && effect && [runtime setUniformValue:uniform effect:effect values:values components:components];
        pthread_mutex_unlock(&rs_lock);
        return ok ? 1 : 0;
    }
}

int fnv_reshade_reset_uniform_value(const char *effect_file, const char *uniform_name) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        RSEffect *effect = nil;
        NSDictionary *uniform = [runtime uniformNamed:@(uniform_name ? uniform_name : "")
                                           effectFile:effect_file ? @(effect_file) : nil
                                               effect:&effect];
        const BOOL ok = uniform && effect && [runtime resetUniformValue:uniform effect:effect];
        pthread_mutex_unlock(&rs_lock);
        return ok ? 1 : 0;
    }
}

int fnv_reshade_set_technique_enabled(const char *technique_name, int enabled) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        NSDictionary *entry = [runtime techniqueEntryNamed:technique_name ? @(technique_name) : nil];
        BOOL ok = NO;
        if (entry) {
            [runtime setTechniqueEntryEnabled:entry enabled:enabled != 0];
            ok = YES;
        } else if (enabled && runtime.gameDir.length > 0) {
            // Unknown technique: scan once, then retry (lets the C API enable
            // techniques that were not part of the preset at all).
            [runtime scanAvailableShaders];
            entry = [runtime techniqueEntryNamed:@(technique_name)];
            if (entry) {
                [runtime setTechniqueEntryEnabled:entry enabled:YES];
                ok = YES;
            }
        }
        pthread_mutex_unlock(&rs_lock);
        return ok ? 1 : 0;
    }
}

int fnv_reshade_move_technique(const char *technique_name, int delta) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        NSDictionary *entry = [runtime techniqueEntryNamed:technique_name ? @(technique_name) : nil];
        const BOOL ok = entry && [runtime moveTechniqueEntry:entry delta:delta];
        pthread_mutex_unlock(&rs_lock);
        return ok ? 1 : 0;
    }
}

int fnv_reshade_save_preset(void) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        const BOOL ok = [runtime savePreset];
        pthread_mutex_unlock(&rs_lock);
        return ok ? 1 : 0;
    }
}

int fnv_reshade_create_preset(const char *preset_name) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        RSRuntime *runtime = rs_shared_runtime();
        const BOOL ok = [runtime createPresetNamed:preset_name ? @(preset_name) : @""];
        pthread_mutex_unlock(&rs_lock);
        return ok ? 1 : 0;
    }
}

void fnv_reshade_reload(void) {
    @autoreleasepool {
        pthread_mutex_lock(&rs_lock);
        [rs_shared_runtime() reload];
        pthread_mutex_unlock(&rs_lock);
    }
}
