# TLUHToAXI4 build / sim / lint / coverage
# Run `make` with no arguments to print the target list.

SHELL := /bin/bash

GEN_DIR   := generated
SV        := $(GEN_DIR)/TLUHToAXI4.sv

# Address-decoded variant — emitted alongside the standalone bridge in
# $(GEN_DIR)/decoder/.  Lint-only validation today; full TB is a follow-up.
DECODER_DIR := $(GEN_DIR)/decoder
DECODER_SV  := $(DECODER_DIR)/TLUHToAXI4Decoder.sv $(DECODER_DIR)/TLUHToAXI4.sv
WIDTHS      := 32 64 128 256
WIDTH_DIR   := $(GEN_DIR)/widths

# TL-UL → AXI4-Lite variant — emitted alongside the standalone bridge in
# $(GEN_DIR)/ulite/.  Lint + Verilator TB + formal + cocotb parity targets
# below mirror the TL-UH bridge's verification surface.
ULITE_DIR := $(GEN_DIR)/ulite
ULITE_SV  := $(ULITE_DIR)/TLULToAXILite.sv

# TL-UC → AXI4 variant — emitted to $(GEN_DIR)/uc/.  TL-C wire shape
# (A/B/C/D/E) with no coherence; AXI4 downstream.  Carries TL-UH
# opcodes + AcquireBlock/AcquirePerm/Release/ReleaseData.
UC_DIR := $(GEN_DIR)/uc
UC_SV  := $(UC_DIR)/TLUCToAXI4.sv

# TL-C → CHI Issue-E variant — emitted to $(GEN_DIR)/chi/.  Stage 1
# skeleton only (lint-clean, no functional behavior).  See
# doc/CHI_PLAN.md for the roadmap and doc/DESIGN_SPEC_CHI.md for the
# protocol mapping.
CHI_DIR := $(GEN_DIR)/chi
CHI_SV  := $(CHI_DIR)/TLCToCHI.sv

SBT       := sbt
VERILATOR := verilator

TB_SRC      := test/cpp/tb_main.cpp
ULITE_TB    := test/cpp/tb_ulite.cpp
UC_TB       := test/cpp/tb_uc.cpp
CHI_TB      := test/cpp/tb_chi.cpp
BUILD_DIR   := build
ULITE_BUILD := build_ulite
UC_BUILD    := build_uc
CHI_BUILD   := build_chi
COV_DIR     := build_cov
CHI_COV_DIR := build_cov_chi
SIM_EXE     := $(BUILD_DIR)/VTLUHToAXI4
ULITE_EXE   := $(ULITE_BUILD)/VTLULToAXILite
UC_EXE      := $(UC_BUILD)/VTLUCToAXI4
CHI_EXE     := $(CHI_BUILD)/VTLCToCHI
COV_EXE     := $(COV_DIR)/VTLUHToAXI4
CHI_COV_EXE := $(CHI_COV_DIR)/VTLCToCHI
COV_INFO    := coverage.info
CHI_COV_INFO := coverage_chi.info

# Five UNUSEDSIGNAL warnings are expected and intentional:
#   io_tl_a_bits_param, io_tl_a_bits_corrupt  — TL fields the bridge ignores
#   io_axi_b_bits_id,   io_axi_r_bits_id      — bridge uses latched a_source
#   regAddr[2:0]                              — masked off by bus alignment
LINT_SUPPRESS := -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM

LINT_FLAGS := \
    --lint-only \
    -Wall \
    $(LINT_SUPPRESS) \
    --top-module TLUHToAXI4

VERILATOR_FLAGS := \
    --cc \
    --exe \
    --build \
    --trace \
    -Wall \
    -Wno-fatal \
    $(LINT_SUPPRESS) \
    --top-module TLUHToAXI4 \
    -Mdir $(BUILD_DIR) \
    -CFLAGS "-std=c++17 -O2"

COV_FLAGS := \
    --cc \
    --exe \
    --build \
    --coverage \
    --trace \
    -Wall \
    -Wno-fatal \
    $(LINT_SUPPRESS) \
    --top-module TLUHToAXI4 \
    -Mdir $(COV_DIR) \
    -CFLAGS "-std=c++17 -O2"

CHI_COV_FLAGS := \
    --cc \
    --exe \
    --build \
    --coverage \
    --trace \
    -Wall \
    -Wno-fatal \
    $(LINT_SUPPRESS) \
    --top-module TLCToCHI \
    -Mdir $(CHI_COV_DIR) \
    -CFLAGS "-std=c++17 -O2"

ULITE_VERILATOR_FLAGS := \
    --cc \
    --exe \
    --build \
    --trace \
    -Wall \
    -Wno-fatal \
    $(LINT_SUPPRESS) \
    --top-module TLULToAXILite \
    -Mdir $(ULITE_BUILD) \
    -CFLAGS "-std=c++17 -O2"

UC_VERILATOR_FLAGS := \
    --cc \
    --exe \
    --build \
    --trace \
    -Wall \
    -Wno-fatal \
    $(LINT_SUPPRESS) \
    --top-module TLUCToAXI4 \
    -Mdir $(UC_BUILD) \
    -CFLAGS "-std=c++17 -O2"

CHI_VERILATOR_FLAGS := \
    --cc \
    --exe \
    --build \
    --trace \
    -Wall \
    -Wno-fatal \
    $(LINT_SUPPRESS) \
    --top-module TLCToCHI \
    -Mdir $(CHI_BUILD) \
    -CFLAGS "-std=c++17 -O2"

