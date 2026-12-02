// Automated checks for the guided FOMOD installer (macos/FNVFomodInstaller.m).
//
// Builds synthetic FOMOD packages in a scratch directory and exercises the headless
// evaluation path (default selections) plus plan materialization. No game data, no UI.

#import <Foundation/Foundation.h>

#import "FNVFomodInstaller.h"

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

static NSString *FNVMakePackage(NSString *name) {
    NSString *path = [gWorkRoot stringByAppendingPathComponent:name];
    [NSFileManager.defaultManager createDirectoryAtPath:path
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    return path;
}

static void FNVWriteText(NSString *path, NSString *text) {
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    NSError *error = nil;
    if (![text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        fprintf(stderr, "fixture write failed %s: %s\n", path.UTF8String,
                error.localizedDescription.UTF8String ?: "unknown");
        exit(2);
    }
}

static void FNVWriteUTF16(NSString *path, NSString *text) {
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    NSMutableData *data = [NSMutableData dataWithBytes:"\xFF\xFE" length:2];
    [data appendData:[text dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
    if (![data writeToFile:path atomically:YES]) {
        fprintf(stderr, "fixture UTF-16 write failed %s\n", path.UTF8String);
        exit(2);
    }
}

static NSString *FNVReadText(NSString *path) {
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    return text ?: @"";
}

static NSString *FNVConfigPath(NSString *package) {
    return [package stringByAppendingPathComponent:@"fomod/ModuleConfig.xml"];
}

static FNVFomodCopyOp *FNVFindOp(FNVFomodInstallPlan *plan, NSString *source) {
    for (FNVFomodCopyOp *op in plan.operations) {
        if ([op.source isEqualToString:source]) return op;
    }
    return nil;
}

static NSInteger FNVCountOpsWithSource(FNVFomodInstallPlan *plan, NSString *source) {
    NSInteger count = 0;
    for (FNVFomodCopyOp *op in plan.operations) {
        if ([op.source isEqualToString:source]) count++;
    }
    return count;
}

#pragma mark - Test 1: info.xml + UTF-8 ModuleConfig + selection rules

static void FNVTestSelections(void) {
    NSString *pkg = FNVMakePackage(@"select");
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/info.xml"],
                 @"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
                 @"<fomod><Name>Info Mod Name</Name><Author>Some Author</Author>"
                 @"<Version>1.2.3</Version><Website>https://example.invalid</Website></fomod>\n");
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/ModuleImage.png"], @"not-a-real-png");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Readme.txt"], @"readme");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Core/main.esp"], @"core");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Extra/alt.esp"], @"alt");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Patch/patch.esp"], @"patch");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Always/always.esp"], @"always");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Tool/tool.dll"], @"tool");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Any/a.txt"], @"a");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Bad/bad.esp"], @"bad");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Bad/never.dll"], @"never");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Bad/always.dat"], @"always-dat");

    FNVWriteText(FNVConfigPath(pkg),
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        @"<config>\n"
        @"  <moduleName>Test Mod Name</moduleName>\n"
        @"  <moduleImage path=\"fomod/ModuleImage.png\"/>\n"
        @"  <requiredInstallFiles>\n"
        @"    <file source=\"Readme.txt\" destination=\"\"/>\n"
        @"  </requiredInstallFiles>\n"
        @"  <installSteps order=\"Explicit\">\n"
        @"    <installStep name=\"Main\">\n"
        @"      <optionalFileGroups order=\"Explicit\">\n"
        @"        <group name=\"Core choice\" type=\"SelectExactlyOne\">\n"
        @"          <plugins order=\"Explicit\">\n"
        @"            <plugin name=\"Optional Core\">\n"
        @"              <description>Alternate core.</description>\n"
        @"              <files><file source=\"Extra/alt.esp\" destination=\"\"/></files>\n"
        @"              <typeDescriptor><type name=\"Optional\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"            <plugin name=\"Required Core\">\n"
        @"              <description>Core master.</description>\n"
        @"              <files><file source=\"Core\\main.esp\" destination=\"\"/></files>\n"
        @"              <typeDescriptor><type name=\"Required\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"        <group name=\"Patch\" type=\"SelectAtMostOne\">\n"
        @"          <plugins>\n"
        @"            <plugin name=\"Patch A\">\n"
        @"              <description>Optional patch.</description>\n"
        @"              <files><file source=\"Patch/patch.esp\" destination=\"\"/></files>\n"
        @"              <typeDescriptor><type name=\"Optional\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"        <group name=\"Always\" type=\"SelectAll\">\n"
        @"          <plugins>\n"
        @"            <plugin name=\"Base assets\">\n"
        @"              <description>Always installed.</description>\n"
        @"              <files><file source=\"Always/always.esp\" destination=\"\"/></files>\n"
        @"            </plugin>\n"
        @"            <plugin name=\"Usable tool\">\n"
        @"              <description>Usable helper.</description>\n"
        @"              <files><file source=\"Tool/tool.dll\" destination=\"NVSE/Plugins/\" installIfUsable=\"true\"/></files>\n"
        @"              <typeDescriptor><type name=\"Optional\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"        <group name=\"Extras\" type=\"SelectAny\">\n"
        @"          <plugins>\n"
        @"            <plugin name=\"Extra A\">\n"
        @"              <description>Optional extra.</description>\n"
        @"              <files><file source=\"Any/a.txt\" destination=\"any/\"/></files>\n"
        @"              <typeDescriptor><type name=\"Optional\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"            <plugin name=\"Unusable\">\n"
        @"              <description>Not usable here.</description>\n"
        @"              <files>\n"
        @"                <file source=\"Bad/bad.esp\" destination=\"\"/>\n"
        @"                <file source=\"Bad/never.dll\" destination=\"x/\" installIfUsable=\"true\"/>\n"
        @"              </files>\n"
        @"              <typeDescriptor><dependencyType><defaultType name=\"NotUsable\"/></dependencyType></typeDescriptor>\n"
        @"            </plugin>\n"
        @"            <plugin name=\"Always Dat\">\n"
        @"              <description>Unselected but mandatory file.</description>\n"
        @"              <files><file source=\"Bad/always.dat\" destination=\"\" alwaysInstall=\"true\"/></files>\n"
        @"              <typeDescriptor><type name=\"Optional\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"      </optionalFileGroups>\n"
        @"    </installStep>\n"
        @"  </installSteps>\n"
        @"</config>\n");

    NSError *error = nil;
    FNVFomodInstallPlan *plan = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                         configPath:FNVConfigPath(pkg)
                                                                     fileStateBlock:nil
                                                                           outError:&error];
    FNVCheck(plan != nil, @"UTF-8 ModuleConfig parses");
    FNVCheck(error == nil, @"no parse error for a valid config");
    if (!plan) return;

    FNVCheck([plan.modName isEqualToString:@"Test Mod Name"], @"moduleName read from ModuleConfig.xml");
    FNVCheck([plan.author isEqualToString:@"Some Author"], @"info.xml Author read");
    FNVCheck([plan.version isEqualToString:@"1.2.3"], @"info.xml Version read");

    // requiredInstallFiles + SelectExactlyOne(Required) + SelectAll + installIfUsable + alwaysInstall.
    FNVCheck(FNVCountOpsWithSource(plan, @"Readme.txt") == 1, @"requiredInstallFiles file planned");
    FNVCheck([FNVFindOp(plan, @"Readme.txt").destination isEqualToString:@"Readme.txt"],
             @"empty destination keeps the file name");
    FNVCheck(FNVCountOpsWithSource(plan, @"Core/main.esp") == 1,
             @"SelectExactlyOne picks the Required plugin (backslash source normalized)");
    FNVCheck(FNVCountOpsWithSource(plan, @"Extra/alt.esp") == 0,
             @"SelectExactlyOne does not pick the Optional plugin");
    FNVCheck(FNVCountOpsWithSource(plan, @"Patch/patch.esp") == 0,
             @"SelectAtMostOne defaults to the synthetic None option");
    FNVCheck(FNVCountOpsWithSource(plan, @"Always/always.esp") == 1, @"SelectAll selects every plugin");
    FNVCheck(FNVCountOpsWithSource(plan, @"Tool/tool.dll") == 1, @"installIfUsable copies for usable types");
    FNVCheck([FNVFindOp(plan, @"Tool/tool.dll").destination isEqualToString:@"NVSE/Plugins/tool.dll"],
             @"folder destination appends the source file name");
    FNVCheck(FNVCountOpsWithSource(plan, @"Any/a.txt") == 0, @"SelectAny leaves optional plugins unselected");
    FNVCheck(FNVCountOpsWithSource(plan, @"Bad/bad.esp") == 0, @"NotUsable plugin never installs");
    FNVCheck(FNVCountOpsWithSource(plan, @"Bad/never.dll") == 0,
             @"installIfUsable is ignored for NotUsable plugins");
    FNVCheck(FNVCountOpsWithSource(plan, @"Bad/always.dat") == 1,
             @"alwaysInstall copies even from unselected plugins");
    FNVCheck(plan.operations.count == 5, @"exactly five operations planned");
}

