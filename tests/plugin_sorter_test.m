// Automated checks for Phase 2B: automatic plugin load-order sorting (macos/FNVPluginSorter.m).
//
// Covers the pinned/master/regular tier partition, the canonical official DLC order for all
// four supported games, TES4 MAST dependency ordering, stability, the native LOOT v0.26
// masterlist YAML parser (group anchors, aliases, inline/block "after", req/inc, message
// anchors, regex plugin rules, soft cycle skipping) and graceful hard-cycle recovery.
//
// Fully offline: sortPlugins: is driven with synthetic masterlists written into a scratch
// directory; the networking entry points are only checked for their URL shapes.

#import <Foundation/Foundation.h>

#import "FNVPluginSorter.h"

static NSUInteger gChecks = 0;
static NSUInteger gFailures = 0;

static void FNVCheck(BOOL condition, NSString *label) {
    gChecks++;
    if (condition) {
        printf("ok %lu - %s\n", (unsigned long)gChecks, label.UTF8String);
    } else {
        gFailures++;
        printf("not ok %lu - %s\n", (unsigned long)gChecks, label.UTF8String);
    }
}

#pragma mark - Fixtures

static NSString *gWorkRoot = nil;

static NSString *FNVWriteMasterlist(NSString *name, NSString *text) {
    NSString *path = [gWorkRoot stringByAppendingPathComponent:name];
    NSError *error = nil;
    if (![text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        fprintf(stderr, "fixture write failed %s: %s\n", path.UTF8String,
                error.localizedDescription.UTF8String ?: "unknown");
        exit(2);
    }
    return path;
}

static FNVSortPluginInput *FNVInput(NSString *name, BOOL isMaster, BOOL pinned,
                                    NSArray<NSString *> *masters) {
    FNVSortPluginInput *input = [[FNVSortPluginInput alloc] init];
    input.name = name;
    input.isMaster = isMaster;
    input.pinned = pinned;
    input.masters = masters ?: @[];
    return input;
}

static NSInteger FNVIndexOf(NSArray<NSString *> *names, NSString *name) {
    for (NSUInteger i = 0; i < names.count; i++) {
        if ([names[i] caseInsensitiveCompare:name] == NSOrderedSame) return (NSInteger)i;
    }
    return -1;
}

static BOOL FNVHasWarning(NSArray<NSString *> *warnings, NSString *needle) {
    for (NSString *warning in warnings) {
        if ([warning rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

static NSString *FNVJoined(NSArray<NSString *> *names) {
    return [names componentsJoinedByString:@", "];
}

#pragma mark - Test 1: pinned base master

static void FNVTestPinnedMaster(void) {
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"ModB.esp", NO, NO, @[]),
        FNVInput(@"ModA.esp", NO, NO, @[]),
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:nil];
    FNVCheck([result.sortedNames.firstObject isEqualToString:@"FalloutNV.esm"],
             @"pinned base master is always index 00");
    NSString *baseChange = nil;
    for (NSString *change in result.changes) {
        if ([change hasSuffix:@"FalloutNV.esm"]) baseChange = change;
    }
    FNVCheck([baseChange isEqualToString:@"02 -> 00  FalloutNV.esm"],
             @"changes use the \"04 -> 01  Name.esp\" format");
    FNVCheck(result.usedMasterlist == NO, @"no masterlist -> offline TES4/DLC sort");
    FNVCheck(result.masterlistPluginCount == 0, @"offline sort reports zero masterlist plugins");
}

#pragma mark - Test 2: strict master tier

static void FNVTestMasterTier(void) {
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"RegularOne.esp", NO, NO, @[]),
        FNVInput(@"MasterByFlag.esp", YES, NO, @[]),
        FNVInput(@"MasterByExtension.esm", NO, NO, @[]),
        FNVInput(@"Skyrim.esm", YES, YES, @[]),
        FNVInput(@"RegularTwo.esp", NO, NO, @[]),
    ] gameDir:@"Skyrim" masterlistPath:nil];
    NSArray<NSString *> *names = result.sortedNames;
    FNVCheck([names[0] isEqualToString:@"Skyrim.esm"], @"pinned base is first (Skyrim)");
    FNVCheck(FNVIndexOf(names, @"MasterByFlag.esp") < FNVIndexOf(names, @"RegularOne.esp"),
             @"isMaster=YES .esp sorts before regular plugins");
    FNVCheck(FNVIndexOf(names, @"MasterByExtension.esm") < FNVIndexOf(names, @"RegularOne.esp"),
             @".esm extension sorts before regular plugins");
    FNVCheck(FNVIndexOf(names, @"MasterByFlag.esp") > 0, @"masters stay after the pinned base");
    FNVCheck(FNVIndexOf(names, @"RegularTwo.esp") > FNVIndexOf(names, @"RegularOne.esp") ||
             FNVIndexOf(names, @"RegularTwo.esp") == FNVIndexOf(names, @"RegularOne.esp") + 1,
             @"regular plugins keep their relative order");
}

#pragma mark - Test 3: official DLC canonical order

