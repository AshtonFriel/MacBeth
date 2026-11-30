# Apple Frame Gen 2× (free native frame generation)

The `Apple Frame Gen 2x (Free)` option in the launcher (`LSFGMode = 3`) uses Apple's own frame
interpolators instead of Windows LSFG. It needs no DLL, no Lossless Scaling purchase, and no extra
download.

On macOS 26 or newer (`macos/FNVAppleFG.m`) two engines are available and chosen automatically:

| | Neural Engine | MetalFX + Media Engine |
|---|---|---|
| API | `VTFrameProcessor` / `VTLowLatencyFrameInterpolationConfiguration` | `VTMotionEstimationSession` + `MTLFXFrameInterpolator` |
| Runs on | ANE — the GPU is left to the game | GPU, fed by the Media Engine |
| Colour | video-range BT.709 4:2:0 (converted on the way in and out) | BGRA, native resolution |
| Size | shipped model shapes only (`1280×720`, `960×540`, `832×624`, `640×480`, `640×360`) | any size |
| Cost | ~2–6 ms per pair on the ANE, almost no GPU | a few ms of GPU per pair |

On macOS 14 and 15 the same option falls back to the previous `VNGenerateOpticalFlowRequest` path in
`macos/FNVLSFG.m`, unchanged.

## Pipeline

An interpolated frame needs the two frames either side of it, so the pipeline runs one frame behind:

```
present N:   show image(N-2, N-1)   →   show real N-1      (2 drawables, as LSFG does)
             meanwhile: capture N, then generate (N-1, N) in the background
present N+1: show image(N-1, N)     →   show real N
```

* The game's command buffer (phase 0) gets the capture blit, a GPU scene-cut statistic and the
  stability blend of the generated image into the drawable. Nothing the engine does is encoded into
  it, so the game's submit thread never waits for interpolation.
* As soon as that command buffer completes, the pair is converted/submitted on a private queue.
  The result is published when the engine finishes and is shown at the next present.
* Output order is always monotonic. A missed image (a scene cut, an engine that is still warming up
  or busy) just shows the real frame that follows, and drops one generated image.

The extra latency is one game frame (33 ms at 30 fps), the same trade LSFG 2× makes with two
drawables.

## Start-up

* The Metal shaders are compiled once on a background queue; until that finishes (seconds on a
  machine that has never compiled them) the option simply presents the real frames, so the game is
  never paused for it.
* The Neural Engine compiles a model for its working size on first use. MetalFX carries the frames
  until the session reports ready, so the first seconds of a session already run at 2x.
* Changing the window size rebuilds the capture ring and, when the Neural Engine's working size
  changes with it, its session; within one working size the session is kept, so the usual resize
  costs one interval.

## Stability blend

VideoToolbox's images lose sharpness where nothing moved (4:2:0 and the network's own smoothing) and
MetalFX's images are close but not exact. `fg_weight` measures, at half resolution, how much the
captures differ around each pixel compared with how much contrast there is around it, and
`fg_blend_bgra` / `fg_blend_yuv` mix the captures' own values in that share (1.0 where the picture is
static). Static HUD, text and the Pip-Boy therefore come back exactly as the game drew them, and only
the moving part of the picture is the generated one.

`FNV_APPLE_FG_BLEND=0` turns the blend off for the MetalFX path (its image is drawn as-is), which is
only useful when comparing quality.

## Engine selection

* The Neural Engine is preferred while the frame is at most 2.07 MP (1080p), because it leaves the
  GPU to the game. Above that MetalFX is preferred: the ANE's input is 1280×720, and enlarging that
  to 1440p or 4K is visibly softer than MetalFX at native size.
* MetalFX carries the first seconds, while the ANE model compiles for the frame size.
* If the ANE's measured call time stays above 85 % of the frame interval, MetalFX takes over for
  30 s and the ANE is tried again afterwards.
* Scene cuts (a running mean/variance of the frame's luma change, from MetalGoose) are not
  interpolated: the next present shows the real frame instead.
* If neither engine exists (macOS < 26), the option uses the Vision path.

## Environment overrides

| Variable | Meaning |
|---|---|
| `FNV_APPLE_FG_ENGINE=auto` | default: Neural Engine, then MetalFX |
| `FNV_APPLE_FG_ENGINE=ane` | Neural Engine first, MetalFX while it builds |
| `FNV_APPLE_FG_ENGINE=metalfx` | MetalFX only; no ANE session is built |
| `FNV_APPLE_FG_ENGINE=vision` | disable the native engines, use the Vision path |
| `FNV_APPLE_FG_BLEND=0` | no stability blend on the MetalFX path |
| `FNV_APPLE_FG_DEBUG=1` | engine events and skipped captures on stderr |

## Tests

`python3 tests/apple_fg_test.py` compiles the engine with `tests/apple_fg_test.m` and runs it on
synthetic frames for both backends:

* a static picture must come back from the captures unchanged (the blend's promise);
* a moving picture must be closer to the true in-between frame than a plain 50/50 mix of the
  captures (PSNR);
* changing the frame size mid-stream must not stop generation;
* the MetalFX path is repeated without the blend.

It also builds `tests/apple_fg_present_hook_test.m` against the real `macos/FNVPostProcess.m` and
drives the `mtld3d` present hook (phase 0 → phase 1) on a `CAMetalLayer` for both backends, which is
what checks the return codes the presenter relies on.

## Model shapes

Measured on an M1 with macOS 27 for the shipped shapes: 640×360 1.8 ms, 960×540 3.8 ms, 832×624
3.8 ms, 1280×720 6.2 ms. Anything else either refuses the call at once (`-19730`, "Processor is not
initialized") or spends several seconds compiling a model that then fails; 1920×1080 (the
interpolator's "slower, closer" mode) takes ~350 ms on that machine, so it is not used.
