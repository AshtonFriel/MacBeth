#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "MBTaskRunner.h"

typedef NS_ENUM(NSInteger, MBSourceTab) {
    MBSourceTabLocal = 0,
    MBSourceTabSteam = 1,
    MBSourceTabGOG = 2,
    MBSourceTabLossless = 3,
};

#pragma mark - FlippedView

@interface MBFlippedView : NSView
@end

@implementation MBFlippedView
- (BOOL)isFlipped { return YES; }
@end

#pragma mark - DropZoneView

@interface MBDropZoneView : NSView
@property (nonatomic, copy) void (^onPathDropped)(NSString *path);
@property (nonatomic, assign) BOOL highlighted;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *detailLabel;
@end

@implementation MBDropZoneView

- (BOOL)isFlipped { return YES; }

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 8.0;
        self.layer.borderWidth = 1.5;
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];

        _titleLabel = [NSTextField labelWithString:@"Drop a game folder, .app bundle, or GOG setup_*.exe here"];
        _titleLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        _titleLabel.alignment = NSTextAlignmentCenter;
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

        _detailLabel = [NSTextField labelWithString:@"Supports Fallout: New Vegas, Fallout 3, Skyrim (32-bit LE), and Oblivion"];
        _detailLabel.font = [NSFont systemFontOfSize:11];
        _detailLabel.textColor = [NSColor secondaryLabelColor];
        _detailLabel.alignment = NSTextAlignmentCenter;
        _detailLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

        [self addSubview:_titleLabel];
        [self addSubview:_detailLabel];
        [self updateAppearance];
    }
    return self;
}

- (void)layout {
    [super layout];
    CGFloat w = self.bounds.size.width;
    self.titleLabel.frame = NSMakeRect(12, 13, MAX(0, w - 24), 19);
    self.detailLabel.frame = NSMakeRect(12, 35, MAX(0, w - 24), 16);
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self updateAppearance];
}

- (void)updateAppearance {
    if (self.highlighted) {
        self.layer.borderColor = [NSColor controlAccentColor].CGColor;
        self.layer.backgroundColor = [[NSColor controlAccentColor] colorWithAlphaComponent:0.10].CGColor;
    } else {
        self.layer.borderColor = [[NSColor separatorColor] colorWithAlphaComponent:0.85].CGColor;
        self.layer.backgroundColor = [[NSColor controlBackgroundColor] colorWithAlphaComponent:0.55].CGColor;
    }
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    if ([pb canReadObjectForClasses:@[[NSURL class]] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]) {
        self.highlighted = YES;
        [self updateAppearance];
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    (void)sender;
    self.highlighted = NO;
    [self updateAppearance];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    self.highlighted = NO;
    [self updateAppearance];
    NSPasteboard *pb = [sender draggingPasteboard];
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                               options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (urls.count > 0 && self.onPathDropped) {
        self.onPathDropped(urls.firstObject.path);
        return YES;
    }
    return NO;
}

@end

#pragma mark - Helpers

static NSString *MBStripANSI(NSString *input) {
    static NSRegularExpression *re = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"\\x1B\\[[0-9;?]*[ -/]*[@-~]|\\x1B\\][^\\x07]*\\x07"
                                                       options:0
                                                         error:nil];
    });
    if (!input.length) return @"";
    return [re stringByReplacingMatchesInString:input options:0 range:NSMakeRange(0, input.length) withTemplate:@""];
}

static NSString *MBGameDisplayName(NSString *gameId) {
    if ([gameId isEqualToString:@"fnv"]) return @"Fallout: New Vegas";
    if ([gameId isEqualToString:@"fallout3"]) return @"Fallout 3: GOTY";
    if ([gameId isEqualToString:@"skyrim"]) return @"Skyrim (32-bit LE)";
    if ([gameId isEqualToString:@"oblivion"]) return @"Oblivion (GOTY)";
    return @"Auto-Detect";
}

static NSString *MBLanguageDisplayName(NSString *code) {
    NSDictionary<NSString *, NSString *> *names = @{
        @"en": @"English (en)",
        @"fr": @"French (fr)",
        @"de": @"German (de)",
        @"es": @"Spanish (es)",
        @"it": @"Italian (it)",
        @"pl": @"Polish (pl)",
        @"cs": @"Czech (cs)",
        @"ru": @"Russian (ru)",
        @"ja": @"Japanese (ja)",
    };
    return names[code] ?: code;
}

static NSString *MBDetectGameAtPath(NSString *rawPath) {
    if (!rawPath.length) return @"";
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:rawPath isDirectory:&isDir]) return @"";

    if (!isDir) {
        NSString *lower = rawPath.lastPathComponent.lowercaseString;
        if ([lower isEqualToString:@"falloutnv.exe"]) return @"fnv";
        if ([lower isEqualToString:@"fallout3.exe"]) return @"fallout3";
        if ([lower isEqualToString:@"tesv.exe"]) return @"skyrim";
        if ([lower isEqualToString:@"oblivion.exe"]) return @"oblivion";
        if ([lower hasSuffix:@".exe"]) {
            if ([lower containsString:@"fallout_3"] || [lower containsString:@"fallout3"]) return @"fallout3";
            if ([lower containsString:@"new_vegas"] || [lower containsString:@"fnv"]) return @"fnv";
            if ([lower containsString:@"oblivion"]) return @"oblivion";
        }
        return @"";
    }

    for (NSString *sub in @[@"", @"app", @"Contents/Resources/GameData"]) {
        NSString *dir = sub.length ? [rawPath stringByAppendingPathComponent:sub] : rawPath;
        if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"FalloutNV.exe"]] &&
            [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Data/FalloutNV.esm"]]) {
            return @"fnv";
        }
        if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Fallout3.exe"]] &&
            [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Data/Fallout3.esm"]]) {
            return @"fallout3";
        }
        if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"TESV.exe"]] &&
            [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Data/Skyrim.esm"]]) {
            return @"skyrim";
        }
        if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Oblivion.exe"]] &&
            [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Data/Oblivion.esm"]]) {
            return @"oblivion";
        }
    }
    return @"";
}

static NSString *const kMacBethRepoURL = @"https://github.com/pedroh77/MacBeth.git";
static NSString *const kMacBethBranch  = @"main";

#pragma mark - AppDelegate

@interface MBInstallerApp : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate>

@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) MBFlippedView *rootView;
@property (nonatomic, strong) NSString *repoRoot;
@property (nonatomic, strong) MBTaskRunner *runner;

// Header
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *headerTitleLabel;
@property (nonatomic, strong) NSTextField *headerSubLabel;

// Toolchain box
@property (nonatomic, strong) NSBox *toolsBox;
@property (nonatomic, strong) NSTextField *toolsStatusLabel;
@property (nonatomic, strong) NSButton *toolsActionButton;
@property (nonatomic, strong) NSButton *toolsRefreshButton;
@property (nonatomic, assign) BOOL hasCLT;
@property (nonatomic, assign) BOOL hasBrew;
@property (nonatomic, strong) NSArray<NSString *> *missingBrewFormulas;

// Source tabs & box
@property (nonatomic, strong) NSSegmentedControl *sourceTabs;
@property (nonatomic, strong) NSBox *sourceBox;
@property (nonatomic, strong) MBFlippedView *localPane;
@property (nonatomic, strong) MBFlippedView *steamPane;
@property (nonatomic, strong) MBFlippedView *gogPane;
@property (nonatomic, strong) MBFlippedView *losslessPane;

// Local pane
@property (nonatomic, strong) MBDropZoneView *dropZone;
@property (nonatomic, strong) NSTextField *localDetectedLabel;
@property (nonatomic, strong) NSPopUpButton *detectedCopiesPopup;
@property (nonatomic, strong) NSButton *browseButton;
@property (nonatomic, strong) NSButton *autoDetectButton;
@property (nonatomic, strong) NSTextField *localGameLabel;
@property (nonatomic, strong) NSPopUpButton *localGamePopup;
@property (nonatomic, strong) NSString *selectedLocalPath;
@property (nonatomic, strong) NSString *detectedLocalGame;
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, NSString *> *> *detectedCopies;

// Steam pane
@property (nonatomic, strong) NSTextField *steamGameLabel;
@property (nonatomic, strong) NSPopUpButton *steamGamePopup;
@property (nonatomic, strong) NSTextField *steamEditionLabel;
@property (nonatomic, strong) NSPopUpButton *steamEditionPopup;
@property (nonatomic, strong) NSTextField *steamLangLabel;
@property (nonatomic, strong) NSPopUpButton *steamLangPopup;
@property (nonatomic, strong) NSTextField *steamUserLabel;
@property (nonatomic, strong) NSTextField *steamUserField;
@property (nonatomic, strong) NSTextField *steamNoteLabel;

// GOG pane
@property (nonatomic, strong) NSTextField *gogGameLabel;
@property (nonatomic, strong) NSPopUpButton *gogGamePopup;
@property (nonatomic, strong) NSTextField *gogEditionLabel;
@property (nonatomic, strong) NSPopUpButton *gogEditionPopup;
@property (nonatomic, strong) NSTextField *gogLangLabel;
@property (nonatomic, strong) NSPopUpButton *gogLangPopup;
@property (nonatomic, strong) NSTextField *gogStep1Label;
@property (nonatomic, strong) NSButton *gogOpenBrowserButton;
@property (nonatomic, strong) NSTextField *gogStep1Hint;
@property (nonatomic, strong) NSTextField *gogStep2Label;
@property (nonatomic, strong) NSTextField *gogAuthURLField;

// Lossless pane
@property (nonatomic, strong) NSTextField *losslessDescLabel;
@property (nonatomic, strong) NSTextField *losslessStatusLabel;
@property (nonatomic, strong) NSTextField *losslessUserLabel;
@property (nonatomic, strong) NSTextField *losslessSteamUserField;

// Destination row
@property (nonatomic, strong) NSTextField *destLabel;
@property (nonatomic, strong) NSTextField *destPathField;
@property (nonatomic, strong) NSButton *destChooseButton;
@property (nonatomic, strong) NSString *destDir;

// Options box
@property (nonatomic, strong) NSBox *optionsBox;
@property (nonatomic, strong) NSButton *optMtld3d;
@property (nonatomic, strong) NSButton *optReShade;
@property (nonatomic, strong) NSButton *optUnpackDRM;
@property (nonatomic, strong) NSButton *optSteamIntegration;
@property (nonatomic, strong) NSButton *optSteamCloud;
@property (nonatomic, strong) NSButton *optDMG;
@property (nonatomic, strong) NSButton *optKeepCache;
@property (nonatomic, strong) NSButton *optKeepGhidra;
@property (nonatomic, assign) BOOL userToggledSteam;

// Progress & interactive PTY input
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSProgressIndicator *progressBar;
@property (nonatomic, strong) NSBox *ptyBox;
@property (nonatomic, assign) BOOL ptyVisible;
@property (nonatomic, strong) NSTextField *ptyPromptLabel;
@property (nonatomic, strong) NSSecureTextField *ptySecureField;
@property (nonatomic, strong) NSTextField *ptyPlainField;
@property (nonatomic, strong) NSButton *ptyShowToggle;
@property (nonatomic, strong) NSButton *ptySendButton;

// Log area
@property (nonatomic, strong) NSScrollView *logScrollView;
@property (nonatomic, strong) NSTextView *logTextView;
@property (nonatomic, assign) BOOL logVisible;

// Bottom bar
@property (nonatomic, strong) NSButton *detailsToggleButton;
@property (nonatomic, strong) NSButton *revealButton;
@property (nonatomic, strong) NSButton *openGameButton;
@property (nonatomic, strong) NSButton *stopButton;
@property (nonatomic, strong) NSButton *installButton;

// Run state
@property (nonatomic, strong) NSMutableString *lineBuffer;
@property (nonatomic, assign) BOOL isRunning;
@property (nonatomic, assign) BOOL activeTaskIsToolInstall;
@property (nonatomic, assign) NSInteger currentStep;
@property (nonatomic, assign) NSInteger totalSteps;
@property (nonatomic, strong) NSString *completedOutputPath;
@property (nonatomic, strong) NSString *lastErrorMessage;
@property (nonatomic, assign) BOOL inDownloadPhase;
@property (atomic, strong) NSTask *activeSyncTask;
@property (atomic, assign) BOOL syncCancelled;