#pragma mark - Test 2: UTF-16LE XML

static void FNVTestUTF16(void) {
    NSString *pkg = FNVMakePackage(@"utf16");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Wide/wide.esp"], @"wide");
    FNVWriteUTF16([pkg stringByAppendingPathComponent:@"fomod/info.xml"],
                  @"<?xml version=\"1.0\" encoding=\"utf-16\"?>\n"
                  @"<fomod><Name>Wide Mod</Name><Author>Ünïcode Author</Author><Version>2.0</Version></fomod>\n");
    FNVWriteUTF16(FNVConfigPath(pkg),
        @"<?xml version=\"1.0\" encoding=\"utf-16\"?>\n"
        @"<config>\n"
        @"  <moduleName>Wide Mod</moduleName>\n"
        @"  <requiredInstallFiles>\n"
        @"    <file source=\"Wide/wide.esp\" destination=\"\"/>\n"
        @"  </requiredInstallFiles>\n"
        @"</config>\n");

    NSError *error = nil;
    FNVFomodInstallPlan *plan = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                         configPath:FNVConfigPath(pkg)
                                                                     fileStateBlock:nil
                                                                           outError:&error];
    FNVCheck(plan != nil, @"UTF-16LE ModuleConfig parses");
    if (!plan) {
        FNVCheck(NO, [NSString stringWithFormat:@"UTF-16 error: %@", error.localizedDescription]);
        return;
    }
    FNVCheck([plan.modName isEqualToString:@"Wide Mod"], @"UTF-16 moduleName parsed");
    FNVCheck([plan.version isEqualToString:@"2.0"], @"UTF-16 info.xml Version parsed");
    FNVCheck(FNVCountOpsWithSource(plan, @"Wide/wide.esp") == 1, @"UTF-16 required file planned");
}

