# Random-regression swarm task — SV-UVM front end (Swarm B on `verification/uvm/`)

You are the **rr-manager**. Read `CLAUDE.md`, `.claude/swarm.env`, `doc/UVM_SV_HANDOFF.md` (step C),
`verification/uvm/README.md` and `verification/uvm/corpus.json`.

This is Swarm B with a different stimulus front end: the **SystemVerilog-UVM** env (`tluh_rand_test`, Accellera
uvm-core on Verilator 5.050) instead of `test/cpp/tb_main.cpp`. Same roles, same contract, same doctrine. The C++
tier's `make rr*` / `test/random/` are **not** this run's subject. Wherever your role definition says `make rr-build`,
`make rr`, `make rr-triage`, `make rr-replay`, `$RR_DIR/corpus.json` or `rr.py`, use the SV-UVM equivalents:

| C++ tier | SV-UVM tier (this run) |
|---|---|
| `make rr-build` | `make uvm-sv-rr-build` |
| `make rr N=.. JOBS=.. SEED=..` | `make uvm-sv-rr N=.. JOBS=.. SEED=.. [NTRANS=200]` |
| `make rr-triage RUN=<dir>` | `make uvm-sv-rr-triage RUN=verification/uvm/runs/<ts>` |
| `make rr-replay` | `make uvm-sv-replay` (gates on fixed entries **and** their pinned `UVM SIG`) |
| `test/random/rr.py promote/fixed` | `python3 verification/uvm/uvm_rr.py promote <run> <cluster>` / `fixed <id> --by <ref>`, then `replay --pin` |
| a repro | `make uvm-sv-rand SEED=<s> N=<n>` (`signature` = first `[SB]`/`[AXI]` UVM_ERROR, normalised) |

Toolchain: in the image, `UVM_VERILATOR` (Verilator 5.050) and `UVM_HOME` (pinned uvm-core) are preset — check
`"$UVM_VERILATOR" --version` first; if it is missing, stop and report (apt Verilator cannot compile uvm-core).

Goal of this run: **find, fix and pin failures in the SV-UVM random sweep.**

1. Batch 1: `rr-runner` → `make uvm-sv-rr-build`, `make uvm-sv-rr N=200 JOBS=4 SEED=1`.
2. `rr-triage` the run; one `rr-debugger` per independent cluster. Debug from the job's `run.log` plus a focused
   rerun of the repro (the scoreboard logs every checked item at `UVM_HIGH`; the env is built `UVM_NO_DPI`, so
   confirm `+UVM_VERBOSITY=UVM_HIGH` actually takes effect before relying on it). TB/scoreboard/sequence fixes go in
   `verification/uvm/`; a DUT behaviour change is written up for the owner, never merged.
3. `rr-test-author`: promote each fixed cluster (`uvm_rr.py promote`), prove fail-before / pass-after, mark it
   `fixed`, `replay --pin`. Then widen the stimulus — first candidates: (a) constrained `randomize()` in place of
   `$urandom` once Verilator 5.050's constraint support is shown to work on `tluh_item`; (b) a multi-outstanding
   random sequence (today's is single-outstanding, like the pyuvm `RandomSeq`).
4. Larger batch (N=500, new SEED, `NTRANS=500`) and `make uvm-sv-replay`; repeat until two clean batches or the
   budget (default 4 batches) is spent. Determinism: rerun 5 seeds of a batch and compare `UVM SIG`.
5. If `METRICS=yes`, record the run: `make metrics` once at the end. Results (`verification/uvm/runs/<ts>/`
   `results.jsonl` + `triage.json`) go to the `metrics-data` branch, never to `main`.

Hard rules: never weaken a check (the scoreboard, `UVM_ERROR`/`UVM_FATAL` counting, the pinned-SIG gate); a seed
that did not run is "not run", not a pass; DUT behaviour changes only on a branch with a "Behaviour to review" note,
never merged by the swarm; no push to main; no force-push.
Final message: batches (seed ranges, N, NTRANS, pass/fail), clusters, root causes, fixes, corpus ids, determinism
check, open items, what did not run.
