// Guest-address -> host-function dispatch, plus the platform pieces generated code calls.
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdlib.h>
#include "rt.h"

extern const uint32_t rt_fn_addr[];
extern const GuestFn rt_fn_ptr[];
extern const int rt_fn_count;

// Import thunks (0xFEE00000 + 4*i) belong to the host; the test library has no host, so its
// weak default just traps like any other unknown address.
__attribute__((weak)) void rt_import_call(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
// Script/callback thunks (0xFEE20000 + 4*i) dispatch to native script extender handlers.
__attribute__((weak)) void rt_script_call(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
// No native function for an address: the host interprets it (fallback.c); the test library traps.
__attribute__((weak)) void rt_fallback(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }

// O(1) dispatch: one 32-bit slot per byte of the code range holds (function index + 1).
#define DISP_LO 0x00400000u
#define DISP_HI 0x01080000u
static uint32_t *disp;
static void disp_build(void) {
    uint32_t *t = calloc(DISP_HI - DISP_LO, sizeof *t);
    for (int i = 0; i < rt_fn_count; i++) {
        uint32_t a = rt_fn_addr[i];
        if (a >= DISP_LO && a < DISP_HI) t[a - DISP_LO] = (uint32_t)i + 1;
    }
    if (!__sync_bool_compare_and_swap(&disp, NULL, t)) free(t);
}
static inline int fn_index(uint32_t a) {
    if (a >= DISP_LO && a < DISP_HI) {
        if (__builtin_expect(!disp, 0)) disp_build();
        return (int)disp[a - DISP_LO] - 1;
    }
    int lo = 0, hi = rt_fn_count - 1;
    while (lo <= hi) {
        int mid = (lo + hi) >> 1;
        uint32_t v = rt_fn_addr[mid];
        if (v == a) return mid;
        if (v < a) lo = mid + 1; else hi = mid - 1;
    }
    return -1;
}

#ifndef FNV_GAME_SKYRIM
#include <float.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

// Native Tick Fix & High FPS Physics Fix (ported from carxt/New-Vegas-Tick-Fix and c6-dev/fose-fps-fix).
// Runs at all frame rates (including 60 FPS) to eliminate 1 ms GetTickCount micro-stutter and keep
// Havok fMaxTime synced to real frame delta. Set FNV_NO_TICKFIX=1 to disable.
static inline int rt_tickfix_enabled(void) {
    static int enabled = -1;
    if (__builtin_expect(enabled < 0, 0)) {
        const char *env = getenv("FNV_NO_TICKFIX");
        enabled = !(env && env[0] && env[0] != '0');
    }
    return enabled;
}

static inline float rt_mem_read_f32(uint32_t addr) {
    uint32_t bits = (uint32_t)LDM(addr, 4);
    float v;
    memcpy(&v, &bits, 4);
    return v;
}

static inline void rt_mem_write_f32(uint32_t addr, float v) {
    uint32_t bits;
    memcpy(&bits, &v, 4);
    STM(addr, bits, 4);
}

#ifndef FNV_GAME_OBLIVION
static int rt_trace_voice(void) { static int on = -1; if (on < 0) on = getenv("FNV_TRACE_VOICE") != NULL; return on; }
static uint64_t rt_trace_ms(void) { static uint64_t t0; uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); if (!t0) t0 = t; return (t - t0) / 1000000ull; }

static void rt_tickfix_update(uint32_t timer_addr, uint32_t fmaxtime_addr,
                              uint32_t saveload_ptr_addr, uint32_t pause_fade_addr,
                              uint32_t newgame_addr) {
    static uint64_t last_ns = 0;
    static float fMaxTimeDefault = 0.0f;
    static int logged = 0;

    if (fMaxTimeDefault == 0.0f) {
        float cur = rt_mem_read_f32(fmaxtime_addr);
        // Sanity check: vanilla fMaxTime is ~1/60 (0.016667s). Bail out safely if memory layout differs.
        if (!(cur > 0.001f && cur < 0.1f)) return;
        fMaxTimeDefault = cur;
    }

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    double dDelta = 0.0;
    if (last_ns != 0 && now_ns > last_ns) {
        dDelta = (double)(now_ns - last_ns) / 1e6; // milliseconds
    }
    last_ns = now_ns;

    const double dMinMS = 1000.0 / 300.0; // 300 FPS upper tolerance
    const double dMaxMS = 1000.0 / 20.0;  // 20 FPS lower tolerance
    const float fMaxTimeLowerBoundaryS = 0.016f;
    const float fTimerOffsetMult = 0.9875f;

    float fMaxTime = fMaxTimeLowerBoundaryS;
    if (dDelta > (double)FLT_EPSILON) {
        if (dDelta < dMaxMS)
            fMaxTime = (float)((dDelta > dMinMS ? dDelta : dMinMS) / 1000.0);
        else
            fMaxTime = (float)(dMaxMS / 1000.0);
    }

    uint32_t pSaveLoad = (uint32_t)LDM(saveload_ptr_addr, 4);
    int bSaveLoading = (pSaveLoad != 0 && ((uint32_t)LDM(pSaveLoad + 0x244u, 4) & 2u) != 0);
    int bNewGameLoading = (MEM[newgame_addr] != 0);
    int bPauseFade = (MEM[pause_fade_addr] != 0);

    float fClamp = 0.0f;
    if (!bSaveLoading && !bNewGameLoading && dDelta > 0.0) {
        if (dDelta < dMaxMS)
            fClamp = (float)(dDelta > dMinMS ? dDelta : dMinMS);
        else
            fClamp = (float)dMaxMS;
    }

    if (fClamp > FLT_EPSILON) {
        fClamp = 1000.0f / ((1000.0f / fClamp) * fTimerOffsetMult);
        fMaxTime = 1000.0f / ((1000.0f / fMaxTime) * fTimerOffsetMult);
        if (fMaxTime < FLT_EPSILON) fMaxTime = FLT_EPSILON;
    }

    if (bPauseFade || (fClamp / 1000.0f) < FLT_EPSILON) {
        fMaxTime = fMaxTimeDefault;
    } else if (fMaxTime > fMaxTimeLowerBoundaryS) {
        fMaxTime = fMaxTimeLowerBoundaryS;
    }

    rt_mem_write_f32(fmaxtime_addr, fMaxTime);
    rt_mem_write_f32(timer_addr + 4u, fClamp);

    if (!logged) {
        logged = 1;
        fprintf(stderr, "[tickfix] High FPS Physics Fix active (default fMaxTime=%.6f)\n", fMaxTimeDefault);
    }
}
#else
static inline int rt_oblivion_havokfix_enabled(void) {
    static int enabled = -1;
    if (__builtin_expect(enabled < 0, 0)) {
        const char *env = getenv("FNV_NO_HAVOK_FIX");
        enabled = !(env && env[0] && env[0] != '0');
    }
    return enabled;
}

// Native Oblivion Tick Fix & High FPS Physics Fix (ported from ersh1/Oblivion-Display-Tweaks).
// Updates Havok fMaxTime (0x00B097C0) and TimeGlobal::fClamp (0x00B33E94) from monotonic wall time
// right before TimeGlobal::Update (0x0047D170) runs in the main loop.
static void rt_oblivion_tickfix_update(void) {
    const uint32_t fmaxtime_addr = 0x00B097C0u;
    const uint32_t timeglobal_addr = 0x00B33E90u;
    static uint64_t last_ns = 0;
    static float fMaxTimeDefault = 0.0f;
    static int logged = 0;

    if (fMaxTimeDefault == 0.0f) {
        float cur = rt_mem_read_f32(fmaxtime_addr);
        if (!(cur > 0.001f && cur < 0.1f)) return;
        fMaxTimeDefault = cur;
    }

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    double dDelta = 0.0;
    if (last_ns != 0 && now_ns > last_ns) {
        dDelta = (double)(now_ns - last_ns) / 1e6; // milliseconds
    }
    last_ns = now_ns;

    const double dMinMS = 1000.0 / 300.0; // 300 FPS upper tolerance
    const double dMaxMS = 1000.0 / 20.0;  // 20 FPS lower tolerance
    const float fMaxTimeLowerBoundaryS = 0.016f;
    const float fTimerOffsetMult = 0.9875f;

    float fMaxTime = fMaxTimeLowerBoundaryS;
    if (dDelta > (double)FLT_EPSILON) {
        if (dDelta < dMaxMS)
            fMaxTime = (float)((dDelta > dMinMS ? dDelta : dMinMS) / 1000.0);
        else
            fMaxTime = (float)(dMaxMS / 1000.0);
    }

    int bDisableClamp = (MEM[timeglobal_addr] != 0);
    float fClamp = 0.0f;
    if (!bDisableClamp && dDelta > 0.0) {
        if (dDelta < dMaxMS)
            fClamp = (float)(dDelta > dMinMS ? dDelta : dMinMS);
        else
            fClamp = (float)dMaxMS;
    }

    if (fClamp > FLT_EPSILON) {
        fClamp = 1000.0f / ((1000.0f / fClamp) * fTimerOffsetMult);
        fMaxTime = 1000.0f / ((1000.0f / fMaxTime) * fTimerOffsetMult);
        if (fMaxTime < FLT_EPSILON) fMaxTime = FLT_EPSILON;
    }

    if (bDisableClamp || (fClamp / 1000.0f) < FLT_EPSILON) {
        fMaxTime = fMaxTimeDefault;
    } else if (fMaxTime > fMaxTimeLowerBoundaryS) {
        fMaxTime = fMaxTimeLowerBoundaryS;
    }

    if (rt_oblivion_havokfix_enabled()) {
        rt_mem_write_f32(fmaxtime_addr, fMaxTime);
    }
    rt_mem_write_f32(timeglobal_addr + 4u, fClamp);

    if (!logged) {
        logged = 1;
        fprintf(stderr, "[tickfix] Oblivion High FPS Physics Fix active (default fMaxTime=%.6f)\n", fMaxTimeDefault);
    }
}
#endif
#endif

void rt_call(CPU *c, uint32_t a) {
    if (a >= 0xFEE00000u && a < 0xFEE10000u) {
#ifdef FNV_GAME_OBLIVION
        if (rt_tickfix_enabled()) {
            uint32_t esp = (uint32_t)LD(c->r + 16, 4);
            if ((uint32_t)LDM(esp, 4) == 0x0040D8A5u) {
                rt_oblivion_tickfix_update();
            }
        }
#endif
        rt_import_call(c, a);
        return;
    }
    if (a >= 0xFEE20000u && a < 0xFEE30000u) { rt_script_call(c, a); return; }
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_FALLOUT3) && !defined(FNV_GAME_OBLIVION)
    if (__builtin_expect(a == 0x00AA4EE0u, 0) && rt_tickfix_enabled()) {
        uint32_t ecx = (uint32_t)LD(c->r + 4, 4);
        if (ecx == 0x011F6394u) {
            rt_tickfix_update(0x011F6394u, 0x01267B38u, 0x011DDF38u, 0x011DEA2Du, 0x011D8907u);
        }
    }
#elif defined(FNV_GAME_FALLOUT3)
    if (__builtin_expect(a == 0x0086C280u, 0) && rt_tickfix_enabled()) {
        uint32_t esp = (uint32_t)LD(c->r + 16, 4);
        uint32_t ra = (uint32_t)LDM(esp, 4);
        uint32_t ecx = (uint32_t)LD(c->r + 4, 4);
        if (ra == 0x006E43CCu && ecx != 0) {
            rt_tickfix_update(ecx, 0x010F2BE8u, 0x01079858u, 0x0107A0F5u, 0x01075A07u);
        }
    }
#endif
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION)
    if (__builtin_expect(a == 0x7664d0u || a == 0x766430u || a == 0x7664a0u || a == 0x766510u || a == 0x767660u, 0) && rt_trace_voice()) {
        uint32_t esp = (uint32_t)LD(c->r + 16, 4);
        if (a == 0x767660u) {
            uint32_t actor = (uint32_t)LD(c->r + 4, 4);
            uint32_t fid = actor ? (uint32_t)LDM(actor + 0xc, 4) : 0;
            if (fid == 0x290a7u || fid == 0x5ede0u) {
                uint8_t b7b = MEM[actor + 0x7b], b7c = MEM[actor + 0x7c], b7d = MEM[actor + 0x7d];
                static uint32_t last_dad = 0xffffffffu, last_mom = 0xffffffffu;
                uint32_t *lp = (fid == 0x290a7u) ? &last_dad : &last_mom;
                uint32_t cur = ((uint32_t)b7b << 16) | ((uint32_t)b7c << 8) | b7d;
                if (*lp != cur) {
                    *lp = cur;
                    fprintf(stderr, "[voice-cb +%llums] UpdateDialogue fid=%#x actor=%#x 7b=%u 7c=%#x 7d=%u\n",
                            (unsigned long long)rt_trace_ms(), fid, actor, b7b, b7c, b7d);
                }
            }
        } else {
            uint32_t ra = (uint32_t)LDM(esp, 4), arg0 = (uint32_t)LDM(esp + 4, 4), arg1 = (uint32_t)LDM(esp + 8, 4);
            fprintf(stderr, "[voice-cb +%llums] call %#x ra=%#x arg0=%#x arg1=%#x\n",
                    (unsigned long long)rt_trace_ms(), a, ra, arg0, arg1);
        }
    }
