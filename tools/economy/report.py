"""What a batch of economy runs says about the balance: what dried up or piled up, prices that settled
or ran away, credits that leak or balloon, a job or a faction that takes over, and, for a batch with a
shock, how long the economy took to recover.

    python tools/economy/report.py runs/base

Prints Markdown and writes it to `report.md` in the batch's folder. See tools/economy/README.md.
"""
import argparse
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

from batches import Batch, growth, metrics, number, spread, table

RATES = Path(__file__).resolve().parents[2] / "script" / "Shared" / "History" / "CivRates.lua"

# When something counts as a finding. Each is judged on a run's second half, its start left out.
LIMITS = {
    "dear": 0.25,  # the share of settled systems where a good is at its price limit
    "lean": 0.1,  # the share of settled systems with less than half of what they need
    "moving": 0.1,  # a price or a sum of credits that changes this much from the third quarter to the last
    "share": 0.5,  # of the stations one faction holds
    "job": 0.6,  # of what all jobs earn that one earns
    "empty": 0.5,  # of the samples in which no station has any of an item
    "short": 0.25,  # of the time a station waits for an item
    "idle": 0.5,  # of the ships with nothing to do
    "broke": 0.05,  # of what a faction's treasury once held
}
# A shocked run has recovered once it stays within this of the run without the shock for this long: 20
# years of a galaxy, an hour of a system.
RECOVERED = 0.1
STEADY = {"galaxy": 20, "system": 3600}


def late(run, kind, name, key):
    return [v for t, v in run.series.get((kind, name, key), ()) if t > run.end / 2]


def moving(run, kind, name, key):
    """How much it changed from the third quarter to the last, when that is enough to count."""
    ratio = growth(run, kind, name, key)
    return ratio if ratio is not None and abs(ratio - 1) > LIMITS["moving"] else None


def galaxy_findings(run):
    for good in run.names("good"):
        dear, cheap = run.mean("good", good, "dear"), run.mean("good", good, "cheap")
        if dear > LIMITS["dear"]:
            made, used = run.mean("good", good, "made"), run.mean("good", good, "used")
            yield "dried up", good, dear, (f"at its highest price in {dear:.0%} of the settled systems, "
                                           f"{number(made)} made and {number(used)} used a year")
        if cheap > LIMITS["dear"]:
            yield "piled up", good, cheap, f"at its lowest price in {cheap:.0%} of the settled systems"
        if ratio := moving(run, "good", good, "price"):
            yield "price still moving", good, abs(ratio - 1), f"its mean price {ratio - 1:+.0%} from the third quarter to the last"
    for key in ("credits", "treasuries"):
        ratio = moving(run, "total", "galaxy", key)
        if ratio:
            yield ("credits balloon" if ratio > 1 else "credits leak"), key, abs(ratio - 1), (
                f"{ratio - 1:+.0%} from the third quarter to the last, to {number(run.last('total', 'galaxy', key))}; "
                f"stations {growth(run, 'total', 'galaxy', 'stations') - 1:+.0%}")
    lean = run.mean("total", "galaxy", "lean")
    if lean > LIMITS["lean"]:
        yield "people go without", "systems", lean, f"{lean:.0%} of the settled systems have less than half of what they need"
    largest = max(late(run, "total", "galaxy", "largestShare"))
    if largest > LIMITS["share"]:
        yield "one faction takes over", "stations", largest, f"it held {largest:.0%} of them at its height"


