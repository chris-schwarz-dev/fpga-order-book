// reset_sync_tb -- self-checking testbench for rtl/src/prim/reset_sync.v
// Run: rtl/sim/run_tests.sh reset_sync   (STAGES=2,3,4)
//
// Contract checked (asynchronous assert, synchronous deassert)
//   T1 power-up: arst_in rises at 0.5 ns -> rst_out high before any clk edge
//   T2 release: arst_in falls between edges -> rst_out stays high for exactly STAGES posedges,
//      falls on the STAGES-th one (measured, printed)
//   T3 stays low: 50 cycles with arst_in low -> rst_out never rises
//   T4 async assert mid-cycle: arst_in rises 2 ns after a posedge -> rst_out high within 1 ns,
//      i.e. WITHOUT waiting for the next clk edge
//   T5 short glitch on arst_in (3 ns, between edges) -> rst_out asserts and still needs a full
//      STAGES-edge release (a glitch must not produce a shortened reset)
//   T6 re-assert during release (arst_in rises again after STAGES-1 edges) -> release restarts
//   T7 stopped clock: arst_in rises while clk is not toggling -> rst_out still asserts
//      (this is the whole point of the async assert: reset works without a running clock / PLL lock)
//
// Not checkable in sim: metastability of the first flop when arst_in falls right at an edge.
// That is why there are STAGES flops; the release then just happens one edge later.
`timescale 1ns/1ps

module reset_sync_tb;
    parameter STAGES = 2;

    reg clk = 0, run = 1;
    always #5 if (run) clk = ~clk;

    reg  arst = 0;      // rises at 0.5 ns: an always @(posedge arst_in) needs an EDGE, a constant 1 from t=0 gives X
    wire rst_out;
    integer errors = 0;

    reset_sync #(.STAGES(STAGES)) dut (.clk(clk), .arst_in(arst), .rst_out(rst_out));

    task chk(input exp, input [8*24-1:0] what);
        begin
            if (rst_out !== exp) begin
                errors = errors + 1;
                $display("FAIL t=%0t %0s: rst_out=%b expected %b", $time, what, rst_out, exp);
            end
        end
    endtask

    // release arst at a negedge, return number of posedges until rst_out is low
    task release_and_count(output integer edges);
        begin
            @(negedge clk) arst = 0;
            edges = 0;
            while (rst_out === 1 && edges < 20) begin
                @(posedge clk); #1;
                edges = edges + 1;
            end
        end
    endtask

    integer n, i;
    initial begin
        $display("reset_sync_tb STAGES=%0d", STAGES);

        // T1 power-up
        #0.5 arst = 1;
        #0.5 chk(1, "T1 power-up");

        // T2 release
        repeat (3) @(posedge clk);
        release_and_count(n);
        $display("T2 release after %0d edges (expected %0d)", n, STAGES);
        if (n != STAGES) begin errors = errors + 1; $display("FAIL T2 release latency"); end

        // T3 stays low
        for (i = 0; i < 50; i = i + 1) begin @(negedge clk); chk(0, "T3 stays low"); end

        // T4 async assert mid-cycle
        @(posedge clk); #2 arst = 1; #1 chk(1, "T4 async assert");
        release_and_count(n);
        if (n != STAGES) begin errors = errors + 1; $display("FAIL T4 release latency %0d", n); end

        // T5 glitch
        repeat (5) @(posedge clk);
        #1 arst = 1; #1 chk(1, "T5 glitch assert"); #2 arst = 0;
        n = 0;
        while (rst_out === 1 && n < 20) begin @(posedge clk); #1 n = n + 1; end
        $display("T5 glitch: reset held for %0d edges (expected %0d)", n, STAGES);
        if (n != STAGES) begin errors = errors + 1; $display("FAIL T5 glitch shortened reset"); end

        // T6 re-assert during release
        @(negedge clk) arst = 1;
        @(negedge clk) arst = 0;
        repeat (STAGES - 1) @(posedge clk);
        #1 chk(1, "T6 before re-assert");
        @(negedge clk) arst = 1;
        @(negedge clk) arst = 0;
        n = 0;
        while (rst_out === 1 && n < 20) begin @(posedge clk); #1 n = n + 1; end
        if (n != STAGES) begin errors = errors + 1; $display("FAIL T6 restart release %0d", n); end

        // T7 stopped clock
        repeat (3) @(posedge clk);
        #1 chk(0, "T7 before stop");
        run = 0;
        #40 arst = 1; #1 chk(1, "T7 assert without clock");

        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
