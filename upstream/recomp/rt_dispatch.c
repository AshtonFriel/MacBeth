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

// One frame of timer state, applied right before BSTimer::Update runs. fClamp must stay the exact
// wall-clock delta: any offset multiplier (the old 0.9875) made game time run +1.27% fast, which
// speeds movement up and drifts lip sync. Havok's step loop truncates accumulated_dt / fMaxTime with
// CVTTSS2SI, so fMaxTime is placed a hair BELOW the frame delta: exactly one smooth physics step per
// rendered frame, without touching fClamp / fSecondsPassed.
static void rt_tickfix_update(uint32_t timer_addr, uint32_t fmaxtime_addr, float fMaxTimeDefault) {
    static uint64_t last_ns = 0;

    // Vanilla fMaxTime is ~1/60 (0.016667s). Bail out safely if the discovered site looks wrong.
    if (!(fMaxTimeDefault > 0.001f && fMaxTimeDefault < 0.1f)) return;

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    double dDelta = 0.0;
    if (last_ns != 0 && now_ns > last_ns) {
        dDelta = (double)(now_ns - last_ns) / 1e6; // milliseconds
    }
    last_ns = now_ns;

    const double dMinMS = 1000.0 / 300.0; // 300 FPS upper tolerance
    const double dMaxMS = 1000.0 / 20.0;  // 20 FPS lower tolerance
    double clamped = dDelta < dMinMS ? dMinMS : (dDelta > dMaxMS ? dMaxMS : dDelta);

    int bDisableClamp = (MEM[timer_addr] != 0); // BSTimer::bDisableClamp lives at offset 0

    float fClamp = (!bDisableClamp && dDelta > 0.0) ? (float)clamped : 0.0f;

    float fMaxTime = fMaxTimeDefault;
    if (!bDisableClamp && fClamp > FLT_EPSILON) {
        float cand = (fClamp / 1000.0f) * 0.995f;
        if (cand < FLT_EPSILON) cand = FLT_EPSILON;
        if (cand < fMaxTimeDefault) fMaxTime = cand; // only ever tighten the step, never inflate it
    }

    rt_mem_write_f32(fmaxtime_addr, fMaxTime);
    rt_mem_write_f32(timer_addr + 4u, fClamp);
}

// ---- one-time dynamic discovery of the guest PE's timer / fMaxTime / main-loop sites -------------- 
// Direct calls to BSTimer::Update are compiled into direct C calls (g_9da660(c)), so they never reach
// rt_call() and a hook keyed on the function address can never fire. Instead the main loop's call to
// the GetTickCount() IAT (FF 15 <iat>) is intercepted through rt_call's import branch and recognised
// by its return address, which sits immediately before PUSH EAX; MOV ECX, <BSTimer>; CALL <Update>.
// Fallout 3 (GOG 1.7.0.3 and Steam 1.7.0.4) and FNV have completely different layouts, so every
// address is discovered from the loaded image at run time instead of being hardcoded.
#define RT_TF_IMAGE_BASE  0x00400000u
#define RT_TF_IMAGE_LIMIT 0x2000000u

static uint32_t g_tf_timer, g_tf_fmaxtime, g_tf_tick_ra;
static float g_tf_fmaxtime_default;
static int g_tf_state; // 0 = not attempted yet, 1 = active, -1 = not available

static inline uint32_t rt_tf_u32(uint32_t va) { return (uint32_t)LDM(va, 4); }

// Case-insensitive needle search. The needles are ASCII, so folding with |0x20 is exact, and the
// trailing NUL (0x00|0x20 == 0x20) is matched the same way on both sides.
static uint32_t rt_tf_find_str(uint32_t start, uint32_t size, const char *needle, uint32_t nlen) {
    if (size < nlen) return 0;
    const uint8_t *base = MEM + start;
    for (uint32_t i = 0; i + nlen <= size; i++) {
        if ((base[i] | 0x20u) != (uint8_t)(needle[0] | 0x20)) continue;
        uint32_t k = 1;
        while (k < nlen && (base[i + k] | 0x20u) == (uint8_t)(needle[k] | 0x20)) k++;
        if (k == nlen && base[i + nlen - 1] == 0u) return start + i;
    }
    return 0;
}

static os_unfair_lock g_tf_lock = OS_UNFAIR_LOCK_INIT;

