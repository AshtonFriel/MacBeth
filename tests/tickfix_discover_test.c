// Unit tests for the Fallout 3 / Fallout: New Vegas Tick Fix & High FPS Physics Fix.
//
// The harness is linked against upstream/recomp/rt_dispatch.c compiled with
// -DRT_TICKFIX_TEST_EXPORT, so these tests drive the *production* PE scanners and frame math
// (rt_tickfix_discover_image / rt_tickfix_frame_values / rt_tickfix_update /
// rt_fallout_tickfix_present) against synthetic and real images instead of a duplicated copy.
//
// Covered:
//   a) FNV / Fallout 3 1.7.0.3 GOG layout  (Pattern A: MOV ECX Setting -> GetInt -> CMP EAX, 200 ->
//      PUSH EAX; MOV ECX, timer; CALL)
//   b) Fallout 3 1.7.0.4 Steam layout      (Pattern B: clamp_data_va -> MOVSS [timer+4], xmm0 with a
//      neighbouring C7 05 / C6 05 zero-store of bDisableClamp)
//   c) Zeroed .data + .text static initializers (Method B: PUSH <name>; MOV ECX, <setting_va>)
//   d) A real FalloutNV.exe when one is installed on disk
//   e) fClamp / fMaxTime math at 60, 80, 120, 240 and 400 FPS
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "FNVGuestMemory.h"
#include "rt.h"
#include "rt_tickfix.h"

// rt_dispatch.c defines these; the harness has no generated dispatch tables.
uint8_t *MEM;
const uint32_t rt_fn_addr[1] = {0};
const GuestFn rt_fn_ptr[1] = {NULL};
const int rt_fn_count = 0;

// rt_dispatch.c's weak rt_import_call/rt_script_call/rt_fallback defaults trap; nothing here
// dispatches a guest address, so a trap means a broken harness.
void rt_trap(CPU *c, int code, uint32_t addr) {
    (void)c;
    fprintf(stderr, "unexpected trap code=%d addr=%#x\n", code, addr);
    abort();
}

// rt_tickfix_discover_image / rt_tickfix_frame_values / rt_tickfix_update are declared by
// rt_tickfix.h (they are exported from rt_dispatch.c under -DRT_TICKFIX_TEST_EXPORT).
void rt_fallout_tickfix_present(void);

#define PASS(msg) do { printf("PASS: %s\n", (msg)); fflush(stdout); } while (0)

// ---- guest image helpers ------------------------------------------------------------------------
static void put32(uint32_t va, uint32_t v) { memcpy(MEM + va, &v, 4); }
static void putf(uint32_t va, float f) { memcpy(MEM + va, &f, 4); }
static void putbytes(uint32_t va, const void *p, size_t n) { memcpy(MEM + va, p, n); }
static float getf(uint32_t va) { float f; memcpy(&f, MEM + va, 4); return f; }

static const uint32_t IB = 0x00400000u;   // synthetic images live at the real Fallout image base
static const uint32_t IMG_SZ = 0x00006000u;

typedef struct { const char *name; uint32_t va, vsz, chars; } sec_t;

// Minimal but structurally correct PE: real scanners parse e_lfanew, the section table and the
// optional header's SizeOfImage, so the fixture has to look like a mapped image.
static void build_pe(const sec_t *secs, int nsecs) {
    memset(MEM + IB, 0, IMG_SZ);
    MEM[IB] = 'M';
    MEM[IB + 1] = 'Z';
    put32(IB + 0x3c, 0x80u);
    uint32_t pe = IB + 0x80u;
    putbytes(pe, "PE\0\0", 4);
    uint16_t nsec = (uint16_t)nsecs, opt_sz = 0xE0u;
    putbytes(pe + 6, &nsec, 2);
    putbytes(pe + 20, &opt_sz, 2);
    put32(pe + 80, IMG_SZ);
    uint32_t tab = pe + 24u + opt_sz;
    for (int i = 0; i < nsecs; i++) {
        uint32_t sh = tab + 40u * (uint32_t)i;
        putbytes(sh, secs[i].name, strlen(secs[i].name));
        put32(sh + 8, secs[i].vsz);
        put32(sh + 12, secs[i].va - IB);
        put32(sh + 36, secs[i].chars);
    }
}

