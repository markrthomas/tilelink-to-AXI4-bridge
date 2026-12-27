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

- **B1 — job count: DONE (2026-12-22).** `+njobs=K` (random-sweep length, default 100, 1–5000)
  and `+atomic_jobs=M` (atomic stress, default 24, 0–32 = the unique slots at 0x4000).
- **B2 — back-pressure: DONE (2026-12-22).** `+a_stall_pct=P` holds a *new* A beat back with
  probability P (valid low; never dropped once up, as TileLink requires - so it also opens gaps
  between the beats of multi-beat Puts), `+d_stall_pct=P` drops `d_ready` with probability P
  (replacing the fixed `cyc%9` pattern only when set). P is capped at 90. Stalls draw from their
  own RNG (`seed ^ 0x5A11`), so a seed's transaction/payload stream is unchanged by them.

  With no knob given the TB is byte-identical to before (no extra RNG draws, no extra output,
  1x timeouts). With any knob set it prints `Stimulus knobs: ...` and, at the end,
  `Stimulus knobs applied: ... A held back N cycles, d_ready dropped M cycles`, and **fails** if
  a set stall knob never bit (a knob with no effect is a broken knob, not coverage). `wait_all`
  and the sim cycle limit scale with run length and stall rate.

  `rr.py run` now defaults to **`--config wide`**: each job also draws `+njobs` ∈ {50,100,200,400},
  `+atomic_jobs` ∈ {8,24,32}, `+a_stall_pct` / `+d_stall_pct` ∈ {0,10,30,60}, deterministically
  from its seed (`random.Random("wide:<seed>")`). `results.jsonl`, `triage.json` and corpus
  entries record the exact `plusargs`; `repro` and `rr-replay` pass them back.
  `--config seed-sweep` (or `make rr CONFIG=seed-sweep`) is the original +seed-only sweep.
  Corpus anchors `wide0001`–`wide0004` (fixed) gate the knob paths in CI's `rr-replay`.
- **B3 — address envelope:** `+addr_span` to sweep beyond `0x000–0xFFF` (and across the
  AXI error-injection beats deliberately, with matching expectations).
- **B4 — opcode / size weighting:** `+op_weights`, `+size_max` to bias the mix toward
  under-exercised corners (e.g. PutPartial narrow masks, max-size bursts).
- **B5 — multi-top:** give `tb_ulite.cpp` / `tb_uc.cpp` the same `+seed` sweep so
  TLULToAXILite and TLUCToAXI4 join the random tier (today only TL-UH has it).

## Findings (both fixed — TB stimulus only, no DUT change)

The sweep's original source/address assignment generated **ambiguous stimulus**: two classes
of concurrent access whose outcome TileLink does not define (it orders independent
transactions no more than it orders responses). The bridge is not at fault; the enqueue-order
reference model simply can't predict a nondeterministic hardware ordering. Both were caught
by the seed sweep (~2% of seeds) and fixed in `tb_main.cpp` with the payload RNG stream left
byte-identical. Corpus entries `rr0001-4` are now `fixed:true` (fail-before / pass-after),
so `rr-replay` gates on them.

### F1 — same-source concurrent Put+Get response mis-pairing *(FIXED)*

`rr0001` (seed 5, opcode mismatch), `rr0002` (seed 20, size mismatch). The old
`src = ((t*7)+(rng()&7))&0xF` could leave **two transactions outstanding on one source id**
(e.g. jobs 35 & 36 both source 7: a Put and a Get). They use the bridge's independent
write/read engines (AXI **B** vs **R**, no mutual ordering), so their TL-D responses return
out of order, and the per-source-FIFO scoreboard (`tb_main.cpp:~772`) mis-pairs them —
illegal stimulus, since TileLink requires a source id to uniquely identify an *outstanding*
transaction. **Fix:** partition the source id by engine family (writes 0-3, reads 4-7, hints
8-11) and drain the sweep before the atomic-stress section, so no id is ever shared by two
engines at once. The 1-deep engines serialise reuse within a family, keeping per-source
responses in enqueue order.

### F2 — concurrent same-address read/write hazard *(FIXED)*

`rr0003` (seed 23), `rr0004` (seed 139, multi-beat). A Get read data its enqueue-time
snapshot expected to be 0: a Put enqueued **after** the Get, to the same address, raced ahead
of it on the independent AXI R/W channels (the end-of-test memory check still matched,
confirming a reorder, not lost data). TileLink gives no ordering between independent
transactions, so a concurrent same-address Get+Put is ambiguous stimulus. **Fix:** reads/hints
and writes use **disjoint address halves** (reads `0x000-0x7FF`, writes `0x800-0xFFF`), so a
Get and a Put are never concurrently outstanding to the same address. Gets read data written
only by the drained directed phase (or left at 0) — always deterministic. Coverage is
unaffected (260/272 = 95.6% line, vs 95.1% before; both halves of the address range are still
exercised).

### F3 — directed→sweep source-id overlap *(FIXED)*

`rr0014` (seed 5048, `+njobs=400 +atomic_jobs=32 +a_stall_pct=30 +d_stall_pct=60`). A directed size-7 Get
(denied, served by the bridge's local-error slot) on source 9 was still outstanding when the sweep's first Hint
reused source 9; under D back-pressure the HintAck overtook it and the per-source scoreboard mis-paired both.
TB stimulus bug (same class as F1). **Fix:** `wait_all()` now also waits for every enqueued job's reply (it
previously ignored local-error requests) and is called before the sweep. **F4 (2026-12-27, TB stimulus, no DUT change):** the atomic-stress section issued each init Put and
its Atomic on one source back to back - two outstanding requests on one source id, and an Atomic whose
expected old value relied on an ordering TileLink does not give. A new **TileLink source-reuse monitor** in
`TLDriver` fails any run that issues a request on a source still in flight (first A beat to last D beat;
a D completing the same cycle frees it first). With the old stimulus it failed `rr0001`, `wide0001`,
`wide0002` and `wide0004` in CI. The default run passed by timing luck, which is why this hid. Fix: slot
i's Atomic waits for slot i's Put ack and overlaps slot i+1's Put (a different slot, so the shared-W-channel
contention stays). Puts use sources 0-7, Atomics 8-15. The RNG draws per slot are unchanged.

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
