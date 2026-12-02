// Automated checks for Phase 3B: portable .macbethlist.json IO, streaming SHA-256, FOMOD headless
// replay and the Wabbajack / Nexus Collection ARM64 compatibility inspector
// (macos/FNVModlistIO.m + macos/FNVFomodInstaller.m + macos/FNVNexusClient.m).
//
// 100% offline: fixtures are written into a scratch directory, archives are packed with
// /usr/bin/bsdtar, and nothing ever touches the network.

#import <Foundation/Foundation.h>
#include <string.h>

#import "FNVFomodInstaller.h"
#import "FNVModlistIO.h"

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

#pragma mark - Fixture helpers

static NSString *gWorkRoot = nil;

static NSString *FNVWorkPath(NSString *relative) {
    return [gWorkRoot stringByAppendingPathComponent:relative];
}

static void FNVEnsureDirectory(NSString *path) {
    [NSFileManager.defaultManager createDirectoryAtPath:path
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
}

static void FNVWriteData(NSString *path, NSData *data) {
    FNVEnsureDirectory(path.stringByDeletingLastPathComponent);
    if (![data writeToFile:path atomically:YES]) {
        fprintf(stderr, "fixture write failed %s\n", path.UTF8String);
        exit(2);
    }
}

static void FNVWriteText(NSString *path, NSString *text) {
    FNVWriteData(path, [text dataUsingEncoding:NSUTF8StringEncoding]);
}

static void FNVWriteJSON(NSString *path, id json) {
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    if (!data) {
        fprintf(stderr, "fixture JSON failed %s: %s\n", path.UTF8String,
                error.localizedDescription.UTF8String ?: "unknown");
        exit(2);
    }
    FNVWriteData(path, data);
}

// Packs `sourceLeaf` (a file or directory inside `directory`) into a zip via /usr/bin/bsdtar.
static NSString *FNVZipItem(NSString *directory, NSString *sourceLeaf, NSString *zipName) {
    NSString *zipPath = [directory stringByAppendingPathComponent:zipName];
    [NSFileManager.defaultManager removeItemAtPath:zipPath error:NULL];
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/bsdtar"];
    task.arguments = @[@"-cf", zipPath, @"-C", directory, sourceLeaf];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        fprintf(stderr, "bsdtar launch failed: %s\n",
                error.localizedDescription.UTF8String ?: "unknown");
        exit(2);
    }
    [task waitUntilExit];
    if (task.terminationStatus != 0) {
        fprintf(stderr, "bsdtar -cf failed for %s\n", zipPath.UTF8String);
        exit(2);
    }
    return zipPath;
}

#pragma mark - Test 1: export -> parse round-trip

