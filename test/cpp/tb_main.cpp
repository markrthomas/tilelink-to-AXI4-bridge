// TLUHToAXI4 Verilator testbench
//   - Drives TileLink-UH on the bridge slave port
//   - Models a behavioral AXI4 memory slave on the master port
//   - Compares D-channel responses against a reference memory model
//
// Default DUT params (must match Chisel side):
//   addrBits=32, dataBits=64, sourceBits=4, sizeBits=6

#include "VTLUHToAXI4.h"
#include "verilated.h"
#include "verilated_vcd_c.h"
#if VM_COVERAGE
#include "verilated_cov.h"
#endif

#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <vector>
#include <deque>
#include <map>
#include <random>
#include <cassert>
#include <algorithm>
#include <string>

// ---------- Parameters ----------
static constexpr int DATA_BITS    = 64;
static constexpr int BEAT_BYTES   = DATA_BITS / 8;            // 8
static constexpr int BEAT_BYTES_M = BEAT_BYTES - 1;
static constexpr int BEAT_SIZE_LG = 3;                        // log2(8)
static constexpr uint8_t FULL_MASK = (uint8_t)((1u << BEAT_BYTES) - 1u);

// TL A opcodes
static constexpr int OP_PutFull = 0;
static constexpr int OP_PutPart = 1;
static constexpr int OP_Arithmetic = 2;
static constexpr int OP_Logical = 3;
static constexpr int OP_Get     = 4;
static constexpr int OP_Hint    = 5;
static constexpr int OP_Illegal = 6;
// TL D opcodes
static constexpr int D_AccessAck     = 0;
static constexpr int D_AccessAckData = 1;
static constexpr int D_HintAck       = 2;

static vluint64_t main_time = 0;
double sc_time_stamp() { return (double)main_time; }

static int errs = 0;
#define CHECK(cond, ...) do { \
    if (!(cond)) { \
        std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
        std::fprintf(stderr, __VA_ARGS__); \
        std::fprintf(stderr, "\n"); \
        errs++; \
    } \
} while (0)

static int computeBeats(int size) {
    int totalBytes = 1 << size;
    return (totalBytes <= BEAT_BYTES) ? 1 : (totalBytes / BEAT_BYTES);
}

// ---------------- TL transactions ----------------
struct TLRequest {
    int opcode;
    int param = 0;
    int size;
    int source;
    uint32_t address;
    std::vector<uint64_t> data;   // beats (writes only)
    std::vector<uint8_t>  mask;   // beats (writes only)
};

struct TLResponse {
    int opcode;
    int size;
    int source;
    bool denied;
    bool corrupt;
    std::vector<uint64_t> data;   // beats (AccessAckData only)
};

// ---------------- TL driver / D collector ----------------
class TLDriver {
public:
    std::deque<TLRequest>  reqQ;
    std::deque<TLResponse> doneResps;

    // Active outbound request
    bool      reqActive = false;
    TLRequest curReq;
    int       beatIdx = 0;

    // In-progress response assembly
    bool       respActive = false;
    TLResponse curResp;
    int        respBeats = 1;
    int        respBeatIdx = 0;

    // Concurrency accounting (peak = max simultaneous in-flight transactions,
    // measured from FIRST A.fire of each transaction to LAST D.fire).
    int outstandingGet    = 0;   // 0..1 (bridge has one read slot)
    int outstandingPut    = 0;   // 0..1 (bridge has one write slot)
    int outstandingHint   = 0;   // 0..1 (bridge has a 1-deep hint buffer)
    int outstandingAtomic = 0;   // 0..1 (bridge has one atomic slot)
    int peakConcurrency   = 0;

    // Back-pressure knobs (B2, test/random/README.md).  0 = off: the driver then behaves exactly as before (A
    // presented as soon as a beat is ready, D ready on the fixed cyc%9 pattern) and stallRng is never drawn, so a
    // run without +a_stall_pct/+d_stall_pct is byte-identical to the pre-knob TB.  The stall stream is its own RNG
    // so the transaction/payload stream for a given +seed is unchanged by stalls.
    int aStallPct = 0;           // % chance a NEW A beat is held back one more cycle (valid stays low)
    int dStallPct = 0;           // % chance d_ready is low on a cycle (replaces the cyc%9 pattern)
    bool aPresented = false;     // valid is up for the current beat: TileLink keeps it until the handshake
    std::mt19937 stallRng{0};
    long aStallCycles = 0, dStallCycles = 0;   // cycles the knobs actually held A back / dropped d_ready

    // TileLink source-id monitor (F4, test/random/README.md): a master may not issue a request on a source id
    // whose previous request has not had its D response yet.  Every request - including the ones the bridge
    // answers itself with a local error - gets exactly one D response, so a source is in flight from its first
    // A beat to its last D beat.  A D response completing on the same cycle frees the source first.
    uint64_t srcInFlight = 0;    // bit per source id (ids are < 64 here)
    long     srcReuse    = 0;    // requests issued on a source that was still in flight
    int      srcReuseFirst = -1; // first offending source id (for the failure message)