@end

@implementation MBInstallerApp

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    self.destDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"];
    self.repoRoot = [self resolveRepoRoot];
    self.runner = [[MBTaskRunner alloc] init];
    self.lineBuffer = [NSMutableString string];
    self.missingBrewFormulas = @[];
    self.detectedCopies = @[];

    __weak typeof(self) weakSelf = self;
    self.runner.onOutputChunk = ^(NSString *chunk) {
        [weakSelf handleOutputChunk:chunk];
    };
    self.runner.onExit = ^(int exitCode, BOOL cancelled) {
        [weakSelf finishProcessWithStatus:exitCode cancelled:cancelled];
    };

    [self buildMainMenu];
    [self buildWindow];
    [self refreshSteamOptions];
    [self refreshGOGOptions];
    [self refreshLosslessStatus];
    [self switchToSourceTab:MBSourceTabLocal];
    [self checkToolchainAsync];
    [self scanLocalCopiesAsync];

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    if (!self.isRunning) return NSTerminateNow;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Installation in Progress";
    alert.informativeText = @"Stopping now will terminate the active build process. Do you want to quit?";
    [alert addButtonWithTitle:@"Quit & Stop"];
    [alert addButtonWithTitle:@"Continue Running"];
    if ([alert runModal] == NSAlertFirstButtonReturn) {
        self.syncCancelled = YES;
        [self.activeSyncTask terminate];
        [self.runner stop];
        return NSTerminateNow;
    }
    return NSTerminateCancel;
}

- (void)windowDidResize:(NSNotification *)notification {
    (void)notification;
    [self layoutControlsForContentSize:self.rootView.bounds.size];
}

- (NSString *)resolveRepoRoot {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *resPath = [[NSBundle mainBundle] resourcePath];
    if (resPath.length) {
        NSString *bundled = [resPath stringByAppendingPathComponent:@"macbeth"];
        if ([fm isExecutableFileAtPath:[bundled stringByAppendingPathComponent:@"quick-install.sh"]]) {
            return bundled;
        }
    }
    NSString *cur = [[[NSBundle mainBundle] bundlePath] stringByDeletingLastPathComponent];
    for (int i = 0; i < 5 && cur.length > 1; i++) {
        if ([fm isExecutableFileAtPath:[cur stringByAppendingPathComponent:@"quick-install.sh"]]) {
            return cur;
        }
        cur = [cur stringByDeletingLastPathComponent];
    }
    return [fm currentDirectoryPath];
}

- (NSString *)cachedRepoPath {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/MacBeth/repo"];
}

- (BOOL)shouldAutoUpdateRepo {
    NSString *skip = [NSProcessInfo processInfo].environment[@"MACBETH_SKIP_UPDATE"];
    return ![skip isEqualToString:@"1"];
}

- (BOOL)runSyncCommand:(NSString *)exe args:(NSArray<NSString *> *)args output:(NSString **)outStr {
    if (self.syncCancelled) return NO;
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:exe];
    task.arguments = args;
    NSMutableDictionary<NSString *, NSString *> *env = [[NSProcessInfo processInfo].environment mutableCopy];
    env[@"GIT_TERMINAL_PROMPT"] = @"0";
    env[@"LC_ALL"] = @"C";
    task.environment = env;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    self.activeSyncTask = task;
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        self.activeSyncTask = nil;
        if (outStr) *outStr = err.localizedDescription ?: @"launch failed";
        return NO;
    }
    NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    self.activeSyncTask = nil;
    if (outStr) {
        *outStr = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    }
    return (task.terminationStatus == 0 && !self.syncCancelled);
}

- (NSString *)syncLatestRepoToCacheWithLog:(void (^)(NSString *line))logBlock commitOut:(NSString **)commitOut {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *cacheRepo = [self cachedRepoPath];
    NSString *cachedScript = [cacheRepo stringByAppendingPathComponent:@"quick-install.sh"];

    BOOL hasGit = [self runQuickCheck:@"/usr/bin/xcode-select" args:@[@"-p"]] &&
                  [fm isExecutableFileAtPath:@"/usr/bin/git"];
    if (hasGit) {
        NSString *parentDir = [cacheRepo stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:parentDir withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL isGitRepo = [fm fileExistsAtPath:[cacheRepo stringByAppendingPathComponent:@".git"]];
        BOOL synced = NO;
        NSString *cmdOut = nil;

        if (isGitRepo) {
            if (logBlock) logBlock(@"==> Fetching latest MacBeth (main) from GitHub...");
            if ([self runSyncCommand:@"/usr/bin/git"
                                args:@[@"-C", cacheRepo, @"fetch", @"--depth", @"1", @"origin", kMacBethBranch]
                              output:&cmdOut] &&
                [self runSyncCommand:@"/usr/bin/git"
                                args:@[@"-C", cacheRepo, @"reset", @"--hard", [@"origin/" stringByAppendingString:kMacBethBranch]]
                              output:&cmdOut]) {
                [self runSyncCommand:@"/usr/bin/git" args:@[@"-C", cacheRepo, @"clean", @"-fd"] output:nil];
                synced = YES;
            }
        } else {
            if (logBlock) logBlock(@"==> Cloning latest MacBeth (main) from GitHub...");
            [fm removeItemAtPath:cacheRepo error:nil];
            synced = [self runSyncCommand:@"/usr/bin/git"
                                     args:@[@"clone", @"--depth", @"1", @"--branch", kMacBethBranch, kMacBethRepoURL, cacheRepo]
                                   output:&cmdOut];
        }

        if (self.syncCancelled) return nil;

        if (synced && [fm fileExistsAtPath:cachedScript]) {
            [fm setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:cachedScript error:nil];
            NSString *shaOut = nil;
            if ([self runSyncCommand:@"/usr/bin/git" args:@[@"-C", cacheRepo, @"rev-parse", @"--short", @"HEAD"] output:&shaOut]) {
                NSString *sha = [shaOut stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (commitOut) *commitOut = sha;
            }
            return cacheRepo;
        }

        if (cmdOut.length && logBlock) {
            NSString *trimmed = [cmdOut stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length) logBlock([NSString stringWithFormat:@"warning: GitHub sync failed: %@", trimmed]);
        }
    } else if (logBlock) {
        logBlock(@"warning: git not available yet; skipping GitHub update check.");
    }

    if ([fm isExecutableFileAtPath:cachedScript]) {
        if (logBlock) logBlock(@"==> Offline/fallback: using previously cached MacBeth repository.");
        return cacheRepo;
    }
    if (logBlock) logBlock(@"==> Offline/fallback: using bundled MacBeth payload.");
    return self.repoRoot;
}

- (NSString *)readGOGLoginURLFromScript {
    NSString *cachedScript = [[self cachedRepoPath] stringByAppendingPathComponent:@"quick-install.sh"];
    NSString *scriptPath = [[NSFileManager defaultManager] fileExistsAtPath:cachedScript]
        ? cachedScript
        : [self.repoRoot stringByAppendingPathComponent:@"quick-install.sh"];
    NSString *text = [NSString stringWithContentsOfFile:scriptPath encoding:NSUTF8StringEncoding error:nil];
    if (text.length) {
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            if ([line hasPrefix:@"GOG_AUTH_URL=\""]) {
                NSString *val = [line substringFromIndex:14];
                if ([val hasSuffix:@"\""]) {
                    return [val substringToIndex:val.length - 1];
                }
            }
        }
    }
    return @"https://www.gog.com";
}

#pragma mark - Menu

- (void)buildMainMenu {
    NSMenu *mainMenu = [[NSMenu alloc] init];
    NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:@"About MacBeth Installer"
                       action:@selector(orderFrontStandardAboutPanel:)
                keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit MacBeth Installer"
                       action:@selector(terminate:)
                keyEquivalent:@"q"];
    appMenuItem.submenu = appMenu;

    NSMenuItem *editMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:editMenuItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editMenuItem.submenu = editMenu;

    [NSApp setMainMenu:mainMenu];
}

#pragma mark - UI Construction

- (NSTextField *)makeFormLabel:(NSString *)text {
    NSTextField *lbl = [NSTextField labelWithString:text];
    lbl.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    lbl.alignment = NSTextAlignmentRight;
    return lbl;
}

- (NSButton *)makeCheckbox:(NSString *)title checked:(BOOL)checked tooltip:(NSString *)tip action:(SEL)sel {
    NSButton *btn = [NSButton checkboxWithTitle:title target:self action:sel];
    btn.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
    btn.toolTip = tip;
    btn.font = [NSFont systemFontOfSize:12];
    return btn;
}

