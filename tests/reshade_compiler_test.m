// tests/reshade_compiler_test.m
//
// End-to-end regression test for libmacbeth_reshade.dylib (Stage R1A).
//
// For each of four synthetic ReShade FX effects this test:
//   1. calls the C ABI bridge to compile the effect to SPIR-V -> MSL,
//   2. parses the returned JSON reflection document,
//   3. asserts on reflection details (uniform layout/annotations, texture and
//      sampler metadata, render target / blend state, dynamic uniform sources),
//   4. instantiates the emitted Metal Shading Language on the live Metal device
//      with -[MTLDevice newLibraryWithSource:options:error:].
//
// Exits 0 when every check passes, 77 when the host has no Metal device (the
// Python driver turns that into a SKIP), and 1 on any failure.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#include "FNVReShadeBridge.h"

// ---------------------------------------------------------------------------
// Bridge loading (dlopen, so the test exercises the shipping dylib exactly as
// an .app bundle would load it from an @rpath).
// ---------------------------------------------------------------------------

typedef int (*fnv_bridge_version_fn)(void);
typedef FNVReShadeCompileResult *(*fnv_compile_fn)(
    const char *, const char *const *, int, const char *const *, const char *const *, int);
typedef void (*fnv_free_fn)(FNVReShadeCompileResult *);

static fnv_bridge_version_fn bridge_version;
static fnv_compile_fn bridge_compile;
static fnv_free_fn bridge_free;

static int failures;
static int checks;

static void check(const char *name, BOOL ok) {
    checks++;
    if (!ok) failures++;
    fprintf(stderr, "%s: %s\n", ok ? "PASS" : "FAIL", name);
}

static void check_equal_int(const char *name, long long actual, long long expected) {
    const BOOL ok = actual == expected;
    checks++;
    if (!ok) failures++;
    fprintf(stderr, "%s: %s (got %lld, expected %lld)\n", ok ? "PASS" : "FAIL", name, actual, expected);
}

static void check_equal_str(const char *name, NSString *actual, NSString *expected) {
    const BOOL ok = actual != nil && [actual isEqualToString:expected];
    checks++;
    if (!ok) failures++;
    fprintf(stderr, "%s: %s (got '%s', expected '%s')\n", ok ? "PASS" : "FAIL", name,
            actual ? [actual UTF8String] : "(nil)", expected ? [expected UTF8String] : "(nil)");
}

static BOOL near(float a, float b) { return fabsf(a - b) <= 1e-4f; }

// ---------------------------------------------------------------------------
// Compile + JSON helpers
// ---------------------------------------------------------------------------

static FNVReShadeCompileResult *compile_fx(NSString *path,
                                           NSArray<NSString *> *includes,
                                           NSArray<NSString *> *macroNames,
                                           NSArray<NSString *> *macroValues) {
    const char *cpath = [path fileSystemRepresentation];

    const char **incs = NULL;
    if (includes.count > 0) {
        incs = calloc(includes.count, sizeof(char *));
        for (NSUInteger i = 0; i < includes.count; i++)
            incs[i] = [includes[i] fileSystemRepresentation];
    }

    const char **names = NULL;
    const char **values = NULL;
    const NSUInteger macroCount = MIN(macroNames.count, macroValues.count);
    if (macroCount > 0) {
        names = calloc(macroCount, sizeof(char *));
        values = calloc(macroCount, sizeof(char *));
        for (NSUInteger i = 0; i < macroCount; i++) {
            names[i] = [macroNames[i] fileSystemRepresentation];
            values[i] = [macroValues[i] fileSystemRepresentation];
        }
    }

    FNVReShadeCompileResult *result = bridge_compile(
        cpath, incs, (int)includes.count, names, values, (int)macroCount);

    free(incs);
    free(names);
    free(values);
    return result;
}

static NSDictionary *parse_json(FNVReShadeCompileResult *result, const char *label) {
    if (result == NULL || result->json == NULL)
        return nil;
    NSData *data = [NSData dataWithBytes:result->json length:strlen(result->json)];
    NSError *error = nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (![object isKindOfClass:[NSDictionary class]]) {
        fprintf(stderr, "FAIL: %s JSON did not parse: %s\n", label,
                error ? [[error localizedDescription] UTF8String] : "not a dictionary");
        failures++;
        checks++;
        return nil;
    }
    return (NSDictionary *)object;
}

static NSDictionary *uniform_named(NSDictionary *json, NSString *name) {
    for (NSDictionary *uniform in json[@"uniforms"]) {
        if ([uniform[@"name"] isEqualToString:name]) return uniform;
    }
    return nil;
}

static NSDictionary *texture_named(NSDictionary *json, NSString *name) {
    for (NSDictionary *texture in json[@"textures"]) {
        if ([texture[@"unique_name"] isEqualToString:name]) return texture;
    }
    return nil;
}

static NSDictionary *sampler_named(NSDictionary *json, NSString *name) {
    for (NSDictionary *sampler in json[@"samplers"]) {
        if ([sampler[@"unique_name"] isEqualToString:name]) return sampler;
    }
    return nil;
}

// ---------------------------------------------------------------------------
// Live Metal validation
// ---------------------------------------------------------------------------

static id<MTLDevice> g_device;
static int g_metal_shaders_compiled;
static int g_metal_shaders_failed;

// Compiles every MSL entry point of a compiled effect on the live Metal device.
static void compile_all_msl(NSDictionary *json, const char *label) {
    NSArray *shaders = json[@"shaders"];
    check_equal_int([[NSString stringWithFormat:@"%s: emitted at least one MSL entry point", label] UTF8String],
                    (long long)shaders.count >= 1, 1);

    for (NSDictionary *shader in shaders) {
        NSString *name = shader[@"name"];
        NSString *stage = shader[@"stage"];
        NSString *entry = shader[@"msl_entry"];
        NSString *msl = shader[@"msl"];
        NSString *uniformSlot = [shader[@"uniform_buffer_slot"] description];

        const BOOL shapeOK = [msl isKindOfClass:[NSString class]] && msl.length > 0 &&
                             [entry isKindOfClass:[NSString class]] && entry.length > 0 &&
                             ([stage isEqualToString:@"vertex"] || [stage isEqualToString:@"fragment"]);
        check([[NSString stringWithFormat:@"%s: %@ has MSL source and metadata", label, name] UTF8String], shapeOK);
        // uniform_buffer_slot is 0 when the entry point reads $Globals, and -1
        // when it needs no uniform buffer at all. The key is that the value is
        // coherent with the emitted MSL.
        check([[NSString stringWithFormat:@"%s: %@ has a uniform buffer slot", label, name] UTF8String],
              uniformSlot != nil);
        if (!shapeOK) continue;

        // If MSL declares a constant buffer binding, the reported slot must match it.
        const long long slot = [shader[@"uniform_buffer_slot"] longLongValue];
        NSString *bufferNeedle = [NSString stringWithFormat:@"[[buffer(%lld)]]", slot];
        const BOOL bindsGlobals = [msl rangeOfString:@"[[buffer("].location != NSNotFound;
        if (bindsGlobals) {
            check([[NSString stringWithFormat:@"%s: %@ uniform slot %lld matches MSL", label, name, slot] UTF8String],
                  slot >= 0 && [msl rangeOfString:bufferNeedle].location != NSNotFound);
        } else {
            check([[NSString stringWithFormat:@"%s: %@ needs no uniform buffer (slot %lld)", label, name, slot] UTF8String],
                  slot < 0);
        }

        // The generated MSL must declare the expected Metal function stage.
        NSString *expectedKeyword = [stage isEqualToString:@"vertex"] ? @"vertex " : @"fragment ";
        NSString *needle = [expectedKeyword stringByAppendingString:entry];
        check([[NSString stringWithFormat:@"%s: %@ MSL declares '%@'", label, name, entry] UTF8String],
              [msl rangeOfString:needle].location != NSNotFound);

        NSError *error = nil;
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion2_3;
        id<MTLLibrary> library = [g_device newLibraryWithSource:msl options:options error:&error];
        if (library == nil) {
            fprintf(stderr, "FAIL: %s: Metal rejected %s MSL:\n%s\n--- source ---\n%s\n",
                    label, [name UTF8String],
                    error ? [[error localizedDescription] UTF8String] : "unknown error",
                    [msl UTF8String]);
            failures++;
            checks++;
            g_metal_shaders_failed++;
            continue;
        }

        // The declared entry point must actually be present in the library and
        // be of the correct stage.
        id<MTLFunction> function = [library newFunctionWithName:entry];
        const BOOL present = function != nil;
        check([[NSString stringWithFormat:@"%s: Metal library exposes '%@'", label, entry] UTF8String], present);
        if (present) {
            const BOOL stageOK = [stage isEqualToString:@"vertex"]
                ? (function.functionType == MTLFunctionTypeVertex)
                : (function.functionType == MTLFunctionTypeFragment);
            check([[NSString stringWithFormat:@"%s: '%@' is a %@ function", label, entry, stage] UTF8String], stageOK);
        }

        g_metal_shaders_compiled++;
    }
}

