// free_list_tb -- self-checking testbench for rtl/src/book/free_list.v
// Run: rtl/sim/run_tests.sh free_list   (SLOT_W=10 and SLOT_W=3)
// Seed: vvp ... +SEED=<n>   (default 1; printed at start so a failure can be replayed)
//
// How it checks
//   - Reference model: a queue `avail` of the slots the DUT must hand out, IN ORDER.
//     After reset it holds 0, 1, ..., NULL-1 (bump order); every accepted free is pushed to
//     the back (FIFO). So the model predicts the exact slot of every alloc, not just "some
//     free slot". Plus an in_use[] bitmap and a list of used slots to pick legal frees from.
//   - Inputs change only at negedge; outputs are checked at negedge (settled, no races).
//   - Every cycle: alloc_slot == avail[0] whenever alloc_ready, alloc_slot != NULL,
//     free_count == model, cnt_empty / cnt_bad_free == model.
//   - Liveness: alloc_ready may be low while the model has slots only for a bounded number
//     of cycles (the FIFO refill latency). The longest such bubble is MEASURED and printed;
//     the run fails above MAX_BUBBLE (2, derived from the RTL: free into an empty pool ->
//     fifo_rd next cycle -> q_vld the cycle after).
//
// Test list
//   T1 reset: cycles from reset release to alloc_ready (measured, must be 1)
//   T2 drain: alloc every cycle until empty -> exactly NULL slots, no bubble while fresh
//      slots last, bump order 0,1,2,...; then alloc while empty -> cnt_empty += 1
//   T3 free 5 slots, alloc 5 -> exactly those 5 back in FIFO order
//   T4 free NULL -> ignored, cnt_bad_free += 1, free_count unchanged
//   T5 reset while a FIFO refill is in flight
//   T6 random: spec mix (alloc 40 / free 40 / both 10 / idle 10) plus fill-heavy and
//      drain-heavy phases so the recycled (FIFO) path and exhaustion are hit many times
//   Coverage gate: FAIL if recycled allocs, refused allocs, alloc+free in one cycle, full
//   exhaustion or a refill bubble never happened.
`timescale 1ns/1ps

module free_list_tb;
    parameter SLOT_W = 3;
    parameter CNT_W  = 16;
    localparam NSLOT = 1 << SLOT_W;
    localparam [SLOT_W-1:0] NULL = {SLOT_W{1'b1}};
    localparam integer USABLE = NSLOT - 1;
    localparam integer CNT_MAX = (1 << CNT_W) - 1;
    localparam integer N_SPEC = 50000;
    localparam integer N_PHASE = 4000 + 8 * NSLOT;
    localparam integer MAX_BUBBLE = 2;

    // ---------------- DUT ----------------
    reg clk = 0;
    always #5 clk = ~clk;

    reg              rst = 1;
    reg              alloc = 0;
    reg              free_valid = 0;
    reg [SLOT_W-1:0] free_slot = 0;
    wire             alloc_ready;
    wire [SLOT_W-1:0] alloc_slot;
    wire [SLOT_W:0]  free_count;
    wire [CNT_W-1:0] cnt_empty, cnt_bad_free;

    free_list #(.SLOT_W(SLOT_W), .CNT_W(CNT_W)) dut (
        .clk(clk), .rst(rst),
        .alloc(alloc), .alloc_ready(alloc_ready), .alloc_slot(alloc_slot),
        .free_valid(free_valid), .free_slot(free_slot),
        .free_count(free_count), .cnt_empty(cnt_empty), .cnt_bad_free(cnt_bad_free)
    );

    // ---------------- reference model ----------------
    reg [SLOT_W-1:0] avail[$];
    reg              in_use [0:NSLOT-1];
    integer          ulist  [0:NSLOT-1];   // used slots, packed at 0..un-1 (pick a legal free)
    integer          upos   [0:NSLOT-1];   // index of a slot in ulist
    integer          un = 0;
    integer          exp_empty = 0, exp_bad = 0;
    integer          since_rst = 0;        // allocs since reset: >= USABLE means "recycled slot"

    integer seed = 1;
    integer errors = 0;
    integer checking = 0;
    integer bubble = 0, max_bubble = 0;
    // coverage
    integer n_alloc = 0, n_recycled = 0, n_refused = 0, n_free = 0, n_both = 0;
    integer n_bad = 0, n_exhausted = 0, n_bubble_cycles = 0;

    task fail(input [8*24-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL t=%0t %0s: dut=%0d expected=%0d (model avail %0d, used %0d)",
                         $time, what, got, exp, avail.size(), un);
        end
    endtask

    task add_used(input integer s);
        begin
            in_use[s] = 1; ulist[un] = s; upos[s] = un; un = un + 1;
        end
    endtask

    task rm_used(input integer s);
        integer p, last;
        begin
            p = upos[s]; last = ulist[un - 1];
            ulist[p] = last; upos[last] = p;      // swap-remove: O(1)
            un = un - 1; in_use[s] = 0;
        end
    endtask

    task model_reset;
        integer i;
        reg [SLOT_W-1:0] tmp;
        begin
            while (avail.size() > 0) tmp = avail.pop_front();
            for (i = 0; i < USABLE; i = i + 1) begin tmp = i; avail.push_back(tmp); end
            for (i = 0; i < NSLOT; i = i + 1) in_use[i] = 0;
            un = 0; exp_empty = 0; exp_bad = 0; since_rst = 0;
        end
    endtask

    // Model update at the clock edge, from the inputs the DUT samples at that same edge.
    // alloc_ready/alloc_slot are read before the DUT's non-blocking updates land (old values).
    always @(posedge clk) begin : model
        reg [SLOT_W-1:0] s;
        if (rst) model_reset;
        else begin
            if (alloc) begin
                if (alloc_ready === 1'b1) begin
                    if (avail.size() == 0) fail("alloc_ready, model empty", 1, 0);
                    else begin
                        s = avail.pop_front();
                        if (in_use[s]) fail("allocated a used slot", s, 0);
                        add_used(s);
                        n_alloc = n_alloc + 1;
                        if (since_rst >= USABLE) n_recycled = n_recycled + 1;
                        since_rst = since_rst + 1;
                    end
                end else begin
                    if (exp_empty < CNT_MAX) exp_empty = exp_empty + 1;
                    n_refused = n_refused + 1;
                end
            end
            if (free_valid) begin
                if (free_slot == NULL) begin
                    if (exp_bad < CNT_MAX) exp_bad = exp_bad + 1;
                    n_bad = n_bad + 1;
                end else begin
                    if (!in_use[free_slot]) fail("TB BUG free of unused", free_slot, 0);
                    rm_used(free_slot);
                    avail.push_back(free_slot);   // after the pop above: FIFO order
                    n_free = n_free + 1;
                end
                if (alloc) n_both = n_both + 1;
            end
            if (un == USABLE) n_exhausted = n_exhausted + 1;
        end
    end

    // ---------------- checking ----------------
    task check;
        begin
            if (checking && !rst) begin
                if (avail.size() != USABLE - un) fail("TB BUG model count", avail.size(), USABLE - un);
                if (free_count !== avail.size()) fail("free_count", free_count, avail.size());
                if (cnt_empty    !== exp_empty)  fail("cnt_empty", cnt_empty, exp_empty);
                if (cnt_bad_free !== exp_bad)    fail("cnt_bad_free", cnt_bad_free, exp_bad);
                if (alloc_ready === 1'b1) begin
                    bubble = 0;
                    if (alloc_slot === NULL)       fail("alloc_slot is NULL", alloc_slot, 0);
                    if (avail.size() == 0)         fail("alloc_ready, model empty", 1, 0);
                    else if (alloc_slot !== avail[0]) fail("alloc_slot", alloc_slot, avail[0]);
                end else if (alloc_ready !== 1'b0) begin
                    fail("alloc_ready is X", alloc_ready, 0);
                end else if (avail.size() > 0) begin
                    bubble = bubble + 1;
                    n_bubble_cycles = n_bubble_cycles + 1;
                    if (bubble > max_bubble) max_bubble = bubble;
                    if (bubble > MAX_BUBBLE) fail("alloc_ready low too long", bubble, MAX_BUBBLE);
                end else bubble = 0;
            end else bubble = 0;
        end
    endtask

    // One clock cycle: check the outputs of the previous edge, inputs back to idle.
    // The caller drives the new inputs right after (still before the next posedge).
    task tick;
        begin
            @(negedge clk);
            check;
            rst = 0; alloc = 0; free_valid = 0;
            free_slot = $random(seed);       // random while free_valid=0: must be ignored
        end
    endtask

    function chance(input integer pct);
        chance = (({$random(seed)} % 100) < pct);
    endfunction

    // drive a free of a random used slot (only if there is one)
    task pick_free;
        begin
            if (un > 0) begin
                free_valid = 1;
                free_slot  = ulist[{$random(seed)} % un];
            end
        end
    endtask

    task do_reset;
        begin
            tick; rst = 1;
            tick; rst = 1;
        end
    endtask

    // random phase: pa = alloc %, pf = free %
    task rnd(input integer pa, input integer pf, input integer n);
        integer i;
        begin
            for (i = 0; i < n; i = i + 1) begin
                tick;
                alloc = chance(pa);
                if (chance(pf)) pick_free;
            end
        end
    endtask

    // the spec mix: alloc 40 / free 40 / both 10 / idle 10
    task rnd_spec(input integer n);
        integer i, r;
        begin
            for (i = 0; i < n; i = i + 1) begin
                tick;
                r = {$random(seed)} % 100;
                if (r < 40)      alloc = 1;
                else if (r < 80) pick_free;
                else if (r < 90) begin alloc = 1; pick_free; end
            end
        end
    endtask

    // ---------------- stimulus ----------------
    integer i, k, cyc, got, start_alloc, drain_bubbles;
    reg [SLOT_W-1:0] five [0:4];

    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("free_list_tb SLOT_W=%0d (usable slots %0d) SEED=%0d", SLOT_W, USABLE, seed);
        model_reset;
        @(posedge clk);
        checking = 1;

        // ---- T1 reset: cycles until alloc_ready ----
        do_reset;
        tick;                         // rst released here (driven 0)
        cyc = 0;
        while (alloc_ready !== 1'b1 && cyc < 10) begin tick; cyc = cyc + 1; end
        $display("T1 measured: alloc_ready %0d cycle(s) after reset release", cyc);
        if (cyc != 1) fail("T1 cycles to alloc_ready", cyc, 1);

        // ---- T2 drain: bump order, no bubble while fresh slots last ----
        start_alloc = n_alloc;
        drain_bubbles = 0;
        for (i = 0; i < USABLE + 4 && avail.size() > 0; i = i + 1) begin
            tick;
            if (alloc_ready !== 1'b1 && avail.size() > 0) drain_bubbles = drain_bubbles + 1;
            alloc = 1;
        end
        tick;                         // let the last alloc land
        got = n_alloc - start_alloc;
        $display("T2 drained %0d slots in %0d cycles (%0d not-ready cycles)", got, i, drain_bubbles);
        if (got != USABLE)     fail("T2 drained slots", got, USABLE);
        if (drain_bubbles != 0) fail("T2 bubble in bump phase", drain_bubbles, 0);
        if (since_rst != USABLE) fail("T2 since_rst", since_rst, USABLE);
        k = exp_empty;
        alloc = 1;                    // alloc while empty
        tick;
        tick;
        if (exp_empty != k + 1) fail("T2 cnt_empty step", exp_empty, k + 1);

        // ---- T3 free 5, alloc 5 -> same 5 in FIFO order ----
        k = (USABLE < 5) ? USABLE : 5;
        for (i = 0; i < k; i = i + 1) begin
            five[i] = ulist[{$random(seed)} % un];   // previous free already left ulist
            free_valid = 1; free_slot = five[i];
            tick;                     // the free lands at the next edge
        end
        got = 0;
        cyc = 0;
        while (got < k && cyc < 4 * k + 8) begin
            if (alloc_ready === 1'b1) begin
                if (alloc_slot !== five[got]) fail("T3 FIFO order", alloc_slot, five[got]);
                alloc = 1;
                got = got + 1;
            end
            tick;
            cyc = cyc + 1;
        end
        if (got != k) fail("T3 slots returned", got, k);
        $display("T3 freed %0d, got them back in FIFO order in %0d cycles", k, cyc);

        // ---- T4 free NULL ----
        k = exp_bad;
        free_valid = 1; free_slot = NULL;
        tick;
        tick;
        if (exp_bad != k + 1) fail("T4 cnt_bad_free step", exp_bad, k + 1);

        // ---- T5 reset with a refill in flight ----
        pick_free;                    // pool is empty: this free goes to the FIFO ...
        tick;
        tick;                         // ... and fifo_rd / pending happen around here
        rst = 1;
        tick;
        tick;                         // after reset: model is back to 0..NULL-1
        cyc = 0;
        while (alloc_ready !== 1'b1 && cyc < 10) begin tick; cyc = cyc + 1; end
        if (alloc_slot !== 0) fail("T5 first slot after reset", alloc_slot, 0);

        // ---- T6 random ----
        rnd_spec(N_SPEC);
        rnd(80, 20, N_PHASE);         // fill-heavy: exhausts fresh, then lives on the FIFO
        rnd(95, 95, N_PHASE);         // busy at exhaustion: back-to-back recycled allocs
        rnd(20, 80, N_PHASE);         // drain-heavy
        rnd(80, 20, N_PHASE);
        rnd_spec(N_SPEC / 5);
        rnd(50, 50, N_PHASE);
        tick;
        tick;
        checking = 0;

        $display("measured: longest alloc_ready=0 while slots were free: %0d cycle(s) (%0d such cycles total)",
                 max_bubble, n_bubble_cycles);
        $display("coverage: alloc=%0d recycled=%0d refused=%0d free=%0d alloc+free=%0d bad_free=%0d exhausted_cycles=%0d",
                 n_alloc, n_recycled, n_refused, n_free, n_both, n_bad, n_exhausted);
        if (n_recycled == 0 || n_refused == 0 || n_both == 0 || n_bad == 0 ||
            n_exhausted == 0 || n_bubble_cycles == 0) begin
            $display("FAIL coverage: a corner case was never exercised");
            errors = errors + 1;
        end

        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #(10 * (40 * N_SPEC + 10 * N_PHASE + 100 * NSLOT));
        $display("FAIL timeout");
        $finish;
    end
endmodule