.PHONY: help all elab elab-widths build sim run syn dft lp ppa gls freeze-check pkg lint lint-decoder lint-widths lint-ulite lint-uc lint-chi \
        check \
        build-ulite sim-ulite cocotb-ulite formal-ulite regress regress-ulite \
        build-uc sim-uc cocotb-uc formal-uc regress-uc \
        build-chi sim-chi cocotb-chi formal-chi regress-chi coverage-chi \
        coverage cov-report formal cocotb wave wave-formal wave-bmc ci clean

# ---- Waveform viewer ----
# Override on the command line, e.g. `make wave WAVE_VIEWER=surfer`.
WAVE_VIEWER ?= gtkwave
# Default trace path — `make wave WAVE_FILE=foo.vcd` opens an arbitrary VCD.
WAVE_FILE   ?= sim.vcd
# Curated GTKWave layout: groups the TLUHToAXI4 top-level interface by
# function (clock/reset, FSM, TL-A, TL-D, AXI AW/W/B/AR/R) so `make wave`
# opens with a readable signal set instead of an empty SST pane. Only
# applied when the viewer is gtkwave itself (other viewers don't read
# .gtkw save files).
WAVE_GTKW   ?= verification/waves/tluhtoaxi4.gtkw
BMC_TRACE   := verification/formal/tluhtoaxi4_bmc/engine_0/trace.vcd
COVER_TRACE := verification/formal/tluhtoaxi4_cover/engine_0/trace0.vcd

.DEFAULT_GOAL := help

help:
	@echo "TLUHToAXI4 — available targets:"
	@echo ""
	@echo "  elab          Chisel -> SystemVerilog into generated/"
	@echo "  elab-widths   Elaborate the parameterized data-width sweep"
	@echo "  build         Verilator TB build (no run)"
	@echo "  sim           elab + build + run the Verilator TB"
	@echo "  run           alias for sim"
	@echo "  lint          Verilator --lint-only on the emitted SV"
	@echo "  lint-decoder  Lint the address-decoded bridge variant"
	@echo "  lint-widths   Lint each dataBits in the width sweep"
	@echo "  lint-ulite    Lint the TL-UL -> AXI4-Lite bridge variant"
	@echo "  build-ulite   Verilator TB build for the AXI-Lite bridge (no run)"
	@echo "  sim-ulite     Build + run the TL-UL -> AXI4-Lite Verilator TB"
	@echo "  formal-ulite  SymbiYosys BMC + cover for the AXI-Lite bridge"
	@echo "  cocotb-ulite  cocotb directed tests for the AXI-Lite bridge"
	@echo "  lint-uc       Lint the TL-UC (via TL-C) -> AXI4 bridge variant"
	@echo "  build-uc      Verilator TB build for the TL-UC bridge (no run)"
	@echo "  sim-uc        Build + run the TL-UC -> AXI4 Verilator TB"
	@echo "  formal-uc     SymbiYosys BMC + cover for the TL-UC bridge"
	@echo "  cocotb-uc     cocotb directed tests for the TL-UC bridge"
	@echo "  lint-chi      Lint the TL-C -> CHI bridge variant (complete, 7/7 stages)"
	@echo "  build-chi     Verilator TB build for the TL-C -> CHI bridge (no run)"
	@echo "  sim-chi       Build + run the TL-C -> CHI Verilator TB"
	@echo "  formal-chi    SymbiYosys BMC + cover for the TL-C -> CHI bridge"
	@echo "  cocotb-chi    cocotb directed tests for the TL-C -> CHI bridge"
	@echo "  check         light local gate: lint + sim (TL-UH bridge only)"
	@echo "  regress       lint(s) + sim across TLUH/ULite/UC/CHI"
	@echo "  regress-ulite lint-ulite + sim-ulite"
	@echo "  regress-uc    lint-uc + sim-uc"
	@echo "  regress-chi   lint-chi + sim-chi"
	@echo "  coverage      Verilator --coverage build + coverage.info"
	@echo "  rr-build      build the TL-UH sim for random regression (= build)"
	@echo "  rr            random sweep: make rr N=50 JOBS=8 [SEED=n] [CONFIG=wide|seed-sweep] (wide = +seed + B1/B2 knobs)"
	@echo "  rr-triage     cluster a run's failures: make rr-triage RUN=test/random/runs/<ts>"
	@echo "  rr-replay     rerun the permanent corpus (gates on fixed entries; in ci)"
	@echo "  stress        rerun the random-regression corpus (alias: rr-replay)"
	@echo "  cov-report    Coverage + HTML report via genhtml (lcov)"
	@echo "  formal        SymbiYosys BMC + cover (verification/formal/)"
	@echo "  cocotb        pyuvm directed tests on Icarus (cocotb/; alias: pyuvm, test)"
	@echo "  uvm           same pyuvm tests on the Verilator backend (uvm tier; WAVE=1 for VCD)"
	@echo "  uvm-rand      N seeded-random TL txns on the Verilator UVM TB: make uvm-rand SEED=7 N=200"
	@echo "  uvm-sv-lint   SV-UVM env (verification/uvm/): Verilator elaborates UVM+DUT+TB (fast)"
	@echo "  uvm-sv        SV-UVM directed smoke (Accellera uvm-core, --binary; heavy first build)"
	@echo "  uvm-sv-rand   SV-UVM seeded-random run: make uvm-sv-rand SEED=7 N=200"
	@echo "  uvm-sv-det    SV-UVM determinism: same seed twice -> identical UVM SIG, SEED2 differs"
	@echo "  uvm-sv-teeth  SV-UVM mutation proof: WSTRB=0 copy of the RTL must FAIL the scoreboard"
	@echo "  uvm-sv-rr     SV-UVM random sweep: make uvm-sv-rr N=<jobs> JOBS=<par> [SEED=<base>] [NTRANS=200]"
	@echo "  uvm-sv-rr-triage  cluster a sweep's failures: make uvm-sv-rr-triage RUN=verification/uvm/runs/<ts>"
	@echo "  uvm-sv-replay rerun verification/uvm/corpus.json (gates on fixed entries + their pinned UVM SIG)"
	@echo "  swarm-uvm-rr  Swarm B (random regression) on the SV-UVM sweep (docker/uvm-rr-swarm-task.md)"
	@echo "  dip-elab      rocket-chip Diplomacy: elaborate the TLUHToAXI4 diplomatic wrapper + fuzz harness (diplomatic/)"
	@echo "  dip-fuzz      TLFuzzer -> TLRAMModel -> TLUHToAXI4Diplomatic -> AXI4RAM on Verilator (DIP_TXNS=5000 DIP_SEED=1)"
	@echo "  dip-teeth     dip-fuzz against the WSTRB=0 mutant copy: rocket-chip's TLRAMModel must catch it"
	@echo "  dip-sweep     dip-fuzz over several fuzz seeds: make dip-sweep DIP_SEEDS=\"1 2 3 4 5\""
	@echo "  wave          run sim then open sim.vcd in GTKWave with the"
	@echo "                curated verification/waves/tluhtoaxi4.gtkw layout"
	@echo "  wave-formal   open the formal cover witness in GTKWave"
	@echo "  wave-bmc      open the BMC counter-example (if present)"
	@echo "  ci            regress + coverage + formal + cocotb + rr-replay"
	@echo "  clean         wipe every generated artifact"
	@echo ""
	@echo "Overrides: WAVE_VIEWER=surfer  WAVE_FILE=path/to.vcd  WAVE_GTKW=path/to.gtkw"
	@$(MAKE) --no-print-directory help-kit

