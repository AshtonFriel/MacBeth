// tests/reshade_runtime_test.m
//
// End-to-end regression test for the native ReShade Metal runtime
// (macos/FNVReShade.m, Stage R1B).
//
// Every scenario builds a real ReShade .ini preset in a temporary
// MACBETH_RESHADE_ROOT, compiles the referenced effects through
// libmacbeth_reshade.dylib, runs fnv_reshade_apply() inside a real
// MTLCommandBuffer and reads the resulting pixels back from the GPU.
//
// Scenarios:
//   1. Tint.fx with a preset uniform override          -> red
//   2. Y orientation through a passthrough shader       -> top red / bottom blue
//   3. Multi-pass custom RGBA16F render target + blend  -> (0.25, 0.5, 0.0)
//   4. External PNG texture (source = "swatch.png")     -> pure green
//   5. TechniqueSorting order                           -> 0.75 vs 0.375
//   6. Toggle off + disk cache reuse                    -> unchanged source / cache hit
//   7-11. macros, DEPTH, bare names, sRGB, .fxh cache invalidation
//
// Stage R2B-1 (live editing / overlay / shader packs):
//  12. Live uniform edit + reset without reconfiguring
//  13. Live technique disable / re-enable / reorder
//  14. savePreset .ini round-trip through disk back onto the GPU
//  15. Overlay toggle + fnv_reshade_draw_overlay() under MTL_DEBUG_LAYER=1
//  16. Offline +[FNVReShade installShaderArchiveAtURL:installedFiles:error:]
//  17. ReShade package classification (.ini / archive / game mod / legacy .cfg) + install routing
//
// Stage R3B (scene depth, bridge ABI 3):
//  17. DEPTH binding: Depth32Float, Depth32Float_Stencil8, MSAA 4x -> normalized
//  18. fnv_reshade_needs_depth() for color-only, DEPTH and DisplayDepth presets
//  19. DisplayDepth preview on a depth gradient with no effects active
//  20. fnv_reshade_set_depth_options() persists through fnv_reshade_save_preset()
//
// Exits 0 on success, 77 when no Metal device is available.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "FNVReShade.h"

static int g_checks;
static int g_failures;

static void check(const char *name, BOOL ok) {
    g_checks++;
    if (!ok) g_failures++;
    fprintf(stderr, "%s: %s\n", ok ? "PASS" : "FAIL", name);
}

static void check_pixel(const char *name, const float *rgba, float r, float g, float b, float a, float tol) {
    const BOOL ok = fabsf(rgba[0] - r) <= tol && fabsf(rgba[1] - g) <= tol &&
                    fabsf(rgba[2] - b) <= tol && fabsf(rgba[3] - a) <= tol;
    g_checks++;
    if (!ok) g_failures++;
    fprintf(stderr, "%s: %s (got %.3f, %.3f, %.3f, %.3f; expected %.3f, %.3f, %.3f, %.3f)\n",
            ok ? "PASS" : "FAIL", name, rgba[0], rgba[1], rgba[2], rgba[3], r, g, b, a);
}

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

static NSString *kReShadeFxh = @""
"#pragma once\n"
"texture BackBufferTex : COLOR;\n"
"sampler BackBuffer { Texture = BackBufferTex; };\n"
"void PostProcessVS(in uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD) {\n"
"    texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
"    texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
"    position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
"}\n";

static NSString *kTintFx = @""
"#include \"ReShade.fxh\"\n"
"uniform float3 TintColor < ui_type = \"color\"; > = float3(1.0, 1.0, 1.0);\n"
"float4 PSTint(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(BackBuffer, texcoord).rgb * TintColor, 1.0);\n"
"}\n"
"technique Tint { pass { VertexShader = PostProcessVS; PixelShader = PSTint; } }\n";

static NSString *kPassthroughFx = @""
"#include \"ReShade.fxh\"\n"
"float4 PSPass(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(BackBuffer, texcoord).rgb, 1.0);\n"
"}\n"
"technique Passthrough { pass { VertexShader = PostProcessVS; PixelShader = PSPass; } }\n";

static NSString *kMultiFx = @""
"#include \"ReShade.fxh\"\n"
"texture HalfTex { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RGBA16F; };\n"
"sampler HalfSampler { Texture = HalfTex; AddressU = CLAMP; AddressV = CLAMP; };\n"
"float4 PSFill(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(0.0, 0.5, 0.0, 1.0);\n"
"}\n"
"float4 PSCombine(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    float3 base = tex2D(BackBuffer, texcoord).rgb;\n"
"    float3 half_value = tex2D(HalfSampler, texcoord).rgb;\n"
"    return float4(base + half_value, 1.0);\n"
"}\n"
"technique Multi {\n"
"    pass Fill {\n"
"        VertexShader = PostProcessVS;\n"
"        PixelShader = PSFill;\n"
"        RenderTarget = HalfTex;\n"
"        ClearRenderTargets = TRUE;\n"
"        BlendEnable = TRUE;\n"
"        SrcBlend = ONE;\n"
"        DestBlend = ONE;\n"
"        BlendOp = ADD;\n"
"    }\n"
"    pass Combine {\n"
"        VertexShader = PostProcessVS;\n"
"        PixelShader = PSCombine;\n"
"    }\n"
"}\n";

static NSString *kSwatchFx = @""
"#include \"ReShade.fxh\"\n"
"texture SwatchTex < source = \"swatch.png\"; > { Width = 4; Height = 4; Format = RGBA8; };\n"
"sampler SwatchSampler { Texture = SwatchTex; AddressU = CLAMP; AddressV = CLAMP; };\n"
"float4 PSSwatch(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(SwatchSampler, texcoord).rgb, 1.0);\n"
"}\n"
"technique Swatch { pass { VertexShader = PostProcessVS; PixelShader = PSSwatch; } }\n";

static NSString *kAddRedFx = @""
"#include \"ReShade.fxh\"\n"
"float4 PSAddRed(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(BackBuffer, texcoord).rgb + float3(0.25, 0.0, 0.0), 1.0);\n"
"}\n"
"technique AddRed { pass { VertexShader = PostProcessVS; PixelShader = PSAddRed; } }\n";

static NSString *kScaleHalfFx = @""
"#include \"ReShade.fxh\"\n"
"float4 PSScaleHalf(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(BackBuffer, texcoord).rgb * 0.5, 1.0);\n"
"}\n"
"technique ScaleHalf { pass { VertexShader = PostProcessVS; PixelShader = PSScaleHalf; } }\n";

static NSString *kSourceFx = @""
"#include \"ReShade.fxh\"\n"
"float4 PSSource(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(BackBuffer, texcoord).rgb, 1.0);\n"
"}\n"
"technique Noop { pass { VertexShader = PostProcessVS; PixelShader = PSSource; } }\n";

static NSString *kMacroFx = @""
"#include \"ReShade.fxh\"\n"
"uniform float FrameCounter < source = \"framecount\"; > = 0.0;\n"
"float4 PSFlags(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"#ifdef MACBETH_TEST_GREEN\n"
"    return float4(0.0, 1.0, 0.0, 1.0);\n"
"#else\n"
"    return float4(1.0, 0.0, 1.0, 1.0);\n"
"#endif\n"
"}\n"
"float4 PSParity(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(min(FrameCounter - floor(FrameCounter * 0.5) * 2.0, 1.0), 0.0, 0.0, 1.0);\n"
"}\n"
"technique Flags { pass { VertexShader = PostProcessVS; PixelShader = PSFlags; } }\n"
"technique Parity { pass { VertexShader = PostProcessVS; PixelShader = PSParity; } }\n";

static NSString *kSrgbFx = @""
"#include \"ReShade.fxh\"\n"
"texture LinearTex { Width = 4; Height = 4; Format = RGBA8; };\n"
"sampler LinearSampler { Texture = LinearTex; SRGBTexture = FALSE; AddressU = CLAMP; AddressV = CLAMP; };\n"
"sampler SrgbSampler { Texture = LinearTex; SRGBTexture = TRUE; AddressU = CLAMP; AddressV = CLAMP; };\n"
"float4 PSWrite(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(0.5, 0.5, 0.5, 1.0);\n"
"}\n"
"float4 PSReadSrgb(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(SrgbSampler, texcoord).rgb, 1.0);\n"
"}\n"
"float4 PSReadLinear(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(LinearSampler, texcoord).rgb, 1.0);\n"
"}\n"
"technique SrgbRead {\n"
"    pass Fill { VertexShader = PostProcessVS; PixelShader = PSWrite; RenderTarget = LinearTex; ClearRenderTargets = TRUE; }\n"
"    pass Read { VertexShader = PostProcessVS; PixelShader = PSReadSrgb; }\n"
"}\n"
"technique LinearRead {\n"
"    pass Fill { VertexShader = PostProcessVS; PixelShader = PSWrite; RenderTarget = LinearTex; ClearRenderTargets = TRUE; }\n"
"    pass Read { VertexShader = PostProcessVS; PixelShader = PSReadLinear; }\n"
"}\n";

static NSString *kSrgbWriteFx = @""
"#include \"ReShade.fxh\"\n"
"float4 PSWrite(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(BackBuffer, texcoord).rgb, 1.0);\n"
"}\n"
"technique SrgbWrite {\n"
"    pass Write { VertexShader = PostProcessVS; PixelShader = PSWrite; SrgbWriteEnable = TRUE; }\n"
"}\n";

static NSString *kDepthFx = @""
"#include \"ReShade.fxh\"\n"
"texture DepthTex : DEPTH;\n"
"sampler DepthSampler { Texture = DepthTex; AddressU = CLAMP; AddressV = CLAMP; };\n"
"texture FullTarget { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };\n"
"sampler FullTargetSampler { Texture = FullTarget; AddressU = CLAMP; AddressV = CLAMP; };\n"
"float4 PSDepth(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    float depth = tex2D(DepthSampler, texcoord).r;\n"
"    return float4(0.0, 0.0, 1.0 - depth, 1.0);\n"
"}\n"
"float4 PSMerge(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(FullTargetSampler, texcoord).rgb, 1.0);\n"
"}\n"
"technique DepthAndTarget {\n"
"    pass DepthProbe { VertexShader = PostProcessVS; PixelShader = PSDepth; RenderTarget = FullTarget; ClearRenderTargets = TRUE; }\n"
"    pass Merge { VertexShader = PostProcessVS; PixelShader = PSMerge; }\n"
"}\n";

