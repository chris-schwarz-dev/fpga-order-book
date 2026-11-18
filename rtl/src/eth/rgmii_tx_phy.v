`timescale 1ns/1ps
// rgmii_tx_phy -- GMII-style bytes (1 per clk125 cycle) -> RGMII DDR pins (spec: docs/specs/eth_tx.md section 2).
//
// Per cycle: first half (txc high)  txd = tx_data[3:0], tx_ctl = tx_en
//            second half (txc low)  txd = tx_data[7:4], tx_ctl = tx_en ^ tx_er
// txc comes out of an ODDRX1F with D0 = 1, D1 = 0: same output path as the data, so txc is edge-aligned
// with the data. The 2 ns setup is added by the PHY's internal TX delay (strap) [unconfirmed for v8.2],
// or set TXC_SHIFT = 1 and feed a 90 degree clock (second PLL output) on clk125_90.
// ODDRX1F: D0/D1 are registered on the rising SCLK edge; Q = D0 for the following high phase, D1 for the
// low phase after it. So the byte presented in cycle n is on the pins during cycle n+1 (1 cycle latency).
//
// FIX (vs your version): "begin module" / "paramter" / pseudocode port; the loop ran i < 3 (4 data bits
//   need 0..3) and put u_ctl/u_clk inside the loop (3 copies each driving the same pin); SystemVerilog
//   `int i++` in a plain Verilog generate -> genvar; "SIM=1 begin" -> generate if (SIM); the SIM model's
//   txd/ctl/txc regs did not drive the ports; .RST(0) -> 1'b0.
//   Answer to the "! check" note: D0 is registered on the rising edge and goes out FIRST (high phase),
//   D1 the half cycle after, both from the SAME clock edge -> the rise/fall nibble pair belongs to one
//   byte, one cycle after it was presented. The SIM model below does exactly that.
module rgmii_tx_phy #(
    parameter SIM = 0,
    parameter TXC_SHIFT = 0            // 1: txc from clk125_90 (only if the PHY does not delay TXC)
)(
    input  wire       clk125,
    input  wire       clk125_90,       // tie to clk125 when TXC_SHIFT = 0
    input  wire [7:0] tx_data,
    input  wire       tx_en,
    input  wire       tx_er,           // tie 0
    output wire       rgmii_txc,
    output wire       rgmii_tx_ctl,
    output wire [3:0] rgmii_txd
);
    wire [4:0] d0 = {tx_en, tx_data[3:0]};
    wire [4:0] d1 = {tx_en ^ tx_er, tx_data[7:4]};
    wire [4:0] q;
    wire       clk_txc = TXC_SHIFT ? clk125_90 : clk125;

    genvar g;
    generate if (SIM) begin : g_sim
        reg [4:0] r0 = 0, r1 = 0;
        always @(posedge clk125) begin
            r0 <= d0;
            r1 <= d1;
        end
        assign q = clk125 ? r0 : r1;
        assign rgmii_txc = clk_txc;                       // D0 = 1 (high phase), D1 = 0 (low phase)
    end else begin : g_hw
        for (g = 0; g < 5; g = g + 1) begin : g_out
            ODDRX1F u_ddr (.SCLK(clk125), .RST(1'b0), .D0(d0[g]), .D1(d1[g]), .Q(q[g]));
        end
        ODDRX1F u_clk (.SCLK(clk_txc), .RST(1'b0), .D0(1'b1), .D1(1'b0), .Q(rgmii_txc));
    end endgenerate

    assign rgmii_txd    = q[3:0];
    assign rgmii_tx_ctl = q[4];
endmodule
