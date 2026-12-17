"""Deterministic screenshot capture of real scenes.

    python tools/render_validation/capture.py <backend> [scene...]
    python tools/render_validation/capture.py --baseline [scene...]
    python tools/render_validation/capture.py --menus <folder>

Writes target/render_validation/captures/<backend>/<scene>.png and .json
(stats parsed from the CAPTURE log line printed by Application:captureTick).
--baseline copies the wgpu captures into tools/render_validation/baseline/.
--menus runs MenuSmokeTest, which saves a screenshot of every menu, dialog and
screen it opens into <folder> (emptied of older ones first); `compare.py
--folders` diffs two such folders.

Every capture runs a full Lua GC halfway to its (first) capture frame
(LTHEORY_CAPTURE_GC_FRAME): a GPU resource whose only strong reference was a
collected Lua object then shows up in the image, and the scene fails if the
log reports a texture that was bound after it was destroyed.
"""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import launch

SCENES = ["PlanetTest", "Benchmark", "SolarSystemPlayable", "MoonTest", "PlanetTestRing", "WeaponSystem",
          "BenchmarkPhases", "Benchmark1080"]
# Capture name -> (state to launch, extra env). The scenes read these variables only under LTHEORY_CAPTURE.
VARIANTS = {
    # PlanetTest (the Planet Showcase scenario, seed 27 by default: no ring) with a seed
    # that rolls a planet ring (seed 1; a ring for about a third of the seeds).
    "PlanetTestRing": ("PlanetTest", {"LTHEORY_CAPTURE_SEED": "1"}),
    "WeaponSystem": ("Testbeds/WeaponSystem", {}),
    # Benchmark's camera phases in one run (fixed 60 Hz dt): ring fly-through
    # (600), asteroid zoom (1000), asteroid close-up (1300), return (1600),
    # moon zoom (1850), moon close-up (2100).
    "BenchmarkPhases": ("Benchmark", {
        "LTHEORY_CAPTURE_FRAME": "2100",
        "LTHEORY_CAPTURE_EXTRA_FRAMES": "600,1000,1300,1600,1850",
    }),
    # Benchmark at its real (non-capture) resolution.
    "Benchmark1080": ("Benchmark", {"LTHEORY_CAPTURE_SIZE": "1920x1080"}),
}
FRAME = os.environ.get("LTHEORY_CAPTURE_FRAME", "120")
TIMEOUT = float(os.environ.get("CAPTURE_TIMEOUT_SECONDS", "300"))
# MenuSmokeTest opens every screen and starts every scenario in one run.
MENUS_TIMEOUT = float(os.environ.get("CAPTURE_TIMEOUT_SECONDS", "3600"))
MENUS_PASSED = "MenuSmokeTest: passed"
# A texture bound after its GPU object was destroyed (GL and wgpu word it the same).
MISSING_TEXTURE_RE = re.compile(r"texture ResourceId\(\d+\) not found")


def outputs(scene):
    """Image names a capture writes: <scene>_f<n> per extra frame, then the scene."""
    extra = VARIANTS.get(scene, (scene, {}))[1].get("LTHEORY_CAPTURE_EXTRA_FRAMES", "")
    return [f"{scene}_f{f}" for f in extra.split(",") if f] + [scene]

workdir = Path(__file__).resolve().parents[2]
artifact_dir = Path(
    os.environ.get("LTHEORY_VALIDATION_ARTIFACT_DIR", workdir / "target" / "render_validation")
)
baseline_dir = Path(__file__).resolve().parent / "baseline"
target_dir = Path(os.environ.get("CARGO_TARGET_DIR", workdir / "target"))
exe = launch.exe(target_dir)
STATS_RE = re.compile(r"CAPTURE (frame=.*)")


def run_state(state, env, log_path, timeout):
    """Run a state with its output in `log_path`. Its log without colors, or None when it took
    longer than `timeout` seconds."""
    with log_path.open("w", encoding="utf-8", newline="") as log:
        proc = subprocess.Popen(
            [str(exe), "-e", "./script/Main.lua", state],
            cwd=workdir, env=env, stdout=log, stderr=subprocess.STDOUT,
            **launch.POPEN_GROUP,
        )
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            launch.kill_tree(proc)
            print(f"{state}: TIMEOUT after {timeout}s (log {log_path})")
            return None
    return re.sub(r"\x1b\[[0-9;]*m", "", log_path.read_text(encoding="utf-8", errors="replace"))