// ---------------------------------------------------------------------------
// Test fixtures
// ---------------------------------------------------------------------------

static NSString *kReShadeFxh = @""
"#pragma once\n"
"// Minimal stand-in for ReShade.fxh (the subset effects commonly rely on).\n"
"#ifndef __RESHADE_PERFORMANCE_MODE__\n"
"#define __RESHADE_PERFORMANCE_MODE__ 0\n"
"#endif\n"
"\n"
"texture BackBufferTex : COLOR;\n"
"sampler BackBuffer { Texture = BackBufferTex; };\n"
"\n"
"texture BackBufferTexSrgb : COLOR;\n"
"sampler BackBufferSrgb { Texture = BackBufferTexSrgb; SRGBTexture = TRUE; };\n"
"\n"
"float GetAspectRatio() { return BUFFER_WIDTH * BUFFER_RCP_HEIGHT; }\n"
"\n"
"void PostProcessVS(in uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD) {\n"
"    texcoord.x = (id == 2) ? 2.0 : 0.0;\n"
"    texcoord.y = (id == 1) ? 2.0 : 0.0;\n"
"    position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
"}\n"
"\n"
"// Compatibility aliases for effects written directly against ReShade.fxh.\n"
"namespace ReShade {\n"
"    texture BackBufferTex : COLOR;\n"
"    sampler BackBuffer { Texture = BackBufferTex; };\n"
"}\n";

static NSString *kVibranceFx = @""
"#include \"ReShade.fxh\"\n"
"\n"
"#define Vibrance_Strength 0.0\n"
"\n"
"uniform float Vibrance_Strength2 <\n"
"    ui_type = \"slider\";\n"
"    ui_min = -1.0;\n"
"    ui_max = 1.0;\n"
"    ui_step = 0.01;\n"
"    ui_label = \"Vibrance\";\n"
"    ui_tooltip = \"Color vibrance\";\n"
"> = 0.25;\n"
"\n"
"float3 ApplyVibrance(float3 color, float strength) {\n"
"    float luma = dot(color, float3(0.299, 0.587, 0.114));\n"
"    return lerp(luma.xxx, color, 1.0 + strength);\n"
"}\n"
"\n"
"float4 PSVibrance(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    float3 color = tex2D(ReShade::BackBuffer, texcoord).rgb;\n"
"    return float4(ApplyVibrance(color, Vibrance_Strength2), 1.0);\n"
"}\n"
"\n"
"technique Vibrance < ui_label = \"Vibrance\"; ui_tooltip = \"Vibrance\"; > {\n"
"    pass { VertexShader = PostProcessVS; PixelShader = PSVibrance; }\n"
"}\n";

static NSString *kBloomFx = @""
"#include \"ReShade.fxh\"\n"
"\n"
"texture BloomTex <\n"
"    ui_label = \"Bloom texture\";\n"
"> {\n"
"    Width = BUFFER_WIDTH / 2;\n"
"    Height = BUFFER_HEIGHT / 2;\n"
"    Format = RGBA16F;\n"
"};\n"
"\n"
"sampler BloomSampler {\n"
"    Texture = BloomTex;\n"
"    AddressU = CLAMP;\n"
"    AddressV = CLAMP;\n"
"    AddressW = CLAMP;\n"
"    MinFilter = LINEAR;\n"
"    MagFilter = LINEAR;\n"
"    MipFilter = LINEAR;\n"
"};\n"
"\n"
"uniform float BloomThreshold <\n"
"    ui_type = \"slider\";\n"
"    ui_min = 0.0;\n"
"    ui_max = 4.0;\n"
"    ui_step = 0.01;\n"
"> = 1.0;\n"
"\n"
"uniform float BloomTimer < source = \"timer\"; > = 0.0;\n"
"uniform float BloomFrameTime < source = \"frametime\"; > = 0.0;\n"
"\n"
"float4 PSBloomExtract(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    float3 color = tex2D(ReShade::BackBuffer, texcoord).rgb;\n"
"    float luma = dot(color, float3(0.299, 0.587, 0.114));\n"
"    float mask = max(0.0, luma - BloomThreshold);\n"
"    return float4(color * mask + BloomTimer * 0.0 + BloomFrameTime * 0.0, 1.0);\n"
"}\n"
"\n"
"float4 PSBloomCombine(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    float3 base = tex2D(ReShade::BackBuffer, texcoord).rgb;\n"
"    float3 bloom = tex2D(BloomSampler, texcoord).rgb;\n"
"    return float4(base + bloom, 1.0);\n"
"}\n"
"\n"
"technique Bloom < ui_label = \"Bloom\"; > {\n"
"    pass Extract {\n"
"        VertexShader = PostProcessVS;\n"
"        PixelShader = PSBloomExtract;\n"
"        RenderTarget = BloomTex;\n"
"        ClearRenderTargets = TRUE;\n"
"        BlendEnable = TRUE;\n"
"        SrcBlend = ONE;\n"
"        DestBlend = ONE;\n"
"        BlendOp = ADD;\n"
"    }\n"
"    pass Combine {\n"
"        VertexShader = PostProcessVS;\n"
"        PixelShader = PSBloomCombine;\n"
"    }\n"
"}\n";

