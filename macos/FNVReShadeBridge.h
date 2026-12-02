#pragma once

// Native ReShade FX compiler bridge + in-game Dear ImGui overlay (macos/FNVReShadeBridge.h)
//
// Pure C ABI so this header can be included from C, Objective-C and C++ without
// any libc++/ABI coupling. The compiler half is implemented in
// tools/reshade/bridge.cpp and the overlay half in tools/reshade/overlay.mm;
// both are shipped as libmacbeth_reshade.dylib (see tools/reshade/build_reshade.sh).
//
// The bridge compiles a ReShade FX effect (.fx) with the standalone crosire/reshade
// effect compiler (ReShadeFX), emits SPIR-V and translates it to Metal Shading
// Language through SPIRV-Cross. The result is a UTF-8 JSON document describing
// module reflection (textures/samplers/uniforms/techniques) plus the generated MSL
// source for every entry point, together with the Metal binding slots to use.
//
// ABI v3 adds the scene depth view: the Depth tab of the overlay (live depth
// status, DisplayDepth preview, PreprocessorDefinitions for linearization) and
// the depth callbacks below. The host supplies the depth texture per frame
// through fnv_reshade_apply_with_depth (macos/FNVReShade.h).
//
// ABI v2 adds the in-game overlay: a Dear ImGui + Metal renderer fed by a small,
// host-side reflection model (techniques/uniforms/presets) and a set of callbacks
// the host implements to apply user edits. All overlay entry points are pure C,
// take/return only the structs below, and are safe to call from any thread
// (input event functions may be called from the AppKit main thread while
// fnv_reshade_overlay_render runs on the Metal render thread).

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------
// ABI v1: ReShade FX compiler bridge (unchanged since v1)
// ---------------------------------------------------------------------------

typedef struct {
    int ok;       /* 1 on success, 0 on failure */
    char *json;   /* UTF-8 JSON: reflection + per-entry-point MSL source & bindings.
                     Only meaningful when ok == 1; may be NULL on failure. */
    char *errors; /* UTF-8 preprocessor/parser/codegen/SPIRV-Cross diagnostics.
                     Always non-NULL, "" when there is nothing to report. */
} FNVReShadeCompileResult;

/* Returns the bridge ABI version (currently 3). */
int fnv_reshade_bridge_version(void);

/* Compiles the ReShade FX effect at fx_path.
 *
 * include_dirs/include_dir_count  additional #include search paths (may be NULL/0)
 * macro_names/macro_values        preprocessor macros, index-aligned (may be NULL/0)
 * macro_count                     number of macro name/value pairs
 *
 * The returned pointer is owned by the caller and must be released with
 * fnv_reshade_free_result. Never returns NULL (allocation failure is reported
 * through the errors string of a zeroed result). */
FNVReShadeCompileResult *fnv_reshade_compile_fx(
    const char *fx_path,
    const char *const *include_dirs, int include_dir_count,
    const char *const *macro_names, const char *const *macro_values, int macro_count);

/* Releases a result returned by fnv_reshade_compile_fx. Safe to call with NULL. */
void fnv_reshade_free_result(FNVReShadeCompileResult *res);

// ---------------------------------------------------------------------------
// ABI v2: Dear ImGui + Metal in-game overlay
// ---------------------------------------------------------------------------

/* Component data type of a uniform variable. */
typedef enum FNVReShadeUniformType {
    FNV_RS_UNIFORM_BOOL = 0,
    FNV_RS_UNIFORM_INT = 1,
    FNV_RS_UNIFORM_UINT = 2,
    FNV_RS_UNIFORM_FLOAT = 3,
} FNVReShadeUniformType;

/* Preferred editor widget for a uniform variable. */
typedef enum FNVReShadeUIType {
    FNV_RS_UI_DRAG = 0,
    FNV_RS_UI_SLIDER = 1,
    FNV_RS_UI_COLOR = 2,
    FNV_RS_UI_COMBO = 3,
    FNV_RS_UI_RADIO = 4,
    FNV_RS_UI_INPUT = 5,
    FNV_RS_UI_BOOL = 6,
} FNVReShadeUIType;

/* Key modifier bitmask passed in the 'mods' argument of fnv_reshade_overlay_key. */
#define FNV_RS_MOD_SHIFT 1
#define FNV_RS_MOD_CTRL 2
#define FNV_RS_MOD_ALT 4
#define FNV_RS_MOD_SUPER 8

