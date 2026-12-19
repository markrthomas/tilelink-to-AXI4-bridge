#!/usr/bin/env python3
"""SV-UVM random regression, triage and replay corpus for TLUHToAXI4.

The SystemVerilog-UVM front end (verification/uvm/, tluh_rand_test) on the same
contract as the C++ tier's test/random/rr.py, so the Swarm-B roles
(rr-runner -> rr-triage -> rr-debugger -> rr-test-author, under rr-manager) work
on it unchanged.  See doc/UVM_SV_HANDOFF.md step C.

    uvm_rr.py build                          build obj_dir/Vtb_uvm_top once (= make -C verification/uvm build)
    uvm_rr.py run --n N --jobs J [--seed-base S] [--ntrans T] [--out DIR] [--timeout SEC]
                                             run N jobs (seed = S+i, T txns each) -> DIR/results.jsonl
    uvm_rr.py triage DIR                     cluster FAILs by signature -> DIR/triage.json + summary
    uvm_rr.py promote DIR CLUSTER [--note TXT]
                                             add a cluster's repro to corpus.json (fixed=false)
    uvm_rr.py fixed ID --by REF [--note TXT] mark a corpus entry fixed=true (must then PASS in replay)
    uvm_rr.py replay [--jobs J] [--pin]      rerun corpus.json; exit 1 if a fixed entry FAILs or its
                                             pinned run signature changed (--pin records the current ones)

Checker: the env's own scoreboard (byte-exact reference memory, every TL-D
response re-derived) - this script only runs it and reads the verdict.  A job
PASSes iff the binary exits 0, prints "UVM PASS", and reports no UVM_ERROR or
UVM_FATAL.  Every run also prints "UVM SIG <hex>": an FNV-1a fold of every
checked transaction.  Same (seed, ntrans) => same SIG, on any host; replay
gates on that, so determinism is checked, not assumed.

Signatures for clustering: the first scoreboard/AXI UVM_ERROR, else a
UVM_FATAL id (TIMEOUT = hang), else a Verilator %Error, normalised so the same
failure on different addresses/data clusters together.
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
# UVM_RR_BIN overrides the binary (e.g. obj_dir_mut/Vtb_uvm_top to show triage clusters a known mutant).
BIN = os.environ.get("UVM_RR_BIN") or os.path.join(HERE, "obj_dir", "Vtb_uvm_top")
CORPUS = os.path.join(HERE, "corpus.json")
DEFAULT_NTRANS = 200

PASS_RE = re.compile(r"^UVM PASS:", re.M)
SIG_RE = re.compile(r"^UVM SIG:\s*([0-9a-fA-F]+)", re.M)
COUNT_RE = re.compile(r"^(UVM_ERROR|UVM_FATAL)\s*:\s*(\d+)", re.M)


def config_name(ntrans):
    return f"rand-n{ntrans}"


def build():
    subprocess.run(["make", "-C", ROOT, "uvm-sv-lint"], check=True)   # elab + fast structural check first
    subprocess.run(["make", "-C", HERE, "build"], check=True)


def repro_cmd(seed, ntrans):
    return f"make uvm-sv-rand SEED={seed} N={ntrans}"


def _norm(s):
    s = re.sub(r"0x[0-9a-fA-F]+", "H", s)
    s = re.sub(r"\b[0-9a-fA-F]{8,}\b", "H", s)
    return re.sub(r"\d+", "N", s)[:160]


def signature(text, rc, timed_out):
    if timed_out:
        return "HOST_TIMEOUT"
    for ln in text.splitlines():                       # first UVM_ERROR, message part only
        m = re.match(r"^UVM_ERROR\b.*?\[(\w+)\]\s*(.*)$", ln.strip())
        if m:
            msg = re.sub(r"\s*\(TL op=.*\)\s*$", "", m.group(2))   # drop the per-item detail tail
            return _norm(f"{m.group(1)}: {msg}")
    for ln in text.splitlines():
        m = re.match(r"^UVM_FATAL\b.*?\[(\w+)\]", ln.strip())
        if m:
            return f"FATAL {m.group(1)}"
    for ln in text.splitlines():
        if "%Error" in ln:
            return _norm(ln.strip())
    if not PASS_RE.search(text):
        return f"NO_VERDICT_EXIT_{rc}"
    return f"EXIT_{rc}" if rc else "UNKNOWN_FAIL"


def run_one(seed, ntrans, d, timeout):
    """Run one (seed, ntrans) in dir d.  Returns (ok, sig, signature, logpath)."""
    os.makedirs(d, exist_ok=True)
    log = os.path.join(d, "run.log")
    if not os.path.exists(BIN):
        msg = "BUILD_MISSING (run `make uvm-sv-rr-build`)"
        open(log, "w").write(msg + "\n")
        return False, "", msg, log
    cmd = [BIN, "+UVM_TESTNAME=tluh_rand_test", f"+ntrans={ntrans}", f"+seed={seed}",
           "+UVM_NO_RELNOTES"]
    timed_out, rc, text = False, 0, ""
    try:
        p = subprocess.run(cmd, cwd=d, capture_output=True, text=True, timeout=timeout)
        rc, text = p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired as e:
        timed_out = True
        out = e.stdout or ""
        text = out if isinstance(out, str) else out.decode("utf-8", "replace")
    with open(log, "w") as f:
        f.write(" ".join(cmd) + "\n" + text)
    counts = {k: int(v) for k, v in COUNT_RE.findall(text)}
    ok = (rc == 0 and not timed_out and bool(PASS_RE.search(text))
          and counts.get("UVM_ERROR", 0) == 0 and counts.get("UVM_FATAL", 0) == 0)
    m = SIG_RE.search(text)
    return ok, (m.group(1).lower() if m else ""), ("" if ok else signature(text, rc, timed_out)), log


def run_job(job, outdir, ntrans, timeout):
    i, seed = job["job"], job["seed"]
    d = os.path.join(outdir, f"j{i:05d}_s{seed}")
    ok, sig, fsig, log = run_one(seed, ntrans, d, timeout)
    return {"job": i, "seed": seed, "config": config_name(ntrans), "ntrans": ntrans,
            "status": "PASS" if ok else "FAIL", "signature": fsig, "sig": sig,
            "log": os.path.relpath(log, ROOT), "repro": repro_cmd(seed, ntrans)}


# ---------------------------------------------------------------- run / triage
def cmd_run(a):
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%S_%fZ")
    out = a.out or os.path.join(HERE, "runs", ts)
    os.makedirs(out, exist_ok=True)
    seed_base = a.seed_base if a.seed_base is not None else random.SystemRandom().randrange(1, 2**30)
    jobs = [{"job": i, "seed": seed_base + i} for i in range(a.n)]
    results = os.path.join(out, "results.jsonl")
    with cf.ThreadPoolExecutor(a.jobs) as ex, open(results, "w") as f:
        for r in ex.map(lambda j: run_job(j, out, a.ntrans, a.timeout), jobs):
            f.write(json.dumps(r) + "\n")
            f.flush()
    res = _load(out)
    fail = sum(r["status"] != "PASS" for r in res)
    sigs = {r["sig"] for r in res if r["sig"]}
    print(f"uvm-rr run: {out} seed_base={seed_base} jobs={a.n} ntrans={a.ntrans} "
          f"fail={fail} distinct_sigs={len(sigs)}")
    if len(sigs) < sum(1 for r in res if r["sig"]):
        print("uvm-rr run: WARNING - two different seeds produced the same run signature")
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
                    "repro": {"seed": rs[0]["seed"], "ntrans": rs[0]["ntrans"],
                              "cmd": rs[0]["repro"], "log": rs[0]["log"]},
                    "seeds": [r["seed"] for r in rs][:20]})
    json.dump({"jobs": len(res), "failing": sum(c["count"] for c in tri), "clusters": tri},
              open(os.path.join(a.dir, "triage.json"), "w"), indent=1)
    print(f"uvm-rr triage: {len(res)} jobs, {sum(c['count'] for c in tri)} failing, {len(tri)} cluster(s)")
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
    new_id = f"uvm{sum(1 for e in c if e['id'].startswith('uvm')) + 1:04d}"
    c.append({"id": new_id, "kind": "repro", "config": config_name(cl["repro"]["ntrans"]),
              "seed": cl["repro"]["seed"], "ntrans": cl["repro"]["ntrans"],
              "signature": cl["signature"], "sig": "", "fixed": False,
              "note": a.note or "", "fixed_by": ""})
    _save(c)
    print(f"promoted {a.cluster} -> {new_id} (seed={cl['repro']['seed']} ntrans={cl['repro']['ntrans']})")
    return 0


def cmd_fixed(a):
    c = _corpus()
    e = next(x for x in c if x["id"] == a.id)
    e["fixed"], e["fixed_by"] = True, a.by
    if a.note:
        e["note"] = (e.get("note", "") + " | " + a.note).strip(" |")
    _save(c)
    print(f"{a.id} -> fixed=true (by {a.by}); run `uvm_rr.py replay --pin` to record its run signature")
    return 0


def cmd_replay(a):
    c = _corpus()
    out = os.path.join(HERE, "runs", "replay")

    def one(e):
        ok, sig, fsig, _ = run_one(e["seed"], e.get("ntrans", DEFAULT_NTRANS),
                                   os.path.join(out, e["id"]), a.timeout)
        return e, ok, sig, fsig

    with cf.ThreadPoolExecutor(a.jobs) as ex:
        rs = list(ex.map(one, c))
    bad = 0
    for e, ok, sig, fsig in rs:
        fixed = bool(e.get("fixed"))
        pinned = e.get("sig", "")
        drift = bool(fixed and ok and pinned and sig != pinned)
        gate = fixed and (not ok or drift)
        bad += gate
        if a.pin and fixed and ok:
            e["sig"] = sig
        tag = "GATE-FAIL " if gate else ("ok " if fixed else "")
        why = f"SIG {sig} != pinned {pinned}" if drift else fsig
        print(f"  {e['id']:8} fixed={str(fixed):5} {'PASS' if ok else 'FAIL'} {tag}"
              f"seed={e['seed']} ntrans={e.get('ntrans', DEFAULT_NTRANS)} sig={sig or '-'} {why}")
    if a.pin:
        _save(c)
        print("uvm-rr replay: pinned the run signatures of the passing fixed entries")
    print(f"uvm-rr replay: {len(c)} corpus entries, {bad} gating failure(s)")
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser(description="TL-UH -> AXI4 SV-UVM random regression")
    sp = ap.add_subparsers(dest="cmd", required=True)
    sp.add_parser("build")
    r = sp.add_parser("run")
    r.add_argument("--n", type=int, default=20)
    r.add_argument("--jobs", type=int, default=4)
    r.add_argument("--seed-base", type=int)
    r.add_argument("--ntrans", type=int, default=DEFAULT_NTRANS)
    r.add_argument("--out")
    r.add_argument("--timeout", type=int, default=300)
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
    rp.add_argument("--pin", action="store_true")
    a = ap.parse_args()
    if a.cmd == "build":
        build()
        return 0
    return {"run": cmd_run, "triage": cmd_triage, "promote": cmd_promote,
            "fixed": cmd_fixed, "replay": cmd_replay}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
