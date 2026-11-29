# Windows Launcher Presets — Fallout 3 / FNV, Skyrim (2011 / LE) & Oblivion

Reference extracted from the official Windows launchers:
- **Fallout 3 / Fallout: New Vegas** (`fallout/{low,medium,high,ultra}/`)
- **The Elder Scrolls V: Skyrim (2011 / LE)** (`skyrim/{low,medium,high,ultra}/`, captured via Wine)
- **The Elder Scrolls IV: Oblivion** (`OblivionLauncher.exe` Options dialog, captured via Boosteroid)

---

# 1. Fallout 3 / Fallout: New Vegas (`FalloutLauncher.exe`)

## General UI Rules
- All dropdowns under **Advanced** use the 3-level scale: `Low`, `Medium`, `High`.
- All sliders are at their **minimum** value on `Low` and their **maximum** value on `Ultra`, **except `Object Fade`**, whose minimum is `1` (`Low` sets it to `2`).
- Under **Water**, `Reflection Quality`, `Soft Reflections`, `Full Scene Reflections`, and `Full Detail Reflections` are disabled when `Water Reflections` is unchecked.
- Under **Shadows**, `Shadow Quality`, `Shadow Filtering`, `Max Interior Shadows`, and `Max Exterior Shadows` are disabled when `Enable Shadows` is unchecked.

## Main Options Window

