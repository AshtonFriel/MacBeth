#pragma once

#import <Foundation/Foundation.h>

// Phase 2B: automatic plugin load-order sorting.
//
// A self-contained (Foundation-only) implementation of:
//   * a TES4/MAST topological sort with the strict Tier 0 (pinned base master) -> Tier 1
//     (masters) -> Tier 2 (regular plugins) partition and the canonical official DLC order,
//   * a native, line-oriented LOOT v0.26 masterlist YAML parser (groups, after/req/inc,
//     message anchors, plugin-name regex rules) that only materialises metadata for plugins
//     that are actually installed,
//   * an HTTPS cache updater for the official LOOT v0.26 masterlists.
//
// The class has no AppKit or host-runtime dependency so tests/plugin_sorter_test.py can drive
// it headlessly, with no network access and no game data.

// One installed (enabled) plugin, as seen by the sorter.
@interface FNVSortPluginInput : NSObject
@property (nonatomic, copy) NSString *name;                 // e.g. "Anchorage.esm"
@property (nonatomic) BOOL isMaster;                        // TES4 header master flag (or .esm)
@property (nonatomic) BOOL pinned;                          // base master: always index 0
@property (nonatomic, copy) NSArray<NSString *> *masters;   // TES4 MAST entries, in order
@end

@interface FNVSortResult : NSObject
@property (nonatomic, copy) NSArray<NSString *> *sortedNames;   // new load order
@property (nonatomic, copy) NSArray<NSString *> *changes;       // "04 -> 01  Anchorage.esm"
@property (nonatomic, copy) NSArray<NSString *> *warnings;      // LOOT + cycle diagnostics
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *pluginNotes;  // lowercase name -> LOOT messages
@property (nonatomic) BOOL usedMasterlist;
@property (nonatomic) NSUInteger masterlistPluginCount;         // plugin entries seen in the masterlist
@property (nonatomic) NSUInteger movedCount;
@end

@interface FNVPluginSorter : NSObject

// ~/Library/Application Support/MacBeth/LOOT/<gameDir>/masterlist.yaml
+ (NSURL *)masterlistCacheURLForGameDir:(NSString *)gameDir;

// Official LOOT v0.26 raw GitHub URL, nil for an unsupported game directory.
+ (NSURL *)masterlistRemoteURLForGameDir:(NSString *)gameDir;

// Downloads the masterlist into the cache (20 s timeout, HTTP 200 + sanity checked, atomic
// write). Synchronous: the NSURLSession completion runs on a background delegate queue.
+ (BOOL)updateMasterlistForGameDir:(NSString *)gameDir outError:(NSError **)outError;

// Sorts the given plugins. masterlistPath may be nil/empty/missing: the sort then falls back to
// TES4 master dependencies plus the official DLC order (fully offline).
+ (FNVSortResult *)sortPlugins:(NSArray<FNVSortPluginInput *> *)plugins
                       gameDir:(NSString *)gameDir
                masterlistPath:(NSString *)masterlistPath;

@end
