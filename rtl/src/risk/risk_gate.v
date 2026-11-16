`timescale 1ns/1ps
// risk_gate -- pre-trade check, one register stage (spec: docs/specs/risk_gate.md)
// A request (side, price, qty) is checked against fixed limits and the current top of book; the answer
// (pass / reject + reason) is registered, so it is valid exactly ONE cycle after req_valid.
// First failing rule wins (priority = table order in the spec): 1 KILL, 2 BAD_QTY, 3 BAD_PRICE, 4 NO_REF, 5 COLLAR.
// Collar is one-sided: a buy may not be priced above ask + COLLAR, a sell not below bid - COLLAR.
// Both sums are done with one extra bit so they cannot wrap around.
module risk_gate #(
    parameter PRICE_W = 32,
    parameter QTY_W   = 32,
    parameter CNT_W   = 32,
    parameter [QTY_W-1:0]   MAX_QTY   = 10_000,
    parameter [PRICE_W-1:0] COLLAR    = 5_000,
    parameter [PRICE_W-1:0] MIN_PRICE = 1,
    parameter [PRICE_W-1:0] MAX_PRICE = 32'h000F_FFFF
)(
    input  wire               clk,
    input  wire               rst,
    input  wire               kill,
    input  wire               req_valid,
    input  wire               req_side,          // 0 = buy, 1 = sell
    input  wire [PRICE_W-1:0] req_price,
    input  wire [QTY_W-1:0]   req_qty,
    input  wire               bid_vld,
    input  wire               ask_vld,
    input  wire [PRICE_W-1:0] bid_price,
    input  wire [PRICE_W-1:0] ask_price,
    output reg                dec_valid,
    output reg                dec_pass,
    output reg  [3:0]         dec_reason,        // 0 pass, 1 kill, 2 qty, 3 price, 4 no ref, 5 collar
    output reg  [CNT_W-1:0]   cnt_pass, cnt_kill, cnt_qty, cnt_price, cnt_noref, cnt_collar
);
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    function [CNT_W-1:0] inc(input [CNT_W-1:0] c);
        inc = (c == CNT_MAX) ? c : c + 1'b1;
    endfunction

    wire q_bad   = (req_qty == 0) || (req_qty > MAX_QTY);
    wire p_bad   = (req_price < MIN_PRICE) || (req_price > MAX_PRICE);
    wire has_ref = req_side ? bid_vld : ask_vld;

    // one bit wider than a price: ask + COLLAR / req + COLLAR cannot overflow
    wire [PRICE_W:0] buy_limit  = {1'b0, ask_price} + {1'b0, COLLAR};
    wire [PRICE_W:0] sell_floor = {1'b0, req_price} + {1'b0, COLLAR};
    wire collar_bad = req_side ? (sell_floor < {1'b0, bid_price})
                               : ({1'b0, req_price} > buy_limit);

    reg [3:0] reason;
    always @(*) begin
        if (kill)            reason = 4'd1;
        else if (q_bad)      reason = 4'd2;
        else if (p_bad)      reason = 4'd3;
        else if (!has_ref)   reason = 4'd4;
        else if (collar_bad) reason = 4'd5;
        else                 reason = 4'd0;
    end

    always @(posedge clk) begin
        dec_valid <= 0;
        if (rst) begin
            dec_pass   <= 0;
            dec_reason <= 0;
            cnt_pass <= 0;  cnt_kill <= 0;  cnt_qty <= 0;
            cnt_price <= 0; cnt_noref <= 0; cnt_collar <= 0;
        end
        else if (req_valid) begin
            dec_valid  <= 1;
            dec_pass   <= (reason == 4'd0);
            dec_reason <= reason;
            case (reason)
                4'd0: cnt_pass   <= inc(cnt_pass);
                4'd1: cnt_kill   <= inc(cnt_kill);
                4'd2: cnt_qty    <= inc(cnt_qty);
                4'd3: cnt_price  <= inc(cnt_price);
                4'd4: cnt_noref  <= inc(cnt_noref);
                default: cnt_collar <= inc(cnt_collar);
            endcase
        end
    end
endmodule
