`timescale 1ns/1ps
// top_v1 -- M7 "V1 end to end". Wiring + clock/reset plumbing only.
//
//   port A (rx_clk, from the PHY): rgmii_rx_phy -> eth_mac -> eth_udp_rx -> moldudp64_rx
//   rx_to_core (async FIFO rx_clk -> core_clk)
//   core_clk: ts_counter, core_top, latency_readout
//   events: one record per done_valid -> event_formatter -> udp_tx -> eth_mac_tx -> rgmii_tx_phy (port B)
//   debug: stats_uart; the rx-domain counters cross over by a req/ack snapshot (never as a raw bus)
//
// Design decisions:
//   0.1 port A = eth 0 (RX only), port B = eth 1 (TX only)
//   0.2 TX runs on core_clk (no core -> TX async FIFO)
//   0.3 ts_in = when the first byte leaves the RX FIFO (core time base); the RX path is measured separately
//   0.4 record type 0x02 per processed message: reason = {0, done_kind, done_result},
//       price field = best bid price, qty field = best ask price (0 = no level), side = 0
//
// SIM = 1: no PLL; the clk25 PIN IS USED DIRECTLY AS core_clk, so the TB drives it at the core rate (~125 MHz).
//
// stats_uart value index -> name:
//    0 rx_mac_ok   1 rx_mac_crc   2 rx_udp_ok   3 mold_pkt   4 mold_gap   5 mold_lost   6 rxq_ovf
//    7 mold_expected_seq (low 32)                                       (0..7: rx snapshot, see section 3)
//    8 p_msg   9 p_err  10 p_len  11 p_ovf  12 c_ok  13 c_unknown  14 msgq_high_water  15 max_cycles
//   16 lat_n  17 lat_min  18 lat_max  19 lat_sum_lo  20 lat_sum_hi
//   21 ev_events  22 ev_dropped  23 udp_tx_pkts  24 mac_tx_frames  25 mac_tx_drop  26 snapshots
module top_v1 #(
    parameter SLOT_W = 10, parameter N = 16, parameter B_W = 9, parameter WAYS = 4,
    parameter SIM = 0,
    parameter CORE_HZ = 125_000_000,
    parameter DELAY_TAPS = 80,                  // rgmii_rx_phy: 80 x 25 ps = 2 ns RX clock delay; not yet confirmed on the board
    parameter TXC_SHIFT = 0,                    // rgmii_tx_phy: 1 only if the PHY does not delay TXC
    parameter RXQ_DEPTH = 2048,
    parameter BAUD = 115_200,
    parameter STATS_PERIOD = CORE_HZ,
    parameter SNAP_PERIOD = 4096,               // core cycles between rx-counter snapshots
    parameter PROBE_IDX = 100,
    // port A identity (= python/send_data.py defaults), port B: board -> PC
    parameter [47:0] MY_MAC  = 48'h02_00_00_00_00_02,
    parameter [31:0] MY_IP   = 32'hC0_A8_0A_02,
    parameter [15:0] MY_PORT = 16'd6000,
    parameter [47:0] PC_MAC  = 48'h02_00_00_00_00_01,
    parameter [31:0] PC_IP   = 32'hC0_A8_0A_01,
    parameter [15:0] EV_PORT = 16'd6001
)(
    input  wire       clk25,
    input  wire       btn_n,                    // active low: reset
    input  wire       a_rxc,
    input  wire       a_rx_ctl,
    input  wire [3:0] a_rxd,
    output wire       b_txc,
    output wire       b_tx_ctl,
    output wire [3:0] b_txd,
    output wire       uart_tx,
    output wire       probe,                     // scope: first byte of message PROBE_IDX in the core .. its done_valid
    output wire [2:0] dbg                        // scope: {TX frame active (port B), done toggle, RX frame active (port A)}
);
    localparam TS_W = 32, CNT_W = 32, NB = 16, NV = 27, NRX = 8, REC_LEN = 32;
    localparam E_W = 4 * SLOT_W + 66;

    // ================= clocks and resets =================
    wire core_clk, locked;
    generate if (SIM) begin : g_sim
        assign core_clk = clk25;
        reg [3:0] lk = 0;
        always @(posedge clk25) if (!lk[3]) lk <= lk + 1'b1;
        assign locked = lk[3];
    end else begin : g_pll
        pll_core u_pll (.clkin(clk25), .clkout0(core_clk), .locked(locked));
    end endgenerate

    wire rx_clk;
    wire arst = !locked || !btn_n;              // async assert, each reset_sync releases in its own domain
    wire rst, rst_rx;
    reset_sync u_rst_core (.clk(core_clk), .arst_in(arst), .rst_out(rst));
    reset_sync u_rst_rx   (.clk(rx_clk),   .arst_in(arst), .rst_out(rst_rx));

    // ================= port A, rx_clk =================
    wire [7:0] g_data;  wire g_dv, g_er;
    rgmii_rx_phy #(.DELAY_TAPS(DELAY_TAPS), .SIM(SIM)) u_rx_phy (
        .rgmii_rxc(a_rxc), .rgmii_rx_ctl(a_rx_ctl), .rgmii_rxd(a_rxd),
        .rx_clk(rx_clk), .rx_data(g_data), .rx_dv(g_dv), .rx_er(g_er));

    wire [7:0] m_data;  wire m_valid, m_sop, m_eop, m_err;
    wire [CNT_W-1:0] mac_ok, mac_crc, mac_runt, mac_long, mac_rxer, mac_pre;
    eth_mac #(.CNT_W(CNT_W)) u_mac_rx (.clk(rx_clk), .rst(rst_rx), .rx_data(g_data), .rx_dv(g_dv), .rx_er(g_er),
        .out_data(m_data), .out_valid(m_valid), .out_sop(m_sop), .out_eop(m_eop), .out_err(m_err),
        .cnt_ok(mac_ok), .cnt_crc(mac_crc), .cnt_runt(mac_runt), .cnt_long(mac_long),
        .cnt_rxer(mac_rxer), .cnt_pre(mac_pre));

    wire [7:0] u_data;  wire u_valid, u_sop, u_eop, u_err;
    wire [CNT_W-1:0] udp_ok, udp_not_mine, udp_not_ip, udp_csum, udp_port, udp_len, udp_mac_err;
    eth_udp_rx #(.MY_MAC(MY_MAC), .MY_IP(MY_IP), .MY_PORT(MY_PORT), .CNT_W(CNT_W)) u_udp_rx (
        .clk(rx_clk), .rst(rst_rx),
        .in_data(m_data), .in_valid(m_valid), .in_sop(m_sop), .in_eop(m_eop), .in_err(m_err),
        .out_data(u_data), .out_valid(u_valid), .out_sop(u_sop), .out_eop(u_eop), .out_err(u_err),
        .cnt_ok(udp_ok), .cnt_not_mine(udp_not_mine), .cnt_not_ip(udp_not_ip), .cnt_csum(udp_csum),
        .cnt_port(udp_port), .cnt_len(udp_len), .cnt_mac_err(udp_mac_err));

    wire [7:0] i_data;  wire i_valid, i_sop, i_eop, i_err;
    wire [63:0] mold_seq, mold_expected;  wire mold_locked;
    wire [CNT_W-1:0] mold_pkt, mold_hb, mold_eos, mold_gap, mold_dup, mold_session, mold_trunc, mold_trail, mold_errp;
    wire [31:0] mold_lost;
    moldudp64_rx #(.CNT_W(CNT_W)) u_mold (.clk(rx_clk), .rst(rst_rx),
        .in_data(u_data), .in_valid(u_valid), .in_sop(u_sop), .in_eop(u_eop), .in_err(u_err),
        .out_data(i_data), .out_valid(i_valid), .out_sop(i_sop), .out_eop(i_eop), .out_err(i_err),
        .out_seq(mold_seq), .expected_seq(mold_expected), .locked(mold_locked),
        .cnt_pkt(mold_pkt), .cnt_hb(mold_hb), .cnt_eos(mold_eos), .cnt_gap(mold_gap), .cnt_dup_pkt(mold_dup),
        .cnt_session(mold_session), .cnt_trunc(mold_trunc), .cnt_trail(mold_trail), .cnt_err_pkt(mold_errp),
        .cnt_lost(mold_lost));

    // ================= rx_clk -> core_clk =================
    wire [7:0] c_data;  wire c_valid, c_sop, c_eop, c_err;
    wire [CNT_W-1:0] rxq_ovf;
    rx_to_core #(.DEPTH(RXQ_DEPTH), .CNT_W(CNT_W)) u_rxq (
        .rx_clk(rx_clk), .rx_rst(rst_rx),
        .in_data(i_data), .in_valid(i_valid), .in_sop(i_sop), .in_eop(i_eop), .in_err(i_err), .cnt_ovf(rxq_ovf),
        .core_clk(core_clk), .core_rst(rst),
        .out_data(c_data), .out_valid(c_valid), .out_sop(c_sop), .out_eop(c_eop), .out_err(c_err));

    // ================= core_clk =================
    wire [TS_W-1:0] ts_now;
    ts_counter #(.TS_W(TS_W)) u_ts (.clk(core_clk), .rst(rst), .ts(ts_now));

    wire            done_valid, bid_vld, ask_vld, degraded, ready;
    wire [2:0]      done_kind;
    wire [3:0]      done_result;
    wire [TS_W-1:0] done_ts_in, done_ts_out;
    wire [4:0]      done_cycles, max_cycles;
    wire [31:0]     bid_price, ask_price;
    wire [32+SLOT_W-1:0] bid_agg, ask_agg;
    wire [N*E_W-1:0] bid_levels, ask_levels;
    wire [CNT_W-1:0] p_msg, p_other, p_len, p_side, p_err, p_ovf, filtered;
    wire [CNT_W-1:0] c_ok, c_unknown, c_dup, c_bad_add, c_bad_qty, c_overfill, c_overcancel, c_map_full, c_no_slot;
    wire [4:0]      msgq_high_water;

    core_top #(.SLOT_W(SLOT_W), .N(N), .B_W(B_W), .WAYS(WAYS), .TS_W(TS_W), .CNT_W(CNT_W)) u_core (
        .clk(core_clk), .rst(rst), .ts_now(ts_now),
        .in_data(c_data), .in_valid(c_valid), .in_sop(c_sop), .in_eop(c_eop), .in_err(c_err),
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

    // ================= events -> port B (core_clk, decision 0.2) =================
    wire        ev_ready;
    wire [7:0]  p_data;  wire p_valid, p_sop, p_eop, p_ready;
    wire [31:0] ev_events, ev_dropped;
    event_formatter #(.REC_LEN(REC_LEN), .TS_W(TS_W)) u_ev (.clk(core_clk), .rst(rst),
        .ev_valid(done_valid), .ev_type(8'h02), .ev_reason({1'b0, done_kind, done_result}),
        .ev_side(1'b0), .ev_kill(1'b0), .ev_ts_in(done_ts_in), .ev_ts_out(done_ts_out),
        .ev_price(bid_vld ? bid_price : 32'd0), .ev_qty(ask_vld ? ask_price : 32'd0),
        .ev_ready(ev_ready),
        .pay_data(p_data), .pay_valid(p_valid), .pay_sop(p_sop), .pay_eop(p_eop), .pay_ready(p_ready),
        .cnt_events(ev_events), .cnt_dropped(ev_dropped));

    wire [7:0] f_data;  wire f_valid, f_sop, f_eop, f_ready;
    wire [15:0] udp_tx_pkts, udp_tx_err;
    udp_tx #(.DST_MAC(PC_MAC), .SRC_MAC(MY_MAC), .DST_IP(PC_IP), .SRC_IP(MY_IP),
             .SRC_PORT(EV_PORT), .DST_PORT(EV_PORT), .PAY_LEN(REC_LEN)) u_udp_tx (
        .clk(core_clk), .rst(rst),
        .pay_data(p_data), .pay_valid(p_valid), .pay_sop(p_sop), .pay_eop(p_eop), .pay_ready(p_ready),
        .out_data(f_data), .out_valid(f_valid), .out_sop(f_sop), .out_eop(f_eop), .out_ready(f_ready),
        .cnt_pkts(udp_tx_pkts), .cnt_err(udp_tx_err));

    wire [7:0] t_data;  wire t_en;
    wire [15:0] mac_tx_frames, mac_tx_drop;
    eth_mac_tx #(.CNT_W(16)) u_mac_tx (.clk(core_clk), .rst(rst),
        .in_data(f_data), .in_valid(f_valid), .in_sop(f_sop), .in_eop(f_eop), .in_ready(f_ready),
        .tx_data(t_data), .tx_en(t_en), .cnt_frames(mac_tx_frames), .cnt_drop(mac_tx_drop));

    rgmii_tx_phy #(.SIM(SIM), .TXC_SHIFT(TXC_SHIFT)) u_tx_phy (
        .clk125(core_clk), .clk125_90(core_clk), .tx_data(t_data), .tx_en(t_en), .tx_er(1'b0),
        .rgmii_txc(b_txc), .rgmii_tx_ctl(b_tx_ctl), .rgmii_txd(b_txd));

    // ================= rx counters -> core_clk: req/ack snapshot =================
    // core toggles req; rx sees the change (bit_sync), copies its counters into `rx_hold`, toggles ack;
    // core sees ack (bit_sync) and copies rx_hold, which no longer changes until the next req.
    reg  req_t, ack_seen, ack_t, req_seen;
    wire req_s, ack_s;
    reg  [NRX*32-1:0] rx_hold, rx_snap;
    reg  [31:0] snap_cnt, n_snaps;
    bit_sync #(.STAGES(2)) u_req_sync (.clk(rx_clk),   .d_in(req_t), .q_out(req_s));
    bit_sync #(.STAGES(2)) u_ack_sync (.clk(core_clk), .d_in(ack_t), .q_out(ack_s));

    always @(posedge rx_clk) begin
        if (rst_rx) begin
            ack_t <= 0;
            req_seen <= 0;
        end
        else if (req_s != req_seen) begin          // X right after power-up (bit_sync has no reset) -> false
            req_seen <= req_s;
            ack_t <= ~ack_t;
            rx_hold <= {mold_expected[31:0], rxq_ovf, mold_lost, mold_gap, mold_pkt, udp_ok, mac_crc, mac_ok};
        end
    end

    always @(posedge core_clk) begin
        if (rst) begin
            req_t <= 0;
            ack_seen <= 0;
            snap_cnt <= 0;
            n_snaps <= 0;
            rx_snap <= 0;
        end
        else begin
            snap_cnt <= snap_cnt + 1;
            if (ack_s != ack_seen) begin
                ack_seen <= ack_s;
                rx_snap <= rx_hold;
                n_snaps <= n_snaps + 1;
            end
            if (snap_cnt >= SNAP_PERIOD - 1 && req_t == ack_seen) begin     // previous handshake complete
                snap_cnt <= 0;
                req_t <= ~req_t;
            end
        end
    end

    // ================= probe: sop of message PROBE_IDX entering the core .. its done_valid =================
    reg [31:0] sop_cnt, done_cnt;
    reg        probe_r;
    always @(posedge core_clk) begin
        if (rst) begin
            sop_cnt <= 0;
            done_cnt <= 0;
            probe_r <= 0;
        end
        else begin
            if (c_valid && c_sop) begin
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

    // ================= stats over UART (index list in the header) =================
    wire [NV*32-1:0] values;
    assign values[0 +: NRX*32]  = rx_snap;
    assign values[8*32 +: 32]   = p_msg;
    assign values[9*32 +: 32]   = p_err;
    assign values[10*32 +: 32]  = p_len;
    assign values[11*32 +: 32]  = p_ovf;
    assign values[12*32 +: 32]  = c_ok;
    assign values[13*32 +: 32]  = c_unknown;
    assign values[14*32 +: 32]  = {27'd0, msgq_high_water};
    assign values[15*32 +: 32]  = {27'd0, max_cycles};
    assign values[16*32 +: 32]  = lat_n;
    assign values[17*32 +: 32]  = lat_min;
    assign values[18*32 +: 32]  = lat_max;
    assign values[19*32 +: 32]  = lat_sum[31:0];
    assign values[20*32 +: 32]  = {16'd0, lat_sum[47:32]};
    assign values[21*32 +: 32]  = ev_events;
    assign values[22*32 +: 32]  = ev_dropped;
    assign values[23*32 +: 32]  = {16'd0, udp_tx_pkts};
    assign values[24*32 +: 32]  = {16'd0, mac_tx_frames};
    assign values[25*32 +: 32]  = {16'd0, mac_tx_drop};
    assign values[26*32 +: 32]  = n_snaps;

    stats_uart #(.NV(NV), .CLK_HZ(CORE_HZ), .BAUD(BAUD), .PERIOD(STATS_PERIOD)) u_stats (
        .clk(core_clk), .rst(rst), .values(values), .tx(uart_tx));

    // ================= more scope outputs (docs/scope_plan.md) =================
    //   dbg[0] = rx_dv after the RGMII input stage (port A frame active, rx_clk domain)
    //   dbg[1] = toggles at every done_valid (the engine finished a message)
    //   dbg[2] = tx_en of the TX MAC (port B frame active)
    reg done_tog;
    always @(posedge core_clk) begin
        if (rst) done_tog <= 0;
        else if (done_valid) done_tog <= ~done_tog;
    end
    assign dbg = {t_en, done_tog, g_dv};
endmodule
