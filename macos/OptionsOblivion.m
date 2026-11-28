#import "FNVOptions.h"
#import "FNVLSFG.h"

#ifndef FNV_PROBE

#include "FNVDisplay.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSString *prefKey(NSString *suffix) {
    return [GAME_PREF_PREFIX stringByAppendingString:suffix];
}

typedef struct {
    int preset;          // 0=Keep FalloutPrefs.ini, 1=Low, 2=Medium, 3=High, 4=Ultra
    unsigned renderScale;// 50..100 (default 100 = Native)
    int upscaler;        // 0=Bilinear, 1=MetalFX Spatial
    int antiAliasing;    // 0=Off, 1=SMAA, 2=FXAA
    int textureSize;     // 0=Large (skip 0), 1=Medium (skip 1), 2=Small (skip 2)
    int anisotropy;      // 0, 2, 4, 8, 15
    int shadowQuality;   // 0=Off, 1=Medium (256), 2=High (512), 3=Ultra (1024)
    int waterQuality;    // 0=Low, 1=Medium, 2=High (512), 3=Ultra (1024)
    int screenEffects;   // 0=Off, 1=Bloom, 2=HDR, 3=HDR + Depth of Field
    int fovPreset;       // 0=Keep Oblivion.ini, 1=Original, 2=Expanded, 3=Wide, 4=Custom
    int worldFov;        // 75..105 (fDefaultFOV)
    FNVDisplayMode displayMode;
    int maxFps;          // 0 = Unlocked, 60 / 90 / 120
    BOOL vsync;          // iPresentInterval (0/1)
    int lsfgMode;        // 0 = Off, 1 = LSFG 2x Perf, 2 = LSFG 2x Quality, 3 = Apple Vision
    BOOL disableMouseAccel;
    BOOL skipLauncher;
} OblivionOptions;

