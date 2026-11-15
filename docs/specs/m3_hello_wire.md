# Spec + pseudocode: M3 hello-wire — `rgmii_rx_phy`, `stats_uart`, `top_m3` — owner writes RTL + TB

Milestone **M3**. First bitstream on the Colorlight 5A-75B **v8.2**. Goal: prove the board, the pins, the
PHY delay and the MAC with real frames, **before** the core depends on any of it.
Board facts: `docs/hardware/colorlight-5a-75b.md` (all pins below come from there / LiteX).

| File | What |
|---|---|
| `rtl/src/eth/rgmii_rx_phy.v` | RGMII (4 bit DDR) → GMII-style bytes (8 bit, 1 per `rx_clk`) |
| `rtl/src/prim/uart_tx.v` | copy of your `ml_fpga/rtl/src/uart_tx.v` (already tested there) |
| `rtl/src/top/stats_uart.v` | prints NV 32-bit counters as hex text every second |
| `rtl/src/top/top_m3.v` | wiring: PHY → `eth_mac` → `eth_udp_rx` → counters → LED / UART |
| `rtl/board/colorlight_5a75b_v82.lpf` | pin constraints |
| `rtl/build/build.sh` | yosys → nextpnr-ecp5 → ecppack (→ openFPGALoader) |
| `rtl/sim/eth/rgmii_rx_phy_tb.v`, `rtl/sim/top/top_m3_tb.v` | TBs |
| `python/tools/uart_read.py` | reads the stats lines, prints a named table |

**Prerequisites (owner, not code):**
- **The yosys LUT-mapping crash** (`rtl/synth_check.sh` header) must be fixed first: no bitstream without
  LUT mapping. Try a newer OSS CAD Suite release, or run the toolchain in WSL.
- A JTAG adapter supported by `openFPGALoader`, and headers soldered on the JTAG pads.
- A 3.3 V USB-UART adapter for step 2.
- A PC Ethernet port with static IP `192.168.10.1/24`, a static ARP entry for the board
  (`arp -s 192.168.10.2 02-00-00-00-00-02`, run as admin), speed forced to 1 Gb if possible.

## Steps (each one is a separate bitstream; don't skip)
| Step | Bitstream | Proves | Measured |
|---|---|---|---|
| 1 | LED blinks from the **25 MHz** clock | toolchain, JTAG, `clk25` pin `P6`, LED `T6` | blink period (stopwatch over 10 blinks) |
| 2 | LED blinks from **`rx_clk`** (PHY clock) | PHY is alive, RXC pin `J1`; blink speed shows link speed | ≈1 Hz at 125 MHz (1 Gb), 5× slower at 25 MHz (100 Mb) |
| 3 | `T6` = UART TX, stats from `rx_clk` domain | MAC + FCS on real frames; RX delay right | `cnt_ok == frames sent`, `cnt_crc == 0` |
| 4 | + `eth_udp_rx` | headers, filters, IPv4 checksum on real frames | `udp_ok == packets sent` by `send_data.py udp` |

`T6` is both the LED and LiteX's UART TX ("J19 DATA_LED-"). In step 3+ the LED is gone, and the UART
adapter's RX wire goes on the J19 DATA_LED- pad (GND to GND). Idle UART is high = LED off.

---

## 1. `rgmii_rx_phy`
RGMII at 1 Gb: `rxc` is 125 MHz. On the **rising** edge `rxd[3:0]` = bits 3:0 and `rx_ctl` = `rx_dv`.
On the **falling** edge `rxd[3:0]` = bits 7:4 and `rx_ctl` = `rx_dv XOR rx_er`. The FPGA delays data
+ ctl by 2 ns (`DELAYG`, 80 taps × 25 ps, as LiteEth does on this board) and captures both edges with
`IDDRX1F`.