static void rt_tickfix_discover_locked(void) {
    if (g_tf_state != 0) return;

    const uint32_t ib = RT_TF_IMAGE_BASE;
    if (LDM(ib, 2) != 0x5A4Du) return; // MZ: PE not loaded yet
    g_tf_state = -1; // a single attempt: never rescan and never spam on failure

    uint32_t pe_off = rt_tf_u32(ib + 0x3cu);
    if (pe_off < 0x40u || pe_off > 0x1000u) return;
    uint32_t pe = ib + pe_off;
    if (LDM(pe, 4) != 0x00004550u) return; // "PE\0\0"

    uint32_t nsec = (uint32_t)LDM(pe + 6u, 2);
    uint32_t opt_sz = (uint32_t)LDM(pe + 20u, 2);
    uint32_t img_sz = rt_tf_u32(pe + 80u);
    if (nsec == 0 || nsec > 96u || img_sz < 0x1000u || img_sz > RT_TF_IMAGE_LIMIT - ib) return;

    uint32_t sec_tab = pe + 24u + opt_sz;
    uint32_t img_end = ib + img_sz;

    // 1. Locate the INI setting name strings in readable sections (.rdata / .data).
    uint32_t va_maxtime_str = 0, va_clamp_str = 0;
    for (uint32_t s = 0; s < nsec && (!va_maxtime_str || !va_clamp_str); s++) {
        uint32_t sh = sec_tab + 40u * s;
        uint32_t vsz = rt_tf_u32(sh + 8u), rva = rt_tf_u32(sh + 12u), ch = rt_tf_u32(sh + 36u);
        if (!vsz || !(ch & 0x40000000u) || rva >= img_sz || vsz > img_sz - rva) continue;
        uint32_t lo = ib + rva;
        if (!va_maxtime_str) va_maxtime_str = rt_tf_find_str(lo, vsz, "fmaxtime:havok\0", 15);
        if (!va_clamp_str) va_clamp_str = rt_tf_find_str(lo, vsz, "ifpsclamp:general\0", 18);
    }
    if (!va_maxtime_str || !va_clamp_str) return;

    // 2. Setting { vtbl, float data, const char *name } entries live in the writable data section.
    uint32_t clamp_data_va = 0;
    for (uint32_t s = 0; s < nsec; s++) {
        uint32_t sh = sec_tab + 40u * s;
        uint32_t vsz = rt_tf_u32(sh + 8u), rva = rt_tf_u32(sh + 12u), ch = rt_tf_u32(sh + 36u);
        if (!vsz || vsz < 12u || !(ch & 0x80000000u) || rva >= img_sz || vsz > img_sz - rva) continue;
        uint32_t lo = ib + rva, hi = lo + vsz - 12u;
        for (uint32_t a = (lo + 3u) & ~3u; a <= hi; a += 4u) {
            uint32_t nptr = rt_tf_u32(a + 8u);
            if (nptr != va_maxtime_str && nptr != va_clamp_str) continue;
            uint32_t vt = rt_tf_u32(a);
            if (vt < ib || vt >= img_end) continue; // the setting's vtbl must point into the image
            if (nptr == va_maxtime_str) {
                // The ini default collection can hold 0 until the game loads it, so only a plausible
                // fMaxTime (vanilla ~1/60 = 0.016667) proves this is the right Setting entry.
                float cur = rt_mem_read_f32(a + 4u);
                if (!g_tf_fmaxtime && cur > 0.001f && cur < 0.1f) {
                    g_tf_fmaxtime = a + 4u;
                    g_tf_fmaxtime_default = cur;
                }
            } else if (!clamp_data_va) {
                clamp_data_va = a + 4u;
            }
        }
    }
    if (!g_tf_fmaxtime || !clamp_data_va) return;

    // 3. .text reads the iFPSClamp setting (MOV r32, [fpsclamp_data_va]) and a few bytes later stores
    //    it into BSTimer::fClamp: MOVSS [addr], XMM0/1/2 or FSTP [addr]. bDisableClamp sits right in
    //    front of fClamp, so the store also has a nearby "MOV dword ptr [addr|addr-4], 0" that clears
    //    the flag; requiring it keeps a chance MOVSS from being mistaken for the timer.
    uint32_t timer = 0;
    for (uint32_t s = 0; s < nsec && !timer; s++) {
        uint32_t sh = sec_tab + 40u * s;
        uint32_t vsz = rt_tf_u32(sh + 8u), rva = rt_tf_u32(sh + 12u), ch = rt_tf_u32(sh + 36u);
        if (!vsz || vsz < 16u || !(ch & 0x20000000u) || rva >= img_sz || vsz > img_sz - rva) continue;
        uint32_t lo = ib + rva, sec_end = lo + vsz, last = sec_end - 8u;
        for (uint32_t a = lo; a + 4u <= sec_end && !timer; a++) {
            if (rt_tf_u32(a) != clamp_data_va) continue;
            uint32_t qlo = a + 8u, qhi = (a + 128u < last) ? a + 128u : last;
            for (uint32_t q = qlo; q <= qhi && !timer; q++) {
                uint32_t addr = 0;
                if (MEM[q] == 0xF3u && MEM[q + 1u] == 0x0Fu && MEM[q + 2u] == 0x11u &&
                    (MEM[q + 3u] == 0x05u || MEM[q + 3u] == 0x0Du || MEM[q + 3u] == 0x15u))
                    addr = rt_tf_u32(q + 4u);
                else if (MEM[q] == 0xD9u && MEM[q + 1u] == 0x1Du)
                    addr = rt_tf_u32(q + 2u);
                if (!addr || addr <= RT_TF_IMAGE_BASE || addr >= RT_TF_IMAGE_LIMIT) continue;
                uint32_t zlo = (q > a + 72u) ? q - 64u : a + 8u;
                uint32_t zhi = (q + 64u < sec_end - 10u) ? q + 64u : sec_end - 10u;
                int confirmed = 0;
                for (uint32_t z = zlo; z <= zhi; z++) {
                    if (MEM[z] != 0xC7u || MEM[z + 1u] != 0x05u) continue;
                    uint32_t zaddr = rt_tf_u32(z + 2u);
                    if ((zaddr == addr || zaddr == addr - 4u) && rt_tf_u32(z + 6u) == 0u) {
                        confirmed = 1;
                        break;
                    }
                }
                if (!confirmed) continue;
                timer = addr - 4u;
            }
        }
    }
    if (!timer) return;

    // 4. Main loop: the GetTickCount() IAT call returns to PUSH EAX; MOV ECX, <BSTimer>; CALL <Update>
    //    (or MOV ECX first), which is the per-frame point where the timer must be refreshed.
    uint32_t tick_ra = 0;
    for (uint32_t s = 0; s < nsec && !tick_ra; s++) {
        uint32_t sh = sec_tab + 40u * s;
        uint32_t vsz = rt_tf_u32(sh + 8u), rva = rt_tf_u32(sh + 12u), ch = rt_tf_u32(sh + 36u);
        if (!vsz || vsz < 16u || !(ch & 0x20000000u) || rva >= img_sz || vsz > img_sz - rva) continue;
        uint32_t lo = ib + rva, last = lo + vsz - 13u;
        for (uint32_t a = lo; a <= last && !tick_ra; a++) {
            if (MEM[a] != 0xFFu || MEM[a + 1u] != 0x15u) continue;
            uint32_t p = a + 6u; // first instruction after the IAT call
            if (MEM[p] == 0x50u && MEM[p + 1u] == 0xB9u && rt_tf_u32(p + 2u) == timer && MEM[p + 6u] == 0xE8u)
                tick_ra = p;
            else if (MEM[p] == 0xB9u && rt_tf_u32(p + 1u) == timer && MEM[p + 5u] == 0x50u && MEM[p + 6u] == 0xE8u)
                tick_ra = p;
        }
    }
    if (!tick_ra) return;

    g_tf_timer = timer;
    g_tf_tick_ra = tick_ra;
    __sync_synchronize();
    g_tf_state = 1;
    fprintf(stderr, "[tickfix] High FPS Physics Fix active (timer=%#x fMaxTime=%#x default=%.6f tick_ra=%#x)\n",
            g_tf_timer, g_tf_fmaxtime, (double)g_tf_fmaxtime_default, g_tf_tick_ra);
}

