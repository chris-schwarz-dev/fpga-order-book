# Spec + pseudocode: `eth_udp_rx` (rtl/src/eth/eth_udp_rx.v) — owner writes RTL + TB

Milestone **M3** step 4 (first use on real frames) and **M7** (feeds `moldudp64_rx`). Board-independent,
`rx_clk` domain, sits right behind `eth_mac`. Python twin: `parse_frame()` in `python/net/frames.py`; its
error list is the checklist here.

| File | What |
|---|---|
| `rtl/src/eth/eth_udp_rx.v` | Ethernet II + IPv4 + UDP header check and filter; outputs the UDP payload |
| `rtl/sim/eth/eth_udp_rx_tb.v` | TB |
| `python/tools/udp_vectors.py` | frames from `net/frames.build_frame` + broken variants |

**Job:** cut-through. Every header check is finished **before** the first payload byte (byte 42), so a
frame is dropped before anything leaves the module, except the MAC's FCS verdict, which only comes with the
last byte and is passed on as `err`.

## 1. Byte map (frame as `eth_mac` outputs it: from dst MAC, FCS already removed)
| Bytes | Field | Check |
|---|---|---|
| 0–5 | dst MAC | `== MY_MAC` (or `PROMISC = 1`) else `cnt_not_mine` |
| 6–11 | src MAC | — |
| 12–13 | ethertype | `== 16'h0800` else `cnt_not_ip` |
| 14 | version / IHL | `== 8'h45` (no IP options) else `cnt_not_ip` |
| 16–17 | total length | keep: `ip_len` |
| 20–21 | flags / fragment offset | `MF == 0 && offset == 0` else `cnt_not_ip` (DF may be set) |
| 23 | protocol | `== 17` (UDP) else `cnt_not_ip` |
| 14–33 | the whole IPv4 header | one's-complement sum of the 10 words `== 16'hFFFF` else `cnt_csum` |
| 30–33 | dst IP | `== MY_IP` else `cnt_not_mine` |
| 36–37 | UDP dst port | `== MY_PORT` else `cnt_port` |
| 38–39 | UDP length | `== ip_len - 20` and `>= 8` else `cnt_len` |
| 40–41 | UDP checksum | ignored (the sender sends 0 = "not computed") |
| 42 … 42+`udp_len`−9 | payload | out. Bytes after it (Ethernet padding) are dropped |

Defaults match `python/send_data.py`: `MY_MAC = 48'h02_00_00_00_00_02`, `MY_IP = 32'hC0A80A02`
(192.168.10.2), `MY_PORT = 16'd6000`.

## 2. Skeleton
```verilog
`timescale 1ns/1ps
module eth_udp_rx #(
    parameter [47:0] MY_MAC  = 48'h02_00_00_00_00_02,
    parameter [31:0] MY_IP   = 32'hC0_A8_0A_02,
    parameter [15:0] MY_PORT = 16'd6000,
    parameter        PROMISC = 0,
    parameter        CNT_W   = 16
)(
    input  wire             clk,
    input  wire             rst,
    input  wire [7:0]       in_data,            // from eth_mac
    input  wire             in_valid,
    input  wire             in_sop,
    input  wire             in_eop,
    input  wire             in_err,
    output reg  [7:0]       out_data,           // UDP payload, 1 packet per sop..eop
    output reg              out_valid,
    output reg              out_sop,
    output reg              out_eop,
    output reg              out_err,
    output reg  [CNT_W-1:0] cnt_ok, cnt_not_mine, cnt_not_ip, cnt_csum, cnt_port, cnt_len, cnt_mac_err
);
    reg [10:0] idx;              // byte index inside the frame (max 1514)
    reg        in_frame;
    reg        drop;             // decided: this frame is not ours / broken
    reg [2:0]  why;              // which counter to bump at the end (first failing check wins)
    reg [7:0]  prev;             // previous byte: 16-bit fields = {prev, in_data} on the odd byte
    reg [16:0] csum;             // one's-complement accumulator (1 carry bit)
    reg [15:0] ip_len, udp_len;
    reg [10:0] pay_end;          // index of the last payload byte = 42 + udp_len - 9
    reg        held_vld;         // 1-byte hold register (see 2b)
    reg [7:0]  held;
    reg        held_first;

    wire [15:0] w16 = {prev, in_data};           // valid on odd idx
    wire [7:0]  b   = in_data;
    wire [10:0] i   = in_sop ? 11'd0 : idx;     // index of THIS byte
