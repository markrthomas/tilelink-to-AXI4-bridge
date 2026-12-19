// ============================================================================
// verification/uvm/tluh_uvm_pkg.sv — SV-UVM env for TLUHToAXI4 (TL-UH -> AXI4).
//
// A 1:1 SystemVerilog-UVM port of the pyuvm testbench in cocotb/tb/tl_uh.py:
// the SAME independent scoreboard (byte-exact reference memory, re-derives
// every expected TL-D response) drives the pass/fail decision — no new or
// weaker checker.  Runs on Verilator (>= 5.03x, --binary --timing) with
// Accellera uvm-core; see verification/uvm/Makefile and `make uvm-sv`.
//
//   +UVM_TESTNAME=tluh_directed_test   the 9 directed scenarios (parity with
//                                      the pyuvm directed suite)
//   +UVM_TESTNAME=tluh_rand_test       N seeded-random transactions
//                                      (+ntrans=<n> +seed=<s>), same scoreboard
//
// Components: tluh_item, tluh_driver (drives TL-A beats, collects TL-D, filters
// by source), axi_responder (behavioural AXI4 subordinate with byte memory),
// tluh_scoreboard (independent reference model), tluh_env.
// ============================================================================
`timescale 1ns/1ps

package tluh_uvm_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  // ---- TL A-channel opcodes ----
  localparam int OP_PUT_FULL   = 0;
  localparam int OP_PUT_PART   = 1;
  localparam int OP_ARITHMETIC = 2;
  localparam int OP_LOGICAL    = 3;
  localparam int OP_GET        = 4;
  localparam int OP_HINT       = 5;
  // ---- TL D-channel opcodes ----
  localparam int D_ACCESS_ACK      = 0;
  localparam int D_ACCESS_ACK_DATA = 1;
  localparam int D_HINT_ACK        = 2;
  // ---- atomic params ----
  localparam int ARITH_ADD  = 4;
  localparam int LOGIC_XOR  = 0;
  localparam int LOGIC_OR   = 1;
  localparam int LOGIC_AND  = 2;
  localparam int LOGIC_SWAP = 3;

  localparam int             BEAT_BYTES = 8;
  localparam longint unsigned FULL_MASK = (1 << BEAT_BYTES) - 1;

  function automatic int beats_for_size(int size);
    int total = 1 << size;
    return (total <= BEAT_BYTES) ? 1 : total / BEAT_BYTES;
  endfunction

  // Per-beat PutFull masks: a sub-beat access masks only its byte lanes.
  function automatic void put_full_masks(int unsigned address, int size,
                                         output int unsigned masks[]);
    int beats  = beats_for_size(size);
    masks = new[beats];
    if ((1 << size) < BEAT_BYTES) begin
      int nbytes = 1 << size;
      int off    = address & (BEAT_BYTES - 1);
      masks[0] = ((1 << nbytes) - 1) << off;
      for (int i = 1; i < beats; i++) masks[i] = FULL_MASK;
    end else begin
      for (int i = 0; i < beats; i++) masks[i] = FULL_MASK;
    end
  endfunction

  // =====================================================================
  // Byte-addressable reference memory (shared shape with RefMem / C++ model)
  // =====================================================================
  class ref_mem;
    bit [7:0] mem [longint unsigned];

    function bit [7:0] get_byte(longint unsigned a);
      return mem.exists(a) ? mem[a] : 8'h0;
    endfunction

    function void apply_put(int unsigned address, int size,
                            longint unsigned data[], int unsigned masks[]);
      int beats = beats_for_size(size);
      longint unsigned base = address & ~(BEAT_BYTES - 1);
      for (int beat = 0; beat < beats; beat++) begin
        longint unsigned d = data[beat];
        int unsigned     m = masks[beat];
        for (int b = 0; b < BEAT_BYTES; b++)
          if (m & (1 << b))
            mem[base + beat*BEAT_BYTES + b] = (d >> (8*b)) & 8'hFF;
      end
    endfunction

    function longint unsigned beat(int unsigned address, int beat_idx);
      longint unsigned base = address & ~(BEAT_BYTES - 1);
      longint unsigned a    = base + beat_idx*BEAT_BYTES;
      longint unsigned d    = 0;
      for (int b = 0; b < BEAT_BYTES; b++)
        d |= longint'(get_byte(a + b)) << (8*b);
      return d;
    endfunction

    function longint unsigned read_word(int unsigned address, int nbytes);
      longint unsigned v = 0;
      for (int b = 0; b < nbytes; b++)
        v |= longint'(get_byte(address + b)) << (8*b);
      return v;
    endfunction

    function void write_word(int unsigned address, int nbytes,
                             longint unsigned val);
      for (int b = 0; b < nbytes; b++)
        mem[address + b] = (val >> (8*b)) & 8'hFF;
    endfunction

    // Apply the bridge RMW semantics; return the OLD value.
    function longint unsigned apply_atomic(int unsigned address, int size,
                                           bit is_arith, int param,
                                           longint unsigned operand);
      int nbytes = 1 << size;
      longint unsigned mask = (nbytes >= 8) ? '1 : ((1 << (8*nbytes)) - 1);
      longint unsigned old  = read_word(address, nbytes);
      longint unsigned nw;
      if (is_arith) begin
        if (param == ARITH_ADD) nw = (old + operand) & mask;
        else `uvm_fatal("REFMEM", $sformatf("arith param %0d not modeled", param))
      end else begin
        case (param)
          LOGIC_XOR:  nw = (old ^ operand) & mask;
          LOGIC_OR:   nw = (old | operand) & mask;
          LOGIC_AND:  nw = (old & operand) & mask;
          LOGIC_SWAP: nw = operand & mask;
          default: `uvm_fatal("REFMEM", $sformatf("logic param %0d not modeled", param))
        endcase
      end
      write_word(address, nbytes, nw);
      return old;
    endfunction
  endclass

  // =====================================================================
  // Sequence item
  // =====================================================================
  class tluh_item extends uvm_sequence_item;
    int               opcode  = OP_GET;
    int               size    = 0;
    int               source  = 0;
    int unsigned      address = 0;
    int               param   = 0;
    longint unsigned  data[];
    int unsigned      mask[];
    // filled in by the driver:
    int               rsp_opcode  = -1;
    int               rsp_size    = -1;
    int               rsp_source  = -1;
    bit               rsp_denied  = 0;
    bit               rsp_corrupt = 0;
    longint unsigned  rsp_data[];

    `uvm_object_utils(tluh_item)
    function new(string name="tluh_item"); super.new(name); endfunction

    function string convert2string();
      return $sformatf("TL op=%0d size=%0d src=%0d addr=0x%0h param=%0d",
                       opcode, size, source, address, param);
    endfunction
  endclass

  // =====================================================================
  // Driver — drives TL-A beats, collects the TL-D response (filtered by source)
  // =====================================================================
  class tluh_driver extends uvm_driver #(tluh_item);
    virtual tluh_if vif;
    uvm_analysis_port #(tluh_item) ap;

    `uvm_component_utils(tluh_driver)
    function new(string name, uvm_component parent);
      super.new(name, parent);
      ap = new("ap", this);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual tluh_if)::get(this, "", "vif", vif))
        `uvm_fatal("NOVIF", "tluh_driver: no vif")
    endfunction

    task collect_response(tluh_item it, int beats);
      int got = 0;
      bit corrupt = 0;
      it.rsp_data = new[0];
      while (got < beats) begin
        @(posedge vif.clock);
        if (vif.d_valid && (vif.d_source == it.source)) begin
          it.rsp_opcode = vif.d_opcode;
          it.rsp_size   = vif.d_size;
          it.rsp_source = vif.d_source;
          it.rsp_denied = vif.d_denied;
          corrupt       |= vif.d_corrupt;
          if (vif.d_opcode == D_ACCESS_ACK_DATA) begin
            it.rsp_data = new[it.rsp_data.size()+1](it.rsp_data);
            it.rsp_data[it.rsp_data.size()-1] = vif.d_data;
          end
          got++;
        end
      end
      it.rsp_corrupt = corrupt;
    endtask

    task run_phase(uvm_phase phase);
      // idle, wait for reset release (as the pyuvm test resets before its
      // sequence starts), then always accept D
      vif.a_valid  <= 1'b0;
      do @(posedge vif.clock); while (vif.reset !== 1'b0);
      vif.d_ready  <= 1'b1;
      @(posedge vif.clock);
      forever begin
        tluh_item it;
        int nbeats, rbeats;
        seq_item_port.get_next_item(it);

        nbeats = (it.opcode inside {OP_PUT_FULL, OP_PUT_PART}) ? it.data.size() : 1;
        if (nbeats == 0) nbeats = 1;

        for (int i = 0; i < nbeats; i++) begin
          longint unsigned bd = (it.data.size() > 0) ? it.data[i] : 64'h0;
          int unsigned     bm = (it.mask.size() > 0) ? it.mask[i] : FULL_MASK;
          vif.a_valid   <= 1'b1;
          vif.a_opcode  <= it.opcode;
          vif.a_param   <= it.param;
          vif.a_size    <= it.size;
          vif.a_source  <= it.source;
          vif.a_address <= it.address;
          vif.a_mask    <= bm;
          vif.a_data    <= bd;
          vif.a_corrupt <= 1'b0;
          do @(posedge vif.clock); while (vif.a_ready !== 1'b1);
        end
        vif.a_valid <= 1'b0;

        rbeats = (it.opcode == OP_GET) ? beats_for_size(it.size) : 1;
        collect_response(it, rbeats);
        ap.write(it);
        seq_item_port.item_done();
      end
    endtask
  endclass

  // =====================================================================
  // Behavioural AXI4 subordinate
  // =====================================================================
  class axi_responder extends uvm_component;
    virtual tluh_if vif;
    bit [7:0] mem [longint unsigned];

    `uvm_component_utils(axi_responder)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual tluh_if)::get(this, "", "vif", vif))
        `uvm_fatal("NOVIF", "axi_responder: no vif")
    endfunction

    task write_loop();
      forever begin
        longint unsigned base;
        int aw_len, aw_id, beat;
        vif.aw_ready <= 1'b1;
        do @(posedge vif.clock); while (!vif.aw_valid);
        base   = vif.aw_addr & ~(BEAT_BYTES - 1);
        aw_len = vif.aw_len;
        aw_id  = vif.aw_id;
        vif.aw_ready <= 1'b0;

        vif.w_ready <= 1'b1;
        beat = 0;
        forever begin
          longint unsigned addr;
          do @(posedge vif.clock); while (!vif.w_valid);
          addr = base + beat*BEAT_BYTES;
          for (int b = 0; b < BEAT_BYTES; b++)
            if (vif.w_strb & (1 << b))
              mem[addr + b] = (vif.w_data >> (8*b)) & 8'hFF;
          if (vif.w_last) begin
            if (beat != aw_len)
              `uvm_error("AXI", $sformatf("WLAST/AWLEN mismatch: wlast at beat %0d, awLen=%0d", beat, aw_len))
            break;
          end
          beat++;
        end
        vif.w_ready <= 1'b0;

        vif.b_valid <= 1'b1;
        vif.b_id    <= aw_id;
        vif.b_resp  <= 2'b00;
        do @(posedge vif.clock); while (!vif.b_ready);
        vif.b_valid <= 1'b0;
      end
    endtask

    task read_loop();
      forever begin
        longint unsigned base;
        int ar_len, ar_id;
        vif.ar_ready <= 1'b1;
        do @(posedge vif.clock); while (!vif.ar_valid);
        base   = vif.ar_addr & ~(BEAT_BYTES - 1);
        ar_len = vif.ar_len;
        ar_id  = vif.ar_id;
        vif.ar_ready <= 1'b0;

        for (int beat = 0; beat <= ar_len; beat++) begin
          longint unsigned addr = base + beat*BEAT_BYTES;
          longint unsigned d    = 0;
          for (int b = 0; b < BEAT_BYTES; b++)
            d |= longint'(mem.exists(addr+b) ? mem[addr+b] : 8'h0) << (8*b);
          vif.r_valid <= 1'b1;
          vif.r_data  <= d;
          vif.r_id    <= ar_id;
          vif.r_resp  <= 2'b00;
          vif.r_last  <= (beat == ar_len);
          do @(posedge vif.clock); while (!vif.r_ready);
        end
        vif.r_valid <= 1'b0;
        vif.r_last  <= 1'b0;
      end
    endtask

    task run_phase(uvm_phase phase);
      // idle the subordinate-driven signals, then wait for reset release
      vif.aw_ready <= 1'b0; vif.w_ready <= 1'b0; vif.b_valid <= 1'b0;
      vif.ar_ready <= 1'b0; vif.r_valid <= 1'b0; vif.r_last <= 1'b0;
      do @(posedge vif.clock); while (vif.reset !== 1'b0);
      fork
        write_loop();
        read_loop();
      join_none
    endtask
  endclass

  // =====================================================================
  // Scoreboard — independent, re-derives every expected response
  // =====================================================================
  `uvm_analysis_imp_decl(_tl)
  class tluh_scoreboard extends uvm_component;
    uvm_analysis_imp_tl #(tluh_item, tluh_scoreboard) imp;
    ref_mem ref_m;
    int n_checks = 0;
    // Run signature: an FNV-1a fold of every checked transaction (stimulus +
    // response).  Observability only - it checks nothing.  Same seed => same
    // signature (determinism); different seeds => different signatures.
    // Printed as "UVM SIG" by the test's report_phase.
    longint unsigned run_sig = 64'hcbf29ce484222325;

    function void fold(longint unsigned v);
      run_sig = (run_sig ^ v) * 64'h00000100000001b3;
    endfunction

    function void fold_item(tluh_item it);
      fold(it.opcode); fold(it.size); fold(it.source); fold(it.address); fold(it.param);
      foreach (it.data[i])     fold(it.data[i]);
      foreach (it.mask[i])     fold(it.mask[i]);
      fold(it.rsp_opcode); fold(it.rsp_size); fold(it.rsp_source);
      fold({it.rsp_denied, it.rsp_corrupt});
      foreach (it.rsp_data[i]) fold(it.rsp_data[i]);
    endfunction

    `uvm_component_utils(tluh_scoreboard)
    function new(string name, uvm_component parent);
      super.new(name, parent);
      imp   = new("imp", this);
      ref_m = new();
    endfunction

    function void write_tl(tluh_item it);
      n_checks++;
      fold_item(it);
      `uvm_info("SB", it.convert2string(), UVM_HIGH)
      case (it.opcode)
        OP_PUT_FULL, OP_PUT_PART: begin
          if (it.rsp_opcode != D_ACCESS_ACK)
            `uvm_error("SB", $sformatf("Put expected AccessAck, got %0d (%s)", it.rsp_opcode, it.convert2string()))
          if (it.rsp_denied)  `uvm_error("SB", $sformatf("Put denied (%s)", it.convert2string()))
          if (it.rsp_corrupt) `uvm_error("SB", $sformatf("Put corrupt (%s)", it.convert2string()))
          ref_m.apply_put(it.address, it.size, it.data, it.mask);
        end
        OP_GET: begin
          int beats = beats_for_size(it.size);
          if (it.rsp_opcode != D_ACCESS_ACK_DATA)
            `uvm_error("SB", $sformatf("Get expected AccessAckData, got %0d (%s)", it.rsp_opcode, it.convert2string()))
          if (it.rsp_source != it.source)
            `uvm_error("SB", $sformatf("Get source %0d != %0d", it.rsp_source, it.source))
          if (it.rsp_size != it.size)
            `uvm_error("SB", $sformatf("Get size %0d != %0d", it.rsp_size, it.size))
          if (it.rsp_denied || it.rsp_corrupt)
            `uvm_error("SB", $sformatf("Get denied/corrupt (%s)", it.convert2string()))
          if (it.rsp_data.size() != beats)
            `uvm_error("SB", $sformatf("Get beat count %0d != %0d (%s)", it.rsp_data.size(), beats, it.convert2string()))
          else
            for (int b = 0; b < beats; b++) begin
              longint unsigned exp = ref_m.beat(it.address, b);
              if (it.rsp_data[b] !== exp)
                `uvm_error("SB", $sformatf("Get beat %0d data 0x%0h != 0x%0h (%s)", b, it.rsp_data[b], exp, it.convert2string()))
            end
        end
        OP_HINT: begin
          if (it.rsp_opcode != D_HINT_ACK)
            `uvm_error("SB", $sformatf("Hint expected HintAck, got %0d (%s)", it.rsp_opcode, it.convert2string()))
          if (it.rsp_source != it.source)
            `uvm_error("SB", $sformatf("Hint source %0d != %0d", it.rsp_source, it.source))
        end
        OP_ARITHMETIC, OP_LOGICAL: begin
          longint unsigned old = ref_m.apply_atomic(it.address, it.size,
                                   it.opcode == OP_ARITHMETIC, it.param, it.data[0]);
          if (it.rsp_opcode != D_ACCESS_ACK_DATA)
            `uvm_error("SB", $sformatf("Atomic expected AccessAckData, got %0d (%s)", it.rsp_opcode, it.convert2string()))
          if (it.rsp_denied || it.rsp_corrupt)
            `uvm_error("SB", $sformatf("Atomic denied/corrupt (%s)", it.convert2string()))
          if (it.rsp_data.size() != 1 || it.rsp_data[0] !== old)
            `uvm_error("SB", $sformatf("Atomic old 0x%0h != expected 0x%0h (%s)",
                       (it.rsp_data.size() ? it.rsp_data[0] : 64'hx), old, it.convert2string()))
        end
        default: `uvm_error("SB", $sformatf("unknown TL opcode %0d", it.opcode))
      endcase
    endfunction
  endclass

  // =====================================================================
  // Environment
  // =====================================================================
  class tluh_env extends uvm_env;
    uvm_sequencer #(tluh_item) seqr;
    tluh_driver                drv;
    axi_responder              axi;
    tluh_scoreboard            sb;

    `uvm_component_utils(tluh_env)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    function void build_phase(uvm_phase phase);
      seqr = uvm_sequencer#(tluh_item)::type_id::create("seqr", this);
      drv  = tluh_driver::type_id::create("drv", this);
      axi  = axi_responder::type_id::create("axi", this);
      sb   = tluh_scoreboard::type_id::create("sb", this);
    endfunction

    function void connect_phase(uvm_phase phase);
      drv.seq_item_port.connect(seqr.seq_item_export);
      drv.ap.connect(sb.imp);
    endfunction
  endclass

  // =====================================================================
  // Sequence helpers + directed sequences
  // =====================================================================
  class tluh_base_seq extends uvm_sequence #(tluh_item);
    `uvm_object_utils(tluh_base_seq)
    function new(string name="tluh_base_seq"); super.new(name); endfunction

    task put_full(int unsigned address, int size, int source, longint unsigned d[]);
      tluh_item it = tluh_item::type_id::create("it");
      start_item(it);
      it.opcode=OP_PUT_FULL; it.size=size; it.source=source; it.address=address;
      it.data = d;
      put_full_masks(address, size, it.mask);
      finish_item(it);
    endtask

    task put_partial(int unsigned address, int size, int source,
                     longint unsigned d[], int unsigned m[]);
      tluh_item it = tluh_item::type_id::create("it");
      start_item(it);
      it.opcode=OP_PUT_PART; it.size=size; it.source=source; it.address=address;
      it.data = d; it.mask = m;
      finish_item(it);
    endtask

    task get(int unsigned address, int size, int source);
      tluh_item it = tluh_item::type_id::create("it");
      start_item(it);
      it.opcode=OP_GET; it.size=size; it.source=source; it.address=address;
      finish_item(it);
    endtask

    task hint(int unsigned address, int size, int source);
      tluh_item it = tluh_item::type_id::create("it");
      start_item(it);
      it.opcode=OP_HINT; it.size=size; it.source=source; it.address=address;
      finish_item(it);
    endtask

    task arithmetic(int unsigned address, int size, int source, int param,
                    longint unsigned operand);
      tluh_item it = tluh_item::type_id::create("it");
      start_item(it);
      it.opcode=OP_ARITHMETIC; it.size=size; it.source=source; it.address=address;
      it.param=param; it.data=new[1]; it.data[0]=operand;
      finish_item(it);
    endtask

    task logical(int unsigned address, int size, int source, int param,
                 longint unsigned operand);
      tluh_item it = tluh_item::type_id::create("it");
      start_item(it);
      it.opcode=OP_LOGICAL; it.size=size; it.source=source; it.address=address;
      it.param=param; it.data=new[1]; it.data[0]=operand;
      finish_item(it);
    endtask
  endclass

  // The 9 directed scenarios — parity with the pyuvm directed suite.
  class tluh_directed_seq extends tluh_base_seq;
    `uvm_object_utils(tluh_directed_seq)
    function new(string name="tluh_directed_seq"); super.new(name); endfunction

    task body();
      longint unsigned d1[], burst[], part[];
      // AlignedPutGet
      d1 = new[1]; d1[0] = 64'hDEADBEEFCAFEBABE;
      put_full(32'h100, 3, 1, d1); get(32'h100, 3, 2);
      // SubBusHalves
      d1 = new[1]; d1[0] = 64'h00000000A5A5A5A5; put_full(32'h200, 2, 3, d1);
      d1 = new[1]; d1[0] = 64'hC3C3C3C300000000; put_full(32'h204, 2, 3, d1);
      get(32'h200, 2, 4); get(32'h204, 2, 4);
      // FourBeatBurst
      burst = new[4];
      burst[0]=64'h1111111111111111; burst[1]=64'h2222222222222222;
      burst[2]=64'h3333333333333333; burst[3]=64'h4444444444444444;
      put_full(32'h400, 5, 5, burst); get(32'h400, 5, 6);
      // TwoBeatPartial
      begin
        int unsigned pm[] = '{8'hF0, 8'h0F};
        part = new[2]; part[0]=64'h1010101010101010; part[1]=64'h2020202020202020;
        put_partial(32'h600, 4, 11, part, pm); get(32'h600, 4, 12);
      end
      // Hint
      hint(32'h700, 3, 13);
      // ByteAtOffset
      d1 = new[1]; d1[0] = 64'hEE << (8*3);
      put_full(32'h803, 0, 14, d1); get(32'h803, 0, 15);
      // AtomicAdd
      d1 = new[1]; d1[0] = 10; put_full(32'h1000, 3, 1, d1);
      arithmetic(32'h1000, 3, 2, ARITH_ADD, 20); get(32'h1000, 3, 3);
      // AtomicXor
      d1 = new[1]; d1[0] = 64'hAA; put_full(32'h2000, 3, 1, d1);
      logical(32'h2000, 3, 2, LOGIC_XOR, 64'hFF); get(32'h2000, 3, 3);
      // AtomicSwap
      d1 = new[1]; d1[0] = 64'h1234; put_full(32'h3000, 3, 1, d1);
      logical(32'h3000, 3, 2, LOGIC_SWAP, 64'h5678); get(32'h3000, 3, 3);
    endtask
  endclass

  // =====================================================================
  // Constrained-random sequence (seeded via +seed; count via +ntrans)
  // Mirrors cocotb/tb/tl_uh.py RandomSeq: TL-legal, single-outstanding.
  // =====================================================================
  class tluh_rand_seq extends tluh_base_seq;
    int ntrans = 50;
    int seed   = 1;
    `uvm_object_utils(tluh_rand_seq)
    function new(string name="tluh_rand_seq"); super.new(name); endfunction

    function int unsigned aligned_addr(int size);
      int unsigned slots = 32'h4000 >> size;      // window [0, 0x4000)
      return ($urandom_range(0, slots-1)) << size;
    endfunction

    function longint unsigned rand64();
      return {$urandom, $urandom};
    endfunction

    task body();
      // Deterministic per seed: reseed THIS thread's RNG, which every
      // $urandom / $urandom_range below (and any later randomize()) draws
      // from.  NB: void'($urandom(seed)) does not do this on Verilator - it
      // returned a value and left the thread RNG alone, so every +seed ran
      // the identical stimulus (caught by `make uvm-sv-det`, CI run
      // 50513554945: seeds 1 and 2 both gave UVM SIG 06e396e710737b8b).
      process::self().srandom(seed);
      `uvm_info("RAND", $sformatf("tluh_rand_seq: seed=%0d ntrans=%0d", seed, ntrans), UVM_LOW)
      for (int t = 0; t < ntrans; t++) begin
        int op  = $urandom_range(0, 5);             // 0..5 -> op family
        int src = $urandom_range(0, 15);
        int size;
        case (op)
          0: begin // Get
            size = $urandom_range(0, 5);
            get(aligned_addr(size), size, src);
          end
          1: begin // PutFull
            int beats; longint unsigned d[];
            size = $urandom_range(0, 5);
            beats = beats_for_size(size);
            d = new[beats];
            foreach (d[i]) d[i] = rand64();
            put_full(aligned_addr(size), size, src, d);
          end
          2: begin // PutPartial — full-beat only (size>=3), any mask legal
            int beats; longint unsigned d[]; int unsigned m[];
            size = $urandom_range(3, 5);
            beats = beats_for_size(size);
            d = new[beats]; m = new[beats];
            foreach (d[i]) d[i] = rand64();
            foreach (m[i]) m[i] = $urandom_range(0, 255);
            put_partial(aligned_addr(size), size, src, d, m);
          end
          3: begin // Hint
            size = $urandom_range(0, 3);
            hint(aligned_addr(size), size, src);
          end
          4: begin // arithmetic ADD (the modeled op)
            size = 3;
            arithmetic(aligned_addr(size), size, src, ARITH_ADD, rand64());
          end
          5: begin // logical
            int lp = $urandom_range(0, 3);  // XOR/OR/AND/SWAP
            size = 3;
            logical(aligned_addr(size), size, src, lp, rand64());
          end
        endcase
      end
    endtask
  endclass

  // =====================================================================
  // Tests
  // =====================================================================
  class tluh_base_test extends uvm_test;
    tluh_env env;
    `uvm_component_utils(tluh_base_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    function void build_phase(uvm_phase phase);
      env = tluh_env::type_id::create("env", this);
    endfunction

    function void report_phase(uvm_phase phase);
      uvm_report_server svr = uvm_report_server::get_server();
      int n_err = svr.get_severity_count(UVM_ERROR) + svr.get_severity_count(UVM_FATAL);
      if (n_err == 0 && env.sb.n_checks > 0)
        $display("UVM PASS: %0d transactions checked", env.sb.n_checks);
      else
        $display("UVM FAIL: %0d errors, %0d checks", n_err, env.sb.n_checks);
      $display("UVM SIG: %016h", env.sb.run_sig);
    endfunction
  endclass

  class tluh_directed_test extends tluh_base_test;
    `uvm_component_utils(tluh_directed_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    task run_phase(uvm_phase phase);
      tluh_directed_seq seq = tluh_directed_seq::type_id::create("seq");
      phase.raise_objection(this);
      seq.start(env.seqr);
      phase.drop_objection(this);
    endtask
  endclass

  class tluh_rand_test extends tluh_base_test;
    `uvm_component_utils(tluh_rand_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    task run_phase(uvm_phase phase);
      tluh_rand_seq seq = tluh_rand_seq::type_id::create("seq");
      if (!$value$plusargs("ntrans=%d", seq.ntrans)) seq.ntrans = 50;
      if (!$value$plusargs("seed=%d",   seq.seed))   seq.seed   = 1;
      phase.raise_objection(this);
      seq.start(env.seqr);
      phase.drop_objection(this);
    endtask
  endclass

endpackage