/* One editable uniform variable (ReShade "preprocessor/technique variable").
 *
 * values/defaults hold up to 4 components (BOOL/INT/UINT are stored as floats;
 * the widget converts back to the uniform's type). Strings are UTF-8 and owned
 * by the host; the overlay only reads them during render. */
typedef struct FNVReShadeOverlayUniform {
    int index;                 /* Host-side handle passed back to callbacks. */
    const char *effect_file;   /* Owning .fx file, e.g. "ReShade/ shaders/Vibrance.fx". */
    const char *name;          /* Variable name, e.g. "Vignette_Radius". */
    const char *ui_label;      /* Human label ("ui_label" annotation); may be NULL. */
    const char *ui_category;   /* Grouping header ("ui_category"); may be NULL. */
    const char *ui_tooltip;    /* Hover help ("ui_tooltip"); may be NULL. */
    const char *ui_items;      /* Combo/radio items; NUL- or newline-delimited
                                  over ui_items_len bytes; may be NULL. */
    int ui_items_len;          /* Byte length of ui_items (0 if absent). */
    FNVReShadeUniformType type;
    FNVReShadeUIType ui_type;
    int components;            /* 1..4 */
    float ui_min;              /* Slider range (valid when has_range != 0). */
    float ui_max;
    float ui_step;
    int has_range;             /* Non-zero when ui_min/ui_max/ui_step are valid. */
    int hidden;                /* "hidden" annotation: skip in the UI. */
    float values[4];           /* Current component values. */
    float defaults[4];         /* Factory defaults (reset target). */
} FNVReShadeOverlayUniform;

/* One technique (rendering pass chain) of the loaded effect set. */
typedef struct FNVReShadeOverlayTechnique {
    int index;                 /* Host-side handle passed back to callbacks. */
    const char *name;          /* Technique name, e.g. "Vibrance". */
    const char *effect_file;   /* Owning .fx file. */
    const char *ui_label;      /* Human label; may be NULL (falls back to name). */
    const char *ui_tooltip;    /* Hover help; may be NULL. */
    int enabled;               /* Currently active in the render loop. */
    int pass_count;            /* Number of passes in the technique. */
    int uniform_offset;        /* Slice of the model's uniform array owned by
                                  this technique: [uniform_offset,
                                  uniform_offset + uniform_count). */
    int uniform_count;
    int has_error;             /* Non-zero when runtime compilation failed. */
    const char *error_summary; /* Short diagnostic; may be NULL. */
} FNVReShadeOverlayTechnique;

/* Scene depth status shown by the overlay's Depth tab.
 *
 * available == 0 means no depth buffer was captured for the current frame
 * (no active depth shader and no DisplayDepth preview). format_name is a
 * static or host-owned UTF-8 string, valid only during the render call. */
typedef struct FNVReShadeOverlayDepthInfo {
    int available;             /* Non-zero when a depth texture is bound this frame. */
    int width;
    int height;
    int sample_count;          /* 1 for single-sample depth, >1 for MSAA. */
    const char *format_name;   /* e.g. "Depth32Float"; may be NULL. */
    int preview_enabled;       /* DisplayDepth preview is on. */
    int reversed;              /* RESHADE_DEPTH_INPUT_IS_REVERSED. */
    int upside_down;           /* RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN. */
    int logarithmic;           /* RESHADE_DEPTH_INPUT_IS_LOGARITHMIC. */
    float far_plane;           /* RESHADE_DEPTH_LINEARIZATION_FAR_PLANE. */
} FNVReShadeOverlayDepthInfo;

/* Snapshot of the overlay state. The host rebuilds this each frame (or when
 * something changes) and hands it to fnv_reshade_overlay_render; the overlay
 * never mutates it and does not retain any pointers beyond the current frame. */