- (NSBox *)makeCardBoxWithTitle:(NSString *)title {
    NSBox *box = [[NSBox alloc] initWithFrame:NSZeroRect];
    box.boxType = NSBoxPrimary;
    box.title = title;
    box.titleFont = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    box.contentViewMargins = NSMakeSize(0, 0);
    MBFlippedView *cv = [[MBFlippedView alloc] initWithFrame:NSZeroRect];
    box.contentView = cv;
    return box;
}

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 700, 620);
    self.window = [[NSWindow alloc]
        initWithContentRect:frame
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                             NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    self.window.title = @"MacBeth Installer";
    self.window.minSize = NSMakeSize(660, 480);
    self.window.delegate = self;

    self.rootView = [[MBFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 700, 620)];
    self.window.contentView = self.rootView;

    // 1. Header
    self.iconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    self.iconView.image = [NSApp applicationIconImage];
    self.iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    self.headerTitleLabel = [NSTextField labelWithString:@"MacBeth Installer"];
    self.headerTitleLabel.font = [NSFont systemFontOfSize:17 weight:NSFontWeightBold];
    self.headerSubLabel = [NSTextField labelWithString:@"Fallout 3 · Fallout: New Vegas · Skyrim (32-bit LE) · Oblivion — Native Apple Silicon"];
    self.headerSubLabel.font = [NSFont systemFontOfSize:11.5];
    self.headerSubLabel.textColor = [NSColor secondaryLabelColor];
    [self.rootView addSubview:self.iconView];
    [self.rootView addSubview:self.headerTitleLabel];
    [self.rootView addSubview:self.headerSubLabel];

    // 2. Toolchain Box
    self.toolsBox = [self makeCardBoxWithTitle:@"Build Toolchain"];
    self.toolsStatusLabel = [NSTextField labelWithString:@"Checking Apple Command Line Tools & Homebrew..."];
    self.toolsStatusLabel.font = [NSFont systemFontOfSize:12];
    self.toolsStatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.toolsActionButton = [NSButton buttonWithTitle:@"Install Missing Tools"
                                                target:self
                                                action:@selector(onToolsAction:)];
    self.toolsActionButton.bezelStyle = NSBezelStyleRounded;
    self.toolsActionButton.controlSize = NSControlSizeSmall;
    self.toolsActionButton.hidden = YES;
    self.toolsRefreshButton = [NSButton buttonWithTitle:@"Refresh"
                                                 target:self
                                                 action:@selector(onRefreshTools:)];
    self.toolsRefreshButton.bezelStyle = NSBezelStyleRounded;
    self.toolsRefreshButton.controlSize = NSControlSizeSmall;
    [self.toolsBox.contentView addSubview:self.toolsStatusLabel];
    [self.toolsBox.contentView addSubview:self.toolsActionButton];
    [self.toolsBox.contentView addSubview:self.toolsRefreshButton];
    [self.rootView addSubview:self.toolsBox];

    // 3. Source Tabs & Box
    self.sourceTabs = [NSSegmentedControl segmentedControlWithLabels:@[
        @"Local Files",
        @"Download from Steam",
        @"Download from GOG",
        @"Lossless Scaling",
    ]
                                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                                              target:self
                                                              action:@selector(onSourceTabChanged:)];
    self.sourceTabs.selectedSegment = 0;
    self.sourceTabs.segmentStyle = NSSegmentStyleAutomatic;
    self.sourceTabs.segmentDistribution = NSSegmentDistributionFillEqually;
    [self.rootView addSubview:self.sourceTabs];

    self.sourceBox = [self makeCardBoxWithTitle:@"Game Source"];
    [self.rootView addSubview:self.sourceBox];

    [self buildLocalPane];
    [self buildSteamPane];
    [self buildGOGPane];
    [self buildLosslessPane];

    [self.sourceBox.contentView addSubview:self.localPane];
    [self.sourceBox.contentView addSubview:self.steamPane];
    [self.sourceBox.contentView addSubview:self.gogPane];
    [self.sourceBox.contentView addSubview:self.losslessPane];

    // 4. Destination Row
    self.destLabel = [self makeFormLabel:@"Install To:"];
    self.destPathField = [NSTextField textFieldWithString:self.destDir];
    self.destPathField.editable = NO;
    self.destPathField.selectable = YES;
    self.destPathField.font = [NSFont systemFontOfSize:12];
    self.destPathField.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.destChooseButton = [NSButton buttonWithTitle:@"Choose..."
                                               target:self
                                               action:@selector(onChooseDest:)];
    self.destChooseButton.bezelStyle = NSBezelStyleRounded;
    [self.rootView addSubview:self.destLabel];
    [self.rootView addSubview:self.destPathField];
    [self.rootView addSubview:self.destChooseButton];

    // 5. Options Box (2-column grid exposing all default & optional flags)
    self.optionsBox = [self makeCardBoxWithTitle:@"Options (defaults pre-selected)"];
    self.optMtld3d = [self makeCheckbox:@"Native mtld3d renderer"
                                checked:YES
                                tooltip:@"Default D3D9→Metal backend (libmtld3d.dylib). Uncheck to pass --no-mtld3d (legacy Metal backend only)."
                                 action:@selector(onOptionChanged:)];
    self.optReShade = [self makeCheckbox:@"Native Metal ReShade compiler"
                                 checked:YES
                                 tooltip:@"Bundles libmacbeth_reshade.dylib for in-game ReShade post-processing shaders. Uncheck to pass --no-reshade."
                                  action:@selector(onOptionChanged:)];
    self.optUnpackDRM = [self makeCheckbox:@"Unpack Steam-wrapped executable"
                                   checked:YES
                                   tooltip:@"Passes --unpack-drm so Steam-wrapped executables are prepared automatically via Steamless + Mono."
                                    action:@selector(onOptionChanged:)];
    self.optSteamIntegration = [self makeCheckbox:@"Steam integration (Overlay & Achievements)"
                                          checked:YES
                                          tooltip:@"Default ON for FNV & Skyrim, OFF for Fallout 3 & Oblivion. Translates to --no-steam or --with-steam."
                                           action:@selector(onSteamIntegrationToggled:)];

    self.optSteamCloud = [self makeCheckbox:@"Steam Cloud via Steam Play (--steam-cloud)"
                                    checked:NO
                                    tooltip:@"Opt-in native Steam Cloud sync via Steam Play (creates stub appmanifest; requires Bridgeplay/NotProton). Not available for Fallout 3 or GOG."
                                     action:@selector(onSteamCloudToggled:)];
    self.optDMG = [self makeCheckbox:@"Package as disk image (.dmg)"
                             checked:NO
                             tooltip:@"Passes --dmg to wrap the built app bundle in a compressed .dmg image."
                              action:@selector(onOptionChanged:)];
    self.optKeepCache = [self makeCheckbox:@"Keep build cache (--keep-cache)"
                                   checked:NO
                                   tooltip:@"Keeps ~/Library/Caches/MacBeth after building for faster rebuilds."
                                    action:@selector(onKeepCacheToggled:)];
    self.optKeepGhidra = [self makeCheckbox:@"Keep Ghidra project & P-code (--keep-ghidra)"
                                    checked:NO
                                    tooltip:@"Keeps the Ghidra project and exported P-code JSONL after translation (implies --keep-cache)."
                                     action:@selector(onKeepGhidraToggled:)];

    for (NSButton *cb in @[self.optMtld3d, self.optReShade, self.optUnpackDRM, self.optSteamIntegration,
                           self.optSteamCloud, self.optDMG, self.optKeepCache, self.optKeepGhidra]) {
        [self.optionsBox.contentView addSubview:cb];
    }
    [self.rootView addSubview:self.optionsBox];

    // 6. Progress
    self.statusLabel = [NSTextField labelWithString:@"Ready."];
    self.statusLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progressBar.style = NSProgressIndicatorStyleBar;
    self.progressBar.indeterminate = NO;
    self.progressBar.minValue = 0.0;
    self.progressBar.maxValue = 100.0;
    self.progressBar.doubleValue = 0.0;
    [self.rootView addSubview:self.statusLabel];
    [self.rootView addSubview:self.progressBar];

    // 7. Interactive SteamCMD PTY Input Box
    self.ptyBox = [self makeCardBoxWithTitle:@"SteamCMD Interactive Prompt"];
    self.ptyPromptLabel = [NSTextField labelWithString:@"Enter Steam password or Steam Guard code when SteamCMD prompts (never logged):"];
    self.ptyPromptLabel.font = [NSFont systemFontOfSize:11.5];
    self.ptyPromptLabel.textColor = [NSColor secondaryLabelColor];
    self.ptySecureField = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    self.ptySecureField.placeholderString = @"Password or Steam Guard code";
    self.ptySecureField.delegate = self;
    self.ptySecureField.target = self;
    self.ptySecureField.action = @selector(onSendPTYInput:);
    self.ptyPlainField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.ptyPlainField.placeholderString = @"Password or Steam Guard code";
    self.ptyPlainField.delegate = self;
    self.ptyPlainField.target = self;
    self.ptyPlainField.action = @selector(onSendPTYInput:);
    self.ptyPlainField.hidden = YES;
    self.ptyShowToggle = [NSButton checkboxWithTitle:@"Show" target:self action:@selector(onTogglePTYShow:)];
    self.ptyShowToggle.controlSize = NSControlSizeSmall;
    self.ptySendButton = [NSButton buttonWithTitle:@"Send" target:self action:@selector(onSendPTYInput:)];
    self.ptySendButton.bezelStyle = NSBezelStyleRounded;
    [self.ptyBox.contentView addSubview:self.ptyPromptLabel];
    [self.ptyBox.contentView addSubview:self.ptySecureField];
    [self.ptyBox.contentView addSubview:self.ptyPlainField];
    [self.ptyBox.contentView addSubview:self.ptyShowToggle];
    [self.ptyBox.contentView addSubview:self.ptySendButton];
    self.ptyBox.hidden = YES;
    self.ptyVisible = NO;
    [self.rootView addSubview:self.ptyBox];

    // 8. Collapsible Log ScrollView
    self.logScrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 664, 180)];
    self.logScrollView.hasVerticalScroller = YES;
    self.logScrollView.autohidesScrollers = NO;
    self.logScrollView.borderType = NSBezelBorder;

    self.logTextView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 648, 180)];
    self.logTextView.editable = NO;
    self.logTextView.selectable = YES;
    self.logTextView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.logTextView.minSize = NSMakeSize(0, 160);
    self.logTextView.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    self.logTextView.verticallyResizable = YES;
    self.logTextView.horizontallyResizable = NO;
    self.logTextView.autoresizingMask = NSViewWidthSizable;
    self.logTextView.textContainer.containerSize = NSMakeSize(648, FLT_MAX);
    self.logTextView.textContainer.widthTracksTextView = YES;
    self.logScrollView.documentView = self.logTextView;
    self.logScrollView.hidden = YES;
    self.logVisible = NO;
    [self.rootView addSubview:self.logScrollView];

    // 9. Bottom Action Bar
    self.detailsToggleButton = [NSButton buttonWithTitle:@"Show Details"
                                                  target:self
                                                  action:@selector(onToggleDetails:)];
    self.detailsToggleButton.bezelStyle = NSBezelStyleRounded;
    self.revealButton = [NSButton buttonWithTitle:@"Reveal in Finder"
                                           target:self
                                           action:@selector(onRevealOutput:)];
    self.revealButton.bezelStyle = NSBezelStyleRounded;
    self.revealButton.hidden = YES;
    self.openGameButton = [NSButton buttonWithTitle:@"Open Game"
                                             target:self
                                             action:@selector(onOpenOutput:)];
    self.openGameButton.bezelStyle = NSBezelStyleRounded;
    self.openGameButton.hidden = YES;
    self.stopButton = [NSButton buttonWithTitle:@"Stop"
                                         target:self
                                         action:@selector(onStopClicked:)];
    self.stopButton.bezelStyle = NSBezelStyleRounded;
    self.stopButton.enabled = NO;
    self.installButton = [NSButton buttonWithTitle:@"Install Game"
                                            target:self
                                            action:@selector(onInstallClicked:)];
    self.installButton.bezelStyle = NSBezelStyleRounded;
    self.installButton.keyEquivalent = @"\r";

    [self.rootView addSubview:self.detailsToggleButton];
    [self.rootView addSubview:self.revealButton];
    [self.rootView addSubview:self.openGameButton];
    [self.rootView addSubview:self.stopButton];
    [self.rootView addSubview:self.installButton];
}

- (void)buildLocalPane {
    self.localPane = [[MBFlippedView alloc] initWithFrame:NSZeroRect];
    self.dropZone = [[MBDropZoneView alloc] initWithFrame:NSZeroRect];
    __weak typeof(self) weakSelf = self;
    self.dropZone.onPathDropped = ^(NSString *path) {
        [weakSelf setLocalGamePath:path];
    };
    self.localDetectedLabel = [self makeFormLabel:@"Detected Copy:"];
    self.detectedCopiesPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.detectedCopiesPopup.target = self;
    self.detectedCopiesPopup.action = @selector(onDetectedCopyPicked:);
    [self.detectedCopiesPopup addItemWithTitle:@"Scanning standard folders..."];
    self.detectedCopiesPopup.enabled = NO;

    self.browseButton = [NSButton buttonWithTitle:@"Browse..." target:self action:@selector(onBrowseLocal:)];
    self.browseButton.bezelStyle = NSBezelStyleRounded;
    self.autoDetectButton = [NSButton buttonWithTitle:@"Re-Scan" target:self action:@selector(onRescanLocal:)];
    self.autoDetectButton.bezelStyle = NSBezelStyleRounded;

    self.localGameLabel = [self makeFormLabel:@"Game Profile:"];
    self.localGamePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.localGamePopup addItemsWithTitles:@[
        @"Auto-Detect",
        @"Fallout: New Vegas",
        @"Fallout 3: GOTY",
        @"Skyrim (32-bit LE)",
        @"Oblivion (GOTY)",
    ]];
    self.localGamePopup.target = self;
    self.localGamePopup.action = @selector(onLocalGameChanged:);

    for (NSView *v in @[self.dropZone, self.localDetectedLabel, self.detectedCopiesPopup,
                        self.browseButton, self.autoDetectButton, self.localGameLabel, self.localGamePopup]) {
        [self.localPane addSubview:v];
    }
}

- (void)buildSteamPane {
    self.steamPane = [[MBFlippedView alloc] initWithFrame:NSZeroRect];
    self.steamGameLabel = [self makeFormLabel:@"Game:"];
    self.steamGamePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.steamGamePopup addItemsWithTitles:@[
        @"Fallout: New Vegas",
        @"Fallout 3",
        @"The Elder Scrolls V: Skyrim (32-bit LE)",
        @"The Elder Scrolls IV: Oblivion",
    ]];
    self.steamGamePopup.target = self;
    self.steamGamePopup.action = @selector(onSteamGameChanged:);

    self.steamEditionLabel = [self makeFormLabel:@"Steam Edition:"];
    self.steamEditionPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.steamEditionPopup.target = self;
    self.steamEditionPopup.action = @selector(onSteamEditionChanged:);

    self.steamLangLabel = [self makeFormLabel:@"Language:"];
    self.steamLangPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];

    self.steamUserLabel = [self makeFormLabel:@"Steam Username:"];
    self.steamUserField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.steamUserField.placeholderString = @"Steam login name (not display name)";

    self.steamNoteLabel = [NSTextField labelWithString:@"SteamCMD will prompt for your password & Steam Guard code in the secure bar below once started."];
    self.steamNoteLabel.font = [NSFont systemFontOfSize:11];
    self.steamNoteLabel.textColor = [NSColor secondaryLabelColor];

    for (NSView *v in @[self.steamGameLabel, self.steamGamePopup, self.steamEditionLabel, self.steamEditionPopup,
                        self.steamLangLabel, self.steamLangPopup, self.steamUserLabel, self.steamUserField,
                        self.steamNoteLabel]) {
        [self.steamPane addSubview:v];
    }
}

