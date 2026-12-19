# Next session: working on this repo from Claude (claude.ai) via GitHub

A Claude session on claude.ai works on this repo **through GitHub**: it clones
`markrthomas/tilelink-to-AXI4-bridge` into its cloud workspace, pushes
`swarm/<date>-<topic>` branches, opens PRs and verifies the work in **GitHub
Actions**. It cannot reach Mark's WSL `~/proj/tilelink_to_AXI4`, because the
desktop bridge sees only the Windows side. Read this file first, then
`CLAUDE.md`, then the section of `doc/UVM_SV_HANDOFF.md` you need.

Written 2026-12-19 after #45/#46/#47. State at that point: `main` = `c7fe2cf`,
all workflows green, no open PRs.

---

## 1. Where things stand

| area | state | evidence |
|---|---|---|
| pyuvm on Verilator (`make uvm`, `uvm-rand`) | in CI (`uvm` job) | CI run 50515003592 |
| SV-UVM env (`make uvm-sv`, `uvm-sv-rand`, `uvm-sv-det`, `uvm-sv-teeth`) | in CI; directed `UVM PASS: 22`, determinism + mutation proven | #45 |
| SV-UVM random tier (`uvm_rr.py`, `make uvm-sv-rr*`, `uvm-sv-replay`) | in CI (replay + 20-seed sweep); seeds 1–500 → 500/500 PASS, 500 distinct `UVM SIG`s | #46, uvm-sweep run 50518679494 |
| Toolchain image `ghcr.io/markrthomas/tilelink-to-axi4-bridge/dv-tools:tools-main` | built + published from `main` by `tools-image`; linked to this repo; public (inherits the repo's visibility) | tools-image run 50520440423 |
| Railway (batch + Swarm B on the UVM sweep) | **not set up yet**: no `metrics-data` branch exists | owner step, §4 |
| C++ random tier (`make rr*`) | done earlier; `RR_STATUS=present` | `test/random/README.md` |
| rocket-chip Diplomacy wrapper + TLFuzzer harness (`diplomatic/`, `make dip-*`) | in CI (`cocotb` job): seeds 1–5 PASS, mutant caught; found 3 atomic-engine bugs | #49, fixes #50 |

Bugs the full SV-UVM runs found (fixed; don't reintroduce them):
1. Reset was never released, so the directed test hung at the global timeout.
   `tb_uvm_top.sv` now ports `reset_dut()`.
2. `void'($urandom(seed))` doesn't reseed the thread RNG on Verilator, so every
   `+seed` ran the same stimulus. The fix is `process::self().srandom(seed)`.
   `make uvm-sv-det` and the pinned `UVM SIG`s in
   `verification/uvm/corpus.json` now catch a regression.

Atomic-engine bugs found by the Diplomacy harness (fixed in #50, also in TLUCToAXI4 by analogy):
1. `sARead`/`sABresp` advanced on any R/B handshake, not just the atomic's own ID.
2. An atomic reusing a still-streaming Get's source took the Get's last beat (TileLink frees a source at the
   *first* D beat).
3. The ALU computed over the whole beat, wrong for sub-word ADD/MIN/MAX. It's now `AtomicALU.scala`.

## 2. What the cloud session can and can't do (learned the hard way)

- **No local simulation.** The workspace's network allowlist blocks Maven
  (so no `sbt`/`make elab`), Verilator sources and GHCR. Don't try to build or
  run the DUT there. **CI is the simulator**: push a branch, open a PR to `main`
  (the workflows only run on PRs to `main` and on pushes to `main`), poll the
  runs, read the job logs.
- **GitHub API:** the session's `GH_TOKEN` is rejected, but the agent
  proxy authenticates requests without it. Use
  `env -u GH_TOKEN gh api repos/markrthomas/tilelink-to-axi4-bridge/...` for
  everything (runs, jobs, logs, PRs, comments, labels, merges); `gh pr create`
  etc. fail. Useful calls:
  - runs for a commit: `.../actions/runs?branch=<b>&per_page=10` then filter on `head_sha`
  - job log: `.../actions/jobs/<job_id>/logs` (grep it; don't dump it)
  - open a PR: `-X POST .../pulls -f title= -f head= -f base=main -F body=@file`
  - label: `.../issues/<n>/labels -f 'labels[]=uvm-sweep'`
  - squash-merge (owner-approved only): `-X PUT .../pulls/<n>/merge -f merge_method=squash -f sha=<head> -f commit_title='... (#n)'`
- **CI artifacts can't be downloaded** from the session (blob storage isn't allowlisted). Make targets print
  what you need into the job log instead (e.g. `tools/verr_context.sh`, the `dip-fuzz` probe/trace).
- **Maven Central sometimes rate-limits the runner** (HTTP 429 in sbt resolution). Wait for the run to finish,
  then `-X POST .../actions/runs/<id>/rerun-failed-jobs`.
- **git:** clone with `--depth 1`; push with `git -c push.negotiate=true push`.
  A shallow clone has no merge base, so merging `main` into a stacked branch
  "conflicts" on identical lines. First check that `git diff <old-head> origin/main`
  is empty, then take ours. **Never force-push**; merge instead of rebasing.
- **Workflow YAML:** lint before pushing (`pip install --break-system-packages
  actionlint-py && actionlint .github/workflows/*.yml`). A `: ` inside an
  unquoted step name makes GitHub reject the whole file, and the run shows as
  a 0-job failure on push.
- Polling CI: a warm `uvm` job takes about 6 min. A cold Verilator 5.050 build adds
  about 7 min (then it's cached). The full CI run takes about 10 min. Poll in a
  foreground loop of 30 s sleeps, under 10 min per call.

## 3. Working rules (from `CLAUDE.md` + how Mark works)

- Branch `swarm/<YYYY-MM-DD>-<topic>`, PR to `main`, commit trailer
  `Co-Authored-By: Claude <noreply@anthropic.com>`. Mark merges, or tells you
  to; history is **squash merges titled `... (#N)`**. Don't enable auto-merge
  here unless he asks.
- Verify every claim against a real artifact (run id + 3–10 line excerpt);
  "not run" is not a pass; never weaken a checker to get green; mutation-test
  any new env. DUT (Chisel, `src/main/scala/`) behaviour changes are written up
  for Mark, never merged by Claude.
- Update the docs in the same PR: `doc/UVM_SV_HANDOFF.md` status blocks,
  `verification/uvm/README.md`, `CLAUDE.md`, and the root `Makefile` `help:`
  lines for any new target.
- Kit-owned files (`docker/swarm.sh`, `swarm.mk`, `.github/workflows/swarm.yml`,
  `.claude/agents/*`, `metrics/` code) change in `markrthomas/dv-swarm-kit`,
  never here. `.claude/swarm.env` is protected: Mark edits it by hand.
- Metrics stay off the gate; Railway results go to `metrics-data`, never `main`.

## 4. Next work, in order

1. **Railway (Mark, in the Railway UI; Claude can't do this).** Redeploy the
   batch service (it now has a base image). Add a swarm service with the start
   command `docker/entrypoint.sh swarm --task docker/uvm-rr-swarm-task.md` and the
   variables `CLAUDE_CODE_OAUTH_TOKEN` and `GITHUB_TOKEN`. Claude's part afterwards:
   check that a `metrics-data` branch appears with `runs/<UTC>-<sha>/`, read
   `results.jsonl` / `triage.json` there, and act on any clusters (Swarm-B
   loop: triage → fix TB on a branch, or write up a DUT finding → promote with
   `uvm_rr.py promote` → `fixed` → `replay --pin`).
2. **Owner decisions** (`doc/UVM_SV_HANDOFF.md` §4; ask, don't decide):
   - whether `uvm` becomes a required check (branch protection; it's
     advisory now; measured cost is about 6 min warm);
   - whether the pyuvm and SV-UVM random tiers share one corpus schema;
   - **doctrine check:** `make uvm-sv-teeth` mutates a *copy* of the
     generated SV (`verification/uvm/mut/`; `generated/` is untouched). The
     `CLAUDE.md` rule says mutations go in the Scala. Ask whether the copy is
     acceptable or whether the WSTRB=0 mutation should move to a Scala-level
     knob.
3. **Widen the SV-UVM stimulus** (each its own PR, each re-proved with
   `uvm-sv-teeth`, `uvm-sv-det`, a `uvm-sweep` run, and a re-pin with a reason
   if the SIGs change):
   - constrained `randomize()` on `tluh_item` in place of `$urandom`, after first
     showing Verilator 5.050's constraint solver works on it;
   - a multi-outstanding random sequence (today's is single-outstanding, like
     pyuvm's `RandomSeq`). Reuse the C++ tier's lessons F1/F2 so the stimulus
     can't create false failures: partition source ids by engine, and keep
     read/write address windows disjoint.
4. **Diplomacy follow-ups:** a fuzz harness for the UC bridge, which has the #50 fixes by analogy only;
   diplomatic wrappers for the UL / decoder bridges; and a wider `dip-sweep` (more seeds, more
   `DIP_TXNS`) in `uvm-sweep` or on Railway.
5. **Small follow-ups:** the ccache hit rate on the verilated UVM C++ was about
   27% on a warm run (the absolute paths in Verilator output are the likely cause;
   try `CCACHE_BASEDIR` / `CCACHE_NOHASHDIR`). Confirm `+UVM_VERBOSITY` works
   under `UVM_NO_DPI` before telling the swarm to rely on it.

## 5. Map of what runs where

| workflow | when | runs |
|---|---|---|
| `ci.yml` | PR to `main`, push to `main` | regress, synth, cocotb, formal, chi, coverage, **uvm** (pyuvm + SV-UVM + replay + 20-seed sweep) |
| `uvm-sweep.yml` | Actions → Run workflow (seed_base/n/ntrans), or the `uvm-sweep` PR label (reruns on every push while labelled) | seeds 1–500 sweep, triage, determinism rerun, mutant-triage teeth |
| `tools-image.yml` | PRs/pushes touching `Dockerfile`, `verification/uvm/Makefile` or itself; manual | builds the `tools` stage and runs `make uvm-sv-replay` inside it; on `main` pushes `tools-<hash>` + `tools-main` |
| Railway | after §4.1 | batch gate (results on `metrics-data`), Swarm B on the UVM sweep |

Shared toolchain setup: `.github/actions/uvm-toolchain` (JDK/sbt,
cocotb/pyuvm, cached Verilator 5.050, cached uvm-core, ccache).

## 6. Kick-off prompt for the next session

> Continue work on my GitHub repo markrthomas/tilelink-to-AXI4-bridge. Read
> `doc/NEXT_SESSION.md` first, then `CLAUDE.md`. Work through GitHub (branch →
> PR → verify in Actions); ask me before merging. Start with item <N> of §4.
