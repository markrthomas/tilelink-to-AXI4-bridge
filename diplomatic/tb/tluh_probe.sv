// Handshake probe for the diplomatic fuzz harness: bound onto every TLUHToAXI4
// instance (`bind TLUHToAXI4 ...`), so no generated instance path is assumed.
// Counts fires on each TL/AXI channel and, when tb_dip_top raises `dump`
// (PASS or timeout), prints the totals plus the live valid/ready state, the TL
// sources still awaiting D, and the last A accepted - enough to localise a hang.
// Observes only; drives nothing.
module tluh_probe (
  input logic        clock, reset,
  input logic        io_tl_a_valid, io_tl_a_ready,
  input logic [2:0]  io_tl_a_bits_opcode,
  input logic [5:0]  io_tl_a_bits_size,
  input logic [3:0]  io_tl_a_bits_source,
  input logic [31:0] io_tl_a_bits_address,
  input logic        io_tl_d_valid, io_tl_d_ready,
  input logic [2:0]  io_tl_d_bits_opcode,
  input logic [3:0]  io_tl_d_bits_source,
  input logic        io_axi_aw_valid, io_axi_aw_ready,
  input logic        io_axi_w_valid,  io_axi_w_ready, io_axi_w_bits_last,
  input logic        io_axi_b_valid,  io_axi_b_ready,
  input logic        io_axi_ar_valid, io_axi_ar_ready,
  input logic        io_axi_r_valid,  io_axi_r_ready, io_axi_r_bits_last,
  input logic [3:0]  io_axi_ar_bits_id, io_axi_r_bits_id,
  input logic [7:0]  io_axi_ar_bits_len,
  input logic [31:0] io_axi_ar_bits_addr,
  // bridge internals (TLUHToAXI4.scala register names), for hang localisation
  input logic [1:0]  rState,
  input logic [2:0]  aState,
  input logic [3:0]  rSource, aSource,
  input logic        rBurstLock
);
  bit trace = 0;
  initial trace = $test$plusargs("probe_trace");
  longint unsigned n_a[8], n_d, n_aw, n_w, n_b, n_ar, n_r;
  logic [15:0] pending = '0;     // TL sources with an A accepted and no D yet
  logic [2:0]  last_op; logic [5:0] last_sz; logic [3:0] last_src; logic [31:0] last_addr;
  bit dumped = 0;
  initial $display("PROBE bound at %m");
  initial begin foreach (n_a[i]) n_a[i] = 0; n_d = 0; n_aw = 0; n_w = 0; n_b = 0; n_ar = 0; n_r = 0; end

  always @(posedge clock) if (!reset) begin
    if (io_tl_a_valid && io_tl_a_ready) begin
      if (!pending[io_tl_a_bits_source]) n_a[io_tl_a_bits_opcode] <= n_a[io_tl_a_bits_opcode] + 1;
      pending[io_tl_a_bits_source] <= 1'b1;
      last_op <= io_tl_a_bits_opcode; last_sz <= io_tl_a_bits_size;
      last_src <= io_tl_a_bits_source; last_addr <= io_tl_a_bits_address;
    end
    if (io_tl_d_valid && io_tl_d_ready) begin n_d <= n_d + 1; pending[io_tl_d_bits_source] <= 1'b0; end
    if (trace) begin
      if (io_tl_a_valid && io_tl_a_ready && io_tl_a_bits_opcode inside {3'd2, 3'd3, 3'd4})
        $display("TRACE %0t A   op=%0d src=%0d size=%0d addr=0x%0h", $time, io_tl_a_bits_opcode, io_tl_a_bits_source, io_tl_a_bits_size, io_tl_a_bits_address);
      if (io_axi_ar_valid && io_axi_ar_ready)
        $display("TRACE %0t AR  id=%0d len=%0d addr=0x%0h  (rState=%0d rSource=%0d aState=%0d aSource=%0d)", $time, io_axi_ar_bits_id, io_axi_ar_bits_len, io_axi_ar_bits_addr, rState, rSource, aState, aSource);
      if (io_axi_r_valid && io_axi_r_ready)
        $display("TRACE %0t R   id=%0d last=%b  (rState=%0d rSource=%0d aState=%0d aSource=%0d lock=%b)", $time, io_axi_r_bits_id, io_axi_r_bits_last, rState, rSource, aState, aSource, rBurstLock);
      if (io_tl_d_valid && io_tl_d_ready)
        $display("TRACE %0t D   op=%0d src=%0d", $time, io_tl_d_bits_opcode, io_tl_d_bits_source);
    end
    if (io_axi_aw_valid && io_axi_aw_ready) n_aw <= n_aw + 1;
    if (io_axi_w_valid  && io_axi_w_ready)  n_w  <= n_w  + 1;
    if (io_axi_b_valid  && io_axi_b_ready)  n_b  <= n_b  + 1;
    if (io_axi_ar_valid && io_axi_ar_ready) n_ar <= n_ar + 1;
    if (io_axi_r_valid  && io_axi_r_ready)  n_r  <= n_r  + 1;
    if (tb_dip_top.dump && !dumped) begin
      dumped = 1;
      $display("PROBE %m: TL A ops  PutFull=%0d PutPartial=%0d Arith=%0d Logical=%0d Get=%0d Hint=%0d | D beats=%0d",
               n_a[0], n_a[1], n_a[2], n_a[3], n_a[4], n_a[5], n_d);
      $display("PROBE %m: AXI fires AW=%0d W=%0d B=%0d AR=%0d R=%0d", n_aw, n_w, n_b, n_ar, n_r);
      $display("PROBE %m: now  A v/r=%b/%b  D v/r=%b/%b  AW %b/%b  W %b/%b  B %b/%b  AR %b/%b  R %b/%b",
               io_tl_a_valid, io_tl_a_ready, io_tl_d_valid, io_tl_d_ready, io_axi_aw_valid, io_axi_aw_ready,
               io_axi_w_valid, io_axi_w_ready, io_axi_b_valid, io_axi_b_ready, io_axi_ar_valid, io_axi_ar_ready,
               io_axi_r_valid, io_axi_r_ready);
      $display("PROBE %m: engines rState=%0d rSource=%0d aState=%0d aSource=%0d rBurstLock=%b | R now id=%0d last=%b",
               rState, rSource, aState, aSource, rBurstLock, io_axi_r_bits_id, io_axi_r_bits_last);
      $display("PROBE %m: pending TL sources=%016b  A now: op=%0d size=%0d src=%0d addr=0x%0h  last A accepted: op=%0d size=%0d src=%0d addr=0x%0h",
               pending, io_tl_a_bits_opcode, io_tl_a_bits_size, io_tl_a_bits_source, io_tl_a_bits_address,
               last_op, last_sz, last_src, last_addr);
    end
  end
endmodule

bind TLUHToAXI4 tluh_probe probe (.*);
