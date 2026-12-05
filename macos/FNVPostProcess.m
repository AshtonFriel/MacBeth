// Shared Metal post-processing present hook for mtld3d (Stage 4):
// SMAA 1x, FXAA, MetalFX Spatial upscaling, LSFG 3.1 frame generation, and FNV_RECORD.
// Keeps all product post-processing inside this repo while mtld3d carries
// only a tiny optional C present callback.
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "FNVAppleFG.h"
#include "FNVDisplay.h"
#include "FNVLSFG.h"
#include "FNVPostProcess.h"

extern int fnv_display_refresh(void);
extern int fnv_display_vsync(void) __attribute__((weak));
extern int fnv_display_max_fps(void) __attribute__((weak));
extern unsigned fnv_display_scale_percent(void) __attribute__((weak));
extern int fnv_graphics_upscaler(void);
extern int fnv_graphics_aa(void);
extern int fnv_graphics_sharpness(void) __attribute__((weak));
extern int d3d9_mtld3d_scene_cas_active(void) __attribute__((weak));

// Native ReShade runtime (Stage R1B / R2B). Weak so probe builds, which do not
// link macos/FNVReShade.m, keep working unchanged.
extern void fnv_reshade_reset(void) __attribute__((weak));
extern int fnv_reshade_is_enabled(void) __attribute__((weak));
extern int fnv_reshade_effects_toggled(void) __attribute__((weak));
extern void *fnv_reshade_apply(void *device, void *cmd_buf, void *source_tex, double dt_seconds) __attribute__((weak));
extern int fnv_reshade_overlay_is_visible(void) __attribute__((weak));
extern int fnv_reshade_overlay_wants_present(void) __attribute__((weak));
extern void fnv_reshade_draw_overlay(void *device, void *cmd_buf, void *target_tex,
                                     float display_w, float display_h, float scale_factor, float dt_sec) __attribute__((weak));

// Scene depth (Stage R3B): mtld3d captures the scene depth on request; ReShade
// binds it to DEPTH textures and drives the DisplayDepth preview. Weak: older
// libmtld3d.dylib builds and ABI < 3 bridges lack these entry points.
extern void d3d9_mtld3d_set_depth_capture(int enabled) __attribute__((weak));
extern void *d3d9_mtld3d_get_present_depth(void) __attribute__((weak));
extern void d3d9_mtld3d_set_scene_color_capture(int enabled) __attribute__((weak));
extern void *d3d9_mtld3d_get_present_scene_color(void) __attribute__((weak));
typedef struct {
    void *scaler;
    uint32_t input_width;
    uint32_t input_height;
    uint32_t output_width;
    uint32_t output_height;
    float jitter_x;
    float jitter_y;
} PPPresentTemporalInfo;
extern int d3d9_mtld3d_get_present_temporal_info(PPPresentTemporalInfo *out) __attribute__((weak));
extern int fnv_reshade_needs_depth(void) __attribute__((weak));
extern int fnv_reshade_depth_preview(void) __attribute__((weak));
extern void *fnv_reshade_apply_with_depth(void *device, void *cmd_buf, void *source_tex, void *depth_tex,
                                          double dt_seconds) __attribute__((weak));

// Scene camera snapshots for Apple Frame Gen MetalFX Camera mode (Stage 1).
// Mirrors Mtld3dSceneCamera layout in upstream/recomp/host/scene_camera.h; weak so probe builds link.
typedef struct {
    float view_proj[16];
    double pos[3];
    float cam[15];
    uint32_t has_vp;
    uint32_t has_cam;
    uint32_t scene_w;
    uint32_t scene_h;
} PPSceneCamera;
extern int macbeth_scene_camera_supported(void) __attribute__((weak));
extern int macbeth_scene_camera_consume_present(PPSceneCamera *out) __attribute__((weak));

// ---- Per-device cached pipelines & render targets (presenter thread only) ----------------------
static id<MTLDevice> pp_dev;
static id<MTLRenderPipelineState> pp_blit_pso;
static id<MTLSamplerState> pp_nearest_samp, pp_linear_samp;

static id<MTLRenderPipelineState> pp_smaa_edge_pso, pp_smaa_weight_pso, pp_smaa_blend_pso;
static id<MTLTexture> pp_smaa_edges, pp_smaa_weights, pp_smaa_out;
static int pp_smaa_failed;

static id<MTLRenderPipelineState> pp_fxaa_pso;
static id<MTLTexture> pp_fxaa_out;
static int pp_fxaa_failed;

static id<MTLRenderPipelineState> pp_cas_pso;
static id<MTLTexture> pp_cas_out;
static id<MTLFunction> pp_cas_vs_fn, pp_cas_fs_fn;
static id<MTLRenderPipelineState> pp_cas_direct_pso;   // CAS straight into the drawable
static MTLPixelFormat pp_cas_direct_fmt;
static int pp_cas_failed;

static id<MTLFXSpatialScaler> pp_mfx_scaler;
static id<MTLTexture> pp_mfx_out;
static NSUInteger pp_mfx_in_w, pp_mfx_in_h, pp_mfx_out_w, pp_mfx_out_h;
static MTLPixelFormat pp_mfx_in_fmt;

// Stashed across phase 0 -> phase 1 when Frame Generation presents extra drawable(s)
static id<MTLTexture> pp_lsfg_real_tex;
static id<MTLTexture> pp_lsfg_real_copy;
static int pp_lsfg_extra_count;
static double pp_lsfg_second_min_dur;
static uint64_t pp_lsfg_last_ns;
static double pp_lsfg_ema_dt = 1.0 / 30.0;
static int pp_logged_active;
static uint64_t pp_reshade_last_ns;
static uint64_t pp_overlay_last_ns;
// Last scene depth / pre-HUD scene color capture state sent to mtld3d (-1: not sent since device changed).
static int pp_depth_capture_sent = -1;
static int pp_scene_color_capture_sent = -1;

static void pp_reset_device(id<MTLDevice> dev) {
    if (pp_dev == dev) return;
    pp_dev = dev;
    pp_depth_capture_sent = -1;
    pp_scene_color_capture_sent = -1;
    if (d3d9_mtld3d_set_depth_capture) d3d9_mtld3d_set_depth_capture(0);
    if (d3d9_mtld3d_set_scene_color_capture) d3d9_mtld3d_set_scene_color_capture(0);
    pp_blit_pso = nil;
    pp_nearest_samp = nil;
    pp_linear_samp = nil;
    pp_smaa_edge_pso = nil; pp_smaa_weight_pso = nil; pp_smaa_blend_pso = nil;
    pp_smaa_edges = nil; pp_smaa_weights = nil; pp_smaa_out = nil;
    pp_smaa_failed = 0;
    pp_fxaa_pso = nil; pp_fxaa_out = nil; pp_fxaa_failed = 0;
    pp_cas_pso = nil; pp_cas_out = nil; pp_cas_failed = 0;
    pp_cas_vs_fn = nil; pp_cas_fs_fn = nil; pp_cas_direct_pso = nil; pp_cas_direct_fmt = MTLPixelFormatInvalid;
    pp_mfx_scaler = nil; pp_mfx_out = nil;
    pp_mfx_in_w = pp_mfx_in_h = pp_mfx_out_w = pp_mfx_out_h = 0;
    pp_lsfg_real_tex = nil;
    pp_lsfg_real_copy = nil;
    pp_lsfg_last_ns = 0;
    fnv_lsfg_reset();
    fnv_apple_fg_reset();
    if (fnv_reshade_reset) fnv_reshade_reset();
}

static id<MTLTexture> pp_make_rt(id<MTLDevice> dev, MTLPixelFormat pf, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                                                  width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:td];
}

