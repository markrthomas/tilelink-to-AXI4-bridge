"""pyuvm testbench for TLUHToAXI4 (TL-UH → AXI4).

UVM shape (all on top of cocotb + pyuvm):

* ``TLSeqItem``   — one TL-A transaction (+ its collected TL-D response).
* ``TLDriver``    — drives TL-A beats, collects the matching TL-D response,
                    attaches it to the item, and broadcasts (item) on an
                    analysis port.  Single transaction at a time, mirroring
                    the bridge's per-engine single-outstanding capacity.
* ``AxiResponder``— behavioral AXI4 subordinate: sparse byte-addressed
                    memory, one outstanding write and one read.
* ``Scoreboard``  — subscribes to the driver; re-derives the expected TL-D
                    (opcode / source / size / data, incl. atomic RMW old
                    value) from its own TL-A reference memory and checks it.
* ``BridgeEnv``   — sequencer + driver + responder + scoreboard.
* sequences       — one per directed scenario (stimulus only; the scoreboard
                    owns the checking).
* ``BridgeTest``  — starts the clock, resets, runs the ConfigDB-selected seq.

Pairs with ``test/cpp/tb_main.cpp`` — same RTL, different driver.  Bridge
ports: 64-bit data / 32-bit address / 8 bytes per beat (``BridgeParams``).
"""

import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge
from pyuvm import (
    uvm_sequence_item, uvm_sequence, uvm_driver, uvm_component,
    uvm_subscriber, uvm_env, uvm_test, uvm_sequencer,
    uvm_analysis_port, uvm_root,
)

# ---- TL A-channel opcodes ----
OP_PUT_FULL   = 0
OP_PUT_PART   = 1
OP_ARITHMETIC = 2
OP_LOGICAL    = 3
OP_GET        = 4
OP_HINT       = 5
# ---- TL D-channel opcodes ----
D_ACCESS_ACK      = 0
D_ACCESS_ACK_DATA = 1
D_HINT_ACK        = 2
# ---- atomic params ----
ARITH_ADD = 4
LOGIC_XOR = 0
LOGIC_OR  = 1
LOGIC_AND = 2
LOGIC_SWAP = 3

BEAT_BYTES   = 8
FULL_MASK    = (1 << BEAT_BYTES) - 1


def beats_for_size(size: int) -> int:
    """TL→AXI burst beat count: max(1, (1<<size) // beat_bytes)."""
    total = 1 << size
    return 1 if total <= BEAT_BYTES else total // BEAT_BYTES


async def await_reset_low(dut):
    """Block until reset is a resolvable 0 (clock must be running).

    Guards the responder from sampling the bus while signals are still ``x``
    at time 0 — the old env sidestepped this by starting only after reset.
    """
    while True:
        await RisingEdge(dut.clock)
        v = dut.reset.value
        if v.is_resolvable and int(v) == 0:
            return


# =====================================================================
# Reference memory model (shared by the scoreboard)
# =====================================================================
class RefMem:
    """Byte-addressable expected memory; mirrors the C++/old-env model."""

    def __init__(self):
        self.mem: dict[int, int] = {}

    def apply_put(self, address: int, size: int, data: list[int],
                  masks: list[int]):
        beats = beats_for_size(size)
        base  = address & ~(BEAT_BYTES - 1)
        for beat in range(beats):
            d = data[beat]
            m = masks[beat]
            for b in range(BEAT_BYTES):
                if m & (1 << b):
                    self.mem[base + beat * BEAT_BYTES + b] = (d >> (8 * b)) & 0xFF

    def beat(self, address: int, beat_idx: int) -> int:
        base = address & ~(BEAT_BYTES - 1)
        a    = base + beat_idx * BEAT_BYTES
        data = 0
        for b in range(BEAT_BYTES):
            data |= (self.mem.get(a + b, 0) & 0xFF) << (8 * b)
        return data

    def _read_word(self, address: int, nbytes: int) -> int:
        val = 0
        for b in range(nbytes):
            val |= (self.mem.get(address + b, 0) & 0xFF) << (8 * b)
        return val

    def _write_word(self, address: int, nbytes: int, val: int):
        for b in range(nbytes):
            self.mem[address + b] = (val >> (8 * b)) & 0xFF

    def apply_atomic(self, address: int, size: int, is_arith: bool,
                     param: int, operand: int) -> int:
        """Apply the bridge's RMW semantics; return the OLD value."""
        nbytes = 1 << size
        mask   = (1 << (8 * nbytes)) - 1
        old    = self._read_word(address, nbytes)
        if is_arith:
            if param == ARITH_ADD:
                new = (old + operand) & mask
            else:  # MIN/MAX/MINU/MAXU — not exercised by the directed suite
                raise NotImplementedError(f"arith param {param} not modeled")
        else:
            if param == LOGIC_XOR:
                new = (old ^ operand) & mask
            elif param == LOGIC_OR:
                new = (old | operand) & mask
            elif param == LOGIC_AND:
                new = (old & operand) & mask
            elif param == LOGIC_SWAP:
                new = operand & mask
            else:
                raise NotImplementedError(f"logic param {param} not modeled")
        self._write_word(address, nbytes, new)
        return old