all: sim

elab $(SV) $(DECODER_SV) $(ULITE_SV) $(UC_SV) $(CHI_SV):
	$(SBT) -batch "runMain tlbridge.Main"

elab-widths:
	$(SBT) -batch "runMain tlbridge.WidthSweep"

build $(SIM_EXE): $(SV) $(TB_SRC)
	$(VERILATOR) $(VERILATOR_FLAGS) -o VTLUHToAXI4 $(SV) $(TB_SRC)

sim: $(SIM_EXE)
	cd $(BUILD_DIR) && ./VTLUHToAXI4 $(if $(SEED),+seed=$(SEED))
	-@mv -f $(BUILD_DIR)/sim.vcd sim.vcd 2>/dev/null

run: sim

lint: $(SV)
	$(VERILATOR) $(LINT_FLAGS) $(SV)
	@echo "lint: 0 warnings"

lint-decoder: $(DECODER_SV)
	$(VERILATOR) --lint-only -Wall $(LINT_SUPPRESS) \
	    --top-module TLUHToAXI4Decoder $(DECODER_SV)
	@echo "lint-decoder: 0 warnings"

lint-widths: elab-widths
	@set -euo pipefail; \
	for width in $(WIDTHS); do \
	    sv="$(WIDTH_DIR)/w$$width/TLUHToAXI4.sv"; \
	    echo "lint-widths: dataBits=$$width"; \
	    $(VERILATOR) $(LINT_FLAGS) "$$sv"; \
	done
	@echo "lint-widths: 0 warnings for dataBits=$(WIDTHS)"

lint-ulite: $(ULITE_SV)
	$(VERILATOR) --lint-only -Wall $(LINT_SUPPRESS) \
	    --top-module TLULToAXILite $(ULITE_SV)
	@echo "lint-ulite: 0 warnings"

lint-uc: $(UC_SV)
	$(VERILATOR) --lint-only -Wall $(LINT_SUPPRESS) \
	    --top-module TLUCToAXI4 $(UC_SV)
	@echo "lint-uc: 0 warnings"

lint-chi: $(CHI_SV)
	$(VERILATOR) --lint-only -Wall $(LINT_SUPPRESS) \
	    --top-module TLCToCHI $(CHI_SV)
	@echo "lint-chi: 0 warnings"

# ---- TL-UL → AXI4-Lite Verilator TB ----
build-ulite $(ULITE_EXE): $(ULITE_SV) $(ULITE_TB)
	$(VERILATOR) $(ULITE_VERILATOR_FLAGS) -o VTLULToAXILite $(ULITE_SV) $(ULITE_TB)

sim-ulite: $(ULITE_EXE)
	cd $(ULITE_BUILD) && ./VTLULToAXILite
	-@mv -f $(ULITE_BUILD)/sim_ulite.vcd sim_ulite.vcd 2>/dev/null

formal-ulite: $(ULITE_SV)
	$(MAKE) -C verification/formal ulite

cocotb-ulite: $(ULITE_SV)
	$(MAKE) -C cocotb ulite

# ---- TL-UC → AXI4 Verilator TB ----
build-uc $(UC_EXE): $(UC_SV) $(UC_TB)
	$(VERILATOR) $(UC_VERILATOR_FLAGS) -o VTLUCToAXI4 $(UC_SV) $(UC_TB)