static void FNVTestExportImportRoundTrip(void) {
    NSDictionary *fomodChoices = @{
        @"Main": @{
            @"Core Files": @[@"Full HD"],
            @"Optional Patches": @[@"Patch B"],
        },
        @"Extras": @{
            @"Pick One": @[],
        },
    };

    FNVModlistEntry *first = [[FNVModlistEntry alloc] init];
    first.identifier = @"fellout";
    first.name = @"Fellout";
    first.enabled = YES;
    first.archive = @"Fellout_1_21R2-2672.7z";
    first.archiveSha256 = @"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    first.nexusModId = 2672;
    first.nexusFileId = 1000123;
    first.version = @"1.21R2";
    first.author = @"Some Author";
    first.hasX86Dll = NO;

    FNVModlistEntry *second = [[FNVModlistEntry alloc] init];
    second.identifier = @"fomod-mod";
    second.name = @"FOMOD Mod";
    second.enabled = NO;
    second.archive = @"FomodMod-42-1.rar";
    second.nexusModId = 42;
    second.version = @"1.0";
    second.hasX86Dll = YES;
    second.fomodChoices = fomodChoices;

    FNVModlistDocument *doc = [[FNVModlistDocument alloc] init];
    doc.format = @"macbeth-modlist";
    doc.version = 1;
    doc.gameDir = @"FalloutNV";
    doc.profileName = @"Default";
    doc.exportedAt = @"2025-01-02T03:04:05Z";
    doc.archiveInvalidation = YES;
    doc.mods = @[first, second];
    doc.plugins = @[@"FalloutNV.esm", @"Fellout.esp"];
    doc.manualPlugins = @[@"Manual.esm"];

    NSError *error = nil;
    NSData *data = [FNVModlistIO exportModlistDocument:doc outError:&error];
    FNVCheck(data.length > 0 && error == nil, @"exportModlistDocument produces JSON");

    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    FNVCheck([json isKindOfClass:NSDictionary.class], @"exported data is a JSON object");
    FNVCheck([json[@"format"] isEqualToString:@"macbeth-modlist"], @"exported format tag");
    FNVCheck([json[@"version"] integerValue] == 1, @"exported version is 1");

    FNVModlistDocument *parsed = [FNVModlistIO parseModlistData:data outError:&error];
    FNVCheck(parsed != nil, @"parseModlistData accepts the exported document");
    if (!parsed) return;

    FNVCheck([parsed.format isEqualToString:@"macbeth-modlist"], @"parsed format");
    FNVCheck(parsed.version == 1, @"parsed version");
    FNVCheck([parsed.gameDir isEqualToString:@"FalloutNV"], @"parsed gameDir");
    FNVCheck([parsed.profileName isEqualToString:@"Default"], @"parsed profileName");
    FNVCheck([parsed.exportedAt isEqualToString:@"2025-01-02T03:04:05Z"], @"parsed exportedAt");
    FNVCheck(parsed.archiveInvalidation, @"parsed archiveInvalidation");
    FNVCheck(parsed.mods.count == 2, @"parsed both mods (priority order preserved)");

    FNVModlistEntry *parsedFirst = parsed.mods.firstObject;
    FNVCheck([parsedFirst.identifier isEqualToString:@"fellout"], @"mod identifier round-trips");
    FNVCheck([parsedFirst.name isEqualToString:@"Fellout"], @"mod name round-trips");
    FNVCheck(parsedFirst.enabled, @"mod enabled flag round-trips");
    FNVCheck([parsedFirst.archive isEqualToString:@"Fellout_1_21R2-2672.7z"], @"archive round-trips");
    FNVCheck([parsedFirst.archiveSha256 isEqualToString:first.archiveSha256],
             @"archiveSha256 round-trips");
    FNVCheck(parsedFirst.nexusModId == 2672 && parsedFirst.nexusFileId == 1000123,
             @"Nexus ids round-trip");
    FNVCheck([parsedFirst.version isEqualToString:@"1.21R2"], @"version round-trips");
    FNVCheck([parsedFirst.author isEqualToString:@"Some Author"], @"author round-trips");
    FNVCheck(!parsedFirst.hasX86Dll, @"hasX86Dll=false round-trips");
    FNVCheck(parsedFirst.fomodChoices == nil, @"no fomodChoices key for a plain mod");

    FNVModlistEntry *parsedSecond = parsed.mods.lastObject;
    FNVCheck(!parsedSecond.enabled, @"disabled mod round-trips");
    FNVCheck(parsedSecond.hasX86Dll, @"hasX86Dll=true round-trips");
    FNVCheck([parsedSecond.fomodChoices isEqual:fomodChoices], @"fomodChoices round-trips verbatim");
    FNVCheck([[parsedSecond.fomodChoices[@"Extras"][@"Pick One"] description] isEqualToString:@"()"] ||
             [(NSArray *)parsedSecond.fomodChoices[@"Extras"][@"Pick One"] count] == 0,
             @"explicit None (empty array) survives the round-trip");

    FNVCheck([parsed.plugins isEqualToArray:(@[@"FalloutNV.esm", @"Fellout.esp"])],
             @"enabled plugins round-trip in order");
    FNVCheck([parsed.manualPlugins isEqualToArray:@[@"Manual.esm"]], @"manualPlugins round-trip");

    // A foreign / broken document must be rejected with an error, not a crash.
    NSError *badError = nil;
    NSData *bad = [NSData dataWithBytes:"{\"format\":\"other\",\"mods\":[]}" length:27];
    FNVCheck([FNVModlistIO parseModlistData:bad outError:&badError] == nil && badError != nil,
             @"unknown format is rejected with an error");
    badError = nil;
    FNVCheck([FNVModlistIO parseModlistData:[NSData data] outError:&badError] == nil &&
             badError != nil, @"empty data is rejected with an error");
}

#pragma mark - Test 1b: optional reshadePreset (backward-compatible v1)

static void FNVTestReShadePresetField(void) {
    FNVModlistDocument *doc = [[FNVModlistDocument alloc] init];
    doc.format = @"macbeth-modlist";
    doc.version = 1;
    doc.gameDir = @"FalloutNV";
    doc.profileName = @"Default";
    doc.mods = @[];
    doc.plugins = @[];
    doc.manualPlugins = @[];
    doc.reshadePreset = @"Cinematic.ini";

    NSError *error = nil;
    NSData *data = [FNVModlistIO exportModlistDocument:doc outError:&error];
    FNVCheck(data.length > 0 && error == nil, @"export with reshadePreset succeeds");
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    FNVCheck([json[@"reshadePreset"] isEqualToString:@"Cinematic.ini"], @"reshadePreset exported when set");
    FNVCheck([json[@"version"] integerValue] == 1, @"reshadePreset keeps schema version 1");

    FNVModlistDocument *parsed = [FNVModlistIO parseModlistData:data outError:&error];
    FNVCheck([parsed.reshadePreset isEqualToString:@"Cinematic.ini"], @"reshadePreset round-trips");

    doc.reshadePreset = @"";
    data = [FNVModlistIO exportModlistDocument:doc outError:&error];
    json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    FNVCheck(json != nil && json[@"reshadePreset"] == nil, @"empty reshadePreset is omitted from JSON");

    NSData *legacy = [NSData dataWithBytes:"{\"format\":\"macbeth-modlist\",\"version\":1,"
                                           "\"mods\":[],\"plugins\":[],\"manualPlugins\":[]}"
                                    length:strlen("{\"format\":\"macbeth-modlist\",\"version\":1,"
                                                  "\"mods\":[],\"plugins\":[],\"manualPlugins\":[]}")];
    parsed = [FNVModlistIO parseModlistData:legacy outError:&error];
    FNVCheck(parsed != nil && error == nil, @"v1 JSON without reshadePreset parses");
    FNVCheck(parsed != nil && [parsed.reshadePreset isEqualToString:@""],
             @"v1 JSON without reshadePreset yields @\"\"");
}

#pragma mark - Test 2: streaming SHA-256 and local archive lookup