| Setting | Control / Options | INI Key (`FalloutPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Antialiasing | Dropdown (`Off`, `2`, `4`, `8 Samples`) | `iMultiSample` | Off (`0`) | Off (`0`) | 4 Samples (`4`) | 4 Samples (`4`) |
| Anisotropic Filtering | Dropdown (`Off`, `2`, `4`, `8`, `15 Samples`) | `iMaxAnisotropy` | Off (`0`) | Off (`0`) | 8 Samples (`8`) | 15 Samples (`15`) |
| Screen Effects | Radio (`None`, `Bloom`, `HDR`) | `bDoHighDynamicRange` / `bUseBlurShader` | None | HDR | HDR | HDR |
| Windowed | Checkbox | `bFull Screen` (inverted) | Off | Off | Off | Off |
| Vertical Sync | Checkbox | `iPresentInterval` | On | On | On | On |

## Advanced → Detail

| Setting | Control / Range | INI Key (`FalloutPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Texture Quality | Dropdown (`Low` / `Medium` / `High`) | `iTexMipMapSkip` (`2` / `1` / `0`) | Medium (`1`) | High (`0`) | High (`0`) | High (`0`) |
| Radial Blur Quality | Dropdown (`Low` / `Medium` / `High`) | `iRadialBlurLevel` (`0` / `1` / `2`) | Low (`0`) | Low (`0`) | Medium (`1`) | High (`2`) |
| Depth of Field | Checkbox | `bDoDepthOfField` | Off (`0`) | Off (`0`) | On (`1`) | On (`1`) |
| Transparency Multisampling | Checkbox | `bTransparencyMultisampling` | Off (`0`) | Off (`0`) | On (`1`) | On (`1`) |
| Decal Cap | Slider (`2`–`10`) | `iMaxDecalsPerFrame` | `2` | `5` | `10` | `10` |

## Advanced → Water

| Setting | Control / Range | INI Key (`FalloutPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Water Refractions | Checkbox | `bUseWaterRefractions` | Off (`0`) | On (`1`) | On (`1`) | On (`1`) |
| Water Reflections | Checkbox | `bUseWaterReflections` | Off (`0`) | On (`1`) | On (`1`) | On (`1`) |
| Reflection Quality | Dropdown (`Low` / `Medium` / `High`) | `iWaterReflectWidth` / `Height` (`256` / `512` / `1024`) | Low *(disabled)* | Medium (`512`) | Medium (`512`) | High (`1024`) |
| Soft Reflections | Checkbox | `bUseWaterReflectionBlur` / `iWaterBlurAmount` | Off *(disabled)* | Off (`0`) | On (`1`) | On (`1`) |
| Full Scene Reflections | Checkbox | `bAutoWaterSilhouetteReflections` *(inverted: `0`=On, `1`=Off)* | Off *(disabled)* | Off (`1`) | Off (`1`) | On (`0`) |
| Full Detail Reflections | Checkbox | `bForceHighDetailReflections` | Off *(disabled)* | Off (`0`) | Off (`0`) | On (`1`) |
| Water Displacement | Checkbox | `bUseWaterDisplacements` | Off (`0`) | On (`1`) | On (`1`) | On (`1`) |
| Depth Fog | Checkbox | `bUseWaterDepth` | Off (`0`) | On (`1`) | On (`1`) | On (`1`) |
| Water Multisampling | Dropdown (`Low` / `Medium` / `High`) | `iWaterMultisamples` (`1` / `2` / `4`) | Low (`1`) | Low (`1`) | High (`4`) | High (`4`) |

## Advanced → Shadows

| Setting | Control / Range | INI Key (`FalloutPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Enable Shadows | Checkbox | `bDrawShadows` | Off (`0`) | On (`1`) | On (`1`) | On (`1`) |
| Shadow Quality | Dropdown (`Low` / `Medium` / `High`) | `iShadowMapResolution` (`256` / `512` / `1024`) | Low *(disabled)* | Low (`256`) | Medium (`512`) | High (`1024`) |
| Shadow Filtering | Dropdown (`Low` / `Medium` / `High`) | `iShadowFilter` (`0` / `1` / `2`) | Low *(disabled)* | Medium (`1`) | High (`2`) | High (`2`) |
| Max Interior Shadows | Slider (`2`–`6`) | `iActorShadowCountInt` | `2` *(disabled)* | `4` | `4` | `6` |
| Max Exterior Shadows | Slider (`2`–`6`) | `iActorShadowCountExt` | `2` *(disabled)* | `2` | `2` | `6` |

## Advanced → View Distance

| Setting | Range | INI Key & Scale (`FalloutPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Object Fade | `1`–`15` | `fLODFadeOutMultObjects` (`×1`) | `2` | `2` | `7` | `15` |
| Actor Fade | `2`–`15` | `fLODFadeOutMultActors` (`×1`) | `2` | `2` | `6` | `15` |
| Grass Fade | `0`–`7` | `fGrassStartFadeDistance` (`×1000`) | `0` | `3` | `5` | `7` |
| Specularity Fade | `2`–`15` | `fSpecularLODStartFade` (`×100`) | `2` | `5` | `10` | `15` |
| Light Fade | `2`–`35` | `fLightLODStartFade` (`×100`) | `2` | `10` | `25` | `35` |
| Item Fade | `1`–`15` | `fLODFadeOutMultItems` (`×1`) | `1` | `3` | `4` | `15` |
| Shadow Fade | `1`–`10` | `fShadowLODStartFade` (`×100`) | `1` | `2` | `4` | `10` |

> **Note on fractional INI values:** Bethesda's underlying preset INIs store `.5` / `460` values for a few sliders (e.g. `2.5` for Low/Medium Object Fade and Medium Actor Fade, `3.5` / `4.5` for Medium/High Item Fade, `7.5` for High Object Fade, and `460.0` for High Shadow Fade), which the Windows launcher truncates to integers in its numeric boxes.

## Advanced → Distant LOD

| Setting | Range | INI Key & Scale (`FalloutPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Tree LOD Fade | `0`–`40` | `fTreeLoadDistance` (`×1000`) | `0` | `25` | `26` | `40` |
| Object LOD Fade | `25`–`50` | `fBlockLoadDistanceLow` (`×1000`) | `25` | `50` | `50` | `50` |
| Land Quality | `75`–`150` | `fSplitDistanceMult` (`÷100`) | `75` | `100` | `100` | `150` |

## Comparison Against Current macOS Port (`macos/OptionsFallout.m`)
- **Preset discrepancies:**
  1. **Medium → Anisotropic Filtering (`iMaxAnisotropy`):** Windows uses **`Off` (`0`)**, whereas `OptionsFallout.m` sets **`2`**.
  2. **Ultra → Specularity Fade (`fSpecularLODStartFade`):** Windows uses **`15` (`1500.0000`)**, whereas `OptionsFallout.m` sets **`2000.0000`**.
  3. **MSAA (`iMultiSample`, `iWaterMultisamples`, `bTransparencyMultisampling`):** Currently forced to `0` because the port uses post-process SMAA/FXAA instead of hardware D3D9 MSAA.
- **Missing `Advanced...` UI controls:**
  - **Detail:** `Radial Blur Quality`, `Decal Cap`, standalone `Depth of Field`, `Transparency Multisampling`
  - **Water:** `Water Refractions`, `Water Reflections`, `Reflection Quality`, `Soft Reflections`, `Full Scene Reflections`, `Full Detail Reflections`, `Water Displacement`, `Depth Fog`, `Water Multisampling`
  - **Shadows:** `Enable Shadows`, `Shadow Quality`, `Shadow Filtering`, `Max Interior Shadows`, `Max Exterior Shadows`
  - **View Distance:** All 7 sliders
  - **Distant LOD:** All 3 sliders

---

# 2. The Elder Scrolls V: Skyrim (2011 / LE) (`SkyrimLauncher.exe`)

## General UI Rules
- Unlike Fallout 3 / FNV (5 Advanced tabs), Skyrim's **Advanced** dialog has **2 tabs**: `Detail` and `View Distance`.
- Dropdowns use `Low` / `Medium` / `High`, except those that reach `Ultra` in the Ultra preset (`Shadow Detail`, `Decal Quantity`, and `Distant Object Detail`), which also include `Ultra` (and `Decal Quantity` starts at `None` on Low).
- All sliders are at their **minimum** value on `Low` and their **maximum** value on `Ultra`, **except `Object Fade`**, whose minimum is `1` (`Low` sets it to `2`).

## Main Options Window

| Setting | Control / Options | INI Key (`SkyrimPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Antialiasing | Dropdown (`Off`, `2`, `4`, `8 Samples`) | `iMultiSample` | Off (`0`) | 4 Samples (`4`) | 4 Samples (`4`) | 4 Samples (`4`) |
| Anisotropic Filtering | Dropdown (`Off`, `2`, `4`, `8`, `16 Samples`) | `iMaxAnisotropy` | Off (`0`) | Off (`0`) | 8 Samples (`8`) | 16 Samples (`16`) |
| Windowed Mode | Checkbox | `bFull Screen` (inverted) | User choice | User choice | User choice | User choice |

## Advanced → Detail

| Setting | Control / Options | INI Key (`SkyrimPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Texture Quality | Dropdown (`Low` / `Medium` / `High`) | `iTexMipMapSkip` (`2` / `1` / `0`) | Medium (`1`) | High (`0`) | High (`0`) | High (`0`) |
| Radial Blur Quality | Dropdown (`Low` / `Medium` / `High`) | `iRadialBlurLevel` (`0` / `1` / `2`) | Low (`0`) | Low (`0`) | Medium (`1`) | High (`2`) |
| Shadow Detail | Dropdown (`Low` / `Medium` / `High` / `Ultra`) | `iShadowMapResolution`, `fShadowDistance`, `iBlurDeferredShadowMask` | Low | Medium | High | Ultra |
| Decal Quantity | Dropdown (`None` / `Medium` / `High` / `Ultra`) | `bDecals`, `bSkinnedDecals`, `uMaxDecals`, `iMaxDecalsPerFrame` | None | Medium | High | Ultra |
| FXAA | Checkbox | `bFXAAEnabled` | Off (`0`) | On (`1`) | Off (`0`) | Off (`0`) |
| Water — Reflect Land | Checkbox | `bReflectLODLand` | Off (`0`) | On (`1`) | On (`1`) | On (`1`) |
| Water — Reflect Trees | Checkbox | `bReflectLODTrees` | Off (`0`) | Off (`0`) | On (`1`) | On (`1`) |
| Water — Reflect Objects | Checkbox | `bReflectLODObjects` | Off (`0`) | Off (`0`) | On (`1`) | On (`1`) |
| Water — Reflect Sky | Checkbox | `bReflectSky` | On (`1`) | Off (`0`) | Off (`0`) | On (`1`) |

## Advanced → View Distance

| Setting | Range / Options | INI Key & Scale (`SkyrimPrefs.ini`) | Low | Medium | High | Ultra |
|---|---|---|---|---|---|---|
| Object Fade | Slider (`1`–`15`) | `fLODFadeOutMultObjects` (`×1`) | `2` | `2` | `7` | `15` |
| Actor Fade | Slider (`2`–`15`) | `fLODFadeOutMultActors` (`×1`) | `2` | `3` | `6` | `15` |
| Grass Fade | Slider (`0`–`7`) | `fGrassStartFadeDistance` (`×1000`) | `0` | `3` | `5` | `7` |
| Specularity Fade | Slider (`2`–`20`) | `fSpecularLODStartFade` (`×100`) | `2` | `5` | `10` | `20` |
| Light Fade | Slider (`2`–`35`) | `fLightLODStartFade` (`×100`) | `2` | `10` | `25` | `35` |
| Item Fade | Slider (`1`–`15`) | `fLODFadeOutMultItems` (`×1`) | `1` | `3` | `4` | `15` |
| Distant Object Detail | Dropdown (`Low` / `Medium` / `High` / `Ultra`) | `fTreeLoadDistance`, `fBlockMaximumDistance`, `fBlockLevel1Distance`, `fBlockLevel0Distance`, `fSplitDistanceMult` | Low | Medium | High | Ultra |
| Object Detail Fade | Checkbox | `fMeshLODLevel2FadeDist`, `fMeshLODLevel1FadeDist` | On (`1`) | On (`1`) | Off (`0`) | Off (`0`) |

## Comparison Against Current macOS Port (`macos/OptionsSkyrim.m`)
- **Preset discrepancies:**
  1. **Texture Quality (`iTexMipMapSkip`):** Windows sets Low=`Medium (1)` and Medium=`High (0)`; `OptionsSkyrim.m` sets Low=`Low (2)` and Medium=`Medium (1)`.
  2. **Medium → Anisotropic Filtering (`iMaxAnisotropy`):** Windows uses **`Off` (`0`)**, whereas `OptionsSkyrim.m` sets **`4`**.
  3. **Water Reflections:** Windows Low enables `Reflect Sky` (`0,0,0,1`) and High enables `Land + Trees + Objects` (`1,1,1,0`); `OptionsSkyrim.m` sets Low=`Off` (`0,0,0,0`) and High=`Land + Trees` (`1,1,0,0`).
  4. **View Distance sliders (Low / Medium / High):** `OptionsSkyrim.m` uses significantly higher values than the Windows presets (`Objects`/`Actors`/`Items`/`Grass`: Low `3.5/4/2.5/2000` vs Windows `2/2/1/0`; Medium `5/6/4/3500` vs `2/3/3/3000`; High `9/9/7/5000` vs `7/6/4/5000`). Ultra matches (`15/15/15/7000`).
  5. **Medium → FXAA:** Windows enables `FXAA` on Medium (and `4 Samples` AA on Medium/High/Ultra).
- **Missing `Advanced...` UI controls & INI keys:**
  - **Detail:** `Radial Blur Quality`, `Decal Quantity`, vanilla `FXAA` checkbox, and individual `Water` checkboxes (`Reflect Land`, `Reflect Trees`, `Reflect Objects`, `Reflect Sky`).
  - **View Distance:** All 6 sliders (`Object Fade`, `Actor Fade`, `Grass Fade`, `Specularity Fade`, `Light Fade`, `Item Fade`), `Distant Object Detail` dropdown (`Low`/`Medium`/`High`/`Ultra`), and `Object Detail Fade` checkbox.

---

# 3. The Elder Scrolls IV: Oblivion (`OblivionLauncher.exe`)

## General UI Rules
- Unlike Fallout 3 / FNV (5 Advanced tabs) and Skyrim (2 Advanced tabs), Oblivion's **Options** dialog is a **single window** with **no `Advanced...` button**. Detailed quality sliders (Textures, Shadows, Water, View Distances, Grass) live inside the game itself under **Options → Video**.
- The launcher provides **5 Video Quality Presets** (`Very Low`, `Low`, `Medium`, `High`, `Ultra High`) plus `Reset to Defaults`.
- **Screen Effects** (`None`, `Bloom`, `HDR`) are mutually exclusive radio buttons.
- Under **Distant Rendering**, `Distant Buildings` and `Distant Trees` are **disabled** (grayed out) whenever `Distant Landscape` is unchecked.

## Main Options Window (Extracted from `OblivionLauncher.exe`)

| Setting | Control / Options | INI Key (`Oblivion.ini`) | Very Low | Low | Medium | High | Ultra High |
|---|---|---|---|---|---|---|---|
| Resolution *(internal table)* | Dropdown | `[Display] iSize W` × `iSize H` | `640×480` | `640×480` | `640×480` *(UI sets `1024×768`)* | `1024×768` | `1024×768` |
| Antialiasing | Dropdown (`None`, `2`, `4`, `6`, `8 Samples`) | `[Display] iMultiSample` | None (`0`) | None (`0`) | None (`0`) | None (`0`) | None (`0`) |
| Mode | Radio (`Windowed`, `Fullscreen`) | `[Display] bFull Screen` | Fullscreen (`1`) | Fullscreen (`1`) | Fullscreen (`1`) | Fullscreen (`1`) | Fullscreen (`1`) |
| V. Sync | Checkbox | `[Display] iPresentInterval` | On (`1`) | On (`1`) | On (`1`) | On (`1`) | On (`1`) |
| Screen Effects | Radio (`None`, `Bloom`, `HDR`) | `[BlurShaderHDR] bDoHighDynamicRange`, `[BlurShader] bUseBlurShader` | `0` / `0` | `0` / `0` | `0` / `1` | `1` / `1` *(UI sets `1` / `0`)* | `1` / `0` |
| Distant Landscape | Checkbox | `[LOD] bDisplayLODLand` | Off (`0`) | Off (`0`) | On (`1`) | On (`1`) | On (`1`) |
| Distant Buildings | Checkbox *(requires Distant Landscape)* | `[LOD] bDisplayLODBuildings` | Off (`0`) | Off (`0`) | On (`1`) | On (`1`) | On (`1`) |
| Distant Trees | Checkbox *(requires Distant Landscape)* | `[LOD] bDisplayLODTrees` | Off (`0`) | Off (`0`) | Off (`0`) | On (`1`) | On (`1`) |

> **Notes on UI overrides:**
> - In the `OblivionLauncher.exe` `.data` preset table (`0x416180`, stride `0x1b0`, 36 entries × 5 tiers), the raw `High` entry sets both `bDoHighDynamicRange=1` and `bUseBlurShader=1`, whereas selecting `High` in the launcher UI selects the `HDR` radio button and clicking `OK` writes `bDoHighDynamicRange=1` and `bUseBlurShader=0`. Likewise, `OblivionLauncher.exe` clamps or updates `iSize W`/`H` to the selected adapter resolution in the UI.

## Background Quality Preset INI Keys (`Oblivion.ini`, Extracted from `OblivionLauncher.exe`)

| INI Section *(in `OblivionLauncher.exe`)* | Runtime Section *(read by `Oblivion.exe`)* | INI Key | Very Low | Low | Medium | High | Ultra High |
|---|---|---|---|---|---|---|---|
| `[Display]` | `[Display]` | `fSpecularLOD1` | `250.0` | `250.0` | `500.0` | `750.0` | `1000.0` |
| `[Display]` | `[Display]` | `fSpecularLOD2` | `550.0` | `550.0` | `800.0` | `1050.0` | `1300.0` |
| `[Display]` | `[Display]` | `iShadowFilter` | `0` | `0` | `1` | `2` | `2` |
| `[Display]` | `[Display]` | `iActorShadowCountExt` | `0` | `0` | `1` | `2` | `3` |
| `[Display]` | `[Display]` | `iActorShadowCountInt` | `0` | `0` | `2` | `4` | `5` |
| `[Display]` | `[Display]` | `bActorSelfShadowing` | `0` | `0` | `0` | `0` | `0` |
| `[Display]` | `[Display]` | `bShadowsOnGrass` | `0` | `0` | `0` | `0` | `0` |
| `[Display]` | `[Display]` | `bDoCanopyShadowPass` | `0` | `0` | `0` | `0` | `1` |
| `[LOD]` | `[LOD]` | `fLODMultTrees` | `0.2` | `0.2` | `0.5` | `1.3` | `1.8` |
| `[LOD]` | `[LOD]` | `fLODMultActors` | `2.0` | `2.0` | `5.0` | `7.0` | `10.0` |
| `[LOD]` | `[LOD]` | `fLODMultItems` | `2.0` | `2.0` | `5.0` | `7.0` | `10.0` |
| `[LOD]` | `[LOD]` | `fLODMultObjects` | `2.0` | `2.0` | `5.0` | `7.0` | `10.0` |
| `[Water]` | `[Water]` | `bUseWaterReflections` | `0` | `0` | `0` | `1` | `1` |
| `[Water]` | `[Water]` | `bUseWaterDisplacements` | `0` | `0` | `0` | `1` | `1` |
| `[Water]` | `[Water]` | `bUseWaterHiRes` | `0` | `0` | `0` | `0` | `1` |
| `[Display]` | `[Display]` | `bDynamicWindowReflections` | `0` | `0` | `0` | `1` | `1` |
| `[Display]` | `[Display]` | `iTexMipMapSkip` | `2` | `2` | `1` | `0` | `0` |
| `[Display]` | **`[Grass]`** | `fGrassStartFadeDistance` | `0.0` | `0.0` | `0.0` | `3000.0` | `6000.0` |
| `[Display]` | **`[Grass]`** | `fGrassEndDistance` | `0.0` | `0.0` | `0.0` | `4000.0` | `7000.0` |
| `[Display]` | `[Display]` | `bDecalsOnSkinnedGeometry` | `0` | `0` | `0` | `1` | `1` |
| `[Display]` | `[Display]` | `fDecalLifetime` | `0.0` | `0.0` | `10.0` | `10.0` | `10.0` |
| `[Display]` | `[Display]` | `bFullBrightLighting` | `1` | `0` | `0` | `0` | `0` |
| `[Display]` | `[Display]` | `iMaxLandscapeTextures` | `1` | `0` | `0` | `0` | `0` |
| `[Display]` | **`[LOD]`** | `bLODPopActors` | `1` | `0` | `0` | `0` | `0` |
| `[Display]` | **`[LOD]`** | `bLODPopItems` | `1` | `0` | `0` | `0` | `0` |
| `[Display]` | **`[LOD]`** | `bLODPopObjects` | `1` | `0` | `0` | `0` | `0` |
| `[General]` | `[General]` | `bUseEyeEnvMapping` | `0` | `1` | `1` | `1` | `1` |
| `[Display]` | `[Display]` | `bUseRefractionShader` | `0` | `1` | `1` | `1` | `1` |

> **Bethesda launcher section-name quirk:** `OblivionLauncher.exe` lists `fGrassStartFadeDistance`, `fGrassEndDistance`, `bLODPopActors`, `bLODPopItems`, and `bLODPopObjects` under `[Display]`, whereas `Oblivion.exe` actually reads them under `[Grass]` (`fGrassStartFadeDistance:Grass`, `fGrassEndDistance:Grass`) and `[LOD]` (`bLODPop*:LOD`).

## Comparison Against Current macOS Port (`macos/OptionsOblivion.m`)
- **UI & preset parity:** `OptionsOblivion.m` mirrors the 5-tier preset scale (`Very Low`, `Low`, `Medium`, `High`, `Ultra High` + `Keep Oblivion.ini`), `Screen Effects` (`None`, `Bloom`, `HDR`), and `Distant Rendering` checkboxes (`Distant Landscape` gating `Distant Buildings` and `Distant Trees`), without inventing a separate `Advanced...` dialog, and writes all 36 INI preset keys using the exact values from `OblivionLauncher.exe` (0x416180).
- **Fixed runtime sections:** `fGrassStartFadeDistance` / `fGrassEndDistance` are written under `[Grass]`, and `bLODPopActors` / `bLODPopItems` / `bLODPopObjects` are written under `[LOD]` (the sections `Oblivion.exe` actually reads).
- **macOS overrides:** `iSize W` and `iSize H` follow the selected macOS Render Scale, and `iMultiSample` is forced to `0` because the port uses post-process SMAA / FXAA in Metal instead of hardware D3D9 MSAA.
