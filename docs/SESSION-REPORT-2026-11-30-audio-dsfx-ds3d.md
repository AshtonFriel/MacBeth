# Session Report — DirectSound FX (ParamEq + Distortion) & DS3D Spatialization Fix (2026-11-30)

## 1. Symptom & Background
In Fallout 3 (notably the Rivet City bridge intercom, and any voice/radio/intercom sound using DirectSound8 effects), filtered dialogue sounded completely dry and unfiltered — like an NPC standing right next to the player. This matched the root-cause hypothesis in `docs/COMPARATIVE-RECOMP-ANALYSIS-2026-11-29.md` (§8.1): `upstream/recomp/host/dsound.c` stubbed `IDirectSoundBuffer8::SetFX` and `GetObjectInPath` as failures (`DSFXR_FAILED` / `DSERR_OBJECTNOTFOUND`), and `IDirectSound3DBuffer` / `IDirectSound3DListener` accepted and dropped all positional parameters.

## 2. Diagnostic Instrumentation (`FNV_TRACE_AUDIO_FX=1`)
Added an opt-in runtime trace (`FNV_TRACE_AUDIO_FX=1`) in `upstream/recomp/host/dsound.c` logging `CreateSoundBuffer` (`3D` / `FX` flags), `SetFX` effect GUIDs, `GetObjectInPath` object/interface GUIDs, and `SetAllParameters` payloads.

### Key Trace Capture (Fallout 3 — Rivet City Intercom)
```text
[audio-fx +24287ms] CreateSoundBuffer buf=0x529919d0 voice=7 1ch 44100Hz 16bit bytes=316580 flags=0x2e0 (3D=0 FX=1) caller=0x9d7d5c
[audio-fx +24287ms] SetFX buf=0x529919d0 voice=7 count=2 caller=0x9d8002
[audio-fx]   [0] flags=0 guid=120ced89-3bf4-4173-a132-3cb406cf3231 (PARAMEQ)
[audio-fx]   [1] flags=0 guid=ef114c90-cd1d-484e-96e5-09cfaf912a21 (DISTORTION)
[audio-fx +24288ms] GetObjectInPath buf=0x529919d0 voice=7 idx=0 obj=ef114c90-cd1d-484e-96e5-09cfaf912a21 (DISTORTION) iface=8ecf4326-455f-4d8b-bda9-8d5d3e9e3e0b caller=0x9d8021
[audio-fx +24288ms] Distortion::SetAll buf=0x529919d0 voice=7 gain=-7.50dB edge=6.0% postEq=3533.0Hz bw=1135.0Hz preLP=8000.0Hz
[audio-fx +24288ms] GetObjectInPath buf=0x529919d0 voice=7 idx=0 obj=120ced89-3bf4-4173-a132-3cb406cf3231 (PARAMEQ) iface=c03ca9fe-fe90-4204-8078-82334cd177da caller=0x9d8087
[audio-fx +24288ms] ParamEq::SetAll buf=0x529919d0 voice=7 center=80.0Hz bw=36.00st gain=-15.00dB
```

### Findings
1. World 3D sounds are created with `flags=0x302b0` (`DSBCAPS_CTRL3D | DSBCAPS_CTRLFREQUENCY | DSBCAPS_CTRLVOLUME | DSBCAPS_CTRLFX | DSBCAPS_GLOBALFOCUS | DSBCAPS_MUTE3DATMAXDISTANCE`), mono 16-bit PCM.
2. The Rivet City intercom buffer is **2D with FX** (`flags=0x2e0`, `3D=0 FX=1`), chaining exactly two DirectSound8 standard DMOs:
   - `GUID_DSFX_STANDARD_PARAMEQ` (`120ced89-3bf4-4173-a132-3cb406cf3231`) — heavy low-end cut (`80 Hz`, `36 st` / 3.0 octaves, `-15 dB`) to thin out voice fundamentals.
   - `GUID_DSFX_STANDARD_DISTORTION` (`ef114c90-cd1d-484e-96e5-09cfaf912a21`) — `fGain = -7.5 dB`, `fEdge = 6.0%`, `fPostEQCenterFrequency = 3533 Hz`, `fPostEQBandwidth = 1135 Hz`, `fPreLowpassCutoff = 8000 Hz`.

## 3. Implementation
Implemented native zero-allocation DSFX + DS3D directly in the existing host audio stack (no external DSP library required):

