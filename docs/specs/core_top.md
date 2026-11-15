# Spec + pseudocode: `core_top` + end-to-end test (M4 "done when") — owner writes RTL + TB + tools

Milestone **M4**. This closes M4: **hardware-sim book state == Python book state, per message**
(roadmap). `core_top` is the portable core that M5 (BRAM replay) and M7 (Ethernet) plug into.

| File | What |
|---|---|
| `rtl/src/top/core_top.v` | `itch_parser` → `symbol_filter` → `msg_fifo` → `book_engine` |
| `rtl/sim/top/core_tb.v` | feeds `core_in.hex`, writes `rtl_dump.txt` after every message |
| `python/tools/hexgen.py` | stimulus → `core_in.hex` + `oracle_dump.txt` (+ `replay.hex` for M5) |
| `python/tools/diff_dump.py` | compares `rtl_dump.txt` with `oracle_dump.txt`, reports the first difference |
| `python/tests/test_tools.py` | small tests for the two tools |

---

## 1. `core_top` skeleton (wiring + the symbol filter, no FSM)
```verilog
`timescale 1ns/1ps
module core_top #(
    parameter SLOT_W = 10, parameter N = 16, parameter B_W = 9, parameter WAYS = 4,
    parameter TS_W = 32,   parameter CNT_W = 16,
    parameter MSGQ_DEPTH = 16                      // msg_fifo depth (power of 2): size it, question 3
)(
    input  wire             clk,
    input  wire             rst,
    input  wire [TS_W-1:0]  ts_now,                // from ts_counter (M5); TB: cycle counter

    // byte_stream in: one ITCH message per sop..eop (from replay_bram, or async_fifo in M7)
    input  wire [7:0]       in_data,
    input  wire             in_valid,
    input  wire             in_sop,
    input  wire             in_eop,
    input  wire             in_err,

    // config
    input  wire             filter_en,             // 0 = every locate goes into the one book
    input  wire [15:0]      filter_locate,

    // results (straight from book_engine)
    output wire             done_valid,
    output wire [2:0]       done_kind,
    output wire [3:0]       done_result,
    output wire [TS_W-1:0]  done_ts_in,
    output wire [TS_W-1:0]  done_ts_out,
    output wire [4:0]       done_cycles,
    output wire             bid_vld,  output wire [31:0] bid_price,  output wire [32+SLOT_W-1:0] bid_agg,
    output wire             ask_vld,  output wire [31:0] ask_price,  output wire [32+SLOT_W-1:0] ask_agg,
    output wire [N*(4*SLOT_W+66)-1:0] bid_levels,
    output wire [N*(4*SLOT_W+66)-1:0] ask_levels,
    output wire             ready,
    output wire             degraded,

    // counters: parser + filter + fifo here; engine counters go out through the same pattern
    output wire [CNT_W-1:0] cnt_msg, cnt_other, cnt_len, cnt_side, cnt_err, cnt_ovf,
    output reg  [CNT_W-1:0] cnt_filtered,
    output reg  [$clog2(MSGQ_DEPTH):0] msgq_high_water     // max msg_fifo count seen: sizes the FIFO
    // + the 9 engine counters and max_cycles (copy the port list from book_engine)
);

    localparam MSG_W = 3 + 64 + 64 + 1 + 32 + 32 + TS_W;   // kind ref new_ref side shares price ts_in

    // ---- parser ----
    wire p_valid;  wire [2:0] p_kind;  wire [7:0] p_type;  wire [15:0] p_locate;  wire [47:0] p_ts;
    wire [63:0] p_ref, p_new_ref;  wire p_side;  wire [31:0] p_shares, p_price;  wire [TS_W-1:0] p_ts_in;
    wire q_full, q_empty, q_rd_valid;  wire [MSG_W-1:0] q_rd_data;  wire [$clog2(MSGQ_DEPTH):0] q_count;

    itch_parser #(.TS_W(TS_W), .CNT_W(CNT_W)) u_parser (
        .clk(clk), .rst(rst), .in_data(in_data), .in_valid(in_valid), .in_sop(in_sop), .in_eop(in_eop),
        .in_err(in_err), .ts_now(ts_now), .out_ready(!q_full),
        .out_valid(p_valid), .out_kind(p_kind), .out_type(p_type), .out_locate(p_locate), .out_ts(p_ts),
        .out_ref(p_ref), .out_new_ref(p_new_ref), .out_side(p_side), .out_shares(p_shares),
        .out_price(p_price), .out_ts_in(p_ts_in),
        .cnt_msg(cnt_msg), .cnt_other(cnt_other), .cnt_len(cnt_len), .cnt_side(cnt_side),
        .cnt_err(cnt_err), .cnt_ovf(cnt_ovf));

    // ---- symbol_filter: 2 lines, no module ----
    wire pass = !filter_en || (p_locate == filter_locate);
    wire q_wr = p_valid && pass;            // parser already dropped the record if q_full (cnt_ovf)

    // ---- msg_fifo ----
    wire q_pop;
    sync_fifo #(.DATA_W(MSG_W), .DEPTH(MSGQ_DEPTH)) u_msgq (
        .clk(clk), .rst(rst), .wr_en(q_wr),
        .wr_data({p_kind, p_ref, p_new_ref, p_side, p_shares, p_price, p_ts_in}),
        .rd_en(q_pop), .full(q_full), .rd_data(q_rd_data), .rd_valid(q_rd_valid),
        .empty(q_empty), .count(q_count));

    // ---- engine ----
    book_engine #(.SLOT_W(SLOT_W), .N(N), .B_W(B_W), .WAYS(WAYS), .TS_W(TS_W), .CNT_W(CNT_W)) u_engine (
        .clk(clk), .rst(rst), .ts_now(ts_now),
        .msg_empty(q_empty), .msg_pop(q_pop), .msg_valid(q_rd_valid),
        .msg_kind   (q_rd_data[MSG_W-1 -: 3]),
        .msg_ref    (q_rd_data[MSG_W-4 -: 64]),
        .msg_new_ref(q_rd_data[MSG_W-68 -: 64]),
        .msg_side   (q_rd_data[MSG_W-132]),
        .msg_shares (q_rd_data[MSG_W-133 -: 32]),
        .msg_price  (q_rd_data[MSG_W-165 -: 32]),
        .msg_ts_in  (q_rd_data[TS_W-1:0]),
        /* done_*, bid_*, ask_*, levels, ready, degraded, engine counters -> ports */ );

    always @(posedge clk):
        if rst: cnt_filtered <= 0; msgq_high_water <= 0
        else:
            if p_valid and !pass: inc(cnt_filtered)
            if q_count > msgq_high_water: msgq_high_water <= q_count
