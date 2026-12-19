# Assertions & Properties — tilelink_to_AXI4

**As of:** 2026-05-28 (added TL-UL → AXI4-Lite and TL-UC → AXI4 variants)

Single catalog of every property used to validate the bridges in this
repo — formal assertions, formal environment assumptions, cover goals,
and scoreboard-level checks in the testbenches.  Cross-reference this
when adding new properties so you don't duplicate, and when triaging a
failure so you can quickly find where a claim is made.

Sections §1–§6 cover the **TL-UH → AXI4 bridge** (`TLUHToAXI4`), which
has four execution engines (read, write, hint, atomic).  Section §7
covers the sibling **TL-UL → AXI4-Lite bridge** (`TLULToAXILite`).
Section §8 covers the **TL-UC → AXI4 bridge** (`TLUCToAXI4`), which
adds Acquire/Release engines and the TL-C B/C/E channels on top of the
TL-UH engines.

---

## 1. Formal safety assertions (BMC depth 30)

All gated on `chk = f_past_valid && !reset` so they fire only after the
design has seen a full reset pulse.  Defined in
[`verification/formal/tluhtoaxi4_props.sv`](../verification/formal/tluhtoaxi4_props.sv).

| ID | Property | Location | Engines |
|----|----------|----------|---------|
| F2 | `D.source == ghost.xact_source` snapshotted by the corresponding engine when it accepted the transaction | `tluhtoaxi4_props.sv:507-521` | Read, Write, Hint, Atomic |
| F3 | `D.size == ghost.xact_size` snapshotted at admission | `tluhtoaxi4_props.sv:524-535` | Read, Write, Hint, Atomic |
| F6 | `AW.burst == AR.burst == INCR (01)` and `AW.size == AR.size == 3` (log2(beatBytes)) | `tluhtoaxi4_props.sv:404-411` | AXI side |
| F8 | `AW.addr[2:0] == AR.addr[2:0] == 0` (beatBytes alignment) | `tluhtoaxi4_props.sv:414-417` | AXI side |
| F-LOCK | `AW.lock == 1` iff atomic engine is driving AW; `AR.lock == 1` iff atomic engine is driving AR. Structural check that no other engine accidentally raises lock | `tluhtoaxi4_props.sv:540-547` | All |
| —  | `D.corrupt == 0` for `AccessAck` and `HintAck` (corrupt is only meaningful for read data) | `tluhtoaxi4_props.sv:550-552` | Write, Hint |

**Result:** all pass at BMC depth 30 (`make formal`).

**Read-vs-atomic disambiguation.** Both engines produce `D.opcode = AccessAckData`,
so the wrapper distinguishes them by whether AXI R fires concurrently
with D: the read engine ties `r.ready := tl.d.ready` in `dSelR`, so
read's `d_fire` always coincides with `r_fire`; atomic captures R earlier
and emits D from `aOldData`, so atomic's `d_fire` has `r_fire == 0`.

### Deferred properties

These were on the original wishlist and remain open:

| ID | Property | Why deferred |
|----|----------|--------------|
| F1 | Number of AXI bursts conserves with number of TL transactions per engine | Needs counters across the BMC window; the bounded-step proof would be brittle |
| F4 | AXI ID-vs-source consistency under concurrent traffic | Currently enforced by environment assumption rather than asserted — the bridge's source→ID pad is structurally trivial and is captured by F2 |
| F5 | TL response opcode matches request opcode | Implicit in the per-engine F2/F3 assertions (each gated on the matching D opcode), but a stronger D-opcode assertion would be cleaner |
| F7 | WSTRB ⊆ requested mask on each W beat | Requires inspecting the in-flight A mask, not just snapshots — needs per-beat ghost |

Atomic-engine properties: **closed** — see F2/F3/F-LOCK above and C4
below.  The atomic ghost (`a_pending`, `a_xact_source`, `a_xact_size`)
mirrors the read/write/hint pattern.

---

## 2. Formal cover goals (witness must reach)

| ID | Cover goal | Location | Reached |
|----|------------|----------|---------|
| C1 | A write transaction completes (`D = AccessAck`, fire) | `tluhtoaxi4_props.sv:560-561` | step 7 |
| C2 | A read transaction completes (`D = AccessAckData`, fire) | `tluhtoaxi4_props.sv:564-565` | step 6 |
| C3 | A hint transaction completes (`D = HintAck`, fire) | `tluhtoaxi4_props.sv:568-569` | step 5 |
| C4 | An atomic RMW completes (`D = AccessAckData`, no concurrent `r_fire`, source matches atomic ghost) | `tluhtoaxi4_props.sv:573-575` | step 7 |

