`timescale 1ns/1ps
// top_scope_test -- bring-up bitstream for the oscilloscope plan (docs/scope_plan.md, step 1).
// No PLL, no memories: only a counter on the 25 MHz clock, so whatever the scope shows is the board, the
// level shifters and the probes, not the design.
//
//   MODE 0 (default): every scope pin carries a different square wave, so each physical pin can be identified
//       probe  = clk25 / 2^11   12.2 kHz
//       dbg[0] = clk25 / 2^12    6.1 kHz
//       dbg[1] = clk25 / 2^13    3.05 kHz
//       dbg[2] = clk25 / 2^4     1.5625 MHz (also shows how the level shifter handles a faster edge)
//   MODE 1: all four pins are driven by the SAME flop (toggling every 2^10 cycles = 24.4 kHz). Any difference
//       between the channels on the scope is probe, cable and level-shifter skew, not the design: that is the
//       number to subtract from later measurements between two channels.
module top_scope_test #(
    parameter MODE = 0
)(
    input  wire       clk25,       // P6
    input  wire       btn_n,       // R7 (unused: the pin file lists it, build.sh wants every port pinned)
    output wire       uart_tx,     // T6 (J19 DATA_LED-): idle high
    output wire       probe,       // C4
    output wire [2:0] dbg          // D4, E4, D3
);
    reg [15:0] cnt = 16'd0;
    always @(posedge clk25) cnt <= cnt + 1'b1;

    assign uart_tx = 1'b1;
    generate if (MODE == 0) begin : g_ident
        assign probe = cnt[10];
        assign dbg   = {cnt[3], cnt[12], cnt[11]};
    end else begin : g_skew
        wire same = cnt[9];
        assign probe = same;
        assign dbg   = {same, same, same};
    end endgenerate
endmodule