static int clampInt(int v, int lo, int hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static void applyFovPresetDefaults(OblivionOptions *opts, int fovPreset) {
    switch (fovPreset) {
    case 2: opts->worldFov = 90; break;  // Expanded
    case 3: opts->worldFov = 100; break; // Wide
    case 1: default: opts->worldFov = 75; break; // Original
    }
}

static int matchingFovPreset(int worldFov) {
    if (worldFov == 75) return 1;
    if (worldFov == 90) return 2;
    if (worldFov == 100) return 3;
    return 4;
}

static void applyPresetDefaults(OblivionOptions *opts, int preset) {
    switch (preset) {
    case 1: // Low
        opts->textureSize = 1; opts->anisotropy = 0; opts->shadowQuality = 0;
        opts->waterQuality = 0; opts->screenEffects = 0;
        break;
    case 2: // Medium
        opts->textureSize = 0; opts->anisotropy = 2; opts->shadowQuality = 1;
        opts->waterQuality = 1; opts->screenEffects = 2;
        break;
    case 3: // High
        opts->textureSize = 0; opts->anisotropy = 8; opts->shadowQuality = 2;
        opts->waterQuality = 2; opts->screenEffects = 3;
        break;
    case 4: // Ultra
    default:
        opts->textureSize = 0; opts->anisotropy = 15; opts->shadowQuality = 3;
        opts->waterQuality = 3; opts->screenEffects = 3;
        break;
    }
}

static OblivionOptions loadOblivionOptions(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    OblivionOptions opts = {0};
    id pObj = [ud objectForKey:prefKey(@"QualityPreset")];
    opts.preset = pObj ? (int)[pObj integerValue] : 4; // Ultra default
    if (opts.preset < 0 || opts.preset > 4) opts.preset = 4;
    applyPresetDefaults(&opts, opts.preset > 0 ? opts.preset : 4);

    id rsObj = [ud objectForKey:prefKey(@"RenderScale")];
    opts.renderScale = rsObj ? (unsigned)[rsObj integerValue] : 100u;
    if (opts.renderScale < 50u || opts.renderScale > 100u) opts.renderScale = 100u;
    id upObj = [ud objectForKey:prefKey(@"Upscaler")];
    opts.upscaler = upObj ? (int)[upObj integerValue] : 1;
    if (opts.upscaler < 0 || opts.upscaler > 1) opts.upscaler = 1;
    id aaObj = [ud objectForKey:prefKey(@"AntiAliasing")];
    opts.antiAliasing = aaObj ? (int)[aaObj integerValue] : 0;
    if (opts.antiAliasing < 0 || opts.antiAliasing > 2) opts.antiAliasing = 0;

    id tObj = [ud objectForKey:prefKey(@"TextureSize")];
    if (tObj) opts.textureSize = clampInt((int)[tObj integerValue], 0, 2);
    id sObj = [ud objectForKey:prefKey(@"ShadowQuality")];
    if (sObj) opts.shadowQuality = clampInt((int)[sObj integerValue], 0, 3);
    id wObj = [ud objectForKey:prefKey(@"WaterQuality")];
    if (wObj) opts.waterQuality = clampInt((int)[wObj integerValue], 0, 3);
    id eObj = [ud objectForKey:prefKey(@"ScreenEffects")];
    if (eObj) opts.screenEffects = clampInt((int)[eObj integerValue], 0, 3);

    id vsObj = [ud objectForKey:prefKey(@"VSync")];
    opts.vsync = vsObj ? [vsObj boolValue] : YES;
    id fpsObj = [ud objectForKey:prefKey(@"MaxFPS")];
    opts.maxFps = fpsObj ? (int)[fpsObj integerValue] : 60;
    if (opts.maxFps != 0 && opts.maxFps != 60 && opts.maxFps != 90 && opts.maxFps != 120) opts.maxFps = 60;
    id lsfgObj = [ud objectForKey:prefKey(@"LSFGMode")];
    opts.lsfgMode = lsfgObj ? clampInt((int)[lsfgObj integerValue], 0, 3) : 0;
    NSString *savedDll = [ud stringForKey:@"FNVLSFGDllPath"];
    if (savedDll.length > 0) fnv_lsfg_set_dll_path(savedDll.fileSystemRepresentation);

    id fpObj = [ud objectForKey:prefKey(@"FovPreset")];
    opts.fovPreset = fpObj ? (int)[fpObj integerValue] : 1; // Original default
    if (opts.fovPreset < 0 || opts.fovPreset > 4) opts.fovPreset = 1;
    id wfObj = [ud objectForKey:prefKey(@"WorldFov")];
    if (wfObj) opts.worldFov = clampInt((int)[wfObj integerValue], 75, 105);
    if (opts.fovPreset >= 1 && opts.fovPreset <= 3) {
        applyFovPresetDefaults(&opts, opts.fovPreset);
    } else if (opts.fovPreset == 4) {
        opts.fovPreset = matchingFovPreset(opts.worldFov);
    } else {
        opts.worldFov = 75;
    }

    id dmObj = [ud objectForKey:prefKey(@"DisplayMode")];
    if (dmObj) {
        NSInteger dm = [dmObj integerValue];
        opts.displayMode = (dm >= FNVDisplayModeWindowed && dm <= FNVDisplayModeBorderlessFullscreen)
            ? (FNVDisplayMode)dm
            : FNVDisplayModeFullscreen;
    } else {
        id fsObj = [ud objectForKey:prefKey(@"Fullscreen")];
        opts.displayMode = (!fsObj || [fsObj boolValue]) ? FNVDisplayModeFullscreen : FNVDisplayModeWindowed;
    }
    id maObj = [ud objectForKey:prefKey(@"DisableMouseAccel")];
    opts.disableMouseAccel = maObj ? [maObj boolValue] : YES;
    id skObj = [ud objectForKey:prefKey(@"SkipLauncher")];
    opts.skipLauncher = skObj ? [skObj boolValue] : NO;

    const char *envPreset = getenv("FNV_PRESET");
    if (envPreset && envPreset[0]) {
        if (!strcasecmp(envPreset, "keep") || !strcmp(envPreset, "0")) opts.preset = 0;
        else if (!strcasecmp(envPreset, "low") || !strcmp(envPreset, "1")) { opts.preset = 1; applyPresetDefaults(&opts, 1); }
        else if (!strcasecmp(envPreset, "medium") || !strcmp(envPreset, "2")) { opts.preset = 2; applyPresetDefaults(&opts, 2); }
        else if (!strcasecmp(envPreset, "high") || !strcmp(envPreset, "3")) { opts.preset = 3; applyPresetDefaults(&opts, 3); }
        else if (!strcasecmp(envPreset, "ultra") || !strcmp(envPreset, "4")) { opts.preset = 4; applyPresetDefaults(&opts, 4); }
    }
    const char *envScale = getenv("FNV_RENDER_SCALE");
    if (envScale && envScale[0]) {
        unsigned v = (unsigned)strtoul(envScale, NULL, 10);
        if (v >= 50u && v <= 100u) opts.renderScale = v;
    }
    const char *envUp = getenv("FNV_UPSCALER");
    if (envUp && envUp[0]) {
        if (!strcasecmp(envUp, "bilinear") || !strcmp(envUp, "0")) opts.upscaler = 0;
        else if (!strcasecmp(envUp, "metalfx") || !strcmp(envUp, "1")) opts.upscaler = 1;
    }
    const char *envAA = getenv("FNV_AA");
    if (envAA && envAA[0]) {
        if (!strcasecmp(envAA, "off") || !strcasecmp(envAA, "none") || !strcmp(envAA, "0")) opts.antiAliasing = 0;
        else if (!strcasecmp(envAA, "smaa") || !strcmp(envAA, "1")) opts.antiAliasing = 1;
        else if (!strcasecmp(envAA, "fxaa") || !strcmp(envAA, "2")) opts.antiAliasing = 2;
    }
    const char *envFov = getenv("FNV_FOV");
    if (envFov && envFov[0]) {
        opts.worldFov = clampInt((int)strtol(envFov, NULL, 10), 75, 105);
        opts.fovPreset = matchingFovPreset(opts.worldFov);
    }
    const char *envFps = getenv("FNV_MAX_FPS");
    if (envFps && envFps[0]) {
        int v = atoi(envFps);
        opts.maxFps = (v == 0 || v == 60 || v == 90 || v == 120) ? v : 60;
    }
    if (getenv("FNV_NOVSYNC")) opts.vsync = NO;
    const char *envMA = getenv("FNV_MOUSE_ACCEL");
    if (envMA && envMA[0]) opts.disableMouseAccel = (atoi(envMA) == 0);
    const char *envBorderless = getenv("FNV_BORDERLESS");
    if (envBorderless && envBorderless[0] && atoi(envBorderless) != 0) {
        opts.displayMode = FNVDisplayModeBorderlessFullscreen;
    }
    if (getenv("FNV_WINDOWED")) opts.displayMode = FNVDisplayModeWindowed;
    return opts;
}

static void saveOblivionOptions(OblivionOptions opts) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:opts.preset forKey:prefKey(@"QualityPreset")];
    [ud setInteger:(NSInteger)opts.renderScale forKey:prefKey(@"RenderScale")];
    [ud setInteger:opts.upscaler forKey:prefKey(@"Upscaler")];
    [ud setInteger:opts.antiAliasing forKey:prefKey(@"AntiAliasing")];
    [ud setInteger:opts.textureSize forKey:prefKey(@"TextureSize")];
    [ud setInteger:opts.shadowQuality forKey:prefKey(@"ShadowQuality")];
    [ud setInteger:opts.waterQuality forKey:prefKey(@"WaterQuality")];
    [ud setInteger:opts.screenEffects forKey:prefKey(@"ScreenEffects")];
    [ud setBool:opts.vsync forKey:prefKey(@"VSync")];
    [ud setInteger:opts.maxFps forKey:prefKey(@"MaxFPS")];
    [ud setInteger:opts.lsfgMode forKey:prefKey(@"LSFGMode")];
    [ud setInteger:opts.fovPreset forKey:prefKey(@"FovPreset")];
    [ud setInteger:opts.worldFov forKey:prefKey(@"WorldFov")];
    [ud setInteger:opts.displayMode forKey:prefKey(@"DisplayMode")];
    [ud setBool:(opts.displayMode != FNVDisplayModeWindowed) forKey:prefKey(@"Fullscreen")];
    [ud setBool:opts.disableMouseAccel forKey:prefKey(@"DisableMouseAccel")];
    [ud setBool:opts.skipLauncher forKey:prefKey(@"SkipLauncher")];
    [ud synchronize];
}

@interface FNVOptionsController ()
@property (nonatomic) unsigned nativeW;
@property (nonatomic) unsigned nativeH;
@property (nonatomic) unsigned fullPanelH;
@property (nonatomic) unsigned backingW;
@property (nonatomic) unsigned backingH;
@property (nonatomic) int refreshHz;
@property (nonatomic) OblivionOptions savedOpts;
@property (nonatomic) BOOL hasSavedOpts;
@property (nonatomic, copy) void (^onPlay)(FNVLaunchSettings settings);

