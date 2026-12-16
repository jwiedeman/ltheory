"""Run the economy over many seeds, with no window, and keep what each run did.

    python tools/economy/run.py galaxy --seeds 1-32 --years 2000 --out runs/base
    python tools/economy/run.py system --seeds 1-4 --hours 24 --out runs/day

`galaxy` is the history model (`Testbeds/Chronicle`), `system` one star system in detail
(`Testbeds/EconomySim`). Each run is a process of its own. See tools/economy/README.md.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TEST = "engine::headless::run_one_state"


def seeds(text):
    out = []
    for part in text.split(","):
        first, _, last = part.partition("-")
        out += range(int(first), int(last or first) + 1)
    return out


def build():
    """The unit test binary of the engine, which runs an app state with no window, built if need be."""
    args = ["cargo", "test", "-p", "phx", "--lib", "--release", "--no-run", "--message-format=json"]
    built = subprocess.run(args, cwd=ROOT, stdout=subprocess.PIPE, text=True, encoding="utf-8")
    if built.returncode:
        sys.exit("the engine's tests don't build")
    found = [json.loads(line).get("executable") for line in built.stdout.splitlines() if line.startswith("{")]
    return [exe for exe in found if exe][-1]


def commit():
    def git(*args):
        return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True).stdout.strip()

    return git("rev-parse", "HEAD") + (" with changes" if git("status", "--porcelain") else "")


def environment(args, run, out):
    path = str(out / run["csv"])
    if args.scale == "galaxy":
        env = {
            "LTHEORY_HEADLESS_STATE": "Testbeds/Chronicle",
            "LTHEORY_CHRONICLE_SIZES": str(args.size),
            "LTHEORY_CHRONICLE_YEARS": str(args.years),
            "LTHEORY_CHRONICLE_SAMPLE": str(args.sample or 10),
            "LTHEORY_CHRONICLE_GALAXY": args.galaxy,
            "LTHEORY_CHRONICLE_SEED": str(run["seed"]),
            "LTHEORY_CHRONICLE_CSV": path,
        }
        if args.shock:
            env["LTHEORY_CHRONICLE_SHOCK"] = args.shock
            env["LTHEORY_CHRONICLE_SHOCK_DRY"] = "1" if run["calm"] else "0"
    else:
        env = {
            "LTHEORY_HEADLESS_STATE": "Testbeds/EconomySim",
            "LTHEORY_ECONOMY_HOURS": str(args.hours),
            "LTHEORY_ECONOMY_SAMPLE": str(args.sample or 300),
            "LTHEORY_ECONOMY_FRAME": str(args.frame),
            "LTHEORY_ECONOMY_SEED": str(run["seed"]),
            "LTHEORY_ECONOMY_LOG": path,
        }
        if args.shock and not run["calm"]:
            env["LTHEORY_ECONOMY_DESTROY"] = args.shock
    env.update(dict(pair.split("=", 1) for pair in args.set))
    return {**env, "LTHEORY_HEADLESS_MAX_S": str(args.limit), "LTHEORY_MUTE": "1", "LTHEORY_BACKGROUND": "1"}


def run_one(exe, args, run, out):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("LTHEORY_CHRONICLE_", "LTHEORY_ECONOMY_"))}
    env.update(environment(args, run, out))
    start = time.monotonic()
    with open(out / run["log"], "w", encoding="utf-8") as log:
        subprocess.run([exe, "--ignored", "--exact", "--nocapture", TEST], cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                       stdout=log, stderr=subprocess.STDOUT)
    run["seconds"] = round(time.monotonic() - start, 1)
    text = (out / run["log"]).read_text(encoding="utf-8", errors="replace")
    problems = [int(n) for n in re.findall(r"checks[^:]*: (\d+) problems", text)]
    run["passed"] = "HEADLESS_VERDICT 0" in text and (out / run["csv"]).exists() and not any(problems)
    digest = re.search(r"digest (\w+)", text)
    run["digest"] = digest and digest.group(1)
    print(f"{'pass' if run['passed'] else 'FAIL'} {run['csv']} ({run['seconds']:.0f} s)", flush=True)
    return run


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("scale", choices=("galaxy", "system"))
    parser.add_argument("--out", type=Path, required=True, help="the batch's folder, which must not hold one yet")
    parser.add_argument("--seeds", type=seeds, default=seeds("1-8"), help="like 1-8 or 1,5,9 (default 1-8)")
    parser.add_argument("--repeat", type=int, default=1, help="runs a seed: how much a system's run differs by itself")
    parser.add_argument("--sample", type=int, help="years (default 10) or simulated seconds (300) between samples")
    parser.add_argument("--shock", help='galaxy: "industry@1000" or "war@1000"; system: a station to destroy, '
                                        '"Foundry 1@3600". Each seed is also run without it')
    parser.add_argument("--set", action="append", default=[], metavar="NAME=VALUE", help="more environment for the runs")
    parser.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 2) // 2 - 4), help="runs at a time")
    parser.add_argument("--limit", type=int, default=12 * 3600, help="real seconds a run may take")
    parser.add_argument("--exe", help="a built engine test binary, instead of building it")
    parser.add_argument("--years", type=int, default=2000, help="galaxy: years of history (default 2000)")
    parser.add_argument("--size", type=int, default=100, help="galaxy: star systems (default 100)")
    parser.add_argument("--galaxy", default="StandardGalaxy", help="galaxy: its ruleset")
    parser.add_argument("--hours", type=float, default=24, help="system: simulated hours; 8 are a game year (default 24)")
    parser.add_argument("--frame", type=int, default=20, help="system: steps of 0.05 s a frame (default 20); ships wait for "
                                                              "their captains' decisions at least a frame")
    args = parser.parse_args()

    out = args.out.resolve()
    if (out / "batch.json").exists():
        sys.exit(f"{out} already holds a batch")
    out.mkdir(parents=True, exist_ok=True)
    runs = []
    for seed in args.seeds:
        for repeat in range(1, args.repeat + 1):
            for calm in (False, True) if args.shock else (False,):
                name = f"seed-{seed:04}" + (f"-r{repeat}" if repeat > 1 else "") + ("-calm" if calm else "")
                runs.append({"seed": seed, "repeat": repeat, "calm": calm, "csv": name + ".csv", "log": name + ".log"})
    exe = args.exe or build()
    asked = {k: v for k, v in vars(args).items() if k not in ("out", "exe", "seeds", "jobs", "limit", "scale")}
    info = {"scale": args.scale, "commit": commit(), "asked": asked, "jobs": args.jobs}
    start = time.monotonic()
    with ThreadPoolExecutor(args.jobs) as pool:
        info["runs"] = list(pool.map(lambda run: run_one(exe, args, run, out), runs))
    info["seconds"] = round(time.monotonic() - start, 1)
    (out / "batch.json").write_text(json.dumps(info, indent=1), encoding="utf-8")
    failed = sum(not run["passed"] for run in info["runs"])
    print(f"{len(runs) - failed} of {len(runs)} runs passed in {info['seconds']:.0f} s: {out}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
