# Handoff: performance work on `claude/pensive-wright-27wzpr`

Date: 2026-12-05 · Repository: `AshtonFriel/MacBeth` (fork of `pedroh77/MacBeth`) · Branch: `claude/pensive-wright-27wzpr` · Base: `c8760eb`

Status:
- **The branch builds and runs on macOS as of `5835f83`** (user's M3 Pro, `quick-install.sh`, Fallout 3). The work itself was done in a Linux container without the macOS SDK, so the commit after that (GPU timing through a `-commit` wrapper) is again only read through until the next build.
- **Measurements so far are three Metal HUD screenshots** from the user's M3 Pro (3456x2234 panel, macOS 27.2, Fallout 3 outdoors). They show the game is GPU-bound at the settings used, and that Apple Frame Gen 2x (Quality · GPU) costs more than it gives on that machine.
- **First benchmark run** (native, Frame Gen off): 57.7 fps under the 60 limit, main-thread CPU 10.4 ms. Its `gpu_ms` of 1.35 ms showed the present-hook buffer does not hold the scene; fixed in the following commit. The scene was not confirmed as outdoors and the series was interrupted in the cooldown.
- **Next action is the full benchmark run on the Mac** (section 5). Its table decides which of the next steps in section 6 comes first.

This document is self-contained for another agent or for the person with the Mac.

## 1. What was done

| Commit | Area | Change |
|---|---|---|
| `38278f9` | Build | Generated code uses a fixed guest memory base (`RT_FIXED_MEM`, `0x300000000000`); `--opt-level O1\|O2\|O3\|Os` (default O2). Off switches: `MACBETH_NO_FIXED_MEM=1`, `MACBETH_OPT_LEVEL`. |
| `56b648c` | Translator (`tools/translate/emit.py`) | x86 `LOCK` instructions become compare-and-swap loops instead of one global lock; indirect calls look up a 16-byte-grid table inline (`RT_CALLI`); loads from read-only PE sections skip the ordered-load path. Off switches via `MACBETH_EMIT_ARGS`: `--no-lock-atomics`, `--no-fast-calls`, `--no-readonly-loads`. |
| `fac6834` | mtld3d bridge | `[metal] frame` / `[perf]` lines every ~2 s on the default renderer: interval, worst interval, main-thread CPU, present time, draws, thermal state. `MACBETH_PERF_D3D=1` adds time inside D3D9 calls. |
| `0764598` | Post-process | At 100% render scale the back buffer and drawable differed by two rows (2170 vs 2168), which ran a full-resolution MetalFX Spatial pass every frame. It now takes the plain copy. |
| `fc51804` | Launchers, post-process | First run on a panel 2560 px wide or more defaults to 75% + MetalFX Temporal (Fallout, Oblivion). Choosing Apple Frame Gen 2x (Quality · GPU) switches the upscaler to Temporal and a 100% scale to 75% (all three launchers). CAS sharpening, when it is the last step, renders into the drawable directly. |
| `47dddb5` | mtld3d bridge, post-process, Frame Gen | `gpu_ms` in the `[perf]` line is now real (GPU time of the command buffer handed to the present hook), and `fg_gpu_ms` reports Frame Gen's own GPU time per presented frame. |
| `5835f83` | Benchmark, docs | `tools/bench/run_bench.py`: `--game`, a Frame Gen field in configs, `--manual` scenes, `fg_gpu_ms` in the table. `tests/bench_parse_test.py`. This handoff. |
| following commit | GPU timing, benchmark | `gpu_ms` now merges the GPU intervals of every command buffer (wrapper on `-commit`, off with `MACBETH_PERF_GPU=0`). `run_bench.py` announces cooldowns, keeps finished runs on Ctrl-C, prints draws and flags menu scenes. |

## 2. Files changed

| File | Change |
|---|---|
| `macos/FNVGuestMemory.h`, `upstream/recomp/host/host.c`, `tools/build.py` | Fixed guest base, optimization level, Info.plist keys `FNVOptimizationLevel` / `FNVGuestFixedMem`. |
| `upstream/recomp/rt.h`, `upstream/recomp/rt_dispatch.c` | `RT_ALD`, `RT_ACAS`, `RT_CALLI`, `rt_fast_tab`. |
| `tools/translate/emit.py`, `quick-install.sh` | LOCK planner, read-only loads, fast calls, `--exe`; the generated-code cache is keyed on the emitter and `MACBETH_EMIT_ARGS`. |
| `upstream/recomp/host/d3d9_mtld3d.c`, `upstream/recomp/host/d3d9_metal.m` | `[perf]` reporting for mtld3d; thermal state helper. |
| `macos/FNVPostProcess.m`, `macos/FNVPostProcess.h` | MetalFX Spatial only below ~98% size; `pp_cas_into`; `fnv_perf_track_gpu` / `fnv_perf_take_gpu`. |
| `macos/FNVAppleFG.m` | `fg_track_gpu` on the four Frame Gen command buffers. |
| `macos/OptionsFallout.m`, `macos/OptionsOblivion.m`, `macos/OptionsSkyrim.m` | High-resolution first-run defaults; `lsfgChanged:`. |
| `tools/bench/run_bench.py`, `tools/bench/README.md`, `tests/bench_parse_test.py`, `tests/emit_lock_atomics_test.py`, `.github/workflows/game-host.yml` | Benchmark and tests. |
| `docs/PERFORMANCE-INVESTIGATION.md`, `tools/translate/README.md` | Switches, decision tables, measurements. |

## 3. Checks

Run (Linux container):
- `tests/emit_lock_atomics_test.py`: synthetic P-code for `LOCK ADD`, `XADD`, `CMPXCHG`, `XCHG`, constant loads and indirect calls; compiled harness with 8 threads x 200k iterations passes. With the planner disabled the `XCHG` token check fails, so the previous `XCHG` translation was not atomic.
- With `--no-lock-atomics --no-fast-calls --no-readonly-loads`, emitter output is byte-identical to the emitter before `56b648c`.
- `tests/emit_msvc_traps_test.py`, `tests/tickfix_discover_test.py` (the latter with a `mach_time.h` shim), `tests/bench_parse_test.py` pass.

On the Mac:
- `quick-install.sh` completed on `5835f83` and Fallout 3 ran a 90 s benchmark run from that build. That covers compiling all Objective-C changes up to that commit and running the translator changes on real game code for one session. No crash was reported; nothing more than that was checked.

Not run:
- The `-commit` wrapper commit has not been compiled on macOS.
- No A/B of any single change (translator switches, fixed base, optimization level) on real hardware.
- `tests/script_ext_test.py` fails to link on Linux (`host_path`), and `sync_shims`, `tls_slots`, `virtual_alloc` need `xcrun` or a git commit; all four were failing before this branch.
- The user's three screenshots came from builds whose commit is not known. The third still showed MetalFX Spatial with Frame Gen, so it either predates `fc51804` or Frame Gen was not re-selected in the launcher.

## 4. Measurements (Metal HUD, M3 Pro, Fallout 3 outdoors; scenes differ, treat gaps as approximate)

| Setup | FPS | GPU ms | Frame interval ms | Draws | Note |
|---|---|---|---|---|---|
| 100%, Frame Gen 2x Quality · GPU | 49.0 | 26.8 | 20.4 | 2091 | MetalFX Spatial ran 3456x2170 -> 3456x2168 (fixed in `0764598`) |
| 75% Spatial, Frame Gen off | 67.0 | 12.4 | 14.9 | 1770 | Best of the three |
| 75% Spatial, Frame Gen 2x Quality · GPU | 28.5 | 28.2 | 35.1 | 2617 | Interpolator delta 40.9 ms; uneven frame-interval graph |

Findings from code:
- `MTLFXFrameInterpolator` gets the low-resolution scene only when a MetalFX Temporal scaler is coupled (`fg_mfx_ensure_resources` in `macos/FNVAppleFG.m`; the scaler comes from `tinfo.scaler` in `macos/FNVPostProcess.m`). With Spatial or at 100% it interpolates output-size frames, and the ring, scene-colour and depth captures are output-size too.
- The post-process hook itself is now one pass in the common case. The 23-25 passes the HUD reports are the game's own rendering.

Settings recommended to the user meanwhile: 75%, MetalFX Temporal (Spatial + FXAA if it smears), sharpness Light, Frame Gen off, 60 fps limit, VSync on.

## 5. Next action: benchmark on the Mac

Rebuild from this branch, then run the matrix in `tools/bench/README.md`, section "Fallout / Oblivion and Frame Gen":

```sh
python3 tools/bench/run_bench.py --game fallout3 \
  --app "$HOME/Applications/Fallout 3.app/Contents/MacOS/Fallout3" \
  --manual 90 --cooldown 30 --keep-order --out /tmp/fo3-bench \
  --config native:100:bilinear:0 \
  --config spatial75:75:metalfx:0 \
  --config temporal75:75:temporal:0 \
  --config temporal75-fgq:75:temporal:0:quality \
  --config spatial75-fgq:75:metalfx:0:quality \
  --config temporal75-fgp:75:temporal:0:perf
```

Each run opens the game for 90 s: load the same outdoor save and stand still; the last 30 s are measured. Send back the printed table or `/tmp/fo3-bench/summary.csv`.

Things to confirm:
- `run.log` has a `[mtld3d-pp] GPU timing on every <class> commit` line.
- `gpu` is in the region of the Metal HUD's GPU figure (10-28 ms outdoors) and `fg_gpu` is above 0 only with Frame Gen on.
- `draws` is around 1,700-2,600 in every run; a run flagged as a menu has to be repeated.

`fps` in the table is the game's own frame rate. Frame Gen shows twice as many frames.

## 6. Next steps, by what the table shows

| Result | Next change |
|---|---|
| `temporal75-fgq` fps is well below `temporal75` (near half) | Frame Gen safety fallback: when the game's frame rate with Frame Gen falls well below what it reaches without it, drop from Quality · GPU to the Neural Engine mode, or off, and log it. In `fnv_mtld3d_present_hook` / `fnv_apple_fg_present_with_scene`. |
| `spatial75-fgq` `fg_gpu` is far above `temporal75-fgq` | Stop interpolating at output size with Spatial: capture ring, scene colour and depth at render size and upscale after interpolation. |
| `worst` far above `max_int` while `gpu_ms` is low | Hitches on the game thread. Use `MACBETH_PERF_D3D=1` to see whether they sit inside D3D9 calls (shader or texture creation in mtld3d) or in game code (streaming). |
| `cpu_ms` close to `1000 / fps` without Frame Gen | CPU-bound. A/B the translator: `MACBETH_OPT_LEVEL=O3`, `MACBETH_NO_FIXED_MEM=1`, `MACBETH_EMIT_ARGS="--no-lock-atomics"` and so on, same scene. Then SSE as NEON vector types, profile-guided optimization, a slimmer guest calling convention. |
| `temporal75` at or above the 60 fps limit with headroom | Nothing more is needed for this machine at these settings; raise the scale to 85% and repeat. |

Also open:
- No scripted outdoor Fallout scene exists, so the manual scene is the only option and is less repeatable. A `load <save>` or `coc <cell>` input-script command would fix that.
- Skyrim's first-run upscaler default was left at Spatial; only its render scale already defaulted to 75%.