// ---------------------------------------------------------------------------
// Filesystem + preset helpers
// ---------------------------------------------------------------------------

static void rs_write(NSString *path, NSData *data) {
    NSError *error = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:NULL];
    if (![data writeToFile:path atomically:YES]) {
        fprintf(stderr, "FATAL: could not write %s: %s\n", path.UTF8String,
                error ? error.localizedDescription.UTF8String : "unknown");
        exit(1);
    }
}

static void rs_write_text(NSString *path, NSString *text) {
    rs_write(path, [text dataUsingEncoding:NSUTF8StringEncoding]);
}

static NSURL *root_dir(void) {
    return [FNVReShade rootDirectory];
}

static NSString *shaders_dir(void) {
    return [FNVReShade shadersDirectory].path;
}

static NSString *textures_dir(void) {
    return [FNVReShade texturesDirectory].path;
}

static NSString *presets_dir(void) {
    return [FNVReShade presetsDirectoryForGameDir:@"TestGame"].path;
}

static NSString *write_preset(NSString *name, NSString *body) {
    NSString *path = [presets_dir() stringByAppendingPathComponent:name];
    rs_write_text(path, body);
    return path;
}

// Builds "<root>/Preset.ini" with an optional [Section] payload.
static NSString *make_preset(NSString *name, NSArray<NSString *> *techniques,
                             NSString *techniqueSorting,
                             NSString *extraTopLevel,
                             NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *sections) {
    NSMutableString *text = [NSMutableString string];
    if (techniques.count > 0) {
        [text appendFormat:@"Techniques=%@\n", [techniques componentsJoinedByString:@","]];
    }
    if (techniqueSorting.length > 0) {
        [text appendFormat:@"TechniqueSorting=%@\n", techniqueSorting];
    }
    if (extraTopLevel.length > 0) [text appendString:extraTopLevel];
    for (NSString *section in sections) {
        [text appendFormat:@"\n[%@]\n", section];
        NSDictionary<NSString *, NSString *> *values = sections[section];
        for (NSString *key in [values.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            [text appendFormat:@"%@=%@\n", key, values[key]];
        }
    }
    return write_preset(name, text);
}

// ---------------------------------------------------------------------------
// GPU helpers
// ---------------------------------------------------------------------------

static id<MTLDevice> g_device;
static id<MTLCommandQueue> g_queue;

static id<MTLTexture> make_input(float r, float g, float b, float a, NSUInteger width, NSUInteger height) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> texture = [g_device newTextureWithDescriptor:desc];
    if (!texture) return nil;
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
    uint8_t *bytes = (uint8_t *)pixels.mutableBytes;
    for (NSUInteger i = 0; i < width * height; i++) {
        bytes[i * 4 + 0] = (uint8_t)lrintf(fminf(fmaxf(r, 0.0f), 1.0f) * 255.0f);
        bytes[i * 4 + 1] = (uint8_t)lrintf(fminf(fmaxf(g, 0.0f), 1.0f) * 255.0f);
        bytes[i * 4 + 2] = (uint8_t)lrintf(fminf(fmaxf(b, 0.0f), 1.0f) * 255.0f);
        bytes[i * 4 + 3] = (uint8_t)lrintf(fminf(fmaxf(a, 0.0f), 1.0f) * 255.0f);
    }
    [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0
                 withBytes:pixels.bytes bytesPerRow:width * 4];
    return texture;
}

// Input with the top half red and the bottom half blue (row 0 == top).
static id<MTLTexture> make_split_input(NSUInteger width, NSUInteger height) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> texture = [g_device newTextureWithDescriptor:desc];
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
    uint8_t *bytes = (uint8_t *)pixels.mutableBytes;
    for (NSUInteger y = 0; y < height; y++) {
        const BOOL top = y < height / 2;
        for (NSUInteger x = 0; x < width; x++) {
            uint8_t *p = bytes + (y * width + x) * 4;
            p[0] = top ? 255 : 0;
            p[1] = 0;
            p[2] = top ? 0 : 255;
            p[3] = 255;
        }
    }
    [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0
                 withBytes:pixels.bytes bytesPerRow:width * 4];
    return texture;
}

// Runs fnv_reshade_apply() and returns the produced texture (committed + waited).
static id<MTLTexture> run_apply(id<MTLTexture> input, double dt) {
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    if (!cb) return nil;
    void *result = fnv_reshade_apply((__bridge void *)g_device, (__bridge void *)cb,
                                     (__bridge void *)input, dt);
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "FAIL: command buffer status %ld (%s)\n", (long)cb.status,
                cb.error.localizedDescription.UTF8String);
        return nil;
    }
    return (__bridge id<MTLTexture>)result;
}

// Converts a freshly produced runtime texture into a readable RGBA8 buffer and
// returns the pixel at (x, y). The runtime may render into floating point or
// sRGB storage, so the conversion is done on the GPU.
static BOOL fetch_pixel(id<MTLTexture> texture, NSUInteger x, NSUInteger y, float out[4]) {
    if (!texture) return NO;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                    width:texture.width
                                                                                   height:texture.height
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [g_device newTextureWithDescriptor:desc];
    if (!target) return NO;

    NSString *source =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct V { float4 p [[position]]; float2 uv; };\n"
        "vertex V rq_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  V v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "fragment float4 rq_fs(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
        "  return t.sample(s, v.uv);\n"
        "}\n";
    NSError *error = nil;
    id<MTLLibrary> library = [g_device newLibraryWithSource:source options:nil error:&error];
    if (!library) {
        fprintf(stderr, "FAIL: readback shader: %s\n", error.localizedDescription.UTF8String);
        return NO;
    }
    MTLRenderPipelineDescriptor *pdesc = [MTLRenderPipelineDescriptor new];
    pdesc.vertexFunction = [library newFunctionWithName:@"rq_vs"];
    pdesc.fragmentFunction = [library newFunctionWithName:@"rq_fs"];
    pdesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> pipeline = [g_device newRenderPipelineStateWithDescriptor:pdesc error:&error];
    if (!pipeline) {
        fprintf(stderr, "FAIL: readback pipeline: %s\n", error.localizedDescription.UTF8String);
        return NO;
    }
    MTLSamplerDescriptor *sdesc = [MTLSamplerDescriptor new];
    sdesc.minFilter = sdesc.magFilter = MTLSamplerMinMagFilterNearest;
    sdesc.sAddressMode = sdesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    id<MTLSamplerState> sampler = [g_device newSamplerStateWithDescriptor:sdesc];

    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:rp];
    [encoder setRenderPipelineState:pipeline];
    [encoder setFragmentTexture:texture atIndex:0];
    [encoder setFragmentSamplerState:sampler atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];

    // Copy to a shared staging texture for CPU access.
    MTLTextureDescriptor *stageDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                         width:1 height:1 mipmapped:NO];
    stageDesc.usage = MTLTextureUsageShaderRead;
    stageDesc.storageMode = MTLStorageModeShared;
    id<MTLTexture> stage = [g_device newTextureWithDescriptor:stageDesc];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0)
               sourceSize:MTLSizeMake(1, 1, 1)
                toTexture:stage destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "FAIL: readback command buffer: %s\n", cb.error.localizedDescription.UTF8String);
        return NO;
    }
    [stage getBytes:out bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
    return YES;
}

// ---------------------------------------------------------------------------
// Scenarios
// ---------------------------------------------------------------------------

static void install_shaders(void) {
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"ReShade.fxh"], kReShadeFxh);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"Tint.fx"], kTintFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"Passthrough.fx"], kPassthroughFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"Multi.fx"], kMultiFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"Swatch.fx"], kSwatchFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"AddRed.fx"], kAddRedFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"ScaleHalf.fx"], kScaleHalfFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"Source.fx"], kSourceFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"Macro.fx"], kMacroFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"DepthTarget.fx"], kDepthFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"Srgb.fx"], kSrgbFx);
    rs_write_text([shaders_dir() stringByAppendingPathComponent:@"SrgbWrite.fx"], kSrgbWriteFx);
}

// Writes a 4x4 pure-green PNG through ImageIO.
static void install_swatch(void) {
    const size_t width = 4, height = 4;
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
    uint8_t *bytes = (uint8_t *)pixels.mutableBytes;
    for (size_t i = 0; i < width * height; i++) {
        bytes[i * 4 + 0] = 0;
        bytes[i * 4 + 1] = 255;
        bytes[i * 4 + 2] = 0;
        bytes[i * 4 + 3] = 255;
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, width, height, 8, width * 4, space,
                                                (CGBitmapInfo)(kCGImageAlphaPremultipliedLast |
                                                               kCGBitmapByteOrder32Big));
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);

    NSURL *url = [NSURL fileURLWithPath:[textures_dir() stringByAppendingPathComponent:@"swatch.png"]];
    [[NSFileManager defaultManager] createDirectoryAtURL:url.URLByDeletingLastPathComponent
                             withIntermediateDirectories:YES attributes:nil error:NULL];
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                                                                       CFSTR("public.png"), 1, NULL);
    if (destination) {
        CGImageDestinationAddImage(destination, image, NULL);
        CGImageDestinationFinalize(destination);
        CFRelease(destination);
    }
    CGImageRelease(image);
    CGColorSpaceRelease(space);
}

static void test_tint_override(void) {
    fprintf(stderr, "\n--- 1. Tint uniform override (preset .ini) ---\n");
    NSString *preset = make_preset(@"Tint.ini", @[ @"Tint@Tint.fx" ], nil, nil,
                                   @{ @"Tint.fx": @{ @"TintColor": @"1.0, 0.0, 0.0" } });
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Tint: runtime enabled", fnv_reshade_is_enabled() == 1);
    check("Tint: effects toggled on", fnv_reshade_effects_toggled() == 1);
    check("Tint: preset path reported",
          strcmp(fnv_reshade_active_preset_path(), preset.UTF8String) == 0);

    id<MTLTexture> input = make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8);
    id<MTLTexture> output = run_apply(input, 1.0 / 60.0);
    check("Tint: apply produced a texture", output != nil);
    check("Tint: output differs from input", output != input);

    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 4, 4, pixel)) {
        // Gray 0.5 * (1, 0, 0) == (0.5, 0, 0) in linear space; RGBA8 storage is
        // sRGB-encoded by the readback, so allow the round-trip tolerance.
        check("Tint: red channel is dominant", pixel[0] > 0.4f);
        check("Tint: green channel is ~0", pixel[1] < 0.02f);
        check("Tint: blue channel is ~0", pixel[2] < 0.02f);
    } else {
        check("Tint: readback succeeded", NO);
    }
}