static NSString *kLutFx = @""
"#include \"ReShade.fxh\"\n"
"\n"
"texture LUTTex <\n"
"    source = \"lut.png\";\n"
"    ui_type = \"texture\";\n"
"    ui_label = \"LUT texture\";\n"
"> {\n"
"    Width = 32;\n"
"    Height = 1024;\n"
"    Format = RGBA8;\n"
"};\n"
"\n"
"sampler LUTSampler { Texture = LUTTex; AddressU = CLAMP; AddressV = CLAMP; };\n"
"\n"
"uniform float LUTStrength < ui_min = 0.0; ui_max = 1.0; > = 0.5;\n"
"\n"
"#ifdef TEST_BOOST\n"
"uniform float LUTBoost < ui_min = 0.0; ui_max = 4.0; > = 2.0;\n"
"#endif\n"
"\n"
"float4 PSLut(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    float3 color = tex2D(ReShade::BackBuffer, texcoord).rgb;\n"
"    float3 lut = tex2D(LUTSampler, float2(color.r, 0.5)).rgb;\n"
"    color = lerp(color, lut, LUTStrength);\n"
"#ifdef TEST_BOOST\n"
"    color *= LUTBoost;\n"
"#endif\n"
"    return float4(color, 1.0);\n"
"}\n"
"\n"
"technique Lut < ui_label = \"LUT\"; > {\n"
"    pass { VertexShader = PostProcessVS; PixelShader = PSLut; }\n"
"}\n";

static NSString *kComplexFx = @""
"#include \"ReShade.fxh\"\n"
"\n"
"texture DepthTex : DEPTH;\n"
"sampler DepthSampler { Texture = DepthTex; AddressU = CLAMP; AddressV = CLAMP; };\n"
"\n"
"texture3D VolumeTex { Width = 8; Height = 8; Depth = 8; Format = R8; };\n"
"sampler3D VolumeSampler { Texture = VolumeTex; };\n"
"\n"
"texture HdrTarget { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };\n"
"sampler HdrSampler { Texture = HdrTarget; };\n"
"\n"
"uniform float3 Tint < ui_type = \"color\"; > = float3(1.0, 0.5, 0.25);\n"
"uniform int Mode < ui_type = \"combo\"; ui_items = \"A\\0B\\0C\\0\"; > = 1;\n"
"uniform float Weights[4] = { 1.0, 0.5, 0.25, 0.125 };\n"
"uniform float4x4 Transform = float4x4(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1);\n"
"uniform bool EnableTint = true;\n"
"uniform uint SampleCount = 3;\n"
"\n"
"float4 PSComplex(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    float4 base = tex2D(ReShade::BackBuffer, texcoord);\n"
"    float depth = tex2D(DepthSampler, texcoord).r;\n"
"    float volume = tex3D(VolumeSampler, float3(texcoord, 0.5)).r;\n"
"    float hdr = tex2D(HdrSampler, texcoord).r;\n"
"    float3 tinted = EnableTint ? base.rgb * Tint : base.rgb;\n"
"    float sum = 0.0;\n"
"    for (int i = 0; i < 4; ++i) sum += Weights[i];\n"
"    if (Mode == 2) tinted = saturate(tinted);\n"
"    return float4(tinted * (sum + depth + volume + hdr + (float)SampleCount * 0.0), base.a);\n"
"}\n"
"\n"
"float4 PSPass2(float4 pos : SV_POSITION, float2 texcoord : TEXCOORD) : SV_TARGET {\n"
"    return float4(tex2D(ReShade::BackBuffer, texcoord).rgb * mul(Transform, float4(1, 1, 1, 0)).xyz, 1.0);\n"
"}\n"
"\n"
"technique Complex < ui_label = \"Complex\"; > {\n"
"    pass Offscreen {\n"
"        VertexShader = PostProcessVS;\n"
"        PixelShader = PSComplex;\n"
"        RenderTarget = HdrTarget;\n"
"        ClearRenderTargets = TRUE;\n"
"    }\n"
"    pass Composite {\n"
"        VertexShader = PostProcessVS;\n"
"        PixelShader = PSPass2;\n"
"        BlendEnable = TRUE;\n"
"        SrcBlend = SRCALPHA;\n"
"        DestBlend = INVSRCALPHA;\n"
"        SrcBlendAlpha = ONE;\n"
"        DestBlendAlpha = INVSRCALPHA;\n"
"        BlendOp = ADD;\n"
"        BlendOpAlpha = MAX;\n"
"        ColorWriteMask = 7;\n"
"        PrimitiveTopology = TRIANGLESTRIP;\n"
"        VertexCount = 4;\n"
"    }\n"
"}\n";

static NSString *kBrokenFx = @""
"#include \"ReShade.fxh\"\n"
"\n"
"float4 PSBroken(float4 pos : SV_POSITION) : SV_TARGET {\n"
"    this is definitely not valid ReShade FX ;;;\n"
"    return float4(1.0, 0.0, 0.0, 1.0)\n"
"}\n"
"\n"
"technique Broken { pass { VertexShader = PostProcessVS; PixelShader = PSBroken; } }\n";

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

static void write_file(NSString *path, NSString *contents) {
    NSError *error = nil;
    const BOOL ok = [contents writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error];
    if (!ok) {
        fprintf(stderr, "FATAL: could not write %s: %s\n", [path UTF8String],
                error ? [[error localizedDescription] UTF8String] : "unknown");
        exit(1);
    }
}

