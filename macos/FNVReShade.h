#pragma once

// Native ReShade runtime for MacBeth (Stages R1B / R1C / R2B-1).
//
// This header exposes two layers:
//   1. a pure C API (safe to include from C / Objective-C / C++), used by the
//      mtld3d present hook in macos/FNVPostProcess.m, and
//   2. an Objective-C helper class (FNVReShade) with the directory layout and
//      compiler availability probing shared by the UI and the tests.
//
// The heavy lifting (ReShade FX -> SPIR-V -> MSL) lives in
// libmacbeth_reshade.dylib, which is loaded lazily at runtime so that builds
// and games without the dylib keep working unchanged.

#ifdef __cplusplus
extern "C" {
#endif

// Loads the preset at preset_path (a ReShade .ini file) for game_dir and
// (re)arms the runtime. Safe to call repeatedly; a no-op when the native
// compiler dylib is unavailable.
void fnv_reshade_configure(const char *_Null_unspecified game_dir, const char *_Null_unspecified preset_path);

// 1 when a preset with at least one resolvable technique is loaded and the
// native compiler bridge is available, 0 otherwise.
int fnv_reshade_is_enabled(void);

// ---- Stage R2B-1: in-game overlay (Dear ImGui + Metal, bridge ABI v2) ----------

// 1 when the loaded bridge exposes fnv_reshade_overlay_* (ABI >= 2), 0 otherwise.
// All overlay entry points below are harmless no-ops (returning 0) when the
// overlay is unavailable.
int fnv_reshade_overlay_is_available(void);

// 1 while the full overlay window is shown.
int fnv_reshade_overlay_is_visible(void);

// 1 when the next present should draw overlay geometry: either the window is
// visible or the startup banner has not finished fading. The present hook uses
// this to skip the overlay pass entirely (zero GPU cost) when nothing is drawn.
int fnv_reshade_overlay_wants_present(void);

void fnv_reshade_overlay_set_visible(int visible);

// Toggles the window and posts FNVReShadeOverlayVisibilityDidChangeNotification
// on the main queue (so the host app can release/capture the mouse).
void fnv_reshade_overlay_toggle(void);

// Input feed for the overlay. Coordinates are in points. Safe to call when the
// overlay is unavailable. `mods` is a bitmask of FNV_RS_MOD_* (see
// macos/FNVReShadeBridge.h); mac_keycode is a macOS virtual keycode.
void fnv_reshade_overlay_mouse_move(float x, float y);
void fnv_reshade_overlay_mouse_button(int button, int down);
void fnv_reshade_overlay_mouse_scroll(float dx, float dy);
void fnv_reshade_overlay_key(int mac_keycode, int down, int mods);
void fnv_reshade_overlay_char(unsigned int codepoint);

// Encodes the overlay for the current frame into cmd_buf, on top of target_tex
// (an id<MTLTexture>). device/cmd_buf/target_tex are id<MTLDevice>,
// id<MTLCommandBuffer> and id<MTLTexture> bridged as void *. display_w/h are
// the logical point size of the target and scale_factor maps points to pixels.
// Rebuilds the UI model from the live runtime state (techniques, uniforms,
// presets) and applies any edits the user made in this frame right after the
// overlay returns (never while the runtime lock is held by the overlay).
void fnv_reshade_draw_overlay(void *_Null_unspecified device, void *_Null_unspecified cmd_buf, void *_Null_unspecified target_tex,
                              float display_w, float display_h, float scale_factor, float dt_sec);

// Reports the Dear ImGui geometry used by the most recent fnv_reshade_draw_overlay()
// call that actually drew: io.DisplaySize (points, i.e. texture pixels / scale) and
// the target texture size in pixels. Any out pointer may be NULL. Zeros when no
// overlay frame has been drawn yet. Used by the host to map mouse coordinates.
void fnv_reshade_overlay_get_metrics(float *_Null_unspecified out_disp_w, float *_Null_unspecified out_disp_h,
                                     int *_Null_unspecified out_tex_w, int *_Null_unspecified out_tex_h);

// ---- Stage R2B-1: live editing (callable without the overlay too) ---------------

// Sets `uniform_name` of effect `effect_file` (e.g. "Tint.fx" / "TintColor") to
// `values` (components in 1..4). The change is applied to the already-allocated
// GPU uniform buffer immediately (no shader recompilation) and marks the active
// preset dirty. Returns 1 on success, 0 when the uniform/effect is not found.
int fnv_reshade_set_uniform_value(const char *_Null_unspecified effect_file, const char *_Null_unspecified uniform_name,
                                  const float values[_Null_unspecified 4], int components);

// Drops an override so the uniform returns to its .fx default. Returns 1 when
// an override was removed (or the uniform resolves and already uses the
// default), 0 when the uniform/effect is not found.
int fnv_reshade_reset_uniform_value(const char *_Null_unspecified effect_file, const char *_Null_unspecified uniform_name);

// Enables/disables a technique of the current catalog by name. Returns 1 when
// found. Disabling the last technique disables effects (fnv_reshade_is_enabled
// becomes 0) until one is enabled again.
int fnv_reshade_set_technique_enabled(const char *_Null_unspecified technique_name, int enabled);

// Moves a technique by `delta` positions in the execution order (-1 up, +1
// down). Returns 1 when the technique exists and the move was possible.
int fnv_reshade_move_technique(const char *_Null_unspecified technique_name, int delta);

// Writes the current techniques, ordering, preprocessor definitions and
// modified uniforms back to the active preset (ReShade .ini, atomic replace).
// With no active preset the runtime writes <Presets>/<game>/Default.ini.
// Returns 1 on success.
int fnv_reshade_save_preset(void);

// Creates an empty preset named `preset_name` (".ini" appended when missing)
// under <Presets>/<game>/ and makes it the active preset. Returns 1 on success.
int fnv_reshade_create_preset(const char *_Null_unspecified preset_name);

// Re-runs the active configuration: reloads the preset, recompiles effects whose
// sources changed (disk cache otherwise) and rescans the shader directories.
void fnv_reshade_reload(void);

// Master effects toggle (UI "effects on/off"). Defaults to 1.
int fnv_reshade_effects_toggled(void);
void fnv_reshade_set_effects_toggled(int on);

// Currently configured preset path (never NULL; empty string when unset).
const char *_Null_unspecified fnv_reshade_active_preset_path(void);

// Runs the configured techniques against source_tex, encoding all work into
// cmd_buf. Returns the texture that should be presented (source_tex unchanged
// when nothing is active, so the caller pays zero GPU cost).
void *_Null_unspecified fnv_reshade_apply(void *_Null_unspecified device, void *_Null_unspecified cmd_buf,
                                         void *_Null_unspecified source_tex, double dt_seconds);

// ---- Stage R3B: scene depth (bridge ABI 3) ----------------------------------

// Runs the configured techniques against source_tex with the frame's scene depth
// (depth_tex, an id<MTLTexture> of any supported depth format or MSAA; NULL when
// the host has none). Equivalent to fnv_reshade_apply() when depth_tex is NULL.
// The DisplayDepth preview runs here even when no effects are active.
void *_Null_unspecified fnv_reshade_apply_with_depth(void *_Null_unspecified device, void *_Null_unspecified cmd_buf,
                                                     void *_Null_unspecified source_tex, void *_Null_unspecified depth_tex,
                                                     double dt_seconds);

// 1 when the host must capture the scene depth for the next frame: DisplayDepth
// preview is on, or an enabled technique declares a DEPTH texture. 0 otherwise.
int fnv_reshade_needs_depth(void);

// DisplayDepth preview (replaces the presented image with a depth view).
int fnv_reshade_depth_preview(void);
void fnv_reshade_set_depth_preview(int on);

// Linearization options (ReShade PreprocessorDefinitions RESHADE_DEPTH_*). Written
// into the active preset's definitions and applied by recompiling DEPTH effects.
void fnv_reshade_set_depth_options(int reversed, int upside_down, int logarithmic, float far_plane);

// Drops all compiled GPU state (device lost / swapchain reset).
void fnv_reshade_reset(void);

#ifdef __cplusplus
}
#endif