@property (nonatomic, strong) NSWindow *optionsWindow;
@property (nonatomic, strong) NSPopUpButton *presetPopup;
@property (nonatomic, strong) NSPopUpButton *scalePopup;
@property (nonatomic, strong) NSPopUpButton *upscalerPopup;
@property (nonatomic, strong) NSPopUpButton *aaPopup;
@property (nonatomic, strong) NSTextField *resPreviewLabel;
@property (nonatomic, strong) NSPopUpButton *texturePopup;
@property (nonatomic, strong) NSPopUpButton *shadowPopup;
@property (nonatomic, strong) NSPopUpButton *waterPopup;
@property (nonatomic, strong) NSPopUpButton *effectsPopup;
@property (nonatomic, strong) NSPopUpButton *displayPopup;
@property (nonatomic, strong) NSPopUpButton *fpsPopup;
@property (nonatomic, strong) NSPopUpButton *lsfgPopup;
@property (nonatomic, strong) NSButton *lsfgDllBtn;
@property (nonatomic, strong) NSButton *vsyncCheck;
@property (nonatomic, strong) NSPopUpButton *fovPresetPopup;
@property (nonatomic, strong) NSSlider *worldFovSlider;
@property (nonatomic, strong) NSTextField *worldFovValueLabel;
@property (nonatomic, strong) NSTextField *fovTipLabel;
@property (nonatomic, strong) NSButton *mouseAccelCheck;
@property (nonatomic, strong) NSButton *skipLauncherCheck;
@end

@implementation FNVOptionsController

- (instancetype)initWithNativeW:(unsigned)nativeW
                        nativeH:(unsigned)nativeH
                     fullPanelH:(unsigned)fullPanelH
                       backingW:(unsigned)backingW
                       backingH:(unsigned)backingH
                      refreshHz:(int)refreshHz {
    self = [super init];
    if (self) {
        _nativeW = nativeW;
        _nativeH = nativeH;
        _fullPanelH = fullPanelH;
        _backingW = backingW;
        _backingH = backingH;
        _refreshHz = refreshHz;
    }
    return self;
}

- (BOOL)shouldShowLauncher {
    OblivionOptions opts = loadOblivionOptions();
    const char *headlessEnv = getenv("FNV_HEADLESS");
    BOOL isHeadless = (headlessEnv && headlessEnv[0] && headlessEnv[0] != '0');
    BOOL optionHeld = (NSEvent.modifierFlags & NSEventModifierFlagOption) != 0;
    return !isHeadless && !getenv("FNV_SKIP_LAUNCHER") && (!opts.skipLauncher || optionHeld);
}

- (void)enableOptionsOnNextLaunch {
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:prefKey(@"SkipLauncher")];
    [NSUserDefaults.standardUserDefaults synchronize];
}

- (FNVLaunchSettings)currentLaunchSettings {
    OblivionOptions opts = loadOblivionOptions();
    self.savedOpts = opts;
    self.hasSavedOpts = YES;
    return (FNVLaunchSettings){opts.renderScale, opts.upscaler, opts.antiAliasing, opts.displayMode,
                               opts.maxFps, opts.vsync, opts.lsfgMode};
}

- (void)updateDetailControlsEnabled {
    BOOL enable = (self.presetPopup.selectedItem.tag != 0);
    self.texturePopup.enabled = enable;
    self.shadowPopup.enabled = enable;
    self.waterPopup.enabled = enable;
    self.effectsPopup.enabled = enable;
}

- (void)presetChanged:(id)sender {
    (void)sender;
    int p = (int)self.presetPopup.selectedItem.tag;
    if (p > 0) {
        OblivionOptions tmp = {0};
        applyPresetDefaults(&tmp, p);
        [self.texturePopup selectItemWithTag:tmp.textureSize];
        [self.shadowPopup selectItemWithTag:tmp.shadowQuality];
        [self.waterPopup selectItemWithTag:tmp.waterQuality];
        [self.effectsPopup selectItemWithTag:tmp.screenEffects];
    }
    [self updateDetailControlsEnabled];
}

- (void)updateResolutionPreview {
    unsigned pct = (unsigned)self.scalePopup.selectedItem.tag;
    if (pct < 50u) pct = 50u;
    if (pct > 100u) pct = 100u;
    unsigned outH = self.nativeH;
    if (self.displayPopup.selectedItem.tag == FNVDisplayModeBorderlessFullscreen && self.fullPanelH > self.nativeH) {
        outH = self.fullPanelH;
    }
    unsigned rw = self.nativeW, rh = outH;
    if (pct < 100u) {
        rw = ((self.nativeW * pct / 100u) + 1u) & ~1u;
        rh = ((outH * pct / 100u) + 1u) & ~1u;
        if (rw < 640u) rw = 640u;
        if (rh < 480u) rh = 480u;
    }
    BOOL scaled = (rw != self.nativeW || rh != outH);
    self.upscalerPopup.enabled = scaled;
    if (scaled) {
        NSString *up = (self.upscalerPopup.selectedItem.tag == 1) ? @"MetalFX" : @"Bilinear";
        self.resPreviewLabel.stringValue = [NSString stringWithFormat:@"Render: %ux%u → %ux%u (%@)",
                                            rw, rh, self.nativeW, outH, up];
    } else {
        self.resPreviewLabel.stringValue = [NSString stringWithFormat:@"Render: %ux%u (Native)",
                                            self.nativeW, outH];
    }
}

- (void)scaleChanged:(id)sender { (void)sender; [self updateResolutionPreview]; }
- (void)upscalerChanged:(id)sender { (void)sender; [self updateResolutionPreview]; }
- (void)displayModeChanged:(id)sender { (void)sender; [self updateResolutionPreview]; }

- (void)updateFovUI {
    int fp = (int)self.fovPresetPopup.selectedItem.tag;
    int wf = clampInt((int)llround(self.worldFovSlider.doubleValue), 75, 105);
    BOOL enable = (fp != 0);
    self.worldFovSlider.enabled = enable;
    self.worldFovValueLabel.stringValue = [NSString stringWithFormat:@"%d°", wf];
    self.worldFovValueLabel.textColor = enable ? NSColor.labelColor : NSColor.tertiaryLabelColor;
    if (!enable) {
        self.fovTipLabel.stringValue = @"Keeping the existing fDefaultFOV in Oblivion.ini.";
    } else {
        self.fovTipLabel.stringValue = @"One FOV applies to both the world and first-person view.";
    }
}

- (void)fovPresetChanged:(id)sender {
    (void)sender;
    int fp = (int)self.fovPresetPopup.selectedItem.tag;
    if (fp >= 1 && fp <= 3) {
        OblivionOptions tmp = {0};
        applyFovPresetDefaults(&tmp, fp);
        self.worldFovSlider.integerValue = tmp.worldFov;
    }
    [self updateFovUI];
}

- (void)fovSliderChanged:(id)sender {
    (void)sender;
    int wf = clampInt((int)llround(self.worldFovSlider.doubleValue), 75, 105);
    self.worldFovSlider.integerValue = wf;
    [self.fovPresetPopup selectItemWithTag:matchingFovPreset(wf)];
    [self updateFovUI];
}

- (void)quitClicked:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

