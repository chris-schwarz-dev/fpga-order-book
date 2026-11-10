// async_fifo_tb -- self-checking testbench for rtl/src/prim/async_fifo.v
// Run: rtl/sim/run_tests.sh async_fifo   (4 clock setups, see PARAMS in run_tests.sh)
// Seed: vvp ... +SEED=<n>
//
// Clocks: half periods in ps (WR_HALF, RD_HALF); RD_PHASE delays the first rd_clk edge.
// Setups used: writer faster, reader faster, near-equal non-integer ratio with phase offset,
// and a larger DEPTH.
//
// How it checks
//   - Scoreboard: SV queue. A word is pushed at a wr_clk posedge when wr_en && !full (DUT flag is
//     legitimately used here: an async FIFO's full is allowed to be late, so the TB cannot predict it).
//     Every rd_valid word must equal the queue front. At the end the FIFO is drained and the number
//     of words read must equal the number written (nothing lost / duplicated).
//   - Safety (spec point 3): `occ` = words pushed - words popped (true occupancy).
//       at a wr_clk edge: occ == DEPTH  -> full  must be 1  (never "not full" when full)
//       at a rd_clk edge: occ == 0      -> empty must be 1  (never "not empty" when empty)
//     The reverse (full while occ < DEPTH) is allowed: that is the conservative lag.
//   - Overflow guard: occ must never exceed DEPTH.
//   - Inputs change at the negedge of their own clock.
//   - Latency (spec point 6): a phase with an empty FIFO, rd_en held high and single isolated writes.
//     Measured = rd_clk posedges after the write edge up to and including the edge that sets rd_valid.
//   - Coverage gate: full reached, empty-refused pops, refused pushes, max fill == DEPTH.
//
// Reset assumption tested: both resets asserted together at start; wr_rst released first, rd_rst a
// few rd cycles later; no writes until both are released.
//
// Known limitation: Icarus has no metastability -> this proves the protocol, not CDC safety.
// Bug injection (yours to do): replace to_gray(x) with x and rerun -- does this TB fail? If not,
// which stimulus would provoke it?
`timescale 1ns/1ps

module async_fifo_tb;
    parameter DEPTH    = 8;
    parameter DATA_W   = 16;
    parameter WR_HALF  = 4000;    // ps
    parameter RD_HALF  = 6500;    // ps
    parameter RD_PHASE = 0;       // ps
    localparam N_WORDS = 3000;    // per random phase

    reg wr_clk = 0, rd_clk = 0;
    always #(WR_HALF * 0.001) wr_clk = ~wr_clk;
    initial begin
        #(RD_PHASE * 0.001);
        forever #(RD_HALF * 0.001) rd_clk = ~rd_clk;
    end

    reg              wr_rst = 1, rd_rst = 1, wr_en = 0, rd_en = 0;
    reg [DATA_W-1:0] wr_data = 0;
    wire             full, empty, rd_valid;
    wire [DATA_W-1:0] rd_data;

    async_fifo #(.DATA_W(DATA_W), .DEPTH(DEPTH)) dut (
        .wr_clk(wr_clk), .wr_rst(wr_rst), .wr_en(wr_en), .wr_data(wr_data), .full(full),
        .rd_clk(rd_clk), .rd_rst(rd_rst), .rd_en(rd_en), .rd_data(rd_data), .rd_valid(rd_valid),
        .empty(empty)
    );

    // ---------------- scoreboard ----------------
    reg [DATA_W-1:0] sb[$];
    integer seed = 1, errors = 0;
    integer occ = 0, max_occ = 0;
    integer n_wr = 0, n_rd = 0, n_push_refused = 0, n_pop_refused = 0, n_full_edges = 0;
    reg     exp_valid = 0;
    reg [DATA_W-1:0] exp_data;

    task fail(input [8*16-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL t=%0t %0s: dut=%0h expected=%0h (occ %0d)", $time, what, got, exp, occ);
        end
    endtask

    always @(posedge wr_clk) begin
        if (!wr_rst) begin
            if (occ == DEPTH && full !== 1) fail("full missing", full, 1);
            if (full) n_full_edges = n_full_edges + 1;
            if (wr_en && !full) begin
                sb.push_back(wr_data);
                n_wr = n_wr + 1;
                occ  = occ + 1;
                if (occ > max_occ) max_occ = occ;
                if (occ > DEPTH) fail("overflow", occ, DEPTH);
            end
            if (wr_en && full) n_push_refused = n_push_refused + 1;
        end
    end

    // latency measurement state
    reg     lat_phase = 0, lat_pending = 0;
    realtime t_push;
    integer lat_edges = 0, lat_min = 1000, lat_max = 0, lat_n = 0;

    always @(posedge rd_clk) begin
        if (!rd_rst) begin
            if (occ == 0 && empty !== 1) fail("empty missing", empty, 1);
            if (lat_pending && $realtime > t_push) lat_edges = lat_edges + 1;
            exp_valid = rd_en && !empty;
            if (rd_en && empty) n_pop_refused = n_pop_refused + 1;
            if (exp_valid) begin
                if (sb.size() == 0) begin
                    fail("pop from empty", 0, 0);
                    exp_valid = 0;
                end else begin
                    exp_data = sb.pop_front();
                    n_rd = n_rd + 1;
                    occ  = occ - 1;
                end
            end
        end else begin
            exp_valid = 0;
        end
    end

    always @(negedge rd_clk) begin
        if (!rd_rst) begin
            if (rd_valid !== exp_valid)               fail("rd_valid", rd_valid, exp_valid);
            if (exp_valid && rd_data !== exp_data)    fail("rd_data", rd_data, exp_data);
            if (lat_pending && rd_valid === 1) begin
                if (lat_edges < lat_min) lat_min = lat_edges;
                if (lat_edges > lat_max) lat_max = lat_edges;
                lat_n = lat_n + 1;
                lat_pending = 0;
            end
        end
    end

    function chance(input integer pct);
        chance = (({$random(seed)} % 100) < pct);
    endfunction

    // ---------------- writer / reader processes ----------------
    integer wr_pct = 0, rd_pct = 0;
    reg     stop = 0;

    initial begin : writer
        forever begin
            @(negedge wr_clk);
            if (!lat_phase) begin
                wr_en   = !stop && chance(wr_pct);
                wr_data = $random(seed);
            end
        end
    end

    initial begin : reader
        forever begin
            @(negedge rd_clk);
            if (!lat_phase) rd_en = chance(rd_pct);
        end
    end

    task run_phase(input integer pw, input integer pr, input integer words);
        integer start;
        begin
            start = n_wr;
            wr_pct = pw; rd_pct = pr;
            while (n_wr - start < words) @(posedge wr_clk);
        end
    endtask

    integer i;
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("async_fifo_tb DEPTH=%0d DATA_W=%0d wr=%0.3fns rd=%0.3fns phase=%0.3fns SEED=%0d",
                 DEPTH, DATA_W, 2 * WR_HALF * 0.001, 2 * RD_HALF * 0.001, RD_PHASE * 0.001, seed);

        // reset: release write side first, read side 3 rd cycles later
        repeat (4) @(posedge wr_clk);
        @(negedge wr_clk) wr_rst = 0;
        repeat (3) @(posedge rd_clk);
        @(negedge rd_clk) rd_rst = 0;
        repeat (4) @(posedge wr_clk);
        if (empty !== 1 || full !== 0) fail("after reset", {full, empty}, 2'b01);

        // random phases: (write %, read %)
        run_phase(90, 20, N_WORDS);    // fill-heavy: sits at full
        run_phase(20, 90, N_WORDS);    // drain-heavy: sits at empty
        run_phase(50, 50, N_WORDS);
        run_phase(100, 100, N_WORDS);  // both sides every cycle: throughput
        run_phase(70, 70, N_WORDS);

        // drain
        stop = 1; rd_pct = 100;
        while (occ > 0) @(posedge rd_clk);
        repeat (10) @(posedge rd_clk);

        // latency: empty FIFO, reader always ready, isolated single writes
        lat_phase = 1;
        @(negedge rd_clk) rd_en = 1;
        for (i = 0; i < 40; i = i + 1) begin
            @(negedge wr_clk) begin wr_en = 1; wr_data = i; end
            @(posedge wr_clk) begin t_push = $realtime; lat_edges = 0; lat_pending = 1; end
            @(negedge wr_clk) wr_en = 0;
            while (lat_pending) @(posedge rd_clk);
            repeat ({$random(seed)} % 7 + 3) @(posedge wr_clk);   // vary the phase between clocks
        end
        repeat (10) @(posedge rd_clk);

        $display("words written=%0d read=%0d  max fill=%0d/%0d  full edges=%0d  refused push=%0d pop=%0d",
                 n_wr, n_rd, max_occ, DEPTH, n_full_edges, n_push_refused, n_pop_refused);
        $display("MEASURED write->rd_valid latency: min=%0d max=%0d rd_clk edges (%0d samples)",
                 lat_min, lat_max, lat_n);
        if (n_rd != n_wr || sb.size() != 0) fail("lost words", n_rd, n_wr);
        if (max_occ != DEPTH || n_push_refused == 0 || n_pop_refused == 0 || lat_n != 40) begin
            $display("FAIL coverage: full never reached / no refused push or pop / latency not measured");
            errors = errors + 1;
        end
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