static void FNVTestSHA256AndLocate(void) {
    // Known-answer test: "abc" -> ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
    NSString *abcPath = FNVWorkPath(@"hash/abc.txt");
    FNVWriteText(abcPath, @"abc");
    NSString *abcDigest = [FNVModlistIO sha256ForFileAtPath:abcPath];
    FNVCheck([abcDigest isEqualToString:
        @"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"],
        @"sha256ForFileAtPath matches the known SHA-256 of \"abc\"");

    // A payload larger than the 64 KiB streaming chunk (200000 bytes of 'a').
    NSMutableData *large = [NSMutableData dataWithLength:200000];
    memset(large.mutableBytes, 'a', large.length);
    NSString *largePath = FNVWorkPath(@"hash/large.bin");
    FNVWriteData(largePath, large);
    NSString *largeDigest = [FNVModlistIO sha256ForFileAtPath:largePath];
    FNVCheck(largeDigest.length == 64, @"chunked hashing of a 200 KB file yields 64 hex chars");
    FNVCheck([largeDigest isEqualToString:largeDigest.lowercaseString], @"digest is lowercase hex");

    NSTask *shasum = [[NSTask alloc] init];
    shasum.executableURL = [NSURL fileURLWithPath:@"/usr/bin/shasum"];
    shasum.arguments = @[@"-a", @"256", largePath];
    NSPipe *pipe = [NSPipe pipe];
    shasum.standardOutput = pipe;
    [shasum launch];
    NSData *out = [pipe.fileHandleForReading readDataToEndOfFile];
    [shasum waitUntilExit];
    NSString *expected = [[[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding]
        componentsSeparatedByString:@" "].firstObject;
    FNVCheck(expected.length == 64 && [expected isEqualToString:largeDigest],
             @"chunked digest matches shasum -a 256 for a multi-chunk file");

    FNVCheck([FNVModlistIO sha256ForFileAtPath:FNVWorkPath(@"hash/missing.bin")] == nil,
             @"sha256ForFileAtPath returns nil for a missing file");
    FNVCheck([FNVModlistIO sha256ForFileAtPath:FNVWorkPath(@"hash")] == nil,
             @"sha256ForFileAtPath returns nil for a directory");

    // locateLocalArchiveForEntry: by (case-insensitive) file name, then by SHA-256 after a rename.
    NSString *downloads = FNVWorkPath(@"Downloads/FalloutNV");
    FNVEnsureDirectory(downloads);
    NSString *archivePath = [downloads stringByAppendingPathComponent:@"SomeMod-100-1.7z"];
    FNVWriteText(archivePath, @"archive-payload-for-sha-matching");
    NSString *archiveSha = [FNVModlistIO sha256ForFileAtPath:archivePath];
    FNVCheck(archiveSha.length == 64, @"fixture archive hashed");

    FNVModlistEntry *entry = [[FNVModlistEntry alloc] init];
    entry.identifier = @"somemod";
    entry.archive = @"SomeMod-100-1.7z";
    entry.archiveSha256 = archiveSha;
    NSString *found = [FNVModlistIO locateLocalArchiveForEntry:entry
                                                  downloadsDir:[NSURL fileURLWithPath:downloads]];
    FNVCheck([found isEqualToString:archivePath], @"locate by exact archive file name");

    entry.archive = @"SOMEMOD-100-1.7Z";
    found = [FNVModlistIO locateLocalArchiveForEntry:entry
                                        downloadsDir:[NSURL fileURLWithPath:downloads]];
    FNVCheck([found isEqualToString:archivePath], @"locate by case-insensitive archive file name");

    // Rename the cached file: only the SHA-256 can identify it now.
    NSString *renamed = [downloads stringByAppendingPathComponent:@"renamed-download.7z"];
    FNVCheck([NSFileManager.defaultManager moveItemAtPath:archivePath toPath:renamed error:NULL],
             @"fixture archive renamed");
    entry.archive = @"SomeMod-100-1.7z";
    found = [FNVModlistIO locateLocalArchiveForEntry:entry
                                        downloadsDir:[NSURL fileURLWithPath:downloads]];
    FNVCheck([found isEqualToString:renamed], @"locate falls back to the SHA-256 scan after a rename");

    entry.archiveSha256 = @"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    FNVCheck([FNVModlistIO locateLocalArchiveForEntry:entry
                                         downloadsDir:[NSURL fileURLWithPath:downloads]] == nil,
             @"locate returns nil when neither name nor digest matches");
}

#pragma mark - Test 3: FOMOD headless replay