static void FNVTestOfficialOrder(void) {
    struct {
        const char *game;
        NSArray<NSString *> *order;
    } cases[] = {
        {"FalloutNV", @[@"FalloutNV.esm", @"DeadMoney.esm", @"HonestHearts.esm", @"OldWorldBlues.esm",
                        @"LonesomeRoad.esm", @"GunRunnersArsenal.esm", @"ClassicPack.esm",
                        @"MercenaryPack.esm", @"TribalPack.esm", @"CaravanPack.esm"]},
        {"Fallout3", @[@"Fallout3.esm", @"Anchorage.esm", @"ThePitt.esm", @"BrokenSteel.esm",
                       @"PointLookout.esm", @"Zeta.esm"]},
        {"Skyrim", @[@"Skyrim.esm", @"Update.esm", @"Dawnguard.esm", @"HearthFires.esm",
                     @"Dragonborn.esm", @"HighResTexturePack01.esp", @"HighResTexturePack02.esp",
                     @"HighResTexturePack03.esp"]},
        {"Oblivion", @[@"Oblivion.esm", @"DLCShiveringIsles.esp", @"Knights.esp", @"DLCOrrery.esp",
                       @"DLCFrostcrag.esp", @"DLCMehrunesRazor.esp", @"DLCThievesDen.esp",
                       @"DLCVileLair.esp", @"DLCSpellTomes.esp", @"DLCHorseArmor.esp"]},
    };
    for (NSUInteger c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
        NSString *game = @(cases[c].game);
        NSArray<NSString *> *expected = cases[c].order;
        NSMutableArray<FNVSortPluginInput *> *inputs = [NSMutableArray array];
        // Deliberately reversed, with the pinned base last.
        for (NSUInteger i = expected.count; i > 1; i--) {
            NSString *name = expected[i - 1];
            BOOL isMaster = [name.pathExtension caseInsensitiveCompare:@"esm"] == NSOrderedSame;
            [inputs addObject:FNVInput(name, isMaster, NO, @[])];
        }
        [inputs addObject:FNVInput(expected.firstObject, YES, YES, @[])];

        FNVSortResult *result = [FNVPluginSorter sortPlugins:inputs gameDir:game masterlistPath:nil];
        BOOL ordered = [result.sortedNames isEqualToArray:expected];
        FNVCheck(ordered, [NSString stringWithFormat:@"%@ official DLC order (%@)", game,
                           ordered ? @"ok" : FNVJoined(result.sortedNames)]);
    }
}

#pragma mark - Test 4: TES4 MAST dependencies

static void FNVTestMasterDependencies(void) {
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"ModB.esp", NO, NO, @[@"ModA.esm"]),
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"ModA.esm", YES, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:nil];
    NSArray<NSString *> *names = result.sortedNames;
    FNVCheck(FNVIndexOf(names, @"ModA.esm") < FNVIndexOf(names, @"ModB.esp"),
             @"MAST dependency moves the master before its dependent");
    FNVCheck([names.firstObject isEqualToString:@"FalloutNV.esm"], @"pinned base stays first");

    FNVSortResult *chain = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"C.esp", NO, NO, @[@"B.esp"]),
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"B.esp", NO, NO, @[@"A.esp"]),
        FNVInput(@"A.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:nil];
    NSArray<NSString *> *chainNames = chain.sortedNames;
    FNVCheck(FNVIndexOf(chainNames, @"A.esp") < FNVIndexOf(chainNames, @"B.esp") &&
             FNVIndexOf(chainNames, @"B.esp") < FNVIndexOf(chainNames, @"C.esp"),
             [NSString stringWithFormat:@"chained MAST dependencies A <- B <- C (%@)",
              FNVJoined(chainNames)]);
    FNVCheck(chain.warnings.count == 0, @"acyclic MAST chain produces no warnings");
    FNVCheck(chain.changes.count == chain.movedCount, @"movedCount matches the change list");
}

#pragma mark - Test 5: stability

static void FNVTestStability(void) {
    NSArray<FNVSortPluginInput *> *inputs = @[
        FNVInput(@"ZetaMod.esp", NO, NO, @[]),
        FNVInput(@"Skyrim.esm", YES, YES, @[]),
        FNVInput(@"AlphaMod.esp", NO, NO, @[]),
        FNVInput(@"MiddleMod.esp", NO, NO, @[]),
    ];
    FNVSortResult *result = [FNVPluginSorter sortPlugins:inputs gameDir:@"Skyrim" masterlistPath:nil];
    FNVCheck([result.sortedNames isEqualToArray:(@[@"Skyrim.esm", @"ZetaMod.esp", @"AlphaMod.esp",
                                                  @"MiddleMod.esp"])],
             @"independent plugins preserve their original relative order");
    FNVCheck(result.movedCount == 2,
             @"the change list counts the base master move and the plugin it displaced");

    FNVSortResult *twice = [FNVPluginSorter sortPlugins:inputs gameDir:@"Skyrim" masterlistPath:nil];
    FNVCheck([twice.sortedNames isEqualToArray:result.sortedNames], @"sorting is deterministic");

    NSMutableArray<FNVSortPluginInput *> *alreadySorted = [NSMutableArray array];
    for (NSString *name in result.sortedNames) {
        [alreadySorted addObject:FNVInput(name, [name isEqualToString:@"Skyrim.esm"], [name isEqualToString:@"Skyrim.esm"], @[])];
    }
    FNVSortResult *idempotent = [FNVPluginSorter sortPlugins:alreadySorted
                                                     gameDir:@"Skyrim"
                                              masterlistPath:nil];
    FNVCheck(idempotent.movedCount == 0, @"sorting an already optimal order moves nothing");
    FNVCheck([idempotent.sortedNames isEqualToArray:result.sortedNames], @"re-sort is a fixed point");
}

#pragma mark - Test 6: LOOT v0.26 masterlist parsing

