#!/usr/bin/env bash
# freeze_check.sh — T0 reproducibility / toolchain-pin gate for the TileLink->AXI4 bridges.
#
# Sign-off is on the emitted SystemVerilog (`make elab` -> generated/), which is reproducible
# only for a fixed toolchain. This gate asserts the two freeze-independent properties that
# must hold for a spec freeze to be meaningful, WITHOUT locking the design itself (that final
# SV-hash lock is the owner's freeze action — see below):
#
#   1. TOOLCHAIN PIN — the live Chisel / Scala / sbt / firtool versions match doc/freeze.lock.
#      (firtool is read from the emitted SV header; it is resolved transitively by Chisel, so
#       asserting it here is what actually pins it and fails on toolchain drift.)
#   2. DETERMINISM — two independent `make elab` runs emit byte-identical SV.
#
# It also prints the current FREEZE DIGEST (sha256 over the sorted emitted *.sv). That digest
# is NOT gated: T0 is still open and the RTL may legitimately change until freeze. At freeze,
# the owner records the digest (e.g. in doc/design_contract.md / the contract-v1.0 tag) to
# lock the bytes. Until then this gate guards reproducibility, not a specific design.
#
# Doctrine: no artifact = not verified; a skip is "not run", not a pass.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"; cd "$ROOT"

LOCK="doc/freeze.lock"
[ -f "$LOCK" ] || { echo "[FREEZE] FAIL — $LOCK missing"; exit 1; }

get_lock() { grep -E "^$1=" "$LOCK" | head -1 | cut -d= -f2-; }
WANT_CHISEL="$(get_lock chisel)"; WANT_SCALA="$(get_lock scala)"
WANT_SBT="$(get_lock sbt)";       WANT_FIRTOOL="$(get_lock firtool)"

rc=0
fail() { echo "[FREEZE] FAIL — $1"; rc=1; }
ok()   { echo "[FREEZE] ok   — $1"; }

# --- 1. toolchain pin: live sources vs lock ---
GOT_CHISEL="$(grep -oE 'val chiselVersion[[:space:]]*=[[:space:]]*"[0-9][^"]*"' build.sbt | grep -oE '[0-9][0-9.]*' | head -1)"
GOT_SCALA="$(grep -oE 'scalaVersion[[:space:]]*:=[[:space:]]*"[0-9][^"]*"' build.sbt | grep -oE '[0-9][0-9.]*' | head -1)"
GOT_SBT="$(grep -oE 'sbt.version[[:space:]]*=[[:space:]]*[0-9.]+' project/build.properties | grep -oE '[0-9][0-9.]*' | head -1)"
[ "$GOT_CHISEL" = "$WANT_CHISEL" ] && ok "chisel $GOT_CHISEL" || fail "chisel: build.sbt=$GOT_CHISEL, lock=$WANT_CHISEL"
[ "$GOT_SCALA"  = "$WANT_SCALA"  ] && ok "scala $GOT_SCALA"   || fail "scala: build.sbt=$GOT_SCALA, lock=$WANT_SCALA"
[ "$GOT_SBT"    = "$WANT_SBT"    ] && ok "sbt $GOT_SBT"       || fail "sbt: build.properties=$GOT_SBT, lock=$WANT_SBT"

# Need the emitted SV to read firtool + hash. Elaborate if missing (same as the other gates).
[ -f generated/TLUHToAXI4.sv ] || { echo "[FREEZE] elaborating Chisel -> SV..."; make elab >/dev/null; }

GOT_FIRTOOL="$(grep -rhoE 'firtool-[0-9][0-9.]*' generated/ | sort -u | sed 's/firtool-//')"
if [ "$(printf '%s\n' "$GOT_FIRTOOL" | wc -l)" != "1" ]; then
  fail "firtool: emitted SV reports more than one version: $(echo $GOT_FIRTOOL | tr '\n' ' ')"
elif [ "$GOT_FIRTOOL" = "$WANT_FIRTOOL" ]; then ok "firtool $GOT_FIRTOOL"
else fail "firtool: emitted SV=$GOT_FIRTOOL, lock=$WANT_FIRTOOL"; fi

digest() { find generated -name '*.sv' | sort | xargs sha256sum | sha256sum | awk '{print $1}'; }
D1="$(digest)"

# --- 2. determinism: a second elaboration must be byte-identical ---
echo "[FREEZE] re-elaborating to confirm determinism..."
if make elab >/dev/null 2>&1; then
  D2="$(digest)"
  [ "$D1" = "$D2" ] && ok "deterministic (two elaborations byte-identical)" \
                    || fail "non-deterministic: $D1 != $D2 across two make elab runs"
else
  fail "second 'make elab' did not complete"
fi

echo "[FREEZE] FREEZE DIGEST (sha256 of sorted emitted *.sv) = ${D2:-$D1}"
echo "[FREEZE] (digest is informational — not gated until the owner locks it at T0 freeze)"
[ $rc -eq 0 ] && echo "[FREEZE] T0 reproducibility gate PASS — toolchain pinned + elaboration deterministic."
exit $rc