**Result:** all four witnesses found by `smtbmc` in `make formal`'s
`cover` task.

---

## 3. Formal environment assumptions

These constrain the formal engine's free inputs so it explores only TL/AXI
protocol-compliant traces.  An assumption is **not** verified — it
restricts the state space.  If an assumption is wrong, the safety
assertions may pass spuriously.  Audit this list when an assertion claim
starts feeling suspicious.

### TL master compliance

| ID | Assumption | Location | Rationale |
|----|-----------|----------|-----------|
| TL-A0 | `a.valid == 0` during reset | `tluhtoaxi4_props.sv:175` | Bridge does not accept A before reset deasserted |
| TL-A1 | `a.opcode ∈ {0, 1, 2, 3, 4, 5}` (PutFull, PutPart, Arith, Logic, Get, Hint) | `tluhtoaxi4_props.sv:179-185` | Reserved opcodes (6, 7) illegal per TL spec |
| TL-A2 | `a.size ≤ 6` (max 64 B = beatBytes × maxBurst) | `tluhtoaxi4_props.sv:188-189` | sizeBits=6 envelope |
| TL-A3 | A-channel bits stable while `valid && !ready` (irrevocability) | `tluhtoaxi4_props.sv:192-202` | TL master contract |
| TL-A4 | While inside a Put A burst (`w_in_burst`), `a.opcode/source/size` match the snapshotted burst | `tluhtoaxi4_props.sv:431-435` | Real TL contract — burst beats share a header |
| TL-A5 | Single-outstanding per engine: no new Get/Put/Hint/Atomic while same engine has a pending transaction | `tluhtoaxi4_props.sv:440-447` | Bridge's per-engine slot is 1-deep |
| TL-A6 | Atomic `a.size ≤ 3` (single beat, ≤ beatBytes) | `tluhtoaxi4_props.sv:453-454` | Bridge routes oversized atomics to error slot — keeps the ghost tight |
| TL-A7 | When read+atomic both pending, `r_xact_source != a_xact_source`; same for write+atomic | `tluhtoaxi4_props.sv:460-463` | AXI4 spec: outstanding transactions on the same channel must use unique IDs |

### AXI subordinate compliance

| ID | Assumption | Location | Rationale |
|----|-----------|----------|-----------|
| AXI-B0 | B-channel bits stable while `valid && !ready` | `tluhtoaxi4_props.sv:203-209` | AXI4 §A3.2.2 |
| AXI-R0 | R-channel bits stable while `valid && !ready` | `tluhtoaxi4_props.sv:212-220` | AXI4 §A3.2.2 |
| AXI-B1 | Any B response must match a pending write or atomic engine's source | `tluhtoaxi4_props.sv:469-471` | Slave doesn't fabricate responses; AXI ID uniqueness disambiguates write vs atomic |
| AXI-R1 | Any R response must match a pending read or atomic engine's source | `tluhtoaxi4_props.sv:472-474` | Same as B1 but for the R channel |

---

## 4. Scoreboard-level checks (Verilator C++ TB)

Run in `make sim` / `make regress`.  Defined in
[`test/cpp/tb_main.cpp`](../test/cpp/tb_main.cpp).  Each check is `CHECK(cond, fmt, ...)`
and increments the error counter on failure.

| ID | Check | Location | Scope |
|----|-------|----------|-------|
| TB-S1 | Per-source FIFO ordering: response source must match a pending request from that source | `tb_main.cpp:730-734` | Multi-engine concurrency safety |
| TB-S2 | `resp.size == job.req.size` | `tb_main.cpp:759-760` | Size preservation (sim-level F3) |
| TB-S3 | `resp.denied == job.expectDenied` | `tb_main.cpp:762-764` | Error propagation (AXI RRESP/BRESP, illegal opcode, illegal size) |
| TB-S4 | `resp.corrupt == job.expectCorrupt` | `tb_main.cpp:765-767` | Corrupt bit on read errors |
| TB-S5 | `resp.opcode == job.expectOpcode` | `tb_main.cpp:768-770` | D-opcode matches engine type (sim-level F5) |
| TB-S6 | For AckData responses: beat count and per-beat data match reference memory snapshot | `tb_main.cpp:772-784` | Functional correctness of bridge data path + AXI slave model |
| TB-S7 | Every per-source FIFO empty after run (no orphaned expectations) | `tb_main.cpp:789-794` | Completeness — no lost responses |
| TB-S8 | Peak total in-flight transactions ≥ 2 (assertion that the parallel engines actually overlap) | `tb_main.cpp` peak-concurrency check | Concurrency exercised |
| TB-S9 | Slave memory == reference memory byte-by-byte at end of run | `tb_main.cpp:810+` | Bridge faithfully forwards writes to AXI side |
| TB-AX1 | AXI slave model: `WLAST` aligns with `AWLEN` (slave-side protocol check) | `tb_main.cpp:289-294` | Bridge's burst length matches its `AWLEN` claim |