static void test_y_orientation(void) {
    fprintf(stderr, "\n--- 2. Y axis orientation (no flip) ---\n");
    NSString *preset = make_preset(@"Passthrough.ini", @[ @"Passthrough@Passthrough.fx" ], nil, nil, nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Orientation: runtime enabled", fnv_reshade_is_enabled() == 1);

    id<MTLTexture> input = make_split_input(16, 16);
    id<MTLTexture> output = run_apply(input, 1.0 / 60.0);
    check("Orientation: apply produced a texture", output != nil);

    float top[4] = { 0, 0, 0, 0 }, bottom[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 8, 1, top) && fetch_pixel(output, 8, 14, bottom)) {
        check("Orientation: top row is red", top[0] > 0.9f && top[2] < 0.1f);
        check("Orientation: bottom row is blue", bottom[2] > 0.9f && bottom[0] < 0.1f);

        // Resizing the source must reallocate the ping-pong textures cleanly.
        id<MTLTexture> resized = run_apply(make_split_input(32, 32), 1.0 / 60.0);
        check("Orientation: ping-pong reallocated on resolution change",
              resized != nil && resized.width == 32 && resized.height == 32);
        float mid[4] = { 0, 0, 0, 0 };
        if (resized && fetch_pixel(resized, 16, 2, mid)) {
            check("Orientation: resized output still keeps the top red", mid[0] > 0.9f && mid[2] < 0.1f);
        } else {
            check("Orientation: resized readback succeeded", NO);
        }
    } else {
        check("Orientation: readback succeeded", NO);
    }
}

static void test_multi_pass(void) {
    fprintf(stderr, "\n--- 3. Multi-pass custom render target + blend ---\n");
    NSString *preset = make_preset(@"Multi.ini", @[ @"Multi@Multi.fx" ], nil, nil, nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Multi-pass: runtime enabled", fnv_reshade_is_enabled() == 1);

    id<MTLTexture> input = make_input(0.25f, 0.0f, 0.0f, 1.0f, 16, 16);
    id<MTLTexture> output = run_apply(input, 1.0 / 60.0);
    check("Multi-pass: apply produced a texture", output != nil);

    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 8, 8, pixel)) {
        check_pixel("Multi-pass: COLOR + custom RGBA16F target", pixel, 0.25f, 0.5f, 0.0f, 1.0f, 0.04f);
    } else {
        check("Multi-pass: readback succeeded", NO);
    }
}

static void test_external_texture(void) {
    fprintf(stderr, "\n--- 4. External PNG texture (source = \"swatch.png\") ---\n");
    install_swatch();
    NSString *preset = make_preset(@"Swatch.ini", @[ @"Swatch@Swatch.fx" ], nil, nil, nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Texture: runtime enabled", fnv_reshade_is_enabled() == 1);

    id<MTLTexture> input = make_input(0.0f, 0.0f, 0.0f, 1.0f, 8, 8);
    id<MTLTexture> output = run_apply(input, 1.0 / 60.0);
    check("Texture: apply produced a texture", output != nil);

    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 4, 4, pixel)) {
        check_pixel("Texture: swatch.png sampled as pure green", pixel, 0.0f, 1.0f, 0.0f, 1.0f, 0.02f);
    } else {
        check("Texture: readback succeeded", NO);
    }
}

static void test_technique_sorting(void) {
    fprintf(stderr, "\n--- 5. TechniqueSorting execution order ---\n");
    // The backbuffer (and therefore the ping-pong chain) is RGBA8, so the
    // intermediate values stay inside [0, 1]. AddRed only touches the red
    // channel, which makes the ordering visible per channel. Input 0.5 gives:
    //   AddRed then ScaleHalf -> red (0.5 + 0.25) * 0.5 = 0.375, green/blue 0.25
    //   ScaleHalf then AddRed -> red 0.5 * 0.5 + 0.25   = 0.5,   green/blue 0.25
    NSString *forward = make_preset(@"SortForward.ini",
                                    @[ @"AddRed@AddRed.fx", @"ScaleHalf@ScaleHalf.fx" ],
                                    @"AddRed,ScaleHalf", nil, nil);
    fnv_reshade_configure(forward.stringByDeletingLastPathComponent.UTF8String, forward.UTF8String);
    check("Sort: forward preset enabled", fnv_reshade_is_enabled() == 1);
    id<MTLTexture> input = make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8);
    id<MTLTexture> output = run_apply(input, 1.0 / 60.0);
    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 4, 4, pixel)) {
        check_pixel("Sort: AddRed before ScaleHalf", pixel, 0.375f, 0.25f, 0.25f, 1.0f, 0.03f);
    } else {
        check("Sort: forward readback succeeded", NO);
    }

    NSString *reversed = make_preset(@"SortReversed.ini",
                                     @[ @"AddRed@AddRed.fx", @"ScaleHalf@ScaleHalf.fx" ],
                                     @"ScaleHalf,AddRed", nil, nil);
    fnv_reshade_configure(reversed.stringByDeletingLastPathComponent.UTF8String, reversed.UTF8String);
    check("Sort: reversed preset enabled", fnv_reshade_is_enabled() == 1);
    output = run_apply(make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8), 1.0 / 60.0);
    if (fetch_pixel(output, 4, 4, pixel)) {
        check_pixel("Sort: ScaleHalf before AddRed", pixel, 0.5f, 0.25f, 0.25f, 1.0f, 0.03f);
    } else {
        check("Sort: reversed readback succeeded", NO);
    }
}

static void test_toggle_and_cache(void) {
    fprintf(stderr, "\n--- 6. Toggle + disk cache ---\n");
    NSString *preset = make_preset(@"Source.ini", @[ @"Noop@Source.fx" ], nil, nil, nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Toggle: runtime enabled", fnv_reshade_is_enabled() == 1);

    // The first configure above must have written a cache entry.
    NSArray<NSString *> *cacheFiles = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:[FNVReShade cacheDirectory].path error:NULL];
    NSUInteger jsonCount = 0;
    NSDate *newest = nil;
    for (NSString *name in cacheFiles) {
        if ([name.pathExtension isEqualToString:@"json"]) {
            jsonCount++;
            NSDictionary *attributes = [[NSFileManager defaultManager]
                attributesOfItemAtPath:[[FNVReShade cacheDirectory].path stringByAppendingPathComponent:name]
                                 error:NULL];
            NSDate *modified = attributes[NSFileModificationDate];
            if (!newest || [modified compare:newest] == NSOrderedDescending) newest = modified;
        }
    }
    check("Cache: at least one JSON module cached", jsonCount > 0);

    // Toggling off must return the source texture untouched (zero GPU work).
    fnv_reshade_set_effects_toggled(0);
    check("Toggle: effects_toggled reports off", fnv_reshade_effects_toggled() == 0);
    id<MTLTexture> input = make_input(0.25f, 0.5f, 0.75f, 1.0f, 8, 8);
    id<MTLTexture> output = run_apply(input, 1.0 / 60.0);
    check("Toggle: off returns the source texture", output == input);
    check("Toggle: is_enabled is unaffected by the toggle", fnv_reshade_is_enabled() == 1);
    fnv_reshade_set_effects_toggled(1);
    check("Toggle: effects_toggled reports on", fnv_reshade_effects_toggled() == 1);

    // Re-configuring must reuse the cache instead of recompiling.
    NSDate *before = newest;
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Cache: second configure keeps the runtime enabled", fnv_reshade_is_enabled() == 1);
    cacheFiles = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[FNVReShade cacheDirectory].path
                                                                   error:NULL];
    NSDate *after = nil;
    for (NSString *name in cacheFiles) {
        if (![name.pathExtension isEqualToString:@"json"]) continue;
        NSDictionary *attributes = [[NSFileManager defaultManager]
            attributesOfItemAtPath:[[FNVReShade cacheDirectory].path stringByAppendingPathComponent:name]
                             error:NULL];
        NSDate *modified = attributes[NSFileModificationDate];
        if (!after || [modified compare:after] == NSOrderedDescending) after = modified;
    }
    check("Cache: second configure did not rewrite the cache entry",
          after != nil && before != nil && [after isEqualToDate:before]);

    id<MTLTexture> passthrough = run_apply(input, 1.0 / 60.0);
    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(passthrough, 4, 4, pixel)) {
        check_pixel("Toggle: passthrough shader after re-configure", pixel, 0.25f, 0.5f, 0.75f, 1.0f, 0.03f);
    } else {
        check("Toggle: passthrough readback succeeded", NO);
    }
}

static void test_definitions_and_dynamic_uniforms(void) {
    fprintf(stderr, "\n--- 7. PreprocessorDefinitions + dynamic uniforms ---\n");
    NSString *preset = make_preset(@"Macro.ini", @[ @"Flags@Macro.fx" ], nil,
                                   @"PreprocessorDefinitions=MACBETH_TEST_GREEN=1\n", nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Definitions: runtime enabled", fnv_reshade_is_enabled() == 1);

    id<MTLTexture> output = run_apply(make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8), 1.0 / 60.0);
    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 4, 4, pixel)) {
        check_pixel("Definitions: MACBETH_TEST_GREEN selected the green branch",
                    pixel, 0.0f, 1.0f, 0.0f, 1.0f, 0.02f);
    } else {
        check("Definitions: readback succeeded", NO);
    }

    NSString *plain = make_preset(@"MacroPlain.ini", @[ @"Flags@Macro.fx" ], nil, nil, nil);
    fnv_reshade_configure(plain.stringByDeletingLastPathComponent.UTF8String, plain.UTF8String);
    output = run_apply(make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8), 1.0 / 60.0);
    if (fetch_pixel(output, 4, 4, pixel)) {
        check_pixel("Definitions: without the macro the other branch runs",
                    pixel, 1.0f, 0.0f, 1.0f, 1.0f, 0.02f);
    } else {
        check("Definitions: second readback succeeded", NO);
    }

    // framecount must advance on every frame (and therefore change every frame).
    NSString *parity = make_preset(@"Parity.ini", @[ @"Parity@Macro.fx" ], nil, nil, nil);
    fnv_reshade_configure(parity.stringByDeletingLastPathComponent.UTF8String, parity.UTF8String);
    check("Dynamic: parity preset enabled", fnv_reshade_is_enabled() == 1);
    float first[4] = { -1, -1, -1, -1 };
    float second[4] = { -1, -1, -1, -1 };
    id<MTLTexture> firstOut = run_apply(make_input(1.0f, 1.0f, 1.0f, 1.0f, 8, 8), 1.0 / 60.0);
    fetch_pixel(firstOut, 4, 4, first);
    id<MTLTexture> secondOut = run_apply(make_input(1.0f, 1.0f, 1.0f, 1.0f, 8, 8), 1.0 / 60.0);
    fetch_pixel(secondOut, 4, 4, second);
    check("Dynamic: framecount parity flips between frames",
          fabsf(first[0] - second[0]) > 0.9f);
    check("Dynamic: framecount values are 0/1",
          (fabsf(first[0]) < 0.02f || fabsf(first[0] - 1.0f) < 0.02f) &&
          (fabsf(second[0]) < 0.02f || fabsf(second[0] - 1.0f) < 0.02f));
}

