// Real-GPU Metal regression tests for D3D9 graphics fixes ported from mtld3d.
#import <Foundation/Foundation.h>
#include <unistd.h>
#include "FNVGuestMemory.h"
#include "shims.h"
#ifndef FNV_METAL_SOURCE
#define FNV_METAL_SOURCE "../upstream/recomp/host/d3d9_metal.m"
#endif
#include FNV_METAL_SOURCE
#include <assert.h>

uint8_t *MEM;
HostImport host_imports[MAX_IMPORTS];
int host_import_count;
extern D3DState g_d3d;
extern const ShimTable d3d9_shims;
static uint32_t test_stack, device;
static int failures;
enum { TEST_W = 64, TEST_H = 64 };

CAMetalLayer *fnv_surface(id<MTLDevice> d, CGSize s) { (void)d; (void)s; abort(); }
void fnv_resize_surface(CGSize s) { (void)s; }
void fnv_wait_active(void) {}
void input_script_tick(uint64_t f) { (void)f; }
void input_frame_draws(uint64_t n) { (void)n; }
int input_take_dump_request(void) { return 0; }
int fnv_lsfg_mode(void) { return 0; }
id<MTLTexture> fnv_lsfg_encode(id<MTLDevice> d, id<MTLCommandBuffer> c, id<MTLTexture> s) { (void)d; (void)c; (void)s; return nil; }
void fnv_lsfg_reset(void) {}
void rt_trap(CPU *c, int kind, uint32_t address) { (void)c; fprintf(stderr, "unexpected trap %d at %#x\n", kind, address); abort(); }

static void check(const char *name, int ok) { printf("%s: %s\n", ok ? "PASS" : "FAIL", name); failures += !ok; }
static uint32_t invoke(ShimFn fn, const uint32_t *args, unsigned n) {
    CPU c = {0}; SETREG(&c, R_ESP, test_stack); P32(test_stack, 0x12345678);
    for (unsigned i = 0; i < n; i++) P32(test_stack + 4 + 4 * i, args[i]);
    fn(&c); assert(REG(&c, R_ESP) == test_stack + 4 + 4 * n); return REG(&c, R_EAX);
}
static uint32_t method(uint32_t object, unsigned slot, const uint32_t *extra, unsigned n) {
    uint32_t thunk = G32(G32(object) + 4 * slot), args[16] = {object};
    assert(n < 16 && thunk >= IMPORT_THUNK_BASE && (thunk - IMPORT_THUNK_BASE) % 4 == 0);
    unsigned i = (thunk - IMPORT_THUNK_BASE) / 4; assert(i < (unsigned)host_import_count);
    for (unsigned j = 0; j < n; j++) args[j + 1] = extra[j];
    return invoke(host_imports[i].fn, args, n + 1);
}
#define COM(o, s, ...) method(o, s, (uint32_t[]){__VA_ARGS__}, sizeof((uint32_t[]){__VA_ARGS__}) / 4)
#define HR(o, s, ...) assert(COM(o, s, __VA_ARGS__) == 0)
static uint32_t float_bits(float f) { uint32_t v; memcpy(&v, &f, 4); return v; }

static void create_device(void) {
    uint32_t d3d = 0;
    for (int i = 0; i < d3d9_shims.count; i++) if (!strcmp(d3d9_shims.list[i].name, "Direct3DCreate9"))
        d3d = invoke(d3d9_shims.list[i].fn, (uint32_t[]){32}, 1);
    assert(d3d);
    uint32_t pp = gmalloc(56), out = gmalloc(4); memset(MEM + pp, 0, 56);
    P32(pp, TEST_W); P32(pp + 4, TEST_H); P32(pp + 8, 21); P32(pp + 12, 1);
    P32(pp + 32, 1); P32(pp + 36, 1); P32(pp + 40, 75);
    HR(d3d, 16, 0, 1, 0, 0, pp, out); device = G32(out); assert(device);
    gfree(pp); gfree(out);
}

