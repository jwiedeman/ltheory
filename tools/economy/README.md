# Economy runs

Runs the economy for a long time over many seeds, with no window or GPU, and says what is off balance.
Python 3.9 or later, nothing to install. It is run by hand: no CI job does.

| Scale | What runs | Time (Ryzen 9 9950X) |
|---|---|---|
| `galaxy` | The history model (`Testbeds/Chronicle`, [doc](../../doc/script/history.md#long-runs)): centuries, hundreds of systems, coarse | 2,000 years of 100 systems in two or three seconds, 32 seeds in 17 s |
| `system` | One star system in detail (`Testbeds/EconomySim`, [doc](../../doc/script/economy-sim.md)): every ship, trade and fight | a game year (8 hours) in 9 to 14 minutes, eight or more at a time, 0.8 GB of memory each |

```sh
python tools/economy/run.py galaxy --seeds 1-32 --years 2000 --out runs/before
python tools/economy/report.py runs/before

# change something, then:
python tools/economy/run.py galaxy --seeds 1-32 --years 2000 --out runs/after
python tools/economy/compare.py runs/before runs/after
```

`run.py` builds the engine's unit test binary in release and starts one process a run, half the machine's
threads less four at a time (`--jobs`). A batch is a folder: `batch.json` (the commit, the options and how each
run ended), and a CSV and a log for each run.

A `system` run starts as the testbed does: the planned system, each faction with the same small purse, no
history. A new game's system has 2,000 years behind it, richer factions and larger fleets, and the living
galaxy orders ships in it. To run that, which is slower (as little as 5 times real time in a large fight):

```sh
python tools/economy/run.py system --seeds 1-8 --set LTHEORY_GENESIS_YEARS=2000 --out runs/new-game
```

## Reading a report

Findings are judged on each run's second half, so that a start doesn't count. The limits are at the top
of `report.py`. A finding says in how many seeds it was seen and shows the worst one. It is a place to
look, not a verdict: a good can be at its highest price by design.

## Comparing two batches

Each figure is compared seed by seed. It is listed as changed when the seeds agree on it more than chance
allows, with the many figures counted in: on batches of the same model, about one comparison in twenty has a false
alarm. Use 16 seeds or more; with 8, only large changes show.

- **`galaxy`**: a seed gives the same history every time, so a change that does nothing gives exactly the
  same figures.
- **`system`**: two runs of a seed differ ([why](../../doc/script/economy-sim.md#long-runs-with-no-window)).
  Run both batches with `--repeat 2` or more: a change smaller than what one seed differs from itself is
  not listed as one.

## Shocks

```sh
python tools/economy/run.py galaxy --seeds 1-32 --shock industry@1000 --out runs/industry
python tools/economy/run.py system --seeds 1-4 --shock "Foundry 1@28800" --out runs/foundry
```

Each seed also runs without the shock, and the report shows how far the two part and when they are back
together.
