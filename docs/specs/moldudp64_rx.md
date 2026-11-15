# Spec + pseudocode: `moldudp64_rx` (rtl/src/itch/moldudp64_rx.v) — owner writes RTL + TB

Milestone **M4** (built and tested in sim) → used on the board in **M7** (behind `eth_udp_rx`).
Decision 0.2: ITCH arrives wrapped in MoldUDP64, as on the real NASDAQ feed.
Reference: `docs/reference/moldudp64-spec.pdf`, `python/net/mold.py`, `docs/diagrams/itch.md`.

| File | What |
|---|---|
| `rtl/src/itch/moldudp64_rx.v` | UDP payload → one ITCH message per `sop..eop`; sequence tracking |
| `rtl/sim/itch/moldudp64_rx_tb.v` | TB |
| `python/tools/mold_vectors.py` | vectors from `net/mold.encode_packet` |

---

## 1. What a packet looks like (one UDP payload)
```
byte 0..9    session   (10 ASCII)
byte 10..17  seq       (u64, big-endian) = sequence number of the FIRST message in this packet
byte 18..19  count     (u16) = number of messages;  0 = heartbeat,  0xFFFF = end of session
then count times:  len (u16, big-endian)  +  len bytes of ITCH message
```
Sequence numbers count **messages**, not packets. Next packet's seq should be `seq + count`.

## 2. Interface
| Port | Dir | Meaning |
|---|---|---|
| `clk`, `rst` | in | `rx_clk` domain (it sits before the async FIFO) |
| `in_data[7:0]`, `in_valid`, `in_sop`, `in_eop`, `in_err` | in | UDP payload, one packet per `sop..eop` (from `eth_udp_rx`) |
| `out_data[7:0]`, `out_valid`, `out_sop`, `out_eop`, `out_err` | out | one ITCH message per `sop..eop`, 1 cycle behind the input |
| `out_seq[63:0]` | out | sequence number of the message being output (stable from `sop` to `eop`) |
| `expected_seq[63:0]` | out | next sequence number we expect |
| `locked` | out | seen at least one packet (expected_seq is meaningful) |
| `cnt_pkt`, `cnt_hb`, `cnt_eos`, `cnt_gap`, `cnt_dup_pkt`, `cnt_session`, `cnt_trunc`, `cnt_trail`, `cnt_err_pkt` | out | saturating `CNT_W` |
| `cnt_lost[31:0]` | out | messages missing in gaps (sum of `seq - expected`), saturating |

Parameters: `CNT_W = 16`.

## 3. Skeleton
```verilog
`timescale 1ns/1ps
module moldudp64_rx #(
    parameter CNT_W = 16
)(
    input  wire             clk,
    input  wire             rst,
    input  wire [7:0]       in_data,
    input  wire             in_valid,
    input  wire             in_sop,
    input  wire             in_eop,
    input  wire             in_err,
    output reg  [7:0]       out_data,
    output reg              out_valid,
    output reg              out_sop,
    output reg              out_eop,
    output reg              out_err,
    output reg  [63:0]      out_seq,
    output reg  [63:0]      expected_seq,
    output reg              locked,
    output reg  [CNT_W-1:0] cnt_pkt, cnt_hb, cnt_eos, cnt_gap, cnt_dup_pkt,
    output reg  [CNT_W-1:0] cnt_session, cnt_trunc, cnt_trail, cnt_err_pkt,
    output reg  [31:0]      cnt_lost
);
    localparam [2:0] S_IDLE = 0, S_HDR = 1, S_LEN_HI = 2, S_LEN_LO = 3, S_MSG = 4, S_SKIP = 5;
    localparam [15:0] EOS = 16'hFFFF;

    reg [2:0]  state;
    reg [4:0]  hdr_idx;           // 0..19 inside the header
    reg [79:0] session, cur_session;    // cur = the one we are locked to
    reg [63:0] seq;                // shift register while the header streams in
    reg [15:0] count;              // shift register, then: messages left
    reg [15:0] len_left;           // bytes left in the current message
    reg [7:0]  len_hi;
    reg [63:0] msg_seq;            // seq of the next message to start
    reg        first;              // next S_MSG byte is the first of a message (-> out_sop)

    // combinational: the header is complete when byte 19 arrives. Use the nxt_ trick from itch_parser:
    wire [15:0] nxt_count = {count[7:0], in_data};      // valid on byte 19
    // (seq and session are complete one byte earlier: byte 17 / byte 9)