sim-uc: $(UC_EXE)
	cd $(UC_BUILD) && ./VTLUCToAXI4
	-@mv -f $(UC_BUILD)/sim_uc.vcd sim_uc.vcd 2>/dev/null

formal-uc: $(UC_SV)
	$(MAKE) -C verification/formal uc

cocotb-uc: $(UC_SV)
	$(MAKE) -C cocotb uc

# ---- TL-C → CHI Verilator TB (Stage 1: TB stub not yet built) ----
# Stage 2+ will add test/cpp/tb_chi.cpp.  For now `sim-chi` only checks
# that elaboration + lint succeed; the build target is wired but the
# TB source is absent until Stage 2.
build-chi $(CHI_EXE): $(CHI_SV) $(CHI_TB)
	$(VERILATOR) $(CHI_VERILATOR_FLAGS) -o VTLCToCHI $(CHI_SV) $(CHI_TB)

sim-chi: $(CHI_EXE)
	cd $(CHI_BUILD) && ./VTLCToCHI
	-@mv -f $(CHI_BUILD)/sim_chi.vcd sim_chi.vcd 2>/dev/null

formal-chi: $(CHI_SV)
	$(MAKE) -C verification/formal chi

cocotb-chi: $(CHI_SV)
	$(MAKE) -C cocotb chi

# check: the light local gate (DV_STANDARDS.md) — lint + sim for the
# default TL-UH variant only.  regress/ci cover the other variants.
check: lint sim

# Regress wires in CHI sim now that Stage 3 (NtoB / NtoT / BtoT /
# AcquirePerm) is exercised end-to-end.  formal-chi and cocotb-chi
# join `ci` once Stages 4+ land more surface.
regress: lint lint-decoder lint-widths lint-ulite lint-uc lint-chi sim sim-ulite sim-uc sim-chi
regress-ulite: lint-ulite sim-ulite
regress-uc: lint-uc sim-uc
regress-chi: lint-chi sim-chi

# syn: T1 synthesizability gate (Yosys, OSS — no PDK). Elaborates Chisel -> SV if
#      needed, then synthesizes the complete bridge tops (TLUHToAXI4 / TLULToAXILite /
#      TLUCToAXI4) with a latch-free assert + cell/logic-depth ceilings. TLCToCHI is
#      excluded (coherence WIP). Part of the tapeout-readiness program; see syn/SIGNOFF.md.
syn:
	@bash $(CURDIR)/syn/synth.sh

# dft: T4 DFT scan-readiness audit (Yosys, OSS — no PDK). Elaborates Chisel -> SV if
#      needed, then on each bridge top's synthesized netlist asserts latch-free + no
#      combinational loops (HARD gates) and inventories flops / reset controllability /
#      async set-reset / RAM for scan planning. Scan insertion + ATPG = needs-license
#      (see syn/dft/DFT_PLAN.md).
dft:
	@command -v yosys >/dev/null 2>&1 || { echo "[DFT] yosys not on PATH; skipping"; exit 0; }
	@bash $(CURDIR)/syn/dft/scan_readiness.sh

# lp: T3 low-power UPF consistency lint (tclsh, OSS — no PDK). Cross-checks the IEEE-1801
#     UPF for internal consistency. This block is a single always-on domain (no power
#     gating — see syn/lp/LP_PLAN.md); the lint confirms the contract is well-formed.
lp:
	@command -v tclsh >/dev/null 2>&1 || { echo "[LP] tclsh not on PATH; skipping"; exit 0; }
	@tclsh $(CURDIR)/syn/lp/upf_lint.tcl $(CURDIR)/syn/lp/tl_axi4.upf

# ppa: T6 PPA proxy baseline (Yosys, OSS — no PDK). Elaborates Chisel -> SV if needed, then
#      per top tracks generic cells + flops (area) and logic depth / ltp (timing). Real
#      area/power/timing = needs-pdk (syn/ppa/PPA_PLAN.md).
ppa:
	@command -v yosys >/dev/null 2>&1 || { echo "[PPA] yosys not on PATH; skipping"; exit 0; }
	@bash $(CURDIR)/syn/ppa/ppa.sh

# gls: T6 gate-level sim (Yosys + Verilator, OSS — no PDK). Elaborates Chisel -> SV if
#      needed, Yosys-synthesizes each top to a generic-gate netlist ($_ primitives,
#      -noexpr), then Verilates the netlist + Yosys simcells.v with the SAME C++ harness
#      (test/cpp/tb_*.cpp) and runs its scoreboard against the gates. PASS = scoreboard
#      clean (0 errors), the identical assertion the RTL sim uses. Timing (SDF) GLS =
#      needs-pdk. The kit's iverilog GLS does not apply here — see syn/gls/T6_PLAN.md.
gls:
	@command -v yosys >/dev/null 2>&1     || { echo "[GLS] yosys not on PATH; skipping"; exit 0; }
	@command -v verilator >/dev/null 2>&1 || { echo "[GLS] verilator not on PATH; skipping"; exit 0; }
	@bash $(CURDIR)/syn/gls/gls.sh

# freeze-check: T0 reproducibility / toolchain-pin gate. Asserts the live Chisel / Scala /
#      sbt / firtool versions match doc/freeze.lock and that two `make elab` runs emit
#      byte-identical SV. Prints the freeze digest (not gated until the owner locks it at
#      T0 freeze). See syn/freeze/freeze_check.sh and doc/design_contract.md.
freeze-check:
	@bash $(CURDIR)/syn/freeze/freeze_check.sh