// ---- GPU timing for the [perf] line ------------------------------------------------------------
// mtld3d draws the scene in command buffers of its own; the one it hands to the present hook
// holds only the final copy (1.35 ms measured where the Metal HUD showed 12-28 ms). So every
// command buffer of the device's concrete class is timed: its -commit is wrapped once to add a
// completion handler first. The handlers merge the [GPUStartTime, GPUEndTime] intervals, so
// buffers that overlap on the GPU are not counted twice. Frame Gen's own buffers are also
// summed separately (fnv_perf_track_gpu). MACBETH_PERF_GPU=0 leaves -commit untouched.
#include <objc/runtime.h>
#include <os/lock.h>
#include <stdatomic.h>
static os_unfair_lock pp_gpu_lock = OS_UNFAIR_LOCK_INIT;
static double pp_gpu_covered_until;          // end of the merged GPU interval so far (seconds)
static uint64_t pp_gpu_busy_ns, pp_gpu_busy_n;
static _Atomic uint64_t pp_fg_gpu_ns, pp_fg_gpu_n;
static _Atomic(IMP) pp_commit_orig;
static int pp_gpu_hook_state;                // 0 not tried, 1 installed, -1 off or failed

static void pp_commit_timed(id self, SEL _cmd) {
    [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> b) {
        if (b.status != MTLCommandBufferStatusCompleted) return;
        double start = b.GPUStartTime, end = b.GPUEndTime;
        if (!(end > start) || end - start > 1.0) return;
        os_unfair_lock_lock(&pp_gpu_lock);
        if (start < pp_gpu_covered_until) start = pp_gpu_covered_until;
        if (end > start) {
            pp_gpu_busy_ns += (uint64_t)((end - start) * 1e9);
            pp_gpu_covered_until = end;
        }
        pp_gpu_busy_n++;
        os_unfair_lock_unlock(&pp_gpu_lock);
    }];
    IMP orig = atomic_load(&pp_commit_orig);
    ((void (*)(id, SEL))orig)(self, _cmd);
}

// Called from the present hook (one thread) with a live command buffer of the device's class.
static void pp_gpu_timing_install(id<MTLCommandBuffer> cb) {
    if (pp_gpu_hook_state) return;
    pp_gpu_hook_state = -1;
    const char *e = getenv("MACBETH_PERF_GPU");
    if (e && e[0] == '0') return;
    Method m = class_getInstanceMethod(object_getClass(cb), @selector(commit));
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if (!orig || orig == (IMP)pp_commit_timed) return;
    atomic_store(&pp_commit_orig, orig);      // before the swap: another thread may commit meanwhile
    method_setImplementation(m, (IMP)pp_commit_timed);
    pp_gpu_hook_state = 1;
    fprintf(stderr, "[mtld3d-pp] GPU timing on every %s commit\n", class_getName(object_getClass(cb)));
}

// Frame Gen's own command buffers (kind 1); other kinds are covered by the commit wrapper.
void fnv_perf_track_gpu(void *cb_p, int kind) {
    if (!cb_p || kind != 1) return;
    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)cb_p;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        if (b.status != MTLCommandBufferStatusCompleted) return;
        double dt = b.GPUEndTime - b.GPUStartTime;
        if (dt > 0.0 && dt < 1.0) {
            atomic_fetch_add_explicit(&pp_fg_gpu_ns, (uint64_t)(dt * 1e9), memory_order_relaxed);
            atomic_fetch_add_explicit(&pp_fg_gpu_n, 1, memory_order_relaxed);
        }
    }];
}
// [0]: merged GPU busy time of all command buffers and their count; [1]: Frame Gen's.
void fnv_perf_take_gpu(uint64_t ns[2], uint64_t n[2]) {
    os_unfair_lock_lock(&pp_gpu_lock);
    ns[0] = pp_gpu_busy_ns; n[0] = pp_gpu_busy_n;
    pp_gpu_busy_ns = 0; pp_gpu_busy_n = 0;
    os_unfair_lock_unlock(&pp_gpu_lock);
    ns[1] = atomic_exchange_explicit(&pp_fg_gpu_ns, 0, memory_order_relaxed);
    n[1] = atomic_exchange_explicit(&pp_fg_gpu_n, 0, memory_order_relaxed);
}

static int pp_ensure_common(id<MTLDevice> dev, MTLPixelFormat dstFmt) {
    if (!pp_nearest_samp) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
        pp_nearest_samp = [dev newSamplerStateWithDescriptor:sd];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
        pp_linear_samp = [dev newSamplerStateWithDescriptor:sd];
    }
    if (pp_blit_pso) return 1;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct BV { float4 p [[position]]; float2 uv; };\n"
        "vertex BV pp_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  BV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "fragment float4 pp_blit_fs(BV v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
        "  return t.sample(s, v.uv);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[mtld3d-pp] blit shader error: %s\n", err.localizedDescription.UTF8String);
        return 0;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"pp_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"pp_blit_fs"];
    d.colorAttachments[0].pixelFormat = dstFmt;
    pp_blit_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_blit_pso) {
        fprintf(stderr, "[mtld3d-pp] blit PSO error: %s\n", err.localizedDescription.UTF8String);
        return 0;
    }
    return 1;
}

static void pp_blit(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst, int linear) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    if (!e) return;
    [e setRenderPipelineState:pp_blit_pso];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentSamplerState:(linear ? pp_linear_samp : pp_nearest_samp) atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// ---- Recorder (FNV_RECORD=<file.mov>, FNV_RECORD_SIZE=WxH) ------------------------------------
static AVAssetWriter *pp_rec_writer;
static AVAssetWriterInput *pp_rec_input;
static AVAssetWriterInputPixelBufferAdaptor *pp_rec_adaptor;
static CVMetalTextureCacheRef pp_rec_cache;
static dispatch_queue_t pp_rec_q;
static uint64_t pp_rec_t0, pp_rec_frames, pp_rec_dropped;
static int pp_rec_w, pp_rec_h, pp_rec_on, pp_rec_tried;

static void pp_rec_finish(void) {
    if (!pp_rec_on) return;
    pp_rec_on = 0;
    dispatch_sync(pp_rec_q, ^{});
    [pp_rec_input markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [pp_rec_writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    fprintf(stderr, "[rec] finished %s: %llu frames, %llu dropped, status %ld\n",
            pp_rec_writer.outputURL.path.UTF8String,
            (unsigned long long)pp_rec_frames, (unsigned long long)pp_rec_dropped,
            (long)pp_rec_writer.status);
}

static void pp_rec_init(id<MTLDevice> dev) {
    if (pp_rec_tried) return;
    pp_rec_tried = 1;
    const char *path = getenv("FNV_RECORD");
    if (!path || !path[0]) return;
    pp_rec_w = 1920; pp_rec_h = 1080;
    const char *sz = getenv("FNV_RECORD_SIZE");
    if (sz) sscanf(sz, "%dx%d", &pp_rec_w, &pp_rec_h);
    NSURL *url = [NSURL fileURLWithPath:@(path)];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    NSError *err = nil;
    pp_rec_writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeQuickTimeMovie error:&err];
    if (!pp_rec_writer) { fprintf(stderr, "[rec] %s\n", err.localizedDescription.UTF8String); return; }
    pp_rec_writer.movieFragmentInterval = CMTimeMake(5, 1);
    NSDictionary *vs = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(pp_rec_w),
        AVVideoHeightKey: @(pp_rec_h),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(16000000),
            AVVideoExpectedSourceFrameRateKey: @60,
            AVVideoMaxKeyFrameIntervalKey: @120,
        },
    };
    pp_rec_input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vs];
    pp_rec_input.expectsMediaDataInRealTime = YES;
    pp_rec_adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:pp_rec_input
        sourcePixelBufferAttributes:@{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(pp_rec_w),
            (id)kCVPixelBufferHeightKey: @(pp_rec_h),
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        }];
    [pp_rec_writer addInput:pp_rec_input];
    if (![pp_rec_writer startWriting]) {
        fprintf(stderr, "[rec] startWriting: %s\n", pp_rec_writer.error.localizedDescription.UTF8String);
        return;
    }
    [pp_rec_writer startSessionAtSourceTime:kCMTimeZero];
    CVMetalTextureCacheCreate(NULL, NULL, dev, NULL, &pp_rec_cache);
    pp_rec_q = dispatch_queue_create("fnv.mtld3d.rec", DISPATCH_QUEUE_SERIAL);
    pp_rec_on = 1;
    atexit(pp_rec_finish);
    fprintf(stderr, "[rec] recording %dx%d to %s (mtld3d)\n", pp_rec_w, pp_rec_h, path);
}

