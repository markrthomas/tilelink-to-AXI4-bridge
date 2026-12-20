// Top for the diplomatic fuzz harness (diplomatic/, make dip-fuzz).
// Clock + reset around TLUHToAXI4FuzzRAM; the checking is all inside it
// (rocket-chip TLRAMModel + TLMonitors as SV assertions -> $fatal on any
// violation).  PASS = the fuzzer finished every operation with no assertion.
`timescale 1ns/1ps
module tb_dip_top;
  logic clock = 1'b0;
  logic reset = 1'b1;
  wire  finished;

  always #5 clock = ~clock;

  TLUHToAXI4FuzzRAM dut (.clock(clock), .reset(reset), .io_finished(finished));

  logic dump = 1'b0;            // tells the bound tluh_probe to print its summary
  int   dump_wait = 0;
  longint unsigned cycles = 0;
  longint unsigned max_cycles = 2000000;

  initial begin
    void'($value$plusargs("max_cycles=%d", max_cycles));
    repeat (10) @(posedge clock);
    reset <= 1'b0;
  end

  always @(posedge clock) begin
    cycles <= cycles + 1;
    if (!reset && finished && !dump) begin
      dump <= 1'b1;
      $display("DIPLOMACY FUZZ PASS: fuzzer finished in %0d cycles, no TLRAMModel/TLMonitor assertion", cycles);
    end
    if (cycles >= max_cycles && !dump) begin
      dump <= 1'b1;
      $display("DIPLOMACY FUZZ FAIL: timeout after %0d cycles (fuzzer not finished - hang?)", cycles);
    end
    if (dump) dump_wait <= dump_wait + 1;
    if (dump_wait == 3) begin             // a few edges later, so the bound probe has printed
      if (finished) $finish; else $fatal(1);
    end
  end
endmodule
