// order_map_tb -- self-checking testbench for rtl/src/book/order_map.v
// Run: rtl/sim/run_tests.sh order_map   (B_W=9,WAYS=4 and B_W=3,WAYS=2,CNT_W=4)
// Seed: vvp ... +SEED=<n>
//
// How it checks
//   - Exact mirror of the hash table: bv/bref/bslot[bucket*WAYS + way]. Ops are applied to the
//     mirror in ACCEPT order (req_valid && ready at a posedge), i.e. sequential semantics: an op
//     must see the effect of the op accepted one cycle earlier (BRAM RDW "NEW" forwarding).
//   - Hash is re-implemented differently on purpose: bit i of ref goes to hash bit i % B_W.
//     Same function as "XOR of B_W-bit chunks", different code -> not a copy of the DUT's bug.
//   - Expected response travels through a 2-stage model pipeline (p1 -> p2); at every negedge
//     resp_valid == p2 valid, and when valid op/ref/hit/full/slot must match.
//     resp_slot is only defined for INSERT (echo) and for a hit; not compared on a lookup/delete miss.
//   - Counters + occupancy are committed when an op reaches the response stage, same edge as
//     the DUT; they are compared EVERY cycle. Saturation is modelled (run with CNT_W=4).
//   - ready is modelled too: after rst release it must take exactly 2**B_W edges (clear walk).
//
// Test list
//   T1 ready after reset: count edges, requests during the clear walk must be ignored
//   T2 insert / lookup / duplicate insert / delete / delete twice / lookup after delete
//   T3 fill one bucket with constructed same-hash refs, one more -> full, delete one -> fits again
//   T4 back-to-back same bucket: ins A,lookup A | del A,lookup A | ins A,ins B,..(WAYS+1) -> full
//   T5 random 100k ops (40 ins / 30 lookup / 30 del, req_valid 70 %), small pool with hot buckets
//   T6 reset in the middle of traffic -> table empty, counters 0, ready count again
//   Coverage gate on every response kind + back-to-back same-bucket + dependent (same ref) ops.
`timescale 1ns/1ps

module order_map_tb;
    parameter SLOT_W = 10;
    parameter B_W    = 9;
    parameter WAYS   = 4;
    parameter CNT_W  = 16;
    localparam NB    = 1 << B_W;
    localparam [1:0] LOOKUP = 0, INSERT = 1, DELETE = 2;
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    localparam integer N_RAND = 100000;
    localparam integer NPOOL  = 48;

    // ---------------- DUT ----------------
    reg clk = 0;
    always #5 clk = ~clk;

    reg               rst = 1;
    reg               req_valid = 0;
    reg  [1:0]        req_op = 0;
    reg  [63:0]       req_ref = 0;
    reg  [SLOT_W-1:0] req_slot = 0;
    wire              ready, resp_valid, resp_hit, resp_full;
    wire [1:0]        resp_op;
    wire [63:0]       resp_ref;
    wire [SLOT_W-1:0] resp_slot;
    wire [CNT_W-1:0]  cnt_full, cnt_dup, cnt_miss;
    wire [SLOT_W:0]   occupancy;

    order_map #(.SLOT_W(SLOT_W), .B_W(B_W), .WAYS(WAYS), .CNT_W(CNT_W)) dut (
        .clk(clk), .rst(rst), .ready(ready),
        .req_valid(req_valid), .req_op(req_op), .req_ref(req_ref), .req_slot(req_slot),
        .resp_valid(resp_valid), .resp_op(resp_op), .resp_ref(resp_ref), .resp_hit(resp_hit),
        .resp_slot(resp_slot), .resp_full(resp_full),
        .cnt_full(cnt_full), .cnt_dup(cnt_dup), .cnt_miss(cnt_miss), .occupancy(occupancy)
    );

    // ---------------- independent hash ----------------
    function [B_W-1:0] h(input [63:0] r);
        integer i;
        begin
            h = 0;
            for (i = 0; i < 64; i = i + 1) h[i % B_W] = h[i % B_W] ^ r[i];
        end
    endfunction

    // a ref that hashes to bucket b: clear chunk 0, then put (hash(rest) ^ b) into it
    function [63:0] in_bucket(input [63:0] r, input [B_W-1:0] b);
        reg [63:0] r2;
        begin
            r2 = r & ~((64'd1 << B_W) - 1);
            in_bucket = r2 | (h(r2) ^ b);
        end
    endfunction

    // ---------------- model ----------------
    reg               bv    [0:NB*WAYS-1];
    reg [63:0]        bref  [0:NB*WAYS-1];
    reg [SLOT_W-1:0]  bslot [0:NB*WAYS-1];

    integer m_clr = 0;
    reg     m_ready = 0;
    // stage 1 / stage 2 (= response) of the expected pipeline
    reg p1_v = 0, p2_v = 0;
    reg [1:0] p1_op, p2_op;
    reg [63:0] p1_ref, p2_ref;
    reg p1_hit, p2_hit, p1_full, p2_full, p1_slotchk, p2_slotchk, p1_ins, p1_del;
    reg [SLOT_W-1:0] p1_slot, p2_slot;
    reg [B_W-1:0] p1_b;
    reg [CNT_W-1:0] m_full = 0, m_dup = 0, m_miss = 0;
    reg [SLOT_W:0]  m_occ = 0;

    integer seed = 1;
    integer errors = 0;
    integer checking = 0;
    integer n_acc = 0, n_ins_ok = 0, n_dup = 0, n_fullr = 0, n_lk_hit = 0, n_lk_miss = 0;
    integer n_del_hit = 0, n_del_miss = 0, n_b2b_bucket = 0, n_b2b_ref = 0, n_ignored = 0;
    integer n_sat = 0, max_occ = 0;

    // response log for directed tests
    reg              lg_hit  [0:63];
    reg              lg_full [0:63];
    reg [SLOT_W-1:0] lg_slot [0:63];
    integer nlog = 0;

    task fail(input [8*24-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL t=%0t %0s: dut=%0h expected=%0h", $time, what, got, exp);
        end
    endtask

    function [CNT_W-1:0] inc(input [CNT_W-1:0] c);
        inc = (c == CNT_MAX) ? c : c + 1;
    endfunction

    integer k, w, hw, fw;
    reg [B_W-1:0] b;
    always @(posedge clk) begin : model
        if (rst) begin
            m_clr = 0; m_ready = 0; p1_v = 0; p2_v = 0;
            m_full = 0; m_dup = 0; m_miss = 0; m_occ = 0;
            for (k = 0; k < NB*WAYS; k = k + 1) bv[k] = 0;
        end else begin
            // stage 2 <- stage 1, counters commit with it (same edge as the DUT)
            p2_v = p1_v; p2_op = p1_op; p2_ref = p1_ref; p2_hit = p1_hit; p2_full = p1_full;
            p2_slot = p1_slot; p2_slotchk = p1_slotchk;
            if (p1_v) begin
                if (p1_op == INSERT && p1_hit)  m_dup  = inc(m_dup);
                if (p1_full)                    m_full = inc(m_full);
                if (p1_op != INSERT && !p1_hit) m_miss = inc(m_miss);
                if (p1_ins) m_occ = m_occ + 1;
                if (p1_del) m_occ = m_occ - 1;
                if (m_occ > max_occ) max_occ = m_occ;
            end
            // stage 1 <- accepted request, applied to the mirror now (sequential semantics)
            if (req_valid && m_ready) begin
                b = h(req_ref);
                n_acc = n_acc + 1;
                if (p1_v && p1_b == b)          n_b2b_bucket = n_b2b_bucket + 1;
                if (p1_v && p1_ref == req_ref)  n_b2b_ref    = n_b2b_ref + 1;
                hw = -1; fw = -1;
                for (w = WAYS - 1; w >= 0; w = w - 1) begin
                    if (bv[b*WAYS + w] && bref[b*WAYS + w] == req_ref) hw = w;
                    if (!bv[b*WAYS + w]) fw = w;
                end
                p1_v = 1; p1_op = req_op; p1_ref = req_ref; p1_b = b;
                p1_hit = (hw >= 0); p1_full = 0; p1_ins = 0; p1_del = 0;
                p1_slot = (hw >= 0) ? bslot[b*WAYS + hw] : 0;
                p1_slotchk = (hw >= 0);
                case (req_op)
                    INSERT: begin
                        p1_slot = req_slot; p1_slotchk = 1;
                        if (hw >= 0) n_dup = n_dup + 1;
                        else if (fw < 0) begin p1_full = 1; n_fullr = n_fullr + 1; end
                        else begin
                            bv[b*WAYS + fw] = 1; bref[b*WAYS + fw] = req_ref; bslot[b*WAYS + fw] = req_slot;
                            p1_ins = 1; n_ins_ok = n_ins_ok + 1;
                        end
                    end
                    DELETE: begin
                        if (hw >= 0) begin bv[b*WAYS + hw] = 0; p1_del = 1; n_del_hit = n_del_hit + 1; end
                        else n_del_miss = n_del_miss + 1;
                    end
                    default: begin
                        if (hw >= 0) n_lk_hit = n_lk_hit + 1; else n_lk_miss = n_lk_miss + 1;
                    end
                endcase
            end else begin
                p1_v = 0;
                if (req_valid) n_ignored = n_ignored + 1;
            end
            // ready: 2**B_W edges of clear walk after rst release
            if (!m_ready) begin
                m_clr = m_clr + 1;
                if (m_clr == NB) m_ready = 1;
            end
        end
    end

    task check;
        begin
            if (checking) begin
                if (ready !== m_ready)       fail("ready", ready, m_ready);
                if (resp_valid !== p2_v)     fail("resp_valid", resp_valid, p2_v);
                if (p2_v) begin
                    if (resp_op  !== p2_op)  fail("resp_op",  resp_op,  p2_op);
                    if (resp_ref !== p2_ref) fail("resp_ref", resp_ref, p2_ref);
                    if (resp_hit !== p2_hit) fail("resp_hit", resp_hit, p2_hit);
                    if (resp_full !== p2_full) fail("resp_full", resp_full, p2_full);
                    if (p2_slotchk && resp_slot !== p2_slot) fail("resp_slot", resp_slot, p2_slot);
                    if (nlog < 64) begin
                        lg_hit[nlog] = resp_hit; lg_full[nlog] = resp_full; lg_slot[nlog] = resp_slot;
                        nlog = nlog + 1;
                    end
                end
                if (cnt_full  !== m_full)  fail("cnt_full",  cnt_full,  m_full);
                if (cnt_dup   !== m_dup)   fail("cnt_dup",   cnt_dup,   m_dup);
                if (cnt_miss  !== m_miss)  fail("cnt_miss",  cnt_miss,  m_miss);
                if (occupancy !== m_occ)   fail("occupancy", occupancy, m_occ);
                if (m_full == CNT_MAX || m_dup == CNT_MAX || m_miss == CNT_MAX) n_sat = n_sat + 1;
            end
        end
    endtask

    task tick;
        begin
            @(negedge clk);
            check;
            rst = 0; req_valid = 0;
            req_op = $random(seed); req_ref = {$random(seed), $random(seed)}; req_slot = $random(seed);
        end
    endtask

    function chance(input integer pct);
        chance = (({$random(seed)} % 100) < pct);
    endfunction

    // drive one request in the current cycle (call right after tick)
    task drive(input [1:0] o, input [63:0] r, input [SLOT_W-1:0] s);
        begin
            req_valid = 1; req_op = o; req_ref = r; req_slot = s;
        end
    endtask

    // issue one op alone and wait for its response; returns latency in edges
    integer lat;
    task op1(input [1:0] o, input [63:0] r, input [SLOT_W-1:0] s);
        begin
            tick; drive(o, r, s);
            lat = 0;
            tick; lat = 1;
            while (resp_valid !== 1'b1 && lat < 8) begin tick; lat = lat + 1; end
            if (lat != 2) fail("response latency (edges)", lat, 2);
        end
    endtask

    task expect_log(input integer i, input eh, input ef, input chk_slot, input [SLOT_W-1:0] es);
        begin
            if (i >= nlog) fail("directed: missing response", i, nlog);
            else begin
                if (lg_hit[i]  !== eh) fail("directed: hit",  lg_hit[i],  eh);
                if (lg_full[i] !== ef) fail("directed: full", lg_full[i], ef);
                if (chk_slot && lg_slot[i] !== es) fail("directed: slot", lg_slot[i], es);
            end
        end
    endtask

    task do_reset_and_wait;
        integer n;
        begin
            tick; rst = 1;
            tick; rst = 1;
            tick;              // rst released for the next edge
            n = 0;
            while (ready !== 1'b1 && n < NB + 10) begin
                // spam requests during the clear walk: all must be ignored
                if (chance(50)) drive($random(seed) % 3, {$random(seed), $random(seed)}, $random(seed));
                tick; n = n + 1;
            end
            if (n != NB) fail("edges from rst release to ready", n, NB);
            $display("measured: %0d clock edges from reset release to ready (2**B_W = %0d)", n, NB);
        end
    endtask

    // ---------------- stimulus ----------------
    reg [63:0] A, B, C, pool [0:NPOOL-1], same [0:7];
    reg [B_W-1:0] hb0, hb1;
    integer i, base, r;

    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("order_map_tb SLOT_W=%0d B_W=%0d WAYS=%0d CNT_W=%0d SEED=%0d", SLOT_W, B_W, WAYS, CNT_W, seed);
        @(posedge clk);
        checking = 1;

        // ---- T1 ----
        do_reset_and_wait;

        // ---- T2 basic ops (A, B in different buckets) ----
        A = 64'h0123_4567_89AB_CDEF;
        B = A ^ 64'h1;                       // flips hash bit 0 -> other bucket
        base = nlog;
        op1(INSERT, A, 5);                   // 0: new
        op1(LOOKUP, A, 0);                   // 1: hit, slot 5
        op1(INSERT, A, 7);                   // 2: duplicate -> hit, no change
        op1(LOOKUP, A, 0);                   // 3: still slot 5
        op1(LOOKUP, B, 0);                   // 4: miss
        op1(DELETE, A, 0);                   // 5: hit, returns slot 5
        op1(DELETE, A, 0);                   // 6: miss
        op1(LOOKUP, A, 0);                   // 7: miss
        expect_log(base+0, 0, 0, 1, 5);
        expect_log(base+1, 1, 0, 1, 5);
        expect_log(base+2, 1, 0, 1, 7);      // INSERT echoes req_slot
        expect_log(base+3, 1, 0, 1, 5);
        expect_log(base+4, 0, 0, 0, 0);
        expect_log(base+5, 1, 0, 1, 5);
        expect_log(base+6, 0, 0, 0, 0);
        expect_log(base+7, 0, 0, 0, 0);
        if (cnt_dup !== 1 || cnt_miss !== 3 || occupancy !== 0)
            fail("T2 counters dup/miss/occ", {cnt_dup, cnt_miss, occupancy}, 0);
        $display("measured: request -> resp_valid = %0d clock edges", lat);

        // ---- T3 fill one bucket ----
        hb0 = $random(seed);
        for (i = 0; i <= WAYS; i = i + 1) same[i] = in_bucket({$random(seed), $random(seed)}, hb0);
        for (i = 0; i < WAYS + 1; i = i + 1) if (h(same[i]) != hb0) fail("TB: in_bucket", h(same[i]), hb0);
        base = nlog;
        for (i = 0; i < WAYS; i = i + 1) op1(INSERT, same[i], 100 + i);
        op1(INSERT, same[WAYS], 200);                // bucket full
        op1(DELETE, same[1], 0);
        op1(INSERT, same[WAYS], 201);                // fits now (into way 1)
        for (i = 0; i <= WAYS; i = i + 1) op1(LOOKUP, same[i], 0);
        for (i = 0; i < WAYS; i = i + 1) expect_log(base + i, 0, 0, 1, 100 + i);
        expect_log(base + WAYS,     0, 1, 1, 200);
        expect_log(base + WAYS + 1, 1, 0, 1, 101);
        expect_log(base + WAYS + 2, 0, 0, 1, 201);
        for (i = 0; i <= WAYS; i = i + 1)
            expect_log(base + WAYS + 3 + i, (i != 1), 0, (i != 1), (i == WAYS) ? 201 : 100 + i);
        for (i = 0; i <= WAYS; i = i + 1) if (i != 1) op1(DELETE, same[i], 0);   // empty again

        // ---- T4 back-to-back, same bucket, consecutive cycles ----
        hb1 = hb0 ^ 1;
        for (i = 0; i <= WAYS; i = i + 1) same[i] = in_bucket({$random(seed), $random(seed)}, hb1);
        base = nlog;
        tick; drive(INSERT, same[0], 11);
        tick; drive(LOOKUP, same[0], 0);       // must see the insert of the previous cycle
        tick; drive(DELETE, same[0], 0);
        tick; drive(LOOKUP, same[0], 0);       // must see the delete
        tick; tick; tick;
        for (i = 0; i <= WAYS; i = i + 1) begin
            tick; drive(INSERT, same[i], 20 + i);  // WAYS+1 inserts in a row: each in its own way, last -> full
        end
        tick; tick; tick;
        for (i = 0; i <= WAYS; i = i + 1) begin
            tick; drive(LOOKUP, same[i], 0);
        end
        tick; tick; tick;
        expect_log(base+0, 0, 0, 1, 11);
        expect_log(base+1, 1, 0, 1, 11);
        expect_log(base+2, 1, 0, 1, 11);
        expect_log(base+3, 0, 0, 0, 0);
        for (i = 0; i < WAYS; i = i + 1) expect_log(base + 4 + i, 0, 0, 1, 20 + i);
        expect_log(base + 4 + WAYS, 0, 1, 1, 20 + WAYS);
        for (i = 0; i < WAYS; i = i + 1) expect_log(base + 5 + WAYS + i, 1, 0, 1, 20 + i);
        expect_log(base + 5 + 2*WAYS, 0, 0, 0, 0);

        // ---- T5 random ----
        hb0 = $random(seed); hb1 = hb0 ^ 3;
        for (i = 0; i < NPOOL; i = i + 1) begin
            if (i < 12)      pool[i] = in_bucket({$random(seed), $random(seed)}, hb0);   // hot bucket 0
            else if (i < 24) pool[i] = in_bucket({$random(seed), $random(seed)}, hb1);   // hot bucket 1
            else             pool[i] = {$random(seed), $random(seed)};
        end
        for (i = 0; i < N_RAND; i = i + 1) begin
            tick;
            if (chance(70)) begin
                r = {$random(seed)} % 100;
                drive((r < 40) ? INSERT : (r < 70) ? LOOKUP : DELETE,
                      pool[{$random(seed)} % NPOOL], $random(seed));
            end
            // ---- T6 reset in the middle of traffic ----
            if (i == N_RAND / 2) begin
                drive(INSERT, pool[0], 1);
                tick; drive(LOOKUP, pool[0], 0);
                tick; rst = 1;                 // ops in flight are dropped
                do_reset_and_wait;
                base = nlog;
                for (r = 0; r < 4; r = r + 1) op1(LOOKUP, pool[r], 0);
            end
        end
        tick; tick; tick;
        checking = 0;

        $display("coverage: accepted=%0d ins_ok=%0d dup=%0d full=%0d lookup_hit=%0d lookup_miss=%0d del_hit=%0d del_miss=%0d b2b_same_bucket=%0d b2b_same_ref=%0d ignored_while_not_ready=%0d max_occupancy=%0d saturated_cycles=%0d",
                 n_acc, n_ins_ok, n_dup, n_fullr, n_lk_hit, n_lk_miss, n_del_hit, n_del_miss,
                 n_b2b_bucket, n_b2b_ref, n_ignored, max_occ, n_sat);
        if (n_ins_ok == 0 || n_dup == 0 || n_fullr == 0 || n_lk_hit == 0 || n_lk_miss == 0 ||
            n_del_hit == 0 || n_del_miss == 0 || n_b2b_bucket == 0 || n_b2b_ref == 0 || n_ignored == 0 ||
            (CNT_W <= 8 && n_sat == 0)) begin
            $display("FAIL coverage: a corner case was never exercised");
            errors = errors + 1;
        end

        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #(10 * (N_RAND + 4 * NB + 5000));
        $display("FAIL timeout");
        $finish;
    end
endmodule
