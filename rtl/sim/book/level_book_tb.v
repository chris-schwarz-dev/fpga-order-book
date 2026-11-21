// level_book_tb -- self-checking testbench for rtl/src/book/level_book.v
// Run: rtl/sim/run_tests.sh level_book   (N=16/4 x ASCENDING=0/1)
// Seed: vvp ... +SEED=<n>
//
// Two references
//   1) MIRROR: the level_book rules written as plain array code (scan for the hit, scan for the
//      insert position, shift loops). No popcount, no parallel compare -> different code path.
//      Applied at every posedge with op_valid; compared at every negedge:
//      the whole array (vld for every entry, fields of valid entries), best_*, every resp_*,
//      every counter, degraded. Invalid entries' fields are stale by design and not compared.
//   2) TRUE BOOK: what the exchange's book really is -- a FIFO of slots per price + each order's
//      remaining qty. It drives REMOVE with the CORRECT prev/next, and while the book is
//      "clean" (no drop/reject since reset) every valid level is cross-checked against it:
//      head == queue front, tail == queue back, cnt == queue length, agg == sum of qtys,
//      and the number of levels == number of non-empty prices. This catches a mirror that
//      copied a DUT misunderstanding.
//   Invariants on the DUT array every cycle: packed, strictly sorted best-first, cnt >= 1 for
//   valid entries, best_* == entry 0; head/tail != NULL while clean.
//
// Test list
//   D1 ADD x3 to one level: prev_tail = NULL, s1, s2; head/tail/cnt/agg
//   D2 remove middle, re-add, remove head, remove tail, remove the only order (level_gone)
//   D3 new best price arrives (entry 0 changes), worse price goes behind
//   D4 fill N levels, better price -> drop (+ degraded), worse -> reject, ops on the dropped
//      price -> miss
//   D5 REDUCE to agg 0 keeps the level; REDUCE again -> underflow clamp; REMOVE qty 0 -> gone
//   R  random: ADD 45 / REDUCE 20 / REMOVE 35 (+2 % op 3), op_valid 80 %, live <= 40 orders
//      phase A clean   (N prices: never full)          -> true-book cross-check all the time
//      phase B dirty   (24 prices > N: drop/reject/miss/underflow)
//      phase C clean again after a reset
//   Latency: resp_valid exactly 1 edge after op_valid (checked every cycle + measured in D1).
`timescale 1ns/1ps

module level_book_tb;
    parameter N         = 16;
    parameter ASCENDING = 0;
    parameter SLOT_W    = 10;
    parameter CNT_W     = 16;
    localparam AGG_W = 32 + SLOT_W;
    localparam E_W   = 1 + 32 + AGG_W + SLOT_W + SLOT_W + (SLOT_W + 1);
    localparam [SLOT_W-1:0] NULL = {SLOT_W{1'b1}};
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    localparam [1:0] ADD = 0, REDUCE = 1, REMOVE = 2;
    localparam integer NP    = 24;        // price indices 0..NP-1
    localparam integer QMAX  = 48;
    localparam integer LIVE_CAP = 40;
    localparam integer NSLOT = 1 << SLOT_W;
    localparam integer CYC_A = 20000, CYC_B = 30000, CYC_C = 10000;

    // ---------------- DUT ----------------
    reg clk = 0;
    always #5 clk = ~clk;

    reg               rst = 1;
    reg               op_valid = 0;
    reg  [1:0]        op = 0;
    reg  [31:0]       op_price = 0, op_qty = 0;
    reg  [SLOT_W-1:0] op_slot = 0, op_prev = 0, op_next = 0;
    wire              resp_valid, resp_hit, resp_new, resp_level_gone, resp_miss, resp_drop, resp_reject;
    wire [1:0]        resp_op;
    wire [SLOT_W-1:0] resp_prev_tail;
    wire              best_vld;
    wire [AGG_W-1:0]  best_agg;
    wire [31:0]       best_price;
    wire [N*E_W-1:0]  levels;
    wire [CNT_W-1:0]  cnt_drop, cnt_reject, cnt_miss, cnt_underflow;
    wire              degraded;

    level_book #(.N(N), .SLOT_W(SLOT_W), .ASCENDING(ASCENDING), .CNT_W(CNT_W)) dut (
        .clk(clk), .rst(rst), .op_valid(op_valid), .op(op), .op_price(op_price), .op_qty(op_qty),
        .op_slot(op_slot), .op_prev(op_prev), .op_next(op_next),
        .resp_valid(resp_valid), .resp_op(resp_op), .resp_hit(resp_hit), .resp_new(resp_new),
        .resp_prev_tail(resp_prev_tail), .resp_level_gone(resp_level_gone), .resp_miss(resp_miss),
        .resp_drop(resp_drop), .resp_reject(resp_reject),
        .best_vld(best_vld), .best_agg(best_agg), .best_price(best_price), .levels(levels),
        .cnt_drop(cnt_drop), .cnt_reject(cnt_reject), .cnt_miss(cnt_miss),
        .cnt_underflow(cnt_underflow), .degraded(degraded)
    );

    // price index -> price, index 0 = best on both sides
    function [31:0] pr(input integer i);
        pr = ASCENDING ? 1000 + 10 * i : 2000 - 10 * i;
    endfunction
    function integer pidx(input [31:0] p);
        pidx = ASCENDING ? (p - 1000) / 10 : (2000 - p) / 10;
    endfunction
    // a ranks strictly above b
    function above(input [31:0] a, input [31:0] b);
        above = ASCENDING ? (a < b) : (a > b);
    endfunction

    // ---------------- mirror ----------------
    reg              Mv [0:N-1];
    reg [31:0]       Mp [0:N-1];
    reg [AGG_W-1:0]  Ma [0:N-1];
    reg [SLOT_W-1:0] Mh [0:N-1];
    reg [SLOT_W-1:0] Mt [0:N-1];
    reg [SLOT_W:0]   Mc [0:N-1];
    reg [CNT_W-1:0]  m_drop = 0, m_reject = 0, m_miss = 0, m_under = 0;
    reg              m_deg = 0, clean = 1;
    reg              e_valid = 0, e_hit, e_new, e_gone, e_miss, e_drop, e_reject;
    reg [1:0]        e_op;
    reg [SLOT_W-1:0] e_prev_tail;
    reg [31:0]       last_price = 0;
    reg              last_valid = 0;

    integer seed = 1;
    integer errors = 0;
    integer checking = 0;
    integer tb_check = 0;      // true-book cross-check enabled (random phases)
    integer n_new = 0, n_addhit = 0, n_drop = 0, n_rej = 0, n_miss = 0, n_under = 0, n_gone = 0;
    integer n_rm_head = 0, n_rm_mid = 0, n_rm_tail = 0, n_red_zero = 0, n_b2b = 0, n_op3 = 0;
    integer n_best_chg = 0, n_clean_chk = 0, n_new_best = 0, max_levels = 0;

    function [CNT_W-1:0] inc(input [CNT_W-1:0] c);
        inc = (c == CNT_MAX) ? c : c + 1;
    endfunction

    task fail(input [8*28-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL t=%0t %0s: dut=%0h expected=%0h", $time, what, got, exp);
        end
    endtask

    integer k, hk, ip;
    reg [SLOT_W-1:0] oh, ot;
    always @(posedge clk) begin : model
        e_valid = 0;
        if (rst) begin
            for (k = 0; k < N; k = k + 1) Mv[k] = 0;
            m_drop = 0; m_reject = 0; m_miss = 0; m_under = 0; m_deg = 0; clean = 1;
            last_valid = 0;
        end else if (op_valid) begin
            e_valid = 1; e_op = op;
            e_new = 0; e_gone = 0; e_miss = 0; e_drop = 0; e_reject = 0;
            if (last_valid && last_price == op_price) n_b2b = n_b2b + 1;
            last_valid = 1; last_price = op_price;
            hk = -1;
            for (k = 0; k < N; k = k + 1) if (Mv[k] && Mp[k] == op_price) hk = k;
            e_hit = (hk >= 0);
            e_prev_tail = (hk >= 0) ? Mt[hk] : NULL;
            case (op)
                ADD: begin
                    if (hk >= 0) begin
                        Ma[hk] = Ma[hk] + op_qty; Mc[hk] = Mc[hk] + 1; Mt[hk] = op_slot;
                        n_addhit = n_addhit + 1;
                    end else begin
                        ip = N;
                        for (k = 0; k < N; k = k + 1)
                            if (ip == N && (!Mv[k] || above(op_price, Mp[k]))) ip = k;
                        if (ip == N) begin
                            e_reject = 1; m_reject = inc(m_reject); clean = 0; n_rej = n_rej + 1;
                        end else begin
                            e_new = 1; n_new = n_new + 1;
                            if (ip == 0) n_new_best = n_new_best + 1;
                            if (Mv[N-1]) begin
                                e_drop = 1; m_drop = inc(m_drop); m_deg = 1; clean = 0; n_drop = n_drop + 1;
                            end
                            for (k = N - 1; k > ip; k = k - 1) begin
                                Mv[k] = Mv[k-1]; Mp[k] = Mp[k-1]; Ma[k] = Ma[k-1];
                                Mh[k] = Mh[k-1]; Mt[k] = Mt[k-1]; Mc[k] = Mc[k-1];
                            end
                            Mv[ip] = 1; Mp[ip] = op_price; Ma[ip] = op_qty;
                            Mh[ip] = op_slot; Mt[ip] = op_slot; Mc[ip] = 1;
                        end
                    end
                end
                REDUCE, REMOVE: begin
                    if (hk < 0) begin
                        e_miss = 1; m_miss = inc(m_miss); n_miss = n_miss + 1;
                    end else begin
                        if (op_qty > Ma[hk]) begin
                            Ma[hk] = 0; m_under = inc(m_under); n_under = n_under + 1;
                        end else Ma[hk] = Ma[hk] - op_qty;
                        if (op == REDUCE && Ma[hk] == 0) n_red_zero = n_red_zero + 1;
                        if (op == REMOVE) begin
                            oh = Mh[hk]; ot = Mt[hk];
                            Mc[hk] = Mc[hk] - 1;
                            if (op_slot == oh) Mh[hk] = op_next;
                            if (op_slot == ot) Mt[hk] = op_prev;
                            if (Mc[hk] == 0) begin
                                e_gone = 1; n_gone = n_gone + 1;
                                for (k = hk; k < N - 1; k = k + 1) begin
                                    Mv[k] = Mv[k+1]; Mp[k] = Mp[k+1]; Ma[k] = Ma[k+1];
                                    Mh[k] = Mh[k+1]; Mt[k] = Mt[k+1]; Mc[k] = Mc[k+1];
                                end
                                Mv[N-1] = 0;
                            end
                        end
                    end
                end
                default: n_op3 = n_op3 + 1;
            endcase
        end
    end

    // ---------------- true book ----------------
    integer q    [0:NP*QMAX-1];
    integer qlen [0:NP-1];
    integer o_pi [0:NSLOT-1];
    reg [31:0] o_qty [0:NSLOT-1];
    integer live [0:NSLOT-1];
    integer nlive;
    integer pool [0:NSLOT-1];
    integer pn;

    task tb_reset;
        integer i;
        begin
            for (i = 0; i < NP; i = i + 1) qlen[i] = 0;
            nlive = 0;
            pn = 0;
            for (i = NSLOT - 2; i >= 0; i = i - 1) begin pool[pn] = i; pn = pn + 1; end
        end
    endtask

    // ---------------- checks ----------------
    reg              d_vld;
    reg [31:0]       d_price;
    reg [AGG_W-1:0]  d_agg;
    reg [SLOT_W-1:0] d_head, d_tail;
    reg [SLOT_W:0]   d_cnt;
    task get_entry(input integer g);
        reg [E_W-1:0] e;
        begin
            e = levels[g*E_W +: E_W];
            {d_vld, d_price, d_agg, d_head, d_tail, d_cnt} = e;
        end
    endtask

    integer prev_best_vld = 0;
    reg [31:0] prev_best = 0;
    task check;
        integer g, nv, p, i;
        reg [31:0] lastp;
        reg seen_inv;
        reg [AGG_W-1:0] sum;
        begin
            if (checking) begin
                // responses + counters
                if (resp_valid !== e_valid) fail("resp_valid", resp_valid, e_valid);
                if (e_valid) begin
                    if (resp_op         !== e_op)        fail("resp_op",         resp_op,         e_op);
                    if (resp_hit        !== e_hit)       fail("resp_hit",        resp_hit,        e_hit);
                    if (resp_new        !== e_new)       fail("resp_new",        resp_new,        e_new);
                    if (resp_prev_tail  !== e_prev_tail) fail("resp_prev_tail",  resp_prev_tail,  e_prev_tail);
                    if (resp_level_gone !== e_gone)      fail("resp_level_gone", resp_level_gone, e_gone);
                    if (resp_miss       !== e_miss)      fail("resp_miss",       resp_miss,       e_miss);
                    if (resp_drop       !== e_drop)      fail("resp_drop",       resp_drop,       e_drop);
                    if (resp_reject     !== e_reject)    fail("resp_reject",     resp_reject,     e_reject);
                end
                if (cnt_drop      !== m_drop)   fail("cnt_drop",      cnt_drop,      m_drop);
                if (cnt_reject    !== m_reject) fail("cnt_reject",    cnt_reject,    m_reject);
                if (cnt_miss      !== m_miss)   fail("cnt_miss",      cnt_miss,      m_miss);
                if (cnt_underflow !== m_under)  fail("cnt_underflow", cnt_underflow, m_under);
                if (degraded      !== m_deg)    fail("degraded",      degraded,      m_deg);
                // array vs mirror + invariants
                nv = 0; seen_inv = 0; lastp = 0;
                for (g = 0; g < N; g = g + 1) begin
                    get_entry(g);
                    if (d_vld !== Mv[g]) fail("entry vld", d_vld, Mv[g]);
                    if (Mv[g]) begin
                        if (d_price !== Mp[g]) fail("entry price", d_price, Mp[g]);
                        if (d_agg   !== Ma[g]) fail("entry agg",   d_agg,   Ma[g]);
                        if (d_head  !== Mh[g]) fail("entry head",  d_head,  Mh[g]);
                        if (d_tail  !== Mt[g]) fail("entry tail",  d_tail,  Mt[g]);
                        if (d_cnt   !== Mc[g]) fail("entry cnt",   d_cnt,   Mc[g]);
                    end
                    if (d_vld === 1'b1) begin
                        nv = nv + 1;
                        if (seen_inv) fail("invariant: not packed", g, 0);
                        if (g > 0 && !above(lastp, d_price)) fail("invariant: not sorted", d_price, lastp);
                        if (d_cnt == 0) fail("invariant: valid level with cnt 0", g, 0);
                        if (clean && (d_head == NULL || d_tail == NULL)) fail("invariant: NULL head/tail", g, 0);
                        lastp = d_price;
                    end else seen_inv = 1;
                end
                if (nv > max_levels) max_levels = nv;
                get_entry(0);
                if (best_vld !== d_vld) fail("best_vld", best_vld, d_vld);
                if (d_vld && (best_price !== d_price || best_agg !== d_agg)) fail("best_price/agg", best_price, d_price);
                if (best_vld && (!prev_best_vld || best_price != prev_best)) n_best_chg = n_best_chg + 1;
                prev_best_vld = best_vld; prev_best = best_price;
                // true-book cross-check
                if (tb_check && clean) begin
                    n_clean_chk = n_clean_chk + 1;
                    nv = 0;
                    for (p = 0; p < NP; p = p + 1) if (qlen[p] > 0) nv = nv + 1;
                    for (g = 0; g < N; g = g + 1) begin
                        get_entry(g);
                        if (d_vld === 1'b1) begin
                            nv = nv - 1;
                            p = pidx(d_price);
                            if (p < 0 || p >= NP || qlen[p] == 0) fail("true book: level not live", d_price, 0);
                            else begin
                                sum = 0;
                                for (i = 0; i < qlen[p]; i = i + 1) sum = sum + o_qty[q[p*QMAX + i]];
                                if (d_head !== q[p*QMAX])               fail("true book: head", d_head, q[p*QMAX]);
                                if (d_tail !== q[p*QMAX + qlen[p] - 1]) fail("true book: tail", d_tail, q[p*QMAX + qlen[p] - 1]);
                                if (d_cnt  !== qlen[p])                 fail("true book: cnt",  d_cnt,  qlen[p]);
                                if (d_agg  !== sum)                     fail("true book: agg",  d_agg,  sum);
                            end
                        end
                    end
                    if (nv != 0) fail("true book: #levels mismatch", nv, 0);
                end
            end
        end
    endtask

    task tick;
        begin
            @(negedge clk);
            check;
            rst = 0; op_valid = 0;
            op = $random(seed); op_price = $random(seed); op_qty = $random(seed);
            op_slot = $random(seed); op_prev = $random(seed); op_next = $random(seed);
        end
    endtask

    function chance(input integer pct);
        chance = (({$random(seed)} % 100) < pct);
    endfunction

    task drive(input [1:0] o, input [31:0] p, input [31:0] qq, input [SLOT_W-1:0] s,
               input [SLOT_W-1:0] pv, input [SLOT_W-1:0] nx);
        begin
            op_valid = 1; op = o; op_price = p; op_qty = qq; op_slot = s; op_prev = pv; op_next = nx;
        end
    endtask

    // one directed op: drive, one edge, response must be there
    reg r_hit, r_new, r_gone, r_miss, r_drop, r_rej;
    reg [SLOT_W-1:0] r_pt;
    task lop(input [1:0] o, input integer pi, input [31:0] qq, input [SLOT_W-1:0] s,
             input [SLOT_W-1:0] pv, input [SLOT_W-1:0] nx);
        begin
            tick; drive(o, pr(pi), qq, s, pv, nx);
            tick;
            if (resp_valid !== 1'b1) fail("latency: no resp 1 edge after op", resp_valid, 1);
            r_hit = resp_hit; r_new = resp_new; r_gone = resp_level_gone; r_miss = resp_miss;
            r_drop = resp_drop; r_rej = resp_reject; r_pt = resp_prev_tail;
        end
    endtask

    // directed expectation on entry g (checked against literal numbers, not the mirror)
    task expect_entry(input integer g, input integer pi, input [AGG_W-1:0] a,
                      input [SLOT_W-1:0] hd, input [SLOT_W-1:0] tl, input [SLOT_W:0] c);
        begin
            get_entry(g);
            if (d_vld !== 1'b1 || d_price !== pr(pi)) fail("directed: entry price", d_price, pr(pi));
            if (d_agg  !== a)  fail("directed: entry agg",  d_agg,  a);
            if (d_head !== hd) fail("directed: entry head", d_head, hd);
            if (d_tail !== tl) fail("directed: entry tail", d_tail, tl);
            if (d_cnt  !== c)  fail("directed: entry cnt",  d_cnt,  c);
        end
    endtask

    task expect_flags(input [8*12-1:0] tag, input h, input nw, input gn, input ms, input dr, input rj);
        begin
            if ({r_hit, r_new, r_gone, r_miss, r_drop, r_rej} !== {h, nw, gn, ms, dr, rj}) begin
                errors = errors + 1;
                if (errors <= 10)
                    $display("FAIL directed %0s: flags hit/new/gone/miss/drop/rej = %b expected %b",
                             tag, {r_hit, r_new, r_gone, r_miss, r_drop, r_rej}, {h, nw, gn, ms, dr, rj});
            end
        end
    endtask

    task do_reset;
        begin
            tick; rst = 1;
            tb_reset;          // true book empties on the same edge as DUT + mirror
            tick;
        end
    endtask

    // ---------------- random driver ----------------
    task rnd_cycle(input integer np);
        integer r, li, s, p, i, pos;
        reg [31:0] qq;
        begin
            tick;
            if (chance(80)) begin
                r = {$random(seed)} % 100;
                if (chance(2)) begin
                    op_valid = 1; op = 3;                     // unused op: nothing may change
                end else if ((r < 45 || nlive == 0) && nlive < LIVE_CAP) begin
                    pn = pn - 1; s = pool[pn];
                    p = {$random(seed)} % np;
                    qq = 1 + {$random(seed)} % 1000;
                    drive(ADD, pr(p), qq, s, 0, 0);
                    o_pi[s] = p; o_qty[s] = qq;
                    q[p*QMAX + qlen[p]] = s; qlen[p] = qlen[p] + 1;
                    live[nlive] = s; nlive = nlive + 1;
                end else if (nlive > 0) begin
                    li = {$random(seed)} % nlive; s = live[li]; p = o_pi[s];
                    if (r < 65) begin
                        if (o_qty[s] == 0) qq = 0;
                        else if (chance(15)) qq = o_qty[s];        // REDUCE to 0 shares
                        else qq = 1 + {$random(seed)} % o_qty[s];
                        drive(REDUCE, pr(p), qq, s, 0, 0);
                        o_qty[s] = o_qty[s] - qq;
                    end else begin
                        pos = 0;
                        while (q[p*QMAX + pos] != s) pos = pos + 1;
                        if (qlen[p] > 1) begin
                            if (pos == 0) n_rm_head = n_rm_head + 1;
                            else if (pos == qlen[p] - 1) n_rm_tail = n_rm_tail + 1;
                            else n_rm_mid = n_rm_mid + 1;
                        end
                        drive(REMOVE, pr(p), o_qty[s], s,
                              (pos > 0) ? q[p*QMAX + pos - 1] : NULL,
                              (pos < qlen[p] - 1) ? q[p*QMAX + pos + 1] : NULL);
                        for (i = pos; i < qlen[p] - 1; i = i + 1) q[p*QMAX + i] = q[p*QMAX + i + 1];
                        qlen[p] = qlen[p] - 1;
                        live[li] = live[nlive - 1]; nlive = nlive - 1;
                        pool[pn] = s; pn = pn + 1;
                    end
                end
            end
        end
    endtask

    // ---------------- stimulus ----------------
    integer i;
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("level_book_tb N=%0d ASCENDING=%0d SLOT_W=%0d SEED=%0d", N, ASCENDING, SLOT_W, seed);
        @(posedge clk);
        checking = 1;
        do_reset;

        // ---- D1 three orders on one level ----
        lop(ADD, 5, 100, 1, 0, 0);  expect_flags("D1 add1", 0, 1, 0, 0, 0, 0);
        if (r_pt !== NULL) fail("D1 add1 prev_tail", r_pt, NULL);
        lop(ADD, 5, 50, 2, 0, 0);   expect_flags("D1 add2", 1, 0, 0, 0, 0, 0);
        if (r_pt !== 1) fail("D1 add2 prev_tail", r_pt, 1);
        lop(ADD, 5, 25, 3, 0, 0);   expect_flags("D1 add3", 1, 0, 0, 0, 0, 0);
        if (r_pt !== 2) fail("D1 add3 prev_tail", r_pt, 2);
        expect_entry(0, 5, 175, 1, 3, 3);
        $display("measured: op_valid -> resp_valid = 1 clock edge (checked on every op)");

        // ---- D2 removes: queue is 1,2,3 ----
        lop(REMOVE, 5, 50, 2, 1, 3);       expect_flags("D2 mid", 1, 0, 0, 0, 0, 0);
        expect_entry(0, 5, 125, 1, 3, 2);  // middle: head/tail unchanged
        lop(ADD, 5, 40, 2, 0, 0);          // queue 1,3,2
        if (r_pt !== 3) fail("D2 re-add prev_tail", r_pt, 3);
        lop(REMOVE, 5, 100, 1, NULL, 3);   expect_flags("D2 head", 1, 0, 0, 0, 0, 0);
        expect_entry(0, 5, 65, 3, 2, 2);
        lop(REMOVE, 5, 40, 2, 3, NULL);    expect_flags("D2 tail", 1, 0, 0, 0, 0, 0);
        expect_entry(0, 5, 25, 3, 3, 1);
        lop(REMOVE, 5, 25, 3, NULL, NULL); expect_flags("D2 only", 1, 0, 1, 0, 0, 0);
        if (best_vld !== 1'b0) fail("D2 book not empty", best_vld, 0);

        // ---- D3 new best price ----
        lop(ADD, 5, 10, 4, 0, 0);
        lop(ADD, 3, 20, 5, 0, 0);          // better -> entry 0
        lop(ADD, 7, 30, 6, 0, 0);          // worse  -> behind
        lop(ADD, 4, 40, 7, 0, 0);          // in between
        expect_entry(0, 3, 20, 5, 5, 1);
        expect_entry(1, 4, 40, 7, 7, 1);
        expect_entry(2, 5, 10, 4, 4, 1);
        expect_entry(3, 7, 30, 6, 6, 1);
        if (best_price !== pr(3) || best_agg !== 20) fail("D3 best", best_price, pr(3));
        do_reset;

        // ---- D4 full: drop / reject / miss on the dropped price ----
        for (i = 1; i <= N; i = i + 1) lop(ADD, i, i, i, 0, 0);
        if (degraded !== 1'b0) fail("D4 degraded too early", degraded, 0);
        lop(ADD, 0, 99, 50, 0, 0);         expect_flags("D4 drop", 0, 1, 0, 0, 1, 0);
        expect_entry(0, 0, 99, 50, 50, 1);
        expect_entry(N-1, N-1, N-1, N-1, N-1, 1);
        if (degraded !== 1'b1 || cnt_drop !== 1) fail("D4 degraded/cnt_drop", {degraded, cnt_drop}, 1);
        lop(ADD, N + 2, 5, 51, 0, 0);      expect_flags("D4 reject", 0, 0, 0, 0, 0, 1);
        if (cnt_reject !== 1) fail("D4 cnt_reject", cnt_reject, 1);
        lop(REDUCE, N, 1, N, 0, 0);        expect_flags("D4 miss red", 0, 0, 0, 1, 0, 0);
        lop(REMOVE, N, N, N, NULL, NULL);  expect_flags("D4 miss rm", 0, 0, 0, 1, 0, 0);
        if (cnt_miss !== 2) fail("D4 cnt_miss", cnt_miss, 2);
        do_reset;
        if (degraded !== 1'b0) fail("D4 degraded after reset", degraded, 0);

        // ---- D5 REDUCE to 0 keeps the level ----
        lop(ADD, 2, 30, 9, 0, 0);
        lop(REDUCE, 2, 30, 9, 0, 0);       expect_flags("D5 to 0", 1, 0, 0, 0, 0, 0);
        expect_entry(0, 2, 0, 9, 9, 1);
        lop(REDUCE, 2, 5, 9, 0, 0);        // underflow
        expect_entry(0, 2, 0, 9, 9, 1);
        if (cnt_underflow !== 1) fail("D5 cnt_underflow", cnt_underflow, 1);
        lop(REMOVE, 2, 0, 9, NULL, NULL);  expect_flags("D5 gone", 1, 0, 1, 0, 0, 0);
        do_reset;

        // ---- random phases ----
        tb_check = 1;
        for (i = 0; i < CYC_A; i = i + 1) rnd_cycle(N);
        do_reset;
        for (i = 0; i < CYC_B; i = i + 1) rnd_cycle(NP);
        do_reset;
        for (i = 0; i < CYC_C; i = i + 1) rnd_cycle(N);
        tick; tick;
        checking = 0;

        $display("coverage: new=%0d add_hit=%0d new_best=%0d best_changes=%0d drop=%0d reject=%0d miss=%0d underflow=%0d gone=%0d rm_head=%0d rm_mid=%0d rm_tail=%0d reduce_to_0=%0d b2b_same_price=%0d op3=%0d clean_checks=%0d max_levels=%0d",
                 n_new, n_addhit, n_new_best, n_best_chg, n_drop, n_rej, n_miss, n_under, n_gone,
                 n_rm_head, n_rm_mid, n_rm_tail, n_red_zero, n_b2b, n_op3, n_clean_chk, max_levels);
        if (n_new == 0 || n_addhit == 0 || n_new_best == 0 || n_drop < 10 || n_rej < 10 || n_miss == 0 ||
            n_under == 0 || n_gone == 0 || n_rm_head == 0 || n_rm_mid == 0 || n_rm_tail == 0 ||
            n_red_zero == 0 || n_b2b == 0 || n_op3 == 0 || n_clean_chk < CYC_A || max_levels != N) begin
            $display("FAIL coverage: a corner case was never exercised");
            errors = errors + 1;
        end

        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #(10 * (CYC_A + CYC_B + CYC_C + 2000));
        $display("FAIL timeout");
        $finish;
    end
endmodule
