// Fallout 3 / Fallout: New Vegas Tick Fix & High FPS Physics Fix - discovery contract.
//
// The discovery results and the frame-math primitives are shared with tests/tickfix_discover_test.c
// so the unit tests exercise the production scanners instead of a copy. The implementation lives in
// upstream/recomp/rt_dispatch.c; the function declarations are only visible to that unit test build
// (RT_TICKFIX_TEST_EXPORT), where they are exported rather than file-static.
#pragma once
#include <stdint.h>

// Which stage of the scan failed. A failure is reported with the stage name, so a game whose layout
// drifts again never fails silently.
enum {
    RT_TF_STAGE_OK = 0,
    RT_TF_STAGE_MZ,
    RT_TF_STAGE_PE,
    RT_TF_STAGE_MAXTIME_STR,
    RT_TF_STAGE_CLAMP_STR,
    RT_TF_STAGE_MAXTIME_SETTING,
    RT_TF_STAGE_CLAMP_SETTING,
    RT_TF_STAGE_TIMER,
};

// A direct caller of BSTimer::Update(GetTickCount()) discovered in .text, so secondary BSTimer
// instances (e.g. HUD/interface/embedded timers whose fClamp stays 0) also receive exact sub-ms
// wall-clock deltas instead of hitting BSTimer::Update's 10 ms Sleep(10 - d) floor.
#define RT_TF_MAX_GTC_SITES 16
typedef struct {
    uint32_t gtc_ra;  // return address of CALL [GetTickCount] immediately before BSTimer::Update
    uint32_t abs_va;  // non-zero for MOV ECX, <abs_va>; 0 for LEA ECX, [reg + disp]
    uint32_t disp;    // byte offset for LEA ECX, [reg + disp]
    uint8_t  reg_idx; // x86 ModRM register index (0=EAX..7=EDI)
} rt_tickfix_gtc_site;

// Everything discovery learned about one loaded image.
typedef struct {
    uint32_t timer;         // BSTimer singleton: bDisableClamp @ +0, fClamp @ +4
    uint32_t fmaxtime;      // float storage of the fMaxTime:havok setting
    float fmaxtime_default; // vanilla fMaxTime read at discovery time (or 1/60 for a BSS slot)
    uint32_t va_maxtime_str, va_clamp_str, clamp_setting_va; // for failure diagnostics
    const char *setting_method; // "data" (.data Setting entries), "static" (.text initializers), "mixed"
    const char *timer_method;   // "getint" (VS2005/2008 GetInt) or "inlined" (VS2019 MOVSS store)
    int stage;                  // RT_TF_STAGE_* of the first failed step
    uint32_t timer_update_va;   // optional: BSTimer::Update entry VA (0 if not found)
    uint32_t timer_sleep_ra;    // optional: return address of Sleep(10 - d) inside BSTimer::Update
    int gtc_site_count;         // secondary BSTimer::Update(GetTickCount()) sites found
    rt_tickfix_gtc_site gtc_sites[RT_TF_MAX_GTC_SITES];
} rt_tickfix_sites;

#ifdef RT_TICKFIX_TEST_EXPORT
// Returns 1 and fills *out on success, 0 with out->stage set to the failing step otherwise.
int rt_tickfix_discover_image(uint32_t ib, rt_tickfix_sites *out);
// Pure frame math: exact wall-clock fClamp (ms) and the safe Havok fMaxTime (s).
void rt_tickfix_frame_values(double dDeltaMS, int bDisableClamp, float fMaxTimeDefault,
                             float *out_fClamp, float *out_fMaxTime);
void rt_tickfix_update(uint32_t timer_addr, uint32_t fmaxtime_addr, float fMaxTimeDefault);
#endif
