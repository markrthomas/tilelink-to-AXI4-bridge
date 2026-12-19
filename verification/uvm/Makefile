# ============================================================================
# verification/uvm/Makefile — SV-UVM env for TLUHToAXI4 on Verilator.
#
# The pyuvm TB (cocotb/tb/tl_uh.py) ported to SystemVerilog UVM, driven by the
# SAME scoreboard.  Accellera uvm-core (2020.3.1 line) on a UVM-capable
# Verilator (>= 5.03x; the CI image builds 5.050 from source).  apt Verilator
# 5.020 cannot compile uvm-core.  Keep VERILATOR_ROOT unset.
#
#   make lint             fast: Verilator elaborates UVM + DUT + TB (no binary)
#   make build            full: build obj_dir/Vtb_uvm_top (compiles UVM, slow)
#   make smoke            build + run tluh_directed_test, assert UVM PASS
#   make rand SEED=.. N=.. build + run tluh_rand_test (N seeded-random txns)
#
# NOTE: the FIRST build compiles verilated UVM C++ and is heavy (many minutes,
# a few GiB).  That is a one-time, cached cost best paid in CI / Railway; a
# RAM-limited laptop may not finish it.  `make lint` is the quick local check.
# UVM_HOME: path to uvm-core/src; if unset, uvm-core is cloned at UVM_REF into
# ./uvm-core (git-ignored).
# ============================================================================
VERILATOR ?= verilator
UVM_REPO  ?= https://github.com/accellera-official/uvm-core
UVM_REF   ?= 78c06547a2a0a29b3dc9dcafae62b75b2ff61544
UVM_HOME  ?= $(abspath uvm-core/src)
RTL       := ../../generated/TLUHToAXI4.sv
TB_SRCS   := tluh_if.sv tluh_uvm_pkg.sv tb_uvm_top.sv
JOBS      ?= $(shell nproc 2>/dev/null || echo 4)
BIN       := obj_dir/Vtb_uvm_top
N         ?= 50
SEED      ?= 1

VFLAGS := --timing -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style -Wno-SYMRSVDWORD \
          -Wno-CONSTRAINTIGN -Wno-MISINDENT -Wno-ZERODLY +define+UVM_NO_DPI \
          --assert +incdir+$(UVM_HOME) --top-module tb_uvm_top
SRCS := $(UVM_HOME)/uvm_pkg.sv $(RTL) $(TB_SRCS)

.PHONY: lint build smoke rand clean
build: $(BIN)

$(UVM_HOME)/uvm_pkg.sv:
	git clone -q $(UVM_REPO) uvm-core && git -C uvm-core checkout -q $(UVM_REF)

# Fast structural check: parse + elaborate UVM + DUT + TB, no C++/binary.
lint: $(UVM_HOME)/uvm_pkg.sv $(RTL) $(TB_SRCS)
	$(VERILATOR) --lint-only $(VFLAGS) $(SRCS)
	@echo "uvm-sv lint: OK"

$(BIN): $(UVM_HOME)/uvm_pkg.sv $(RTL) $(TB_SRCS)
	$(VERILATOR) --binary $(VFLAGS) $(SRCS) > build.log 2>&1 || (tail -40 build.log; exit 1)

smoke: $(BIN)
	@mkdir -p logs
	./$(BIN) +UVM_TESTNAME=tluh_directed_test | tee logs/uvm_directed.log
	@grep -q "UVM PASS" logs/uvm_directed.log
	@! grep -qE "UVM_ERROR :\s*[1-9]" logs/uvm_directed.log

rand: $(BIN)
	@mkdir -p logs
	./$(BIN) +UVM_TESTNAME=tluh_rand_test +ntrans=$(N) +seed=$(SEED) | tee logs/uvm_rand.log
	@grep -q "UVM PASS" logs/uvm_rand.log
	@! grep -qE "UVM_ERROR :\s*[1-9]" logs/uvm_rand.log

clean:
	rm -rf obj_dir logs build.log
