// rx_to_core_tb -- bench for rtl/src/eth/rx_to_core.v (spec: docs/specs/top_v1.md section 2)
// Run: rtl/sim/run_tests.sh rx_to_core
//
// Writer (rx_clk): random messages 1..40 bytes, sop..eop, back to back with random gaps, err = 0.
// Reader (core_clk): takes every byte (like core_top, no ready). Unrelated clock periods (parameters).
// Checks:
//   - bytes out + cnt_ovf == bytes in (every lost byte is counted, nothing invented)
//   - parser view of the output: a CLEAN message (sop .. eop, no other sop in between, err = 0 on all
//     bytes) must equal an input message exactly, in order (j strictly increasing): a message that lost
//     any byte must never come out clean -- that is the poisoning rule
//   - every message that lost NO byte comes out clean (no over-rejection: poisoning ends at the next sop)
//   - no overflow run (reader faster): every message comes out clean, count and content identical
`timescale 1ns/1ps

module rx_to_core_tb;
    parameter WR_HALF = 4000;          // ps
    parameter RD_HALF = 3700;
    parameter DEPTH = 16;
    parameter GAP_PCT = 20;            // % of cycles between messages that are idle
    localparam NM = 3000, MAXL = 40;

    reg wclk = 0, rclk = 0, wrst = 1, rrst = 1;
    always #(WR_HALF / 1000.0) wclk = ~wclk;
    always #(RD_HALF / 1000.0) rclk = ~rclk;

    reg  [7:0] in_data = 0;
    reg        in_valid = 0, in_sop = 0, in_eop = 0;
    wire [31:0] cnt_ovf;
    wire [7:0] out_data;  wire out_valid, out_sop, out_eop, out_err;

    rx_to_core #(.DEPTH(DEPTH)) dut (.rx_clk(wclk), .rx_rst(wrst),
        .in_data(in_data), .in_valid(in_valid), .in_sop(in_sop), .in_eop(in_eop), .in_err(1'b0), .cnt_ovf(cnt_ovf),
        .core_clk(rclk), .core_rst(rrst),
        .out_data(out_data), .out_valid(out_valid), .out_sop(out_sop), .out_eop(out_eop), .out_err(out_err));

    integer errors = 0;
    task fail(input [8*48-1:0] what, input integer got, input integer exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t %0s: dut=%0d expected=%0d", $time, what, got, exp);
        end
    endtask

    reg [7:0] mb [0:NM-1][0:MAXL-1];
    integer   ml [0:NM-1];
    integer   m, i, seed = 11, bytes_in = 0, wdone = 0;

    initial begin : writer
        for (m = 0; m < NM; m = m + 1) begin
            ml[m] = 1 + ($unsigned($random(seed)) % MAXL);
            for (i = 0; i < ml[m]; i = i + 1) mb[m][i] = $random(seed);
        end
        repeat (4) @(posedge wclk); wrst <= 0;
        repeat (4) @(posedge rclk); rrst <= 0;
        repeat (10) @(posedge wclk);
        for (m = 0; m < NM; m = m + 1) begin
            while (($unsigned($random(seed)) % 100) < GAP_PCT) begin
                in_valid <= 0; @(posedge wclk);
            end
            for (i = 0; i < ml[m]; i = i + 1) begin
                in_valid <= 1; in_data <= mb[m][i]; in_sop <= (i == 0); in_eop <= (i == ml[m] - 1);
                @(posedge wclk);
                bytes_in = bytes_in + 1;
            end
        end
        in_valid <= 0; in_sop <= 0; in_eop <= 0;
        wdone = 1;
    end

    // which input messages lost a byte (sampled like the DUT does: in_valid && full at the write edge)
    reg     lost [0:NM-1];
    integer wm = -1, n_intact = 0;
    initial for (i = 0; i < NM; i = i + 1) lost[i] = 0;
    always @(posedge wclk) if (!wrst && in_valid) begin
        if (in_sop) wm = wm + 1;
        if (dut.full && wm >= 0) lost[wm] = 1;
    end

    // reader / parser model
    reg [7:0] cur [0:4095];
    integer   cl = 0, in_msg = 0, dirty = 0, j = 0, clean = 0, damaged = 0, bytes_out = 0, k, match;
    always @(posedge rclk) if (!rrst && out_valid) begin
        bytes_out = bytes_out + 1;
        if (out_sop) begin
            if (in_msg) damaged = damaged + 1;            // previous message never saw its eop
            in_msg = 1; cl = 0; dirty = 0;
        end
        if (in_msg) begin
            if (cl < 4096) cur[cl] = out_data;
            cl = cl + 1;
            if (out_err) dirty = 1;
            if (out_eop) begin
                in_msg = 0;
                if (dirty) damaged = damaged + 1;
                else begin
                    // find the next input message (in order) equal to this one
                    match = 0;
                    while (!match && j < NM) begin
                        if (ml[j] == cl) begin
                            match = 1;
                            for (k = 0; k < cl; k = k + 1) if (mb[j][k] != cur[k]) match = 0;
                        end
                        j = j + 1;
                    end
                    if (!match) fail("clean message matches no remaining input message", cl, -1);
                    clean = clean + 1;
                end
            end
        end
    end

    initial begin
        wait (wdone);
        #(RD_HALF * 2 * DEPTH * 4 / 1000.0 + 200);
        if (bytes_out + cnt_ovf != bytes_in) fail("bytes out + cnt_ovf != bytes in", bytes_out + cnt_ovf, bytes_in);
        if (cnt_ovf == 0 && clean != NM) fail("no overflow, but not every message came out clean", clean, NM);
        if (cnt_ovf != 0 && damaged == 0) fail("overflow without a damaged message", damaged, 1);
        for (i = 0; i < NM; i = i + 1) if (!lost[i]) n_intact = n_intact + 1;
        if (clean != n_intact) fail("clean messages != messages that lost no byte (over-rejection)", clean, n_intact);
        $display("rx_to_core_tb: WR_HALF=%0d RD_HALF=%0d DEPTH=%0d: %0d msgs in, %0d clean, %0d damaged, %0d bytes lost",
                 WR_HALF, RD_HALF, DEPTH, NM, clean, damaged, cnt_ovf);
        if (errors == 0) $display("ALL PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