static void pp_rec_frame(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src) {
    if (!pp_rec_tried) pp_rec_init(dev);
    if (!pp_rec_on || !src || src.sampleCount > 1) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!pp_rec_t0) pp_rec_t0 = now;
    if (!pp_rec_input.readyForMoreMediaData || !pp_rec_adaptor.pixelBufferPool) { pp_rec_dropped++; return; }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, pp_rec_adaptor.pixelBufferPool, &pb) != kCVReturnSuccess) {
        pp_rec_dropped++; return;
    }
    CVMetalTextureRef mt = NULL;
    CVMetalTextureCacheCreateTextureFromImage(NULL, pp_rec_cache, pb, NULL, MTLPixelFormatBGRA8Unorm,
                                              (size_t)pp_rec_w, (size_t)pp_rec_h, 0, &mt);
    id<MTLTexture> dst = mt ? CVMetalTextureGetTexture(mt) : nil;
    if (!dst) { if (mt) CFRelease(mt); CVPixelBufferRelease(pb); pp_rec_dropped++; return; }
    pp_blit(cb, src, dst, 1);
    CMTime t = CMTimeMake((int64_t)((now - pp_rec_t0) / 1000), 1000000);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        (void)b;
        dispatch_async(pp_rec_q, ^{
            if (pp_rec_on && pp_rec_input.readyForMoreMediaData &&
                [pp_rec_adaptor appendPixelBuffer:pb withPresentationTime:t]) pp_rec_frames++;
            else pp_rec_dropped++;
            CFRelease(mt); CVPixelBufferRelease(pb);
        });
    }];
}

