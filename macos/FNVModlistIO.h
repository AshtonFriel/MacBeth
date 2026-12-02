#pragma once

#import <AppKit/AppKit.h>

// Phase 3B: portable modlist interchange (.macbethlist.json) plus an ARM64 compatibility
// inspector for third-party modlists (Wabbajack .wabbajack packages and Nexus Collections).
//
// Self-contained: Foundation + AppKit + CommonCrypto only, no third-party dependencies. Every
// parser and analyzer is pure so the whole surface is exercised offline by
// tests/modlist_io_test.py. Archive handling shells out to /usr/bin/bsdtar (always present on
// macOS) and never touches the network.

#pragma mark - Portable modlist models

// One mod of a portable .macbethlist.json document.
@interface FNVModlistEntry : NSObject
@property (nonatomic, copy) NSString *identifier;             // mods/<identifier> folder leaf
@property (nonatomic, copy) NSString *name;                   // display name
@property (nonatomic) BOOL enabled;
@property (nonatomic, copy) NSString *archive;                // original archive file name
@property (nonatomic, copy) NSString *archiveSha256;          // 64-char lowercase hex, or ""
@property (nonatomic) NSInteger nexusModId;
@property (nonatomic) NSInteger nexusFileId;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *author;
@property (nonatomic) BOOL hasX86Dll;
// Recorded FOMOD selection (see FNVFomodInstallPlan.selectedChoices); nil/empty when not a FOMOD.
@property (nonatomic, copy) NSDictionary *fomodChoices;
@end

// A full portable modlist document: format="macbeth-modlist", version=1.
@interface FNVModlistDocument : NSObject
@property (nonatomic, copy) NSString *format;
@property (nonatomic) NSInteger version;
@property (nonatomic, copy) NSString *gameDir;
@property (nonatomic, copy) NSString *profileName;
@property (nonatomic, copy) NSString *exportedAt;             // ISO-8601 timestamp
@property (nonatomic) BOOL archiveInvalidation;
@property (nonatomic, copy) NSArray<FNVModlistEntry *> *mods;  // priority order, lowest first
@property (nonatomic, copy) NSArray<NSString *> *plugins;     // enabled plugins, load order
@property (nonatomic, copy) NSArray<NSString *> *manualPlugins;
// Optional ReShade preset (bare .ini file name, full path when outside the preset folder, or @"" for Off).
// Omitted from the JSON when empty so v1 documents stay backward-compatible.
@property (nonatomic, copy) NSString *reshadePreset;
@end

#pragma mark - External modlist models (Wabbajack / Nexus Collection)

typedef NS_ENUM(NSInteger, FNVModCompatStatus) {
    FNVModCompatCompatible = 0,
    FNVModCompatWarningX86Dll = 1,        // ships a Windows x86 DLL / script extender / injector
    FNVModCompatWarningPatchOrTool = 2,   // binary patch or external tool required
};

// One mod of an external list, with its ARM64 verdict.
@interface FNVExternalModItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *archiveName;
@property (nonatomic, copy) NSString *nexusDomain;
@property (nonatomic) NSInteger nexusModId;
@property (nonatomic) NSInteger nexusFileId;
@property (nonatomic, copy) NSString *directURL;
@property (nonatomic, copy) NSString *localArchivePath;       // non-empty when already cached locally
@property (nonatomic) FNVModCompatStatus compatibility;
@property (nonatomic, copy) NSString *compatReason;
@end

// The whole inspected list.
@interface FNVExternalModlistReport : NSObject
@property (nonatomic, copy) NSString *sourceFormat;            // @"Wabbajack" or @"Nexus Collection"
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *game;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSArray<FNVExternalModItem *> *items;
@property (nonatomic) NSInteger totalCount;
@property (nonatomic) NSInteger compatibleCount;
@property (nonatomic) NSInteger incompatibleCount;             // warning counts, x86 + patch/tool
@property (nonatomic) NSInteger patchWarningCount;             // binary-patch / external-tool items
@property (nonatomic) NSInteger localAvailableCount;           // items already in Downloads/<Game>/
@end

#pragma mark - IO

@interface FNVModlistIO : NSObject

// Streaming SHA-256 of a file (64 KiB chunks through CC_SHA256). 64-char lowercase hex, nil on error.
+ (NSString *)sha256ForFileAtPath:(NSString *)path;

// Pretty (sorted-key) JSON with format="macbeth-modlist" and version=1.
+ (NSData *)exportModlistDocument:(FNVModlistDocument *)doc outError:(NSError **)outError;
+ (FNVModlistDocument *)parseModlistData:(NSData *)data outError:(NSError **)outError;

// Resolves a cached archive for an entry inside downloadsDir: exact/case-insensitive file name
// first, then a SHA-256 scan over the archive files present there.
+ (NSString *)locateLocalArchiveForEntry:(FNVModlistEntry *)entry downloadsDir:(NSURL *)downloadsDir;

// Flags known Windows-only native code (x86 DLL, script extender, injector, ENB/ReShade, ...).
+ (FNVModCompatStatus)analyzeCompatibilityForModName:(NSString *)name
                                          archiveName:(NSString *)archiveName
                                               reason:(NSString **)outReason;

// Inspects a Nexus collection.json, a Wabbajack .wabbajack package (or a raw Wabbajack JSON), and
// archives (.7z/.zip) containing either file.
+ (FNVExternalModlistReport *)inspectExternalModlistAtURL:(NSURL *)url
                                                  gameDir:(NSString *)gameDir
                                             downloadsDir:(NSURL *)downloadsDir
                                                 outError:(NSError **)outError;

// Monospaced, fixed-width friendly summary text for the UI alert.
+ (NSString *)formatExternalReport:(FNVExternalModlistReport *)report;

@end
