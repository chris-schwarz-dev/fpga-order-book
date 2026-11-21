`timescale 1ns/1ps
// top_v2 -- M5 "V2 on board": core fed from a BRAM image
// split out of rtl/top_v2.v; the comment-only body is now wiring. Added parameters (all have board
//      defaults): SIM (TB clock instead of the PLL), INIT_FILE, BAUD, STATS_PERIOD, AUTOSTART, PROBE_IDX.
//
// stats_uart value index -> name (copy this list into python/tools/uart_read.py NAMES['m5']):
//   0 n_msgs
//   1 ok  2 unknown  3 dup  4 bad_add  5 bad_qty  6 overfill  7 overcancel  8 map_full  9 no_slot
//  10 p_msg  11 p_other  12 p_len  13 p_side  14 p_err  15 p_ovf  16 filtered
//  17 msgq_high_water  18 max_cycles  19 degraded
//  20 lat_n  21 lat_min  22 lat_max  23 lat_sum_lo  24 lat_sum_hi (bits 47:32)
//  25..25+NB-1 hist[0..NB-1]
//  then for k = 0..4: bid_price_k bid_agg_k (low 32) bid_cnt_k, then the same for the asks (0 = no level)
module top_v2 #(
    parameter SLOT_W = 10, parameter N = 16, parameter B_W = 9, parameter WAYS = 4,
    parameter REPLAY_DEPTH = 16384, parameter GAP = 0,
    parameter CORE_HZ = 125_000_000,            // must match the generated PLL and the nextpnr result
    parameter SIM = 0,                          // 1: core_clk = clk25 (no EHXPLLL in simulation)
    parameter INIT_FILE = "replay.hex",
    parameter BAUD = 115_200,
    parameter STATS_PERIOD = CORE_HZ,           // 1 s between blocks
    parameter AUTOSTART = CORE_HZ,              // play once by itself, 1 s after reset
    parameter PROBE_IDX = 100                   // message whose first byte .. done is shown on `probe`
)(
    input  wire clk25,                          // P6
    input  wire btn_n,                          // R7, active low: press = start the replay
    output wire uart_tx,                        // T6 (J19 DATA_LED-)
    output wire probe,                          // scope: high from the first byte of message PROBE_IDX to its done_valid
    output wire [2:0] dbg                       // scope: {core_clk / 16, done toggle, message-start toggle}
);
    localparam TS_W = 32, CNT_W = 32, NB = 16, DUMP = 5;
    localparam E_W = 4 * SLOT_W + 66;
    localparam NV  = 25 + NB + 2 * 3 * DUMP;    // = 71

    wire core_clk, locked;
    generate if (SIM) begin : g_sim
        assign core_clk = clk25;
        reg [3:0] lk = 0;                       // fake "PLL locked" a few cycles after start
        always @(posedge clk25) if (!lk[3]) lk <= lk + 1'b1;
        assign locked = lk[3];
    end else begin : g_pll
        pll_core u_pll (.clkin(clk25), .clkout0(core_clk), .locked(locked));   // port names: as ecppll writes them
    end endgenerate
    wire rst;
    reset_sync u_rst (.clk(core_clk), .arst_in(!locked), .rst_out(rst));

    // ---- start: button (2-flop sync + rising edge) or once automatically AUTOSTART cycles after reset
    wire ready, r_busy;                         // declared here: used by the start logic below
    wire btn;
    bit_sync #(.STAGES(2)) u_btn (.clk(core_clk), .d_in(!btn_n), .q_out(btn));
    reg btn_d, auto_done;
    reg [31:0] auto_cnt;
    reg start;
    always @(posedge core_clk) begin
        start <= 0;
        btn_d <= btn;
        if (rst) begin
            auto_cnt <= 0;
            auto_done <= 0;
            btn_d <= 0;
        end
        // Only start when the core can take messages: before `ready` (order_map clearing its buckets) the
        // first messages pile up in msg_fifo (seen in sim: latency 313 cycles, msgq_high_water 9) and a
        // bigger map would overflow it (p_ovf = lost messages). A start while the replay runs is ignored.
        else if (ready && !r_busy) begin
            if (btn && !btn_d) start <= 1;
            if (!auto_done) begin
                auto_cnt <= auto_cnt + 1;
                if (auto_cnt == AUTOSTART - 1) begin
                    start <= 1;
                    auto_done <= 1;
                end
            end
        end
    end

    // ---- timestamp, replay, core
    wire [TS_W-1:0] ts_now;
    ts_counter #(.TS_W(TS_W)) u_ts (.clk(core_clk), .rst(rst), .ts(ts_now));

    wire [7:0] r_data;  wire r_valid, r_sop, r_eop, r_err, r_done;  wire [31:0] n_msgs;
    replay_bram #(.DEPTH(REPLAY_DEPTH), .INIT_FILE(INIT_FILE), .GAP(GAP)) u_replay (
        .clk(core_clk), .rst(rst), .start(start),
        .out_data(r_data), .out_valid(r_valid), .out_sop(r_sop), .out_eop(r_eop), .out_err(r_err),
        .busy(r_busy), .done(r_done), .n_msgs(n_msgs));

    wire            done_valid, bid_vld, ask_vld, degraded;
    wire [2:0]      done_kind;
    wire [3:0]      done_result;
    wire [TS_W-1:0] done_ts_in, done_ts_out;
    wire [4:0]      done_cycles, max_cycles;
    wire [31:0]     bid_price, ask_price;
    wire [32+SLOT_W-1:0] bid_agg, ask_agg;
    wire [N*E_W-1:0] bid_levels, ask_levels;
    wire [CNT_W-1:0] p_msg, p_other, p_len, p_side, p_err, p_ovf, filtered;
    wire [CNT_W-1:0] c_ok, c_unknown, c_dup, c_bad_add, c_bad_qty, c_overfill, c_overcancel, c_map_full, c_no_slot;
    wire [4:0]      msgq_high_water;            // $clog2(MSGQ_DEPTH = 16) + 1 bits

    core_top #(.SLOT_W(SLOT_W), .N(N), .B_W(B_W), .WAYS(WAYS), .TS_W(TS_W), .CNT_W(CNT_W)) u_core (
        .clk(core_clk), .rst(rst), .ts_now(ts_now),
        .in_data(r_data), .in_valid(r_valid), .in_sop(r_sop), .in_eop(r_eop), .in_err(r_err),
        .filter_en(1'b0), .filter_locate(16'd0),
        .done_valid(done_valid), .done_kind(done_kind), .done_result(done_result),
        .done_ts_in(done_ts_in), .done_ts_out(done_ts_out), .done_cycles(done_cycles),
        .bid_vld(bid_vld), .bid_price(bid_price), .bid_agg(bid_agg),
        .ask_vld(ask_vld), .ask_price(ask_price), .ask_agg(ask_agg),
        .bid_levels(bid_levels), .ask_levels(ask_levels), .ready(ready), .degraded(degraded),
        .cnt_msg(p_msg), .cnt_other(p_other), .cnt_len(p_len), .cnt_side(p_side), .cnt_err(p_err),
        .cnt_ovf(p_ovf), .cnt_filtered(filtered), .msgq_high_water(msgq_high_water),
        .cnt_ok(c_ok), .cnt_unknown(c_unknown), .cnt_dup(c_dup), .cnt_bad_add(c_bad_add),
        .cnt_bad_qty(c_bad_qty), .cnt_overfill(c_overfill), .cnt_overcancel(c_overcancel),
        .cnt_map_full(c_map_full), .cnt_no_slot(c_no_slot), .max_cycles(max_cycles));

    wire [31:0] lat_n, lat_min, lat_max;  wire [47:0] lat_sum;  wire [NB*32-1:0] hist;
    latency_readout #(.TS_W(TS_W), .NB(NB), .BIN_SHIFT(2)) u_lat (
        .clk(core_clk), .rst(rst), .done_valid(done_valid), .done_ts_in(done_ts_in), .done_ts_out(done_ts_out),
        .n(lat_n), .lat_min(lat_min), .lat_max(lat_max), .lat_sum(lat_sum), .hist(hist));

    // ---- probe: high from the sop of message PROBE_IDX (as the parser sees it) to its done_valid.
    //      Width = (done_ts_out - done_ts_in) + 1 cycle: ts_out is sampled in S_DONE, done_valid is
    //      the cycle after. The TB checks exactly that; on the scope it is the "+-1 cycle" tolerance of the comparison.
    reg [31:0] sop_cnt, done_cnt;
    reg        probe_r;
    always @(posedge core_clk) begin
        if (rst || start) begin
            sop_cnt <= 0;
            done_cnt <= 0;
            probe_r <= 0;
        end
        else begin
            if (r_valid && r_sop) begin
                sop_cnt <= sop_cnt + 1;
                if (sop_cnt == PROBE_IDX) probe_r <= 1;
            end
            if (done_valid) begin
                done_cnt <= done_cnt + 1;
                if (done_cnt == PROBE_IDX) probe_r <= 0;
            end
        end
    end
    assign probe = probe_r;

    // ---- stats: index list in the header comment
    wire [NV*32-1:0] values;
    assign values[0*32 +: 32]  = n_msgs;
    assign values[1*32 +: 32]  = c_ok;
    assign values[2*32 +: 32]  = c_unknown;
    assign values[3*32 +: 32]  = c_dup;
    assign values[4*32 +: 32]  = c_bad_add;
    assign values[5*32 +: 32]  = c_bad_qty;
    assign values[6*32 +: 32]  = c_overfill;
    assign values[7*32 +: 32]  = c_overcancel;
    assign values[8*32 +: 32]  = c_map_full;
    assign values[9*32 +: 32]  = c_no_slot;
    assign values[10*32 +: 32] = p_msg;
    assign values[11*32 +: 32] = p_other;
    assign values[12*32 +: 32] = p_len;
    assign values[13*32 +: 32] = p_side;
    assign values[14*32 +: 32] = p_err;
    assign values[15*32 +: 32] = p_ovf;
    assign values[16*32 +: 32] = filtered;
    assign values[17*32 +: 32] = {27'd0, msgq_high_water};
    assign values[18*32 +: 32] = {27'd0, max_cycles};
    assign values[19*32 +: 32] = {31'd0, degraded};
    assign values[20*32 +: 32] = lat_n;
    assign values[21*32 +: 32] = lat_min;
    assign values[22*32 +: 32] = lat_max;
    assign values[23*32 +: 32] = lat_sum[31:0];
    assign values[24*32 +: 32] = {16'd0, lat_sum[47:32]};
    assign values[25*32 +: NB*32] = hist;
    genvar g;
    generate for (g = 0; g < DUMP; g = g + 1) begin : g_book
        // level entry = {vld, price, agg, head, tail, cnt}  (level_book.levels)
        wire [E_W-1:0] eb = bid_levels[g*E_W +: E_W];
        wire [E_W-1:0] ea = ask_levels[g*E_W +: E_W];
        assign values[(25+NB+3*g+0)*32 +: 32] = eb[E_W-1] ? eb[4*SLOT_W+33 +: 32] : 32'd0;
        assign values[(25+NB+3*g+1)*32 +: 32] = eb[E_W-1] ? eb[3*SLOT_W+1 +: 32]  : 32'd0;
        assign values[(25+NB+3*g+2)*32 +: 32] = eb[E_W-1] ? {{(31-SLOT_W){1'b0}}, eb[0 +: SLOT_W+1]} : 32'd0;
        assign values[(25+NB+3*DUMP+3*g+0)*32 +: 32] = ea[E_W-1] ? ea[4*SLOT_W+33 +: 32] : 32'd0;
        assign values[(25+NB+3*DUMP+3*g+1)*32 +: 32] = ea[E_W-1] ? ea[3*SLOT_W+1 +: 32]  : 32'd0;
        assign values[(25+NB+3*DUMP+3*g+2)*32 +: 32] = ea[E_W-1] ? {{(31-SLOT_W){1'b0}}, ea[0 +: SLOT_W+1]} : 32'd0;
    end endgenerate

    stats_uart #(.NV(NV), .CLK_HZ(CORE_HZ), .BAUD(BAUD), .PERIOD(STATS_PERIOD)) u_stats (
        .clk(core_clk), .rst(rst), .values(values), .tx(uart_tx));

    // ---- more scope outputs (docs/scope_plan.md). Toggles instead of pulses: a 1-cycle pulse is only 8 ns wide
    //      at 125 MHz, a toggle is a square wave whose half period is the message period.
    //      dbg[0] toggles when a message starts entering the core, dbg[1] when the engine finished one,
    //      dbg[2] = core_clk / 16 (frequency reference for converting cycles to ns).
    reg       sop_tog, done_tog;
    reg [3:0] clk_div;
    always @(posedge core_clk) begin
        if (rst) begin
            sop_tog <= 0;
            done_tog <= 0;
            clk_div <= 0;
        end
        else begin
            clk_div <= clk_div + 1'b1;
            if (r_valid && r_sop) sop_tog <= ~sop_tog;
            if (done_valid)       done_tog <= ~done_tog;
        end
    end
    assign dbg = {clk_div[3], done_tog, sop_tog};
endmodule
