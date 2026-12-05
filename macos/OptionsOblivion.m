#import "FNVOptions.h"
#import "FNVLSFG.h"
#import "FNVModManager.h"
#import "FNVReShade.h"

#ifndef FNV_PROBE

#include "FNVDisplay.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static BOOL isMtld3dBackend(void) {
    const char *r = getenv("FNV_RENDERER");
    if (r && strcasecmp(r, "legacy") == 0) return NO;
    const char *envDylib = getenv("FNV_MTLD3D_DYLIB");
    if (envDylib && envDylib[0] && [NSFileManager.defaultManager fileExistsAtPath:@(envDylib)]) return YES;
    NSString *fwPath = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"libmtld3d.dylib"];
    return (fwPath && [NSFileManager.defaultManager fileExistsAtPath:fwPath]);
}

static NSString *prefKey(NSString *suffix) {
    return [GAME_PREF_PREFIX stringByAppendingString:suffix];
}

typedef struct {
    int preset;             // 0=Keep Oblivion.ini, 1=Very Low, 2=Low, 3=Medium, 4=High, 5=Ultra High
    unsigned renderScale;   // 50..100 (default 100 = Native)
    int upscaler;           // 0=Bilinear, 1=MetalFX Spatial
    int sharpness;          // 0=Off, 1=Light, 2=Balanced, 3=Strong (CAS)
    int antiAliasing;       // 0=Off, 1=SMAA, 2=FXAA, 3=MSAA 2x, 4=MSAA 4x, 5=MSAA 8x (mtld3d, non-HDR)
    int screenEffects;      // 0=None, 1=Bloom, 2=HDR
    BOOL distantLandscape;  // [LOD] bDisplayLODLand
    BOOL distantBuildings;  // [LOD] bDisplayLODBuildings (requires distantLandscape)
    BOOL distantTrees;      // [LOD] bDisplayLODTrees (requires distantLandscape)
    int fovPreset;          // 0=Keep Oblivion.ini, 1=Original (75), 2=Expanded (85), 3=Wide (90), 4=Custom
    int worldFov;           // 75..105 (fDefaultFOV)
    FNVDisplayMode displayMode;
    int maxFps;             // 0 = Unlocked, 60 / 80 / 90 / 120
    BOOL vsync;             // iPresentInterval (0/1)
    int lsfgMode;           // 0 = Off, 1 = LSFG 3.1 2x Perf, 2 = LSFG 3.1 2x Quality, 3 = Apple Frame Gen 2x (Vision below macOS 26)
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
    case 2: opts->worldFov = 85; break;  // Expanded (16:10 sweet spot)
    case 3: opts->worldFov = 90; break;  // Wide (safe 16:9 max)
    case 1: default: opts->worldFov = 75; break; // Original
    }
}

static int matchingFovPreset(int worldFov) {
    if (worldFov == 75) return 1;
    if (worldFov == 85) return 2;
    if (worldFov == 90) return 3;
    return 4;
}

// Matches OblivionLauncher.exe visible preset controls (Very Low / Low / Medium / High / Ultra High).
static void applyPresetDefaults(OblivionOptions *opts, int preset) {
    switch (preset) {
    case 1: // Very Low
    case 2: // Low
        opts->screenEffects = 0; // None
        opts->distantLandscape = NO;
        opts->distantBuildings = NO;
        opts->distantTrees = NO;
        break;
    case 3: // Medium
        opts->screenEffects = 1; // Bloom
        opts->distantLandscape = YES;
        opts->distantBuildings = YES;
        opts->distantTrees = NO;
        break;
    case 4: // High
    case 5: // Ultra High
    default:
        opts->screenEffects = 2; // HDR
        opts->distantLandscape = YES;
        opts->distantBuildings = YES;
        opts->distantTrees = YES;
        break;
    }
}

// Main display width in pixels, for first-run defaults (the launcher reads options before it has a window).
static unsigned mainScreenPixelWidth(void) {
    NSScreen *scr = NSScreen.mainScreen;
    if (!scr) return 0;
    return (unsigned)(scr.frame.size.width * scr.backingScaleFactor);
}