    void drive(VTLUHToAXI4* dut) {
        if (!reqActive && !reqQ.empty()) {
            curReq = reqQ.front();
            reqQ.pop_front();
            reqActive = true;
            beatIdx = 0;
        }
        // B2 A-side stall: only before a beat is presented (never drop valid once it is up).
        bool aHold = reqActive && !aPresented && aStallPct > 0 &&
                     (int)(stallRng() % 100u) < aStallPct;
        if (aHold) aStallCycles++;
        if (reqActive && !aHold) {
            aPresented = true;
            dut->io_tl_a_valid        = 1;
            dut->io_tl_a_bits_opcode  = curReq.opcode;
            dut->io_tl_a_bits_param   = curReq.param;
            dut->io_tl_a_bits_size    = curReq.size;
            dut->io_tl_a_bits_source  = curReq.source;
            dut->io_tl_a_bits_address = curReq.address;
            dut->io_tl_a_bits_corrupt = 0;
            if (curReq.opcode == OP_PutFull || curReq.opcode == OP_PutPart ||
                curReq.opcode == OP_Arithmetic || curReq.opcode == OP_Logical) {
                dut->io_tl_a_bits_data = curReq.data.empty() ? 0 : curReq.data[beatIdx];
                dut->io_tl_a_bits_mask = curReq.mask.empty() ? FULL_MASK : curReq.mask[beatIdx];
            } else {
                dut->io_tl_a_bits_data = 0;
                dut->io_tl_a_bits_mask = FULL_MASK;
            }
        } else {
            dut->io_tl_a_valid        = 0;
            dut->io_tl_a_bits_opcode  = 0;
            dut->io_tl_a_bits_param   = 0;
            dut->io_tl_a_bits_size    = 0;
            dut->io_tl_a_bits_source  = 0;
            dut->io_tl_a_bits_address = 0;
            dut->io_tl_a_bits_data    = 0;
            dut->io_tl_a_bits_mask    = 0;
            dut->io_tl_a_bits_corrupt = 0;
        }
        int cyc = (int)(main_time >> 1);
        if (dStallPct > 0) {
            dut->io_tl_d_ready = ((int)(stallRng() % 100u) < dStallPct) ? 0 : 1;
            if (!dut->io_tl_d_ready) dStallCycles++;
        }
        else
            dut->io_tl_d_ready = (cyc % 9 == 4) ? 0 : 1;
    }

    void sample(VTLUHToAXI4* dut) {
        int aNewSrc = -1;                             // source of a request whose FIRST A beat fires this cycle
        // A handshake
        if (reqActive && dut->io_tl_a_valid && dut->io_tl_a_ready) {
            if (beatIdx == 0) aNewSrc = curReq.source & 63;
            aPresented = false;                       // next beat (or request) may be held back again
            bool isPut = (curReq.opcode == OP_PutFull) || (curReq.opcode == OP_PutPart);
            bool isAtomic = (curReq.opcode == OP_Arithmetic) || (curReq.opcode == OP_Logical);
            bool legalSize = (isAtomic) ? (curReq.size <= BEAT_SIZE_LG) : (curReq.size <= 6);
            if (isPut && legalSize) {
                if (beatIdx == 0) outstandingPut++;   // count on first beat fire
                int beats = computeBeats(curReq.size);
                beatIdx++;
                if (beatIdx >= beats) reqActive = false;
            } else if (curReq.opcode == OP_Get && legalSize) {
                outstandingGet++;
                reqActive = false;
            } else if (curReq.opcode == OP_Hint && legalSize) {
                outstandingHint++;
                reqActive = false;
            } else if (isAtomic && legalSize) {
                outstandingAtomic++;
                reqActive = false;
            } else {
                reqActive = false;
            }
            int now = outstandingGet + outstandingPut + outstandingHint + outstandingAtomic;
            if (now > peakConcurrency) peakConcurrency = now;
        }
        // D handshake
        if (dut->io_tl_d_valid && dut->io_tl_d_ready) {
            if (!respActive) {
                curResp.opcode  = dut->io_tl_d_bits_opcode;
                curResp.size    = dut->io_tl_d_bits_size;
                curResp.source  = dut->io_tl_d_bits_source;
                curResp.denied  = dut->io_tl_d_bits_denied;
                curResp.corrupt = dut->io_tl_d_bits_corrupt;
                curResp.data.clear();
                respBeats = (curResp.opcode == D_AccessAckData)
                                ? computeBeats(curResp.size) : 1;
                respBeatIdx = 0;
                respActive = true;
            }
            if (dut->io_tl_d_bits_opcode == D_AccessAckData) {
                curResp.data.push_back(dut->io_tl_d_bits_data);
            }
            respBeatIdx++;
            if (respBeatIdx >= respBeats) {
                doneResps.push_back(curResp);
                respActive = false;
                srcInFlight &= ~(1ull << (curResp.source & 63));   // source free again
                // Last-beat completion: decrement outstanding for this kind.
                if (curResp.opcode == D_AccessAck && outstandingPut > 0) {
                    outstandingPut--;
                } else if (curResp.opcode == D_AccessAckData) {
                    if (outstandingAtomic > 0) outstandingAtomic--;
                    else if (outstandingGet > 0) outstandingGet--;
                } else if (curResp.opcode == D_HintAck && outstandingHint > 0) {
                    outstandingHint--;
                }
            }
        }
        if (aNewSrc >= 0) {
            if (srcInFlight & (1ull << aNewSrc)) {
                if (srcReuse++ == 0) srcReuseFirst = aNewSrc;
            }
            srcInFlight |= 1ull << aNewSrc;
        }
    }
};

// ---------------- Behavioral AXI4 slave ----------------
class AXISlave {
public:
    std::map<uint32_t, uint8_t> mem;

    // AW/W
    bool     awCaptured = false;
    uint32_t awAddr = 0;
    int      awLen  = 0;
    int      awSize = 0;
    int      awId   = 0;
    int      wBeats = 0;

    bool bPending = false;
    int  bId      = 0;
    int  bResp    = 0;

    // AR/R
    bool     arActive  = false;
    uint32_t arAddr    = 0;
    int      arLen     = 0;
    int      arSize    = 0;
    int      arId      = 0;
    int      rBeats    = 0;

