// Exercise the 32-bit guest <-> 64-bit native mtld3d COM bridge end-to-end.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "com.h"
#include "d3d9_mtld3d.h"
#include "FNVDisplay.h"
#include "FNVGuestMemory.h"
#include "FNVSurface.h"

uint8_t *MEM;
HostImport host_imports[MAX_IMPORTS];
int host_import_count;
extern const ShimTable d3d9_shims;

void rt_trap(CPU *c, int kind, uint32_t address) {
    (void)c;
    fprintf(stderr, "unexpected trap %d at %#x\n", kind, address);
    abort();
}

static NSWindow *g_win;
static NSView *g_view;

// Standalone-link stub for the optional mtld3d present hook. FNVPostProcess.m is not part of this
// test build and ld64 refuses the bridge's weak undefined reference, so provide a stub that
// declines every phase (return 0 = keep mtld3d's native present path).
int fnv_mtld3d_present_hook(uint32_t phase, void *device, void *queue, void *cmd_buf, void *layer,
                            void *drawable, void *source_tex, uint64_t seq, void *userdata) {
    (void)phase; (void)device; (void)queue; (void)cmd_buf;
    (void)layer; (void)drawable; (void)source_tex; (void)seq; (void)userdata;
    return 0;
}

void *fnv_host_view(void) {
    if (!g_view) {
        [NSApplication sharedApplication];
        g_win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 640, 480)
                                            styleMask:NSWindowStyleMaskBorderless
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
        g_view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 480)];
        [g_win setContentView:g_view];
    }
    return (__bridge void *)g_view;
}

static uint32_t test_stack;

static uint32_t invoke(ShimFn fn, const uint32_t *args, unsigned n) {
    CPU c = {0};
    SETREG(&c, R_ESP, test_stack);
    P32(test_stack, 0x12345678u);
    for (unsigned i = 0; i < n; i++) P32(test_stack + 4 + 4 * i, args[i]);
    fn(&c);
    if (REG(&c, R_ESP) != test_stack + 4 + 4 * n) fprintf(stderr, "ESP MISMATCH n=%u got=%#x want=%#x\n", n, REG(&c, R_ESP), test_stack + 4 + 4 * n);
    assert(REG(&c, R_ESP) == test_stack + 4 + 4 * n);
    return REG(&c, R_EAX);
}

static uint32_t call_com(uint32_t obj, unsigned slot, const uint32_t *extra, unsigned n) {
    uint32_t thunk = G32(G32(obj) + 4 * slot);
    uint32_t args[16] = {obj};
    assert(n < 16 && thunk >= IMPORT_THUNK_BASE && (thunk - IMPORT_THUNK_BASE) % 4 == 0);
    unsigned i = (thunk - IMPORT_THUNK_BASE) / 4;
    assert(i < (unsigned)host_import_count);
    for (unsigned j = 0; j < n; j++) args[j + 1] = extra[j];
    return invoke(host_imports[i].fn, args, n + 1);
}

#define CHECK(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); return 1; } } while (0)

