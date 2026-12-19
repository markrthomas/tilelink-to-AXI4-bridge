package tlbridge.diplomatic

import chisel3._
import chisel3.util._
import org.chipsalliance.cde.config.Parameters
import org.chipsalliance.diplomacy.lazymodule.{LazyModule, LazyModuleImp}
import org.chipsalliance.diplomacy.nodes.MixedAdapterNode
import org.chipsalliance.diplomacy.ValName
import freechips.rocketchip.diplomacy.{IdRange, TransferSizes}
import freechips.rocketchip.tilelink.{TLImp, TLSlaveParameters, TLSlavePortParameters}
import freechips.rocketchip.amba.axi4.{AXI4Imp, AXI4MasterParameters, AXI4MasterPortParameters}

import tlbridge.{AxiMasterIO, BridgeParams, TLSlaveIO}

/** The bridge's generated SystemVerilog (`make elab` -> generated/TLUHToAXI4.sv,
  * Chisel 7.7.0) as a BlackBox.  Port names are the Chisel module's own
  * (clock, reset, io_tl_*, io_axi_*), produced from the SAME port bundles
  * (src/main/scala/tlbridge/Bundles.scala, compiled into this build too), so
  * the two can't drift.  Supply generated/TLUHToAXI4.sv to the simulator /
  * synthesis flow alongside the wrapper's SV.
  */
class TLUHToAXI4BlackBox(val bp: BridgeParams) extends BlackBox {
  override def desiredName = "TLUHToAXI4"
  val io = IO(new Bundle {
    val clock = Input(Clock())
    val reset = Input(Bool())
    val io = new Bundle {
      val tl  = new TLSlaveIO(bp)
      val axi = new AxiMasterIO(bp)
    }
  })
}

/** Diplomatic node for the bridge: a TL-UH manager on the inward (TL) side and
  * an AXI4 master on the outward side, i.e. the same shape as rocket-chip's
  * TLToAXI4 adapter.  It advertises exactly what the RTL implements:
  *   - Get / PutFull / PutPartial / Hint up to 2^sizeBits bytes, ArithmeticData /
  *     LogicalData up to one beat (TLUHToAXI4.scala `sizeLegal`), each further
  *     limited by what the AXI4 slaves below accept;
  *   - denied responses (AXI SLVERR/DECERR -> TL denied), no FIFO guarantee;
  *   - AXI ID = TL source (TLUHToAXI4.scala arR.id/awW.id := source), one
  *     or two reads in flight per ID (a Get burst still streaming + an atomic that
  *     reused its source - TileLink frees a source at the first D beat).
  */
case class TLUHToAXI4Node(bp: BridgeParams)(implicit valName: ValName)
    extends MixedAdapterNode(TLImp, AXI4Imp)(
  dFn = { cp =>
    AXI4MasterPortParameters(masters = Seq(AXI4MasterParameters(
      name      = "TLUHToAXI4",
      id        = IdRange(0, cp.endSourceId),
      maxFlight = Some(2))))   // per id: a Get burst + an atomic reusing its source (TL frees at the first D beat)
  },
  uFn = { mp =>
    val maxXfer = 1 << bp.sizeBits
    val burst   = TransferSizes(1, maxXfer)
    val oneBeat = TransferSizes(1, bp.beatBytes)
    TLSlavePortParameters.v1(
      managers = mp.slaves.map { s =>
        TLSlaveParameters.v1(
          address            = s.address,
          resources          = s.resources,
          regionType         = s.regionType,
          executable         = s.executable,
          nodePath           = s.nodePath,
          supportsGet        = burst.intersect(s.supportsRead),
          supportsPutFull    = burst.intersect(s.supportsWrite),
          supportsPutPartial = burst.intersect(s.supportsWrite),
          // RMW = AXI read + write of one beat
          supportsArithmetic = oneBeat.intersect(s.supportsRead).intersect(s.supportsWrite),
          supportsLogical    = oneBeat.intersect(s.supportsRead).intersect(s.supportsWrite),
          supportsHint       = burst,
          mayDenyGet         = true,
          mayDenyPut         = true,
          fifoId             = None)
      },
      beatBytes  = mp.beatBytes,
      minLatency = 1)
  })

/** LazyModule wrapping the TLUHToAXI4 RTL for use in a rocket-chip / Chipyard
  * diplomatic graph:  `axiSlave.node := TLUHToAXI4Diplomatic() := tlXbar.node`.
  * Elaboration fails (require) if a negotiated edge doesn't fit the RTL's fixed
  * widths (BridgeParams) - widen BridgeParams and re-run `make elab` instead.
  */
class TLUHToAXI4Diplomatic(val bp: BridgeParams = BridgeParams())(implicit p: Parameters) extends LazyModule {
  val node = TLUHToAXI4Node(bp)