# =====================================================================
# Sequence item
# =====================================================================
class TLSeqItem(uvm_sequence_item):
    def __init__(self, name="TLSeqItem"):
        super().__init__(name)
        self.opcode  = OP_GET
        self.size    = 0
        self.source  = 0
        self.address = 0
        self.param   = 0
        self.data: list[int]  = []
        self.mask: list[int]  = []
        # filled in by the driver:
        self.rsp_opcode  = None
        self.rsp_size    = None
        self.rsp_source  = None
        self.rsp_denied  = False
        self.rsp_corrupt = False
        self.rsp_data: list[int] = []

    def __str__(self):
        return (f"TL op={self.opcode} size={self.size} src={self.source} "
                f"addr={self.address:#x} param={self.param}")


# =====================================================================
# Driver
# =====================================================================
class TLDriver(uvm_driver):
    def build_phase(self):
        self.dut = cocotb.top
        self.ap  = uvm_analysis_port("ap", self)

    def _set_a_idle(self):
        d = self.dut
        d.io_tl_a_valid.value        = 0
        d.io_tl_a_bits_opcode.value  = 0
        d.io_tl_a_bits_param.value   = 0
        d.io_tl_a_bits_size.value    = 0
        d.io_tl_a_bits_source.value  = 0
        d.io_tl_a_bits_address.value = 0
        d.io_tl_a_bits_mask.value    = 0
        d.io_tl_a_bits_data.value    = 0
        d.io_tl_a_bits_corrupt.value = 0

    def _drive_a_beat(self, opcode, size, source, address, data, mask, param):
        d = self.dut
        d.io_tl_a_valid.value        = 1
        d.io_tl_a_bits_opcode.value  = opcode
        d.io_tl_a_bits_param.value   = param
        d.io_tl_a_bits_size.value    = size
        d.io_tl_a_bits_source.value  = source
        d.io_tl_a_bits_address.value = address
        d.io_tl_a_bits_mask.value    = mask
        d.io_tl_a_bits_data.value    = data
        d.io_tl_a_bits_corrupt.value = 0

    async def _wait_a_fire(self):
        while True:
            await RisingEdge(self.dut.clock)
            if int(self.dut.io_tl_a_ready.value) == 1:
                return

    async def _collect_response(self, item: TLSeqItem, beats: int):
        d = self.dut
        got = 0
        corrupt = False
        data_beats: list[int] = []
        while got < beats:
            await RisingEdge(d.clock)
            if int(d.io_tl_d_valid.value) == 1 and \
               int(d.io_tl_d_bits_source.value) == item.source:
                item.rsp_opcode = int(d.io_tl_d_bits_opcode.value)
                item.rsp_size   = int(d.io_tl_d_bits_size.value)
                item.rsp_source = int(d.io_tl_d_bits_source.value)
                item.rsp_denied = bool(int(d.io_tl_d_bits_denied.value))
                corrupt = corrupt or bool(int(d.io_tl_d_bits_corrupt.value))
                if item.rsp_opcode == D_ACCESS_ACK_DATA:
                    data_beats.append(int(d.io_tl_d_bits_data.value))
                got += 1
        item.rsp_corrupt = corrupt
        item.rsp_data    = data_beats

    async def run_phase(self):
        self.dut.io_tl_d_ready.value = 1   # always accept D
        self._set_a_idle()
        while True:
            item = await self.seq_item_port.get_next_item()
            # drive the request's A beat(s)
            nbeats = len(item.data) if item.opcode in (OP_PUT_FULL, OP_PUT_PART) \
                     else 1
            if nbeats == 0:
                nbeats = 1
            for i in range(nbeats):
                beat_data = item.data[i] if item.data else 0
                beat_mask = item.mask[i] if item.mask else FULL_MASK
                self._drive_a_beat(item.opcode, item.size, item.source,
                                   item.address, beat_data, beat_mask,
                                   item.param)
                await self._wait_a_fire()
            self._set_a_idle()
            # collect the D response
            rbeats = beats_for_size(item.size) if item.opcode == OP_GET else 1
            await self._collect_response(item, rbeats)
            self.ap.write(item)
            self.seq_item_port.item_done()


