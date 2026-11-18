`timescale 1ns/1ps
// eth_mac_tx -- frame bytes in (dst MAC .. payload, no preamble, no FCS), GMII-style bytes out
// (spec: docs/specs/eth_tx.md section 1).
//
// Wire format: 7 x 55, D5, frame, 00 padding to MIN_FRAME bytes, FCS (LSB first), then >= IFG idle cycles.
// Handshake: in_ready is a per-BYTE ready (udp_tx holds its byte while it is low).
//   IDLE   in_ready = 1: the sop byte goes into `hold`
//   PRE/SFD in_ready = 0 (8 cycles: the source keeps its second byte)
//   DATA   1st cycle sends `hold` (in_ready = 0), then 1 new byte per cycle (in_ready = 1)
//   PAD/FCS/IFG in_ready = 0
// Latency (measured in eth_mac_tx_tb): sop accepted at cycle t -> first preamble byte on tx_data at t+2,
//   first frame byte at t+10.
// Underrun: the wire cannot pause inside a frame. If the source has no byte in DATA, the frame is cut:
//   one 00 byte, then a deliberately WRONG FCS (crc not inverted), so every receiver drops it; the rest of
//   that frame is read and thrown away in IDLE. Counted in cnt_drop. udp_tx never underruns (it pads).
//
// FIX (vs your version): Verilog syntax (begin/end instead of ":", if (...), no ++); outputs were declared
//   as inputs; vectors were declared as arrays ("reg hold[7:0]" = 8 one-bit regs, not one 8-bit reg);
//   crc32_byte is a module, not a function -> one instance on the byte being sent; `k` needs >1 bit;
//   `in_ready`, `state`, `first`, `b` were missing; the FCS line was pseudocode; the localparam IFG
//   clashed with the parameter IFG (now S_IFG); the crc must not change during FCS (it does not: it is
//   only updated in DATA/PAD); IFG counts so the line is idle for exactly IFG cycles (IFG-1 in S_IFG +
//   at least 1 in IDLE); counters saturate.
module eth_mac_tx #(
    parameter MIN_FRAME = 60,          // bytes before the FCS (64 with it)
    parameter IFG = 12,                // idle cycles after the FCS, >= 2
    parameter CNT_W = 16
)(
    input  wire       clk,
    input  wire       rst,
    input  wire [7:0] in_data,
    input  wire       in_valid,
    input  wire       in_sop,
    input  wire       in_eop,
    output wire       in_ready,
    output reg  [7:0] tx_data,
    output reg        tx_en,
    output reg  [CNT_W-1:0] cnt_frames,    // frames sent with a good FCS
    output reg  [CNT_W-1:0] cnt_drop       // frames cut by an underrun + stray bytes without sop (per eop)
);
    localparam [2:0] S_IDLE = 0, S_PRE = 1, S_SFD = 2, S_DATA = 3, S_PAD = 4, S_FCS = 5, S_IFG = 6;
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};

    reg [2:0]  state;
    reg [7:0]  hold;
    reg        last;            // the held sop byte was also the eop (1-byte frame)
    reg        first;           // first DATA cycle: send `hold`
    reg        bad;             // underrun: send a wrong FCS
    reg        stray;           // IDLE is throwing bytes away until an eop
    reg [31:0] crc;
    reg [15:0] count;           // frame bytes sent so far (data + padding)
    reg [4:0]  k;

    assign in_ready = (state == S_IDLE) || (state == S_DATA && !first);

    wire       take   = in_valid && in_ready;
    wire [7:0] b      = (state == S_DATA) ? (first ? hold : (in_valid ? in_data : 8'h00)) : 8'h00;
    wire       b_last = first ? last : (!in_valid || in_eop);       // underrun also ends the frame
    wire [31:0] crc_next;
    crc32_byte u_crc (.crc_in(crc), .data(b), .crc_out(crc_next));

    wire [31:0] fcs = bad ? crc : ~crc;

    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE;
            tx_en <= 0;
            tx_data <= 0;
            first <= 0;
            bad <= 0;
            stray <= 0;
            k <= 0;
            count <= 0;
            cnt_frames <= 0;
            cnt_drop <= 0;
        end
        else case (state)
            S_IDLE: begin
                tx_en <= 0;
                tx_data <= 0;
                if (take && in_sop) begin
                    hold <= in_data;
                    last <= in_eop;
                    crc <= 32'hFFFF_FFFF;
                    count <= 0;
                    k <= 0;
                    bad <= 0;
                    stray <= 0;
                    state <= S_PRE;
                end
                else if (take) begin                                // byte without a frame start
                    if (in_eop) begin
                        if (!stray && cnt_drop != CNT_MAX) cnt_drop <= cnt_drop + 1'b1;   // underrun tails are counted already
                        stray <= 0;
                    end
                    else if (!stray) begin
                        stray <= 1;
                        if (cnt_drop != CNT_MAX) cnt_drop <= cnt_drop + 1'b1;
                    end
                end
            end
            S_PRE: begin
                tx_en <= 1;
                tx_data <= 8'h55;
                k <= k + 1'b1;
                if (k == 6) state <= S_SFD;
            end
            S_SFD: begin
                tx_data <= 8'hD5;
                first <= 1;
                state <= S_DATA;
            end
            S_DATA: begin
                tx_data <= b;
                crc <= crc_next;
                count <= count + 1'b1;
                first <= 0;
                if (!first && !in_valid) begin                      // underrun
                    bad <= 1;
                    stray <= 1;                                     // the tail of this frame is dropped in IDLE
                    if (cnt_drop != CNT_MAX) cnt_drop <= cnt_drop + 1'b1;
                end
                if (b_last) begin
                    k <= 0;
                    state <= (count + 1 < MIN_FRAME) ? S_PAD : S_FCS;
                end
            end
            S_PAD: begin
                tx_data <= 8'h00;
                crc <= crc_next;                                    // b = 00 outside DATA
                count <= count + 1'b1;
                if (count + 1 == MIN_FRAME) begin
                    k <= 0;
                    state <= S_FCS;
                end
            end
            S_FCS: begin
                tx_data <= fcs[k[1:0] * 8 +: 8];                    // least significant byte first
                k <= k + 1'b1;
                if (k == 3) begin
                    k <= 0;
                    state <= S_IFG;
                    if (!bad && cnt_frames != CNT_MAX) cnt_frames <= cnt_frames + 1'b1;
                end
            end
            S_IFG: begin
                tx_en <= 0;
                tx_data <= 0;
                k <= k + 1'b1;
                if (k == IFG - 2) state <= S_IDLE;
            end
            default: state <= S_IDLE;
        endcase
    end
endmodule
