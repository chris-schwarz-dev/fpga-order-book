# Spec + pseudocode: M7 "V1 end to end": `top_v1` (owner writes RTL, Claude the TB)

Milestone **M7**. A Python sender sends ITCH in MoldUDP64 packets to port A, the core matches, and one event
record per processed message goes out on port B. Done when: **the final book read over UART == the oracle's
final dump** (same check as M5), **`seq` in the port-B records has no gaps at a moderate rate**, and **the
per-stage latency table (wire → accepted → egress) is filled with measured numbers**.

Wiring only, plus clock/reset plumbing and two CDC FIFOs (`docs/architecture.md` §1, §5). Every block already
exists and has a passing bench, except `eth_mac_tx` and `rgmii_tx_phy` (`docs/specs/eth_tx.md`).

| File | What |
|---|---|
| `rtl/src/top/top_v1.v` | wiring: PLL, resets, RX chain, CDC FIFOs, core_top, events, TX chain, stats_uart |
| `rtl/src/top/rx_to_core.v` | small adapter: byte_stream → `async_fifo` → byte_stream, with an overflow counter |
| `rtl/sim/top/top_v1_tb.v` | whole design, PLL bypassed (`SIM = 1`), RGMII driven from `send_data.py pcap` frames |
| `board/top_v1.lpf`, `build.sh` | pins (both ports, see `docs/hardware/colorlight-5a-75b.md`) |

Reuses: `top_m3` (RX chain), `top_v2` (core, PLL, stats_uart, latency_readout), `udp_tx`, `event_formatter`.

---

## 0. Decisions to make first (write them in `docs/roadmap.md`)
1. **Which physical port is A, which is B.** Proposal: port 0 = A (RX only, same as M3), port 1 = B (TX only).
   The board doc lists both pinouts; the PHY on port 1 has its own `rx_clk`, unused for now.
2. **Is `tx_clk` its own domain?** `docs/architecture.md` §5 lists `core_clk` and `tx_clk` separately, but both
   can come from the same PLL at 125 MHz. If `tx_clk == core_clk`, the core → TX `async_fifo` disappears and
   the egress latency drops by its synchroniser cycles. Proposal: **one clock** (`core_clk` drives TX), keep
   the FIFO out. Recheck if TX timing fails at 125 MHz.
3. **Which time base for `ts_in`.** The first byte arrives in `rx_clk`; `ts_counter` runs in `core_clk`
   (§5 trap). First cut: `core_top` keeps stamping `ts_in` when the byte leaves the RX FIFO (core time
   base, so `ts_out - ts_in` = core latency only). The wire → FIFO part is measured separately (§4).
4. **What the event record carries** (no strategy yet, `risk_gate` has no request source). First cut: one
   type `0x02` record per `done_valid`: `reason = {done_kind, done_result}`, `ts_in/ts_out` from `done_*`,
   price/qty = best bid (side 0) or best ask (side 1) after the message. `risk_gate` stays unconnected
   (or tied off) until M9.

## 1. Ports
```verilog
module top_v1 #(
    parameter SIM = 0,                         // 1: core_clk = clk25, rx_clk = TB clock, no EHXPLLL / DELAYG
    parameter CORE_HZ = 125_000_000,
    parameter DELAY_TAPS = 80,                 // rgmii_rx_phy, the value that worked in M3
    parameter RXQ_DEPTH = 2048,                // bytes, power of 2; size from the burst test (§5 Q2)
    parameter BAUD = 115_200,
    parameter STATS_PERIOD = CORE_HZ
)(
    input  wire       clk25,
    input  wire       btn_n,                   // reset (active low)
    // port A: RGMII RX only
    input  wire       a_rxc, a_rx_ctl,
    input  wire [3:0] a_rxd,
    // port B: RGMII TX only
    output wire       b_txc, b_tx_ctl,
    output wire [3:0] b_txd,
    output wire       uart_tx,
    output wire       probe
);
```