```verilog
`timescale 1ns/1ps
module rgmii_rx_phy #(
    parameter DELAY_TAPS = 80,     // 80 x 25 ps = 2 ns. 0 if the PHY already delays RXC (see step 3)
    parameter SIM = 0              // 1 = behavioural model (yosys ships only blackboxes for these primitives)
)(
    input  wire       rgmii_rxc,
    input  wire       rgmii_rx_ctl,
    input  wire [3:0] rgmii_rxd,
    output wire       rx_clk,      // = rgmii_rxc, used as the clock of everything behind it
    output reg  [7:0] rx_data,
    output reg        rx_dv,
    output reg        rx_er
);
    assign rx_clk = rgmii_rxc;                 // nextpnr puts it on a global clock net (check the log)

    wire [4:0] pin = {rgmii_rx_ctl, rgmii_rxd};
    wire [4:0] dly;
    wire [4:0] q_rise, q_fall;                 // IDDRX1F Q0 / Q1, both in rx_clk domain

    genvar g;
    generate for (g = 0; g < 5; g = g + 1) begin : g_in
        if (SIM) begin : g_sim
            assign dly[g] = pin[g];
            reg r, f, q0, q1;
            always @(posedge rx_clk) r <= dly[g];
            always @(negedge rx_clk) f <= dly[g];
            always @(posedge rx_clk) begin q0 <= r; q1 <= f; end    // both edges of ONE rxc period, together
            assign q_rise[g] = q0;  assign q_fall[g] = q1;
        end else begin : g_hw
            DELAYG #(.DEL_MODE("SCLK_ALIGNED"), .DEL_VALUE(DELAY_TAPS)) u_dly (.A(pin[g]), .Z(dly[g]));
            IDDRX1F u_ddr (.D(dly[g]), .SCLK(rx_clk), .RST(1'b0), .Q0(q_rise[g]), .Q1(q_fall[g]));
        end
    end endgenerate

    always @(posedge rx_clk):
        rx_data <= {q_fall[3:0], q_rise[3:0]}        # low nibble came first (rising edge)
        rx_dv   <= q_rise[4]
        rx_er   <= q_rise[4] ^ q_fall[4]
endmodule
```
**[verify]** the exact `IDDRX1F` output timing (how many `SCLK` edges from pin to Q0/Q1, and that Q0 is
the rising-edge sample) against Lattice TN1265 (ECP5 high-speed I/O) or LiteEth's `rgmii/ecp5.py`, which
builds `Cat(Q0 nibble, Q1 nibble)` the same way. The simulation model only has to get the **pairing**
right (rise and fall of the same `rxc` period end up in the same byte). A one-cycle offset doesn't matter.

Between frames (`rx_dv = 0`) the RTL8211F drives **in-band status** on `rxd` (link, speed, duplex).
We ignore it: `eth_mac` only looks at bytes while `rx_dv = 1`.

### TB `rtl/sim/eth/rgmii_rx_phy_tb.v` (SIM = 1)
```
generate rxc 125 MHz; for each byte b of a frame (preamble, SFD, payload, FCS from python/net/frames):
    before the rising edge: rxd = b[3:0], rx_ctl = 1 ; before the falling edge: rxd = b[7:4], rx_ctl = 1 ^ er
    (set data in the MIDDLE between edges: what the 2 ns delay achieves on the board)
check: the rx_data/rx_dv sequence == the frame bytes, rx_er only where injected
then the same through eth_mac (cnt_ok / cnt_crc as expected)
```

---

## 2. `stats_uart`: counters as text, no host protocol
Every `PERIOD` cycles: snapshot all NV values, then print one line per value and an empty line:
```
00=0000012c\r\n
01=00000000\r\n
...
\r\n
```
```verilog
module stats_uart #(
    parameter NV = 8,
    parameter CLK_HZ = 125_000_000,
    parameter BAUD = 115_200,
    parameter PERIOD = 125_000_000          // 1 s at 125 MHz
)(
    input  wire            clk,
    input  wire            rst,
    input  wire [NV*32-1:0] values,          // value i = values[i*32 +: 32]
    output wire            tx
);
    reg [31:0] timer;
    reg [NV*32-1:0] snap;
    reg [7:0] vi;                            // value index 0..NV-1, NV = the blank line (8 bits: printed as 2 hex digits)
    reg [3:0] ci;                            // char index in the line: 0,1 id; 2 '='; 3..10 hex; 11 CR; 12 LF
    reg busy_line;                           // printing a block
    reg start, wait_busy;
    reg [7:0] ch;
    reg [31:0] v;
    wire tx_busy;
    localparam [7:0] CR = 8'h0d, LF = 8'h0a;

    uart_tx #(.CLKS_PER_BIT(CLK_HZ / BAUD), .DATA_WIDTH(8)) u_tx (
        .clk(clk), .rst(rst), .tx_start(start), .tx_data(ch), .tx_busy(tx_busy), .tx(tx));

    function [7:0] HEX(input [3:0] n);  HEX = (n < 10) ? 8'h30 + n : 8'h61 + n - 10;  endfunction

    always @(*):                             # the character for (vi, ci)
        v = snap[vi*32 +: 32]
        ch = vi == NV ? (ci == 0 ? CR : LF)
           : ci == 0 ? HEX(vi[7:4]) : ci == 1 ? HEX(vi[3:0]) : ci == 2 ? "="
           : ci <= 10 ? HEX(v[(10-ci)*4 +: 4]) : ci == 11 ? CR : LF

    always @(posedge clk):
        start <= 0
        if rst: timer <= 0; busy_line <= 0; wait_busy <= 0
        elif !busy_line:
            timer <= timer + 1
            if timer == PERIOD-1: timer <= 0; snap <= values; vi <= 0; ci <= 0; busy_line <= 1
        elif wait_busy: if tx_busy: wait_busy <= 0         # uart_tx has taken the byte
        elif !tx_busy and !start:
            start <= 1; wait_busy <= 1                         # send ch (for the current vi, ci)
            advance: last char of a line (ci == 12, or ci == 1 on the blank line) -> ci <= 0, vi <= vi + 1
                     else ci <= ci + 1
            after the blank line: busy_line <= 0
