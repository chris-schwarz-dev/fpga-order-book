`timescale 1ns/1ps
// event_formatter -- one event in, one fixed-size record out (spec: docs/specs/udp_tx.md section 2)
//   record, REC_LEN = 32 bytes, all multi-byte fields big endian:
//     0 type | 1 reason | 2 side | 3 flags (bit0 = kill) | 4..7 seq | 8..15 ts_in | 16..23 ts_out | 24..27 price | 28..31 qty
//   seq = number of records accepted before this one (the first record carries 0); the PC sees a gap when events were dropped.
//   Drop policy: an event that arrives while a record is still being sent is DROPPED and counted (never blocks the core).
//   The record is streamed from a snapshot taken when the event is accepted: gap-free as long as pay_ready stays 1.
// FIX (vs pseudocode): the pseudocode had no declarations/assigns; timestamps are zero-extended to 64 bit.
module event_formatter #(
    parameter REC_LEN = 32,                  // the layout above is 32 bytes: other values truncate / zero-pad
    parameter TS_W    = 32
)(
    input  wire             clk,
    input  wire             rst,
    input  wire             ev_valid,        // one-cycle strobe from the source
    input  wire [7:0]       ev_type,
    input  wire [7:0]       ev_reason,
    input  wire             ev_side,
    input  wire             ev_kill,
    input  wire [TS_W-1:0]  ev_ts_in,
    input  wire [TS_W-1:0]  ev_ts_out,
    input  wire [31:0]      ev_price,
    input  wire [31:0]      ev_qty,
    output wire             ev_ready,        // 1 while idle
    output wire [7:0]       pay_data,
    output wire             pay_valid,
    output wire             pay_sop,
    output wire             pay_eop,
    input  wire             pay_ready,
    output reg  [31:0]      cnt_events,
    output reg  [31:0]      cnt_dropped
);
    reg        busy;
    reg [15:0] idx;
    reg [7:0]  s_type, s_reason;
    reg        s_side, s_kill;
    reg [31:0] s_seq, s_price, s_qty;
    reg [63:0] s_ts_in, s_ts_out;
    reg [31:0] seq;

    wire [255:0] rec = {s_type, s_reason, 7'd0, s_side, 7'd0, s_kill, s_seq,
                        s_ts_in, s_ts_out, s_price, s_qty};

    assign ev_ready  = !busy;
    assign pay_valid = busy;
    assign pay_sop   = busy && (idx == 0);
    assign pay_eop   = busy && (idx == REC_LEN - 1);
    assign pay_data  = (idx < 32) ? rec[(31 - idx) * 8 +: 8] : 8'h00;

    always @(posedge clk) begin
        if (rst) begin
            busy <= 0;
            idx <= 0;
            seq <= 0;
            cnt_events <= 0;
            cnt_dropped <= 0;
        end
        else begin
            if (ev_valid && !busy) begin
                busy <= 1;
                idx <= 0;
                s_type <= ev_type;
                s_reason <= ev_reason;
                s_side <= ev_side;
                s_kill <= ev_kill;
                s_ts_in <= {{(64-TS_W){1'b0}}, ev_ts_in};
                s_ts_out <= {{(64-TS_W){1'b0}}, ev_ts_out};
                s_price <= ev_price;
                s_qty <= ev_qty;
                s_seq <= seq;
                seq <= seq + 1'b1;
                if (cnt_events != 32'hFFFF_FFFF) cnt_events <= cnt_events + 1'b1;
            end
            else if (ev_valid && busy) begin
                if (cnt_dropped != 32'hFFFF_FFFF) cnt_dropped <= cnt_dropped + 1'b1;
            end
            if (busy && pay_ready) begin
                if (idx == REC_LEN - 1) busy <= 0;
                else                    idx <= idx + 1'b1;
            end
        end
    end
endmodule