endmodule
```
Check the slice offsets yourself: write the packing order on paper (kind at the top, ts_in at the bottom)
and let the TB catch a wrong one. A wrong slice gives a book that is wrong in a very specific pattern
(e.g. every price is the shares).

---

## 2. Dump format (M1.5, written down here; the diff target)
The oracle's `Book.dump()` is the format. After **every message that reaches the engine**, one block:
```
# <msg index> <type char> <result code>
B <price> <agg_qty> <order count>        # bids, best (highest) first, at most DEPTH lines
S <price> <agg_qty> <order count>        # asks, best (lowest) first, at most DEPTH lines
```
All numbers are decimal. `DEPTH = 5` (oracle default) and `DEPTH <= N`. The result code is §2 of
`book_engine.md`. The oracle side derives it from which `book.errors[kind]` counter moved (`hexgen.py`).

---

## 3. `python/tools/hexgen.py`
```python
"""Stimulus -> files for core_tb (M4) and replay_bram (M5).
Usage (from python/): python -m tools.hexgen --n 3000 --seed 1 --depth 5 --out ../build/sim"""
from book.oracle import Book
from itch.codec import encode
from itch.replay import apply
from gen.stimulus import generate, directed

RESULT = {None: 0, 'unknown_ref': 1, 'dup_ref': 2, 'bad_add': 3, 'bad_qty': 4,
          'overfill': 5, 'overcancel': 6}

def stream_words(msgs) -> list[int]:
    """One 11-bit word per byte: {sop, eop, err, data}. sop on byte 0, eop on the last byte, err = 0."""
    for each m: b = encode(m); for i, byte in enumerate(b): word = (i == 0) << 10 | (i == len(b)-1) << 9 | byte