# pkg: T7 packaging gate (OSS). Elaborates Chisel -> SV if needed, then validates the
#      IP-XACT (IEEE 1685-2014) components: well-formed + structural + a hard IP-XACT<->SV
#      model-port match per top (fails on drift). (T6 gate-level sim runs via `make gls`
#      — the Verilator-netlist path in syn/gls/T6_PLAN.md.)
pkg:
	@command -v xmllint >/dev/null 2>&1 || { echo "[PKG] xmllint not on PATH; skipping"; exit 0; }
	@bash $(CURDIR)/pkg/check_ipxact.sh

# --- T7 full XSD validation + release bundle; T2 sky130 P&R (kit templates/signoff/) ---
include pkg/pkg-xsd.mk
RELEASE_OUT ?= dist
REL_NAME := tilelink-to-axi4-bridge
PNR_TOPS ?= TLUHToAXI4 TLULToAXILite TLUCToAXI4
.PHONY: release release-verify release-check pnr

# The release ships the emitted SV (generated_by `make elab`): elaborate first.
release: $(SV)
	@test -n "$(VERSION)" || { echo "usage: make release VERSION=x.y.z"; exit 2; }
	python3 $(CURDIR)/scripts/make_release.py --version $(VERSION) --out $(RELEASE_OUT) $(if $(ALLOW_DIRTY),--allow-dirty)

release-verify:
	@test -n "$(VERSION)" || { echo "usage: make release-verify VERSION=x.y.z"; exit 2; }
	python3 $(CURDIR)/scripts/make_release.py --verify $(RELEASE_OUT)/$(REL_NAME)-$(VERSION).tar.gz

# Dry run (CI): two builds must be byte-identical and verify. Not a release (T0 open).
release-check: $(SV)
	python3 $(CURDIR)/scripts/make_release.py --version 0.0.0-ci --out /tmp/rel-a $(if $(ALLOW_DIRTY),--allow-dirty)
	python3 $(CURDIR)/scripts/make_release.py --version 0.0.0-ci --out /tmp/rel-b $(if $(ALLOW_DIRTY),--allow-dirty)
	cmp /tmp/rel-a/$(REL_NAME)-0.0.0-ci.tar.gz /tmp/rel-b/$(REL_NAME)-0.0.0-ci.tar.gz && echo "[REL] reproducible: two builds are byte-identical"
	python3 $(CURDIR)/scripts/make_release.py --verify /tmp/rel-a/$(REL_NAME)-0.0.0-ci.tar.gz

# Heavy (LibreLane in Docker, ~GBs): run in CI (.github/workflows/silicon.yml), not locally.
# Post-route GLS is n/a here (C++ Verilator TBs; Verilator cannot run the sky130 UDP models).
pnr: $(SV)
	@for t in $(or $(TOP),$(PNR_TOPS)); do bash $(CURDIR)/syn/pnr/run_pnr.sh $$t || exit 1; done

# --------- Waveforms ---------
# `wave`: one random run end to end. Rebuilds if needed and runs the TL-UH
# harness — the directed jobs plus the randomized sweep, which gets a fresh
# random seed each run (printed; SEED=<n> replays; plain `make sim` keeps the
# fixed default seed) — then opens GTKWave on sim.vcd with the curated
# verification/waves/tluhtoaxi4.gtkw layout (clock/reset, FSM, TL-A, TL-D,
# AXI AW/W/B/AR/R), zoomed to fit (verification/waves/zoom_full.tcl). Waves
# open on a FAIL too. Override WAVE_FILE to view a different VCD, or
# WAVE_GTKW for a different layout:
#   make wave WAVE_FILE=verification/formal/.../trace0.vcd
#   make wave WAVE_VIEWER=surfer
WAVE_SEED := $(or $(SEED),$(shell echo $$(( $$(od -An -N4 -tu4 /dev/urandom) % 2147483646 + 1 ))))
wave: $(SIM_EXE)
	@echo "[WAVE] TL-UH harness with random sweep seed: SEED=$(WAVE_SEED)"
	-cd $(BUILD_DIR) && ./VTLUHToAXI4 +seed=$(WAVE_SEED) | tee wave.log
	-@mv -f $(BUILD_DIR)/sim.vcd sim.vcd 2>/dev/null
	@if grep -q "\*\*\* PASS" $(BUILD_DIR)/wave.log; then echo "[WAVE] PASS (SEED=$(WAVE_SEED))"; \
	else echo "[WAVE] *** TEST FAILED (SEED=$(WAVE_SEED)) — opening waves for debug ***"; fi
	@test -f $(WAVE_FILE) || { echo "$(WAVE_FILE) not found"; exit 1; }
	@if ! command -v $(WAVE_VIEWER) >/dev/null 2>&1; then \
	    echo "[WAVE] $(WAVE_VIEWER) not on PATH — VCD is at $(WAVE_FILE)"; \
	elif [ "$(WAVE_VIEWER)" = "gtkwave" ] && [ -f "$(WAVE_GTKW)" ]; then \
	    $(WAVE_VIEWER) -S verification/waves/zoom_full.tcl $(WAVE_FILE) $(WAVE_GTKW) & \
	else \
	    $(WAVE_VIEWER) $(WAVE_FILE) & \
	fi

# Cover-witness trace from SymbiYosys (depth-bounded reachability example).
# Multiple witnesses exist in tluhtoaxi4_cover/engine_0/trace*.vcd; this opens
# the first.  Override WAVE_FILE to pick a specific one.
wave-formal: formal
	@command -v $(WAVE_VIEWER) >/dev/null 2>&1 || { \
	    echo "$(WAVE_VIEWER) not on PATH"; exit 1; }
	@test -f $(COVER_TRACE) || { echo "$(COVER_TRACE) not found — run make formal first"; exit 1; }
	$(WAVE_VIEWER) $(COVER_TRACE) &

