#pragma once

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

// mode:
//   0 = Off
//   1 = LSFG 3.1 2x (Performance)
//   2 = LSFG 3.1 2x (Quality)
//   3 = Apple Frame Gen 2x (Free). macOS 26+: Neural Engine via VideoToolbox, falling back to
//       MetalFX + the Media Engine, and to VNGenerateOpticalFlowRequest below macOS 26.
//   4 = Apple Frame Gen 4x (Free). macOS 26+: Neural Engine 4x (3 generated frames per pair),
//       falling back to 2x if the Neural Engine is unavailable.
//   5 = Apple Frame Gen 2x (MetalFX Camera). macOS 26+: MetalFX Frame Interpolator fed directly
//       by real scene depth + NiCamera reprojected motion vectors (falls back to Media Engine
//       optical flow on menus/loading/games without a camera hook).
void fnv_lsfg_set_mode(int mode);
int fnv_lsfg_mode(void);
void fnv_lsfg_set_dll_path(const char *path);
const char *fnv_lsfg_find_dll(void);
int fnv_lsfg_is_bridge_available(void);
void fnv_lsfg_reset(void);

#ifdef __OBJC__
// Encodes one real frame into the active frame generator (LSFG 3.1 or Apple Vision) on `cmd`.
// Returns the generated intermediate texture (t = 0.5) if ready, or nil while
// pipelines are initializing / history is warming up / generator is unavailable.
id<MTLTexture> fnv_lsfg_encode(id<MTLDevice> dev,
                               id<MTLCommandBuffer> cmd,
                               id<MTLTexture> currTex);
#endif

#ifdef __cplusplus
}
#endif
