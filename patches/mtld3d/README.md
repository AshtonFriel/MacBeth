# mtld3d Native macOS Patch Series

Base: `athei/mtld3d` PR #1276 (`feat/native-d3d`, commit `da3caadedf820f0286e3480a8bf37952f41b3e38`).

## Patches

1. `0001-config-add-shaderCache.dir-to-relocate-disk-shader-c.patch`:
   Adds `shaderCache.dir` to `Mtld3dConfig` so the disk shader cache (`mtld3d_shaders.bin`) can be placed in `~/Library/Caches/...` instead of inside the signed macOS `.app/Contents/MacOS/` bundle.
2. `0002-metal-guard-setMathMode-for-macOS-14-Sonoma-compatib.patch`:
   Guards `MTLCompileOptions::setMathMode:` (macOS 15+) behind `respondsToSelector:` with a fallback to `setFastMathEnabled:` so the dylib runs on macOS 14 Sonoma.
3. `0003-metal-add-optional-C-present-hook-and-seed-screen_pi.patch`:
   Exports `mtld3d_set_present_hook` for host-side post-processing (SMAA/FXAA, MetalFX Spatial, LSFG 3.1 dual-drawable phase 0/1) with zero overhead when declined, and seeds `att.set_screen_pixels()` in `finish_attach` so `sync_drawable_size` caps drawables to the physical panel size on the first present even with `color.hdr.enable=false`.

## Rebuilding

```sh
git clone https://github.com/athei/mtld3d.git
cd mtld3d
git fetch origin pull/1276/head:feat/native-d3d
git checkout -b feat/native-d3d-port feat/native-d3d
git am /path/to/Fallout-ElderScrolls-macOS-Port/patches/mtld3d/*.patch
# The workspace pins MACOSX_DEPLOYMENT_TARGET=26.0 for Wine; override it so the
# native dylib runs on the port's macOS 14 floor.
MACOSX_DEPLOYMENT_TARGET=14.0 make native-d3d
MACOSX_DEPLOYMENT_TARGET=14.0 make test-native-d3d
vtool -show-build windows/target/native/aarch64-apple-darwin/release/libd3d9.dylib | grep minos
```
