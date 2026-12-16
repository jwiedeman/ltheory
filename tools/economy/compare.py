"""What a change did to the economy: two batches on the same seeds, before and after it.

    python tools/economy/compare.py runs/before runs/after

Every figure of the report is compared seed by seed. One is called changed when the seeds agree on it
far more than chance would have them (a paired t statistic past the limit for this many figures), and,
where a batch ran its seeds more than once (`run.py --repeat`), when the change is also larger than
what one seed differs from itself. Prints Markdown and writes it to `compare-<before>.md` in the second
batch's folder. See tools/economy/README.md.
"""
import argparse
import math
import statistics
import sys
from collections import defaultdict
from statistics import NormalDist

from batches import Batch, metrics, number, standard_error, table


def t_limit(degrees, figures, chance=0.05):
    """The t statistic that all `figures` together pass by chance this rarely, for few seeds too
    (Bonferroni's share of it, and the Cornish-Fisher expansion of Student's t)."""
    z = NormalDist().inv_cdf(1 - chance / figures / 2)
    n = degrees
    return (z + (z**3 + z) / (4 * n) + (5 * z**5 + 16 * z**3 + 3 * z) / (96 * n**2)
            + (3 * z**7 + 19 * z**5 + 17 * z**3 - 15 * z) / (384 * n**3))


def noise(batches):
    """How much each figure differs between two runs of one seed: the standard deviation, by figure."""
    by_seed = defaultdict(list)
    for batch in batches:
        for run in batch.runs + batch.repeats:
            by_seed[batch, run.seed].append(metrics(run, batch.scale))
    squares = defaultdict(list)
    for runs in by_seed.values():
        for name in runs[0]:
            values = [m[name] for m in runs if name in m]
            if len(values) > 1:
                squares[name].append(statistics.variance(values))
    return {name: math.sqrt(statistics.fmean(v)) for name, v in squares.items()}


def by_seed(batch):
    """Each seed's figures, the mean of its runs."""
    runs = defaultdict(list)
    for run in batch.runs + batch.repeats:
        runs[run.seed].append(metrics(run, batch.scale))
    return {seed: {n: statistics.fmean(m[n] for m in ms if n in m) for n in {n for m in ms for n in m}}
            for seed, ms in runs.items()}


def compare(before, after):
    a, b = by_seed(before), by_seed(after)
    seeds = sorted(a.keys() & b.keys())
    if len(seeds) < 3:
        sys.exit(f"only {len(seeds)} seeds in both batches: a comparison needs 3, and 8 to see much")
    names = [n for n in dict.fromkeys(n for run in before.runs for n in metrics(run, before.scale))
             if all(n in a[s] and n in b[s] for s in seeds)]
    limit, own = t_limit(len(seeds) - 1, len(names)), noise([before, after])
    rows = []
    for name in names:
        changes = [b[s][name] - a[s][name] for s in seeds]
        change, error = statistics.fmean(changes), standard_error(changes)
        if not any(changes):
            continue
        t = math.inf if error == 0 else abs(change) / error
        same = sum((c > 0) == (change > 0) and c != 0 for c in changes)
        start = statistics.fmean(a[s][name] for s in seeds)
        rows.append({"name": name, "changed": t > limit and abs(change) > own.get(name, 0), "t": t,
                     "cells": (name, number(start), number(start + change), f"{change / abs(start):+.1%}" if start else "-",
                               f"{same} of {len(seeds)}", f"{t:.1f}", number(own.get(name)))})
    rows.sort(key=lambda row: -row["t"])
    return seeds, names, limit, rows


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("before")
    parser.add_argument("after")
    args = parser.parse_args()
    before, after = Batch(args.before), Batch(args.after)
    keys = ("years", "size", "galaxy", "shock", "sample") if before.scale == "galaxy" else ("hours", "frame", "shock", "sample")
    differ = [k for k in keys if before.info["asked"][k] != after.info["asked"][k]]
    if before.scale != after.scale or differ:
        sys.exit("these batches did not run the same thing: " + (", ".join(differ) or "one is a galaxy's"))
    seeds, names, limit, rows = compare(before, after)
    head = ["", "before", "after", "change", "seeds that agree", "t", "a seed's own noise"]
    changed = [row["cells"] for row in rows if row["changed"]]
    rest = [row["cells"] for row in rows if not row["changed"]]
    lines = [f"# {before.folder.name} and {after.folder.name}", "",
             f"{len(seeds)} seeds in both; {len(names)} figures, changed when t is over {limit:.1f}. "
             f"Before at {before.info['commit'][:50]}, after at {after.info['commit'][:50]}.", "",
             f"## Changed: {len(changed)}", ""] + (table(head, changed) if changed else ["Nothing, as far as these seeds show."])
    if rest:
        lines += ["", "## Not told from chance", ""] + table(head, rest)
    if len(rows) < len(names):
        lines += ["", f"{len(names) - len(rows)} figures are exactly the same."]
    text = "\n".join(lines) + "\n"
    (after.folder / f"compare-{before.folder.name}.md").write_text(text, encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
