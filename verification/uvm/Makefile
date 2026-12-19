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
#   make det SEED=.. SEED2=.. N=..   determinism: SEED twice -> identical
#                         "UVM SIG"; SEED2 -> a different one
#   make teeth            mutation proof: build a COPY of the RTL with AXI WSTRB
#                         forced to 0 (obj_dir_mut/, generated/ untouched) and
#                         require the directed smoke to FAIL with a scoreboard
#                         mismatch
#
# NOTE: the FIRST build compiles verilated UVM C++ and is heavy (many minutes,
# a few GiB).  That is a one-time, cached cost best paid in CI / Railway; a
# RAM-limited laptop may not finish it.  `make lint` is the quick local check.
# UVM_HOME: path to uvm-core/src; if unset, uvm-core is cloned at UVM_REF into
# ./uvm-core (git-ignored).
# ============================================================================
# UVM_VERILATOR (set in the Docker image) = a UVM-capable Verilator kept off PATH.
VERILATOR ?= $(or $(UVM_VERILATOR),verilator)
UVM_REPO  ?= https://github.com/accellera-official/uvm-core
UVM_REF   ?= 78c06547a2a0a29b3dc9dcafae62b75b2ff61544
UVM_HOME  ?= $(abspath uvm-core/src)
RTL       := ../../generated/TLUHToAXI4.sv
TB_SRCS   := tluh_if.sv tluh_uvm_pkg.sv tb_uvm_top.sv
JOBS      ?= $(shell nproc 2>/dev/null || echo 4)
MDIR      ?= obj_dir
BIN       := $(MDIR)/Vtb_uvm_top
N         ?= 50
SEED      ?= 1
SEED2     ?= 2
MUT_DIR   := mut
MUT_RTL   := $(MUT_DIR)/TLUHToAXI4.sv

VFLAGS := --timing -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style -Wno-SYMRSVDWORD \
          -Wno-CONSTRAINTIGN -Wno-MISINDENT -Wno-ZERODLY +define+UVM_NO_DPI \
          --assert +incdir+$(UVM_HOME) --top-module tb_uvm_top
SRCS := $(UVM_HOME)/uvm_pkg.sv $(RTL) $(TB_SRCS)

.PHONY: lint build smoke rand det teeth clean
build: $(BIN)

$(UVM_HOME)/uvm_pkg.sv:
	git clone -q $(UVM_REPO) uvm-core && git -C uvm-core checkout -q $(UVM_REF)

# Fast structural check: parse + elaborate UVM + DUT + TB, no C++/binary.
lint: $(UVM_HOME)/uvm_pkg.sv $(RTL) $(TB_SRCS)
	$(VERILATOR) --lint-only $(VFLAGS) $(SRCS)
	@echo "uvm-sv lint: OK"

$(BIN): $(UVM_HOME)/uvm_pkg.sv $(RTL) $(TB_SRCS)
	$(VERILATOR) --binary --Mdir $(MDIR) $(VFLAGS) $(SRCS) > build.log 2>&1 || (tail -40 build.log; exit 1)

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

# Determinism: the same seed twice gives a byte-identical run signature, a
# second seed gives a different one (the signature folds every checked txn).
det: $(BIN)
	@mkdir -p logs
	./$(BIN) +UVM_TESTNAME=tluh_rand_test +ntrans=$(N) +seed=$(SEED)  > logs/det_a.log
	./$(BIN) +UVM_TESTNAME=tluh_rand_test +ntrans=$(N) +seed=$(SEED)  > logs/det_b.log
	./$(BIN) +UVM_TESTNAME=tluh_rand_test +ntrans=$(N) +seed=$(SEED2) > logs/det_c.log
	@for f in a b c; do grep -q "UVM PASS" logs/det_$$f.log || { echo "det: run $$f did not PASS"; exit 1; }; done
	@a=$$(grep "UVM SIG" logs/det_a.log); b=$$(grep "UVM SIG" logs/det_b.log); c=$$(grep "UVM SIG" logs/det_c.log); \
	 echo "seed $(SEED):  $$a"; echo "seed $(SEED):  $$b"; echo "seed $(SEED2):  $$c"; \
	 [ -n "$$a" ] || { echo "det: no UVM SIG line"; exit 1; }; \
	 [ "$$a" = "$$b" ] || { echo "det: FAIL - seed $(SEED) is not reproducible"; exit 1; }; \
	 [ "$$a" != "$$c" ] || { echo "det: FAIL - seeds $(SEED) and $(SEED2) give the same run"; exit 1; }; \
	 echo "det: OK - deterministic per seed, seeds differ"

# Teeth (mutation parity with the pyuvm tiers): AXI WSTRB tied to 0 means no
# write lands, so a later Get / atomic must mismatch the reference memory.
# Works on a copy of the generated SV in mut/ and builds into obj_dir_mut/, so
# generated/ and obj_dir/ are never modified.
$(MUT_RTL): $(RTL)
	@mkdir -p $(MUT_DIR)
	@n=$$(grep -cE '^\s*assign\s+io_axi_w_bits_strb\s*=' $(RTL)); \
	 if [ "$$n" != 1 ]; then echo "teeth: expected 1 'assign io_axi_w_bits_strb =' in $(RTL), found $$n:"; \
	   grep -n 'io_axi_w_bits_strb' $(RTL) | head; exit 1; fi
	sed -E "s/^(\s*assign\s+io_axi_w_bits_strb\s*=).*;/\1 8'h0;/" $(RTL) > $@
	@diff $(RTL) $@ || true

teeth: $(MUT_RTL) $(UVM_HOME)/uvm_pkg.sv $(TB_SRCS)
	@mkdir -p logs
	$(VERILATOR) --binary --Mdir obj_dir_mut $(VFLAGS) $(UVM_HOME)/uvm_pkg.sv $(MUT_RTL) $(TB_SRCS) > build_mut.log 2>&1 || (tail -40 build_mut.log; exit 1)
	-./obj_dir_mut/Vtb_uvm_top +UVM_TESTNAME=tluh_directed_test > logs/uvm_teeth.log 2>&1
	@if grep -q "UVM PASS" logs/uvm_teeth.log; then echo "teeth: FAIL - mutated DUT still PASSES (the env has no teeth)"; exit 1; fi
	@grep -qE 'UVM_ERROR.*\[SB\]' logs/uvm_teeth.log || { echo "teeth: FAIL - mutant did not fail on a scoreboard check:"; tail -20 logs/uvm_teeth.log; exit 1; }
	@echo "teeth: OK - WSTRB=0 mutant caught by the scoreboard:"; grep -m3 -E 'UVM_ERROR.*\[SB\]' logs/uvm_teeth.log

clean:
	rm -rf obj_dir obj_dir_mut $(MUT_DIR) logs build.log build_mut.log runs
