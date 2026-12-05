# Frame timing investigation

This diagnostic records one `[perf]` line beside the existing two-second Metal
summary. It preserves the compiler optimization level, crash tracing, settings,
rendering, shader math, audio and number of frames in flight for comparison.

| Metric | Meaning |
| --- | --- |
| `interval_ms`, `max_interval_ms` | Average and maximum elapsed time between calls to Present. Includes game logic, rendering submission and waits. |
| `main_cpu_ms` | Actual CPU time consumed by the thread running the game's frame, averaged over those intervals. Excludes time that thread sleeps or waits. Does not include worker threads. |
| `cpu_intervals`, `cpu_rejected` | Accepted CPU intervals and rejected samples. A changed presenter thread, missing clock, or CPU duration exceeding the wall interval cannot be combined into the CPU average. |
| `present_ms` | CPU wall time spent in Present, including drawable acquisition and the in-flight buffer wait. |
| `drawable_wait_ms` | Time spent acquiring a drawable; may include display or GPU backpressure. |
| `inflight_wait_ms` | Time spent waiting for an upload ring slot after submission. |
| `gpu_ms` | Average GPU execution duration of completed present command buffers, from Metal's GPU timestamps. These asynchronously completed buffers can belong to earlier frames. |
| `gpu_completed`, `gpu_unknown` | Valid and unavailable GPU timing samples. `gpu_ms=-1` means unknown, never zero-cost rendering. |
| `compile_ms_total` | Total shader/pipeline compilation time accumulated in this reporting window. It is a total, not a per-frame average. |
| `upload_peak_kib` | Maximum per-frame usage of the existing vertex/index/constant upload ring in this window. |
| `footprint_mib` | Current physical footprint of the host process, including the loaded game. `-1` means unavailable. |
| `thermal`, `low_power` | ProcessInfo thermal state (0 nominal, 1 fair, 2 serious, 3 critical), and Low Power Mode. |

Compare stable gameplay windows in the same view. Loading, menus, backgrounding,
resuming and pipeline creation must be identified separately. A large frame gap
remains visible in `max_interval_ms`; it is not silently removed from the mean.
GPU timestamps cover normal Present submissions; an explicit screenshot dump has
an additional synchronous command buffer and should be excluded from a benchmark.
Core Animation FPS may count the independent touch overlay rather than game frames.

The actual offscreen Metal pixel fixture also checks interval arithmetic, window
reset, missing/invalid GPU timestamps, the native thread CPU clock and the
production command-buffer completion handler. Successful fixture execution is
validation of the measurement path, not proof of gameplay performance.

The next controlled comparison uses `tools/build.py --no-call-trace`, exposed as
`call_trace=false` in the private build workflow. It keeps `-O1`, x86 arithmetic,
all bounded state probes, trap reporting, graphics and user settings. Only the
per-function `RT_ENTER` ring writes are omitted. The IPA records the selected
mode in `FNVGuestCallTraceEnabled`. This is a candidate until a matched phone
comparison measures its effect; the thermal state must be considered separately.

## Build-level candidates: optimization level and fixed guest base

Two build switches are candidates until a matched benchmark on a Mac confirms them.
Both are recorded in the bundle's `Info.plist` (`FNVOptimizationLevel`,
`FNVGuestFixedMem`) so a `[perf]` log can be tied to the build that produced it.

| Switch | Default | Baseline for comparison |
| --- | --- | --- |
| `tools/build.py --opt-level O1\|O2\|O3\|Os` or `MACBETH_OPT_LEVEL` | `O2` | `MACBETH_OPT_LEVEL=O1` (the previous hardcoded level) |
| `tools/build.py --no-fixed-mem` or `MACBETH_NO_FIXED_MEM=1` | fixed base on | `MACBETH_NO_FIXED_MEM=1` (the previous pointer-relative code) |

With the fixed base, generated translation units are compiled with `-DRT_FIXED_MEM`
and address guest memory relative to the constant `RT_MEM_BASE` instead of
reloading the `MEM` pointer after byte stores that could alias it. The host
requests the 4 GiB reservation at that address as a hint (never `MAP_FIXED`) and
refuses to start if the kernel places it elsewhere. Host sources keep using the
`MEM` pointer. The probe and `host-check` targets are unaffected.

The environment variables are read by `tools/build.py`, so they also apply to
`quick-install.sh`. Changing either switch changes the object cache key: the
first build after a change recompiles every translation unit, and `-O2` takes
longer than `-O1`. Compare `main_cpu_ms` over the same benchmark window, at the
same thermal state, across the four combinations before keeping the defaults.

## Translator candidates: LOCK atomics, fast indirect calls, read-only loads

These change the generated C, so `quick-install.sh` translates the executable again the first time
it runs with a new emitter (the cache in `translate-<sha>/generated` records the emitter identity in
`.emitter-id`). The install log prints one line such as
`LOCK: N compare-and-swap, M global lock; read-only loads: K`; the full counts and the reasons for
any fallback are in `emit_report.json` under `stats`.

