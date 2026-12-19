# rocket-chip Diplomacy wrapper for TLUHToAXI4

`TLUHToAXI4Diplomatic` puts the TL-UH → AXI4 bridge into a rocket-chip /
Chipyard diplomatic graph, and a rocket-chip fuzz harness verifies it.

```scala
import tlbridge.diplomatic.TLUHToAXI4Diplomatic
axiSlave.node := TLUHToAXI4Diplomatic() := tlXbar.node      // BridgeParams() by default
```

## What it is

- **Node:** `MixedAdapterNode(TLImp, AXI4Imp)`, the same shape as rocket-chip's
  `TLToAXI4`. It's a TL-UH manager on the inward side and an AXI4 master on
  the outward side.
- **Body:** the bridge's **generated SystemVerilog** (`make elab` →
  `generated/TLUHToAXI4.sv`) as a `BlackBox`. That's the same artifact every
  other env verifies, not a re-elaboration. Port names come from the shared
  `src/main/scala/tlbridge/Bundles.scala`, so they can't drift. Supply
  `generated/TLUHToAXI4.sv` to your simulator or synthesis flow alongside the
  wrapper's SV.
- **Negotiated capabilities**, which are exactly what the RTL implements:
  - Get / PutFull / PutPartial / Hint up to 2^`sizeBits` bytes;
  - Arithmetic / Logical up to one beat;
  - `mayDeny` on Get and Put;
  - no FIFO guarantee;
  - AXI ID = TL source, with at most 2 reads in flight per ID (a Get burst still
    streaming, plus an atomic that reused its source: TileLink frees a source
    at the first D beat).

  Each is further limited by what the AXI4 slaves below accept.
- **Width checks:** elaboration fails (`require`) if a negotiated edge doesn't
  fit `BridgeParams` (beatBytes, source / address / size / id widths). Widen
  `BridgeParams`, `make elab`, and try again.

## Why a separate sbt build

rocket-chip `master` (pinned: `ROCKETCHIP_SHA` in the root `Makefile`)
builds only on **Chisel 6.7.0 / Scala 2.13.12** and isn't published to Maven.
The bridges are Chisel 7.7.0. So `diplomatic/build.sbt` compiles rocket-chip,
cde, diplomacy and hardfloat from a pinned checkout in
`diplomatic/third_party/rocket-chip` (`make rocketchip-src`; git-ignored),
the way Chipyard does. The root build and `make elab` never load it.

## Verification (`make dip-*`, in CI's `cocotb` job)

The harness `TLUHToAXI4FuzzRAM` is rocket-chip's own `AXI4FullFuzzRAM` unit
test with our bridge in place of `TLToAXI4`:

```
TLFuzzer -> TLRAMModel -> TLDelayer/TLBuffer -> TLUHToAXI4Diplomatic
         -> AXI4Deinterleaver -> AXI4Fragmenter -> AXI4RAM
```

- **TLRAMModel**, rocket-chip's TL reference memory, asserts on any response
  a legal memory couldn't give. **TLMonitors** protocol-check every TL edge.
  Neither is ours, and both are TB-side SV assertions; the RTL stays
  assertion-free.
- `make dip-fuzz` (`DIP_TXNS=5000 DIP_SEED=1`) runs one stream.
  `make dip-sweep DIP_SEEDS="1 2 3 4 5"` runs several (CI does 1–5).
  `make dip-teeth` must catch the WSTRB=0 mutant (`verification/uvm/mut/`,
  shared with `uvm-sv-teeth`).
- **Seeded noise:** the harness replaces rocket-chip's `LFSRNoiseMaker`.
  Upstream gives every same-width field an identically seeded LFSR, so `size`
  always equalled the opcode selector. LogicalData was then never issued, and
  ArithmeticData was always 8 B. `SeededNoise` gives each field its own seed,
  derived from `-Dseed`.
- **Debugging:** `diplomatic/tb/tluh_probe.sv` is `bind`-attached to
  `TLUHToAXI4`. It prints per-channel handshake counts and the live channel
  and engine state at PASS or timeout. On failure, `make dip-fuzz` reruns with
  `+probe_trace` and prints the last Get / atomic / AR / R / D events. The
  probe reads the bridge's internal `rState`/`rSource`/`aState`/`aSource`/
  `rBurstLock`, so rename them there too if they change.

### What it found (fixed in #50)
1. The atomic engine left `sARead` / `sABresp` on *any* R/B handshake, taking
   a Get's beat as its old value. That corrupted memory and orphaned its own
   R, which hung the bridge.
2. The same-ID variant: an atomic reusing a still-streaming Get's source took
   the Get's last beat.
3. The atomic ALU worked over the whole beat, giving the wrong result for
   sub-word ADD (carry in) and MIN/MAX (compare and sign).

None was reachable by the other tiers' stimulus: C++ partitions sources and
addresses, the UVM/pyuvm random sequences are single-outstanding, and
full-width atomics hide the ALU bug.

## Not covered yet
The UL, UC, decoder and CHI bridges have no diplomatic wrapper. The UC bridge
got fixes 1–3 by analogy (identical engine code), but no fuzz covers it.
