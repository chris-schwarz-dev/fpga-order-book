// core_tb -- end-to-end testbench for rtl/src/top/core_top.v (spec: docs/specs/core_top.md section 5)
// Run: rtl/sim/run_tests.sh core
//      PRE : python -m tools.hexgen        -> build/sim/core_in.hex, core_n.hex, oracle_dump.txt
//      sim : this bench                    -> build/sim/rtl_dump.txt
//      POST: python -m tools.diff_dump     rtl_dump.txt vs oracle_dump.txt (the M4 "done when")
// Seed: vvp ... +SEED=<n>  (only the stall pattern; the message stream comes from the hexgen seed)
//
// What is checked HERE (the book itself is checked by diff_dump against the Python oracle):
//   - one done per message, none extra, none missing (n_done == messages, 100 idle cycles after)
//   - done_kind matches the type char of the oldest message still waiting (TB queue, pushed at sop)
//   - done_ts_in == the TB's own ts_now sample at that message's sop edge (independent of the DUT)
//   - parser counters: cnt_msg == messages, other/len/side/err/ovf == 0; cnt_filtered == 0
//   - degraded == 0 (N must be big enough for the stimulus, else the diff is meaningless)
// What is MEASURED (printed, not asserted; put the GAP_PCT=0 numbers in docs/roadmap.md):
//   - per type: first byte in -> done (done_ts_out - done_ts_in), min / max / mean
//   - per type: done_cycles (engine only, S_LOAD..S_DONE) min / max
//   - msgq_high_water, max_cycles
//
// Parameters: GAP_PCT = % of cycles with in_valid = 0 (30 = stalls inside messages, 0 = full rate).
`timescale 1ns/1ps

module core_tb;
    parameter SLOT_W   = 10;
    parameter N        = 16;
    parameter B_W      = 9;
    parameter WAYS     = 4;
    parameter TS_W     = 32;
    parameter CNT_W    = 16;
    parameter MSGQ_DEPTH = 16;
    parameter DEPTH    = 5;              // levels per side in the dump; must equal hexgen --depth
    parameter GAP_PCT  = 30;
    localparam integer E_W   = 4 * SLOT_W + 66;
    localparam integer AGG_W = 32 + SLOT_W;
    localparam integer MAXW  = 400000;
    localparam integer MAXM  = 20000;
    localparam PATH = "../../../build/sim/";

    // ---------------- DUT ----------------
    reg clk = 0;
    always #5 clk = ~clk;

    reg             rst = 1;
    reg  [TS_W-1:0] ts_now = 0;
    reg  [7:0]      in_data = 0;
    reg             in_valid = 0, in_sop = 0, in_eop = 0, in_err = 0;

    wire            done_valid;
    wire [2:0]      done_kind;
    wire [3:0]      done_result;
    wire [TS_W-1:0] done_ts_in, done_ts_out;
    wire [4:0]      done_cycles, max_cycles;
    wire            bid_vld, ask_vld, ready, degraded;
    wire [31:0]     bid_price, ask_price;
    wire [AGG_W-1:0] bid_agg, ask_agg;
    wire [N*E_W-1:0] bid_levels, ask_levels;
    wire [CNT_W-1:0] cnt_msg, cnt_other, cnt_len, cnt_side, cnt_err, cnt_ovf, cnt_filtered;
    wire [CNT_W-1:0] cnt_ok, cnt_unknown, cnt_dup, cnt_bad_add, cnt_bad_qty, cnt_overfill,
                     cnt_overcancel, cnt_map_full, cnt_no_slot;
    wire [$clog2(MSGQ_DEPTH):0] msgq_high_water;

    core_top #(.SLOT_W(SLOT_W), .N(N), .B_W(B_W), .WAYS(WAYS), .TS_W(TS_W), .CNT_W(CNT_W),
               .MSGQ_DEPTH(MSGQ_DEPTH)) dut (
        .clk(clk), .rst(rst), .ts_now(ts_now),
        .in_data(in_data), .in_valid(in_valid), .in_sop(in_sop), .in_eop(in_eop), .in_err(in_err),
        .filter_en(1'b0), .filter_locate(16'd0),
        .done_valid(done_valid), .done_kind(done_kind), .done_result(done_result),
        .done_ts_in(done_ts_in), .done_ts_out(done_ts_out), .done_cycles(done_cycles),
        .bid_vld(bid_vld), .bid_price(bid_price), .bid_agg(bid_agg),
        .ask_vld(ask_vld), .ask_price(ask_price), .ask_agg(ask_agg),
        .bid_levels(bid_levels), .ask_levels(ask_levels), .ready(ready), .degraded(degraded),
        .cnt_msg(cnt_msg), .cnt_other(cnt_other), .cnt_len(cnt_len), .cnt_side(cnt_side),
        .cnt_err(cnt_err), .cnt_ovf(cnt_ovf), .cnt_filtered(cnt_filtered),
        .msgq_high_water(msgq_high_water),
        .cnt_ok(cnt_ok), .cnt_unknown(cnt_unknown), .cnt_dup(cnt_dup), .cnt_bad_add(cnt_bad_add),
        .cnt_bad_qty(cnt_bad_qty), .cnt_overfill(cnt_overfill), .cnt_overcancel(cnt_overcancel),
        .cnt_map_full(cnt_map_full), .cnt_no_slot(cnt_no_slot), .max_cycles(max_cycles));

    // ts_now = free-running cycle counter (stands in for ts_counter)
    always @(posedge clk) ts_now <= ts_now + 1;

    // ---------------- helpers ----------------
    integer errors = 0;
    integer n_done = 0;                                 // done records seen = dump blocks written
    task fail(input [8*80-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t msg %0d %0s: dut=%0h expected=%0h", $time, n_done, what, got, exp);
        end
    endtask

    // level entry = {vld, price, agg, head, tail, cnt}  (level_book.levels)
    function          e_vld  (input [E_W-1:0] e); e_vld   = e[E_W-1];             endfunction
    function [31:0]   e_price(input [E_W-1:0] e); e_price = e[4*SLOT_W+33 +: 32]; endfunction
    function [AGG_W-1:0] e_agg(input [E_W-1:0] e); e_agg  = e[3*SLOT_W+1 +: AGG_W]; endfunction
    function [SLOT_W:0] e_cnt (input [E_W-1:0] e); e_cnt   = e[0 +: SLOT_W+1];   endfunction

    // the parser's kind encoding, for the done_kind check
    function [2:0] kind_of(input [7:0] c);
        case (c)
            "A", "F": kind_of = 0;   "E", "C": kind_of = 1;   "X": kind_of = 2;
            "D":      kind_of = 3;   default:  kind_of = 4;
        endcase
    endfunction

    integer seed = 1;
    function integer rnd(input integer n);              // 0..n-1
        rnd = {$random(seed)} % n;
    endfunction

    // ---------------- stimulus memory ----------------
    reg [10:0] in_mem [0:MAXW-1];
    reg [31:0] n_mem  [0:1];
    integer NW, NM;

    // ---------------- TB queue: one entry per message that reached the parser ----------------
    reg [7:0]      q_type [0:MAXM-1];
    reg [TS_W-1:0] q_ts   [0:MAXM-1];
    integer q_wr = 0;

    // push at the edge where the DUT accepts a sop (reads ts_now BEFORE this edge's increment,
    // exactly like the parser does)
    always @(posedge clk) if (!rst && in_valid && in_sop) begin
        q_type[q_wr] <= in_data;
        q_ts[q_wr]   <= ts_now;
        q_wr <= q_wr + 1;
    end

    // ---------------- dump + per-done checks ----------------
    integer fd, g, k;
    reg [E_W-1:0] e;
    integer lat;
    integer lat_min [0:255], lat_max [0:255], cyc_min [0:255], cyc_max [0:255], cnt_t [0:255];
    real    lat_sum [0:255];

    always @(posedge clk) if (!rst && done_valid) begin
        if (n_done >= q_wr) fail("done without a pending message", n_done, q_wr);
        else begin
            if (done_kind != kind_of(q_type[n_done])) fail("done_kind", done_kind, kind_of(q_type[n_done]));
            if (done_ts_in != q_ts[n_done])            fail("done_ts_in vs TB sop sample", done_ts_in, q_ts[n_done]);
            if (done_ts_out < done_ts_in)              fail("done_ts_out < done_ts_in", done_ts_out, done_ts_in);

            $fwrite(fd, "# %0d %c %0d\n", n_done, q_type[n_done], done_result);
            for (g = 0; g < DEPTH && g < N; g = g + 1) begin
                e = bid_levels[g*E_W +: E_W];
                if (e_vld(e)) $fwrite(fd, "B %0d %0d %0d\n", e_price(e), e_agg(e), e_cnt(e));
            end
            for (g = 0; g < DEPTH && g < N; g = g + 1) begin
                e = ask_levels[g*E_W +: E_W];
                if (e_vld(e)) $fwrite(fd, "S %0d %0d %0d\n", e_price(e), e_agg(e), e_cnt(e));
            end

            k   = q_type[n_done];
            lat = done_ts_out - done_ts_in;
            if (cnt_t[k] == 0 || lat < lat_min[k])         lat_min[k] = lat;
            if (cnt_t[k] == 0 || lat > lat_max[k])         lat_max[k] = lat;
            if (cnt_t[k] == 0 || done_cycles < cyc_min[k]) cyc_min[k] = done_cycles;
            if (cnt_t[k] == 0 || done_cycles > cyc_max[k]) cyc_max[k] = done_cycles;
            lat_sum[k] = lat_sum[k] + lat;
            cnt_t[k]   = cnt_t[k] + 1;
        end
        n_done = n_done + 1;
    end

    // ---------------- drive (on negedge, so the DUT samples stable inputs at posedge) ----------------
    integer w, cyc;
    reg [10:0] word;
    initial begin
        if ($value$plusargs("SEED=%d", seed)) ;
        for (k = 0; k < 256; k = k + 1) begin cnt_t[k] = 0; lat_sum[k] = 0.0; end
        $readmemh({PATH, "core_n.hex"}, n_mem);
        NW = n_mem[0];  NM = n_mem[1];
        if (NW > MAXW || NM > MAXM) begin
            $display("FAIL: stimulus too big (%0d words, %0d messages): raise MAXW/MAXM", NW, NM);
            $finish;
        end
        $readmemh({PATH, "core_in.hex"}, in_mem, 0, NW - 1);
        fd = $fopen({PATH, "rtl_dump.txt"}, "w");
        if (fd == 0) begin $display("FAIL: cannot open rtl_dump.txt"); $finish; end
        $display("core_tb: SLOT_W=%0d N=%0d B_W=%0d WAYS=%0d MSGQ_DEPTH=%0d DEPTH=%0d GAP_PCT=%0d SEED=%0d",
                 SLOT_W, N, B_W, WAYS, MSGQ_DEPTH, DEPTH, GAP_PCT, seed);
        $display("  %0d words, %0d messages", NW, NM);

        repeat (5) @(negedge clk);
        rst = 0;
        cyc = 0;
        while (!ready) begin
            @(negedge clk);
            cyc = cyc + 1;
            if (cyc > 100000) begin $display("FAIL: ready never came"); $finish; end
        end

        w = 0;
        while (w < NW) begin
            @(negedge clk);
            if (GAP_PCT > 0 && rnd(100) < GAP_PCT) begin
                // stall: in_valid = 0 with GARBAGE on the other lines (the parser must ignore them)
                in_valid = 0;
                in_data  = rnd(256);  in_sop = rnd(2);  in_eop = rnd(2);  in_err = rnd(2);
            end else begin
                word = in_mem[w];
                in_valid = 1;
                in_sop = word[10];  in_eop = word[9];  in_err = word[8];  in_data = word[7:0];
                w = w + 1;
            end
        end
        @(negedge clk);
        in_valid = 0;  in_sop = 0;  in_eop = 0;  in_err = 0;

        // drain: every message must finish; then 100 quiet cycles (no extra done)
        cyc = 0;
        while (n_done < NM && cyc < 100000) begin @(negedge clk); cyc = cyc + 1; end
        repeat (100) @(negedge clk);
        $fclose(fd);

        // ---------------- end checks ----------------
        if (n_done != NM)      fail("number of done records", n_done, NM);
        if (q_wr != NM)        fail("number of sops seen", q_wr, NM);
        if (cnt_msg != ((NM > (1 << CNT_W) - 1) ? (1 << CNT_W) - 1 : NM)) fail("cnt_msg", cnt_msg, NM);
        if (cnt_other != 0)    fail("cnt_other", cnt_other, 0);
        if (cnt_len != 0)      fail("cnt_len", cnt_len, 0);
        if (cnt_side != 0)     fail("cnt_side", cnt_side, 0);
        if (cnt_err != 0)      fail("cnt_err", cnt_err, 0);
        if (cnt_ovf != 0)      fail("cnt_ovf (msg_fifo overflowed: records lost)", cnt_ovf, 0);
        if (cnt_filtered != 0) fail("cnt_filtered (filter_en = 0)", cnt_filtered, 0);
        if (degraded)          fail("degraded (a level fell off: N too small for this stimulus)", 1, 0);
        if (cnt_map_full != 0 || cnt_no_slot != 0)
            fail("hardware limit hit (map_full, no_slot)", {cnt_map_full[15:0], cnt_no_slot[15:0]}, 0);

        $display("  MEASURED first byte in -> done (ts_out - ts_in, cycles), engine done_cycles, GAP_PCT=%0d:", GAP_PCT);
        $display("    type      n   latency min..max  mean    done_cycles min..max");
        for (k = 0; k < 256; k = k + 1)
            if (cnt_t[k] != 0)
                $display("    %c    %6d   %4d .. %4d   %6.1f   %2d .. %2d", k, cnt_t[k], lat_min[k], lat_max[k],
                         lat_sum[k] / cnt_t[k], cyc_min[k], cyc_max[k]);
        $display("  msgq_high_water %0d of %0d, max_cycles %0d", msgq_high_water, MSGQ_DEPTH, max_cycles);
        $display("  engine: ok %0d unknown %0d dup %0d bad_add %0d bad_qty %0d overfill %0d overcancel %0d",
                 cnt_ok, cnt_unknown, cnt_dup, cnt_bad_add, cnt_bad_qty, cnt_overfill, cnt_overcancel);
        $display("  %0d dump blocks written to %0srtl_dump.txt (diff_dump runs next)", n_done, PATH);

        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    // watchdog
    initial begin
        #(64'd20_000_000_000);
        $display("FAIL: watchdog timeout");
        $finish;
    end
endmodule
