



`timescale 1ns/1ps

module itch_parser#(
    parameter TS_W=32,
    parameter CNT_W = 16
)(
    input wire clk,
    input wire rst,
    input wire [7:0] in_data,
    input wire in_valid,
    input wire in_sop,
    input wire in_eop,
    input wire in_err,
    input wire [TS_W-1:0] ts_now,
    input wire out_ready,
    output reg out_valid,
    output reg [2:0] out_kind,
    output reg [7:0] out_type,
    output reg [15:0] out_locate,
    output reg [47:0] out_ts,
    output reg [63:0] out_ref,
    output reg [63:0] out_new_ref,
    output reg out_side,
    output reg [31:0] out_shares,
    output reg [31:0] out_price,
    output reg [TS_W-1:0] out_ts_in,

    output reg [CNT_W-1:0] cnt_msg,
    output reg [CNT_W-1:0] cnt_other,
    output reg [CNT_W-1:0] cnt_len,
    output reg [CNT_W-1:0] cnt_side,
    output reg [CNT_W-1:0] cnt_err,
    output reg [CNT_W-1:0] cnt_ovf
);

    reg in_msg;
    reg [5:0] idx;
    reg [7:0] type_r;
    reg [TS_W-1:0] ts_in_r;
    reg side_bad;
    reg [15:0] locate;
    reg [47:0] ts;
    reg [63:0] ref_r;
    reg [63:0] new_ref;
    reg side;
    reg [31:0] shares;
    reg [31:0] price;

    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    localparam [2:0] K_ADD = 0, K_EXEC = 1, K_CANCEL = 2, K_DELETE = 3, K_REPLACE = 4;

    // message length per type, 0 = not in our subset
    function [5:0] LEN(input [7:0] c);
        case (c)
            "A": LEN = 36;  "F": LEN = 40;  "E": LEN = 31;  "C": LEN = 36;
            "X": LEN = 23;  "D": LEN = 19;  "U": LEN = 35;
            default: LEN = 0;
        endcase
    endfunction

    function [2:0] KIND(input [7:0] c);
        case (c)
            "A", "F": KIND = K_ADD;
            "E", "C": KIND = K_EXEC;
            "X":      KIND = K_CANCEL;
            "D":      KIND = K_DELETE;
            default:  KIND = K_REPLACE;      // "U"; only called for known types
        endcase
    endfunction


    wire [7:0] t = in_sop ? in_data : type_r;
    wire [5:0] i = in_sop ? 6'd0 : idx;
    wire known = (LEN(t) != 0);
    wire is_AF = (t == "A") || (t == "F");
    wire is_ECX = (t == "E") || (t == "C") || (t == "X");
    wire is_U = (t == "U");

    wire sel_locate  = (i >= 1) && (i <= 2);
    wire sel_ts      = (i >= 5) && (i <= 10);
    wire sel_ref     = (i >= 11) && (i <= 18);
    wire sel_side    = is_AF && (i == 19);
    wire sel_shares  = (is_AF && i >= 20 && i <= 23) || (is_ECX && i >= 19 && i <= 22) || (is_U && i >= 27 && i <= 30);
    wire sel_new_ref = is_U && i >= 19 && i <= 26;
    wire sel_price   = (is_AF && i >= 32 && i <= 35) || (is_U && i >= 31 && i <= 34);

    // for each field X: base_X = in_sop ? 0 : X;  nxt_X = sel_X ? {base_X[W-9:0], in_data} : base_X
    wire [15:0] base_locate  = in_sop ? 16'd0 : locate;
    wire [47:0] base_ts      = in_sop ? 48'd0 : ts;
    wire [63:0] base_ref     = in_sop ? 64'd0 : ref_r;
    wire [63:0] base_new_ref = in_sop ? 64'd0 : new_ref;
    wire [31:0] base_shares  = in_sop ? 32'd0 : shares;
    wire [31:0] base_price   = in_sop ? 32'd0 : price;
    wire [15:0] nxt_locate  = sel_locate  ? {base_locate[7:0], in_data}   : base_locate;
    wire [47:0] nxt_ts      = sel_ts      ? {base_ts[39:0], in_data}      : base_ts;
    wire [63:0] nxt_ref     = sel_ref     ? {base_ref[55:0], in_data}     : base_ref;
    wire [63:0] nxt_new_ref = sel_new_ref ? {base_new_ref[55:0], in_data} : base_new_ref;
    wire [31:0] nxt_shares  = sel_shares  ? {base_shares[23:0], in_data}  : base_shares;
    wire [31:0] nxt_price   = sel_price   ? {base_price[23:0], in_data}   : base_price;


    wire nxt_side = sel_side ? (in_data == "S") : (in_sop ? 1'b0 : side);
    wire nxt_side_bad = sel_side ? !(in_data == "B" || in_data == "S") : (in_sop ? 1'b0 : side_bad);

    always @(posedge clk) begin
    out_valid <= 0;
    if (rst == 1) begin
        in_msg <= 0;
        idx <= 0;
        cnt_msg<= 0;
        cnt_other<= 0;
        cnt_len<= 0;
        cnt_side<= 0;
        cnt_err<= 0;
        cnt_ovf<= 0;

    end
    else begin
        if (in_valid && (in_sop || in_msg)) begin
            if (in_sop) begin
                if (in_msg) begin
                    if (cnt_len != CNT_MAX) cnt_len <= cnt_len + 1;
                end
                type_r <= in_data;
                ts_in_r <= ts_now;
                idx <= 1;

            end
            else begin
                if (idx != 63) idx <= idx + 1;
            end
            locate <= nxt_locate;
            ts <= nxt_ts;
            ref_r <= nxt_ref;
            new_ref <= nxt_new_ref;
            shares <= nxt_shares;
            price <= nxt_price;
            side <= nxt_side;
            side_bad <= nxt_side_bad;
            in_msg <= 1;
            if (in_eop) begin
                in_msg <= 0;
                if (!known) begin if (cnt_other != CNT_MAX) cnt_other <= cnt_other + 1; end
                else if (in_err) begin if (cnt_err != CNT_MAX) cnt_err <= cnt_err + 1; end
                // FIX: noeop (line 126) + 1-byte bad length in the SAME edge: two NBAs to cnt_len, the
                //      last one wins -> only +1. Add both here (this assignment overrides the one above).
                else if (i != LEN(t)-1) begin if (cnt_len != CNT_MAX) cnt_len <= (in_sop && in_msg && cnt_len != CNT_MAX-1) ? cnt_len + 2 : cnt_len + 1; end
                else if (nxt_side_bad) begin if (cnt_side != CNT_MAX) cnt_side <= cnt_side + 1; end
                else if (!out_ready) begin if (cnt_ovf != CNT_MAX) cnt_ovf <= cnt_ovf + 1; end
                else begin
                    out_valid <= 1;
                    out_locate <= nxt_locate ;
                    out_ts <= nxt_ts ;
                    out_ref <= nxt_ref ;
                    out_new_ref <= nxt_new_ref ;
                    out_side <= nxt_side ;
                    out_shares <= nxt_shares ;
                    out_price <= nxt_price ;
                    out_kind <= KIND(t);
                    out_type <= t;
                    out_ts_in <= in_sop ? ts_now : ts_in_r;
                    if (cnt_msg != CNT_MAX) cnt_msg <= cnt_msg + 1;
                end
            end
        end

    end
    end






endmodule









