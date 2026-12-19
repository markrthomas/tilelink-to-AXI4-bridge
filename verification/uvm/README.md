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