#define CH_TEXT  0x60000020u
#define CH_RDATA 0x40000040u
#define CH_DATA  0xC0000040u

static const sec_t k_sections[] = {
    {".text", IB + 0x1000u, 0x1000u, CH_TEXT},
    {".rdata", IB + 0x2000u, 0x1000u, CH_RDATA},
    {".data", IB + 0x3000u, 0x2000u, CH_DATA},
};
#define NSEC (int)(sizeof k_sections / sizeof *k_sections)

// Layout shared by every fixture (all VAs live in writable .data unless stated otherwise).
#define VA_MAXTIME_STR  (IB + 0x2000u)
#define VA_CLAMP_STR    (IB + 0x2100u)
#define VA_MAXTIME_SET  (IB + 0x3000u)   // Setting { vtbl, float fMaxTime, name }
#define VA_MAXTIME_DATA (VA_MAXTIME_SET + 4u)
#define VA_CLAMP_SET    (IB + 0x3100u)   // Setting { vtbl, float iFPSClamp, name }
#define VA_CLAMP_DATA   (VA_CLAMP_SET + 4u)
#define VA_TIMER        (IB + 0x3200u)   // BSTimer { bool bDisableClamp, float fClamp }
#define VA_TIMER_CLAMP  (VA_TIMER + 4u)
#define VA_VTBL         (IB + 0x1000u)   // any in-image pointer satisfies the vtbl range check
#define VA_CODE         (IB + 0x1100u)

// Strings + the two Setting structs as the C++ static constructors leave them in .data.
static void build_settings(const char *maxtime_name, float maxtime,
                           const char *clamp_name, float clamp) {
    putbytes(VA_MAXTIME_STR, maxtime_name, strlen(maxtime_name) + 1);
    putbytes(VA_CLAMP_STR, clamp_name, strlen(clamp_name) + 1);
    put32(VA_MAXTIME_SET, VA_VTBL);
    putf(VA_MAXTIME_DATA, maxtime);
    put32(VA_MAXTIME_SET + 8, VA_MAXTIME_STR);
    put32(VA_CLAMP_SET, VA_VTBL);
    putf(VA_CLAMP_DATA, clamp);
    put32(VA_CLAMP_SET + 8, VA_CLAMP_STR);
}

// A) VS2005/2008 GetInt() indirection (FNV and Fallout 3 1.7.0.3 GOG).
static void emit_getint_path(uint32_t at) {
    uint8_t code[] = {
        0xB9, 0, 0, 0, 0,             // MOV ECX, &g_iFPSClamp
        0xE8, 0x10, 0x00, 0x00, 0x00, // CALL Setting::GetInt
        0x85, 0xC0,                   // TEST EAX, EAX
        0x7E, 0x10,                   // JLE short
        0xB9, 0, 0, 0, 0,             // MOV ECX, &g_iFPSClamp
        0xE8, 0x00, 0x00, 0x00, 0x00, // CALL Setting::GetInt (returns &value in EAX)
        0x3D, 0xC8, 0x00, 0x00, 0x00, // CMP EAX, 200
        0x7D, 0x0A,                   // JGE short
        0x8B, 0x00,                   // MOV EAX, [EAX]
        0x50,                         // PUSH EAX
        0xB9, 0, 0, 0, 0,             // MOV ECX, &g_BSTimer
        0xE8, 0x00, 0x00, 0x00, 0x00, // CALL BSTimer::SetClamp
        0xC3,
    };
    putbytes(at, code, sizeof code);
    put32(at + 1, VA_CLAMP_SET);
    put32(at + 15, VA_CLAMP_SET);
    put32(at + 35, VA_TIMER);
}