## 2. Pseudocode (wiring)
```
// ---- clocks and resets ---------------------------------------------------------
pll_core      clk25 -> core_clk (125 MHz) [+ core_clk_90 only if eth_tx.md's [verify] says so]
rgmii_rx_phy  a_rxc -> rx_clk (125 MHz from the PHY, unrelated to core_clk)
reset_sync    rst_core <- (!btn_n || !pll_locked)   synced to core_clk
reset_sync    rst_rx   <- same source               synced to rx_clk
              (async assert, sync deassert in each domain; never use one domain's reset flop in the other)

// ---- port A, rx_clk domain (exactly top_m3's chain) ----------------------------
rgmii_rx_phy  (a_rxc, a_rx_ctl, a_rxd) -> rx_data, rx_dv, rx_er
eth_mac       rx_* -> frame bytes (sop/eop/err), cnt_ok/cnt_crc/...
eth_udp_rx    MY_MAC/MY_IP/MY_PORT = the values send_data.py uses -> UDP payload
moldudp64_rx  -> ITCH messages, one per sop..eop, + cnt_gap / cnt_lost / expected_seq

// ---- rx_clk -> core_clk ---------------------------------------------------------
rx_to_core:
    wr side (rx_clk):  wr_en = mold.out_valid && !full
                       wr_data = {out_err, out_eop, out_sop, out_data}          // 11 bits
                       if out_valid && full: cnt_rxq_ovf++ (rx domain), and mark the message bad:
                           set a sticky "drop" flag, force err on its eop (or drop until next sop)
                       ! Ethernet cannot be back-pressured: full = data lost. Decide: drop the
                         whole message (needs to know where it started) or let the parser's
                         err path reject it. The second is simpler: core_top already counts in_err.
    rd side (core_clk): rd_en = !empty  (core_top has no in_ready: check that it can take 1 byte/cycle,
                                         the M5 GAP=0 test says it can)
                        rd_valid/rd_data -> core in_valid, {in_err, in_eop, in_sop, in_data}

// ---- core_clk domain ------------------------------------------------------------
ts_counter    -> ts_now
core_top      in_* from rx_to_core, ts_now, filter_en = 0 (one book)
latency_readout  done_* -> n, lat_min, lat_max, lat_sum, hist          (same as top_v2)

// events (decision 0.4)
ev_valid  = done_valid
ev_type   = 8'h02
ev_reason = {1'b0, done_kind, done_result}
ev_side   = <choose: alternate, or the side of the message if core_top exposes it>
ev_kill   = 0
ev_ts_in  = done_ts_in;   ev_ts_out = done_ts_out
ev_price  = ev_side ? ask_price : bid_price
ev_qty    = ev_side ? ask_agg[31:0] : bid_agg[31:0]
        ! done_valid is a 1-cycle strobe and the event_formatter drops while busy (32 bytes + headers +
          preamble + FCS + IFG ~ 100 cycles per record). At full rate most records are dropped: that is by
          design (cnt_dropped), the PC sees seq gaps. For the "no gaps" check, send at a low --pps.

// ---- port B, TX (core_clk if decision 0.2 = one clock) --------------------------
event_formatter  -> pay_*
udp_tx           DST_MAC/IP/PORT = the PC's port-B NIC, SRC_* = the board's port-B identity -> frame bytes
eth_mac_tx       -> tx_data, tx_en                (eth_tx.md)
rgmii_tx_phy     -> b_txc, b_tx_ctl, b_txd        (eth_tx.md)

// ---- debug UART (core_clk) ------------------------------------------------------
stats_uart values (one 32-bit word each; rx-domain counters go through a bit_sync'd snapshot,
                   NOT read directly as a bus; see Q3):
    rx:   eth cnt_ok, cnt_crc, udp cnt_ok, mold cnt_pkt, cnt_gap, cnt_lost, cnt_rxq_ovf
    core: cnt_msg, cnt_ok (engine), cnt_err, max_cycles, msgq_high_water
    lat:  n, lat_min, lat_max, lat_sum
    tx:   cnt_events, cnt_dropped, udp_tx cnt_pkts, eth_mac_tx cnt_frames
book dump over UART at the end: reuse the top_v2 book mode (python/tools/uart_read.py --book)
probe = a 1-cycle pulse at a chosen message's ts_in (as in top_v2) for the scope cross-check
```

## 3. Reading counters across the clock domain (rx_clk → core_clk)
A 16-bit counter is a bus: two flops protect one bit, not 16 (the M0 CDC question). Options:
```
(a) Gray-code each counter in rx_clk, 2-flop it into core_clk, convert back.   (works for counters that step by 1)
(b) snapshot handshake: core raises req (bit_sync'd), rx copies all counters into a hold register
    and raises ack (bit_sync'd); core reads the hold register while it is stable.  (one mechanism for all)
(c) stats_uart in the rx domain for the rx counters (a second UART pin).
```
Proposal: (b), once per stats period. Write down why (a) does not work for `cnt_lost` (steps by more than 1).

## 4. Latency table (the M7 deliverable)
| Stage | From → to | Measured how |
|---|---|---|
| wire → FIFO in | first preamble byte on port A → first payload byte written to `rx_to_core` | sim: fixed cycle count in `top_v1_tb`; board: rx-domain counter, no CDC |
| FIFO | write → read | sim; on the board it varies by 2–3 cycles with the clock phase (say why) |
| core | `done_ts_in` → `done_ts_out` | `latency_readout` (same as M5) |
| egress | `done_valid` → last FCS byte on port B | sim cycle count; board: scope, probe pin vs `b_tx_ctl` falling |
| end to end | port A first byte → port B last byte | scope on both ports' `*_ctl` pins (the external cross-check) |

## 5. TB plan (Claude writes it)
`top_v1_tb`: `send_data.py pcap --gen 400 --max-count 1` → RGMII nibbles into port A (reuse `rgmii_vectors`),
port B decoded back (RGMII → eth_mac model → UDP → records); checks: every record's `seq` +1, record count ==
messages (at low rate), final book over UART == oracle dump (`diff_dump`), latency sums match `done_*`.
Burst test: back-to-back frames with no gap → `cnt_rxq_ovf` stays 0 at `RXQ_DEPTH`, or the drop is counted and the
book still matches the oracle with those messages marked bad.

## Questions
1. Why is `ts_out - ts_in` from `core_top` **not** the wire-to-wire latency in V1, and what is missing on each end?
2. The PHY delivers 125 MB/s and the core takes 1 byte per cycle at 125 MHz. Why can the RX FIFO still fill up?
   (Hint: the two clocks are only *nominally* equal, plus the core stalls inside some messages.) Size `RXQ_DEPTH`.
3. Why must the rx-domain counters not be wired straight into `stats_uart`? What would the UART show occasionally?
4. With decision 0.2 = one clock, which async FIFO disappears, and how many cycles does that remove from the egress number?
5. `event_formatter` drops while busy. Why is that the right choice for a market-data path, and when would it be wrong?