static NSString *FNVSyntheticMasterlist(void) {
    return
        @"# Synthetic LOOT v0.26 masterlist\n"
        @"prelude:\n"
        @"  common:\n"
        @"    - &corrupt\n"
        @"      type: warn\n"
        @"      content: 'This plugin is corrupt.'\n"
        @"    - &sensitive\n"
        @"      type: say\n"
        @"      content: 'Load-order sensitive.'\n"
        @"    - &blocky\n"
        @"      type: say\n"
        @"      content: >\n"
        @"        Folded block scalar\n"
        @"        note.\n"
        @"common:\n"
        @"  - &fileAnchor\n"
        @"    name: 'SomeguySeries.esm'\n"
        @"    display: 'The Someguy Series'\n"
        @"\n"
        @"# A second root key must not reset the anchor table.\n"
        @"groups:\n"
        @"  - name: &defaultGroup Default\n"
        @"  - name: &earlyGroup Early\n"
        @"    after:\n"
        @"      - *defaultGroup\n"
        @"  - name: &dlcGroup DLC\n"
        @"    after: [ *earlyGroup ]\n"
        @"  - name: &lateGroup Late\n"
        @"    after:\n"
        @"      - *dlcGroup\n"
        @"  - name: CustomLate\n"
        @"    after:\n"
        @"      - name: 'Late'\n"
        @"\n"
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: *defaultGroup\n"
        @"  - name: 'DlcMod.esp'\n"
        @"    group: *dlcGroup\n"
        @"  - name: 'EarlyMod.esp'\n"
        @"    group: *earlyGroup\n"
        @"    after:\n"
        @"      - 'Base.esp'\n"
        @"  - name: 'LateMod.esp'\n"
        @"    group: *lateGroup\n"
        @"    msg:\n"
        @"      - type: warn\n"
        @"        content: 'LateMod is load-order sensitive.'\n"
        @"  - name: 'CustomLateMod.esp'\n"
        @"    group: CustomLate\n"
        @"  - name: 'Corrupt.esp'\n"
        @"    group: *lateGroup\n"
        @"    msg:\n"
        @"      - <<: *corrupt\n"
        @"      - <<: *sensitive\n"
        @"  - name: 'NeedsMissing.esp'\n"
        @"    req:\n"
        @"      - 'Missing.esp'\n"
        @"  - name: 'ConflictsWithBase.esp'\n"
        @"    after:\n"
        @"      - 'Base.esp'\n"
        @"    inc:\n"
        @"      - 'Base.esp'\n"
        @"  - name: 'FlowMsg.esp'\n"
        @"    msg: [ *blocky ]\n"
        @"  - name: 'NeedsFileAnchor.esp'\n"
        @"    req: [ *fileAnchor ]\n"
        @"  - name: 'CycleA.esp'\n"
        @"    after:\n"
        @"      - 'CycleB.esp'\n"
        @"  - name: 'CycleB.esp'\n"
        @"    after:\n"
        @"      - 'CycleA.esp'\n"
        @"  - name: \"^MyPatch.*\\.esp$\"\n"
        @"    group: *lateGroup\n"
        @"    msg:\n"
        @"      - type: say\n"
        @"        content: 'Regex-matched patch note.'\n"
        @"  - name: 'UninstalledMod.esp'\n"
        @"    group: *lateGroup\n"
        @"    msg:\n"
        @"      - type: error\n"
        @"        content: 'This must never surface.'\n";
}

static void FNVTestMasterlistParsing(void) {
    NSString *path = FNVWriteMasterlist(@"synthetic.yaml", FNVSyntheticMasterlist());
    NSArray<FNVSortPluginInput *> *inputs = @[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"LateMod.esp", NO, NO, @[]),
        FNVInput(@"CustomLateMod.esp", NO, NO, @[]),
        FNVInput(@"Corrupt.esp", NO, NO, @[]),
        FNVInput(@"CycleB.esp", NO, NO, @[]),
        FNVInput(@"CycleA.esp", NO, NO, @[]),
        FNVInput(@"DlcMod.esp", NO, NO, @[]),
        FNVInput(@"EarlyMod.esp", NO, NO, @[]),
        FNVInput(@"Base.esp", NO, NO, @[]),
        FNVInput(@"NeedsMissing.esp", NO, NO, @[]),
        FNVInput(@"ConflictsWithBase.esp", NO, NO, @[]),
        FNVInput(@"MyPatchNVSE.esp", NO, NO, @[]),
        FNVInput(@"FlowMsg.esp", NO, NO, @[]),
        FNVInput(@"NeedsFileAnchor.esp", NO, NO, @[]),
    ];
    FNVSortResult *result = [FNVPluginSorter sortPlugins:inputs
                                                  gameDir:@"FalloutNV"
                                           masterlistPath:path];
    NSArray<NSString *> *names = result.sortedNames;
    FNVCheck(result.usedMasterlist, @"masterlist is reported as used");
    FNVCheck(result.masterlistPluginCount == 14, @"every plugin entry in the YAML is counted");
    FNVCheck(names.count == inputs.count, @"no plugin is dropped by the parser");
    FNVCheck([names.firstObject isEqualToString:@"FalloutNV.esm"], @"pinned base stays at 00");

    FNVCheck(FNVIndexOf(names, @"Base.esp") < FNVIndexOf(names, @"EarlyMod.esp"),
             @"block-list after: keeps Base.esp before EarlyMod.esp");
    FNVCheck(FNVIndexOf(names, @"EarlyMod.esp") < FNVIndexOf(names, @"DlcMod.esp"),
             @"group rank (Early < DLC) is respected");
    FNVCheck(FNVIndexOf(names, @"DlcMod.esp") < FNVIndexOf(names, @"LateMod.esp"),
             @"alias group *dlcGroup feeds the Late group rank");
    FNVCheck(FNVIndexOf(names, @"LateMod.esp") < FNVIndexOf(names, @"CustomLateMod.esp"),
             @"group 'after' chain ranks CustomLate after Late");

    NSString *regexNote = result.pluginNotes[@"mypatchnvse.esp"];
    FNVCheck([regexNote containsString:@"Regex-matched patch note."],
             @"regex plugin rule matched an active plugin");
    FNVCheck(result.pluginNotes[@"uninstalledmod.esp"] == nil,
             @"metadata for uninstalled plugins is skipped");

    FNVCheck([result.pluginNotes[@"flowmsg.esp"] containsString:@"Folded block scalar note."],
             @"msg: [ *anchor ] with a folded block scalar resolves its content");
    FNVCheck(FNVHasWarning(result.warnings, @"SomeguySeries.esm"),
             @"req: [ *fileAnchor ] uses the anchor's name: scalar");

    NSString *corruptNote = result.pluginNotes[@"corrupt.esp"];
    FNVCheck([corruptNote containsString:@"This plugin is corrupt."],
             @"message anchor (&corrupt + <<: *corrupt) resolves its content");
    FNVCheck([corruptNote containsString:@"Load-order sensitive."],
             @"a second message alias is appended to the same plugin note");
    FNVCheck(FNVHasWarning(result.warnings, @"corrupt"), @"warn messages surface in warnings");

    FNVCheck(FNVHasWarning(result.warnings, @"Missing.esp"),
             @"req: missing requirement emits a warning");
    FNVCheck(FNVHasWarning(result.warnings, @"incompatible with"), @"inc: active conflict emits a warning");
    FNVCheck(FNVHasWarning(result.warnings, @"cycle"), @"soft LOOT cycle is skipped with a warning");
    FNVCheck(FNVIndexOf(names, @"CycleA.esp") >= 0 && FNVIndexOf(names, @"CycleB.esp") >= 0,
             @"soft cycle plugins are both kept");
    FNVCheck([result.pluginNotes[@"latemod.esp"] containsString:@"LateMod is load-order sensitive."],
             @"inline msg warn is stored on the plugin note");

    // Re-sorting the produced order must be a fixed point with no extra moves.
    NSMutableArray<FNVSortPluginInput *> *rerun = [NSMutableArray array];
    for (NSString *name in names) {
        BOOL pinned = [name isEqualToString:@"FalloutNV.esm"];
        [rerun addObject:FNVInput(name, pinned, pinned, @[])];
    }
    FNVSortResult *again = [FNVPluginSorter sortPlugins:rerun gameDir:@"FalloutNV" masterlistPath:path];
    FNVCheck(again.movedCount == 0, @"LOOT-sorted order is stable when sorted again");
}

