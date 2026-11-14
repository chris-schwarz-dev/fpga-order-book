# Spec + pseudocode: `eth_mac_rx` + `crc32_byte` (rtl/src/eth/) — owner writes RTL + TBs

Milestone **M3** (hello-wire spike, first RTL that sees real frames) and reused unchanged in **M7**.
Board-independent: it sits *after* the PHY adapter (`rgmii_rx_phy`), so it can be fully built and verified
in simulation before the board's PHY/pinout questions are answered.
Diagram context: `docs/diagrams/ethernet.md` §3 (cut-through + late FCS), §4 (CRC-32).

**Job:** take one byte per clock from the PHY adapter, strip preamble + SFD, pass the frame bytes on
**cut-through** (do not buffer the frame), strip the 4 FCS bytes, check the FCS, and report the verdict on
the last byte (`eop` + `err`). Count every kind of bad frame. Never stall: a wire cannot wait.

Assumptions (write them in the module header):
- 1 Gb/s: one byte per `rx_clk` cycle at 125 MHz, `rx_dv` stays high for the whole frame with no gaps
  (GMII rule; `rgmii_rx_phy` must guarantee it). 10/100 Mb/s is out of scope; say so.
- Reset: synchronous, active-high `rst` (same as `rtl/src/prim/`).

---

## 1. Interfaces

### `crc32_byte` (combinational, no clock)
| Port | Dir | Meaning |
|---|---|---|
| `crc_in[31:0]` | in | CRC register before this byte |
| `data[7:0]` | in | the byte |
| `crc_out[31:0]` | out | CRC register after this byte |

### `eth_mac_rx`
| Port | Dir | Meaning |
|---|---|---|
| `clk`, `rst` | in | `rx_clk` domain |
| `rx_data[7:0]`, `rx_dv`, `rx_er` | in | from the PHY adapter (GMII-style) |
| `out_data[7:0]`, `out_valid` | out | frame bytes from dst MAC up to the last byte before the FCS |
| `out_sop` | out | with the first byte (the first byte of the dst MAC) |
| `out_eop` | out | with the last byte before the FCS |
| `out_err` | out | valid only together with `out_eop`: 1 = discard this frame |
| `cnt_ok`, `cnt_crc`, `cnt_runt`, `cnt_long`, `cnt_rxer`, `cnt_pre` `[CNT_W-1:0]` | out | saturating counters |

Parameters: `MIN_FRAME = 64` (dst MAC .. FCS inclusive), `MAX_FRAME = 1518`, `CNT_W = 16`.

---

## 2. `crc32_byte` pseudocode
Exactly `crc32_eth` from `python/net/frames.py`, but only the inner loop, and without the init or the final XOR:
```
always @* :
    c = crc_in XOR {24'b0, data}
    for i = 0..7:                      # unrolled by synthesis -> XOR tree, no loop in hardware
        if c[0]: c = (c >> 1) XOR 32'hEDB88320
        else:    c = c >> 1
    crc_out = c
```
The init (`32'hFFFFFFFF`) and the check live in `eth_mac_rx`. That way the same `crc32_byte` can be reused in `eth_mac_tx`.

**The residue trick** (measured, 2026-11-14, with `crc32_eth` on random frames of 0/1/46/60/1500 bytes):
run the CRC register from `FFFFFFFF` over the **whole frame including its 4 FCS bytes**. For a correct frame
the register always ends at **`32'hDEBB20E3`** (`zlib.crc32` of the same bytes gives `0x2144DF1C`, which is the
same number XORed with `FFFFFFFF`). So the receiver never has to know *which* bytes were the FCS. It just checks
one constant at the end. Question 2 asks you to explain why this works.

---

## 3. `eth_mac_rx` design

### 3a. The delay line: why the output lags 5 bytes
The MAC only learns that a frame ended when `rx_dv` goes low, which is **one cycle after** the last FCS byte.
At that moment the last 4 bytes it saw were the FCS, and they must not be forwarded. So every byte is held
back in a 5-deep shift register `sr[0..4]` (`sr[0]` = newest) and leaves from `sr[4]`.

Frame of N data bytes `d0..d(N-1)` followed by the FCS bytes `f0..f3`:
```
cycle        rx_dv rx_data  | sr[0] sr[1] sr[2] sr[3] sr[4] (before shift) | output this cycle
k            1     d0       |  -     -     -     -     -                   | -
k+1          1     d1       |  d0    -     -     -     -                   | -
...
k+5          1     d5       |  d4    d3    d2    d1    d0                  | d0  (sop)
...
k+N+3        1     f3       |  f2    f1    f0    d(N-1) d(N-2)            | d(N-2)
k+N+4        0     xx       |  f3    f2    f1    f0    d(N-1)             | d(N-1)  (eop, err = CRC verdict)
```
In cycle `k+N+4` the CRC register has already absorbed `f3` (it updated when `f3` arrived), so the verdict is
ready in the same cycle as the last data byte. **Depth 5 = 4 FCS bytes + 1 cycle to see `rx_dv` fall.**
Latency added by the MAC: 5 cycles (+1 for the output register). Measure it in the TB, don't trust this table.