// B) VS2019 inlined store (Fallout 3 1.7.0.4 Steam): the clamp value is copied straight into
//    BSTimer::fClamp and bDisableClamp is cleared right next to it. The store sits 8 bytes after the
//    clamp_data_va load (the MOVSS load itself spans +0..+7), which is where the real inner loop is.
static void emit_inlined_path(uint32_t at) {
    uint8_t code[] = {
        0xF3, 0x0F, 0x10, 0x05, 0, 0, 0, 0, // +0  MOVSS XMM0, [&g_iFPSClamp]
        0x0F, 0x57, 0xC9,                   // +8  XORPS XMM1, XMM1
        0x90,                               // +11 NOP
        0xF3, 0x0F, 0x11, 0x05, 0, 0, 0, 0, // +12 MOVSS [&fClamp], XMM0
        0xC7, 0x05, 0, 0, 0, 0, 0, 0, 0, 0, // +20 MOV dword ptr [&bDisableClamp], 0
        0xC3,                               // +30 RET
    };
    putbytes(at, code, sizeof code);
    put32(at + 4, VA_CLAMP_DATA);
    put32(at + 16, VA_TIMER_CLAMP);
    put32(at + 22, VA_TIMER);
}

// C) A .text static initializer: PUSH <name string>; MOV ECX, <setting_va> (Method B fallback).
static void emit_static_init(uint32_t at, uint32_t name_va, uint32_t setting_va) {
    uint8_t code[] = {
        0x55,                         // PUSH EBP
        0x8B, 0xEC,                   // MOV EBP, ESP
        0x68, 0, 0, 0, 0,             // PUSH <name>
        0xB9, 0, 0, 0, 0,             // MOV ECX, <setting>
        0xE8, 0x00, 0x00, 0x00, 0x00, // CALL Setting::Setting(const char *, float)
        0x5D,                         // POP EBP
        0xC3,
    };
    putbytes(at, code, sizeof code);
    put32(at + 4, name_va);
    put32(at + 9, setting_va);
}

// ---- a) FNV / Fallout 3 1.7.0.3 (Pattern A) ------------------------------------------------------
static void test_getint_pattern(void) {
    build_pe(k_sections, NSEC);
    build_settings("fmaxtime:havok", 1.0f / 60.0f, "ifpsclamp:general", 0.0f);
    emit_getint_path(VA_CODE);

    rt_tickfix_sites s;
    assert(rt_tickfix_discover_image(IB, &s) == 1);
    assert(s.timer == VA_TIMER);
    assert(s.fmaxtime == VA_MAXTIME_DATA);
    assert(s.clamp_setting_va == VA_CLAMP_SET);
    assert(fabsf(s.fmaxtime_default - 1.0f / 60.0f) < 1e-6f);
    assert(strcmp(s.timer_method, "getint") == 0);
    assert(strcmp(s.setting_method, "data") == 0);
    PASS("Pattern A (GetInt indirection) finds the exact BSTimer and fMaxTime globals");
}

// ---- b) Fallout 3 1.7.0.4 Steam (Pattern B) ------------------------------------------------------
static void test_inlined_pattern(void) {
    build_pe(k_sections, NSEC);
    build_settings("fmaxtime:havok", 1.0f / 60.0f, "ifpsclamp:general", 0.0f);
    emit_inlined_path(VA_CODE);

    rt_tickfix_sites s;
    assert(rt_tickfix_discover_image(IB, &s) == 1);
    assert(s.timer == VA_TIMER);
    assert(s.fmaxtime == VA_MAXTIME_DATA);
    assert(strcmp(s.timer_method, "inlined") == 0);
    PASS("Pattern B (inlined MOVSS + zero-store) finds the exact BSTimer and fMaxTime globals");
}

