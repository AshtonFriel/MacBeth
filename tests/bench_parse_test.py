#!/usr/bin/env python3
"""tools/bench/run_bench.py: [perf] parsing for both backends, the config grammar, the
per-game environment and the manual-scene window selection. Pure Python; runs anywhere."""
import argparse
import sys
import tempfile
import types
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools" / "bench"))
import run_bench as rb  # noqa: E402

LEGACY = (
    "[metal] frame {f}: 60.0 fps, 1200 draws/frame\n"
    "[perf] intervals=120 interval_ms=16.67 max_interval_ms=18.10 main_cpu_ms=9.50 cpu_intervals=120 "
    "cpu_rejected=0 present_ms=1.20 drawable_wait_ms=0.40 inflight_wait_ms=0.00 gpu_ms=7.25 gpu_completed=120 "
    "gpu_unknown=0 compile_ms_total=0.00 upload_peak_kib=512 footprint_mib=2100.0 thermal=0 low_power=0\n"
)
MTLD3D = (
    "[metal] frame {f}: {fps:.1f} fps, 2091 draws/frame\n"
    "[perf] intervals={n} interval_ms={iv:.2f} max_interval_ms=41.00 main_cpu_ms=11.80 cpu_intervals={n} "
    "cpu_rejected=0 present_ms=2.10 drawable_wait_ms=-1 inflight_wait_ms=-1 gpu_ms={gpu:.2f} gpu_completed={n} "
    "gpu_unknown={n} compile_ms_total=-1 upload_peak_kib=0 footprint_mib=3710.0 thermal=1 low_power=0 "
    "backend=mtld3d d3d_calls=9000 d3d_ms=-1.00 fg_gpu_ms={fg:.2f}\n"
)
# The mtld3d line as it was before GPU timing existed: gpu_ms=-1 and no fg_gpu_ms field.
MTLD3D_OLD = (
    "[metal] frame {f}: 49.0 fps, 2091 draws/frame\n"
    "[perf] intervals=98 interval_ms=20.42 max_interval_ms=41.00 main_cpu_ms=11.80 cpu_intervals=98 "
    "cpu_rejected=0 present_ms=2.10 drawable_wait_ms=-1 inflight_wait_ms=-1 gpu_ms=-1 gpu_completed=0 "
    "gpu_unknown=98 compile_ms_total=-1 upload_peak_kib=0 footprint_mib=3710.0 thermal=0 low_power=0 "
    "backend=mtld3d d3d_calls=9000 d3d_ms=-1.00\n"
)


def parse(text):
    with tempfile.TemporaryDirectory() as tmp:
        log = Path(tmp) / "run.log"
        log.write_text(text)
        return rb.parse_log(log, rb.SYNC_SCRIPT_FRAME)["windows"]


# Legacy backend: no optional fields, GPU time present.
w = parse(LEGACY.format(f=600))
assert len(w) == 1 and w[0]["backend"] == "legacy" and w[0]["fg_gpu_ms"] == -1.0, w
agg = rb.aggregate(w)
assert abs(agg["gpu_ms_mean"] - 7.25) < 1e-9 and agg["fg_gpu_ms_mean"] != agg["fg_gpu_ms_mean"], agg  # nan

# mtld3d with GPU timing and Frame Gen.
w = parse("".join(MTLD3D.format(f=600 + 100 * i, fps=49.0, n=98, iv=20.42, gpu=12.0 + i, fg=14.5)
                  for i in range(3)))
assert [x["backend"] for x in w] == ["mtld3d"] * 3
agg = rb.aggregate(w)
assert agg["n_windows"] == 3 and abs(agg["gpu_ms_mean"] - 13.0) < 1e-9, agg
assert abs(agg["fg_gpu_ms_mean"] - 14.5) < 1e-9 and agg["thermal_max"] == 1, agg
assert agg["excluded_compile"] == 0, "compile_ms_total=-1 (unknown) must not exclude a window"

# Older mtld3d lines: gpu_ms=-1 is "unknown", never averaged in as a number.
agg = rb.aggregate(parse(MTLD3D_OLD.format(f=600)))
assert agg["n_windows"] == 1 and agg["gpu_ms_mean"] != agg["gpu_ms_mean"], agg