static OblivionOptions loadOblivionOptions(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    OblivionOptions opts = {0};
    id pObj = [ud objectForKey:prefKey(@"QualityPresetV2")];
    opts.preset = pObj ? (int)[pObj integerValue] : 5; // Ultra High default
    if (opts.preset < 0 || opts.preset > 5) opts.preset = 5;
    applyPresetDefaults(&opts, opts.preset > 0 ? opts.preset : 5);

    id rsObj = [ud objectForKey:prefKey(@"RenderScale")];
    // First run on a high-resolution panel: 75% render scale with MetalFX Temporal (mtld3d), which
    // Apple Frame Gen couples to. See loadFalloutOptions for the measurements.
    BOOL hiRes = mainScreenPixelWidth() >= 2560u;
    opts.renderScale = rsObj ? (unsigned)[rsObj integerValue] : (hiRes ? 75u : 100u);
    if (opts.renderScale < 50u || opts.renderScale > 100u) opts.renderScale = 100u;
    id upObj = [ud objectForKey:prefKey(@"Upscaler")];
    opts.upscaler = upObj ? (int)[upObj integerValue] : ((hiRes && isMtld3dBackend()) ? 2 : 1);
    int maxUpscaler = isMtld3dBackend() ? 2 : 1;
    if (opts.upscaler < 0 || opts.upscaler > maxUpscaler) opts.upscaler = 1;
    id shObj = [ud objectForKey:prefKey(@"Sharpness")];
    opts.sharpness = shObj ? clampInt((int)[shObj integerValue], 0, 3) : 0;
    id aaObj = [ud objectForKey:prefKey(@"AntiAliasing")];
    opts.antiAliasing = aaObj ? (int)[aaObj integerValue] : 0;
    int maxAA = isMtld3dBackend() ? 5 : 2;
    if (opts.antiAliasing < 0 || opts.antiAliasing > maxAA) opts.antiAliasing = 0;

    id eObj = [ud objectForKey:prefKey(@"ScreenEffectsV2")];
    if (eObj) opts.screenEffects = clampInt((int)[eObj integerValue], 0, 2);
    id dlObj = [ud objectForKey:prefKey(@"DistantLandscape")];
    if (dlObj) opts.distantLandscape = [dlObj boolValue];
    id dbObj = [ud objectForKey:prefKey(@"DistantBuildings")];
    if (dbObj) opts.distantBuildings = [dbObj boolValue];
    id dtObj = [ud objectForKey:prefKey(@"DistantTrees")];
    if (dtObj) opts.distantTrees = [dtObj boolValue];

    id vsObj = [ud objectForKey:prefKey(@"VSync")];
    opts.vsync = vsObj ? [vsObj boolValue] : YES;
    id fpsObj = [ud objectForKey:prefKey(@"MaxFPS")];
    opts.maxFps = fpsObj ? (int)[fpsObj integerValue] : 60;
    if (opts.maxFps != 0 && opts.maxFps != 60 && opts.maxFps != 80 && opts.maxFps != 90 && opts.maxFps != 120) opts.maxFps = 60;
    id lsfgObj = [ud objectForKey:prefKey(@"LSFGMode")];
    opts.lsfgMode = lsfgObj ? clampInt((int)[lsfgObj integerValue], 0, 5) : 0;
    NSString *savedDll = [ud stringForKey:@"FNVLSFGDllPath"];
    if (savedDll.length > 0) fnv_lsfg_set_dll_path(savedDll.fileSystemRepresentation);

    id fpObj = [ud objectForKey:prefKey(@"FovPreset")];
    opts.fovPreset = fpObj ? (int)[fpObj integerValue] : 1; // Original default
    if (opts.fovPreset < 0 || opts.fovPreset > 4) opts.fovPreset = 1;
    applyFovPresetDefaults(&opts, (opts.fovPreset >= 1 && opts.fovPreset <= 3) ? opts.fovPreset : 1);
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
        else if (!strcasecmp(envPreset, "verylow") || !strcasecmp(envPreset, "very-low") || !strcasecmp(envPreset, "very low") || !strcmp(envPreset, "1")) { opts.preset = 1; applyPresetDefaults(&opts, 1); }
        else if (!strcasecmp(envPreset, "low") || !strcmp(envPreset, "2")) { opts.preset = 2; applyPresetDefaults(&opts, 2); }
        else if (!strcasecmp(envPreset, "medium") || !strcmp(envPreset, "3")) { opts.preset = 3; applyPresetDefaults(&opts, 3); }
        else if (!strcasecmp(envPreset, "high") || !strcmp(envPreset, "4")) { opts.preset = 4; applyPresetDefaults(&opts, 4); }
        else if (!strcasecmp(envPreset, "ultra") || !strcasecmp(envPreset, "ultrahigh") || !strcasecmp(envPreset, "ultra-high") || !strcasecmp(envPreset, "ultra high") || !strcmp(envPreset, "5")) { opts.preset = 5; applyPresetDefaults(&opts, 5); }
    }
    const char *envScale = getenv("FNV_RENDER_SCALE");
    if (envScale && envScale[0]) {
        unsigned v = (unsigned)strtoul(envScale, NULL, 10);
        if (v >= 50u && v <= 100u) opts.renderScale = v;
    }
    const char *envUp = getenv("FNV_UPSCALER");
    if (envUp && envUp[0]) {
        if (!strcasecmp(envUp, "bilinear") || !strcmp(envUp, "0")) opts.upscaler = 0;
        else if (!strcasecmp(envUp, "metalfx") || !strcasecmp(envUp, "metalfx-spatial") || !strcmp(envUp, "1")) opts.upscaler = 1;
        else if ((!strcasecmp(envUp, "temporal") || !strcasecmp(envUp, "metalfx-temporal") || !strcmp(envUp, "2")) && isMtld3dBackend()) opts.upscaler = 2;
    }
    const char *envSharp = getenv("FNV_SHARPNESS");
    if (envSharp && envSharp[0]) {
        if (!strcasecmp(envSharp, "off") || !strcasecmp(envSharp, "none") || !strcmp(envSharp, "0")) opts.sharpness = 0;
        else if (!strcasecmp(envSharp, "light") || !strcmp(envSharp, "1")) opts.sharpness = 1;
        else if (!strcasecmp(envSharp, "balanced") || !strcmp(envSharp, "2")) opts.sharpness = 2;
        else if (!strcasecmp(envSharp, "strong") || !strcmp(envSharp, "3")) opts.sharpness = 3;
    }
    const char *envAA = getenv("FNV_AA");
    if (envAA && envAA[0]) {
        if (!strcasecmp(envAA, "off") || !strcasecmp(envAA, "none") || !strcmp(envAA, "0")) opts.antiAliasing = 0;
        else if (!strcasecmp(envAA, "smaa") || !strcmp(envAA, "1")) opts.antiAliasing = 1;
        else if (!strcasecmp(envAA, "fxaa") || !strcmp(envAA, "2")) opts.antiAliasing = 2;
        else if ((!strcasecmp(envAA, "msaa2x") || !strcasecmp(envAA, "msaa2") || !strcmp(envAA, "3")) && isMtld3dBackend()) opts.antiAliasing = 3;
        else if ((!strcasecmp(envAA, "msaa4x") || !strcasecmp(envAA, "msaa4") || !strcmp(envAA, "4")) && isMtld3dBackend()) opts.antiAliasing = 4;
        else if ((!strcasecmp(envAA, "msaa8x") || !strcasecmp(envAA, "msaa8") || !strcmp(envAA, "5")) && isMtld3dBackend()) opts.antiAliasing = 5;
    }
    const char *envFov = getenv("FNV_FOV");
    if (envFov && envFov[0]) {
        opts.worldFov = clampInt((int)strtol(envFov, NULL, 10), 75, 105);
        opts.fovPreset = matchingFovPreset(opts.worldFov);
    }
    const char *envFps = getenv("FNV_MAX_FPS");
    if (envFps && envFps[0]) {
        int v = atoi(envFps);
        opts.maxFps = (v == 0 || v == 60 || v == 80 || v == 90 || v == 120) ? v : 60;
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
    [ud setInteger:opts.preset forKey:prefKey(@"QualityPresetV2")];
    [ud setInteger:(NSInteger)opts.renderScale forKey:prefKey(@"RenderScale")];
    [ud setInteger:opts.upscaler forKey:prefKey(@"Upscaler")];
    [ud setInteger:opts.sharpness forKey:prefKey(@"Sharpness")];
    [ud setInteger:opts.antiAliasing forKey:prefKey(@"AntiAliasing")];
    [ud setInteger:opts.screenEffects forKey:prefKey(@"ScreenEffectsV2")];
    [ud setBool:opts.distantLandscape forKey:prefKey(@"DistantLandscape")];
    [ud setBool:opts.distantBuildings forKey:prefKey(@"DistantBuildings")];
    [ud setBool:opts.distantTrees forKey:prefKey(@"DistantTrees")];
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
@property (nonatomic, strong) NSPopUpButton *sharpnessPopup;
@property (nonatomic, strong) NSPopUpButton *reshadePopup;
@property (nonatomic, strong) NSPopUpButton *aaPopup;
@property (nonatomic, strong) NSTextField *resPreviewLabel;
@property (nonatomic, strong) NSPopUpButton *effectsPopup;
@property (nonatomic, strong) NSButton *distantLandCheck;
@property (nonatomic, strong) NSButton *distantBuildingsCheck;
@property (nonatomic, strong) NSButton *distantTreesCheck;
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
                               opts.maxFps, opts.vsync, opts.lsfgMode, opts.sharpness};
}

