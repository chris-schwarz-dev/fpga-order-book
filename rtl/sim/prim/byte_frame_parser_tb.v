// byte_frame_parser_tb -- self-checking testbench for rtl/src/prim/byte_frame_parser.v
// Run: rtl/sim/run_tests.sh byte_frame_parser   (DROP_W=16, and DROP_W=3 to hit saturation)
// Seed: vvp ... +SEED=<n>
//
// How it checks (generator-side expectations, NOT a second parser)
//   - The TB builds the input stream segment by segment. Each segment knows what the DUT must emit:
//       good frame     -> one P event per payload byte (type, data, first, last), then R ok
//       bad checksum   -> the same P events (cut-through!), then R bad
//       oversized len  -> A5, type, len 33..255, nothing else; DUT must emit nothing
//       garbage        -> 0..4 random bytes != 0xA5 between segments; DUT must emit nothing
//     Payload bytes are fully random and DO include 0xA5 (spec question 2: no mis-resync inside a
//     frame, because the FSM only hunts for SYNC in HUNT).
//   - Expected events go into one ordered queue; the monitor (negedge) pops one per out_valid /
//     frame_ok / frame_bad pulse and compares. Any pulse with an empty queue is a FAIL.
//   - drop_count compared after every bad frame: min(bad frames since reset, 2^DROP_W - 1).
//   - in_valid is dropped randomly mid-frame (stall test, spec point 6) except in the back-to-back
//     phase (spec point 5: zero gap, 1 byte/cycle).
//   - Latency: cycles from the cycle the first payload byte is on in_data to the cycle out_first is high.
//   - Mid-frame reset: frame cut in the middle, reset, expected queue flushed, next frame must parse.
//
// Not done here (spec asks for it, your part): a Python-generated stream read with $readmemh, so that
// generator and checker are independent of this TB.
`timescale 1ns/1ps

module byte_frame_parser_tb;
    parameter DROP_W = 16;
    localparam MAX_LEN = 32;
    localparam [7:0] SYNC = 8'hA5;

    reg clk = 0;
    always #5 clk = ~clk;

    reg       rst = 1, in_valid = 0;
    reg [7:0] in_data = 0;
    wire [7:0] out_type, out_data;
    wire       out_valid, out_first, out_last, frame_ok, frame_bad;
    wire [DROP_W-1:0] drop_count;

    byte_frame_parser #(.SYNC(SYNC), .MAX_LEN(MAX_LEN), .DROP_W(DROP_W)) dut (
        .clk(clk), .rst(rst), .in_data(in_data), .in_valid(in_valid),
        .out_type(out_type), .out_data(out_data), .out_valid(out_valid),
        .out_first(out_first), .out_last(out_last),
        .frame_ok(frame_ok), .frame_bad(frame_bad), .drop_count(drop_count)
    );

    // ---------------- stream + expectations ----------------
    reg [7:0]  in_q[$];        // bytes to send
    reg        mark_q[$];      // 1 = first payload byte of a frame (latency start)
    // expected event: {kind[1:0], type[7:0], data[7:0], first, last}; kind 0=P 1=ok 2=bad
    reg [19:0] exp_q[$];

    integer seed = 1, errors = 0;
    integer n_good = 0, n_bad = 0, n_long = 0, n_bytes_a5_in_payload = 0, n_stalls = 0;
    integer bad_since_reset = 0;
    integer cyc = 0, t_first = -1, lat_min = 1000, lat_max = 0;

    task fail(input [8*14-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL t=%0t %0s: dut=%0h expected=%0h", $time, what, got, exp);
        end
    endtask

    task put(input [7:0] b, input m);
        begin in_q.push_back(b); mark_q.push_back(m); end
    endtask

    task gen_garbage;
        integer n, k;
        reg [7:0] b;
        begin
            n = {$random(seed)} % 5;
            for (k = 0; k < n; k = k + 1) begin
                b = $random(seed);
                if (b == SYNC) b = 8'h00;
                put(b, 0);
            end
        end
    endtask

    // len < 0 means random 0..MAX_LEN; corrupt = flip a checksum bit
    task gen_frame(input integer len_in, input corrupt);
        integer len, k;
        reg [7:0] t, b, chk;
        begin
            len = (len_in < 0) ? {$random(seed)} % (MAX_LEN + 1) : len_in;
            t = $random(seed);
            put(SYNC, 0); put(t, 0); put(len, 0);
            chk = t ^ len;
            for (k = 0; k < len; k = k + 1) begin
                b = $random(seed);
                if ({$random(seed)} % 8 == 0) b = SYNC;     // sync byte inside payload
                if (b == SYNC) n_bytes_a5_in_payload = n_bytes_a5_in_payload + 1;
                put(b, k == 0);
                chk = chk ^ b;
                exp_q.push_back({2'd0, t, b, k == 0, k == len - 1});
            end
            if (corrupt) chk = chk ^ (8'h01 << ({$random(seed)} % 8));
            put(chk, 0);
            exp_q.push_back({corrupt ? 2'd2 : 2'd1, 8'h00, 8'h00, 2'b00});
            if (corrupt) n_bad = n_bad + 1; else n_good = n_good + 1;
        end
    endtask

    task gen_long;
        begin
            // 1 in 4: exactly MAX_LEN+1 (the boundary an off-by-one would miss)
            put(SYNC, 0); put($random(seed), 0);
            put(({$random(seed)} % 4 == 0) ? MAX_LEN + 1 : MAX_LEN + 1 + {$random(seed)} % (255 - MAX_LEN), 0);
            n_long = n_long + 1;
        end
    endtask

    // ---------------- driver ----------------
    integer stall_pct = 30;
    always @(negedge clk) begin
        if (!rst && in_q.size() > 0 && !(({$random(seed)} % 100) < stall_pct)) begin
            in_valid = 1;
            in_data  = in_q.pop_front();
            if (mark_q.pop_front()) t_first = cyc;       // cycle in which the byte sits on in_data
        end else begin
            if (!rst && in_q.size() > 0) n_stalls = n_stalls + 1;
            in_valid = 0;
            in_data  = $random(seed);                   // must be ignored while in_valid = 0
        end
    end

    // ---------------- monitor ----------------
    reg [19:0] e;
    integer max_drop;
    always @(posedge clk) cyc <= cyc + 1;
    always @(negedge clk) begin
        max_drop = (1 << DROP_W) - 1;
        if (!rst) begin
            if ((out_valid + frame_ok + frame_bad) > 1) fail("2 pulses", {out_valid, frame_ok, frame_bad}, 0);
            if (out_valid || frame_ok || frame_bad) begin
                if (exp_q.size() == 0) fail("unexpected out", {out_valid, frame_ok, frame_bad}, 0);
                else begin
                    e = exp_q.pop_front();
                    if (e[19:18] == 0) begin
                        if (!out_valid)              fail("want payload", {frame_ok, frame_bad}, 0);
                        else begin
                            if (out_type  !== e[17:10]) fail("out_type",  out_type,  e[17:10]);
                            if (out_data  !== e[9:2])   fail("out_data",  out_data,  e[9:2]);
                            if (out_first !== e[1])     fail("out_first", out_first, e[1]);
                            if (out_last  !== e[0])     fail("out_last",  out_last,  e[0]);
                            if (e[1] && t_first >= 0) begin
                                if (cyc - t_first < lat_min) lat_min = cyc - t_first;
                                if (cyc - t_first > lat_max) lat_max = cyc - t_first;
                            end
                        end
                    end else begin
                        if (frame_ok  !== (e[19:18] == 1)) fail("frame_ok",  frame_ok,  e[19:18] == 1);
                        if (frame_bad !== (e[19:18] == 2)) fail("frame_bad", frame_bad, e[19:18] == 2);
                        if (frame_bad) begin
                            bad_since_reset = bad_since_reset + 1;
                            if (drop_count !== ((bad_since_reset > max_drop) ? max_drop : bad_since_reset))
                                fail("drop_count", drop_count, bad_since_reset);
                        end
                    end
                end
            end
        end
    end

    task wait_drained;
        begin
            while (in_q.size() > 0) @(posedge clk);
            repeat (3) @(posedge clk);
            if (exp_q.size() != 0) fail("missing events", exp_q.size(), 0);
        end
    endtask

    integer i, r;
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("byte_frame_parser_tb DROP_W=%0d SEED=%0d", DROP_W, seed);

        // reset: no pulses, counter cleared
        repeat (3) @(posedge clk);
        @(negedge clk) rst = 0;
        @(negedge clk);
        if (drop_count !== 0 || out_valid !== 0 || frame_ok !== 0 || frame_bad !== 0)
            fail("after reset", {drop_count, out_valid, frame_ok, frame_bad}, 0);

        // directed: len 0, len 1, len MAX, a bad one, an oversized one, back to back
        gen_frame(0, 0); gen_frame(1, 0); gen_frame(MAX_LEN, 0); gen_frame(3, 1);
        gen_long; gen_frame(2, 0);
        wait_drained;

        // random mix with stalls
        for (i = 0; i < 3000; i = i + 1) begin
            r = {$random(seed)} % 100;
            gen_garbage;
            if      (r < 70) gen_frame(-1, 0);
            else if (r < 90) gen_frame(-1, 1);
            else             gen_long;
            if (in_q.size() > 200) wait_drained;
        end
        wait_drained;

        // back-to-back, no gaps, no stalls: must sustain 1 byte/cycle (no input backpressure exists,
        // so any lost byte shows up as a mismatch)
        stall_pct = 0;
        for (i = 0; i < 300; i = i + 1) gen_frame(-1, ({$random(seed)} % 10) == 0);
        wait_drained;

        // mid-frame reset
        stall_pct = 0;
        gen_frame(20, 0);
        repeat (10) @(posedge clk);                 // ~half the frame is in
        @(negedge clk) rst = 1;
        in_q.delete(); mark_q.delete(); exp_q.delete();
        bad_since_reset = 0;
        @(negedge clk) rst = 0;
        gen_frame(5, 0);
        wait_drained;

        $display("frames good=%0d bad=%0d oversized=%0d  0xA5 inside payload=%0d  stalls=%0d  drop_count=%0d",
                 n_good, n_bad, n_long, n_bytes_a5_in_payload, n_stalls, drop_count);
        $display("MEASURED first payload byte in -> out_first: min=%0d max=%0d cycles", lat_min, lat_max);
        if (DROP_W < 8 && n_bad < (1 << DROP_W)) begin
            $display("FAIL coverage: saturation of drop_count not reached");
            errors = errors + 1;
        end
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