---

## 5. Lint checks (Verilator `--lint-only -Wall`)

Run in `make lint` (and `make regress`).  Treated as assertions: any
warning fails the build.

| ID | Check | Source | Suppressions |
|----|-------|--------|--------------|
| LINT-W0 | Verilator default `-Wall` (no warnings) | `make lint` | `UNUSEDSIGNAL`, `UNUSEDPARAM` (5 expected unused — documented in `Makefile`'s `LINT_SUPPRESS` block) |

---

## 6. pyuvm directed tests (Icarus)

Run in `make cocotb` (alias `make pyuvm`).  This suite is a pyuvm
testbench (`cocotb/tb/tl_uh.py`): a TL driver, a behavioral AXI4 responder
with a reference memory, and an **independent scoreboard** that re-derives
every expected TL-D response (opcode / source / size / data, including the
atomic RMW old value) from its own TL-A reference model — it is not a set
of in-test asserts.  Each `@cocotb.test` runs one directed sequence; the
scoreboard raises `AssertionError` on any mismatch.  Parity with the former
hand-rolled cocotb suite was proven by mutation (an injected
write-strobe-drop made 8 of 9 fail; `test_hint`, which has no data path,
correctly still passed).

| Test | Coverage | Location |
|------|----------|----------|
| `test_aligned_put_get` | Single-beat full-bus Put then Get | `cocotb/test_bridge.py` |
| `test_sub_bus_halves` | 32-bit writes at low + high halves of an 8 B beat | `cocotb/test_bridge.py` |
| `test_4beat_burst` | 32 B burst (size=5, 4 beats) | `cocotb/test_bridge.py` |
| `test_2beat_partial` | `PutPartialData` burst with per-beat WSTRB | `cocotb/test_bridge.py` |
| `test_hint` | Hint → HintAck single-beat | `cocotb/test_bridge.py` |
| `test_byte_at_offset` | size=0 byte at offset 3 of a beat | `cocotb/test_bridge.py` |
| `test_atomic_add` | `ArithmeticData` ADD RMW | `cocotb/test_bridge.py` |
| `test_atomic_xor` | `LogicalData` XOR RMW | `cocotb/test_bridge.py` |
| `test_atomic_swap` | `LogicalData` SWAP RMW | `cocotb/test_bridge.py` |

---

## 7. How to add a new property

1. **Decide layer.** Functional invariants → formal (high confidence,
   bounded depth).  Anything involving randomized data or burst-count
   inductive reasoning → scoreboard (cheap to write, runs every regress).
2. **Place it.** Formal: append to `tluhtoaxi4_props.sv` with an `// F<n>`
   comment header and a gate on `chk`.  Scoreboard: extend the verify
   loop in `tb_main.cpp` after the existing `CHECK(...)` block.
3. **Catalog it.** Add a row here with the same ID and a `file:line`
   anchor.  Update `doc/PLAN.md` if the property closes a deferred F-id.
4. **Re-run gates.** `make regress && make formal && make coverage`.
   Coverage may dip if the new assertion is "trap" code (unreachable
   error path) — that's OK as long as you stay above the 80 % floor.

---

## 7. TL-UL → AXI4-Lite bridge (`TLULToAXILite`)

The sibling AXI4-Lite bridge has a tighter property surface — no bursts,
no atomics, no read-burst lock — but mirrors the TL-UH catalog where
the concepts apply.  All formal artifacts live at
[`verification/formal/tlultoaxilite_props.sv`](../verification/formal/tlultoaxilite_props.sv)
and the `.sby` script next to it.  Defaults: `dataBits=32`, `sourceBits=4`,
`sizeBits=2`, `beatSizeLg=2`.

### 7.1 Formal safety assertions (BMC depth 20)

Engine disambiguation: the bridge ties `io_axi_b_ready := tl.d.ready`
only in `dSelW`, and `io_axi_r_ready := tl.d.ready` only in `dSelR`.
Defaults are zero elsewhere, so the helper wires `d_from_w`, `d_from_r`,
`d_from_he` identify which engine the arbiter selected for any D beat,
independent of opcode/denied combinations.  This is what makes a denied
`AccessAck` (BRESP error → W) cleanly distinguishable from a denied
`AccessAck` (local-error → E).

| ID | Property | Engines |
|----|----------|---------|
| F2 | `D.source == ghost.xact_source` snapshotted at admission | Read, Write, Hint, Error |
| F3 | `D.size == ghost.xact_size` snapshotted at admission | Read, Write, Hint, Error |
| F-UL-1 | `AW.addr[1:0] == AR.addr[1:0] == 0` (beatBytes alignment, default 32-bit data) | AXI side |
| — | `D.corrupt == 0` for `AccessAck` and `HintAck` | Write, Hint, Error |

**Result:** all pass at BMC depth 20 (`make formal-ulite`).

The TL-UH F6 (AxBURST/AxSIZE) and F-LOCK assertions don't apply: AXI4-Lite
has no `len`/`size`/`burst`/`lock` fields, so those properties are
trivially satisfied by the emitted port list (structural invariant —
verified by inspection at elaboration and by `make lint-ulite`).

### 7.2 Formal cover goals

| ID | Cover goal | Reached |
|----|------------|---------|
| C1 | A write transaction completes (`d_from_w`, AccessAck, not denied) | step 6 |
| C2 | A read transaction completes (`d_from_r`, AccessAckData) | step 6 |
| C3 | A hint transaction completes (`d_from_he`, HintAck) | step 5 |
| C4 | A local-error transaction completes (`d_from_he`, denied AccessAck) | step 5 |

**Result:** all four witnesses found by `smtbmc` in the `cover` task.

### 7.3 Formal environment assumptions

| ID | Assumption | Rationale |
|----|------------|-----------|
| UL-A0 | `a.valid == 0` during reset | Bridge does not accept A before reset deasserted |
| UL-A1 | `a.opcode ≤ 5` (PutFull, PutPart, Arith, Logic, Get, Hint) | Reserved opcodes (6, 7) excluded from the formal envelope |
| UL-A2 | A-channel bits stable while `valid && !ready` | TL master irrevocability |
| UL-A3 | Single-outstanding per engine: no second Get/Put/Hint of the same opcode while same engine is pending (errors may always re-enter the error slot is single-deep too) | Bridge's per-engine slot is 1-deep |
| UL-A4 | When `b.valid`, `w_pending` must be true | AXI slave doesn't fabricate write responses |
| UL-A5 | When `r.valid`, `r_pending` must be true | AXI slave doesn't fabricate read responses |
| AXI-Lite-B0 | B-channel `resp` stable while `valid && !ready` | AXI4-Lite §B1.1 |
| AXI-Lite-R0 | R-channel `data`/`resp` stable while `valid && !ready` | AXI4-Lite §B1.1 |

### 7.4 Scoreboard-level checks (Verilator C++ TB)

Run in `make sim-ulite`.  Defined in
[`test/cpp/tb_ulite.cpp`](../test/cpp/tb_ulite.cpp).

| ID | Check | Scope |
|----|-------|-------|
| ULTB-S1 | Per-source FIFO ordering: D response source matches a pending request from that source | Multi-engine concurrency safety |
| ULTB-S2 | `resp.size == job.req.size` | Size preservation (sim-level F3) |
| ULTB-S3 | `resp.denied == job.expectDenied` | Error propagation (RRESP/BRESP, unsupported, oversized) |
| ULTB-S4 | `resp.corrupt == job.expectCorrupt` | Corrupt bit on read errors |
| ULTB-S5 | `resp.opcode == job.expectOpcode` | D-opcode matches engine type |
| ULTB-S6 | `AccessAckData.data == ref.beat(address)` | Bridge data-path functional correctness |
| ULTB-S7 | Every per-source FIFO empty after run (no orphaned expectations) | Completeness |
| ULTB-S8 | Peak total in-flight transactions tracked and printed (sim achieves 3) | Concurrency exercised |

The AXI4-Lite slave model accepts `AW` and `W` in either order
(including same-cycle handshake of both), commits to memory once both
are present, and emits `B`.  Error injection at the same addresses as
the TL-UH TB (`0xD00` → RRESP=SLVERR, `0xD80` → BRESP=DECERR) so the
error-handling code paths are exercised identically across the two
bridges.

### 7.5 Cocotb directed tests (Icarus)

Run in `make cocotb-ulite`.  Defined in
[`cocotb/test_ulite.py`](../cocotb/test_ulite.py).

| Test | Coverage |
|------|----------|
| `test_aligned_put_get` | 32-bit aligned PutFull + Get round-trip |
| `test_byte_lanes` | size=0 write+read at each byte lane of the 32-bit beat |
| `test_half_word` | 16-bit writes at both halves of a beat, then full-beat Get |
| `test_partial_put` | PutPartialData with a custom mask — only middle bytes written |
| `test_hint` | Hint → HintAck |

### 7.6 Lint

Run in `make lint-ulite`.  Verilator `--lint-only -Wall` with the same
`UNUSEDSIGNAL`/`UNUSEDPARAM` suppressions used by the TL-UH bridge —
clean at 0 warnings.

---

## 8. TL-UC → AXI4 bridge (`TLUCToAXI4`)

The TL-UC bridge layers Acquire and Release engines plus the TL-C
B/C/E channels on top of the TL-UH bridge's read/write/hint/atomic
engines.  The carry-over engines reuse the same logic that's already
proven in §1 and §2; the catalog below covers only the **new**
behaviors.  All formal artifacts live at
[`verification/formal/tluctoaxi4_props.sv`](../verification/formal/tluctoaxi4_props.sv).

### 8.1 Formal safety assertions (BMC depth 30)

| ID | Property | Engines |
|----|----------|---------|
| F-UC-1 | `io_tl_b_valid == 0` always — bridge never issues a Probe | B |
| F-UC-2 | Every `D = GrantData` carries `source == acq_xact_source` and `param == toT`; engine snapshot has `hasData=1` | Acquire (AcquireBlock) |
| F-UC-3 | Every `D = Grant` carries `source == acq_xact_source` and `param == toT`; engine snapshot has `hasData=0` | Acquire (AcquirePerm) |
| F-UC-4 | Every `D = ReleaseAck` carries `source == rel_xact_source` and `size == rel_xact_size` | Release |
| F-UC-5 | AcquireBlock AR is aligned to beatBytes, `burst=INCR`, `size=log2(beatBytes)`, and `lock=0` (atomic engine is the only one that asserts AxLOCK) | Acquire |
| — | `D.ReleaseAck` never carries `corrupt` or `denied` (bridge ties to 0) | Release |
| — | `D.Grant` never carries `corrupt` | Acquire (no-data path) |
| D-UC-1 | `io_diag_wbErr == (io_diag_wbErrCount != 0)` — sticky writeback-error flag is set iff ≥1 error counted | Release / diag |
| D-UC-2 | When `io_diag_wbErr`, `io_diag_firstResp[1]` is set — the captured first BRESP is an error (SLVERR/DECERR) | Release / diag |
| D-UC-3 | Sticky + monotonic: `io_diag_wbErr` never self-clears and `io_diag_wbErrCount` never decreases (saturates at 255) | Release / diag |

A denied `ReleaseData` writeback cannot be reported on the `ReleaseAck`
(no legal `denied`), so it is recorded in the sticky, reset-only
`io_diag` status register; D-UC-1..3 prove that register and cover goals
C-UC-6 (error reachable) / C-UC-7 (count reaches ≥2) exercise it.

**Result:** all pass at BMC depth 30 (`make formal-uc`).

### 8.2 Formal cover goals

| ID | Cover goal | Reached |
|----|------------|---------|
| C-UC-1 | AcquireBlock completes (last GrantData beat fires) | step 6 |
| C-UC-2 | AcquirePerm completes (`Grant` fires, no R-channel traffic) | step 5 |
| C-UC-3 | Release (no data) completes (`ReleaseAck` with `rel_xact_hasData=0`) | step 6 |
| C-UC-4 | ReleaseData completes (`ReleaseAck` with `rel_xact_hasData=1`) | step 8 |
| C-UC-5 | GrantAck completes the Acquire flow (`E.fire` while `acq_pending`) | step 6 |

### 8.3 Formal environment assumptions

| ID | Assumption | Rationale |
|----|------------|-----------|
| UC-A0 | `a.valid == 0`, `c.valid == 0`, `e.valid == 0` during reset | Bridge does not accept any TL traffic pre-reset |
| UC-A1 | `a.opcode ∈ {0..7}` and `a.size ≤ 6` | TL-UC supports the full A-channel opcode envelope |
| UC-A2 | A-channel bits stable while `valid && !ready` | TL master irrevocability |
| UC-C1 | `c.opcode ∈ {6, 7}` (Release / ReleaseData only) and `c.size ≤ 6` | ProbeAck/ProbeAckData should never arrive (no probes issued) |
| UC-C2 | C-channel bits stable while `valid && !ready` | TL master irrevocability |
| UC-A3 | Single-outstanding per Acquire engine | Bridge's slot is 1-deep |
| UC-C3 | While `rel_pending` and `c.valid`, source/size/opcode match the snapshot taken at `rel_begin` (data may vary per beat) | Burst-stability: the master continues the in-flight Release transaction, not a fresh one |
| UC-E1 | `e.bits.sink == 0` | Single Acquire slot uses sink = 0 |
| UC-X1 | When Acquire and Atomic are both pending, their sources differ | AXI4 spec: outstanding transactions on the same channel must use unique IDs |
| UC-X2 | When Release and Atomic are both pending, their sources differ | Same as UC-X1 but for AW/B |
| UC-AT1 | Atomic A.size ≤ 3 (single beat) | Bridge routes oversized atomics to error slot |
| AXI-B0 / AXI-R0 | B/R channels stable while `valid && !ready` | AXI4 §A3.2.2 |

### 8.4 Scoreboard-level checks (Verilator C++ TB)

Run in `make sim-uc`.  Defined in
[`test/cpp/tb_uc.cpp`](../test/cpp/tb_uc.cpp).

| ID | Check | Scope |
|----|-------|-------|
| UCTB-S1 | Per-source FIFO ordering: D response matches a pending request from that source | Multi-engine concurrency safety |
| UCTB-S2 | `resp.size == job.req.size` | Size preservation |
| UCTB-S3 | `resp.denied == job.expectDenied` | AXI error propagation (RRESP/BRESP on Acquire/Release paths too) |
| UCTB-S4 | `resp.corrupt == job.expectCorrupt` | Corrupt bit on read errors |
| UCTB-S5 | `resp.opcode == job.expectOpcode` | D-opcode discipline (AccessAck/AckData/HintAck/Grant/GrantData/ReleaseAck routed correctly) |
| UCTB-S6 | `resp.param == job.expectParam` for Grant/GrantData | Always-grant-T invariant |
| UCTB-S7 | For Get/AcquireBlock: per-beat data matches reference memory | Functional correctness of data path |
| UCTB-S8 | Every per-source FIFO empty after run | Completeness |
| UCTB-S9 | TL-B never fires | Bridge never issues a Probe |
| UCTB-S10 | GrantAck queue drains (one E.fire per Acquire) | E-channel completion |

### 8.5 Cocotb directed tests (Icarus)

Run in `make cocotb-uc`.  Defined in
[`cocotb/test_uc.py`](../cocotb/test_uc.py).

| Test | Coverage |
|------|----------|
| `test_acquire_block_ntot` | Full cache-line read via AcquireBlock(NtoT), GrantData verified against ref memory, GrantAck sent on E |
| `test_acquire_block_ntob_grants_t` | AcquireBlock(NtoB) — verifies bridge always returns `toT` |
| `test_acquire_perm` | AcquirePerm(NtoT) — no AXI traffic, immediate Grant(toT) |
| `test_release_no_data` | Release(TtoN) → ReleaseAck, no AXI traffic |
| `test_release_data` | ReleaseData(TtoN) full-line writeback, then verify by re-AcquireBlock |
| `test_tluh_carryover` | Plain Get/Put/Hint still work through the extended bridge |

### 8.6 Lint

Run in `make lint-uc`.  Verilator `--lint-only -Wall` clean at 0
warnings with the same `UNUSEDSIGNAL`/`UNUSEDPARAM` suppressions used
by the TL-UH bridge.

---

## 9. TL-C → CHI bridge (`TLCToCHI`)

CHI Issue-E RN-F bridge with four engines running in parallel — acquire,
release, snoop, and uncached/atomic.  TxnID is a 2-bit partition
(`{2'b00,src}` acquire, `{2'b10,src}` release, `{2'b01,src}` uncached);
the snoop engine echoes the HN-chosen txnID.  All formal artifacts live
at [`verification/formal/tlctochi_props.sv`](../verification/formal/tlctochi_props.sv).

### 9.1 Formal safety assertions (BMC depth 30)

| ID | Property | Engine |
|----|----------|--------|
| F-CHI-1 | REQ opcode matches the snapshot `{opcode,param}` (acquire: NtoB→ReadShared, NtoT→ReadUnique, BtoT/AcquirePerm→MakeUnique; release: Release→Evict, ReleaseData(TtoB)→WriteCleanFull, (TtoN)→WriteBackFull) | Acquire, Release |
| F-CHI-2 | Every `txrsp` beat is exactly CompAck or SnpResp; CompAck `txnID == {0, acq_source}` | Acquire |
| F-CHI-3 | Grant/GrantData carry the acquire source; ReleaseAck carries the release source | Acquire, Release |
| F-CHI-4 | Every `txdat` beat is exactly CopyBackWrData / NonCopyBackWrData / SnpRespData; CopyBackWrData implies a live release | Release |
| F-CHI-5 | txnID partition — acquire REQs in `{ReadShared,ReadUnique,MakeUnique}`, release REQs in `{Evict,WriteCleanFull,WriteBackFull}` | Acquire, Release |
| F-CHI-6 | SnpResp (txrsp) / SnpRespData (txdat) fire only while a snoop is in flight and echo the snoop txnID | Snoop |
| F-CHI-7 | TL-B Probe valid only with a live snoop; Probe addr = snoop line addr; param toN for invalidating snoops, else toB | Snoop |
| F-CHI-8 | Probe/Release race determinism — each shared txrsp/txdat beat is owned by exactly one engine (no double-claim) | Snoop, Release, Acquire |
| F-CHI-9 | Uncached REQ opcode = documented map of TL-A `{opcode,param}` (Get→ReadOnce, Put→WriteUnique*, Hint→CleanShared/CleanInvalid, Arith/Logical→AtomicLoad*/Swap) | Uncached |
| F-CHI-10 | NonCopyBackWrData fires only with a live uncached write/atomic (never Get/Hint) | Uncached |
| F-CHI-11 | AccessAck/AccessAckData/HintAck fire only with a live uncached snapshot, carry its source, and match the op class | Uncached |
| D-CHI-1 | `io_diag_wbErr == (io_diag_wbErrCount != 0)` — sticky release-writeback-error flag is set iff ≥1 error counted | Release / diag |
| D-CHI-2 | When `io_diag_wbErr`, `io_diag_firstResp[1]` is set — the captured first RXRSP `respErr` is an error | Release / diag |
| D-CHI-3 | Sticky + monotonic: `io_diag_wbErr` never self-clears and `io_diag_wbErrCount` never decreases (saturates at 255) | Release / diag |

A denied release/writeback completion (CHI RXRSP `respErr`) cannot be
reported on the `ReleaseAck`, so it is recorded in the sticky, reset-only
`io_diag` status register (parity with TLUCToAXI4); D-CHI-1..3 prove it and
two cover goals (release error reachable; count reaches ≥2) exercise it.

**Result:** all pass at BMC depth 30 (`make formal-chi`).  Formal scopes
TL-A to single-beat (`size ≤ beat`) so each A.fire is owned by exactly
one engine; multi-beat Put is exercised in sim/cocotb.

### 9.2 Formal cover goals (21, all reached)

Grant, GrantData, ReleaseAck, CopyBackWrData, Evict, WriteBackFull,
Probe issued, SnpResp, SnpRespData, probe∧release both in flight,
snoop∧acquire both in flight, ReadOnce, WriteUniqueFull, CleanShared,
AtomicLoadAdd, AtomicSwap, NonCopyBackWrData, AccessAckData, HintAck.

### 9.3 Formal environment assumptions

| ID | Assumption | Rationale |
|----|------------|-----------|
| CHI-A1 | `a.opcode ∈ {0..7}`; acquire (6,7) param ≤2, logical (3) param ≤3, else param ≤4; `a.size ≤ 3` | Full A envelope, single-beat scope |
| CHI-C1 | `c.opcode ∈ {4..7}` (ProbeAck/Data, Release/Data), `c.param ≤ 2` | Legal C traffic |
| CHI-S1 | `rxsnp.opcode ∈ {SnpShared, SnpClean, SnpNotSharedDirty, SnpUnique, SnpCleanInvalid, SnpMakeInvalid}` | Implemented snoop set |
| CHI-T1 | `txreq/txrsp/txdat.ready` always high; `tl.b.ready` always high | Open-loop bridge view, no Probe stall |

### 9.4 Scoreboard-level checks (Verilator C++ TB)

Run in `make sim-chi` (28 directed + 120 randomized jobs, seed `0xC0FFEE`).
Defined in [`test/cpp/tb_chi.cpp`](../test/cpp/tb_chi.cpp) with a
hand-rolled CHI Home Node model.

| ID | Check | Scope |
|----|-------|-------|
| CHITB-S1 | Acquire D opcode/param match the requested NtoB/NtoT/BtoT/AcquirePerm | Acquire mapping |
| CHITB-S2 | Release completes (HN sees Evict, or CompDBIDResp + all CopyBackWrData beats) | Release writeback |
| CHITB-S3 | Snoop SnpResp/SnpRespData resp code matches the ProbeAck(Data) param; data beats == line for *Data | Snoop |
| CHITB-S4 | Uncached REQ opcode == documented map; D opcode == AccessAck/AccessAckData/HintAck | Uncached mapping |
| CHITB-S5 | Get/Atomic read-return data == HN pattern; Put/Atomic operand on the wire == sent data (inverted for AND→Clr) | Data path |
| CHITB-S6 | Randomized sweep: all four engines, rotating sources, every job's expecteds re-derived | Ordering / breadth |

### 9.5 Cocotb directed tests (Icarus)

Run in `make cocotb-chi`.  Defined in
[`cocotb/test_chi.py`](../cocotb/test_chi.py).

| Test | Coverage |
|------|----------|
| `test_acquire_mixed` | NtoB/NtoT/BtoT/AcquirePerm → Grant(Data) → GrantAck |
| `test_release_mixed` | Evict + WriteBackFull/WriteCleanFull, writeback data verified |
| `test_snoop_mixed` | SnpShared/SnpUnique × ProbeAck/ProbeAckData → SnpResp(Data) |
| `test_uncached_mixed` | Get/Put/Hint, Atomic-Add, Atomic-And (operand-inversion) |

### 9.6 Lint

Run in `make lint-chi`.  Verilator `--lint-only -Wall` clean at 0
warnings with the shared `UNUSEDSIGNAL`/`UNUSEDPARAM` suppressions.

### 9.7 Coverage

`make coverage-chi` reports **80.3 % line** (362/451).  Of the 89
uncovered lines, ~75 are **structural** — module port-list declarations
for unused CHI Issue-E sidebands (`qos`, `tgtID`, `srcID`, `returnNID`,
`lpID`, `pCrdType`, `traceTag`, `fwdState`, `cBusy`, `tag`, `respErr`,
`poison`, `dataCheck`, `tagOp`, `ccID`, `tu`) and tied-off TL fields
(`b.data`, `b.source`, `d.sink`, `d.corrupt`).  The remaining ~14 are the
`respErr → denied/corrupt` error branches, which the HN model never
injects in sim (single-master, error-free fabric assumption — see §10).
The release/writeback `respErr` branch *is* exercised in formal, where
RXRSP `respErr` is unconstrained, via the `io_diag` cover goals (D-CHI-1..3).
Raw
line % is structurally capped by the large unused Issue-E sideband port
surface; behavioral coverage of the four engines is effectively complete.

---

## 10. Known gaps

These are tracked in `doc/PLAN.md` under longer horizon; listing here
so reviewers see the catalog's edges:

- **F1/F4/F5/F7** still pending on the TL-UH bridge — see §1's "Deferred" table.
- **WSTRB ⊆ mask** is only checked behaviorally by the AXI slave model;
  no formal assertion (applies to both bridges).
- **AXI exclusive-monitor semantics** (EXOKAY vs OKAY discrimination on
  atomic B-response) are not modelled — the TL-UH bridge accepts both as
  success, consistent with single-master use.
- **TL-UL randomized sweep.**  The TL-UL → AXI4-Lite C++ TB has 24
  directed jobs only; a randomized op-mix sweep would mirror the TL-UH
  bridge's 100-job random workload.
- **TL-C → CHI error injection.**  The CHI HN model returns no `respErr`
  in sim, so the bridge's `denied`/`corrupt` propagation (Get/Atomic
  read-return) is wired but unexercised there — the ~14 behavioral lines
  uncovered in §9.7.  The release/writeback error path *is* exercised in
  formal (RXRSP `respErr` unconstrained): a denied writeback cannot be
  reported on the `ReleaseAck`, so it is recorded in the sticky `io_diag`
  status register, proven by D-CHI-1..3.
- **TL-C → CHI probe↔release collapse.**  The bridge does not collapse a
  Probe racing a same-line Release (engines complete independently;
  F-CHI-8 proves no cross-engine corruption).  True collapse plus the CHI
  §B2 ExpCompAck hazard interplay is deferred.
- **TL-C → CHI atomics.**  No `AtomicCompare` (TL has no CAS); atomics are
  single-beat; AND maps to `AtomicClr` with the operand inverted.
- **TL-C → CHI multi-beat Put in formal.**  Formal scopes TL-A to
  single-beat; the multi-beat line-buffer collect path is covered only in
  sim/cocotb.
