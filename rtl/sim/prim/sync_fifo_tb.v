// sync_fifo_tb -- self-checking testbench for rtl/src/prim/sync_fifo.v
// Run: rtl/sim/run_tests.sh sync_fifo   (DEPTH=4/DATA_W=8 and DEPTH=512/DATA_W=32)
// Seed: vvp ... +SEED=<n>   (default 1; printed at start so a failure can be replayed)
//
// How it checks
//   - Reference model: a SystemVerilog queue `q`, updated at every posedge with the same
//     acceptance rule as the spec (push iff wr_en && !full, pop iff rd_en && !empty), but
//     computed from the MODEL's fill level, never from the DUT's flags.
//   - Inputs change only at negedge; outputs are checked at negedge (settled, no races).
//   - Every cycle: empty, full, count, rd_valid compared to the model; rd_data compared
//     whenever rd_valid is expected. `!==` so X/Z counts as a mismatch.
//
// Test list
//   T1 reset: flags right in the first cycle after reset release, no stale rd_valid
//   T2 fill to exactly full, then push while full (must be ignored, data not overwritten)
//   T3 push+pop in the same cycle at exactly full  (= pop only)
//   T4 drain to empty, then pop while empty (must be ignored, no rd_valid)
//   T5 push+pop in the same cycle at exactly empty (= push only)
//   T6 reset while not empty and while a pop is requested (no pop, no stale rd_valid)
//   T7 sustained throughput: push+pop every cycle at half fill for 4*DEPTH cycles
//      (also wraps both pointers past 2*DEPTH -> catches using the extra bit as address)
//   T8 random: phases with different push/pop probabilities (fill-heavy, drain-heavy,
//      balanced, busy, idle) so full and empty are each hit many times
//   Coverage gate: the run FAILs if corner events (refused push/pop, push+pop at full
//   and at empty, full reached) never happened -- a passing TB that never hit them proves nothing.
`timescale 1ns/1ps

module sync_fifo_tb;
    parameter DEPTH  = 4;
    parameter DATA_W = 8;
    localparam ADDR_W   = $clog2(DEPTH);
    localparam N_RANDOM = 4000 + 40 * DEPTH;   // per random phase

    // ---------------- DUT ----------------
    reg clk = 0;
    always #5 clk = ~clk;

    reg              rst = 1;
    reg              wr_en = 0, rd_en = 0;
    reg [DATA_W-1:0] wr_data = 0;
    wire             full, empty, rd_valid;
    wire [DATA_W-1:0] rd_data;
    wire [ADDR_W:0]  count;

    sync_fifo #(.DATA_W(DATA_W), .DEPTH(DEPTH)) dut (
        .clk(clk), .rst(rst),
        .wr_en(wr_en), .wr_data(wr_data), .full(full),
        .rd_en(rd_en), .rd_data(rd_data), .rd_valid(rd_valid),
        .empty(empty), .count(count)
    );

    // ---------------- reference model ----------------
    reg [DATA_W-1:0] q[$];
    reg              exp_valid = 0;
    reg [DATA_W-1:0] exp_data  = 0;

    integer seed = 1;
    integer errors = 0;
    integer checking = 0;
    // coverage counters
    integer n_push = 0, n_pop = 0, n_push_refused = 0, n_pop_refused = 0;
    integer n_both_full = 0, n_both_empty = 0, n_full = 0, max_fill = 0;

    always @(posedge clk) begin : model
        integer sz;
        reg push_ok, pop_ok;
        if (rst) begin
            while (q.size() > 0) exp_data = q.pop_front();
            exp_valid = 0;
        end else begin
            sz      = q.size();
            push_ok = wr_en && (sz < DEPTH);
            pop_ok  = rd_en && (sz > 0);
            // coverage
            if (push_ok) n_push = n_push + 1;
            if (pop_ok)  n_pop  = n_pop + 1;
            if (wr_en && !push_ok) n_push_refused = n_push_refused + 1;
            if (rd_en && !pop_ok)  n_pop_refused  = n_pop_refused + 1;
            if (wr_en && rd_en && sz == DEPTH) n_both_full  = n_both_full + 1;
            if (wr_en && rd_en && sz == 0)     n_both_empty = n_both_empty + 1;
            // update (both decisions above use the fill level BEFORE this edge)
            exp_valid = pop_ok;
            if (pop_ok)  exp_data = q.pop_front();
            if (push_ok) q.push_back(wr_data);
            if (q.size() == DEPTH) n_full = n_full + 1;
            if (q.size() > max_fill) max_fill = q.size();
        end
    end

    // ---------------- checking ----------------
    task fail(input [8*12-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL t=%0t %0s: dut=%0h expected=%0h (model fill %0d)",
                         $time, what, got, exp, q.size());
        end
    endtask

    task check;
        begin
            if (checking) begin
                if (empty    !== (q.size() == 0))     fail("empty",    empty,    q.size() == 0);
                if (full     !== (q.size() == DEPTH)) fail("full",     full,     q.size() == DEPTH);
                if (count    !== q.size())            fail("count",    count,    q.size());
                if (rd_valid !== exp_valid)           fail("rd_valid", rd_valid, exp_valid);
                if (exp_valid && rd_data !== exp_data) fail("rd_data", rd_data,  exp_data);
            end
        end
    endtask

    // One clock cycle: check the outputs of the previous edge, then drive new inputs.
    task step(input r, input we, input re);
        begin
            @(negedge clk);
            check;
            rst     = r;
            wr_en   = we;
            rd_en   = re;
            wr_data = $random(seed);   // random even when wr_en=0: data must be ignored then
        end
    endtask

    function chance(input integer pct);
        chance = (({$random(seed)} % 100) < pct);
    endfunction

    task random_phase(input integer pw, input integer pr, input integer n);
        integer i;
        begin
            for (i = 0; i < n; i = i + 1) step(0, chance(pw), chance(pr));
        end
    endtask

    // ---------------- stimulus ----------------
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("sync_fifo_tb DEPTH=%0d DATA_W=%0d SEED=%0d", DEPTH, DATA_W, seed);

        // T1 reset (outputs are X before the first edge, so start checking after it)
        @(posedge clk);
        checking = 1;
        repeat (2) step(1, 0, 0);
        step(0, 0, 0);
        step(0, 0, 0);

        // T2 fill to exactly full, then 3 pushes while full
        repeat (DEPTH) step(0, 1, 0);
        repeat (3)     step(0, 1, 0);
        // T3 push+pop at exactly full (pop only), then once more at DEPTH-1 (both)
        step(0, 1, 1);
        step(0, 1, 1);
        // T4 drain, then 3 pops while empty
        repeat (DEPTH + 3) step(0, 0, 1);
        // T5 push+pop at exactly empty (push only), then drain it
        step(0, 1, 1);
        step(0, 0, 1);
        step(0, 0, 0);

        // T6 reset while not empty, with a pop in flight and a pop requested during reset
        repeat (DEPTH / 2 + 1) step(0, 1, 0);
        step(0, 0, 1);          // pop accepted -> rd_valid expected next cycle
        step(1, 1, 1);          // reset asserted together with push+pop requests
        step(0, 0, 0);          // after reset: empty, no rd_valid
        step(0, 0, 1);          // pop on the freshly reset FIFO must be refused
        step(0, 0, 0);

        // T7 sustained throughput at half fill (wraps pointers several times)
        repeat (DEPTH / 2) step(0, 1, 0);
        repeat (4 * DEPTH) step(0, 1, 1);
        repeat (DEPTH)     step(0, 0, 1);

        // T8 random phases: (push %, pop %)
        random_phase(90, 10, N_RANDOM);   // fill-heavy: sits at full
        random_phase(10, 90, N_RANDOM);   // drain-heavy: sits at empty
        random_phase(50, 50, N_RANDOM);   // balanced random walk
        random_phase(95, 95, N_RANDOM);   // busy: push+pop together most cycles
        random_phase(90, 10, N_RANDOM);   // back to full ...
        random_phase(95, 95, N_RANDOM);   // ... and busy while near full
        random_phase(10, 10, N_RANDOM);   // mostly idle

        step(0, 0, 0);
        step(0, 0, 0);

        // coverage gate
        $display("coverage: push=%0d pop=%0d push_refused=%0d pop_refused=%0d both@full=%0d both@empty=%0d full_cycles=%0d max_fill=%0d",
                 n_push, n_pop, n_push_refused, n_pop_refused, n_both_full, n_both_empty, n_full, max_fill);
        if (n_push_refused == 0 || n_pop_refused == 0 || n_both_full == 0 ||
            n_both_empty == 0 || n_full == 0 || max_fill != DEPTH) begin
            $display("FAIL coverage: a corner case was never exercised");
            errors = errors + 1;
        end

        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
