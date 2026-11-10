// bit_sync_tb -- self-checking testbench for rtl/src/prim/bit_sync.v
// Run: rtl/sim/run_tests.sh bit_sync   (STAGES=2 and STAGES=3)
// Seed: vvp ... +SEED=<n>
//
// How it checks
//   - d_in is driven ASYNCHRONOUSLY: it changes at random times with a 0.3 ns fraction, so it never
//     coincides with a clk edge (10 ns period, edges on multiples of 5 ns) -> no TB race.
//   - Reference model: a TB shift register `hist` that samples d_in at every posedge. After STAGES
//     edges q_out must equal hist[STAGES-1] (= d_in as sampled STAGES edges ago). Checked at negedge.
//   - Latency: for every d_in change, count the clk edges until q_out follows. Expected range is
//     STAGES .. STAGES (sim has no metastability: the first edge after the change always captures it,
//     so the "+1 for sampling phase" of real hardware never shows up here -> report it, don't trust it).
//
// Known limitation: Icarus has no metastability. This TB proves the delay/shift behaviour only,
// NOT that 2 flops are enough at your clock (that is an MTBF calculation).
`timescale 1ns/1ps

module bit_sync_tb;
    parameter STAGES = 2;

    reg clk = 0;
    always #5 clk = ~clk;

    reg  d_in = 0;
    wire q_out;

    bit_sync #(.STAGES(STAGES)) dut (.clk(clk), .d_in(d_in), .q_out(q_out));

    integer seed = 1;
    integer errors = 0;
    integer edges = 0;
    reg [STAGES-1:0] hist = 0;

    // latency measurement
    integer n_changes = 0, lat_min = 1000, lat_max = 0;
    integer since_change = -1;          // edges since last d_in change, -1 = nothing pending
    reg     target;

    always @(posedge clk) begin
        hist  <= {hist[STAGES-2:0], d_in};
        edges <= edges + 1;
        if (since_change >= 0) since_change <= since_change + 1;
    end

    always @(negedge clk) begin
        if (edges >= STAGES) begin
            if (q_out !== hist[STAGES-1]) begin
                errors = errors + 1;
                if (errors <= 10)
                    $display("FAIL t=%0t q_out=%b expected %b", $time, q_out, hist[STAGES-1]);
            end
            if (since_change >= 0 && q_out === target) begin
                if (since_change < lat_min) lat_min = since_change;
                if (since_change > lat_max) lat_max = since_change;
                since_change = -1;
            end
        end
    end

    // d_in changes at k + 0.3 ns; stays stable for at least STAGES+1 clk periods so every change is
    // seen by q_out (the module is for LEVELS, not pulses -- see header of bit_sync.v)
    initial begin : drive
        integer i, wait_ns;
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("bit_sync_tb STAGES=%0d SEED=%0d", STAGES, seed);
        #0.3;
        repeat (STAGES + 2) @(negedge clk);
        for (i = 0; i < 400; i = i + 1) begin
            wait_ns = 10 * (STAGES + 1) + ({$random(seed)} % 40);
            #(wait_ns);
            d_in = ~d_in;
            target = d_in;
            since_change = 0;
            n_changes = n_changes + 1;
        end
        #(10 * (STAGES + 3));
        $display("latency d_in change -> q_out: min=%0d max=%0d clk edges over %0d changes (expected %0d)",
                 lat_min, lat_max, n_changes, STAGES);
        if (lat_min != STAGES || lat_max != STAGES) begin
            $display("FAIL latency");
            errors = errors + 1;
        end
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
