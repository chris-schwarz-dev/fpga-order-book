// top_v1_tb -- end-to-end bench for rtl/src/top/top_v1.v (spec: docs/specs/top_v1.md section 5)
// Run: rtl/sim/run_tests.sh top_v1   (PRE: python -m tools.v1_vectors -> build/sim/top_v1_*.hex)
//
// Port A: RGMII words from top_v1_in.hex (send_data.py framing, one ITCH message per frame), driven as DDR
//   with data changing half-way between rxc edges (as in top_m3_tb). rxc = 125 MHz.
// Core: SIM = 1, the clk25 pin is core_clk, driven at a slightly DIFFERENT rate (8.1 ns) than rxc, so the
//   rx -> core FIFO really crosses unrelated clocks.
// Port B: the TB is the PHY: samples b_txd/b_tx_ctl 2 ns after each b_txc edge, rebuilds the bytes, and per
//   frame checks preamble + SFD, FCS (own CRC), Ethernet/IPv4/UDP header fields (dst = PC, port 6001), then
//   the 32-byte record: type 0x02, seq = 0, 1, 2, ... (no drops at this rate), result code, best bid and
//   best ask == oracle after the same message (top_v1_exp.hex), 0 < ts_out - ts_in < 64.
// End: records == messages; internal counters: rx MAC ok == messages, mold gap 0, rxq_ovf 0, events dropped
//   0, MAC TX frames == messages; and the rx-counter SNAPSHOT (CDC path) shows mac_ok == messages.
`timescale 1ns/1ps

module top_v1_tb;
    localparam integer MAXW = 400000, MAXM = 4000;
    localparam PATH = "../../../build/sim/";

    reg clk_core = 0;
    always #4.05 clk_core = ~clk_core;
    reg rxc = 0;
    always #4 rxc = ~rxc;
    reg        btn_n = 1;
    reg        ctl = 0;
    reg [3:0]  rxd = 0;
    wire       b_txc, b_ctl, uart_tx, probe;
    wire [3:0] b_txd;

    top_v1 #(.SIM(1), .STATS_PERIOD(100000000), .SNAP_PERIOD(512)) dut (
        .clk25(clk_core), .btn_n(btn_n), .a_rxc(rxc), .a_rx_ctl(ctl), .a_rxd(rxd),
        .b_txc(b_txc), .b_tx_ctl(b_ctl), .b_txd(b_txd), .uart_tx(uart_tx), .probe(probe));

    reg [9:0]  in_mem [0:MAXW-1];
    reg [31:0] n_mem [0:1];
    reg [67:0] exp_mem [0:MAXM-1];
    integer NW, NM, i, errors = 0, wdone = 0;

    task fail(input [8*48-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 25) $display("FAIL t=%0t %0s: dut=%0d expected=%0d", $time, what, got, exp);
        end
    endtask

    // ---------------- port A driver ----------------
    initial begin : driver
        reg [9:0] x;
        $readmemh({PATH, "top_v1_n.hex"}, n_mem);
        NW = n_mem[0]; NM = n_mem[1];
        if (NW > MAXW || NM > MAXM) begin $display("FAIL: vectors too big"); $finish; end
        $readmemh({PATH, "top_v1_in.hex"}, in_mem, 0, NW - 1);
        $readmemh({PATH, "top_v1_exp.hex"}, exp_mem, 0, NM - 1);
        $display("top_v1_tb: %0d messages, %0d rxc words", NM, NW);
        wait (dut.rst === 1'b0 && dut.rst_rx === 1'b0);
        wait (dut.ready === 1'b1);                           // order_map has cleared its buckets
        repeat (10) @(posedge rxc);
        for (i = 0; i < NW; i = i + 1) begin
            x = in_mem[i];
            @(negedge rxc); #2; rxd = x[3:0]; ctl = x[9];
            @(posedge rxc); #2; rxd = x[7:4]; ctl = x[9] ^ x[8];
        end
        @(negedge rxc); #2; ctl = 0; rxd = 0;
        wdone = 1;
    end

    // ---------------- port B receiver (PHY model) ----------------
    function [31:0] crc_step(input [31:0] c, input [7:0] d);
        integer j;
        begin
            c = c ^ d;
            for (j = 0; j < 8; j = j + 1) c = c[0] ? (c >> 1) ^ 32'hEDB88320 : c >> 1;
            crc_step = c;
        end
    endfunction

    reg [7:0] fb [0:2047];
    integer   fl = 0, nrec = 0, lat_max = 0;
    reg [3:0] lo;  reg en_r = 0, in_frame = 0;
    always @(posedge b_txc) begin
        #2; lo = b_txd; en_r = b_ctl;
    end
    always @(negedge b_txc) begin
        #2;
        if (en_r) begin
            if (!in_frame) begin in_frame = 1; fl = 0; end
            if (fl < 2048) fb[fl] = {b_txd, lo};
            fl = fl + 1;
        end else if (in_frame) begin
            in_frame = 0;
            check_frame;
        end
    end

    function [63:0] be(input integer off, input integer n);
        integer j;
        begin
            be = 0;
            for (j = 0; j < n; j = j + 1) be = {be[55:0], fb[off + j]};
        end
    endfunction

    task check_frame;
        integer j, P;
        reg [31:0] c, fcs, seq, price, qty;
        reg [63:0] t_in, t_out;
        reg [67:0] e;
        begin
            P = 8 + 42;                                       // record offset: preamble/SFD + Eth/IP/UDP headers
            if (fl != 8 + 42 + 32 + 4) fail("port B frame length", fl, 86);
            for (j = 0; j < 7; j = j + 1) if (fb[j] != 8'h55) fail("port B preamble", fb[j], 8'h55);
            if (fb[7] != 8'hD5) fail("port B SFD", fb[7], 8'hD5);
            c = 32'hFFFFFFFF;
            for (j = 8; j < fl - 4; j = j + 1) c = crc_step(c, fb[j]);
            fcs = {fb[fl-1], fb[fl-2], fb[fl-3], fb[fl-4]};
            if (fcs != ~c) fail("port B FCS", fcs, ~c);
            if (be(8, 6) != 48'h02_00_00_00_00_01) fail("dst MAC", be(8, 6), 48'h020000000001);
            if (be(8 + 12, 2) != 16'h0800)        fail("ethertype", be(20, 2), 16'h0800);
            if (be(8 + 14 + 16, 4) != 32'hC0A80A01) fail("dst IP", be(38, 4), 32'hC0A80A01);
            if (be(8 + 34 + 2, 2) != 16'd6001)     fail("dst port", be(44, 2), 6001);
            seq = be(P + 4, 4); t_in = be(P + 8, 8); t_out = be(P + 16, 8);
            price = be(P + 24, 4); qty = be(P + 28, 4);
            if (fb[P] != 8'h02) fail("record type", fb[P], 2);
            if (seq != nrec) fail("record seq (a record was dropped?)", seq, nrec);
            if (nrec < NM) begin
                e = exp_mem[nrec];
                if (fb[P + 1][3:0] != e[67:64]) begin
                    fail("result code", fb[P + 1][3:0], e[67:64]);
                    if (errors <= 25) $display("     ... message %0d", nrec);
                end
                if (price != e[63:32]) fail("best bid price", price, e[63:32]);
                if (qty != e[31:0])    fail("best ask price", qty, e[31:0]);
            end else fail("more records than messages", nrec + 1, NM);
            if (!(t_out > t_in && t_out - t_in < 64)) fail("ts_out - ts_in", t_out - t_in, 0);
            if (t_out - t_in > lat_max) lat_max = t_out - t_in;
            nrec = nrec + 1;
        end
    endtask

    // ---------------- end ----------------
    initial begin
        wait (wdone);
        repeat (3000) @(posedge clk_core);                    // drain + at least one more snapshot
        // !== : an X counter (e.g. a snapshot that never happened) must FAIL, not compare as unknown
        if (nrec !== NM)                     fail("records on port B", nrec, NM);
        if (dut.mac_ok !== NM)               fail("rx MAC cnt_ok", dut.mac_ok, NM);
        if (dut.udp_ok !== NM)               fail("rx UDP cnt_ok", dut.udp_ok, NM);
        if (dut.mold_gap !== 0)              fail("mold cnt_gap", dut.mold_gap, 0);
        if (dut.mold_expected[31:0] !== NM + 1) fail("mold expected_seq", dut.mold_expected[31:0], NM + 1);
        if (dut.rxq_ovf !== 0)               fail("rx FIFO overflow", dut.rxq_ovf, 0);
        if (dut.ev_dropped !== 0)            fail("events dropped", dut.ev_dropped, 0);
        if (dut.mac_tx_frames !== NM)        fail("MAC TX frames", dut.mac_tx_frames, NM);
        if (dut.rx_snap[0 +: 32] !== NM)     fail("snapshot (CDC) mac_ok", dut.rx_snap[0 +: 32], NM);
        if (dut.rx_snap[7*32 +: 32] !== NM + 1) fail("snapshot (CDC) expected_seq", dut.rx_snap[7*32 +: 32], NM + 1);
        $display("  %0d records checked, core latency max %0d cycles, %0d snapshots, lat_min %0d lat_max %0d",
                 nrec, lat_max, dut.n_snaps, dut.lat_min, dut.lat_max);
        if (errors == 0) $display("ALL PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
    initial begin #(8 * (MAXW + 400000)); $display("FAIL: timeout, %0d records", nrec); $finish; end
endmodule