static void test_vibrance(NSString *dir) {
    fprintf(stderr, "\n--- Vibrance.fx ---\n");
    NSString *path = [dir stringByAppendingPathComponent:@"Vibrance.fx"];
    write_file(path, kVibranceFx);

    FNVReShadeCompileResult *result = compile_fx(path, @[ dir ], @[], @[]);
    check("Vibrance: compile returned a result", result != NULL);
    if (result == NULL) return;

    check("Vibrance: ok == 1", result->ok == 1);
    if (result->ok != 1 && result->errors)
        fprintf(stderr, "errors:\n%s\n", result->errors);
    check("Vibrance: errors string is non-NULL", result->errors != NULL);

    NSDictionary *json = parse_json(result, "Vibrance");
    check("Vibrance: JSON parsed", json != nil);

    if (json) {
        // Uniform layout: the float must be 4 bytes at offset 0.
        NSDictionary *uniform = uniform_named(json, @"V__Vibrance_Strength2");
        check("Vibrance: uniform found", uniform != nil);
        if (uniform) {
            check_equal_str("Vibrance: uniform type", uniform[@"type"], @"float");
            check_equal_int("Vibrance: uniform rows", [uniform[@"rows"] longLongValue], 1);
            check_equal_int("Vibrance: uniform cols", [uniform[@"cols"] longLongValue], 1);
            check_equal_int("Vibrance: uniform array_length", [uniform[@"array_length"] longLongValue], 1);
            check_equal_int("Vibrance: uniform offset", [uniform[@"offset"] longLongValue], 0);
            check_equal_int("Vibrance: uniform size", [uniform[@"size"] longLongValue], 4);

            NSDictionary *annotations = uniform[@"annotations"];
            check_equal_str("Vibrance: ui_type annotation", annotations[@"ui_type"], @"slider");
            check("Vibrance: ui_min annotation", near([annotations[@"ui_min"] floatValue], -1.0f));
            check("Vibrance: ui_max annotation", near([annotations[@"ui_max"] floatValue], 1.0f));
            check("Vibrance: ui_step annotation", near([annotations[@"ui_step"] floatValue], 0.01f));
            check_equal_str("Vibrance: ui_label annotation", annotations[@"ui_label"], @"Vibrance");

            NSArray *defaults = uniform[@"default"];
            check("Vibrance: default value present", defaults.count == 1);
            if (defaults.count == 1)
                check("Vibrance: default value == 0.25", near([defaults[0] floatValue], 0.25f));
        }

        check_equal_int("Vibrance: total_uniform_size",
                        [json[@"total_uniform_size"] longLongValue], 4);

        // The COLOR texture and its sampler.
        BOOL foundColorTexture = NO;
        for (NSDictionary *texture in json[@"textures"]) {
            if ([texture[@"semantic"] isEqualToString:@"COLOR"]) foundColorTexture = YES;
        }
        check("Vibrance: COLOR texture reflected", foundColorTexture);

        NSDictionary *sampler = sampler_named(json, @"V__ReShade__BackBuffer");
        check("Vibrance: ReShade::BackBuffer sampler reflected", sampler != nil);
        if (sampler) {
            check_equal_str("Vibrance: sampler texture_name",
                            sampler[@"texture_name"], @"V__ReShade__BackBufferTex");
            check_equal_str("Vibrance: sampler filter", sampler[@"filter"], @"min_mag_mip_linear");
        }

        // Technique + pass.
        NSArray *techniques = json[@"techniques"];
        check("Vibrance: one technique", techniques.count == 1);
        if (techniques.count == 1) {
            check_equal_str("Vibrance: technique name", techniques[0][@"name"], @"Vibrance");
            NSArray *passes = techniques[0][@"passes"];
            check("Vibrance: one pass", passes.count == 1);
            if (passes.count == 1) {
                check("Vibrance: pass has a vertex shader", [passes[0][@"vs_entry"] length] > 0);
                check("Vibrance: pass has a pixel shader", [passes[0][@"ps_entry"] length] > 0);
            }
        }

        // Metal bindings: $Globals to buffer 0, BackBuffer to texture(0)/sampler(0).
        NSArray *shaders = json[@"shaders"];
        NSMutableSet *stages = [NSMutableSet set];
        for (NSDictionary *shader in shaders) {
            [stages addObject:shader[@"stage"]];
            if ([shader[@"stage"] isEqualToString:@"fragment"]) {
                check_equal_int("Vibrance: fragment uniform buffer slot",
                                [shader[@"uniform_buffer_slot"] longLongValue], 0);
                BOOL foundBackBuffer = NO;
                for (NSDictionary *binding in shader[@"samplers"]) {
                    if (![binding[@"name"] isEqualToString:@"V__ReShade__BackBuffer"]) continue;
                    foundBackBuffer = YES;
                    check_equal_int("Vibrance: BackBuffer texture slot",
                                    [binding[@"texture_slot"] longLongValue], 0);
                    check_equal_int("Vibrance: BackBuffer sampler slot",
                                    [binding[@"sampler_slot"] longLongValue], 0);
                }
                check("Vibrance: fragment MSL binds BackBuffer", foundBackBuffer);
            }
        }
        check("Vibrance: vertex stage emitted", [stages containsObject:@"vertex"]);
        check("Vibrance: fragment stage emitted", [stages containsObject:@"fragment"]);

        compile_all_msl(json, "Vibrance");
    }

    bridge_free(result);
}

static void test_bloom(NSString *dir) {
    fprintf(stderr, "\n--- Bloom.fx ---\n");
    NSString *path = [dir stringByAppendingPathComponent:@"Bloom.fx"];
    write_file(path, kBloomFx);

    FNVReShadeCompileResult *result = compile_fx(path, @[ dir ], @[], @[]);
    check("Bloom: compile returned a result", result != NULL);
    if (result == NULL) return;

    check("Bloom: ok == 1", result->ok == 1);
    if (result->ok != 1 && result->errors)
        fprintf(stderr, "errors:\n%s\n", result->errors);

    NSDictionary *json = parse_json(result, "Bloom");
    check("Bloom: JSON parsed", json != nil);

    if (json) {
        // Custom intermediate render target at half resolution, RGBA16F.
        NSDictionary *target = texture_named(json, @"V__BloomTex");
        check("Bloom: BloomTex render target reflected", target != nil);
        if (target) {
            check_equal_int("Bloom: BloomTex width", [target[@"width"] longLongValue], 960);
            check_equal_int("Bloom: BloomTex height", [target[@"height"] longLongValue], 540);
            check_equal_str("Bloom: BloomTex format", target[@"format"], @"rgba16f");
            check("Bloom: BloomTex is a render target", [target[@"render_target"] boolValue]);
        }

        NSDictionary *bloomSampler = sampler_named(json, @"V__BloomSampler");
        check("Bloom: BloomSampler reflected", bloomSampler != nil);
        if (bloomSampler) {
            check_equal_str("Bloom: BloomSampler texture",
                            bloomSampler[@"texture_name"], @"V__BloomTex");
            check_equal_str("Bloom: BloomSampler address_u", bloomSampler[@"address_u"], @"clamp");
        }

        // Dynamic uniform sources.
        NSDictionary *timer = uniform_named(json, @"V__BloomTimer");
        NSDictionary *frametime = uniform_named(json, @"V__BloomFrameTime");
        check("Bloom: timer uniform reflected", timer != nil);
        check("Bloom: frametime uniform reflected", frametime != nil);
        if (timer)
            check_equal_str("Bloom: timer source annotation", timer[@"annotations"][@"source"], @"timer");
        if (frametime)
            check_equal_str("Bloom: frametime source annotation", frametime[@"annotations"][@"source"], @"frametime");

        // Uniform offsets: Threshold @0, Timer @4, FrameTime @8.
        if (uniform_named(json, @"V__BloomThreshold"))
            check_equal_int("Bloom: Threshold offset",
                            [uniform_named(json, @"V__BloomThreshold")[@"offset"] longLongValue], 0);
        if (timer)
            check_equal_int("Bloom: Timer offset", [timer[@"offset"] longLongValue], 4);
        if (frametime)
            check_equal_int("Bloom: FrameTime offset", [frametime[@"offset"] longLongValue], 8);

        // Two passes with the expected render target / blend state.
        NSArray *techniques = json[@"techniques"];
        check("Bloom: one technique", techniques.count == 1);
        if (techniques.count == 1) {
            check_equal_str("Bloom: technique name", techniques[0][@"name"], @"Bloom");
            NSArray *passes = techniques[0][@"passes"];
            check_equal_int("Bloom: two passes", [passes count], 2);

            if (passes.count == 2) {
                NSDictionary *extract = passes[0];
                NSDictionary *combine = passes[1];

                check_equal_str("Bloom: pass 0 name", extract[@"name"], @"Extract");
                check_equal_str("Bloom: pass 1 name", combine[@"name"], @"Combine");

                NSArray *targets = extract[@"render_targets"];
                check_equal_int("Bloom: extract render target count", [targets count], 1);
                if (targets.count == 1)
                    check_equal_str("Bloom: extract render target", targets[0], @"V__BloomTex");

                check("Bloom: extract clears render targets", [extract[@"clear_render_targets"] boolValue]);
                check("Bloom: extract blends", [extract[@"blend_enable"][0] boolValue]);
                check_equal_str("Bloom: extract blend op", extract[@"blend_op"][0], @"add");
                check_equal_str("Bloom: extract src blend", extract[@"src_blend"][0], @"one");
                check_equal_str("Bloom: extract dest blend", extract[@"dest_blend"][0], @"one");
                check_equal_int("Bloom: extract topology",
                                [extract[@"primitive_topology"] isEqualToString:@"triangle_list"], 1);
                check_equal_int("Bloom: extract num_vertices",
                                [extract[@"num_vertices"] longLongValue], 3);
                check_equal_int("Bloom: extract viewport width",
                                [extract[@"viewport_width"] longLongValue], 960);
                check_equal_int("Bloom: extract viewport height",
                                [extract[@"viewport_height"] longLongValue], 540);

                check("Bloom: combine has no explicit render target",
                      [combine[@"render_targets"] count] == 0);
                check("Bloom: combine does not blend",
                      ![combine[@"blend_enable"][0] boolValue]);

                check("Bloom: passes use different pixel shaders",
                      ![extract[@"ps_entry"] isEqualToString:combine[@"ps_entry"]]);
            }
        }

        // Fragment MSL must bind BackBuffer and BloomSampler to distinct slots.
        for (NSDictionary *shader in json[@"shaders"]) {
            if (![shader[@"stage"] isEqualToString:@"fragment"]) continue;
            if (![shader[@"name"] isEqualToString:@"E__PSBloomCombine"]) continue;

            NSDictionary *backBuffer = nil, *bloom = nil;
            for (NSDictionary *binding in shader[@"samplers"]) {
                if ([binding[@"name"] isEqualToString:@"V__ReShade__BackBuffer"]) backBuffer = binding;
                if ([binding[@"name"] isEqualToString:@"V__BloomSampler"]) bloom = binding;
            }
            check("Bloom: combine binds BackBuffer", backBuffer != nil);
            check("Bloom: combine binds BloomSampler", bloom != nil);
            if (backBuffer && bloom) {
                check("Bloom: combine texture slots differ",
                      [backBuffer[@"texture_slot"] longLongValue] != [bloom[@"texture_slot"] longLongValue]);
                check("Bloom: combine sampler slots differ",
                      [backBuffer[@"sampler_slot"] longLongValue] != [bloom[@"sampler_slot"] longLongValue]);
                check_equal_int("Bloom: combine BackBuffer texture slot",
                                [backBuffer[@"texture_slot"] longLongValue], 0);
                check_equal_int("Bloom: combine BloomSampler texture slot",
                                [bloom[@"texture_slot"] longLongValue], 1);
            }
        }

        compile_all_msl(json, "Bloom");
    }

    bridge_free(result);
}