#endif
    int i = fn_index(a);
    if (i >= 0) { rt_fn_ptr[i](c); return; }
    rt_fallback(c, a);
}

int rt_has_fn(uint32_t a) { return fn_index(a) >= 0; }

#ifdef RT_CALLTRACE
_Thread_local uint32_t rt_ct_ring[256];
_Thread_local uint32_t rt_ct_pos;
#endif
#include <stdio.h>
void rt_calltrace_dump(void) {
#ifdef RT_CALLTRACE
    fprintf(stderr, "[calltrace] last function entries on this thread (oldest first):\n");
    for (uint32_t i = rt_ct_pos > 64 ? rt_ct_pos - 64 : 0; i < rt_ct_pos; i++) fprintf(stderr, " %#x", rt_ct_ring[i & 255]);
    fprintf(stderr, "\n");
#endif
}

uint64_t rt_rdtsc(void) { return mach_absolute_time(); }

// Report a plain SSE2-capable x86 (what the game's 2010 feature checks look for).
void rt_cpuid(CPU *c) {
    uint32_t leaf = (uint32_t)LD(c->r + 0, 4), a = 0, b = 0, cc = 0, d = 0;
    switch (leaf) {
    case 0: a = 1; b = 0x756e6547; d = 0x49656e69; cc = 0x6c65746e; break;   // "GenuineIntel"
    case 1: a = 0x000006fb; b = 0x00040800; cc = 0x00000001; d = 0x078bfbff; break; // SSE..SSE3
    default: break;
    }
    ST(c->r + 0, a, 4); ST(c->r + 12, b, 4); ST(c->r + 4, cc, 4); ST(c->r + 8, d, 4);
}

// global lock for x86 LOCK-prefixed read-modify-write instructions
static os_unfair_lock lock_prefix = OS_UNFAIR_LOCK_INIT;
void rt_lock(void) { os_unfair_lock_lock(&lock_prefix); }
void rt_unlock(void) { os_unfair_lock_unlock(&lock_prefix); }

#ifdef RT_X87CHECK
#include <stdio.h>
void rt_x87_violation(uint32_t at, int depth, int allowed) {
    static uint32_t seen[4096]; static int n;
    for (int i = 0; i < n; i++) if (seen[i] == at) return;
    if (n < 4096) seen[n++] = at;
    fprintf(stderr, "[x87] %s at %#x with %d values on the stack (ABI allows %d)\n", allowed == 1 ? "RETURN" : "CALL", at, depth, allowed);
}
#endif
