# Spec + pseudocode: `order_map` (rtl/src/book/order_map.v) — owner writes RTL + TB

Milestone **M4** (core). Board-independent. Uses `bram_sdp` (M0) with `RDW_MODE = "NEW"`.
Context: `docs/architecture.md` §6, `docs/diagrams/order_book.md` §2.

**Job:** ITCH messages E, C, X, D and U carry only the 64-bit order ref, never the side or price. The book
must find where that order lives. `order_map` is a hash table `ref → slot` (slot = index into
`order_store`) with **fixed latency** and 1 operation per cycle. Fixed latency is the reason for the
bucket design below: no probing chains, no variable-length searches.

---

## 1. Design: 4-way bucketed hash
```
index = hash(ref) -> one bucket = one BRAM word holding WAYS entries side by side
entry = {valid, ref[63:0], slot[SLOT_W-1:0]}
one BRAM read gives the whole bucket -> compare all WAYS refs IN PARALLEL -> hit/miss in 1 cycle
```
| Choice | Picked | Why / cost |
|---|---|---|
| Collision handling | bucket of `WAYS` entries (set-associative, like a cache) | fixed latency; the cost is that a bucket can fill → insert rejected and counted |
| Alternative | linear probing | average fast, worst case unbounded: bad for a latency project |
| Tag | full 64-bit ref | simple and exact. Question 3 asks whether you can store fewer bits |
| Hash | XOR-fold of the 64-bit ref down to `B_W` bits | 1 level of XOR gates. **Measure** collisions in Python before trusting it |
| Delete | clear the entry's valid bit | possible only because there is no probing (probing needs tombstones) |

Default sizes (first synthesis target, `architecture.md` §7): `SLOT_W = 10` (1024 orders),
`B_W = 9` (512 buckets) × `WAYS = 4` = 2048 entries, so 50 % maximum load.
Bucket = 4 × (1 + 64 + 10) = **300 bits**. **[estimate]** 512 × 300 bit fits in ~9 EBR at 512×36. Check it with
`rtl/synth_check.sh` and look for `DP16KD` in the stat.

---

## 2. Interface
| Port | Dir | Meaning |
|---|---|---|
| `clk`, `rst` | in | `core_clk`; sync active-high |
| `ready` | out | 0 while clearing after reset (2^B_W cycles); requests are ignored then |
| `req_valid` | in | one request per cycle allowed (no stall) |
| `req_op[1:0]` | in | `LOOKUP=0`, `INSERT=1`, `DELETE=2` |
| `req_ref[63:0]` | in | order ref |
| `req_slot[SLOT_W-1:0]` | in | slot to store (INSERT only) |
| `resp_valid` | out | exactly **2 cycles** after `req_valid` (fixed latency) |
| `resp_op`, `resp_ref` | out | echo of the request (helps the engine pipeline and the TB) |
| `resp_hit` | out | ref was present (LOOKUP/DELETE: found; INSERT: duplicate → **not** inserted) |
| `resp_slot` | out | LOOKUP/DELETE hit: stored slot; INSERT: the slot that was stored |
| `resp_full` | out | INSERT rejected: bucket had no free way |
| `cnt_full`, `cnt_dup`, `cnt_miss` | out | saturating `CNT_W` (miss = LOOKUP/DELETE of an unknown ref) |
| `occupancy` | out | live entries (for the M1.7-style stats on the board) |

---

## 3. Pseudocode

