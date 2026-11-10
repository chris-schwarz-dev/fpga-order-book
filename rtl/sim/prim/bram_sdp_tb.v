// bram_sdp_tb -- self-checking testbench for rtl/src/prim/bram_sdp.v
// Run: rtl/sim/run_tests.sh bram_sdp   (OLD and NEW read-during-write, two sizes)
// Seed: vvp ... +SEED=<n>
//
// TB parameter RDW_NEW (0/1) is mapped to the DUT string parameter RDW_MODE ("OLD"/"NEW"), because
// passing a quoted string through run_tests.sh -P is fragile.
//
// How it checks
//   - Reference model: TB array `model`, updated at every posedge with we/wr_addr/wr_data.
//   - Read: when re is high at edge E, the expected data is computed AT edge E from the model
//     BEFORE this edge's write (OLD) or with this edge's write forwarded if wr_addr == rd_addr (NEW).
//     rd_valid must be 1 and rd_data must equal it at the negedge after E.
//   - rd_data must HOLD when re = 0 (ram_q only loads on re) -> checked too.
//   - Small address window in the random phase so read-during-write collisions happen often;
//     coverage gate FAILs if fewer than 50 collisions were exercised.
//
// Test list
//   T1 reset: rd_valid low during and after reset
//   T2 write every address with a pattern, read back every address (+ checks wrap at DEPTH-1)
//   T3 directed read-during-write same address (the OLD/NEW difference)
//   T4 back-to-back reads, one per cycle (throughput)
//   T5 random we/re, address window of 4 words
//   T6 reset in the middle of a read: rd_valid must be 0 after it
//   T7 INIT_FILE: a second instance (DEPTH=16, DATA_W=8) preloaded from bram_sdp_init.hex
//      (file lives next to this TB; run_tests.sh runs vvp from rtl/sim/prim/)
`timescale 1ns/1ps

module bram_sdp_tb;
    parameter RDW_NEW = 0;
    parameter DEPTH   = 64;
    parameter DATA_W  = 16;
    localparam ADDR_W   = $clog2(DEPTH);
    localparam RDW_MODE = RDW_NEW ? "NEW" : "OLD";

    reg clk = 0;
    always #5 clk = ~clk;

    reg              rst = 1, we = 0, re = 0;
    reg [ADDR_W-1:0] wr_addr = 0, rd_addr = 0;
    reg [DATA_W-1:0] wr_data = 0;
    wire [DATA_W-1:0] rd_data;
    wire             rd_valid;

    bram_sdp #(.DATA_W(DATA_W), .DEPTH(DEPTH), .RDW_MODE(RDW_MODE)) dut (
        .clk(clk), .rst(rst),
        .we(we), .wr_addr(wr_addr), .wr_data(wr_data),
        .re(re), .rd_addr(rd_addr), .rd_data(rd_data), .rd_valid(rd_valid)
    );

    // second instance for INIT_FILE
    reg        i_re = 0;
    reg  [3:0] i_addr = 0;
    wire [7:0] i_data;
    wire       i_valid;
    bram_sdp #(.DATA_W(8), .DEPTH(16), .RDW_MODE(RDW_MODE), .INIT_FILE("bram_sdp_init.hex")) dut_init (
        .clk(clk), .rst(rst), .we(1'b0), .wr_addr(4'd0), .wr_data(8'd0),
        .re(i_re), .rd_addr(i_addr), .rd_data(i_data), .rd_valid(i_valid)
    );

    // ---------------- reference model ----------------
    reg [DATA_W-1:0] model [0:DEPTH-1];
    reg              exp_valid = 0;
    reg [DATA_W-1:0] exp_data;
    reg              data_known = 0;     // rd_data is X until the first read
    integer seed = 1, errors = 0, checking = 0;
    integer n_reads = 0, n_collide = 0;

    always @(posedge clk) begin : m
        if (rst) begin
            exp_valid  = 0;
            data_known = 0;     // contract: rd_data is don't-care after reset until the next read
        end else begin
            exp_valid = re;
            if (re) begin
                n_reads = n_reads + 1;
                if (we && wr_addr == rd_addr) n_collide = n_collide + 1;
                if (RDW_NEW && we && wr_addr == rd_addr) exp_data = wr_data;
                else                                      exp_data = model[rd_addr];
                data_known = 1;
            end
        end
        if (we) model[wr_addr] = wr_data;     // after the read: OLD semantics need the old word
    end

    task fail(input [8*10-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL t=%0t %0s: dut=%0h expected=%0h", $time, what, got, exp);
        end
    endtask

    task step(input r, input w, input [ADDR_W-1:0] wa, input [DATA_W-1:0] wd, input rd, input [ADDR_W-1:0] ra);
        begin
            @(negedge clk);
            if (checking) begin
                if (rd_valid !== exp_valid)                 fail("rd_valid", rd_valid, exp_valid);
                // checked whenever known: also catches rd_data changing while re = 0
                if (data_known && rd_data !== exp_data)    fail("rd_data", rd_data, exp_data);
            end
            rst = r; we = w; wr_addr = wa; wr_data = wd; re = rd; rd_addr = ra;
        end
    endtask

    integer i, k;
    reg [7:0] init_exp [0:15];
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("bram_sdp_tb RDW_MODE=%0s DEPTH=%0d DATA_W=%0d SEED=%0d", RDW_MODE, DEPTH, DATA_W, seed);

        // T1 reset
        @(posedge clk);
        checking = 1;
        step(1, 0, 0, 0, 1, 0);       // re during reset must not give rd_valid
        step(1, 0, 0, 0, 0, 0);
        step(0, 0, 0, 0, 0, 0);

        // T2 write all, read all
        for (i = 0; i < DEPTH; i = i + 1) step(0, 1, i, i * 7 + 3, 0, 0);
        for (i = 0; i < DEPTH; i = i + 1) step(0, 0, 0, 0, 1, DEPTH - 1 - i);
        step(0, 0, 0, 0, 0, 0);
        step(0, 0, 0, 0, 0, 0);       // rd_data must hold with re = 0

        // T3 read-during-write, same address and different address
        step(0, 1, 5, 16'hAAAA, 1, 5);
        step(0, 1, 5, 16'h5555, 1, 5);
        step(0, 1, 6, 16'h1234, 1, 5);
        step(0, 0, 0, 0, 1, 6);
        step(0, 0, 0, 0, 0, 0);

        // T4 back-to-back reads
        for (i = 0; i < 2 * DEPTH; i = i + 1) step(0, 0, 0, 0, 1, i);

        // T5 random, 4-word window
        for (i = 0; i < 20000; i = i + 1) begin
            k = {$random(seed)} % 4;
            step(0, {$random(seed)} % 2, k, $random(seed), {$random(seed)} % 4 != 0, {$random(seed)} % 4);
        end

        // T6 reset during a read
        step(0, 0, 0, 0, 1, 2);
        step(1, 0, 0, 0, 1, 3);
        step(0, 0, 0, 0, 0, 0);

        // T7 INIT_FILE
        $readmemh("bram_sdp_init.hex", init_exp);
        for (i = 0; i < 17; i = i + 1) begin
            @(negedge clk);
            if (i > 0 && (i_valid !== 1 || i_data !== init_exp[i - 1])) begin
                errors = errors + 1;
                $display("FAIL T7 init addr %0d: dut=%h expected %h", i - 1, i_data, init_exp[i - 1]);
            end
            i_re = (i < 16); i_addr = i;
        end

        step(0, 0, 0, 0, 0, 0);
        $display("coverage: reads=%0d read-during-write same address=%0d", n_reads, n_collide);
        if (n_collide < 50) begin $display("FAIL coverage: too few collisions"); errors = errors + 1; end
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
