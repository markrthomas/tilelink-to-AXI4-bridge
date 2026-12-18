#!/usr/bin/env bash
# gls.sh — T6 gate-level simulation (GLS) for the TileLink->AXI4 bridges (OSS, no PDK).
#
# The kit's default iverilog GLS gate does not apply to this block: its self-checking
# testbenches are C++ Verilator harnesses (test/cpp/tb_*.cpp), not Verilog directed TBs
# (see syn/gls/T6_PLAN.md). The OSS path for a Chisel/C++-TB block is to Verilate the
# synthesized GATE NETLIST (not the RTL) and reuse the existing C++ harness scoreboard:
#
#   1. Yosys-synthesize each top to a generic-gate netlist of `$_..._` primitives
#      (AND/OR/NOT/MUX + DFF/SDFF flops), flattened, written with `-noexpr` so the
#      cells are real instances (not behavioral assigns).
#   2. Verilate that netlist together with Yosys' `simcells.v` primitive models and the
#      SAME C++ testbench used for the RTL sim, top set to the netlist module.
#   3. PASS = the C++ harness scoreboard is clean against the gates (exit 0, 0 errors) —
#      the identical assertion the RTL sim uses, now proving the gate netlist.
#
# Only `simcells.v` (fine `$_` cells) is needed; `simlib.v` (word-level `$` cells) is not
# emitted by `-noexpr` here and contains primitives Verilator rejects (e.g. `tran`).
#
# Liberty-mapped / SDF-annotated (timing) GLS and STA remain needs-pdk (see T6_PLAN.md).
# Part of the tapeout-readiness program — see syn/SIGNOFF.md.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"; cd "$ROOT"

# Tops -> emitted SV (same per-top map as syn/synth.sh / syn/ppa/ppa.sh) and C++ TB.
declare -A SV=( [TLUHToAXI4]=generated/TLUHToAXI4.sv
                [TLULToAXILite]=generated/ulite/TLULToAXILite.sv
                [TLUCToAXI4]=generated/uc/TLUCToAXI4.sv )
declare -A TB=( [TLUHToAXI4]=test/cpp/tb_main.cpp
                [TLULToAXILite]=test/cpp/tb_ulite.cpp
                [TLUCToAXI4]=test/cpp/tb_uc.cpp )
TOPS="${TOPS:-TLUHToAXI4 TLULToAXILite TLUCToAXI4}"   # TLCToCHI excluded (coherence WIP), as in syn/synth.sh
OUT="${OUT:-syn/gls/reports}"; mkdir -p "$OUT"

command -v yosys     >/dev/null || { echo "[GLS] yosys not on PATH — SKIP (not run)";     exit 0; }
command -v verilator >/dev/null || { echo "[GLS] verilator not on PATH — SKIP (not run)"; exit 0; }
DAT="$(yosys-config --datdir)"
SIMCELLS="$DAT/simcells.v"
[ -f "$SIMCELLS" ] || { echo "[GLS] $SIMCELLS missing — SKIP (not run)"; exit 0; }

# Elaborate Chisel -> SV if the generated sources are missing (same as syn/ppa/ppa.sh).
[ -f generated/TLUHToAXI4.sv ] || { echo "[GLS] elaborating Chisel -> SV..."; make elab >/dev/null; }

rc=0
for TOP in $TOPS; do
  echo "[GLS] === $TOP ==="
  rfile="${SV[$TOP]:-}"; tb="${TB[$TOP]:-}"
  [ -n "$rfile" ] && [ -f "$rfile" ] || { echo "[GLS] $TOP: FAIL — no generated SV ($rfile)"; rc=1; continue; }
  [ -n "$tb" ] && [ -f "$tb" ]       || { echo "[GLS] $TOP: FAIL — no C++ TB ($tb)";          rc=1; continue; }

  net="$HERE/$TOP.gls.v"; synlog="$OUT/$TOP.gls.synth.log"
  bld="build_gls_$TOP"; rpt="$OUT/$TOP.gls.rpt"; runlog="$OUT/$TOP.gls.run.log"

  # 1. Synthesize to a generic-gate netlist (real `$_` cell instances via -noexpr).
  if ! yosys -q -l "$synlog" -p "
      read_verilog -sv $rfile
      hierarchy -check -top $TOP
      proc
      synth -top $TOP -flatten
      abc -g AND,OR,XOR,MUX
      clean
      write_verilog -noattr -noexpr $net
  "; then
    echo "[GLS] $TOP: FAIL — synthesis error (see $synlog)"; rc=1; continue
  fi
  if grep -qE '\$_DLATCH' "$net"; then
    echo "[GLS] $TOP: FAIL — inferred latch in netlist"; rc=1; continue
  fi
  cells=$(grep -coE '^\s+\\\$_[A-Z0-9_]+_ ' "$net" || true)

  # 2. Verilate the netlist + simcells.v + the SAME C++ TB, top = netlist module.
  rm -rf "$bld"
  if ! verilator --cc --exe --build --trace -Wall -Wno-fatal \
        -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
        --top-module "$TOP" -Mdir "$bld" -CFLAGS "-std=c++17 -O2" \
        -o "VGLS_$TOP" "$net" "$SIMCELLS" "$tb" > "$OUT/$TOP.gls.build.log" 2>&1; then
    echo "[GLS] $TOP: FAIL — Verilator build of netlist failed (see $OUT/$TOP.gls.build.log)"; rc=1; continue
  fi

  # 3. Run the C++ harness scoreboard against the gates. PASS = exit 0 (0 errors).
  if ( cd "$bld" && ./"VGLS_$TOP" ) > "$runlog" 2>&1; then st="PASS"; else st="FAIL"; rc=1; fi
  summary="$(grep -iE 'jobs|errors|PASS|FAIL' "$runlog" | tail -1)"
  {
    echo "# $TOP — T6 gate-level sim (GLS), OSS Verilator-netlist path"
    echo "# generated $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "  netlist ............. $net (${cells} generic-gate cell instances)"
    echo "  sim models .......... $SIMCELLS (Yosys \$_ primitives)"
    echo "  testbench ........... $tb (C++ Verilator harness scoreboard)"
    echo "  scoreboard .......... ${summary:-<no summary line>}"
    echo "  result .............. $st"
    echo "  timing GLS (SDF) .... needs-pdk (see T6_PLAN.md)"
  } > "$rpt"
  echo "[GLS] $TOP: $st — ${summary:-?} (report: $rpt)"
done

[ $rc -eq 0 ] && echo "[GLS] T6 gate-level sim clean for all tops (OSS Verilator-netlist; timing GLS = needs-pdk)."
exit $rc