| Change | Turn it off for an A/B run |
| --- | --- |
| `LOCK` read-modify-writes and memory `XCHG` as compare-and-swap loops | `MACBETH_EMIT_ARGS=--no-lock-atomics` |
| Inline indirect-call table (16-byte grid) | `MACBETH_EMIT_ARGS=--no-fast-calls` |
| Plain loads from constant addresses in read-only sections | `MACBETH_EMIT_ARGS=--no-readonly-loads` |

Switches combine (`MACBETH_EMIT_ARGS="--no-lock-atomics --no-fast-calls"`); with all three the
generated sources are byte-identical to the previous emitter. `MACBETH_EMIT_ARGS` is part of the
cache identity, so changing it translates again.

The compare-and-swap form is also a correctness change. The global lock only excluded other LOCKed
instructions, so a plain store from another thread between its load and store was lost; and XCHG
with a memory operand, which x86 always locks, was a plain load and store unless Ghidra marked it.
If a game misbehaves only with the new translation, check `--no-lock-atomics` first.

## mtld3d: is a scene CPU-bound, GPU-bound or held by pacing?

The default renderer (mtld3d) prints the same `[metal] frame` / `[perf]` pair every ~2 s, in
`~/Library/Logs/Fallout3/fallout3.log`, `~/Library/Logs/FalloutNV/fnv.log` and so on.
`gpu_ms` there is the GPU busy time per game frame, merged over every command buffer the
process commits (`pp_commit_timed` in `macos/FNVPostProcess.m` wraps `-commit` once). The buffer
mtld3d hands to the present hook alone measured 1.35 ms where the HUD showed 12-28 ms, because
the scene is drawn in other buffers. `gpu_ms=-1` means no sample or `MACBETH_PERF_GPU=0`.
Extra fields: `backend=mtld3d`, `fg_gpu_ms` (GPU time of Frame Gen's own command buffers per
game frame; 0 with Frame Gen off), `d3d_calls` (forwarded D3D9 calls per frame) and, with
`MACBETH_PERF_D3D=1`, `d3d_ms` (time per frame inside those calls, mtld3d's CPU-side work).

Read one stable outdoor window:

| Observation | Meaning | What helps |
| --- | --- | --- |
| `main_cpu_ms` close to `interval_ms` | The game's main thread is busy the whole frame: CPU-bound | Translator/runtime work; a lower render scale does not |
| `main_cpu_ms` well below `interval_ms`, `present_ms` large, HUD GPU time close to the frame time | GPU-bound | Render scale, MetalFX, fewer post effects |
| `main_cpu_ms` well below `interval_ms`, GPU time also low, fps sits on 120/3 = 40 or 60/2 = 30 | The frame is held to a display refresh | Frame-rate limit / VSync settings |
| `d3d_ms` a large share of `main_cpu_ms` | Time goes to D3D9 → Metal translation, not the game's code | The bridge and mtld3d, not the emitter |

Two settings-only checks: drop the render scale to 50 % (unchanged fps means not GPU-bound), and
run with VSync off and the limit Unlocked (a jump above 40 fps means pacing was holding frames).

## GPU cost at high resolution: render scale, upscaler and Frame Gen

Measured on an M3 Pro (3456x2234 panel), Fallout 3 outdoors, Metal HUD:

| Setup | GPU per frame | FPS shown |
|---|---|---|
| 100% render, Apple Frame Gen 2x (Quality · GPU) | 26.8 ms | 49 |
| 75% render, MetalFX Spatial, Frame Gen off | 12.4 ms | 67 |

The scenes differ, so treat the gap as approximate. The causes found in code:

- At 100% the back buffer and the drawable differed by two rows (2170 vs 2168), and that ran a
  full-resolution MetalFX Spatial pass every frame. It now takes the plain copy instead.
- `MTLFXFrameInterpolator` only works from the low-resolution scene when it is coupled to MetalFX
  Temporal (`fg_mfx_ensure_resources`). With Spatial, or at 100%, it interpolates two full-size
  frames plus depth and motion.
- On a panel 2560 pixels wide or more, a first run of Fallout and Oblivion now defaults to 75% with
  MetalFX Temporal (mtld3d) or Spatial. Choosing Apple Frame Gen 2x (Quality · GPU) in the
  options window switches the upscaler to Temporal and a 100% render scale to 75%. Saved settings
  are not changed until the user picks Frame Gen again.
- When CAS sharpening is the last post-process step, it writes into the drawable directly instead
  of to an intermediate texture that is then copied.

To measure these instead of reading the HUD, use the Fallout / Frame Gen matrix in
`tools/bench/README.md` (`run_bench.py --game fallout3 --manual 90`). The open work and its
decision rules are in `docs/HANDOFF-PERFORMANCE-2026-12-05.md`.