# Config grammar.
c = rb.parse_config("fgq:75:temporal:0:quality")
assert c == {"name": "fgq", "scale": 75, "upscaler": "temporal", "aa": 0, "fg": 5}, c
assert rb.parse_config("native:100:bilinear:0")["fg"] == 0
assert rb.parse_config("p:75:metalfx:0:perf")["fg"] == 3
for bad in ("x:75:fsr:0", "x:75:metalfx:0:turbo", "x:75:metalfx"):
    try:
        rb.parse_config(bad)
    except argparse.ArgumentTypeError:
        continue
    raise AssertionError(f"accepted bad config {bad!r}")

# Environment per game and mode.
ns = types.SimpleNamespace
scripted = ns(game="skyrim", root=Path("/r"), user=Path("/u"), manual=0.0, script=Path("/s"),
              quit_after=300.0, novsync=False)
env = rb.build_env(rb.parse_config("m:75:metalfx:0"), scripted, Path("/out"))
assert env["SKYRIM_RENDER_SCALE"] == "75" and env["SKYRIM_UPSCALER"] == "metalfx", env
assert env["FNV_HEADLESS"] == "1" and env["FNV_INPUT_SCRIPT"] == "/s" and env["FNV_LSFG"] == "0", env
assert env["SKYRIM_ROOT"] == "/r" and env["SKYRIM_USER_DIR"] == "/u", env

manual = ns(game="fallout3", root=None, user=None, manual=90.0, script=Path("/s"),
            quit_after=300.0, novsync=False)
env = rb.build_env(rb.parse_config("fg:75:temporal:0:quality"), manual, Path("/out"))
assert env["FNV_RENDER_SCALE"] == "75" and env["FNV_UPSCALER"] == "temporal" and env["FNV_LSFG"] == "5", env
assert env["FNV_SKIP_LAUNCHER"] == "1" and env["FNV_QUIT_AFTER"] == "90.0", env
for absent in ("FNV_HEADLESS", "FNV_INPUT_SCRIPT", "FNV_ROOT", "FNV_USER_DIR", "SKYRIM_RENDER_SCALE"):
    assert absent not in env, f"{absent} must not be set for a manual Fallout run"

# Manual scene: the last 30 s, without the final (possibly cut) window.
w = parse("".join(MTLD3D.format(f=100 * i, fps=50.0, n=100, iv=20.0, gpu=10.0, fg=0.0) for i in range(40)))
picked = rb.manual_windows(w, 30.0)   # each window is 2.0 s
assert len(picked) == 15 and picked[-1]["frame"] == 3800 and picked[0]["frame"] == 2400, \
    [x["frame"] for x in picked]
assert rb.manual_windows(w[:1], 30.0) == []

# A manual run that never left the menu is flagged; scripted runs and real scenes are not.
menu = rb.aggregate(parse(LEGACY.format(f=600).replace("1200 draws", "18 draws")))
assert "menu" in rb.scene_warning(menu, True) and rb.scene_warning(menu, False) is None
assert rb.scene_warning(rb.aggregate(parse(LEGACY.format(f=600))), True) is None

# Ctrl-C during a cooldown keeps the runs that finished.
jobs = [({"name": n}, 1) for n in ("a", "b", "c")]
naps = []


def nap(seconds):
    naps.append(seconds)
    if len(naps) == 2:
        raise KeyboardInterrupt


done, interrupted = rb.run_jobs(jobs, 30.0, lambda cfg, repeat: {"config": cfg["name"]}, sleep=nap)
assert interrupted and [r["config"] for r in done] == ["a", "b"] and naps == [30.0, 30.0], (done, naps)
done, interrupted = rb.run_jobs(jobs, 0.0, lambda cfg, repeat: {"config": cfg["name"]}, sleep=nap)
assert not interrupted and len(done) == 3

print("PASS: bench parser reads legacy and mtld3d [perf] lines, unknown GPU time stays unknown, "
      "Frame Gen configs and manual scenes select the right environment and windows", flush=True)