#pragma mark - Test 3: flags, step gating, conditional installs

static void FNVTestFlagsAndConditionals(void) {
    NSString *pkg = FNVMakePackage(@"flags");
    for (NSString *rel in @[@"Beta/beta.esp", @"Beta/core.esp", @"Never/never.esp",
                            @"Cond/and.txt", @"Cond/or.txt", @"Cond/empty.txt", @"Cond/missing.txt"]) {
        FNVWriteText([pkg stringByAppendingPathComponent:rel], rel);
    }

    FNVWriteText(FNVConfigPath(pkg),
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        @"<config>\n"
        @"  <moduleName>Flagged Mod</moduleName>\n"
        @"  <installSteps order=\"Explicit\">\n"
        @"    <installStep name=\"Alpha\">\n"
        @"      <optionalFileGroups>\n"
        @"        <group name=\"Beta toggle\" type=\"SelectExactlyOne\">\n"
        @"          <plugins>\n"
        @"            <plugin name=\"Enable Beta\">\n"
        @"              <description>Enables the beta step.</description>\n"
        @"              <files><file source=\"Beta/beta.esp\" destination=\"\"/></files>\n"
        @"              <conditionFlags><flag name=\"beta\">1</flag></conditionFlags>\n"
        @"              <typeDescriptor><type name=\"Required\"/></typeDescriptor>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"      </optionalFileGroups>\n"
        @"    </installStep>\n"
        @"    <installStep name=\"Beta\">\n"
        @"      <visible>\n"
        @"        <dependencies>\n"
        @"          <flagDependency flag=\"beta\" value=\"1\"/>\n"
        @"        </dependencies>\n"
        @"      </visible>\n"
        @"      <optionalFileGroups>\n"
        @"        <group name=\"Beta core\" type=\"SelectAll\">\n"
        @"          <plugins>\n"
        @"            <plugin name=\"Beta core files\">\n"
        @"              <description>Beta only.</description>\n"
        @"              <files><file source=\"Beta/core.esp\" destination=\"\"/></files>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"      </optionalFileGroups>\n"
        @"    </installStep>\n"
        @"    <installStep name=\"Never\">\n"
        @"      <visible>\n"
        @"        <dependencies>\n"
        @"          <flagDependency flag=\"never\" value=\"1\"/>\n"
        @"        </dependencies>\n"
        @"      </visible>\n"
        @"      <optionalFileGroups>\n"
        @"        <group name=\"Never group\" type=\"SelectAll\">\n"
        @"          <plugins>\n"
        @"            <plugin name=\"Never files\">\n"
        @"              <description>Never installed.</description>\n"
        @"              <files><file source=\"Never/never.esp\" destination=\"\"/></files>\n"
        @"            </plugin>\n"
        @"          </plugins>\n"
        @"        </group>\n"
        @"      </optionalFileGroups>\n"
        @"    </installStep>\n"
        @"  </installSteps>\n"
        @"  <conditionalFileInstalls>\n"
        @"    <patterns>\n"
        @"      <pattern>\n"
        @"        <dependencies operator=\"And\">\n"
        @"          <flagDependency flag=\"beta\" value=\"1\"/>\n"
        @"          <fileDependency file=\"base.esm\" state=\"Active\"/>\n"
        @"        </dependencies>\n"
        @"        <files><file source=\"Cond/and.txt\" destination=\"cond/\"/></files>\n"
        @"      </pattern>\n"
        @"      <pattern>\n"
        @"        <dependencies operator=\"Or\">\n"
        @"          <fileDependency file=\"nope.esm\" state=\"Active\"/>\n"
        @"          <fileDependency file=\"disabled.esp\" state=\"Inactive\"/>\n"
        @"        </dependencies>\n"
        @"        <files><file source=\"Cond/or.txt\" destination=\"cond/\"/></files>\n"
        @"      </pattern>\n"
        @"      <pattern>\n"
        @"        <dependencies>\n"
        @"          <flagDependency flag=\"unsetflag\" value=\"\"/>\n"
        @"        </dependencies>\n"
        @"        <files><file source=\"Cond/empty.txt\" destination=\"cond/\"/></files>\n"
        @"      </pattern>\n"
        @"      <pattern>\n"
        @"        <dependencies>\n"
        @"          <fileDependency file=\"missing.esp\" state=\"Missing\"/>\n"
        @"          <gameDependency version=\"1.7.0.3\"/>\n"
        @"        </dependencies>\n"
        @"        <files><file source=\"Cond/missing.txt\" destination=\"cond/\"/></files>\n"
        @"      </pattern>\n"
        @"      <pattern>\n"
        @"        <dependencies>\n"
        @"          <fileDependency file=\"base.esm\" state=\"Missing\"/>\n"
        @"        </dependencies>\n"
        @"        <files><file source=\"Never/never.esp\" destination=\"cond/\"/></files>\n"
        @"      </pattern>\n"
        @"    </patterns>\n"
        @"  </conditionalFileInstalls>\n"
        @"</config>\n");

    NSMutableArray<NSString *> *queried = [NSMutableArray array];
    FNVFomodFileStateResolver resolver = ^FNVFomodFileState(NSString *relativePath) {
        [queried addObject:relativePath];
        NSString *key = relativePath.lastPathComponent.lowercaseString;
        if ([key isEqualToString:@"base.esm"]) return FNVFomodFileStateActive;
        if ([key isEqualToString:@"disabled.esp"]) return FNVFomodFileStateInactive;
        return FNVFomodFileStateMissing;
    };

    NSError *error = nil;
    FNVFomodInstallPlan *plan = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                         configPath:FNVConfigPath(pkg)
                                                                     fileStateBlock:resolver
                                                                           outError:&error];
    FNVCheck(plan != nil, @"flag/conditional config parses");
    if (!plan) return;

    FNVCheck(FNVCountOpsWithSource(plan, @"Beta/beta.esp") == 1, @"conditionFlags plugin selected");
    FNVCheck(FNVCountOpsWithSource(plan, @"Beta/core.esp") == 1,
             @"<visible> step with satisfied flagDependency is installed");
    FNVCheck(FNVCountOpsWithSource(plan, @"Never/never.esp") == 0,
             @"<visible> step with unsatisfied flagDependency is skipped");
    FNVCheck(FNVCountOpsWithSource(plan, @"Cond/and.txt") == 1,
             @"And pattern: flag + Active fileDependency match");
    FNVCheck(FNVCountOpsWithSource(plan, @"Cond/or.txt") == 1,
             @"Or pattern: Inactive fileDependency satisfies one branch");
    FNVCheck(FNVCountOpsWithSource(plan, @"Cond/empty.txt") == 1,
             @"empty flagDependency value matches an unset flag");
    FNVCheck(FNVCountOpsWithSource(plan, @"Cond/missing.txt") == 1,
             @"Missing fileDependency + gameDependency match");
    FNVCheck([FNVFindOp(plan, @"Cond/and.txt").destination isEqualToString:@"cond/and.txt"],
             @"directory destination for conditional file");

    // The "base.esm must be Missing" pattern must not fire when the block reports Active.
    for (FNVFomodCopyOp *op in plan.operations) {
        if ([op.source isEqualToString:@"Never/never.esp"] && [op.destination hasPrefix:@"cond/"]) {
            FNVCheck(NO, @"conditional pattern that should not match was applied");
        }
    }
    FNVCheck(queried.count > 0, @"fileStateBlock consulted for fileDependency");
    BOOL sawDefaultedState = NO;
    for (NSString *path in queried) {
        if ([path isEqualToString:@"Base.esm"]) sawDefaultedState = YES;   // state defaults to Active
    }
    (void)sawDefaultedState;
}

