#pragma once
#include <stdint.h>
#include "com.h"
#include "scene_camera.h"

int d3d9_mtld3d_active(void);

// Scene depth capture for host post-processing (ReShade DEPTH). Optional: older
// libmtld3d.dylib builds without the exports make both calls no-ops (NULL).
// set_depth_capture(1) makes the submit path snapshot the scene depth buffer;
// get_present_depth() returns the borrowed MTLTexture of the frame being
// presented, and is only non-NULL inside the phase-0 present hook.
void d3d9_mtld3d_set_depth_capture(int enabled);
void *d3d9_mtld3d_get_present_depth(void);

// Pre-HUD scene color capture for native MetalFX Frame Interpolator UI separation
// (MTLFXFrameInterpolator.uiTextureComposited = YES). Optional: older dylibs return NULL.
void d3d9_mtld3d_set_scene_color_capture(int enabled);
void *d3d9_mtld3d_get_present_scene_color(void);

// Live MetalFX Temporal scaler metadata for the frame currently being presented (Stage 3).
// Populated inside the phase-0 present hook when mtld3d ran MTLFXTemporalScaler on this frame.
typedef struct {
    void *scaler; // borrowed id<MTLFXTemporalScaler> (NULL when temporal did not run)
    uint32_t input_width;
    uint32_t input_height;
    uint32_t output_width;
    uint32_t output_height;
    float jitter_x;
    float jitter_y;
} Mtld3dPresentTemporalInfo;
int d3d9_mtld3d_get_present_temporal_info(Mtld3dPresentTemporalInfo *out);

// Temporal upscaling (MetalFX Temporal). Optional: supports_temporal() is 0 when the dylib lacks the
// temporal exports, and the other calls are then no-ops. set_temporal_config(NULL) restores the defaults.
// The scene camera is reported to libmtld3d through macbeth_scene_camera_query (scene_camera.h).
int d3d9_mtld3d_supports_temporal(void);
void d3d9_mtld3d_set_temporal_config(const Mtld3dTemporalConfig *cfg);
int d3d9_mtld3d_scene_cas_active(void);
void d3d9_mtld3d_create9(CPU *c);
void d3d9_mtld3d_create9_ex(CPU *c);

// d3dx9.c helpers routed when FNV_RENDERER=mtld3d
uint32_t d3d9_mtld3d_create_texture(uint32_t dev, int cube, uint32_t w, uint32_t h,
                                    uint32_t levels, uint32_t usage, uint32_t fmt, uint32_t pool);
uint32_t d3d9_mtld3d_texture_level_data(uint32_t tex, uint32_t face, uint32_t level,
                                        uint32_t *pitch, uint32_t *size);
void d3d9_mtld3d_texture_dirty(uint32_t tex);
int d3d9_mtld3d_surface_load(uint32_t s, const uint8_t *src, uint32_t src_pitch,
                             uint32_t w, uint32_t h);
int d3d9_mtld3d_load_surface_from_surface(uint32_t dst, uint32_t drect, uint32_t src,
                                          uint32_t srect, uint32_t filter, uint32_t caller);

// DXT encoder helpers exported from d3d9.c so the bridge and legacy backends share one encoder.
int d3d9_dxt_kind(uint32_t fmt);
void d3d9_compress_rgba_to_dxt(const uint8_t *rgba, uint32_t w, uint32_t h, uint32_t fmt,
                               uint8_t *dst_mem, uint32_t dst_pitch);
