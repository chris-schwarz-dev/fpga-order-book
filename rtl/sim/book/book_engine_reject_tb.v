// book_engine_reject_tb -- directed test: an ADD that level_book rejects (side full, price worse than all N
// levels) must not corrupt a level created later at the same price, and must set `degraded`.
// Run: rtl/sim/run_tests.sh book_engine_reject
//
// Why: a rejected ADD is still written and mapped, but not linked into any level (prev = next = NULL), so no
// level counts it. A later E/C/X/D of that order must not be sent to level_book: that works as a harmless
// "miss" only while no level exists at its price. Before the fix the engine sent it anyway. Sequence
// (N = 4, bids):
//   1. A 10@110, 10@109, 10@108, 10@107            side full
//   2. A ref X 50@106                                 rejected by level_book (worse than all 4); result R_OK
//   3. D the four orders at 110..107                  bid side empty
//   4. A ref Y 30@106                                 NEW level 106 = {Y}, agg 30 (X is not in it: the
//                                                     documented top-N limitation, the oracle would say 80)
//   5. C ref X 20 (partial), then D ref X            X is not in level 106; the engine must not reduce or
//                                                     remove anything there (before the fix: REDUCE(106, 20)
//                                                     then REMOVE(106, 30, X) against Y's level).
// Correct book: level 106 = {Y}, agg 30, cnt 1. Y is live and must stay.
// Phase 0 (control) runs the same sequence with only 3 levels in step 1, so X IS linked in step 2: that one
// must pass on the current RTL, which shows the driver is right and the reject is what breaks phase 1.
// 6. D ref Y: side empty again, no underflow counted.
`timescale 1ns/1ps

module book_engine_reject_tb;
    parameter SLOT_W = 5;
    parameter N      = 4;
    parameter B_W    = 3;
    parameter WAYS   = 2;
    parameter TS_W   = 32;
    parameter CNT_W  = 8;

    localparam integer AGG_W = 32 + SLOT_W;
    localparam integer E_W   = 4 * SLOT_W + 66;
    localparam [2:0] K_ADD = 0, K_CANCEL = 2, K_DELETE = 3;
    localparam [3:0] R_OK = 0;

    reg clk = 0;
    always #5 clk = ~clk;
    reg              rst = 1;
    reg  [TS_W-1:0]  ts = 0;
    wire             msg_empty, msg_pop;
    reg              msg_valid = 0;
    reg  [2:0]       msg_kind = 0;
    reg  [63:0]      msg_ref = 0, msg_new_ref = 0;
    reg              msg_side = 0;
    reg  [31:0]      msg_shares = 0, msg_price = 0;
    reg  [TS_W-1:0]  msg_ts_in = 0;
    wire             done_valid;
    wire [2:0]       done_kind;
    wire [3:0]       done_result;
    wire [TS_W-1:0]  done_ts_in, done_ts_out;
    wire [4:0]       done_cycles, max_cycles;
    wire             bid_vld, ask_vld, ready, degraded;
    wire [31:0]      bid_price, ask_price;
    wire [AGG_W-1:0] bid_agg, ask_agg;
    wire [N*E_W-1:0] bid_levels, ask_levels;
    wire [CNT_W-1:0] cnt_ok, cnt_unknown, cnt_dup, cnt_bad_add, cnt_bad_qty,
                     cnt_overfill, cnt_overcancel, cnt_map_full, cnt_no_slot;

    book_engine #(.SLOT_W(SLOT_W), .N(N), .B_W(B_W), .WAYS(WAYS), .TS_W(TS_W), .CNT_W(CNT_W)) dut (
        .clk(clk), .rst(rst), .ts_now(ts),
        .msg_empty(msg_empty), .msg_pop(msg_pop), .msg_valid(msg_valid), .msg_kind(msg_kind),
        .msg_ref(msg_ref), .msg_new_ref(msg_new_ref), .msg_side(msg_side), .msg_shares(msg_shares),
        .msg_price(msg_price), .msg_ts_in(msg_ts_in),
        .done_valid(done_valid), .done_kind(done_kind), .done_result(done_result),
        .done_ts_in(done_ts_in), .done_ts_out(done_ts_out), .done_cycles(done_cycles),
        .bid_vld(bid_vld), .bid_price(bid_price), .bid_agg(bid_agg),
        .ask_vld(ask_vld), .ask_price(ask_price), .ask_agg(ask_agg),
        .bid_levels(bid_levels), .ask_levels(ask_levels), .ready(ready), .degraded(degraded),
        .cnt_ok(cnt_ok), .cnt_unknown(cnt_unknown), .cnt_dup(cnt_dup), .cnt_bad_add(cnt_bad_add),
        .cnt_bad_qty(cnt_bad_qty), .cnt_overfill(cnt_overfill), .cnt_overcancel(cnt_overcancel),
        .cnt_map_full(cnt_map_full), .cnt_no_slot(cnt_no_slot), .max_cycles(max_cycles));

    integer errors = 0, phase = 0;

    // one message at a time: msg_empty low until popped, fields valid in S_LOAD (one edge after the pop)
    reg pending = 0;
    reg [2:0] p_kind; reg [63:0] p_ref; reg [31:0] p_sh, p_pr;
    assign msg_empty = !pending;
    always @(posedge clk) begin
        ts <= ts + 1;
        msg_valid <= 0;
        if (msg_pop && pending) begin
            msg_valid <= 1; msg_kind <= p_kind; msg_ref <= p_ref; msg_new_ref <= 0;
            msg_side <= 0; msg_shares <= p_sh; msg_price <= p_pr; msg_ts_in <= ts;
            pending <= 0;
        end
    end

    reg [3:0] last_result;
    task send(input [2:0] k, input [63:0] r, input [31:0] sh, input [31:0] pr);
        begin
            @(negedge clk);
            p_kind = k; p_ref = r; p_sh = sh; p_pr = pr; pending = 1;
            @(posedge done_valid);
            last_result = done_result;
            @(negedge clk);
        end
    endtask

    // level entry = {vld, price[32], agg[AGG_W], head, tail, cnt[SLOT_W+1]}
    task expect_level(input [31:0] price, input [AGG_W-1:0] agg, input integer cnt);
        integer g, found;
        reg [E_W-1:0] e;
        begin
            found = 0;
            for (g = 0; g < N; g = g + 1) begin
                e = bid_levels[g*E_W +: E_W];
                if (e[E_W-1] && e[E_W-2 -: 32] == price) begin
                    found = 1;
                    if (e[E_W-34 -: AGG_W] != agg) begin
                        errors = errors + 1;
                        $display("FAIL phase %0d: level %0d agg = %0d, expected %0d", phase, price, e[E_W-34 -: AGG_W], agg);
                    end
                    if (e[SLOT_W:0] != cnt) begin
                        errors = errors + 1;
                        $display("FAIL phase %0d: level %0d cnt = %0d, expected %0d", phase, price, e[SLOT_W:0], cnt);
                    end
                end
            end
            if (!found) begin
                errors = errors + 1;
                $display("FAIL phase %0d: no bid level at %0d (the live order at that price lost its level)", phase, price);
            end
        end
    endtask

    integer i, nfill;
    initial begin
        repeat (4) @(posedge clk);
        rst = 0;
        wait (ready);
        for (phase = 0; phase < 2; phase = phase + 1) begin
            nfill = phase ? N : N - 1;                       // phase 1: side full -> X is rejected
            for (i = 0; i < nfill; i = i + 1) send(K_ADD, 1000 * (phase + 1) + i, 10, 110 - i);
            send(K_ADD, 1000 * (phase + 1) + 50, 50, 106);   // X
            if (last_result != R_OK) begin errors = errors + 1; $display("FAIL phase %0d: ADD X result %0d", phase, last_result); end
            for (i = 0; i < nfill; i = i + 1) send(K_DELETE, 1000 * (phase + 1) + i, 0, 0);
            send(K_ADD, 1000 * (phase + 1) + 60, 30, 106);   // Y
            send(K_CANCEL, 1000 * (phase + 1) + 50, 20, 0);  // C X 20: reduces level 106 only if X is in it
            @(negedge clk);
            if (phase == 0) expect_level(106, 60, 2);        // control: X is in the level (80 - 20)
            else            expect_level(106, 30, 1);        // X was rejected: Y's level is untouched
            send(K_DELETE, 1000 * (phase + 1) + 50, 0, 0);   // D X
            if (last_result != R_OK) begin errors = errors + 1; $display("FAIL phase %0d: DELETE X result %0d", phase, last_result); end
            @(negedge clk);
            expect_level(106, 30, 1);
            if (degraded !== (phase == 1)) begin
                errors = errors + 1;
                $display("FAIL phase %0d: degraded = %0d, expected %0d (a reject sets it)", phase, degraded, phase == 1);
            end
            if (!(bid_vld && bid_price == 106 && bid_agg == 30)) begin
                errors = errors + 1;
                $display("FAIL phase %0d: best bid vld=%0d price=%0d agg=%0d, expected 106 x 30 (order Y is live)",
                         phase, bid_vld, bid_price, bid_agg);
            end
            send(K_DELETE, 1000 * (phase + 1) + 60, 0, 0);   // D Y
            @(negedge clk);
            if (bid_vld) begin errors = errors + 1; $display("FAIL phase %0d: bid side not empty at the end", phase); end
            $display("phase %0d (%0s): %0d error(s) so far", phase, phase ? "side full, X rejected" : "control, X linked", errors);
        end
        if (errors == 0) $display("ALL PASS");
        $finish;
    end

    initial begin
        #2000000;
        $display("FAIL timeout");
        $finish;
    end
endmodule
