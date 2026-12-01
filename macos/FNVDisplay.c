#include "FNVDisplay.h"
#include <stdlib.h>
#include <string.h>
#include <strings.h>

// Configured on the main thread before the guest starts. Uses native desktop resolution
// (or scaled internal render resolution with MetalFX/bilinear upscale to output resolution).
static unsigned width = 1280, height = 720, client_width = 1280, client_height = 720;
static unsigned output_width = 0, output_height = 0;
static int display_refresh_hz = 60;
static int display_max_fps = 60;  // 0 = Unlocked, >0 = cap (60/80/90/120)
static int display_vsync = 1;     // 0 = Off, 1 = On
static int graphics_upscaler = 1; // 0 = Bilinear, 1 = MetalFX Spatial
static int graphics_aa = 0;       // 0 = Off, 1 = SMAA, 2 = FXAA
static int graphics_sharpness = 0; // 0 = Off, 1 = Light, 2 = Balanced, 3 = Strong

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

    unsigned rw = ((ow * scale_pct / 100u) / 2u) * 2u;
    unsigned rh = ((oh * scale_pct / 100u) / 2u) * 2u;
    if (rw < 640u) rw = 640u;
    if (rh < 480u) rh = 480u;
    if (rw > ow) rw = ow;
    if (rh > oh) rh = oh;

    width = client_width = rw;
    height = client_height = rh;
}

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

void fnv_graphics_configure(int upscaler, int aa) {
    graphics_upscaler = upscaler;
    graphics_aa = aa;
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