```

### 2a. Header checks (clocked, one per byte, no FSM: the index is the state)
```
always @(posedge clk):
    out_valid <= 0; out_sop <= 0; out_eop <= 0; out_err <= 0
    if rst: in_frame <= 0; held_vld <= 0; counters <= 0
    elif in_valid and (in_sop or in_frame):
        if in_sop: in_frame <= 1; drop <= 0; why <= NONE; csum <= 0; held_vld <= 0
        idx <= i + 1;  prev <= b

        fail(reason) = if (!drop) { drop <= 1; why <= reason }        # keep the FIRST reason
        case i:
            0..5:   if !PROMISC and b != MY_MAC[(5-i)*8 +: 8]: fail(NOT_MINE)
            13:     if w16 != 16'h0800: fail(NOT_IP)
            14:     if b != 8'h45: fail(NOT_IP)
            17:     ip_len <= w16
            21:     if w16[13] or w16[12:0] != 0: fail(NOT_IP)          # MF bit, fragment offset
            23:     if b != 17: fail(NOT_IP)
            30..33: if b != MY_IP[(33-i)*8 +: 8]: fail(NOT_MINE)
            37:     if w16 != MY_PORT: fail(PORT)
            39:     udp_len <= w16; pay_end <= 42 + w16 - 9 ... (11 bits: check the width)
                    if w16 != ip_len - 20 or w16 < 8: fail(LEN)
        on odd i in 15..33: csum = end-around add of w16 (sum[15:0] + sum[16])
        at i == 33: if final csum != 16'hFFFF: fail(CSUM)       # use the value INCLUDING this byte's word
```
The checksum check at byte 33 needs the sum **including** the word that ends at byte 33. Compute
`nxt_csum` combinationally (the `nxt_` pattern again) and compare that.

### 2b. Payload out, with a 1-byte hold register
The last payload byte must carry `eop` **and** the MAC's verdict, but the verdict comes with the MAC's
`in_eop`. In a Mold frame those are the same byte (no padding, frames ≥ 62 B). In a padded frame the
verdict comes later. A 1-byte hold register handles both:
```
        if !drop and i >= 42 and i <= pay_end:      # a payload byte
            if held_vld: out_valid <= 1; out_data <= held; out_sop <= held_first    # release the previous one
            held <= b; held_vld <= 1; held_first <= (i == 42)
        if in_eop:
            in_frame <= 0
            if !drop and idx_reached_pay_end:        # complete payload
                out_valid <= 1; out_data <= (the byte held, or b if it is the payload byte of this cycle)
                out_sop <= ...; out_eop <= 1; out_err <= in_err
                in_err ? inc(cnt_mac_err) : inc(cnt_ok)
            elif !drop:                              # frame ended inside the header or payload
                if a payload byte was already released: out_eop/out_err on the held byte
                inc(cnt_len)
            else: inc(counter for why)  (and inc(cnt_mac_err) if in_err, separately)
            held_vld <= 0
```
Work out the exact "this cycle's byte vs held byte" cases on paper (four cases: eop on a payload byte or on
a padding byte; held empty or full) before you write them. It's the subtle part. The cost is **1
cycle** (8 ns) of latency for every byte. Question 1 asks how to remove it.

## 3. `python/tools/udp_vectors.py`
```python
from net.frames import Endpoints, build_frame, build_eth, build_ipv4, build_udp, mac, ip4, inet_checksum
cfg = Endpoints(dst_mac=mac('02:00:00:00:00:02'), dst_ip=ip4('192.168.10.2'), dst_port=6000, ...)
good: build_frame(cfg, 'SESSION001', seq, [encoded ITCH msgs])  (1..20 msgs)  -> payload expected
bad (one per kind, expected counter in brackets):
    other dst MAC [not_mine], broadcast MAC [not_mine], ethertype 0x86DD [not_ip], IHL 6 [not_ip],
    MF set / offset != 0 [not_ip], protocol 6 [not_ip], checksum +1 [csum], other dst IP [not_mine],
    other port [port], UDP length != ip_len-20 [len], frame cut inside the payload [len],
    tiny payload (4 B) -> padded to 60 B: payload out WITHOUT the padding [ok],
    good frame with in_err on eop [mac_err: payload out, last byte err]
WRITE build/sim/udp_in.hex (11-bit {sop,eop,err,data}), udp_exp.hex (payload words), udp_cnt.hex
```
Rebuild the IPv4 checksum after every edit except the deliberate checksum error. Otherwise every
"bad" frame becomes a checksum test (the `fix_ip_checksum` lesson from `test_frames.py`).

## 4. TB `rtl/sim/eth/eth_udp_rx_tb.v`
```
drive udp_in.hex back-to-back (eth_mac never has gaps inside a frame: in_valid stays 1 within a frame),
inter-frame gap 12+ cycles (IFG) and also 1 cycle (stress)
compare out words with udp_exp.hex; counters with udp_cnt.hex
measure: in byte 42 -> its out_valid = 1 cycle (hold register) ; last byte -> eop = 1 cycle
then chain eth_mac -> eth_udp_rx with frames WITH FCS (eth_mac_tb's generator) as an integration test
```

## 5. Questions
1. The hold register costs 1 cycle per frame. When can you skip it (hint: Mold frames ≥ 62 B), and what
   would a non-Mold, padded frame then get wrong?
2. Why can every check be done before byte 42, and which one barely makes it?
3. Why ignore the UDP checksum? What would it cost to check it cut-through (where does its verdict arrive)?
4. `cnt_not_mine` will count on the board even with nothing but the sender running. Which frames does
   Windows send on its own?