#pragma mark - Test 7: soft rule that would contradict a hard MAST edge

static void FNVTestSoftCycleAgainstHardEdge(void) {
    NSString *yaml =
        @"groups:\n"
        @"  - name: Default\n"
        @"plugins:\n"
        @"  - name: 'MasterQ.esm'\n"
        @"    after:\n"
        @"      - 'Dependent.esm'\n"
        @"  - name: 'Dependent.esm'\n";
    NSString *path = FNVWriteMasterlist(@"soft-hard-cycle.yaml", yaml);
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"Dependent.esm", YES, NO, @[@"MasterQ.esm"]),
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"MasterQ.esm", YES, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    NSArray<NSString *> *names = result.sortedNames;
    FNVCheck(names.count == 3, @"hard+dependency conflict never drops plugins");
    FNVCheck(FNVIndexOf(names, @"MasterQ.esm") < FNVIndexOf(names, @"Dependent.esm"),
             @"hard MAST edge wins over a contradicting LOOT after: rule");
    FNVCheck(FNVHasWarning(result.warnings, @"cycle"),
             @"contradicting LOOT after: rule is reported as skipped");
}

#pragma mark - Test 8: hard MAST cycle

static void FNVTestHardCycle(void) {
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"CircleA.esp", NO, NO, @[@"CircleB.esp"]),
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"CircleB.esp", NO, NO, @[@"CircleA.esp"]),
        FNVInput(@"Bystander.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:nil];
    NSArray<NSString *> *names = result.sortedNames;
    FNVCheck(names.count == 4, @"circular MAST dependencies still emit every plugin");
    FNVCheck(FNVIndexOf(names, @"CircleA.esp") >= 0 && FNVIndexOf(names, @"CircleB.esp") >= 0 &&
             FNVIndexOf(names, @"Bystander.esp") >= 0,
             @"circular plugins are all present in the output");
    FNVCheck(FNVHasWarning(result.warnings, @"Circular master dependency"),
             @"circular MAST dependency is reported");
    FNVCheck([names.firstObject isEqualToString:@"FalloutNV.esm"], @"pinned base survives a cycle break");
}

#pragma mark - Test 9: cache and remote URLs

static void FNVTestURLs(void) {
    NSURL *cache = [FNVPluginSorter masterlistCacheURLForGameDir:@"FalloutNV"];
    FNVCheck([cache.path hasSuffix:@"/MacBeth/LOOT/FalloutNV/masterlist.yaml"],
             @"cache path is Application Support/MacBeth/LOOT/<game>/masterlist.yaml");
    NSURL *oblivionCache = [FNVPluginSorter masterlistCacheURLForGameDir:@"Oblivion"];
    FNVCheck([oblivionCache.path hasSuffix:@"/MacBeth/LOOT/Oblivion/masterlist.yaml"],
             @"cache path follows the game directory");

    NSDictionary<NSString *, NSString *> *expected = @{
        @"FalloutNV": @"https://raw.githubusercontent.com/loot/falloutnv/v0.26/masterlist.yaml",
        @"Fallout3": @"https://raw.githubusercontent.com/loot/fallout3/v0.26/masterlist.yaml",
        @"Oblivion": @"https://raw.githubusercontent.com/loot/oblivion/v0.26/masterlist.yaml",
        @"Skyrim": @"https://raw.githubusercontent.com/loot/skyrim/v0.26/masterlist.yaml",
    };
    for (NSString *game in expected) {
        NSString *url = [FNVPluginSorter masterlistRemoteURLForGameDir:game].absoluteString;
        FNVCheck([url isEqualToString:expected[game]],
                 [NSString stringWithFormat:@"%@ remote masterlist URL", game]);
    }
}

#pragma mark - Test 10: large-masterlist performance guard

static void FNVTestLargeMasterlist(void) {
    NSMutableString *yaml = [NSMutableString stringWithString:@"groups:\n  - name: Default\nplugins:\n"];
    for (NSUInteger i = 0; i < 20000; i++) {
        [yaml appendFormat:@"  - name: 'UnrelatedMod%05lu.esp'\n"
                            @"    group: Default\n"
                            @"    msg:\n"
                            @"      - type: warn\n"
                            @"        content: 'unused'\n", (unsigned long)i];
    }
    [yaml appendString:@"  - name: 'ActiveMod.esp'\n    group: Default\n"];
    NSString *path = FNVWriteMasterlist(@"large.yaml", yaml);

    NSDate *start = [NSDate date];
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"ActiveMod.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    NSTimeInterval elapsed = -start.timeIntervalSinceNow;
    FNVCheck(result.masterlistPluginCount == 20001, @"large masterlist entry count is complete");
    FNVCheck(result.pluginNotes.count == 0, @"uninstalled plugins do not allocate metadata");
    FNVCheck(elapsed < 1.0, [NSString stringWithFormat:@"parser skips uninstalled entries quickly (%.0f ms)",
                            elapsed * 1000.0]);
}