static void test_lut(NSString *dir) {
    fprintf(stderr, "\n--- LUT.fx ---\n");
    NSString *path = [dir stringByAppendingPathComponent:@"LUT.fx"];
    write_file(path, kLutFx);

    // Without TEST_BOOST.
    FNVReShadeCompileResult *plain = compile_fx(path, @[ dir ], @[], @[]);
    check("LUT: baseline compile returned a result", plain != NULL);
    if (plain) {
        check("LUT: baseline ok == 1", plain->ok == 1);
        if (plain->ok != 1 && plain->errors)
            fprintf(stderr, "errors:\n%s\n", plain->errors);

        NSDictionary *json = parse_json(plain, "LUT");
        check("LUT: baseline JSON parsed", json != nil);
        if (json) {
            NSDictionary *lut = texture_named(json, @"V__LUTTex");
            check("LUT: external LUT texture reflected", lut != nil);
            if (lut) {
                check_equal_str("LUT: source annotation", lut[@"annotations"][@"source"], @"lut.png");
                check_equal_str("LUT: ui_type annotation", lut[@"annotations"][@"ui_type"], @"texture");
                check_equal_int("LUT: width", [lut[@"width"] longLongValue], 32);
                check_equal_int("LUT: height", [lut[@"height"] longLongValue], 1024);
                check_equal_str("LUT: format", lut[@"format"], @"rgba8");
            }

            check("LUT: baseline has no LUTBoost uniform",
                  uniform_named(json, @"V__LUTBoost") == nil);

            compile_all_msl(json, "LUT");
        }
        bridge_free(plain);
    }

    // With TEST_BOOST defined through the macro_names/macro_values C ABI.
    FNVReShadeCompileResult *boosted = compile_fx(path, @[ dir ], @[ @"TEST_BOOST" ], @[ @"1" ]);
    check("LUT: TEST_BOOST compile returned a result", boosted != NULL);
    if (boosted) {
        check("LUT: TEST_BOOST ok == 1", boosted->ok == 1);
        if (boosted->ok != 1 && boosted->errors)
            fprintf(stderr, "errors:\n%s\n", boosted->errors);

        NSDictionary *json = parse_json(boosted, "LUT+TEST_BOOST");
        check("LUT: TEST_BOOST JSON parsed", json != nil);
        if (json) {
            NSDictionary *boost = uniform_named(json, @"V__LUTBoost");
            check("LUT: TEST_BOOST adds the LUTBoost uniform", boost != nil);
            if (boost) {
                check("LUT: LUTBoost ui_min", near([boost[@"annotations"][@"ui_min"] floatValue], 0.0f));
                check("LUT: LUTBoost ui_max", near([boost[@"annotations"][@"ui_max"] floatValue], 4.0f));
                check("LUT: LUTBoost default", near([boost[@"default"][0] floatValue], 2.0f));
            }

            compile_all_msl(json, "LUT+TEST_BOOST");
        }
        bridge_free(boosted);
    }
}

