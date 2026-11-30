// Exercise the native Apple frame-generation pipeline (macos/FNVAppleFG.m) with synthetic frames:
// verifies that it starts, produces generated frames, keeps them in order, and that a static
// picture comes back from the captures unchanged (which is what the stability blend promises).
//
// Usage: apple_fg_test <static|motion> [frames]

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "FNVAppleFG.h"

static const int kW = 640;
static const int kH = 360;

static uint8_t *g_pixels;

// A picture with a gradient and a checker: enough contrast for the blend's weight, and a block
// that can be moved between frames.
static void draw_frame(uint8_t *dst, int shift) {
    for (int y = 0; y < kH; y++) {
        for (int x = 0; x < kW; x++) {
            int sx = (x + shift) % kW;
            uint8_t r = (uint8_t)(sx * 255 / kW);
            uint8_t g = (uint8_t)(y * 255 / kH);
            uint8_t b = ((sx / 8 + y / 8) & 1) ? 235 : 20;
            int block = (x > kW / 2 - 40 && x < kW / 2 + 40 && y > kH / 2 - 40 && y < kH / 2 + 40);
            if (block) { r = 250; g = 250; b = 250; }
            uint8_t *p = dst + (y * kW + x) * 4;
            p[0] = b; p[1] = g; p[2] = r; p[3] = 255;
        }
    }
}

// The analytic picture at a point, before any rasterisation: the background slides, the white block
// is fixed (a HUD element), and the checker is a hard square wave. Supersampling it gives the frame
// the interpolator would have to draw at a fractional phase.
static void pattern_at(double x, double y, double shift, double rgb[3]) {
    double sx = fmod(x + shift, (double)kW);
    if (sx < 0) sx += kW;
    rgb[0] = sx / kW;
    rgb[1] = y / (double)kH;
    rgb[2] = ((int)floor(sx / 8.0) + (int)floor(y / 8.0)) & 1 ? 235.0 / 255.0 : 20.0 / 255.0;
    if (x > kW / 2 - 40 && x < kW / 2 + 40 && y > kH / 2 - 40 && y < kH / 2 + 40) {
        rgb[0] = rgb[1] = rgb[2] = 250.0 / 255.0;
    }
}

static void ground_truth(uint8_t *dst, double shift) {
    for (int y = 0; y < kH; y++) {
        for (int x = 0; x < kW; x++) {
            double sum[3] = {0, 0, 0};
            for (int sy = 0; sy < 4; sy++) {
                for (int sx = 0; sx < 4; sx++) {
                    double c[3];
                    pattern_at(x + (sx + 0.5) / 4.0, y + (sy + 0.5) / 4.0, shift, c);
                    for (int k = 0; k < 3; k++) sum[k] += c[k];
                }
            }
            uint8_t *q = dst + (y * kW + x) * 4;
            q[0] = (uint8_t)(sum[2] / 16.0 * 255.0);
            q[1] = (uint8_t)(sum[1] / 16.0 * 255.0);
            q[2] = (uint8_t)(sum[0] / 16.0 * 255.0);
            q[3] = 255;
        }
    }
}

static double psnr(const uint8_t *a, const uint8_t *b) {
    double se = 0.0;
    for (int i = 0; i < kW * kH; i++) {
        for (int c = 0; c < 3; c++) {
            double d = (double)a[i * 4 + c] - (double)b[i * 4 + c];
            se += d * d;
        }
    }
    double mse = se / (kW * kH * 3);
    return mse <= 0.0 ? 99.0 : 10.0 * log10(255.0 * 255.0 / mse);
}