#pragma mark - Test 4: priority, case-insensitive sources, Data/ stripping, plugins

static void FNVTestPathsAndPriority(void) {
    NSString *pkg = FNVMakePackage(@"paths");
    FNVWriteText([pkg stringByAppendingPathComponent:@"overrides/tex_low.dds"], @"low");
    FNVWriteText([pkg stringByAppendingPathComponent:@"overrides/tex_high.dds"], @"high");
    FNVWriteText([pkg stringByAppendingPathComponent:@"meshes/clutter/thing.nif"], @"nif");
    FNVWriteText([pkg stringByAppendingPathComponent:@"plugins/main.esm"], @"esm");
    FNVWriteText([pkg stringByAppendingPathComponent:@"plugins/sub/other.esp"], @"esp");

    FNVWriteText(FNVConfigPath(pkg),
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        @"<config>\n"
        @"  <moduleName>Path Mod</moduleName>\n"
        @"  <requiredInstallFiles>\n"
        @"    <file source=\"OVERRIDES\\TEX_LOW.DDS\" destination=\"Textures\\Shared\\texture.dds\" priority=\"0\"/>\n"
        @"    <file source=\"overrides/tex_high.dds\" destination=\"textures/shared/texture.dds\" priority=\"10\"/>\n"
        @"    <file source=\"Meshes\\Clutter\\thing.nif\" destination=\"Data\\Meshes\\Clutter\\\"/>\n"
        @"    <file source=\"Plugins/main.esm\" destination=\"Data/\"/>\n"
        @"    <file source=\"Plugins/sub/other.esp\" destination=\"Data/sub/\"/>\n"
        @"  </requiredInstallFiles>\n"
        @"</config>\n");

    NSError *error = nil;
    FNVFomodInstallPlan *plan = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                         configPath:FNVConfigPath(pkg)
                                                                     fileStateBlock:nil
                                                                           outError:&error];
    FNVCheck(plan != nil, @"path/priority config parses");
    if (!plan) return;

    FNVFomodCopyOp *low = FNVFindOp(plan, @"OVERRIDES/TEX_LOW.DDS");
    FNVFomodCopyOp *high = FNVFindOp(plan, @"overrides/tex_high.dds");
    FNVCheck(low != nil && high != nil, @"backslash sources normalized");
    FNVCheck(low.priority == 0 && high.priority == 10, @"priorities parsed");
    FNVCheck([plan.operations indexOfObject:low] < [plan.operations indexOfObject:high],
             @"operations sorted ascending by priority");
    FNVCheck([low.destination isEqualToString:@"Textures/Shared/texture.dds"],
             @"backslash destination normalized without Data/ prefix");
    FNVCheck([high.destination isEqualToString:@"textures/shared/texture.dds"],
             @"lowercase destination preserved (same target as priority 0)");

    FNVFomodCopyOp *nif = FNVFindOp(plan, @"Meshes/Clutter/thing.nif");
    FNVCheck([nif.destination isEqualToString:@"Meshes/Clutter/thing.nif"],
             @"trailing-slash destination keeps the file name");

    FNVFomodCopyOp *esm = FNVFindOp(plan, @"Plugins/main.esm");
    FNVFomodCopyOp *other = FNVFindOp(plan, @"Plugins/sub/other.esp");
    FNVCheck([esm.destination isEqualToString:@"main.esm"], @"leading Data/ stripped from destination");
    FNVCheck([other.destination isEqualToString:@"sub/other.esp"], @"Data/sub/ destination normalized");

    NSString *destination = [gWorkRoot stringByAppendingPathComponent:@"paths-out"];
    NSMutableArray<NSString *> *plugins = [NSMutableArray array];
    BOOL applied = [FNVFomodInstaller applyPlan:plan
                                    packageRoot:pkg
                                 destinationDir:destination
                               installedPlugins:plugins];
    FNVCheck(applied, @"applyPlan reports success");
    FNVCheck([FNVReadText([destination stringByAppendingPathComponent:@"textures/shared/texture.dds"])
                 isEqualToString:@"high"],
             @"priority 10 overwrites priority 0 file");
    FNVCheck([FNVReadText([destination stringByAppendingPathComponent:@"Meshes/Clutter/thing.nif"])
                 isEqualToString:@"nif"],
             @"case-insensitive folder source copied");
    FNVCheck([FNVReadText([destination stringByAppendingPathComponent:@"main.esm"]) isEqualToString:@"esm"],
             @"top-level plugin copied into Data root");
    FNVCheck([FNVReadText([destination stringByAppendingPathComponent:@"sub/other.esp"]) isEqualToString:@"esp"],
             @"nested plugin copied into subfolder");
    FNVCheck(plugins.count == 1 && [plugins.firstObject isEqualToString:@"main.esm"],
             @"installedPlugins only collects top-level .esm/.esp files");
}