// ---- c) Uninitialized .data + .text static initializers (Method B) --------------------------------
static void test_static_init_fallback(void) {
    build_pe(k_sections, NSEC);
    // Only the strings and the .text initializers exist: .data still holds BSS zeros because the
    // constructors have not been observed (this is what a too-early / raw image looks like).
    putbytes(VA_MAXTIME_STR, "fmaxtime:havok", 15);
    putbytes(VA_CLAMP_STR, "ifpsclamp:general", 18);
    emit_static_init(VA_CODE, VA_MAXTIME_STR, VA_MAXTIME_SET);
    emit_static_init(VA_CODE + 32, VA_CLAMP_STR, VA_CLAMP_SET);
    emit_getint_path(VA_CODE + 64);

    rt_tickfix_sites s;
    assert(rt_tickfix_discover_image(IB, &s) == 1);
    assert(s.fmaxtime == VA_MAXTIME_DATA);
    assert(s.clamp_setting_va == VA_CLAMP_SET);
    assert(s.timer == VA_TIMER);
    assert(strcmp(s.setting_method, "static") == 0);
    // A still-zero BSS slot means vanilla 1/60 is the only sane default.
    assert(fabsf(s.fmaxtime_default - 1.0f / 60.0f) < 1e-6f);
    PASS("Method B recovers both Setting VAs from .text initializers when .data is still zero");

    // ...and a live value already written by the constructor wins over the 1/60 guess.
    build_pe(k_sections, NSEC);
    putbytes(VA_MAXTIME_STR, "fmaxtime:havok", 15);
    putbytes(VA_CLAMP_STR, "ifpsclamp:general", 18);
    putf(VA_MAXTIME_DATA, 0.015f);
    emit_static_init(VA_CODE, VA_MAXTIME_STR, VA_MAXTIME_SET);
    emit_static_init(VA_CODE + 32, VA_CLAMP_STR, VA_CLAMP_SET);
    emit_getint_path(VA_CODE + 64);
    assert(rt_tickfix_discover_image(IB, &s) == 1);
    assert(s.fmaxtime == VA_MAXTIME_DATA && s.timer == VA_TIMER);
    assert(fabsf(s.fmaxtime_default - 0.015f) < 1e-7f);
    PASS("Method B prefers the live fMaxTime value over the 1/60 fallback");
}

// ---- failure diagnostics are precise -------------------------------------------------------------
static void test_stage_reporting(void) {
    rt_tickfix_sites s;

    // No image at all: MZ stage.
    memset(MEM + IB, 0, IMG_SZ);
    assert(rt_tickfix_discover_image(IB, &s) == 0 && s.stage == 1 /* MZ */);

    // Valid PE but no INI strings: va_maxtime_str stage.
    build_pe(k_sections, NSEC);
    assert(rt_tickfix_discover_image(IB, &s) == 0);
    assert(s.stage == 3 /* MAXTIME_STR */ && s.va_maxtime_str == 0);

    // Strings and settings but no timer: timer stage.
    build_pe(k_sections, NSEC);
    build_settings("fmaxtime:havok", 1.0f / 60.0f, "ifpsclamp:general", 0.0f);
    assert(rt_tickfix_discover_image(IB, &s) == 0);
    assert(s.stage == 7 /* TIMER */ && s.timer == 0);
    assert(s.fmaxtime == VA_MAXTIME_DATA && s.clamp_setting_va == VA_CLAMP_SET);
    PASS("a failed scan reports the exact stage that broke instead of failing silently");
}

// ---- e) exact wall-clock fClamp + safe Havok fMaxTime --------------------------------------------
static void check_frame_rate(double fps, int expect_havok_one_step) {
    const double delta_ms = 1000.0 / fps;
    const float fmax_default = 1.0f / 60.0f;
    float fClamp = -1.0f, fMaxTime = -1.0f;
    rt_tickfix_frame_values(delta_ms, 0, fmax_default, &fClamp, &fMaxTime);
    // fClamp must be the exact frame delta: 1.0000x wall clock at every rate, including 400 FPS.
    assert(fabs((double)fClamp - delta_ms) < 1e-4);
    assert(fMaxTime <= fmax_default);
    if (expect_havok_one_step) {
        // A hair below the frame delta => exactly one Havok step per rendered frame.
        assert(fMaxTime < fClamp / 1000.0f);
        assert(fMaxTime >= 1.0f / 300.0f);
    } else {
        // Above 300 FPS the Havok floor takes over: physics keeps stepping at 300 Hz, so the
        // game clock is still exact while ragdolls stay stable.
        assert(fMaxTime >= 1.0f / 300.0f);
        assert(fabsf(fMaxTime - 1.0f / 300.0f) < 1e-7f);
    }
    printf("  %.0f FPS: dDelta=%.4fms fClamp=%.4f fMaxTime=%.6f (%.1f steps/frame)\n", fps, delta_ms,
           (double)fClamp, (double)fMaxTime, (double)fClamp / 1000.0 / (double)fMaxTime);
}