- (void)buildGOGPane {
    self.gogPane = [[MBFlippedView alloc] initWithFrame:NSZeroRect];
    self.gogGameLabel = [self makeFormLabel:@"Game:"];
    self.gogGamePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.gogGamePopup addItemsWithTitles:@[
        @"Fallout: New Vegas Ultimate Edition",
        @"Fallout 3: Game of the Year Edition",
        @"The Elder Scrolls IV: Oblivion",
    ]];
    self.gogGamePopup.target = self;
    self.gogGamePopup.action = @selector(onGOGGameChanged:);

    self.gogEditionLabel = [self makeFormLabel:@"GOG Edition:"];
    self.gogEditionPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.gogEditionPopup.target = self;
    self.gogEditionPopup.action = @selector(onGOGEditionChanged:);

    self.gogLangLabel = [self makeFormLabel:@"Language:"];
    self.gogLangPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];

    self.gogStep1Label = [self makeFormLabel:@"1. Sign In:"];
    self.gogOpenBrowserButton = [NSButton buttonWithTitle:@"Open GOG Login in Browser"
                                                   target:self
                                                   action:@selector(onOpenGOGLogin:)];
    self.gogOpenBrowserButton.bezelStyle = NSBezelStyleRounded;
    self.gogStep1Hint = [NSTextField labelWithString:@"Sign in, then copy the blank on_login_success URL below:"];
    self.gogStep1Hint.font = [NSFont systemFontOfSize:11];
    self.gogStep1Hint.textColor = [NSColor secondaryLabelColor];

    self.gogStep2Label = [self makeFormLabel:@"2. Login URL:"];
    self.gogAuthURLField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.gogAuthURLField.placeholderString = @"https://embed.gog.com/on_login_success?origin=client&code=...";

    for (NSView *v in @[self.gogGameLabel, self.gogGamePopup, self.gogEditionLabel, self.gogEditionPopup,
                        self.gogLangLabel, self.gogLangPopup, self.gogStep1Label, self.gogOpenBrowserButton,
                        self.gogStep1Hint, self.gogStep2Label, self.gogAuthURLField]) {
        [self.gogPane addSubview:v];
    }
}

- (void)buildLosslessPane {
    self.losslessPane = [[MBFlippedView alloc] initWithFrame:NSZeroRect];
    self.losslessDescLabel = [NSTextField wrappingLabelWithString:
        @"Downloads Lossless Scaling (Steam AppID 993090) via SteamCMD and installs Lossless.dll into "
        @"~/Library/Application Support/MacBeth/LosslessScaling/ for optional LSFG 3.1 frame generation."];
    self.losslessDescLabel.font = [NSFont systemFontOfSize:12];

    self.losslessStatusLabel = [NSTextField labelWithString:@""];
    self.losslessStatusLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];

    self.losslessUserLabel = [self makeFormLabel:@"Steam Username:"];
    self.losslessSteamUserField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.losslessSteamUserField.placeholderString = @"Steam login name (must own Lossless Scaling)";

    for (NSView *v in @[self.losslessDescLabel, self.losslessStatusLabel,
                        self.losslessUserLabel, self.losslessSteamUserField]) {
        [self.losslessPane addSubview:v];
    }
}

#pragma mark - Deterministic Frame Layout

- (CGFloat)sourceBoxHeightForTab:(MBSourceTab)tab {
    switch (tab) {
        case MBSourceTabLocal:    return 172.0;
        case MBSourceTabSteam:    return 182.0;
        case MBSourceTabGOG:      return 192.0;
        case MBSourceTabLossless: return 134.0;
    }
    return 172.0;
}

- (CGFloat)baseContentHeight {
    MBSourceTab tab = [self activeTab];
    BOOL isLossless = (tab == MBSourceTabLossless);
    CGFloat y = 16.0;
    y += 46.0 + 12.0;                         // Header
    y += 56.0 + 10.0;                         // Toolchain box
    y += 26.0 + 10.0;                         // Source tabs
    y += [self sourceBoxHeightForTab:tab] + 10.0;
    if (!isLossless) {
        y += 26.0 + 10.0;                     // Destination row
        y += 132.0 + 12.0;                    // Options box
    }
    y += 40.0 + 10.0;                         // Progress
    if (self.ptyVisible) y += 82.0 + 10.0;    // PTY box
    y += 28.0 + 16.0;                         // Bottom action bar
    return y;
}

- (void)relayoutAndResizeWindow:(BOOL)resizeWindow {
    NSScreen *screen = self.window.screen ?: [NSScreen mainScreen];
    NSRect visibleFrame = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1280, 760);
    NSRect curFrame = self.window.frame;
    NSRect curContent = [self.window contentRectForFrameRect:curFrame];
    CGFloat titlebarH = curFrame.size.height - curContent.size.height;
    CGFloat maxContentH = MAX(480.0, visibleFrame.size.height - titlebarH);

    CGFloat baseH = [self baseContentHeight];
    CGFloat minH = baseH + (self.logVisible ? (100.0 + 12.0) : 0.0);
    CGFloat clampedMinH = MIN(minH, maxContentH);
    self.window.contentMinSize = NSMakeSize(660.0, clampedMinH);

    CGFloat w = MAX(curContent.size.width, 680.0);
    CGFloat h = curContent.size.height;

    if (resizeWindow) {
        CGFloat preferredH = baseH + (self.logVisible ? (180.0 + 12.0) : 0.0);
        CGFloat targetH = self.logVisible ? MAX(preferredH, curContent.size.height) : baseH;
        targetH = MIN(targetH, maxContentH);
        targetH = MAX(targetH, clampedMinH);

        CGFloat newFrameH = targetH + titlebarH;
        CGFloat newFrameW = w;
        CGFloat newOriginY = NSMaxY(curFrame) - newFrameH;
        if (newOriginY < visibleFrame.origin.y) {
            newOriginY = visibleFrame.origin.y;
        }
        if (newOriginY + newFrameH > NSMaxY(visibleFrame)) {
            newOriginY = NSMaxY(visibleFrame) - newFrameH;
        }
        CGFloat newOriginX = curFrame.origin.x;
        if (newOriginX + newFrameW > NSMaxX(visibleFrame)) {
            newOriginX = NSMaxX(visibleFrame) - newFrameW;
        }
        if (newOriginX < visibleFrame.origin.x) {
            newOriginX = visibleFrame.origin.x;
        }

        NSRect newFrame = NSMakeRect(newOriginX, newOriginY, newFrameW, newFrameH);
        if (fabs(newFrame.size.height - curFrame.size.height) > 1.0 ||
            fabs(newFrame.size.width - curFrame.size.width) > 1.0 ||
            fabs(newFrame.origin.y - curFrame.origin.y) > 1.0) {
            [self.window setFrame:newFrame display:YES animate:NO];
        }
        NSRect finalContent = [self.window contentRectForFrameRect:self.window.frame];
        w = finalContent.size.width;
        h = finalContent.size.height;
    } else if (h < clampedMinH) {
        h = clampedMinH;
    }

    [self layoutControlsForContentSize:NSMakeSize(w, h)];
}

