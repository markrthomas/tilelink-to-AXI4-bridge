# CLAUDE.md — working conventions for this repo

## Agent swarms (repo notes)
The swarm itself is the shared kit described in the block below; this repo's profile is `.claude/swarm.env`
(envs: `sim cocotb sim-chi cocotb-chi`; gate: `make check`). The DUT is **Chisel**: edit `src/main/scala/`, then
`make elab` regenerates `generated/*.sv` (git-ignored) - never edit or mutate generated SV; mutations go in the Scala.
The Dockerfile's `tools` stage is built and smoke-tested by the `tools-image` workflow (first built 2026-12-19); from
`main` it publishes `ghcr.io/markrthomas/tilelink-to-axi4-bridge/dv-tools:tools-main` (linked to this repo, public via
the repo), the base `docker/Dockerfile.railway` starts from.
Railway runs two services from this repo: the **batch** `tilelink-to-AXI4-bridge` (`make ci` + metrics -> `metrics-data`;
first green run 2026-12-21 after the image took Yosys from the CI-pinned OSS CAD Suite) and **Swarm B** `tilelink-swarm-b`
(`entrypoint.sh swarm --task docker/rr-swarm-task.md`, `docker/Dockerfile.railway`; variables `WITH_CLAUDE=1` - a build
arg that adds Claude Code + gh - `CLAUDE_CODE_OAUTH_TOKEN`, and a `GITHUB_TOKEN` with Contents + Pull requests write).
Railway: this repo's service(s) `tilelink-to-AXI4-bridge` (batch) and `tilelink-swarm-b` live in the one Railway project `GitHub-Container-Runs`, whose settings are Infrastructure as Code in **dv-swarm-kit's `.railway/railway.ts`** (one file for the whole project; `railway.toml` stops being read 2027-01-01). Never add a `.railway/railway.ts` to this repo (applied, it would drop the other repos' services) and don't run `railway config pull` here; change Railway settings in the kit file (dv-swarm-kit `docs/railway-iac.md`).  `tools-image` smoke-builds the swarm image.

## Random regression (`test/random/`, `make rr*`)
The random tier exists now (bootstrapped 2026-12-18; **set `RR_STATUS=present` in `.claude/swarm.env`** — that file
is protected, so flip it by hand). `test/random/rr.py` sweeps `tb_main.cpp`'s `+seed` (the existing TL-UH scoreboard,
183 self-checks/run against the golden model — no new/weaker checker), deterministic per seed. Targets:
`make rr-build`, `make rr N=<jobs> JOBS=<parallel> [SEED=<base>]`, `make rr-triage RUN=<dir>`, `make rr-replay`
(reruns `test/random/corpus.json`; gates on entries with `"fixed": true`; part of `make ci`). `make stress` =
`rr-replay`. `runs/` is git-ignored; `rr.py`, `corpus.json`, `README.md` are tracked. Swarm B (`make swarm-rr`)
drives the runner→triage→debugger→test-author loop. Findings **F1** (source-id response mis-pairing) and **F2**
(concurrent same-address read/write hazard) were both fixed in `tb_main.cpp` as stimulus bugs (no DUT change):
the sweep partitions source ids by engine family and uses disjoint read/write address halves, so no two concurrent
transactions share a source id or alias an address. All seeds 1-500 PASS; corpus `rr0001-4` gate it. Stimulus backlog B1/B2 landed 2026-12-22:
`+njobs` / `+atomic_jobs` / `+a_stall_pct` / `+d_stall_pct` (default = byte-identical old TB); `rr.py run` defaults to
`--config wide` (knobs drawn per seed, recorded as `plusargs`); anchors `wide0001-4` gate them. **F3** (drain local-error requests before the sweep, `rr0014`) and **F4** (atomic Put/Atomic shared a
source) were TB fixes; `TLDriver` now has a **source-reuse monitor** that fails any request on a source still in flight. See `test/random/README.md`.

