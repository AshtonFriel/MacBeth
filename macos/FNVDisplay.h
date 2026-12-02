#pragma once
#include <stdint.h>

// Graphics upscaler, as fnv_graphics_configure takes it.
//   0 = Bilinear        the guest renders at the scaled size; the present stretches it.
//   1 = MetalFX Spatial the guest renders at the scaled size; MetalFX Spatial upscales it.
//   2 = MetalFX Temporal the guest sees the full native output size; only the scene is
//                        rendered at fnv_display_scale_percent() (mtld3d scene-only scale).
// FNV_UPSCALER=temporal|spatial|bilinear (or 2|1|0) overrides the configured value.
#define FNV_UPSCALER_BILINEAR 0
#define FNV_UPSCALER_SPATIAL 1
#define FNV_UPSCALER_TEMPORAL 2

void fnv_display_configure(unsigned native_width, unsigned native_height);
// Native output size, the render scale in percent (50..100, default 100) and the guest-visible
// size. The guest-visible size depends on the upscaler: scaled for 0/1, native for 2.
void fnv_display_configure_scaled(unsigned native_w, unsigned native_h, unsigned scale_pct);
unsigned fnv_display_scale_percent(void);
unsigned fnv_display_width(void);
unsigned fnv_display_height(void);
void fnv_display_client(unsigned width, unsigned height);
unsigned fnv_client_width(void);
unsigned fnv_client_height(void);
const char *fnv_display_adapter_description(void);
void fnv_display_set_refresh(int hz);
int fnv_display_refresh(void);
void fnv_display_set_max_fps(int fps);
int fnv_display_max_fps(void);
void fnv_display_set_vsync(int enabled);
int fnv_display_vsync(void);
// Re-derives the guest-visible size for the new upscaler, so either call order gives the same size.
void fnv_graphics_configure(int upscaler, int aa);
int fnv_graphics_upscaler(void);
void fnv_graphics_set_sharpness(int sharpness);
int fnv_graphics_sharpness(void);