- (void)updateAntiAliasingForEffects {
    if (!self.aaPopup) return;
    BOOL hdrActive = (self.presetPopup.selectedItem.tag != 0 && self.effectsPopup.selectedItem.tag == 2);
    self.aaPopup.autoenablesItems = NO;
    for (NSMenuItem *item in self.aaPopup.itemArray) {
        if (item.tag >= 3) {
            item.enabled = !hdrActive;
            item.toolTip = hdrActive
                ? @"Hardware MSAA is incompatible with Oblivion's HDR mode. Switch Screen Effects to Bloom or None to enable MSAA."
                : nil;
        }
    }
    if (hdrActive && self.aaPopup.selectedItem.tag >= 3) {
        [self.aaPopup selectItemWithTag:0];
    }
}

- (void)effectsChanged:(id)sender {
    (void)sender;
    [self updateAntiAliasingForEffects];
}

- (void)updateDetailControlsEnabled {
    BOOL enable = (self.presetPopup.selectedItem.tag != 0);
    self.effectsPopup.enabled = enable;
    self.distantLandCheck.enabled = enable;
    BOOL distSub = enable && (self.distantLandCheck.state == NSControlStateValueOn);
    self.distantBuildingsCheck.enabled = distSub;
    self.distantTreesCheck.enabled = distSub;
    [self updateAntiAliasingForEffects];
}

- (void)distantLandChanged:(id)sender {
    (void)sender;
    [self updateDetailControlsEnabled];
}

