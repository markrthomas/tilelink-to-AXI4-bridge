TOPLEVEL_LANG = verilog
SIM ?= icarus
VARIANT ?= tluh

# Variant switch — `make` (with no VARIANT) runs the TL-UH bridge tests;
# `make ulite` / `make uc` run the AXI-Lite / TL-UC variants against the
# same cocotb harness.  cocotb's Makefile.sim defines the `sim` target as
# its default goal; we delegate to it via VARIANT={ulite,uc}.
ifeq ($(VARIANT),ulite)
VERILOG_SOURCES = $(PWD)/../generated/ulite/TLULToAXILite.sv
TOPLEVEL        = TLULToAXILite
MODULE          = test_ulite
SIM_BUILD       = sim_build_ulite
else ifeq ($(VARIANT),uc)
VERILOG_SOURCES = $(PWD)/../generated/uc/TLUCToAXI4.sv
TOPLEVEL        = TLUCToAXI4
MODULE          = test_uc
SIM_BUILD       = sim_build_uc
else ifeq ($(VARIANT),chi)
VERILOG_SOURCES = $(PWD)/../generated/chi/TLCToCHI.sv
TOPLEVEL        = TLCToCHI
MODULE          = test_chi
SIM_BUILD       = sim_build_chi
else
VERILOG_SOURCES = $(PWD)/../generated/TLUHToAXI4.sv
TOPLEVEL        = TLUHToAXI4
MODULE          = test_bridge
endif

# `make` (no arg) should run the default TL-UH suite via cocotb's Makefile.sim;
# `make ulite` / `make uc` / `make chi` re-invoke make with the matching
# VARIANT and an explicit `sim` goal.  Without .DEFAULT_GOAL the variant
# recipes (declared before the include) would become the default goal and
# steal `make` invocations.
.DEFAULT_GOAL := sim

.PHONY: ulite uc chi
ulite:
	$(MAKE) VARIANT=ulite sim

uc:
	$(MAKE) VARIANT=uc sim

# Stage 1 has no cocotb tests yet — the harness is wired but
# `test_chi.py` is a Stage 2 deliverable.  Running `make chi` here
# will fail with "module test_chi not found" until then.
chi:
	$(MAKE) VARIANT=chi sim

# OSS CAD Suite ships its own Icarus + Python; force the system installs so
# the GPI module loads the same Python that has cocotb on PYTHONPATH.
ICARUS_BIN_DIR ?= /usr/bin
SIM_CMD_PREFIX := env -u VIRTUAL_ENV -u PYTHONHOME
export PYGPI_PYTHON_BIN := $(shell cocotb-config --python-bin)
export PYTHONPATH := $(PWD):$(PYTHONPATH)

# Verilator backend (the `uvm` tier runs the same pyuvm TB under Verilator).
# Keep its build dir separate from the Icarus one.  Waves are opt-in via
# WAVE=1 (off by default — random/swarm runs don't want per-run VCDs).
ifeq ($(SIM),verilator)
SIM_BUILD ?= sim_build_verilator
ifeq ($(WAVE),1)
EXTRA_ARGS += --trace --trace-structs
endif
endif

# Seeded random UVM run config (read by RandomSeq.body); forwarded to the sim.
UVM_RAND_SEED ?= 1
UVM_RAND_N    ?= 50
export UVM_RAND_SEED UVM_RAND_N

include $(shell cocotb-config --makefiles)/Makefile.sim