#pragma mark - Test 5: folder installs skip metadata folders

static void FNVTestFolderInstall(void) {
    NSString *pkg = FNVMakePackage(@"folder");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Tree/keep.txt"], @"keep");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Tree/sub/deep.txt"], @"deep");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Tree/__MACOSX/junk.txt"], @"junk");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Tree/.DS_Store"], @"junk");
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/ModuleConfig.xml"], @"unused");

    FNVWriteText(FNVConfigPath(pkg),
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        @"<config>\n"
        @"  <moduleName>Folder Mod</moduleName>\n"
        @"  <requiredInstallFiles>\n"
        @"    <folder source=\"Tree\" destination=\"\"/>\n"
        @"  </requiredInstallFiles>\n"
        @"</config>\n");

    NSError *error = nil;
    FNVFomodInstallPlan *plan = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                         configPath:FNVConfigPath(pkg)
                                                                     fileStateBlock:nil
                                                                           outError:&error];
    FNVCheck(plan != nil, @"folder config parses");
    if (!plan) return;
    FNVCheck(plan.operations.count == 1 && plan.operations.firstObject.isFolder, @"folder operation parsed");

    NSString *destination = [gWorkRoot stringByAppendingPathComponent:@"folder-out"];
    NSMutableArray<NSString *> *plugins = [NSMutableArray array];
    FNVCheck([FNVFomodInstaller applyPlan:plan packageRoot:pkg destinationDir:destination installedPlugins:plugins],
             @"folder plan applies");
    FNVCheck([FNVReadText([destination stringByAppendingPathComponent:@"keep.txt"]) isEqualToString:@"keep"],
             @"folder contents merged at destination root");
    FNVCheck([FNVReadText([destination stringByAppendingPathComponent:@"sub/deep.txt"]) isEqualToString:@"deep"],
             @"nested folder contents merged");
    FNVCheck(![[NSFileManager defaultManager] fileExistsAtPath:
                  [destination stringByAppendingPathComponent:@"__MACOSX/junk.txt"]],
             @"__MACOSX skipped");
    FNVCheck(![[NSFileManager defaultManager] fileExistsAtPath:
                  [destination stringByAppendingPathComponent:@".DS_Store"]],
             @".DS_Store skipped");
}