static void test_frame_math(void) {
    check_frame_rate(60.0, 1);
    check_frame_rate(80.0, 1);
    check_frame_rate(120.0, 1);
    check_frame_rate(240.0, 1);
    check_frame_rate(400.0, 0);
    PASS("fClamp is the exact frame delta at 60-400 FPS and fMaxTime keeps 1 Havok step/frame");

    // Clamping disabled (loading screens, dialogue camera): fClamp 0, vanilla fMaxTime kept.
    float fClamp = -1.0f, fMaxTime = -1.0f;
    rt_tickfix_frame_values(16.0, 1, 1.0f / 60.0f, &fClamp, &fMaxTime);
    assert(fClamp == 0.0f && fabsf(fMaxTime - 1.0f / 60.0f) < 1e-7f);

    // Very slow frame: the 20 FPS lower tolerance still bounds game time.
    rt_tickfix_frame_values(500.0, 0, 1.0f / 60.0f, &fClamp, &fMaxTime);
    assert(fabs((double)fClamp - 50.0) < 1e-4);
    assert(fMaxTime < fClamp / 1000.0f && fMaxTime <= 1.0f / 60.0f);

    // Sub-millisecond frame (>4000 FPS): the 0.25 ms floor keeps fClamp sane, not zero.
    rt_tickfix_frame_values(0.05, 0, 1.0f / 60.0f, &fClamp, &fMaxTime);
    assert(fabs((double)fClamp - 0.25) < 1e-6);
    PASS("disabled clamp / loading hitch / >4000 FPS extremes stay bounded");
}

// Writes land where the game reads them (fMaxTime global + BSTimer::fClamp).
static void test_update_writes(void) {
    build_pe(k_sections, NSEC);
    putf(VA_MAXTIME_DATA, 1.0f / 60.0f);
    putf(VA_TIMER_CLAMP, 99.0f);
    put32(VA_TIMER, 0);

    rt_tickfix_update(VA_TIMER, VA_MAXTIME_DATA, 1.0f / 60.0f);
    // First call has no previous timestamp: fClamp 0, vanilla fMaxTime untouched.
    assert(getf(VA_TIMER_CLAMP) == 0.0f);
    assert(fabsf(getf(VA_MAXTIME_DATA) - 1.0f / 60.0f) < 1e-7f);

    usleep(4000);
    rt_tickfix_update(VA_TIMER, VA_MAXTIME_DATA, 1.0f / 60.0f);
    float fClamp = getf(VA_TIMER_CLAMP), fMaxTime = getf(VA_MAXTIME_DATA);
    assert(fClamp > 0.0f && fClamp < 50.0f);
    assert(fMaxTime >= 1.0f / 300.0f && fMaxTime <= 1.0f / 60.0f);

    // bDisableClamp set: fClamp pinned to 0 and Havok left at vanilla.
    put32(VA_TIMER, 1);
    usleep(2000);
    rt_tickfix_update(VA_TIMER, VA_MAXTIME_DATA, 1.0f / 60.0f);
    assert(getf(VA_TIMER_CLAMP) == 0.0f);
    assert(fabsf(getf(VA_MAXTIME_DATA) - 1.0f / 60.0f) < 1e-7f);
    PASS("rt_tickfix_update writes fClamp to BSTimer+4 and fMaxTime to the setting global");
}