static NSString *FNVReplayPackage(void) {
    NSString *pkg = FNVWorkPath(@"Pkg/ReplayMod");
    FNVWriteText([pkg stringByAppendingPathComponent:@"OptionA/a.esp"], @"a");
    FNVWriteText([pkg stringByAppendingPathComponent:@"OptionB/b.esp"], @"b");
    FNVWriteText([pkg stringByAppendingPathComponent:@"OptionB/b.ini"], @"b-ini");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Base/base.esp"], @"base");
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/info.xml"],
                 @"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
                 @"<fomod><Name>Replay Mod</Name><Author>Replay Author</Author>"
                 @"<Version>3.1</Version></fomod>\n");
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/ModuleConfig.xml"],
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        @"<config>\n"
        @"  <moduleName>Replay Mod</moduleName>\n"
        @"  <requiredInstallFiles>\n"
        @"    <file source=\"Base/base.esp\" destination=\"\"/>\n"
        @"  </requiredInstallFiles>\n"
        @"  <installSteps order=\"Explicit\">\n"
        @"    <installStep name=\"Main Files\">\n"
        @"      <optionalFileGroups order=\"Explicit\">\n"
        @"        <group name=\"Core\" type=\"SelectExactlyOne\">\n"
        @"          <plugins order=\"Explicit\">\n"
        @"            <plugin name=\"Option A\">\n"
        @"              <description>Default choice.</description>\n"
        @"              <files><folder source=\"OptionA\" destination=\"\"/></files>\n"
        @"              <typeDescriptor><type name=\"Recommended\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"            <plugin name=\"Option B\">\n"
        @"              <description>Non-default choice.</description>\n"
        @"              <files><folder source=\"OptionB\" destination=\"\"/></files>\n"
        @"              <conditionFlags><flag name=\"coreChoice\">b</flag></conditionFlags>\n"
        @"              <typeDescriptor><type name=\"Optional\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"        <group name=\"Extras\" type=\"SelectAtMostOne\">\n"
        @"          <plugins>\n"
        @"            <plugin name=\"Extra A\">\n"
        @"              <description>Optional extra.</description>\n"
        @"              <files><file source=\"OptionA/a.esp\" destination=\"extras/\"/></files>\n"
        @"              <typeDescriptor><type name=\"Optional\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"      </optionalFileGroups>\n"
        @"    </installStep>\n"
        @"  </installSteps>\n"
        @"  <conditionalFileInstalls>\n"
        @"    <patterns>\n"
        @"      <pattern>\n"
        @"        <dependencies>\n"
        @"          <flagDependency flag=\"coreChoice\" value=\"b\"/>\n"
        @"        </dependencies>\n"
        @"        <files><file source=\"OptionB/b.ini\" destination=\"config/\"/></files>\n"
        @"      </pattern>\n"
        @"    </patterns>\n"
        @"  </conditionalFileInstalls>\n"
        @"</config>\n");
    return pkg;
}

static BOOL FNVPlanHasSource(FNVFomodInstallPlan *plan, NSString *source) {
    for (FNVFomodCopyOp *op in plan.operations) {
        if ([op.source isEqualToString:source]) return YES;
    }
    return NO;
}

// True when the plan installs `relativePath`, either as a direct <file> operation or via a <folder>
// operation whose source directory contains it.
static BOOL FNVPlanInstalls(FNVFomodInstallPlan *plan, NSString *relativePath) {
    for (FNVFomodCopyOp *op in plan.operations) {
        if ([op.source isEqualToString:relativePath]) return YES;
        if (!op.isFolder) continue;
        if (op.source.length == 0) return YES;   // whole-package folder
        if ([relativePath hasPrefix:[op.source stringByAppendingString:@"/"]]) return YES;
    }
    return NO;
}

static void FNVTestFomodReplay(void) {
    NSString *pkg = FNVReplayPackage();
    NSString *config = [pkg stringByAppendingPathComponent:@"fomod/ModuleConfig.xml"];

    // Defaults first: Option A is the Recommended plugin, so it wins by default.
    NSError *error = nil;
    FNVFomodInstallPlan *defaultPlan = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                                 configPath:config
                                                                             fileStateBlock:nil
                                                                                   outError:&error];
    FNVCheck(defaultPlan != nil, @"default FOMOD plan parses");
    FNVCheck(FNVPlanInstalls(defaultPlan, @"OptionA/a.esp"),
             @"default selection installs Option A");
    FNVCheck(!FNVPlanInstalls(defaultPlan, @"OptionB/b.esp"),
             @"default selection skips Option B");
    FNVCheck([defaultPlan.selectedChoices[@"Main Files"][@"Core"] isEqualToArray:@[@"Option A"]],
             @"plan.selectedChoices records the default pick");
    FNVCheck([(NSArray *)defaultPlan.selectedChoices[@"Main Files"][@"Extras"] count] == 0,
             @"empty array records the explicit None of SelectAtMostOne");

    // Replay a recorded non-default selection: Option B everywhere + explicit None for Extras.
    NSDictionary *choices = @{
        @"Main Files": @{
            @"Core": @[@"Option B"],
            @"Extras": @[],
        },
    };
    error = nil;
    FNVFomodInstallPlan *replay =
        [FNVFomodInstaller replayPlanForPackageRoot:pkg
                                         configPath:config
                                    selectedChoices:choices
                                     fileStateBlock:nil
                                           outError:&error];
    FNVCheck(replay != nil && error == nil, @"replayPlanForPackageRoot returns a plan");
    if (!replay) return;

    FNVCheck(FNVPlanInstalls(replay, @"OptionB/b.esp"), @"replay installs Option B's files");
    FNVCheck(!FNVPlanInstalls(replay, @"OptionA/a.esp"),
             @"replay skips the default Option A files");
    FNVCheck(FNVPlanHasSource(replay, @"Base/base.esp"), @"replay keeps requiredInstallFiles");
    FNVCheck(FNVPlanHasSource(replay, @"OptionB/b.ini"),
             @"replay applies condition flags so conditionalFileInstalls run");
    FNVCheck([replay.modName isEqualToString:@"Replay Mod"], @"replay keeps the module name");
    FNVCheck([replay.author isEqualToString:@"Replay Author"], @"replay keeps info.xml author");
    FNVCheck([replay.version isEqualToString:@"3.1"], @"replay keeps info.xml version");
    FNVCheck([replay.selectedChoices[@"Main Files"][@"Core"] isEqualToArray:@[@"Option B"]],
             @"replayed plan records the replayed selection");

    // Case-insensitive matching of group and plugin names, plus a stringified step index key.
    NSDictionary *loose = @{
        @"0": @{@"core": @[@"option b"]},
    };
    FNVFomodInstallPlan *loosePlan =
        [FNVFomodInstaller replayPlanForPackageRoot:pkg
                                         configPath:config
                                    selectedChoices:loose
                                     fileStateBlock:nil
                                           outError:&error];
    FNVCheck(loosePlan != nil && FNVPlanInstalls(loosePlan, @"OptionB/b.esp"),
             @"replay matches step by index, group/plugin names case-insensitively");

    // An unknown/other selection falls back to the default for that group instead of failing.
    NSDictionary *partial = @{ @"Main Files": @{ @"Core": @[@"No Such Option"] } };
    FNVFomodInstallPlan *partialPlan =
        [FNVFomodInstaller replayPlanForPackageRoot:pkg
                                         configPath:config
                                    selectedChoices:partial
                                     fileStateBlock:nil
                                           outError:&error];
    FNVCheck(partialPlan != nil && FNVPlanInstalls(partialPlan, @"OptionA/a.esp"),
             @"an unsatisfiable record falls back to the group default");

    error = nil;
    FNVCheck([FNVFomodInstaller replayPlanForPackageRoot:pkg
                                             configPath:[pkg stringByAppendingPathComponent:@"nope.xml"]
                                        selectedChoices:choices
                                         fileStateBlock:nil
                                               outError:&error] == nil && error != nil,
             @"replay of a missing ModuleConfig.xml fails with an error");

    // Materialize the replayed plan and check the files on disk.
    NSString *destination = FNVWorkPath(@"Pkg/installed");
    FNVEnsureDirectory(destination);
    NSMutableArray<NSString *> *plugins = [NSMutableArray array];
    BOOL applied = [FNVFomodInstaller applyPlan:replay
                                   packageRoot:pkg
                                destinationDir:destination
                              installedPlugins:plugins];
    FNVCheck(applied, @"replayed plan materializes");
    FNVCheck([NSFileManager.defaultManager fileExistsAtPath:
                  [destination stringByAppendingPathComponent:@"b.esp"]],
             @"Option B's esp is copied into the destination");
    FNVCheck(![NSFileManager.defaultManager fileExistsAtPath:
                  [destination stringByAppendingPathComponent:@"a.esp"]],
             @"Option A's esp is not copied into the destination");
    FNVCheck([NSFileManager.defaultManager fileExistsAtPath:
                  [destination stringByAppendingPathComponent:@"config/b.ini"]],
             @"conditional file lands in config/");
}