// Changing the frame size mid-stream resets the pipeline (a new ring, a new Neural Engine session,
// new MetalFX resources). Exercise it: generation must resume after each change.
static int run_resize(id<MTLDevice> dev, id<MTLCommandQueue> queue) {
    int sizes[4][2] = {{640, 360}, {800, 450}, {640, 360}, {1280, 720}};
    int problems = 0;
    for (int phase = 0; phase < 4; phase++) {
        int W = sizes[phase][0], H = sizes[phase][1];
        MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:W height:H mipmapped:NO];
        sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> sources[3];
        id<MTLBuffer> staging[3];
        for (int i = 0; i < 3; i++) {
            sources[i] = [dev newTextureWithDescriptor:sd];
            staging[i] = [dev newBufferWithLength:(NSUInteger)W * H * 4 options:MTLResourceStorageModeShared];
        }
        MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:W height:H mipmapped:NO];
        dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> drawable = [dev newTextureWithDescriptor:dd];
        int generated = 0;
        for (int frame = 0; frame < 25; frame++) {
            int slot = frame % 3;
            uint8_t *pixels = (uint8_t *)staging[slot].contents;
            for (int y = 0; y < H; y++) {
                for (int x = 0; x < W; x++) {
                    uint8_t *q = pixels + ((size_t)y * W + x) * 4;
                    q[0] = (uint8_t)((x + frame * 2) * 255 / W);
                    q[1] = (uint8_t)(y * 255 / H);
                    q[2] = (uint8_t)(((x / 8 + y / 8) & 1) ? 220 : 30);
                    q[3] = 255;
                }
            }
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> up = [cb blitCommandEncoder];
            [up copyFromBuffer:staging[slot] sourceOffset:0 sourceBytesPerRow:(NSUInteger)W * 4
             sourceBytesPerImage:(NSUInteger)W * H * 4 sourceSize:MTLSizeMake(W, H, 1)
                       toTexture:sources[slot] destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [up endEncoding];
            FNVAppleFGOutput out = fnv_apple_fg_present(dev, cb, sources[slot], drawable, 1.0 / 30.0);
            if (out.status == FNVAppleFGGenerated) generated++;
            if (getenv("FNV_APPLE_FG_TRACE")) {
                fprintf(stderr, "  resize %d frame %d: %s\n", phase, frame,
                        out.status == FNVAppleFGGenerated ? "generated" : (out.status == FNVAppleFGReal ? "real" : "inactive"));
            }
            [cb commit];
            [cb waitUntilCompleted];
            [NSThread sleepForTimeInterval:1.0 / 30.0];
        }
        printf("resize %d: %dx%d generated=%d engine=%s\n", phase, W, H, generated, fnv_apple_fg_status());
        if (generated < 8) {
            fprintf(stderr, "resize %d (%dx%d): only %d generated frames\n", phase, W, H, generated);
            problems++;
        }
    }
    return problems;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *mode = argc > 1 ? argv[1] : "static";
        int frames = argc > 2 ? atoi(argv[2]) : 90;
        int moving = strcmp(mode, "motion") == 0 || strcmp(mode, "quality") == 0;
        int quality = strcmp(mode, "quality") == 0;
        double generated_psnr = 0.0, mixed_psnr = 0.0;
        int psnr_count = 0;

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            fprintf(stderr, "no Metal device\n");
            return 77;
        }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        if (!queue) {
            fprintf(stderr, "no Metal queue\n");
            return 77;
        }
        if (!fnv_apple_fg_is_available(dev)) {
            fprintf(stderr, "native frame generation not available on this host\n");
            return 77;
        }
        if (strcmp(mode, "resize") == 0) return run_resize(dev, queue) == 0 ? 0 : 1;

        // Three source frames, as a game's back buffer would come round again.
        MTLTextureDescriptor *src_desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                             width:kW height:kH mipmapped:NO];
        src_desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> sources[3];
        for (int i = 0; i < 3; i++) sources[i] = [dev newTextureWithDescriptor:src_desc];

        MTLTextureDescriptor *dst_desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                             width:kW height:kH mipmapped:NO];
        dst_desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> drawable = [dev newTextureWithDescriptor:dst_desc];

        id<MTLBuffer> staging[3];
        for (int i = 0; i < 3; i++) {
            staging[i] = [dev newBufferWithLength:(NSUInteger)kW * kH * 4 options:MTLResourceStorageModeShared];
        }
        id<MTLBuffer> readback = [dev newBufferWithLength:(NSUInteger)kW * kH * 4 options:MTLResourceStorageModeShared];

        const char *dump_dir = getenv("FNV_APPLE_FG_DUMP");
        int dumped = 0;
        int generated = 0, real = 0, inactive = 0;
        int out_of_order = 0;
        double worst_static = 0.0;
        uint64_t steps = 0;

        for (int frame = 0; frame < frames; frame++) {
            int shift = moving ? frame * 3 : 0;
            int slot = frame % 3;
            draw_frame(staging[slot].contents, shift);

            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> up = [cb blitCommandEncoder];
            [up copyFromBuffer:staging[slot] sourceOffset:0 sourceBytesPerRow:(NSUInteger)kW * 4
             sourceBytesPerImage:(NSUInteger)kW * kH * 4 sourceSize:MTLSizeMake(kW, kH, 1)
                       toTexture:sources[slot] destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [up endEncoding];

            FNVAppleFGOutput out = fnv_apple_fg_present(dev, cb, sources[slot], drawable, 1.0 / 30.0);
            switch (out.status) {
                case FNVAppleFGGenerated:
                    generated++;
                    if (!out.realTex) out_of_order++;
                    break;
                case FNVAppleFGReal:
                    real++;
                    if (!out.realTex) out_of_order++;
                    break;
                default:
                    inactive++;
                    break;
            }

            id<MTLBlitCommandEncoder> down = [cb blitCommandEncoder];
            [down copyFromTexture:drawable sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(kW, kH, 1) toBuffer:readback destinationOffset:0
               destinationBytesPerRow:(NSUInteger)kW * 4 destinationBytesPerImage:(NSUInteger)kW * kH * 4];
            [down endEncoding];
            [cb commit];
            [cb waitUntilCompleted];

            if (out.status == FNVAppleFGGenerated) {
                // The picture is static, so the blend owes the captures themselves: every pixel of
                // the generated frame must come back unchanged.
                const uint8_t *got = (const uint8_t *)readback.contents;
                const uint8_t *want = (const uint8_t *)staging[slot].contents;
                if (!moving) {
                    long total = 0;
                    int maximum = 0;
                    for (int i = 0; i < kW * kH; i++) {
                        for (int c = 0; c < 3; c++) {
                            int d = abs((int)got[i * 4 + c] - (int)want[i * 4 + c]);
                            total += d;
                            if (d > maximum) maximum = d;
                        }
                    }
                    double mean = (double)total / (kW * kH * 3);
                    if (mean > worst_static) worst_static = mean;
                    if (maximum > 3) {
                        fprintf(stderr, "frame %d: generated image differs from the static capture by %d\n", frame, maximum);
                        out_of_order++;
                    }
                }
                if (quality) {
                    static uint8_t truth[(size_t)640 * 360 * 4];
                    static uint8_t mixed[(size_t)640 * 360 * 4];
                    ground_truth(truth, (frame - 1.5) * 3.0);
                    const uint8_t *a = (const uint8_t *)staging[(frame - 2 + 3) % 3].contents;
                    const uint8_t *b = (const uint8_t *)staging[(frame - 1) % 3].contents;
                    for (int i = 0; i < kW * kH; i++) {
                        for (int c = 0; c < 3; c++) mixed[i * 4 + c] = (uint8_t)(((int)a[i * 4 + c] + (int)b[i * 4 + c]) / 2);
                        mixed[i * 4 + 3] = 255;
                    }
                    double p = psnr(got, truth);
                    double q = psnr(mixed, truth);
                    generated_psnr += p;
                    mixed_psnr += q;
                    psnr_count++;
                    if (frame % 10 == 0) fprintf(stderr, "frame %d: generated %.2f dB, captures' mix %.2f dB\n", frame, p, q);
                }
                if (dump_dir && (dumped < 3 || frame % 15 == 0)) {
                    char path[1024];
                    snprintf(path, sizeof(path), "%s/%s-%03d.ppm", dump_dir, mode, frame);
                    FILE *f = fopen(path, "wb");
                    if (f) {
                        const uint8_t *got = (const uint8_t *)readback.contents;
                        fprintf(f, "P6\n%d %d\n255\n", kW, kH);
                        for (int i = 0; i < kW * kH; i++) {
                            uint8_t rgb[3] = { got[i * 4 + 2], got[i * 4 + 1], got[i * 4 + 0] };
                            fwrite(rgb, 1, 3, f);
                        }
                        fclose(f);
                        dumped++;
                    }
                }
            }
            steps++;
            // Let the engine's asynchronous work run, as a real frame interval would.
            [NSThread sleepForTimeInterval:1.0 / 30.0];
        }

        if (psnr_count > 0) {
            fprintf(stderr, "quality: generated %.2f dB, captures' mix %.2f dB (%d frames)\n",
                    generated_psnr / psnr_count, mixed_psnr / psnr_count, psnr_count);
        }
        printf("mode=%s frames=%d generated=%d real=%d inactive=%d problems=%d worst_static_mean=%.3f engine=%s\n",
               mode, frames, generated, real, inactive, out_of_order, worst_static, fnv_apple_fg_status());
        fnv_apple_fg_reset();

        if (out_of_order > 0) return 1;
        if (generated < frames / 4) {
            fprintf(stderr, "too few generated frames (%d of %d)\n", generated, frames);
            return 1;
        }
        if (!moving && worst_static > 1.0) {
            fprintf(stderr, "static picture not preserved (mean %.2f)\n", worst_static);
            return 1;
        }
        if (psnr_count > 0) {
            double generated = generated_psnr / psnr_count;
            double mixed = mixed_psnr / psnr_count;
            if (generated < mixed + 0.5) {
                fprintf(stderr, "generated images (%.2f dB) are no better than mixing the captures (%.2f dB)\n",
                        generated, mixed);
                return 1;
            }
        }
        return 0;
    }
}
