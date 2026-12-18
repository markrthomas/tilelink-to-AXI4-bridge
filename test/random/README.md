# test/random — random regression, triage and replay corpus

A seeded **random regression** for the TL-UH → AXI4 bridge (`DUT_TOP=TLUHToAXI4`). It
reuses the self-checking C++ scoreboard already in `test/cpp/tb_main.cpp` (183 checks per
run against the golden reference model) and sweeps the testbench's `+seed`, which reseeds
its `std::mt19937`. **No RTL, scoreboard or golden model is changed here** — randomising
the seed is the whole knob today.

Driven by **Swarm B** (`make swarm-rr`, `docker/rr-swarm-task.md`):

```
rr-runner  ->  rr-triage  ->  rr-debugger  ->  rr-test-author
  seeds         clusters       root cause        promote repro into corpus
     ^                                                   |
     +--------------------- rr-manager <-----------------+
```

## Commands (the contract the swarm relies on — keep every name)

| Command | What |
|---|---|
| `make rr-build` | build the TL-UH Verilator sim once (= `make build`) |
| `make rr N=<jobs> JOBS=<parallel> [SEED=<base>]` | run N jobs (seed = `SEED+i`) → `test/random/runs/<UTC>/results.jsonl`; prints `rr run: <dir> seed_base=<s> jobs=<N> fail=<F>`; **exits non-zero iff F>0** |
| `make rr-triage RUN=<dir>` | cluster a run's FAILs by normalised signature → `<dir>/triage.json` + one line per cluster with count + repro |
| `make rr-replay` | rerun every `corpus.json` entry; **exit 1 iff an entry with `"fixed": true` FAILs** (the gate). Open entries are reported, not gating. In `make ci`. |

`results.jsonl` is one JSON object per job:
`{"job", "seed", "config", "status": "PASS|FAIL", "signature", "log", "repro"}`.
Defaults: `N=20`, `JOBS=4`. `SEED` omitted → a random base (printed, so any run replays).
`test/random/runs/` is git-ignored; `rr.py`, `corpus.json` and this README are tracked.

Corpus helpers used by the swarm (not part of the make contract):
`rr.py promote <run> <cluster> [--note T]` (add a cluster's repro, `fixed=false`) and
`rr.py fixed <id> --by <ref> [--note T]` (mark it `fixed=true` once a fix lands).

## Determinism

One seed is fully reproducible: `(cd build && ./VTLUHToAXI4 +seed=5)` twice gives
byte-identical logs. Every job records its exact `repro` command, so any failure replays.

## Stimulus & config

Today there is one config, **`seed-sweep`**: `+seed=N` drives `tb_main.cpp`'s randomised
sweep (100 payload jobs — size/address/source/opcode/data/mask — plus 24 atomic-stress
jobs). The scoreboard checks response identity (opcode/size/denied/corrupt), Get data, no
orphaned/duplicate responses, final memory vs the reference model, and peak concurrency ≥ 2.

### Stimulus backlog (widen the envelope — each needs a TB plusarg, so it is a DUT-adjacent
### change and, per `CLAUDE.md`, the owner's call to merge)

- **B1 — job count:** `+njobs=K` to vary `RANDOM_JOBS` (currently fixed at 100) and
  `ATOMIC_STRESS`, so run length is a knob.
- **B2 — back-pressure:** `+a_stall_pct` / `+d_stall_pct` to randomise ready-signal
  back-pressure on the TL A/D channels (the scoreboard already tolerates stalls).
- **B3 — address envelope:** `+addr_span` to sweep beyond `0x000–0xFFF` (and across the
  AXI error-injection beats deliberately, with matching expectations).
- **B4 — opcode / size weighting:** `+op_weights`, `+size_max` to bias the mix toward
  under-exercised corners (e.g. PutPartial narrow masks, max-size bursts).
- **B5 — multi-top:** give `tb_ulite.cpp` / `tb_uc.cpp` the same `+seed` sweep so
  TLULToAXILite and TLUCToAXI4 join the random tier (today only TL-UH has it).

## Open findings

### F1 — same-source concurrent Put+Get response mis-pairing *(OPEN — owner triage)*

Corpus `rr0001` (seed 5), `rr0002` (seed 20), `rr0003` (seed 23) — ~3 in 40 seeds — all
one root cause. The sweep assigns sources as `src = ((t*7)+(rng()&7))&0xF`, which can leave
**two transactions outstanding on the same source id** (e.g. jobs 35 & 36 both source 7: a
Put and a Get). They go to the bridge's independent write/read engines (AXI **B** vs **R**
channels, no mutual ordering), so their TL-D responses can return out of order. The
scoreboard (`tb_main.cpp:~772`) matches responses to jobs **per-source in FIFO order**,
assuming strict per-source ordering, so it mis-pairs the two → opcode / size / Get-data
mismatches.

**Hypothesis: illegal stimulus, not a DUT bug.** TileLink requires a source id to uniquely
identify an *outstanding* transaction; the random assignment violates that. Candidate fixes
(all TB-side, **owner's call** per `CLAUDE.md` "default stimulus"): keep source ids unique
among in-flight jobs, serialise same-source ops, or match responses by content rather than
per-source FIFO. Not fixed here — recorded so it cannot be lost and `rr-replay` reports it
until the owner decides. Confirm against `doc/DESIGN_SPEC.md` before any change.

## Rules (swarm doctrine, `CLAUDE.md`)

- Never weaken a checker, the scoreboard or the golden model to get green. A failure is a
  DUT bug, a TB/model bug or a harness bug — say which, with evidence (log + minimal repro).
- **DUT behaviour changes and default-stimulus changes are the owner's call** — write them
  up on a branch, don't merge. TB/harness/infra fixes follow the same branch + PR flow.
- A promoted repro must fail before a fix and pass after; record both in the corpus `note`,
  then `rr.py fixed` it so it joins the gate and can never silently regress.

## Status board

Swarm B workers report through `test/random/board/<worker>.json` via
`python3 tools/swarm/board.py` (see the repo `CLAUDE.md` and the `board-report` skill);
`make board` shows the live workers.