static void test_complex(NSString *dir) {
    fprintf(stderr, "\n--- Complex.fx ---\n");
    NSString *path = [dir stringByAppendingPathComponent:@"Complex.fx"];
    write_file(path, kComplexFx);

    FNVReShadeCompileResult *result = compile_fx(path, @[ dir ], @[], @[]);
    check("Complex: compile returned a result", result != NULL);
    if (result == NULL) return;

    check("Complex: ok == 1", result->ok == 1);
    if (result->ok != 1 && result->errors)
        fprintf(stderr, "errors:\n%s\n", result->errors);

    NSDictionary *json = parse_json(result, "Complex");
    check("Complex: JSON parsed", json != nil);

    if (json) {
        // --- Uniform reflection: types, layout, arrays, matrices ---------------
        NSDictionary *tint = uniform_named(json, @"V__Tint");
        check("Complex: float3 uniform reflected", tint != nil);
        if (tint) {
            check_equal_str("Complex: float3 type", tint[@"type"], @"float");
            check_equal_int("Complex: float3 rows", [tint[@"rows"] longLongValue], 3);
            check_equal_int("Complex: float3 size", [tint[@"size"] longLongValue], 12);
            check("Complex: float3 default is 3 numbers", [tint[@"default"] count] == 3);
            check_equal_str("Complex: float3 ui_type", tint[@"annotations"][@"ui_type"], @"color");
        }

        NSDictionary *mode = uniform_named(json, @"V__Mode");
        check("Complex: int uniform reflected", mode != nil);
        if (mode) {
            check_equal_str("Complex: int type", mode[@"type"], @"int");
            check_equal_str("Complex: combo ui_type", mode[@"annotations"][@"ui_type"], @"combo");
            // ui_items is a NUL-separated list; verify it round-trips.
            NSString *items = mode[@"annotations"][@"ui_items"];
            check("Complex: ui_items round-trips",
                  [items isKindOfClass:[NSString class]] && [items containsString:@"A"] &&
                      [items containsString:@"B"] && [items containsString:@"C"]);
        }

        NSDictionary *weights = uniform_named(json, @"V__Weights");
        check("Complex: float array uniform reflected", weights != nil);
        if (weights) {
            check_equal_int("Complex: float array length", [weights[@"array_length"] longLongValue], 4);
            check_equal_int("Complex: float array size", [weights[@"size"] longLongValue], 64);
            NSArray *values = weights[@"default"];
            check("Complex: float array default count", values.count == 4);
            if (values.count == 4) {
                check("Complex: array values",
                      near([values[0] floatValue], 1.0f) && near([values[1] floatValue], 0.5f) &&
                          near([values[2] floatValue], 0.25f) && near([values[3] floatValue], 0.125f));
            }
        }

        NSDictionary *transform = uniform_named(json, @"V__Transform");
        check("Complex: float4x4 uniform reflected", transform != nil);
        if (transform) {
            check_equal_int("Complex: matrix rows", [transform[@"rows"] longLongValue], 4);
            check_equal_int("Complex: matrix cols", [transform[@"cols"] longLongValue], 4);
            check_equal_int("Complex: matrix size", [transform[@"size"] longLongValue], 64);
            check("Complex: matrix default has 16 numbers", [transform[@"default"] count] == 16);
        }

        NSDictionary *toggle = uniform_named(json, @"V__EnableTint");
        check("Complex: bool uniform reflected", toggle != nil);
        if (toggle)
            check_equal_str("Complex: bool type", toggle[@"type"], @"bool");

        NSDictionary *count = uniform_named(json, @"V__SampleCount");
        check("Complex: uint uniform reflected", count != nil);
        if (count)
            check_equal_str("Complex: uint type", count[@"type"], @"uint");

        // Utility uniforms from the namespace come first in the block, so verify
        // the whole block is densely packed and matches total_uniform_size.
        unsigned long long end = 0;
        for (NSDictionary *u in json[@"uniforms"])
            end = MAX(end, (unsigned long long)[u[@"offset"] longLongValue] +
                            (unsigned long long)[u[@"size"] longLongValue]);
        check("Complex: total_uniform_size covers all uniforms",
              end == (unsigned long long)[json[@"total_uniform_size"] longLongValue]);

        // --- Texture reflection: DEPTH semantic, 3D type, RGBA16F ---------------
        NSDictionary *depth = texture_named(json, @"V__DepthTex");
        check("Complex: DEPTH texture reflected", depth != nil);
        if (depth)
            check_equal_str("Complex: DEPTH semantic", depth[@"semantic"], @"DEPTH");

        NSDictionary *volume = texture_named(json, @"V__VolumeTex");
        check("Complex: 3D texture reflected", volume != nil);
        if (volume) {
            check_equal_str("Complex: 3D texture type", volume[@"type"], @"3d");
            check_equal_str("Complex: 3D texture format", volume[@"format"], @"r8");
            check_equal_int("Complex: 3D texture depth", [volume[@"depth"] longLongValue], 8);
        }

        NSDictionary *hdr = texture_named(json, @"V__HdrTarget");
        check("Complex: HDR render target reflected", hdr != nil);
        if (hdr) {
            check_equal_str("Complex: HDR format", hdr[@"format"], @"rgba16f");
            check("Complex: HDR is a render target", [hdr[@"render_target"] boolValue]);
        }

        // --- Pass state: blend factors, ops, write mask, topology -------------
        NSArray *passes = json[@"techniques"][0][@"passes"];
        check_equal_int("Complex: two passes", [passes count], 2);
        if (passes.count == 2) {
            NSDictionary *offscreen = passes[0];
            NSDictionary *composite = passes[1];

            check("Complex: offscreen clears", [offscreen[@"clear_render_targets"] boolValue]);
            check("Complex: offscreen blend disabled", ![offscreen[@"blend_enable"][0] boolValue]);

            check("Complex: composite blends", [composite[@"blend_enable"][0] boolValue]);
            check_equal_str("Complex: composite src blend", composite[@"src_blend"][0], @"source_alpha");
            check_equal_str("Complex: composite dest blend",
                            composite[@"dest_blend"][0], @"one_minus_source_alpha");
            check_equal_str("Complex: composite src blend alpha", composite[@"src_blend_alpha"][0], @"one");
            check_equal_str("Complex: composite dest blend alpha",
                            composite[@"dest_blend_alpha"][0], @"one_minus_source_alpha");
            check_equal_str("Complex: composite blend op", composite[@"blend_op"][0], @"add");
            check_equal_str("Complex: composite blend op alpha", composite[@"blend_op_alpha"][0], @"max");
            check_equal_int("Complex: composite write mask",
                            [composite[@"render_target_write_mask"][0] longLongValue], 7);
            check_equal_str("Complex: composite topology",
                            composite[@"primitive_topology"], @"triangle_strip");
            check_equal_int("Complex: composite vertex count",
                            [composite[@"num_vertices"] longLongValue], 4);
        }

        // --- Metal binding assignment: one slot per sampled texture/sampler -----
        for (NSDictionary *shader in json[@"shaders"]) {
            if (![shader[@"name"] isEqualToString:@"E__PSComplex"]) continue;

            NSMutableSet *textureSlots = [NSMutableSet set];
            NSMutableSet *samplerSlots = [NSMutableSet set];
            for (NSDictionary *binding in shader[@"samplers"]) {
                [textureSlots addObject:binding[@"texture_slot"]];
                [samplerSlots addObject:binding[@"sampler_slot"]];
            }
            // PSComplex samples BackBuffer + depth + 3D volume + HDR target.
            check_equal_int("Complex: four distinct texture slots", [textureSlots count], 4);
            check_equal_int("Complex: four distinct sampler slots", [samplerSlots count], 4);
            check_equal_int("Complex: uniform buffer slot",
                            [shader[@"uniform_buffer_slot"] longLongValue], 0);
        }

        compile_all_msl(json, "Complex");
    }

    bridge_free(result);
}

static void test_broken(NSString *dir) {
    fprintf(stderr, "\n--- Broken.fx ---\n");
    NSString *path = [dir stringByAppendingPathComponent:@"Broken.fx"];
    write_file(path, kBrokenFx);

    FNVReShadeCompileResult *result = compile_fx(path, @[ dir ], @[], @[]);
    check("Broken: compile returned a result (no crash)", result != NULL);
    if (result == NULL) return;

    check("Broken: ok == 0", result->ok == 0);
    check("Broken: errors string is non-NULL", result->errors != NULL);
    check("Broken: errors string is non-empty", result->errors != NULL && result->errors[0] != '\0');
    if (result->errors && result->errors[0])
        fprintf(stderr, "Broken.fx diagnostics (expected):\n%s\n", result->errors);

    bridge_free(result);

    // A missing file must also fail cleanly rather than crash.
    FNVReShadeCompileResult *missing = compile_fx(
        [dir stringByAppendingPathComponent:@"DoesNotExist.fx"], @[ dir ], @[], @[]);
    check("Missing file: compile returned a result (no crash)", missing != NULL);
    if (missing) {
        check("Missing file: ok == 0", missing->ok == 0);
        check("Missing file: errors string is non-empty",
              missing->errors != NULL && missing->errors[0] != '\0');
        bridge_free(missing);
    }
}

// ---------------------------------------------------------------------------
// Stage R2A: offscreen Metal GPU test of the Dear ImGui overlay
// ---------------------------------------------------------------------------