// ---- SMAA 1x -----------------------------------------------------------------------------------
static int pp_smaa_ensure(id<MTLDevice> dev) {
    if (pp_smaa_failed) return 0;
    if (pp_smaa_edge_pso) return 1;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct SV { float4 p [[position]]; float2 uv; };\n"
        "vertex SV smaa_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  SV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "static inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }\n"
        "static inline float edge_delta(float3 a, float3 b) {\n"
        "  float3 d = abs(a - b);\n"
        "  return max(abs(luma(a) - luma(b)), 0.5 * max(d.r, max(d.g, d.b)));\n"
        "}\n"
        "fragment float2 smaa_edge_fs(SV v [[stage_in]], texture2d<float> col [[texture(0)]], sampler sN [[sampler(0)]]) {\n"
        "  float2 px = 1.0 / float2(col.get_width(), col.get_height());\n"
        "  float3 c = col.sample(sN, v.uv).rgb;\n"
        "  float3 cL = col.sample(sN, v.uv + float2(-px.x, 0.0)).rgb;\n"
        "  float3 cT = col.sample(sN, v.uv + float2(0.0, -px.y)).rgb;\n"
        "  float dL = edge_delta(c, cL);\n"
        "  float dT = edge_delta(c, cT);\n"
        "  if (dL < 0.08 && dT < 0.08) return float2(0.0);\n"
        "  float3 cR = col.sample(sN, v.uv + float2(px.x, 0.0)).rgb;\n"
        "  float3 cB = col.sample(sN, v.uv + float2(0.0, px.y)).rgb;\n"
        "  float3 cLL = col.sample(sN, v.uv + float2(-2.0 * px.x, 0.0)).rgb;\n"
        "  float3 cTT = col.sample(sN, v.uv + float2(0.0, -2.0 * px.y)).rgb;\n"
        "  float dR = edge_delta(c, cR), dB = edge_delta(c, cB);\n"
        "  float dLL = edge_delta(cL, cLL), dTT = edge_delta(cT, cTT);\n"
        "  float maxCross = max(max(dL, dR), max(dT, dB));\n"
        "  float eH = (dT >= 0.08 && dT >= 0.5 * max(maxCross, dTT)) ? 1.0 : 0.0;\n"
        "  float eV = (dL >= 0.08 && dL >= 0.5 * max(maxCross, dLL)) ? 1.0 : 0.0;\n"
        "  return float2(eH, eV);\n"
        "}\n"
        "fragment float4 smaa_weight_fs(SV v [[stage_in]], texture2d<float> edges [[texture(0)]], sampler sN [[sampler(0)]]) {\n"
        "  float2 px = 1.0 / float2(edges.get_width(), edges.get_height());\n"
        "  float2 e = edges.sample(sN, v.uv).rg;\n"
        "  float4 w = float4(0.0);\n"
        "  if (e.r > 0.5) {\n"
        "    float d1 = 0.0, d2 = 0.0;\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(-float(k) * px.x, 0.0)).r <= 0.5) break;\n"
        "      d1 += 1.0;\n"
        "    }\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(float(k) * px.x, 0.0)).r <= 0.5) break;\n"
        "      d2 += 1.0;\n"
        "    }\n"
        "    float cTL = edges.sample(sN, v.uv + float2(-d1 * px.x, -px.y)).g;\n"
        "    float cBL = edges.sample(sN, v.uv + float2(-d1 * px.x, 0.0)).g;\n"
        "    float cTR = edges.sample(sN, v.uv + float2((d2 + 1.0) * px.x, -px.y)).g;\n"
        "    float cBR = edges.sample(sN, v.uv + float2((d2 + 1.0) * px.x, 0.0)).g;\n"
        "    float y1 = (cBL > 0.5 && cTL < 0.5) ? 0.5 : ((cTL > 0.5 && cBL < 0.5) ? -0.5 : 0.0);\n"
        "    float y2 = (cBR > 0.5 && cTR < 0.5) ? 0.5 : ((cTR > 0.5 && cBR < 0.5) ? -0.5 : 0.0);\n"
        "    float len = d1 + d2 + 1.0;\n"
        "    float y = mix(y1, y2, (d1 + 0.5) / len);\n"
        "    if (y1 * y2 > 0.0) y *= 0.25;\n"
        "    w.r = max(y, 0.0); w.g = max(-y, 0.0);\n"
        "  }\n"
        "  if (e.g > 0.5) {\n"
        "    float d1 = 0.0, d2 = 0.0;\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(0.0, -float(k) * px.y)).g <= 0.5) break;\n"
        "      d1 += 1.0;\n"
        "    }\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(0.0, float(k) * px.y)).g <= 0.5) break;\n"
        "      d2 += 1.0;\n"
        "    }\n"
        "    float cLT = edges.sample(sN, v.uv + float2(-px.x, -d1 * px.y)).r;\n"
        "    float cRT = edges.sample(sN, v.uv + float2(0.0, -d1 * px.y)).r;\n"
        "    float cLB = edges.sample(sN, v.uv + float2(-px.x, (d2 + 1.0) * px.y)).r;\n"
        "    float cRB = edges.sample(sN, v.uv + float2(0.0, (d2 + 1.0) * px.y)).r;\n"
        "    float x1 = (cRT > 0.5 && cLT < 0.5) ? 0.5 : ((cLT > 0.5 && cRT < 0.5) ? -0.5 : 0.0);\n"
        "    float x2 = (cRB > 0.5 && cLB < 0.5) ? 0.5 : ((cLB > 0.5 && cRB < 0.5) ? -0.5 : 0.0);\n"
        "    float len = d1 + d2 + 1.0;\n"
        "    float x = mix(x1, x2, (d1 + 0.5) / len);\n"
        "    if (x1 * x2 > 0.0) x *= 0.25;\n"
        "    w.b = max(x, 0.0); w.a = max(-x, 0.0);\n"
        "  }\n"
        "  return w;\n"
        "}\n"
        "fragment float4 smaa_blend_fs(SV v [[stage_in]], texture2d<float> col [[texture(0)]],\n"
        "                              texture2d<float> weights [[texture(1)]],\n"
        "                              sampler sN [[sampler(0)]], sampler sL [[sampler(1)]]) {\n"
        "  float2 px = 1.0 / float2(col.get_width(), col.get_height());\n"
        "  float2 w0 = weights.sample(sN, v.uv).rb;\n"
        "  float wTop = w0.x, wLeft = w0.y;\n"
        "  float wBot = weights.sample(sN, v.uv + float2(0.0, px.y)).g;\n"
        "  float wRight = weights.sample(sN, v.uv + float2(px.x, 0.0)).a;\n"
        "  float hMax = max(wTop, wBot), vMax = max(wLeft, wRight);\n"
        "  if (hMax < 1e-5 && vMax < 1e-5) return col.sample(sN, v.uv);\n"
        "  if (hMax > vMax) {\n"
        "    float s = wTop + wBot;\n"
        "    float4 c1 = col.sample(sL, v.uv + float2(0.0, -wTop * px.y));\n"
        "    float4 c2 = col.sample(sL, v.uv + float2(0.0, wBot * px.y));\n"
        "    return (c1 * wTop + c2 * wBot) / s;\n"
        "  } else {\n"
        "    float s = wLeft + wRight;\n"
        "    float4 c1 = col.sample(sL, v.uv + float2(-wLeft * px.x, 0.0));\n"
        "    float4 c2 = col.sample(sL, v.uv + float2(wRight * px.x, 0.0));\n"
        "    return (c1 * wLeft + c2 * wRight) / s;\n"
        "  }\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[mtld3d-pp] SMAA shader error: %s\n", err.localizedDescription.UTF8String);
        pp_smaa_failed = 1;
        return 0;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"smaa_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"smaa_edge_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRG8Unorm;
    pp_smaa_edge_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_smaa_edge_pso) { pp_smaa_failed = 1; return 0; }
    d.fragmentFunction = [lib newFunctionWithName:@"smaa_weight_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    pp_smaa_weight_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_smaa_weight_pso) { pp_smaa_edge_pso = nil; pp_smaa_failed = 1; return 0; }
    d.fragmentFunction = [lib newFunctionWithName:@"smaa_blend_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pp_smaa_blend_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_smaa_blend_pso) { pp_smaa_edge_pso = nil; pp_smaa_weight_pso = nil; pp_smaa_failed = 1; return 0; }
    return 1;
}

static id<MTLTexture> pp_run_smaa(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src) {
    if (!src || src.pixelFormat != MTLPixelFormatBGRA8Unorm || !pp_smaa_ensure(dev)) return src;
    NSUInteger w = src.width, h = src.height;
    if (!pp_smaa_edges || pp_smaa_edges.width != w || pp_smaa_edges.height != h) {
        pp_smaa_edges = pp_make_rt(dev, MTLPixelFormatRG8Unorm, w, h);
        pp_smaa_weights = pp_make_rt(dev, MTLPixelFormatRGBA8Unorm, w, h);
        pp_smaa_out = pp_make_rt(dev, MTLPixelFormatBGRA8Unorm, w, h);
    }
    if (!pp_smaa_edges || !pp_smaa_weights || !pp_smaa_out) return src;

    MTLRenderPassDescriptor *rp1 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp1.colorAttachments[0].texture = pp_smaa_edges;
    rp1.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp1.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e1 = [cb renderCommandEncoderWithDescriptor:rp1];
    [e1 setRenderPipelineState:pp_smaa_edge_pso];
    [e1 setFragmentTexture:src atIndex:0];
    [e1 setFragmentSamplerState:pp_nearest_samp atIndex:0];
    [e1 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e1 endEncoding];

    MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp2.colorAttachments[0].texture = pp_smaa_weights;
    rp2.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e2 = [cb renderCommandEncoderWithDescriptor:rp2];
    [e2 setRenderPipelineState:pp_smaa_weight_pso];
    [e2 setFragmentTexture:pp_smaa_edges atIndex:0];
    [e2 setFragmentSamplerState:pp_nearest_samp atIndex:0];
    [e2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e2 endEncoding];

    MTLRenderPassDescriptor *rp3 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp3.colorAttachments[0].texture = pp_smaa_out;
    rp3.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp3.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e3 = [cb renderCommandEncoderWithDescriptor:rp3];
    [e3 setRenderPipelineState:pp_smaa_blend_pso];
    [e3 setFragmentTexture:src atIndex:0];
    [e3 setFragmentTexture:pp_smaa_weights atIndex:1];
    [e3 setFragmentSamplerState:pp_nearest_samp atIndex:0];
    [e3 setFragmentSamplerState:pp_linear_samp atIndex:1];
    [e3 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e3 endEncoding];

    return pp_smaa_out;
}

// ---- FXAA --------------------------------------------------------------------------------------
static int pp_fxaa_ensure(id<MTLDevice> dev) {
    if (pp_fxaa_failed) return 0;
    if (pp_fxaa_pso) return 1;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct SV { float4 p [[position]]; float2 uv; };\n"
        "vertex SV fxaa_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  SV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "static inline float fxaa_luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }\n"
        "fragment float4 fxaa_fs(SV v [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {\n"
        "  float2 rcp = 1.0 / float2(tex.get_width(), tex.get_height());\n"
        "  float3 rgbM  = tex.sample(s, v.uv).rgb;\n"
        "  float3 rgbNW = tex.sample(s, v.uv + float2(-1.0, -1.0) * rcp).rgb;\n"
        "  float3 rgbNE = tex.sample(s, v.uv + float2( 1.0, -1.0) * rcp).rgb;\n"
        "  float3 rgbSW = tex.sample(s, v.uv + float2(-1.0,  1.0) * rcp).rgb;\n"
        "  float3 rgbSE = tex.sample(s, v.uv + float2( 1.0,  1.0) * rcp).rgb;\n"
        "  float lM = fxaa_luma(rgbM), lNW = fxaa_luma(rgbNW), lNE = fxaa_luma(rgbNE);\n"
        "  float lSW = fxaa_luma(rgbSW), lSE = fxaa_luma(rgbSE);\n"
        "  float lMin = min(lM, min(min(lNW, lNE), min(lSW, lSE)));\n"
        "  float lMax = max(lM, max(max(lNW, lNE), max(lSW, lSE)));\n"
        "  if (lMax - lMin < max(0.0312, lMax * 0.125)) return float4(rgbM, 1.0);\n"
        "  float2 dir = float2(-((lNW + lNE) - (lSW + lSE)), ((lNW + lSW) - (lNE + lSE)));\n"
        "  float dirReduce = max((lNW + lNE + lSW + lSE) * (0.25 * (1.0 / 8.0)), 1.0 / 128.0);\n"
        "  float rcpDirMin = 1.0 / (min(abs(dir.x), abs(dir.y)) + dirReduce);\n"
        "  dir = clamp(dir * rcpDirMin, float2(-8.0), float2(8.0)) * rcp;\n"
        "  float3 rgbA = 0.5 * (tex.sample(s, v.uv + dir * (1.0 / 3.0 - 0.5)).rgb +\n"
        "                      tex.sample(s, v.uv + dir * (2.0 / 3.0 - 0.5)).rgb);\n"
        "  float3 rgbB = rgbA * 0.5 + 0.25 * (tex.sample(s, v.uv + dir * -0.5).rgb +\n"
        "                                     tex.sample(s, v.uv + dir *  0.5).rgb);\n"
        "  float lB = fxaa_luma(rgbB);\n"
        "  return float4((lB < lMin || lB > lMax) ? rgbA : rgbB, 1.0);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) { pp_fxaa_failed = 1; return 0; }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"fxaa_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"fxaa_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pp_fxaa_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_fxaa_pso) { pp_fxaa_failed = 1; return 0; }
    return 1;
}