def capture_menus(folder):
    """Screenshots of every screen MenuSmokeTest opens, in `folder`, with the log beside them."""
    folder.mkdir(parents=True, exist_ok=True)
    for png in folder.glob("*.png"):
        png.unlink()
    env = os.environ.copy()
    env["LTHEORY_MENU_SHOTS"] = str(folder.resolve())
    # A fixed time step, window size and star system behind the menu; the picture this names is not taken.
    env["LTHEORY_CAPTURE"] = str(folder.resolve() / "unused.png")
    env.setdefault("LTHEORY_CAPTURE_SEED", "1")
    launch.prepare_env(env, "wgpu")
    log_path = folder / "MenuSmokeTest.log"
    text = run_state("MenuSmokeTest", env, log_path, MENUS_TIMEOUT)
    if text is None:
        return False
    shots = len(list(folder.glob("*.png")))
    lost = sorted(set(MISSING_TEXTURE_RE.findall(text)))
    if MENUS_PASSED not in text or lost:
        why = f"bound after destruction: {', '.join(lost)}" if lost else "the test did not pass"
        print(f"menus: FAILED ({why}; {shots} screenshots, log {log_path})")
        return False
    print(f"menus: ok, {shots} screenshots in {folder}")
    return True


def capture(backend, scene):
    out_dir = artifact_dir / "captures" / backend
    out_dir.mkdir(parents=True, exist_ok=True)
    png = out_dir / f"{scene}.png"
    log_path = out_dir / f"{scene}.log"
    for name in outputs(scene):
        (out_dir / f"{name}.png").unlink(missing_ok=True)
    env = os.environ.copy()
    env["LTHEORY_CAPTURE"] = str(png)
    env["LTHEORY_CAPTURE_FRAME"] = FRAME
    state, extra_env = VARIANTS.get(scene, (scene, {}))
    env.update(extra_env)
    # Full GC halfway to the first captured frame.
    frames = [env["LTHEORY_CAPTURE_FRAME"], *env.get("LTHEORY_CAPTURE_EXTRA_FRAMES", "").split(",")]
    env.setdefault("LTHEORY_CAPTURE_GC_FRAME", str(max(1, min(int(f) for f in frames if f) // 2)))
    launch.prepare_env(env, backend)
    text = run_state(state, env, log_path, TIMEOUT)
    if text is None:
        return False
    m = STATS_RE.search(text)
    missing = [n for n in outputs(scene) if not (out_dir / f"{n}.png").exists()]
    if missing or not m:
        print(f"{scene}: FAILED (no capture {missing}, log {log_path})")
        return False
    lost = sorted(set(MISSING_TEXTURE_RE.findall(text)))
    if lost:
        print(f"{scene}: FAILED (bound after destruction: {', '.join(lost)}; log {log_path})")
        return False
    stats = {}
    for kv in m.group(1).split():
        k, _, v = kv.partition("=")
        if k in ("path", "bound", "gpu_top"):
            stats[k] = None if k == "path" else v
        else:
            stats[k] = float(v) if "." in v else int(v)
    stats.pop("path", None)
    stats.update(scene=scene, backend=backend)
    (out_dir / f"{scene}.json").write_text(json.dumps(stats, indent=2))
    print(f"{scene}: ok fps={stats['fps']} frametime_ms={stats['frametime_ms']} "
          f"draw_calls={stats['draw_calls']} vertices={stats['vertices']} "
          f"render_idle={stats['render_idle_pct']}% bound={stats['bound']}")
    return True


def main():
    args = sys.argv[1:]
    if args[:1] == ["--baseline"]:
        src = artifact_dir / "captures" / "wgpu"
        baseline_dir.mkdir(parents=True, exist_ok=True)
        only = set(args[1:])  # optional scene names: bless just these
        names = {n for s in only for n in outputs(s)}
        for f in sorted(src.glob("*.png")) + sorted(src.glob("*.json")):
            if only and f.stem not in names:
                continue
            shutil.copy2(f, baseline_dir / f.name)
            print(f"baseline <- {f.name}")
        return 0
    if args[:1] == ["--menus"] and len(args) == 2:
        return 0 if capture_menus(Path(args[1])) else 1
    if not args or args[0] == "--menus":
        print(__doc__)
        return 2
    backend, scenes = args[0], args[1:] or SCENES
    ok = [capture(backend, s) for s in scenes]
    return 0 if all(ok) else 1


if __name__ == "__main__":
    sys.exit(main())