# =====================================================================
# Behavioral AXI4 subordinate
# =====================================================================
class AxiResponder(uvm_component):
    def build_phase(self):
        self.dut = cocotb.top
        self.mem: dict[int, int] = {}

    async def _wait_handshake(self, valid_attr, ready_attr):
        d = self.dut
        while True:
            await RisingEdge(d.clock)
            if int(getattr(d, valid_attr).value) == 1 and \
               int(getattr(d, ready_attr).value) == 1:
                return

    async def _write_loop(self):
        d = self.dut
        while True:
            d.io_axi_aw_ready.value = 1
            await self._wait_handshake("io_axi_aw_valid", "io_axi_aw_ready")
            aw_addr = int(d.io_axi_aw_bits_addr.value)
            aw_len  = int(d.io_axi_aw_bits_len.value)
            aw_id   = int(d.io_axi_aw_bits_id.value)
            d.io_axi_aw_ready.value = 0

            d.io_axi_w_ready.value = 1
            base = aw_addr & ~(BEAT_BYTES - 1)
            beat = 0
            while True:
                await self._wait_handshake("io_axi_w_valid", "io_axi_w_ready")
                wd   = int(d.io_axi_w_bits_data.value)
                strb = int(d.io_axi_w_bits_strb.value)
                last = int(d.io_axi_w_bits_last.value) == 1
                addr = base + beat * BEAT_BYTES
                for b in range(BEAT_BYTES):
                    if strb & (1 << b):
                        self.mem[addr + b] = (wd >> (8 * b)) & 0xFF
                if last:
                    assert beat == aw_len, \
                        f"WLAST/AWLEN mismatch: wlast at beat {beat}, awLen={aw_len}"
                    break
                beat += 1
            d.io_axi_w_ready.value = 0

            d.io_axi_b_valid.value     = 1
            d.io_axi_b_bits_id.value   = aw_id
            d.io_axi_b_bits_resp.value = 0
            await self._wait_handshake("io_axi_b_valid", "io_axi_b_ready")
            d.io_axi_b_valid.value = 0

    async def _read_loop(self):
        d = self.dut
        while True:
            d.io_axi_ar_ready.value = 1
            await self._wait_handshake("io_axi_ar_valid", "io_axi_ar_ready")
            ar_addr = int(d.io_axi_ar_bits_addr.value)
            ar_len  = int(d.io_axi_ar_bits_len.value)
            ar_id   = int(d.io_axi_ar_bits_id.value)
            d.io_axi_ar_ready.value = 0

            base = ar_addr & ~(BEAT_BYTES - 1)
            for beat in range(ar_len + 1):
                addr = base + beat * BEAT_BYTES
                data = 0
                for b in range(BEAT_BYTES):
                    data |= (self.mem.get(addr + b, 0) & 0xFF) << (8 * b)
                d.io_axi_r_valid.value     = 1
                d.io_axi_r_bits_data.value = data
                d.io_axi_r_bits_id.value   = ar_id
                d.io_axi_r_bits_resp.value = 0
                d.io_axi_r_bits_last.value = 1 if beat == ar_len else 0
                await self._wait_handshake("io_axi_r_valid", "io_axi_r_ready")
            d.io_axi_r_valid.value     = 0
            d.io_axi_r_bits_last.value = 0

    async def run_phase(self):
        await await_reset_low(self.dut)
        cocotb.start_soon(self._write_loop())
        cocotb.start_soon(self._read_loop())