#pragma mark - Test 11: mapping items in after:/req:/inc: keep later entries

// "- name: 'A.esp'" followed by indented display:/condition: must not swallow the following
// "- 'B.esp'" items (the subkeys belong to the item, not to the plugin entry).
static void FNVTestMappingListItems(void) {
    NSString *yaml =
        @"groups:\n"
        @"  - name: Default\n"
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: Default\n"
        @"  - name: 'Mapper.esp'\n"
        @"    group: Default\n"
        @"    after:\n"
        @"      - name: 'A.esp'\n"
        @"        display: 'A display name'\n"
        @"        condition: 'active(\"FalloutNV.esm\")'\n"
        @"      - 'B.esp'\n"
        @"    req:\n"
        @"      - name: 'NeedOne.esp'\n"
        @"        display: 'Need One'\n"
        @"      - 'NeedTwo.esp'\n"
        @"    inc:\n"
        @"      - name: 'Clash.esp'\n"
        @"        display: 'Clash'\n"
        @"      - 'Clash2.esp'\n";
    NSString *path = FNVWriteMasterlist(@"mapping-items.yaml", yaml);
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"Mapper.esp", NO, NO, @[]),
        FNVInput(@"B.esp", NO, NO, @[]),
        FNVInput(@"A.esp", NO, NO, @[]),
        FNVInput(@"Clash.esp", NO, NO, @[]),
        FNVInput(@"Clash2.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    NSArray<NSString *> *names = result.sortedNames;
    FNVCheck(FNVIndexOf(names, @"A.esp") < FNVIndexOf(names, @"Mapper.esp"),
             @"after: mapping item 'A.esp' still applies");
    FNVCheck(FNVIndexOf(names, @"B.esp") < FNVIndexOf(names, @"Mapper.esp"),
             @"after: item after an indented display:/condition: block is NOT dropped (B.esp)");
    FNVCheck(FNVHasWarning(result.warnings, @"NeedOne.esp"),
             @"req: mapping item keeps its requirement");
    FNVCheck(FNVHasWarning(result.warnings, @"NeedTwo.esp"),
             @"req: item following an indented display: block is NOT dropped (NeedTwo.esp)");
    FNVCheck(FNVHasWarning(result.warnings, @"incompatible with “Clash2.esp”"),
             @"inc: item following an indented display: block is NOT dropped (Clash2.esp)");
    FNVCheck(FNVHasWarning(result.warnings, @"incompatible with “Clash.esp”"),
             @"inc: mapping item keeps its target (Clash.esp)");
}

#pragma mark - Test 12: condition: on msg: and req: entries

static void FNVTestMessageConditions(void) {
    NSString *yaml =
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: Default\n"
        @"  - name: 'ConditionalMsg.esp'\n"
        @"    group: Default\n"
        @"    msg:\n"
        @"      - type: warn\n"
        @"        content: 'FOOK2 is missing.'\n"
        @"        condition: 'active(\"FOOK2 - Main.ESM\")'\n"
        @"      - type: warn\n"
        @"        content: 'Always shown.'\n"
        @"    req:\n"
        @"      - name: 'Fallout3.esm'\n"
        @"        condition: 'active(\"FOOK2 - Main.ESM\")'\n";
    NSString *path = FNVWriteMasterlist(@"message-conditions.yaml", yaml);

    FNVSortResult *without = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"ConditionalMsg.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    NSString *note = without.pluginNotes[@"conditionalmsg.esp"];
    FNVCheck(![note containsString:@"FOOK2 is missing."],
             @"msg: condition is suppressed when its plugin is not active");
    FNVCheck([note containsString:@"Always shown."],
             @"unconditional msg: item is still emitted next to a conditional one");
    FNVCheck(!FNVHasWarning(without.warnings, @"Fallout3.esm"),
             @"req: condition is evaluated before warning about a missing requirement");

    FNVSortResult *with = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"FOOK2 - Main.esm", YES, NO, @[]),
        FNVInput(@"ConditionalMsg.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    NSString *activeNote = with.pluginNotes[@"conditionalmsg.esp"];
    FNVCheck([activeNote containsString:@"FOOK2 is missing."],
             @"msg: condition fires once its plugin is active (case-insensitive)");
    FNVCheck(FNVHasWarning(with.warnings, @"Fallout3.esm"),
             @"req: condition fires once its plugin is active");
}

#pragma mark - Test 13: tri-state condition evaluator