#pragma mark - Test 4: Nexus Collection inspection

static NSDictionary *FNVCollectionFixture(void) {
    return @{
        @"info": @{
            @"name": @"FNV ARM64 Essentials",
            @"author": @"Collection Curator",
            @"domainName": @"newvegas",
            @"summary": @"A small synthetic collection for offline tests.",
            @"version": @"1.4",
        },
        @"mods": @[
            @{
                @"name": @"JIP LN NVSE Plugin",
                @"version": @"57.3",
                @"author": @"jazzisparis",
                @"source": @{@"type": @"nexus", @"modId": @(58277), @"fileId": @(100001),
                             @"logicalFilename": @"JIP_LN_NVSE-58277-57-3.7z",
                             @"url": @"https://www.nexusmods.com/newvegas/mods/58277"},
            },
            @{
                @"name": @"ENBSeries",
                @"version": @"0.496",
                @"author": @"BorisVorontsov",
                @"source": @{@"type": @"nexus", @"modId": @(55606), @"fileId": @(100002),
                             @"logicalFilename": @"ENBSeries-55606-0-496.7z"},
            },
            @{
                @"name": @"Stewie Tweaks",
                @"version": @"8.1",
                @"author": @"Stewie",
                @"source": @{@"type": @"nexus", @"modId": @(74359), @"fileId": @(100003),
                             @"logicalFilename": @"StewieTweaks-74359-8-1.7z"},
            },
            @{
                @"name": @"Fellout",
                @"version": @"1.21R2",
                @"author": @"Hattix",
                @"source": @{@"type": @"nexus", @"modId": @(2672), @"fileId": @(100004),
                             @"logicalFilename": @"Fellout_1_21R2-2672.7z"},
            },
            @{
                @"name": @"NMC Textures",
                @"version": @"1.0",
                @"author": @"NeilMc",
                @"source": @{@"type": @"nexus", @"modId": @(43135), @"fileId": @(100005),
                             @"logicalFilename": @"NMC_Textures-43135-1-0.7z"},
            },
        ],
    };
}