int main(void) {
    @autoreleasepool {
        id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
        if (!mtl) {
            fprintf(stderr, "SKIP: no Metal device\n");
            return 77;
        }
        CHECK(d3d9_mtld3d_active(), "FNV_RENDERER=mtld3d must be active");

        MEM = fnv_reserve_guest();
        CHECK(MEM != MAP_FAILED, "guest MEM reservation");
        test_stack = gmalloc(256);

        // 1. Direct3DCreate9(32)
        uint32_t sdk = 32;
        uint32_t d3d = invoke(d3d9_shims.list[0].fn, &sdk, 1);
        CHECK(d3d != 0, "Direct3DCreate9 returned non-null guest proxy");
        printf("PASS Direct3DCreate9 -> %#x\n", d3d);

        // 2. GetAdapterIdentifier (slot 5) - 1100-byte 32-bit struct
        uint32_t ident = gmalloc(1100);
        uint32_t a_ident[3] = { 0, 0, ident };
        uint32_t hr = call_com(d3d, 5, a_ident, 3);
        CHECK(hr == 0, "GetAdapterIdentifier returned D3D_OK");
        CHECK(MEM[ident] != 0 || MEM[ident + 512] != 0, "GetAdapterIdentifier populated Driver/Description");
        CHECK(strcmp((const char *)(MEM + ident + 512), fnv_display_adapter_description()) == 0,
              "GetAdapterIdentifier Description matches fnv_display_adapter_description()");
        printf("PASS GetAdapterIdentifier: driver='%s' desc='%s'\n",
               (const char *)(MEM + ident), (const char *)(MEM + ident + 512));

        // 3. GetDeviceCaps (slot 14)
        uint32_t caps = gmalloc(304);
        uint32_t a_caps[3] = { 0, 1, caps };
        hr = call_com(d3d, 14, a_caps, 3);
        CHECK(hr == 0, "GetDeviceCaps returned D3D_OK");
        CHECK(G32(caps + 84) > 0, "GetDeviceCaps MaxTextureWidth > 0");
        printf("PASS GetDeviceCaps: MaxTextureWidth=%u\n", G32(caps + 84));

        // 4. Render Scale: display-mode enumeration must synthesize the configured render
        //    resolution as mode 0 with a consistent refresh rate across EnumAdapterModes and
        //    GetAdapterDisplayMode (important on external 4K/high-Hz monitors).
        unsigned saved_w = fnv_display_width(), saved_h = fnv_display_height();
        int saved_hz = fnv_display_refresh();
        fnv_display_set_refresh(144);
        fnv_display_configure_scaled(3840, 2160, 85); // 3264x1836 (non-standard 4K 85% mode)
        CHECK(fnv_display_width() == 3264 && fnv_display_height() == 1836,
              "fnv_display_configure_scaled(3840,2160,85) -> 3264x1836");
        uint32_t a_mc[2] = { 0, 22 }; // adapter 0, D3DFMT_X8R8G8B8
        uint32_t nmode = call_com(d3d, 6, a_mc, 2);
        CHECK(nmode > 0, "GetAdapterModeCount(0, D3DFMT_X8R8G8B8) > 0 with scaled render resolution");
        uint32_t dmode = gmalloc(16);
        memset(MEM + dmode, 0, 16);
        uint32_t a_enum0[4] = { 0, 22, 0, dmode };
        hr = call_com(d3d, 7, a_enum0, 4);
        CHECK(hr == 0, "EnumAdapterModes(0, 22, 0) returned D3D_OK");
        CHECK(G32(dmode) == 3264 && G32(dmode + 4) == 1836,
              "EnumAdapterModes mode 0 reports the scaled render resolution 3264x1836");
        CHECK(G32(dmode + 8) == 144 && G32(dmode + 12) == 22,
              "EnumAdapterModes mode 0 reports 144Hz refresh and X8R8G8B8 format");
        if (nmode > 1) {
            memset(MEM + dmode, 0, 16);
            uint32_t a_enum1[4] = { 0, 22, 1, dmode };
            hr = call_com(d3d, 7, a_enum1, 4);
            CHECK(hr == 0, "EnumAdapterModes(0, 22, 1) forwards to the host and still succeeds");
        }
        memset(MEM + dmode, 0, 16);
        uint32_t a_dm[2] = { 0, dmode };
        hr = call_com(d3d, 8, a_dm, 2);
        CHECK(hr == 0, "GetAdapterDisplayMode(0) returned D3D_OK");
        CHECK(G32(dmode) == 3264 && G32(dmode + 4) == 1836 && G32(dmode + 8) == 144,
              "GetAdapterDisplayMode reports matching 3264x1836@144Hz");
        printf("PASS GetAdapterModeCount=%u, EnumAdapterModes[0]=3264x1836@144Hz, GetAdapterDisplayMode=3264x1836@144Hz\n",
               nmode);
        fnv_display_set_refresh(saved_hz);
        fnv_display_configure(saved_w, saved_h);

        // 4b. CreateDevice (slot 16) with Windowed=FALSE (0) -> bridge rewrites to TRUE
        uint32_t pp = gmalloc(56);
        memset(MEM + pp, 0, 56);
        P32(pp + 0, 640);  // BackBufferWidth
        P32(pp + 4, 480);  // BackBufferHeight
        P32(pp + 8, 21);   // D3DFMT_A8R8G8B8
        P32(pp + 12, 1);   // BackBufferCount
        P32(pp + 24, 1);   // D3DSWAPEFFECT_DISCARD
        P32(pp + 32, 0);   // Windowed = FALSE (must be rewritten to TRUE)
        P32(pp + 36, 1);   // EnableAutoDepthStencil
        P32(pp + 40, 75);  // D3DFMT_D24S8
        uint32_t dev_out = gmalloc(4);
        uint32_t a_dev[6] = { 0, 1, 0x1234u, 0x40u, pp, dev_out };
        hr = call_com(d3d, 16, a_dev, 6);
        uint32_t dev = G32(dev_out);
        CHECK(hr == 0 && dev != 0, "CreateDevice succeeded with Windowed=FALSE rewrite");
        printf("PASS CreateDevice -> %#x\n", dev);

        // 5. CreateTexture (slot 23) + LockRect (slot 19) + write + UnlockRect (slot 20)
        uint32_t tex_out = gmalloc(4);
        uint32_t a_tex[8] = { 64, 64, 1, 0, 21, 1 /*MANAGED*/, tex_out, 0 };
        hr = call_com(dev, 23, a_tex, 8);
        uint32_t tex = G32(tex_out);
        CHECK(hr == 0 && tex != 0, "CreateTexture succeeded");
        uint32_t lr = gmalloc(8);
        uint32_t a_lock[4] = { 0, lr, 0, 0 };
        hr = call_com(tex, 19, a_lock, 4);
        CHECK(hr == 0, "Texture::LockRect succeeded");
        uint32_t pitch = G32(lr), bits = G32(lr + 4);
        CHECK(pitch >= 64 * 4 && bits != 0, "Texture::LockRect returned valid pitch & guest ptr");
        memset(MEM + bits, 0xAB, (size_t)pitch * 64);
        uint32_t a_unlock[1] = { 0 };
        hr = call_com(tex, 20, a_unlock, 1);
        CHECK(hr == 0, "Texture::UnlockRect succeeded");
        printf("PASS CreateTexture + LockRect + UnlockRect (pitch=%u, bits=%#x)\n", pitch, bits);

        // 6. CreateVertexBuffer (slot 26) + Lock (slot 11) + write + Unlock (slot 12)
        uint32_t vb_out = gmalloc(4);
        uint32_t a_vb[6] = { 256, 0, 0, 1 /*MANAGED*/, vb_out, 0 };
        hr = call_com(dev, 26, a_vb, 6);
        uint32_t vb = G32(vb_out);
        CHECK(hr == 0 && vb != 0, "CreateVertexBuffer succeeded");
        uint32_t vb_ptr_out = gmalloc(4);
        uint32_t a_vblock[4] = { 0, 256, vb_ptr_out, 0 };
        hr = call_com(vb, 11, a_vblock, 4);
        CHECK(hr == 0 && G32(vb_ptr_out) != 0, "VertexBuffer::Lock succeeded");
        memset(MEM + G32(vb_ptr_out), 0x55, 256);
        hr = call_com(vb, 12, NULL, 0);
        CHECK(hr == 0, "VertexBuffer::Unlock succeeded");
        printf("PASS CreateVertexBuffer + Lock + Unlock\n");

        // 7. Clear (slot 43) + Present (slot 17)
        float z = 1.0f;
        uint32_t z_bits = 0;
        memcpy(&z_bits, &z, 4);
        uint32_t a_clear[6] = { 0, 0, 1 /*TARGET*/, 0xFF112233u, z_bits, 0 };
        hr = call_com(dev, 43, a_clear, 6);
        CHECK(hr == 0, "Device::Clear succeeded");
        uint32_t a_pres[4] = { 0, 0, 0, 0 };
        hr = call_com(dev, 17, a_pres, 4);
        CHECK(hr == 0, "Device::Present succeeded");
        printf("PASS Clear + Present\n");

        // 8. D3DXLoadSurfaceFromSurface: GPU render-target readback + DXT compression (issue #8).
        //    Oblivion's FaceGen skin texture is rendered into an A8R8G8B8 render target and then
        //    compressed into a managed DXT1/DXT5 mip chain, so this must not need a lockable source.
        {
            const uint32_t kSkin = 0xFFD2A582u;  // A=255 R=210 G=165 B=130
            const int kR = 210, kG = 165, kB = 130;
            uint32_t rt_out = gmalloc(4);
            uint32_t a_rt[8] = { 16, 16, 21, 0 /*MS*/, 0 /*MSQ*/, 0 /*Lockable*/, rt_out, 0 };
            hr = call_com(dev, 28, a_rt, 8);
            uint32_t rt = G32(rt_out);
            CHECK(hr == 0 && rt != 0, "CreateRenderTarget(16x16 A8R8G8B8) succeeded");

            uint32_t saved_rt_out = gmalloc(4);
            hr = call_com(dev, 38, (uint32_t[]){ 0, saved_rt_out }, 2);
            CHECK(hr == 0, "GetRenderTarget succeeded");
            uint32_t saved_rt = G32(saved_rt_out);
            hr = call_com(dev, 37, (uint32_t[]){ 0, rt }, 2);
            CHECK(hr == 0, "SetRenderTarget(RT surface) succeeded");
            uint32_t a_clr[6] = { 0, 0, 1 /*TARGET*/, kSkin, 0, 0 };
            hr = call_com(dev, 43, a_clr, 6);
            CHECK(hr == 0, "Clear(render target, skin tone) succeeded");
            hr = call_com(dev, 37, (uint32_t[]){ 0, saved_rt }, 2);
            CHECK(hr == 0, "SetRenderTarget(restore) succeeded");
            call_com(saved_rt, 2, NULL, 0);

            // Decode BC1 endpoint colours; BC3 colour blocks use the same layout after the alpha block.
            struct { uint32_t fmt; const char *name; } dxts[2] = {
                { 0x31545844u, "DXT1" },  // 'DXT1'
                { 0x35545844u, "DXT5" },  // 'DXT5'
            };
            for (int t = 0; t < 2; t++) {
                uint32_t dxt_out = gmalloc(4);
                uint32_t a_dxt[8] = { 16, 16, 1, 0, dxts[t].fmt, 1 /*MANAGED*/, dxt_out, 0 };
                hr = call_com(dev, 23, a_dxt, 8);
                uint32_t dxt = G32(dxt_out);
                CHECK(hr == 0 && dxt != 0, "CreateTexture(DXT) succeeded");
                uint32_t lvl_out = gmalloc(4);
                hr = call_com(dxt, 18, (uint32_t[]){ 0, lvl_out }, 2);
                uint32_t dxt_surf = G32(lvl_out);
                CHECK(hr == 0 && dxt_surf != 0, "Texture::GetSurfaceLevel(DXT) succeeded");
                CHECK(d3d9_mtld3d_load_surface_from_surface(dxt_surf, 0, rt, 0, 1, 0x480199u) == 1,
                      "load_surface_from_surface(RT -> DXT) succeeded");

                uint32_t lr2 = gmalloc(8);
                hr = call_com(dxt_surf, 13, (uint32_t[]){ lr2, 0, 0x10 /*READONLY*/ }, 3);
                CHECK(hr == 0, "DXT surface LockRect succeeded");
                uint32_t dpitch = G32(lr2), dbits = G32(lr2 + 4);
                CHECK(dbits != 0 && dpitch >= 32, "DXT surface LockRect returned valid pitch/bits");
                const uint8_t *blocks = MEM + dbits;
                int blk_bytes = (dxts[t].fmt == 0x31545844u) ? 8 : 16;
                int nonzero = 0;
                for (int i = 0; i < 16 * blk_bytes; i++) if (blocks[i]) nonzero = 1;
                CHECK(nonzero, "encoded BC blocks are non-zero");

                // Block 0 is a flat 4x4 tile of the solid skin tone.
                const uint8_t *cb = blocks;
                if (blk_bytes == 16) {
                    CHECK(blocks[0] == 255 && blocks[1] == 255, "BC3 alpha endpoints encode alpha 255");
                    cb += 8;
                }
                uint16_t c0 = (uint16_t)(cb[0] | ((uint16_t)cb[1] << 8));
                uint16_t c1 = (uint16_t)(cb[2] | ((uint16_t)cb[3] << 8));
                if (c0 < c1) { uint16_t tmp = c0; c0 = c1; c1 = tmp; }
                int rr = (((c0 >> 11) & 31) << 3) | (((c0 >> 11) & 31) >> 2);
                int gg = (((c0 >> 5) & 63) << 2) | (((c0 >> 5) & 63) >> 4);
                int bb = ((c0 & 31) << 3) | ((c0 & 31) >> 2);
                printf("  %s block0 endpoint RGB=(%d,%d,%d) pitch=%u\n", dxts[t].name, rr, gg, bb, dpitch);
                CHECK(abs(rr - kR) <= 12 && abs(gg - kG) <= 12 && abs(bb - kB) <= 12,
                      "decoded BC colour matches the skin tone");

                uint32_t pal[4][3];
                pal[0][0] = (uint32_t)rr; pal[0][1] = (uint32_t)gg; pal[0][2] = (uint32_t)bb;
                pal[1][0] = (((c1 >> 11) & 31) << 3) | (((c1 >> 11) & 31) >> 2);
                pal[1][1] = (((c1 >> 5) & 63) << 2) | (((c1 >> 5) & 63) >> 4);
                pal[1][2] = ((c1 & 31) << 3) | ((c1 & 31) >> 2);
                for (int c = 0; c < 3; c++) pal[2][c] = (2 * pal[0][c] + pal[1][c]) / 3;
                for (int c = 0; c < 3; c++) pal[3][c] = (pal[0][c] + 2 * pal[1][c]) / 3;
                for (int blk = 0; blk < 16; blk++) {
                    const uint8_t *blk_mem = blocks + (size_t)(blk / 4) * dpitch + (size_t)(blk % 4) * blk_bytes;
                    if (blk_bytes == 16) blk_mem += 8;
                    uint32_t bits = (uint32_t)blk_mem[4] | ((uint32_t)blk_mem[5] << 8) |
                                    ((uint32_t)blk_mem[6] << 16) | ((uint32_t)blk_mem[7] << 24);
                    for (int i = 0; i < 16; i++) {
                        uint32_t k = (bits >> (2 * i)) & 3u;
                        CHECK((int)pal[k][0] >= kR - 24 && (int)pal[k][0] <= kR + 24 &&
                              (int)pal[k][1] >= kG - 24 && (int)pal[k][1] <= kG + 24 &&
                              (int)pal[k][2] >= kB - 24 && (int)pal[k][2] <= kB + 24,
                              "every decoded pixel is within tolerance of the skin tone");
                    }
                }

                hr = call_com(dxt_surf, 14, NULL, 0);
                CHECK(hr == 0, "DXT surface UnlockRect succeeded");
                call_com(dxt_surf, 2, NULL, 0);
                call_com(dxt, 2, NULL, 0);
                gfree(lr2);
                printf("PASS load_surface_from_surface(16x16 RT -> 16x16 %s)\n", dxts[t].name);
            }

            // 9. Resized mip copy into a real 16x16 DXT1 mip chain (levels 2/3/4 = 4x4 / 2x2 / 1x1).
            {
                uint32_t t_out = gmalloc(4);
                uint32_t a_t[8] = { 16, 16, 5 /*levels: 16,8,4,2,1*/, 0, 0x31545844u, 1 /*MANAGED*/, t_out, 0 };
                hr = call_com(dev, 23, a_t, 8);
                uint32_t t = G32(t_out);
                CHECK(hr == 0 && t != 0, "CreateTexture(16x16 5-level DXT1) succeeded");
                static const uint32_t mip_levels[3] = { 2, 3, 4 };
                static const uint32_t mip_sizes[3] = { 4, 2, 1 };
                for (int i = 0; i < 3; i++) {
                    uint32_t lvl = mip_levels[i], s = mip_sizes[i];
                    uint32_t l_out = gmalloc(4);
                    hr = call_com(t, 18, (uint32_t[]){ lvl, l_out }, 2);
                    uint32_t mip_surf = G32(l_out);
                    CHECK(hr == 0 && mip_surf != 0, "GetSurfaceLevel(mip-size DXT1) succeeded");
                    CHECK(d3d9_mtld3d_load_surface_from_surface(mip_surf, 0, rt, 0, 1, 0x480199u) == 1,
                          "load_surface_from_surface(resize -> DXT1) succeeded");
                    uint32_t lr3 = gmalloc(8);
                    hr = call_com(mip_surf, 13, (uint32_t[]){ lr3, 0, 0x10 }, 3);
                    CHECK(hr == 0, "resized DXT1 LockRect succeeded");
                    const uint8_t *b = MEM + G32(lr3 + 4);
                    int nz = 0;
                    for (int k = 0; k < 8; k++) if (b[k]) nz = 1;
                    CHECK(nz, "resized DXT1 block is non-zero");
                    uint16_t c0 = (uint16_t)(b[0] | ((uint16_t)b[1] << 8));
                    uint16_t c1 = (uint16_t)(b[2] | ((uint16_t)b[3] << 8));
                    if (c0 < c1) { uint16_t tmp = c0; c0 = c1; c1 = tmp; }
                    int rr = (((c0 >> 11) & 31) << 3) | (((c0 >> 11) & 31) >> 2);
                    int gg = (((c0 >> 5) & 63) << 2) | (((c0 >> 5) & 63) >> 4);
                    int bb = ((c0 & 31) << 3) | ((c0 & 31) >> 2);
                    CHECK(abs(rr - kR) <= 12 && abs(gg - kG) <= 12 && abs(bb - kB) <= 12,
                          "resized BC1 block keeps the skin tone");
                    hr = call_com(mip_surf, 14, NULL, 0);
                    CHECK(hr == 0, "resized DXT1 UnlockRect succeeded");
                    call_com(mip_surf, 2, NULL, 0);
                    gfree(lr3);
                    printf("PASS load_surface_from_surface(16x16 RT -> %ux%u DXT1 mip %u)\n", s, s, lvl);
                }
                call_com(t, 2, NULL, 0);
            }

            // 10. Uncompressed cross-format copy (16x16 A8R8G8B8 RT -> 16x16 X8R8G8B8 SYSTEMMEM).
            {
                uint32_t t_out = gmalloc(4);
                uint32_t a_t[6] = { 16, 16, 22 /*X8R8G8B8*/, 2 /*SYSTEMMEM*/, t_out, 0 };
                hr = call_com(dev, 36, a_t, 6);
                uint32_t xs = G32(t_out);
                CHECK(hr == 0 && xs != 0, "CreateOffscreenPlainSurface(X8R8G8B8 SYSTEMMEM) succeeded");
                CHECK(d3d9_mtld3d_load_surface_from_surface(xs, 0, rt, 0, 1, 0x480199u) == 1,
                      "load_surface_from_surface(A8R8G8B8 RT -> X8R8G8B8) succeeded");
                uint32_t lr4 = gmalloc(8);
                hr = call_com(xs, 13, (uint32_t[]){ lr4, 0, 0x10 }, 3);
                CHECK(hr == 0, "X8R8G8B8 surface LockRect succeeded");
                const uint8_t *p = MEM + G32(lr4 + 4);
                CHECK(abs((int)p[2] - kR) <= 2 && abs((int)p[1] - kG) <= 2 && abs((int)p[0] - kB) <= 2,
                      "cross-format copy preserves BGR order and the skin tone");
                hr = call_com(xs, 14, NULL, 0);
                CHECK(hr == 0, "X8R8G8B8 surface UnlockRect succeeded");
                call_com(xs, 2, NULL, 0);
                gfree(lr4);
                printf("PASS load_surface_from_surface(16x16 A8R8G8B8 RT -> 16x16 X8R8G8B8)\n");
            }
            call_com(rt, 2, NULL, 0);
        }

        // 11. Release everything (slot 2)
        call_com(vb, 2, NULL, 0);
        call_com(tex, 2, NULL, 0);
        call_com(dev, 2, NULL, 0);
        call_com(d3d, 2, NULL, 0);
        printf("PASS Release\n");
        return 0;
    }
}