# =====================================================================
# Scoreboard — independent, re-derives every expected response
# =====================================================================
class Scoreboard(uvm_subscriber):
    def build_phase(self):
        self.ref = RefMem()

    def write(self, item: TLSeqItem):
        op = item.opcode
        if op in (OP_PUT_FULL, OP_PUT_PART):
            assert item.rsp_opcode == D_ACCESS_ACK, \
                f"Put expected AccessAck, got {item.rsp_opcode} ({item})"
            assert not item.rsp_denied, f"Put denied unexpectedly ({item})"
            assert not item.rsp_corrupt
            self.ref.apply_put(item.address, item.size, item.data, item.mask)

        elif op == OP_GET:
            beats  = beats_for_size(item.size)
            expect = [self.ref.beat(item.address, b) for b in range(beats)]
            assert item.rsp_opcode == D_ACCESS_ACK_DATA, \
                f"Get expected AccessAckData, got {item.rsp_opcode} ({item})"
            assert item.rsp_source == item.source, \
                f"Get source {item.rsp_source} != {item.source}"
            assert item.rsp_size == item.size, \
                f"Get size {item.rsp_size} != {item.size}"
            assert not item.rsp_denied and not item.rsp_corrupt
            assert item.rsp_data == expect, \
                f"Get data {[hex(x) for x in item.rsp_data]} != " \
                f"{[hex(x) for x in expect]} ({item})"

        elif op == OP_HINT:
            assert item.rsp_opcode == D_HINT_ACK, \
                f"Hint expected HintAck, got {item.rsp_opcode} ({item})"
            assert item.rsp_source == item.source

        elif op in (OP_ARITHMETIC, OP_LOGICAL):
            old = self.ref.apply_atomic(item.address, item.size,
                                        op == OP_ARITHMETIC, item.param,
                                        item.data[0])
            assert item.rsp_opcode == D_ACCESS_ACK_DATA, \
                f"Atomic expected AccessAckData, got {item.rsp_opcode} ({item})"
            assert not item.rsp_denied and not item.rsp_corrupt
            assert item.rsp_data == [old], \
                f"Atomic old value {[hex(x) for x in item.rsp_data]} != " \
                f"[{old:#x}] ({item})"
        else:
            assert False, f"unknown TL opcode {op}"


# =====================================================================
# Environment
# =====================================================================
class BridgeEnv(uvm_env):
    def build_phase(self):
        self.seqr  = uvm_sequencer("seqr", self)
        self.drv   = TLDriver("drv", self)
        self.axi   = AxiResponder("axi", self)
        self.sb    = Scoreboard("sb", self)

    def connect_phase(self):
        self.drv.seq_item_port.connect(self.seqr.seq_item_export)
        self.drv.ap.connect(self.sb.analysis_export)


# =====================================================================
# Reset helper
# =====================================================================
async def reset_dut(dut, cycles: int = 8):
    dut.reset.value = 1
    for name in (
        "io_tl_a_valid", "io_tl_a_bits_opcode", "io_tl_a_bits_param",
        "io_tl_a_bits_size", "io_tl_a_bits_source", "io_tl_a_bits_address",
        "io_tl_a_bits_mask", "io_tl_a_bits_data", "io_tl_a_bits_corrupt",
        "io_tl_d_ready",
        "io_axi_aw_ready", "io_axi_w_ready",
        "io_axi_b_valid", "io_axi_b_bits_id", "io_axi_b_bits_resp",
        "io_axi_ar_ready",
        "io_axi_r_valid", "io_axi_r_bits_id", "io_axi_r_bits_data",
        "io_axi_r_bits_resp", "io_axi_r_bits_last",
    ):
        getattr(dut, name).value = 0
    for _ in range(cycles):
        await RisingEdge(dut.clock)
    dut.reset.value = 0
    await RisingEdge(dut.clock)


