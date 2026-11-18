// eth_mac_tx_tb -- self-checking bench for rtl/src/eth/eth_mac_tx.v (spec: docs/specs/eth_tx.md section 3)
// Run: rtl/sim/run_tests.sh eth_mac_tx
//
// Source: a udp_tx-like producer (registered valid, holds its byte until in_ready), random frame lengths
//   1..120 (short ones need padding), random idle gaps BETWEEN frames, no gaps inside a frame, except
//   UNDERRUN frames (valid drops mid-frame once: the MAC must cut the frame with a bad FCS).
// Checks, per frame on tx_data/tx_en: 7 x 55, D5, the bytes, 00 padding to MIN_FRAME, FCS (TB's own bitwise
//   CRC-32, LSB first) -- for underrun frames: FCS must be WRONG; idle gap >= IFG; in_ready low exactly in
//   PRE/SFD and the first DATA cycle; latency sop-accept -> first preamble byte = 2, -> first frame byte = 10.
// Loopback: tx_data/tx_en -> eth_mac (RX): cnt_ok == good frames, cnt_crc == underrun frames.
// Counters: cnt_frames == good frames, cnt_drop == underrun frames.
`timescale 1ns/1ps

module eth_mac_tx_tb;
    parameter IFG = 12;
    parameter MIN_FRAME = 60;
    localparam NF = 300, MAXL = 120;

    reg clk = 0, rst = 1;
    always #4 clk = ~clk;

    reg  [7:0] in_data = 0;
    reg        in_valid = 0, in_sop = 0, in_eop = 0;
    wire       in_ready;
    wire [7:0] tx_data;
    wire       tx_en;
    wire [15:0] cnt_frames, cnt_drop;

    eth_mac_tx #(.MIN_FRAME(MIN_FRAME), .IFG(IFG)) dut (.clk(clk), .rst(rst),
        .in_data(in_data), .in_valid(in_valid), .in_sop(in_sop), .in_eop(in_eop), .in_ready(in_ready),
        .tx_data(tx_data), .tx_en(tx_en), .cnt_frames(cnt_frames), .cnt_drop(cnt_drop));

    wire [7:0] r_data;  wire r_valid, r_sop, r_eop, r_err;
    wire [15:0] r_ok, r_crc, r_runt, r_long, r_rxer, r_pre;
    eth_mac #(.MIN_FRAME(64)) u_rx (.clk(clk), .rst(rst), .rx_data(tx_data), .rx_dv(tx_en), .rx_er(1'b0),
        .out_data(r_data), .out_valid(r_valid), .out_sop(r_sop), .out_eop(r_eop), .out_err(r_err),
        .cnt_ok(r_ok), .cnt_crc(r_crc), .cnt_runt(r_runt), .cnt_long(r_long), .cnt_rxer(r_rxer), .cnt_pre(r_pre));

    integer errors = 0, cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;
    task fail(input [8*48-1:0] what, input integer got, input integer exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL cyc=%0d %0s: dut=%0d expected=%0d", cyc, what, got, exp);
        end
    endtask

    function [31:0] crc_step(input [31:0] c, input [7:0] d);
        integer j;
        begin
            c = c ^ d;
            for (j = 0; j < 8; j = j + 1) c = c[0] ? (c >> 1) ^ 32'hEDB88320 : c >> 1;
            crc_step = c;
        end
    endfunction

    // ---------------- frame table ----------------
    reg [7:0] fb [0:NF-1][0:MAXL-1];
    integer   flen [0:NF-1];
    integer   fund [0:NF-1];           // underrun after this many bytes (-1 = none)
    integer   f, i, n_good = 0, n_under = 0, seed = 7;

    initial begin
        for (f = 0; f < NF; f = f + 1) begin
            flen[f] = (f < 4) ? f + 1 : (f == 4 ? MIN_FRAME : (f == 5 ? MIN_FRAME + 1 : 1 + ($unsigned($random(seed)) % MAXL)));
            // the gap must fall in DATA: byte 1 is still held by the producer during PRE/SFD (in_ready = 0), so a gap
            // before byte 1 is invisible to the MAC. Gap before byte k, k >= 2.
            fund[f] = (f >= 6 && ($unsigned($random(seed)) % 10) == 0 && flen[f] >= 4) ? 2 + ($unsigned($random(seed)) % (flen[f] - 3)) : -1;
            for (i = 0; i < flen[f]; i = i + 1) fb[f][i] = $random(seed);
            if (fund[f] < 0) n_good = n_good + 1; else n_under = n_under + 1;
        end
    end

    // ---------------- producer (registered, holds while !in_ready) ----------------
    integer acc_cyc [0:NF-1];
    initial begin : prod
        integer gap, sent;
        repeat (5) @(posedge clk);
        rst <= 0;
        repeat (3) @(posedge clk);
        for (f = 0; f < NF; f = f + 1) begin
            gap = $unsigned($random(seed)) % 20;
            repeat (gap) @(posedge clk);
            sent = 0;
            while (sent < flen[f]) begin
                if (fund[f] == sent) begin                       // underrun: one cycle without a byte
                    in_valid <= 0;
                    @(posedge clk);
                    fund[f] = -2 - fund[f];                      // remember it happened
                end
                in_valid <= 1; in_data <= fb[f][sent]; in_sop <= (sent == 0); in_eop <= (sent == flen[f] - 1);
                @(posedge clk);
                while (!in_ready) @(posedge clk);
                if (sent == 0) acc_cyc[f] = cyc;
                sent = sent + 1;
            end
            in_valid <= 0; in_sop <= 0; in_eop <= 0;
        end
    end

    // ---------------- in_ready shape: low for 9 cycles after the sop byte was taken ----------------
    reg [7:0] rdy_hist = 8'hFF;
    integer   since_sop = 99;
    always @(posedge clk) if (!rst) begin
        if (in_valid && in_ready && in_sop) since_sop <= 0;
        else if (since_sop < 99) since_sop <= since_sop + 1;
        if (since_sop < 9 && in_ready) fail("in_ready high during PRE/SFD/first DATA", since_sop, 0);
    end

    // ---------------- wire checker ----------------
    reg [7:0] wb [0:2047];
    integer   wn = 0, idle = 1000, fi = 0, t_first = 0;
    reg       en_d = 0;
    always @(posedge clk) begin
        en_d <= tx_en;
        if (tx_en) begin
            if (!en_d) begin
                if (idle < IFG) fail("inter-frame gap", idle, IFG);
                wn = 0;
                t_first = cyc;
            end
            wb[wn] = tx_data;
            wn = wn + 1;
            idle = 0;
        end else begin
            if (en_d) check_frame;
            idle = idle + 1;
        end
    end

    task check_frame;
        integer j, plen, under, nb;
        reg [31:0] c, fcs;
        begin
            under = (fund[fi] <= -2);
            nb = under ? (-2 - fund[fi]) + 1 : flen[fi];              // underrun: bytes before the gap + one 00
            plen = (nb < MIN_FRAME) ? MIN_FRAME : nb;
            if (wn != 8 + plen + 4) fail("frame length on the wire", wn, 8 + plen + 4);
            for (j = 0; j < 7; j = j + 1) if (wb[j] != 8'h55) fail("preamble byte", wb[j], 8'h55);
            if (wb[7] != 8'hD5) fail("SFD", wb[7], 8'hD5);
            c = 32'hFFFFFFFF;
            for (j = 0; j < plen; j = j + 1) begin
                if (j < nb && !(under && j == nb - 1)) begin
                    if (wb[8 + j] != fb[fi][j]) fail("data byte", wb[8 + j], fb[fi][j]);
                end else if (wb[8 + j] != 0) fail("pad / underrun byte", wb[8 + j], 0);
                c = crc_step(c, wb[8 + j]);
            end
            fcs = {wb[8 + plen + 3], wb[8 + plen + 2], wb[8 + plen + 1], wb[8 + plen]};
            if (!under && fcs != ~c) fail("FCS", fcs, ~c);
            if (under && fcs == ~c) fail("underrun frame has a GOOD FCS", fcs, 0);
            if (t_first - acc_cyc[fi] != 2) fail("latency sop accepted -> first preamble byte", t_first - acc_cyc[fi], 2);
            fi = fi + 1;
        end
    endtask

    initial begin
        wait (fi == NF);
        repeat (40) @(posedge clk);
        if (cnt_frames != n_good) fail("cnt_frames", cnt_frames, n_good);
        if (cnt_drop != n_under)  fail("cnt_drop", cnt_drop, n_under);
        if (r_ok != n_good)       fail("loopback eth_mac cnt_ok", r_ok, n_good);
        if (r_crc != n_under)     fail("loopback eth_mac cnt_crc", r_crc, n_under);
        if (r_runt || r_long || r_pre) fail("loopback runt/long/pre", r_runt + r_long + r_pre, 0);
        $display("eth_mac_tx_tb: %0d frames (%0d good, %0d underrun), loopback ok=%0d crc=%0d",
                 NF, n_good, n_under, r_ok, r_crc);
        if (errors == 0) $display("ALL PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
    initial begin #(8 * 400000); $display("FAIL: timeout, %0d frames checked", fi); $finish; end
endmodule
