// moldudp64_rx_tb -- self-checking testbench for rtl/src/itch/moldudp64_rx.v (spec: docs/specs/moldudp64_rx.md)
// Run: rtl/sim/run_tests.sh moldudp64_rx   (PRE step: python -m tools.mold_vectors -> build/sim/mold_*.hex)
// Seed: vvp ... +SEED=<n>  (stall / inter-packet gap pattern; the packets come from the Python seed)
//
// How it checks
//   - Every input word carries an `out` bit from Python: 1 = this byte is a message byte of an accepted
//     packet. At the edge the DUT accepts such a byte, the TB expects out_valid in the NEXT cycle,
//     and at no other time. So out_valid can be neither late, early, missing nor extra, and the
//     cut-through latency (1 cycle) is checked for every single byte, not just measured.
//   - The output word (data, sop, eop, err) and out_seq are compared with mold_exp.hex in order.
//   - At the end of a phase: all 10 counters (saturating at 2**CNT_W-1; cnt_lost is 32 bit),
//     expected_seq, locked.
//
// Phases
//   1  in_valid dropped 30% (inside packets too, garbage on the other lines), 0..5 idle cycles between packets
//   2  back-to-back: 1 byte/cycle, next sop right after eop
//   3  reset in the middle of a packet; the rest of that packet is still driven (orphan bytes: must be
//      ignored), then the whole stream again: everything must come out exactly as in a fresh run
`timescale 1ns/1ps

module moldudp64_rx_tb;
    parameter CNT_W = 16;
    localparam integer CNT_MAX = (1 << CNT_W) - 1;
    localparam integer MAXW = 200000;
    localparam PATH = "../../../build/sim/";

    reg clk = 0;
    always #5 clk = ~clk;

    reg        rst = 1;
    reg  [7:0] in_data = 0;
    reg        in_valid = 0, in_sop = 0, in_eop = 0, in_err = 0;
    wire [7:0] out_data;
    wire       out_valid, out_sop, out_eop, out_err, locked;
    wire [63:0] out_seq, expected_seq;
    wire [CNT_W-1:0] cnt_pkt, cnt_hb, cnt_eos, cnt_gap, cnt_dup_pkt, cnt_session, cnt_trunc, cnt_trail, cnt_err_pkt;
    wire [31:0] cnt_lost;

    moldudp64_rx #(.CNT_W(CNT_W)) dut (
        .clk(clk), .rst(rst), .in_data(in_data), .in_valid(in_valid), .in_sop(in_sop), .in_eop(in_eop),
        .in_err(in_err), .out_data(out_data), .out_valid(out_valid), .out_sop(out_sop), .out_eop(out_eop),
        .out_err(out_err), .out_seq(out_seq), .expected_seq(expected_seq), .locked(locked),
        .cnt_pkt(cnt_pkt), .cnt_hb(cnt_hb), .cnt_eos(cnt_eos), .cnt_gap(cnt_gap), .cnt_dup_pkt(cnt_dup_pkt),
        .cnt_session(cnt_session), .cnt_trunc(cnt_trunc), .cnt_trail(cnt_trail), .cnt_err_pkt(cnt_err_pkt),
        .cnt_lost(cnt_lost));

    // ---------------- vectors ----------------
    reg [11:0] in_mem  [0:MAXW-1];
    reg [75:0] exp_mem [0:MAXW-1];          // {sop, eop, err, data} (12 bit, top bit of the 3 hex digits = 0) + seq
    reg [31:0] n_mem   [0:1];
    reg [63:0] cnt_mem [0:10];
    integer NW, NE;

    integer errors = 0, phase = 0, seed = 1;
    integer k_out = 0;                      // index of the next expected output byte
    task fail(input [8*40-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t phase %0d out#%0d %0s: dut=%0h expected=%0h", $time, phase, k_out, what, got, exp);
        end
    endtask
    function integer rnd(input integer n); rnd = {$random(seed)} % n; endfunction
    function [63:0] sat(input [63:0] v); sat = (v > CNT_MAX) ? CNT_MAX : v; endfunction

    // ---------------- per-cycle output check ----------------
    reg        drv_out = 0;                 // `out` bit of the word being driven now
    reg        pend = 0;                    // DUT accepted an `out` byte at the last edge
    integer    n_checked = 0;
    reg [75:0] e;
    always @(posedge clk) pend <= !rst && in_valid && drv_out;
    always @(negedge clk) begin
        if (out_valid !== pend) fail("out_valid (1 cycle after an out byte)", out_valid, pend);
        else if (pend) begin
            if (k_out >= NE) fail("more output bytes than expected", k_out, NE);
            else begin
                e = exp_mem[k_out];
                if ({out_sop, out_eop, out_err, out_data} !== e[75:64]) fail("{sop,eop,err,data}", {out_sop, out_eop, out_err, out_data}, e[75:64]);
                if (out_seq !== e[63:0]) fail("out_seq", out_seq, e[63:0]);
            end
            k_out = k_out + 1;
            n_checked = n_checked + 1;
        end
    end

    // ---------------- drive ----------------
    task garbage;
        begin
            in_valid = 0; in_data = rnd(256); in_sop = rnd(2); in_eop = rnd(2); in_err = rnd(2); drv_out = 0;
        end
    endtask

    task drive_word(input [11:0] w, input force_no_out);
        begin
            in_valid = 1; drv_out = w[11] && !force_no_out;
            in_sop = w[10]; in_eop = w[9]; in_err = w[8]; in_data = w[7:0];
        end
    endtask

    // drive words lo..hi-1; stall_pct = % of cycles with in_valid = 0; gap = random idle after each eop
    task run(input integer lo, input integer hi, input integer stall_pct, input integer max_gap, input force_no_out);
        integer w, g;
        begin
            w = lo;
            while (w < hi) begin
                @(negedge clk);
                if (stall_pct > 0 && rnd(100) < stall_pct) garbage;
                else begin
                    drive_word(in_mem[w], force_no_out);
                    w = w + 1;
                    if (in_mem[w-1][9] && max_gap > 0) begin          // after an eop: idle gap
                        g = rnd(max_gap + 1);
                        repeat (g) begin @(negedge clk); garbage; end
                    end
                end
            end
            @(negedge clk); garbage;
            repeat (3) @(negedge clk);
        end
    endtask

    task check_end;
        begin
            if (k_out != NE)                   fail("output bytes at end of phase", k_out, NE);
            if (cnt_pkt     != sat(cnt_mem[0])) fail("cnt_pkt", cnt_pkt, sat(cnt_mem[0]));
            if (cnt_hb      != sat(cnt_mem[1])) fail("cnt_hb", cnt_hb, sat(cnt_mem[1]));
            if (cnt_eos     != sat(cnt_mem[2])) fail("cnt_eos", cnt_eos, sat(cnt_mem[2]));
            if (cnt_gap     != sat(cnt_mem[3])) fail("cnt_gap", cnt_gap, sat(cnt_mem[3]));
            if (cnt_dup_pkt != sat(cnt_mem[4])) fail("cnt_dup_pkt", cnt_dup_pkt, sat(cnt_mem[4]));
            if (cnt_session != sat(cnt_mem[5])) fail("cnt_session", cnt_session, sat(cnt_mem[5]));
            if (cnt_trunc   != sat(cnt_mem[6])) fail("cnt_trunc", cnt_trunc, sat(cnt_mem[6]));
            if (cnt_trail   != sat(cnt_mem[7])) fail("cnt_trail", cnt_trail, sat(cnt_mem[7]));
            if (cnt_err_pkt != sat(cnt_mem[8])) fail("cnt_err_pkt", cnt_err_pkt, sat(cnt_mem[8]));
            if (cnt_lost    != cnt_mem[9])      fail("cnt_lost", cnt_lost, cnt_mem[9]);
            if (expected_seq != cnt_mem[10])    fail("expected_seq", expected_seq, cnt_mem[10]);
            if (!locked)                        fail("locked", locked, 1);
        end
    endtask

    task do_reset;
        begin
            @(negedge clk); garbage; rst = 1;
            repeat (2) @(negedge clk);
            if (out_valid || locked || cnt_pkt != 0 || cnt_trunc != 0 || cnt_lost != 0)
                fail("state during reset", {out_valid, locked, cnt_pkt}, 0);
            rst = 0;
            k_out = 0;
        end
    endtask

    integer cut, w0;
    initial begin
        if ($value$plusargs("SEED=%d", seed)) ;
        $readmemh({PATH, "mold_n.hex"}, n_mem);
        NW = n_mem[0]; NE = n_mem[1];
        if (NW > MAXW || NE > MAXW) begin $display("FAIL: vectors too big"); $finish; end
        $readmemh({PATH, "mold_in.hex"}, in_mem, 0, NW - 1);
        $readmemh({PATH, "mold_exp.hex"}, exp_mem, 0, NE - 1);
        $readmemh({PATH, "mold_cnt.hex"}, cnt_mem);
        $display("moldudp64_rx_tb: CNT_W=%0d SEED=%0d  %0d bytes in, %0d bytes out", CNT_W, seed, NW, NE);

        phase = 1; do_reset; run(0, NW, 30, 5, 0); check_end;
        phase = 2; do_reset; run(0, NW, 0, 0, 0);  check_end;

        // phase 3: reset inside a packet (first word after the middle that is neither sop nor eop)
        phase = 3; do_reset;
        cut = NW / 2;
        while (in_mem[cut][10] || in_mem[cut][9]) cut = cut + 1;
        run(0, cut, 10, 2, 0);
        rst = 1; @(negedge clk); garbage; @(negedge clk); rst = 0; k_out = 0;
        w0 = cut;                                          // orphans: the rest of the interrupted packet
        while (!in_mem[w0][10]) w0 = w0 + 1;
        run(cut, w0, 0, 0, 1);                             // force out = 0: they must produce nothing
        if (cnt_pkt != 0 || locked) fail("orphan bytes after reset were not ignored", cnt_pkt, 0);
        run(0, NW, 10, 2, 0); check_end;

        $display("  MEASURED in -> out latency: exactly 1 cycle for all %0d checked output bytes", n_checked);
        $display("  counters: pkt %0d hb %0d eos %0d gap %0d dup %0d session %0d trunc %0d trail %0d err %0d lost %0d",
                 cnt_mem[0], cnt_mem[1], cnt_mem[2], cnt_mem[3], cnt_mem[4], cnt_mem[5], cnt_mem[6], cnt_mem[7],
                 cnt_mem[8], cnt_mem[9]);
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
