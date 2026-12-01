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
        //    resolution as mode 0, otherwise Bethesda's startup check aborts with
        //    "Your display doesn't support the selected resolution".
        unsigned saved_w = fnv_display_width(), saved_h = fnv_display_height();
        fnv_display_configure(1714, 1072);
        CHECK(fnv_display_width() == 1714 && fnv_display_height() == 1072,
              "fnv_display_configure(1714,1072) applied");
        uint32_t a_mc[2] = { 0, 22 }; // adapter 0, D3DFMT_X8R8G8B8
        uint32_t nmode = call_com(d3d, 6, a_mc, 2);
        CHECK(nmode > 0, "GetAdapterModeCount(0, D3DFMT_X8R8G8B8) > 0 with scaled render resolution");
        uint32_t dmode = gmalloc(16);
        memset(MEM + dmode, 0, 16);
        uint32_t a_enum0[4] = { 0, 22, 0, dmode };
        hr = call_com(d3d, 7, a_enum0, 4);
        CHECK(hr == 0, "EnumAdapterModes(0, 22, 0) returned D3D_OK");
        CHECK(G32(dmode) == 1714 && G32(dmode + 4) == 1072,
              "EnumAdapterModes mode 0 reports the scaled render resolution 1714x1072");
        CHECK(G32(dmode + 8) > 0 && G32(dmode + 12) == 22,
              "EnumAdapterModes mode 0 has a refresh rate and X8R8G8B8 format");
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
        CHECK(G32(dmode) == 1714 && G32(dmode + 4) == 1072,
              "GetAdapterDisplayMode reports the scaled render resolution 1714x1072");
        printf("PASS GetAdapterModeCount=%u, EnumAdapterModes[0]=1714x1072, GetAdapterDisplayMode=1714x1072\n",
               nmode);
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

        // 8. Release everything (slot 2)
        call_com(vb, 2, NULL, 0);
        call_com(tex, 2, NULL, 0);
        call_com(dev, 2, NULL, 0);
        call_com(d3d, 2, NULL, 0);
        printf("PASS Release\n");
        return 0;
    }
}