- (void)layoutControlsForContentSize:(NSSize)size {
    CGFloat padX = 18.0;
    CGFloat w = MAX(620.0, size.width - padX * 2.0);
    CGFloat h = size.height;
    CGFloat y = 16.0;

    // 1. Header
    self.iconView.frame = NSMakeRect(padX, y, 44, 44);
    self.headerTitleLabel.frame = NSMakeRect(padX + 56, y + 2, w - 56, 22);
    self.headerSubLabel.frame = NSMakeRect(padX + 56, y + 26, w - 56, 16);
    y += 46.0 + 12.0;

    // 2. Toolchain Box
    self.toolsBox.frame = NSMakeRect(padX, y, w, 56.0);
    [self.toolsBox layoutSubtreeIfNeeded];
    CGFloat tcw = self.toolsBox.contentView.bounds.size.width;
    CGFloat refreshW = 68.0;
    CGFloat actionW = self.toolsActionButton.hidden ? 0.0 : 152.0;
    CGFloat rightUsed = refreshW + (actionW > 0 ? actionW + 8.0 : 0.0) + 12.0;
    self.toolsStatusLabel.frame = NSMakeRect(12, 8, MAX(120, tcw - rightUsed - 20), 18);
    self.toolsRefreshButton.frame = NSMakeRect(tcw - 12 - refreshW, 6, refreshW, 22);
    if (!self.toolsActionButton.hidden) {
        self.toolsActionButton.frame = NSMakeRect(tcw - 12 - refreshW - 8 - actionW, 6, actionW, 22);
    }
    y += 56.0 + 10.0;

    // 3. Source Tabs + Box
    self.sourceTabs.frame = NSMakeRect(padX, y, w, 26.0);
    y += 26.0 + 10.0;

    MBSourceTab tab = [self activeTab];
    CGFloat srcH = [self sourceBoxHeightForTab:tab];
    self.sourceBox.frame = NSMakeRect(padX, y, w, srcH);
    [self.sourceBox layoutSubtreeIfNeeded];
    NSRect scb = self.sourceBox.contentView.bounds;
    CGFloat scw = scb.size.width;
    CGFloat sch = scb.size.height;

    self.localPane.frame = NSMakeRect(0, 0, scw, sch);
    self.steamPane.frame = NSMakeRect(0, 0, scw, sch);
    self.gogPane.frame = NSMakeRect(0, 0, scw, sch);
    self.losslessPane.frame = NSMakeRect(0, 0, scw, sch);

    CGFloat lblW = 114.0;
    CGFloat fieldX = 12.0 + lblW + 8.0;
    CGFloat fieldW = MAX(180.0, scw - fieldX - 12.0);

    // Local pane layout
    self.dropZone.frame = NSMakeRect(12, 8, scw - 24, 62);
    self.localDetectedLabel.frame = NSMakeRect(12, 82, lblW, 18);
    self.autoDetectButton.frame = NSMakeRect(scw - 12 - 78, 78, 78, 24);
    self.browseButton.frame = NSMakeRect(scw - 12 - 78 - 8 - 84, 78, 84, 24);
    self.detectedCopiesPopup.frame = NSMakeRect(fieldX, 78, MAX(120, scw - fieldX - 12 - 78 - 8 - 84 - 8), 24);
    self.localGameLabel.frame = NSMakeRect(12, 114, lblW, 18);
    self.localGamePopup.frame = NSMakeRect(fieldX, 110, 240, 24);

    // Steam pane layout
    self.steamGameLabel.frame = NSMakeRect(12, 12, lblW, 18);
    self.steamGamePopup.frame = NSMakeRect(fieldX, 8, fieldW, 24);
    self.steamEditionLabel.frame = NSMakeRect(12, 44, lblW, 18);
    self.steamEditionPopup.frame = NSMakeRect(fieldX, 40, fieldW, 24);
    self.steamLangLabel.frame = NSMakeRect(12, 76, lblW, 18);
    self.steamLangPopup.frame = NSMakeRect(fieldX, 72, 220, 24);
    self.steamUserLabel.frame = NSMakeRect(12, 108, lblW, 18);
    self.steamUserField.frame = NSMakeRect(fieldX, 105, fieldW, 22);
    self.steamNoteLabel.frame = NSMakeRect(12, 134, scw - 24, 16);

    // GOG pane layout
    self.gogGameLabel.frame = NSMakeRect(12, 10, lblW, 18);
    self.gogGamePopup.frame = NSMakeRect(fieldX, 6, fieldW, 24);
    self.gogEditionLabel.frame = NSMakeRect(12, 40, lblW, 18);
    self.gogEditionPopup.frame = NSMakeRect(fieldX, 36, fieldW, 24);
    self.gogLangLabel.frame = NSMakeRect(12, 70, lblW, 18);
    self.gogLangPopup.frame = NSMakeRect(fieldX, 66, 220, 24);
    self.gogStep1Label.frame = NSMakeRect(12, 100, lblW, 18);
    self.gogOpenBrowserButton.frame = NSMakeRect(fieldX, 96, 186, 24);
    self.gogStep1Hint.frame = NSMakeRect(fieldX + 194, 100, MAX(80, scw - (fieldX + 194) - 12), 16);
    self.gogStep2Label.frame = NSMakeRect(12, 132, lblW, 18);
    self.gogAuthURLField.frame = NSMakeRect(fieldX, 129, fieldW, 22);

    // Lossless pane layout
    self.losslessDescLabel.frame = NSMakeRect(12, 8, scw - 24, 34);
    self.losslessStatusLabel.frame = NSMakeRect(12, 48, scw - 24, 18);
    self.losslessUserLabel.frame = NSMakeRect(12, 76, lblW, 18);
    self.losslessSteamUserField.frame = NSMakeRect(fieldX, 73, fieldW, 22);

    y += srcH + 10.0;

    // 4 & 5. Destination + Options (hidden on Lossless tab)
    BOOL isLossless = (tab == MBSourceTabLossless);
    self.destLabel.hidden = isLossless;
    self.destPathField.hidden = isLossless;
    self.destChooseButton.hidden = isLossless;
    self.optionsBox.hidden = isLossless;

    if (!isLossless) {
        self.destLabel.frame = NSMakeRect(padX, y + 4, 78, 18);
        self.destChooseButton.frame = NSMakeRect(padX + w - 90, y, 90, 24);
        self.destPathField.frame = NSMakeRect(padX + 84, y + 1, w - 84 - 98, 22);
        y += 26.0 + 10.0;

        self.optionsBox.frame = NSMakeRect(padX, y, w, 132.0);
        [self.optionsBox layoutSubtreeIfNeeded];
        CGFloat ocw = self.optionsBox.contentView.bounds.size.width;
        CGFloat colW = floor((ocw - 36.0) / 2.0);
        NSArray<NSButton *> *leftOpts = @[self.optMtld3d, self.optReShade, self.optUnpackDRM, self.optSteamIntegration];
        NSArray<NSButton *> *rightOpts = @[self.optSteamCloud, self.optDMG, self.optKeepCache, self.optKeepGhidra];
        for (NSUInteger i = 0; i < 4; i++) {
            CGFloat ry = 8.0 + (CGFloat)i * 24.0;
            leftOpts[i].frame = NSMakeRect(12, ry, colW, 20);
            rightOpts[i].frame = NSMakeRect(24 + colW, ry, colW, 20);
        }
        y += 132.0 + 12.0;
    }

    // 6. Progress
    self.statusLabel.frame = NSMakeRect(padX, y, w, 18);
    self.progressBar.frame = NSMakeRect(padX, y + 22, w, 16);
    y += 40.0 + 10.0;

    // 7. Interactive SteamCMD PTY Input Box
    self.ptyBox.hidden = !self.ptyVisible;
    if (self.ptyVisible) {
        self.ptyBox.frame = NSMakeRect(padX, y, w, 82.0);
        [self.ptyBox layoutSubtreeIfNeeded];
        CGFloat pcw = self.ptyBox.contentView.bounds.size.width;
        self.ptyPromptLabel.frame = NSMakeRect(12, 6, pcw - 24, 16);
        self.ptySendButton.frame = NSMakeRect(pcw - 12 - 64, 26, 64, 24);
        self.ptyShowToggle.frame = NSMakeRect(pcw - 12 - 64 - 8 - 56, 28, 56, 20);
        NSRect inputRect = NSMakeRect(12, 27, MAX(120, pcw - 12 - 64 - 8 - 56 - 20), 22);
        self.ptySecureField.frame = inputRect;
        self.ptyPlainField.frame = inputRect;
        y += 82.0 + 10.0;
    }

    // 9. Bottom Action Bar (always anchored inside the visible bottom edge of the window)
    CGFloat bottomY = h - 16.0 - 28.0;

    // 8. Log ScrollView (clamped strictly above the bottom action bar)
    CGFloat availLogH = MAX(0.0, bottomY - 12.0 - y);
    self.logScrollView.hidden = (!self.logVisible || availLogH < 24.0);
    if (!self.logScrollView.hidden) {
        self.logScrollView.frame = NSMakeRect(padX, y, w, availLogH);
    }

    CGFloat leftX = padX;
    self.detailsToggleButton.frame = NSMakeRect(leftX, bottomY, 108, 28);
    leftX += 116;
    if (!self.revealButton.hidden) {
        self.revealButton.frame = NSMakeRect(leftX, bottomY, 126, 28);
        leftX += 134;
    }
    if (!self.openGameButton.hidden) {
        self.openGameButton.frame = NSMakeRect(leftX, bottomY, 100, 28);
    }

    CGFloat installW = 138.0;
    CGFloat stopW = 72.0;
    self.installButton.frame = NSMakeRect(padX + w - installW, bottomY, installW, 28);
    self.stopButton.frame = NSMakeRect(padX + w - installW - 8 - stopW, bottomY, stopW, 28);
}

#pragma mark - Tab & Option Synchronization

- (MBSourceTab)activeTab {
    return (MBSourceTab)self.sourceTabs.selectedSegment;
}

- (void)switchToSourceTab:(MBSourceTab)tab {
    self.localPane.hidden = (tab != MBSourceTabLocal);
    self.steamPane.hidden = (tab != MBSourceTabSteam);
    self.gogPane.hidden = (tab != MBSourceTabGOG);
    self.losslessPane.hidden = (tab != MBSourceTabLossless);

    if (tab == MBSourceTabLocal) {
        self.installButton.title = @"Install Game";
    } else if (tab == MBSourceTabLossless) {
        self.installButton.title = @"Install Lossless.dll";
        [self refreshLosslessStatus];
    } else {
        self.installButton.title = @"Download & Install";
    }
    [self updateOptionStates];
    [self relayoutAndResizeWindow:YES];
}

- (void)onSourceTabChanged:(id)sender {
    (void)sender;
    [self switchToSourceTab:[self activeTab]];
}

- (NSString *)effectiveGameId {
    MBSourceTab tab = [self activeTab];
    if (tab == MBSourceTabLocal) {
        NSInteger idx = self.localGamePopup.indexOfSelectedItem;
        if (idx == 1) return @"fnv";
        if (idx == 2) return @"fallout3";
        if (idx == 3) return @"skyrim";
        if (idx == 4) return @"oblivion";
        return self.detectedLocalGame ?: @"";
    } else if (tab == MBSourceTabSteam) {
        NSArray<NSString *> *ids = @[@"fnv", @"fallout3", @"skyrim", @"oblivion"];
        NSInteger idx = self.steamGamePopup.indexOfSelectedItem;
        return (idx >= 0 && idx < (NSInteger)ids.count) ? ids[idx] : @"fnv";
    } else if (tab == MBSourceTabGOG) {
        NSArray<NSString *> *ids = @[@"fnv", @"fallout3", @"oblivion"];
        NSInteger idx = self.gogGamePopup.indexOfSelectedItem;
        return (idx >= 0 && idx < (NSInteger)ids.count) ? ids[idx] : @"fnv";
    }
    return @"";
}

- (void)updateOptionStates {
    MBSourceTab tab = [self activeTab];
    NSString *game = [self effectiveGameId];
    BOOL isGOG = (tab == MBSourceTabGOG);

    if (isGOG) {
        self.optSteamIntegration.state = NSControlStateValueOff;
        self.optSteamIntegration.enabled = NO;
        self.optSteamCloud.state = NSControlStateValueOff;
        self.optSteamCloud.enabled = NO;
        self.optSteamCloud.toolTip = @"Steam Cloud only applies to Steam builds (disabled for GOG).";
    } else {
        self.optSteamIntegration.enabled = !self.isRunning;
        if (!self.userToggledSteam) {
            BOOL defaultSteam = ([game isEqualToString:@"fnv"] || [game isEqualToString:@"skyrim"] || game.length == 0);
            self.optSteamIntegration.state = defaultSteam ? NSControlStateValueOn : NSControlStateValueOff;
        }
        if ([game isEqualToString:@"fallout3"]) {
            self.optSteamCloud.state = NSControlStateValueOff;
            self.optSteamCloud.enabled = NO;
            self.optSteamCloud.toolTip = @"Fallout 3 does not support Steam Cloud on Steam.";
        } else {
            self.optSteamCloud.enabled = !self.isRunning;
            self.optSteamCloud.toolTip = @"Opt-in native Steam Cloud sync via Steam Play (creates stub appmanifest; requires Bridgeplay/NotProton).";
        }
    }
}

- (void)onOptionChanged:(id)sender { (void)sender; }

- (void)onSteamIntegrationToggled:(id)sender {
    (void)sender;
    self.userToggledSteam = YES;
    if (self.optSteamIntegration.state == NSControlStateValueOff) {
        self.optSteamCloud.state = NSControlStateValueOff;
    }
}

- (void)onSteamCloudToggled:(id)sender {
    (void)sender;
    if (self.optSteamCloud.state == NSControlStateValueOn) {
        self.optSteamIntegration.state = NSControlStateValueOn;
        self.userToggledSteam = YES;
    }
}

- (void)onKeepCacheToggled:(id)sender {
    (void)sender;
    if (self.optKeepCache.state == NSControlStateValueOff) {
        self.optKeepGhidra.state = NSControlStateValueOff;
    }
}

- (void)onKeepGhidraToggled:(id)sender {
    (void)sender;
    if (self.optKeepGhidra.state == NSControlStateValueOn) {
        self.optKeepCache.state = NSControlStateValueOn;
    }
}

#pragma mark - Steam / GOG / Lossless Dynamic Menus

- (void)populatePopup:(NSPopUpButton *)popup withCodes:(NSArray<NSString *> *)codes {
    NSString *prev = popup.selectedItem.representedObject;
    [popup removeAllItems];
    NSInteger keepIdx = 0;
    for (NSInteger i = 0; i < (NSInteger)codes.count; i++) {
        NSString *code = codes[i];
        [popup addItemWithTitle:MBLanguageDisplayName(code)];
        popup.lastItem.representedObject = code;
        if (prev && [prev isEqualToString:code]) keepIdx = i;
    }
    if (codes.count > 0) [popup selectItemAtIndex:keepIdx];
}

- (void)refreshSteamOptions {
    NSInteger gIdx = self.steamGamePopup.indexOfSelectedItem;
    [self.steamEditionPopup removeAllItems];
    if (gIdx == 0) {
        [self.steamEditionPopup addItemWithTitle:@"Global / Ultimate (AppID 22380)"];
        self.steamEditionPopup.lastItem.representedObject = @"22380";
        [self.steamEditionPopup addItemWithTitle:@"Regional PCR Edition (AppID 22490)"];
        self.steamEditionPopup.lastItem.representedObject = @"22490";
    } else if (gIdx == 1) {
        [self.steamEditionPopup addItemWithTitle:@"Game of the Year Edition (AppID 22370)"];
        self.steamEditionPopup.lastItem.representedObject = @"22370";
        [self.steamEditionPopup addItemWithTitle:@"Original 2008 Release (AppID 22300)"];
        self.steamEditionPopup.lastItem.representedObject = @"22300";
    } else if (gIdx == 2) {
        [self.steamEditionPopup addItemWithTitle:@"32-bit Legendary / Original (AppID 72850)"];
        self.steamEditionPopup.lastItem.representedObject = @"72850";
    } else {
        [self.steamEditionPopup addItemWithTitle:@"GOTY / GOTY Deluxe (AppID 22330)"];
        self.steamEditionPopup.lastItem.representedObject = @"22330";
    }
    [self refreshSteamLanguages];
    self.userToggledSteam = NO;
    [self updateOptionStates];
}