```
Check `uart_tx`'s handshake in your ml_fpga code: does `tx_busy` go high in the same cycle as `tx_start`
or one later? The `wait_busy` flag above assumes "later". Read the code and adjust.

Counter values are snapshotted in one cycle, so all lines of a block belong to the same instant. That's why
the snapshot is there. The counters stay in `rx_clk`, so there is no clock crossing in M3.

---

## 3. `top_m3`
```verilog
module top_m3 #(
    parameter STEP = 3                         // 1, 2, 3, 4 as in the steps table
)(
    input  wire       clk25,                   // P6
    input  wire       eth_rxc,                 // J1
    input  wire       eth_rx_ctl,              // J2
    input  wire [3:0] eth_rxd,                 // K2 J3 K1 K3
    output wire       led_tx                   // T6: LED (steps 1-2) or UART TX (3-4), active low as LED
);
    // ---- power-on reset per domain: ECP5 flops start at their init value after configuration ----
    reg [7:0] por25 = 0;       always @(posedge clk25) if (!por25[7]) por25 <= por25 + 1;
    wire rst25 = !por25[7];
    wire rx_clk, rx_dv, rx_er;  wire [7:0] rx_data;
    wire rst_rx;
    reset_sync u_rst_rx (.clk(rx_clk), .arst_in(rst25), .rst_out(rst_rx));

    rgmii_rx_phy #(.DELAY_TAPS(80)) u_phy (.rgmii_rxc(eth_rxc), .rgmii_rx_ctl(eth_rx_ctl), .rgmii_rxd(eth_rxd),
        .rx_clk(rx_clk), .rx_data(rx_data), .rx_dv(rx_dv), .rx_er(rx_er));

    eth_mac u_mac (.clk(rx_clk), .rst(rst_rx), .rx_data(rx_data), .rx_dv(rx_dv), .rx_er(rx_er),
        .out_data(m_data), .out_valid(m_valid), .out_sop(m_sop), .out_eop(m_eop), .out_err(m_err),
        .cnt_ok(cnt_ok), .cnt_crc(cnt_crc), .cnt_runt(cnt_runt), .cnt_long(cnt_long),
        .cnt_rxer(cnt_rxer), .cnt_pre(cnt_pre));
    // STEP 4: eth_udp_rx u_udp (...) on m_*  (see eth_udp_rx.md), its counters into `values`

    // ---- blinkers ----
    reg [26:0] div25;   always @(posedge clk25)  div25 <= div25 + 1;   // bit 24: ~0.75 Hz toggle
    reg [26:0] divrx;   always @(posedge rx_clk) divrx <= divrx + 1;   // bit 26: ~0.93 Hz at 125 MHz

    // ---- stats ----
    wire [8*32-1:0] values = { 32'(udp counters or 0) ..., cnt_pre, cnt_rxer, cnt_long, cnt_runt, cnt_crc, cnt_ok };
                                                // zero-extend each CNT_W counter to 32 bits; index 0 = cnt_ok
    wire uart_tx_w;
    stats_uart #(.NV(8)) u_stats (.clk(rx_clk), .rst(rst_rx), .values(values), .tx(uart_tx_w));

    assign led_tx = (STEP == 1) ? div25[24] : (STEP == 2) ? divrx[26] : uart_tx_w;
endmodule
```
Set `eth_mac` to `CNT_W = 32` here (no saturation in a 10-minute test).

## 4. `rtl/board/colorlight_5a75b_v82.lpf`
```
LOCATE COMP "clk25" SITE "P6";       IOBUF PORT "clk25" IO_TYPE=LVCMOS33;    FREQUENCY PORT "clk25" 25 MHZ;
LOCATE COMP "led_tx" SITE "T6";      IOBUF PORT "led_tx" IO_TYPE=LVCMOS33;
LOCATE COMP "eth_rxc" SITE "J1";     IOBUF PORT "eth_rxc" IO_TYPE=LVCMOS33;  FREQUENCY PORT "eth_rxc" 125 MHZ;
LOCATE COMP "eth_rx_ctl" SITE "J2";  IOBUF PORT "eth_rx_ctl" IO_TYPE=LVCMOS33;
LOCATE COMP "eth_rxd[0]" SITE "K2";  LOCATE COMP "eth_rxd[1]" SITE "J3";
LOCATE COMP "eth_rxd[2]" SITE "K1";  LOCATE COMP "eth_rxd[3]" SITE "K3";
IOBUF PORT "eth_rxd[0]" IO_TYPE=LVCMOS33;  (... same for 1..3)
```
Pins: `docs/hardware/colorlight-5a-75b.md`, port 0 (the RJ45 nearer to … check which one is port 0 by
plugging the cable in step 2: the wrong port gives no `rx_clk` blink).

## 5. `rtl/build/build.sh`
```bash
# usage: rtl/build/build.sh top_m3 "STEP=2" rtl/src/... (sources)
yosys -p "read_verilog -sv <srcs>; chparam -set STEP 2 top_m3; synth_ecp5 -top top_m3 -json build/top_m3.json"
nextpnr-ecp5 --25k --package CABGA256 --speed 7 --json build/top_m3.json \
             --lpf rtl/board/colorlight_5a75b_v82.lpf --textcfg build/top_m3.config --timing-allow-fail \
             --report build/top_m3_report.json           # read Fmax per clock from here
ecppack --compress build/top_m3.config build/top_m3.bit
openFPGALoader -c <your cable> build/top_m3.bit          # SRAM load (not flash) while experimenting
```
`--speed 7`: the v8.2 chip is `LFE5U-25F-7BG256I`. Confirm it against the marking on your FPGA.

## 6. `python/tools/uart_read.py`
```python
"""python -m tools.uart_read COM5 --names m3   (pip install pyserial)"""
NAMES = {'m3': ['mac_ok', 'mac_crc', 'mac_runt', 'mac_long', 'mac_rxer', 'mac_pre', 'udp_ok', 'udp_drop'],
         'm5': [...]}                           # same order as the `values` concatenation in the top
def main(argv=None):
    open serial at 115200; read lines; parse "ii=hhhhhhhh"; on the blank line print the block as a table
    with the delta since the previous block; --once: print one block and exit (for scripts)
```

## 7. Debug table (write what you actually saw next to it)
| Symptom | Likely cause |
|---|---|
| step 1 no blink | bitstream not loaded, wrong cable, `clk25` pin |
| step 2 no blink, step 1 fine | cable in the other RJ45, no link, PHY in reset (pin `R6`: LiteX leaves it alone) |
| step 2 blinks 5× slower | link negotiated 100 Mb: force 1 Gb on the PC NIC |
| `cnt_crc` ≈ `cnt_ok` or bigger | RX delay doubled or missing: try `DELAY_TAPS = 0`, or check the PHY's RXDLY strap |
| `cnt_pre` counts up | preamble/SFD not seen: nibble order or `rx_dv` pairing (§1 `[verify]`) |
| `cnt_ok` ≥ sent | Windows sends its own frames on the link (IPv6, LLDP): count only UDP in step 4 |

## 8. Questions
1. Why must `rx_clk` come from the PHY and not from the FPGA's PLL?
2. What does the 2 ns delay do to the data/clock relation, and why does it have to be added exactly once (PHY
   or FPGA)?
3. Step 3 counts more frames than you sent. Why is that expected on a Windows PC, and what makes step 4's
   number trustworthy?
4. Why is the stats printer in `rx_clk` (and not `clk25`) for M3? What would moving it to `clk25` require?