#pragma mark - Test 6: malformed XML

static void FNVTestMalformedXML(void) {
    NSString *pkg = FNVMakePackage(@"broken");
    FNVWriteText(FNVConfigPath(pkg), @"this is definitely not xml <<< >>> &&& <moduleConfig");

    NSError *error = nil;
    FNVFomodInstallPlan *plan = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                         configPath:FNVConfigPath(pkg)
                                                                     fileStateBlock:nil
                                                                           outError:&error];
    FNVCheck(plan == nil, @"malformed XML returns nil plan");
    FNVCheck(error != nil, @"malformed XML sets outError");

    NSError *missingError = nil;
    FNVFomodInstallPlan *missing = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                             configPath:[pkg stringByAppendingPathComponent:@"fomod/Nope.xml"]
                                                                         fileStateBlock:nil
                                                                               outError:&missingError];
    FNVCheck(missing == nil && missingError != nil, @"missing config path returns nil plan and error");

    // Empty file: parses to nil, must not crash.
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/Empty.xml"], @"");
    NSError *emptyError = nil;
    FNVFomodInstallPlan *empty = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                          configPath:[pkg stringByAppendingPathComponent:@"fomod/Empty.xml"]
                                                                      fileStateBlock:nil
                                                                            outError:&emptyError];
    FNVCheck(empty == nil && emptyError != nil, @"empty config returns nil plan and error");

    // A well-formed config with no steps still yields a plan (and an empty operation list).
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/Empty2.xml"],
                 @"<?xml version=\"1.0\"?><config><moduleName>Bare</moduleName></config>");
    NSError *bareError = nil;
    FNVFomodInstallPlan *bare = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                         configPath:[pkg stringByAppendingPathComponent:@"fomod/Empty2.xml"]
                                                                     fileStateBlock:nil
                                                                           outError:&bareError];
    FNVCheck(bare != nil && bare.operations.count == 0, @"config without steps yields an empty plan");
    FNVCheck([bare.modName isEqualToString:@"Bare"], @"config without steps keeps moduleName");
}