static id<MTLTexture> pp_run_fxaa(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src) {
    if (!src || src.pixelFormat != MTLPixelFormatBGRA8Unorm || !pp_fxaa_ensure(dev)) return src;
    NSUInteger w = src.width, h = src.height;
    if (!pp_fxaa_out || pp_fxaa_out.width != w || pp_fxaa_out.height != h) {
        pp_fxaa_out = pp_make_rt(dev, MTLPixelFormatBGRA8Unorm, w, h);
    }
    if (!pp_fxaa_out) return src;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = pp_fxaa_out;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pp_fxaa_pso];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentSamplerState:pp_linear_samp atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return pp_fxaa_out;
}

// ---- FidelityFX CAS (Contrast Adaptive Sharpening) ---------------------------------------------
static int pp_cas_ensure(id<MTLDevice> dev) {
    if (pp_cas_failed) return 0;
    if (pp_cas_pso) return 1;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct CV { float4 p [[position]]; float2 uv; };\n"
        "vertex CV cas_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  CV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "static inline uint2 cas_clamp(int2 p, int2 sz) {\n"
        "  return uint2(clamp(p.x, 0, sz.x - 1), clamp(p.y, 0, sz.y - 1));\n"
        "}\n"
        "fragment half4 cas_fs(CV v [[stage_in]], texture2d<half> tex [[texture(0)]], constant float &sharpParam [[buffer(0)]]) {\n"
        "  int2 sz = int2(tex.get_width(), tex.get_height());\n"
        "  int2 p = int2(v.p.xy);\n"
        "  half4 center = tex.read(cas_clamp(p, sz));\n"
        "  half3 a = tex.read(cas_clamp(p + int2(-1, -1), sz)).rgb;\n"
        "  half3 b = tex.read(cas_clamp(p + int2( 0, -1), sz)).rgb;\n"
        "  half3 c = tex.read(cas_clamp(p + int2( 1, -1), sz)).rgb;\n"
        "  half3 d = tex.read(cas_clamp(p + int2(-1,  0), sz)).rgb;\n"
        "  half3 e = center.rgb;\n"
        "  half3 f = tex.read(cas_clamp(p + int2( 1,  0), sz)).rgb;\n"
        "  half3 g = tex.read(cas_clamp(p + int2(-1,  1), sz)).rgb;\n"
        "  half3 h = tex.read(cas_clamp(p + int2( 0,  1), sz)).rgb;\n"
        "  half3 i = tex.read(cas_clamp(p + int2( 1,  1), sz)).rgb;\n"
        "  half3 mnRGB = min(min(min(d, e), min(f, b)), h);\n"
        "  half3 mnRGB2 = min(mnRGB, min(min(a, c), min(g, i)));\n"
        "  mnRGB += mnRGB2;\n"
        "  half3 mxRGB = max(max(max(d, e), max(f, b)), h);\n"
        "  half3 mxRGB2 = max(mxRGB, max(max(a, c), max(g, i)));\n"
        "  mxRGB += mxRGB2;\n"
        "  half3 rcpMRGB = 1.0h / max(mxRGB, half3(1e-4h));\n"
        "  half3 ampRGB = sqrt(saturate(min(mnRGB, 2.0h - mxRGB) * rcpMRGB));\n"
        "  half sharpness = saturate(half(sharpParam));\n"
        "  half peak = -1.0h / mix(8.0h, 5.0h, sharpness);\n"
        "  half3 wRGB = ampRGB * peak;\n"
        "  half3 rcpW = 1.0h / (1.0h + 4.0h * wRGB);\n"
        "  half3 outRGB = clamp(((b + d + f + h) * wRGB + e) * rcpW, mnRGB2, mxRGB2);\n"
        "  return half4(saturate(outRGB), center.a);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[mtld3d-pp] CAS shader error: %s\n", err.localizedDescription.UTF8String);
        pp_cas_failed = 1;
        return 0;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    pp_cas_vs_fn = [lib newFunctionWithName:@"cas_vs"];
    pp_cas_fs_fn = [lib newFunctionWithName:@"cas_fs"];
    d.vertexFunction = pp_cas_vs_fn;
    d.fragmentFunction = pp_cas_fs_fn;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pp_cas_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_cas_pso) {
        fprintf(stderr, "[mtld3d-pp] CAS PSO error: %s\n", err.localizedDescription.UTF8String);
        pp_cas_failed = 1;
        return 0;
    }
    return 1;
}

static id<MTLTexture> pp_run_cas(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src, int level) {
    if (level <= 0 || level > 3 || !src || src.pixelFormat != MTLPixelFormatBGRA8Unorm || !pp_cas_ensure(dev)) return src;
    NSUInteger w = src.width, h = src.height;
    if (!pp_cas_out || pp_cas_out.width != w || pp_cas_out.height != h) {
        pp_cas_out = pp_make_rt(dev, MTLPixelFormatBGRA8Unorm, w, h);
    }
    if (!pp_cas_out) return src;
    static const float kStrength[4] = { 0.0f, 0.50f, 0.75f, 1.00f };
    float sharp = kStrength[level];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = pp_cas_out;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pp_cas_pso];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentBytes:&sharp length:sizeof(sharp) atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return pp_cas_out;
}

// CAS as the last pass, written straight into dst (the drawable) instead of into pp_cas_out and
// then copied: one full-resolution pass less per frame. src and dst must be the same size.
static int pp_cas_into(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst, int level) {
    if (level <= 0 || level > 3 || !src || !dst || src.pixelFormat != MTLPixelFormatBGRA8Unorm) return 0;
    if (src.width != dst.width || src.height != dst.height || !pp_cas_ensure(dev)) return 0;
    if (!pp_cas_direct_pso || pp_cas_direct_fmt != dst.pixelFormat) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = pp_cas_vs_fn;
        d.fragmentFunction = pp_cas_fs_fn;
        d.colorAttachments[0].pixelFormat = dst.pixelFormat;
        NSError *err = nil;
        pp_cas_direct_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
        pp_cas_direct_fmt = dst.pixelFormat;
        if (!pp_cas_direct_pso) {
            fprintf(stderr, "[mtld3d-pp] CAS direct PSO error: %s\n", err.localizedDescription.UTF8String);
            pp_cas_direct_fmt = MTLPixelFormatInvalid;
            return 0;
        }
    }
    static const float kStrength[4] = { 0.0f, 0.50f, 0.75f, 1.00f };
    float sharp = kStrength[level];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    if (!e) return 0;
    [e setRenderPipelineState:pp_cas_direct_pso];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentBytes:&sharp length:sizeof(sharp) atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return 1;
}