static uint32_t read_pixel(uint32_t rt_surf, uint32_t x, uint32_t y) {
    uint32_t out = gmalloc(4);
    HR(device, 36, TEST_W, TEST_H, 21, 2 /* SYSTEMMEM */, out, 0);
    uint32_t sys = G32(out); gfree(out);
    HR(device, 32, rt_surf, sys); // GetRenderTargetData
    uint32_t locked = gmalloc(8);
    HR(sys, 13, locked, 0, 0);
    uint32_t pitch = G32(locked), px = G32(locked + 4);
    uint32_t val = G32(px + y * pitch + x * 4);
    HR(sys, 14);
    gfree(locked);
    COM(sys, 2);
    return val;
}

static uint32_t make_shader(const uint32_t *toks, size_t ntok, int is_ps) {
    uint32_t buf = gmalloc((uint32_t)(ntok * 4)), out = gmalloc(4);
    memcpy(MEM + buf, toks, ntok * 4);
    HR(device, is_ps ? 106 : 91, buf, out);
    uint32_t sh = G32(out);
    gfree(buf); gfree(out);
    return sh;
}

static uint32_t make_pos_uv_decl(void) {
    // D3DVERTEXELEMENT9: stream 0, off 0, FLOAT4, POSITION(0); stream 0, off 16, FLOAT2, TEXCOORD(0); END
    uint8_t elems[24] = {
        0,0, 0,0, 3, 0, 0, 0,
        0,0, 16,0, 1, 0, 5, 0,
        0xFF,0, 0,0, 17, 0, 0, 0
    };
    uint32_t buf = gmalloc(24), out = gmalloc(4);
    memcpy(MEM + buf, elems, 24);
    HR(device, 86, buf, out);
    uint32_t decl = G32(out);
    gfree(buf); gfree(out);
    return decl;
}

static uint32_t poll_query(uint32_t q) {
    uint32_t out = gmalloc(4);
    uint32_t rc = 1;
    for (int i = 0; i < 500; i++) {
        rc = COM(q, 7, out, 4, 1);
        if (rc == 0) break;
        usleep(1000);
    }
    uint32_t val = G32(out);
    gfree(out);
    assert(rc == 0);
    return val;
}