#ifdef __OBJC__

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FNVReShade : NSObject

// ~/Library/Application Support/MacBeth/ReShade/
// (overridable with MACBETH_RESHADE_ROOT, which the unit tests use).
+ (NSURL *)rootDirectory;

// <root>/Shaders/, <root>/Textures/, <root>/Cache/
+ (NSURL *)shadersDirectory;
+ (NSURL *)texturesDirectory;
+ (NSURL *)cacheDirectory;

// <root>/Presets/<gameDir>/
+ (NSURL *)presetsDirectoryForGameDir:(NSString *)gameDir;

// All .ini presets inside presetsDirectoryForGameDir:, sorted by name.
+ (NSArray<NSURL *> *)availablePresetsForGameDir:(NSString *)gameDir;

// YES when libmacbeth_reshade.dylib could be loaded and reports a supported
// bridge ABI version (1 = compiler, 2 = compiler + overlay, 3 = + scene depth).
+ (BOOL)isCompilerAvailable;

// YES when the loaded bridge also exposes the in-game overlay (ABI >= 2).
+ (BOOL)isOverlayAvailable;

// ---- ReShade package classification / installation -----------------------------

typedef NS_ENUM(NSInteger, FNVReShadePackageKind) {
    FNVReShadePackageNone = 0,       // regular game mod or unrecognized
    FNVReShadePackageIniPreset = 1,  // standalone ReShade 3.0+ .ini preset
    FNVReShadePackageArchive = 2,    // archive with ReShade .ini and/or Shaders/Textures, no game-mod assets
    FNVReShadePackageLegacyCfg = 3,  // ReShade 1.x/2.x legacy .cfg (Pipeline.cfg, SweetFX.cfg, ...)
};

