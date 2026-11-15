# Spec + pseudocode: `book_engine` (rtl/src/book/book_engine.v) — owner writes RTL + TB

Milestone **M4** (core). Board-independent, `core_clk`. Decision 0.1(a): **book builder** (apply the
exchange's messages, no matching), the same machine as `python/book/oracle.py`.

| File | What |
|---|---|
| `rtl/src/book/book_engine.v` | FSM + the five storage instances |
| `rtl/sim/book/book_engine_tb.v` | unit TB (directed sequences, cycle counts) |
| end-to-end test | `docs/specs/core_top.md` (parser → engine, diff against the oracle) |

Uses: `order_map` (spec `order_map.md`), `order_store` + `free_list` (`order_store.md`), `level_book` ×2
(`level_book.md`). All four must pass their own TBs first.

**Job:** take one decoded message at a time from `msg_fifo`, update the book exactly like the oracle
(`apply()` in `python/itch/replay.py`), and report a result code per message plus timestamps for
latency measurement.

---

## 1. Design choice: one message at a time (no pipelining)
The FSM finishes **all** writes of message n before it pops message n+1. Then the hazards in
`docs/diagrams/order_book.md` §5 cannot happen. That costs throughput: the budget is 21 cycles per
message (architecture §3), and the worst case below is 11 cycles. So **pipelining is not needed** at
1 Gb/s. That is the interview answer: "I measured the worst case at X cycles against a budget of 21, so I
kept the simple FSM; at 10 Gb/s the budget drops to ~2 cycles and I would pipeline with forwarding."
Measure X in the TB, don't trust the table.

The submodules have **fixed latencies**, so the FSM knows in which state each response arrives:
| Submodule | Request in state … | Response visible in state … |
|---|---|---|
| `order_map` | S | S + 2 (`resp_valid`) |
| `order_store` read | S | S + 1 (`rd_valid`) |
| `level_book` | S | S + 1 (`resp_valid`) |
| `free_list` | — | `alloc_slot` is valid **now** when `alloc_ready` (prefetch) |
| `msg_fifo` (`sync_fifo`) pop | S | S + 1 (`rd_valid`) |

---

## 2. Result codes (one per message, mirrors the oracle's error kinds)
| Code | Name | Oracle kind | When |
|---|---|---|---|
| 0 | `R_OK` | (True) | applied |
| 1 | `R_UNKNOWN` | `unknown_ref` | E/C/X/D: ref not in map; U: old ref not in map |
| 2 | `R_DUP` | `dup_ref` | A/F: ref already live; U: new ref already live |
| 3 | `R_BAD_ADD` | `bad_add` | A/F/U with price 0 or shares 0 |
| 4 | `R_BAD_QTY` | `bad_qty` | E/C/X with shares 0 |
| 5 | `R_OVERFILL` | `overfill` | E/C with shares > remaining |
| 6 | `R_OVERCANCEL` | `overcancel` | X with shares > remaining |
| 7 | `R_MAP_FULL` | (none) | `order_map` bucket full: hardware limit, oracle has none |
| 8 | `R_NO_SLOT` | (none) | `free_list` empty: hardware limit |

Check order **must match the oracle** where several errors apply (e.g. U: unknown old ref is reported
before dup new ref, before bad_add). Codes 7 and 8 are hardware-only: if they ever fire, the diff against
the oracle will fail from that message on, which is correct.

---

## 3. Skeleton
```verilog
`timescale 1ns/1ps
module book_engine #(
    parameter SLOT_W = 10,
    parameter N      = 16,          // levels per side
    parameter B_W    = 9,           // order_map buckets = 2**B_W
    parameter WAYS   = 4,
    parameter TS_W   = 32,
    parameter CNT_W  = 16
)(
    input  wire              clk,
    input  wire              rst,
    input  wire [TS_W-1:0]   ts_now,

    // ---- from msg_fifo (sync_fifo pop interface, fields unpacked in core_top) ----
    input  wire              msg_empty,
    output reg               msg_pop,
    input  wire              msg_valid,       // = msg_fifo.rd_valid, 1 cycle after msg_pop
    input  wire [2:0]        msg_kind,        // K_ADD 0, K_EXEC 1, K_CANCEL 2, K_DELETE 3, K_REPLACE 4
    input  wire [63:0]       msg_ref,         // U: old ref
    input  wire [63:0]       msg_new_ref,
    input  wire              msg_side,        // 0 = B, 1 = S (A/F only)
    input  wire [31:0]       msg_shares,
    input  wire [31:0]       msg_price,
    input  wire [TS_W-1:0]   msg_ts_in,

    // ---- one record per finished message ----
    output reg               done_valid,
    output reg  [2:0]        done_kind,
    output reg  [3:0]        done_result,
    output reg  [TS_W-1:0]   done_ts_in,
    output reg  [TS_W-1:0]   done_ts_out,     // ts_now in S_DONE
    output reg  [4:0]        done_cycles,     // cycles from S_LOAD to S_DONE (measured cost per op)

    // ---- book state (for core_top, dump, TB) ----
    output wire              bid_vld,
    output wire [31:0]       bid_price,
    output wire [32+SLOT_W-1:0] bid_agg,
    output wire              ask_vld,
    output wire [31:0]       ask_price,
    output wire [32+SLOT_W-1:0] ask_agg,
    output wire [N*(4*SLOT_W+66)-1:0] bid_levels,  // level_book.levels, entry = {vld, price, agg, head, tail, cnt}
    output wire [N*(4*SLOT_W+66)-1:0] ask_levels,
    output wire              ready,           // order_map finished its clear walk
    output wire              degraded,        // either level_book dropped a level

    // ---- counters (saturating) ----
    output reg  [CNT_W-1:0]  cnt_ok,
    output reg  [CNT_W-1:0]  cnt_unknown,
    output reg  [CNT_W-1:0]  cnt_dup,
    output reg  [CNT_W-1:0]  cnt_bad_add,
    output reg  [CNT_W-1:0]  cnt_bad_qty,
    output reg  [CNT_W-1:0]  cnt_overfill,
    output reg  [CNT_W-1:0]  cnt_overcancel,
    output reg  [CNT_W-1:0]  cnt_map_full,
    output reg  [CNT_W-1:0]  cnt_no_slot,
    output reg  [4:0]        max_cycles       // worst done_cycles seen
);

    localparam [2:0] K_ADD = 0, K_EXEC = 1, K_CANCEL = 2, K_DELETE = 3, K_REPLACE = 4;
    localparam [3:0] R_OK = 0, R_UNKNOWN = 1, R_DUP = 2, R_BAD_ADD = 3, R_BAD_QTY = 4,
                     R_OVERFILL = 5, R_OVERCANCEL = 6, R_MAP_FULL = 7, R_NO_SLOT = 8;
    localparam [1:0] M_LOOKUP = 0, M_INSERT = 1, M_DELETE = 2;          // order_map ops
    localparam [1:0] L_ADD = 0, L_REDUCE = 1, L_REMOVE = 2;             // level_book ops
    localparam [SLOT_W-1:0] NULL = {SLOT_W{1'b1}};
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};

    localparam [3:0] S_IDLE = 0, S_LOAD = 1,
                     S_A_W1 = 2, S_A_MAP = 3, S_A_LVL = 4, S_A_LINK = 5,
                     S_R_W1 = 6, S_R_MAP = 7, S_R_NODE = 8,
                     S_U_W1 = 9, S_U_MAP1 = 10, S_U_MAP2 = 11, S_U_INS = 12,
                     S_DONE = 13;

    reg [3:0] state;

    // latched message
    reg [2:0]  m_kind;   reg [63:0] m_ref, m_new_ref;   reg m_side;
    reg [31:0] m_shares, m_price;   reg [TS_W-1:0] m_ts_in;
    reg [SLOT_W-1:0] m_slot;        // slot of the order being worked on
    reg        m_reuse;             // U: the new order reuses the old order's slot (no alloc)
    reg [3:0]  m_result;
    reg [4:0]  m_cycles;

    // ---- order_map ----
    reg               map_req_valid;   reg [1:0] map_req_op;
    reg  [63:0]       map_req_ref;     reg [SLOT_W-1:0] map_req_slot;
    wire              map_ready, map_resp_valid, map_resp_hit, map_resp_full;
    wire [1:0]        map_resp_op;     wire [63:0] map_resp_ref;  wire [SLOT_W-1:0] map_resp_slot;
    wire [CNT_W-1:0]  map_cnt_full, map_cnt_dup, map_cnt_miss;  wire [SLOT_W:0] map_occupancy;
    order_map #(.SLOT_W(SLOT_W), .B_W(B_W), .WAYS(WAYS), .CNT_W(CNT_W)) u_map (
        .clk(clk), .rst(rst), .ready(map_ready),
        .req_valid(map_req_valid), .req_op(map_req_op), .req_ref(map_req_ref), .req_slot(map_req_slot),
        .resp_valid(map_resp_valid), .resp_op(map_resp_op), .resp_ref(map_resp_ref),
        .resp_hit(map_resp_hit), .resp_slot(map_resp_slot), .resp_full(map_resp_full),
        .cnt_full(map_cnt_full), .cnt_dup(map_cnt_dup), .cnt_miss(map_cnt_miss), .occupancy(map_occupancy));
        // occupancy width: whatever your order_map declares; match it here

    // ---- free_list ----
    reg               fl_alloc, fl_free_valid;   reg [SLOT_W-1:0] fl_free_slot;
    wire              fl_alloc_ready;  wire [SLOT_W-1:0] fl_alloc_slot;  wire [SLOT_W:0] fl_free_count;
    wire [CNT_W-1:0]  fl_cnt_empty, fl_cnt_bad_free;
    free_list #(.SLOT_W(SLOT_W), .CNT_W(CNT_W)) u_free (
        .clk(clk), .rst(rst), .alloc(fl_alloc), .alloc_ready(fl_alloc_ready), .alloc_slot(fl_alloc_slot),
        .free_valid(fl_free_valid), .free_slot(fl_free_slot), .free_count(fl_free_count),
        .cnt_empty(fl_cnt_empty), .cnt_bad_free(fl_cnt_bad_free));

    // ---- order_store ----
    reg               st_rd_en;        reg [SLOT_W-1:0] st_rd_slot;
    wire              st_rd_valid, st_rd_side;  wire [31:0] st_rd_price, st_rd_qty;
    wire [SLOT_W-1:0] st_rd_prev, st_rd_next;
    reg               st_data_we;      reg [SLOT_W-1:0] st_data_slot;  reg st_data_side;
    reg  [31:0]       st_data_price, st_data_qty;
    reg               st_prev_we;      reg [SLOT_W-1:0] st_prev_slot, st_prev_val;
    reg               st_next_we;      reg [SLOT_W-1:0] st_next_slot, st_next_val;
    order_store #(.SLOT_W(SLOT_W)) u_store (
        .clk(clk), .rst(rst),
        .rd_en(st_rd_en), .rd_slot(st_rd_slot), .rd_valid(st_rd_valid), .rd_side(st_rd_side),
        .rd_price(st_rd_price), .rd_qty(st_rd_qty), .rd_prev(st_rd_prev), .rd_next(st_rd_next),
        .data_we(st_data_we), .data_slot(st_data_slot), .data_side(st_data_side),
        .data_price(st_data_price), .data_qty(st_data_qty),
        .prev_we(st_prev_we), .prev_slot(st_prev_slot), .prev_val(st_prev_val),
        .next_we(st_next_we), .next_slot(st_next_slot), .next_val(st_next_val));

    // ---- level_book x2: one shared request bus, op_valid steered by side ----
    reg               lb_valid;  reg lb_side;  reg [1:0] lb_op;
    reg  [31:0]       lb_price, lb_qty;   reg [SLOT_W-1:0] lb_slot, lb_prev, lb_next;
    wire              b_resp_valid, a_resp_valid;  wire [SLOT_W-1:0] b_prev_tail, a_prev_tail;
    // (declare the other resp_* / cnt_* wires of both instances the same way: b_* and a_*)
    level_book #(.N(N), .SLOT_W(SLOT_W), .ASCENDING(0), .CNT_W(CNT_W)) u_bid (
        .clk(clk), .rst(rst), .op_valid(lb_valid && lb_side == 0), .op(lb_op),
        .op_price(lb_price), .op_qty(lb_qty), .op_slot(lb_slot), .op_prev(lb_prev), .op_next(lb_next),
        .resp_valid(b_resp_valid), .resp_prev_tail(b_prev_tail), /* ... all other ports -> b_* ... */
        .best_vld(bid_vld), .best_price(bid_price), .best_agg(bid_agg), .levels(bid_levels));
    level_book #(.N(N), .SLOT_W(SLOT_W), .ASCENDING(1), .CNT_W(CNT_W)) u_ask ( /* same, side == 1, a_*, ask_* */ );

    wire [SLOT_W-1:0] prev_tail = m_side ? a_prev_tail : b_prev_tail;   // valid in S_A_LVL
    assign ready    = map_ready;
    assign degraded = b_degraded | a_degraded;