    void drive(VTLUHToAXI4* dut) {
        int cyc = (int)(main_time >> 1);
        dut->io_axi_aw_ready = (!awCaptured && !bPending && (cyc % 5 != 1)) ? 1 : 0;
        dut->io_axi_w_ready  = (awCaptured && (cyc % 7 != 2)) ? 1 : 0;

        dut->io_axi_b_valid    = bPending ? 1 : 0;
        dut->io_axi_b_bits_id  = bPending ? bId : 0;
        dut->io_axi_b_bits_resp = bPending ? bResp : 0;

        dut->io_axi_ar_ready = (!arActive && (cyc % 6 != 3)) ? 1 : 0;

        if (arActive) {
            dut->io_axi_r_valid = 1;
            uint64_t d = 0;
            uint32_t baseAddr = arAddr & ~(uint32_t)BEAT_BYTES_M;
            uint32_t beatAddr = baseAddr + (uint32_t)rBeats * BEAT_BYTES;
            for (int b = 0; b < BEAT_BYTES; b++) {
                auto it = mem.find(beatAddr + b);
                uint8_t byte = (it == mem.end()) ? 0 : it->second;
                d |= ((uint64_t)byte) << (8*b);
            }
            dut->io_axi_r_bits_data  = d;
            dut->io_axi_r_bits_id    = arId;
            dut->io_axi_r_bits_resp  = ((arAddr & 0xFFFu) == 0xD00u) ? 2 : 0;
            dut->io_axi_r_bits_last  = (rBeats == arLen) ? 1 : 0;
        } else {
            dut->io_axi_r_valid     = 0;
            dut->io_axi_r_bits_data = 0;
            dut->io_axi_r_bits_id   = 0;
            dut->io_axi_r_bits_resp = 0;
            dut->io_axi_r_bits_last = 0;
        }
    }

    void sample(VTLUHToAXI4* dut) {
        // AW
        if (dut->io_axi_aw_valid && dut->io_axi_aw_ready && !awCaptured) {
            awAddr     = dut->io_axi_aw_bits_addr;
            awLen      = dut->io_axi_aw_bits_len;
            awSize     = dut->io_axi_aw_bits_size;
            awId       = dut->io_axi_aw_bits_id;
            awCaptured = true;
            wBeats     = 0;
        }
        // W
        if (dut->io_axi_w_valid && dut->io_axi_w_ready && awCaptured) {
            uint64_t wd  = dut->io_axi_w_bits_data;
            uint8_t  ws  = dut->io_axi_w_bits_strb;
            uint32_t base = awAddr & ~(uint32_t)BEAT_BYTES_M;
            uint32_t beatAddr = base + (uint32_t)wBeats * BEAT_BYTES;
            for (int b = 0; b < BEAT_BYTES; b++) {
                if (ws & (1u << b)) {
                    mem[beatAddr + b] = (uint8_t)((wd >> (8*b)) & 0xFFu);
                }
            }
            bool wlast = dut->io_axi_w_bits_last;
            if (wlast && wBeats != awLen) {
                std::fprintf(stderr, "[AXIslave] WLAST/AWLEN mismatch: wlast at beat %d, awLen=%d\n",
                             wBeats, awLen);
                errs++;
            }
            wBeats++;
            if (wlast) {
                awCaptured = false;
                bPending   = true;
                bId        = awId;
                bResp      = ((awAddr & 0xFFFu) == 0xD80u) ? 3 : 0;
            }
        }
        // B
        if (dut->io_axi_b_valid && dut->io_axi_b_ready && bPending) {
            bPending = false;
        }
        // AR
        if (dut->io_axi_ar_valid && dut->io_axi_ar_ready && !arActive) {
            arAddr   = dut->io_axi_ar_bits_addr;
            arLen    = dut->io_axi_ar_bits_len;
            arSize   = dut->io_axi_ar_bits_size;
            arId     = dut->io_axi_ar_bits_id;
            arActive = true;
            rBeats   = 0;
        }
        // R
        if (dut->io_axi_r_valid && dut->io_axi_r_ready && arActive) {
            if (rBeats == arLen) {
                arActive = false;
            } else {
                rBeats++;
            }
        }
    }
};

// ---------------- Reference memory ----------------
class RefMem {
public:
    std::map<uint32_t, uint8_t> bytes;

    void apply(const TLRequest& r) {
        if (r.opcode == OP_PutFull || r.opcode == OP_PutPart) {
            int beats = computeBeats(r.size);
            uint32_t base = r.address & ~(uint32_t)BEAT_BYTES_M;
            for (int beat = 0; beat < beats; beat++) {
                uint64_t d = r.data[beat];
                uint8_t  m = r.mask[beat];
                for (int b = 0; b < BEAT_BYTES; b++) {
                    if (m & (1u << b)) {
                        bytes[base + beat*BEAT_BYTES + b] = (uint8_t)((d >> (8*b)) & 0xFFu);
                    }
                }
            }
        } else if (r.opcode == OP_Arithmetic || r.opcode == OP_Logical) {
            uint64_t old_val = beat(r.address, 0);
            uint64_t operand = r.data[0];
            uint64_t result = 0;
            if (r.opcode == OP_Arithmetic) {
                int64_t s_old = (int64_t)old_val;
                int64_t s_op  = (int64_t)operand;
                switch(r.param) {
                    case 0: result = (s_old < s_op) ? old_val : operand; break; // MIN
                    case 1: result = (s_old > s_op) ? old_val : operand; break; // MAX
                    case 2: result = (old_val < operand) ? old_val : operand; break; // MINU
                    case 3: result = (old_val > operand) ? old_val : operand; break; // MAXU
                    case 4: result = old_val + operand; break; // ADD
                }
            } else { // Logical
                switch(r.param) {
                    case 0: result = old_val ^ operand; break; // XOR
                    case 1: result = old_val | operand; break; // OR
                    case 2: result = old_val & operand; break; // AND
                    case 3: result = operand; break; // SWAP
                }
            }
            uint32_t base = r.address & ~(uint32_t)BEAT_BYTES_M;
            for (int b = 0; b < BEAT_BYTES; b++) {
                bytes[base + b] = (uint8_t)((result >> (8*b)) & 0xFFu);
            }
        }
    }