// ---- d) real FalloutNV.exe ----------------------------------------------------------------------
static int load_pe_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    uint8_t *buf = NULL;
    long n = 0;
    if (fseek(f, 0, SEEK_END) == 0) n = ftell(f);
    if (n < 0x400 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); return 0; }
    buf = malloc((size_t)n);
    if (!buf) { fclose(f); return 0; }
    if (fread(buf, 1, (size_t)n, f) != (size_t)n) { free(buf); fclose(f); return 0; }
    fclose(f);

    uint32_t pe_off;
    memcpy(&pe_off, buf + 0x3c, 4);
    if (pe_off + 0x100u > (uint32_t)n || memcmp(buf + pe_off, "PE\0\0", 4) != 0) { free(buf); return 0; }
    uint16_t nsec, opt_sz;
    uint32_t img_sz;
    memcpy(&nsec, buf + pe_off + 6, 2);
    memcpy(&opt_sz, buf + pe_off + 20, 2);
    memcpy(&img_sz, buf + pe_off + 80, 4);
    if (!nsec || img_sz > 0x10000000u) { free(buf); return 0; }

    memset(MEM + IB, 0, img_sz);
    uint32_t tab = pe_off + 24u + opt_sz;
    for (uint16_t i = 0; i < nsec; i++) {
        uint32_t sh = tab + 40u * i, vsz, rva, raw_sz, raw_off;
        memcpy(&vsz, buf + sh + 8, 4);
        memcpy(&rva, buf + sh + 12, 4);
        memcpy(&raw_sz, buf + sh + 16, 4);
        memcpy(&raw_off, buf + sh + 20, 4);
        if (!raw_sz || !raw_off || raw_off > (uint32_t)n) continue;
        if (raw_sz > (uint32_t)n - raw_off) raw_sz = (uint32_t)n - raw_off;
        if (rva >= img_sz) continue;
        if (raw_sz > img_sz - rva) raw_sz = img_sz - rva;
        if (vsz && vsz < raw_sz) raw_sz = vsz;   // mapped pages only cover VirtualSize
        memcpy(MEM + IB + rva, buf + raw_off, raw_sz);
    }
    // Headers (MZ/PE + section table) are mapped too.
    uint32_t hdr = tab + 40u * nsec;
    if (hdr > img_sz) hdr = img_sz;
    memcpy(MEM + IB, buf, hdr);
    free(buf);
    return 1;
}

