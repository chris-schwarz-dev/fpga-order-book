`timescale 1ns/1ps
// core_top: itch_parser -> symbol filter -> msg_fifo -> book_engine (spec: docs/specs/core_top.md)
// FIX: whole file translated from the condensed pseudocode. Verilog needs an ANSI port list with
//      direction + width per port, "parameter" on each parameter, every submodule port named, and
//      every internal net declared (an undeclared name becomes an implicit 1-bit wire = silent bug).
module core_top #(
    parameter SLOT_W = 10,
    parameter N = 16,
    parameter B_W = 9,
    parameter WAYS = 4,
    parameter TS_W = 32,
    parameter CNT_W = 16,
    parameter MSGQ_DEPTH = 16                       // power of 2 (sync_fifo), size it from msgq_high_water
)(
    input  wire             clk,
    input  wire             rst,
    input  wire [TS_W-1:0]  ts_now,
    input  wire [7:0]       in_data,
    input  wire             in_valid,
    input  wire             in_sop,
    input  wire             in_eop,
    input  wire             in_err,
    input  wire             filter_en,              // 0 = every locate goes into the one book
    input  wire [15:0]      filter_locate,
    // done_*
    output wire             done_valid,
    output wire [2:0]       done_kind,
    output wire [3:0]       done_result,
    output wire [TS_W-1:0]  done_ts_in,
    output wire [TS_W-1:0]  done_ts_out,
    output wire [4:0]       done_cycles,
    // bid_* / ask_*
    output wire             bid_vld,
    output wire [31:0]      bid_price,
    output wire [32+SLOT_W-1:0] bid_agg,
    output wire             ask_vld,
    output wire [31:0]      ask_price,
    output wire [32+SLOT_W-1:0] ask_agg,
    // bid_levels / ask_levels
    output wire [N*(4*SLOT_W+66)-1:0] bid_levels,
    output wire [N*(4*SLOT_W+66)-1:0] ask_levels,
    output wire             ready,
    output wire             degraded,
    // cnt_msg..cnt_ovf (parser)
    output wire [CNT_W-1:0] cnt_msg,
    output wire [CNT_W-1:0] cnt_other,
    output wire [CNT_W-1:0] cnt_len,
    output wire [CNT_W-1:0] cnt_side,
    output wire [CNT_W-1:0] cnt_err,
    output wire [CNT_W-1:0] cnt_ovf,
    output reg  [CNT_W-1:0] cnt_filtered,
    output reg  [$clog2(MSGQ_DEPTH):0] msgq_high_water,   // same width as sync_fifo.count
    // counters (engine)
    output wire [CNT_W-1:0] cnt_ok,
    output wire [CNT_W-1:0] cnt_unknown,
    output wire [CNT_W-1:0] cnt_dup,
    output wire [CNT_W-1:0] cnt_bad_add,
    output wire [CNT_W-1:0] cnt_bad_qty,
    output wire [CNT_W-1:0] cnt_overfill,
    output wire [CNT_W-1:0] cnt_overcancel,
    output wire [CNT_W-1:0] cnt_map_full,
    output wire [CNT_W-1:0] cnt_no_slot,
    output wire [4:0]       max_cycles
);
    localparam MSG_W = 3 + 64 + 64 + 1 + 32 + 32 + TS_W;      // kind ref new_ref side shares price ts_in
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};

    // FIX: declare the nets between the blocks
    wire             p_valid;
    wire [2:0]       p_kind;
    wire [7:0]       p_type;
    wire [15:0]      p_locate;
    wire [47:0]      p_ts;
    wire [63:0]      p_ref, p_new_ref;
    wire             p_side;
    wire [31:0]      p_shares, p_price;
    wire [TS_W-1:0]  p_ts_in;

    wire             q_full, q_empty, q_rd_valid, q_pop;
    wire [MSG_W-1:0] q_rd_data;
    wire [$clog2(MSGQ_DEPTH):0] q_count;

    itch_parser #(.TS_W(TS_W), .CNT_W(CNT_W)) u_parser (
        .clk(clk), .rst(rst),
        .in_data(in_data), .in_valid(in_valid), .in_sop(in_sop), .in_eop(in_eop), .in_err(in_err),
        .ts_now(ts_now), .out_ready(!q_full),
        .out_valid(p_valid), .out_kind(p_kind), .out_type(p_type), .out_locate(p_locate), .out_ts(p_ts),
        .out_ref(p_ref), .out_new_ref(p_new_ref), .out_side(p_side), .out_shares(p_shares),
        .out_price(p_price), .out_ts_in(p_ts_in),
        .cnt_msg(cnt_msg), .cnt_other(cnt_other), .cnt_len(cnt_len), .cnt_side(cnt_side),
        .cnt_err(cnt_err), .cnt_ovf(cnt_ovf));

    // symbol_filter: 2 lines, no module
    wire pass = !filter_en || (p_locate == filter_locate);
    wire q_wr = p_valid && pass;            // parser already dropped the record if q_full (cnt_ovf)

    sync_fifo #(.DATA_W(MSG_W), .DEPTH(MSGQ_DEPTH)) u_msgq (
        .clk(clk), .rst(rst),               // FIX: clk/rst were not connected
        .wr_en(q_wr), .wr_data({p_kind, p_ref, p_new_ref, p_side, p_shares, p_price, p_ts_in}),
        .rd_en(q_pop), .full(q_full), .rd_data(q_rd_data), .rd_valid(q_rd_valid),
        .empty(q_empty), .count(q_count));

    // FIX: slices of q_rd_data. Unpacked with the SAME concatenation as the pack above, so the field
    //      order is written once and the offsets cannot drift (no hand-counted [MSG_W-133 -: 32]).
    wire [2:0]      f_kind;
    wire [63:0]     f_ref, f_new_ref;
    wire            f_side;
    wire [31:0]     f_shares, f_price;
    wire [TS_W-1:0] f_ts_in;
    assign {f_kind, f_ref, f_new_ref, f_side, f_shares, f_price, f_ts_in} = q_rd_data;

    book_engine #(.SLOT_W(SLOT_W), .N(N), .B_W(B_W), .WAYS(WAYS), .TS_W(TS_W), .CNT_W(CNT_W)) u_engine (
        .clk(clk), .rst(rst), .ts_now(ts_now),
        .msg_empty(q_empty), .msg_pop(q_pop), .msg_valid(q_rd_valid),
        .msg_kind(f_kind), .msg_ref(f_ref), .msg_new_ref(f_new_ref), .msg_side(f_side),
        .msg_shares(f_shares), .msg_price(f_price), .msg_ts_in(f_ts_in),
        // everything else straight to ports
        .done_valid(done_valid), .done_kind(done_kind), .done_result(done_result),
        .done_ts_in(done_ts_in), .done_ts_out(done_ts_out), .done_cycles(done_cycles),
        .bid_vld(bid_vld), .bid_price(bid_price), .bid_agg(bid_agg),
        .ask_vld(ask_vld), .ask_price(ask_price), .ask_agg(ask_agg),
        .bid_levels(bid_levels), .ask_levels(ask_levels),
        .ready(ready), .degraded(degraded),
        .cnt_ok(cnt_ok), .cnt_unknown(cnt_unknown), .cnt_dup(cnt_dup), .cnt_bad_add(cnt_bad_add),
        .cnt_bad_qty(cnt_bad_qty), .cnt_overfill(cnt_overfill), .cnt_overcancel(cnt_overcancel),
        .cnt_map_full(cnt_map_full), .cnt_no_slot(cnt_no_slot), .max_cycles(max_cycles));

    // FIX: "if rst:" / "else:" / "inc()" are pseudocode -> if/else with begin/end, saturating increment
    always @(posedge clk) begin
        if (rst) begin
            cnt_filtered <= 0;
            msgq_high_water <= 0;
        end
        else begin
            if (p_valid && !pass && cnt_filtered != CNT_MAX)  cnt_filtered <= cnt_filtered + 1;
            if (q_count > msgq_high_water)                      msgq_high_water <= q_count;
        end
    end
endmodule
