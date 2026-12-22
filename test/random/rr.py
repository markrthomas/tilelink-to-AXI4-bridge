#!/usr/bin/env python3
"""Random regression, triage and replay corpus for the TL-UH -> AXI4 bridge.

Driven by the rr swarm (.claude/agents/rr-*.md, task docker/rr-swarm-task.md):

    rr-runner -> rr-triage -> rr-debugger -> rr-test-author
      seeds        clusters     root cause      promote repro
         ^                                          |
         +-------------- rr-manager <---------------+

Commands (the names the swarm relies on -- keep them):

    rr.py build                              build the TL-UH Verilator sim once (= make build)
    rr.py run --n N --jobs J [--seed-base S] [--out DIR] [--timeout SEC]
                                             run N jobs (seed = S+i) -> DIR/results.jsonl
    rr.py triage DIR                         cluster FAILs by signature -> DIR/triage.json + summary
    rr.py promote DIR CLUSTER [--note TXT]   add a cluster's repro to corpus.json (fixed=false)
    rr.py fixed ID --by REF [--note TXT]     mark a corpus entry fixed=true (must then PASS in replay)
    rr.py replay [--jobs J]                  rerun every corpus.json entry; exit 1 if a fixed entry FAILs

The stimulus is the self-checking C++ scoreboard already in test/cpp/tb_main.cpp
(183 checks/run against the golden reference model). `+seed=N` reseeds its mt19937
(deterministic per seed -- run one seed twice, the logs are byte-identical). No RTL,
scoreboard or golden model is touched here.  Configs:
    seed-sweep   +seed only (the original sweep; corpus entries without "plusargs" replay this way)
    wide         (default) also draws the B1/B2 stimulus knobs per job from the seed:
                 +njobs (sweep length), +atomic_jobs, +a_stall_pct / +d_stall_pct (TL A/D back-pressure)
Each result/corpus entry records its exact plusargs, so `repro` replays the identical job.
"""
import argparse
import concurrent.futures as cf
import datetime
import json
import os
import random
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
BIN = os.path.join(ROOT, "build", "VTLUHToAXI4")
CORPUS = os.path.join(HERE, "corpus.json")
CONFIGS = ("wide", "seed-sweep")
# B1/B2 knob values for the "wide" config (README stimulus backlog); defaults are 100 / 24 / 0 / 0.
WIDE_CHOICES = {"njobs": (50, 100, 200, 400), "atomic_jobs": (8, 24, 32),
                "a_stall_pct": (0, 10, 30, 60), "d_stall_pct": (0, 10, 30, 60)}


def plusargs_for(config, seed):
    """Deterministic per (config, seed): the same job always gets the same knobs."""
    if config != "wide":
        return []
    r = random.Random(f"wide:{seed}")
    return [f"+{k}={r.choice(v)}" for k, v in WIDE_CHOICES.items()]

PASS_RE = re.compile(r"\*\*\* PASS:")


def build():
    subprocess.run(["make", "-C", ROOT, "build"], check=True)


def repro_cmd(seed, plusargs=()):
    return f"(cd build && ./VTLUHToAXI4 +seed={seed}{''.join(' ' + p for p in plusargs)})"


def signature(text, rc, timed_out):
    """First failing check, normalised so equal failures cluster (addresses/counts -> H/N)."""
    if timed_out:
        return "TIMEOUT"
    lines = [ln.strip() for ln in text.splitlines()]

    def norm(s):
        s = re.sub(r"0x[0-9a-fA-F]+", "H", s)
        s = re.sub(r"\b[0-9a-fA-F]{8,}\b", "H", s)
        return re.sub(r"\d+", "N", s)[:160]

    # Prefer the specific per-check failure (CHECK macro: "FAIL file:line: ...") over the
    # final "*** FAIL: N error(s)" tally, regardless of stdout/stderr interleaving; then a
    # Verilator runtime %Error, then the tally, then a bare exit code.
    for pat in (r"^FAIL \S+:\d+:", r"%Error", r"^\*\*\* FAIL"):
        for s in lines:
            if re.search(pat, s) and "0 errors" not in s:
                return norm(s)
    return f"EXIT_{rc}" if rc else "UNKNOWN_FAIL"


