#pragma once

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

// Free, native Apple frame generation for the 2x and 4x modes (LSFG modes 3 and 4).
//
// Uses VideoToolbox's low-latency frame interpolator on the Neural Engine (2x or 4x) and, when
// that is not available or cannot keep up, MetalFX's frame interpolator fed by the Media Engine's
// motion estimation (2x). macOS 26.0+ only; on anything older fnv_apple_fg_is_available() returns
// NO and the caller keeps using the legacy Apple Vision 2x path.
//
// Both engines need a pair of already-rendered frames, so the pipeline holds one frame: at the
// present of frame N it shows the image(s) generated for the pair (N-2, N-1) and then the real
// frame N-1, while the pair (N-1, N) is generated in the background.

#ifdef __OBJC__
typedef enum {
    // The engine is not presenting this frame: the caller presents the current frame itself.
    FNVAppleFGInactive = 0,
    // The first generated frame has been drawn into the drawable. Present any extra generated
    // frames (0..extraGenCount-1) via fnv_apple_fg_encode_extra(), call fnv_apple_fg_finish_extras(),
    // and then present `realTex`.
    FNVAppleFGGenerated = 1,
    // No generated frame this time; `realTex` is the real frame the caller has to present now.
    FNVAppleFGReal = 2,
} FNVAppleFGStatus;

typedef struct {
    FNVAppleFGStatus status;
    // The real frame that follows the generated one(s) (Generated) or that has to be presented now
    // (Real). Owned by the engine and valid until the next call.
    __unsafe_unretained id<MTLTexture> realTex;
    // Number of additional generated frames waiting for phase 1 (0 for 2x, up to 2 for 4x).
    int extraGenCount;
} FNVAppleFGOutput;

// YES when the native engines can be used on this device and macOS. Result is cached.
BOOL fnv_apple_fg_is_available(id<MTLDevice> dev);

// Sets the target frame multiplier (2 or 4, default 2). Only the Neural Engine produces 4x;
// MetalFX always falls back to 2x if the Neural Engine is unavailable.
void fnv_apple_fg_set_multiplier(int multiplier);

// When non-zero (mode 5: MetalFX Camera), prefer MetalFX Frame Interpolator over the Neural Engine
// unless overridden by FNV_APPLE_FG_ENGINE.
void fnv_apple_fg_set_prefer_metalfx(int prefer);

// Optional per-frame 3D scene data for MetalFX Frame Interpolator: real scene depth + NiCamera
// basis/frustum so motion vectors are computed analytically on the GPU instead of via optical flow.
typedef struct {
    __unsafe_unretained id<MTLTexture> depthTex; // Depth32Float or Depth32Float_Stencil8 (sampleCount == 1)
    __unsafe_unretained id<MTLTexture> sceneColorTex; // Optional clean 3D scene color before HUD (from mtld3d)
    __unsafe_unretained id<MTLTexture> rawBackbufTex; // Pre-postprocess BackBuffer (scene + HUD, same size as sceneColorTex)
    __unsafe_unretained id temporalScaler; // Optional id<MTLFXFrameInterpolatableScaler> (MTLFXTemporalScaler from mtld3d)
    uint32_t temporalInputW;
    uint32_t temporalInputH;
    float jitterX;
    float jitterY;
    int hasCamera;
    double pos[3]; // camera world position
    float cam[15]; // dir (0..3), up (3..6), right (6..9), frustum l,r,t,b,n,f (9..15)
} FNVAppleFGSceneData;

// Encodes the presentation of one captured frame. `cmd` is the game's command buffer (not yet
// committed); `drawableTex` is the texture the first generated frame is to be drawn into.
// Must be called from the same thread for every frame, before `cmd` is committed.
FNVAppleFGOutput fnv_apple_fg_present(id<MTLDevice> dev,
                                      id<MTLCommandBuffer> cmd,
                                      id<MTLTexture> currTex,
                                      id<MTLTexture> drawableTex,
                                      double frameIntervalSec);

// Same as fnv_apple_fg_present(), with optional scene depth + camera data for analytical motion
// vectors in MetalFX Frame Interpolator. Pass NULL for `scene` to use optical flow only.
FNVAppleFGOutput fnv_apple_fg_present_with_scene(id<MTLDevice> dev,
                                                 id<MTLCommandBuffer> cmd,
                                                 id<MTLTexture> currTex,
                                                 id<MTLTexture> drawableTex,
                                                 double frameIntervalSec,
                                                 const FNVAppleFGSceneData *scene);

// Encodes an additional generated frame (`extraIndex` in 0 .. extraGenCount - 1) for 4x mode
// into `drawableTex` on `cmd`. Releases that frame's output slot when `cmd` completes.
BOOL fnv_apple_fg_encode_extra(id<MTLCommandBuffer> cmd,
                               int extraIndex,
                               id<MTLTexture> drawableTex);

// Releases any unconsumed extra generated frames and unpins their ring slots.
// Call after presenting the extra frames in phase 1 (even if some drawables were skipped).
void fnv_apple_fg_finish_extras(void);
#endif

// Drops all state and resources. Safe to call at any time from the present thread.
void fnv_apple_fg_reset(void);

// One-line description of the engine in use, for the launcher's log.
const char *fnv_apple_fg_status(void);

#ifdef __cplusplus
}
#endif
