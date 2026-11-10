// sorted_insert_tb -- self-checking testbench for rtl/src/prim/sorted_insert.v
// Run: rtl/sim/run_tests.sh sorted_insert   (bid/ask, N=4/8/16, see PARAMS in run_tests.sh)
// Seed: vvp ... +SEED=<n>
//
// Policy under test (as implemented): insert into a FULL array
//   - key better than the worst entry  -> inserted, worst entry is DROPPED (book keeps top N)
//   - key not better than the worst    -> op_rejected, array unchanged
//   - duplicate key                     -> op_found, array unchanged (never rejected)
//   remove of an absent key             -> op_rejected; remove of a present key -> op_found
//
// How it checks
//   - Reference model: TB array `m` (+ count `mc`) kept sorted best-first by a plain insertion /
//     deletion loop -- deliberately the slow, obvious algorithm, not the parallel one.
//   - After EVERY op (checked at the negedge after the edge): op_done/op_found/op_rejected,
//     count, best_valid, best_key and all valid entries vs the model.
//   - Independent invariant (spec point 1), not using the model: valid entries strictly
//     ordered best-first (descending for bids, ascending for asks).
//   - Ops back-to-back every cycle in the busy phase (spec point 6); random gaps elsewhere.
//   - Key range 0..2N-1 (plus the extremes 0 and all-ones) so duplicates, full and empty happen
//     constantly. Coverage gate FAILs if any corner was never hit.
`timescale 1ns/1ps

module sorted_insert_tb;
    parameter N         = 8;
    parameter KEY_W     = 16;
    parameter ASCENDING = 0;
    localparam CNT_W = $clog2(N + 1);

    reg clk = 0;
    always #5 clk = ~clk;

    reg              rst = 1, op_valid = 0, op_insert = 0;
    reg [KEY_W-1:0]  op_key = 0;
    wire             op_done, op_found, op_rejected, best_valid;
    wire [KEY_W-1:0] best_key;
    wire [CNT_W-1:0] count;
    wire [N*KEY_W-1:0] entries;

    sorted_insert #(.N(N), .KEY_W(KEY_W), .ASCENDING(ASCENDING)) dut (
        .clk(clk), .rst(rst), .op_valid(op_valid), .op_insert(op_insert), .op_key(op_key),
        .op_done(op_done), .op_found(op_found), .op_rejected(op_rejected),
        .best_valid(best_valid), .best_key(best_key), .count(count), .entries(entries)
    );

    // ---------------- reference model ----------------
    reg [KEY_W-1:0] m [0:N-1];
    integer mc = 0;
    reg exp_done = 0, exp_found = 0, exp_rej = 0;
    integer seed = 1, errors = 0, checking = 0;
    integer c_dup = 0, c_drop = 0, c_rej_full = 0, c_rem_absent = 0, c_rem = 0, c_full = 0, c_empty_ops = 0;

    function better(input [KEY_W-1:0] a, input [KEY_W-1:0] b);   // a strictly better than b
        better = ASCENDING ? (a < b) : (a > b);
    endfunction

    always @(posedge clk) begin : model
        integer k, pos;
        exp_done = 0; exp_found = 0; exp_rej = 0;
        if (rst) begin
            mc = 0;
        end else if (op_valid) begin
            exp_done = 1;
            pos = -1;
            for (k = 0; k < mc; k = k + 1) if (m[k] == op_key) pos = k;
            exp_found = (pos >= 0);
            if (mc == 0) c_empty_ops = c_empty_ops + 1;
            if (op_insert) begin
                if (pos >= 0) c_dup = c_dup + 1;
                else if (mc == N && !better(op_key, m[N-1])) begin
                    exp_rej = 1; c_rej_full = c_rej_full + 1;
                end else begin
                    if (mc == N) begin mc = N - 1; c_drop = c_drop + 1; end   // drop worst
                    pos = mc;
                    while (pos > 0 && better(op_key, m[pos-1])) begin m[pos] = m[pos-1]; pos = pos - 1; end
                    m[pos] = op_key;
                    mc = mc + 1;
                end
            end else begin
                if (pos < 0) begin exp_rej = 1; c_rem_absent = c_rem_absent + 1; end
                else begin
                    for (k = pos; k < mc - 1; k = k + 1) m[k] = m[k+1];
                    mc = mc - 1;
                    c_rem = c_rem + 1;
                end
            end
            if (mc == N) c_full = c_full + 1;
        end
    end

    task fail(input [8*12-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL t=%0t %0s: dut=%0h expected=%0h (model count %0d)", $time, what, got, exp, mc);
        end
    endtask

    task check;
        integer k;
        reg [KEY_W-1:0] e, prev;
        begin
            if (op_done     !== exp_done)  fail("op_done",     op_done,     exp_done);
            if (op_found    !== exp_found) fail("op_found",    op_found,    exp_found);
            if (op_rejected !== exp_rej)   fail("op_rejected", op_rejected, exp_rej);
            if (count       !== mc)        fail("count",       count,       mc);
            if (best_valid  !== (mc > 0))  fail("best_valid",  best_valid,  mc > 0);
            if (mc > 0 && best_key !== m[0]) fail("best_key",  best_key,    m[0]);
            for (k = 0; k < mc; k = k + 1) begin
                e = entries[k*KEY_W +: KEY_W];
                if (e !== m[k]) fail("entry", k, e);
                if (k > 0 && !better(prev, e)) fail("not sorted", k, e);   // independent invariant
                prev = e;
            end
        end
    endtask

    task step(input r, input v, input ins, input [KEY_W-1:0] key);
        begin
            @(negedge clk);
            if (checking) check;
            rst = r; op_valid = v; op_insert = ins; op_key = key;
        end
    endtask

    function [KEY_W-1:0] rand_key(input dummy);
        integer r;
        begin
            r = {$random(seed)} % 100;
            if      (r < 3) rand_key = 0;
            else if (r < 6) rand_key = {KEY_W{1'b1}};
            else            rand_key = {$random(seed)} % (2 * N);
        end
    endfunction

    task random_phase(input integer ins_pct, input integer idle_pct, input integer n);
        integer i;
        begin
            for (i = 0; i < n; i = i + 1)
                step(0, ({$random(seed)} % 100) >= idle_pct, ({$random(seed)} % 100) < ins_pct, rand_key(0));
        end
    endtask

    integer i;
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("sorted_insert_tb N=%0d KEY_W=%0d ASCENDING=%0d SEED=%0d", N, KEY_W, ASCENDING, seed);

        @(posedge clk);
        checking = 1;
        step(1, 1, 1, 5);                  // op during reset: ignored
        step(0, 0, 0, 0);

        // directed: remove from empty, fill, duplicate, full+worse, full+better, drain
        step(0, 1, 0, 3);
        for (i = 0; i < N; i = i + 1) step(0, 1, 1, 10 + 2 * i);
        step(0, 1, 1, 10);                 // duplicate
        step(0, 1, 1, ASCENDING ? 10 + 2 * N : 9);      // worse than all -> rejected
        step(0, 1, 1, ASCENDING ? 9 : 10 + 2 * N);      // better than all -> worst dropped
        step(0, 1, 1, 11);                 // middle -> worst dropped
        for (i = 0; i < 2 * N + 2; i = i + 1) step(0, 1, 0, 9 + i);   // remove all (some absent)

        // random
        random_phase(70, 20, 4000);        // grows to full
        random_phase(30, 20, 4000);        // shrinks to empty
        random_phase(50, 0, 8000);         // back-to-back, every cycle
        random_phase(80, 0, 4000);         // full, back-to-back
        random_phase(50, 50, 4000);
        step(0, 0, 0, 0);
        step(0, 0, 0, 0);

        $display("coverage: dup=%0d drop_worst=%0d rejected_full=%0d remove=%0d remove_absent=%0d full=%0d ops_on_empty=%0d",
                 c_dup, c_drop, c_rej_full, c_rem, c_rem_absent, c_full, c_empty_ops);
        if (c_dup == 0 || c_drop == 0 || c_rej_full == 0 || c_rem == 0 || c_rem_absent == 0 ||
            c_full == 0 || c_empty_ops == 0) begin
            $display("FAIL coverage: a corner case was never exercised");
            errors = errors + 1;
        end
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
