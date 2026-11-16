// event_formatter_tb -- self-checking testbench for rtl/src/top/event_formatter.v (spec: docs/specs/udp_tx.md section 2)
// Run: rtl/sim/run_tests.sh event_formatter   (PRE: python -m tools.tx_vectors -> build/sim/ev_*.hex)
// Seed: vvp ... +SEED=<n>  (event times, sink back-pressure)
//
// Events are one-cycle strobes. The TB keeps its own account of what the DUT must do:
//   - an event with ev_ready = 1 at the clock edge is ACCEPTED, with ev_ready = 0 it is DROPPED (counted)
//   - the r-th accepted record must be the 32 bytes Python's struct.pack gave for that event (ev_rec.hex, seq field
//     zero), with bytes 4..7 = r big endian (seq of the first record = 0), sop on byte 0, eop on byte 31
//   - HOLD: while pay_valid && !pay_ready the byte and flags must not change
//   - ev_ready == !pay_valid (busy), exactly 32 bytes per record
//   - end of phase: cnt_events == accepted, cnt_dropped == dropped, records out == accepted
// Phases: 1 sink always ready, events 50+ cycles apart (no drop allowed) | 2 sink 50% ready, events 0..40 cycles apart
//         3 sink always ready, an event EVERY cycle (most are dropped; the drop count is the point)
`timescale 1ns/1ps

module event_formatter_tb;
    localparam integer MAXE = 4000, RL = 32;
    localparam PATH = "../../../build/sim/";

    reg clk = 0;
    always #4 clk = ~clk;
    reg rst = 1, ev_valid = 0, ev_side = 0, ev_kill = 0, pay_ready = 1;
    reg [7:0] ev_type = 0, ev_reason = 0;
    reg [31:0] ev_ts_in = 0, ev_ts_out = 0, ev_price = 0, ev_qty = 0;
    wire ev_ready, pay_valid, pay_sop, pay_eop;
    wire [7:0] pay_data;
    wire [31:0] cnt_events, cnt_dropped;

    event_formatter #(.REC_LEN(RL), .TS_W(32)) dut (
        .clk(clk), .rst(rst), .ev_valid(ev_valid), .ev_type(ev_type), .ev_reason(ev_reason), .ev_side(ev_side),
        .ev_kill(ev_kill), .ev_ts_in(ev_ts_in), .ev_ts_out(ev_ts_out), .ev_price(ev_price), .ev_qty(ev_qty),
        .ev_ready(ev_ready), .pay_data(pay_data), .pay_valid(pay_valid), .pay_sop(pay_sop), .pay_eop(pay_eop),
        .pay_ready(pay_ready), .cnt_events(cnt_events), .cnt_dropped(cnt_dropped));

    reg [145:0] ev_mem  [0:MAXE-1];
    reg [255:0] rec_mem [0:MAXE-1];
    reg [31:0]  n_mem [0:0];
    integer NE;

    integer errors = 0, phase = 0, seed = 1, backp = 0;
    integer cur_idx = 0, acc_n = 0, drop_n = 0, rec_n = 0, bytepos = 0, n_bytes = 0;
    integer aq [0:MAXE-1], t_acc [0:MAXE-1];
    integer cyc = 0, lat_min = 1000000, lat_max = -1, t_first = 0, span_max = 0;

    task fail(input [8*40-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t phase %0d rec#%0d byte %0d %0s: dut=%0h expected=%0h", $time, phase, rec_n, bytepos, what, got, exp);
        end
    endtask
    function integer rnd(input integer n); rnd = {$random(seed)} % n; endfunction

    // ---------------- model + monitor, sampled at the clock edge ----------------
    reg pv = 0, pr = 0;
    reg [9:0] pf = 0;
    reg [7:0] eb;
    reg [255:0] rr;
    always @(posedge clk) begin
        cyc = cyc + 1;
        if (!rst) begin
            if (ev_ready !== !pay_valid) fail("ev_ready != !pay_valid", ev_ready, !pay_valid);
            if (ev_valid) begin
                if (ev_ready) begin aq[acc_n] = cur_idx; t_acc[acc_n] = cyc; acc_n = acc_n + 1; end
                else drop_n = drop_n + 1;
            end
            if (pv && !pr && !(pay_valid && {pay_sop, pay_eop, pay_data} === pf)) fail("output changed while stalled", {pay_valid, pay_sop, pay_eop, pay_data}, {1'b1, pf});
            if (pay_valid && pay_ready) begin
                if (rec_n >= acc_n) fail("record without an accepted event", rec_n, acc_n);
                else begin
                    rr = rec_mem[aq[rec_n]];
                    eb = rr[(31 - bytepos) * 8 +: 8];
                    if (bytepos >= 4 && bytepos <= 7) eb = rec_n[(7 - bytepos) * 8 +: 8];   // seq, big endian
                    if (pay_data !== eb) fail("record byte", pay_data, eb);
                    if (pay_sop !== (bytepos == 0)) fail("sop", pay_sop, bytepos == 0);
                    if (pay_eop !== (bytepos == RL - 1)) fail("eop", pay_eop, bytepos == RL - 1);
                end
                n_bytes = n_bytes + 1;
                if (backp == 0 && rec_n < acc_n) begin                       // latency numbers: only with a sink that is always ready
                    if (bytepos == 0) begin
                        t_first = cyc;
                        if (cyc - t_acc[rec_n] < lat_min) lat_min = cyc - t_acc[rec_n];
                        if (cyc - t_acc[rec_n] > lat_max) lat_max = cyc - t_acc[rec_n];
                    end
                    if (bytepos == RL - 1 && cyc - t_first + 1 > span_max) span_max = cyc - t_first + 1;
                end
                if (bytepos == RL - 1) begin bytepos = 0; rec_n = rec_n + 1; end
                else bytepos = bytepos + 1;
            end
        end
        pv <= pay_valid;  pr <= pay_ready;  pf <= {pay_sop, pay_eop, pay_data};
    end

    always @(negedge clk) pay_ready = (backp == 0) ? 1'b1 : (rnd(100) >= backp);

    task run(input integer gmin, input integer gmax, input integer count);
        integer e;
        reg [145:0] x;
        begin
            for (e = 0; e < count; e = e + 1) begin
                @(negedge clk);
                x = ev_mem[e];
                cur_idx = e;
                ev_valid = 1; ev_type = x[145:138]; ev_reason = x[137:130]; ev_side = x[129]; ev_kill = x[128];
                ev_ts_in = x[127:96]; ev_ts_out = x[95:64]; ev_price = x[63:32]; ev_qty = x[31:0];
                @(negedge clk);
                ev_valid = 0;
                ev_type = rnd(256); ev_price = rnd(1 << 30);               // garbage while no event
                repeat (gmin + ((gmax > gmin) ? rnd(gmax - gmin + 1) : 0)) @(negedge clk);
            end
            repeat (3 * RL * 2) @(negedge clk);                            // let the last record drain
        end
    endtask

    task check_end;
        begin
            if (cnt_events  != acc_n)  fail("cnt_events", cnt_events, acc_n);
            if (cnt_dropped != drop_n) fail("cnt_dropped", cnt_dropped, drop_n);
            if (rec_n != acc_n || bytepos != 0) fail("records out vs accepted", rec_n, acc_n);
            $display("  phase %0d: %0d accepted, %0d dropped, %0d bytes out", phase, acc_n, drop_n, n_bytes);
        end
    endtask

    task do_reset;
        begin
            @(negedge clk); ev_valid = 0; rst = 1;
            repeat (2) @(negedge clk);
            if (pay_valid || cnt_events != 0 || cnt_dropped != 0) fail("state during reset", pay_valid, 0);
            rst = 0; acc_n = 0; drop_n = 0; rec_n = 0; bytepos = 0; n_bytes = 0; pv = 0; pr = 0;
            @(negedge clk);
        end
    endtask

    initial begin
        if ($value$plusargs("SEED=%d", seed)) ;
        $readmemh({PATH, "ev_n.hex"}, n_mem);
        NE = n_mem[0];
        if (NE > MAXE) begin $display("FAIL: vectors too big"); $finish; end
        $readmemh({PATH, "ev_in.hex"}, ev_mem, 0, NE - 1);
        $readmemh({PATH, "ev_rec.hex"}, rec_mem, 0, NE - 1);
        $display("event_formatter_tb: SEED=%0d  %0d events", seed, NE);

        phase = 1; do_reset; backp = 0;  run(50, 50, 300); check_end;
        if (drop_n != 0) fail("drops with an idle sink", drop_n, 0);
        phase = 2; do_reset; backp = 50; run(0, 40, NE);   check_end;
        if (drop_n == 0) fail("no drops with a slow sink (test too weak)", drop_n, 1);
        phase = 3; do_reset; backp = 0;  run(0, 0, NE);    check_end;
        if (drop_n == 0) fail("no drops with an event every cycle", drop_n, 1);

        $display("  MEASURED (sink always ready): event strobe -> first record byte transferred %0d..%0d cycles; a record takes at most %0d cycles from first to last byte (%0d bytes)",
                 lat_min, lat_max, span_max, RL);
        if (span_max != RL) fail("record not gap-free at full sink rate", span_max, RL);
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin #(8 * 3000000); $display("FAIL: timeout"); $finish; end
endmodule
