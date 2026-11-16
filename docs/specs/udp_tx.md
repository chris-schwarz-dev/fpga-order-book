# Spec + pseudocode: M7 TX path, part 2 — `udp_tx` and `event_formatter` (owner writes RTL, Claude the TBs)

Sits in front of `eth_mac_tx` (`docs/specs/eth_tx.md`). Chain on port B:
`core/risk_gate events -> event_formatter (fixed-size record) -> udp_tx (Eth+IP+UDP headers) -> eth_mac_tx -> rgmii_tx_phy`

**Design choice that keeps the hardware small (flag it, change it here first):** every event is a **fixed-size
record** (`REC_LEN` bytes). Then the UDP/IP length fields are constants, and with `ident = 0` and DF set (legal for
unfragmented packets, RFC 6864) the **IPv4 header checksum is a constant too**: computed once at elaboration, no
checksum logic in the datapath. `python/net/frames.py` `build_ipv4(..., ident=0)` is the reference. A variable
length would force the whole payload to be buffered before the header can leave (length comes first on the wire).
UDP checksum = 0 (allowed over IPv4, same as `build_udp`).

## 1. `udp_tx`
```verilog
module udp_tx #(
    parameter [47:0] DST_MAC  = 48'h02_00_00_00_00_01,   // the PC (static ARP entry, see m3_hello_wire.md)
    parameter [47:0] SRC_MAC  = 48'h02_00_00_00_00_02,
    parameter [31:0] DST_IP   = 32'hC0_A8_0A_01,          // 192.168.10.1
    parameter [31:0] SRC_IP   = 32'hC0_A8_0A_02,
    parameter [15:0] SRC_PORT = 16'd6001,
    parameter [15:0] DST_PORT = 16'd6001,
    parameter        PAY_LEN  = 32                        // bytes per packet, fixed
)(
    input  wire       clk, rst,
    // payload in: exactly PAY_LEN bytes per packet, sop on the first, eop on the last
    input  wire [7:0] pay_data,
    input  wire       pay_valid, pay_sop, pay_eop,
    output wire       pay_ready,                          // low while headers go out
    // frame out -> eth_mac_tx (no preamble, no FCS)
    output reg  [7:0] out_data,
    output reg        out_valid, out_sop, out_eop,
    input  wire       out_ready,                          // eth_mac_tx.in_ready
    output reg  [15:0] cnt_pkts, cnt_err                  // err: payload length != PAY_LEN
);
    localparam IP_LEN  = 20 + 8 + PAY_LEN;
    localparam UDP_LEN = 8 + PAY_LEN;
    // IPv4 header as 10 16-bit words, ident = 0, flags = DF (0x4000), TTL 64, proto 17, checksum word = 0
    // CSUM = ~(fold of the sum of the 10 words)   -> a function evaluated at elaboration:
    //   function [15:0] ip_csum(input dummy); begin s = 0x4500 + IP_LEN + 0x4000 + 0x4011 + SRC_IP[31:16] + ...
    //   fold twice: s = s[15:0] + s[31:16]; s = s[15:0] + s[31:16]; ip_csum = ~s[15:0]; end endfunction
```
```
header = 42 bytes, a constant vector  HDR[0..41]   (dst mac, src mac, 0800, 45 00, IP_LEN, 0000, 4000, 40 11,
                                                    CSUM, src ip, dst ip, src port, dst port, UDP_LEN, 0000)
states: HDR (42 cycles: out_data <= HDR[i], i++), PAY (PAY_LEN cycles: pass pay_data through), back to HDR
out_sop on HDR[0]; out_eop on the last payload byte
pay_ready = (state == PAY) && can_load && !ended      # can_load = !out_valid || out_ready (valid/ready on every byte)
a packet starts when pay_valid is seen in IDLE (pay_sop expected, else cnt_err); the producer HOLDS its first byte
while the 42 header bytes go out (pay_ready = 0), then bytes are read one per cycle
out_* are registered and held while out_valid && !out_ready; once a frame has started out_valid stays 1 until its eop
errors (cnt_err once per packet, the frame is still sent with exactly PAY_LEN payload bytes):
    no sop on the first byte | eop too early (rest padded with 00, the producer's remaining bytes are NOT read) |
    no eop on byte PAY_LEN | pay_valid low when a byte was needed (underrun: 00 is sent, the packet counts as ended)
Latency cost: **42 header cycles** before the first payload byte goes out (cut-through impossible, the headers
come first). The TB measures it; compare with the RX side, which spends the same cycles skipping headers.
Reference frame: `net.frames.build_eth(DST_MAC, SRC_MAC, build_ipv4(SRC_IP, DST_IP, build_udp(SRC_PORT, DST_PORT, payload), ident=0), False)`
(the ">= 46 bytes of IP payload" padding rule makes PAY_LEN < 18 produce a padded frame: `eth_mac_tx` pads, not `udp_tx`).

## 2. `event_formatter`
Turns one event into one `REC_LEN`-byte record and streams it into `udp_tx`. **Record layout = proposal:**
```
byte  0      type          0x01 = order decision, 0x02 = book update (top of book), 0x03 = heartbeat/stats
byte  1      reason        risk_gate dec_reason (0 = pass)            (type 0x01)
byte  2      side          0 buy / 1 sell
byte  3      flags         bit0 = kill active
bytes 4..7   seq           per-record counter, big endian (the PC detects drops)
bytes 8..15  ts_in         first-byte timestamp (core done_ts_in), big endian, 64 bit zero-extended
bytes 16..23 ts_out        done_ts_out
bytes 24..27 price         big endian
bytes 28..31 qty           big endian                                  -> REC_LEN = 32
```
All multi-byte fields big endian like ITCH (`python/itch/codec.py`), so one Python `struct` format reads it.
```
module event_formatter #(parameter REC_LEN = 32, TS_W = 32)(
    input clk, rst,
    input  ev_valid, input [7:0] ev_type, ev_reason, input ev_side, ev_kill,
    input  [TS_W-1:0] ev_ts_in, ev_ts_out, input [31:0] ev_price, ev_qty,
    output ev_ready,                                     # low while a record is being sent
    output [7:0] pay_data, output pay_valid, pay_sop, pay_eop, input pay_ready,
    output [31:0] cnt_events, cnt_dropped
);
IDLE: if ev_valid && ev_ready: snapshot all fields into regs, seq <= seq + 1, idx <= 0, state <= SEND
SEND: pay_data <= byte idx of the snapshot (a mux / shift register), pay_valid <= 1, advance when pay_ready;
      pay_sop at idx 0, pay_eop at REC_LEN-1