# BMC counter-example only exists when an assertion failed; if BMC currently
# passes, the file is absent.
wave-bmc:
	@test -f $(BMC_TRACE) || { \
	    echo "no BMC counter-example at $(BMC_TRACE) — BMC is currently passing"; exit 1; }
	@command -v $(WAVE_VIEWER) >/dev/null 2>&1 || { \
	    echo "$(WAVE_VIEWER) not on PATH"; exit 1; }
	$(WAVE_VIEWER) $(BMC_TRACE) &

# --------- Coverage ---------
# Build a separate harness with --coverage; run; convert to lcov info.
$(COV_EXE): $(SV) $(TB_SRC)
	$(VERILATOR) $(COV_FLAGS) -o VTLUHToAXI4 $(SV) $(TB_SRC)

coverage: $(COV_EXE)
	cd $(COV_DIR) && ./VTLUHToAXI4
	verilator_coverage --write-info $(COV_INFO) $(COV_DIR)/coverage.dat
	@echo ""
	@echo "Coverage written to $(COV_INFO)"
	@awk -F'[,:]' '/^DA:/{lf++; if ($$3+0 > 0) lh++} END{if (lf>0) printf "Line coverage: %d/%d (%.1f%%)\n", lh, lf, (100.0*lh)/lf; else print "no coverable lines"}' $(COV_INFO)

cov-report: coverage
	@command -v genhtml >/dev/null 2>&1 || { echo "genhtml not on PATH; install lcov to build the HTML report"; exit 1; }
	genhtml $(COV_INFO) -o coverage_html
	@echo "HTML report: coverage_html/index.html"

# CHI coverage — mirrors `coverage` for the TL-C -> CHI bridge.
$(CHI_COV_EXE): $(CHI_SV) $(CHI_TB)
	$(VERILATOR) $(CHI_COV_FLAGS) -o VTLCToCHI $(CHI_SV) $(CHI_TB)

coverage-chi: $(CHI_COV_EXE)
	cd $(CHI_COV_DIR) && ./VTLCToCHI
	verilator_coverage --write-info $(CHI_COV_INFO) $(CHI_COV_DIR)/coverage.dat
	@echo ""
	@echo "CHI coverage written to $(CHI_COV_INFO)"
	@awk -F'[,:]' '/^DA:/{lf++; if ($$3+0 > 0) lh++} END{if (lf>0) printf "CHI line coverage: %d/%d (%.1f%%)\n", lh, lf, (100.0*lh)/lf; else print "no coverable lines"}' $(CHI_COV_INFO)

formal: $(SV)
	$(MAKE) -C verification/formal all

cocotb: $(SV)
	$(MAKE) -C cocotb

# DV_STANDARDS cross-repo aliases for the functional (pyuvm/cocotb) tier.
.PHONY: pyuvm test uvm
pyuvm test: cocotb

# uvm — DV_STANDARDS 'uvm' tier: the same pyuvm TB on the Verilator backend
# (faster, the base for seeded random UVM runs).  `make uvm WAVE=1` dumps a VCD.
# In the Docker image the UVM-capable Verilator is off PATH (UVM_VERILATOR); put it first for these.
UVM_PATH := $(if $(UVM_VERILATOR),PATH="$(dir $(UVM_VERILATOR)):$$PATH")
uvm: $(SV)
	$(UVM_PATH) $(MAKE) -C cocotb SIM=verilator

# uvm-rand — N seeded-random TL transactions on the Verilator UVM TB, checked
# by the same scoreboard.  Deterministic per seed: `make uvm-rand SEED=7 N=200`.
.PHONY: uvm-rand
uvm-rand: $(SV)
	$(UVM_PATH) $(MAKE) -C cocotb SIM=verilator MODULE=test_random \
		$(if $(SEED),UVM_RAND_SEED=$(SEED)) $(if $(N),UVM_RAND_N=$(N))

# uvm-sv — SystemVerilog-UVM env (Accellera uvm-core on Verilator --binary),
# the same scoreboard as the pyuvm TB.  `uvm-sv-lint` is the quick structural
# check; the full build compiles verilated UVM C++ (heavy, best in CI/Railway).
.PHONY: uvm-sv uvm-sv-lint uvm-sv-rand uvm-sv-det uvm-sv-teeth
uvm-sv-lint: $(SV)
	$(MAKE) -C verification/uvm lint
uvm-sv: $(SV)
	$(MAKE) -C verification/uvm smoke
uvm-sv-rand: $(SV)
	$(MAKE) -C verification/uvm rand $(if $(SEED),SEED=$(SEED)) $(if $(N),N=$(N))
uvm-sv-det: $(SV)
	$(MAKE) -C verification/uvm det $(if $(SEED),SEED=$(SEED)) $(if $(SEED2),SEED2=$(SEED2)) $(if $(N),N=$(N))
uvm-sv-teeth: $(SV)
	$(MAKE) -C verification/uvm teeth