static void test_srgb_sampler_and_write(void) {
    fprintf(stderr, "\n--- 11. sRGB sampler view + SrgbWriteEnable ---\n");
    // A linear-stored 0.5 is ~0.735 when sampled through an sRGB view.
    NSString *srgb = make_preset(@"Srgb.ini", @[ @"SrgbRead@Srgb.fx" ], nil, nil, nil);
    fnv_reshade_configure(srgb.stringByDeletingLastPathComponent.UTF8String, srgb.UTF8String);
    check("sRGB: sRGB preset enabled", fnv_reshade_is_enabled() == 1);
    id<MTLTexture> output = run_apply(make_input(0.0f, 0.0f, 0.0f, 1.0f, 8, 8), 1.0 / 60.0);
    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 4, 4, pixel)) {
        // The effect writes 0.5 into an RGBA8Unorm target (byte 128). Sampling
        // it through an sRGB view decodes that byte as sRGB -> 0.2159.
        check("sRGB: sRGBTexture=TRUE decodes stored 0.5 as sRGB",
              fabsf(pixel[0] - 0.2159f) < 0.02f);
    } else {
        check("sRGB: readback succeeded", NO);
    }

    NSString *linear = make_preset(@"Linear.ini", @[ @"LinearRead@Srgb.fx" ], nil, nil, nil);
    fnv_reshade_configure(linear.stringByDeletingLastPathComponent.UTF8String, linear.UTF8String);
    check("sRGB: linear preset enabled", fnv_reshade_is_enabled() == 1);
    output = run_apply(make_input(0.0f, 0.0f, 0.0f, 1.0f, 8, 8), 1.0 / 60.0);
    if (fetch_pixel(output, 4, 4, pixel)) {
        check("sRGB: SRGBTexture=FALSE keeps 0.5 raw", fabsf(pixel[0] - 0.5f) < 0.02f);
    } else {
        check("sRGB: linear readback succeeded", NO);
    }

    // SrgbWriteEnable only changes the colour-space framing of the same value.
    NSString *write = make_preset(@"SrgbWrite.ini", @[ @"SrgbWrite@SrgbWrite.fx" ], nil, nil, nil);
    fnv_reshade_configure(write.stringByDeletingLastPathComponent.UTF8String, write.UTF8String);
    check("sRGB: SrgbWriteEnable preset enabled", fnv_reshade_is_enabled() == 1);
    output = run_apply(make_input(0.25f, 0.5f, 0.75f, 1.0f, 8, 8), 1.0 / 60.0);
    check("sRGB: SrgbWriteEnable apply produced a texture", output != nil);
    if (fetch_pixel(output, 4, 4, pixel)) {
        check("sRGB: SrgbWriteEnable keeps the encode/decode round-trip stable",
              fabsf(pixel[0] - 0.25f) < 0.03f && fabsf(pixel[1] - 0.5f) < 0.03f &&
              fabsf(pixel[2] - 0.75f) < 0.03f);
    } else {
        check("sRGB: SrgbWriteEnable readback succeeded", NO);
    }
}

static void test_bare_technique_name(void) {
    fprintf(stderr, "\n--- 10. Bare technique name (no @Shader.fx) ---\n");
    NSString *preset = make_preset(@"Bare.ini", @[ @"Tint" ], nil, nil,
                                   @{ @"Tint.fx": @{ @"TintColor": @"1.0, 0.0, 0.0" } });
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Bare: runtime enabled", fnv_reshade_is_enabled() == 1);
    id<MTLTexture> output = run_apply(make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8), 1.0 / 60.0);
    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 4, 4, pixel)) {
        check("Bare: technique found by scanning Shaders/", pixel[0] > 0.4f && pixel[1] < 0.02f);
    } else {
        check("Bare: readback succeeded", NO);
    }
}

static void test_depth_and_full_size_target(void) {
    fprintf(stderr, "\n--- 9. DEPTH fallback + full-size custom target ---\n");
    NSString *preset = make_preset(@"Depth.ini", @[ @"DepthAndTarget@DepthTarget.fx" ], nil, nil, nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Depth: runtime enabled", fnv_reshade_is_enabled() == 1);

    id<MTLTexture> output = run_apply(make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8), 1.0 / 60.0);
    check("Depth: apply produced a texture", output != nil);
    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 4, 4, pixel)) {
        // Pass 0 samples the 1x1 white R32Float DEPTH fallback (depth == 1.0, so
        // 1 - depth == 0) into the full-size custom RGBA8 target, and pass 1
        // copies that target back out: black proves both paths ran.
        check_pixel("Depth: white R32Float fallback -> 1 - depth == 0 through a full-size target",
                    pixel, 0.0f, 0.0f, 0.0f, 1.0f, 0.02f);
    } else {
        check("Depth: readback succeeded", NO);
    }
}

// ---------------------------------------------------------------------------
// Stage R3B: scene depth (DEPTH binding, format/MSAA normalization, DisplayDepth)
// ---------------------------------------------------------------------------

// Depth-only vertex stage used to write known depth values into test textures.
// cfg.x > 0.5 selects a horizontal gradient (0.5 .. 1.0 over the screen), else cfg.y.
static id<MTLLibrary> depth_library(void) {
    static id<MTLLibrary> library;
    if (!library) {
        NSString *source =
            @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct DV { float4 p [[position]]; };\n"
            "vertex DV dep_vs(uint vid [[vertex_id]], constant float4 &cfg [[buffer(0)]]) {\n"
            "    float2 q = float2((vid << 1) & 2, vid & 2);\n"
            "    float2 xy = q * 2.0 - 1.0;\n"
            "    DV o;\n"
            "    o.p = float4(xy, cfg.x > 0.5 ? 0.5 + (xy.x + 1.0) * 0.25 : cfg.y, 1.0);\n"
            "    return o;\n"
            "}\n";
        NSError *error = nil;
        library = [g_device newLibraryWithSource:source options:nil error:&error];
        if (!library) fprintf(stderr, "FATAL: depth test shader: %s\n", error.localizedDescription.UTF8String);
    }
    return library;
}

// A private depth texture usable as render target and sampled by the runtime.
static id<MTLTexture> make_depth_target(MTLPixelFormat format, NSUInteger width, NSUInteger height,
                                        NSUInteger samples) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor new];
    desc.pixelFormat = format;
    desc.width = width;
    desc.height = height;
    if (samples > 1) {
        desc.textureType = MTLTextureType2DMultisample;
        desc.sampleCount = samples;
    } else {
        desc.textureType = MTLTextureType2D;
    }
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModePrivate;
    return [g_device newTextureWithDescriptor:desc];
}

// Clears the depth (and stencil, for combined formats) to clearValue, then, when
// mode != 0, draws full-screen depth: mode 1 writes the constant z, mode 2 a
// horizontal gradient. Covers every sample of multisampled targets.
static void render_depth(id<MTLTexture> depth, double clearValue, int mode, float z) {
    const BOOL combined = depth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.depthAttachment.texture = depth;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = clearValue;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    if (combined) {
        rp.stencilAttachment.texture = depth;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.clearStencil = 0;
        rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
    }

    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:rp];
    if (mode != 0) {
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = [depth_library() newFunctionWithName:@"dep_vs"];
        desc.depthAttachmentPixelFormat = depth.pixelFormat;
        if (combined) desc.stencilAttachmentPixelFormat = depth.pixelFormat;
        desc.rasterSampleCount = depth.sampleCount;
        NSError *error = nil;
        id<MTLRenderPipelineState> pipeline = [g_device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!pipeline) {
            fprintf(stderr, "FAIL: depth pipeline: %s\n", error.localizedDescription.UTF8String);
        } else {
            MTLDepthStencilDescriptor *dsDesc = [MTLDepthStencilDescriptor new];
            dsDesc.depthCompareFunction = MTLCompareFunctionAlways;
            dsDesc.depthWriteEnabled = YES;
            [encoder setDepthStencilState:[g_device newDepthStencilStateWithDescriptor:dsDesc]];
            [encoder setRenderPipelineState:pipeline];
            const float cfg[4] = { mode == 2 ? 1.0f : 0.0f, z, 0.0f, 0.0f };
            [encoder setVertexBytes:cfg length:sizeof cfg atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
    }
    [encoder endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
}

// fnv_reshade_apply_with_depth() wrapper that returns the produced texture (or nil).
static id<MTLTexture> run_apply_depth(id<MTLTexture> input, id<MTLTexture> depth, double dt) {
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    if (!cb) return nil;
    void *result = fnv_reshade_apply_with_depth((__bridge void *)g_device, (__bridge void *)cb,
                                                (__bridge void *)input, (__bridge void *)depth, dt);
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "FAIL: depth command buffer status %ld (%s)\n", (long)cb.status,
                cb.error.localizedDescription.UTF8String);
        return nil;
    }
    return (__bridge id<MTLTexture>)result;
}

static void configure_preset(NSString *preset) {
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
}