    uint64_t beat(uint32_t address, int beatIdx) const {
        uint64_t d = 0;
        uint32_t base = address & ~(uint32_t)BEAT_BYTES_M;
        uint32_t a = base + (uint32_t)beatIdx * BEAT_BYTES;
        for (int b = 0; b < BEAT_BYTES; b++) {
            auto it = bytes.find(a + b);
            uint8_t byte = (it == bytes.end()) ? 0 : it->second;
            d |= ((uint64_t)byte) << (8*b);
        }
        return d;
    }
};

// ---------------- Helpers to build requests ----------------
static TLRequest mkPutFull(uint32_t addr, int size, int src,
                            std::vector<uint64_t> data) {
    TLRequest r;
    r.opcode = OP_PutFull;
    r.size = size; r.source = src; r.address = addr;
    int beats = computeBeats(size);
    if ((int)data.size() != beats) {
        std::fprintf(stderr, "mkPutFull: data has %zu beats, need %d\n", data.size(), beats);
        std::exit(2);
    }
    r.data = std::move(data);
    r.mask.assign(beats, FULL_MASK);
    if ((1 << size) < BEAT_BYTES) {
        int bytes = 1 << size;
        int off   = addr & BEAT_BYTES_M;
        r.mask[0] = (uint8_t)(((1u << bytes) - 1u) << off);
    }
    return r;
}

static TLRequest mkPutPart(uint32_t addr, int size, int src,
                            std::vector<uint64_t> data,
                            std::vector<uint8_t>  mask) {
    TLRequest r;
    r.opcode = OP_PutPart;
    r.size = size; r.source = src; r.address = addr;
    r.data = std::move(data);
    r.mask = std::move(mask);
    return r;
}

static TLRequest mkGet(uint32_t addr, int size, int src) {
    TLRequest r;
    r.opcode = OP_Get;
    r.size = size; r.source = src; r.address = addr;
    return r;
}

static TLRequest mkHint(uint32_t addr, int size, int src) {
    TLRequest r;
    r.opcode = OP_Hint;
    r.size = size; r.source = src; r.address = addr;
    return r;
}

static TLRequest mkArithmetic(uint32_t addr, int size, int src, int param, uint64_t data) {
    TLRequest r;
    r.opcode = OP_Arithmetic;
    r.size = size; r.source = src; r.address = addr;
    r.data = {data}; r.mask = {FULL_MASK}; r.param = param;
    return r;
}

static TLRequest mkLogical(uint32_t addr, int size, int src, int param, uint64_t data) {
    TLRequest r;
    r.opcode = OP_Logical;
    r.size = size; r.source = src; r.address = addr;
    r.data = {data}; r.mask = {FULL_MASK}; r.param = param;
    return r;
}

static TLRequest mkUnsupported(uint32_t addr, int size, int src) {
    TLRequest r;
    r.opcode = OP_Illegal;
    r.size = size; r.source = src; r.address = addr;
    return r;
}