drop policy: an event while busy is DROPPED and counted in cnt_dropped (never block the core: the core's
      latency must not depend on a slow egress). The PC sees the gap in seq.
```
**Which events?** The first cut: one `0x01` record per `risk_gate` decision. There is no strategy yet to produce
requests, so M7's test source is a Python-fed or counter-driven request generator; that is the open M9 question.

## 3. TB plan (Claude writes it)
`udp_tx_tb`: random payloads, back-pressure on `out_ready`; the output frame == `build_eth(...)` bytes (so the
constant checksum is checked against `inet_checksum`), 42-cycle header latency measured, `pay_ready` low exactly
during the headers, error path. Mutations: checksum word wrong by 1, ident != 0, length field off by one, sop/eop misplaced.
`event_formatter_tb`: record bytes vs a Python `struct.pack`, seq continuity, drop counting under a busy sink.
Then `udp_tx -> eth_mac_tx -> eth_mac (RX) -> eth_udp_rx` end to end: `cnt_ok` and payload identical.

## Questions
1. Why do the header fields force store-and-forward for variable-length payloads, and what does the fixed record buy?
2. With `ident = 0`: when is that **not** allowed, and what would a router do to a fragmented packet?
3. Why drop events when the sink is busy instead of back-pressuring the core? What does the sequence number tell the PC?
4. `ts_in`/`ts_out` are counters in the core clock: which clock does `udp_tx` run in, and is a crossing needed on the way to `clk125` (TX)?