# SV-UVM random regression (doc/UVM_SV_HANDOFF.md step C): the rr.py contract on
# the SV-UVM front end - one JSONL line per (seed, ntrans) job, triage clusters by
# the first scoreboard error, corpus replay gates on fixed entries and on their
# pinned run signature (determinism).  Driven by Swarm B with docker/uvm-swarm-task.md.
UVM_RR := python3 verification/uvm/uvm_rr.py
.PHONY: uvm-sv-rr-build uvm-sv-rr uvm-sv-rr-triage uvm-sv-replay
uvm-sv-rr-build: $(SV)
	$(UVM_RR) build
uvm-sv-rr: uvm-sv-rr-build
	$(UVM_RR) run --n $(or $(N),20) --jobs $(or $(JOBS),4) --ntrans $(or $(NTRANS),200) $(if $(SEED),--seed-base $(SEED))
uvm-sv-rr-triage:
	@test -n "$(RUN)" || { echo "usage: make uvm-sv-rr-triage RUN=verification/uvm/runs/<timestamp>"; exit 2; }
	$(UVM_RR) triage $(RUN)
uvm-sv-replay: uvm-sv-rr-build
	$(UVM_RR) replay

# Swarm B on the SV-UVM sweep (docker/uvm-rr-swarm-task.md; the kit's swarm.sh runs
# *rr-swarm-task* files as rr-manager).  Railway swarm service start command:
#   docker/entrypoint.sh swarm --task docker/uvm-rr-swarm-task.md
.PHONY: swarm-uvm-rr
swarm-uvm-rr:
	docker/swarm.sh --task docker/uvm-rr-swarm-task.md $(if $(MODEL),--model $(MODEL))

ci: regress coverage coverage-chi formal formal-ulite formal-uc formal-chi cocotb cocotb-ulite cocotb-uc cocotb-chi rr-replay