  lazy val module = new Impl
  class Impl extends LazyModuleImp(this) {
    (node.in zip node.out).foreach { case ((in, edgeIn), (out, edgeOut)) =>
      val tlb  = in.params
      val axib = out.params
      require(edgeIn.manager.beatBytes == bp.beatBytes,
        s"TL beatBytes ${edgeIn.manager.beatBytes} != bridge ${bp.beatBytes} (BridgeParams.dataBits)")
      require(edgeIn.client.endSourceId <= (1 << bp.sourceBits),
        s"TL sources ${edgeIn.client.endSourceId} exceed bridge sourceBits=${bp.sourceBits}")
      require(tlb.addressBits <= bp.addrBits, s"TL address ${tlb.addressBits}b > bridge addrBits=${bp.addrBits}")
      require(edgeIn.manager.maxTransfer <= (1 << bp.sizeBits), s"TL maxTransfer ${edgeIn.manager.maxTransfer} > 2^sizeBits")
      require(tlb.sizeBits <= bp.sizeBits)
      require(axib.idBits <= bp.idBits, s"AXI id ${axib.idBits}b > bridge idBits=${bp.idBits}")
      require(axib.addrBits <= bp.addrBits)
      require(axib.dataBits == bp.dataBits)

      require(!tlb.hasBCE, "TLUHToAXI4 is TL-UH: no B/C/E channels (no Acquire/Probe)")
      require(tlb.echoFields.isEmpty, "TLUHToAXI4 does not carry TL echo fields")

      // explicit low-bit selection for the narrower negotiated widths (no implicit truncation)
      def fit(x: UInt, w: Int): UInt =
        if (w == 0) 0.U(0.W) else if (w >= x.getWidth) x.pad(w) else x(w - 1, 0)

      val bb = Module(new TLUHToAXI4BlackBox(bp))
      bb.io.clock := clock
      bb.io.reset := reset.asBool
      val tl  = bb.io.io.tl
      val axi = bb.io.io.axi

      // ---- TL A (in -> bridge) ----
      tl.a.valid          := in.a.valid
      in.a.ready          := tl.a.ready
      tl.a.bits.opcode    := in.a.bits.opcode
      tl.a.bits.param     := in.a.bits.param
      tl.a.bits.size      := in.a.bits.size.pad(bp.sizeBits)
      tl.a.bits.source    := in.a.bits.source.pad(bp.sourceBits)
      tl.a.bits.address   := in.a.bits.address.pad(bp.addrBits)
      tl.a.bits.mask      := in.a.bits.mask
      tl.a.bits.data      := in.a.bits.data
      tl.a.bits.corrupt   := in.a.bits.corrupt
      // ---- TL D (bridge -> in) ----
      in.d.valid          := tl.d.valid
      tl.d.ready          := in.d.ready
      in.d.bits.opcode    := tl.d.bits.opcode
      in.d.bits.param     := fit(tl.d.bits.param, in.d.bits.param.getWidth)
      in.d.bits.size      := fit(tl.d.bits.size, in.d.bits.size.getWidth)
      in.d.bits.source    := fit(tl.d.bits.source, in.d.bits.source.getWidth)
      in.d.bits.sink      := 0.U
      in.d.bits.denied    := tl.d.bits.denied
      in.d.bits.data      := tl.d.bits.data
      in.d.bits.corrupt   := tl.d.bits.corrupt
      in.d.bits.user      := DontCare
      in.d.bits.echo      := DontCare

      // ---- AXI AW / AR (bridge -> out) ----
      def addr(o: freechips.rocketchip.amba.axi4.AXI4BundleA, b: tlbridge.AxiAddr): Unit = {
        o.id    := fit(b.id, o.id.getWidth)
        o.addr  := fit(b.addr, o.addr.getWidth)
        o.len   := fit(b.len, o.len.getWidth)
        o.size  := b.size
        o.burst := b.burst
        o.lock  := b.lock
        o.cache := b.cache
        o.prot  := b.prot
        o.qos   := b.qos
        // AxREGION has no rocket-chip AXI4 field (single-region slaves); left open
      }
      out.aw.valid := axi.aw.valid; axi.aw.ready := out.aw.ready; addr(out.aw.bits, axi.aw.bits)
      out.ar.valid := axi.ar.valid; axi.ar.ready := out.ar.ready; addr(out.ar.bits, axi.ar.bits)
      out.aw.bits.user := DontCare; out.aw.bits.echo := DontCare
      out.ar.bits.user := DontCare; out.ar.bits.echo := DontCare
      // ---- AXI W ----
      out.w.valid      := axi.w.valid
      axi.w.ready      := out.w.ready
      out.w.bits.data  := axi.w.bits.data
      out.w.bits.strb  := axi.w.bits.strb
      out.w.bits.last  := axi.w.bits.last
      out.w.bits.user  := DontCare
      // ---- AXI B / R (out -> bridge) ----
      axi.b.valid      := out.b.valid
      out.b.ready      := axi.b.ready
      axi.b.bits.id    := out.b.bits.id.pad(bp.idBits)
      axi.b.bits.resp  := out.b.bits.resp
      axi.r.valid      := out.r.valid
      out.r.ready      := axi.r.ready
      axi.r.bits.id    := out.r.bits.id.pad(bp.idBits)
      axi.r.bits.data  := out.r.bits.data
      axi.r.bits.resp  := out.r.bits.resp
      axi.r.bits.last  := out.r.bits.last
    }
  }
}

object TLUHToAXI4Diplomatic {
  /** `axi.node := TLUHToAXI4Diplomatic() := tl.node` */
  def apply(bp: BridgeParams = BridgeParams())(implicit p: Parameters) =
    LazyModule(new TLUHToAXI4Diplomatic(bp)).node
}