def oracle_blocks(msgs, depth) -> list[str]:
    book = Book(depth=depth, strict=False)
    for idx, m in enumerate(msgs):
        before = dict(book.errors)
        apply(book, m)
        kind = the key whose count went up (None if none)    # exactly one or none
        yield f"# {idx} {m.TYPE} {RESULT[kind]}\n" + book.dump() (+ "\n" if not empty)

def main(argv=None):
    args: --n, --seed, --depth, --out, --directed-only
    msgs = [m for m, _ in directed()] + generate(n, seed=seed, invalid=0.05)   # directed() yields (msg, ok) pairs
    write out/core_in.hex          one word per line, "%03x"
    write out/oracle_dump.txt      all blocks
    write out/replay.hex           M5: to_binaryfile(msgs) + two zero bytes (end marker), one "%02x" per line;
                                   must fit replay_bram DEPTH (16 KB ~ 500 messages: use --n 400 for M5)
    print counts per type and per result
```
Messages that the parser drops (other types, bad side) never reach the engine, so they get **no** block.
`generate()` only produces well-formed messages, so every message gets one. If you add malformed
ones, hexgen must skip their blocks.

## 4. `python/tools/diff_dump.py`
```python
def parse_blocks(path) -> list[tuple[header, list[line]]]
def main(argv=None):        # python -m tools.diff_dump rtl_dump.txt oracle_dump.txt
    a, b = parse_blocks(rtl), parse_blocks(oracle)
    for i, (x, y) in enumerate(zip(a, b)):
        if x != y: print block i of both, side by side, plus the 3 blocks before; exit 1
    if len(a) != len(b): print both counts; exit 1
    print(f"{len(a)} blocks identical"); exit 0
```
The 3 blocks before the first difference matter more than the difference itself. The bug is usually one
message earlier than where the book first looks wrong.

---

## 5. `rtl/sim/top/core_tb.v`
```
params: DEPTH = 5, HEX = "build/sim/core_in.hex", OUT = "build/sim/rtl_dump.txt"
$readmemh(HEX, words)  (size the array: count lines in hexgen and pass it as a +define or a param)
ts_now = cycle counter
wait for ready
phase 1: drive one word per cycle, in_valid dropped randomly 30 %   (stalls)
phase 2 (rerun with a plusarg): no gaps, 1 byte/cycle                 (full rate: the budget test)
on every done_valid:
    $fwrite(OUT, "# %0d %s %0d\n", idx, type char (from done_kind + a TB-side queue of the type chars), done_result)
    for k in 0..DEPTH-1: unpack bid_levels entry k; if vld: $fwrite("B %0d %0d %0d\n", price, agg, cnt)
    same for ask_levels with "S"
    idx += 1
    record done_ts_out - done_ts_in, done_cycles: min / max / mean per kind
end: idle 100 cycles; print latency table + msgq_high_water + all counters; cnt_ovf must be 0 in phase 2
then:  python -m tools.diff_dump build/sim/rtl_dump.txt build/sim/oracle_dump.txt   (run_tests.sh step)
```
To know the type char per block, keep a TB queue: push `in_data` at every `sop` of a **known** type
(the TB can call the same LEN table), pop at each `done_valid`.

## 6. What "done" means for M4 (put the numbers in `docs/roadmap.md`)
- `diff_dump`: identical for seeds 1..5 at 3000 messages each, with `degraded == 0`.
- Latency per message kind, first byte in → done (`done_ts_out - done_ts_in`), at full rate: min / max.
- Worst `done_cycles` vs the 21-cycle budget; `msgq_high_water` at full rate.
- One line on what happens with `N = 4` (`degraded` fires; where does the diff first differ, and why).

## 7. Questions
1. The parser drops a record when `msg_fifo` is full (`cnt_ovf`). Why is dropping better than stalling here,
   and what does a single dropped D do to the book from then on?
2. `ts_in` is taken at the first byte of the message, `ts_out` when the engine is done. Which parts of the real
   latency (wire → PHY → MAC → FIFO) does that number **not** include? Write the honest sentence for the README.
3. Size `MSGQ_DEPTH` from `msgq_high_water` at full rate with the worst message mix. Then think: what
   message mix would make it grow without bound?
4. `filter_en = 0` puts all symbols into one book. Why is that fine for our own stimulus and wrong for a
   real NASDAQ file?