```

### 3a. Combinational defaults (every request is a 1-cycle pulse)
```
always @(*):
    msg_pop = 0; map_req_valid = 0; fl_alloc = 0; fl_free_valid = 0; st_rd_en = 0
    st_data_we = 0; st_prev_we = 0; st_next_we = 0; lb_valid = 0
    (all address/data fields default to the latched message so nothing is x)
    case (state) ... the "issue" column of the tables in §4 ...
```
Put the **requests** in `always @(*)` (they depend on `state` and on responses that arrive this cycle) and
the **state + latches** in `always @(posedge clk)`. That split is how you keep every pulse exactly one
cycle long.

---

## 4. The state machine, cycle by cycle

### 4a. Common
| State | Issue (comb) | Next state / latch (clocked) |
|---|---|---|
| `S_IDLE` | `msg_pop = ready && !msg_empty` | if pop → `S_LOAD`; `m_cycles <= 0` |
| `S_LOAD` | (fields are on `msg_*` now, `msg_valid` = 1) the first request of the op, see 4b–4d | latch `m_* <= msg_*`; pick the path |
| `S_DONE` | — | `done_* <= m_*`, `done_ts_out <= ts_now`, `done_cycles <= m_cycles`, `inc(cnt for m_result)`, `max_cycles <= max(...)`; → `S_IDLE` |

Every state except `S_IDLE` does `m_cycles <= m_cycles + 1`.

### 4b. ADD (A/F), 7 cycles
| State | Issue | Next |
|---|---|---|
| `S_LOAD` | if `price == 0 or shares == 0`: nothing. elif `!fl_alloc_ready`: nothing. else `map INSERT(msg_ref, fl_alloc_slot)` | bad → `m_result <= R_BAD_ADD`, `S_DONE`; no slot → `R_NO_SLOT`, `S_DONE`; else `m_slot <= fl_alloc_slot`, `m_reuse <= 0`, `S_A_W1` |
| `S_A_W1` | — (map is working) | `S_A_MAP` |
| `S_A_MAP` | `map_resp_valid` must be 1 here (assert in the TB). If `!hit && !full`: `fl_alloc = !m_reuse`; `level_book[m_side] ADD(m_price, m_shares, m_slot)` | hit → `R_DUP`, `S_DONE`; full → `R_MAP_FULL` (+ if `m_reuse`: `fl_free(m_slot)`), `S_DONE`; else `S_A_LVL` |
| `S_A_LVL` | `t = prev_tail`. Store: `data {m_side, m_price, m_shares} @ m_slot`, `prev t @ m_slot`, `next NULL @ m_slot` | `t != NULL` → `S_A_LINK`, else `R_OK`, `S_DONE` |
| `S_A_LINK` | store: `next m_slot @ t` (latch `t` in `S_A_LVL`) | `R_OK`, `S_DONE` |

`fl_alloc` only after the map said "not a duplicate". Until then the slot stays in the prefetch register, so
a rejected ADD costs no slot. If `level_book` rejects (`resp_reject`, price worse than all N levels), the order is
still written and mapped, but not linked (`t = NULL`). Later E/D for it work on map/store/free_list,
and `level_book` counts a miss. **No slot leaks** in any path (question 2).

### 4c. EXEC / CANCEL / DELETE (E, C, X, D), 6 cycles
| State | Issue | Next |
|---|---|---|
| `S_LOAD` | if kind ≠ DELETE and `shares == 0`: nothing. else `map LOOKUP(msg_ref)` | `R_BAD_QTY` → `S_DONE`; else `S_R_W1` |
| `S_R_W1` | — | `S_R_MAP` |
| `S_R_MAP` | if hit: `store read @ map_resp_slot` | miss → `R_UNKNOWN`, `S_DONE`; hit → `m_slot <= map_resp_slot`, `S_R_NODE` |
| `S_R_NODE` | node `n = st_rd_*` is valid now. See below | `S_DONE` |

In `S_R_NODE`:
```
if kind != DELETE and m_shares > n.qty:   result = (kind == EXEC) ? R_OVERFILL : R_OVERCANCEL   # nothing written
elif kind == DELETE or m_shares == n.qty:                                   # FULL REMOVE
    level_book[n.side] REMOVE(n.price, n.qty, m_slot, n.prev, n.next)
    if n.prev != NULL: store next n.next @ n.prev                           # unlink, 1 cycle (3 memories)
    if n.next != NULL: store prev n.prev @ n.next
    map DELETE(m_ref)                                                       # response arrives in S_IDLE: ignored
    fl_free(m_slot)
    result = R_OK