- (void)refreshSteamLanguages {
    NSString *appid = self.steamEditionPopup.selectedItem.representedObject ?: @"22380";
    if ([appid isEqualToString:@"22490"]) {
        [self populatePopup:self.steamLangPopup withCodes:@[@"en", @"pl", @"cs", @"ru"]];
    } else if ([appid isEqualToString:@"72850"]) {
        [self populatePopup:self.steamLangPopup withCodes:@[@"en", @"fr", @"de", @"es", @"it", @"pl", @"cs", @"ru", @"ja"]];
    } else {
        [self populatePopup:self.steamLangPopup withCodes:@[@"en", @"fr", @"de", @"es", @"it"]];
    }
}

- (void)onSteamGameChanged:(id)sender { (void)sender; [self refreshSteamOptions]; }
- (void)onSteamEditionChanged:(id)sender { (void)sender; [self refreshSteamLanguages]; }

- (void)refreshGOGOptions {
    NSInteger gIdx = self.gogGamePopup.indexOfSelectedItem;
    [self.gogEditionPopup removeAllItems];
    if (gIdx == 0) {
        [self.gogEditionPopup addItemWithTitle:@"Ultimate Edition (GOG ID 1454587428)"];
        self.gogEditionPopup.lastItem.representedObject = @"";
        self.gogEditionPopup.enabled = NO;
    } else if (gIdx == 1) {
        [self.gogEditionPopup addItemWithTitle:@"Game of the Year Edition (GOG ID 1454315831)"];
        self.gogEditionPopup.lastItem.representedObject = @"";
        self.gogEditionPopup.enabled = NO;
    } else {
        [self.gogEditionPopup addItemWithTitle:@"GOTY Deluxe — English, all DLC (1458058109)"];
        self.gogEditionPopup.lastItem.representedObject = @"deluxe";
        [self.gogEditionPopup addItemWithTitle:@"GOTY Edition — Localized (2038522517)"];
        self.gogEditionPopup.lastItem.representedObject = @"goty";
        self.gogEditionPopup.enabled = !self.isRunning;
    }
    [self refreshGOGLanguages];
    [self updateOptionStates];
}

- (void)refreshGOGLanguages {
    NSInteger gIdx = self.gogGamePopup.indexOfSelectedItem;
    if (gIdx == 0) {
        [self populatePopup:self.gogLangPopup withCodes:@[@"en", @"fr", @"de", @"es", @"it", @"pl", @"cs", @"ru"]];
    } else if (gIdx == 1) {
        [self populatePopup:self.gogLangPopup withCodes:@[@"en", @"fr", @"de", @"es", @"it"]];
    } else {
        NSString *ed = self.gogEditionPopup.selectedItem.representedObject ?: @"deluxe";
        if ([ed isEqualToString:@"deluxe"]) {
            [self populatePopup:self.gogLangPopup withCodes:@[@"en"]];
        } else {
            [self populatePopup:self.gogLangPopup withCodes:@[@"en", @"fr", @"de", @"es", @"it"]];
        }
    }
}

- (void)onGOGGameChanged:(id)sender { (void)sender; [self refreshGOGOptions]; }
- (void)onGOGEditionChanged:(id)sender { (void)sender; [self refreshGOGLanguages]; }

- (void)onOpenGOGLogin:(id)sender {
    (void)sender;
    NSString *urlStr = [self readGOGLoginURLFromScript];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:urlStr]];
}

- (void)refreshLosslessStatus {
    NSString *dll = [NSHomeDirectory() stringByAppendingPathComponent:
                     @"Library/Application Support/MacBeth/LosslessScaling/Lossless.dll"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:dll]) {
        self.losslessStatusLabel.stringValue = @"Installed: ~/Library/Application Support/MacBeth/LosslessScaling/Lossless.dll";
        self.losslessStatusLabel.textColor = [NSColor systemGreenColor];
    } else {
        self.losslessStatusLabel.stringValue = @"Not installed yet.";
        self.losslessStatusLabel.textColor = [NSColor secondaryLabelColor];
    }
}

#pragma mark - Local Files Selection & Auto-Detect

- (void)setLocalGamePath:(NSString *)path {
    self.selectedLocalPath = path;
    self.detectedLocalGame = MBDetectGameAtPath(path);
    if (path.length) {
        NSString *badge = self.detectedLocalGame.length
            ? [NSString stringWithFormat:@"%@ — %@", MBGameDisplayName(self.detectedLocalGame), path.lastPathComponent]
            : path.lastPathComponent;
        self.dropZone.titleLabel.stringValue = badge;
        self.dropZone.detailLabel.stringValue = [path stringByAbbreviatingWithTildeInPath];
        if ([self.detectedLocalGame isEqualToString:@"fnv"]) [self.localGamePopup selectItemAtIndex:1];
        else if ([self.detectedLocalGame isEqualToString:@"fallout3"]) [self.localGamePopup selectItemAtIndex:2];
        else if ([self.detectedLocalGame isEqualToString:@"skyrim"]) [self.localGamePopup selectItemAtIndex:3];
        else if ([self.detectedLocalGame isEqualToString:@"oblivion"]) [self.localGamePopup selectItemAtIndex:4];
        else [self.localGamePopup selectItemAtIndex:0];
        self.userToggledSteam = NO;
        [self updateOptionStates];
    }
}

- (void)onLocalGameChanged:(id)sender {
    (void)sender;
    self.userToggledSteam = NO;
    [self updateOptionStates];
}

- (void)onBrowseLocal:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.treatsFilePackagesAsDirectories = NO;
    panel.prompt = @"Select";
    panel.message = @"Choose a game folder, existing .app bundle, or GOG setup_*.exe installer.";
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK && panel.URL) {
            [self setLocalGamePath:panel.URL.path];
        }
    }];
}

- (void)onRescanLocal:(id)sender { (void)sender; [self scanLocalCopiesAsync]; }

- (void)onDetectedCopyPicked:(id)sender {
    (void)sender;
    NSInteger idx = self.detectedCopiesPopup.indexOfSelectedItem;
    if (idx >= 0 && idx < (NSInteger)self.detectedCopies.count) {
        NSString *path = self.detectedCopies[idx][@"path"];
        if (path.length) [self setLocalGamePath:path];
    }
}

- (void)scanLocalCopiesAsync {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *home = NSHomeDirectory();
        NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithArray:@[
            @"/Applications/Fallout New Vegas.app",
            [home stringByAppendingPathComponent:@"Applications/Fallout New Vegas.app"],
            [home stringByAppendingPathComponent:@"Downloads/Fallout New Vegas"],
            [home stringByAppendingPathComponent:@"Games/Fallout New Vegas"],
            [home stringByAppendingPathComponent:@"Library/Application Support/Steam/steamapps/common/Fallout New Vegas"],
            @"/Applications/Fallout 3.app",
            [home stringByAppendingPathComponent:@"Applications/Fallout 3.app"],
            [home stringByAppendingPathComponent:@"Downloads/Fallout 3"],
            [home stringByAppendingPathComponent:@"Downloads/Fallout 3 GOTY"],
            [home stringByAppendingPathComponent:@"Games/Fallout 3"],
            [home stringByAppendingPathComponent:@"Library/Application Support/Steam/steamapps/common/Fallout 3 goty"],
            [home stringByAppendingPathComponent:@"Library/Application Support/Steam/steamapps/common/Fallout 3"],
            @"/Applications/Skyrim.app",
            [home stringByAppendingPathComponent:@"Applications/Skyrim.app"],
            [home stringByAppendingPathComponent:@"Downloads/Skyrim"],
            [home stringByAppendingPathComponent:@"Games/Skyrim"],
            [home stringByAppendingPathComponent:@"Library/Application Support/Steam/steamapps/common/Skyrim"],
            @"/Applications/Oblivion.app",
            [home stringByAppendingPathComponent:@"Applications/Oblivion.app"],
            [home stringByAppendingPathComponent:@"Downloads/Oblivion"],
            [home stringByAppendingPathComponent:@"Games/Oblivion"],
            [home stringByAppendingPathComponent:@"Library/Application Support/Steam/steamapps/common/Oblivion"],
        ]];

        for (NSString *sub in @[@"Downloads", @"Games", @"Desktop", @"Documents"]) {
            NSString *dir = [home stringByAppendingPathComponent:sub];
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil];
            for (NSString *name in items) {
                NSString *lc = name.lowercaseString;
                if ([lc hasPrefix:@"setup_"] && [lc hasSuffix:@".exe"] &&
                    ([lc containsString:@"fallout_3"] || [lc containsString:@"fallout_new_vegas"] ||
                     [lc containsString:@"oblivion"])) {
                    [candidates addObject:[dir stringByAppendingPathComponent:name]];
                }
            }
        }

        NSMutableArray<NSDictionary<NSString *, NSString *> *> *found = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSString *cand in candidates) {
            NSString *resolved = cand.stringByResolvingSymlinksInPath;
            if ([seen containsObject:resolved]) continue;
            NSString *game = MBDetectGameAtPath(resolved);
            if (game.length) {
                [seen addObject:resolved];
                [found addObject:@{
                    @"game": game,
                    @"path": resolved,
                    @"label": [NSString stringWithFormat:@"%@ — %@",
                               MBGameDisplayName(game), [resolved stringByAbbreviatingWithTildeInPath]],
                }];
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.detectedCopies = found;
            [self.detectedCopiesPopup removeAllItems];
            if (found.count == 0) {
                [self.detectedCopiesPopup addItemWithTitle:@"No local copies detected (drop or browse above)"];
                self.detectedCopiesPopup.enabled = NO;
            } else {
                for (NSDictionary<NSString *, NSString *> *entry in found) {
                    [self.detectedCopiesPopup addItemWithTitle:entry[@"label"]];
                }
                self.detectedCopiesPopup.enabled = !self.isRunning;
                if (!self.selectedLocalPath.length) {
                    [self setLocalGamePath:found.firstObject[@"path"]];
                }
            }
        });
    });
}

- (void)onChooseDest:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.directoryURL = [NSURL fileURLWithPath:self.destDir];
    panel.prompt = @"Choose Folder";
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK && panel.URL) {
            self.destDir = panel.URL.path;
            self.destPathField.stringValue = self.destDir;
        }
    }];
}

#pragma mark - Toolchain Check & Installation

- (NSString *)brewExecutablePath {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm isExecutableFileAtPath:@"/opt/homebrew/bin/brew"]) return @"/opt/homebrew/bin/brew";
    if ([fm isExecutableFileAtPath:@"/usr/local/bin/brew"]) return @"/usr/local/bin/brew";
    return nil;
}

- (BOOL)runQuickCheck:(NSString *)launchPath args:(NSArray<NSString *> *)args {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:launchPath];
    task.arguments = args;
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) return NO;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

- (void)checkToolchainAsync {
    self.toolsStatusLabel.stringValue = @"Checking Apple Command Line Tools & Homebrew...";
    self.toolsStatusLabel.textColor = [NSColor secondaryLabelColor];
    self.toolsActionButton.hidden = YES;
    [self layoutControlsForContentSize:self.rootView.bounds.size];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL clt = [self runQuickCheck:@"/usr/bin/xcode-select" args:@[@"-p"]] &&
                   [self runQuickCheck:@"/usr/bin/xcrun" args:@[@"--find", @"clang"]];
        NSString *brew = [self brewExecutablePath];
        BOOL hasBrew = (brew != nil);
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        if (hasBrew) {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *brewPrefix = [[brew stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
            for (NSString *pkg in @[@"ghidra", @"unicorn", @"cmake", @"ffmpeg"]) {
                NSString *optPath = [[brewPrefix stringByAppendingPathComponent:@"opt"] stringByAppendingPathComponent:pkg];
                NSString *binPath = [[brewPrefix stringByAppendingPathComponent:@"bin"] stringByAppendingPathComponent:pkg];
                if (![fm fileExistsAtPath:optPath] && ![fm isExecutableFileAtPath:binPath]) {
                    if (![self runQuickCheck:brew args:@[@"list", @"--versions", pkg]]) {
                        [missing addObject:pkg];
                    }
                }
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.hasCLT = clt;
            self.hasBrew = hasBrew;
            self.missingBrewFormulas = missing;
            if (!clt) {
                self.toolsStatusLabel.stringValue = @"Missing: Apple Command Line Tools (required for Clang & Python)";
                self.toolsStatusLabel.textColor = [NSColor systemOrangeColor];
                self.toolsActionButton.title = @"Install CLT";
                self.toolsActionButton.hidden = NO;
            } else if (!hasBrew) {
                self.toolsStatusLabel.stringValue = @"Missing: Homebrew (required for ghidra, unicorn, cmake, ffmpeg)";
                self.toolsStatusLabel.textColor = [NSColor systemOrangeColor];
                self.toolsActionButton.title = @"Open brew.sh...";
                self.toolsActionButton.hidden = NO;
            } else if (missing.count > 0) {
                self.toolsStatusLabel.stringValue = [NSString stringWithFormat:@"Missing Homebrew tools: %@",
                                                     [missing componentsJoinedByString:@", "]];
                self.toolsStatusLabel.textColor = [NSColor systemOrangeColor];
                self.toolsActionButton.title = @"Install Missing Tools";
                self.toolsActionButton.hidden = NO;
            } else {
                self.toolsStatusLabel.stringValue = @"All build tools ready (Apple CLT · Homebrew · ghidra · unicorn · cmake · ffmpeg)";
                self.toolsStatusLabel.textColor = [NSColor systemGreenColor];
                self.toolsActionButton.hidden = YES;
            }
            [self layoutControlsForContentSize:self.rootView.bounds.size];
        });
    });
}

