# Spec + pseudocode: `level_book` (rtl/src/book/level_book.v) — owner writes RTL + TB

Milestone **M4** (core). One instance per side: bids (`ASCENDING = 0`, best = highest) and asks
(`ASCENDING = 1`, best = lowest). Grows out of `sorted_insert` (M0): same parallel compare + shift, but
each entry now carries the level's data. Context: `docs/architecture.md` §6, `docs/diagrams/order_book.md` §2–4.

**Job:** keep the top `N` price levels of one side sorted in **registers**, so the best price is always
entry 0 and every operation finishes in **1 cycle**. Each level holds its aggregate quantity and the
head/tail slot of its order queue (the queue nodes live in `order_store` BRAM; `level_book` never touches
BRAM). `book_engine` sequences it together with `order_map` and `order_store`.

---

## 1. Entry
| Field | Width | Meaning |
|---|---|---|
| `vld` | 1 | entry in use (valid entries packed at the low indices, like `sorted_insert`) |
| `price` | 32 | ITCH Price(4) |
| `agg` | `AGG_W` = 32 + `SLOT_W` | sum of shares of all orders at this level (cannot overflow with 2^SLOT_W orders of 2^32 shares) |
| `head` | `SLOT_W` | first (oldest) order: executed first |
| `tail` | `SLOT_W` | last (newest) order: new adds link behind it |
| `cnt` | `SLOT_W`+1 | number of orders at this level |

`NULL = {SLOT_W{1'b1}}`: slot index 2^SLOT_W − 1 is reserved as "no order" and is **never handed out by
`free_list`**. So `free_list` holds 2^SLOT_W − 1 slots. Write that in `free_list`'s spec too.

Parameters: `N = 16`, `SLOT_W = 10`, `ASCENDING = 0`, `CNT_W = 16`.

---

## 2. Operations (one per cycle, result registered, latency 1)
| `op` | Inputs | What happens | Response |
|---|---|---|---|
| `ADD = 0` | price, qty, slot | level exists → `agg += qty`, `cnt += 1`, `tail = slot`. New → insert sorted with `head = tail = slot`, `agg = qty`, `cnt = 1` | `prev_tail` = old tail (NULL if new level): the engine links `node[prev_tail].next = slot` and `node[slot].prev = prev_tail` |
| `REDUCE = 1` | price, qty | partial execute/cancel: `agg -= qty`; order stays | `miss` if the level is not here |
| `REMOVE = 2` | price, qty, slot, prev, next | order leaves: `agg -= qty`, `cnt -= 1`; `head = next` if slot was head; `tail = prev` if slot was tail; if `cnt` becomes 0, remove the level (shift up) | `level_gone`, `miss` |

`prev`/`next` come from the node the engine already read from `order_store` (it needs them anyway to
unlink). Example: removing the middle order changes neither head nor tail, only `agg` and `cnt`.

Outputs every cycle: `best_vld`, `best_price`, `best_agg` (entry 0: top of book for `event_formatter`),
plus the flattened array `levels` for `book_dump` and the TB.

Response: `resp_valid`, `resp_op`, `resp_hit` (level existed), `resp_new` (ADD created a level),
`resp_prev_tail`, `resp_level_gone`, `resp_miss`, `resp_drop` (see §4), `resp_reject` (see §4).
Counters: `cnt_drop`, `cnt_reject`, `cnt_miss`, `cnt_underflow`; sticky flag `degraded`.

---

## 3. Pseudocode

### 3a. Combinational: compare the op's price with every entry in parallel
```
for k in 0..N-1 (parallel):
    eq[k]     = vld[k] && price[k] == op_price
    better[k] = vld[k] && (ASCENDING ? price[k] < op_price : price[k] > op_price)   # entry k ranks above op
hit   = OR(eq);   hit_k = index of the set bit (one-hot: prices are unique)
pos   = popcount(better)       # where a NEW level goes: after every entry that ranks above it
full  = vld[N-1]
```

