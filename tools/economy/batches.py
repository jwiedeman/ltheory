"""What a batch of economy runs is on disk, and the numbers the reports take from one run.

A batch is a folder: `batch.json` (what was run, from which commit, and how each run ended) and, for
each run, the CSV its sampler wrote (`time,kind,name,key,value`; a galaxy's time is in years, a
system's in simulated seconds) and its log.
"""
import csv
import json
import math
import statistics
import sys
from collections import defaultdict
from pathlib import Path

# A game year, in simulated seconds: 8 game hours (doc/script/scale.md).
YEAR_S = 8 * 3600


class Run:
    """One run's samples: `series[(kind, name, key)]` is a list of (time, value), oldest first."""

    def __init__(self, entry, path):
        self.entry, self.seed = entry, entry["seed"]
        self.series = defaultdict(list)
        with open(path, newline="", encoding="utf-8") as file:
            rows = csv.reader(line for line in file if not line.startswith("#"))
            next(rows)
            for time, kind, name, key, value in rows:
                self.series[kind, name, key].append((float(time), float(value)))
        self.end = max((points[-1][0] for points in self.series.values()), default=0.0)

    def mean(self, kind, name, key, start=0.5, stop=1.0):
        """The mean over a part of the run (the last half), None without samples there."""
        values = [v for t, v in self.series.get((kind, name, key), ()) if start * self.end < t <= stop * self.end]
        return statistics.fmean(values) if values else None

    def last(self, kind, name, key):
        points = self.series.get((kind, name, key))
        return points[-1][1] if points else None

    def total(self, kind, name, key, start=0.0, stop=1.0):
        """The sum over a part of the run, of a series that counts what happened since the last sample."""
        return sum(v for t, v in self.series.get((kind, name, key), ()) if start * self.end < t <= stop * self.end)

    def names(self, kind, key=None):
        return sorted({n for k, n, ky in self.series if k == kind and (key is None or ky == key)})

    def keys(self, kind, name=None):
        return sorted({ky for k, n, ky in self.series if k == kind and (name is None or n == name)})


class Batch:
    def __init__(self, folder):
        self.folder = Path(folder)
        try:
            self.info = json.loads((self.folder / "batch.json").read_text(encoding="utf-8"))
        except FileNotFoundError:
            sys.exit(f"{self.folder} is no batch: it has no batch.json")
        self.scale = self.info["scale"]
        self.failed = [e for e in self.info["runs"] if not e["passed"]]
        good = [e for e in self.info["runs"] if e["passed"]]
        self.runs = [Run(e, self.folder / e["csv"]) for e in good if not e["calm"] and e["repeat"] == 1]
        self.repeats = [Run(e, self.folder / e["csv"]) for e in good if not e["calm"] and e["repeat"] > 1]
        self.calm = {e["seed"]: Run(e, self.folder / e["csv"]) for e in good if e["calm"]}


def growth(run, kind, name, key):
    """How much larger the last quarter's mean is than the third quarter's, as a ratio; None when there is none."""
    before, after = run.mean(kind, name, key, 0.5, 0.75), run.mean(kind, name, key, 0.75, 1.0)
    return after / before if before and after is not None and before > 0 else None


def galaxy_metrics(run):
    out = {}
    centuries = run.end / 2 / 100
    for good in run.names("good"):
        for key in ("price", "dear", "cheap"):
            out[f"{good}: {key}"] = run.mean("good", good, key)
        made, used = run.mean("good", good, "made"), run.mean("good", good, "used")
        out[f"{good}: made / used"] = made / used if used else None
    for key in ("settled", "stations", "people", "ships", "treasuries", "factions", "wars", "contested", "prosperity",
                "lean", "largestShare", "creditsGini", "treasuryGini"):
        out[key] = run.mean("total", "galaxy", key)
    out["credits growth, last quarter on third"] = growth(run, "total", "galaxy", "credits")
    for key in ("warDeclared", "conquest", "collapse", "schism", "plague"):
        out[f"{key}, a century"] = run.total("events", "galaxy", key, 0.5) / centuries
    return out


def system_metrics(run):
    out = {}
    days = run.end / 2 / 86400
    stations = run.names("station", "credits")
    tallied = bool(run.names("lines"))  # else (`LTHEORY_ECONOMY_TALLY=0`) nothing between the samples is known

    def a_day(kind, name, key):
        return run.total(kind, name, key, 0.5) / days if tallied else None

    def over(kind, key, how):
        values = [v for v in (run.mean(kind, s, key) for s in stations) if v is not None]
        return how(values) if values else None

    for item in run.keys("price"):
        out[f"{item}: price"] = over("price", item, statistics.fmean)
        out[f"{item}: stock"] = over("stock", item, sum)
        for key in ("made", "used"):
            out[f"{item}: {key} a day"] = a_day(key, "system", item)
    out["uptime"] = over("station", "uptime", statistics.fmean)
    for key in ("agents", "stationCredits", "allCredits", "escrow", "ownerGini", "stationGini"):
        out[key] = run.mean("total", "economy", key)
    for key in ("traded", "tradeMargin"):
        out[f"{key} a day"] = a_day("total", "economy", key)
    for key in ("lost", "joined", "stationsLost"):
        out[f"ships {key} a day" if key != "stationsLost" else "stations lost a day"] = a_day("fleet", "system", key)
    for job in run.keys("income"):
        out[f"income by {job} a day"] = a_day("income", "jobs", job)
    return out


def metrics(run, scale):
    found = galaxy_metrics(run) if scale == "galaxy" else system_metrics(run)
    return {name: value for name, value in found.items() if value is not None}


def number(value):
    if value is None:
        return "-"
    if value == 0:
        return "0"
    size = abs(value)
    if size >= 1e6 or size < 1e-3:
        return f"{value:.2e}"
    return f"{value:,.0f}" if size >= 1000 else f"{value:.3g}"


def table(head, rows):
    """A Markdown table."""
    lines = ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    return lines + ["| " + " | ".join(str(c) for c in row) + " |" for row in rows]


def spread(values):
    """The middle of some values and the range they cover, as text."""
    return f"{number(statistics.median(values))} ({number(min(values))} to {number(max(values))})"


def standard_error(values):
    return statistics.stdev(values) / math.sqrt(len(values)) if len(values) > 1 else math.inf
