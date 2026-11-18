`timescale 1ns/1ps
// rx_to_core -- byte_stream from moldudp64_rx (rx_clk) -> byte_stream into core_top (core_clk)
// (spec: docs/specs/top_v1.md section 2).
//
// One async_fifo, word = {err, eop, sop, data}. Ethernet cannot be back-pressured, so a byte that meets a
// full FIFO is lost: counted in cnt_ovf (rx domain), and the message it belonged to is "poisoned":
// every byte of it that still gets in carries err = 1, so the parser rejects it at its eop (cnt_err).
// Lost eop: the message never ends; the parser restarts at the next sop and counts cnt_len. Lost sop: the
// parser ignores bytes outside a message. Either way the parser is back in sync at the next sop.
// Read side: rd_en whenever not empty; core_top takes 1 byte per cycle (no ready), so out_valid = rd_valid.
//
// FIX (vs your version): name rx_to_corve, "begin module", wire typo and pseudocode ports; the FIFO was
//   not instantiated; the overflow logic was prose. DEPTH default raised to 2048 (spec: size it from the
//   burst test; 8 entries overflow on the first back-to-back frames).
module rx_to_core #(
    parameter DEPTH = 2048,            // power of 2
    parameter CNT_W = 32
)(
    input  wire       rx_clk,
    input  wire       rx_rst,
    input  wire [7:0] in_data,
    input  wire       in_valid,
    input  wire       in_sop,
    input  wire       in_eop,
    input  wire       in_err,
    output reg  [CNT_W-1:0] cnt_ovf,   // rx domain: bytes lost

    input  wire       core_clk,
    input  wire       core_rst,
    output wire [7:0] out_data,
    output wire       out_valid,
    output wire       out_sop,
    output wire       out_eop,
    output wire       out_err
);
    wire full, empty;
    reg  poisoned;
    wire wr_en  = in_valid && !full;
    wire wr_err = in_err || (poisoned && !in_sop);
    wire [10:0] rd_word;
    wire rd_valid;

    async_fifo #(.DATA_W(11), .DEPTH(DEPTH)) u_fifo (
        .wr_clk(rx_clk), .wr_rst(rx_rst), .wr_en(wr_en), .wr_data({wr_err, in_eop, in_sop, in_data}), .full(full),
        .rd_clk(core_clk), .rd_rst(core_rst), .rd_en(!empty), .rd_data(rd_word), .rd_valid(rd_valid), .empty(empty));

    always @(posedge rx_clk) begin
        if (rx_rst) begin
            poisoned <= 0;
            cnt_ovf <= 0;
        end
        else if (in_valid) begin
            if (full) begin
                poisoned <= 1;
                if (cnt_ovf != {CNT_W{1'b1}}) cnt_ovf <= cnt_ovf + 1'b1;
            end
            else if (in_eop) poisoned <= 0;                 // this message is closed (with err if poisoned)
            else if (in_sop) poisoned <= 0;                 // a new, complete message starts
        end
    end

    assign out_valid = rd_valid;
    assign {out_err, out_eop, out_sop, out_data} = rd_word;
endmodule