### 3b. Next state per entry (each entry decides for itself, like `sorted_insert`)
```
ADD, hit:          entry[hit_k].agg += qty; .cnt += 1; .tail = slot                  (no shift)
ADD, !hit:
    if full and pos == N:                -> reject: price ranks below all N levels; nothing changes
    else (insert at pos, shift down):
        for k in 0..N-1:
            k <  pos: keep
            k == pos: {vld 1, op_price, agg qty, head slot, tail slot, cnt 1}
            k >  pos: take entry[k-1]
        if full: the old entry[N-1] falls off the end  -> resp_drop, cnt_drop += 1, degraded <= 1
REDUCE, hit:       entry[hit_k].agg -= qty          (if qty > agg: clamp to 0, cnt_underflow += 1)
REMOVE, hit:
    e = entry[hit_k]
    e.agg -= qty (clamp + count as above);  e.cnt -= 1
    if slot == e.head: e.head = next
    if slot == e.tail: e.tail = prev
    if e.cnt == 0 (after the decrement):          # level empty: remove it, shift up
        for k in 0..N-1:
            k <  hit_k: keep
            k >= hit_k: take entry[k+1]   (entry[N-1] becomes invalid)
        resp_level_gone = 1
REDUCE/REMOVE, !hit: resp_miss, cnt_miss += 1, nothing changes
```

### 3c. Clocked
```
always @(posedge clk):
    resp_valid <= 0
    if rst: all vld <= 0; counters <= 0; degraded <= 0
    elif op_valid:
        entries <= next entries (3b)
        resp_valid <= 1; resp_* <= the flags above; resp_prev_tail <= hit ? entry[hit_k].tail : NULL
```
Because the levels are registers, op n+1 in the next cycle **always sees op n's result**. The BRAM
read-during-write hazard that `order_map` has to solve does not exist here. That is the reason the levels
are registers and not BRAM (sorted_insert question 3).

---

## 4. The open problem: what happens when a level falls off the end
With `N = 16`, a 17th better price pushes the worst level out. Its orders still exist in `order_store`
and `order_map`, but the book no longer knows that level's `agg`, `head` or `tail`. If better levels are
later removed, that price should come back into the top N, and **we can't rebuild it**: the book is wrong
from then on. Real feed handlers solve this with full depth (deeper levels in BRAM or DRAM). For M4:
- **Policy:** drop the worst level, count it (`cnt_drop`), set sticky `degraded`. Later operations on that
  price get `miss` (counted). The engine must still free the orders' slots and map entries on D/U/E, or
  the free list leaks.
- **Measure** with the Python oracle how many distinct live price levels a side reaches (M1.7 stats), and
  choose `N` so `degraded` never fires on the test data, with margin.
- Write the decision into `docs/architecture.md` §0. It is a real design trade-off to explain in
  interviews: "top-N in registers for 1-cycle best price, full depth would need a second tier".

---

## 5. Testbench: `rtl/sim/book/level_book_tb.v`
```
reference: SV model in the TB: array of levels kept sorted, same policy (drop worst, reject below)
           + a per-level queue of slots in the model, so REMOVE can be driven with CORRECT prev/next
driver:    pool of ~40 live orders over ~24 prices (> N, so drop/reject happen); random op mix
           ADD 45 % / REDUCE 20 % / REMOVE 35 %; slots from a model free list (never NULL)
check every cycle after an op: full array == model (vld, price, agg, head, tail, cnt),
           invariants: strictly sorted, packed, head/tail valid when cnt > 0, best == entry 0
directed:  remove head / middle / tail of a 3-order level; remove the last order (level gone);
           ADD to an existing level returns the old tail; new best price on both sides;
           full array + better price (drop) + worse price (reject); REDUCE to agg 0 (level stays!)
params:    ASCENDING 0 and 1; N = 4 (drops all the time) and N = 16
latency:   resp_valid exactly 1 cycle after op_valid; back-to-back ops on the same level
measure:   synthesise N = 8, 16, 32 (rtl/synth_check.sh): FFs, and fmax once LUT mapping works
```

## 6. Questions to answer first
1. Why does REDUCE to `agg = 0` keep the level, while REMOVE with `cnt = 0` deletes it? (Hint: an order with
   0 shares left: does ITCH send a D after it?)
2. `pos = popcount(better)`: why is that the insert position, and why can `hit` and `pos` be computed in
   parallel?
3. Where is the critical path at N = 32: the compare, the popcount, or the shift mux?
4. ADD returns `prev_tail` and the engine must write **two** nodes (new node, old tail's `next`). With
   one BRAM write port in `order_store`, that's 2 cycles. Is that acceptable against the 21-cycle
   budget, or do you want a second write port?
5. Bids and asks are two instances. What would a crossed book (best bid ≥ best ask) mean for a book
   builder that only copies the exchange's book, and should you detect it?