static void FNVTestConditionTriState(void) {
    NSString *yaml =
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: Default\n"
        @"  - name: 'UnknownCond.esp'\n"
        @"    group: Default\n"
        @"    msg:\n"
        @"      - type: error\n"
        @"        content: 'must never fire'\n"
        @"        condition: 'not checksum(\"Foo.esp\", 1234)'\n"
        @"      - type: error\n"
        @"        content: 'also must never fire'\n"
        @"        condition: 'version(\"Foo.esp\", \"1.0\") or not product_version(\"Bar.esp\", \"2.0\")'\n"
        @"  - name: 'PairCond.esp'\n"
        @"    group: Default\n"
        @"    msg:\n"
        @"      - type: warn\n"
        @"        content: 'A without B'\n"
        @"        condition: 'active(\"A.esp\") and not active(\"B.esp\")'\n"
        @"  - name: 'ParenCond.esp'\n"
        @"    group: Default\n"
        @"    msg:\n"
        @"      - type: warn\n"
        @"        content: 'Paren fired'\n"
        @"        condition: '(active(\"A.esp\") and not active(\"B.esp\")) or file(\"Missing.esp\")'\n"
        @"      - type: warn\n"
        @"        content: 'File unknown'\n"
        @"        condition: 'file(\"FOSE/Plugins/CommandExtender.dll\")'\n";
    NSString *path = FNVWriteMasterlist(@"condition-tristate.yaml", yaml);

    FNVSortResult *aOnly = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"UnknownCond.esp", NO, NO, @[]),
        FNVInput(@"PairCond.esp", NO, NO, @[]),
        FNVInput(@"ParenCond.esp", NO, NO, @[]),
        FNVInput(@"A.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    FNVCheck(!FNVHasWarning(aOnly.warnings, @"must never fire"),
             @"unknown checksum() stays Unknown, so 'not checksum(...)' does not fire");
    FNVCheck(!FNVHasWarning(aOnly.warnings, @"also must never fire"),
             @"unknown version()/product_version() never produce a True condition");
    FNVCheck([aOnly.pluginNotes[@"paircond.esp"] containsString:@"A without B"],
             @"'active(A) and not active(B)' fires when A is active and B is not");
    FNVCheck([aOnly.pluginNotes[@"parencond.esp"] containsString:@"Paren fired"],
             @"parenthesised conditions parse and evaluate");
    FNVCheck(![aOnly.pluginNotes[@"parencond.esp"] containsString:@"File unknown"],
             @"file() on a non-plugin path is Unknown and does not fire");

    FNVSortResult *bothActive = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"PairCond.esp", NO, NO, @[]),
        FNVInput(@"A.esp", NO, NO, @[]),
        FNVInput(@"B.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    FNVCheck(![bothActive.pluginNotes[@"paircond.esp"] containsString:@"A without B"],
             @"'active(A) and not active(B)' does not fire when B is also active");

    FNVSortResult *noneActive = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"PairCond.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    FNVCheck(![noneActive.pluginNotes[@"paircond.esp"] containsString:@"A without B"],
             @"'active(A) and not active(B)' does not fire when A is inactive");
}

#pragma mark - Test 14: non-plugin req: targets

static void FNVTestNonPluginRequirements(void) {
    NSString *yaml =
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: Default\n"
        @"  - name: 'NeedsRuntime.esp'\n"
        @"    group: Default\n"
        @"    req:\n"
        @"      - 'FOSE/Plugins/CommandExtender.dll'\n"
        @"      - 'Fallout3.exe'\n"
        @"      - 'MissingMaster.esm'\n";
    NSString *path = FNVWriteMasterlist(@"non-plugin-req.yaml", yaml);
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"NeedsRuntime.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    FNVCheck(!FNVHasWarning(result.warnings, @"CommandExtender.dll"),
             @"req: a .dll target never emits a missing-requirement warning");
    FNVCheck(!FNVHasWarning(result.warnings, @"Fallout3.exe"),
             @"req: an .exe target never emits a missing-requirement warning");
    FNVCheck(FNVHasWarning(result.warnings, @"MissingMaster.esm"),
             @"req: a missing .esm target still warns");
}

#pragma mark - Test 15: block scalars do not desync the parser

static void FNVTestBlockScalars(void) {
    NSString *yaml =
        @"prelude:\n"
        @"  common:\n"
        @"    - &foldedNote\n"
        @"      type: say\n"
        @"      content: >\n"
        @"        Folded prelude\n"
        @"        note text.\n"
        @"    - &literalNote\n"
        @"      type: warn\n"
        @"      content: |-\n"
        @"        Literal first line\n"
        @"        and second line\n"
        @"reference:\n"
        @"  - &laterAnchor\n"
        @"    name: 'AnchorLater.esm'\n"
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: Default\n"
        @"  - name: 'FoldedBoss.esp'\n"
        @"    group: Default\n"
        @"    msg:\n"
        @"      - type: say\n"
        @"        content: >\n"
        @"          First folded line\n"
        @"          continues here.\n"
        @"      - type: warn\n"
        @"        content: |-\n"
        @"          Literal warning\n"
        @"          second line\n"
        @"  - name: 'AfterBlock.esp'\n"
        @"    group: Default\n"
        @"    after:\n"
        @"      - 'FoldedBoss.esp'\n"
        @"    req: [ *laterAnchor ]\n";
    NSString *path = FNVWriteMasterlist(@"block-scalars.yaml", yaml);
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"AfterBlock.esp", NO, NO, @[]),
        FNVInput(@"FoldedBoss.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    NSArray<NSString *> *names = result.sortedNames;
    FNVCheck(FNVIndexOf(names, @"FoldedBoss.esp") < FNVIndexOf(names, @"AfterBlock.esp"),
             @"after: of the entry following a block scalar is still parsed");
    FNVCheck(FNVHasWarning(result.warnings, @"AnchorLater.esm"),
             @"anchors declared after a block scalar still resolve");
    NSString *note = result.pluginNotes[@"foldedboss.esp"];
    FNVCheck([note containsString:@"First folded line continues here."],
             @"plugins: msg: folded block scalar is folded into one line");
    FNVCheck([note containsString:@"Literal warning second line"],
             @"plugins: msg: literal block scalar keeps its text");
    FNVCheck(result.pluginNotes[@"falloutnv.esm"] == nil,
             @"block scalars do not leak messages onto the previous plugin");
}

#pragma mark - Test 16: anchors inside uninstalled plugins

static void FNVTestUninstalledAnchor(void) {
    NSString *yaml =
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: Default\n"
        @"  - name: 'UninstalledMod.esp'\n"
        @"    group: Default\n"
        @"    msg:\n"
        @"      - &uninstalledMsg\n"
        @"        type: warn\n"
        @"        content: 'Captured from an uninstalled plugin.'\n"
        @"  - name: 'InstalledUser.esp'\n"
        @"    group: Default\n"
        @"    msg:\n"
        @"      - <<: *uninstalledMsg\n";
    NSString *path = FNVWriteMasterlist(@"uninstalled-anchor.yaml", yaml);
    FNVSortResult *result = [FNVPluginSorter sortPlugins:@[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"InstalledUser.esp", NO, NO, @[]),
    ] gameDir:@"FalloutNV" masterlistPath:path];
    NSString *note = result.pluginNotes[@"installeduser.esp"];
    FNVCheck([note containsString:@"Captured from an uninstalled plugin."],
             @"a message anchor defined inside an uninstalled plugin still resolves");
    FNVCheck(FNVHasWarning(result.warnings, @"Captured from an uninstalled plugin."),
             @"the resolved anchor keeps its warn type");
    FNVCheck(result.pluginNotes[@"uninstalledmod.esp"] == nil,
             @"the uninstalled plugin itself still gets no metadata");
}

