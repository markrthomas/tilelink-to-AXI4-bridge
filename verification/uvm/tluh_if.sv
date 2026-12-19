// ============================================================================
// verification/uvm/tluh_if.sv — virtual interface for the SV-UVM env.
//
// A flat 1:1 bundle of the TLUHToAXI4 DUT ports (TL-UH slave A/D + AXI4
// master AW/W/B/AR/R), clocked by `clock`.  tb_uvm_top wires the DUT to this
// and publishes it via uvm_config_db; the driver / AXI responder / monitor
// drive and sample through it.  Note: the DUT's AXI B channel has no `ready`
// (it always accepts B); R has r_ready.
// ============================================================================
`timescale 1ns/1ps

interface tluh_if (input logic clock);
  logic        reset;

  // ---- TL-A (request): a_ready is a DUT output, the rest DUT inputs ----
  logic        a_ready;
  logic        a_valid;
  logic [2:0]  a_opcode;
  logic [2:0]  a_param;
  logic [5:0]  a_size;
  logic [3:0]  a_source;
  logic [31:0] a_address;
  logic [7:0]  a_mask;
  logic [63:0] a_data;
  logic        a_corrupt;

  // ---- TL-D (response): d_ready is a DUT input, the rest DUT outputs ----
  logic        d_ready;
  logic        d_valid;
  logic [2:0]  d_opcode;
  logic [2:0]  d_param;
  logic [5:0]  d_size;
  logic [3:0]  d_source;
  logic        d_sink;
  logic        d_denied;
  logic [63:0] d_data;
  logic        d_corrupt;

  // ---- AXI AW (write address): aw_ready DUT input, rest DUT outputs ----
  logic        aw_ready;
  logic        aw_valid;
  logic [3:0]  aw_id;
  logic [31:0] aw_addr;
  logic [7:0]  aw_len;
  logic [2:0]  aw_size;
  logic [1:0]  aw_burst;
  logic        aw_lock;
  logic [3:0]  aw_cache;
  logic [2:0]  aw_prot;
  logic [3:0]  aw_qos;
  logic [3:0]  aw_region;

  // ---- AXI W (write data): w_ready DUT input, rest DUT outputs ----
  logic        w_ready;
  logic        w_valid;
  logic [63:0] w_data;
  logic [7:0]  w_strb;
  logic        w_last;

  // ---- AXI B (write response): b_ready DUT output, rest DUT inputs ----
  logic        b_ready;
  logic        b_valid;
  logic [3:0]  b_id;
  logic [1:0]  b_resp;

  // ---- AXI AR (read address): ar_ready DUT input, rest DUT outputs ----
  logic        ar_ready;
  logic        ar_valid;
  logic [3:0]  ar_id;
  logic [31:0] ar_addr;
  logic [7:0]  ar_len;
  logic [2:0]  ar_size;
  logic [1:0]  ar_burst;
  logic        ar_lock;
  logic [3:0]  ar_cache;
  logic [2:0]  ar_prot;
  logic [3:0]  ar_qos;
  logic [3:0]  ar_region;

  // ---- AXI R (read data): r_ready DUT output, rest DUT inputs ----
  logic        r_ready;
  logic        r_valid;
  logic [3:0]  r_id;
  logic [63:0] r_data;
  logic [1:0]  r_resp;
  logic        r_last;
endinterface
