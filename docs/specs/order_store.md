# Spec + pseudocode: `free_list` + `order_store` (rtl/src/book/) — owner writes RTL + TB

Milestone **M4** (core). Board-independent. These are the last two storage modules before `book_engine`.
Context: `docs/architecture.md` §6–7, `docs/diagrams/order_book.md` §2–5, `docs/specs/level_book.md`
(NULL convention, `prev_tail`), `docs/specs/order_map.md` (slot = the value it stores).

| File | What |
|---|---|
| `rtl/src/book/free_list.v` | allocator: hands out free slot indices, takes them back |
| `rtl/src/book/order_store.v` | the order nodes in BRAM: data + doubly linked list pointers |
| `rtl/sim/book/free_list_tb.v`, `rtl/sim/book/order_store_tb.v` | testbenches |

Shared conventions: `SLOT_W = 10` → 1024 slot indices; `NULL = {SLOT_W{1'b1}}` (1023) means "no
order" and is **never** allocated, so 1023 usable slots.

---

## Part A: `free_list`

**Job:** BRAM has no `malloc`. `free_list` holds every slot that is not in use. `book_engine` takes one per
A/F (and U) and gives it back when the order leaves the book (D, full E/C/X, U).

### A1. Design: bump counter + FIFO of freed slots
The architecture says "a `sync_fifo` preloaded with all indices". Preloading costs 1023 cycles after every
reset (the same problem as `order_map`'s clear walk). The cheaper design:
- `fresh`: a counter of slots **never used yet**. Hand out 0, 1, 2, … until it reaches NULL.
- `sync_fifo` (M0): slots that were **freed**. Used once `fresh` is exhausted.
- `nxt_slot`/`nxt_vld`: a one-entry **prefetch** register. The engine sees the next slot *before* it asks,
  so an alloc costs 0 cycles of latency (FIFO reads cost 1, the prefetch hides it).

Ready 1 cycle after reset, no walk.

### A2. Interface
| Port | Dir | Meaning |
|---|---|---|
| `clk`, `rst` | in | sync active-high |
| `alloc_ready` | out | a slot is available **now** (`nxt_vld`) |
| `alloc_slot[SLOT_W-1:0]` | out | that slot (valid while `alloc_ready`) |
| `alloc` | in | take `alloc_slot` this cycle. Ignored and counted (`cnt_empty`) when `!alloc_ready` |
| `free_valid`, `free_slot` | in | give a slot back. `free_slot == NULL` is ignored and counted (`cnt_bad_free`) |
| `free_count[SLOT_W:0]` | out | number of free slots (for stats and the TB) |
| `cnt_empty`, `cnt_bad_free` | out | saturating `CNT_W` |

Parameters: `SLOT_W = 10`, `CNT_W = 16`.

### A3. Pseudocode
```
localparam NULL = {SLOT_W{1'b1}}
reg [SLOT_W:0]   fresh          # next never-used slot, 0 .. NULL (NULL = exhausted; one extra bit not needed
                                #   but keeps the compare obvious: fresh < NULL)
reg [SLOT_W-1:0] nxt_slot
reg              nxt_vld
reg              pending        # a FIFO read is in flight (data arrives next cycle)

sync_fifo #(.DATA_W(SLOT_W), .DEPTH(2**SLOT_W)) fifo (
    .wr_en(free_valid && free_slot != NULL), .wr_data(free_slot),
    .rd_en(fifo_rd), .rd_data(fifo_q), .rd_valid(fifo_q_vld), .empty(fifo_empty), .count(fifo_count), ...)

# ---- combinational ----
take       = alloc && nxt_vld
need       = !nxt_vld || take                   # prefetch register is (or becomes) empty
fresh_left = fresh < NULL
fifo_rd    = need && !fresh_left && !fifo_empty && !pending
alloc_ready = nxt_vld;  alloc_slot = nxt_slot
free_count  = (NULL - fresh) + fifo_count + nxt_vld + pending   # pending: the slot in flight out of the FIFO

# ---- clocked ----
always @(posedge clk):
    if rst:
        fresh <= 0; nxt_vld <= 0; pending <= 0; cnt_empty <= 0; cnt_bad_free <= 0
    else:
        if take: nxt_vld <= 0
        if need and fresh_left:                 # refill from the bump counter: same edge, no bubble
            nxt_slot <= fresh[SLOT_W-1:0]; nxt_vld <= 1; fresh <= fresh + 1
        elif fifo_rd:
            pending <= 1
        if fifo_q_vld:                          # FIFO data arrived (only possible while pending, so nxt_vld = 0)
            nxt_slot <= fifo_q; nxt_vld <= 1; pending <= 0
        if alloc and !nxt_vld:                       inc(cnt_empty)
        if free_valid and free_slot == NULL:         inc(cnt_bad_free)
```
Notes:
- Order of the `nxt_vld` assignments matters: the later non-blocking assignment wins. `take` clears it,
  a refill in the same edge sets it again.
- Once `fresh` is exhausted, two allocs in consecutive cycles get a 1-cycle bubble (FIFO latency). Does it
  matter? `book_engine` has ≥ 21 cycles per message (architecture §3), so no. Write that down as a
  measured fact once the engine exists.
- The FIFO can never overflow: at most 1023 slots exist and it holds 1024. **Unless** a slot is freed
  twice. See question 2.

### A4. Testbench `rtl/sim/book/free_list_tb.v`
```
model:   bit in_use[0:2**SLOT_W-1]; integer free_n
- after rst: alloc_ready within 1 cycle (count it); first allocs return 0, 1, 2, ... (bump order)
- drain: alloc until !alloc_ready -> exactly 2**SLOT_W - 1 slots, never NULL, never a duplicate;
         one more alloc -> cnt_empty += 1
- free 5 slots, alloc 5 -> get exactly those 5 back in FIFO order
- random: 50k cycles, alloc 40% / free 40% (a random in_use slot) / both 10% / idle;
          check every allocated slot: not in use, != NULL; free_count == model every cycle
- free NULL -> ignored, cnt_bad_free += 1
- params SLOT_W = 10 and SLOT_W = 3 (7 usable slots: exhausted all the time)
- ALL PASS / FAIL; add to run_tests.sh
```

---

## Part B: `order_store`

**Job:** one node per resident order, indexed by slot. The node holds what the ITCH messages **don't
repeat**: E/C/X/D/U carry only the order ref, so the side, price and remaining shares must be stored here.
The `prev`/`next` pointers chain the orders of one price level in time order (decision 0.3: doubly
linked, so removing a middle order costs O(1) and no list walk).

### B1. Node
| Field | Width | Why it is needed |
|---|---|---|
| `side` | 1 | picks the bid or ask `level_book` for E/C/X/D/U |
| `price` | 32 | finds the level for E/C/X/D/U |
| `qty` | 32 | remaining shares: E/C/X reduce it, at 0 the order leaves |
| `prev` | `SLOT_W` | older neighbour at the same level (NULL = head) |
| `next` | `SLOT_W` | newer neighbour (NULL = tail) |

Not stored: `ref` (it is in `order_map`), `seq` (list order **is** time order), `locate` (filtered before
the book). Each dropped field is a talking point (architecture §7).

### B2. Design: three memories, split by write pattern
Look at which words each operation **writes**:

| Engine op | Writes |
|---|---|
| ADD at a level with tail `t` | node[slot] = {side, price, qty, prev = t, next = NULL}, and **node[t].next = slot** |
| partial E/C/X | node[slot].qty |
| remove (D, full E, U-old) | **node[prev].next = next** and **node[next].prev = prev** |

The neighbour writes touch only one pointer of a *different* node. With one BRAM holding whole nodes, every
one of them is a read-modify-write (read the neighbour, change one field, write it back): 2 extra
cycles and a new hazard. Split the node into three memories instead, each a `bram_sdp` with its own
write port:

```
data_mem[slot] = {side, price, qty}    (65 bits)
prev_mem[slot] = prev                  (SLOT_W)
next_mem[slot] = next                  (SLOT_W)
```
- **Remove** = `next_mem[prev] <= next` and `prev_mem[next] <= prev`: different memories → **1 cycle**.
- **ADD** = `data_mem[slot]`, `prev_mem[slot]` and `next_mem[slot] = NULL` in one cycle, then
  `next_mem[t] = slot` in a second cycle (`next_mem` gets two writes). That is `level_book` question 4:
  2 cycles. (Question 4 below asks whether you can get it to 1.)
- **Read**: all three memories read the same `rd_slot` in the same cycle → the whole node arrives 1 cycle
  later, as if it were one memory.

Cost **[estimate]**: data 1024×65 → 4 EBR (DP16KD at 1024×18), prev 1 EBR, next 1 EBR = **6 EBR** vs 5 for
one packed 85-bit memory. One EBR buys 1-cycle removes. Check with `rtl/synth_check.sh` (count `DP16KD`).

### B3. Interface
| Port | Dir | Meaning |
|---|---|---|
| `clk`, `rst` | in | `rst` only resets `rd_valid` (BRAM contents are not cleared, see question 3) |
| `rd_en`, `rd_slot` | in | read a node |
| `rd_valid`, `rd_side`, `rd_price`, `rd_qty`, `rd_prev`, `rd_next` | out | 1 cycle after `rd_en` |
| `data_we`, `data_slot`, `data_side`, `data_price`, `data_qty` | in | write `{side, price, qty}` |
| `prev_we`, `prev_slot`, `prev_val` | in | write one `prev` pointer |
| `next_we`, `next_slot`, `next_val` | in | write one `next` pointer |

Parameter: `SLOT_W = 10`. All three memories use `RDW_MODE = "NEW"`: a read in the same cycle as a write
to the same slot returns the new value (the forwarding you already built and tested in `bram_sdp`).

### B4. Pseudocode (thin wrapper: 3 instances + wiring)
```
module order_store #(parameter SLOT_W = 10) (...ports B3...)

bram_sdp #(.DATA_W(65), .DEPTH(2**SLOT_W), .RDW_MODE("NEW")) u_data (
    .clk, .rst,
    .we(data_we), .wr_addr(data_slot), .wr_data({data_side, data_price, data_qty}),
    .re(rd_en),   .rd_addr(rd_slot),   .rd_data(data_q), .rd_valid(rd_valid))

bram_sdp #(.DATA_W(SLOT_W), .DEPTH(2**SLOT_W), .RDW_MODE("NEW")) u_prev (
    .we(prev_we), .wr_addr(prev_slot), .wr_data(prev_val),
    .re(rd_en),   .rd_addr(rd_slot),   .rd_data(rd_prev), .rd_valid())     # rd_valid of u_data is enough

bram_sdp ... u_next (same shape with next_we / next_slot / next_val -> rd_next)

assign {rd_side, rd_price, rd_qty} = data_q       # 1 + 32 + 32 = 65 bits, MSB first
```
That is the whole module. The difficulty is not in `order_store` but in **how `book_engine` sequences
it**. Those sequences, written down now so the TB can test them:

```
ADD(slot, side, price, qty, t = level_book.resp_prev_tail):
    cycle 1: data_we  {side, price, qty} @ slot
             prev_we  t    @ slot
             next_we  NULL @ slot
    cycle 2: if t != NULL: next_we slot @ t

REMOVE(slot) using the node n read earlier (n.prev, n.next):
    cycle 1: if n.prev != NULL: next_we n.next @ n.prev
             if n.next != NULL: prev_we n.prev @ n.next

PARTIAL(slot, new_qty) using the node n read earlier:
    cycle 1: data_we {n.side, n.price, new_qty} @ slot
```

### B5. Testbench `rtl/sim/book/order_store_tb.v`
```
model:   side/price/qty/prev/next arrays in the TB, updated with the same write rules
port test (random, 50k cycles):
    random data_we / prev_we / next_we / rd_en each cycle, all to random slots, sometimes the SAME slot
    as the read in the same cycle -> rd_* 1 cycle later must equal the model AFTER that cycle's writes
    (RDW "NEW"); rd_valid exactly 1 cycle after rd_en
list test (the real use):
    keep 4 lists in the TB model (one per "level"); random ADD at a tail / REMOVE of a random member,
    driven with the B4 sequences; after every op walk each list from head via rd_next and back from
    tail via rd_prev: same members, same order as the model, prev/next mirror each other
directed: remove head, middle, tail, the only node; ADD to an empty list (t = NULL: no cycle 2 write)
params:  SLOT_W = 10 and SLOT_W = 4
ALL PASS / FAIL; add both TBs to run_tests.sh
```

---

## Questions to answer first
1. `free_list`: why a prefetch register instead of popping the FIFO when the engine asks? What would the
   engine's ADD sequence look like without it?
2. A **double free** (the engine frees slot 7 twice) does not crash anything at once. What goes wrong
   later, and when? How much would a 1024-bit "in use" bitmap cost to detect it, and is that worth it?
3. `order_store` contents are not cleared on reset. Why is that safe? (Hint: which write always comes
   before the first read of a slot?) Does the TB see `x`, and is that a problem?
4. ADD needs two writes to `next_mem`. Find a way to make ADD 1 cycle. (Hints: do you ever **read**
   the `next` of a tail node? Or: who could write `next_mem[slot] = NULL` at a different time?) What
   invariant would you lose, and what would the TB then have to check instead?
5. Message n removes slot 7 (writes `next_mem[3] = 9`) while message n+1, one cycle later, reads slot 3.
   With `RDW_MODE = "NEW"`, is that safe? Now let n+1 read slot 3 one cycle **before** n's write lands.
   This is the `order_book.md` §5 hazard. Which module must handle it, `order_store` or `book_engine`?