// ---------------- Main ----------------
int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* dut = new VTLUHToAXI4;

    Verilated::traceEverOn(true);
    auto* tfp = new VerilatedVcdC;
    dut->trace(tfp, 99);
    tfp->open("sim.vcd");

    TLDriver tl;
    AXISlave axi;
    RefMem   ref;

    // +seed=<n> reseeds the random sweep (`make wave` passes a fresh one); default 0xC0FFEE.
    uint32_t seed = 0xC0FFEE;
    if (const char* arg = Verilated::commandArgsPlusMatch("seed=")) {
        if (*arg) seed = (uint32_t)std::strtoul(arg + std::strlen("+seed="), nullptr, 0);
    }
    // Stimulus knobs (B1/B2, test/random/README.md); all default to the pre-knob behaviour.
    auto plusInt = [](const char* name, int dflt, int lo, int hi) {
        std::string key = std::string(name) + "=";
        const char* arg = Verilated::commandArgsPlusMatch(key.c_str());
        if (!arg || !*arg) return dflt;
        long v = std::strtol(arg + key.size() + 1, nullptr, 0);   // skip "+name="
        return (int)std::max<long>(lo, std::min<long>(hi, v));
    };
    const int RANDOM_JOBS   = plusInt("njobs", 100, 1, 5000);       // B1: random-sweep length
    const int ATOMIC_STRESS = plusInt("atomic_jobs", 24, 0, 32);   // B1: 32 unique 8-byte slots at 0x4000
    tl.aStallPct = plusInt("a_stall_pct", 0, 0, 90);                // B2: A-channel valid bubbles
    tl.dStallPct = plusInt("d_stall_pct", 0, 0, 90);                // B2: D-channel ready back-pressure
    tl.stallRng.seed(seed ^ 0x5A11u);
    const bool knobsSet = RANDOM_JOBS != 100 || ATOMIC_STRESS != 24 || tl.aStallPct || tl.dStallPct;
    // Timeouts scale with run length and stall rate (1x at the defaults, so default runs are unchanged).
    const int maxStall   = std::max(tl.aStallPct, tl.dStallPct);
    const int timeScale  = std::max(1, (RANDOM_JOBS + ATOMIC_STRESS * 2 + 99) / 124) * 100 / (100 - maxStall);
    const int waitScale  = knobsSet ? std::max(1, timeScale) : 1;

    auto step = [&]() {
        // LOAD-BEARING ORDERING — do not reorder drive/sample/edge:
        //   1. clock=0; drive inputs; eval combinational outputs
        //   2. SAMPLE handshakes here (valid && ready on stable outputs,
        //      BEFORE the rising edge — these are the values the DUT's
        //      registers will latch on the next posedge)
        //   3. clock=1; eval to advance registers
        // Sampling AFTER the posedge instead sees outputs from the NEW
        // state (FSM has already transitioned), which gave 0/N responses
        // during bring-up. Keep sample between the two evals.
        dut->clock = 0;
        tl.drive(dut);
        axi.drive(dut);
        dut->eval();
        tl.sample(dut);
        axi.sample(dut);
        tfp->dump(main_time++);
        dut->clock = 1;
        dut->eval();
        tfp->dump(main_time++);
    };

    // Reset
    dut->reset = 1;
    dut->clock = 0;
    dut->eval();
    for (int i = 0; i < 8; i++) step();
    dut->reset = 0;

    // ---------- Build a job list ----------
    struct Job {
        TLRequest req;
        bool expectAckData;
        int  expectOpcode;
        bool expectDenied;
        bool expectCorrupt;
        std::vector<uint64_t> expectData; // snapshot for Get at enqueue time
    };
    std::vector<Job> jobs;
    // Per-source FIFO of expected job indices.  With parallel read+write+hint
    // engines D responses may arrive out of enqueue order; matching by source
    // is the canonical TL way to pair responses with requests.
    std::map<int, std::deque<size_t>> jobIdxBySource;

    auto enqueue = [&](TLRequest req, bool expectDenied = false, bool expectCorrupt = false,
                       bool expectLocalError = false, bool noRefApply = false) {
        Job j;
        j.req = req;
        j.expectDenied = expectDenied;
        j.expectCorrupt = expectCorrupt;
        if (expectLocalError) {
            j.expectAckData = false;
            j.expectOpcode = D_AccessAck;
            j.expectDenied = true;
        } else if (req.opcode == OP_PutFull || req.opcode == OP_PutPart) {
            ref.apply(req);
            j.expectAckData = false;
            j.expectOpcode = D_AccessAck;
        } else if (req.opcode == OP_Get || req.opcode == OP_Arithmetic || req.opcode == OP_Logical) {
            j.expectAckData = true;
            j.expectOpcode = D_AccessAckData;
            int beats = computeBeats(req.size);
            j.expectData.reserve(beats);
            if (req.opcode == OP_Get) {
                for (int b = 0; b < beats; b++) {
                    j.expectData.push_back(ref.beat(req.address, b));
                }
            } else {
                // For atomics, TileLink returns the OLD data.
                // Caller may suppress ref.apply when the bridge will skip the
                // write half (R-error case) — without that, ref would diverge
                // from the slave memory after the run.
                j.expectData.push_back(ref.beat(req.address, 0));
                if (!noRefApply) ref.apply(req);
            }
        } else if (req.opcode == OP_Hint) {
            j.expectAckData = false;
            j.expectOpcode = D_HintAck;
        } else {
            j.expectAckData = false;
            j.expectOpcode = D_AccessAck;
            j.expectDenied = true;
        }
        jobIdxBySource[req.source].push_back(jobs.size());
        jobs.push_back(std::move(j));
        tl.reqQ.push_back(req);
    };

    auto wait_all = [&]() {
        const int TIMEOUT = 10000 * waitScale;
        int start = main_time;
        while (main_time - start < TIMEOUT) {
            step();
            // F3 fix: also require every enqueued job's D response to have
            // landed. The outstanding* counters only track legal-size
            // Get/Put/Hint/Atomic, so local-error requests (unsupported
            // opcode / out-of-envelope size, answered by the bridge's
            // local-error slot) were invisible and wait_all could return with
            // their denied AccessAck still pending.
            if (tl.reqQ.empty() && !tl.reqActive && !tl.respActive &&
                tl.doneResps.size() == jobs.size() &&
                tl.outstandingGet == 0 && tl.outstandingPut == 0 &&
                tl.outstandingHint == 0 && tl.outstandingAtomic == 0) return;
        }
        std::fprintf(stderr, "wait_all: TIMEOUT\n");
        errs++;
    };

    // Test 1: 64-bit aligned write + read
    enqueue(mkPutFull(0x100, 3, 1, {0xDEADBEEFCAFEBABEULL}));
    enqueue(mkGet    (0x100, 3, 2));
    wait_all();

    // Test 2: 32-bit sub-bus write + read at low half
    enqueue(mkPutFull(0x200, 2, 3, {0x00000000A5A5A5A5ULL}));
    enqueue(mkGet    (0x200, 2, 4));
    wait_all();

    // ... (repeat for others if needed, but primarily for atomics)

    // Test 3: 32-bit sub-bus write + read at high half
    enqueue(mkPutFull(0x204, 2, 3, {0xC3C3C3C300000000ULL}));
    enqueue(mkGet    (0x204, 2, 4));

    // Test 4: 32-byte burst (size=5) write+read — 4 beats
    enqueue(mkPutFull(0x400, 5, 5, {
        0x1111111111111111ULL, 0x2222222222222222ULL,
        0x3333333333333333ULL, 0x4444444444444444ULL,
    }));
    enqueue(mkGet    (0x400, 5, 6));

    // Test 5: 16-byte burst (size=4) — 2 beats
    enqueue(mkPutFull(0x300, 4, 7, {
        0xAABBCCDDEEFF0011ULL, 0x2233445566778899ULL,
    }));
    enqueue(mkGet    (0x300, 4, 8));

    // Test 6: PutPartialData on bytes 2..5 of a single beat
    enqueue(mkPutPart(0x500, 3, 9, {0xCAFE5A5A5A5ACAFEULL},
                                   {(uint8_t)0b00111100}));
    enqueue(mkGet    (0x500, 3, 10));

    // Test 7: PutPartialData burst (2 beats), per-beat strb varies
    enqueue(mkPutPart(0x600, 4, 11,
        {0x1010101010101010ULL, 0x2020202020202020ULL},
        {(uint8_t)0xF0, (uint8_t)0x0F}));
    enqueue(mkGet    (0x600, 4, 12));

    // Test 8: Hint → HintAck
    enqueue(mkHint(0x700, 3, 13));

    // Test 9: byte (size=0) write+read at offset 3
    enqueue(mkPutFull(0x803, 0, 14, {0x00000000000000EEULL << (8*3)}));
    enqueue(mkGet    (0x803, 0, 15));

    // Test 10: explicit overlap — a 4-beat Put followed by a Get with a
    // different source. The Get fires while the Put is in sWResp waiting on
    // B, so the two engines are concurrently in flight (peakConcurrency >=2).
    // The Hint after that piles a third in-flight transaction onto the D-arb.
    enqueue(mkPutFull(0xA00, 5, 0, {
        0xA0A0A0A0A0A0A0A0ULL, 0xB1B1B1B1B1B1B1B1ULL,
        0xC2C2C2C2C2C2C2C2ULL, 0xD3D3D3D3D3D3D3D3ULL,
    }));
    enqueue(mkGet    (0xB00, 3, 1));
    enqueue(mkHint   (0xC00, 3, 2));
    enqueue(mkGet    (0xA00, 5, 3));   // verify the burst landed

    // Test 11: maximum supported size (64 B, 8 beats).
    enqueue(mkPutFull(0xE00, 6, 4, {
        0x0101010101010101ULL, 0x0202020202020202ULL,
        0x0303030303030303ULL, 0x0404040404040404ULL,
        0x0505050505050505ULL, 0x0606060606060606ULL,
        0x0707070707070707ULL, 0x0808080808080808ULL,
    }));
    enqueue(mkGet    (0xE00, 6, 5));
    wait_all();

    // Test 12: Atomic Arithmetic (ADD) and Logical (XOR)
    enqueue(mkPutFull(0x2000, 3, 0, {0x10ULL}));
    wait_all();
    enqueue(mkArithmetic(0x2000, 3, 1, 4, 0x20ULL)); // ADD 0x20 -> old=0x10, new=0x30
    wait_all();
    enqueue(mkGet(0x2000, 3, 2));
    wait_all();

    enqueue(mkPutFull(0x2100, 3, 3, {0xAAULL}));
    wait_all();
    enqueue(mkLogical(0x2100, 3, 4, 0, 0xFFULL));    // XOR 0xFF -> old=0xAA, new=0x55
    wait_all();
    enqueue(mkGet(0x2100, 3, 5));
    wait_all();

    // Test 12b: Atomic at AXI R-error address (0xD00 → RRESP=SLVERR).
    // The bridge skips the write half and returns denied + corrupt on D.
    // No ref.apply — the slave memory is never written, so ref must stay 0.
    enqueue(mkArithmetic(0xD00, 3, 10, 4, 0x1234ULL),
            /*denied=*/true, /*corrupt=*/true,
            /*localErr=*/false, /*noRefApply=*/true);
    wait_all();

    // Test 12c: Atomic at AXI B-error address (0xD80 → BRESP=DECERR).
    // The bridge completes the R and W but propagates denied on the B-error.
    // Slave memory was written, so ref.apply stays.
    enqueue(mkArithmetic(0xD80, 3, 11, 4, 0x5678ULL),
            /*denied=*/true, /*corrupt=*/false);
    wait_all();

    // Test 13: AXI error propagation and local unsupported-opcode response.
    enqueue(mkPutFull(0xD80, 3, 6, {0x9999999999999999ULL}), true, false);
    enqueue(mkGet    (0xD00, 3, 7), true, true);
    enqueue(mkUnsupported(0xF00, 3, 8), true, false);
    enqueue(mkGet    (0xF80, 7, 9), true, false, true);

    // Drain the directed phase before the random sweep (F3 fix, corpus
    // rr0014). Test 13 leaves sources 6-9 outstanding, and the
    // sweep's family-partitioned ids (0-11) reuse them immediately. The bridge
    // answers a local-error request from its own 1-deep slot (separate from
    // the hint slot), so with D back-pressure the sweep's first Hint on source
    // 9 was accepted and acknowledged before Test 13's denied Get on source 9
    // -- two outstanding transactions on one id, which TileLink forbids, and
    // the per-source scoreboard mis-paired them (seed 5048). The RNG stream
    // below is untouched; only the directed/sweep boundary is serialised.
    wait_all();

    // Randomized sweep — 100 jobs with rotating sources to keep the parallel
    // engines fed and exercise the D-arbiter under load.
    // (+seed was parsed at the top of main, with the B1/B2 knobs.)
    std::printf("Randomized sweep seed = %u (replay with +seed=%u)\n", seed, seed);
    if (knobsSet)
        std::printf("Stimulus knobs: +njobs=%d +atomic_jobs=%d +a_stall_pct=%d +d_stall_pct=%d\n",
                    RANDOM_JOBS, ATOMIC_STRESS, tl.aStallPct, tl.dStallPct);
    std::mt19937 rng(seed);
    std::uniform_int_distribution<int> sizeDist(0, 5);  // up to 32B
    std::uniform_int_distribution<int> opDist(0, 5);    // bias toward put/get over hint
    for (int t = 0; t < RANDOM_JOBS; t++) {
        // Draws, in the original order (size, address, source-variety, opcode),
        // so payloads are byte-identical to the pre-fix stream — only the source
        // id and the address *region* are remapped below.
        int size = sizeDist(rng);
        int bytes = 1 << size;
        uint32_t addrDraw = rng() & 0x0FFFu;
        int srcDraw = rng() & 0x7;
        int op = opDist(rng);
        int family = (op <= 2) ? 0 : (op <= 4) ? 1 : 2;   // 0=write, 1=read, 2=hint

        // F1 fix (test/random/README.md): partition the source id by engine
        // family — writes 0-3, reads 4-7, hints 8-11 — so one id is never shared
        // by two different engines at once. TileLink requires a source id to
        // uniquely identify an *outstanding* transaction; the old formula could
        // leave a Put and a Get on the same id, whose D responses race across the
        // bridge's independent AXI B/R channels and mis-paired the per-source
        // scoreboard. Within a family the 1-deep engine serialises reuse, so
        // per-source responses stay in enqueue order.
        int src = (family << 2) | (((unsigned)t + srcDraw) & 0x3);

        // F2 fix (test/random/README.md): reads/hints and writes use disjoint
        // address halves (reads 0x000-0x7FF, writes 0x800-0xFFF) so a Get and a
        // Put are never concurrently outstanding to the same address. TileLink
        // orders independent transactions no more than it orders responses, so a
        // later Put could otherwise race ahead of a concurrent Get on the same
        // address (independent AXI R/W channels) and the enqueue-order reference
        // model would mis-predict the read. Gets then read data written only by
        // the (drained) directed phase or left at 0 — always deterministic.
        uint32_t addr = ((family == 0) ? 0x800u : 0x000u) | (addrDraw & 0x7FFu);
        addr &= ~((uint32_t)bytes - 1u);                  // size-align
        // Keep writes off the AXI error-injection beats (0xD00 -> RRESP SLVERR,
        // 0xD80 -> BRESP DECERR, used by Tests 12/13); ^0x100 keeps alignment.
        const uint32_t beatAddr = addr & ~(uint32_t)BEAT_BYTES_M;
        if (beatAddr == 0xD00u || beatAddr == 0xD80u) addr ^= 0x100u;
        if (op <= 1) {                       // ~2/6 → PutFull
            int beats = computeBeats(size);
            std::vector<uint64_t> data(beats);
            for (auto& d : data) d = ((uint64_t)rng() << 32) | rng();
            enqueue(mkPutFull(addr, size, src, std::move(data)));
        } else if (op == 2) {                // ~1/6 → PutPart
            int beats = computeBeats(size);
            std::vector<uint64_t> data(beats);
            std::vector<uint8_t>  mask(beats);
            for (int b = 0; b < beats; b++) {
                data[b] = ((uint64_t)rng() << 32) | rng();
                mask[b] = (uint8_t)(rng() & 0xFF);
                if ((1 << size) < BEAT_BYTES) {
                    int sb = 1 << size;
                    int off = addr & BEAT_BYTES_M;
                    mask[b] &= (uint8_t)(((1u << sb) - 1u) << off);
                }
            }
            enqueue(mkPutPart(addr, size, src, std::move(data), std::move(mask)));
        } else if (op <= 4) {                // ~2/6 → Get
            enqueue(mkGet(addr, size, src));
        } else {                              // ~1/6 → Hint
            enqueue(mkHint(addr, size, src));
        }
    }

    // Drain the random sweep before the atomic-stress section (F1 fix): the
    // atomic section deliberately reuses a source across its Put+Atomic pairs,
    // which would otherwise collide with the sweep's family-partitioned ids at
    // the boundary. Isolating the two keeps every source id unique among the
    // transactions outstanding at any instant.
    wait_all();

    // Atomic concurrency stress.  Each atomic targets a unique 8-byte slot
    // in 0x4000-0x40F8 (disjoint from the random sweep's 0x000-0xFFF range),
    // preceded by an init Put so the "old value" snapshot is deterministic.
    //
    // F4 fix (test/random/README.md): the Put and the atomic of a pair used to share one source and were issued
    // back to back - two outstanding requests on one source id (illegal in TileLink, the F1 class), and an
    // atomic whose expected old value relied on an ordering TileLink does not give.  Now the atomic for slot i
    // is issued only after slot i's init Put is acknowledged, and it overlaps the NEXT slot's init Put (a
    // different slot), so the write engine's W beats still contend with the atomic engine's RMW on the shared
    // W channel.  Puts use sources 0-7, atomics 8-15: the two requests in flight never share an id.
    // The RNG draws per slot are unchanged (init, operand, param - in that order).
    struct AtomicSlot { uint32_t addr; uint64_t init, op; int param; bool arith; };
    std::vector<AtomicSlot> slots;
    for (int i = 0; i < ATOMIC_STRESS; i++) {
        AtomicSlot a;
        a.addr  = 0x4000u + (uint32_t)(i * 8);
        a.init  = ((uint64_t)rng() << 32) | rng();
        a.op    = ((uint64_t)rng() << 32) | rng();
        a.arith = (i & 1) != 0;
        a.param = a.arith ? (int)(rng() % 5)     // ARITH: MIN/MAX/MINU/MAXU/ADD
                          : (int)(rng() % 4);    // LOGIC: XOR/OR/AND/SWAP
        slots.push_back(a);
    }
    auto putSrc    = [](int i) { return ((i * 5) + 3) & 0x7; };
    auto atomicSrc = [](int i) { return 0x8 | (((i * 5) + 3) & 0x7); };
    if (!slots.empty()) {
        enqueue(mkPutFull(slots[0].addr, 3, putSrc(0), {slots[0].init}));
        wait_all();
    }
    for (int i = 0; i < (int)slots.size(); i++) {
        const AtomicSlot& a = slots[i];
        if (a.arith) enqueue(mkArithmetic(a.addr, 3, atomicSrc(i), a.param, a.op));
        else         enqueue(mkLogical(a.addr, 3, atomicSrc(i), a.param, a.op));
        if (i + 1 < (int)slots.size())
            enqueue(mkPutFull(slots[i + 1].addr, 3, putSrc(i + 1), {slots[i + 1].init}));
        if (i + 1 < (int)slots.size()) wait_all();   // the last atomic drains in the run loop below
    }

    // ---------- Run sim ----------
    const int MAX_CYCLES = 200000 * waitScale;
    int cyc = 0;
    while (cyc < MAX_CYCLES) {
        step();
        cyc++;
        if (tl.reqQ.empty() && !tl.reqActive && !tl.respActive &&
            tl.doneResps.size() == jobs.size()) {
            // Allow a few extra cycles for trace flush
            for (int i = 0; i < 10; i++) step();
            break;
        }
    }

    if (tl.doneResps.size() != jobs.size()) {
        std::fprintf(stderr, "FAIL: timeout — got %zu/%zu responses\n",
                     tl.doneResps.size(), jobs.size());
        errs++;
    }

    // ---------- Verify ----------
    // Match each received response to a job by source FIFO order.  This
    // tolerates out-of-order responses across opcode types while still
    // requiring strict per-source ordering (the bridge serializes one
    // outstanding transaction per source via its single read/write slots).
    for (size_t r = 0; r < tl.doneResps.size(); r++) {
        const auto& resp = tl.doneResps[r];
        auto it = jobIdxBySource.find(resp.source);
        if (it == jobIdxBySource.end() || it->second.empty()) {
            CHECK(false, "resp %zu source=%d has no pending job", r, resp.source);
            continue;
        }
        size_t i = it->second.front();
        it->second.pop_front();
        const auto& job = jobs[i];

        CHECK(resp.size == job.req.size,
              "job %zu (source=%d): size got=%d want=%d", i, resp.source, resp.size, job.req.size);
        CHECK(resp.denied == job.expectDenied,
              "job %zu (source=%d): denied got=%d want=%d",
              i, resp.source, resp.denied, job.expectDenied);
        CHECK(resp.corrupt == job.expectCorrupt,
              "job %zu (source=%d): corrupt got=%d want=%d",
              i, resp.source, resp.corrupt, job.expectCorrupt);
        CHECK(resp.opcode == job.expectOpcode,
              "job %zu (source=%d): opcode got=%d want=%d",
              i, resp.source, resp.opcode, job.expectOpcode);

        if (job.expectAckData) {
            int beats = computeBeats(job.req.size);
            CHECK((int)resp.data.size() == beats,
                  "job %zu Get: got %zu beats, want %d", i, resp.data.size(), beats);
            for (int b = 0; b < beats && b < (int)resp.data.size() &&
                            b < (int)job.expectData.size(); b++) {
                uint64_t want = job.expectData[b];
                uint64_t got  = resp.data[b];
                CHECK(got == want,
                      "job %zu Get @0x%08x beat %d: got 0x%016lx want 0x%016lx",
                      i, job.req.address, b,
                      (unsigned long)got, (unsigned long)want);
            }
        } else if (job.req.opcode == OP_PutFull || job.req.opcode == OP_PutPart) {
        } else if (job.req.opcode == OP_Hint) {
        }
    }
    // Every source FIFO should be empty (no orphaned expectations).
    for (auto& kv : jobIdxBySource) {
        CHECK(kv.second.empty(),
              "source=%d has %zu unmatched expected response(s)",
              kv.first, kv.second.size());
    }
    // Peak concurrency exit criterion (PLAN.md Phase 5).
    CHECK(tl.peakConcurrency >= 2,
          "peak concurrency = %d, expected >= 2 with parallel engines",
          tl.peakConcurrency);

    // Compare slave memory against reference memory
    for (const auto& kv : ref.bytes) {
        auto it = axi.mem.find(kv.first);
        uint8_t got = (it == axi.mem.end()) ? 0 : it->second;
        CHECK(got == kv.second,
              "mem mismatch @0x%08x: slave=0x%02x ref=0x%02x",
              kv.first, got, kv.second);
    }

    tfp->close();
    delete tfp;
    delete dut;