int main(void) { @autoreleasepool {
    setenv("FNV_HEADLESS", "1", 1); unsetenv("FNV_RECORD"); unsetenv("FNV_DUMP_FRAMES");
    if (!MTLCreateSystemDefaultDevice()) {
        puts("SKIP: no Metal device.");
        return 77;
    }
    MEM = fnv_reserve_guest(); assert(MEM != MAP_FAILED);
    test_stack = gmalloc(256);
    create_device();

    // 1. D3D9 default render and sampler states
    check("default DESTBLEND is ZERO (1)", g_d3d.rs[20] == 1);
    check("default SRCBLEND is ONE (2)", g_d3d.rs[19] == 2);
    check("default CULLMODE is CCW (3)", g_d3d.rs[22] == 3);
    check("default ZFUNC is LESSEQUAL (4)", g_d3d.rs[23] == 4);
    check("default COLORWRITEENABLE is 0xF", g_d3d.rs[168] == 0xFu);
    check("default ADDRESSU is WRAP (1)", g_d3d.ss[0][1] == 1);
    check("default MAXANISOTROPY is 1", g_d3d.ss[0][10] == 1);

    // Build simple vs_2_0 (oPos = v0; oT0 = v1) and ps_2_0 (oC0 = c0) and ps_2_0_tex (oC0 = texld(t0, s0))
    const uint32_t vs_toks[] = {
        0xFFFE0200u,
        0x0200001Fu, 0x80000000u, 0x900F0000u, // dcl_position v0
        0x0200001Fu, 0x80000005u, 0x900F0001u, // dcl_texcoord v1
        0x02000001u, 0xC00F0000u, 0x90E40000u, // mov oPos, v0
        0x02000001u, 0xE00F0000u, 0x90E40001u, // mov oT0, v1
        0x0000FFFFu
    };
    const uint32_t ps_const_toks[] = {
        0xFFFF0200u,
        0x02000001u, 0x800F0800u, 0xA0E40000u, // mov oC0, c0
        0x0000FFFFu
    };
    const uint32_t ps_tex_toks[] = {
        0xFFFF0200u,
        0x0200001Fu, 0x80000000u, 0xB00F0000u, // dcl t0
        0x0200001Fu, 0x90000000u, 0xA00F0800u, // dcl_2d s0
        0x03000042u, 0x800F0000u, 0xB0E40000u, 0xA0E40800u, // texld r0, t0, s0
        0x02000001u, 0x800F0800u, 0x80E40000u, // mov oC0, r0
        0x0000FFFFu
    };
    uint32_t vs = make_shader(vs_toks, sizeof vs_toks / 4, 0);
    uint32_t ps_const = make_shader(ps_const_toks, sizeof ps_const_toks / 4, 1);
    uint32_t ps_tex = make_shader(ps_tex_toks, sizeof ps_tex_toks / 4, 1);
    uint32_t decl = make_pos_uv_decl();

    uint32_t bb_out = gmalloc(4);
    HR(device, 38, 0, bb_out); uint32_t bb = G32(bb_out); gfree(bb_out);

    // Fullscreen quad in NDC (-1..1), z=0.5, w=1.0
    typedef struct { float x, y, z, w, u, v; } Vtx;
    Vtx quad[4] = {
        {-1,  1, 0.5f, 1, 0, 0}, { 1,  1, 0.5f, 1, 1, 0},
        {-1, -1, 0.5f, 1, 0, 1}, { 1, -1, 0.5f, 1, 1, 1},
    };
    uint32_t qbuf = gmalloc(sizeof quad);
    memcpy(MEM + qbuf, quad, sizeof quad);

    // 2. Partial Clear: full clear to blue, then partial clear [16..48, 16..48] to red
    HR(device, 43, 0, 0, 3, 0xFF0000FFu, float_bits(1.0f), 0);
    uint32_t rbuf = gmalloc(16);
    int32_t crect[4] = {16, 16, 48, 48};
    memcpy(MEM + rbuf, crect, 16);
    HR(device, 43, 1, rbuf, 1, 0xFFFF0000u, float_bits(1.0f), 0);
    uint32_t p_out = read_pixel(bb, 4, 4);
    uint32_t p_in = read_pixel(bb, 32, 32);
    check("partial Clear preserves outside pixel (blue)", p_out == 0xFF0000FFu);
    check("partial Clear writes inside rect (red)", p_in == 0xFFFF0000u);

    // 3. SetClipPlane + D3DRS_CLIPPLANEENABLE: clip x < 0 (plane = (1, 0, 0, 0))
    HR(device, 43, 0, 0, 3, 0xFF000000u, float_bits(1.0f), 0);
    float plane[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    uint32_t pbuf = gmalloc(16);
    memcpy(MEM + pbuf, plane, 16);
    HR(device, 55, 0, pbuf); // SetClipPlane(0, plane)
    HR(device, 57, 152, 1);  // D3DRS_CLIPPLANEENABLE = bit 0
    HR(device, 57, 22, 1);   // CULLMODE = NONE
    HR(device, 57, 7, 0);    // ZENABLE = 0
    float green[4] = {0.0f, 1.0f, 0.0f, 1.0f};
    uint32_t cbuf = gmalloc(16);
    memcpy(MEM + cbuf, green, 16);
    HR(device, 109, 0, cbuf, 1); // SetPixelShaderConstantF(0, green, 1)
    HR(device, 87, decl);
    HR(device, 92, vs);
    HR(device, 107, ps_const);
    HR(device, 83, 5 /* TRIANGLESTRIP */, 2, qbuf, sizeof(Vtx));
    HR(device, 57, 152, 0);  // disable clip plane
    uint32_t p_left = read_pixel(bb, 8, 32);
    uint32_t p_right = read_pixel(bb, 56, 32);
    check("SetClipPlane clips left half (black)", p_left == 0xFF000000u);
    check("SetClipPlane keeps right half (green)", p_right == 0xFF00FF00u);
    gfree(pbuf);

    // 4. Depth-only draw (ps == 0, vs != 0) + occlusion query
    HR(device, 43, 0, 0, 3, 0xFF000000u, float_bits(1.0f), 0);
    HR(device, 57, 7, 1); HR(device, 57, 14, 1); HR(device, 57, 23, 4);
    uint32_t qout = gmalloc(4);
    HR(device, 118, 9, qout); uint32_t q_depth = G32(qout); gfree(qout);
    HR(device, 107, 0); // SetPixelShader(NULL)
    HR(q_depth, 6, 2);
    HR(device, 83, 5, 2, qbuf, sizeof(Vtx));
    HR(q_depth, 6, 1);
    uint32_t depth_px = poll_query(q_depth);
    check("depth-only (ps == 0) draw counts 4096 pixels", depth_px == TEST_W * TEST_H);
    COM(q_depth, 2);

    // 5. Partial StretchRect (srect + drect) & X8R8G8B8 -> A8R8G8B8 alpha=1
    uint32_t t1o = gmalloc(4), t2o = gmalloc(4), s1o = gmalloc(4), s2o = gmalloc(4);
    HR(device, 23, TEST_W, TEST_H, 1, 1, 22 /* X8R8G8B8 */, 0, t1o, 0);
    HR(device, 23, TEST_W, TEST_H, 1, 1, 21 /* A8R8G8B8 */, 0, t2o, 0);
    uint32_t t1 = G32(t1o), t2 = G32(t2o);
    HR(t1, 18, 0, s1o); HR(t2, 18, 0, s2o);
    uint32_t s1 = G32(s1o), s2 = G32(s2o);
    // Fill s1 with alpha=0 green (0x0000FF00), s2 with black (0xFF000000)
    HR(device, 35, s1, 0, 0x0000FF00u);
    HR(device, 35, s2, 0, 0xFF000000u);
    int32_t srect[4] = {0, 0, 32, 32}, drect[4] = {32, 32, 64, 64};
    uint32_t srb = gmalloc(16), drb = gmalloc(16);
    memcpy(MEM + srb, srect, 16); memcpy(MEM + drb, drect, 16);
    HR(device, 34, s1, srb, s2, drb, 1); // StretchRect(s1, srect, s2, drect, POINT)
    uint32_t p_s2_out = read_pixel(s2, 8, 8);
    uint32_t p_s2_in = read_pixel(s2, 48, 48);
    check("StretchRect partial drect preserves outside (black)", p_s2_out == 0xFF000000u);
    check("StretchRect X8R8G8B8->A8R8G8B8 sets alpha=255 (green)", p_s2_in == 0xFF00FF00u);

    // 6. Bound RT self-sampling hazard: bind t2 as RT0 AND tex0, draw ps_tex (copies t2 to itself)
    HR(device, 37, 0, s2);
    HR(device, 65, 0, t2);
    HR(device, 57, 7, 0);
    HR(device, 107, ps_tex);
    HR(device, 83, 5, 2, qbuf, sizeof(Vtx));
    uint32_t p_self = read_pixel(s2, 48, 48);
    check("bound RT self-sampling snapshot preserves green pixel", p_self == 0xFF00FF00u);
    HR(device, 65, 0, 0);
    HR(device, 37, 0, bb);

    gfree(srb); gfree(drb); gfree(t1o); gfree(t2o); gfree(s1o); gfree(s2o);
    gfree(rbuf); gfree(cbuf); gfree(qbuf);
    COM(s1, 2); COM(s2, 2); COM(t1, 2); COM(t2, 2);
    COM(vs, 2); COM(ps_const, 2); COM(ps_tex, 2); COM(decl, 2); COM(bb, 2);
    return failures ? 1 : 0;
}}
