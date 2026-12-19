// ============================================================================
// verification/uvm/tb_uvm_top.sv — SV-UVM testbench top for TLUHToAXI4.
//
// Clock + reset, the DUT wired 1:1 to tluh_if, config_db hookup, run_test().
// A global-timeout guard prints "UVM FAIL" and $finish so a hang never passes.
// Select the test with +UVM_TESTNAME (tluh_directed_test | tluh_rand_test);
// the random test reads +ntrans / +seed (see tluh_uvm_pkg.sv).
// ============================================================================
`timescale 1ns/1ps
`include "uvm_macros.svh"

module tb_uvm_top;
  import uvm_pkg::*;
  import tluh_uvm_pkg::*;

  logic clock = 1'b0;
  always #5 clock = ~clock;          // 100 MHz (10 ns period), matches cocotb TB

  tluh_if vif (clock);

  TLUHToAXI4 dut (
    .clock                 (clock),
    .reset                 (vif.reset),
    // TL-A
    .io_tl_a_ready         (vif.a_ready),
    .io_tl_a_valid         (vif.a_valid),
    .io_tl_a_bits_opcode   (vif.a_opcode),
    .io_tl_a_bits_param    (vif.a_param),
    .io_tl_a_bits_size     (vif.a_size),
    .io_tl_a_bits_source   (vif.a_source),
    .io_tl_a_bits_address  (vif.a_address),
    .io_tl_a_bits_mask     (vif.a_mask),
    .io_tl_a_bits_data     (vif.a_data),
    .io_tl_a_bits_corrupt  (vif.a_corrupt),
    // TL-D
    .io_tl_d_ready         (vif.d_ready),
    .io_tl_d_valid         (vif.d_valid),
    .io_tl_d_bits_opcode   (vif.d_opcode),
    .io_tl_d_bits_param    (vif.d_param),
    .io_tl_d_bits_size     (vif.d_size),
    .io_tl_d_bits_source   (vif.d_source),
    .io_tl_d_bits_sink     (vif.d_sink),
    .io_tl_d_bits_denied   (vif.d_denied),
    .io_tl_d_bits_data     (vif.d_data),
    .io_tl_d_bits_corrupt  (vif.d_corrupt),
    // AXI AW
    .io_axi_aw_ready       (vif.aw_ready),
    .io_axi_aw_valid       (vif.aw_valid),
    .io_axi_aw_bits_id     (vif.aw_id),
    .io_axi_aw_bits_addr   (vif.aw_addr),
    .io_axi_aw_bits_len    (vif.aw_len),
    .io_axi_aw_bits_size   (vif.aw_size),
    .io_axi_aw_bits_burst  (vif.aw_burst),
    .io_axi_aw_bits_lock   (vif.aw_lock),
    .io_axi_aw_bits_cache  (vif.aw_cache),
    .io_axi_aw_bits_prot   (vif.aw_prot),
    .io_axi_aw_bits_qos    (vif.aw_qos),
    .io_axi_aw_bits_region (vif.aw_region),
    // AXI W
    .io_axi_w_ready        (vif.w_ready),
    .io_axi_w_valid        (vif.w_valid),
    .io_axi_w_bits_data    (vif.w_data),
    .io_axi_w_bits_strb    (vif.w_strb),
    .io_axi_w_bits_last    (vif.w_last),
    // AXI B
    .io_axi_b_ready        (vif.b_ready),
    .io_axi_b_valid        (vif.b_valid),
    .io_axi_b_bits_id      (vif.b_id),
    .io_axi_b_bits_resp    (vif.b_resp),
    // AXI AR
    .io_axi_ar_ready       (vif.ar_ready),
    .io_axi_ar_valid       (vif.ar_valid),
    .io_axi_ar_bits_id     (vif.ar_id),
    .io_axi_ar_bits_addr   (vif.ar_addr),
    .io_axi_ar_bits_len    (vif.ar_len),
    .io_axi_ar_bits_size   (vif.ar_size),
    .io_axi_ar_bits_burst  (vif.ar_burst),
    .io_axi_ar_bits_lock   (vif.ar_lock),
    .io_axi_ar_bits_cache  (vif.ar_cache),
    .io_axi_ar_bits_prot   (vif.ar_prot),
    .io_axi_ar_bits_qos    (vif.ar_qos),
    .io_axi_ar_bits_region (vif.ar_region),
    // AXI R
    .io_axi_r_ready        (vif.r_ready),
    .io_axi_r_valid        (vif.r_valid),
    .io_axi_r_bits_id      (vif.r_id),
    .io_axi_r_bits_data    (vif.r_data),
    .io_axi_r_bits_resp    (vif.r_resp),
    .io_axi_r_bits_last    (vif.r_last)
  );

  // Reset: a 1:1 port of reset_dut() in cocotb/tb/tl_uh.py - zero every DUT
  // input, hold reset for RESET_CYCLES rising edges, then release it.  The
  // driver and the AXI responder both wait for reset to read 0 before acting.
  localparam int RESET_CYCLES = 8;
  initial begin
    vif.reset     = 1'b1;
    vif.a_valid   = 1'b0; vif.a_opcode = '0; vif.a_param = '0; vif.a_size = '0;
    vif.a_source  = '0;   vif.a_address = '0; vif.a_mask = '0; vif.a_data = '0;
    vif.a_corrupt = 1'b0; vif.d_ready  = 1'b0;
    vif.aw_ready  = 1'b0; vif.w_ready  = 1'b0;
    vif.b_valid   = 1'b0; vif.b_id     = '0; vif.b_resp = '0;
    vif.ar_ready  = 1'b0;
    vif.r_valid   = 1'b0; vif.r_id     = '0; vif.r_data = '0; vif.r_resp = '0;
    vif.r_last    = 1'b0;
    repeat (RESET_CYCLES) @(posedge clock);
    vif.reset <= 1'b0;
  end

  initial begin
    uvm_config_db#(virtual tluh_if)::set(null, "*", "vif", vif);
    run_test();
  end

  // Belt-and-braces hang guard: no legitimate run reaches this.
  initial begin
    #2ms;
    `uvm_fatal("TIMEOUT", "UVM FAIL: global timeout")
  end
endmodule