def run_job(job, outdir, timeout):
    """Run one (config, seed) job in its own dir; keep the waveform only on failure."""
    i, seed = job["job"], job["seed"]
    config, plus = job.get("config", "seed-sweep"), list(job.get("plusargs", []))
    d = os.path.join(outdir, f"j{i:05d}_s{seed}")
    os.makedirs(d, exist_ok=True)
    log = os.path.join(d, "run.log")
    rec = {"job": i, "seed": seed, "config": config, "plusargs": plus, "status": "FAIL",
           "signature": "", "log": os.path.relpath(log, ROOT), "repro": repro_cmd(seed, plus)}
    if not os.path.exists(BIN):
        rec["signature"] = "BUILD_MISSING (run `make rr-build`)"
        _write(log, "", rec["signature"])
        return rec
    cmd = [BIN, f"+seed={seed}"] + plus
    timed_out, rc, text = False, 0, ""
    try:
        p = subprocess.run(cmd, cwd=d, capture_output=True, text=True, timeout=timeout)
        rc, text = p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired as e:
        timed_out = True
        text = (e.stdout or "") if isinstance(e.stdout, str) else (e.stdout or b"").decode("replace", "replace")
    ok = rc == 0 and not timed_out and bool(PASS_RE.search(text)) and "*** FAIL" not in text
    _write(log, " ".join(cmd), text)
    vcd = os.path.join(d, "sim.vcd")
    if ok and os.path.exists(vcd):
        os.remove(vcd)                 # waveforms are only kept for failing jobs
    rec["status"] = "PASS" if ok else "FAIL"
    rec["signature"] = "" if ok else signature(text, rc, timed_out)
    return rec


def _write(log, cmd, text):
    with open(log, "w") as f:
        f.write((cmd + "\n" if cmd else "") + text)


# ---------------------------------------------------------------- run / triage
def cmd_run(a):
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%S_%fZ")
    out = a.out or os.path.join(HERE, "runs", ts)
    os.makedirs(out, exist_ok=True)
    seed_base = a.seed_base if a.seed_base is not None else random.SystemRandom().randrange(1, 2**30)
    jobs = [{"job": i, "seed": seed_base + i, "config": a.config,
             "plusargs": plusargs_for(a.config, seed_base + i)} for i in range(a.n)]
    results = os.path.join(out, "results.jsonl")
    with cf.ThreadPoolExecutor(a.jobs) as ex, open(results, "w") as f:
        for r in ex.map(lambda j: run_job(j, out, a.timeout), jobs):
            f.write(json.dumps(r) + "\n")
            f.flush()
    fail = sum(1 for ln in open(results) if '"status": "PASS"' not in ln)
    print(f"rr run: {out} config={a.config} seed_base={seed_base} jobs={a.n} fail={fail}")
    return 1 if fail else 0


def _load(run):
    return [json.loads(x) for x in open(os.path.join(run, "results.jsonl"))]


def cmd_triage(a):
    res = _load(a.dir)
    clusters = {}
    for r in res:
        if r["status"] != "PASS":
            clusters.setdefault(r["signature"], []).append(r)
    tri = []
    for n, sig in enumerate(sorted(clusters, key=lambda s: -len(clusters[s]))):
        rs = sorted(clusters[sig], key=lambda r: r["seed"])
        tri.append({"cluster": f"c{n}", "signature": sig, "count": len(rs),
                    "repro": {"seed": rs[0]["seed"], "cmd": rs[0]["repro"], "log": rs[0]["log"],
                              "config": rs[0].get("config", "seed-sweep"),
                              "plusargs": rs[0].get("plusargs", [])},
                    "seeds": [r["seed"] for r in rs][:20]})
    json.dump({"jobs": len(res), "failing": sum(c["count"] for c in tri), "clusters": tri},
              open(os.path.join(a.dir, "triage.json"), "w"), indent=1)
    print(f"rr triage: {len(res)} jobs, {sum(c['count'] for c in tri)} failing, {len(tri)} cluster(s)")
    for c in tri:
        print(f"  {c['cluster']}: x{c['count']}  {c['signature']}  repro: {c['repro']['cmd']}")
    return 0