static void rt_tickfix_discover(void) {
    os_unfair_lock_lock(&g_tf_lock);
    rt_tickfix_discover_locked();
    os_unfair_lock_unlock(&g_tf_lock);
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
    double clamped = dDelta < dMinMS ? dMinMS : (dDelta > dMaxMS ? dMaxMS : dDelta);

    int bDisableClamp = (MEM[timeglobal_addr] != 0);

    // Exact wall-clock delta in ms: no offset multiplier, so game time stays 1.000x real time.
    float fClamp = (!bDisableClamp && dDelta > 0.0) ? (float)clamped : 0.0f;

    // Havok truncates accumulated_dt / fMaxTime, so keep fMaxTime a hair below the frame delta to
    // guarantee a single smooth physics step per frame.
    float fMaxTime = fMaxTimeDefault;
    if (!bDisableClamp && fClamp > FLT_EPSILON) {
        float cand = (fClamp / 1000.0f) * 0.995f;
        if (cand < FLT_EPSILON) cand = FLT_EPSILON;
        if (cand < fMaxTimeDefault) fMaxTime = cand;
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
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION)
        // Fallout 3 / FNV: static recompilation turns the direct BSTimer::Update call into a direct C
        // call, so the per-frame hook here keys off the GetTickCount() IAT call's return address.
        if (rt_tickfix_enabled()) {
            if (g_tf_state == 0) rt_tickfix_discover();
            if (g_tf_state == 1) {
                uint32_t esp = (uint32_t)LD(c->r + 16, 4);
                uint32_t ra = (uint32_t)LDM(esp, 4);
                if (__builtin_expect(ra == g_tf_tick_ra, 0))
                    rt_tickfix_update(g_tf_timer, g_tf_fmaxtime, g_tf_fmaxtime_default);
            }
        }
#endif
        rt_import_call(c, a);
        return;
    }
    if (a >= 0xFEE20000u && a < 0xFEE30000u) { rt_script_call(c, a); return; }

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
