// Guest-address -> host-function dispatch, plus the platform pieces generated code calls.
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
// Inline fast path of generated indirect calls (RT_CALLI in rt.h): one GuestFn per 16-byte slot.
// Filled with relaxed stores, so a racing reader sees either 0 (and takes rt_call) or the pointer.
GuestFn rt_fast_tab[(RT_FAST_HI - RT_FAST_LO) >> 4];
_Static_assert(RT_FAST_LO == DISP_LO && RT_FAST_HI == DISP_HI, "fast table covers the dispatch range");
static int rt_call_hooked(uint32_t a);
static void disp_build(void) {
    uint32_t *t = calloc(DISP_HI - DISP_LO, sizeof *t);
    for (int i = 0; i < rt_fn_count; i++) {
        uint32_t a = rt_fn_addr[i];
        if (a >= DISP_LO && a < DISP_HI) t[a - DISP_LO] = (uint32_t)i + 1;
    }
    // Addresses rt_call intercepts before dispatching stay out of the fast table, so generated
    // call sites still reach rt_call for them.
    for (int i = 0; i < rt_fn_count; i++) {
        uint32_t a = rt_fn_addr[i];
        if (a >= RT_FAST_LO && a < RT_FAST_HI && !((a - RT_FAST_LO) & 15) && !rt_call_hooked(a))
            __atomic_store_n(&rt_fast_tab[(a - RT_FAST_LO) >> 4], rt_fn_ptr[i], __ATOMIC_RELAXED);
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
static int rt_trace_tickfix(void) { static int on = -1; if (on < 0) on = getenv("FNV_TRACE_TICKFIX") != NULL; return on; }

// ---- Native Tick Fix & High FPS Physics Fix core ---------------------------------------------
// Two generations of the same feature, both discovered from the loaded image at run time:
//   * fClamp (BSTimer + 4) is the frame delta in ms the game feeds TimeGlobal / Havok.
//   * fMaxTime is Havok's maximum physics step; the step loop truncates accumulated_dt / fMaxTime
//     with CVTTSS2SI, so keeping it a hair BELOW the frame delta yields exactly one smooth physics
//     step per rendered frame.
// rt_tickfix.h carries the discovery-result contract and is what tests/tickfix_discover_test.c
// includes. The unit tests compile this file with -DRT_TICKFIX_TEST_EXPORT, which turns the
// discovery and frame-math helpers into ordinary external symbols so the test exercises the real
// production scans against synthetic and real PE images instead of duplicating them.
#include "rt_tickfix.h"

#ifdef RT_TICKFIX_TEST_EXPORT
#define RT_TF_API
#else
#define RT_TF_API static
#endif

#define RT_TF_IMAGE_BASE  0x00400000u
#define RT_TF_IMAGE_LIMIT 0x2000000u

static const char *rt_tf_stage_name(int stage) {
    switch (stage) {
    case RT_TF_STAGE_OK: return "ok";
    case RT_TF_STAGE_MZ: return "MZ";
    case RT_TF_STAGE_PE: return "PE";
    case RT_TF_STAGE_MAXTIME_STR: return "va_maxtime_str";
    case RT_TF_STAGE_CLAMP_STR: return "va_clamp_str";
    case RT_TF_STAGE_MAXTIME_SETTING: return "fmaxtime";
    case RT_TF_STAGE_CLAMP_SETTING: return "clamp_setting_va";
    case RT_TF_STAGE_TIMER: return "timer";
    default: return "unknown";
    }
}

// One frame of timer state, applied from Present() once per rendered frame. fClamp must stay the
// exact wall-clock delta: any offset multiplier (the old 0.9875) made game time run +1.27% fast,
// which speeds movement up and drifts lip sync.
//
// fClamp and the Havok step are DECOUPLED: the clamp floor only exists to keep an absurd frame
// delta out of the game, so it now sits at 4000 FPS (0.25 ms) and game time stays exactly 1.0000x
// wall clock even at 400+ FPS in unlocked interiors / dialogue. Havok keeps its own safe 300 Hz
// floor because stepping physics faster than that is what made Fallout's ragdolls explode.
RT_TF_API void rt_tickfix_frame_values(double dDeltaMS, int bDisableClamp, float fMaxTimeDefault,
                                       float *out_fClamp, float *out_fMaxTime) {
    const double dMinClampMS = 0.25;          // 4000 FPS: exact wall-clock game time above 300 FPS
    const double dMaxClampMS = 1000.0 / 20.0; // 20 FPS: tolerate loading hitches
    const float kHavokMinStep = 1.0f / 300.0f; // safe Havok floor (300 Hz)

    double clamped_ms = dDeltaMS < dMinClampMS ? dMinClampMS : (dDeltaMS > dMaxClampMS ? dMaxClampMS : dDeltaMS);
    float fClamp = (!bDisableClamp && dDeltaMS > 0.0) ? (float)clamped_ms : 0.0f;

    float fMaxTime = fMaxTimeDefault;
    if (!bDisableClamp && fClamp > FLT_EPSILON) {
        float cand = (fClamp / 1000.0f) * 0.995f;
        if (cand < kHavokMinStep) cand = kHavokMinStep;
        if (cand < fMaxTimeDefault) fMaxTime = cand; // only ever tighten the step, never inflate it
    }

    if (out_fClamp) *out_fClamp = fClamp;
    if (out_fMaxTime) *out_fMaxTime = fMaxTime;
}

RT_TF_API void rt_tickfix_update(uint32_t timer_addr, uint32_t fmaxtime_addr, float fMaxTimeDefault) {
    static uint64_t last_ns = 0;
    static uint64_t frames = 0;

    // Vanilla fMaxTime is ~1/60 (0.016667s). Bail out safely if the discovered site looks wrong.
    if (!(fMaxTimeDefault > 0.001f && fMaxTimeDefault < 0.1f)) return;

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    double dDeltaMS = 0.0;
    if (last_ns != 0 && now_ns > last_ns) {
        dDeltaMS = (double)(now_ns - last_ns) / 1e6; // milliseconds
    }
    last_ns = now_ns;

    int bDisableClamp = (MEM[timer_addr] != 0); // BSTimer::bDisableClamp lives at offset 0

    float fClamp = 0.0f, fMaxTime = fMaxTimeDefault;
    rt_tickfix_frame_values(dDeltaMS, bDisableClamp, fMaxTimeDefault, &fClamp, &fMaxTime);

    rt_mem_write_f32(fmaxtime_addr, fMaxTime);
    rt_mem_write_f32(timer_addr + 4u, fClamp);

    frames++;
    if (rt_trace_tickfix() && (frames == 2u || (frames % 60u) == 0u)) {
        fprintf(stderr, "[tickfix] frame=%llu dDelta=%.3fms fClamp=%.3f fMaxTime=%.6f disable=%d\n",
                (unsigned long long)frames, dDeltaMS, (double)fClamp, (double)fMaxTime, bDisableClamp);
    }
}

// ---- one-time dynamic discovery of the guest PE's timer / fMaxTime sites -----------------------
// Fallout 3 (GOG 1.7.0.3, Steam 1.7.0.4) and Fallout New Vegas have completely different layouts,
// so every address is discovered from the loaded image instead of being hardcoded. Discovery runs
// at the FIRST Present(), i.e. only after _initterm()/the C++ static constructors and the INI load
// have populated the Setting globals in .data.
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

typedef struct { uint32_t lo, size, chars; } rt_tf_sec;

static int rt_tf_sec_at(uint32_t sh, uint32_t ib, uint32_t img_sz, rt_tf_sec *s) {
    uint32_t vsz = rt_tf_u32(sh + 8u), rva = rt_tf_u32(sh + 12u), ch = rt_tf_u32(sh + 36u);
    if (!vsz || rva >= img_sz || vsz > img_sz - rva) return 0;
    s->lo = ib + rva;
    s->size = vsz;
    s->chars = ch;
    return 1;
}

// A discovered global must live in a writable image section: pointing the fix at .rdata would write
// into a read-only page and silently do nothing.
static int rt_tf_writable(uint32_t va, uint32_t ib, uint32_t img_sz, uint32_t sec_tab, uint32_t nsec) {
    if (va < ib || va >= ib + img_sz) return 0;
    for (uint32_t s = 0; s < nsec; s++) {
        rt_tf_sec sec;
        if (!rt_tf_sec_at(sec_tab + 40u * s, ib, img_sz, &sec)) continue;
        if (!(sec.chars & 0x80000000u)) continue;
        if (va >= sec.lo && va < sec.lo + sec.size) return 1;
    }
    return 0;
}

RT_TF_API int rt_tickfix_discover_image(uint32_t ib, rt_tickfix_sites *out) {
    memset(out, 0, sizeof *out);
    out->stage = RT_TF_STAGE_MZ;

    if (LDM(ib, 2) != 0x5A4Du) return 0; // MZ: PE not loaded yet

    uint32_t pe_off = rt_tf_u32(ib + 0x3cu);
    if (pe_off < 0x40u || pe_off > 0x1000u) return 0;
    uint32_t pe = ib + pe_off;
    out->stage = RT_TF_STAGE_PE;
    if (LDM(pe, 4) != 0x00004550u) return 0; // "PE\0\0"

    uint32_t nsec = (uint32_t)LDM(pe + 6u, 2);
    uint32_t opt_sz = (uint32_t)LDM(pe + 20u, 2);
    uint32_t img_sz = rt_tf_u32(pe + 80u);
    if (nsec == 0 || nsec > 96u || img_sz < 0x1000u || img_sz > RT_TF_IMAGE_LIMIT - ib) return 0;
    uint32_t sec_tab = pe + 24u + opt_sz;
    uint32_t img_end = ib + img_sz;

    // 1. Locate the INI setting name strings in readable sections (.rdata / .data).
    uint32_t va_maxtime_str = 0, va_clamp_str = 0;
    for (uint32_t s = 0; s < nsec && (!va_maxtime_str || !va_clamp_str); s++) {
        rt_tf_sec sec;
        if (!rt_tf_sec_at(sec_tab + 40u * s, ib, img_sz, &sec)) continue;
        if (!(sec.chars & 0x40000000u)) continue;
        if (!va_maxtime_str) va_maxtime_str = rt_tf_find_str(sec.lo, sec.size, "fmaxtime:havok\0", 15);
        if (!va_clamp_str) va_clamp_str = rt_tf_find_str(sec.lo, sec.size, "ifpsclamp:general\0", 18);
    }
    out->va_maxtime_str = va_maxtime_str;
    out->va_clamp_str = va_clamp_str;
    out->stage = RT_TF_STAGE_MAXTIME_STR;
    if (!va_maxtime_str) return 0;
    out->stage = RT_TF_STAGE_CLAMP_STR;
    if (!va_clamp_str) return 0;

    // 2a. Setting { vtbl, float data, const char *name } entries live in the writable data section
    //     once the C++ static constructors have run. Scan for them first (cheap and unambiguous).
    uint32_t maxtime_setting_va = 0, clamp_setting_va = 0;
    int maxtime_from_data = 0, clamp_from_data = 0;
    for (uint32_t s = 0; s < nsec; s++) {
        rt_tf_sec sec;
        if (!rt_tf_sec_at(sec_tab + 40u * s, ib, img_sz, &sec)) continue;
        if (!(sec.chars & 0x80000000u) || sec.size < 12u) continue;
        uint32_t end = sec.lo + sec.size;
        for (uint32_t a = (sec.lo + 3u) & ~3u; a + 12u <= end; a += 4u) {
            uint32_t nptr = rt_tf_u32(a + 8u);
            if (nptr != va_maxtime_str && nptr != va_clamp_str) continue;
            uint32_t vt = rt_tf_u32(a);
            if (vt < ib || vt >= img_end) continue; // the setting's vtbl must point into the image
            if (nptr == va_maxtime_str) {
                // Only a plausible fMaxTime (vanilla ~1/60) proves this is the right Setting entry.
                if (maxtime_setting_va) continue;
                float cur = rt_mem_read_f32(a + 4u);
                if (!(cur > 0.001f && cur < 0.1f)) continue;
                maxtime_setting_va = a;
                out->fmaxtime = a + 4u;
                out->fmaxtime_default = cur;
                maxtime_from_data = 1;
            } else if (!clamp_setting_va) {
                clamp_setting_va = a;
                clamp_from_data = 1;
            }
        }
    }

    // 2b. Fallback: a PE whose .data Setting entries are still zero (BSS-only image, or a run where
    //     the constructor has not been seen) is recovered from the static initializers in .text:
    //     PUSH <name string>; MOV ECX, <setting_va>. That is exactly what VS2005/2008 emits for the
    //     INI default registration, and it survives an uninitialized .data section.
    if (!maxtime_setting_va || !clamp_setting_va) {
        for (uint32_t s = 0; s < nsec; s++) {
            rt_tf_sec sec;
            if (!rt_tf_sec_at(sec_tab + 40u * s, ib, img_sz, &sec)) continue;
            if (!(sec.chars & 0x20000000u) || sec.size < 16u) continue;
            uint32_t end = sec.lo + sec.size;
            for (uint32_t a = sec.lo; a + 10u <= end; a++) {
                if (MEM[a] != 0x68u || MEM[a + 5u] != 0xB9u) continue; // PUSH <str>; MOV ECX, <setting>
                uint32_t nstr = rt_tf_u32(a + 1u);
                if (nstr != va_maxtime_str && nstr != va_clamp_str) continue;
                uint32_t setting_va = rt_tf_u32(a + 6u);
                if (!setting_va) continue;
                uint32_t data_va = setting_va + 4u;
                if (!rt_tf_writable(data_va, ib, img_sz, sec_tab, nsec)) continue;
                if (nstr == va_maxtime_str) {
                    if (maxtime_setting_va) continue;
                    // The live value is authoritative (discovery runs after _initterm/INI load); a
                    // still-zero BSS slot means vanilla's 1/60 is the only sane default.
                    float cur = rt_mem_read_f32(data_va);
                    float def = cur;
                    if (!(cur > 0.001f && cur < 0.1f)) {
                        if (cur != 0.0f) continue;
                        def = 1.0f / 60.0f;
                    }
                    maxtime_setting_va = setting_va;
                    out->fmaxtime = data_va;
                    out->fmaxtime_default = def;
                } else if (!clamp_setting_va) {
                    clamp_setting_va = setting_va;
                }
            }
        }
    }

    out->clamp_setting_va = clamp_setting_va;
    out->stage = RT_TF_STAGE_MAXTIME_SETTING;
    if (!maxtime_setting_va) return 0;
    out->stage = RT_TF_STAGE_CLAMP_SETTING;
    if (!clamp_setting_va) return 0;
    out->setting_method = maxtime_from_data && clamp_from_data ? "data"
                        : (maxtime_from_data || clamp_from_data ? "mixed" : "static");

    uint32_t clamp_data_va = clamp_setting_va + 4u;
    uint32_t timer = 0;

    // 3a. VS2005/2008 out-of-line getter (FNV, Fallout 3 1.7.0.3 GOG):
    //     MOV ECX, &g_iFPSClamp; CALL Setting::GetInt; CMP EAX, 200; ... PUSH EAX;
    //     MOV ECX, &g_BSTimer; CALL BSTimer::SetClamp.
    //     The CMP proves the caller is the I-FPSClamp path, so the writable image global loaded into
    //     ECX right after it is the BSTimer singleton.
    for (uint32_t s = 0; s < nsec && !timer; s++) {
        rt_tf_sec sec;
        if (!rt_tf_sec_at(sec_tab + 40u * s, ib, img_sz, &sec)) continue;
        if (!(sec.chars & 0x20000000u) || sec.size < 160u) continue;
        uint32_t end = sec.lo + sec.size;
        for (uint32_t a = sec.lo; a + 160u <= end && !timer; a++) {
            if (MEM[a] != 0xB9u || rt_tf_u32(a + 1u) != clamp_setting_va) continue;
            uint32_t cmp = 0;
            for (uint32_t q = a + 5u; q + 5u <= a + 80u; q++) {
                if (MEM[q] == 0x3Du && rt_tf_u32(q + 1u) == 0x000000C8u) { // CMP EAX, 200
                    cmp = q;
                    break;
                }
            }
            if (!cmp) continue;
            for (uint32_t q = cmp + 5u; q + 7u <= cmp + 5u + 64u; q++) {
                if (MEM[q] != 0xB9u) continue; // MOV ECX, <timer>
                uint32_t cand = rt_tf_u32(q + 1u);
                if (!cand || cand == clamp_setting_va || cand == clamp_data_va) continue;
                if (!rt_tf_writable(cand, ib, img_sz, sec_tab, nsec)) continue;
                if (MEM[q + 5u] == 0xE8u ||                            // CALL
                    (MEM[q + 5u] == 0x50u && MEM[q + 6u] == 0xE8u) || // PUSH EAX; CALL
                    MEM[q - 1u] == 0x50u) {                           // PUSH EAX; MOV ECX, timer
                    timer = cand;
                    out->timer_method = "getint";
                    break;
                }
            }
        }
    }

    // 3b. VS2019 inlined store (Fallout 3 1.7.0.4 Steam): the clamp value reaches fClamp straight
    //     from the setting float, .text loads clamp_data_va and stores it with MOVSS [addr], xmm0..7
    //     or FSTP [addr]. bDisableClamp sits right in front of fClamp, so the block that clears the
    //     flag (MOV dword ptr [addr|addr-4], 0 / MOV byte ptr [addr-4], 0) identifies the pair;
    //     timer = addr - 4.
    if (!timer) {
        for (uint32_t s = 0; s < nsec && !timer; s++) {
            rt_tf_sec sec;
            if (!rt_tf_sec_at(sec_tab + 40u * s, ib, img_sz, &sec)) continue;
            if (!(sec.chars & 0x20000000u) || sec.size < 200u) continue;
            uint32_t end = sec.lo + sec.size;
            for (uint32_t a = sec.lo; a + 200u <= end && !timer; a++) {
                if (rt_tf_u32(a) != clamp_data_va) continue;
                for (uint32_t q = a + 8u; q + 6u <= a + 128u; q++) {
                    uint32_t addr = 0;
                    if (MEM[q] == 0xF3u && MEM[q + 1u] == 0x0Fu && MEM[q + 2u] == 0x11u &&
                        (MEM[q + 3u] & 0xC7u) == 0x05u)
                        addr = rt_tf_u32(q + 4u); // MOVSS [addr], xmm0..7
                    else if (MEM[q] == 0xD9u && MEM[q + 1u] == 0x1Du)
                        addr = rt_tf_u32(q + 2u); // FSTP [addr]
                    if (!addr || !rt_tf_writable(addr, ib, img_sz, sec_tab, nsec)) continue;
                    int confirmed = 0;
                    uint32_t zlo = (q >= a + 8u + 64u) ? q - 64u : a + 8u;
                    uint32_t zhi = (q + 74u <= end) ? q + 64u : end - 10u;
                    for (uint32_t z = zlo; z <= zhi; z++) {
                        if (MEM[z] == 0xC7u && MEM[z + 1u] == 0x05u) {
                            uint32_t zaddr = rt_tf_u32(z + 2u);
                            if ((zaddr == addr || zaddr == addr - 4u) && rt_tf_u32(z + 6u) == 0u) {
                                confirmed = 1;
                                break;
                            }
                        } else if (MEM[z] == 0xC6u && MEM[z + 1u] == 0x05u) {
                            uint32_t zaddr = rt_tf_u32(z + 2u);
                            if (zaddr == addr - 4u && MEM[z + 6u] == 0u) {
                                confirmed = 1;
                                break;
                            }
                        }
                    }
                    if (!confirmed) continue;
                    timer = addr - 4u;
                    out->timer_method = "inlined";
                    break;
                }
            }
        }
    }

    out->timer = timer;
    out->stage = RT_TF_STAGE_TIMER;
    if (!timer) return 0;

    // 4. Optional: locate BSTimer::Update's 166 ms max-clamp / 10 ms Sleep(10 - d) floor and its
    //    secondary GetTickCount() call sites so non-singleton BSTimers (HUD/interface/embedded
    //    gameplay timers whose fClamp stays 0) never stall the frame loop at ~100 FPS or step by
    //    10 ms on <10 ms frames.
    uint32_t timer_update_va = 0, timer_sleep_ra = 0;
    for (uint32_t s = 0; s < nsec && !timer_update_va; s++) {
        rt_tf_sec sec;
        if (!rt_tf_sec_at(sec_tab + 40u * s, ib, img_sz, &sec)) continue;
        if (!(sec.chars & 0x20000000u) || sec.size < 96u) continue;
        uint32_t end = sec.lo + sec.size;
        for (uint32_t a = sec.lo + 3u; a + 68u <= end && !timer_update_va; a++) {
            if (MEM[a] != 0xA6u || MEM[a + 1u] != 0u || MEM[a + 2u] != 0u || MEM[a + 3u] != 0u) continue;
            int ok_cmp = (MEM[a - 2u] == 0x81u && MEM[a - 1u] >= 0xF8u) ||
                         (MEM[a - 3u] == 0x81u && MEM[a - 2u] >= 0x78u && MEM[a - 2u] <= 0x7Fu);
            if (!ok_cmp) continue;
            int has_cmp10 = 0;
            uint32_t sleep_ra = 0;
            for (uint32_t q = a + 4u; q + 6u <= a + 64u; q++) {
                if (MEM[q] == 0x83u &&
                    ((MEM[q + 1u] >= 0xF8u && MEM[q + 2u] == 0x0Au) ||
                     (MEM[q + 1u] >= 0x78u && MEM[q + 1u] <= 0x7Fu && MEM[q + 3u] == 0x0Au))) {
                    has_cmp10 = 1;
                }
                if (has_cmp10 && MEM[q] == 0xFFu && MEM[q + 1u] == 0x15u) {
                    sleep_ra = q + 6u;
                    break;
                }
            }
            if (!has_cmp10 || !sleep_ra) continue;
            uint32_t back_lo = (a > sec.lo + 320u) ? (a - 320u) : (sec.lo + 1u);
            for (uint32_t p = a; p >= back_lo; p--) {
                if (MEM[p - 1u] != 0xCCu || MEM[p] == 0xCCu) continue;
                int ok_pro = (MEM[p] == 0x55u && MEM[p + 1u] == 0x8Bu && MEM[p + 2u] == 0xECu) ||
                             (MEM[p] == 0x51u && MEM[p + 1u] == 0x56u) ||
                             (MEM[p] == 0x56u && MEM[p + 1u] == 0x8Bu && MEM[p + 2u] == 0xF1u) ||
                             (MEM[p] == 0x53u && MEM[p + 1u] == 0x56u);
                if (ok_pro) {
                    timer_update_va = p;
                    timer_sleep_ra = sleep_ra;
                    break;
                }
            }
        }
    }
    out->timer_update_va = timer_update_va;
    out->timer_sleep_ra = timer_sleep_ra;

    if (timer_update_va) {
        for (uint32_t s = 0; s < nsec && out->gtc_site_count < RT_TF_MAX_GTC_SITES; s++) {
            rt_tf_sec sec;
            if (!rt_tf_sec_at(sec_tab + 40u * s, ib, img_sz, &sec)) continue;
            if (!(sec.chars & 0x20000000u) || sec.size < 20u) continue;
            uint32_t end = sec.lo + sec.size;
            for (uint32_t a = sec.lo + 13u; a + 5u <= end && out->gtc_site_count < RT_TF_MAX_GTC_SITES; a++) {
                if (MEM[a] != 0xE8u) continue;
                int32_t rel = (int32_t)rt_tf_u32(a + 1u);
                if (a + 5u + (uint32_t)rel != timer_update_va) continue;
                rt_tickfix_gtc_site site;
                memset(&site, 0, sizeof site);
                if (MEM[a - 12u] == 0xFFu && MEM[a - 11u] == 0x15u &&
                    MEM[a - 6u] == 0x50u && MEM[a - 5u] == 0xB9u) {
                    uint32_t abs_va = rt_tf_u32(a - 4u);
                    if (!abs_va || abs_va == timer || !rt_tf_writable(abs_va, ib, img_sz, sec_tab, nsec)) continue;
                    site.gtc_ra = a - 6u;
                    site.abs_va = abs_va;
                } else if (MEM[a - 13u] == 0xFFu && MEM[a - 12u] == 0x15u &&
                           MEM[a - 7u] == 0x50u && MEM[a - 6u] == 0x8Du &&
                           (MEM[a - 5u] & 0xF8u) == 0x88u && (MEM[a - 5u] & 7u) != 4u) {
                    site.gtc_ra = a - 7u;
                    site.reg_idx = MEM[a - 5u] & 7u;
                    site.disp = rt_tf_u32(a - 4u);
                } else if (MEM[a - 10u] == 0xFFu && MEM[a - 9u] == 0x15u &&
                           MEM[a - 4u] == 0x50u && MEM[a - 3u] == 0x8Du &&
                           (MEM[a - 2u] & 0xF8u) == 0x48u && (MEM[a - 2u] & 7u) != 4u) {
                    site.gtc_ra = a - 4u;
                    site.reg_idx = MEM[a - 2u] & 7u;
                    site.disp = (uint32_t)(int32_t)(int8_t)MEM[a - 1u];
                } else {
                    continue;
                }
                out->gtc_sites[out->gtc_site_count++] = site;
            }
        }
    }

    out->stage = RT_TF_STAGE_OK;
    return 1;
}

static os_unfair_lock g_tf_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock g_tf_sec_lock = OS_UNFAIR_LOCK_INIT;
static uint32_t g_tf_timer, g_tf_fmaxtime;
static float g_tf_fmaxtime_default;
static int g_tf_state; // 0 = not attempted yet, 1 = active, -1 = unavailable (single attempt)
static int g_tf_gtc_count;
static uint32_t g_tf_gtc_min_ra, g_tf_gtc_max_ra;
static rt_tickfix_gtc_site g_tf_gtc_sites[RT_TF_MAX_GTC_SITES];

static void rt_tickfix_discover_locked(void) {
    if (g_tf_state != 0) return;

    rt_tickfix_sites sites;
    if (!rt_tickfix_discover_image(RT_TF_IMAGE_BASE, &sites)) {
        g_tf_state = -1; // a single attempt: never rescan and never spam on failure
        fprintf(stderr,
                "[tickfix] High FPS Physics Fix unavailable (stage=%s va_maxtime_str=%#x va_clamp_str=%#x "
                "fmaxtime=%#x clamp_setting_va=%#x timer=%#x)\n",
                rt_tf_stage_name(sites.stage), sites.va_maxtime_str, sites.va_clamp_str, sites.fmaxtime,
                sites.clamp_setting_va, sites.timer);
        return;
    }

    char method[48];
    snprintf(method, sizeof method, "%s+%s", sites.setting_method ? sites.setting_method : "?",
             sites.timer_method ? sites.timer_method : "?");

    g_tf_timer = sites.timer;
    g_tf_fmaxtime = sites.fmaxtime;
    g_tf_fmaxtime_default = sites.fmaxtime_default;
    g_tf_gtc_count = sites.gtc_site_count;
    uint32_t min_ra = 0xFFFFFFFFu, max_ra = 0u;
    for (int i = 0; i < sites.gtc_site_count; i++) {
        g_tf_gtc_sites[i] = sites.gtc_sites[i];
        if (sites.gtc_sites[i].gtc_ra < min_ra) min_ra = sites.gtc_sites[i].gtc_ra;
        if (sites.gtc_sites[i].gtc_ra > max_ra) max_ra = sites.gtc_sites[i].gtc_ra;
    }
    g_tf_gtc_min_ra = min_ra;
    g_tf_gtc_max_ra = max_ra;
    __sync_synchronize();
    g_tf_state = 1;
    fprintf(stderr, "[tickfix] High FPS Physics Fix active (timer=%#x fMaxTime=%#x default=%.6f method=%s sec_timers=%d update=%#x)\n",
            g_tf_timer, g_tf_fmaxtime, (double)g_tf_fmaxtime_default, method,
            g_tf_gtc_count, sites.timer_update_va);
}

static void rt_tickfix_discover(void) {
    os_unfair_lock_lock(&g_tf_lock);
    rt_tickfix_discover_locked();
    os_unfair_lock_unlock(&g_tf_lock);
}

// Called from GetTickCount_() right before a discovered secondary BSTimer::Update() site runs.
// Gives each non-singleton BSTimer its own exact sub-ms wall-clock fClamp so BSTimer::Update takes
// its built-in fClamp != 0 path instead of calling Sleep(10 - d) and forcing d = 10 ms.
void rt_fallout_tickfix_before_gtc(CPU *c, uint32_t ra) {
    if (__builtin_expect(g_tf_state != 1 || g_tf_gtc_count == 0 ||
                         ra < g_tf_gtc_min_ra || ra > g_tf_gtc_max_ra, 1)) return;
    const rt_tickfix_gtc_site *site = NULL;
    for (int i = 0; i < g_tf_gtc_count; i++) {
        if (g_tf_gtc_sites[i].gtc_ra == ra) { site = &g_tf_gtc_sites[i]; break; }
    }
    if (!site) return;

    uint32_t t = site->abs_va ? site->abs_va : ((uint32_t)LD(c->r + 4 * site->reg_idx, 4) + site->disp);
    if (t < 0x10000u || t >= 0xF0000000u || t == g_tf_timer) return;
    if (MEM[t] != 0) {
        rt_mem_write_f32(t + 4u, 0.0f);
        return;
    }

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    double dDeltaMS = 1000.0 / 60.0;
    os_unfair_lock_lock(&g_tf_sec_lock);
    static struct { uint32_t va; uint64_t last_ns; } seen[16];
    static int nseen;
    int slot = -1;
    for (int i = 0; i < nseen; i++) {
        if (seen[i].va == t) { slot = i; break; }
    }
    if (slot < 0) {
        slot = (nseen < 16) ? nseen++ : 15;
        seen[slot].va = t;
        seen[slot].last_ns = now_ns;
    } else {
        if (now_ns > seen[slot].last_ns) dDeltaMS = (double)(now_ns - seen[slot].last_ns) / 1e6;
        seen[slot].last_ns = now_ns;
    }
    os_unfair_lock_unlock(&g_tf_sec_lock);

    if (dDeltaMS < 0.05) dDeltaMS = 0.05;
    if (dDeltaMS > 50.0) dDeltaMS = 50.0;
    rt_mem_write_f32(t + 4u, (float)dDeltaMS);
}

// Once per rendered frame, from Present() (d3d9.c legacy backend and d3d9_mtld3d.c bridge). Driving
// the fix here instead of from rt_call() means discovery only ever runs after _initterm() and the INI
// load finished, and it costs nothing on the thousands of Win32 import calls per frame.
void rt_fallout_tickfix_present(void) {
    if (!rt_tickfix_enabled()) return;
    if (__builtin_expect(g_tf_state == 0, 0)) rt_tickfix_discover();
    if (g_tf_state == 1) rt_tickfix_update(g_tf_timer, g_tf_fmaxtime, g_tf_fmaxtime_default);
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

#ifdef FNV_GAME_SKYRIM
// Sheson / SKSE Memory Patch equivalent for TESV.exe 1.9.32.0.8:
// Vanilla 32-bit Skyrim caps the first "Default Heap" block at 256 MB (0x00687E87: add edi, 0x200
// after subtracting 0x100), which causes Infinite Loading Screens (ILS) on exterior saves when
// HighResTexturePack01-03.bsa or texture mods are active. AbstractHeap::Init (0x00a4f070) calls
// MemoryHeap::Reserve (0x00a4de80) via an indirect vtable call (ra = 0x00a4f084), so bumping
// heap->maxSize ([this+0x20]) and arg1 ([esp+4]) to 512 MB right before Reserve() fixes ILS
// without modifying TESV.exe or re-translating. Set SKYRIM_DEFAULT_HEAP_MB=256..1024 (0=off).
static void rt_skyrim_default_heap_patch(CPU *c) {
    static int done = 0;
    if (done) return;
    uint32_t esp = (uint32_t)LD(c->r + 16, 4);
    if ((uint32_t)LDM(esp, 4) != 0x00a4f084u) return;
    uint32_t heap = (uint32_t)LD(c->r + 4, 4); // ECX = MemoryHeap*
    if (heap < 0x10000u || heap >= 0xF0000000u) return;
    uint32_t name_va = (uint32_t)LDM(heap + 0x10u, 4);
    if (name_va < 0x00400000u || name_va >= 0x02000000u) return;
    if (memcmp(MEM + name_va, "Default Heap", 13) != 0) return;
    done = 1;
    uint32_t target_mb = 512u;
    const char *env = getenv("SKYRIM_DEFAULT_HEAP_MB");
    if (env && env[0]) {
        long v = strtol(env, NULL, 10);
        if (v <= 0) return;
        if (v < 256) v = 256;
        if (v > 1024) v = 1024;
        target_mb = (uint32_t)v;
    }
    uint32_t cur_bytes = (uint32_t)LDM(esp + 4u, 4);
    uint32_t target_bytes = target_mb << 20;
    if (target_bytes > cur_bytes) {
        STM(heap + 0x20u, target_bytes, 4);
        STM(esp + 4u, target_bytes, 4);
        fprintf(stderr, "[skyrim-mempatch] Default Heap initial block: %u MB -> %u MB (Sheson ILS fix)\n",
                cur_bytes >> 20, target_bytes >> 20);
    }
}
#endif

// Every address rt_call below handles specially before its table lookup. Keep in step with it.
static int rt_call_hooked(uint32_t a) {
#ifdef FNV_GAME_SKYRIM
    if (a == 0x00a4de80u) return 1;
#endif
#if !defined(FNV_GAME_SKYRIM) && !defined(FNV_GAME_OBLIVION)
    if ((a == 0x7664d0u || a == 0x766430u || a == 0x7664a0u || a == 0x766510u || a == 0x767660u) && rt_trace_voice())
        return 1;
#endif
    (void)a;
    return 0;
}

void rt_call(CPU *c, uint32_t a) {
#ifdef FNV_GAME_SKYRIM
    if (__builtin_expect(a == 0x00a4de80u, 0)) rt_skyrim_default_heap_patch(c);
#endif
    if (a >= 0xFEE00000u && a < 0xFEE10000u) {
#ifdef FNV_GAME_OBLIVION
        if (rt_tickfix_enabled()) {
            uint32_t esp = (uint32_t)LD(c->r + 16, 4);
            if ((uint32_t)LDM(esp, 4) == 0x0040D8A5u) {
                rt_oblivion_tickfix_update();
            }
        }
#endif
        // Fallout 3 / FNV gate their Tick Fix from Present() (rt_fallout_tickfix_present), so the hot
        // import path stays completely free of discovery / timer work.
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