// Classifies a file or archive (.zip/.7z/.rar/.tar*) without installing it. Archives are listed
// with /usr/bin/bsdtar -tf; any game-mod asset (.esp, .bsa, meshes/, ...) makes it a None.
+ (FNVReShadePackageKind)classifyFileAtURL:(NSURL *)url;

// Installs a package classified as IniPreset or Archive into presetsDirectoryForGameDir: and the
// shader/texture directories. *outPresetURL receives the (first) installed .ini, *outShaderFiles the
// number of shader/texture files written. Legacy .cfg and non-ReShade files fail with an error.
+ (BOOL)installReShadePackageAtURL:(NSURL *)url
                          gameDir:(NSString *)gameDir
               installedPresetURL:(NSURL * _Nullable * _Nullable)outPresetURL
                   installedFiles:(NSInteger * _Nullable)outShaderFiles
                            error:(NSError * _Nullable * _Nullable)outError;

// ---- Stage R2B-1: one-click shader packs ----------------------------------------

typedef NS_ENUM(NSInteger, FNVReShadeShaderPack) {
    FNVReShadeShaderPackStandard = 1,   // crosire/reshade-shaders (slim)
    FNVReShadeShaderPackSweetFX  = 2,   // CeeJayDK/SweetFX
    FNVReShadeShaderPackQUINT    = 3,   // martymcmodding/qUINT
};

+ (NSString *)displayNameForShaderPack:(FNVReShadeShaderPack)pack;
+ (NSURL *)downloadURLForShaderPack:(FNVReShadeShaderPack)pack;

// Downloads the pack archive and merges it into shadersDirectory /
// texturesDirectory. `completion` runs on the main queue.
+ (void)downloadShaderPack:(FNVReShadeShaderPack)pack
                 completion:(void (^)(BOOL ok, NSInteger installedFiles, NSError * _Nullable error))completion;

// Extracts a .zip/.tar archive and merges any "Shaders" directory (or a flat
// set of .fx/.fxh files) into shadersDirectory and any "Textures" directory into
// texturesDirectory. Existing user files are never deleted. Returns the number
// of files written in outCount when non-NULL.
+ (BOOL)installShaderArchiveAtURL:(NSURL *)archiveURL
                   installedFiles:(NSInteger * _Nullable)outCount
                            error:(NSError * _Nullable * _Nullable)outError;

// Posted on the main queue whenever the overlay window visibility changes
// (fnv_reshade_overlay_toggle / set_visible / the overlay's Close button). The
// notification object is nil; query fnv_reshade_overlay_is_visible() for state.
extern NSNotificationName const FNVReShadeOverlayVisibilityDidChangeNotification;

@end

NS_ASSUME_NONNULL_END

#endif // __OBJC__
