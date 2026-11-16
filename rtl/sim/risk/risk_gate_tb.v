// risk_gate_tb -- self-checking testbench for rtl/src/risk/risk_gate.v (spec: docs/specs/risk_gate.md)
// Run: rtl/sim/run_tests.sh risk_gate   (PRE: python -m tools.risk_vectors; CNT_W=16 and CNT_W=3 = saturation)
// Seed: vvp ... +SEED=<n>  (gaps between requests)
//
// The expected reason of every request comes from the Python oracle (tools/risk_vectors.py: decide()).
//   - dec_valid is checked EVERY cycle: high exactly one cycle after a req_valid (not during reset), else low.
//   - on those cycles {dec_pass, dec_reason} == {reason == 0, reason}
//   - between requests every input carries random garbage with req_valid = 0: must change nothing
//   - end of each phase: the six counters == min(expected, 2**CNT_W - 1)
//   - phase 3 resets in the middle of a stream: counters 0 and no dec_valid, then the full stream again
// Phases: 1 one request per cycle | 2 random gaps | 3 reset mid-stream + full stream
`timescale 1ns/1ps

module risk_gate_tb;
    parameter CNT_W = 16;
    localparam integer PRICE_W = 10, QTY_W = 8;
    localparam integer MAXN = 20000, CNT_MAX = (1 << CNT_W) - 1;
    localparam PATH = "../../../build/sim/";

    reg clk = 0;
    always #4 clk = ~clk;

    reg rst = 1, kill = 0, req_valid = 0, req_side = 0, bid_vld = 0, ask_vld = 0;
    reg [PRICE_W-1:0] req_price = 0, bid_price = 0, ask_price = 0;
    reg [QTY_W-1:0]   req_qty = 0;
    wire dec_valid, dec_pass;
    wire [3:0] dec_reason;
    wire [CNT_W-1:0] cnt_pass, cnt_kill, cnt_qty, cnt_price, cnt_noref, cnt_collar;

    risk_gate #(.PRICE_W(PRICE_W), .QTY_W(QTY_W), .CNT_W(CNT_W), .MAX_QTY(100), .COLLAR(20),
                .MIN_PRICE(2), .MAX_PRICE(1000)) dut (
        .clk(clk), .rst(rst), .kill(kill), .req_valid(req_valid), .req_side(req_side),
        .req_price(req_price), .req_qty(req_qty), .bid_vld(bid_vld), .ask_vld(ask_vld),
        .bid_price(bid_price), .ask_price(ask_price),
        .dec_valid(dec_valid), .dec_pass(dec_pass), .dec_reason(dec_reason),
        .cnt_pass(cnt_pass), .cnt_kill(cnt_kill), .cnt_qty(cnt_qty), .cnt_price(cnt_price),
        .cnt_noref(cnt_noref), .cnt_collar(cnt_collar));

    reg [41:0] in_mem  [0:MAXN-1];
    reg [3:0]  exp_mem [0:MAXN-1];
    reg [31:0] n_mem [0:0];
    reg [31:0] cnt_mem [0:5];
    integer N, errors = 0, phase = 0, seed = 1, k_out = 0, n_checked = 0, w;

    task fail(input [8*32-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t phase %0d req#%0d %0s: dut=%0d expected=%0d", $time, phase, k_out, what, got, exp);
        end
    endtask
    function integer rnd(input integer n); rnd = {$random(seed)} % n; endfunction
    function [31:0] sat(input [31:0] v); sat = (v > CNT_MAX) ? CNT_MAX : v; endfunction

    // ---- per-cycle output check ----
    reg pend = 0;
    always @(posedge clk) pend <= !rst && req_valid;
    always @(negedge clk) begin
        if (dec_valid !== pend) fail("dec_valid (1 cycle after req_valid)", dec_valid, pend);
        else if (pend) begin
            if (dec_reason !== exp_mem[k_out]) fail("dec_reason", dec_reason, exp_mem[k_out]);
            if (dec_pass !== (exp_mem[k_out] == 0)) fail("dec_pass", dec_pass, exp_mem[k_out] == 0);
            k_out = k_out + 1;
            n_checked = n_checked + 1;
        end
    end

    task garbage;                                  // inputs while req_valid = 0
        begin
            req_valid = 0; kill = rnd(2); req_side = rnd(2); req_price = rnd(1024); req_qty = rnd(256);
            bid_vld = rnd(2); ask_vld = rnd(2); bid_price = rnd(1024); ask_price = rnd(1024);
        end
    endtask
    task apply(input [41:0] x);
        begin
            req_valid = 1;
            {kill, req_side, req_price, req_qty, bid_vld, ask_vld, bid_price, ask_price} = x;
        end
    endtask

    task run(input integer max_gap, input integer count);
        integer g;
        begin
            for (w = 0; w < count; w = w + 1) begin
                @(negedge clk); apply(in_mem[w]);
                g = (max_gap == 0) ? 0 : rnd(max_gap + 1);
                repeat (g) begin @(negedge clk); garbage; end
            end
            @(negedge clk); garbage;
            repeat (3) @(negedge clk);
        end
    endtask

    task check_end(input integer count);
        begin
            if (k_out != count) fail("decisions at end of phase", k_out, count);
            if (cnt_pass   !== sat(cnt_mem[0])) fail("cnt_pass",   cnt_pass,   sat(cnt_mem[0]));
            if (cnt_kill   !== sat(cnt_mem[1])) fail("cnt_kill",   cnt_kill,   sat(cnt_mem[1]));
            if (cnt_qty    !== sat(cnt_mem[2])) fail("cnt_qty",    cnt_qty,    sat(cnt_mem[2]));
            if (cnt_price  !== sat(cnt_mem[3])) fail("cnt_price",  cnt_price,  sat(cnt_mem[3]));
            if (cnt_noref  !== sat(cnt_mem[4])) fail("cnt_noref",  cnt_noref,  sat(cnt_mem[4]));
            if (cnt_collar !== sat(cnt_mem[5])) fail("cnt_collar", cnt_collar, sat(cnt_mem[5]));
        end
    endtask

    task do_reset;
        begin
            @(negedge clk); garbage; rst = 1;
            repeat (2) @(negedge clk);
            if (dec_valid || cnt_pass != 0 || cnt_kill != 0 || cnt_qty != 0 || cnt_price != 0 ||
                cnt_noref != 0 || cnt_collar != 0) fail("state during reset", dec_valid, 0);
            rst = 0; k_out = 0;
        end
    endtask

    initial begin
        if ($value$plusargs("SEED=%d", seed)) ;
        $readmemh({PATH, "risk_n.hex"}, n_mem);
        N = n_mem[0];
        if (N > MAXN) begin $display("FAIL: vectors too big"); $finish; end
        $readmemh({PATH, "risk_in.hex"}, in_mem, 0, N - 1);
        $readmemh({PATH, "risk_exp.hex"}, exp_mem, 0, N - 1);
        $readmemh({PATH, "risk_cnt.hex"}, cnt_mem);
        $display("risk_gate_tb: CNT_W=%0d SEED=%0d  %0d requests", CNT_W, seed, N);

        phase = 1; do_reset; run(0, N);  check_end(N);
        phase = 2; do_reset; run(5, N);  check_end(N);
        phase = 3; do_reset; run(2, 200);                      // cut the stream ...
        do_reset;                                              // ... reset in the middle: counters must read 0
        run(1, N); check_end(N);

        $display("  MEASURED: dec_valid exactly 1 cycle after every req_valid (%0d decisions checked)", n_checked);
        $display("  counters: pass %0d kill %0d qty %0d price %0d noref %0d collar %0d",
                 cnt_mem[0], cnt_mem[1], cnt_mem[2], cnt_mem[3], cnt_mem[4], cnt_mem[5]);
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