### 3b. State and registers
```
localparam IDLE, PRE, DATA, DROP
reg [1:0]  state
reg [7:0]  sr [0:4]
reg [2:0]  fill          # how many valid bytes sit in sr (saturates at 5)
reg [31:0] crc
reg [10:0] len           # bytes seen since SFD (dst MAC .. FCS), saturates at 2047
reg        sent_sop      # did we already emit the first byte of this frame?
reg        er_seen       # rx_er went high somewhere in this frame
output regs: out_data, out_valid, out_sop, out_eop, out_err, cnt_*
```

### 3c. Clocked behaviour (one `always @(posedge clk)`)
```
DEFAULTS every cycle: out_valid <= 0; out_sop <= 0; out_eop <= 0; out_err <= 0

IF rst:
    state <= IDLE; fill <= 0; sent_sop <= 0; all cnt_* <= 0
ELSE CASE state:

  IDLE:
    IF rx_dv:
        IF rx_data == 8'h55:      state <= PRE
        ELIF rx_data == 8'hD5:    start_frame()           # PHY ate the whole preamble: still accept
        ELSE:                     state <= DROP; inc(cnt_pre)

  PRE:
    IF NOT rx_dv:                 state <= IDLE           # frame died in the preamble: nothing emitted
    ELIF rx_data == 8'h55:        stay
    ELIF rx_data == 8'hD5:        start_frame()
    ELSE:                         state <= DROP; inc(cnt_pre)

  DATA:
    IF rx_dv:                                             # one more frame byte
        crc     <= crc32_byte(crc, rx_data)
        len     <= sat_inc(len)
        er_seen <= er_seen OR rx_er
        IF fill == 5:                                     # sr[4] is a real data byte: emit it
            out_data  <= sr[4]
            out_valid <= 1
            out_sop   <= NOT sent_sop
            sent_sop  <= 1
        shift: sr[4]<=sr[3]; sr[3]<=sr[2]; sr[2]<=sr[1]; sr[1]<=sr[0]; sr[0]<=rx_data
        fill <= min(fill + 1, 5)
    ELSE:                                                 # rx_dv fell: frame over, decide NOW
        bad_crc  = (crc != 32'hDEBB20E3)
        runt     = (len < MIN_FRAME)
        too_long = (len > MAX_FRAME)
        bad      = bad_crc OR runt OR too_long OR er_seen
        IF fill == 5:                                     # frame had >= 1 data byte: emit the last one
            out_data <= sr[4]; out_valid <= 1
            out_sop  <= NOT sent_sop                      # sop+eop together = 1-byte frame (always a runt)
            out_eop  <= 1
            out_err  <= bad
        # else: < 5 bytes after SFD -> nothing was ever emitted, so no eop either; just count
        count ONE reason (priority, so each bad frame increments exactly one counter):
            er_seen -> cnt_rxer;  ELIF runt -> cnt_runt;  ELIF too_long -> cnt_long;
            ELIF bad_crc -> cnt_crc;  ELSE cnt_ok
        state <= IDLE

  DROP:                                                   # bad preamble: ignore until the line idles
    IF NOT rx_dv: state <= IDLE

FUNCTION start_frame():   state <= DATA; crc <= 32'hFFFFFFFF; len <= 0; fill <= 0;
                          sent_sop <= 0; er_seen <= 0
FUNCTION inc(c):          c <= (c == all ones) ? c : c + 1        # saturating
```
Notes on the pseudocode:
- Every bad frame that emitted bytes ends with `eop` + `err=1`. Downstream (`eth_udp_rx`) already
  forwarded those bytes and **must** use the `err` to roll back or discard (see `ethernet.md` §3).
- A frame needs **≥ 1 idle cycle** between `rx_dv` low and the next preamble. Real Ethernet guarantees
  12, but test with 1.
- `fill` exists because the first 5 bytes of every frame must not emit the stale contents of `sr` left over from
  the previous frame. That is exactly the "incomplete reset" kind of bug the TB should catch.
- The priority order of the counters is a choice. Write down why you picked yours.

---

## 4. Test vectors from Python: `python/tools/mac_vectors.py` (owner writes)
The TB must not decide what is correct by itself. Python builds the stimulus **and** the expected output,
using `net/frames.py` (already tested against `zlib`).