// (17) DEPTH binding of single-sample and MSAA scene depth. DepthTarget.fx writes
// 1 - depth into the blue channel, so the expected blue is 1 - depth.
static void test_depth_formats(void) {
    fprintf(stderr, "\n--- 17. DEPTH binding: Depth32Float, Depth32Float_Stencil8, MSAA 4x ---\n");
    NSString *preset = make_preset(@"DepthFormats.ini", @[ @"DepthAndTarget@DepthTarget.fx" ], nil, nil, nil);
    configure_preset(preset);
    check("DepthFormats: runtime enabled", fnv_reshade_is_enabled() == 1);
    id<MTLTexture> input = make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8);
    float pixel[4] = { 0, 0, 0, 0 };

    id<MTLTexture> d32 = make_depth_target(MTLPixelFormatDepth32Float, 8, 8, 1);
    render_depth(d32, 0.25, 0, 0.0f);
    id<MTLTexture> out = run_apply_depth(input, d32, 1.0 / 60.0);
    check("DepthFormats: Depth32Float apply produced a texture", out != nil && out != input);
    if (fetch_pixel(out, 4, 4, pixel))
        check_pixel("Depth32Float cleared to 0.25 -> 1 - depth == 0.75", pixel, 0.0f, 0.0f, 0.75f, 1.0f, 0.02f);

    id<MTLTexture> d32s8 = make_depth_target(MTLPixelFormatDepth32Float_Stencil8, 8, 8, 1);
    render_depth(d32s8, 0.40, 0, 0.0f);
    out = run_apply_depth(input, d32s8, 1.0 / 60.0);
    if (fetch_pixel(out, 4, 4, pixel))
        check_pixel("Depth32Float_Stencil8 cleared to 0.40 -> 1 - depth == 0.60", pixel, 0.0f, 0.0f, 0.60f, 1.0f, 0.02f);
    else
        check("Depth32Float_Stencil8 readback succeeded", NO);

    id<MTLTexture> msaa = make_depth_target(MTLPixelFormatDepth32Float, 8, 8, 4);
    check("MSAA: 4x depth target allocated", msaa != nil && msaa.sampleCount == 4);
    render_depth(msaa, 1.0, 1, 0.30f);
    out = run_apply_depth(input, msaa, 1.0 / 60.0);
    if (fetch_pixel(out, 4, 4, pixel))
        check_pixel("MSAA 4x Depth32Float drawn at 0.30 -> resolved 1 - depth == 0.70", pixel, 0.0f, 0.0f, 0.70f, 1.0f, 0.02f);
    else
        check("MSAA readback succeeded", NO);
}

// (d) fnv_reshade_needs_depth(): color-only, DEPTH preset, and DisplayDepth preview.
static void test_needs_depth(void) {
    fprintf(stderr, "\n--- 18. fnv_reshade_needs_depth() ---\n");
    fnv_reshade_set_effects_toggled(1);
    fnv_reshade_set_depth_preview(0);

    NSString *color = make_preset(@"NeedsColor.ini", @[ @"Tint@Tint.fx" ], nil, nil, nil);
    configure_preset(color);
    check("NeedsDepth: color-only preset does not need depth", fnv_reshade_needs_depth() == 0);

    NSString *depth = make_preset(@"NeedsDepth.ini", @[ @"DepthAndTarget@DepthTarget.fx" ], nil, nil, nil);
    configure_preset(depth);
    check("NeedsDepth: DEPTH preset needs depth", fnv_reshade_needs_depth() == 1);

    fnv_reshade_set_effects_toggled(0);
    check("NeedsDepth: effects toggled off, DEPTH preset no longer needs depth", fnv_reshade_needs_depth() == 0);
    fnv_reshade_set_effects_toggled(1);

    configure_preset(color);
    fnv_reshade_set_depth_preview(1);
    check("NeedsDepth: DisplayDepth preview reported on", fnv_reshade_depth_preview() == 1);
    check("NeedsDepth: DisplayDepth preview needs depth", fnv_reshade_needs_depth() == 1);
    fnv_reshade_set_depth_preview(0);
    check("NeedsDepth: preview off -> color-only preset needs no depth", fnv_reshade_needs_depth() == 0);
}

// (e) DisplayDepth preview with no active effects (the runtime is disabled).
static void test_display_depth_preview(void) {
    fprintf(stderr, "\n--- 19. DisplayDepth preview on a depth gradient (no effects active) ---\n");
    fnv_reshade_set_effects_toggled(1);
    // The only technique is missing, so no effect is active and the runtime is disabled.
    NSString *preset = make_preset(@"NoEffects.ini", @[ @"Missing@NoSuchEffect.fx" ], nil, nil, nil);
    configure_preset(preset);
    check("DisplayDepth: runtime disabled without active effects", fnv_reshade_is_enabled() == 0);

    // Depth gradient 0.5 (left edge) .. 1.0 (right edge), 16x16.
    id<MTLTexture> depth = make_depth_target(MTLPixelFormatDepth32Float, 16, 16, 1);
    render_depth(depth, 1.0, 2, 0.0f);
    id<MTLTexture> input = make_input(0.5f, 0.5f, 0.5f, 1.0f, 16, 16);

    fnv_reshade_set_depth_preview(1);
    id<MTLTexture> out = run_apply_depth(input, depth, 1.0 / 60.0);
    check("DisplayDepth: preview ran with no effects active", out != nil && out != input);

    float left1[4] = { 0 }, left7[4] = { 0 }, right9[4] = { 0 }, right14[4] = { 0 };
    const BOOL read = fetch_pixel(out, 1, 8, left1) && fetch_pixel(out, 7, 8, left7) &&
                      fetch_pixel(out, 9, 8, right9) && fetch_pixel(out, 14, 8, right14);
    check("DisplayDepth: preview readback succeeded", read);
    if (read) {
        fprintf(stderr, "DisplayDepth samples: left(1)=%.3f left(7)=%.3f normal(9)=%.3f,%.3f normal(14)=%.3f,%.3f\n",
                left1[0], left7[0], right9[0], right9[1], right14[0], right14[1]);
        check("DisplayDepth: linearized depth is non-uniform across the left half",
              fabsf(left1[0] - left7[0]) > 0.05f);
        check("DisplayDepth: screen-space normals vary across the right half",
              fabsf(right9[0] - right14[0]) > 0.1f);
    }

    // Off again: with no effects the runtime hands back the source untouched.
    fnv_reshade_set_depth_preview(0);
    check("DisplayDepth: preview off returns the source unchanged", run_apply_depth(input, depth, 1.0 / 60.0) == input);
}

// (f) Depth options persist through fnv_reshade_save_preset() and keep the DEPTH effect working.
static void test_depth_options_persist(void) {
    fprintf(stderr, "\n--- 20. fnv_reshade_set_depth_options() persistence ---\n");
    NSString *preset = make_preset(@"DepthOptions.ini", @[ @"DepthAndTarget@DepthTarget.fx" ], nil, nil, nil);
    configure_preset(preset);
    fnv_reshade_set_depth_options(1, 0, 0, 500.0f);
    check("DepthOptions: save_preset succeeded", fnv_reshade_save_preset() == 1);

    NSString *text = [NSString stringWithContentsOfFile:@(fnv_reshade_active_preset_path())
                                               encoding:NSUTF8StringEncoding error:NULL] ?: @"";
    check("DepthOptions: RESHADE_DEPTH_INPUT_IS_REVERSED=1 persisted",
          [text containsString:@"RESHADE_DEPTH_INPUT_IS_REVERSED=1"]);
    check("DepthOptions: RESHADE_DEPTH_LINEARIZATION_FAR_PLANE=500 persisted",
          [text containsString:@"RESHADE_DEPTH_LINEARIZATION_FAR_PLANE=500"]);
    check("DepthOptions: RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN=0 persisted",
          [text containsString:@"RESHADE_DEPTH_INPUT_IS_UPSIDE_DOWN=0"]);

    // The DEPTH effect was recompiled with the new definitions and still binds depth.
    id<MTLTexture> depth = make_depth_target(MTLPixelFormatDepth32Float, 8, 8, 1);
    render_depth(depth, 0.25, 0, 0.0f);
    id<MTLTexture> out = run_apply_depth(make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8), depth, 1.0 / 60.0);
    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(out, 4, 4, pixel))
        check_pixel("DepthOptions: recompiled DEPTH effect still renders 1 - depth == 0.75", pixel, 0.0f, 0.0f, 0.75f, 1.0f, 0.02f);
    else
        check("DepthOptions: readback after recompile succeeded", NO);

    fnv_reshade_set_depth_options(0, 0, 0, 1000.0f);
    fnv_reshade_save_preset();
}

static NSUInteger cache_json_count(void) {
    NSArray<NSString *> *entries = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:[FNVReShade cacheDirectory].path error:NULL];
    NSUInteger count = 0;
    for (NSString *name in entries) {
        if ([name.pathExtension isEqualToString:@"json"]) count++;
    }
    return count;
}

static void test_header_invalidates_cache(void) {
    fprintf(stderr, "\n--- 8. .fxh edit invalidates the disk cache ---\n");
    NSString *preset = make_preset(@"Header.ini", @[ @"Tint@Tint.fx" ], nil, nil,
                                   @{ @"Tint.fx": @{ @"TintColor": @"0.0, 1.0, 0.0" } });
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Header: runtime enabled before the edit", fnv_reshade_is_enabled() == 1);
    const NSUInteger before = cache_json_count();
    check("Header: cache entry exists before the edit", before > 0);

    // Bump the header mtime: the cache key includes every .fxh mtime.
    NSString *header = [shaders_dir() stringByAppendingPathComponent:@"ReShade.fxh"];
    NSDate *now = [NSDate dateWithTimeIntervalSinceNow:5.0];
    [[NSFileManager defaultManager] setAttributes:@{ NSFileModificationDate: now }
                                     ofItemAtPath:header error:NULL];

    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Header: runtime still enabled after the edit", fnv_reshade_is_enabled() == 1);
    const NSUInteger after = cache_json_count();
    check("Header: editing the header produced a new cache entry", after > before);

    // Restore the original mtime so later runs start from a clean state.
    [[NSFileManager defaultManager] setAttributes:@{ NSFileModificationDate: [NSDate dateWithTimeIntervalSinceNow:-5.0] }
                                     ofItemAtPath:header error:NULL];
}
// ---------------------------------------------------------------------------
// Stage R2B-1: live editing, preset persistence, overlay, shader packs
// ---------------------------------------------------------------------------