def system_findings(run):
    stations = run.names("station", "credits")
    samples = len(late(run, "total", "economy", "agents"))
    short = {(s, i): len(late(run, "short", s, i)) / samples for s in run.names("short") for i in run.keys("short", s)}
    for item in run.keys("price"):
        stocks = [late(run, "stock", s, item) for s in stations]
        together = [sum(at) for at in zip(*(s for s in stocks if s))]
        empty = together.count(0) / len(together) if together else 0
        # What no line is short of nobody misses: the ores the game leaves to the player to bring.
        if empty > LIMITS["empty"] and any(share > 0 for (_, i), share in short.items() if i == item):
            yield "dried up", item, empty, f"no station has any in {empty:.0%} of the samples"
        before, after = together[: len(together) // 2], together[len(together) // 2:]
        if before and after and statistics.fmean(before) > 10:
            ratio = statistics.fmean(after) / statistics.fmean(before)
            if ratio > 1 + 2 * LIMITS["moving"]:
                yield "piled up", item, ratio, f"stock {ratio - 1:+.0%} from the third quarter to the last, to {number(together[-1])}"
        prices = [p for p in (growth(run, "price", s, item) for s in stations) if p]
        if prices and abs(statistics.fmean(prices) - 1) > LIMITS["moving"]:
            ratio = statistics.fmean(prices)
            yield "price still moving", item, abs(ratio - 1), f"{ratio - 1:+.0%} from the third quarter to the last"
    for (station, item), share in short.items():
        if share > LIMITS["short"]:
            yield "starved", f"{station} of {item}", share, f"{share:.0%} of the time"
    for key in ("stationCredits", "allCredits"):
        ratio = moving(run, "total", "economy", key)
        if ratio:
            yield ("credits balloon" if ratio > 1 else "credits leak"), key, abs(ratio - 1), (
                f"{ratio - 1:+.0%} from the third quarter to the last, to {number(run.last('total', 'economy', key))}")
    for faction in run.names("faction", "treasury"):
        points = [v for _, v in run.series["faction", faction, "treasury"]]
        rest = run.mean("faction", faction, "treasury")
        if rest < LIMITS["broke"] * max(points):
            yield "a faction is broke", "treasury", 1 - rest / max(points), (
                f"{faction} has {number(rest)} credits on average, {number(max(points))} at most before")
    waiting = sum(sum(late(run, "waiting", "ships", reason)) for reason in run.keys("waiting"))
    ships = sum(late(run, "total", "economy", "agents"))
    if ships and waiting / ships > LIMITS["idle"]:
        reasons = {r: sum(late(run, "waiting", "ships", r)) for r in run.keys("waiting")}
        yield "ships idle", "ships", waiting / ships, f"{waiting / ships:.0%} of them, mostly: {max(reasons, key=reasons.get)}"
    lost, joined = run.total("fleet", "system", "lost", 0.5), run.total("fleet", "system", "joined", 0.5)
    if lost > joined:
        yield "losses not replaced", "ships", lost - joined, f"{lost:.0f} lost and {joined:.0f} new"
    income = {job: run.total("income", "jobs", job, 0.5) for job in run.keys("income")}
    earned = sum(income.values())
    if earned > 0 and max(income.values()) / earned > LIMITS["job"]:
        job = max(income, key=income.get)
        yield "one job dominates", job, income[job] / earned, f"{income[job] / earned:.0%} of what all jobs earn"


TOPICS = {
    "galaxy": (galaxy_findings, ("dried up", "piled up", "price still moving", "credits balloon", "credits leak",
                                 "people go without", "one faction takes over")),
    "system": (system_findings, ("dried up", "piled up", "starved", "price still moving", "credits balloon", "credits leak",
                                 "a faction is broke", "ships idle", "losses not replaced", "one job dominates")),
}


def findings(batch):
    """Every finding of the batch, gathered over its seeds, the most common first, and the topics with none."""
    judge, topics = TOPICS[batch.scale]
    found = defaultdict(list)
    for run in batch.runs:
        for topic, subject, size, text in judge(run):
            found[topic, subject].append((size, run.seed, text))
    rows = []
    for (topic, subject), seen in sorted(found.items(), key=lambda e: (topics.index(e[0][0]), -len(e[1]), e[0][1])):
        _, seed, text = max(seen)
        seeds = len({seed for _, seed, _ in seen})
        rows.append((topic, subject, f"{seeds} of {len(batch.runs)}", f"seed {seed}: {text}"))
    return rows, [t for t in topics if t not in {row[0] for row in rows}]


def recovery(shocked, calm, kind, name, key, since, steady):
    """When the shocked run is back to the calm one's values and stays: (the worst gap soon after, the time
    it took or None)."""
    reference = dict(calm.series.get((kind, name, key), ()))
    gaps = [(t - since, v / reference[t] - 1) for t, v in shocked.series.get((kind, name, key), ())
            if t > since and reference.get(t)]
    if not gaps:
        return None
    worst = max((gap for after, gap in gaps if after <= max(steady, gaps[0][0])), key=abs)
    back = None
    for after, gap in gaps:
        if abs(gap) > RECOVERED:
            back = None
        elif back is None:
            back = after
        if back is not None and after - back >= steady:
            return worst, back
    return worst, None


def shock_lines(batch):
    shock = batch.info["asked"]["shock"]
    since, steady = float(shock.rsplit("@", 1)[1]), STEADY[batch.scale]
    # A run in which the shock found nothing to hit tells nothing.
    runs = [run for run in batch.runs if run.seed in batch.calm and (batch.scale == "system" or run.names("watched"))]
    if batch.scale == "galaxy":
        unit, scale = "years", 1
        series = [("watched", None, "stations"), ("watched", None, "people")] + [
            ("total", "galaxy", k) for k in ("stations", "ships", "prosperity", "wars")] + [
            ("good", g, "price") for g in batch.runs[0].names("good")]
    else:
        unit, scale = "hours", 3600
        series = [("total", "economy", k) for k in ("agents", "stationCredits")]
    rows = []
    for kind, name, key in series:
        worst, took, never = [], [], 0
        for run in runs:
            found = name or run.names(kind)[0]
            result = recovery(run, batch.calm[run.seed], kind, found, key, since, steady)
            if result:
                worst.append(result[0])
                never += result[1] is None
                if result[1] is not None:
                    took.append(result[1] / scale)
        if worst:
            rows.append((f"{name or 'the system hit'}: {key}", f"{statistics.median(worst):+.0%}",
                         spread(took) if took else "-", f"{never} of {len(worst)}"))
    lines = ["", f"## The shock, {shock}", "",
             f"{len(runs)} seeds against themselves without it. Back means within {RECOVERED:.0%} and staying there for "
             f"{steady / scale:g} {unit}, the worst is of the first {steady / scale:g} {unit}. Two runs of a seed also "
             "part by chance once they differ at all, so not every late or missing recovery is the shock's doing.", ""]
    lines += table(["", "worst soon after", f"{unit} until back", "never back"], rows)
    if batch.scale == "system":
        lines += ["", "What was made from the shock to the end, against the same seed without it.", ""]
        lines += table(["made", "change", "seeds that made less"], made_lines(batch, runs, since))
    return lines


def made_lines(batch, runs, since):
    def made(run, item):
        return sum(v for t, v in run.series["made", "system", item] if t > since)

    for item in sorted({item for run in runs for item in batch.calm[run.seed].keys("made", "system")}):
        pairs = [(made(batch.calm[run.seed], item), made(run, item)) for run in runs]
        changes = [after / before - 1 for before, after in pairs if before > 0]
        if changes:
            less = sum(change < 0 for change in changes)
            yield item, " ".join(f"{change:+.0%}" for change in changes), f"{less} of {len(changes)}"


def measured_rates():
    """The daily measurements the history model's rates are made from (`CivRates.measured`)."""
    block = re.search(r"local measured = \{(.*?)\n\}", RATES.read_text(encoding="utf-8"), re.S).group(1)
    found = re.findall(r"^\s*(\w+) = ([\d\s.+*/()-]+),", block, re.M)
    return {name: eval(sum_, {"__builtins__": {}}) for name, sum_ in found}  # digits and operators only


def daily(run):
    """What the model's rates were measured from, measured in this run, over the whole of it after its first hour."""
    def change(points):
        points = [(t, v) for t, v in points if t >= 3600]
        return (points[-1][1] - points[0][1]) / (points[-1][0] - points[0][0]) * 86400

    def a_day(key):
        return sum(v for t, v in run.series["fleet", "system", key] if t > 3600) / (run.end - 3600) * 86400

    stations = run.names("station", "credits")
    out = {"stationNetPerDay": change(run.series["total", "economy", "stationCredits"]) / len(stations),
           "shipsLostPerDay": a_day("lost"), "shipsBoughtPerDay": a_day("joined"),
           "fleetPerSystem": statistics.fmean(v for t, v in run.series["total", "economy", "agents"] if t >= 3600)}
    treasuries = [run.series["faction", f, "treasury"] for f in run.names("faction", "treasury")]
    out["treasuryNetPerDay"] = sum(change(points) for points in treasuries)
    return out


def drift_lines(batch):
    rates, found = measured_rates(), [daily(run) for run in batch.runs]
    rows = [(name, number(rates[name]), spread([f[name] for f in found])) for name in rates if name in found[0]]
    return ["", "## Against the history model", "",
            "What the model's rates are made from (`CivRates.measured`), and the same measured in these runs after "
            "their first hour. Treasuries are every faction's together.", ""] + table(
                ["a day", "the model has", "these runs"], rows)


def report(batch):
    asked = batch.info["asked"]
    length = f"{asked['years']} years of {asked['size']} systems" if batch.scale == "galaxy" else \
        f"{asked['hours']:g} hours ({asked['hours'] / 8:g} game years)"
    lines = [f"# Economy report: {batch.folder.name}", "",
             f"{len(batch.runs)} seeds, {length} each, at {batch.info['commit'][:60]}. "
             f"Findings are judged on each run's second half.", ""]
    if batch.failed:
        lines += [f"**{len(batch.failed)} runs failed and are left out:** "
                  + ", ".join(entry["log"] for entry in batch.failed), ""]
    rows, quiet = findings(batch)
    lines += ["## Findings", ""] + table(["what", "of", "seeds", "the worst"], rows)
    lines += ["", "Not seen in any seed: " + (", ".join(quiet) or "-") + ".", "", "## Figures", "",
              "The middle seed, and the lowest and highest.", ""]
    found = [metrics(run, batch.scale) for run in batch.runs]
    names = [name for name in dict.fromkeys(n for m in found for n in m)]
    lines += table(["", "over the second half"], [(n, spread([m[n] for m in found if n in m])) for n in names])
    if batch.scale == "system":
        lines += drift_lines(batch)
    if batch.calm:
        lines += shock_lines(batch)
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("batch", help="a folder run.py made")
    batch = Batch(parser.parse_args().batch)
    if not batch.runs:
        sys.exit("no run of it passed")
    text = report(batch)
    (batch.folder / "report.md").write_text(text, encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