```
PREAMBLE = bytes([0x55]*7 + [0xD5])

FUNCTION good_frame(n_msgs, seed): build_frame(cfg, "TEST", seq, msgs, with_fcs=True)   # >= 64 B
FUNCTION raw_frame(body):          body + crc32_eth(body).to_bytes(4,'little')          # any length

CASES = list of (name, line_bytes, rx_er_positions, idle_after):
    "min"          : PREAMBLE + raw_frame(60 bytes)                  -> ok, 60 bytes out
    "max"          : PREAMBLE + raw_frame(1514 bytes)                -> ok
    "itch"         : PREAMBLE + good_frame(3)                        -> ok
    "bad_fcs_data" : flip 1 bit in a data byte                       -> err, cnt_crc
    "bad_fcs_fcs"  : flip 1 bit in the FCS itself                    -> err, cnt_crc
    "runt"         : PREAMBLE + raw_frame(40 bytes)  (valid CRC)     -> err, cnt_runt
    "too_long"     : PREAMBLE + raw_frame(1515 bytes)                -> err, cnt_long
    "rx_er"        : good frame, rx_er=1 on byte 30                  -> err, cnt_rxer
    "bad_pre"      : 55 55 55 00 ...                                 -> nothing out, cnt_pre
    "short_pre"    : 55 D5 + frame                                   -> ok
    "no_pre"       : D5 + frame                                      -> ok
    "dies_in_pre"  : 55 55 55 then rx_dv low                         -> nothing, no counter
    "tiny_1".."tiny_6": SFD + 1..6 bytes                             -> the delay-line edge cases
    "b2b_ifg1"     : two good frames, 1 idle cycle between           -> both ok
    plus 200 random: random length 0..1600, random corruption, random idle 1..20

FUNCTION model(cases) -> (expected_out_words, expected_counters):
    # byte-level model of §3c (NOT cycle-level): same rules, written independently in Python
    for each case: find SFD, take bytes after it while rx_dv; len = count
        if len >= 5: emit body = bytes[0 : len-4]       # len-4 >= 1 bytes
                     words: first gets sop, last gets eop + err verdict (len==5: one word, sop+eop)
        if len <= 4: emit nothing (no sop, no eop), but still count it (runt)
        update exactly one counter by the same priority as the RTL

WRITE (all $readmemh-friendly, one hex word per line):
    build/sim/mac_in.hex   : 10-bit words {rx_dv, rx_er, rx_data}, idle cycles = 000
    build/sim/mac_exp.hex  : 11-bit words {sop, eop, err, data} for every out_valid cycle, in order
    build/sim/mac_cnt.hex  : 6 words: ok, crc, runt, long, rxer, pre
    build/sim/mac_n.txt    : number of words in each file (TB reads with $fscanf, or pass as -P params)
```
Check yourself: in the "tiny" cases, which `len` values emit nothing, which emit exactly one byte with
`sop` and `eop` together, and does your Python model agree with the table in §3a?

## 5. Testbenches
`rtl/sim/eth/crc32_byte_tb.v`
```
- vectors: Python writes (crc_in, data, crc_out) triples from the bit-serial reference, 1000 random
- also directed: run from FFFFFFFF over "123456789", final ~crc == 32'hCBF43926
- run frame+FCS through it: final register == 32'hDEBB20E3
- print ALL PASS / FAIL (run_tests.sh contract)
```
`rtl/sim/eth/eth_mac_rx_tb.v`
```
- $readmemh mac_in.hex -> drive {rx_dv, rx_er, rx_data} one word per clock
- on every out_valid: compare {out_sop, out_eop, out_err, out_data} with next mac_exp word; FAIL on mismatch
- protocol checks every cycle (independent of the vector file):
    out_err only when out_eop;  no out_valid between eop and next sop;
    out_sop never while inside a frame;  number of words seen == number expected at the end
- after the last input: compare all 6 counters with mac_cnt.hex
- measure: cycle the first post-SFD byte entered -> cycle out_sop seen; print min/max over all frames
- reset in the middle of a frame once (directed, in the TB): next frame must be clean
```
Add both to `rtl/sim/run_tests.sh` (`DIRS`, `FILES`, `ORDER`, and `PARAMS` for MIN/MAX_FRAME if you sweep them).

## 6. Questions to answer first
1. Why does the delay line need depth **5** and not 4? What would you have to change in the output
   protocol if you insisted on 4? (Hint: when would `eop` be emitted?)
2. Why does the CRC over "frame + its own FCS" always end at the same constant? (Think: what does
   appending the remainder do to a polynomial division?)
3. `out_err` arrives 5+ cycles after `eth_udp_rx` started acting on the header. List what `eth_udp_rx` and
   `moldudp64_rx` must undo or hold back when it is 1.
4. `crc32_byte` is 8 chained shift/XOR steps. After synthesis, roughly how deep is the logic (LUT levels)
   at 125 MHz? Don't guess: synthesize it alone with yosys (`synth_ecp5`) and read `stat`, then compare with
   nextpnr's timing report.
5. Why must the counters saturate instead of wrapping, and why one counter per bad frame instead of one
   per reason?
