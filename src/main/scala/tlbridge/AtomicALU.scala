package tlbridge

import chisel3._
import chisel3.util._

/** Width-correct TileLink atomic ALU (ArithmeticData / LogicalData).
  *
  * A TL atomic's operand is 2^lgSize bytes (<= one beat), carried in its own byte
  * lane(s) at addr % beatBytes.  The operation is done AT THAT WIDTH: the operand
  * lanes are extracted, compared/added as a (2^lgSize)-byte value - signed MIN/MAX
  * use the operand's own top bit, ADD gets no carry in from neighbouring lanes and
  * drops its carry out - and the result is put back in the same lanes.  Lanes
  * outside the operand are 0; the AXI write's WSTRB (= the TL mask) covers only the
  * operand, so they are never written.
  *
  * (Previously the bridges computed over the whole beat, so a sub-word ADD took a
  * carry from the lower lanes and MIN/MAX compared bytes outside the operand -
  * found by rocket-chip's TLFuzzer + TLRAMModel through diplomatic/.)
  */
object AtomicALU {
  def apply(p: BridgeParams, isArith: Bool, param: UInt, lgSize: UInt, addr: UInt,
            old: UInt, operand: UInt): UInt = {
    val bySize = (0 to p.beatSizeLg).map { lg =>
      val w  = 8 << lg
      val sh = if (lg == p.beatSizeLg) 0.U else Cat(addr(p.beatSizeLg - 1, lg), 0.U((lg + 3).W))
      val a  = (old >> sh)(w - 1, 0)
      val b  = (operand >> sh)(w - 1, 0)
      val r  = WireDefault(0.U(w.W))
      when(isArith) {
        switch(param) {
          is(0.U) { r := Mux(a.asSInt < b.asSInt, a, b) } // MIN
          is(1.U) { r := Mux(a.asSInt > b.asSInt, a, b) } // MAX
          is(2.U) { r := Mux(a < b, a, b) }               // MINU
          is(3.U) { r := Mux(a > b, a, b) }               // MAXU
          is(4.U) { r := a + b }                          // ADD (w bits: carry out dropped)
        }
      }.otherwise {
        switch(param) {
          is(0.U) { r := a ^ b }                          // XOR
          is(1.U) { r := a | b }                          // OR
          is(2.U) { r := a & b }                          // AND
          is(3.U) { r := b }                              // SWAP
        }
      }
      lg.U -> (r << sh)(p.dataBits - 1, 0)
    }
    MuxLookup(lgSize, bySize.last._2)(bySize)
  }
}
