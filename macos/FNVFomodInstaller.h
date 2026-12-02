#pragma once

#import <AppKit/AppKit.h>

// Phase 2A: full guided FOMOD installer.
//
// Parses fomod/ModuleConfig.xml (+ optional sibling info.xml), evaluates the dependency
// graph, selections, condition flags and conditional file installs, and either renders a modal
// AppKit wizard or (headless) produces a default-selection install plan for automated tests.
//
// The installer is deliberately free of any host runtime dependency: it only speaks
// Foundation/AppKit and the two blocks below, so it can be exercised standalone by
// tests/fomod_parser_test.py.

typedef NS_ENUM(NSInteger, FNVFomodFileState) {
    FNVFomodFileStateMissing = 0,
    FNVFomodFileStateInactive = 1,
    FNVFomodFileStateActive = 2,
};

// Resolves the state of a path (relative to the game's Data/ root) for <fileDependency>.
typedef FNVFomodFileState (^FNVFomodFileStateResolver)(NSString *relativePath);

@interface FNVFomodCopyOp : NSObject
@property (nonatomic, copy) NSString *source;       // normalized relative path inside packageRoot
@property (nonatomic, copy) NSString *destination;  // normalized relative path inside virtual Data/ root ("" = root)
@property (nonatomic) BOOL isFolder;
@property (nonatomic) NSInteger priority;
@end

@interface FNVFomodInstallPlan : NSObject
@property (nonatomic, copy) NSString *modName;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSArray<FNVFomodCopyOp *> *operations;
// Phase 3B: JSON-safe record of what the user picked, so a profile can be replayed headlessly.
// stepKey (step name, or "<name> #<index>" for duplicate names) -> groupKey (group name) ->
// array of selected plugin names. An empty array is the explicit "None" of SelectAtMostOne.
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, NSArray<NSString *> *> *> *selectedChoices;
@end

@interface FNVFomodInstaller : NSObject

// Headless/non-UI evaluation using default selections (for automated unit tests).
// Returns nil and populates outError when ModuleConfig.xml cannot be parsed.
+ (FNVFomodInstallPlan *)evaluateDefaultPlanForPackageRoot:(NSString *)packageRoot
                                                configPath:(NSString *)configPath
                                            fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                                                  outError:(NSError **)outError;

// Phase 3B: replays a recorded selection (see FNVFomodInstallPlan.selectedChoices) without any UI.
// Steps are matched by name or stringified index; groups by name (case-insensitive) and plugins
// by name (case-insensitive). Any group missing from selectedChoices falls back to its default
// selection, so an older or partial record still produces a complete install plan.
+ (FNVFomodInstallPlan *)replayPlanForPackageRoot:(NSString *)packageRoot
                                       configPath:(NSString *)configPath
                                  selectedChoices:(NSDictionary<NSString *, NSDictionary<NSString *, NSArray<NSString *> *> *> *)selectedChoices
                                   fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                                         outError:(NSError **)outError;

// Presents the modal AppKit FOMOD wizard. Returns nil on Cancel or parse error.
// Sets *outParseFailed = YES only when ModuleConfig.xml could not be parsed.
+ (FNVFomodInstallPlan *)runWizardForPackageRoot:(NSString *)packageRoot
                                      configPath:(NSString *)configPath
                                     archiveName:(NSString *)archiveName
                                  fileStateBlock:(FNVFomodFileStateResolver)fileStateBlock
                                  outParseFailed:(BOOL *)outParseFailed;

// Materializes plan into destinationDir (virtual Data/ root), sorting operations stably by
// ascending priority, resolving source paths case-insensitively, merging directories,
// overwriting on conflict, skipping fomod/__MACOSX/.DS_Store, and collecting any copied
// top-level .esm/.esp filenames into outInstalledPlugins.
+ (BOOL)applyPlan:(FNVFomodInstallPlan *)plan
      packageRoot:(NSString *)packageRoot
   destinationDir:(NSString *)destinationDir
 installedPlugins:(NSMutableArray<NSString *> *)outInstalledPlugins;

@end