# =====================================================================
# Sequence helpers + directed sequences
# =====================================================================
def _put_full_masks(address, size):
    beats = beats_for_size(size)
    if (1 << size) < BEAT_BYTES:
        nbytes = 1 << size
        off    = address & (BEAT_BYTES - 1)
        return [((1 << nbytes) - 1) << off] + [FULL_MASK] * (beats - 1)
    return [FULL_MASK] * beats


class _BaseSeq(uvm_sequence):
    async def _send(self, item: TLSeqItem):
        await self.start_item(item)
        await self.finish_item(item)
        return item

    async def put_full(self, address, size, source, data):
        it = TLSeqItem()
        it.opcode, it.size, it.source, it.address = OP_PUT_FULL, size, source, address
        it.data = list(data)
        it.mask = _put_full_masks(address, size)
        return await self._send(it)

    async def put_partial(self, address, size, source, data, masks):
        it = TLSeqItem()
        it.opcode, it.size, it.source, it.address = OP_PUT_PART, size, source, address
        it.data = list(data)
        it.mask = list(masks)
        return await self._send(it)

    async def get(self, address, size, source):
        it = TLSeqItem()
        it.opcode, it.size, it.source, it.address = OP_GET, size, source, address
        return await self._send(it)

    async def hint(self, address, size, source):
        it = TLSeqItem()
        it.opcode, it.size, it.source, it.address = OP_HINT, size, source, address
        return await self._send(it)

    async def arithmetic(self, address, size, source, param, operand):
        it = TLSeqItem()
        it.opcode, it.size, it.source, it.address = OP_ARITHMETIC, size, source, address
        it.param, it.data = param, [operand]
        return await self._send(it)

    async def logical(self, address, size, source, param, operand):
        it = TLSeqItem()
        it.opcode, it.size, it.source, it.address = OP_LOGICAL, size, source, address
        it.param, it.data = param, [operand]
        return await self._send(it)


class AlignedPutGetSeq(_BaseSeq):
    async def body(self):
        WDATA = 0xDEADBEEFCAFEBABE
        await self.put_full(0x100, 3, 1, [WDATA])
        await self.get(0x100, 3, 2)


class SubBusHalvesSeq(_BaseSeq):
    async def body(self):
        await self.put_full(0x200, 2, 3, [0x00000000A5A5A5A5])
        await self.put_full(0x204, 2, 3, [0xC3C3C3C300000000])
        await self.get(0x200, 2, 4)
        await self.get(0x204, 2, 4)


class FourBeatBurstSeq(_BaseSeq):
    async def body(self):
        payload = [0x1111111111111111, 0x2222222222222222,
                   0x3333333333333333, 0x4444444444444444]
        await self.put_full(0x400, 5, 5, payload)
        await self.get(0x400, 5, 6)


class TwoBeatPartialSeq(_BaseSeq):
    async def body(self):
        data  = [0x1010101010101010, 0x2020202020202020]
        masks = [0xF0, 0x0F]
        await self.put_partial(0x600, 4, 11, data, masks)
        await self.get(0x600, 4, 12)


class HintSeq(_BaseSeq):
    async def body(self):
        await self.hint(0x700, 3, 13)


class ByteAtOffsetSeq(_BaseSeq):
    async def body(self):
        val = 0xEE << (8 * 3)
        await self.put_full(0x803, 0, 14, [val])
        await self.get(0x803, 0, 15)


class AtomicAddSeq(_BaseSeq):
    async def body(self):
        await self.put_full(0x1000, 3, 1, [10])
        await self.arithmetic(0x1000, 3, 2, ARITH_ADD, 20)
        await self.get(0x1000, 3, 3)


class AtomicXorSeq(_BaseSeq):
    async def body(self):
        await self.put_full(0x2000, 3, 1, [0xAA])
        await self.logical(0x2000, 3, 2, LOGIC_XOR, 0xFF)
        await self.get(0x2000, 3, 3)