static void test_real_falloutnv(void) {
    // The real image is only tested where it exists on disk (developer machines); CI skips it.
    const char *path = getenv("FNV_TEST_FALLOUTNV_EXE");
    static const char *fallback =
        "/Users/pedro/Applications/Fallout New Vegas.app/Contents/Resources/GameData/FalloutNV.exe";
    if (!path || !path[0]) path = fallback;
    if (!load_pe_file(path)) {
        printf("SKIP: FalloutNV.exe not available at %s\n", path);
        return;
    }

    rt_tickfix_sites s;
    assert(rt_tickfix_discover_image(IB, &s) == 1);
    assert(s.timer == 0x011f6394u);
    assert(s.fmaxtime == 0x01267b38u);
    assert(s.clamp_setting_va == 0x011dee60u);
    assert(s.fmaxtime_default > 0.001f && s.fmaxtime_default < 0.1f);
    assert(strcmp(s.timer_method, "getint") == 0);
    printf("  FalloutNV.exe: timer=%#x fMaxTime=%#x default=%.6f setting=%s timer_via=%s\n", s.timer,
           s.fmaxtime, (double)s.fmaxtime_default, s.setting_method, s.timer_method);

    // Same image with the C++ static constructors' Setting entries present (what the .data scan sees
    // once _initterm() and the INI load have finished): Method A must agree on the exact VAs.
    put32(0x011dee60u, VA_VTBL);                 // Setting::vtbl
    putf(0x011dee60u + 4u, 0.0f);                // iFPSClamp value
    put32(0x011dee60u + 8u, s.va_clamp_str);     // Setting::name
    put32(0x01267b34u, VA_VTBL);
    putf(0x01267b34u + 4u, 1.0f / 60.0f);
    put32(0x01267b34u + 8u, s.va_maxtime_str);
    rt_tickfix_sites initterm;
    assert(rt_tickfix_discover_image(IB, &initterm) == 1);
    assert(initterm.timer == 0x011f6394u && initterm.fmaxtime == 0x01267b38u);
    assert(initterm.clamp_setting_va == 0x011dee60u);
    assert(strcmp(initterm.setting_method, "data") == 0);
    assert(fabsf(initterm.fmaxtime_default - 1.0f / 60.0f) < 1e-6f);
    s = initterm;

    // End-to-end: the Present() entry point discovers on the first frame and writes both globals on
    // every frame after it (the first frame only establishes the baseline timestamp).
    put32(s.timer, 0); // bDisableClamp clear
    rt_fallout_tickfix_present(); // discovery + baseline frame
    usleep(4000);
    rt_fallout_tickfix_present();
    float fClamp = getf(s.timer + 4u), fMaxTime = getf(s.fmaxtime);
    printf("  Present(): fClamp=%.4fms fMaxTime=%.6f\n", (double)fClamp, (double)fMaxTime);
    assert(fClamp >= 2.0f && fClamp <= 50.0f); // ~4 ms sleep => exact wall-clock delta
    assert(fMaxTime >= 1.0f / 300.0f && fMaxTime <= s.fmaxtime_default);
    assert(fMaxTime < fClamp / 1000.0f + 1e-4f); // Havok keeps a single step at this frame delta
    PASS("real FalloutNV.exe: timer=0x11f6394 fMaxTime=0x1267b38 discovered and driven by Present()");
}

static void test_real_fallout3(void) {
    const char *path = getenv("FNV_TEST_FALLOUT3_EXE");
    static const char *fallback =
        "/Users/pedro/Applications/Fallout 3.app/Contents/Resources/GameData/Fallout3.exe";
    if (!path || !path[0]) path = fallback;
    if (!load_pe_file(path)) {
        printf("SKIP: Fallout3.exe not available at %s\n", path);
        return;
    }

    rt_tickfix_sites s;
    assert(rt_tickfix_discover_image(IB, &s) == 1);
    assert(s.timer == 0x0123db70u);
    assert(s.fmaxtime == 0x01117a6cu);
    assert(s.clamp_setting_va == 0x011157f8u);
    assert(s.fmaxtime_default > 0.001f && s.fmaxtime_default < 0.1f);
    assert(strcmp(s.timer_method, "inlined") == 0);
    assert(s.timer_update_va == 0x009da660u);
    assert(s.timer_sleep_ra == 0x009da70bu);
    assert(s.gtc_site_count == 4);
    printf("  Fallout3.exe: timer=%#x fMaxTime=%#x default=%.6f setting=%s timer_via=%s update=%#x sleep_ra=%#x sec_timers=%d\n",
           s.timer, s.fmaxtime, (double)s.fmaxtime_default, s.setting_method, s.timer_method,
           s.timer_update_va, s.timer_sleep_ra, s.gtc_site_count);
    PASS("real Fallout3.exe: timer=0x123db70 fMaxTime=0x1117a6c + 4 secondary BSTimer sites discovered");
}

int main(void) {
    // The frame-math and Present() tests must run with the fix enabled regardless of the shell.
    unsetenv("FNV_NO_TICKFIX");
    MEM = fnv_reserve_guest();
    assert(MEM != MAP_FAILED);

    test_getint_pattern();
    test_inlined_pattern();
    test_static_init_fallback();
    test_stage_reporting();
    test_frame_math();
    test_update_writes();
    test_real_falloutnv();
    test_real_fallout3();

    puts("PASS: Fallout 3 / FNV Tick Fix discovery + frame math");
    return 0;
}