# Spec + pseudocode: `itch_parser` (rtl/src/itch/itch_parser.v) — owner writes RTL + TB

Milestone **M4** (first module of the portable core, `core_clk` domain). Board-independent.
Rehearsed by `byte_frame_parser` (M0); field offsets verified against `docs/reference/itch-5.0-spec.pdf`
(see `docs/specs/codec.md` table, `docs/diagrams/itch.md` §1).

**Job:** turn a byte stream of ITCH messages (one message per `sop..eop`, already split by
`moldudp64_rx` or by `replay_bram`) into one **decoded record per message** for `book_engine`. Parse
**cut-through**: every field is captured while its bytes stream past, so the record is complete one cycle
after the last byte. Count everything that is skipped or rejected. Never stall the input.

---

## 1. Interfaces

### Input: `byte_stream` (architecture §2), one ITCH message per packet
| Port | Meaning |
|---|---|
| `in_data[7:0]`, `in_valid` | one byte per cycle when `in_valid`; `in_valid` may drop **inside** a message (async FIFO output is bursty) |
| `in_sop` | with the first byte = the ITCH type char |
| `in_eop` | with the last byte of the message |
| `in_err` | with `in_eop`: the frame this message came from is bad, discard it |
| `ts_now[TS_W-1:0]` | free-running `ts_counter`, sampled at `sop` = "first byte in" timestamp |

No `in_ready`: a wire can't wait. The parser must sustain 1 byte/cycle forever, and it can.