### 3.0 Skeleton (paste this, then fill in the blocks from 3a–3d)
```verilog
`timescale 1ns/1ps
module order_map #(
    parameter SLOT_W = 10,
    parameter B_W    = 9,                 // 2**B_W buckets
    parameter WAYS   = 4,
    parameter CNT_W  = 16
)(
    input  wire              clk,
    input  wire              rst,
    output reg               ready,
    input  wire              req_valid,
    input  wire [1:0]        req_op,       // LOOKUP 0, INSERT 1, DELETE 2
    input  wire [63:0]       req_ref,
    input  wire [SLOT_W-1:0] req_slot,
    output reg               resp_valid,
    output reg  [1:0]        resp_op,
    output reg  [63:0]       resp_ref,
    output reg               resp_hit,
    output reg  [SLOT_W-1:0] resp_slot,
    output reg               resp_full,
    output reg  [CNT_W-1:0]  cnt_full,
    output reg  [CNT_W-1:0]  cnt_dup,
    output reg  [CNT_W-1:0]  cnt_miss,
    output reg  [SLOT_W:0]   occupancy     // live entries (max 2**SLOT_W - 1 fits)
);
    localparam [1:0] LOOKUP = 0, INSERT = 1, DELETE = 2;
    localparam E  = 1 + 64 + SLOT_W;       // one way: {valid, ref, slot}, valid is the MSB
    localparam BW = WAYS * E;              // one bucket = one BRAM word
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};

    // ---- BRAM ----
    reg               mem_we;     reg [B_W-1:0] mem_wr_addr;   reg [BW-1:0] mem_wr_data;
    wire              mem_re;     wire [B_W-1:0] mem_rd_addr;  wire [BW-1:0] bucket;
    bram_sdp #(.DATA_W(BW), .DEPTH(2**B_W), .RDW_MODE("NEW")) mem (
        .clk(clk), .rst(rst),
        .we(mem_we), .wr_addr(mem_wr_addr), .wr_data(mem_wr_data),
        .re(mem_re), .rd_addr(mem_rd_addr), .rd_data(bucket), .rd_valid());

    // ---- stage 1 registers (the request, one cycle later) ----
    reg               s1_valid;   reg [1:0] s1_op;   reg [63:0] s1_ref;
    reg [SLOT_W-1:0]  s1_slot;    reg [B_W-1:0] s1_idx;

    // ---- clear walk ----
    reg               clearing;   reg [B_W-1:0] clr_addr;

    // ---- stage 1 combinational results (3c) ----
    reg [WAYS-1:0]    v, hit;
    reg               any_hit, any_free;
    reg [$clog2(WAYS)-1:0] hit_w, free_w;   // WAYS >= 2
    reg [BW-1:0]      new_bucket;
    reg               do_write;
    integer w;

    function [B_W-1:0] hash(input [63:0] r);   // 3a
        ...
    endfunction

    assign mem_re      = req_valid && ready;
    assign mem_rd_addr = hash(req_ref);

    always @(*) begin
        // 3c stage 1: v / hit / any_hit / hit_w / any_free / free_w / new_bucket / do_write
        // then the write port: clearing ? {1, clr_addr, 0} : {s1_valid && do_write, s1_idx, new_bucket}
    end

    always @(posedge clk) begin
        // rst + clear walk (3d), stage 0 -> s1_* registers, registered response + counters (3c)
    end
endmodule
```
The BRAM write port is driven from **one** `always @(*)`: the clear walk and the normal path share it.
Two drivers of `mem_we` would be a multi-driver bug that Icarus may not report.

### 3a. Hash
```
function [B_W-1:0] hash(ref[63:0]):
    h = 0
    for k = 0 .. ceil(64 / B_W) - 1:
        h = h XOR ref[k*B_W +: B_W]          # last chunk zero-extended
    return h
```

### 3b. Storage
```
bram_sdp #(.DATA_W(WAYS*(1+64+SLOT_W)), .DEPTH(2**B_W), .RDW_MODE("NEW")) mem (...)
# way w lives at bits [w*E +: E], E = 1+64+SLOT_W, inside it: {valid, ref, slot}
```
Why `"NEW"` matters: op *n* writes its bucket in the same cycle that op *n+1* reads. If both hit the same
bucket and the BRAM returned the OLD word, op *n+1* would miss an insert that just happened, or see a
deleted entry as live. Your `bram_sdp` already forwards in `"NEW"` mode, so the hazard is solved by
reusing it. The TB must prove that (see §5, "same bucket back-to-back").

### 3c. Pipeline (2 stages, 1 op/cycle)
```
# ---- stage 0: request cycle ----
mem.re      = req_valid && ready
mem.rd_addr = hash(req_ref)
s1_valid <= req_valid && ready;  s1_op <= req_op;  s1_ref <= req_ref;  s1_slot <= req_slot
s1_idx   <= hash(req_ref)

# ---- stage 1: bucket arrives from BRAM (mem.rd_data) ----
bucket = mem.rd_data
for w in 0..WAYS-1 (all in parallel, combinational):
    v[w]   = bucket.way[w].valid
    hit[w] = v[w] && bucket.way[w].ref == s1_ref
any_hit  = OR(hit);  hit_w  = lowest w with hit[w]        # at most one can hit if inserts reject dups
any_free = OR(!v);   free_w = lowest w with !v[w]

new_bucket = bucket;  do_write = 0
case s1_op:
    LOOKUP: (nothing to write)
    INSERT: if   any_hit:   (dup)       -> no write
            elif !any_free: (full)      -> no write
            else: new_bucket.way[free_w] = {1, s1_ref, s1_slot}; do_write = 1
    DELETE: if any_hit: new_bucket.way[hit_w].valid = 0; do_write = 1