static id<MTLTexture> overlay_make_target(id<MTLDevice> device)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                width:640 height:480
                                                                         mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    return [device newTextureWithDescriptor:d];
}

static void overlay_clear_black(id<MTLTexture> tex)
{
    const NSUInteger bytes = (NSUInteger)tex.width * (NSUInteger)tex.height * 4;
    NSMutableData *zero = [NSMutableData dataWithLength:bytes]; // zero-filled
    [tex replaceRegion:MTLRegionMake2D(0, 0, tex.width, tex.height) mipmapLevel:0
             withBytes:zero.mutableBytes bytesPerRow:tex.width * 4];
}

static long overlay_count_nonblack(id<MTLTexture> tex)
{
    const NSUInteger bytes = (NSUInteger)tex.width * (NSUInteger)tex.height * 4;
    NSMutableData *data = [NSMutableData dataWithLength:bytes];
    [tex getBytes:data.mutableBytes bytesPerRow:tex.width * 4
        fromRegion:MTLRegionMake2D(0, 0, tex.width, tex.height) mipmapLevel:0];
    const uint8_t *px = (const uint8_t *)data.bytes;
    long nonblack = 0;
    for (NSUInteger i = 0; i < bytes; i += 4) {
        // Pure black was cleared to (0,0,0); alpha is stored as 255 by the
        // blending-preserving ImGui pipeline, so only RGB decides.
        if (px[i + 0] > 4 || px[i + 1] > 4 || px[i + 2] > 4)
            nonblack++;
    }
    return nonblack;
}

static void overlay_model_fill(FNVReShadeOverlayModel *model,
                               FNVReShadeOverlayTechnique techniques[2],
                               FNVReShadeOverlayUniform uniforms[4])
{
    static const char *preset_storage[] = {"Cinematic", "Retro CRT"};

    memset(techniques, 0, 2 * sizeof(FNVReShadeOverlayTechnique));
    techniques[0].index = 0;
    techniques[0].name = "Vibrance";
    techniques[0].effect_file = "Vibrance.fx";
    techniques[0].ui_label = "Vibrance";
    techniques[0].ui_tooltip = "Color saturation boost";
    techniques[0].enabled = 1;
    techniques[0].pass_count = 2;
    techniques[0].uniform_offset = 0;
    techniques[0].uniform_count = 2;

    techniques[1].index = 1;
    techniques[1].name = "Bloom";
    techniques[1].effect_file = "Bloom.fx";
    techniques[1].ui_label = "Bloom and lens dirt";
    techniques[1].enabled = 0;
    techniques[1].pass_count = 3;
    techniques[1].uniform_offset = 2;
    techniques[1].uniform_count = 2;

    memset(uniforms, 0, 4 * sizeof(FNVReShadeOverlayUniform));

    uniforms[0].index = 0; // float slider with range.
    uniforms[0].effect_file = "Vibrance.fx";
    uniforms[0].name = "vibrance";
    uniforms[0].ui_label = "Vibrance amount";
    uniforms[0].ui_category = "Colors";
    uniforms[0].ui_tooltip = "Strength of the saturation shift.";
    uniforms[0].type = FNV_RS_UNIFORM_FLOAT;
    uniforms[0].ui_type = FNV_RS_UI_SLIDER;
    uniforms[0].components = 1;
    uniforms[0].ui_min = -1.0f;
    uniforms[0].ui_max = 1.0f;
    uniforms[0].has_range = 1;
    uniforms[0].values[0] = 0.35f;
    uniforms[0].defaults[0] = 0.0f;

    uniforms[1].index = 1; // color (3 components).
    uniforms[1].effect_file = "Vibrance.fx";
    uniforms[1].name = "tint";
    uniforms[1].ui_label = "Tint color";
    uniforms[1].ui_category = "Colors";
    uniforms[1].type = FNV_RS_UNIFORM_FLOAT;
    uniforms[1].ui_type = FNV_RS_UI_COLOR;
    uniforms[1].components = 3;
    uniforms[1].values[0] = 0.8f;
    uniforms[1].values[1] = 0.4f;
    uniforms[1].values[2] = 0.2f;
    uniforms[1].defaults[0] = uniforms[1].defaults[1] = uniforms[1].defaults[2] = 1.0f;

    uniforms[2].index = 2; // combo with newline-delimited items.
    uniforms[2].effect_file = "Bloom.fx";
    uniforms[2].name = "bloom_quality";
    uniforms[2].ui_label = "Bloom quality";
    uniforms[2].ui_category = "Performance";
    uniforms[2].ui_items = "Low\nMedium\nHigh";
    uniforms[2].ui_items_len = (int)strlen(uniforms[2].ui_items);
    uniforms[2].type = FNV_RS_UNIFORM_INT;
    uniforms[2].ui_type = FNV_RS_UI_COMBO;
    uniforms[2].components = 1;
    uniforms[2].values[0] = 1.0f;
    uniforms[2].defaults[0] = 2.0f;

    uniforms[3].index = 3; // bool checkbox.
    uniforms[3].effect_file = "Bloom.fx";
    uniforms[3].name = "lens_dirt_enable";
    uniforms[3].ui_label = "Lens dirt";
    uniforms[3].ui_category = "Performance";
    uniforms[3].type = FNV_RS_UNIFORM_BOOL;
    uniforms[3].ui_type = FNV_RS_UI_BOOL;
    uniforms[3].components = 1;
    uniforms[3].values[0] = 0.0f;
    uniforms[3].defaults[0] = 1.0f;

    memset(model, 0, sizeof(*model));
    model->preset_names = preset_storage;
    model->preset_count = 2;
    model->active_preset_index = 0;
    model->active_preset_name = "Cinematic";
    model->preset_dirty = 1;
    model->effects_enabled = 1;
    model->fps = 60.0f;
    model->frame_time_ms = 16.6f;
    model->render_width = 640;
    model->render_height = 480;
    model->startup_banner_alpha = 0.0f;
    model->status_message = "test: synthetic model loaded";
    model->techniques = techniques;
    model->technique_count = 2;

    // ABI v3 Depth tab: an active scene depth (MSAA 4x, Depth32Float) with the
    // DisplayDepth preview on and the D3D9 linearization defaults.
    model->depth.available = 1;
    model->depth.width = 1920;
    model->depth.height = 1080;
    model->depth.sample_count = 4;
    model->depth.format_name = "Depth32Float";
    model->depth.preview_enabled = 1;
    model->depth.reversed = 0;
    model->depth.upside_down = 0;
    model->depth.logarithmic = 0;
    model->depth.far_plane = 1000.0f;
    model->uniforms = uniforms;
    model->uniform_count = 4;
}