// (1) Live uniform mutation + reset change the GPU output without reconfiguring.
static void test_live_uniform_edit(void) {
    fprintf(stderr, "\n--- 12. Live uniform edit (no reconfigure) ---\n");
    NSString *preset = make_preset(@"Live.ini", @[ @"Tint@Tint.fx" ], nil, nil, nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Live: runtime enabled", fnv_reshade_is_enabled() == 1);

    id<MTLTexture> input = make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8);
    float pixel[4] = { 0, 0, 0, 0 };
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Live: default TintColor keeps gray", pixel, 0.5f, 0.5f, 0.5f, 1.0f, 0.03f);

    const float green[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    check("Live: set_uniform_value succeeds",
          fnv_reshade_set_uniform_value("Tint.fx", "TintColor", green, 3) == 1);
    check("Live: set_uniform_value rejects unknown uniforms",
          fnv_reshade_set_uniform_value("Tint.fx", "NoSuchUniform", green, 3) == 0);

    // The very next apply must show the new value: the runtime repacked the
    // already-allocated uniform block instead of recompiling anything.
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Live: green tint applied without reconfigure", pixel, 0.0f, 0.5f, 0.0f, 1.0f, 0.03f);

    const float blue[4] = { 0.0f, 0.0f, 1.0f, 0.0f };
    check("Live: second edit succeeds", fnv_reshade_set_uniform_value("Tint.fx", "TintColor", blue, 3) == 1);
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Live: blue tint applied", pixel, 0.0f, 0.0f, 0.5f, 1.0f, 0.03f);

    check("Live: reset_uniform_value succeeds", fnv_reshade_reset_uniform_value("Tint.fx", "TintColor") == 1);
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Live: reset restores the .fx default (gray)", pixel, 0.5f, 0.5f, 0.5f, 1.0f, 0.03f);

    // Edit before the GPU state exists (fresh configure) must survive the
    // lazy allocation path as well.
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Live: edit right after configure succeeds",
          fnv_reshade_set_uniform_value("Tint.fx", "TintColor", green, 3) == 1);
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Live: edit before first frame is honored", pixel, 0.0f, 0.5f, 0.0f, 1.0f, 0.03f);
}

// (2) Disable / re-enable / reorder techniques live.
static void test_live_technique_toggle(void) {
    fprintf(stderr, "\n--- 13. Live technique toggle + reorder ---\n");
    NSString *preset = make_preset(@"LiveSort.ini", @[ @"AddRed@AddRed.fx", @"ScaleHalf@ScaleHalf.fx" ],
                                    @"AddRed,ScaleHalf", nil, nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Tech: runtime enabled", fnv_reshade_is_enabled() == 1);

    id<MTLTexture> input = make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8);
    float pixel[4] = { 0, 0, 0, 0 };
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Tech: AddRed then ScaleHalf -> 0.375", pixel, 0.375f, 0.25f, 0.25f, 1.0f, 0.03f);

    check("Tech: disable ScaleHalf", fnv_reshade_set_technique_enabled("ScaleHalf", 0) == 1);
    check("Tech: still enabled with one technique", fnv_reshade_is_enabled() == 1);
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Tech: only AddRed runs -> red 0.75", pixel, 0.75f, 0.5f, 0.5f, 1.0f, 0.03f);

    check("Tech: re-enable ScaleHalf", fnv_reshade_set_technique_enabled("ScaleHalf", 1) == 1);
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Tech: order preserved after re-enable -> 0.375", pixel, 0.375f, 0.25f, 0.25f, 1.0f, 0.03f);

    check("Tech: move ScaleHalf up", fnv_reshade_move_technique("ScaleHalf", -1) == 1);
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Tech: ScaleHalf then AddRed -> red 0.5", pixel, 0.5f, 0.25f, 0.25f, 1.0f, 0.03f);
    check("Tech: moving past the top fails cleanly", fnv_reshade_move_technique("ScaleHalf", -1) == 0);
    check("Tech: unknown technique not found", fnv_reshade_set_technique_enabled("DoesNotExist", 1) == 0);

    check("Tech: disable AddRed", fnv_reshade_set_technique_enabled("AddRed", 0) == 1);
    check("Tech: disable ScaleHalf", fnv_reshade_set_technique_enabled("ScaleHalf", 0) == 1);
    check("Tech: last technique off -> runtime disabled", fnv_reshade_is_enabled() == 0);
    id<MTLTexture> untouched = run_apply(input, 1.0 / 60.0);
    check("Tech: disabled runtime returns the source texture", untouched == input);

    check("Tech: enable a technique that was never in the preset (Passthrough)",
          fnv_reshade_set_technique_enabled("Passthrough", 1) == 1);
    check("Tech: runtime re-enabled", fnv_reshade_is_enabled() == 1);
    fetch_pixel(run_apply(input, 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Tech: Passthrough keeps the source", pixel, 0.5f, 0.5f, 0.5f, 1.0f, 0.03f);
}

// (3) savePreset writes a ReShade .ini that reconfigures to the same GPU output.
static void test_save_preset_roundtrip(void) {
    fprintf(stderr, "\n--- 14. savePreset .ini round-trip ---\n");
    NSString *preset = make_preset(@"Round.ini", @[ @"Tint@Tint.fx", @"ScaleHalf@ScaleHalf.fx" ], nil,
                                   @"PreprocessorDefinitions=MACBETH_ROUNDTRIP=1\n", nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Save: runtime enabled", fnv_reshade_is_enabled() == 1);

    const float tint[4] = { 1.0f, 0.5f, 0.25f, 0.0f };
    check("Save: live edit", fnv_reshade_set_uniform_value("Tint.fx", "TintColor", tint, 3) == 1);
    check("Save: disable ScaleHalf", fnv_reshade_set_technique_enabled("ScaleHalf", 0) == 1);
    check("Save: save_preset succeeds", fnv_reshade_save_preset() == 1);

    NSString *text = [NSString stringWithContentsOfFile:preset encoding:NSUTF8StringEncoding error:NULL];
    fprintf(stderr, "saved preset:\n%s", text.UTF8String);
    check("Save: preset file rewritten", text.length > 0);
    check("Save: Techniques= lists only the enabled technique",
          [text containsString:@"Techniques=Tint@Tint.fx"] && ![text containsString:@"Techniques=Tint@Tint.fx,ScaleHalf"]);
    check("Save: TechniqueSorting= keeps the whole catalog",
          [text containsString:@"TechniqueSorting=Tint@Tint.fx,ScaleHalf@ScaleHalf.fx"]);
    check("Save: PreprocessorDefinitions preserved",
          [text containsString:@"PreprocessorDefinitions=MACBETH_ROUNDTRIP=1"]);
    check("Save: [Tint.fx] section carries the edited uniform",
          [text containsString:@"[Tint.fx]"] && [text containsString:@"TintColor="]);

    // Reconfigure from disk: the saved override must reach the GPU.
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    check("Save: reconfigured runtime enabled", fnv_reshade_is_enabled() == 1);
    id<MTLTexture> output = run_apply(make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8), 1.0 / 60.0);
    float pixel[4] = { 0, 0, 0, 0 };
    if (fetch_pixel(output, 4, 4, pixel)) {
        // 0.5 * (1.0, 0.5, 0.25) == (0.5, 0.25, 0.125); ScaleHalf stays off.
        check_pixel("Save: persisted uniform value rendered on GPU", pixel, 0.5f, 0.25f, 0.125f, 1.0f, 0.03f);
    } else {
        check("Save: readback succeeded", NO);
    }

    // No active preset: save lands in <Presets>/<game>/Default.ini.
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, "");
    check("Save: configure with empty preset keeps the game dir", fnv_reshade_is_enabled() == 0);
    fnv_reshade_set_technique_enabled("Tint", 1);
    check("Save: save without active preset writes Default.ini", fnv_reshade_save_preset() == 1);
    NSString *def = [presets_dir() stringByAppendingPathComponent:@"Default.ini"];
    check("Save: Default.ini exists", [NSFileManager.defaultManager fileExistsAtPath:def]);
    check("Save: Default.ini became the active preset",
          strcmp(fnv_reshade_active_preset_path(), def.UTF8String) == 0);

    // create_preset: sanitizes and configures.
    check("Save: create_preset succeeds", fnv_reshade_create_preset("My: Cool/Preset") == 1);
    NSString *created = [presets_dir() stringByAppendingPathComponent:@"My_ Cool_Preset.ini"];
    check("Save: sanitized preset file created", [NSFileManager.defaultManager fileExistsAtPath:created]);
    check("Save: created preset is active",
          strcmp(fnv_reshade_active_preset_path(), created.UTF8String) == 0);

    // fnv_reshade_reload re-reads the preset from disk.
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);
    fnv_reshade_reload();
    check("Save: reload keeps the runtime enabled", fnv_reshade_is_enabled() == 1);
}

