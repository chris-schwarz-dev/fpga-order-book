// eth_udp_rx_tb -- self-checking testbench for rtl/src/eth/eth_udp_rx.v (spec: docs/specs/eth_udp_rx.md)
// Run: rtl/sim/run_tests.sh eth_udp_rx   (PRE step: python -m tools.udp_vectors -> build/sim/udp_*.hex)
// Seed: vvp ... +SEED=<n>  (inter-frame gaps / stalls; the frames come from the Python seed)
//
// How it checks
//   - Every input word has an `out` bit from Python: 1 = the DUT must output a payload byte exactly one
//     cycle after accepting this word (a payload byte, or the eop that releases a padded frame's last
//     byte). out_valid is checked EVERY cycle against that, so the latency (1 cycle per byte; the
//     held last byte of a padded frame at its eop) is checked for every byte, not sampled.
//   - Output words {sop, eop, err, data} are compared in order with udp_exp.hex.
//   - At the end of each phase: the 7 counters (saturating at 2**CNT_W-1).
//
// Phases
//   1  in_valid = 1 for the whole frame (eth_mac never pauses inside a frame), 12-cycle inter-frame gap
//   2  same, 1-cycle inter-frame gap (stress)
//   3  random 0..20-cycle gaps AND in_valid dropped 20% inside frames (more than eth_mac does: robustness)
`timescale 1ns/1ps

module eth_udp_rx_tb;
    parameter CNT_W = 16;
    localparam integer CNT_MAX = (1 << CNT_W) - 1;
    localparam integer MAXW = 400000;
    localparam PATH = "../../../build/sim/";

    reg clk = 0;
    always #4 clk = ~clk;                       // 125 MHz

    reg        rst = 1;
    reg  [7:0] in_data = 0;
    reg        in_valid = 0, in_sop = 0, in_eop = 0, in_err = 0;
    wire [7:0] out_data;
    wire       out_valid, out_sop, out_eop, out_err;
    wire [CNT_W-1:0] cnt_ok, cnt_not_mine, cnt_not_ip, cnt_csum, cnt_port, cnt_len, cnt_mac_err;

    eth_udp_rx #(.CNT_W(CNT_W)) dut (
        .clk(clk), .rst(rst), .in_data(in_data), .in_valid(in_valid), .in_sop(in_sop), .in_eop(in_eop),
        .in_err(in_err), .out_data(out_data), .out_valid(out_valid), .out_sop(out_sop), .out_eop(out_eop),
        .out_err(out_err), .cnt_ok(cnt_ok), .cnt_not_mine(cnt_not_mine), .cnt_not_ip(cnt_not_ip),
        .cnt_csum(cnt_csum), .cnt_port(cnt_port), .cnt_len(cnt_len), .cnt_mac_err(cnt_mac_err));

    reg [11:0] in_mem  [0:MAXW-1];
    reg [11:0] exp_mem [0:MAXW-1];
    reg [31:0] n_mem   [0:1];
    reg [31:0] cnt_mem [0:6];
    integer NW, NE;

    integer errors = 0, phase = 0, seed = 1, k_out = 0, n_checked = 0;
    task fail(input [8*40-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t phase %0d out#%0d %0s: dut=%0h expected=%0h", $time, phase, k_out, what, got, exp);
        end
    endtask
    function integer rnd(input integer n); rnd = {$random(seed)} % n; endfunction
    function [31:0] sat(input [31:0] v); sat = (v > CNT_MAX) ? CNT_MAX : v; endfunction

    // ---------------- per-cycle output check ----------------
    reg drv_out = 0, pend = 0;
    always @(posedge clk) pend <= !rst && in_valid && drv_out;
    always @(negedge clk) begin
        if (out_valid !== pend) fail("out_valid (1 cycle after an out word)", out_valid, pend);
        else if (pend) begin
            if (k_out >= NE) fail("more output bytes than expected", k_out, NE);
            else if ({out_sop, out_eop, out_err, out_data} !== exp_mem[k_out][10:0])
                fail("{sop,eop,err,data}", {out_sop, out_eop, out_err, out_data}, exp_mem[k_out][10:0]);
            k_out = k_out + 1;
            n_checked = n_checked + 1;
        end
    end

    task idle;
        begin in_valid = 0; in_data = rnd(256); in_sop = rnd(2); in_eop = rnd(2); in_err = rnd(2); drv_out = 0; end
    endtask

    task run(input integer min_gap, input integer max_gap, input integer stall_pct);
        integer w, g;
        reg [11:0] x;
        begin
            w = 0;
            while (w < NW) begin
                @(negedge clk);
                if (stall_pct > 0 && !in_mem[w][10] && rnd(100) < stall_pct) idle;   // never before a sop
                else begin
                    x = in_mem[w];
                    in_valid = 1; drv_out = x[11]; in_sop = x[10]; in_eop = x[9]; in_err = x[8]; in_data = x[7:0];
                    w = w + 1;
                    if (x[9]) begin
                        g = min_gap + rnd(max_gap - min_gap + 1);
                        repeat (g) begin @(negedge clk); idle; end
                    end
                end
            end
            @(negedge clk); idle;
            repeat (3) @(negedge clk);
        end
    endtask

    task check_end;
        begin
            if (k_out != NE)                    fail("output bytes at end of phase", k_out, NE);
            if (cnt_ok       != sat(cnt_mem[0])) fail("cnt_ok", cnt_ok, sat(cnt_mem[0]));
            if (cnt_not_mine != sat(cnt_mem[1])) fail("cnt_not_mine", cnt_not_mine, sat(cnt_mem[1]));
            if (cnt_not_ip   != sat(cnt_mem[2])) fail("cnt_not_ip", cnt_not_ip, sat(cnt_mem[2]));
            if (cnt_csum     != sat(cnt_mem[3])) fail("cnt_csum", cnt_csum, sat(cnt_mem[3]));
            if (cnt_port     != sat(cnt_mem[4])) fail("cnt_port", cnt_port, sat(cnt_mem[4]));
            if (cnt_len      != sat(cnt_mem[5])) fail("cnt_len", cnt_len, sat(cnt_mem[5]));
            if (cnt_mac_err  != sat(cnt_mem[6])) fail("cnt_mac_err", cnt_mac_err, sat(cnt_mem[6]));
        end
    endtask

    task do_reset;
        begin
            @(negedge clk); idle; rst = 1;
            repeat (2) @(negedge clk);
            if (out_valid || cnt_ok != 0 || cnt_len != 0) fail("state during reset", {out_valid, cnt_ok}, 0);
            rst = 0; k_out = 0;
        end
    endtask

    initial begin
        if ($value$plusargs("SEED=%d", seed)) ;
        $readmemh({PATH, "udp_n.hex"}, n_mem);
        NW = n_mem[0]; NE = n_mem[1];
        if (NW > MAXW || NE > MAXW) begin $display("FAIL: vectors too big"); $finish; end
        $readmemh({PATH, "udp_in.hex"}, in_mem, 0, NW - 1);
        $readmemh({PATH, "udp_exp.hex"}, exp_mem, 0, NE - 1);
        $readmemh({PATH, "udp_cnt.hex"}, cnt_mem);
        $display("eth_udp_rx_tb: CNT_W=%0d SEED=%0d  %0d bytes in, %0d payload bytes out", CNT_W, seed, NW, NE);

        phase = 1; do_reset; run(12, 12, 0); check_end;
        phase = 2; do_reset; run(1, 1, 0);   check_end;
        phase = 3; do_reset; run(0, 20, 20); check_end;

        $display("  MEASURED: every payload byte out exactly 1 cycle after the input word that releases it (%0d bytes)", n_checked);
        $display("  counters: ok %0d not_mine %0d not_ip %0d csum %0d port %0d len %0d mac_err %0d",
                 cnt_mem[0], cnt_mem[1], cnt_mem[2], cnt_mem[3], cnt_mem[4], cnt_mem[5], cnt_mem[6]);
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