# ----------------------------------------------------------------- corpus ops
def _corpus():
    return json.load(open(CORPUS)) if os.path.exists(CORPUS) else []


def _save(c):
    with open(CORPUS, "w") as f:
        json.dump(c, f, indent=1)
        f.write("\n")


def cmd_promote(a):
    tri = json.load(open(os.path.join(a.dir, "triage.json")))
    cl = next(c for c in tri["clusters"] if c["cluster"] == a.cluster)
    c = _corpus()
    new_id = f"rr{len(c) + 1:04d}"
    c.append({"id": new_id, "kind": "repro", "config": cl["repro"].get("config", "seed-sweep"),
              "plusargs": cl["repro"].get("plusargs", []), "seed": cl["repro"]["seed"],
              "signature": cl["signature"], "fixed": False, "note": a.note or "", "fixed_by": ""})
    _save(c)
    print(f"promoted {a.cluster} -> {new_id} (seed={cl['repro']['seed']})")
    return 0


def cmd_fixed(a):
    c = _corpus()
    e = next(x for x in c if x["id"] == a.id)
    e["fixed"], e["fixed_by"] = True, a.by
    if a.note:
        e["note"] = (e.get("note", "") + " | " + a.note).strip(" |")
    _save(c)
    print(f"{a.id} -> fixed=true (by {a.by})")
    return 0


def cmd_replay(a):
    c = _corpus()
    out = os.path.join(HERE, "runs", "replay")
    os.makedirs(out, exist_ok=True)
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        rs = list(ex.map(lambda ie: (ie[1], run_job({"job": ie[0], "seed": ie[1]["seed"],
                                                     "config": ie[1].get("config", "seed-sweep"),
                                                     "plusargs": ie[1].get("plusargs", [])},
                                                    out, a.timeout)), enumerate(c)))
    bad = 0
    for e, r in rs:
        gate = bool(e.get("fixed")) and r["status"] != "PASS"
        bad += gate
        tag = "GATE-FAIL " if gate else ("ok " if e.get("fixed") else "")
        plus = " ".join(e.get("plusargs", []))
        print(f"  {e['id']:8} fixed={str(bool(e.get('fixed'))):5} {r['status']:4} {tag}seed={e['seed']}"
              f"{' ' + plus if plus else ''} {r['signature']}")
    print(f"rr replay: {len(c)} corpus entries, {bad} gating failure(s)")
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser(description="TL-UH -> AXI4 random regression")
    sp = ap.add_subparsers(dest="cmd", required=True)
    sp.add_parser("build")
    r = sp.add_parser("run")
    r.add_argument("--n", type=int, default=20)
    r.add_argument("--jobs", type=int, default=4)
    r.add_argument("--seed-base", type=int)
    r.add_argument("--out")
    r.add_argument("--timeout", type=int, default=300)
    r.add_argument("--config", choices=CONFIGS, default="wide",
                   help="wide (default): also randomise the B1/B2 knobs per job; seed-sweep: +seed only")
    t = sp.add_parser("triage")
    t.add_argument("dir")
    p = sp.add_parser("promote")
    p.add_argument("dir")
    p.add_argument("cluster")
    p.add_argument("--note")
    fx = sp.add_parser("fixed")
    fx.add_argument("id")
    fx.add_argument("--by", required=True)
    fx.add_argument("--note")
    rp = sp.add_parser("replay")
    rp.add_argument("--jobs", type=int, default=4)
    rp.add_argument("--timeout", type=int, default=300)
    a = ap.parse_args()
    if a.cmd == "build":
        build()
        return 0
    return {"run": cmd_run, "triage": cmd_triage, "promote": cmd_promote,
            "fixed": cmd_fixed, "replay": cmd_replay}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