static void test_overlay(void) {
    fprintf(stderr, "\n--- 15. Overlay toggle + draw_overlay ---\n");
    check("Overlay: available (ABI 2)", fnv_reshade_overlay_is_available() == 1);
    check("Overlay: [FNVReShade isOverlayAvailable] agrees", [FNVReShade isOverlayAvailable] == YES);
    if (!fnv_reshade_overlay_is_available()) return;
    check("Overlay: hidden initially", fnv_reshade_overlay_is_visible() == 0);

    // A configured preset gives the overlay a model to draw (banner + window).
    NSString *preset = make_preset(@"Overlay.ini", @[ @"Tint@Tint.fx" ], nil, nil, nil);
    fnv_reshade_configure(preset.stringByDeletingLastPathComponent.UTF8String, preset.UTF8String);

    __block NSInteger notifications = 0;
    id<NSObject> observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:FNVReShadeOverlayVisibilityDidChangeNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) { (void)note; notifications++; }];

    // Startup banner is armed -> wants_present is 1 without the window.
    check("Overlay: banner requests a present", fnv_reshade_overlay_wants_present() == 1);
    fnv_reshade_overlay_toggle();
    check("Overlay: visible after toggle", fnv_reshade_overlay_is_visible() == 1);

    // Feed some input (exercises the event queue path) and draw a frame into
    // a cleared target; the Dear ImGui window must leave non-black pixels.
    fnv_reshade_overlay_mouse_move(40.0f, 40.0f);
    fnv_reshade_overlay_mouse_button(0, 1);
    fnv_reshade_overlay_mouse_button(0, 0);
    fnv_reshade_overlay_mouse_scroll(0.0f, -1.0f);
    fnv_reshade_overlay_key(53, 1, 0);
    fnv_reshade_overlay_key(53, 0, 0);
    fnv_reshade_overlay_char('a');

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:640 height:480 mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> target = [g_device newTextureWithDescriptor:desc];
    NSMutableData *clear = [NSMutableData dataWithLength:640 * 480 * 4];
    [target replaceRegion:MTLRegionMake2D(0, 0, 640, 480) mipmapLevel:0
                withBytes:clear.bytes bytesPerRow:640 * 4];

    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    fnv_reshade_draw_overlay((__bridge void *)g_device, (__bridge void *)cb, (__bridge void *)target, 640.0f, 480.0f, 1.0f, 1.0 / 60.0f);
    [cb commit];
    [cb waitUntilCompleted];
    check("Overlay: command buffer completed", cb.status == MTLCommandBufferStatusCompleted);

    NSUInteger lit = 0;
    uint8_t *bytes = (uint8_t *)clear.mutableBytes;
    [target getBytes:bytes bytesPerRow:640 * 4 fromRegion:MTLRegionMake2D(0, 0, 640, 480) mipmapLevel:0];
    for (NSUInteger i = 0; i < 640 * 480; i++) {
        if (bytes[i * 4] || bytes[i * 4 + 1] || bytes[i * 4 + 2]) lit++;
    }
    check("Overlay: drew non-black pixels", lit > 1000);

    // 1x: io.DisplaySize == target size in points, texture == 640x480 px.
    float mDispW = 0.0f, mDispH = 0.0f;
    int mTexW = 0, mTexH = 0;
    fnv_reshade_overlay_get_metrics(&mDispW, &mDispH, &mTexW, &mTexH);
    check("Overlay metrics 1x: display 640x480", fabsf(mDispW - 640.0f) < 0.5f && fabsf(mDispH - 480.0f) < 0.5f);
    check("Overlay metrics 1x: texture 640x480", mTexW == 640 && mTexH == 480);

    // A second frame (steady state) must also be clean under MTL_DEBUG_LAYER.
    cb = [g_queue commandBuffer];
    fnv_reshade_draw_overlay((__bridge void *)g_device, (__bridge void *)cb, (__bridge void *)target, 640.0f, 480.0f, 1.0f, 1.0 / 60.0f);
    [cb commit];
    [cb waitUntilCompleted];
    check("Overlay: second frame completed", cb.status == MTLCommandBufferStatusCompleted);

    // Retina: 320x240 points at 2x -> a 640x480 pixel target (same texture).
    cb = [g_queue commandBuffer];
    fnv_reshade_draw_overlay((__bridge void *)g_device, (__bridge void *)cb, (__bridge void *)target, 320.0f, 240.0f, 2.0f, 1.0 / 60.0f);
    [cb commit];
    [cb waitUntilCompleted];
    check("Overlay: 2x scale_factor frame completed (scissor clamped to the pass)", cb.status == MTLCommandBufferStatusCompleted);

    // 2x: display = texture / scale (320x240 points), texture stays 640x480 px.
    fnv_reshade_overlay_get_metrics(&mDispW, &mDispH, &mTexW, &mTexH);
    check("Overlay metrics 2x: display 320x240", fabsf(mDispW - 320.0f) < 0.5f && fabsf(mDispH - 240.0f) < 0.5f);
    check("Overlay metrics 2x: texture 640x480", mTexW == 640 && mTexH == 480);

    // Effects still work while the overlay is up (same command buffer path).
    id<MTLTexture> input = make_input(0.5f, 0.5f, 0.5f, 1.0f, 8, 8);
    id<MTLTexture> out = run_apply(input, 1.0 / 60.0);
    check("Overlay: effects render while the overlay is visible", out != nil && out != input);

    fnv_reshade_overlay_set_visible(0);
    check("Overlay: hidden again", fnv_reshade_overlay_is_visible() == 0);
    // Let the main queue drain; notifications are posted asynchronously.
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    check("Overlay: visibility notifications posted", notifications >= 2);
    [[NSNotificationCenter defaultCenter] removeObserver:observer];

    // Hidden + banner faded -> zero-cost path: nothing encoded, nothing to do.
    fnv_reshade_overlay_set_visible(0);
    id<MTLCommandBuffer> idle = [g_queue commandBuffer];
    fnv_reshade_draw_overlay((__bridge void *)g_device, (__bridge void *)idle, (__bridge void *)target, 640.0f, 480.0f, 1.0f, 1.0 / 60.0f);
    [idle commit];
    [idle waitUntilCompleted];
    check("Overlay: idle frame completed", idle.status == MTLCommandBufferStatusCompleted);
}

// (5) Offline shader-pack install from a zip built with bsdtar.
static void test_install_shader_archive(void) {
    fprintf(stderr, "\n--- 16. installShaderArchiveAtURL (offline zip) ---\n");
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *work = [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString].path;
    NSString *packRoot = [work stringByAppendingPathComponent:@"SweetFX-master"];
    rs_write_text([packRoot stringByAppendingPathComponent:@"Shaders/SweetFX/Preset/Technique.fx"],
                  @"#include \"ReShade.fxh\"\n"
                  @"float4 PSPack(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
                  @"    return float4(0.0, 0.0, 1.0, 1.0);\n"
                  @"}\n"
                  @"technique PackTechnique { pass { VertexShader = PostProcessVS; PixelShader = PSPack; } }\n");
    rs_write_text([packRoot stringByAppendingPathComponent:@"Shaders/SweetFX/Shaders/Base.fxh"],
                  @"#pragma once\n// dummy header\n");
    rs_write_text([packRoot stringByAppendingPathComponent:@"Textures/LUT.png"], @"not-a-real-png");
    rs_write_text([packRoot stringByAppendingPathComponent:@"README.md"], @"# ignored");
    // A user file that must survive the install untouched.
    NSString *userFile = [shaders_dir() stringByAppendingPathComponent:@"SweetFX/Preset/UserEdit.fx"];
    rs_write_text(userFile, @"// user edits\n");

    NSString *zip = [work stringByAppendingPathComponent:@"pack.zip"];
    NSTask *tar = [NSTask new];
    tar.executableURL = [NSURL fileURLWithPath:@"/usr/bin/bsdtar"];
    tar.currentDirectoryPath = work;
    tar.arguments = @[ @"-acf", zip, @"SweetFX-master" ];
    tar.standardOutput = [NSPipe pipe];
    tar.standardError = [NSPipe pipe];
    [tar launch];
    [tar waitUntilExit];
    check("Pack: fixture zip created", tar.terminationStatus == 0 && [fm fileExistsAtPath:zip]);
    if (tar.terminationStatus != 0) return;

    NSInteger installed = 0;
    NSError *error = nil;
    BOOL ok = [FNVReShade installShaderArchiveAtURL:[NSURL fileURLWithPath:zip]
                                    installedFiles:&installed error:&error];
    check("Pack: install succeeded", ok);
    check("Pack: three files installed (2 shaders + 1 texture)", installed == 3);
    check("Pack: no error reported", error == nil);
    check("Pack: Shaders/ merged into shadersDirectory",
          [fm fileExistsAtPath:[shaders_dir() stringByAppendingPathComponent:@"SweetFX/Preset/Technique.fx"]]);
    check("Pack: nested .fxh merged",
          [fm fileExistsAtPath:[shaders_dir() stringByAppendingPathComponent:@"SweetFX/Shaders/Base.fxh"]]);
    check("Pack: Textures/ merged into texturesDirectory",
          [fm fileExistsAtPath:[textures_dir() stringByAppendingPathComponent:@"LUT.png"]]);
    check("Pack: README.md not installed into Shaders",
          ![fm fileExistsAtPath:[shaders_dir() stringByAppendingPathComponent:@"README.md"]]);
    check("Pack: existing user file kept",
          [[NSString stringWithContentsOfFile:userFile encoding:NSUTF8StringEncoding error:NULL]
              isEqualToString:@"// user edits\n"]);

    // Re-installing the same archive is a no-op (contents equal) and still OK.
    NSInteger again = 0;
    ok = [FNVReShade installShaderArchiveAtURL:[NSURL fileURLWithPath:zip] installedFiles:&again error:NULL];
    check("Pack: re-install is idempotent (0 new files, still OK)", ok && again == 0);

    // Flat layout (no Shaders/ dir) installs .fx/.fxh at their relative path.
    NSString *flat = [work stringByAppendingPathComponent:@"flat"];
    rs_write_text([flat stringByAppendingPathComponent:@"Flat.fx"], @"// flat\n");
    NSString *flatZip = [work stringByAppendingPathComponent:@"flat.zip"];
    tar = [NSTask new];
    tar.executableURL = [NSURL fileURLWithPath:@"/usr/bin/bsdtar"];
    tar.currentDirectoryPath = work;
    tar.arguments = @[ @"-acf", flatZip, @"flat" ];
    [tar launch];
    [tar waitUntilExit];
    again = 0;
    ok = [FNVReShade installShaderArchiveAtURL:[NSURL fileURLWithPath:flatZip] installedFiles:&again error:NULL];
    check("Pack: flat archive installs .fx files", ok && again == 1 &&
          [fm fileExistsAtPath:[shaders_dir() stringByAppendingPathComponent:@"Flat.fx"]]);

    // Missing archive -> NO + ENOENT.
    ok = [FNVReShade installShaderArchiveAtURL:[NSURL fileURLWithPath:[work stringByAppendingPathComponent:@"missing.zip"]]
                                    installedFiles:NULL error:&error];
    check("Pack: missing archive fails with ENOENT", !ok && error.code == ENOENT);

    check("Pack: download URLs for all three packs", [FNVReShade downloadURLForShaderPack:FNVReShadeShaderPackStandard] != nil &&
          [FNVReShade downloadURLForShaderPack:FNVReShadeShaderPackSweetFX] != nil &&
          [FNVReShade downloadURLForShaderPack:FNVReShadeShaderPackQUINT] != nil &&
          [[FNVReShade downloadURLForShaderPack:FNVReShadeShaderPackStandard].host isEqualToString:@"github.com"]);
    check("Pack: display names", [FNVReShade displayNameForShaderPack:FNVReShadeShaderPackSweetFX].length > 0);

    [fm removeItemAtPath:work error:NULL];

    // The freshly installed .fx is picked up by scanAvailableShaders via the
    // overlay (lazy) or by enabling a technique by name.
    fnv_reshade_configure(presets_dir().UTF8String, "");
    check("Pack: scan discovers the installed technique (compiles it on demand)",
          fnv_reshade_set_technique_enabled("PackTechnique", 1) == 1);
    check("Pack: runtime enabled with the installed technique", fnv_reshade_is_enabled() == 1);
    float pixel[4] = { 0, 0, 0, 0 };
    fetch_pixel(run_apply(make_input(1.0f, 1.0f, 1.0f, 1.0f, 8, 8), 1.0 / 60.0), 4, 4, pixel);
    check_pixel("Pack: installed effect renders blue", pixel, 0.0f, 0.0f, 1.0f, 1.0f, 0.02f);

    [fm removeItemAtPath:[shaders_dir() stringByAppendingPathComponent:@"Flat.fx"] error:NULL];
}