#pragma mark - Test 17: LOOT user rules (userlist.json)

static void FNVTestUserRuleAfter(void) {
    // Masterlist wants Master.esp first, but the user says Master.esp loads after Slave.esp.
    NSString *yaml =
        @"groups:\n"
        @"  - name: default\n"
        @"  - name: Overrides\n"
        @"    after:\n"
        @"      - default\n"
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: default\n"
        @"  - name: 'Slave.esp'\n"
        @"    group: default\n"
        @"  - name: 'Master.esp'\n"
        @"    group: default\n";
    NSString *path = FNVWriteMasterlist(@"user-after.yaml", yaml);
    NSArray<FNVSortPluginInput *> *inputs = @[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"Master.esp", NO, NO, @[]),
        FNVInput(@"Slave.esp", NO, NO, @[]),
    ];
    FNVSortResult *base = [FNVPluginSorter sortPlugins:inputs gameDir:@"FalloutNV" masterlistPath:path];
    FNVCheck(FNVIndexOf(base.sortedNames, @"Master.esp") < FNVIndexOf(base.sortedNames, @"Slave.esp"),
             @"without user rules the incoming order is preserved");

    NSDictionary *rules = @{@"master.esp": @{@"after": @[@"Slave.esp"]}};
    FNVSortResult *sorted = [FNVPluginSorter sortPlugins:inputs
                                                  gameDir:@"FalloutNV"
                                           masterlistPath:path
                                                userRules:rules];
    FNVCheck(FNVIndexOf(sorted.sortedNames, @"Slave.esp") < FNVIndexOf(sorted.sortedNames, @"Master.esp"),
             @"a user \"after\" rule overrides the natural order");
    FNVCheck(sorted.warnings.count == 0, @"the user rule applies without a cycle warning");
    FNVCheck([sorted.sortedNames.firstObject isEqualToString:@"FalloutNV.esm"],
             @"the pinned base master stays first with user rules");

    // Sorting the result again is a fixed point.
    NSMutableArray<FNVSortPluginInput *> *again = [NSMutableArray array];
    for (NSString *name in sorted.sortedNames) {
        [again addObject:FNVInput(name, [name isEqualToString:@"FalloutNV.esm"],
                                  [name isEqualToString:@"FalloutNV.esm"], @[])];
    }
    FNVSortResult *twice = [FNVPluginSorter sortPlugins:again
                                                gameDir:@"FalloutNV"
                                         masterlistPath:path
                                              userRules:rules];
    FNVCheck([FNVJoined(twice.sortedNames) isEqualToString:FNVJoined(sorted.sortedNames)],
             @"user rules sort idempotently");
}

static void FNVTestUserRuleGroup(void) {
    NSString *yaml =
        @"groups:\n"
        @"  - name: default\n"
        @"  - name: Overrides\n"
        @"    after:\n"
        @"      - default\n"
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: default\n"
        @"  - name: 'First.esp'\n"
        @"    group: default\n"
        @"  - name: 'Second.esp'\n"
        @"    group: default\n";
    NSString *path = FNVWriteMasterlist(@"user-group.yaml", yaml);
    NSArray<FNVSortPluginInput *> *inputs = @[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"First.esp", NO, NO, @[]),
        FNVInput(@"Second.esp", NO, NO, @[]),
    ];

    // Move First.esp into Overrides (a later group) with a user rule.
    NSDictionary *rules = @{@"first.esp": @{@"group": @"Overrides"}};
    FNVSortResult *sorted = [FNVPluginSorter sortPlugins:inputs
                                                  gameDir:@"FalloutNV"
                                           masterlistPath:path
                                                userRules:rules];
    FNVCheck(FNVIndexOf(sorted.sortedNames, @"Second.esp") < FNVIndexOf(sorted.sortedNames, @"First.esp"),
             @"a user group override reorders against the masterlist group");

    // The masterlist says Overrides; the user says default -> the user wins.
    NSString *yaml2 =
        @"groups:\n"
        @"  - name: default\n"
        @"  - name: Overrides\n"
        @"    after:\n"
        @"      - default\n"
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: default\n"
        @"  - name: 'Pinned.esp'\n"
        @"    group: Overrides\n"
        @"  - name: 'Plain.esp'\n"
        @"    group: default\n";
    NSString *path2 = FNVWriteMasterlist(@"user-group2.yaml", yaml2);
    NSArray<FNVSortPluginInput *> *inputs2 = @[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"Pinned.esp", NO, NO, @[]),
        FNVInput(@"Plain.esp", NO, NO, @[]),
    ];
    FNVSortResult *masterlistWins = [FNVPluginSorter sortPlugins:inputs2
                                                         gameDir:@"FalloutNV"
                                                  masterlistPath:path2];
    FNVCheck(FNVIndexOf(masterlistWins.sortedNames, @"Plain.esp") <
             FNVIndexOf(masterlistWins.sortedNames, @"Pinned.esp"),
             @"masterlist group puts Pinned.esp after Plain.esp");
    FNVSortResult *userWins = [FNVPluginSorter sortPlugins:inputs2
                                                   gameDir:@"FalloutNV"
                                            masterlistPath:path2
                                                 userRules:@{@"pinned.esp": @{@"group": @"default"}}];
    FNVCheck(FNVIndexOf(userWins.sortedNames, @"Pinned.esp") <
             FNVIndexOf(userWins.sortedNames, @"Plain.esp"),
             @"a user group override beats the masterlist group assignment");
}