typedef struct FNVReShadeOverlayModel {
    /* Presets: "Off" is implicit and always first in the dropdown. */
    const char *const *preset_names; /* May be NULL when preset_count == 0. */
    int preset_count;
    int active_preset_index;         /* -1 == Off / no preset active. */
    const char *active_preset_name;  /* May be NULL; falls back to "Off". */
    int preset_dirty;                /* Unsaved edits: highlight Save. */
    int effects_enabled;             /* Global ReShade master switch. */
    float fps;
    float frame_time_ms;
    int render_width;
    int render_height;
    float startup_banner_alpha;      /* 0..1 fade for the hidden-mode banner. */
    const char *status_message;      /* One-line status; may be NULL. */

    const FNVReShadeOverlayTechnique *techniques;
    int technique_count;
    const FNVReShadeOverlayUniform *uniforms;
    int uniform_count;

    FNVReShadeOverlayDepthInfo depth; /* ABI v3: Depth tab state. */
} FNVReShadeOverlayModel;

/* Host callbacks invoked while the overlay UI is being built (on the render
 * thread, between ImGui::NewFrame() and ImGui::Render()). All pointers are the
 * host's user_data; all may be NULL when the host does not support an action. */
typedef struct FNVReShadeOverlayCallbacks {
    void *user_data;
    void (*on_toggle_effects)(void *user_data, int enabled);
    void (*on_toggle_technique)(void *user_data, int technique_index, int enabled);
    void (*on_move_technique)(void *user_data, int technique_index, int direction); /* -1 up, +1 down */
    void (*on_set_uniform)(void *user_data, int uniform_index, const float values[4], int components);
    void (*on_reset_uniform)(void *user_data, int uniform_index);
    void (*on_select_preset)(void *user_data, int preset_index); /* -1 == Off. */
    void (*on_save_preset)(void *user_data);
    void (*on_new_preset)(void *user_data, const char *name);
    void (*on_reload_shaders)(void *user_data);
    void (*on_close_overlay)(void *user_data);
    void (*on_set_depth_preview)(void *user_data, int enabled);                       /* ABI v3 */
    void (*on_set_depth_options)(void *user_data, int reversed, int upside_down,
                                 int logarithmic, float far_plane);                  /* ABI v3 */
} FNVReShadeOverlayCallbacks;

/* Initializes the overlay (creates the Dear ImGui context + Metal backend state
 * for the given device). Returns 1 on success, 0 on failure. Safe to call again
 * when already initialized (no-op) or with NULL (no-op). */
int fnv_reshade_overlay_init(void *mtl_device);

/* Tears the overlay down and releases the ImGui context and Metal resources. */
void fnv_reshade_overlay_shutdown(void);

/* Shows/hides the full overlay window. Callable from any thread. */
void fnv_reshade_overlay_set_visible(int visible);

/* Returns non-zero when the full overlay window is currently visible. */
int fnv_reshade_overlay_is_visible(void);

/* Input event feed. These may be called from the AppKit main thread; the events
 * are buffered and drained on the render thread just before ImGui::NewFrame().
 * All coordinates are in points, matching io.DisplaySize (not pixels). */
void fnv_reshade_overlay_mouse_move(float x, float y);
void fnv_reshade_overlay_mouse_button(int button, int down); /* button: 0 left, 1 right, 2 middle */
void fnv_reshade_overlay_mouse_scroll(float dx, float dy);
void fnv_reshade_overlay_key(int mac_keycode, int down, int mods); /* mods: FNV_RS_MOD_* bitmask */
void fnv_reshade_overlay_char(unsigned int codepoint);             /* UTF-32 code point */

/* Renders one frame of overlay UI into mtl_target_tex (an id<MTLTexture>) using
 * mtl_cmd_buf (an id<MTLCommandBuffer>). The overlay must have been initialized
 * (fnv_reshade_overlay_init) with a device; if mtl_device differs from the
 * initialized device the overlay re-initializes against the new one.
 *
 * When !visible and the startup banner has faded (model == NULL or
 * startup_banner_alpha <= 0.001) this returns without touching the GPU at all.
 *
 * display_w/display_h are the logical (point) size of the render target,
 * scale_factor maps points to pixels, dt_sec is the frame delta (clamped
 * internally), and model/cb describe the state and host callbacks for this
 * frame (either may be NULL for a banner-only/empty frame). */
void fnv_reshade_overlay_render(void *mtl_device, void *mtl_cmd_buf, void *mtl_target_tex,
                                float display_w, float display_h, float scale_factor,
                                float dt_sec, const FNVReShadeOverlayModel *model,
                                const FNVReShadeOverlayCallbacks *cb);

#ifdef __cplusplus
}
#endif