mem.we = s1_valid && do_write;  mem.wr_addr = s1_idx;  mem.wr_data = new_bucket

# registered response (resp_valid 2 cycles after req_valid)
resp_valid <= s1_valid
resp_op <= s1_op;  resp_ref <= s1_ref
resp_hit  <= any_hit
resp_full <= (s1_op == INSERT) && !any_hit && !any_free
resp_slot <= (s1_op == INSERT) ? s1_slot : bucket.way[hit_w].slot
counters: INSERT&&any_hit -> cnt_dup; resp_full -> cnt_full; (LOOKUP|DELETE)&&!any_hit -> cnt_miss
occupancy: +1 on successful INSERT, -1 on successful DELETE
```

### 3d. Clear after reset
BRAM cannot be reset in one cycle. After `rst`, walk every bucket and write 0:
```
on rst: clearing <= 1; clr_addr <= 0; ready <= 0; s1_valid <= 0; resp_valid <= 0; counters <= 0; occupancy <= 0
while clearing: mem.we = 1; mem.wr_addr = clr_addr; mem.wr_data = 0
                clr_addr <= clr_addr + 1; when clr_addr == 2**B_W - 1: clearing <= 0; ready <= 1
```
Takes 512 cycles at B_W = 9. (Question 4: is there a cheaper way?)

---

## 4. Python model first: `python/book/order_map_model.py` (owner writes)
Two jobs: (1) the TB's reference, (2) **measure** whether `B_W = 9, WAYS = 4` is big enough, instead of guessing.
```
class OrderMap:
    INIT(b_w, ways): buckets = [[None]*ways for _ in range(2**b_w)]; counters, occupancy, max_occupancy
    hash(ref): XOR-fold, same as RTL
    lookup(ref) -> (hit, slot)
    insert(ref, slot) -> 'ok' | 'dup' | 'full'      # lowest free way, same as RTL
    delete(ref) -> (hit, slot)
    stats(): occupancy, max_occupancy, full count, histogram of entries per bucket

SCRIPT main: for (b_w, ways) in grid {(8,4),(9,4),(10,4),(9,2),(9,8)}:
    replay gen.stimulus.generate(200_000, max_live=1000) (and later a real-data slice, M1.7):
        A/F -> insert(ref, next free slot);  D -> delete;  U -> delete(old) + insert(new)
        E/C/X -> lookup (delete when shares hit 0: track shares in the script)
    print full-count and max bucket fill per config
```
Record the result in `docs/roadmap.md` (M1.7 row). Pick `B_W`/`WAYS` where `full` is 0 with margin,
and say how much margin.

## 5. Testbench: `rtl/sim/book/order_map_tb.v`
```
reference: SystemVerilog model in the TB: associative array ref -> slot + per-bucket entry list
           (needed to predict 'full': the TB must know which bucket each ref lands in)
directed:
    - wait for ready (count the cycles: must be 2**B_W)
    - insert/lookup/delete one ref; lookup after delete = miss; delete twice = miss
    - insert a duplicate -> resp_hit, nothing changes
    - fill one bucket: WAYS refs with the same hash (construct them!), then one more -> resp_full
    - delete one of them -> insert succeeds again in the freed way
    - SAME BUCKET BACK-TO-BACK: insert A, lookup A next cycle; delete A, lookup A next cycle;
      insert A, insert B (same bucket) next cycle -> different ways   <- the RDW "NEW" proof
random: 100k ops, mix 40% insert / 30% lookup / 30% delete, refs from a small pool (so hits AND
        same-bucket collisions are frequent), req_valid random 70%
check every response 2 cycles later against the model; counters + occupancy at the end
latency: resp_valid exactly 2 cycles after every req_valid (assert, it's the spec)
params: B_W=9,WAYS=4 and B_W=3,WAYS=2 (tiny: collisions and full on every few ops)
```

## 6. Questions to answer first
1. Why a bucketed hash and not linear probing, in one sentence an interviewer would accept?
2. Draw the cycle where op n writes and op n+1 reads the same bucket. What does `bram_sdp` return in
   "OLD" mode, and which wrong answer does the engine get?
3. With the XOR-fold hash, can you store fewer than 64 ref bits per entry? With `hash = ref[B_W-1:0]`
   you could. Why, and what does that cost in collision behaviour on real ITCH refs?
4. Clearing takes 2^B_W cycles. When does that matter, and how could a generation counter per bucket
   avoid the walk?
5. What should the engine do when INSERT returns `full`: drop the order (book now wrong) or stall the
   feed (impossible: no backpressure)? Which counter tells you it ever happened on the board?