clean:
	rm -rf $(GEN_DIR) $(BUILD_DIR) $(ULITE_BUILD) $(UC_BUILD) $(CHI_BUILD) $(COV_DIR) $(CHI_COV_DIR) sim.vcd sim_ulite.vcd sim_uc.vcd sim_chi.vcd $(COV_INFO) $(CHI_COV_INFO) coverage_html target project/target project/project
	$(MAKE) -C verification/formal clean
	rm -rf cocotb/sim_build cocotb/sim_build_ulite cocotb/sim_build_uc cocotb/sim_build_chi cocotb/sim_build_verilator cocotb/__pycache__ cocotb/tb/__pycache__ cocotb/results.xml cocotb/*.vcd
	$(MAKE) -C verification/uvm clean
	rm -rf $(RR_DIR)/runs build_dip diplomatic/target

# ---- Random regression (test/random/README.md) --------------------------------
# A seeded sweep through the existing tb_main.cpp scoreboard (183 self-checks/run
# against the golden reference model); deterministic per +seed. Driven by Swarm B
# (make swarm-rr). The only knob today is +seed (config "seed-sweep"); the README
# lists the stimulus backlog. rr-replay reruns the permanent corpus and gates on
# entries marked "fixed": true (baseline anchors + fixed repros); it is in `ci`.
RR_DIR := test/random
.PHONY: rr-build rr rr-triage rr-replay
rr-build: build

rr: rr-build
	python3 $(RR_DIR)/rr.py run --n $(or $(N),20) --jobs $(or $(JOBS),4) $(if $(SEED),--seed-base $(SEED)) $(if $(CONFIG),--config $(CONFIG))

rr-triage:
	@test -n "$(RUN)" || { echo "usage: make rr-triage RUN=$(RR_DIR)/runs/<timestamp>"; exit 2; }
	python3 $(RR_DIR)/rr.py triage $(RUN)

rr-replay: rr-build
	python3 $(RR_DIR)/rr.py replay

# Standard DV target (DV_STANDARDS.md): the random tier now exists -> rerun the
# permanent corpus. `make rr N=.. JOBS=.. [SEED=..]` runs a fresh random batch.
.PHONY: stress
stress: rr-replay
	@echo "[STRESS] random-regression corpus replayed; ad-hoc batch: make rr N=50 JOBS=8"

# shared swarm/infra targets (markrthomas/dv-swarm-kit)
include swarm.mk

# shared DV metrics targets: metrics dashboard rr-metrics railway-import (markrthomas/dv-swarm-kit)
include metrics/metrics.mk

# -----------------------------------------------------------------------------
# rocket-chip Diplomacy wrapper (diplomatic/, its own sbt build: rocket-chip master
# builds only on Chisel 6.7.0, the bridges are Chisel 7.7.0).  The wrapper is a
# MixedAdapterNode(TLImp, AXI4Imp) around generated/TLUHToAXI4.sv as a BlackBox;
# dip-fuzz drives it with rocket-chip's TLFuzzer and checks it with rocket-chip's
# TLRAMModel + TLMonitors (SV assertions).  Details: diplomatic/README.md.
# -----------------------------------------------------------------------------
ROCKETCHIP_SHA   := 052ab7b5bfc43d21022399bdb3561874286a3eaa
ROCKETCHIP_DIR   := diplomatic/third_party/rocket-chip
DIP_GEN          := $(GEN_DIR)/diplomatic
DIP_SV           := $(DIP_GEN)/TLUHToAXI4FuzzRAM.sv
DIP_TXNS         ?= 5000
DIP_SEED         ?= 1
DIP_SRCS          = $(shell find $(DIP_GEN) \( -name '*.sv' -o -name '*.v' \) 2>/dev/null | sort)
DIP_VFLAGS       := --binary --timing --assert -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD \
                    +define+PRINTF_COND=0 --top-module tb_dip_top -j 0
.PHONY: rocketchip-src dip-elab dip-fuzz dip-teeth dip-sweep

# pinned rocket-chip + the three submodules the build needs (cde, diplomacy,
# hardfloat; not the chisel submodule - Chisel 6.7.0 comes from Maven)
rocketchip-src: $(ROCKETCHIP_DIR)/.pinned-$(ROCKETCHIP_SHA)
$(ROCKETCHIP_DIR)/.pinned-$(ROCKETCHIP_SHA):
	rm -rf $(ROCKETCHIP_DIR) && mkdir -p $(ROCKETCHIP_DIR)
	git -C $(ROCKETCHIP_DIR) init -q
	git -C $(ROCKETCHIP_DIR) remote add origin https://github.com/chipsalliance/rocket-chip.git
	git -C $(ROCKETCHIP_DIR) fetch -q --depth 1 origin $(ROCKETCHIP_SHA)
	git -C $(ROCKETCHIP_DIR) checkout -q FETCH_HEAD
	git -C $(ROCKETCHIP_DIR) submodule update -q --init --depth 1 dependencies/cde dependencies/diplomacy dependencies/hardfloat
	touch $@

$(DIP_SV): $(ROCKETCHIP_DIR)/.pinned-$(ROCKETCHIP_SHA) $(SV) $(wildcard diplomatic/src/main/scala/tlbridge/diplomatic/*.scala) diplomatic/build.sbt src/main/scala/tlbridge/Bundles.scala
	rm -rf $(DIP_GEN)
	cd diplomatic && $(SBT) -batch -Dtxns=$(DIP_TXNS) -Dseed=$(DIP_SEED) "runMain tlbridge.diplomatic.DiplomaticMain"
	@echo "dip-elab: $$(find $(DIP_GEN) -name '*.sv' -o -name '*.v' | wc -l) SV/V files in $(DIP_GEN)"
dip-elab: $(DIP_SV)

# The harness SV + the bridge SV (BlackBox body) + the clock/reset top.
dip-fuzz: $(DIP_SV)
	@mkdir -p build_dip/logs
	$(VERILATOR) $(DIP_VFLAGS) --Mdir build_dip/obj diplomatic/tb/tb_dip_top.sv diplomatic/tb/tluh_probe.sv $(DIP_SRCS) $(SV) > build_dip/build.log 2>&1 || (tail -40 build_dip/build.log; tools/verr_context.sh build_dip/build.log; $(VERILATOR) --version; exit 1)
	cd build_dip && ./obj/Vtb_dip_top > logs/dip_fuzz.log 2>&1; rc=$$?; grep -E 'PROBE|DIPLOMACY' logs/dip_fuzz.log; tail -4 logs/dip_fuzz.log; \
	  grep -q "DIPLOMACY FUZZ PASS" logs/dip_fuzz.log && [ $$rc -eq 0 ] || { echo "dip-fuzz: FAIL (build_dip/logs/dip_fuzz.log)"; \
	    ./obj/Vtb_dip_top +probe_trace > logs/dip_fuzz_trace.log 2>&1; \
	    echo "--- last trace events before the failure (build_dip/logs/dip_fuzz_trace.log):"; grep TRACE logs/dip_fuzz_trace.log | tail -30; exit 1; }

# Mutation proof (same WSTRB=0 copy as uvm-sv-teeth; generated/ untouched):
# rocket-chip's TLRAMModel / TLMonitor must fire.
dip-teeth: $(DIP_SV)
	$(MAKE) -C verification/uvm mut/TLUHToAXI4.sv
	@mkdir -p build_dip/logs
	$(VERILATOR) $(DIP_VFLAGS) --Mdir build_dip/obj_mut diplomatic/tb/tb_dip_top.sv diplomatic/tb/tluh_probe.sv $(DIP_SRCS) verification/uvm/mut/TLUHToAXI4.sv > build_dip/build_mut.log 2>&1 || (tail -40 build_dip/build_mut.log; tools/verr_context.sh build_dip/build_mut.log; exit 1)
	-cd build_dip && ./obj_mut/Vtb_dip_top > logs/dip_teeth.log 2>&1
	@if grep -q "DIPLOMACY FUZZ PASS" build_dip/logs/dip_teeth.log; then echo "dip-teeth: FAIL - WSTRB=0 mutant passed the rocket-chip fuzz/model"; exit 1; fi
	@grep -qiE 'Assertion failed|TLRAMModel|\$$fatal|%Error' build_dip/logs/dip_teeth.log || { echo "dip-teeth: FAIL - mutant did not fail on an assertion:"; tail -15 build_dip/logs/dip_teeth.log; exit 1; }
	@echo "dip-teeth: OK - WSTRB=0 mutant caught:"; grep -m3 -iE 'Assertion failed|TLRAMModel|%Error' build_dip/logs/dip_teeth.log

# Each seed is a different deterministic TLFuzzer stream (re-elaborates: the seed is
# baked into the LFSRs).  Stops at the first failing seed and says which.
DIP_SEEDS ?= 1 2 3 4 5
dip-sweep:
	@for s in $(DIP_SEEDS); do \
	  echo "=== dip-sweep seed $$s"; \
	  rm -f $(DIP_SV); $(MAKE) --no-print-directory dip-fuzz DIP_SEED=$$s DIP_TXNS=$(DIP_TXNS) || { echo "dip-sweep: FAIL at seed $$s (repro: rm -f $(DIP_SV); make dip-fuzz DIP_SEED=$$s)"; exit 1; }; \
	done; echo "dip-sweep: PASS seeds $(DIP_SEEDS)"