- (void)onRefreshTools:(id)sender { (void)sender; [self checkToolchainAsync]; }

- (void)onToolsAction:(id)sender {
    (void)sender;
    if (self.isRunning) return;
    if (!self.hasCLT) {
        [self runQuickCheck:@"/usr/bin/xcode-select" args:@[@"--install"]];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Apple Command Line Tools";
        alert.informativeText = @"macOS has launched the Command Line Tools installer. Finish that window, then click Refresh here.";
        [alert runModal];
        return;
    }
    if (!self.hasBrew) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Install Homebrew";
        alert.informativeText = @"Homebrew is needed to install ghidra, unicorn, cmake, and ffmpeg. Open https://brew.sh to install it, then click Refresh here.";
        [alert addButtonWithTitle:@"Open brew.sh"];
        [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://brew.sh"]];
        }
        return;
    }
    if (self.missingBrewFormulas.count > 0) {
        NSString *brew = [self brewExecutablePath];
        if (!brew) return;
        [self setLogVisible:YES];
        [self clearLog];
        NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObject:@"install"];
        [args addObjectsFromArray:self.missingBrewFormulas];
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Installing via Homebrew: %@...",
                                        [self.missingBrewFormulas componentsJoinedByString:@", "]];
        self.progressBar.indeterminate = YES;
        [self.progressBar startAnimation:nil];
        [self startRunnerWithExe:brew args:args workingDirectory:self.repoRoot extraEnv:@{} usePTY:NO isToolInstall:YES];
    }
}

#pragma mark - Running quick-install.sh

- (void)onInstallClicked:(id)sender {
    (void)sender;
    if (self.isRunning) return;

    MBSourceTab tab = [self activeTab];
    NSMutableArray<NSString *> *args = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *env = [NSMutableDictionary dictionary];
    env[@"MACBETH_GUI"] = @"1";
    env[@"MACBETH_DEST_DIR"] = self.destDir;
    BOOL usePTY = NO;

    if (tab == MBSourceTabLocal) {
        if (!self.selectedLocalPath.length) {
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = @"Select Game Files";
            alert.informativeText = @"Drop a game folder, existing .app bundle, or GOG setup_*.exe into the box above (or click Browse).";
            [alert runModal];
            return;
        }
        NSString *game = [self effectiveGameId];
        if (game.length) [args addObjectsFromArray:@[@"--game", game]];
    } else if (tab == MBSourceTabSteam) {
        NSString *user = [self.steamUserField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!user.length || [user rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]].location != NSNotFound) {
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = @"Enter Steam Username";
            alert.informativeText = @"Enter your Steam account login name (without spaces) before starting the download.";
            [alert runModal];
            return;
        }
        NSString *game = [self effectiveGameId];
        NSString *appid = self.steamEditionPopup.selectedItem.representedObject ?: @"";
        NSString *lang = self.steamLangPopup.selectedItem.representedObject ?: @"en";
        [args addObjectsFromArray:@[@"--download-steam", @"--game", game, @"--lang", lang]];
        env[@"MACBETH_STEAM_APPID"] = appid;
        env[@"MACBETH_STEAM_USER"] = user;
        usePTY = YES;
    } else if (tab == MBSourceTabGOG) {
        NSString *authURL = [self.gogAuthURLField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!authURL.length) {
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = @"Paste GOG Login URL";
            alert.informativeText = @"Click 'Open GOG Login in Browser', sign in to GOG, and paste the resulting on_login_success URL before starting.";
            [alert runModal];
            return;
        }
        NSString *game = [self effectiveGameId];
        NSString *edition = self.gogEditionPopup.selectedItem.representedObject ?: @"";
        NSString *lang = self.gogLangPopup.selectedItem.representedObject ?: @"en";
        [args addObjectsFromArray:@[@"--download-gog", @"--game", game, @"--lang", lang]];
        if (edition.length) env[@"MACBETH_GOG_EDITION"] = edition;
        env[@"MACBETH_GOG_AUTH_URL"] = authURL;
    } else if (tab == MBSourceTabLossless) {
        NSString *user = [self.losslessSteamUserField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!user.length || [user rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]].location != NSNotFound) {
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = @"Enter Steam Username";
            alert.informativeText = @"Enter your Steam account login name (without spaces) to download Lossless Scaling.";
            [alert runModal];
            return;
        }
        [args addObject:@"--download-lossless"];
        env[@"MACBETH_STEAM_USER"] = user;
        usePTY = YES;
    }

    if (tab != MBSourceTabLossless) {
        if (self.optMtld3d.state == NSControlStateValueOff) [args addObject:@"--no-mtld3d"];
        if (self.optReShade.state == NSControlStateValueOff) [args addObject:@"--no-reshade"];
        if (self.optUnpackDRM.state == NSControlStateValueOn) [args addObject:@"--unpack-drm"];

        NSString *game = [self effectiveGameId];
        if (tab != MBSourceTabGOG) {
            if (self.optSteamIntegration.state == NSControlStateValueOff) {
                [args addObject:@"--no-steam"];
            } else if ([game isEqualToString:@"fallout3"] || [game isEqualToString:@"oblivion"]) {
                [args addObject:@"--with-steam"];
            }
            if (self.optSteamCloud.enabled && self.optSteamCloud.state == NSControlStateValueOn) {
                [args addObject:@"--steam-cloud"];
            }
        }
        if (self.optDMG.state == NSControlStateValueOn) [args addObject:@"--dmg"];
        if (self.optKeepGhidra.state == NSControlStateValueOn) {
            [args addObject:@"--keep-ghidra"];
        } else if (self.optKeepCache.state == NSControlStateValueOn) {
            [args addObject:@"--keep-cache"];
        }
        if (tab == MBSourceTabLocal) {
            [args addObject:self.selectedLocalPath];
        }
    }

    [self clearLog];
    self.completedOutputPath = nil;
    self.lastErrorMessage = nil;
    self.inDownloadPhase = NO;
    self.currentStep = 0;
    self.totalSteps = 7;
    self.revealButton.hidden = YES;
    self.openGameButton.hidden = YES;
    self.syncCancelled = NO;
    self.activeTaskIsToolInstall = NO;
    [self.lineBuffer setString:@""];
    [self setControlsRunning:YES usePTY:usePTY];

    if (![self shouldAutoUpdateRepo]) {
        NSString *scriptPath = [self.repoRoot stringByAppendingPathComponent:@"quick-install.sh"];
        if (![[NSFileManager defaultManager] isExecutableFileAtPath:scriptPath]) {
            [self appendLogLine:[NSString stringWithFormat:@"Installer payload missing: %@", scriptPath]];
            [self finishProcessWithStatus:1 cancelled:NO];
            return;
        }
        NSMutableArray<NSString *> *fullArgs = [NSMutableArray arrayWithObject:scriptPath];
        [fullArgs addObjectsFromArray:args];
        self.progressBar.indeterminate = NO;
        self.progressBar.doubleValue = 2.0;
        self.statusLabel.stringValue = @"Starting MacBeth installer...";
        [self startRunnerWithExe:@"/bin/bash" args:fullArgs workingDirectory:self.repoRoot extraEnv:env usePTY:usePTY isToolInstall:NO];
        return;
    }

    self.progressBar.indeterminate = YES;
    [self.progressBar startAnimation:nil];
    self.statusLabel.stringValue = @"Checking for latest MacBeth on GitHub...";

    NSArray<NSString *> *flagArgs = [args copy];
    NSDictionary<NSString *, NSString *> *runEnv = [env copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *commitSHA = nil;
        NSString *effectiveRoot = [weakSelf syncLatestRepoToCacheWithLog:^(NSString *line) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf appendLogLine:line];
            });
        } commitOut:&commitSHA];

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (strongSelf.syncCancelled || !effectiveRoot.length) {
                [strongSelf finishProcessWithStatus:0 cancelled:YES];
                return;
            }
            NSString *scriptPath = [effectiveRoot stringByAppendingPathComponent:@"quick-install.sh"];
            if (![[NSFileManager defaultManager] isExecutableFileAtPath:scriptPath]) {
                [strongSelf appendLogLine:[NSString stringWithFormat:@"Could not find quick-install.sh at: %@", scriptPath]];
                [strongSelf finishProcessWithStatus:1 cancelled:NO];
                return;
            }
            if (commitSHA.length) {
                [strongSelf appendLogLine:[NSString stringWithFormat:@"==> Using MacBeth main @ %@", commitSHA]];
            }
            NSMutableArray<NSString *> *fullArgs = [NSMutableArray arrayWithObject:scriptPath];
            [fullArgs addObjectsFromArray:flagArgs];
            [strongSelf.progressBar stopAnimation:nil];
            strongSelf.progressBar.indeterminate = NO;
            strongSelf.progressBar.doubleValue = 2.0;
            strongSelf.statusLabel.stringValue = commitSHA.length
                ? [NSString stringWithFormat:@"Starting MacBeth (%@)...", commitSHA]
                : @"Starting MacBeth installer...";
            [strongSelf startRunnerWithExe:@"/bin/bash"
                                      args:fullArgs
                          workingDirectory:effectiveRoot
                                  extraEnv:runEnv
                                    usePTY:usePTY
                             isToolInstall:NO];
        });
    });
}

- (void)startRunnerWithExe:(NSString *)exe
                      args:(NSArray<NSString *> *)args
          workingDirectory:(NSString *)cwd
                  extraEnv:(NSDictionary<NSString *, NSString *> *)env
                    usePTY:(BOOL)usePTY
             isToolInstall:(BOOL)isToolInstall {
    self.activeTaskIsToolInstall = isToolInstall;
    [self.lineBuffer setString:@""];
    [self setControlsRunning:YES usePTY:usePTY];

    NSError *err = nil;
    if (![self.runner launchExecutable:exe
                             arguments:args
                      workingDirectory:cwd
                      extraEnvironment:env
                                usePTY:usePTY
                                 error:&err]) {
        [self appendLogLine:[NSString stringWithFormat:@"Failed to launch process: %@", err.localizedDescription]];
        [self finishProcessWithStatus:1 cancelled:NO];
    }
}