- (void)playClicked:(id)sender {
    (void)sender;
    OblivionOptions opts;
    opts.preset = (int)self.presetPopup.selectedItem.tag;
    opts.renderScale = (unsigned)self.scalePopup.selectedItem.tag;
    opts.upscaler = (int)self.upscalerPopup.selectedItem.tag;
    opts.antiAliasing = (int)self.aaPopup.selectedItem.tag;
    opts.textureSize = (int)self.texturePopup.selectedItem.tag;
    opts.shadowQuality = (int)self.shadowPopup.selectedItem.tag;
    opts.waterQuality = (int)self.waterPopup.selectedItem.tag;
    opts.screenEffects = (int)self.effectsPopup.selectedItem.tag;
    opts.maxFps = (int)self.fpsPopup.selectedItem.tag;
    opts.lsfgMode = (int)self.lsfgPopup.selectedItem.tag;
    opts.vsync = (self.vsyncCheck.state == NSControlStateValueOn);
    opts.fovPreset = (int)self.fovPresetPopup.selectedItem.tag;
    opts.worldFov = clampInt((int)llround(self.worldFovSlider.doubleValue), 75, 105);
    opts.displayMode = (FNVDisplayMode)self.displayPopup.selectedItem.tag;
    opts.disableMouseAccel = (self.mouseAccelCheck.state == NSControlStateValueOn);
    opts.skipLauncher = (self.skipLauncherCheck.state == NSControlStateValueOn);
    saveOblivionOptions(opts);

    const char *envScale = getenv("FNV_RENDER_SCALE");
    if (envScale && envScale[0]) {
        unsigned v = (unsigned)strtoul(envScale, NULL, 10);
        if (v >= 50u && v <= 100u) opts.renderScale = v;
    }
    const char *envUp = getenv("FNV_UPSCALER");
    if (envUp && envUp[0]) {
        if (!strcasecmp(envUp, "bilinear") || !strcmp(envUp, "0")) opts.upscaler = 0;
        else if (!strcasecmp(envUp, "metalfx") || !strcmp(envUp, "1")) opts.upscaler = 1;
    }
    const char *envAA = getenv("FNV_AA");
    if (envAA && envAA[0]) {
        if (!strcasecmp(envAA, "off") || !strcasecmp(envAA, "none") || !strcmp(envAA, "0")) opts.antiAliasing = 0;
        else if (!strcasecmp(envAA, "smaa") || !strcmp(envAA, "1")) opts.antiAliasing = 1;
        else if (!strcasecmp(envAA, "fxaa") || !strcmp(envAA, "2")) opts.antiAliasing = 2;
    }
    const char *envFov = getenv("FNV_FOV");
    if (envFov && envFov[0]) {
        opts.worldFov = clampInt((int)strtol(envFov, NULL, 10), 75, 105);
        opts.fovPreset = matchingFovPreset(opts.worldFov);
    }
    const char *envFps = getenv("FNV_MAX_FPS");
    if (envFps && envFps[0]) {
        int v = atoi(envFps);
        opts.maxFps = (v == 0 || v == 60 || v == 90 || v == 120) ? v : 60;
    }
    if (getenv("FNV_NOVSYNC")) opts.vsync = NO;
    const char *envBorderless = getenv("FNV_BORDERLESS");
    if (envBorderless && envBorderless[0] && atoi(envBorderless) != 0) {
        opts.displayMode = FNVDisplayModeBorderlessFullscreen;
    }
    if (getenv("FNV_WINDOWED")) opts.displayMode = FNVDisplayModeWindowed;
    const char *envMA = getenv("FNV_MOUSE_ACCEL");
    if (envMA && envMA[0]) opts.disableMouseAccel = (atoi(envMA) == 0);

    self.savedOpts = opts;
    self.hasSavedOpts = YES;
    if (self.onPlay) {
        self.onPlay((FNVLaunchSettings){opts.renderScale, opts.upscaler, opts.antiAliasing, opts.displayMode,
                                        opts.maxFps, opts.vsync, opts.lsfgMode});
    }
}

- (void)chooseLSFGDll:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Select Lossless.dll (Lossless Scaling)";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
        NSString *path = panel.URL.path;
        [NSUserDefaults.standardUserDefaults setObject:path forKey:@"FNVLSFGDllPath"];
        [NSUserDefaults.standardUserDefaults synchronize];
        fnv_lsfg_set_dll_path(path.fileSystemRepresentation);
        self.lsfgDllBtn.toolTip = [NSString stringWithFormat:@"Lossless.dll: %@", path];
    }
}

