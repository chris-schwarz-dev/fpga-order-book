// udp_tx_tb -- self-checking testbench for rtl/src/eth/udp_tx.v (spec: docs/specs/udp_tx.md section 1)
// Run: rtl/sim/run_tests.sh udp_tx   (PRE: python -m tools.tx_vectors; PAY_LEN = 32 and 5)
// Seed: vvp ... +SEED=<n>  (gaps, back-pressure)
//
// Expected frames come from python/net/frames.py (tx_vectors.py): header bytes incl. the IPv4 checksum computed by
// inet_checksum, so the constant checksum in the RTL is checked against an independent implementation.
//   - every accepted output byte (out_valid && out_ready at a clock edge) == the next expected frame byte,
//     sop on byte 0 of a frame, eop on byte 42 + PAY_LEN - 1, nothing else
//   - HOLD: while out_valid && !out_ready the byte and its flags must not change and out_valid must stay 1
//   - GAP-FREE: inside a frame out_valid never drops while out_ready = 1 (the MAC would see a hole)
//   - pay_ready is 0 during the 42 header cycles (exactly PAY_LEN producer bytes are read per packet)
//   - cnt_pkts / cnt_err at the end == packets / bad packets of the vector set
// Phases: 1 out_ready = 1, 100-cycle gaps (clean latency numbers) | 2 random back-pressure + random gaps
//         3 out_ready = 1, packets back to back (throughput), then a reset in the middle of a packet
`timescale 1ns/1ps

module udp_tx_tb;
    parameter PAY_LEN = 32;
    localparam integer FL = 42 + PAY_LEN;
    localparam integer MAXW = 20000, MAXB = 40000;
    localparam PATH = "../../../build/sim/";

    reg clk = 0;
    always #4 clk = ~clk;
    reg rst = 1;
    reg [7:0] pay_data = 0;
    reg pay_valid = 0, pay_sop = 0, pay_eop = 0, out_ready = 1;
    wire pay_ready, out_valid, out_sop, out_eop;
    wire [7:0] out_data;
    wire [15:0] cnt_pkts, cnt_err;

    udp_tx #(.PAY_LEN(PAY_LEN)) dut (
        .clk(clk), .rst(rst), .pay_data(pay_data), .pay_valid(pay_valid), .pay_sop(pay_sop), .pay_eop(pay_eop),
        .pay_ready(pay_ready), .out_data(out_data), .out_valid(out_valid), .out_sop(out_sop), .out_eop(out_eop),
        .out_ready(out_ready), .cnt_pkts(cnt_pkts), .cnt_err(cnt_err));

    reg [10:0] in_mem [0:MAXW-1];
    reg [7:0]  exp_mem [0:MAXB-1];
    reg [31:0] n_mem [0:2];
    integer NW, NP, NE, NB;
    reg [8*80-1:0] fname;

    integer errors = 0, phase = 0, seed = 1, k = 0, w, backp = 0, gapmax = 0;
    task fail(input [8*40-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t phase %0d byte#%0d %0s: dut=%0h expected=%0h", $time, phase, k, what, got, exp);
        end
    endtask
    function integer rnd(input integer n); rnd = {$random(seed)} % n; endfunction

    // ---------------- output monitor: sampled at the clock edge, before the DUT updates ----------------
    reg pv = 0, pr = 0;
    reg [9:0] pf = 0;
    integer in_frame = 0, pay_reads = 0, cyc = 0;
    integer t_first_in = -1, lat_min = 1000000, lat_max = -1;
    always @(posedge clk) begin
        cyc = cyc + 1;
        if (!rst) begin
            // hold rule (previous cycle: valid and not accepted)
            if (pv && !pr && !(out_valid && {out_sop, out_eop, out_data} === pf)) fail("output changed while stalled", {out_valid, out_sop, out_eop, out_data}, {1'b1, pf});
            // gap-free rule
            if (in_frame && !out_valid && out_ready) fail("gap inside a frame", 0, 1);
            if (out_valid && out_ready) begin
                if (k >= NB) fail("more output bytes than expected", k, NB);
                else begin
                    if (out_data !== exp_mem[k]) fail("frame byte", out_data, exp_mem[k]);
                    if (out_sop !== ((k % FL) == 0)) fail("sop", out_sop, (k % FL) == 0);
                    if (out_eop !== ((k % FL) == FL - 1)) fail("eop", out_eop, (k % FL) == FL - 1);
                end
                if (out_sop) begin
                    in_frame = 1;
                    if (t_first_in >= 0) begin
                        if (cyc - t_first_in < lat_min) lat_min = cyc - t_first_in;
                        if (cyc - t_first_in > lat_max) lat_max = cyc - t_first_in;
                        t_first_in = -1;
                    end
                end
                if (out_eop) in_frame = 0;
                k = k + 1;
            end
            if (pay_valid && pay_ready) pay_reads = pay_reads + 1;
            // pay_ready must not be 1 while the header is being sent
            if (pay_ready && dut.state != 2) fail("pay_ready outside the payload state", dut.state, 2);
        end
        else in_frame = 0;
        pv <= out_valid;  pr <= out_ready;  pf <= {out_sop, out_eop, out_data};
    end

    // ---------------- driver ----------------
    reg acc = 0, pkt_start = 1;
    always @(posedge clk) if (pay_valid && pay_ready) acc = 1;     // blocking: the driver reads it at the next negedge

    always @(negedge clk) out_ready = (backp == 0) ? 1'b1 : (rnd(100) >= backp);

    task drive(input integer gmin, input integer gmax, input integer count_words);
        integer i;
        reg [10:0] x;
        begin
            @(negedge clk);
            for (i = 0; i < count_words; i = i + 1) begin
                x = in_mem[i];
                pay_valid = 1; pay_data = x[7:0]; pay_eop = x[8]; pay_sop = x[9];
                if (pkt_start) begin t_first_in = cyc + 1; pkt_start = 0; end
                acc = 0;
                @(negedge clk);
                while (!acc) @(negedge clk);
                if (x[10]) begin
                    pkt_start = 1;
                    pay_valid = 0; pay_sop = 0; pay_eop = 0;
                    repeat (gmin + ((gmax > gmin) ? rnd(gmax - gmin + 1) : 0)) @(negedge clk);
                end
            end
            pay_valid = 0;
            repeat (FL + 40) @(negedge clk);
        end
    endtask

    task check_end;
        begin
            if (k != NB) fail("output bytes at end of phase", k, NB);
            if (cnt_pkts != NP) fail("cnt_pkts", cnt_pkts, NP);
            if (cnt_err  != NE) fail("cnt_err", cnt_err, NE);
            if (pay_reads != NW) fail("producer bytes read", pay_reads, NW);
        end
    endtask

    task do_reset;
        begin
            @(negedge clk); pay_valid = 0; rst = 1;
            repeat (2) @(negedge clk);
            if (out_valid || cnt_pkts != 0 || cnt_err != 0) fail("state during reset", out_valid, 0);
            rst = 0; k = 0; pay_reads = 0; in_frame = 0; pv = 0; pr = 0;
            @(negedge clk);
        end
    endtask

    initial begin
        if ($value$plusargs("SEED=%d", seed)) ;
        $sformat(fname, "%0sudptx%0d_n.hex", PATH, PAY_LEN);   $readmemh(fname, n_mem);
        NW = n_mem[0]; NP = n_mem[1]; NE = n_mem[2]; NB = NP * FL;
        if (NW > MAXW || NB > MAXB) begin $display("FAIL: vectors too big"); $finish; end
        $sformat(fname, "%0sudptx%0d_in.hex", PATH, PAY_LEN);  $readmemh(fname, in_mem, 0, NW - 1);
        $sformat(fname, "%0sudptx%0d_exp.hex", PATH, PAY_LEN); $readmemh(fname, exp_mem, 0, NB - 1);
        $display("udp_tx_tb: PAY_LEN=%0d SEED=%0d  %0d packets, %0d producer words, %0d frame bytes", PAY_LEN, seed, NP, NW, NB);

        phase = 1; do_reset; backp = 0;  drive(100, 100, NW); check_end;
        $display("  MEASURED: first producer byte offered -> first header byte out: %0d..%0d cycles (idle, no back-pressure)", lat_min, lat_max);
        $display("  MEASURED: header %0d cycles, then PAY_LEN = %0d payload cycles: frame = %0d cycles on the wire", 42, PAY_LEN, FL);
        phase = 2; do_reset; backp = 40; drive(0, 6, NW); check_end;
        phase = 3; do_reset; backp = 0;  drive(0, 0, NW); check_end;
        // reset in the middle of a packet: nothing may come out afterwards from the old packet
        do_reset;
        begin : mid
            @(negedge clk);
            pay_valid = 1; pay_sop = 1; pay_eop = 0; pay_data = 8'hA5;
            repeat (30) @(negedge clk);
            pay_valid = 0; rst = 1;
            repeat (2) @(negedge clk);
            rst = 0; k = NB;                                  // any output byte now is a fail (k >= NB)
            repeat (FL + 20) @(negedge clk);
            if (out_valid) fail("output after reset", 1, 0);
        end
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin #(8 * 3000000); $display("FAIL: timeout"); $finish; end
endmodule