else:                                                                       # PARTIAL
    store data {n.side, n.price, n.qty - m_shares} @ m_slot
    level_book[n.side] REDUCE(n.price, m_shares)
    result = R_OK
```
Note the side comes from the **node** (`n.side`), not from the message: E/C/X/D don't carry a side.

### 4d. REPLACE (U), 11 cycles
Oracle order: unknown old → dup new → bad_add → remove old → insert new (new ref, **same side**, new price
and shares, loses time priority because it goes to the tail).
| State | Issue | Next |
|---|---|---|
| `S_LOAD` | `map LOOKUP(msg_ref)` (old) | `S_U_W1` |
| `S_U_W1` | `map LOOKUP(m_new_ref)` (back-to-back: the map is pipelined) | `S_U_MAP1` |
| `S_U_MAP1` | response for **old**. If hit: `store read @ map_resp_slot` | miss → `R_UNKNOWN`, `S_DONE`; hit → `m_slot <= map_resp_slot`, `S_U_MAP2` |
| `S_U_MAP2` | response for **new**; node `n` of the old order is valid. If `!hit` and price, shares ≠ 0: full remove of old **as in 4c but without `fl_free`** | hit → `R_DUP`; bad → `R_BAD_ADD` (both → `S_DONE`); else `m_side <= n.side`, `m_ref <= m_new_ref`, `m_reuse <= 1`, `S_U_INS` |
| `S_U_INS` | `map INSERT(m_ref, m_slot)`: `m_ref` holds the new ref now | `S_A_W1`, then the ADD path from `S_A_MAP` on |

When `S_U_MAP1` jumps to `S_DONE` on a miss, the `LOOKUP(new)` response still arrives one cycle later. It is
ignored because no state is waiting for it. That's what fixed latency buys you: the FSM knows which
response belongs to which request **without** tags.

### 4e. Cycle table (fill in the "measured" column from the TB)
| Op | States | Expected | Measured |
|---|---|---|---|
| ADD, new level or existing | LOAD A_W1 A_MAP A_LVL (A_LINK) DONE | 6–7 (+1 IDLE) | |
| E/C/X partial, full; D | LOAD R_W1 R_MAP R_NODE DONE | 5 (+1) | |
| U | LOAD U_W1 U_MAP1 U_MAP2 U_INS A_W1 A_MAP A_LVL (A_LINK) DONE | 10–11 (+1) | |
| budget (architecture §3) | | 21 | |

---

## 5. Testbench `rtl/sim/book/book_engine_tb.v`
The end-to-end diff against the oracle lives in `core_top.md`. This TB tests the engine alone, with
messages driven directly into the `msg_*` ports (a small queue in the TB plays `msg_fifo`).
```
wait for ready (order_map clear walk)
directed, each followed by a check of bid/ask levels (from *_levels) and done_result:
    A bid 100@10; A bid 50@10 (same level, head/tail/cnt); A bid 70@11 (new best)
    E partial; E exact (order gone); E too many -> R_OVERFILL, book unchanged
    X partial; X too many -> R_OVERCANCEL; D head / middle / tail of a 3-order level; D unknown -> R_UNKNOWN
    U same price (goes to the tail!), U new price, U unknown old, U new ref already live -> R_DUP
    A with price 0 / shares 0 -> R_BAD_ADD; E with shares 0 -> R_BAD_QTY; A duplicate ref -> R_DUP
    walk the order_store list of a level (read u_store via hierarchical refs) == expected queue
slot accounting: after every message, u_free.free_count + live orders == 2**SLOT_W - 1  (no leaks)
small config: SLOT_W=4 (15 slots), B_W=2, WAYS=2, N=4 -> R_NO_SLOT, R_MAP_FULL and level drops happen
cycles: record done_cycles per kind; print the table of 4e; FAIL if any > 21
ALL PASS / FAIL; add to run_tests.sh
```

## 6. Questions to answer first
1. Why does `fl_alloc` wait until `S_A_MAP` instead of happening in `S_LOAD`? What leaks otherwise?
2. Walk an ADD whose price `level_book` **rejects**, then a D for that order. Which modules change, which
   counter moves, and why is that not a leak?
3. U reuses the old slot. Why is that safe, and what would break if the new order's node were written
   **before** the old one was unlinked?
4. The map `DELETE` in `S_R_NODE` answers 2 cycles later, during `S_IDLE`/`S_LOAD` of the next message. Can
   that response be mistaken for the next message's response? Prove it with the latency table in §1.
5. Merging `S_DONE` into the last working state and `S_IDLE` into `S_DONE` saves 2 cycles per message.
   Is that worth the extra complexity at a budget of 21? At 10 Gb/s?