- (NSWindow *)presentWindowWithDelegate:(id<NSWindowDelegate>)delegate
                                 onPlay:(void (^)(FNVLaunchSettings settings))onPlay {
    self.onPlay = onPlay;
    OblivionOptions opts = loadOblivionOptions();

    NSRect rect = NSMakeRect(0, 0, 480, 700);
    self.optionsWindow = [[NSWindow alloc] initWithContentRect:rect
                                                     styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];
    self.optionsWindow.title = [NSString stringWithFormat:@"%@ — Options", GAME_TITLE];
    self.optionsWindow.delegate = delegate;
    self.optionsWindow.releasedWhenClosed = NO;
    NSView *cv = self.optionsWindow.contentView;

    NSTextField *title = [NSTextField labelWithString:@"Graphics & Input Options"];
    title.font = [NSFont boldSystemFontOfSize:15];
    title.frame = NSMakeRect(24, 658, 432, 22);
    [cv addSubview:title];

    NSString *dispStr = (self.backingW != self.nativeW || self.backingH != self.nativeH)
        ? [NSString stringWithFormat:@"Display: %ux%u panel (desktop %ux%u) @ %d Hz",
           self.nativeW, self.nativeH, self.backingW, self.backingH, self.refreshHz]
        : [NSString stringWithFormat:@"Display: %ux%u @ %d Hz",
           self.nativeW, self.nativeH, self.refreshHz];
    NSTextField *sub = [NSTextField labelWithString:dispStr];
    sub.font = [NSFont systemFontOfSize:12];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.frame = NSMakeRect(24, 640, 432, 16);
    [cv addSubview:sub];

    NSBox *sep1 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 631, 432, 1)];
    sep1.boxType = NSBoxSeparator;
    [cv addSubview:sep1];

    NSTextField *(^mkLabel)(NSString *, CGFloat) = ^NSTextField *(NSString *txt, CGFloat y) {
        NSTextField *l = [NSTextField labelWithString:txt];
        l.alignment = NSTextAlignmentRight;
        l.frame = NSMakeRect(24, y, 160, 20);
        [cv addSubview:l];
        return l;
    };
    NSPopUpButton *(^mkPopup)(CGFloat) = ^NSPopUpButton *(CGFloat y) {
        NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(196, y, 260, 26) pullsDown:NO];
        [cv addSubview:p];
        return p;
    };

    mkLabel(@"Quality Preset:", 600);
    self.presetPopup = mkPopup(598);
    [self.presetPopup addItemWithTitle:@"Ultra (Recommended)"]; self.presetPopup.lastItem.tag = 4;
    [self.presetPopup addItemWithTitle:@"High"]; self.presetPopup.lastItem.tag = 3;
    [self.presetPopup addItemWithTitle:@"Medium"]; self.presetPopup.lastItem.tag = 2;
    [self.presetPopup addItemWithTitle:@"Low"]; self.presetPopup.lastItem.tag = 1;
    [self.presetPopup addItemWithTitle:@"Keep Oblivion.ini"]; self.presetPopup.lastItem.tag = 0;
    [self.presetPopup selectItemWithTag:opts.preset];
    self.presetPopup.target = self;
    self.presetPopup.action = @selector(presetChanged:);

    mkLabel(@"Render Scale:", 569);
    self.scalePopup = mkPopup(567);
    [self.scalePopup addItemWithTitle:@"100% (Native)"]; self.scalePopup.lastItem.tag = 100;
    [self.scalePopup addItemWithTitle:@"85% (Ultra Quality)"]; self.scalePopup.lastItem.tag = 85;
    [self.scalePopup addItemWithTitle:@"75% (Quality)"]; self.scalePopup.lastItem.tag = 75;
    [self.scalePopup addItemWithTitle:@"67% (Balanced)"]; self.scalePopup.lastItem.tag = 67;
    [self.scalePopup addItemWithTitle:@"50% (Performance)"]; self.scalePopup.lastItem.tag = 50;
    if (![self.scalePopup selectItemWithTag:(NSInteger)opts.renderScale]) [self.scalePopup selectItemWithTag:100];
    self.scalePopup.target = self;
    self.scalePopup.action = @selector(scaleChanged:);

    self.resPreviewLabel = [NSTextField labelWithString:@""];
    self.resPreviewLabel.font = [NSFont systemFontOfSize:11];
    self.resPreviewLabel.textColor = NSColor.secondaryLabelColor;
    self.resPreviewLabel.frame = NSMakeRect(198, 548, 258, 15);
    [cv addSubview:self.resPreviewLabel];

    mkLabel(@"Upscaler:", 520);
    self.upscalerPopup = mkPopup(518);
    [self.upscalerPopup addItemWithTitle:@"MetalFX Spatial"]; self.upscalerPopup.lastItem.tag = 1;
    [self.upscalerPopup addItemWithTitle:@"Bilinear"]; self.upscalerPopup.lastItem.tag = 0;
    [self.upscalerPopup selectItemWithTag:opts.upscaler];
    self.upscalerPopup.target = self;
    self.upscalerPopup.action = @selector(upscalerChanged:);

    mkLabel(@"Anti-Aliasing:", 489);
    self.aaPopup = mkPopup(487);
    [self.aaPopup addItemWithTitle:@"Off"]; self.aaPopup.lastItem.tag = 0;
    [self.aaPopup addItemWithTitle:@"SMAA 1x (Post-Process)"]; self.aaPopup.lastItem.tag = 1;
    [self.aaPopup addItemWithTitle:@"FXAA (Post-Process)"]; self.aaPopup.lastItem.tag = 2;
    [self.aaPopup selectItemWithTag:opts.antiAliasing];

    mkLabel(@"Texture Size:", 458);
    self.texturePopup = mkPopup(456);
    [self.texturePopup addItemWithTitle:@"Large (High)"]; self.texturePopup.lastItem.tag = 0;
    [self.texturePopup addItemWithTitle:@"Medium"]; self.texturePopup.lastItem.tag = 1;
    [self.texturePopup addItemWithTitle:@"Small (Low)"]; self.texturePopup.lastItem.tag = 2;
    [self.texturePopup selectItemWithTag:opts.textureSize];

    mkLabel(@"Shadow Quality:", 427);
    self.shadowPopup = mkPopup(425);
    [self.shadowPopup addItemWithTitle:@"Ultra (1024)"]; self.shadowPopup.lastItem.tag = 3;
    [self.shadowPopup addItemWithTitle:@"High (512)"]; self.shadowPopup.lastItem.tag = 2;
    [self.shadowPopup addItemWithTitle:@"Medium (256)"]; self.shadowPopup.lastItem.tag = 1;
    [self.shadowPopup addItemWithTitle:@"Off"]; self.shadowPopup.lastItem.tag = 0;
    [self.shadowPopup selectItemWithTag:opts.shadowQuality];

    mkLabel(@"Water Detail:", 396);
    self.waterPopup = mkPopup(394);
    [self.waterPopup addItemWithTitle:@"Ultra (1024 Reflections)"]; self.waterPopup.lastItem.tag = 3;
    [self.waterPopup addItemWithTitle:@"High (512 Reflections)"]; self.waterPopup.lastItem.tag = 2;
    [self.waterPopup addItemWithTitle:@"Medium (512 Reflections)"]; self.waterPopup.lastItem.tag = 1;
    [self.waterPopup addItemWithTitle:@"Low (Off)"]; self.waterPopup.lastItem.tag = 0;
    [self.waterPopup selectItemWithTag:opts.waterQuality];

    mkLabel(@"Screen Effects:", 365);
    self.effectsPopup = mkPopup(363);
    [self.effectsPopup addItemWithTitle:@"HDR + Bloom"]; self.effectsPopup.lastItem.tag = 3;
    [self.effectsPopup addItemWithTitle:@"HDR Only"]; self.effectsPopup.lastItem.tag = 2;
    [self.effectsPopup addItemWithTitle:@"Bloom"]; self.effectsPopup.lastItem.tag = 1;
    [self.effectsPopup addItemWithTitle:@"Off"]; self.effectsPopup.lastItem.tag = 0;
    [self.effectsPopup selectItemWithTag:opts.screenEffects];

    mkLabel(@"Display Mode:", 334);
    self.displayPopup = mkPopup(332);
    [self.displayPopup addItemWithTitle:@"Fullscreen"]; self.displayPopup.lastItem.tag = FNVDisplayModeFullscreen;
    [self.displayPopup addItemWithTitle:(self.fullPanelH > self.nativeH) ? @"Borderless Fullscreen (Full Panel)" : @"Borderless Fullscreen"];
    self.displayPopup.lastItem.tag = FNVDisplayModeBorderlessFullscreen;
    [self.displayPopup addItemWithTitle:@"Windowed"]; self.displayPopup.lastItem.tag = FNVDisplayModeWindowed;
    if (![self.displayPopup selectItemWithTag:opts.displayMode]) {
        [self.displayPopup selectItemWithTag:FNVDisplayModeFullscreen];
    }
    self.displayPopup.target = self;
    self.displayPopup.action = @selector(displayModeChanged:);
    self.displayPopup.toolTip = @"Fullscreen uses a native macOS Space and triggers Game Mode. Borderless Fullscreen covers the full panel including beside the camera notch, but macOS Game Mode and Spaces will not engage.";

    mkLabel(@"Frame Rate Limit:", 303);
    self.fpsPopup = mkPopup(301);
    [self.fpsPopup addItemWithTitle:@"60 FPS (Default)"]; self.fpsPopup.lastItem.tag = 60;
    [self.fpsPopup addItemWithTitle:@"90 FPS"]; self.fpsPopup.lastItem.tag = 90;
    [self.fpsPopup addItemWithTitle:@"120 FPS"]; self.fpsPopup.lastItem.tag = 120;
    [self.fpsPopup addItemWithTitle:@"Unlocked"]; self.fpsPopup.lastItem.tag = 0;
    if (![self.fpsPopup selectItemWithTag:opts.maxFps]) [self.fpsPopup selectItemWithTag:60];
    self.fpsPopup.toolTip = @"Oblivion's Havok physics is tuned for 60 FPS. Higher values are allowed for testing and may cause physics speedup.";

    mkLabel(@"Frame Generation:", 272);
    self.lsfgPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(196, 270, 192, 26) pullsDown:NO];
    [cv addSubview:self.lsfgPopup];
    [self.lsfgPopup addItemWithTitle:@"Off"]; self.lsfgPopup.lastItem.tag = 0;
    [self.lsfgPopup addItemWithTitle:@"LSFG 3.1 2x (Perf)"]; self.lsfgPopup.lastItem.tag = 1;
    [self.lsfgPopup addItemWithTitle:@"LSFG 3.1 2x (Quality)"]; self.lsfgPopup.lastItem.tag = 2;
    [self.lsfgPopup addItemWithTitle:@"Apple Vision 2x (Free)"]; self.lsfgPopup.lastItem.tag = 3;
    if (![self.lsfgPopup selectItemWithTag:opts.lsfgMode]) [self.lsfgPopup selectItemWithTag:0];
    self.lsfgPopup.toolTip = @"Apple Vision 2x is built-in and free (macOS Vision optical flow). LSFG 3.1 requires libLSFGBridge.dylib (lsfg-metal) and your own Lossless.dll from Steam (Lossless Scaling).";

    self.lsfgDllBtn = [NSButton buttonWithTitle:@"DLL…" target:self action:@selector(chooseLSFGDll:)];
    self.lsfgDllBtn.frame = NSMakeRect(392, 269, 64, 28);
    const char *foundDll = fnv_lsfg_find_dll();
    self.lsfgDllBtn.toolTip = foundDll ? [NSString stringWithFormat:@"Lossless.dll: %s", foundDll] : @"Locate your Lossless.dll from Lossless Scaling";
    [cv addSubview:self.lsfgDllBtn];

    self.vsyncCheck = [NSButton checkboxWithTitle:@"Vertical Sync" target:nil action:nil];
    self.vsyncCheck.frame = NSMakeRect(196, 250, 160, 18);
    self.vsyncCheck.state = opts.vsync ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.vsyncCheck];

    mkLabel(@"FOV Preset:", 225);
    self.fovPresetPopup = mkPopup(223);
    [self.fovPresetPopup addItemWithTitle:@"Original (75°)"]; self.fovPresetPopup.lastItem.tag = 1;
    [self.fovPresetPopup addItemWithTitle:@"Expanded (90°)"]; self.fovPresetPopup.lastItem.tag = 2;
    [self.fovPresetPopup addItemWithTitle:@"Wide (100°)"]; self.fovPresetPopup.lastItem.tag = 3;
    [self.fovPresetPopup addItemWithTitle:@"Custom"]; self.fovPresetPopup.lastItem.tag = 4;
    [self.fovPresetPopup addItemWithTitle:@"Keep Oblivion.ini"]; self.fovPresetPopup.lastItem.tag = 0;
    [self.fovPresetPopup selectItemWithTag:opts.fovPreset];
    self.fovPresetPopup.target = self;
    self.fovPresetPopup.action = @selector(fovPresetChanged:);

    mkLabel(@"World FOV:", 196);
    self.worldFovSlider = [NSSlider sliderWithValue:opts.worldFov minValue:75 maxValue:105 target:self action:@selector(fovSliderChanged:)];
    self.worldFovSlider.frame = NSMakeRect(196, 193, 214, 24);
    self.worldFovSlider.numberOfTickMarks = 7;
    self.worldFovSlider.allowsTickMarkValuesOnly = NO;
    self.worldFovSlider.continuous = YES;
    [cv addSubview:self.worldFovSlider];

    self.worldFovValueLabel = [NSTextField labelWithString:@""];
    self.worldFovValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.worldFovValueLabel.alignment = NSTextAlignmentRight;
    self.worldFovValueLabel.frame = NSMakeRect(414, 196, 42, 20);
    [cv addSubview:self.worldFovValueLabel];

    self.fovTipLabel = [NSTextField labelWithString:@""];
    self.fovTipLabel.font = [NSFont systemFontOfSize:11];
    self.fovTipLabel.textColor = NSColor.secondaryLabelColor;
    self.fovTipLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.fovTipLabel.maximumNumberOfLines = 2;
    self.fovTipLabel.frame = NSMakeRect(198, 160, 258, 30);
    [cv addSubview:self.fovTipLabel];

    self.mouseAccelCheck = [NSButton checkboxWithTitle:@"Disable in-game mouse acceleration (menus & camera)"
                                                target:nil action:nil];
    self.mouseAccelCheck.frame = NSMakeRect(24, 132, 432, 18);
    self.mouseAccelCheck.state = opts.disableMouseAccel ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.mouseAccelCheck];

    NSTextField *mouseTip = [NSTextField wrappingLabelWithString:@"Tip: for external mice, also disable Pointer Acceleration in System Settings → Mouse."];
    mouseTip.font = [NSFont systemFontOfSize:11];
    mouseTip.textColor = NSColor.secondaryLabelColor;
    mouseTip.maximumNumberOfLines = 2;
    mouseTip.frame = NSMakeRect(42, 102, 414, 28);
    [cv addSubview:mouseTip];

    self.skipLauncherCheck = [NSButton checkboxWithTitle:@"Skip this window on next launch (hold Option ⌥ to reopen)"
                                                  target:nil action:nil];
    self.skipLauncherCheck.frame = NSMakeRect(24, 78, 432, 18);
    self.skipLauncherCheck.state = opts.skipLauncher ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.skipLauncherCheck];

    NSBox *sep2 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 66, 432, 1)];
    sep2.boxType = NSBoxSeparator;
    [cv addSubview:sep2];

    NSButton *quitBtn = [NSButton buttonWithTitle:@"Quit" target:self action:@selector(quitClicked:)];
    quitBtn.frame = NSMakeRect(276, 22, 88, 30);
    [cv addSubview:quitBtn];

    NSButton *playBtn = [NSButton buttonWithTitle:@"Play" target:self action:@selector(playClicked:)];
    playBtn.frame = NSMakeRect(372, 22, 84, 30);
    playBtn.keyEquivalent = @"\r";
    [cv addSubview:playBtn];

    [self updateResolutionPreview];
    [self updateDetailControlsEnabled];
    [self updateFovUI];
    [self.optionsWindow center];
    [self.optionsWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    return self.optionsWindow;
}