```

### 3a. Clocked
```
always @(posedge clk):
    out_valid <= 0; out_sop <= 0; out_eop <= 0; out_err <= 0
    if rst: state <= S_IDLE; locked <= 0; all counters <= 0
    elif in_valid:
        if in_sop:                                   # a new packet always restarts, whatever state we were in
            (if state was S_MSG: the previous packet ended without our eop -> handled by its in_eop below)
            state <= S_HDR; hdr_idx <= 1; session <= {session[71:0], in_data}; inc(cnt_pkt)
        else case state:

        S_HDR:
            hdr_idx <= hdr_idx + 1
            bytes 0..9  -> session <= {session[71:0], in_data}
            bytes 10..17 -> seq     <= {seq[55:0], in_data}
            bytes 18..19 -> count   <= {count[7:0], in_data}
            if hdr_idx == 19:                        # header complete: decide with nxt_count
                if nxt_count == EOS:  inc(cnt_eos); state <= S_SKIP
                else:
                    if !locked or session != cur_session:
                        if locked: inc(cnt_session)
                        locked <= 1; cur_session <= session; expected_seq <= seq + nxt_count
                        msg_seq <= seq; accept
                    elif seq == expected_seq:
                        expected_seq <= seq + nxt_count; msg_seq <= seq; accept
                    elif seq > expected_seq:          # gap: messages lost
                        inc(cnt_gap); cnt_lost += seq - expected_seq (saturating)
                        expected_seq <= seq + nxt_count; msg_seq <= seq; accept
                    else:                             # seq < expected: duplicate / old packet
                        inc(cnt_dup_pkt); state <= S_SKIP
                    accept: if nxt_count == 0: inc(cnt_hb); state <= S_SKIP
                            else: count <= nxt_count; state <= S_LEN_HI
        S_LEN_HI: len_hi <= in_data; state <= S_LEN_LO
        S_LEN_LO:
            len_left <= {len_hi, in_data}
            if {len_hi, in_data} == 0: inc(cnt_trunc); state <= S_SKIP     # zero-length message: malformed
            else state <= S_MSG; first <= 1
        S_MSG:                                      # cut-through: the byte goes out 1 cycle later
            out_valid <= 1; out_data <= in_data; out_sop <= first; first <= 0
            out_seq <= msg_seq (on sop)
            len_left <= len_left - 1
            if len_left == 1:                       # last byte of this message
                out_eop <= 1; msg_seq <= msg_seq + 1; count <= count - 1
                state <= (count == 1) ? S_SKIP : S_LEN_HI
        S_SKIP: (ignore bytes; any byte here after the last message is trailing -> inc(cnt_trail) once per packet)

        if in_eop:                                   # packet ends (also with the sop byte above)
            if state == S_MSG and len_left != 1:     # message cut short
                out_eop <= 1; out_err <= 1; inc(cnt_trunc)
            elif state in {S_HDR, S_LEN_HI, S_LEN_LO}: inc(cnt_trunc)
            elif state == S_MSG and len_left == 1:   # normal end: the bad-frame flag rides on this eop
                out_err <= in_err
            if in_err: inc(cnt_err_pkt)
            state <= S_IDLE
```
**`in_err` and earlier messages:** a packet with 10 messages and a bad FCS emits 9 good messages
before `err` arrives on the last byte. This module can't fix that, because it never holds a whole packet.
Decide it with `itch_parser` question 3. A direct cable has ~0 FCS errors, so for now: count
`cnt_err_pkt`, and treat any non-zero value on the board as "results invalid".

**Sequence numbers and correctness:** a gap means the book **is wrong** from then on (a missed D or E).
Real feed handlers then request a retransmission or rebuild from a snapshot. Here: count it, and make
`cnt_gap != 0` visible next to the latency numbers.

## 4. `python/tools/mold_vectors.py`
```python
from net.mold import encode_packet, END_SESSION
from gen.stimulus import generate
from itch.codec import encode

packets = []                                   # (payload bytes, err flag)
msgs = [encode(m) for m in generate(400, seed=S)]
seq = 1;  take messages in random groups of 1..12 -> packets, seq += len(group)
inject (seeded, record what is expected):
    heartbeat (count 0, seq = current)           -> cnt_hb
    gap: skip 5 messages (don't send them)       -> cnt_gap += 1, cnt_lost += 5, those 5 are NOT expected out
    duplicate: resend an old packet               -> cnt_dup_pkt, nothing out
    end of session (count 0xFFFF)                 -> cnt_eos
    truncated: a packet cut in the middle of a message -> that message out with eop+err, cnt_trunc
    trailing: 3 junk bytes after the last message -> cnt_trail
    err: a good packet with in_err on its last byte -> all its messages out, the last one with err, cnt_err_pkt
    new session name                              -> cnt_session, relock
WRITE build/sim/mold_in.hex    11-bit words {sop, eop, err, data}, one per payload byte
      build/sim/mold_exp.hex   expected OUTPUT words, same format, + one line per message with its seq
      build/sim/mold_cnt.hex   expected counters in port order
```

## 5. Testbench `rtl/sim/itch/moldudp64_rx_tb.v`
```
drive mold_in.hex with in_valid gaps (30 %) and without; gap between packets 0..5 cycles
compare every out_valid word with mold_exp.hex (data, sop, eop, err) and out_seq at each sop
latency: out = in + 1 cycle for every message byte (measure)
end: counters == mold_cnt.hex; expected_seq == last seq + count
reset mid-packet; next packet clean
ALL PASS / FAIL; run_tests.sh
```

## 6. Questions
1. Why is `seq` the number of the **first message** and not of the packet? What does that buy a
   receiver that missed one packet?
2. A packet with `seq < expected` but `seq + count > expected` (partial overlap) is dropped whole here.
   Which messages are lost, and how would you keep the new ones?
3. The header is 20 bytes: 20 cycles before the first ITCH byte. Is that latency? (Compare with when the
   message bytes arrive on the wire.)
4. Why does the module restart on every `in_sop`, even in the middle of a message?
