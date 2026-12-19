# verification/uvm — SystemVerilog-UVM env for TLUHToAXI4

A SystemVerilog-UVM port of the pyuvm testbench (`cocotb/tb/tl_uh.py`), built
with **Accellera uvm-core** on **Verilator** (`--binary --timing`). It drives
the **same independent scoreboard** as the pyuvm TB — a byte-exact reference
memory that re-derives every expected TL-D response — so it is not a new or
weaker checker, just a second front end (SV-UVM) onto the proven model. This
is the local skeleton for the random-UVM tier that CI and the Railway swarm
sweep; see [`doc/UVM_SV_HANDOFF.md`](../../doc/UVM_SV_HANDOFF.md).

## Files
| file | role |
|---|---|
| `tluh_if.sv` | virtual interface — a 1:1 bundle of the DUT's TL-UH slave + AXI4 master ports |
| `tluh_uvm_pkg.sv` | the env: `ref_mem`, `tluh_item`, `tluh_driver`, `axi_responder`, `tluh_scoreboard`, `tluh_env`, directed + random sequences, `tluh_directed_test` / `tluh_rand_test` |
| `tb_uvm_top.sv` | top: clock/reset, DUT wired to the interface, `uvm_config_db`, `run_test()`, a global-timeout `UVM FAIL` guard |
| `Makefile` | `lint` / `build` / `smoke` / `rand` |

## Targets (from the repo root)
```
make uvm-sv-lint              # Verilator elaborates UVM + DUT + TB (fast, ~8 s)
make uvm-sv                   # directed smoke: tluh_directed_test, assert UVM PASS
make uvm-sv-rand SEED=7 N=200 # tluh_rand_test: N seeded-random txns, same scoreboard
make uvm-sv-det SEED=1 SEED2=2 N=200  # same seed twice -> identical "UVM SIG"; SEED2 differs
make uvm-sv-teeth             # WSTRB=0 copy of the RTL (mut/, obj_dir_mut/) must FAIL the scoreboard
```

Every run prints `UVM SIG: <16 hex>` after the PASS/FAIL line: an FNV-1a fold
of every checked transaction (stimulus and response). It checks nothing; it
makes determinism observable (same seed => same signature) and gives the
random sweep a per-run fingerprint.
or in this directory: `make lint | smoke | rand SEED=.. N=..`.

Tests are selected with `+UVM_TESTNAME` (`tluh_directed_test` |
`tluh_rand_test`); the random test reads `+ntrans=<n>` and `+seed=<s>` and is
deterministic per seed (`$urandom` seeded once).

## Toolchain
- **Verilator ≥ 5.03x**, UVM-capable (the CI/Railway image builds 5.050 from
  source). apt Verilator 5.020 cannot compile uvm-core. Keep `VERILATOR_ROOT`
  unset.
- **uvm-core** (Accellera, 2020.3.1 line) is `git clone`d into `./uvm-core`
  at the commit pinned in `UVM_REF` on first build (git-ignored). Point
  `UVM_HOME=/path/to/uvm-core/src` at an existing copy to skip the clone.
  Built with `+define+UVM_NO_DPI`.

## Local-build caveat (why the full run is a CI/Railway job)
`make uvm-sv-lint` runs anywhere in seconds. The **full `--binary` build**
compiles verilated UVM C++ — a one-time, cached cost of many minutes and a few
GiB of RAM. On a RAM-limited host (≈6 GiB) the first build is impractically
slow and may not finish; the verified home for the full directed smoke and the
random sweep is CI / Railway, where the image ships Verilator 5.050 and the
object dir is cached. Locally, treat `uvm-sv-lint` as the gate and run the full
build only where resources allow.

## Parity with the pyuvm TB
The scoreboard checks are a line-for-line port of `Scoreboard` in
`cocotb/tb/tl_uh.py`: Put → AccessAck + `apply_put`; Get → AccessAckData +
source/size/beat-exact data vs the reference; Hint → HintAck; atomic →
AccessAckData returning the pre-image, with the RMW applied to the reference.
The random sequence mirrors `RandomSeq` (TL-legal, single-outstanding, aligned
addresses in a bounded window, arithmetic = ADD, PutPartial full-beat).

## Random regression (Swarm B on the SV-UVM front end)
`uvm_rr.py` is the C++ tier's `test/random/rr.py` contract on this env, so the
rr-manager / runner / triage / debugger / test-author roles work unchanged
(`docker/uvm-rr-swarm-task.md` maps the targets):

```
make uvm-sv-rr N=200 JOBS=4 SEED=1 [NTRANS=200]   # sweep seeds SEED..SEED+N-1 -> runs/<ts>/results.jsonl
make uvm-sv-rr-triage RUN=verification/uvm/runs/<ts>   # cluster FAILs by signature -> triage.json
make uvm-sv-replay                                  # rerun corpus.json; gate (also in CI's `uvm` job)
python3 verification/uvm/uvm_rr.py promote <run> <cluster> | fixed <id> --by <ref> | replay --pin
```

- **Verdict** = the env's own scoreboard: PASS iff exit 0, `UVM PASS`, and zero
  `UVM_ERROR` / `UVM_FATAL`. The runner adds no checks and skips none.
- **One JSONL line per job:** `{job, seed, config, ntrans, status, signature, sig, log, repro}`.
  `signature` is the first `[SB]`/`[AXI]` UVM_ERROR (hex and numbers normalised, so
  the same bug on different addresses clusters), else `FATAL <id>` (`FATAL TIMEOUT`
  is a hang), else a Verilator `%Error`. `sig` is the run's `UVM SIG`, and `repro` is
  `make uvm-sv-rand SEED=<s> N=<n>`.
- **Corpus** (`corpus.json`, same schema as `test/random/corpus.json` plus
  `ntrans`/`sig`): replay gates on `"fixed": true` entries. Each one must PASS
  *and* reproduce its pinned `sig`, so a behaviour change or a lost determinism
  goes red. After an intentional stimulus/TB change, re-pin with `replay --pin`
  and say why in the PR.
- **Where the sweeps run:** CI's `uvm` job runs the replay plus a fixed 20-seed
  sweep. The `uvm-sweep` workflow runs the broad sweep on demand (Actions → Run
  workflow, or the `uvm-sweep` PR label; default seeds 1–500). It checks
  determinism on a rerun and sweeps the WSTRB=0 mutant to prove triage clusters
  real failures. Railway runs Swarm B: swarm-service start command
  `docker/entrypoint.sh swarm --task docker/uvm-rr-swarm-task.md`, or `make swarm-uvm-rr`.
  Its image carries Verilator 5.050 + uvm-core (`UVM_VERILATOR` / `UVM_HOME`, Dockerfile
  `uvm-builder` stage), published by the `tools-image` workflow.
- `UVM_RR_BIN=<path>` points the runner at another binary, e.g. the mutant
  `obj_dir_mut/Vtb_uvm_top` built by `make uvm-sv-teeth`.