- (void)setControlsRunning:(BOOL)running usePTY:(BOOL)usePTY {
    self.isRunning = running;
    self.installButton.enabled = !running;
    self.stopButton.enabled = running;
    self.sourceTabs.enabled = !running;
    self.browseButton.enabled = !running;
    self.autoDetectButton.enabled = !running;
    self.localGamePopup.enabled = !running;
    self.detectedCopiesPopup.enabled = (!running && self.detectedCopies.count > 0);
    self.steamGamePopup.enabled = !running;
    self.steamEditionPopup.enabled = !running;
    self.steamLangPopup.enabled = !running;
    self.steamUserField.enabled = !running;
    self.gogGamePopup.enabled = !running;
    self.gogLangPopup.enabled = !running;
    self.gogOpenBrowserButton.enabled = !running;
    self.gogAuthURLField.enabled = !running;
    self.losslessSteamUserField.enabled = !running;
    self.destChooseButton.enabled = !running;
    self.toolsActionButton.enabled = !running;
    self.toolsRefreshButton.enabled = !running;
    self.optMtld3d.enabled = !running;
    self.optReShade.enabled = !running;
    self.optUnpackDRM.enabled = !running;
    self.optDMG.enabled = !running;
    self.optKeepCache.enabled = !running;
    self.optKeepGhidra.enabled = !running;
    if (!running) {
        [self updateOptionStates];
        [self refreshGOGOptions];
    } else {
        self.optSteamIntegration.enabled = NO;
        self.optSteamCloud.enabled = NO;
        self.gogEditionPopup.enabled = NO;
    }

    self.ptyVisible = (running && usePTY);
    if (self.ptyVisible) {
        self.ptyPromptLabel.stringValue = @"Enter Steam password or Steam Guard code when SteamCMD prompts (never logged):";
        self.ptySecureField.stringValue = @"";
        self.ptyPlainField.stringValue = @"";
    }
    [self relayoutAndResizeWindow:YES];
}

#pragma mark - Output Parsing & Progress

- (void)handleOutputChunk:(NSString *)rawChunk {
    NSString *clean = MBStripANSI(rawChunk);
    clean = [clean stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    clean = [clean stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    [self.lineBuffer appendString:clean];

    if (self.runner.hasInteractiveInput) {
        NSString *lowerBuf = self.lineBuffer.lowercaseString;
        if ([lowerBuf containsString:@"password:"]) {
            self.ptyPromptLabel.stringValue = @"SteamCMD is asking for your Steam password (or approve in Steam Mobile App):";
            [self focusPTYField];
        } else if ([lowerBuf containsString:@"steam guard"] || [lowerBuf containsString:@"two-factor"] ||
                   [lowerBuf containsString:@"auth code"]) {
            self.ptyPromptLabel.stringValue = @"SteamCMD is asking for your Steam Guard / 2FA code:";
            [self focusPTYField];
        }
    }

    NSRange nl = [self.lineBuffer rangeOfString:@"\n"];
    while (nl.location != NSNotFound) {
        NSString *line = [self.lineBuffer substringToIndex:nl.location];
        [self.lineBuffer deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
        [self processLine:line];
        nl = [self.lineBuffer rangeOfString:@"\n"];
    }
}

- (void)processLine:(NSString *)line {
    if ([line hasPrefix:@"@@STEP "]) {
        NSString *rest = [line substringFromIndex:7];
        NSRange sp = [rest rangeOfString:@" "];
        if (sp.location != NSNotFound) {
            NSString *frac = [rest substringToIndex:sp.location];
            NSString *msg = [rest substringFromIndex:sp.location + 1];
            NSArray<NSString *> *parts = [frac componentsSeparatedByString:@"/"];
            if (parts.count == 2) {
                self.currentStep = parts[0].integerValue;
                self.totalSteps = MAX(1, parts[1].integerValue);
                double basePct = ((double)(self.currentStep - 1) / (double)self.totalSteps) * 100.0;
                [self.progressBar stopAnimation:nil];
                self.progressBar.indeterminate = NO;
                if (self.inDownloadPhase) {
                    self.inDownloadPhase = NO;
                    self.progressBar.doubleValue = basePct;
                    if (self.ptyVisible) {
                        self.ptyVisible = NO;
                        self.ptySecureField.stringValue = @"";
                        self.ptyPlainField.stringValue = @"";
                        [self relayoutAndResizeWindow:YES];
                    }
                } else {
                    self.progressBar.doubleValue = MAX(self.progressBar.doubleValue, basePct);
                }
                self.statusLabel.stringValue = [NSString stringWithFormat:@"Step %ld/%ld — %@",
                                                (long)self.currentStep, (long)self.totalSteps, msg];
            }
        }
        return;
    }
    if ([line hasPrefix:@"@@DL_PROGRESS "]) {
        NSString *rest = [line substringFromIndex:14];
        NSRange sp = [rest rangeOfString:@" "];
        double pct = -1.0;
        NSString *msg = rest;
        if (sp.location != NSNotFound) {
            pct = [[rest substringToIndex:sp.location] doubleValue];
            msg = [rest substringFromIndex:sp.location + 1];
        }
        self.inDownloadPhase = YES;
        if (pct < 0.0) {
            self.progressBar.indeterminate = YES;
            [self.progressBar startAnimation:nil];
            self.statusLabel.stringValue = (self.currentStep > 0)
                ? [NSString stringWithFormat:@"Step %ld/%ld — %@", (long)self.currentStep, (long)self.totalSteps, msg]
                : msg;
        } else {
            if (self.ptyVisible) {
                self.ptyVisible = NO;
                self.ptySecureField.stringValue = @"";
                self.ptyPlainField.stringValue = @"";
                [self relayoutAndResizeWindow:YES];
            }
            [self.progressBar stopAnimation:nil];
            self.progressBar.indeterminate = NO;
            self.progressBar.doubleValue = MIN(100.0, MAX(0.0, pct));
            self.statusLabel.stringValue = (self.currentStep > 0)
                ? [NSString stringWithFormat:@"Step %ld/%ld — %@ (%.0f%%)", (long)self.currentStep, (long)self.totalSteps, msg, pct]
                : [NSString stringWithFormat:@"%@ (%.0f%%)", msg, pct];
        }
        return;
    }
    if ([line hasPrefix:@"@@PROMPT "]) {
        NSString *rest = [line substringFromIndex:9];
        NSRange sp = [rest rangeOfString:@" "];
        if (sp.location != NSNotFound) {
            NSString *kind = [rest substringToIndex:sp.location];
            NSString *msg = [rest substringFromIndex:sp.location + 1];
            if (!self.ptyVisible) {
                self.ptyVisible = YES;
                [self relayoutAndResizeWindow:YES];
            }
            self.ptyPromptLabel.stringValue = msg;
            if ([kind isEqualToString:@"password"] || [kind isEqualToString:@"steamguard"]) {
                [self focusPTYField];
            }
        }
        return;
    }
    if ([line hasPrefix:@"@@PROGRESS "]) {
        double subPct = [[line substringFromIndex:11] doubleValue];
        if (self.currentStep > 0 && self.totalSteps > 0) {
            double stepStart = ((double)(self.currentStep - 1) / (double)self.totalSteps) * 100.0;
            double stepSpan = (1.0 / (double)self.totalSteps) * 100.0;
            self.progressBar.indeterminate = NO;
            self.progressBar.doubleValue = stepStart + (subPct / 100.0) * stepSpan;
            self.statusLabel.stringValue = [NSString stringWithFormat:@"Step %ld/%ld — Compiling native ARM64 engine & game code (%.0f%%)",
                                            (long)self.currentStep, (long)self.totalSteps, subPct];
        }
        return;
    }
    if ([line hasPrefix:@"@@ERROR "]) {
        self.lastErrorMessage = [line substringFromIndex:8];
        return;
    }
    if ([line hasPrefix:@"@@DONE_LOSSLESS "]) {
        self.completedOutputPath = [line substringFromIndex:16];
        return;
    }
    if ([line hasPrefix:@"@@DONE "]) {
        self.completedOutputPath = [line substringFromIndex:7];
        return;
    }
    [self appendLogLine:line];
}

- (void)finishProcessWithStatus:(int)exitCode cancelled:(BOOL)cancelled {
    if (self.lineBuffer.length > 0) {
        [self processLine:[self.lineBuffer copy]];
        [self.lineBuffer setString:@""];
    }
    [self.progressBar stopAnimation:nil];
    self.progressBar.indeterminate = NO;
    [self setControlsRunning:NO usePTY:NO];

    if (self.activeTaskIsToolInstall) {
        if (exitCode == 0) {
            self.progressBar.doubleValue = 100.0;
            self.statusLabel.stringValue = @"Homebrew tools installed successfully.";
        } else {
            self.statusLabel.stringValue = cancelled
                ? @"Tool installation cancelled."
                : [NSString stringWithFormat:@"Homebrew tool install failed (exit %d).", exitCode];
        }
        [self checkToolchainAsync];
        return;
    }

    if (cancelled) {
        self.statusLabel.stringValue = @"Installation stopped by user.";
        self.progressBar.doubleValue = 0.0;
        return;
    }

    if (exitCode == 0) {
        self.progressBar.doubleValue = 100.0;
        if (self.completedOutputPath.length) {
            self.statusLabel.stringValue = [NSString stringWithFormat:@"Done! %@ is ready.",
                                            self.completedOutputPath.lastPathComponent];
            self.revealButton.hidden = NO;
            self.openGameButton.hidden = ![self.completedOutputPath hasSuffix:@".app"];
            [self layoutControlsForContentSize:self.rootView.bounds.size];
        } else {
            self.statusLabel.stringValue = @"Done!";
        }
        [self refreshLosslessStatus];
        [self checkToolchainAsync];
    } else {
        NSString *msg = self.lastErrorMessage.length
            ? self.lastErrorMessage
            : [NSString stringWithFormat:@"Installer failed with exit code %d. Click Show Details for logs.", exitCode];
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", msg];
        [self setLogVisible:YES];
    }
}

#pragma mark - PTY Input & Stop

- (void)focusPTYField {
    NSView *field = (self.ptyShowToggle.state == NSControlStateValueOn) ? self.ptyPlainField : self.ptySecureField;
    [self.window makeFirstResponder:field];
}

- (void)onTogglePTYShow:(id)sender {
    (void)sender;
    BOOL show = (self.ptyShowToggle.state == NSControlStateValueOn);
    if (show) {
        self.ptyPlainField.stringValue = self.ptySecureField.stringValue;
        self.ptySecureField.hidden = YES;
        self.ptyPlainField.hidden = NO;
    } else {
        self.ptySecureField.stringValue = self.ptyPlainField.stringValue;
        self.ptyPlainField.hidden = YES;
        self.ptySecureField.hidden = NO;
    }
    [self focusPTYField];
}

- (void)onSendPTYInput:(id)sender {
    (void)sender;
    if (!self.runner.hasInteractiveInput) return;
    BOOL show = (self.ptyShowToggle.state == NSControlStateValueOn);
    NSString *text = show ? self.ptyPlainField.stringValue : self.ptySecureField.stringValue;
    self.ptySecureField.stringValue = @"";
    self.ptyPlainField.stringValue = @"";
    [self.runner sendInputLine:text];
}

- (void)onStopClicked:(id)sender {
    (void)sender;
    [self appendLogLine:@"\n==> Stopping active process..."];
    self.syncCancelled = YES;
    [self.activeSyncTask terminate];
    [self.runner stop];
}

#pragma mark - Log & Output Actions

- (void)clearLog { self.logTextView.string = @""; }

- (void)appendLogLine:(NSString *)line {
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor labelColor],
    };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:[line stringByAppendingString:@"\n"]
                                                             attributes:attrs];
    [self.logTextView.textStorage appendAttributedString:as];
    [self.logTextView scrollRangeToVisible:NSMakeRange(self.logTextView.string.length, 0)];
}

- (void)setLogVisible:(BOOL)visible {
    if (_logVisible == visible) return;
    _logVisible = visible;
    self.detailsToggleButton.title = visible ? @"Hide Details" : @"Show Details";
    [self relayoutAndResizeWindow:YES];
}

- (void)onToggleDetails:(id)sender { (void)sender; [self setLogVisible:!self.logVisible]; }

- (void)onRevealOutput:(id)sender {
    (void)sender;
    if (!self.completedOutputPath.length) return;
    NSURL *url = [NSURL fileURLWithPath:self.completedOutputPath];
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
}

- (void)onOpenOutput:(id)sender {
    (void)sender;
    if (!self.completedOutputPath.length) return;
    NSURL *url = [NSURL fileURLWithPath:self.completedOutputPath];
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:url
                                          configuration:[NSWorkspaceOpenConfiguration configuration]
                                      completionHandler:nil];
}

@end

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        MBInstallerApp *delegate = [[MBInstallerApp alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