### Output: msg record (one-cycle pulse into `msg_fifo`)
| Port | Width | Filled for | Meaning |
|---|---|---|---|
| `out_valid` | 1 | all | 1-cycle write strobe |
| `out_ready` | 1 (in) | | `!msg_fifo.full`; if low when a record completes, it is dropped and counted |
| `out_kind` | 3 | all | `ADD=0` (A,F), `EXEC=1` (E,C), `CANCEL=2` (X), `DELETE=3` (D), `REPLACE=4` (U) |
| `out_type` | 8 | all | raw type char (debug, dumps) |
| `out_locate` | 16 | all | stock locate (`symbol_filter` uses it) |
| `out_ts` | 48 | all | ITCH timestamp, ns since midnight |
| `out_ref` | 64 | all | order ref (U: **old** ref) |
| `out_new_ref` | 64 | U | new ref |
| `out_side` | 1 | A, F | 0 = B (buy), 1 = S (sell) |
| `out_shares` | 32 | A F E C X U | shares (E/C: executed, X: cancelled, U: new total) |
| `out_price` | 32 | A F U | book price (C's execution price is **not** a book field: not captured) |
| `out_ts_in` | TS_W | all | `ts_now` at this message's `sop` |
| fields a type doesn't carry | | | **0** (deterministic records diff cleanly against Python) |

Counters (saturating, `CNT_W`): `cnt_msg` (emitted), `cnt_other` (types outside the subset, skipped),
`cnt_len` (known type, wrong length), `cnt_side` (A/F side not 'B'/'S'), `cnt_err` (dropped because of
`in_err`), `cnt_ovf` (dropped because `out_ready` low).

Parameters: `TS_W = 32`, `CNT_W = 16`.

---

## 2. Field map (byte index `i` within the message, 0 = type)

| Field | A, F | E, C | X | D | U |
|---|---|---|---|---|---|
| locate | 1–2 | 1–2 | 1–2 | 1–2 | 1–2 |
| ts | 5–10 | 5–10 | 5–10 | 5–10 | 5–10 |
| ref | 11–18 | 11–18 | 11–18 | 11–18 | 11–18 (old) |
| side | 19 | | | | |
| shares | 20–23 | 19–22 | 19–22 | | 27–30 |
| new_ref | | | | | 19–26 |
| price | 32–35 | | | | 31–34 |
| length | 36 / 40 | 31 / 36 | 23 | 19 | 35 |

Everything else (tracking 3–4, stock, attribution, match, printable, C's exec price) is skipped by not
capturing it. All ints are big-endian, so every field is a **shift register**: on each of its bytes,
`field <= {field[W-8-1:0], byte}`. After its last byte it holds the value. No byte-lane muxes needed.

---

## 3. Pseudocode

### 3a. Registers
```
reg        in_msg            # inside a message (saw sop, no eop yet)
reg [5:0]  idx               # index of the NEXT byte (saturates at 63)
reg [7:0]  type_r
reg [TS_W-1:0] ts_in_r
reg        side_bad
reg [15:0] locate;  reg [47:0] ts;  reg [63:0] ref, new_ref;  reg side;  reg [31:0] shares, price
output regs: out_* and cnt_*
```

### 3b. Combinational: which field does THIS byte belong to?
```
t   = in_sop ? in_data : type_r          # type of the message this byte belongs to
i   = in_sop ? 0       : idx             # its index
LEN(t)  = A:36 F:40 E:31 C:36 X:23 D:19 U:35 else 0
known   = LEN(t) != 0
is_AF = t in {A,F};  is_ECX = t in {E,C,X};  is_U = t == U

sel_locate  = i in 1..2
sel_ts      = i in 5..10
sel_ref     = i in 11..18
sel_side    = is_AF  and i == 19
sel_shares  = (is_AF and i in 20..23) or (is_ECX and i in 19..22) or (is_U and i in 27..30)
sel_new_ref = is_U   and i in 19..26
sel_price   = (is_AF and i in 32..35) or (is_U and i in 31..34)

# next value of every field register (what it holds after this byte)
base_X  = in_sop ? 0 : X                                  # sop clears all fields
nxt_X   = sel_X ? {base_X[W-9:0], in_data} : base_X       # for X in locate, ts, ref, shares, new_ref, price
nxt_side     = sel_side ? (in_data == "S") : (in_sop ? 0 : side)
nxt_side_bad = sel_side ? !(in_data == "B" or in_data == "S") : (in_sop ? 0 : side_bad)
```
Why `nxt_*` and not just the registers: the last byte of a message can be a field byte (price is the last
4 bytes of A). The output must include it **in the same edge** that captures it, so the output registers load
`nxt_*`, not the old registers.

### 3c. Clocked
```
always @(posedge clk):
    out_valid <= 0
    if rst:
        in_msg <= 0; idx <= 0; all cnt_* <= 0
    elif in_valid and (in_sop or in_msg):                 # bytes outside a message are ignored
        if in_sop:
            if in_msg: inc(cnt_len)                       # previous message never got its eop
            type_r  <= in_data
            ts_in_r <= ts_now
            idx     <= 1
        else:
            idx <= (idx == 63) ? 63 : idx + 1
        locate <= nxt_locate; ts <= nxt_ts; ref <= nxt_ref; new_ref <= nxt_new_ref
        shares <= nxt_shares; price <= nxt_price; side <= nxt_side; side_bad <= nxt_side_bad
        in_msg <= 1

        if in_eop:                                        # message complete: decide now
            in_msg <= 0
            if   !known:               inc(cnt_other)     # not an error: just not ours
            elif in_err:               inc(cnt_err)
            elif i != LEN(t) - 1:      inc(cnt_len)       # too short or too long
            elif nxt_side_bad:         inc(cnt_side)
            elif !out_ready:           inc(cnt_ovf)
            else:
                out_valid <= 1
                out_kind <= KIND(t); out_type <= t
                out_locate <= nxt_locate; out_ts <= nxt_ts; out_ref <= nxt_ref
                out_new_ref <= nxt_new_ref; out_side <= nxt_side
                out_shares <= nxt_shares; out_price <= nxt_price
                out_ts_in <= in_sop ? ts_now : ts_in_r
                inc(cnt_msg)
```
Points to notice:
- **sop + eop on the same byte** (1-byte message) works through the same path: `i = 0`, so it is a length
  error for a known type, or `cnt_other` for an unknown one.
- **Back-to-back:** `sop` of the next message can come the cycle after `eop`. Nothing in 3c needs a gap.
- **Stall:** `in_valid = 0` changes nothing, `idx` holds, fields hold.
- **Latency:** last byte in → `out_valid` = 1 cycle. First byte in → `out_valid` = LEN cycles at full rate.
  Both are measured by the TB, not asserted.

---

## 4. Test vectors: `python/tools/parser_vectors.py` (owner writes)
```
FROM itch.codec IMPORT encode, LENGTHS
FROM gen.stimulus IMPORT generate, directed

items = []                                   # (bytes, err_flag, expected_record or None, counter)
for m in [m for m, _ in directed()] + generate(3000, seed=S):  items.append good(encode(m))
add "other" messages: type char in "SRHYLVWKJhPQBINO", random body of random length 1..60   -> cnt_other
add length errors:    a good message with the last byte cut, and one with one extra byte       -> cnt_len
add bad side:         an A with byte 19 = 'X'                                                    -> cnt_side
add in_err:           a good message sent with err on its eop                                    -> cnt_err
add missing eop:      half of an A, then directly a new sop (the half one counts cnt_len)
add 1-byte messages:  "A" alone (cnt_len), "S" alone (cnt_other)
shuffle (seeded)

expected record for a good message m (from the codec, NOT from a second parser):
    kind, type, locate, ts, ref (U: old_ref), new_ref (U else 0), side (A/F: S->1, else 0),
    shares (A,F,E,C,X,U else 0), price (A,F,U else 0)

WRITE build/sim/parser_in.hex     11-bit words, one per byte: {sop, eop, err, data} (the TB adds the gaps)
      build/sim/parser_exp.hex    one line per record, fixed-width hex: kind type locate ts ref new_ref side shares price
      build/sim/parser_cnt.hex    6 words: msg other len side err ovf
```

## 5. Testbench: `rtl/sim/itch/itch_parser_tb.v`
```
- $readmemh parser_in.hex; drive one word per cycle, with in_valid dropped randomly 30% of cycles
  (stall test) in phase 1, and 0% in phase 2 (back-to-back, 1 byte/cycle)
- ts_now = cycle counter; TB remembers the cycle each sop was ACCEPTED -> expected out_ts_in
- on out_valid: compare the whole record with the next parser_exp line; FAIL on mismatch
- out_ready: 1 in phases 1-2; phase 3 drops it randomly -> TB counts expected cnt_ovf itself
  (a record is expected only if out_ready was 1 in its eop cycle)
- end: no records left, counters == parser_cnt.hex (+ the TB's own cnt_ovf)
- measure: eop cycle -> out_valid cycle (must be 1); sop -> out_valid at full rate (must be LEN)
- reset in the middle of a message; next message clean
- ALL PASS / FAIL (run_tests.sh contract); add to run_tests.sh with CNT_W=16 and CNT_W=3
```

## 6. Questions to answer first
1. Why do the output registers load `nxt_price` and not `price`? Draw the last 2 cycles of an `A`.
2. Why clear every field at `sop`? What would a `D` record contain otherwise, and why would that break
   the diff against the Python oracle even though the book ignores those fields?
3. `in_err` arrives with the **last** message of a bad frame. The earlier messages of that frame were
   already emitted. Where in the pipeline should that be fixed (parser, Mold layer, engine), and what does it
   cost in latency? (Same question as `ethernet.md` §3, now with a concrete answer needed before M4.)
4. Throughput: the smallest message (`D`) is 19 bytes + 2 length bytes on the wire. How many cycles does
   `book_engine` get per message, and what does `msg_fifo` absorb?
5. Which fields could you drop from the record (and from BRAM later) without losing anything the book
   needs? (`ts`? `type`? `locate` after filtering?)