// ---- MetalFX Spatial ---------------------------------------------------------------------------
static id<MTLTexture> pp_run_metalfx(id<MTLDevice> dev, id<MTLCommandBuffer> cb,
                                     id<MTLTexture> src, NSUInteger outW, NSUInteger outH) {
    if (!src || !outW || !outH) return nil;
    if (![MTLFXSpatialScalerDescriptor supportsDevice:dev]) return nil;
    if (!pp_mfx_scaler || pp_mfx_in_w != src.width || pp_mfx_in_h != src.height ||
        pp_mfx_out_w != outW || pp_mfx_out_h != outH || pp_mfx_in_fmt != src.pixelFormat) {
        MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
        desc.colorTextureFormat = src.pixelFormat;
        desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        desc.inputWidth = src.width;
        desc.inputHeight = src.height;
        desc.outputWidth = outW;
        desc.outputHeight = outH;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        pp_mfx_scaler = [desc newSpatialScalerWithDevice:dev];
        if (!pp_mfx_scaler) return nil;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:outW height:outH mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = pp_mfx_scaler.outputTextureUsage | MTLTextureUsageShaderRead;
        pp_mfx_out = [dev newTextureWithDescriptor:td];
        if (!pp_mfx_out) { pp_mfx_scaler = nil; return nil; }
        pp_mfx_in_w = src.width; pp_mfx_in_h = src.height;
        pp_mfx_out_w = outW; pp_mfx_out_h = outH;
        pp_mfx_in_fmt = src.pixelFormat;
        fprintf(stderr, "[mtld3d-pp] MetalFX spatial %lux%lu -> %lux%lu\n",
                (unsigned long)pp_mfx_in_w, (unsigned long)pp_mfx_in_h,
                (unsigned long)pp_mfx_out_w, (unsigned long)pp_mfx_out_h);
    }
    MTLTextureUsage req = pp_mfx_scaler.colorTextureUsage;
    if ((src.usage & req) != req) return nil;
    pp_mfx_scaler.colorTexture = src;
    pp_mfx_scaler.inputContentWidth = src.width;
    pp_mfx_scaler.inputContentHeight = src.height;
    pp_mfx_scaler.outputTexture = pp_mfx_out;
    [pp_mfx_scaler encodeToCommandBuffer:cb];
    return pp_mfx_out;
}