## UVM tier (`verification/uvm/`, `cocotb/` on Verilator)
SV-UVM env (Accellera uvm-core on Verilator **5.050** from source - apt Verilator can't compile uvm-core; the
formal/chi 5.047 pins stay separate). In the Docker image the UVM Verilator is `UVM_VERILATOR` (off PATH) and uvm-core
is `UVM_HOME`; CI's `uvm` job builds/caches its own (`.github/actions/uvm-toolchain`). Targets: `uvm-sv-lint`, `uvm-sv`,
`uvm-sv-rand SEED= N=`, `uvm-sv-det`, `uvm-sv-teeth`, and the random tier `uvm-sv-rr` / `uvm-sv-rr-triage` /
`uvm-sv-replay` (`verification/uvm/uvm_rr.py`, rr.py's contract; corpus replay gates on the pinned `UVM SIG`). Broad
sweeps: the `uvm-sweep` workflow (on demand / `uvm-sweep` PR label) or Railway Swarm B with
`docker/uvm-rr-swarm-task.md` (`make swarm-uvm-rr`). Status + history: `doc/UVM_SV_HANDOFF.md`.
A claude.ai session working via GitHub (no local sim; CI is the simulator): start with `doc/NEXT_SESSION.md`.

## rocket-chip Diplomacy wrapper (`diplomatic/`, `make dip-*`)
`TLUHToAXI4Diplomatic` = rocket-chip `MixedAdapterNode(TLImp, AXI4Imp)` around `generated/TLUHToAXI4.sv` as a BlackBox.
**Separate sbt build** (rocket-chip master is Chisel 6.7.0-only, unpublished; pinned `ROCKETCHIP_SHA`, checkout in
`diplomatic/third_party/` via `make rocketchip-src`); the root build/`make elab` never load it. `make dip-fuzz` /
`dip-sweep` run rocket-chip's TLFuzzer -> TLRAMModel -> bridge -> AXI4RAM with TLMonitors (the harness asserts are
TB-side; the RTL stays assertion-free); `dip-teeth` = WSTRB=0 mutant; all in CI's `cocotb` job. It found three
atomic-engine bugs (fixed in #50). Details: `diplomatic/README.md`.

<!-- swarm-kit:begin (managed by markrthomas/dv-swarm-kit sync.sh — edit the kit, not this block) -->
## Agent swarms, run targets and tokens (swarm-kit)

This repo carries the shared **DV swarm kit** (`markrthomas/dv-swarm-kit`, version in `.claude/swarm-kit.version`).
Its repo-specific settings are **`.claude/swarm.env`** (`make swarm-profile` prints them); everything else in the
kit is identical across repos — change it in the kit and re-sync, never fork it here.

- **Swarm A** — end-to-end re-verification: `make swarm` (`docker/swarm-task.md`; swarm-manager + one
  dv-env-tester per `DV_ENVS` entry + infra-agent + dv-runner).
- **Swarm B** — random regression: `make swarm-rr` (`docker/rr-swarm-task.md`; rr-manager + rr-runner / rr-triage /
  rr-debugger / rr-test-author). With `RR_STATUS=bootstrap` it first builds `make rr-build/rr/rr-triage/rr-replay`
  (the `rr-bootstrap` skill), then flips the flag to `present`.
- **Plan-driven swarm** — write `docs/SWARM_PLAN.md` with front-matter `status: ready` and push it to `main`
  (`.github/workflows/plan-swarm.yml` runs `docker/plan-swarm-task.md`; reset to `status: draft` after it lands).
- Model provider: `SWARM_MODEL_PROVIDER=anthropic` (default) or `kimi` (`docker/provider-env.sh`; kimi sends repo
  contents to Moonshot - never for proprietary IP). One-off headless task: `docker/entrypoint.sh agent "<task>"`.
- Status board: `make board`; workers report via `python3 tools/swarm/board.py` (the `board-report` skill).
- Heavy targets (`HEAVY_TARGETS`) run one at a time: `make heavy T=<target>`. Headless Bash is limited to
  `.claude/settings.json`. `make swarm-dry` shows what a swarm run would execute; `make swarm-kit-check` checks drift.

Doctrine (all agents): verify every claim against a real artifact ("no artifact = not verified"); never weaken or skip
a checker to get green; a skip is "not run", not a pass; keep the RTL assertion-free; DUT behaviour changes are the
owner's call (write them up, don't merge them); branches `swarm/<date>-<topic>`; never push to `main`, never force-push.
Return findings as verdict + evidence (file:line / command + 3-10 line excerpt) + next step — no log dumps.

**Where it runs** (same image everywhere: the Dockerfile `tools` stage, plus the repo for `full`):
| where | how | credentials |
|---|---|---|
| GitHub Actions | Actions → **swarm** → Run workflow (task: Swarm A or B) | repo secret `CLAUDE_CODE_OAUTH_TOKEN` |
| Codespaces | open a Codespace (`.devcontainer/`), then `make swarm`, `make swarm-rr` or `make batch` | Codespaces secret `CLAUDE_CODE_OAUTH_TOKEN`; `GITHUB_TOKEN` is injected |
| Railway | batch service built from `railway.toml` (`docker/Dockerfile.railway` = CI's public `dv-tools:tools-main` toolchain + the repo; on demand: Redeploy, or a non-docs push); swarm service: start command `docker/entrypoint.sh swarm [--task docker/rr-swarm-task.md]` | service variables `CLAUDE_CODE_OAUTH_TOKEN` (swarm only) and `GITHUB_TOKEN` (fine-grained PAT: this repo, Contents read+write) |

**DV metrics + dashboard** (`metrics/`, kit-owned code; this repo's `metrics/metrics.json` says what it measures):
`make metrics` (runs + measures `METRICS_FLOWS`, parses real artifacts, runs an out-of-gate yosys generic synth +
verilator lint into `metrics/metrics.db`: verification / design / compute / AI domains incl. tokens and cost per
changed line, advisory regression flags),
`make dashboard` (`metrics/dashboard.html`), `make rr-metrics RUN=..`, `make railway-import`. Every value is measured / estimated /
not_attributable; a missing artifact is NOT_RUN, never filled in. Metrics are **not on the gate**: never add them to
`regress`/`check`/`ci`, never make a DV env do extra work for a number. `METRICS_IMPL=repo` = the repo keeps its own
collector. Details: `metrics/README.md`.

Batch results go to the `metrics-data` branch (`runs/<UTC>-<sha>/`), never to `main`: automatically on Railway
(when `GITHUB_TOKEN` is set), elsewhere only with `PUBLISH_METRICS=1`. Tokens live only in
GitHub/Codespaces/Railway secret stores — never in the repo, the image, a log or a chat.
<!-- swarm-kit:end -->