class AtomicSwapSeq(_BaseSeq):
    async def body(self):
        await self.put_full(0x3000, 3, 1, [0x1234])
        await self.logical(0x3000, 3, 2, LOGIC_SWAP, 0x5678)
        await self.get(0x3000, 3, 3)


# =====================================================================
# Constrained-random sequence (the base for seeded random UVM runs)
# =====================================================================
class RandomSeq(_BaseSeq):
    """N random TL transactions, checked by the same Scoreboard.

    Deterministic per seed (``random.Random(seed)``).  Seed and count come
    from the environment (``UVM_RAND_SEED`` / ``UVM_RAND_N``) so a failing
    run replays exactly: ``make uvm-rand SEED=<s> N=<n>``.

    Stimulus is kept TileLink-legal and within what the reference model
    covers: aligned addresses in a bounded window; arithmetic atomics use
    ADD (the modeled op); PutPartial is full-beat (size>=3) so any per-beat
    byte mask is legal; the driver is single-outstanding so there are no
    concurrency/alias hazards to design around.
    """

    ADDR_LO = 0x0
    ADDR_HI = 0x4000

    def _aligned_addr(self, rng, size):
        step = 1 << size
        return rng.randrange(self.ADDR_LO, self.ADDR_HI, step)

    async def body(self):
        seed = int(os.environ.get("UVM_RAND_SEED", "1"))
        n    = int(os.environ.get("UVM_RAND_N", "50"))
        rng  = random.Random(seed)
        cocotb.log.info(f"RandomSeq: seed={seed} n={n}")

        for _ in range(n):
            op  = rng.choice([OP_GET, OP_PUT_FULL, OP_PUT_PART,
                              OP_HINT, OP_ARITHMETIC, OP_LOGICAL])
            src = rng.randint(0, 15)

            if op == OP_ARITHMETIC:
                size = 3
                await self.arithmetic(self._aligned_addr(rng, size), size, src,
                                      ARITH_ADD, rng.getrandbits(64))
            elif op == OP_LOGICAL:
                size  = 3
                param = rng.choice([LOGIC_XOR, LOGIC_OR, LOGIC_AND, LOGIC_SWAP])
                await self.logical(self._aligned_addr(rng, size), size, src,
                                   param, rng.getrandbits(64))
            elif op == OP_HINT:
                size = rng.randint(0, 3)
                await self.hint(self._aligned_addr(rng, size), size, src)
            elif op == OP_GET:
                size = rng.randint(0, 5)
                await self.get(self._aligned_addr(rng, size), size, src)
            elif op == OP_PUT_FULL:
                size  = rng.randint(0, 5)
                beats = beats_for_size(size)
                data  = [rng.getrandbits(64) for _ in range(beats)]
                await self.put_full(self._aligned_addr(rng, size), size, src, data)
            else:  # OP_PUT_PART — full-beat only, so any 8-bit mask is legal
                size  = rng.randint(3, 5)
                beats = beats_for_size(size)
                data  = [rng.getrandbits(64) for _ in range(beats)]
                masks = [rng.getrandbits(8) for _ in range(beats)]
                await self.put_partial(self._aligned_addr(rng, size), size, src,
                                       data, masks)


# =====================================================================
# Base test
# =====================================================================
# Module-global the entry shim uses to hand the chosen sequence to the test
# (ConfigDB is reset between run_test invocations; a global is simplest).
_PENDING_SEQ = None


class BridgeTest(uvm_test):
    def build_phase(self):
        self.env = BridgeEnv("env", self)

    async def run_phase(self):
        self.raise_objection()
        seq = _PENDING_SEQ.create("seq")
        await seq.start(self.env.seqr)
        self.drop_objection()


async def run_scenario(dut, seqcls):
    """cocotb entry shim: start the clock + reset, then run one BridgeTest.

    Clock and reset are driven here (before ``run_test``) so the bus is
    live and resolvable by the time the UVM run phase starts — starting the
    clock inside a component's ``run_phase`` races the phase scheduler.
    """
    global _PENDING_SEQ
    _PENDING_SEQ = seqcls
    cocotb.start_soon(Clock(dut.clock, 10, units="ns").start())
    await reset_dut(dut)
    await uvm_root().run_test(BridgeTest)