static void FNVTestUserRuleCycle(void) {
    // B.esp is a hard master dependency of A.esp, so A.esp can never load before B.esp.
    NSArray<FNVSortPluginInput *> *inputs = @[
        FNVInput(@"FalloutNV.esm", YES, YES, @[]),
        FNVInput(@"B.esp", NO, NO, @[]),
        FNVInput(@"A.esp", NO, NO, @[@"B.esp"]),
    ];
    NSDictionary *rules = @{@"b.esp": @{@"after": @[@"A.esp"]}};
    FNVSortResult *sorted = [FNVPluginSorter sortPlugins:inputs
                                                  gameDir:@"FalloutNV"
                                           masterlistPath:nil
                                                userRules:rules];
    FNVCheck(FNVIndexOf(sorted.sortedNames, @"B.esp") < FNVIndexOf(sorted.sortedNames, @"A.esp"),
             @"a user rule conflicting with a MAST edge is skipped");
    FNVCheck(FNVHasWarning(sorted.warnings, @"B.esp loads after A.esp"),
             @"the skipped user rule reports a cycle warning");
    FNVCheck(sorted.sortedNames.count == 3, @"no plugin is dropped when a user rule cycles");
}

static void FNVTestUserRuleStore(void) {
    NSString *lootRoot = [gWorkRoot stringByAppendingPathComponent:@"loot-store"];
    setenv("MACBETH_LOOT_DIR", lootRoot.fileSystemRepresentation, 1);

    NSURL *url = [FNVPluginSorter userlistURLForGameDir:@"FalloutNV"];
    FNVCheck([url.path hasSuffix:@"/loot-store/FalloutNV/userlist.json"],
             @"userlist.json honours MACBETH_LOOT_DIR and the game directory");
    FNVCheck([FNVPluginSorter loadUserRulesForGameDir:@"FalloutNV"].count == 0,
             @"a missing userlist.json loads as an empty rule set");

    NSDictionary *rules = @{
        @"SomeMod.esp": @{@"group": @"Overrides", @"after": @[@"Other.esp", @"Third.esp"]},
        @"broken.esp": @{@"after": @[]},
    };
    NSError *error = nil;
    FNVCheck([FNVPluginSorter saveUserRules:rules forGameDir:@"FalloutNV" outError:&error],
             @"saveUserRules writes userlist.json");
    FNVCheck(error == nil, @"saveUserRules reports no error");

    FNVCheck([NSFileManager.defaultManager fileExistsAtPath:url.path],
             @"userlist.json exists on disk");
    NSData *data = [NSData dataWithContentsOfFile:url.path];
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    FNVCheck([json[@"version"] isEqual:@1], @"userlist.json records version 1");

    NSDictionary<NSString *, NSDictionary *> *loaded = [FNVPluginSorter loadUserRulesForGameDir:@"FalloutNV"];
    FNVCheck([loaded[@"somemod.esp"][@"group"] isEqualToString:@"Overrides"],
             @"user rules round-trip with lowercase keys");
    FNVCheck([loaded[@"somemod.esp"][@"after"] isEqual:@[@"Other.esp", @"Third.esp"]],
             @"user rules round-trip their after list");
    FNVCheck(loaded[@"broken.esp"] == nil, @"empty rules are dropped when saving");

    FNVCheck([FNVPluginSorter saveUserRules:@{} forGameDir:@"FalloutNV" outError:NULL],
             @"clearing the user rules succeeds");
    FNVCheck([FNVPluginSorter loadUserRulesForGameDir:@"FalloutNV"].count == 0,
             @"cleared user rules load as empty");

    unsetenv("MACBETH_LOOT_DIR");
}

static void FNVTestKnownGroups(void) {
    NSArray<NSString *> *fallback = [FNVPluginSorter knownGroupNamesForGameDir:@"FalloutNV"
                                                                masterlistPath:nil];
    FNVCheck([FNVJoined(fallback) isEqualToString:
                 @"Very Early Loaders, DLC, Fixes & Resources, Early Loaders, default, Overrides, Dynamic Patches"],
             @"without a masterlist the standard LOOT group list is returned");

    NSString *yaml =
        @"groups:\n"
        @"  - name: Early\n"
        @"  - name: default\n"
        @"    after:\n"
        @"      - Early\n"
        @"  - name: Overrides\n"
        @"    after:\n"
        @"      - default\n"
        @"  - name: Dynamic Patches\n"
        @"    after:\n"
        @"      - Overrides\n"
        @"plugins:\n"
        @"  - name: 'FalloutNV.esm'\n"
        @"    group: default\n";
    NSString *path = FNVWriteMasterlist(@"known-groups.yaml", yaml);
    NSArray<NSString *> *names = [FNVPluginSorter knownGroupNamesForGameDir:@"FalloutNV"
                                                             masterlistPath:path];
    FNVCheck([FNVJoined(names) isEqualToString:@"Early, default, Overrides, Dynamic Patches"],
             @"group names are parsed from the masterlist in declaration order");
}

#pragma mark - main

#pragma mark - main

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"plugin-sorter-test-%@", NSUUID.UUID.UUIDString]];
        [NSFileManager.defaultManager createDirectoryAtPath:root
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:NULL];
        gWorkRoot = root;

        FNVTestPinnedMaster();
        FNVTestMasterTier();
        FNVTestOfficialOrder();
        FNVTestMasterDependencies();
        FNVTestStability();
        FNVTestMasterlistParsing();
        FNVTestSoftCycleAgainstHardEdge();
        FNVTestHardCycle();
        FNVTestURLs();
        FNVTestLargeMasterlist();
        FNVTestMappingListItems();
        FNVTestMessageConditions();
        FNVTestConditionTriState();
        FNVTestNonPluginRequirements();
        FNVTestBlockScalars();
        FNVTestUninstalledAnchor();
        FNVTestUserRuleAfter();
        FNVTestUserRuleGroup();
        FNVTestUserRuleCycle();
        FNVTestUserRuleStore();
        FNVTestKnownGroups();

        [NSFileManager.defaultManager removeItemAtPath:root error:NULL];

        printf("\n%lu checks, %lu failures\n", (unsigned long)gChecks, (unsigned long)gFailures);
        if (gFailures > 0) {
            printf("FAILED\n");
            return 1;
        }
        printf("PASSED\n");
    }
    return 0;
}