// ---- Entry point called by mtld3d presenter thread ---------------------------------------------
int fnv_mtld3d_present_hook(
    uint32_t phase,
    void *device_p,
    void *queue_p,
    void *cb_p,
    void *layer_p,
    void *drawable_p,
    void *source_p,
    uint64_t seq,
    void *userdata)
{
    (void)seq; (void)userdata;
    @autoreleasepool {
        if (phase == 1) {
            // Post-commit phase for Frame Generation: present any extra 4x generated frames,
            // then present the real frame on the final drawable.
            id<MTLTexture> realTex = pp_lsfg_real_tex;
            int extraCount = pp_lsfg_extra_count;
            pp_lsfg_real_tex = nil;
            pp_lsfg_extra_count = 0;
            if (!realTex || !queue_p || !layer_p) {
                if (extraCount > 0) fnv_apple_fg_finish_extras();
                return 0;
            }
            id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_p;
            CAMetalLayer *layer = (__bridge CAMetalLayer *)layer_p;
            if (extraCount > 0) {
                for (int i = 0; i < extraCount; i++) {
                    id<CAMetalDrawable> dExtra = [layer nextDrawable];
                    if (!dExtra) break;
                    id<MTLCommandBuffer> cbExtra = [queue commandBuffer];
                    if (!cbExtra) break;
                    if (fnv_apple_fg_encode_extra(cbExtra, i, dExtra.texture)) {
                        if (pp_lsfg_second_min_dur > 0.0) {
                            [cbExtra presentDrawable:dExtra afterMinimumDuration:pp_lsfg_second_min_dur];
                        } else {
                            [cbExtra presentDrawable:dExtra];
                        }
                        [cbExtra commit];
                    }
                }
                fnv_apple_fg_finish_extras();
            }
            id<CAMetalDrawable> drawable2 = [layer nextDrawable];
            if (!drawable2) return 0;
            id<MTLCommandBuffer> cb2 = [queue commandBuffer];
            if (!cb2) return 0;
            pp_blit(cb2, realTex, drawable2.texture, 1);
            if (pp_lsfg_second_min_dur > 0.0) {
                [cb2 presentDrawable:drawable2 afterMinimumDuration:pp_lsfg_second_min_dur];
            } else {
                [cb2 presentDrawable:drawable2];
            }
            [cb2 commit];
            return 1;
        }

        if (!device_p || !cb_p || !drawable_p || !source_p) return 0;
        id<MTLDevice> dev = (__bridge id<MTLDevice>)device_p;
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)cb_p;
        CAMetalLayer *layer = layer_p ? (__bridge CAMetalLayer *)layer_p : nil;
        id<CAMetalDrawable> drawable = (__bridge id<CAMetalDrawable>)drawable_p;
        id<MTLTexture> src = (__bridge id<MTLTexture>)source_p;
        pp_gpu_timing_install(cb);

        int upscaler = fnv_graphics_upscaler();
        int temporal_on = (upscaler == 2 && (!fnv_display_scale_percent || fnv_display_scale_percent() < 100u));
        int raw_aa = fnv_graphics_aa();
        // MetalFX Temporal replaces post-process AA; running SMAA/FXAA degrades subpixel jitter.
        int aa = (!temporal_on && (raw_aa == 1 || raw_aa == 2)) ? raw_aa : 0;
        // Skip Present-hook CAS when mtld3d already ran scene-only CAS mid-frame (keeps HUD unsharpened).
        int scene_cas_ran = (d3d9_mtld3d_scene_cas_active && d3d9_mtld3d_scene_cas_active()) ? 1 : 0;
        int cas = (!scene_cas_ran && fnv_graphics_sharpness) ? fnv_graphics_sharpness() : 0;
        if (cas < 0 || cas > 3) cas = 0;
        int lsfg_mode_now = fnv_lsfg_mode();
        int lsfg_on = (lsfg_mode_now > 0);
        // ReShade: both entry points must be linked AND report an active preset
        // with effects toggled on. Weak-linked, so absent in probe builds.
        // The DisplayDepth preview is a ReShade output of its own: it runs with no effects active.
        int depth_preview = (fnv_reshade_depth_preview && fnv_reshade_depth_preview()) ? 1 : 0;
        int reshade_want_depth = (fnv_reshade_needs_depth && fnv_reshade_needs_depth()) ? 1 : 0;
        const char *fg_eng_env = getenv("FNV_APPLE_FG_ENGINE");
        int fg_forces_mfx = (fg_eng_env && (!strcasecmp(fg_eng_env, "metalfx") || !strcasecmp(fg_eng_env, "mfx")));
        int cam_supported = (macbeth_scene_camera_supported && macbeth_scene_camera_supported()) ? 1 : 0;
        int fg_want_depth = cam_supported && (lsfg_mode_now == 5 || ((lsfg_mode_now == 3 || lsfg_mode_now == 4) && fg_forces_mfx));
        int want_depth = (reshade_want_depth || fg_want_depth) ? 1 : 0;
        int reshade_on = 0;
        if (fnv_reshade_is_enabled && fnv_reshade_effects_toggled) {
            reshade_on = fnv_reshade_is_enabled() && fnv_reshade_effects_toggled();
        }
        reshade_on = (reshade_on || depth_preview) ? 1 : 0;
        int overlay_visible = (fnv_reshade_overlay_is_visible && fnv_reshade_overlay_is_visible()) ? 1 : 0;
        int overlay_wants = (fnv_reshade_overlay_wants_present && fnv_reshade_overlay_wants_present()) ? 1 : 0;
        const char *rec_env = getenv("FNV_RECORD");
        int want_rec = (rec_env && rec_env[0] != '\0');
        NSUInteger outW = drawable.texture.width;
        NSUInteger outH = drawable.texture.height;
        // MetalFX Spatial only when the scene is really smaller than the drawable (Render Scale
        // below 100%). At 100% the back buffer can differ from the drawable by a pixel or two of
        // rounding (3456x2170 vs 3456x2168 measured on an M3 Pro); a full-resolution MetalFX pass
        // there costs GPU time every frame and changes nothing, so the plain blit handles it.
        int want_mfx = (upscaler == 1 && (src.width * 100 < outW * 98 || src.height * 100 < outH * 98));

        // Per-device state first, so a device change resets the depth capture before it is synced.
        pp_reset_device(dev);
        if (want_depth != pp_depth_capture_sent && d3d9_mtld3d_set_depth_capture) {
            d3d9_mtld3d_set_depth_capture(want_depth);
            pp_depth_capture_sent = want_depth;
        }
        int want_scene_color = fg_want_depth ? 1 : 0;
        if (want_scene_color != pp_scene_color_capture_sent && d3d9_mtld3d_set_scene_color_capture) {
            d3d9_mtld3d_set_scene_color_capture(want_scene_color);
            pp_scene_color_capture_sent = want_scene_color;
        }

        // Fast-path: nothing active -> let mtld3d run its own native present route.
        if (!aa && !cas && !lsfg_on && !want_mfx && !want_rec && !reshade_on && !overlay_wants) {
            if (pp_lsfg_last_ns) { pp_lsfg_last_ns = 0; fnv_lsfg_reset(); fnv_apple_fg_reset(); }
            return 0;
        }

        if (!pp_ensure_common(dev, drawable.texture.pixelFormat)) return 0;

        if (!pp_logged_active) {
            pp_logged_active = 1;
            static const char *kCasNames[4] = { "off", "light", "balanced", "strong" };
            fprintf(stderr, "[mtld3d-pp] present hook active (AA=%s, upscaler=%s, CAS=%s, LSFG=%s, rec=%s, ReShade=%s, %lux%lu -> %lux%lu)\n",
                    aa == 1 ? "smaa" : (aa == 2 ? "fxaa" : "off"),
                    want_mfx ? "metalfx-spatial" : (temporal_on ? "metalfx-temporal" : "native"),
                    scene_cas_ran ? "scene-only" : kCasNames[cas],
                    lsfg_on ? "on" : "off",
                    want_rec ? "on" : "off",
                    reshade_on ? "on" : "off",
                    (unsigned long)src.width, (unsigned long)src.height,
                    (unsigned long)outW, (unsigned long)outH);
        }

        id<MTLTexture> final_tex = src;
        if (aa == 1) final_tex = pp_run_smaa(dev, cb, final_tex) ?: final_tex;
        else if (aa == 2) final_tex = pp_run_fxaa(dev, cb, final_tex) ?: final_tex;

        if (want_mfx && (final_tex.width != outW || final_tex.height != outH)) {
            id<MTLTexture> up = pp_run_metalfx(dev, cb, final_tex, outW, outH);
            if (up) final_tex = up;
        }
        // When CAS is the last step before the plain present copy, run it into the drawable
        // directly (see pp_cas_into); Frame Gen, ReShade and the recorder still need its output.
        int fuse_cas = (cas > 0 && !(lsfg_on && !overlay_visible) && !reshade_on && !want_rec &&
                        final_tex.width == outW && final_tex.height == outH &&
                        final_tex.pixelFormat == MTLPixelFormatBGRA8Unorm);
        if (cas > 0 && !fuse_cas) final_tex = pp_run_cas(dev, cb, final_tex, cas) ?: final_tex;
        if (reshade_on && (fnv_reshade_apply_with_depth || fnv_reshade_apply)) {
            // Frame delta for the ReShade dynamic uniforms (frametime/timer).
            uint64_t rs_now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            double rs_dt = 0.0;
            if (pp_reshade_last_ns && rs_now > pp_reshade_last_ns) {
                rs_dt = (double)(rs_now - pp_reshade_last_ns) / 1e9;
            }
            pp_reshade_last_ns = rs_now;
            if (rs_dt < 0.0001) rs_dt = 0.0001;
            if (rs_dt > 0.25) rs_dt = 0.25;
            // The scene depth of this present, only while a DEPTH consumer is active
            // (mtld3d returns it only inside this phase-0 hook call).
            void *depth_tex = (want_depth && d3d9_mtld3d_get_present_depth) ? d3d9_mtld3d_get_present_depth() : NULL;
            void *rs = fnv_reshade_apply_with_depth
                ? fnv_reshade_apply_with_depth((__bridge void *)dev, (__bridge void *)cb,
                                               (__bridge void *)final_tex, depth_tex, rs_dt)
                : fnv_reshade_apply((__bridge void *)dev, (__bridge void *)cb,
                                    (__bridge void *)final_tex, rs_dt);
            if (rs) final_tex = (__bridge id<MTLTexture>)rs;
        }
        if (want_rec) pp_rec_frame(dev, cb, final_tex);

        // mtld3d always keeps layer.displaySyncEnabled = NO and paces via
        // presentDrawable:afterMinimumDuration: + returning paced (2 or 4).
        int vsync_on = fnv_display_vsync ? fnv_display_vsync() : (getenv("FNV_NOVSYNC") ? 0 : 1);
        int max_fps = fnv_display_max_fps ? fnv_display_max_fps() : (getenv("FNV_NOVSYNC") ? 0 : 60);
        int ref_hz = fnv_display_refresh(); if (ref_hz < 60) ref_hz = 60;
        double vsync_dur = (vsync_on && ref_hz > 0) ? (1.0 / (double)ref_hz) : 0.0;
        double cap_dur = (max_fps > 0) ? (1.0 / (double)max_fps) : 0.0;
        double min_dur = (cap_dur > vsync_dur) ? cap_dur : vsync_dur;

        // When the cap lands exactly on a hardware cadence (60 / 80 / 120 Hz on a 60 / 120 / 240 Hz
        // panel, i.e. ref_hz % fps == 0, or on a half-rate divisor such as 90 fps on 240 Hz), a
        // duration of exactly 1/fps sits right on the VSync boundary and a little scheduling jitter
        // makes the driver hold the drawable for a second scanout. Subtract a 0.5 ms margin so those
        // presents always land inside the intended frame.
        double present_dur = min_dur;
        if (vsync_on && ref_hz > 0 && min_dur > 0.002) {
            int eff_fps = (max_fps > 0 && max_fps < ref_hz) ? max_fps : ref_hz;
            if (eff_fps > 0 && ((ref_hz % eff_fps) == 0 || ((2 * ref_hz) % eff_fps) == 0)) {
                present_dur = (min_dur > 0.0005) ? (min_dur - 0.0005) : min_dur;
            }
        }

        // Draw ReShade Dear ImGui overlay (or fading startup banner) directly onto
        // drawable.texture right before presentDrawable:. Frame Gen is paused while
        // the interactive overlay is open so text is crisp and sliders respond 1:1.
        void (^drawOverlayIfNeeded)(void) = ^{
            if (!overlay_wants || !fnv_reshade_draw_overlay) return;
            uint64_t ov_now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            float ov_dt = 1.0f / 60.0f;
            if (pp_overlay_last_ns && ov_now > pp_overlay_last_ns) {
                double d = (double)(ov_now - pp_overlay_last_ns) / 1e9;
                if (d >= 0.0001 && d <= 0.25) ov_dt = (float)d;
            }
            pp_overlay_last_ns = ov_now;
            float scale = (layer && layer.contentsScale > 0.0) ? (float)layer.contentsScale : 1.0f;
            float dispW = (float)outW / scale;
            float dispH = (float)outH / scale;
            fnv_reshade_draw_overlay((__bridge void *)dev, (__bridge void *)cb,
                                     (__bridge void *)drawable.texture, dispW, dispH, scale, ov_dt);
        };

        if (lsfg_on && !overlay_visible) {
            uint64_t fnow = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (pp_lsfg_last_ns && fnow > pp_lsfg_last_ns) {
                double dt = (double)(fnow - pp_lsfg_last_ns) / 1e9;
                if (dt > 0.002 && dt < 0.10) pp_lsfg_ema_dt = pp_lsfg_ema_dt * 0.8 + dt * 0.2;
            }
            pp_lsfg_last_ns = fnow;

            int lsfg_mode = fnv_lsfg_mode();
            int fg_mult = (lsfg_mode == 4) ? 4 : 2;
            double slot_dur = 0.0;
            if (min_dur > 0.0) {
                // Subtract a small VSync margin when targeting the panel refresh rate so
                // presentDrawable:afterMinimumDuration: never overshoots a 60 Hz VSync boundary
                // into a 2-VSync hold, and never inflate slot_dur above 1 VSync during loading hitches.
                slot_dur = (vsync_on && ref_hz > 0 && fabs(min_dur - vsync_dur) < 0.0005)
                    ? (1.0 / ((double)ref_hz + 2.0))
                    : min_dur;
            } else {
                slot_dur = pp_lsfg_ema_dt / (double)fg_mult;
                if (slot_dur > 1.0 / 30.0) slot_dur = 1.0 / 30.0;
            }

            // Modes 3 (ANE 2x), 4 (ANE 4x) and 5 (MetalFX Camera 2x) use the native Apple engines on macOS 26+;
            // the Vision path below stays the fallback for older systems and for FNV_APPLE_FG_ENGINE=vision.
            if ((lsfg_mode == 3 || lsfg_mode == 4 || lsfg_mode == 5) && fnv_apple_fg_is_available(dev)) {
                fnv_apple_fg_set_multiplier(fg_mult);
                fnv_apple_fg_set_prefer_metalfx(lsfg_mode == 5 ? 1 : 0);
                FNVAppleFGSceneData fg_scene;
                const FNVAppleFGSceneData *fg_scene_ptr = NULL;
                if (fg_want_depth) {
                    memset(&fg_scene, 0, sizeof(fg_scene));
                    void *depth_p = d3d9_mtld3d_get_present_depth ? d3d9_mtld3d_get_present_depth() : NULL;
                    void *scene_color_p = d3d9_mtld3d_get_present_scene_color ? d3d9_mtld3d_get_present_scene_color() : NULL;
                    PPPresentTemporalInfo tinfo;
                    int has_tinfo = (d3d9_mtld3d_get_present_temporal_info && d3d9_mtld3d_get_present_temporal_info(&tinfo)) ? 1 : 0;
                    PPSceneCamera cam;
                    int has_cam = (macbeth_scene_camera_consume_present && macbeth_scene_camera_consume_present(&cam)) ? 1 : 0;
                    if (depth_p || scene_color_p) {
                        fg_scene.depthTex = (__bridge id<MTLTexture>)depth_p;
                        fg_scene.sceneColorTex = (__bridge id<MTLTexture>)scene_color_p;
                        fg_scene.rawBackbufTex = src;
                        if (has_tinfo && tinfo.scaler && tinfo.output_width == final_tex.width && tinfo.output_height == final_tex.height) {
                            fg_scene.temporalScaler = (__bridge id)tinfo.scaler;
                            fg_scene.temporalInputW = tinfo.input_width;
                            fg_scene.temporalInputH = tinfo.input_height;
                            fg_scene.jitterX = tinfo.jitter_x;
                            fg_scene.jitterY = tinfo.jitter_y;
                        }
                        fg_scene.hasCamera = has_cam;
                        if (has_cam) {
                            memcpy(fg_scene.pos, cam.pos, sizeof(fg_scene.pos));
                            memcpy(fg_scene.cam, cam.cam, sizeof(fg_scene.cam));
                        }
                        fg_scene_ptr = &fg_scene;
                    }
                }
                FNVAppleFGOutput fg = fnv_apple_fg_present_with_scene(dev, cb, final_tex, drawable.texture,
                                                                      pp_lsfg_ema_dt, fg_scene_ptr);
                if (fg.status == FNVAppleFGGenerated) {
                    // The engine drew the first generated image into the drawable and holds any
                    // extra 4x images plus the real frame for phase 1.
                    drawOverlayIfNeeded();
                    if (slot_dur > 0.0) {
                        [cb presentDrawable:drawable afterMinimumDuration:slot_dur];
                    } else {
                        [cb presentDrawable:drawable];
                    }
                    pp_lsfg_real_tex = fg.realTex;
                    pp_lsfg_extra_count = fg.extraGenCount;
                    pp_lsfg_second_min_dur = slot_dur;
                    return (min_dur > 0.0) ? 4 : 3;
                }
                if (fg.status == FNVAppleFGReal && fg.realTex) {
                    // No generated image this interval (the engine is warming up, the pair was a
                    // cut, or it is still busy): show the real frame the pipeline owes next.
                    pp_blit(cb, fg.realTex, drawable.texture, 1);
                    drawOverlayIfNeeded();
                    if (present_dur > 0.0) {
                        [cb presentDrawable:drawable afterMinimumDuration:present_dur];
                        return 2;
                    }
                    [cb presentDrawable:drawable];
                    return 1;
                }
                pp_blit(cb, final_tex, drawable.texture, 1);
                drawOverlayIfNeeded();
                if (present_dur > 0.0) {
                    [cb presentDrawable:drawable afterMinimumDuration:present_dur];
                    return 2;
                }
                [cb presentDrawable:drawable];
                return 1;
            }

            id<MTLTexture> genTex = fnv_lsfg_encode(dev, cb, final_tex);
            if (genTex) {
                // Snapshot final_tex inside cb BEFORE mtld3d commits cb and wakes
                // the submit thread; otherwise when AA/MetalFX are off (e.g. MSAA),
                // final_tex is mtld3d's live backbuffer and frame N+1 overwrites it
                // before phase 1 presents frame N, causing N-0.5 -> N+1 -> N+0.5 tremor.
                NSUInteger fw = final_tex.width, fh = final_tex.height;
                if (!pp_lsfg_real_copy || pp_lsfg_real_copy.width != fw ||
                    pp_lsfg_real_copy.height != fh || pp_lsfg_real_copy.pixelFormat != final_tex.pixelFormat) {
                    pp_lsfg_real_copy = pp_make_rt(dev, final_tex.pixelFormat, fw, fh);
                }
                id<MTLTexture> snap = final_tex;
                if (pp_lsfg_real_copy) {
                    id<MTLBlitCommandEncoder> bc = [cb blitCommandEncoder];
                    if (bc) {
                        [bc copyFromTexture:final_tex sourceSlice:0 sourceLevel:0
                               sourceOrigin:MTLOriginMake(0, 0, 0)
                                 sourceSize:MTLSizeMake(fw, fh, 1)
                                  toTexture:pp_lsfg_real_copy destinationSlice:0 destinationLevel:0
                          destinationOrigin:MTLOriginMake(0, 0, 0)];
                        [bc endEncoding];
                        snap = pp_lsfg_real_copy;
                    }
                }
                pp_blit(cb, genTex, drawable.texture, 1);
                drawOverlayIfNeeded();
                if (slot_dur > 0.0) {
                    [cb presentDrawable:drawable afterMinimumDuration:slot_dur];
                } else {
                    [cb presentDrawable:drawable];
                }
                pp_lsfg_real_tex = snap;
                pp_lsfg_second_min_dur = slot_dur;
                return (min_dur > 0.0) ? 4 : 3;
            }
            pp_blit(cb, final_tex, drawable.texture, 1);
            drawOverlayIfNeeded();
            if (present_dur > 0.0) {
                [cb presentDrawable:drawable afterMinimumDuration:present_dur];
                return 2;
            }
            [cb presentDrawable:drawable];
            return 1;
        }

        if (pp_lsfg_last_ns) { pp_lsfg_last_ns = 0; fnv_lsfg_reset(); fnv_apple_fg_reset(); }
        if (!(fuse_cas && pp_cas_into(dev, cb, final_tex, drawable.texture, cas))) {
            if (fuse_cas) final_tex = pp_run_cas(dev, cb, final_tex, cas) ?: final_tex;
            pp_blit(cb, final_tex, drawable.texture, 1);
        }
        drawOverlayIfNeeded();
        if (present_dur > 0.0) {
            [cb presentDrawable:drawable afterMinimumDuration:present_dur];
            return 2;
        }
        [cb presentDrawable:drawable];
        return 1;
    }
}
