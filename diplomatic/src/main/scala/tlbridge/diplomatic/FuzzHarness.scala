package tlbridge.diplomatic

import chisel3._
import circt.stage.ChiselStage
import org.chipsalliance.cde.config.Parameters
import org.chipsalliance.diplomacy.lazymodule.{LazyModule, LazyModuleImp}
import freechips.rocketchip.diplomacy.{AddressSet, BufferParams}
import freechips.rocketchip.tilelink.{TLBuffer, TLDelayer, TLFuzzer, TLRAMModel}
import freechips.rocketchip.amba.axi4.{AXI4Deinterleaver, AXI4Fragmenter, AXI4RAM}

import tlbridge.BridgeParams

/** rocket-chip's own TL->AXI4 unit-test shape (amba/axi4/Test.scala
  * AXI4FullFuzzRAM) with OUR bridge in place of rocket-chip's TLToAXI4:
  *
  *   TLFuzzer -> TLRAMModel -> TLDelayer/TLBuffer -> TLUHToAXI4Diplomatic
  *            -> AXI4Deinterleaver -> AXI4Fragmenter -> AXI4RAM
  *
  * Independent checkers, none of them ours:
  *  - TLRAMModel: rocket-chip's TL reference memory model; asserts if any Get /
  *    atomic returns data a legal TL memory could not have returned.
  *  - TLMonitor: rocket-chip inserts one on every TL edge (MonitorsEnabled is on
  *    by default) - protocol-checks the bridge's D-channel responses.
  *  - Diplomacy itself: the bridge's advertised capabilities are negotiated, so
  *    the fuzzer only issues ops/sizes the node says the RTL supports.
  * The fuzzer is LFSR-driven, so a given txn count is one deterministic stream.
  */
class TLUHToAXI4FuzzRAM(txns: Int, inFlight: Int)(implicit p: Parameters) extends LazyModule {
  val bp     = BridgeParams()
  val fuzz   = LazyModule(new TLFuzzer(txns, inFlight = inFlight))
  val model  = LazyModule(new TLRAMModel("TLUHToAXI4FuzzRAM"))
  val bridge = LazyModule(new TLUHToAXI4Diplomatic(bp))
  val ram    = LazyModule(new AXI4RAM(AddressSet(0x0, 0x3ff), beatBytes = bp.beatBytes, wcorrupt = false))

  ram.node := AXI4Fragmenter() := AXI4Deinterleaver(1 << bp.sizeBits) := bridge.node :=
    TLDelayer(0.1) := TLBuffer(BufferParams.flow) := TLDelayer(0.2) := model.node := fuzz.node

  lazy val module = new Impl
  class Impl extends LazyModuleImp(this) {
    val io = IO(new Bundle { val finished = Output(Bool()) })
    io.finished := fuzz.module.io.finished
  }
}

/** Emits generated/diplomatic/TLUHToAXI4FuzzRAM.sv (run from the repo root:
  * `make dip-elab`; the bridge itself stays a BlackBox -> generated/TLUHToAXI4.sv).
  *   -Dtxns=<n>      fuzzer operations      (default 5000, as rocket-chip's tests)
  *   -DinFlight=<n>  outstanding TL sources (default 16 = 2^BridgeParams.sourceBits)
  */
object DiplomaticMain extends App {
  val txns     = sys.props.getOrElse("txns", "5000").toInt
  val inFlight = sys.props.getOrElse("inFlight", "16").toInt
  val outDir   = sys.props.getOrElse("outDir", "../generated/diplomatic")   // sbt runs with cwd = diplomatic/
  // Split emit: one file per module + rocket-chip's Verilog black-box resources
  // (plusarg_reader.v).  A single-file emit appends a black-box .f list after the
  // last module, which isn't SV.  ChiselStage's own --split-verilog passes the
  // output dir to firtool (firtool's flag alone, via emitSystemVerilogFile, has none).
  (new ChiselStage).execute(
    Array("--target", "systemverilog", "--split-verilog", "--target-dir", outDir),
    Seq(chisel3.stage.ChiselGeneratorAnnotation(() => LazyModule(new TLUHToAXI4FuzzRAM(txns, inFlight)(Parameters.empty)).module)) ++
      Seq("-disable-all-randomization", "-strip-debug-info").map(circt.stage.FirtoolOption(_)))
  println(s"Wrote $outDir/ (top TLUHToAXI4FuzzRAM; txns=$txns inFlight=$inFlight; bridge = BlackBox generated/TLUHToAXI4.sv)")
}