#if VM_COVERAGE
    // Dump coverage points to coverage.dat in CWD; verilator_coverage will
    // convert it to lcov-format info from there.
    Verilated::threadContextp()->coveragep()->write("coverage.dat");
#endif

    CHECK(tl.srcReuse == 0, "TileLink source reuse: %ld request(s) issued on a source still in flight (first: source %d)",
          tl.srcReuse, tl.srcReuseFirst);

    if (knobsSet) {
        std::printf("Stimulus knobs applied: %d random + %d atomic jobs, A held back %ld cycles, "
                    "d_ready dropped %ld cycles\n", RANDOM_JOBS, ATOMIC_STRESS, tl.aStallCycles, tl.dStallCycles);
        // A knob that is set but never bites is a broken knob, not coverage: fail it.
        CHECK(tl.aStallPct == 0 || tl.aStallCycles > 0, "+a_stall_pct=%d set but A was never held back", tl.aStallPct);
        CHECK(tl.dStallPct == 0 || tl.dStallCycles > 0, "+d_stall_pct=%d set but d_ready was never dropped", tl.dStallPct);
    }

    if (errs) {
        std::printf("\n*** FAIL: %d error(s), %zu jobs ***\n", errs, jobs.size());
        return 1;
    }
    std::printf("\n*** PASS: %zu jobs, 0 errors, %llu sim ticks, peak concurrency=%d ***\n",
                jobs.size(), (unsigned long long)main_time, tl.peakConcurrency);
    return 0;
}
