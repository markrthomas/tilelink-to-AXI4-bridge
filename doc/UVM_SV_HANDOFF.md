# Handoff — UVM random testing: CI job + Railway swarm

This plan hands off the UVM work from "a local skeleton that elaborates and
runs" to "a CI gate plus a Railway random-UVM swarm". It is written so another
engineer (or a swarm) can pick it up without re-deriving context.

## 0. Where we are now (the skeleton)

Three tiers already exist and are driven by the **same** TL-UH scoreboard /
golden model (no new or weaker checker at any tier):

| tier | entry | backend | status |
|---|---|---|---|
| pyuvm directed | `make cocotb` | Icarus | on the gate (CI `cocotb` job), 9 tests |
| pyuvm directed | `make uvm` | Verilator 5.050 | local, 9 tests + mutation-proven |
| pyuvm random | `make uvm-rand SEED=.. N=..` | Verilator 5.050 | local, seeded/deterministic, mutation-proven |
| **SV-UVM** | `make uvm-sv` / `uvm-sv-rand` / `uvm-sv-lint` / `uvm-sv-det` / `uvm-sv-teeth` | Verilator 5.050 + Accellera uvm-core | **verified in CI** (`uvm` job, PR #45) — directed, random, determinism, mutation teeth (see §1 status) |

The SV-UVM env lives in `verification/uvm/` (see its README). It is a 1:1 port
of `cocotb/tb/tl_uh.py`: same reference memory, same per-opcode checks, a
directed test with the 9 directed scenarios and a seeded-random test
(`+ntrans` / `+seed`).

**Verified locally so far:**
- `make uvm-sv-lint` → Verilator elaborates uvm-core + the DUT + the TB clean
  (all 61 DUT ports wired 1:1, every class/sequence/type well-formed), ~8 s.
- The pyuvm `make uvm` / `make uvm-rand` tiers pass and catch a mutation.

**Not yet verified locally (deliberately):** the full SV-UVM `--binary` run.
The first build compiles verilated UVM C++ — a one-time, cached cost of many
minutes and a few GiB of RAM. On this ≈6 GiB host it does not finish in a
practical interactive window (it does not OOM; it is CPU/time bound). That is
why the full SV-UVM build + run is a CI / Railway job, not a laptop gate.

## 1. Step A — finish verifying the SV-UVM env (one-time, resourced host)

> **Status 2026-12-19: DONE in CI** (`uvm` job, run 50515003592, PR #45).
> - `uvm-sv` → `UVM PASS: 22 transactions checked`, 0 `UVM_ERROR`.
> - `uvm-sv-rand SEED=1/2 N=200` → PASS; `uvm-sv-det` → seed 1 twice
>   `UVM SIG 3c6cbe0e20509372` (identical), seed 2 `3de662b7d5411a3b`.
> - `uvm-sv-teeth` (WSTRB tied to `8'h0` in a copy of the RTL) → FAILS on
>   `[SB] Get beat 0 data 0x0 != 0xdeadbeefcafebabe`.
> - Cost on `ubuntu-latest`: SV-UVM `--binary` build ≈ 2 min 10 s (not the
>   feared many-minutes; it was the ≈6 GiB laptop that was slow); Verilator
>   5.050 from source ≈ 7 min, cached after the first run; whole job ≈ 6 min warm.
>
> Two TB bugs the full run exposed (both fixed, neither visible to
> `uvm-sv-lint`): (1) reset was never released, so the directed test hung at
> the global timeout; (2) `void'($urandom(seed))` didn't reseed the thread RNG
> on Verilator, so every `+seed` ran identical stimulus — now
> `process::self().srandom(seed)`. Every run prints `UVM SIG` (an FNV-1a fold
> of each checked transaction) so determinism is checkable and the swarm has a
> per-run fingerprint.

On a host with ≥8 GiB RAM and time (CI runner, Railway, or a workstation):

```
make uvm-sv                     # build + tluh_directed_test → "UVM PASS"
make uvm-sv-rand SEED=1 N=200   # build (cached) + 200 seeded-random txns
```

**Acceptance:**
1. `uvm-sv` prints `UVM PASS: 22 transactions checked` and no `UVM_ERROR`
   (the 9 directed scenarios issue 22 TL transactions).
2. `uvm-sv-rand` passes for several seeds; the same seed reruns identically
   (determinism), different seeds differ.
3. **Teeth** (mutation parity, per the repo doctrine): with the generated SV
   mutated (`io_axi_w_bits_strb = 8'h0`), `uvm-sv` **FAILS** with a Get/atomic
   scoreboard mismatch; `make elab` restores it and it PASSES again. This is
   the same proof already shown for the pyuvm tiers.

If a Verilator/uvm-core incompatibility surfaces that `uvm-sv-lint` did not
(it only elaborates), fix it in `verification/uvm/`, never by weakening a
check. Record any genuinely unsupported SV-UVM construct as a known subset —
"a skip is not run", not a pass.

## 2. Step B — CI `uvm` job

> **Status 2026-12-19: landed as PR #45** — own cached Verilator 5.050 (the
> 5.047 pins are untouched), cached uvm-core, ccache, caches saved even on
> failure; runs `uvm`, `uvm-rand`, `uvm-sv-lint`, `uvm-sv`, `uvm-sv-rand`
> (seeds 1, 2), `uvm-sv-det`, `uvm-sv-teeth`. Whether it is a required check is
> still the owner's call (§4). **Next: Step C.**

Add a `uvm` job to `.github/workflows/ci.yml`, parallel to `cocotb` / `formal`
/ `chi`. It needs a **UVM-capable Verilator (5.050, from source)** — this is
**separate from** the `formal` / `chi` / coverage jobs, which pin Verilator
**5.047** (OSS CAD Suite `2026-04-13`) because 5.049+ ICEs on `TLCToCHI.sv`
under `--coverage`. Do **not** change those pins; the UVM job gets its own
Verilator and never runs `--coverage` on the CHI RTL.

Job shape:
```yaml
  uvm:
    needs: regress
    runs-on: ubuntu-latest          # 7 GB RAM, 2 vCPU — adequate for the build
    steps:
      - uses: actions/checkout@v5
      - uses: actions/setup-java@v6       # (+ sbt cache, as the cocotb job)
        with: { java-version: '17', distribution: temurin, cache: sbt }
      - uses: sbt/setup-sbt@v1
      # Verilator 5.050 — prefer the shared dv-tools image / a cached build over
      # compiling from source every run (the from-source build is ~10 min).
      - name: Verilator 5.050 (cache or build)
        run: ...                          # see note below
      - name: pyuvm on Verilator (make uvm) + short random
        run: |
          python3 -m pip install --user 'cocotb==1.9.2' 'pyuvm==4.0.1'
          echo "$HOME/.local/bin" >> $GITHUB_PATH
          make uvm
          make uvm-rand SEED=1 N=200
      - name: SV-UVM lint (always) + directed smoke + short random
        run: |
          make uvm-sv-lint
          make uvm-sv                      # directed, UVM PASS
          make uvm-sv-rand SEED=1 N=200
```

Notes / decisions for whoever lands this:
- **Verilator source of truth:** the shared `markrthomas/dv-tools` image already
  builds Verilator 5.050 (the eth-dj-to-pcie repo's `uvm` CI job uses it). Reuse
  that image (container job) or cache a from-source build keyed on the Verilator
  rev — do not pay ~10 min per run. The `uvm-core` clone (`UVM_REF` pinned in
  `verification/uvm/Makefile`) should likewise be cached.
- **Gate vs. advisory:** `uvm-sv-lint` and the pyuvm `uvm` tiers are cheap →
  put them on the gate. The SV-UVM `--binary` build is heavier; if a run exceeds
  the job budget, keep `uvm-sv-lint` + the pyuvm tiers on the gate and move the
  full SV-UVM smoke to the same job behind the Verilator cache (still required,
  just after the cached build). Never silently drop it — if it is not run, say
  so in the job summary.
- **Seeds:** CI runs a *fixed* small seed set (determinism + speed). The broad
  sweep is the Railway swarm's job (§3), not CI's.

## 3. Step C — Railway random-UVM swarm (Swarm-B shape)

> **Status 2026-12-19: flow landed and verified in CI (PR #46); the Railway run
> itself waits on two owner steps (below).**
> - Runner `verification/uvm/uvm_rr.py` (rr.py contract), `make uvm-sv-rr*`,
>   corpus `verification/uvm/corpus.json` + `make uvm-sv-replay` (in CI's `uvm`
>   job; gates on fixed entries **and** their pinned `UVM SIG`).
> - Sweep seeds 1–500, N=200 (`uvm-sweep` run 50518679494): **500/500 PASS,
>   0 clusters, 500 distinct run signatures**; rerun of seeds 1–5 → identical
>   SIGs. The anchors' SIGs match between the CI runner and the Docker tools
>   image, so determinism holds across hosts.
> - Triage has teeth: the WSTRB=0 mutant swept over 20 seeds → 20/20 FAIL in 2
>   scoreboard clusters (`SB: Atomic old H != expected H` ×11, `SB: Get beat N
>   data H != H` ×9), each with a `make uvm-sv-rand SEED= N=` repro.
> - The sweep found no failures, so there was no bug repro to promote. The corpus
>   holds 4 baseline anchors (seeds 1/42/100/999) gated by replay; a real repro
>   gets promoted via `uvm_rr.py promote` when the swarm finds one.
> - Railway: `docker/uvm-rr-swarm-task.md`; the Dockerfile now carries Verilator
>   5.050 + uvm-core (`uvm-builder` stage, `UVM_VERILATOR`/`UVM_HOME`), and the new
>   `tools-image` workflow publishes `dv-tools:tools-main` from `main`. Before this,
>   nothing published that tag, so `docker/Dockerfile.railway` had no base image.
>   `make uvm-sv-replay` passes inside the built image.
> - Merged (#45, #46). `tools-image` on `main` published
>   `ghcr.io/markrthomas/tilelink-to-axi4-bridge/dv-tools:tools-main` (and
>   `tools-ee82b769831f`). The package is linked to this repo and is **public
>   already**: it took the public repo's visibility, so there's no visibility step.
> - **Remaining owner step (Railway UI):** redeploy the batch service, and add a
>   swarm service with start command
>   `docker/entrypoint.sh swarm --task docker/uvm-rr-swarm-task.md`
>   (variables `CLAUDE_CODE_OAUTH_TOKEN`, `GITHUB_TOKEN`).

Model it on the existing random-regression tier (`test/random/`, `make rr*`)
and Swarm B (`make swarm-rr`, `docker/rr-swarm-task.md`) — same contract, new
stimulus front end. The random UVM sweep drives `make uvm-sv-rand` (and/or the
pyuvm `make uvm-rand`) across a seed range, same scoreboard, deterministic per
seed.

Reuse the rr contract verbatim so the existing manager/runner/triage/debugger
roles work unchanged:
- **runner:** build once (`make uvm-sv` to warm `obj_dir`), then sweep
  `uvm-sv-rand SEED=<base+i> N=<n>` for N jobs; write one JSONL line per job
  `{job, seed, config, status, signature, log, repro}`; exit non-zero iff any
  FAIL. `signature` = the first failing scoreboard line (e.g. `Get beat 0 data
  …`). `repro` = `make uvm-sv-rand SEED=<s> N=<n>`.
- **triage:** cluster FAILs by `signature`; one line + repro per cluster.
- **debugger:** root-cause one cluster from the log + a focused waveform
  (`verilator --trace`); fix TB/model issues in `verification/uvm/`; a DUT
  behaviour change is written up for the owner, never self-merged.
- **test-author:** promote each distinct repro into a corpus
  (`verification/uvm/corpus.json`, same schema as `test/random/corpus.json`);
  prove fail-before / pass-after; the replay of `"fixed": true` entries is the
  gate (`make uvm-sv-replay`, to be added mirroring `make rr-replay`).

Where it runs (same as the rr swarm): Railway swarm service
(`docker/entrypoint.sh swarm --task docker/rr-swarm-task.md`, or a new
`uvm-swarm-task.md` if the stimulus knobs diverge), image = the dv-tools
toolchain (Verilator 5.050 + uvm-core baked in so no per-run build). Results —
`runs/<UTC>-<sha>/` with the JSONL and logs — go to the **`metrics-data`**
branch, never to `main`, exactly as the batch/metrics flow already does.
Determinism + signatures are required (one seed twice → identical); the corpus
replay gates.

**Acceptance for the swarm step:** a seed sweep (e.g. 1–500) runs green or
produces clustered, reproducible signatures; at least one seed's repro is in
the corpus and gated by replay; `RR`-style determinism holds.

## 4. Open decisions for the owner
- Whether the SV-UVM full `--binary` smoke is a **hard gate** in CI or an
  advisory job gated only by `uvm-sv-lint` + the pyuvm tiers (depends on the
  runner budget once the Verilator/uvm-core caches are in place — measure it).
- Whether to converge the pyuvm and SV-UVM random tiers on one corpus schema or
  keep them separate (they share the scoreboard but not the sequence language).
- Upgrading the SV-UVM random sequence from `$urandom` to constrained
  `randomize()` once the chosen Verilator rev's constraint support is confirmed
  (the `$urandom` form is deliberate — maximally Verilator-portable today).

## 5. Doctrine (unchanged, applies to every step above)
Verify every claim against a real artifact ("no artifact = not verified").
Never weaken or skip a checker to get green; a skip is "not run", not a pass.
Keep the RTL assertion-free. DUT behaviour/interface changes are the owner's
call — write them up, do not self-merge. Branches `swarm/<date>-<topic>`; never
push to `main`, never force-push.
