#include "FNVDisplay.h"
#include <stdlib.h>
#include <string.h>
#include <strings.h>

// Configured on the main thread before the guest starts. Uses native desktop resolution
// (or scaled internal render resolution with MetalFX/bilinear upscale to output resolution).
// The guest-visible size is re-derived by apply_render_size() whenever the scale or upscaler changes.
static unsigned width = 1280, height = 720, client_width = 1280, client_height = 720;
static unsigned output_width = 0, output_height = 0;
static unsigned scale_percent = 100u; // requested render scale, 50..100
static int display_refresh_hz = 60;
static int display_max_fps = 60;  // 0 = Unlocked, >0 = cap (60/80/90/120)
static int display_vsync = 1;     // 0 = Off, 1 = On
static int graphics_upscaler = FNV_UPSCALER_SPATIAL;
static int graphics_aa = 0;       // 0 = Off, 1 = SMAA, 2 = FXAA
static int graphics_sharpness = 0; // 0 = Off, 1 = Light, 2 = Balanced, 3 = Strong

// The guest-visible size for the current scale and upscaler. Bilinear and Spatial render the
// guest at the scaled size and upscale it. Temporal keeps the guest at the native output size and
// renders only the scene at the scale (mtld3d scene-only scale), so the HUD and the back buffer stay native.
static void apply_render_size(void) {
    if (!output_width || !output_height) return;
    unsigned rw = output_width, rh = output_height;
    if (graphics_upscaler != FNV_UPSCALER_TEMPORAL && scale_percent < 100u) {
        rw = ((output_width * scale_percent / 100u) / 2u) * 2u;
        rh = ((output_height * scale_percent / 100u) / 2u) * 2u;
        if (rw < 640u) rw = 640u;
        if (rh < 480u) rh = 480u;
        if (rw > output_width) rw = output_width;
        if (rh > output_height) rh = output_height;
    }
    width = client_width = rw;
    height = client_height = rh;
}

void fnv_display_configure_scaled(unsigned native_w, unsigned native_h, unsigned scale_pct) {
    if (!native_w || !native_h) return;
    unsigned ow = (native_w / 2u) * 2u;
    unsigned oh = (native_h / 2u) * 2u;
    if (ow < 640u) ow = 640u;
    if (oh < 480u) oh = 480u;
    output_width = ow;
    output_height = oh;

    if (scale_pct == 0u) scale_pct = 100u;
    if (scale_pct < 50u) scale_pct = 50u;
    if (scale_pct > 100u) scale_pct = 100u;
    scale_percent = scale_pct;

    apply_render_size();
}

unsigned fnv_display_scale_percent(void) { return scale_percent; }

void fnv_display_configure(unsigned nw, unsigned nh) {
    fnv_display_configure_scaled(nw, nh, 100u);
}

unsigned fnv_display_width(void) { return width; }
unsigned fnv_display_height(void) { return height; }
unsigned fnv_output_width(void) { return output_width; }
unsigned fnv_output_height(void) { return output_height; }

void fnv_display_client(unsigned w, unsigned h) {
    if (w && h) {
        client_width = w;
        client_height = h;
    }
}

unsigned fnv_client_width(void) { return client_width; }
unsigned fnv_client_height(void) { return client_height; }

void fnv_display_set_refresh(int hz) { if (hz > 0) display_refresh_hz = hz; }
int fnv_display_refresh(void) { return display_refresh_hz; }

void fnv_display_set_max_fps(int fps) {
    if (fps < 0) fps = 0;
    display_max_fps = fps;
}
int fnv_display_max_fps(void) {
    const char *env = getenv("FNV_MAX_FPS");
    if (env && env[0]) {
        int v = atoi(env);
        // Launcher caps are 0 (Unlocked), 60, 80 (ProMotion), 90 and 120; any positive override wins.
        return v > 0 ? v : 0;
    }
    if (getenv("FNV_NOVSYNC")) return 0;
    return display_max_fps;
}

void fnv_display_set_vsync(int enabled) { display_vsync = enabled ? 1 : 0; }
int fnv_display_vsync(void) {
    if (getenv("FNV_NOVSYNC")) return 0;
    return display_vsync;
}

// FNV_UPSCALER overrides the configured upscaler: temporal|spatial|bilinear, or 2|1|0.
// Unrecognized values are ignored.
static int upscaler_from_env(int configured) {
    const char *env = getenv("FNV_UPSCALER");
    if (!env || !env[0]) return configured;
    if (!strcasecmp(env, "temporal") || !strcmp(env, "2")) return FNV_UPSCALER_TEMPORAL;
    if (!strcasecmp(env, "spatial") || !strcmp(env, "1")) return FNV_UPSCALER_SPATIAL;
    if (!strcasecmp(env, "bilinear") || !strcmp(env, "0")) return FNV_UPSCALER_BILINEAR;
    return configured;
}

void fnv_graphics_configure(int upscaler, int aa) {
    int chosen = upscaler_from_env(upscaler);
    if (chosen < FNV_UPSCALER_BILINEAR || chosen > FNV_UPSCALER_TEMPORAL) chosen = FNV_UPSCALER_SPATIAL;
    graphics_upscaler = chosen;
    graphics_aa = aa;
    apply_render_size();
}
int fnv_graphics_upscaler(void) { return graphics_upscaler; }
int fnv_graphics_aa(void) { return graphics_aa; }

void fnv_graphics_set_sharpness(int sharpness) {
    if (sharpness < 0) sharpness = 0;
    if (sharpness > 3) sharpness = 3;
    graphics_sharpness = sharpness;
}

int fnv_graphics_sharpness(void) {
    const char *env = getenv("FNV_SHARPNESS");
    if (!env || !env[0]) env = getenv("SKYRIM_SHARPNESS");
    if (env && env[0]) {
        if (!strcasecmp(env, "off") || !strcasecmp(env, "none") || !strcmp(env, "0")) return 0;
        if (!strcasecmp(env, "light") || !strcmp(env, "1")) return 1;
        if (!strcasecmp(env, "balanced") || !strcmp(env, "2")) return 2;
        if (!strcasecmp(env, "strong") || !strcmp(env, "3")) return 3;
    }
    return graphics_sharpness;
}

// Keep the established guest adapter identity stable. Startup compares it with
// sD3DDevice before deciding whether to tear down workers and invoke the launcher.
const char *fnv_display_adapter_description(void) { return "NVIDIA GeForce GTX 580"; }