static void test_overlay(void)
{
    fprintf(stderr, "\n--- Overlay (offscreen Metal GPU) ---\n");

    // The overlay ABI v2 symbols must be present in the shipping dylib (this
    // binary already holds a dlopen handle from main; resolve against it).
    void *handle = dlopen(NULL, RTLD_NOW | RTLD_LOCAL);
    typedef int (*overlay_init_fn)(void *);
    typedef void (*overlay_shutdown_fn)(void);
    typedef void (*overlay_set_visible_fn)(int);
    typedef int (*overlay_is_visible_fn)(void);
    typedef void (*overlay_render_fn)(void *, void *, void *, float, float, float, float,
                                      const FNVReShadeOverlayModel *,
                                      const FNVReShadeOverlayCallbacks *);
    overlay_init_fn overlay_init = (overlay_init_fn)dlsym(handle, "fnv_reshade_overlay_init");
    overlay_shutdown_fn overlay_shutdown =
        (overlay_shutdown_fn)dlsym(handle, "fnv_reshade_overlay_shutdown");
    overlay_set_visible_fn overlay_set_visible =
        (overlay_set_visible_fn)dlsym(handle, "fnv_reshade_overlay_set_visible");
    overlay_is_visible_fn overlay_is_visible =
        (overlay_is_visible_fn)dlsym(handle, "fnv_reshade_overlay_is_visible");
    overlay_render_fn overlay_render = (overlay_render_fn)dlsym(handle, "fnv_reshade_overlay_render");
    check("overlay: all fnv_reshade_overlay_* symbols resolved",
          overlay_init && overlay_shutdown && overlay_set_visible && overlay_is_visible &&
              overlay_render);
    if (!overlay_init || !overlay_render || !overlay_shutdown || !overlay_set_visible ||
        !overlay_is_visible)
        return;

    check("overlay: is_visible() == 0 before any call", overlay_is_visible() == 0);
    check("overlay: init(device) succeeded", overlay_init((__bridge void *)g_device) == 1);

    FNVReShadeOverlayModel model;
    FNVReShadeOverlayTechnique techniques[2];
    FNVReShadeOverlayUniform uniforms[4];
    overlay_model_fill(&model, techniques, uniforms);

    // Every callback is NULL (the host did not wire any action), so the Depth tab
    // widgets must render without a host.
    static const FNVReShadeOverlayCallbacks callbacks = {
        NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL};

    id<MTLCommandQueue> queue = [g_device newCommandQueue];

    // --- Visible overlay frame -----------------------------------------------
    overlay_set_visible(1);
    check("overlay: is_visible() == 1 after set_visible(1)", overlay_is_visible() == 1);

    id<MTLTexture> tex = overlay_make_target(g_device);
    check("overlay: render target texture allocated", tex != nil);
    if (tex == nil)
        return;
    overlay_clear_black(tex);

    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    overlay_render((__bridge void *)g_device, (__bridge void *)cmd, (__bridge void *)tex, 640.0f,
                   480.0f, 1.0f, 1.0f / 60.0f, &model, &callbacks);
    [cmd commit];
    [cmd waitUntilCompleted];
    check("overlay: visible command buffer completed without error",
          cmd.status == MTLCommandBufferStatusCompleted && cmd.error == nil);

    const long visible_pixels = overlay_count_nonblack(tex);
    fprintf(stderr, "overlay: visible frame non-black pixel count = %ld\n", visible_pixels);
    check("overlay: visible frame rendered >1000 non-black pixels", visible_pixels > 1000);

    // --- Hidden + startup banner frame ----------------------------------------
    overlay_set_visible(0);
    check("overlay: is_visible() == 0 after set_visible(0)", overlay_is_visible() == 0);
    model.startup_banner_alpha = 1.0f;

    id<MTLTexture> banner_tex = overlay_make_target(g_device);
    check("overlay: banner render target allocated", banner_tex != nil);
    if (banner_tex != nil) {
        overlay_clear_black(banner_tex);
        id<MTLCommandBuffer> banner_cmd = [queue commandBuffer];
        overlay_render((__bridge void *)g_device, (__bridge void *)banner_cmd,
                       (__bridge void *)banner_tex, 640.0f, 480.0f, 1.0f, 1.0f / 60.0f, &model,
                       &callbacks);
        [banner_cmd commit];
        [banner_cmd waitUntilCompleted];
        check("overlay: banner command buffer completed",
              banner_cmd.status == MTLCommandBufferStatusCompleted && banner_cmd.error == nil);
        const long banner_pixels = overlay_count_nonblack(banner_tex);
        fprintf(stderr, "overlay: banner frame non-black pixel count = %ld\n", banner_pixels);
        check("overlay: startup banner rendered pixels while hidden", banner_pixels > 100);
    }

    // --- Hidden + faded banner: zero GPU work but must stay clean --------------
    model.startup_banner_alpha = 0.0f;
    id<MTLCommandBuffer> empty_cmd = [queue commandBuffer];
    overlay_render((__bridge void *)g_device, (__bridge void *)empty_cmd, (__bridge void *)tex,
                   640.0f, 480.0f, 1.0f, 1.0f / 60.0f, &model, &callbacks);
    [empty_cmd commit];
    [empty_cmd waitUntilCompleted];
    check("overlay: fully-hidden render completes cleanly",
          empty_cmd.status == MTLCommandBufferStatusCompleted);

    overlay_shutdown();
    check("overlay: is_visible() == 0 after shutdown", overlay_is_visible() == 0);
}

// ---------------------------------------------------------------------------

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: %s <path/to/libmacbeth_reshade.dylib>\n", argv[0]);
            return 2;
        }

        void *handle = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
        if (handle == NULL) {
            fprintf(stderr, "FATAL: dlopen(%s) failed: %s\n", argv[1], dlerror());
            return 1;
        }

        bridge_version = (fnv_bridge_version_fn)dlsym(handle, "fnv_reshade_bridge_version");
        bridge_compile = (fnv_compile_fn)dlsym(handle, "fnv_reshade_compile_fx");
        bridge_free = (fnv_free_fn)dlsym(handle, "fnv_reshade_free_result");
        if (!bridge_version || !bridge_compile || !bridge_free) {
            fprintf(stderr, "FATAL: %s does not export the fnv_reshade_* C ABI\n", argv[1]);
            return 1;
        }

        check("bridge_version() == 3", bridge_version() == 3);

        g_device = MTLCreateSystemDefaultDevice();
        if (g_device == nil) {
            fprintf(stderr, "SKIP: no Metal device available; cannot validate generated MSL\n");
            return 77;
        }
        fprintf(stderr, "Metal device: %s (macOS %s)\n",
                [[g_device name] UTF8String],
                [[[NSProcessInfo processInfo] operatingSystemVersionString] UTF8String]);

        NSString *dir = NSTemporaryDirectory();
        dir = [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"fnv-reshade-test-%d-%u", getpid(), arc4random()]];
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:&error]) {
            fprintf(stderr, "FATAL: could not create %s: %s\n", [dir UTF8String],
                    error ? [[error localizedDescription] UTF8String] : "unknown");
            return 1;
        }
        write_file([dir stringByAppendingPathComponent:@"ReShade.fxh"], kReShadeFxh);

        test_vibrance(dir);
        test_bloom(dir);
        test_lut(dir);
        test_complex(dir);
        test_broken(dir);
        test_overlay();

        [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];

        fprintf(stderr, "\n%d checks, %d failure(s); %d MSL entry point(s) compiled by Metal\n",
                checks, failures, g_metal_shaders_compiled);

        if (g_metal_shaders_compiled == 0) {
            fprintf(stderr, "FAIL: no MSL entry point reached the Metal compiler\n");
            failures++;
        }
        if (g_metal_shaders_failed != 0) {
            fprintf(stderr, "FAIL: %d MSL entry point(s) rejected by Metal\n", g_metal_shaders_failed);
            failures++;
        }

        return failures == 0 ? 0 : 1;
    }
}