- (void)prepareGameFilesInRoot:(NSURL *)root
                       userDir:(NSURL *)userDir
                          outW:(unsigned)outW
                          outH:(unsigned)outH {
    OblivionOptions opts = self.hasSavedOpts ? self.savedOpts : loadOblivionOptions();
    NSFileManager *fm = NSFileManager.defaultManager;

    // Oblivion keeps its configuration and saves in Documents/My Games/Oblivion. FNV_USER_DIR is
    // Documents on this host, so create the same layout inside the app's Application Support dir.
    NSString *myGamesDir = [userDir.path stringByAppendingPathComponent:@"My Games/Oblivion"];
    [fm createDirectoryAtPath:myGamesDir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSString *mainIni = [myGamesDir stringByAppendingPathComponent:@"Oblivion.ini"];
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:myGamesDir error:NULL]) {
        if ([leaf caseInsensitiveCompare:@"Oblivion.ini"] == NSOrderedSame) {
            mainIni = [myGamesDir stringByAppendingPathComponent:leaf];
            break;
        }
    }
    if (![fm fileExistsAtPath:mainIni]) {
        NSString *defaultIni = [root URLByAppendingPathComponent:@"Oblivion_default.ini"].path;
        if ([fm fileExistsAtPath:defaultIni]) {
            [fm copyItemAtPath:defaultIni toPath:mainIni error:NULL];
        }
    }

    // Seed Plugins.txt with the base master and the DLC masters that actually shipped with this copy.
    NSMutableArray<NSString *> *plugins = [NSMutableArray arrayWithObject:@"Oblivion.esm"];
    NSString *dlcListPath = [root.path stringByAppendingPathComponent:@"Data/DLCList.txt"];
    NSString *dlcList = [NSString stringWithContentsOfFile:dlcListPath encoding:NSISOLatin1StringEncoding error:NULL];
    if (dlcList.length > 0) {
        for (NSString *raw in [dlcList componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *plugin = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (plugin.length == 0 || [plugin hasPrefix:@"#"]) continue;
            if ([plugins containsObject:plugin]) continue;
            NSString *dataPath = [root.path stringByAppendingPathComponent:[@"Data" stringByAppendingPathComponent:plugin]];
            if ([fm fileExistsAtPath:dataPath]) [plugins addObject:plugin];
        }
    }
    if (plugins.count == 1) {
        // No DLCList.txt: pick up any .esp files that are part of the installation.
        NSArray *dataFiles = [fm contentsOfDirectoryAtPath:[root.path stringByAppendingPathComponent:@"Data"] error:NULL];
        for (NSString *leaf in [dataFiles sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) {
            if ([[leaf pathExtension] caseInsensitiveCompare:@"esp"] == NSOrderedSame) {
                [plugins addObject:leaf];
            }
        }
    }
    NSData *pluginData = [[[plugins componentsJoinedByString:@"\r\n"] stringByAppendingString:@"\r\n"]
        dataUsingEncoding:NSISOLatin1StringEncoding];
    NSArray<NSString *> *pluginDirs = @[
        myGamesDir,
        [userDir.path stringByAppendingPathComponent:@"LocalAppData/Oblivion"],
        [userDir.path stringByAppendingPathComponent:@"Oblivion"],
    ];
    for (NSString *dir in pluginDirs) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        [pluginData writeToFile:[dir stringByAppendingPathComponent:@"Plugins.txt"] atomically:YES];
    }

    if ([fm fileExistsAtPath:mainIni]) {
        NSString *iniText = [NSString stringWithContentsOfFile:mainIni encoding:NSISOLatin1StringEncoding error:NULL] ?: @"";
        NSMutableArray<NSString *> *lines = [[iniText componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] mutableCopy];
        if (![fm fileExistsAtPath:[mainIni stringByAppendingString:@".before-native-display"]]) {
            [fm copyItemAtPath:mainIni toPath:[mainIni stringByAppendingString:@".before-native-display"] error:NULL];
        }

        NSMutableDictionary *display = [@{
            @"isize w": @[@"iSize W", @(fnv_display_width())],
            @"isize h": @[@"iSize H", @(fnv_display_height())],
            @"bfull screen": @[@"bFull Screen", (opts.displayMode == FNVDisplayModeWindowed) ? @0 : @1],
            @"ipresentinterval": @[@"iPresentInterval", opts.vsync ? @1 : @0],
            @"imultisample": @[@"iMultiSample", @0],
            @"iadapter": @[@"iAdapter", @0],
        } mutableCopy];
        if (opts.fovPreset != 0) {
            display[@"fdefaultfov"] = @[@"fDefaultFOV", [NSString stringWithFormat:@"%.4f", (double)opts.worldFov]];
        }
        NSMutableDictionary *settings = [@{@"display": display} mutableCopy];

        if (opts.preset > 0) {
            // Texture detail and decal budget.
            display[@"itexmipmapskip"] = @[@"iTexMipMapSkip", @(opts.textureSize)];
            display[@"imaxdecalsperframe"] = @[@"iMaxDecalsPerFrame", @(opts.preset == 1 ? 2 : opts.preset == 2 ? 5 : 10)];

            // Shadow map, filtering and actor counts.
            if (opts.shadowQuality == 0) {
                display[@"bdrawshadows"] = @[@"bDrawShadows", @0];
                display[@"ishadowfilter"] = @[@"iShadowFilter", @0];
                display[@"ishadowmapresolution"] = @[@"iShadowMapResolution", @256];
                display[@"iactorshadowcountint"] = @[@"iActorShadowCountInt", @0];
                display[@"iactorshadowcountext"] = @[@"iActorShadowCountExt", @0];
            } else if (opts.shadowQuality == 1) {
                display[@"bdrawshadows"] = @[@"bDrawShadows", @1];
                display[@"ishadowfilter"] = @[@"iShadowFilter", @1];
                display[@"ishadowmapresolution"] = @[@"iShadowMapResolution", @256];
                display[@"iactorshadowcountint"] = @[@"iActorShadowCountInt", @4];
                display[@"iactorshadowcountext"] = @[@"iActorShadowCountExt", @2];
            } else if (opts.shadowQuality == 2) {
                display[@"bdrawshadows"] = @[@"bDrawShadows", @1];
                display[@"ishadowfilter"] = @[@"iShadowFilter", @2];
                display[@"ishadowmapresolution"] = @[@"iShadowMapResolution", @512];
                display[@"iactorshadowcountint"] = @[@"iActorShadowCountInt", @4];
                display[@"iactorshadowcountext"] = @[@"iActorShadowCountExt", @2];
            } else {
                display[@"bdrawshadows"] = @[@"bDrawShadows", @1];
                display[@"ishadowfilter"] = @[@"iShadowFilter", @2];
                display[@"ishadowmapresolution"] = @[@"iShadowMapResolution", @1024];
                display[@"iactorshadowcountint"] = @[@"iActorShadowCountInt", @6];
                display[@"iactorshadowcountext"] = @[@"iActorShadowCountExt", @6];
            }

            static const int specularFade[5] = {0, 200, 500, 1000, 2000};
            static const int lightFade[5]    = {0, 200, 1000, 2500, 3500};
            static const int shadowFade[5]   = {0, 100, 200, 460, 1000};
            int p = clampInt(opts.preset, 1, 4);
            display[@"fspecularlod1"] = @[@"fSpecularLOD1", [NSString stringWithFormat:@"%.4f", (double)specularFade[p]]];
            display[@"fspecularlod2"] = @[@"fSpecularLOD2", [NSString stringWithFormat:@"%.4f", (double)specularFade[p] * 1.5]];
            display[@"flightlod1"] = @[@"fLightLOD1", [NSString stringWithFormat:@"%.4f", (double)lightFade[p]]];
            display[@"flightlod2"] = @[@"fLightLOD2", [NSString stringWithFormat:@"%.4f", (double)lightFade[p] * 1.5]];
            display[@"fshadowlod1"] = @[@"fShadowLOD1", [NSString stringWithFormat:@"%.4f", (double)shadowFade[p]]];
            display[@"fshadowlod2"] = @[@"fShadowLOD2", [NSString stringWithFormat:@"%.4f", (double)shadowFade[p] * 2.0]];

            // Water: reflections, high-res surface and displacement.
            BOOL wRefl = (opts.waterQuality >= 1);
            BOOL wHiRes = (opts.waterQuality >= 2);
            BOOL wFull = (opts.waterQuality >= 3);
            settings[@"water"] = @{
                @"busewaterreflections":        @[@"bUseWaterReflections", wRefl ? @1 : @0],
                @"busewaterhires":              @[@"bUseWaterHiRes", wHiRes ? @1 : @0],
                @"busewaterdisplacements":      @[@"bUseWaterDisplacements", wRefl ? @1 : @0],
                @"busewaterdepth":              @[@"bUseWaterDepth", wRefl ? @1 : @0],
                @"busewaterreflectionsmisc":    @[@"bUseWaterReflectionsMisc", wFull ? @1 : @0],
                @"busewaterreflectionsstatics": @[@"bUseWaterReflectionsStatics", wFull ? @1 : @0],
                @"busewaterreflectionstrees":   @[@"bUseWaterReflectionsTrees", wFull ? @1 : @0],
                @"busewaterreflectionsactors":  @[@"bUseWaterReflectionsActors", wFull ? @1 : @0],
            };

            // Screen effects: Oblivion has HDR and bloom post-process toggles.
            settings[@"blurshaderhdr"] = @{@"bdohighdynamicrange": @[@"bDoHighDynamicRange", (opts.screenEffects >= 2) ? @1 : @0]};
            settings[@"blurshader"] = @{@"buseblurshader": @[@"bUseBlurShader", (opts.screenEffects == 1 || opts.screenEffects == 3) ? @1 : @0]};
            display[@"bdoimagespaceeffects"] = @[@"bDoImageSpaceEffects", (opts.screenEffects > 0) ? @1 : @0];

            // View distance / LOD.
            static const double actorFade[5]  = {0, 2.0, 2.5, 6.0, 15.0};
            static const double itemFade[5]   = {0, 1.0, 3.5, 4.5, 15.0};
            static const double objectFade[5] = {0, 2.0, 2.5, 7.5, 15.0};
            static const double grassFade[5]  = {0, 0.0, 3000.0, 5000.0, 7000.0};
            settings[@"lod"] = @{
                @"flodfadeoutmultactors":  @[@"fLODFadeOutMultActors", [NSString stringWithFormat:@"%.4f", actorFade[p]]],
                @"flodfadeoutmultitems":   @[@"fLODFadeOutMultItems", [NSString stringWithFormat:@"%.4f", itemFade[p]]],
                @"flodfadeoutmultobjects": @[@"fLODFadeOutMultObjects", [NSString stringWithFormat:@"%.4f", objectFade[p]]],
            };
            settings[@"grass"] = @{
                @"fgrassstartfadedistance": @[@"fGrassStartFadeDistance", [NSString stringWithFormat:@"%.4f", grassFade[p]]],
                @"fgrassenddistance":       @[@"fGrassEndDistance", [NSString stringWithFormat:@"%.4f", grassFade[p] + 2000.0]],
                @"bdrawshadergrass":        @[@"bDrawShaderGrass", (opts.preset >= 3) ? @1 : @0],
            };
        }

        FNVApplyIniSettings(lines, settings);
        NSError *iniError = nil;
        [[lines componentsJoinedByString:@"\n"] writeToFile:mainIni atomically:YES encoding:NSISOLatin1StringEncoding error:&iniError];
        NSString *fovLog = (opts.fovPreset == 0) ? @"keep" : [NSString stringWithFormat:@"%d", opts.worldFov];
        fprintf(stderr, "[display] render %ux%u -> output %ux%u (scale=%u%% upscaler=%s aa=%s); preset=%d tex=%d shadow=%d water=%d fx=%d fov=%s vsync=%d fps=%d lsfg=%d; user=%s; ini=%s\n",
                fnv_display_width(), fnv_display_height(), outW, outH,
                opts.renderScale, opts.upscaler == 1 ? "metalfx" : "bilinear",
                opts.antiAliasing == 1 ? "smaa" : (opts.antiAliasing == 2 ? "fxaa" : "off"),
                opts.preset, opts.textureSize, opts.shadowQuality, opts.waterQuality, opts.screenEffects,
                fovLog.UTF8String, opts.vsync ? 1 : 0, opts.maxFps, opts.lsfgMode,
                userDir.fileSystemRepresentation,
                iniError ? iniError.localizedDescription.UTF8String : "written");
        fprintf(stderr, "[plugins] %s (%lu plugin%s)\n", plugins.count ? [[plugins componentsJoinedByString:@", "] UTF8String] : "",
                (unsigned long)plugins.count, plugins.count == 1 ? "" : "s");
    }
}

@end

#endif
