"""pyuvm entry points for the TLUHToAXI4 directed suite.

Each ``@cocotb.test`` selects one directed sequence and runs a single
``BridgeTest``; the scoreboard in ``tb.tl_uh`` owns all checking.  The
UVM components live in ``tb/tl_uh.py``.  This replaces the former
hand-rolled cocotb coroutines check-for-check (same 9 scenarios).
"""

import cocotb

from tb.tl_uh import (
    run_scenario,
    AlignedPutGetSeq, SubBusHalvesSeq, FourBeatBurstSeq, TwoBeatPartialSeq,
    HintSeq, ByteAtOffsetSeq, AtomicAddSeq, AtomicXorSeq, AtomicSwapSeq,
)


@cocotb.test()
async def test_aligned_put_get(dut):
    """64-bit aligned PutFull + Get round-trip at 0x100."""
    await run_scenario(dut, AlignedPutGetSeq)


@cocotb.test()
async def test_sub_bus_halves(dut):
    """32-bit writes at the low and high halves of an 8-byte beat."""
    await run_scenario(dut, SubBusHalvesSeq)


@cocotb.test()
async def test_4beat_burst(dut):
    """32-byte burst (size=5, 4 beats) write + read at 0x400."""
    await run_scenario(dut, FourBeatBurstSeq)


@cocotb.test()
async def test_2beat_partial(dut):
    """PutPartialData burst (2 beats), per-beat WSTRB pattern, then Get."""
    await run_scenario(dut, TwoBeatPartialSeq)


@cocotb.test()
async def test_hint(dut):
    """Hint -> HintAck."""
    await run_scenario(dut, HintSeq)


@cocotb.test()
async def test_byte_at_offset(dut):
    """Single-byte (size=0) write+read at offset 3 of a beat."""
    await run_scenario(dut, ByteAtOffsetSeq)


@cocotb.test()
async def test_atomic_add(dut):
    """Atomic Arithmetic ADD at 0x1000 (returns old, writes sum)."""
    await run_scenario(dut, AtomicAddSeq)


@cocotb.test()
async def test_atomic_xor(dut):
    """Atomic Logical XOR at 0x2000."""
    await run_scenario(dut, AtomicXorSeq)


@cocotb.test()
async def test_atomic_swap(dut):
    """Atomic Logical SWAP at 0x3000."""
    await run_scenario(dut, AtomicSwapSeq)