static FNVExternalModItem *FNVFindItem(FNVExternalModlistReport *report, NSString *nameFragment) {
    for (FNVExternalModItem *item in report.items) {
        if ([item.name rangeOfString:nameFragment options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return item;
        }
    }
    return nil;
}

static void FNVTestNexusCollection(void) {
    NSString *dir = FNVWorkPath(@"Collection");
    FNVEnsureDirectory(dir);
    NSString *collectionPath = [dir stringByAppendingPathComponent:@"collection.json"];
    FNVWriteJSON(collectionPath, FNVCollectionFixture());

    NSString *downloads = FNVWorkPath(@"Downloads/FalloutNV");
    FNVEnsureDirectory(downloads);
    // Fellout is already cached: its inspection must resolve the local archive.
    FNVWriteText([downloads stringByAppendingPathComponent:@"Fellout_1_21R2-2672.7z"], @"fellout");

    NSError *error = nil;
    FNVExternalModlistReport *report =
        [FNVModlistIO inspectExternalModlistAtURL:[NSURL fileURLWithPath:collectionPath]
                                          gameDir:@"FalloutNV"
                                     downloadsDir:[NSURL fileURLWithPath:downloads]
                                         outError:&error];
    FNVCheck(report != nil && error == nil, @"collection.json is inspected");
    if (!report) return;

    FNVCheck([report.sourceFormat isEqualToString:@"Nexus Collection"], @"source format is Nexus Collection");
    FNVCheck([report.title isEqualToString:@"FNV ARM64 Essentials"], @"collection name parsed");
    FNVCheck([report.author isEqualToString:@"Collection Curator"], @"collection author parsed");
    FNVCheck([report.game isEqualToString:@"newvegas"], @"collection domainName parsed");
    FNVCheck([report.version isEqualToString:@"1.4"], @"collection version parsed");
    FNVCheck([report.summary containsString:@"synthetic collection"], @"collection summary parsed");
    FNVCheck(report.totalCount == 5, @"collection counts all five mods");

    FNVExternalModItem *jip = FNVFindItem(report, @"JIP LN");
    FNVCheck(jip != nil && jip.compatibility == FNVModCompatWarningX86Dll,
             @"JIP LN NVSE is flagged as an x86 DLL mod");
    FNVCheck(jip.nexusModId == 58277 && jip.nexusFileId == 100001, @"JIP LN Nexus ids parsed");
    FNVCheck([jip.archiveName isEqualToString:@"JIP_LN_NVSE-58277-57-3.7z"],
             @"JIP LN logicalFilename parsed");
    FNVCheck(jip.compatReason.length > 0, @"JIP LN carries an explanation");

    FNVExternalModItem *enb = FNVFindItem(report, @"ENBSeries");
    FNVCheck(enb != nil && enb.compatibility == FNVModCompatWarningX86Dll,
             @"ENBSeries is flagged as an x86 DLL mod");

    FNVExternalModItem *stewie = FNVFindItem(report, @"Stewie");
    FNVCheck(stewie != nil && stewie.compatibility == FNVModCompatWarningX86Dll,
             @"Stewie Tweaks is flagged as an x86 DLL mod");

    FNVExternalModItem *fellout = FNVFindItem(report, @"Fellout");
    FNVCheck(fellout != nil && fellout.compatibility == FNVModCompatCompatible,
             @"Fellout is compatible");
    FNVCheck([fellout.localArchivePath isEqualToString:
                  [downloads stringByAppendingPathComponent:@"Fellout_1_21R2-2672.7z"]],
             @"Fellout's cached archive is detected in Downloads/");

    FNVExternalModItem *nmc = FNVFindItem(report, @"NMC Textures");
    FNVCheck(nmc != nil && nmc.compatibility == FNVModCompatCompatible, @"NMC Textures is compatible");
    FNVCheck(nmc.localArchivePath.length == 0, @"NMC Textures has no cached archive");

    FNVCheck(report.compatibleCount == 2, @"collection compatible count is 2");
    FNVCheck(report.incompatibleCount == 3, @"collection x86 warning count is 3");
    FNVCheck(report.localAvailableCount == 1, @"collection local cache count is 1");

    NSString *text = [FNVModlistIO formatExternalReport:report];
    FNVCheck([text containsString:@"Nexus Collection"], @"report text has the source format");
    FNVCheck([text containsString:@"JIP LN NVSE"], @"report text lists the mods");
    FNVCheck([text containsString:@"[cached]"], @"report text marks cached archives");

    // A .7z/.zip that merely contains collection.json must resolve the same way.
    NSString *zipPath = FNVZipItem(dir, @"collection.json", @"collection.zip");
    error = nil;
    FNVExternalModlistReport *zipReport =
        [FNVModlistIO inspectExternalModlistAtURL:[NSURL fileURLWithPath:zipPath]
                                          gameDir:@"FalloutNV"
                                     downloadsDir:[NSURL fileURLWithPath:downloads]
                                         outError:&error];
    FNVCheck(zipReport != nil && zipReport.totalCount == 5,
             @"collection.json inside a .zip archive is inspected");
    FNVCheck([zipReport.title isEqualToString:@"FNV ARM64 Essentials"],
             @"zipped collection keeps its metadata");
}

#pragma mark - Test 5: synthetic Wabbajack package

static NSDictionary *FNWabbajackFixture(void) {
    return @{
        @"Name": @"NV Test List",
        @"Author": @"Wabbajack Tester",
        @"Version": @"2.5.1",
        @"GameType": @"FalloutNV",
        @"Description": @"Synthetic Wabbajack modlist for offline tests.",
        @"Archives": @[
            @{
                @"Name": @"JIP_LN_NVSE-58277-57-3.7z",
                @"Hash": @"AAAA1111",
                @"State": @{@"$type": @"NexusDownloader+State,Nexus",
                            @"ModID": @58277, @"FileID": @100001, @"GameName": @"FalloutNV",
                            @"Author": @"jazzisparis", @"Name": @"JIP LN NVSE Plugin",
                            @"Version": @"57.3",
                            @"Url": @"https://www.nexusmods.com/newvegas/mods/58277"},
            },
            @{
                @"Name": @"Fellout_1_21R2-2672.7z",
                @"Hash": @"BBBB2222",
                @"State": @{@"$type": @"NexusDownloader+State,Nexus",
                            @"ModID": @2672, @"FileID": @100004, @"GameName": @"FalloutNV",
                            @"Author": @"Hattix", @"Name": @"Fellout", @"Version": @"1.21R2"},
            },
            @{
                @"Name": @"NMC_Textures-43135-1-0.7z",
                @"Hash": @"CCCC3333",
                @"State": @{@"$type": @"HttpDownloader+State,Http",
                            @"Url": @"https://example.invalid/NMC_Textures-43135-1-0.7z"},
            },
            @{
                @"Name": @"Engine_Fixes-99999-1-0.7z",
                @"Hash": @"DDDD4444",
                @"State": @{@"$type": @"NexusDownloader+State,Nexus",
                            @"ModID": @99999, @"FileID": @100099, @"GameName": @"FalloutNV",
                            @"Author": @"someone", @"Name": @"Unofficial Engine Fixes",
                            @"Version": @"1.0"},
            },
        ],
        @"Directives": @[
            @{@"$type": @"PatchedFromArchive+Directive,Directives",
              @"ArchiveName": @"Fellout_1_21R2-2672.7z",
              @"PatchFileName": @"patches/fellout.patch"},
            @{@"$type": @"CreateBSA+Directive,Directives",
              @"TempFile": @"temp.bsa"},
            @{@"$type": @"PatchedFromArchive+Directive,Directives",
              @"ArchiveName": @"JIP_LN_NVSE-58277-57-3.7z",
              @"PatchFileName": @"patches/jip.patch"},
        ],
    };
}

static void FNVTestWabbajack(void) {
    NSString *dir = FNVWorkPath(@"Wabbajack");
    FNVEnsureDirectory(dir);

    // Wabbajack writes its "-modlist" JSON under the literal name "modlist".
    NSString *staging = [dir stringByAppendingPathComponent:@"staging"];
    FNVWriteJSON([staging stringByAppendingPathComponent:@"modlist"], FNWabbajackFixture());
    NSString *packagePath = FNVZipItem(dir, @"staging", @"NV_Test_List.wabbajack");
    FNVCheck([[NSFileManager defaultManager] fileExistsAtPath:packagePath],
             @"synthetic .wabbajack package created with bsdtar");

    NSString *downloads = FNVWorkPath(@"Downloads/Wabbajack");
    FNVEnsureDirectory(downloads);
    NSString *cachedFallout = [downloads stringByAppendingPathComponent:@"Fellout_1_21R2-2672.7z"];
    FNVWriteText(cachedFallout, @"wabbajack-cached-fellout");

    NSError *error = nil;
    FNVExternalModlistReport *report =
        [FNVModlistIO inspectExternalModlistAtURL:[NSURL fileURLWithPath:packagePath]
                                          gameDir:@"FalloutNV"
                                     downloadsDir:[NSURL fileURLWithPath:downloads]
                                         outError:&error];
    FNVCheck(report != nil && error == nil, @".wabbajack package is inspected");
    if (!report) return;

    FNVCheck([report.sourceFormat isEqualToString:@"Wabbajack"], @"source format is Wabbajack");
    FNVCheck([report.title isEqualToString:@"NV Test List"], @"Wabbajack Name parsed");
    FNVCheck([report.author isEqualToString:@"Wabbajack Tester"], @"Wabbajack Author parsed");
    FNVCheck([report.version isEqualToString:@"2.5.1"], @"Wabbajack Version parsed");
    FNVCheck([report.game isEqualToString:@"FalloutNV"], @"Wabbajack GameType parsed");
    FNVCheck(report.totalCount == 4, @"Wabbajack counts every archive");

    FNVExternalModItem *fellout = FNVFindItem(report, @"Fellout");
    FNVCheck(fellout != nil, @"Fellout archive parsed from the Wabbajack list");
    if (fellout) {
        FNVCheck([fellout.localArchivePath isEqualToString:cachedFallout],
                 @"Wabbajack item matches the local Downloads cache");
        FNVCheck(fellout.compatibility == FNVModCompatWarningPatchOrTool,
                 @"a PatchedFromArchive target is reported as a patch warning");
    }

    FNVExternalModItem *jip = FNVFindItem(report, @"JIP LN");
    FNVCheck(jip != nil, @"JIP LN archive parsed");
    if (jip) {
        FNVCheck(jip.nexusModId == 58277 && jip.nexusFileId == 100001,
                 @"Wabbajack State ModID/FileID parsed");
        FNVCheck(jip.compatibility != FNVModCompatCompatible,
                 @"JIP LN is counted as needing attention");
        FNVCheck(jip.compatReason.length > 0, @"JIP LN carries a reason");
    }

    FNVExternalModItem *nmc = FNVFindItem(report, @"NMC");
    FNVCheck(nmc != nil && nmc.compatibility == FNVModCompatCompatible,
             @"NMC Textures stays compatible");
    if (nmc) {
        FNVCheck([nmc.directURL isEqualToString:@"https://example.invalid/NMC_Textures-43135-1-0.7z"],
                 @"Wabbajack direct URL parsed");
    }

    FNVExternalModItem *fixes = FNVFindItem(report, @"Engine Fixes");
    FNVCheck(fixes != nil && fixes.compatibility == FNVModCompatWarningX86Dll,
             @"Engine Fixes is flagged as an x86 DLL mod");

    FNVCheck(report.patchWarningCount == 2, @"two PatchedFromArchive directives are counted");
    FNVCheck(report.localAvailableCount == 1, @"one Wabbajack archive is cached locally");
    FNVCheck(report.compatibleCount + report.incompatibleCount == report.totalCount,
             @"Wabbajack compatible + incompatible covers every item");

    NSString *text = [FNVModlistIO formatExternalReport:report];
    FNVCheck([text containsString:@"Wabbajack"], @"Wabbajack report text has the source format");
    FNVCheck([text containsString:@"binary patch directive"], @"Wabbajack report mentions patches");

    // A raw (unpacked) Wabbajack JSON must be recognized by its Archives/Directives keys.
    NSString *rawPath = [dir stringByAppendingPathComponent:@"modlist.json"];
    FNVWriteJSON(rawPath, FNWabbajackFixture());
    error = nil;
    FNVExternalModlistReport *rawReport =
        [FNVModlistIO inspectExternalModlistAtURL:[NSURL fileURLWithPath:rawPath]
                                          gameDir:@"FalloutNV"
                                     downloadsDir:[NSURL fileURLWithPath:downloads]
                                         outError:&error];
    FNVCheck(rawReport != nil && [rawReport.sourceFormat isEqualToString:@"Wabbajack"],
             @"a raw Wabbajack modlist.json is recognized");
    FNVCheck(rawReport.totalCount == 4, @"raw Wabbajack JSON keeps all archives");

    // Unsupported input must fail cleanly with an error.
    NSString *junkPath = [dir stringByAppendingPathComponent:@"junk.json"];
    FNVWriteJSON(junkPath, @{@"hello": @"world"});
    error = nil;
    FNVCheck([FNVModlistIO inspectExternalModlistAtURL:[NSURL fileURLWithPath:junkPath]
                                              gameDir:@"FalloutNV"
                                         downloadsDir:[NSURL fileURLWithPath:downloads]
                                             outError:&error] == nil && error != nil,
             @"an unrecognized JSON list is rejected with an error");
}

#pragma mark - Test 6: compatibility keyword table

static void FNVTestCompatibilityKeywords(void) {
    NSArray<NSString *> *flagged = @[
        @"xNVSE", @"JIP LN NVSE", @"JohnnyGuitar NVSE", @"Stewie Tweaks", @"lStewieAl's Tweaks",
        @"NVTF", @"New Vegas Tick Fix", @"NVHR", @"Heap Replacer", @"Crash Logger", @"ENBSeries",
        @"ReShade", @"DXVK", @"Command Extender", @"kNVSE", @"ShowOff", @"Yvileaps Engine Fixes",
        @"Address Library", @"MCM Helper", @"SkyUI", @"OBGE", @"4GB Patch", @"Mod Limit Fix",
        @"F4SE Script Extender", @"some dll plugin",
    ];
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    for (NSString *name in flagged) {
        NSString *reason = nil;
        if ([FNVModlistIO analyzeCompatibilityForModName:name archiveName:nil reason:&reason] !=
            FNVModCompatWarningX86Dll || reason.length == 0) {
            [failures addObject:name];
        }
    }
    FNVCheck(failures.count == 0, [NSString stringWithFormat:@"all x86 DLL keyword families are flagged%@",
        failures.count ? [NSString stringWithFormat:@" (missed: %@)",
                          [failures componentsJoinedByString:@", "]] : @""]);

    NSArray<NSString *> *plain = @[@"Fellout", @"NMC Textures", @"Weapon Retexture Project",
                                  @"Nevada Skies", @"Interior Lighting Overhaul"];
    failures = [NSMutableArray array];
    for (NSString *name in plain) {
        NSString *reason = nil;
        if ([FNVModlistIO analyzeCompatibilityForModName:name archiveName:nil reason:&reason] !=
            FNVModCompatCompatible) {
            [failures addObject:name];
        }
    }
    FNVCheck(failures.count == 0, @"pure asset mods stay compatible");

    FNVCheck([FNVModlistIO analyzeCompatibilityForModName:@"ENB Binary"
                                              archiveName:@"Some-ENB-Preset.7z"
                                                   reason:NULL] == FNVModCompatWarningX86Dll,
             @"ENB/ReShade mods are flagged from the mod name");
    FNVCheck([FNVModlistIO analyzeCompatibilityForModName:@"Texture Pack"
                                              archiveName:@"Texture-Pack-ENB-Hint.7z"
                                                   reason:NULL] == FNVModCompatCompatible,
             @"an ENB-ish archive name alone does not flag a pure texture pack");
    FNVCheck([FNVModlistIO analyzeCompatibilityForModName:@"Binary Blob"
                                              archiveName:@"just-a-dll.dll"
                                                   reason:NULL] == FNVModCompatWarningX86Dll,
             @"a bare .dll download is flagged");
}

#pragma mark - main

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSString *root = NSTemporaryDirectory();
        gWorkRoot = [root stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"macbeth-modlist-test-%@", NSUUID.UUID.UUIDString]];
        FNVEnsureDirectory(gWorkRoot);
        printf("# work root: %s\n", gWorkRoot.UTF8String);

        FNVTestExportImportRoundTrip();
        FNVTestReShadePresetField();
        FNVTestSHA256AndLocate();
        FNVTestFomodReplay();
        FNVTestNexusCollection();
        FNVTestWabbajack();
        FNVTestCompatibilityKeywords();

        [NSFileManager.defaultManager removeItemAtPath:gWorkRoot error:NULL];
        printf("\n%lu checks, %lu failures\n", (unsigned long)gChecks, (unsigned long)gFailures);
    }
    return gFailures == 0 ? 0 : 1;
}
