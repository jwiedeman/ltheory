# Economy simulation

`Testbeds/EconomySim` runs a star system's economy for simulated hours, as fast as the machine
allows, to see how it behaves: whether prices settle, stock piles up or runs dry, credits leak or
grow, and what the agents spend their time on. It is the economy of the game (the default scenario's
star system and its planned economy, as `Testbeds/EconomyGame` builds it): the same stations, ships,
navigation, docking, mining and fights, only without the 3D rendering.

```
LTHEORY_BACKGROUND=1 LTHEORY_ECONOMY_HOURS=4 LTHEORY_ECONOMY_LOG=economy.csv ./bin/ltr.exe Testbeds/EconomySim
```

| Variable | Default | |
|---|---|---|
| `LTHEORY_ECONOMY_HOURS` | until closed | Simulated hours to run; the run then quits with a summary |
| `LTHEORY_ECONOMY_LOG` | none | A CSV file of every sample, and the summary |
| `LTHEORY_ECONOMY_SAMPLE` | 60 | Simulated seconds between samples |
| `LTHEORY_ECONOMY_TALLY` | 1 | `0`: log only what the economy is at each sample, not what happened between them |
| `LTHEORY_ECONOMY_FRAME` | adapts | Steps a frame, always as many (see below) |
| `LTHEORY_ECONOMY_DESTROY` | none | A station destroyed at a simulated time, `<name>@<seconds>` |
| `LTHEORY_ECONOMY_SEED`, `LTHEORY_ECONOMY_SHIPS` | | As for `Testbeds/EconomyGame`: the universe seed, more ships |

## Fast, fixed steps

The simulation steps at a fixed 0.05 s, the step navigation is tested at, and several times a frame.
An application that sets `fixedSimStepS` has its simulation stages (PreSim, Sim, PostSim) see that
step instead of the frame's time (`Application:eventLoop` hands their handlers a `FixedStepEvent`),
and runs them `simStepsPerFrame` times a frame: the frame's stage subscriptions are noted and run
again after it. Events dispatched with a payload (a navigation order's end) are delivered once, as the
bus gives them. Input and rendering still run once a frame. The testbed adapts the steps a frame so a
frame takes about 0.15 s of real time, and shows how many times faster than real time it runs.

Captains' jobs and long routes are worked out between frames, so the more steps a frame has, the longer
(in simulated time) a ship waits for its answer. `LTHEORY_ECONOMY_FRAME` sets the steps a frame, so that
two runs wait alike whatever the machine; `tools/economy` sets it for every run.

## What it shows

A top-down map of the system (x and z): planets as rings, stations as squares in their faction's
colour, ships as dots coloured by what their captain does (trading green, mining orange, fighting red,
idle grey). Four charts over the last samples: the average price of each item over the stations, the
stock of each item at the stations (their asks included), the agents by state, and the credits (the
stations', and every account's).

## What it logs

`EconomySampler` takes a sample every `LTHEORY_ECONOMY_SAMPLE` simulated seconds: each station's
credits (its bids included), stock and market price of each item; the agents by state, their trips and
what they earned and spent; each faction's treasury; and the credits of every account. With a CSV file
each sample is rows of `time,kind,name,key,value` (`kind` is `station`, `stock`, `price`, `agents`,
`faction`, `ledger` or `total`), easy to load into a spreadsheet or a script (a comma in an item's name
is written as a space). At the end the summary (prices,
stock and credits from the first sample to the last) goes to the log and, as `#` lines, to the CSV.

With a CSV file, `EconomyTally` adds what happened since the last sample, for balancing. It listens to
the world's events and reads the economy; it changes nothing.

| Kind | Name, key | |
|---|---|---|
| `made`, `used` | `system`, item | Units the stations' lines made, and took as inputs |
| `trade` | item; `units`, `value`, `margin`, `brought` | What was traded; what ships sold for over what they paid; units they never bought (mined, salvaged, looted) |
| `lines` | station; `running`, `starved`, `stocked`, `blocked` | The shares of its lines' time, sidelines left out |
| `short` | station, item | Seconds a starved line had too little of an input, as of the sample |
| `waiting` | `ships`, reason | Ships doing nothing: `no work`, `no work  parking`, `no free port`, `choosing` (waiting for the planner) |
| `unfilled` | `board`, work | The value of the job board's work nobody has taken |
| `income` | `jobs`, job | Credits captains earned by each kind of job |
| `fleet` | `system`; `lost`, `joined`, `stationsLost` | Ships destroyed, ships new, stations destroyed |
| `lost` | ship kind, killer's faction | Ships destroyed, by whom |
| `faction` | faction; `stations`, `ships` | What each holds |
| `total` | `economy`; `traded`, `tradeMargin`, `escrow`, `stationGini`, `ownerGini` | Sums, credits held by bids and projects, and how unevenly stations and ships' owners hold credits (0 even, 1 one has all) |

`Economy/EconomyTallyTest` checks these against a station's stores and two trades.

## Long runs, with no window

`tools/economy` ([README](../../tools/economy/README.md)) runs this testbed and the history model
([history.md](history.md#long-runs)) over many seeds with no window or GPU, reports what is off balance,
compares two batches on the same seeds and measures how long a shock lasts. It is run by hand.

Two runs of a seed are not the same here: parts of the economy draw from the clock
(`RNG.FromTime`), and the captains' planner answers from a thread. `run.py --repeat` runs each seed
several times, so that a comparison knows how much a seed differs from itself.

## Speed

Most of a step is the navigation world (the `nav` crate), which a debug build compiles without
optimisation. For long runs, build it optimised while the rest stays a debug build:

```
cargo build --config 'profile.dev.package.nav.opt-level=3'
```

With it, and the mining effects switched off (the testbed does that: nothing sees them), the default
star system runs at 8 to 18 times real time on an Apple M1, depending on how much flies at once. With no
window and in release (`tools/economy`), a Ryzen 9 9950X runs eight at once at 35 to 55 times real time
each, at 20 steps a frame. Few steps a frame are slow: a frame lasts at least a 60th of a second, so 4
steps make 12 times at most.
Every `ltr` run for testing should also set `LTHEORY_BACKGROUND=1`: the window stays behind and windowed
(whatever the player's fullscreen setting) and leaves the cursor where it is, the game is silent and
doesn't write the player's `user.ini`.