- (void)presetChanged:(id)sender {
    (void)sender;
    int p = (int)self.presetPopup.selectedItem.tag;
    if (p > 0) {
        OblivionOptions tmp = {0};
        applyPresetDefaults(&tmp, p);
        [self.effectsPopup selectItemWithTag:tmp.screenEffects];
        self.distantLandCheck.state = tmp.distantLandscape ? NSControlStateValueOn : NSControlStateValueOff;
        self.distantBuildingsCheck.state = tmp.distantBuildings ? NSControlStateValueOn : NSControlStateValueOff;
        self.distantTreesCheck.state = tmp.distantTrees ? NSControlStateValueOn : NSControlStateValueOff;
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
    BOOL temporal = scaled && (self.upscalerPopup.selectedItem.tag == 2);
    self.upscalerPopup.enabled = scaled;
    if (self.aaPopup) {
        self.aaPopup.enabled = !temporal;
    }
    if (temporal) {
        self.resPreviewLabel.stringValue = [NSString stringWithFormat:@"Scene: %ux%u → %ux%u (MetalFX Temporal · Native HUD)",
                                            rw, rh, self.nativeW, outH];
    } else if (scaled) {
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
// Apple Frame Gen (Quality · GPU) interpolates full-size frames unless paired with MetalFX Temporal.
// On a high-resolution panel, choosing it moves to Temporal and from native to 75%; both stay editable.
- (void)lsfgChanged:(id)sender {
    (void)sender;
    if (self.lsfgPopup.selectedItem.tag != 5 || self.nativeW < 2560u || !isMtld3dBackend()) return;
    if (self.scalePopup.selectedItem.tag >= 100) [self.scalePopup selectItemWithTag:75];
    [self.upscalerPopup selectItemWithTag:2];
    [self updateResolutionPreview];
}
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
    } else if (wf > 90) {
        self.fovTipLabel.stringValue = @">90° may clip 1st-person arms/shoulders and exaggerate bow/dialogue zoom.";
    } else {
        self.fovTipLabel.stringValue = @"Applies to world & 1st-person (85° = 16:10, 90° = 16:9).";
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

- (void)modsClicked:(id)sender {
    (void)sender;
    [FNVModManager presentFromWindow:self.optionsWindow
                             gameDir:GAME_DIR
                            gameRoot:[FNVModManager defaultGameRootForGameDir:GAME_DIR]
                             userDir:[FNVModManager defaultUserDirForGameDir:GAME_DIR]];
    [self populateReShadePresets];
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
    opts.sharpness = (int)self.sharpnessPopup.selectedItem.tag;
    opts.antiAliasing = (int)self.aaPopup.selectedItem.tag;
    opts.screenEffects = (int)self.effectsPopup.selectedItem.tag;
    opts.distantLandscape = (self.distantLandCheck.state == NSControlStateValueOn);
    opts.distantBuildings = (self.distantBuildingsCheck.state == NSControlStateValueOn);
    opts.distantTrees = (self.distantTreesCheck.state == NSControlStateValueOn);
    opts.maxFps = (int)self.fpsPopup.selectedItem.tag;
    opts.lsfgMode = (int)self.lsfgPopup.selectedItem.tag;
    opts.vsync = (self.vsyncCheck.state == NSControlStateValueOn);
    opts.fovPreset = (int)self.fovPresetPopup.selectedItem.tag;
    opts.worldFov = clampInt((int)llround(self.worldFovSlider.doubleValue), 75, 105);
    opts.displayMode = (FNVDisplayMode)self.displayPopup.selectedItem.tag;
    opts.disableMouseAccel = (self.mouseAccelCheck.state == NSControlStateValueOn);
    opts.skipLauncher = (self.skipLauncherCheck.state == NSControlStateValueOn);
    saveOblivionOptions(opts);

    // Native ReShade preset selection (empty string == Off).
    id reshadePick = self.reshadePopup.selectedItem.representedObject;
    NSString *reshadePreset = [reshadePick isKindOfClass:[NSString class]] ? reshadePick : @"";
    [FNVModManager setActiveReShadePreset:reshadePreset forGameDir:GAME_DIR];

    const char *envScale = getenv("FNV_RENDER_SCALE");
    if (envScale && envScale[0]) {
        unsigned v = (unsigned)strtoul(envScale, NULL, 10);
        if (v >= 50u && v <= 100u) opts.renderScale = v;
    }
    const char *envUp = getenv("FNV_UPSCALER");
    if (envUp && envUp[0]) {
        if (!strcasecmp(envUp, "bilinear") || !strcmp(envUp, "0")) opts.upscaler = 0;
        else if (!strcasecmp(envUp, "metalfx") || !strcasecmp(envUp, "metalfx-spatial") || !strcmp(envUp, "1")) opts.upscaler = 1;
        else if ((!strcasecmp(envUp, "temporal") || !strcasecmp(envUp, "metalfx-temporal") || !strcmp(envUp, "2")) && isMtld3dBackend()) opts.upscaler = 2;
    }
    const char *envSharp = getenv("FNV_SHARPNESS");
    if (envSharp && envSharp[0]) {
        if (!strcasecmp(envSharp, "off") || !strcasecmp(envSharp, "none") || !strcmp(envSharp, "0")) opts.sharpness = 0;
        else if (!strcasecmp(envSharp, "light") || !strcmp(envSharp, "1")) opts.sharpness = 1;
        else if (!strcasecmp(envSharp, "balanced") || !strcmp(envSharp, "2")) opts.sharpness = 2;
        else if (!strcasecmp(envSharp, "strong") || !strcmp(envSharp, "3")) opts.sharpness = 3;
    }
    const char *envAA = getenv("FNV_AA");
    if (envAA && envAA[0]) {
        if (!strcasecmp(envAA, "off") || !strcasecmp(envAA, "none") || !strcmp(envAA, "0")) opts.antiAliasing = 0;
        else if (!strcasecmp(envAA, "smaa") || !strcmp(envAA, "1")) opts.antiAliasing = 1;
        else if (!strcasecmp(envAA, "fxaa") || !strcmp(envAA, "2")) opts.antiAliasing = 2;
        else if ((!strcasecmp(envAA, "msaa2x") || !strcasecmp(envAA, "msaa2") || !strcmp(envAA, "3")) && isMtld3dBackend()) opts.antiAliasing = 3;
        else if ((!strcasecmp(envAA, "msaa4x") || !strcasecmp(envAA, "msaa4") || !strcmp(envAA, "4")) && isMtld3dBackend()) opts.antiAliasing = 4;
        else if ((!strcasecmp(envAA, "msaa8x") || !strcasecmp(envAA, "msaa8") || !strcmp(envAA, "5")) && isMtld3dBackend()) opts.antiAliasing = 5;
    }
    const char *envFov = getenv("FNV_FOV");
    if (envFov && envFov[0]) {
        opts.worldFov = clampInt((int)strtol(envFov, NULL, 10), 75, 105);
        opts.fovPreset = matchingFovPreset(opts.worldFov);
    }
    const char *envFps = getenv("FNV_MAX_FPS");
    if (envFps && envFps[0]) {
        int v = atoi(envFps);
        opts.maxFps = (v == 0 || v == 60 || v == 80 || v == 90 || v == 120) ? v : 60;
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
                                        opts.maxFps, opts.vsync, opts.lsfgMode, opts.sharpness});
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

// ---------------------------------------------------------------------------------------------
// Native ReShade: profile-synced preset selector; imports and downloads live in the Mod Manager.
// ---------------------------------------------------------------------------------------------
- (void)populateReShadePresets {
    if (!self.reshadePopup) return;
    // Profile-synced selection; the legacy NSUserDefaults key is only read until the profile has one.
    NSString *saved = nil;
    if ([FNVModManager hasProfileReShadePresetKeyForGameDir:GAME_DIR]) {
        saved = [FNVModManager activeReShadePresetForGameDir:GAME_DIR];
    } else {
        saved = [NSUserDefaults.standardUserDefaults stringForKey:prefKey(@"ReShadePreset")];
    }

    [self.reshadePopup removeAllItems];
    [self.reshadePopup addItemWithTitle:@"Off"];
    self.reshadePopup.lastItem.representedObject = @"";
    self.reshadePopup.lastItem.toolTip =
        @"Off: no ReShade preset is applied. Use Manage… to import presets or download shader packs.";

    NSInteger match = 0;
    NSString *savedName = saved.length > 0 ? saved.lastPathComponent : nil;
    for (NSURL *preset in [FNVReShade availablePresetsForGameDir:GAME_DIR]) {
        NSString *file = preset.lastPathComponent;
        NSString *title = file.stringByDeletingPathExtension;
        [self.reshadePopup addItemWithTitle:(title.length > 0 ? title : file)];
        // Portable bare filename, matching FNVModManager's convention.
        self.reshadePopup.lastItem.representedObject = file;
        if (savedName &&
            ([preset.path caseInsensitiveCompare:saved] == NSOrderedSame ||
             [file caseInsensitiveCompare:savedName] == NSOrderedSame)) {
            match = self.reshadePopup.numberOfItems - 1;
        }
    }
    [self.reshadePopup selectItemAtIndex:match];
}

- (NSWindow *)presentWindowWithDelegate:(id<NSWindowDelegate>)delegate
                                 onPlay:(void (^)(FNVLaunchSettings settings))onPlay {
    self.onPlay = onPlay;
    OblivionOptions opts = loadOblivionOptions();

    const CGFloat casH = 31;
    const CGFloat rsH = 31;
    NSRect rect = NSMakeRect(0, 0, 480, 682 + casH + rsH);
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
    title.frame = NSMakeRect(24, 640 + casH + rsH, 432, 22);
    [cv addSubview:title];

    NSString *dispStr = (self.backingW != self.nativeW || self.backingH != self.nativeH)
        ? [NSString stringWithFormat:@"Display: %ux%u panel (desktop %ux%u) @ %d Hz",
           self.nativeW, self.nativeH, self.backingW, self.backingH, self.refreshHz]
        : [NSString stringWithFormat:@"Display: %ux%u @ %d Hz",
           self.nativeW, self.nativeH, self.refreshHz];
    NSTextField *sub = [NSTextField labelWithString:dispStr];
    sub.font = [NSFont systemFontOfSize:12];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.frame = NSMakeRect(24, 622 + casH + rsH, 432, 16);
    [cv addSubview:sub];

    NSBox *sep1 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 613 + casH + rsH, 432, 1)];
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

    mkLabel(@"Quality Preset:", 582 + casH + rsH);
    self.presetPopup = mkPopup(580 + casH + rsH);
    [self.presetPopup addItemWithTitle:@"Ultra High (Recommended)"]; self.presetPopup.lastItem.tag = 5;
    [self.presetPopup addItemWithTitle:@"High"]; self.presetPopup.lastItem.tag = 4;
    [self.presetPopup addItemWithTitle:@"Medium"]; self.presetPopup.lastItem.tag = 3;
    [self.presetPopup addItemWithTitle:@"Low"]; self.presetPopup.lastItem.tag = 2;
    [self.presetPopup addItemWithTitle:@"Very Low"]; self.presetPopup.lastItem.tag = 1;
    [self.presetPopup addItemWithTitle:@"Keep Oblivion.ini"]; self.presetPopup.lastItem.tag = 0;
    [self.presetPopup selectItemWithTag:opts.preset];
    self.presetPopup.target = self;
    self.presetPopup.action = @selector(presetChanged:);
    self.presetPopup.toolTip = @"Matches Oblivion's Windows launcher presets. Detailed quality sliders remain available in-game under Options → Video.";

    mkLabel(@"Render Scale:", 551 + casH + rsH);
    self.scalePopup = mkPopup(549 + casH + rsH);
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
    self.resPreviewLabel.frame = NSMakeRect(198, 530 + casH + rsH, 258, 15);
    [cv addSubview:self.resPreviewLabel];

    mkLabel(@"Upscaler:", 504 + casH + rsH);
    self.upscalerPopup = mkPopup(502 + casH + rsH);
    if (isMtld3dBackend()) {
        [self.upscalerPopup addItemWithTitle:@"MetalFX Temporal"]; self.upscalerPopup.lastItem.tag = 2;
    }
    [self.upscalerPopup addItemWithTitle:@"MetalFX Spatial"]; self.upscalerPopup.lastItem.tag = 1;
    [self.upscalerPopup addItemWithTitle:@"Bilinear"]; self.upscalerPopup.lastItem.tag = 0;
    if (![self.upscalerPopup selectItemWithTag:opts.upscaler]) [self.upscalerPopup selectItemWithTag:1];
    self.upscalerPopup.toolTip = isMtld3dBackend()
        ? @"MetalFX Temporal upscales the 3D scene with subpixel jitter while keeping the HUD at native resolution (replaces SMAA/FXAA/MSAA). MetalFX Spatial upscales the final frame."
        : @"MetalFX Spatial upscales the final frame; Bilinear uses simple linear filtering.";
    self.upscalerPopup.target = self;
    self.upscalerPopup.action = @selector(upscalerChanged:);

    mkLabel(@"Sharpness (CAS):", 504 + rsH);
    self.sharpnessPopup = mkPopup(502 + rsH);
    [self.sharpnessPopup addItemWithTitle:@"Off"]; self.sharpnessPopup.lastItem.tag = 0;
    [self.sharpnessPopup addItemWithTitle:@"Light"]; self.sharpnessPopup.lastItem.tag = 1;
    [self.sharpnessPopup addItemWithTitle:@"Balanced"]; self.sharpnessPopup.lastItem.tag = 2;
    [self.sharpnessPopup addItemWithTitle:@"Strong"]; self.sharpnessPopup.lastItem.tag = 3;
    if (![self.sharpnessPopup selectItemWithTag:opts.sharpness]) [self.sharpnessPopup selectItemWithTag:0];
    self.sharpnessPopup.toolTip = @"FidelityFX Contrast Adaptive Sharpening (CAS). Restores fine detail after upscaling or post-process anti-aliasing with minimal GPU cost.";

    // Native ReShade: profile-synced preset selector; Manage… opens the Mod Manager.
    mkLabel(@"ReShade:", 504);
    self.reshadePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(196, 502, 168, 26) pullsDown:NO];
    [cv addSubview:self.reshadePopup];
    self.reshadePopup.toolTip = [FNVReShade isCompilerAvailable]
        ? @"Native Metal ReShade preset, saved to the active profile. Manage… (or Mods…) imports presets and downloads shader packs. Press Shift+F2 (or Home) in-game for the overlay, Shift+F10 to toggle effects."
        : @"libmacbeth_reshade.dylib not found. Build or bundle it to enable native ReShade.";
    NSButton *manageBtn = [NSButton buttonWithTitle:@"Manage…" target:self action:@selector(modsClicked:)];
    manageBtn.frame = NSMakeRect(370, 502, 86, 26);
    manageBtn.toolTip = @"Open the Mod Manager to import ReShade presets and download shader packs.";
    [cv addSubview:manageBtn];
    [self populateReShadePresets];

    mkLabel(@"Anti-Aliasing:", 473);
    self.aaPopup = mkPopup(471);
    [self.aaPopup addItemWithTitle:@"Off"]; self.aaPopup.lastItem.tag = 0;
    [self.aaPopup addItemWithTitle:@"SMAA 1x (Post-Process)"]; self.aaPopup.lastItem.tag = 1;
    [self.aaPopup addItemWithTitle:@"FXAA (Post-Process)"]; self.aaPopup.lastItem.tag = 2;
    if (isMtld3dBackend()) {
        [self.aaPopup addItemWithTitle:@"MSAA 2x (Hardware)"]; self.aaPopup.lastItem.tag = 3;
        [self.aaPopup addItemWithTitle:@"MSAA 4x (Hardware)"]; self.aaPopup.lastItem.tag = 4;
        [self.aaPopup addItemWithTitle:@"MSAA 8x (Hardware)"]; self.aaPopup.lastItem.tag = 5;
    }
    if (![self.aaPopup selectItemWithTag:opts.antiAliasing]) [self.aaPopup selectItemWithTag:0];

    mkLabel(@"Screen Effects:", 442);
    self.effectsPopup = mkPopup(440);
    [self.effectsPopup addItemWithTitle:@"HDR"]; self.effectsPopup.lastItem.tag = 2;
    [self.effectsPopup addItemWithTitle:@"Bloom"]; self.effectsPopup.lastItem.tag = 1;
    [self.effectsPopup addItemWithTitle:@"None"]; self.effectsPopup.lastItem.tag = 0;
    [self.effectsPopup selectItemWithTag:opts.screenEffects];
    self.effectsPopup.target = self;
    self.effectsPopup.action = @selector(effectsChanged:);

    mkLabel(@"Distant Rendering:", 411);
    self.distantLandCheck = [NSButton checkboxWithTitle:@"Distant Landscape" target:self action:@selector(distantLandChanged:)];
    self.distantLandCheck.frame = NSMakeRect(196, 412, 260, 18);
    self.distantLandCheck.state = opts.distantLandscape ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.distantLandCheck];

    self.distantBuildingsCheck = [NSButton checkboxWithTitle:@"Distant Buildings" target:nil action:nil];
    self.distantBuildingsCheck.frame = NSMakeRect(196, 390, 260, 18);
    self.distantBuildingsCheck.state = opts.distantBuildings ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.distantBuildingsCheck];

    self.distantTreesCheck = [NSButton checkboxWithTitle:@"Distant Trees" target:nil action:nil];
    self.distantTreesCheck.frame = NSMakeRect(196, 368, 260, 18);
    self.distantTreesCheck.state = opts.distantTrees ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.distantTreesCheck];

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
    [self.fpsPopup addItemWithTitle:@"80 FPS (ProMotion)"]; self.fpsPopup.lastItem.tag = 80;
    [self.fpsPopup addItemWithTitle:@"90 FPS"]; self.fpsPopup.lastItem.tag = 90;
    [self.fpsPopup addItemWithTitle:@"120 FPS"]; self.fpsPopup.lastItem.tag = 120;
    [self.fpsPopup addItemWithTitle:@"Unlocked"]; self.fpsPopup.lastItem.tag = 0;
    if (![self.fpsPopup selectItemWithTag:opts.maxFps]) [self.fpsPopup selectItemWithTag:60];
    self.fpsPopup.toolTip = @"Native Tick Fix & dynamic Havok fMaxTime Fix (ported from Oblivion Display Tweaks) keep physics and timing accurate at all frame rates. Set FNV_NO_TICKFIX=1 to disable. 120 Hz Apple ProMotion panels only step at 60 / 80 / 120 Hz, so 90 FPS rounds down to 80 Hz: pick 80 FPS (ProMotion) for an exact cadence.";

    mkLabel(@"Frame Generation:", 272);
    self.lsfgPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(196, 270, 192, 26) pullsDown:NO];
    [cv addSubview:self.lsfgPopup];
    [self.lsfgPopup addItemWithTitle:@"Off"]; self.lsfgPopup.lastItem.tag = 0;
    [self.lsfgPopup addItemWithTitle:@"Apple Frame Gen 2x (Performance)"]; self.lsfgPopup.lastItem.tag = 3;
    if (isMtld3dBackend()) {
        [self.lsfgPopup addItemWithTitle:@"Apple Frame Gen 2x (Quality · GPU)"]; self.lsfgPopup.lastItem.tag = 5;
    }
    [self.lsfgPopup addItemWithTitle:@"Apple Frame Gen 4x (Performance)"]; self.lsfgPopup.lastItem.tag = 4;
    NSMenuItem *fgSep = [NSMenuItem separatorItem];
    fgSep.tag = -1;
    [self.lsfgPopup.menu addItem:fgSep];
    [self.lsfgPopup addItemWithTitle:@"LSFG 3.1 2x (Perf)"]; self.lsfgPopup.lastItem.tag = 1;
    [self.lsfgPopup addItemWithTitle:@"LSFG 3.1 2x (Quality)"]; self.lsfgPopup.lastItem.tag = 2;
    if (![self.lsfgPopup selectItemWithTag:opts.lsfgMode]) [self.lsfgPopup selectItemWithTag:0];
    self.lsfgPopup.target = self;
    self.lsfgPopup.action = @selector(lsfgChanged:);
    self.lsfgPopup.toolTip = @"Apple Frame Gen (Performance) runs off-GPU on the Neural Engine (macOS 26+) — recommended for base M1/M2 Macs. Apple Frame Gen 2x (Quality · GPU) runs MetalFX Frame Interpolation on the GPU with real scene depth, camera motion vectors, and native HUD separation — best on stronger Apple Silicon GPUs. LSFG 3.1 requires libLSFGBridge.dylib and your own Lossless.dll from Steam (Lossless Scaling).";

    self.lsfgDllBtn = [NSButton buttonWithTitle:@"DLL…" target:self action:@selector(chooseLSFGDll:)];
    self.lsfgDllBtn.frame = NSMakeRect(392, 269, 64, 28);
    const char *foundDll = fnv_lsfg_find_dll();
    self.lsfgDllBtn.toolTip = foundDll ? [NSString stringWithFormat:@"Lossless.dll: %s", foundDll] : @"Locate your Lossless.dll from Lossless Scaling";
    [cv addSubview:self.lsfgDllBtn];

    self.vsyncCheck = [NSButton checkboxWithTitle:@"Vertical Sync" target:nil action:nil];
    self.vsyncCheck.frame = NSMakeRect(196, 248, 160, 18);
    self.vsyncCheck.state = opts.vsync ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.vsyncCheck];

    mkLabel(@"FOV Preset:", 220);
    self.fovPresetPopup = mkPopup(218);
    [self.fovPresetPopup addItemWithTitle:@"Original (75°)"]; self.fovPresetPopup.lastItem.tag = 1;
    [self.fovPresetPopup addItemWithTitle:@"Expanded (85°)"]; self.fovPresetPopup.lastItem.tag = 2;
    [self.fovPresetPopup addItemWithTitle:@"Wide (90°)"]; self.fovPresetPopup.lastItem.tag = 3;
    [self.fovPresetPopup addItemWithTitle:@"Custom"]; self.fovPresetPopup.lastItem.tag = 4;
    [self.fovPresetPopup addItemWithTitle:@"Keep Oblivion.ini"]; self.fovPresetPopup.lastItem.tag = 0;
    [self.fovPresetPopup selectItemWithTag:opts.fovPreset];
    self.fovPresetPopup.target = self;
    self.fovPresetPopup.action = @selector(fovPresetChanged:);

    mkLabel(@"World FOV:", 192);
    self.worldFovSlider = [NSSlider sliderWithValue:opts.worldFov minValue:75 maxValue:105 target:self action:@selector(fovSliderChanged:)];
    self.worldFovSlider.frame = NSMakeRect(196, 189, 214, 24);
    self.worldFovSlider.numberOfTickMarks = 7;
    self.worldFovSlider.allowsTickMarkValuesOnly = NO;
    self.worldFovSlider.continuous = YES;
    [cv addSubview:self.worldFovSlider];

    self.worldFovValueLabel = [NSTextField labelWithString:@""];
    self.worldFovValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.worldFovValueLabel.alignment = NSTextAlignmentRight;
    self.worldFovValueLabel.frame = NSMakeRect(414, 192, 42, 20);
    [cv addSubview:self.worldFovValueLabel];

    self.fovTipLabel = [NSTextField labelWithString:@""];
    self.fovTipLabel.font = [NSFont systemFontOfSize:11];
    self.fovTipLabel.textColor = NSColor.secondaryLabelColor;
    self.fovTipLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.fovTipLabel.maximumNumberOfLines = 2;
    self.fovTipLabel.frame = NSMakeRect(198, 156, 258, 30);
    [cv addSubview:self.fovTipLabel];

    self.mouseAccelCheck = [NSButton checkboxWithTitle:@"Disable in-game mouse acceleration (menus & camera)"
                                                target:nil action:nil];
    self.mouseAccelCheck.frame = NSMakeRect(24, 130, 432, 18);
    self.mouseAccelCheck.state = opts.disableMouseAccel ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.mouseAccelCheck];

    NSTextField *mouseTip = [NSTextField wrappingLabelWithString:@"Tip: for external mice, also disable Pointer Acceleration in System Settings → Mouse."];
    mouseTip.font = [NSFont systemFontOfSize:11];
    mouseTip.textColor = NSColor.secondaryLabelColor;
    mouseTip.maximumNumberOfLines = 2;
    mouseTip.frame = NSMakeRect(42, 100, 414, 28);
    [cv addSubview:mouseTip];

    self.skipLauncherCheck = [NSButton checkboxWithTitle:@"Skip this window on next launch (hold Option ⌥ to reopen)"
                                                  target:nil action:nil];
    self.skipLauncherCheck.frame = NSMakeRect(24, 76, 432, 18);
    self.skipLauncherCheck.state = opts.skipLauncher ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.skipLauncherCheck];

    NSBox *sep2 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 64, 432, 1)];
    sep2.boxType = NSBoxSeparator;
    [cv addSubview:sep2];

    NSButton *modsBtn = [NSButton buttonWithTitle:@"Mods..." target:self action:@selector(modsClicked:)];
    modsBtn.frame = NSMakeRect(24, 20, 96, 30);
    modsBtn.toolTip = @"Install mod archives, manage load order and resolve file conflicts.";
    [cv addSubview:modsBtn];

    NSButton *quitBtn = [NSButton buttonWithTitle:@"Quit" target:self action:@selector(quitClicked:)];
    quitBtn.frame = NSMakeRect(276, 20, 88, 30);
    [cv addSubview:quitBtn];

    NSButton *playBtn = [NSButton buttonWithTitle:@"Play" target:self action:@selector(playClicked:)];
    playBtn.frame = NSMakeRect(372, 20, 84, 30);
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
        // Never clobber an existing load order: the user's (or the mod manager's) plugins.txt wins.
        NSString *pluginFile = [dir stringByAppendingPathComponent:@"Plugins.txt"];
        if (![fm fileExistsAtPath:pluginFile]) {
            [pluginData writeToFile:pluginFile atomically:YES];
        }
    }

    if ([fm fileExistsAtPath:mainIni]) {
        NSString *iniText = [NSString stringWithContentsOfFile:mainIni encoding:NSISOLatin1StringEncoding error:NULL] ?: @"";
        NSMutableArray<NSString *> *lines = [[iniText componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] mutableCopy];
        if (![fm fileExistsAtPath:[mainIni stringByAppendingString:@".before-native-display"]]) {
            [fm copyItemAtPath:mainIni toPath:[mainIni stringByAppendingString:@".before-native-display"] error:NULL];
        }

        BOOL temporalActive = isMtld3dBackend() && opts.upscaler == 2 && opts.renderScale < 100u;
        BOOL hdrActive = (opts.preset > 0 && opts.screenEffects == 2);
        int msaaSamples = 0;
        if (isMtld3dBackend() && !temporalActive && !hdrActive) {
            if (opts.antiAliasing == 3) msaaSamples = 2;
            else if (opts.antiAliasing == 4) msaaSamples = 4;
            else if (opts.antiAliasing == 5) msaaSamples = 8;
        }
        NSMutableDictionary *display = [@{
            @"isize w": @[@"iSize W", @(fnv_display_width())],
            @"isize h": @[@"iSize H", @(fnv_display_height())],
            @"bfull screen": @[@"bFull Screen", (opts.displayMode == FNVDisplayModeWindowed) ? @0 : @1],
            @"ipresentinterval": @[@"iPresentInterval", opts.vsync ? @1 : @0],
            @"imultisample": @[@"iMultiSample", @(msaaSamples)],
            @"iadapter": @[@"iAdapter", @0],
        } mutableCopy];
        if (opts.fovPreset != 0) {
            display[@"fdefaultfov"] = @[@"fDefaultFOV", [NSString stringWithFormat:@"%.4f", (double)opts.worldFov]];
        }
        NSMutableDictionary *settings = [@{@"display": display} mutableCopy];

        if (opts.preset > 0) {
            int p = clampInt(opts.preset, 1, 5); // 1=Very Low, 2=Low, 3=Medium, 4=High, 5=Ultra High

            // Official OblivionLauncher.exe visible controls: Screen Effects & Distant Rendering.
            settings[@"blurshaderhdr"] = @{@"bdohighdynamicrange": @[@"bDoHighDynamicRange", (opts.screenEffects == 2) ? @1 : @0]};
            settings[@"blurshader"] = @{@"buseblurshader": @[@"bUseBlurShader", (opts.screenEffects == 1) ? @1 : @0]};

            // Exact background preset values extracted from OblivionLauncher.exe (.data 0x416180).
            static const double specularLod1[6] = {0.0, 250.0, 250.0, 500.0, 750.0, 1000.0};
            static const double specularLod2[6] = {0.0, 550.0, 550.0, 800.0, 1050.0, 1300.0};
            static const int shadowFilter[6]    = {0, 0, 0, 1, 2, 2};
            static const int shadowExt[6]       = {0, 0, 0, 1, 2, 3};
            static const int shadowInt[6]       = {0, 0, 0, 2, 4, 5};
            static const int texMipSkip[6]      = {0, 2, 2, 1, 0, 0};
            static const double decalLife[6]    = {0.0, 0.0, 0.0, 10.0, 10.0, 10.0};
            static const double lodTrees[6]     = {0.0, 0.2, 0.2, 0.5, 1.3, 1.8};
            static const double lodActors[6]    = {0.0, 2.0, 2.0, 5.0, 7.0, 10.0};
            static const double lodItems[6]     = {0.0, 2.0, 2.0, 5.0, 7.0, 10.0};
            static const double lodObjects[6]   = {0.0, 2.0, 2.0, 5.0, 7.0, 10.0};
            static const double grassStart[6]   = {0.0, 0.0, 0.0, 0.0, 3000.0, 6000.0};
            static const double grassEnd[6]     = {0.0, 0.0, 0.0, 0.0, 4000.0, 7000.0};

            display[@"fspecularlod1"]            = @[@"fSpecularLOD1", [NSString stringWithFormat:@"%.4f", specularLod1[p]]];
            display[@"fspecularlod2"]            = @[@"fSpecularLOD2", [NSString stringWithFormat:@"%.4f", specularLod2[p]]];
            display[@"ishadowfilter"]            = @[@"iShadowFilter", @(shadowFilter[p])];
            display[@"iactorshadowcountext"]     = @[@"iActorShadowCountExt", @(shadowExt[p])];
            display[@"iactorshadowcountint"]     = @[@"iActorShadowCountInt", @(shadowInt[p])];
            display[@"bactorselfshadowing"]      = @[@"bActorSelfShadowing", @0];
            display[@"bshadowsongrass"]          = @[@"bShadowsOnGrass", @0];
            display[@"bdocanopyshadowpass"]      = @[@"bDoCanopyShadowPass", (p >= 5) ? @1 : @0];
            display[@"bdynamicwindowreflections"] = @[@"bDynamicWindowReflections", (p >= 4) ? @1 : @0];
            display[@"itexmipmapskip"]           = @[@"iTexMipMapSkip", @(texMipSkip[p])];
            display[@"bdecalsonskinnedgeometry"] = @[@"bDecalsOnSkinnedGeometry", (p >= 4) ? @1 : @0];
            display[@"fdecallifetime"]           = @[@"fDecalLifetime", [NSString stringWithFormat:@"%.4f", decalLife[p]]];
            display[@"bfullbrightlighting"]      = @[@"bFullBrightLighting", (p == 1) ? @1 : @0];
            display[@"imaxlandscapetextures"]    = @[@"iMaxLandscapeTextures", (p == 1) ? @1 : @0];
            display[@"buserefractionshader"]     = @[@"bUseRefractionShader", (p >= 2) ? @1 : @0];

            settings[@"water"] = @{
                @"busewaterreflections":   @[@"bUseWaterReflections", (p >= 4) ? @1 : @0],
                @"busewaterdisplacements": @[@"bUseWaterDisplacements", (p >= 4) ? @1 : @0],
                @"busewaterhires":         @[@"bUseWaterHiRes", (p >= 5) ? @1 : @0],
            };

            BOOL distLand = opts.distantLandscape;
            BOOL distBuild = distLand && opts.distantBuildings;
            BOOL distTrees = distLand && opts.distantTrees;
            settings[@"lod"] = @{
                @"bdisplaylodland":      @[@"bDisplayLODLand", distLand ? @1 : @0],
                @"bdisplaylodbuildings": @[@"bDisplayLODBuildings", distBuild ? @1 : @0],
                @"bdisplaylodtrees":     @[@"bDisplayLODTrees", distTrees ? @1 : @0],
                @"flodmulttrees":        @[@"fLODMultTrees", [NSString stringWithFormat:@"%.4f", lodTrees[p]]],
                @"flodmultactors":       @[@"fLODMultActors", [NSString stringWithFormat:@"%.4f", lodActors[p]]],
                @"flodmultitems":        @[@"fLODMultItems", [NSString stringWithFormat:@"%.4f", lodItems[p]]],
                @"flodmultobjects":      @[@"fLODMultObjects", [NSString stringWithFormat:@"%.4f", lodObjects[p]]],
                @"blodpopactors":        @[@"bLODPopActors", (p == 1) ? @1 : @0],
                @"blodpopitems":         @[@"bLODPopItems", (p == 1) ? @1 : @0],
                @"blodpopobjects":       @[@"bLODPopObjects", (p == 1) ? @1 : @0],
            };
            settings[@"grass"] = @{
                @"fgrassstartfadedistance": @[@"fGrassStartFadeDistance", [NSString stringWithFormat:@"%.4f", grassStart[p]]],
                @"fgrassenddistance":       @[@"fGrassEndDistance", [NSString stringWithFormat:@"%.4f", grassEnd[p]]],
            };
            settings[@"general"] = @{
                @"buseeyeenvmapping": @[@"bUseEyeEnvMapping", (p >= 2) ? @1 : @0],
            };
        }

        FNVApplyIniSettings(lines, settings);
        NSError *iniError = nil;
        [[lines componentsJoinedByString:@"\n"] writeToFile:mainIni atomically:YES encoding:NSISOLatin1StringEncoding error:&iniError];
        NSString *fovLog = (opts.fovPreset == 0) ? @"keep" : [NSString stringWithFormat:@"%d", opts.worldFov];
        fprintf(stderr, "[display] render %ux%u -> output %ux%u (scale=%u%% upscaler=%s aa=%s); preset=%d fx=%d lod=%d/%d/%d fov=%s vsync=%d fps=%d lsfg=%d; user=%s; ini=%s\n",
                fnv_display_width(), fnv_display_height(), outW, outH,
                opts.renderScale, opts.upscaler == 2 ? "metalfx-temporal" : (opts.upscaler == 1 ? "metalfx-spatial" : "bilinear"),
                opts.antiAliasing == 1 ? "smaa" : (opts.antiAliasing == 2 ? "fxaa" : (opts.antiAliasing == 3 ? "msaa2x" : (opts.antiAliasing == 4 ? "msaa4x" : (opts.antiAliasing == 5 ? "msaa8x" : "off")))),
                opts.preset, opts.screenEffects,
                opts.distantLandscape ? 1 : 0,
                (opts.distantLandscape && opts.distantBuildings) ? 1 : 0,
                (opts.distantLandscape && opts.distantTrees) ? 1 : 0,
                fovLog.UTF8String, opts.vsync ? 1 : 0, opts.maxFps, opts.lsfgMode,
                userDir.fileSystemRepresentation,
                iniError ? iniError.localizedDescription.UTF8String : "written");
        fprintf(stderr, "[plugins] %s (%lu plugin%s)\n", plugins.count ? [[plugins componentsJoinedByString:@", "] UTF8String] : "",
                (unsigned long)plugins.count, plugins.count == 1 ? "" : "s");
    }
}

@end

#endif