// (6) ReShade package classification + routing (preset / archive / game mod / legacy cfg).
static BOOL pkg_make_zip(NSString *dir, NSString *leaf, NSString *zipPath) {
    NSTask *tar = [NSTask new];
    tar.executableURL = [NSURL fileURLWithPath:@"/usr/bin/bsdtar"];
    tar.currentDirectoryPath = dir;
    tar.arguments = @[ @"-acf", zipPath, leaf ];
    tar.standardOutput = [NSPipe pipe];
    tar.standardError = [NSPipe pipe];
    if (![tar launchAndReturnError:NULL]) return NO;
    [tar waitUntilExit];
    return tar.terminationStatus == 0 && [[NSFileManager defaultManager] fileExistsAtPath:zipPath];
}

static void test_reshade_package_routing(void) {
    fprintf(stderr, "\n--- 17. ReShade package classification + routing ---\n");
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *work = [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString].path;
    NSString *gameDir = @"TestGame";
    NSString *presets = presets_dir();
    NSMutableArray<NSString *> *cleanup = [NSMutableArray array];

    // (a) standalone ReShade 3.0+ .ini preset.
    NSString *standalone = [work stringByAppendingPathComponent:@"Standalone.ini"];
    rs_write_text(standalone, @"[*.fx]\r\nTechniques=PkgStandalone\r\nTechniqueSorting=PkgStandalone\r\n");
    [cleanup addObject:[presets stringByAppendingPathComponent:@"Standalone.ini"]];
    NSURL *standaloneURL = [NSURL fileURLWithPath:standalone];
    check("Package: standalone ReShade .ini classified as IniPreset",
          [FNVReShade classifyFileAtURL:standaloneURL] == FNVReShadePackageIniPreset);
    NSURL *presetURL = nil;
    NSInteger files = -1;
    NSError *error = nil;
    BOOL ok = [FNVReShade installReShadePackageAtURL:standaloneURL gameDir:gameDir
                                  installedPresetURL:&presetURL installedFiles:&files error:&error];
    check("Package: standalone .ini installs", ok && error == nil);
    check("Package: standalone .ini copied into presetsDirectoryForGameDir:",
          presetURL != nil && [presetURL.lastPathComponent isEqualToString:@"Standalone.ini"] &&
          [fm fileExistsAtPath:[presets stringByAppendingPathComponent:@"Standalone.ini"]]);
    check("Package: standalone .ini reports zero shader files", files == 0);

    NSString *plain = [work stringByAppendingPathComponent:@"Settings.ini"];
    rs_write_text(plain, @"[General]\nLanguage=en\n");
    check("Package: .ini without ReShade markers is None",
          [FNVReShade classifyFileAtURL:[NSURL fileURLWithPath:plain]] == FNVReShadePackageNone);

    // (b) archive: .ini + Shaders/*.fx -> preset and shaders both installed.
    NSString *packB = [work stringByAppendingPathComponent:@"PackB"];
    rs_write_text([packB stringByAppendingPathComponent:@"Pack.ini"],
                  @"[*.fx]\nTechniques=PkgTech\nTechniqueSorting=PkgTech\n");
    rs_write_text([packB stringByAppendingPathComponent:@"Shaders/PkgShaders/Pkg.fx"],
                  @"float4 PSPkg(float4 p : SV_POSITION, float2 t : TEXCOORD) : SV_TARGET { return 1.0; }\n"
                  @"technique PkgTech { pass { VertexShader = PostProcessVS; PixelShader = PSPkg; } }\n");
    NSString *zipB = [work stringByAppendingPathComponent:@"packB.zip"];
    check("Package: fixture zip B created", pkg_make_zip(work, @"PackB", zipB));
    [cleanup addObject:[presets stringByAppendingPathComponent:@"Pack.ini"]];
    [cleanup addObject:[shaders_dir() stringByAppendingPathComponent:@"PkgShaders/Pkg.fx"]];
    check("Package: .ini + Shaders zip classified as Archive",
          [FNVReShade classifyFileAtURL:[NSURL fileURLWithPath:zipB]] == FNVReShadePackageArchive);
    presetURL = nil;
    files = -1;
    error = nil;
    ok = [FNVReShade installReShadePackageAtURL:[NSURL fileURLWithPath:zipB] gameDir:gameDir
                             installedPresetURL:&presetURL installedFiles:&files error:&error];
    check("Package: archive installs", ok && error == nil);
    check("Package: archive preset copied into presets dir",
          presetURL != nil && [presetURL.lastPathComponent isEqualToString:@"Pack.ini"] &&
          [fm fileExistsAtPath:[presets stringByAppendingPathComponent:@"Pack.ini"]]);
    check("Package: archive shader merged into shadersDirectory",
          [fm fileExistsAtPath:[shaders_dir() stringByAppendingPathComponent:@"PkgShaders/Pkg.fx"]]);
    check("Package: archive reports one shader file", files == 1);

    // (c) zip with game-mod assets (Data/MyMod.esp) + an .ini -> NOT ReShade.
    NSString *modC = [work stringByAppendingPathComponent:@"ModC"];
    rs_write_text([modC stringByAppendingPathComponent:@"Data/MyMod.esp"], @"TES4 fake plugin");
    rs_write_text([modC stringByAppendingPathComponent:@"Data/MyMod.ini"],
                  @"[*.fx]\nTechniques=NotReal\n");
    NSString *zipC = [work stringByAppendingPathComponent:@"modC.zip"];
    check("Package: fixture zip C created", pkg_make_zip(work, @"ModC", zipC));
    check("Package: zip with Data/*.esp + .ini classified as None (game mod)",
          [FNVReShade classifyFileAtURL:[NSURL fileURLWithPath:zipC]] == FNVReShadePackageNone);
    NSURL *modPresetURL = nil;
    error = nil;
    ok = [FNVReShade installReShadePackageAtURL:[NSURL fileURLWithPath:zipC] gameDir:gameDir
                             installedPresetURL:&modPresetURL installedFiles:NULL error:&error];
    check("Package: game-mod zip is refused by the ReShade installer",
          !ok && error != nil && modPresetURL == nil);
    check("Package: game-mod zip leaves no preset behind",
          ![fm fileExistsAtPath:[presets stringByAppendingPathComponent:@"MyMod.ini"]]);

    // (d) legacy ReShade 1.x/2.x .cfg presets without an .ini -> LegacyCfg.
    NSString *legacyD = [work stringByAppendingPathComponent:@"LegacyD"];
    rs_write_text([legacyD stringByAppendingPathComponent:@"SweetFX.cfg"], @"Technique=Tint\n");
    rs_write_text([legacyD stringByAppendingPathComponent:@"Pipeline.cfg"], @"Pipeline\n");
    NSString *zipD = [work stringByAppendingPathComponent:@"legacyD.zip"];
    check("Package: fixture zip D created", pkg_make_zip(work, @"LegacyD", zipD));
    check("Package: zip with SweetFX.cfg + Pipeline.cfg classified as LegacyCfg",
          [FNVReShade classifyFileAtURL:[NSURL fileURLWithPath:zipD]] == FNVReShadePackageLegacyCfg);
    check("Package: standalone SweetFX.cfg classified as LegacyCfg",
          [FNVReShade classifyFileAtURL:[NSURL fileURLWithPath:[legacyD stringByAppendingPathComponent:@"SweetFX.cfg"]]] ==
          FNVReShadePackageLegacyCfg);
    error = nil;
    ok = [FNVReShade installReShadePackageAtURL:[NSURL fileURLWithPath:zipD] gameDir:gameDir
                             installedPresetURL:NULL installedFiles:NULL error:&error];
    check("Package: legacy .cfg is not installed", !ok && error != nil);

    for (NSString *path in cleanup) [fm removeItemAtPath:path error:NULL];
    [fm removeItemAtPath:[shaders_dir() stringByAppendingPathComponent:@"PkgShaders"] error:NULL];
    [fm removeItemAtPath:work error:NULL];
}

// ---------------------------------------------------------------------------


int main(void) {
    @autoreleasepool {
        g_device = MTLCreateSystemDefaultDevice();
        if (!g_device) {
            fprintf(stderr, "SKIP: no Metal device available on this host\n");
            return 77;
        }
        g_queue = [g_device newCommandQueue];
        if (!g_queue) {
            fprintf(stderr, "SKIP: could not create a Metal command queue\n");
            return 77;
        }
        fprintf(stderr, "device: %s\n", g_device.name.UTF8String);
        fprintf(stderr, "root:   %s\n", root_dir().path.UTF8String);

        check("Compiler: libmacbeth_reshade.dylib loaded", [FNVReShade isCompilerAvailable]);
        check("Directories: shaders dir created", [FNVReShade shadersDirectory] != nil);

        install_shaders();

        test_tint_override();
        test_y_orientation();
        test_multi_pass();
        test_external_texture();
        test_technique_sorting();
        test_toggle_and_cache();
        test_definitions_and_dynamic_uniforms();
        test_depth_and_full_size_target();
        test_depth_formats();
        test_needs_depth();
        test_display_depth_preview();
        test_depth_options_persist();
        test_bare_technique_name();
        test_srgb_sampler_and_write();
        test_header_invalidates_cache();
        test_live_uniform_edit();
        test_live_technique_toggle();
        test_save_preset_roundtrip();
        test_overlay();
        test_install_shader_archive();
        test_reshade_package_routing();

        fnv_reshade_reset();

        fprintf(stderr, "\n%d checks, %d failure(s)\n", g_checks, g_failures);
        return g_failures == 0 ? 0 : 1;
    }
}
