# Design contract — tilelink_to_AXI4 bridges

> **Status: DRAFT (T0 spec freeze is OPEN).** This document is the *frozen-interface contract*
> that the release flow requires (`pkg/release.json` → `contract_tag: contract-v1.0`,
> `contract_doc: doc/design_contract.md`). It is drafted but **not yet frozen**: see
> [Freeze status](#freeze-status) for the decisions and actions that remain the owner's call
> before the `contract-v1.0` tag is cut. Until then, `make release` refuses to publish.

> **Disclaimer — not for use in real hardware as is.** This is a design-verification and
> research project based on TileLink (SiFive / CHIPS Alliance) and Arm AMBA AXI4. Passing the
> tests in this repository does not establish compliance with any standard. See the full
> notice at the top of [`../README.md`](../README.md). Using this IP in silicon, FPGA or any
> shipping product requires obtaining the specifications under their terms and meeting every
> membership / licensing / conformance requirement the standards bodies impose.

## 1. Scope — what this contract covers

The frozen deliverable is three independent TileLink → AXI bridge tops, each a self-contained
Chisel-elaborated SystemVerilog module (`make elab` → `generated/`):

| Top | Upstream (slave) | Downstream (master) | Behavioral reference |
|-----|------------------|---------------------|----------------------|
| `TLUHToAXI4`    | TileLink-UH | AXI4       | [`DESIGN_SPEC.md`](DESIGN_SPEC.md) |
| `TLULToAXILite` | TileLink-UL | AXI4-Lite  | [`DESIGN_SPEC_ULITE.md`](DESIGN_SPEC_ULITE.md) |
| `TLUCToAXI4`    | TileLink-UC | AXI4       | [`DESIGN_SPEC_UC.md`](DESIGN_SPEC_UC.md) |

Each per-variant design spec is **normative**: where the Chisel source and a spec disagree,
the spec wins and the source is brought into line. This contract summarises the interface and
the invariants; it does not restate the specs.

**Out of scope for `contract-v1.0`:** `TLCToCHI` (TL-C → CHI Issue-E) is the coherent variant.
All seven build stages have landed and it is fully verified (lint / sim / formal / cocotb /
coverage — [`CHI_PLAN.md`](CHI_PLAN.md), [`DESIGN_SPEC_CHI.md`](DESIGN_SPEC_CHI.md)), but it is
deliberately **excluded** from the frozen set and from the `contract-v1.0` sign-off gates
(synthesis / DFT / low-power / PPA / GLS / packaging run the three non-coherent tops only).
Whether v1.0 also freezes CHI is an open owner decision ([Freeze status](#freeze-status)).

## 2. Normative references

- **TileLink** — SiFive / CHIPS Alliance TileLink specification (TL-UL / TL-UH / TL-UC
  conformance levels). *Cite the exact version and clause numbers at freeze.*
- **AMBA AXI4 / AXI4-Lite** — Arm IHI 0022 (AXI protocol specification). *Cite the exact
  issue letter and section numbers at freeze.*
- Per-variant design specs (§1), [`ASSERTIONS.md`](ASSERTIONS.md) (formal properties),
  [`../syn/SIGNOFF.md`](../syn/SIGNOFF.md) (tapeout-readiness evidence).

## 3. Frozen elaboration toolchain

Sign-off is on the **emitted SystemVerilog**, which is reproducible only for a fixed
toolchain. The pin is [`freeze.lock`](freeze.lock); `make freeze-check` asserts the live build
matches it and that two `make elab` runs are byte-identical.

| Component | Pinned version | Source of truth |
|-----------|----------------|-----------------|
| Chisel    | 7.7.0    | `build.sbt` (`val chiselVersion`) |
| Scala     | 2.13.18  | `build.sbt` (`ThisBuild / scalaVersion`) |
| sbt       | 1.10.5   | `project/build.properties` |
| firtool (CIRCT) | 1.139.0 | emitted-SV header (resolved transitively by Chisel) |

**Reproducibility: verified.** `make elab` is byte-deterministic for this toolchain.
Freeze digest (sha256 over the sorted emitted `*.sv`), current draft value:

```
a2c3e54f94b4f7c2f772c005d6ef306eb6618f41bfae9733ec017de106f33b28
```

This digest is **informational until freeze** — the RTL may still change while T0 is open.
At freeze the owner locks it (see [Freeze status](#freeze-status)); any later change to the
emitted SV then changes the digest and must be a new contract version.

## 4. Interface summary

Clock/reset (all tops): a single `clock` domain with synchronous active-high `reset`; **no
clock-domain crossings**. Each top is a TileLink slave (sinks `A`, sources `D`) and an AXI
master (sources `AW`/`W`/`AR`, sinks `B`/`R`). Signal-level port tables and the exact opcode /
burst / error mapping are in the per-variant specs (§1); the IP-XACT in
[`../pkg/ip-xact/`](../pkg/ip-xact/) is the machine-readable interface and is gated against the
SV by `make pkg` (port-sync: 53 / 36 / 74 ports).

Default parameters (elaboration-time; no runtime SV parameters):

| Top | addrBits | dataBits | sourceBits | Notes |
|-----|---------:|---------:|-----------:|-------|
| `TLUHToAXI4`    | 32 | 64 | 4 | bursts to 64 B, atomics, hints; independent read/write/hint engines |
| `TLULToAXILite` | 32 | 32 | 4 | single-beat only; no bursts/atomics; AXI4-Lite permits dataBits ∈ {32, 64} |
| `TLUCToAXI4`    | 32 | 64 | 4 | TL-UH opcode set + `AcquireBlock`/`AcquirePerm`/`Release` wire shape, **no coherence protocol** — cached opcodes map to plain AXI reads/writes (Grant/GrantData responses) |

## 5. Guaranteed behaviour (invariants)

These hold for every top and are backed by SymbiYosys formal proofs
([`ASSERTIONS.md`](ASSERTIONS.md), `make formal`) and directed + randomized simulation:

- **Response identity** — each AXI response is returned on TL-D under the originating
  `a_source` (snapshotted at the transaction's first `A` beat).
- **AXI legality** — emitted `AW`/`AR` use `INCR` burst, legal `size`, and `beatBytes`-aligned
  addresses (`Ax_addr[log2(beatBytes)-1:0] == 0`).
- **Corrupt discipline** — writes and hints never assert `D.corrupt`; read data corruption is
  reported per the spec's error mapping.
- **No inferred latches / no combinational loops** in any synthesized top (`make syn`,
  `make dft`), single always-on power domain (`make lp`).

Known restrictions (intentional) are enumerated per variant in the design specs (e.g.
single-outstanding-per-engine, oversized transfers routed to the local-error slot, byte-mask
rules). This contract does not widen them.

## 6. Reproducing the frozen RTL

```sh
make elab          # Chisel -> generated/*.sv for all tops
make freeze-check  # assert toolchain pin + byte-identical re-elaboration; print the digest
```

The release bundle (`make release VERSION=…`) records the Scala source, the emitted SV
(`generated_by: make elab`), the sign-off reports and this contract in `MANIFEST.json`.

## 7. Freeze status

**Done (OSS, in this repo):**
- Toolchain pinned (`doc/freeze.lock`) and reproducibility gated (`make freeze-check`).
- Emitted SV confirmed byte-deterministic; current freeze digest recorded above.
- This contract drafted; interface + invariants summarised against the normative specs.

**Remaining — owner decisions / actions to cut `contract-v1.0`:**
1. **Coherence scope** — freeze the three non-coherent bridges now and defer `TLCToCHI`, or
   hold v1.0 for CHI stages 2–7.
2. **Cite exact clauses** — fill in the TileLink version and AXI4 issue/section numbers in §2.
3. **Lock the digest** — once the RTL is final, treat §3's digest as the locked value.
4. **Arm the release** — add this doc to `pkg/release.json` as a `contract` deliverable and to
   `required_kinds` (the `//` note there describes this), then `git tag -a contract-v1.0`.
   The release pre-flight (`.github/workflows/release.yml`) checks the tag and doc exist before
   it will publish.