- **`macos/FNVNativeMedia.h`**:
  - Added per-voice FX APIs: `fnv_audio_voice_fx_clear`, `fnv_audio_voice_fx_parameq`, `fnv_audio_voice_fx_distortion`.
  - Added DS3D APIs: `fnv_audio_voice_set_3d_enable`, `fnv_audio_voice_set_3d_pos`, `fnv_audio_voice_set_3d_distances`, `fnv_audio_voice_set_3d_mode`, `fnv_audio_listener_set_pos`, `fnv_audio_listener_set_orientation`, `fnv_audio_listener_set_rolloff`, `fnv_audio_listener_commit`.
- **`macos/FNVAudioMixer.c`**:
  - Per-voice `FxParamEq`: Audio EQ Cookbook peaking biquad (`fc`, `bw_semitones / 12.0` octaves, `gain_db`).
  - Per-voice `FxDistortion`: pre-lowpass biquad (`pre_lp_hz`) → `tanhf` saturator → resonant `post_bp` bandpass (`post_center_hz`, `post_bw_hz`) blended with the saturated signal → `post_gain`.
  - Per-voice DS3D spatializer (`update_3d_locked`): inverse-distance rolloff attenuation (`min_dist`, `max_dist`, `rolloff`) and softened equal-power stereo panning using DirectSound3D's left-handed basis (`right = cross(top, front)`).
- **`upstream/recomp/host/dsound.c`**:
  - Added guest COM vtables and proxies for `IDirectSoundFXParamEq` (`c03ca9fe-...`) and `IDirectSoundFXDistortion` (`8ecf4326-...`) with `SetAllParameters`/`GetAllParameters` and proper parent-buffer refcounting in `FX_Release`.
  - Updated `Buf_SetFX` to return `DSFXR_LOCSOFTWARE` (`2`) + `DS_OK` for `PARAMEQ`/`DISTORTION`, and `Buf_GetObjectInPath` to vend the corresponding FX COM proxy.
  - Wired real `IDirectSound3DBuffer` (`SetPosition`, `SetMinDistance`, `SetMaxDistance`, `SetMode`, `SetAllParameters` + matching getters) and `IDirectSound3DListener` (`SetPosition`, `SetOrientation`, `SetRolloffFactor`, `SetAllParameters`, `CommitDeferredSettings` + matching getters).
  - Enabled 3D on voices in `DS_CreateSoundBuffer` when `DSBCAPS_CTRL3D` (`0x10`) is set; cleared `B_FX_MASK` on `DS_Duplicate`.

## 4. Gain Staging Calibration (Post-Test Tuning)
During A/B testing against Fallout 3 on Windows (Boosteroid):
- **Pass 1**: All non-FX 3D audio (NPCs, Eyebot music, gunshots, footsteps) had normal volume, ruling out DS3D double-attenuation. However, the Rivet City intercom was ~18–25 dB too quiet because:
  1. `postEq = 3533 Hz / bw = 1135 Hz` (`Q = 3.11`) as a pure 100%-wet bandpass attenuated the 500–2000 Hz vocal body by `-12` to `-27 dB`.
  2. `drive = 1 + edge * 18` at `edge = 6%` gave only `2.08x` drive before `fGain = -7.5 dB` cut it further (whereas Microsoft's `dsdmo.dll` applies strong internal pre-gain compensated by `DSFXDISTORTION_GAIN_DEFAULT = -18 dB`).
- **Pass 2**: Increased internal drive to `5.0f + edge * 25.0f` and blended `40%` saturated signal + `60%` `post_bp`. Timbre matched the Windows intercom, but perceived loudness was still ~6 dB below dry NPC speech.
- **Pass 3 (Final)**: Applied `+6.5 dB` makeup gain while preserving the exact `40:60` timbre ratio (`0.85f * dl + 1.25f * post_bp`), multiplied by `post_gain`. Confirmed in-game on Fallout 3 Rivet City intercom: both timbre and loudness match reference Windows playback.

## 5. Verification
- `python3 tests/audio_shims_test.py` — **PASS**
- `python3 tests/dsound_lifetime_test.py` — **PASS**
- `python3 tools/build.py host-check --game fallout3|fnv|skyrim|oblivion` — **PASS** (all 4 games)
- In-game verification on Fallout 3 (macOS arm64, `mtld3d` backend): Rivet City intercom timbre & volume verified, along with 3D NPC dialogue, Eyebot radio, gunfire, and footsteps.