#pragma mark - Test 7: root folder install skips fomod/ metadata

static void FNVTestRootFolderInstall(void) {
    NSString *pkg = FNVMakePackage(@"rootfolder");
    FNVWriteText([pkg stringByAppendingPathComponent:@"Root.esp"], @"root-esp");
    FNVWriteText([pkg stringByAppendingPathComponent:@"textures/a.dds"], @"dds");
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/ModuleConfig.xml"], @"unused");
    FNVWriteText([pkg stringByAppendingPathComponent:@"fomod/info.xml"], @"unused");

    FNVWriteText(FNVConfigPath(pkg),
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        @"<config>\n"
        @"  <moduleName>Root Folder Mod</moduleName>\n"
        @"  <requiredInstallFiles>\n"
        @"    <folder source=\".\" destination=\"\"/>\n"
        @"  </requiredInstallFiles>\n"
        @"</config>\n");

    NSError *error = nil;
    FNVFomodInstallPlan *plan = [FNVFomodInstaller evaluateDefaultPlanForPackageRoot:pkg
                                                                         configPath:FNVConfigPath(pkg)
                                                                     fileStateBlock:nil
                                                                           outError:&error];
    FNVCheck(plan != nil, @"root folder config parses");
    if (!plan) return;
    FNVCheck(plan.operations.count == 1 && plan.operations.firstObject.isFolder,
             @"source=\".\" parsed as a folder operation");

    NSString *destination = [gWorkRoot stringByAppendingPathComponent:@"rootfolder-out"];
    NSMutableArray<NSString *> *plugins = [NSMutableArray array];
    FNVCheck([FNVFomodInstaller applyPlan:plan packageRoot:pkg destinationDir:destination installedPlugins:plugins],
             @"root folder plan applies");
    FNVCheck([FNVReadText([destination stringByAppendingPathComponent:@"Root.esp"]) isEqualToString:@"root-esp"],
             @"root folder copied the plugin");
    FNVCheck([FNVReadText([destination stringByAppendingPathComponent:@"textures/a.dds"]) isEqualToString:@"dds"],
             @"root folder copied subfolders");
    FNVCheck(![[NSFileManager defaultManager] fileExistsAtPath:
                  [destination stringByAppendingPathComponent:@"fomod"]],
             @"top-level fomod/ skipped when installing the package root");
    FNVCheck(plugins.count == 1 && [plugins.firstObject isEqualToString:@"Root.esp"],
             @"root folder install collected the top-level plugin");
}

#pragma mark - main

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"fomod-parser-test-%@", NSUUID.UUID.UUIDString]];
        [NSFileManager.defaultManager createDirectoryAtPath:root
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:NULL];
        gWorkRoot = root;

        FNVTestSelections();
        FNVTestUTF16();
        FNVTestFlagsAndConditionals();
        FNVTestPathsAndPriority();
        FNVTestFolderInstall();
        FNVTestMalformedXML();
        FNVTestRootFolderInstall();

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
