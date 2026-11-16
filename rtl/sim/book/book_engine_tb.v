// book_engine_tb -- self-checking testbench for rtl/src/book/book_engine.v (spec docs/specs/book_engine.md §5)
// Run: rtl/sim/run_tests.sh book_engine   (big: SLOT_W=10,N=16,B_W=9,WAYS=4 | small: SLOT_W=4,N=4,B_W=3,WAYS=2,CNT_W=3)
// Seed: vvp ... +SEED=<n>
//
// msg_fifo model: a queue in the TB with sync_fifo pop timing. msg_empty = queue empty; on msg_pop the next
// message is on msg_* with msg_valid = 1 one edge later (= S_LOAD); otherwise msg_* carry random garbage.
//
// Reference model (applied at every done_valid, in message order)
//   Per ref (a fixed "universe" of NREF refs): live, side, price, qty, seq (time priority), slot.
//   The slot an ADD gets is LEARNED from dut.m_slot (the free_list may hand out any slot), then checked:
//   never NULL, never in use by another live order; E/C/X/D/U must find exactly the slot the model knows;
//   U keeps the old order's slot.
//   Hardware limits are modelled exactly: NO_SLOT when live == 2^SLOT_W-1, MAP_FULL when the new ref's
//   bucket (XOR-fold hash from order_map.md) already holds WAYS live refs. U removes the old order FIRST,
//   then checks the new bucket (old and new may share a bucket).
//   Check order: the model follows the RTL (BAD_ADD before DUP for A, BAD_QTY before UNKNOWN for E/C/X).
//   The oracle (python/book/oracle.py) checks dup/unknown FIRST. Those cases are counted and printed as
//   "deviation from oracle" so the report is factual instead of a silent pass or a hidden fail.
//
// Checked at every done_valid
//   done_kind, done_result, done_ts_in (passthrough), done_ts_out (= ts_now in S_DONE),
//   done_cycles == (pop -> done_valid edges) - 2  (an independent clock count), max_cycles,
//   all 9 saturating counters, free_count + live == 2^SLOT_W-1, map occupancy == live,
//   free_list cnt_empty == cnt_bad_free == 0, store data {side, price, qty} of EVERY live order.
//   Clean phases (only the N pool prices -> level_book never full): every level of both sides exactly
//   (vld, price, agg, cnt, head = oldest, tail = newest), and every level's order_store list walked
//   head -> tail (prev/next consistent, seq strictly increasing, all nodes at that price) ; level_book
//   miss/underflow/drop/reject counters == 0, degraded == 0.
//   Dirty phase (3N prices -> drops and rejects): levels/links are not predictable any more (by design),
//   results + slots + store data + accounting still are.
// Every cycle: no pop while empty, msg_valid in S_LOAD, no second pop before done, no map request while
//   !ready, map response present in S_A_MAP/S_R_MAP/S_U_MAP1/S_U_MAP2, store data in S_R_NODE/S_U_MAP2,
//   level_book response in S_A_LVL.
//
// Test list
//   D  directed (spec §5): A 100@P1, 50@P1, 70@P2 (new best); E partial / exact / too many; X partial / too
//      many; D middle / head / tail of a 3-order level; D unknown; U same price (to the tail), U new price
//      (side from the node, msg_side deliberately wrong), U unknown old, U new ref live, U old == new;
//      BAD_ADD (price 0, shares 0), BAD_QTY, DUP; the two oracle-order probes; drain -> empty book
//      Expected results / levels in D are hand-written here, NOT taken from the model.
//   R1 random clean, bursts of 1..4 back-to-back messages; then drain everything -> empty, no leak
//   R2 reset in between (free_count back to full, levels empty), random dirty
//   Coverage gates: every result code (NO_SLOT only in the small config: the big universe has 256 refs
//   < 1023 slots), ADD linked to an existing level, U ok, U MAP_FULL (slot reuse freed), back-to-back pops,
//   drop and reject (dirty), counter saturation (small).
//   Cycle table per (kind, result): done_cycles and the full message period incl. S_IDLE;
//   FAIL if any period > 21 (architecture §3 budget).
`timescale 1ns/1ps

module book_engine_tb;
    parameter SLOT_W = 10;
    parameter N      = 16;
    parameter B_W    = 9;
    parameter WAYS   = 4;
    parameter TS_W   = 32;
    parameter CNT_W  = 16;

    localparam integer CAP   = (1 << SLOT_W) - 1;
    localparam integer NSLOT = 1 << SLOT_W;
    localparam integer NBKT  = 1 << B_W;
    localparam integer AGG_W = 32 + SLOT_W;
    localparam integer E_W   = 4 * SLOT_W + 66;
    localparam integer NCH   = (64 + B_W - 1) / B_W;
    localparam [SLOT_W-1:0] NULL = {SLOT_W{1'b1}};
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    localparam integer SMALL = (SLOT_W <= 5);
    localparam integer NREF  = SMALL ? 64 : 256;
    localparam integer NDIR  = 10;                 // directed refs = universe NREF-NDIR .. NREF-1
    localparam integer NHOT  = SMALL ? 0 : 40;     // big: 8 buckets x 5 refs -> MAP_FULL reachable
    localparam integer NPMAX = 3 * N;              // dirty price pool
    localparam integer QS    = 64;
    localparam integer N_CLEAN = SMALL ? 4000 : 6000;
    localparam integer N_DIRTY = SMALL ? 4000 : 6000;
    localparam integer BUDGET  = 21;

    localparam [2:0] K_ADD = 0, K_EXEC = 1, K_CANCEL = 2, K_DELETE = 3, K_REPLACE = 4;
    localparam [3:0] R_OK = 0, R_UNKNOWN = 1, R_DUP = 2, R_BAD_ADD = 3, R_BAD_QTY = 4,
                     R_OVERFILL = 5, R_OVERCANCEL = 6, R_MAP_FULL = 7, R_NO_SLOT = 8;
    localparam [3:0] S_IDLE = 0, S_LOAD = 1, S_A_MAP = 3, S_A_LVL = 4, S_R_MAP = 7, S_R_NODE = 8,
                     S_U_MAP1 = 10, S_U_MAP2 = 11;

    // ---------------- DUT ----------------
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

    // ---------------- bookkeeping ----------------
    integer seed, errors = 0, phase = 0, checking = 0, clean = 0;
    integer n_done = 0;

    task fail(input [8*32-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL t=%0t phase %0d msg %0d %0s: dut=%0h expected=%0h",
                         $time, phase, n_done, what, got, exp);
        end
    endtask

    // ---------------- ref universe ----------------
    reg [63:0]    uref [0:NREF-1];
    reg [B_W-1:0] ubkt [0:NREF-1];

    function [B_W-1:0] fhash(input [63:0] r);      // order_map.md: XOR of the B_W-bit chunks, zero-padded
        reg [NCH*B_W-1:0] p;
        integer k;
        begin
            p = r;
            fhash = 0;
            for (k = 0; k < NCH; k = k + 1)
                fhash = fhash ^ p[k*B_W +: B_W];
        end
    endfunction

    // ---------------- model ----------------
    reg              live  [0:NREF-1];
    reg              o_side[0:NREF-1];
    reg [31:0]       o_price[0:NREF-1], o_qty[0:NREF-1];
    integer          o_seq [0:NREF-1];
    reg [SLOT_W-1:0] o_slot[0:NREF-1];
    reg              used  [0:NSLOT-1];
    integer          owner [0:NSLOT-1];
    integer          bcnt  [0:NBKT-1];
    integer          nlive = 0, seqc = 0;
    reg [CNT_W-1:0]  mc [0:8];                     // model counters, saturating
    reg [4:0]        m_max = 0;

    // findings vs the oracle's check order + other facts
    integer dev_badadd_dup = 0, dev_badqty_unk = 0, info_noslot_dup = 0;

    // coverage
    integer cov [0:4][0:8];
    integer cov_link = 0, cov_u_mapfull = 0, cov_b2b = 0, cov_drop = 0, cov_reject = 0, cov_sat = 0;
    integer cov_same_bkt_u = 0, max_live = 0;
    // cycle table
    integer c_min [0:4][0:8], c_max [0:4][0:8], p_max [0:4][0:8];
    integer worst_period = 0;

    integer i, j;

    task model_reset;
        begin
            // o_qty too: pick_live may fall back to a never-used ref, and an X qty would make
            // the DUT's comb and clocked blocks disagree on "shares == 0" (X takes the else branch)
            for (i = 0; i < NREF; i = i + 1) begin live[i] = 0; o_qty[i] = 0; end
            for (i = 0; i < NSLOT; i = i + 1) begin used[i] = 0; owner[i] = -1; end
            for (i = 0; i < NBKT; i = i + 1) bcnt[i] = 0;
            for (i = 0; i < 9; i = i + 1) mc[i] = 0;
            nlive = 0; m_max = 0;
        end
    endtask

    task m_insert(input integer r, input s, input [31:0] p, input [31:0] q, input [SLOT_W-1:0] sl);
        begin
            if (sl == NULL) fail("slot NULL", sl, 0);
            else if (used[sl]) fail("slot already in use", sl, owner[sl]);
            used[sl] = 1; owner[sl] = r;
            live[r] = 1; o_side[r] = s; o_price[r] = p; o_qty[r] = q; o_slot[r] = sl;
            o_seq[r] = seqc; seqc = seqc + 1;
            nlive = nlive + 1; bcnt[ubkt[r]] = bcnt[ubkt[r]] + 1;
            if (nlive > max_live) max_live = nlive;
        end
    endtask

    task m_remove(input integer r);
        begin
            used[o_slot[r]] = 0; owner[o_slot[r]] = -1;
            live[r] = 0; nlive = nlive - 1; bcnt[ubkt[r]] = bcnt[ubkt[r]] - 1;
        end
    endtask

    function level_exists(input s, input [31:0] p);
        integer k;
        begin
            level_exists = 0;
            for (k = 0; k < NREF; k = k + 1)
                if (live[k] && o_side[k] == s && o_price[k] == p) level_exists = 1;
        end
    endfunction

    // ---------------- msg_fifo model ----------------
    reg [2:0]       q_kind [0:QS-1];
    integer         q_ri [0:QS-1], q_ni [0:QS-1];
    reg             q_side [0:QS-1];
    reg [31:0]      q_shares [0:QS-1], q_price [0:QS-1];
    reg [TS_W-1:0]  q_ts [0:QS-1];
    integer q_tail = 0, q_pop = 0, q_done = 0;
    assign msg_empty = (q_pop == q_tail);

    always @(posedge clk) begin
        ts <= ts + 1;
        if (msg_pop && !rst && checking && q_pop == q_tail) fail("pop while msg_empty", 1, 0);
        if (msg_pop && !rst && q_pop != q_tail) begin
            msg_valid   <= 1;
            msg_kind    <= q_kind[q_pop % QS];
            msg_ref     <= uref[q_ri[q_pop % QS]];
            msg_new_ref <= uref[q_ni[q_pop % QS]];
            msg_side    <= q_side[q_pop % QS];
            msg_shares  <= q_shares[q_pop % QS];
            msg_price   <= q_price[q_pop % QS];
            msg_ts_in   <= q_ts[q_pop % QS];
            q_pop       <= q_pop + 1;
        end else begin                             // garbage: the engine must only look in S_LOAD
            msg_valid   <= 0;
            msg_kind    <= $random(seed);
            msg_ref     <= {$random(seed), $random(seed)};
            msg_new_ref <= {$random(seed), $random(seed)};
            msg_side    <= $random(seed);
            msg_shares  <= $random(seed);
            msg_price   <= $random(seed);
            msg_ts_in   <= $random(seed);
        end
    end

    task push(input [2:0] k, input integer r, input integer nr, input s, input [31:0] sh, input [31:0] p);
        begin
            q_kind[q_tail % QS] = k;  q_ri[q_tail % QS] = r;  q_ni[q_tail % QS] = nr;
            q_side[q_tail % QS] = s;  q_shares[q_tail % QS] = sh;  q_price[q_tail % QS] = p;
            q_ts[q_tail % QS] = ts ^ {$random(seed)};   // any value: only the passthrough is checked
            q_tail = q_tail + 1;
        end
    endtask

    // ---------------- level helpers ----------------
    function [E_W-1:0] lvl(input s, input integer g);
        lvl = s ? ask_levels[g*E_W +: E_W] : bid_levels[g*E_W +: E_W];
    endfunction
    // entry = {vld, price[32], agg[AGG_W], head, tail, cnt[SLOT_W+1]}
    function          e_vld  (input [E_W-1:0] e); e_vld   = e[E_W-1];                         endfunction
    function [31:0]   e_price(input [E_W-1:0] e); e_price = e[4*SLOT_W+33 +: 32];             endfunction
    function [AGG_W-1:0] e_agg(input [E_W-1:0] e); e_agg  = e[3*SLOT_W+1 +: AGG_W];           endfunction
    function [SLOT_W-1:0] e_head(input [E_W-1:0] e); e_head = e[2*SLOT_W+1 +: SLOT_W];        endfunction
    function [SLOT_W-1:0] e_tail(input [E_W-1:0] e); e_tail = e[SLOT_W+1 +: SLOT_W];          endfunction
    function [SLOT_W:0] e_cnt  (input [E_W-1:0] e); e_cnt   = e[0 +: SLOT_W+1];               endfunction

    // price pool: P(i) = 100 + 7 i ; clean phases use i < N only
    function [31:0] P(input integer k); P = 100 + 7 * k; endfunction

    // expected levels, from the model (scan of the universe)
    reg [63:0]  x_agg  [0:2*NPMAX-1];
    integer     x_cnt  [0:2*NPMAX-1], x_hseq [0:2*NPMAX-1], x_tseq [0:2*NPMAX-1];
    integer     x_head [0:2*NPMAX-1], x_tail [0:2*NPMAX-1];

    task check_levels;
        integer k, s, g, pi, st, cur, prv, lastseq, r, idx;
        reg [E_W-1:0] e;
        begin
            for (k = 0; k < 2 * NPMAX; k = k + 1) begin x_agg[k] = 0; x_cnt[k] = 0; end
            for (k = 0; k < NREF; k = k + 1)
                if (live[k]) begin
                    pi = (o_price[k] - 100) / 7;
                    if (o_price[k] < 100 || (o_price[k] - 100) % 7 != 0 || pi >= N)
                        fail("clean phase price outside pool", o_price[k], 0);
                    else begin
                        idx = o_side[k] * NPMAX + pi;
                        if (x_cnt[idx] == 0 || o_seq[k] < x_hseq[idx]) begin x_hseq[idx] = o_seq[k]; x_head[idx] = k; end
                        if (x_cnt[idx] == 0 || o_seq[k] > x_tseq[idx]) begin x_tseq[idx] = o_seq[k]; x_tail[idx] = k; end
                        x_cnt[idx] = x_cnt[idx] + 1;
                        x_agg[idx] = x_agg[idx] + o_qty[k];
                    end
                end
            for (s = 0; s < 2; s = s + 1) begin
                g = 0;
                for (k = 0; k < N; k = k + 1) begin
                    pi = s ? k : N - 1 - k;                  // bid: best = highest price first
                    idx = s * NPMAX + pi;
                    if (x_cnt[idx] != 0) begin
                        e = lvl(s, g);
                        if (!e_vld(e))                       fail("level vld", {s, g[15:0]}, 1);
                        else begin
                            if (e_price(e) != P(pi))         fail("level price", e_price(e), P(pi));
                            if (e_agg(e) != x_agg[idx][AGG_W-1:0]) fail("level agg", e_agg(e), x_agg[idx]);
                            if (e_cnt(e) != x_cnt[idx])      fail("level cnt", e_cnt(e), x_cnt[idx]);
                            if (e_head(e) != o_slot[x_head[idx]]) fail("level head (oldest)", e_head(e), o_slot[x_head[idx]]);
                            if (e_tail(e) != o_slot[x_tail[idx]]) fail("level tail (newest)", e_tail(e), o_slot[x_tail[idx]]);
                            // walk the order_store list head -> tail
                            cur = e_head(e); prv = NULL; lastseq = -1;
                            for (st = 0; st < x_cnt[idx]; st = st + 1) begin
                                if (cur == NULL || !used[cur]) begin
                                    fail("list: node not a live slot", cur, st);
                                    st = x_cnt[idx];
                                end else begin
                                    r = owner[cur];
                                    if (o_side[r] != s || o_price[r] != P(pi)) fail("list: node at wrong level", cur, P(pi));
                                    if (o_seq[r] <= lastseq)              fail("list: not in time order", cur, lastseq);
                                    if (dut.u_store.u_prev.mem[cur] != prv) fail("list: prev link", dut.u_store.u_prev.mem[cur], prv);
                                    lastseq = o_seq[r]; prv = cur;
                                    cur = dut.u_store.u_next.mem[cur];
                                end
                            end
                            if (cur != NULL)        fail("list: tail.next != NULL", cur, NULL);
                            if (prv != e_tail(e))   fail("list: last node != tail", prv, e_tail(e));
                        end
                        g = g + 1;
                    end
                end
                for (; g < N; g = g + 1) begin
                    e = lvl(s, g);
                    if (e_vld(e)) fail("extra valid level", {s, g[15:0]}, e_price(e));
                end
            end
            if (dut.b_cnt_miss != 0 || dut.a_cnt_miss != 0)   fail("level_book miss while clean", dut.b_cnt_miss, dut.a_cnt_miss);
            if (dut.b_cnt_under != 0 || dut.a_cnt_under != 0) fail("level_book underflow (clean)", dut.b_cnt_under, dut.a_cnt_under);
            if (dut.b_cnt_drop != 0 || dut.a_cnt_drop != 0 || dut.b_cnt_reject != 0 || dut.a_cnt_reject != 0)
                fail("level_book drop/reject (clean)", dut.b_cnt_drop + dut.a_cnt_drop, 0);
            if (degraded) fail("degraded while clean", 1, 0);
        end
    endtask

    task check_store;
        integer k;
        begin
            for (k = 0; k < NREF; k = k + 1)
                if (live[k] && dut.u_store.u_data.mem[o_slot[k]] !== {o_side[k], o_price[k], o_qty[k]})
                    fail("store data {side,price,qty}", dut.u_store.u_data.mem[o_slot[k]],
                         {o_side[k], o_price[k], o_qty[k]});
        end
    endtask

    // ---------------- done checker ----------------
    reg  [3:0]  exp_res, last_res;
    reg  [4:0]  last_cycles;
    integer     inflight = 0, t_pop = 0, t_last_done = -10, period;
    integer     qi, k_, r_, n_, sd_old;
    reg  [31:0] sh_, pr_;
    reg         s_, exp_link;
    reg  [SLOT_W-1:0] s_old;

    task inc_mc(input [3:0] res);
        begin
            if (mc[res] != CNT_MAX) mc[res] = mc[res] + 1;
            else cov_sat = cov_sat + 1;
        end
    endtask

    task check_done;
        begin
            qi = q_done % QS; q_done = q_done + 1;
            k_ = q_kind[qi]; r_ = q_ri[qi]; n_ = q_ni[qi]; s_ = q_side[qi]; sh_ = q_shares[qi]; pr_ = q_price[qi];
            if (done_kind != k_)            fail("done_kind", done_kind, k_);
            if (done_ts_in != q_ts[qi])     fail("done_ts_in", done_ts_in, q_ts[qi]);
            if (done_ts_out != ts - 1)      fail("done_ts_out (= ts_now in S_DONE)", done_ts_out, ts - 1);
            period = ts - t_pop;
            if (done_cycles != period - 2)  fail("done_cycles vs measured edges", done_cycles, period - 2);
            exp_link = 0;

            // ---- model, RTL check order ----
            case (k_)
                K_ADD:
                    if (pr_ == 0 || sh_ == 0) begin
                        exp_res = R_BAD_ADD;
                        if (live[r_]) dev_badadd_dup = dev_badadd_dup + 1;     // oracle: dup_ref
                    end else if (nlive == CAP) begin
                        exp_res = R_NO_SLOT;
                        if (live[r_]) info_noslot_dup = info_noslot_dup + 1;
                    end else if (live[r_])               exp_res = R_DUP;
                    else if (bcnt[ubkt[r_]] >= WAYS)      exp_res = R_MAP_FULL;
                    else begin
                        exp_res = R_OK;
                        exp_link = level_exists(s_, pr_);
                        if (done_result == R_OK) m_insert(r_, s_, pr_, sh_, dut.m_slot);
                    end
                K_EXEC, K_CANCEL:
                    if (sh_ == 0) begin
                        exp_res = R_BAD_QTY;
                        if (!live[r_]) dev_badqty_unk = dev_badqty_unk + 1;   // oracle: unknown_ref
                    end else if (!live[r_])               exp_res = R_UNKNOWN;
                    else begin
                        if (dut.m_slot != o_slot[r_]) fail("E/X: slot from map", dut.m_slot, o_slot[r_]);
                        if (sh_ > o_qty[r_])      exp_res = (k_ == K_EXEC) ? R_OVERFILL : R_OVERCANCEL;
                        else begin
                            exp_res = R_OK;
                            if (sh_ == o_qty[r_]) m_remove(r_);
                            else o_qty[r_] = o_qty[r_] - sh_;
                        end
                    end
                K_DELETE:
                    if (!live[r_]) exp_res = R_UNKNOWN;
                    else begin
                        if (dut.m_slot != o_slot[r_]) fail("D: slot from map", dut.m_slot, o_slot[r_]);
                        exp_res = R_OK;
                        m_remove(r_);
                    end
                default: // K_REPLACE
                    if (!live[r_])                     exp_res = R_UNKNOWN;
                    else if (live[n_])                 exp_res = R_DUP;
                    else if (pr_ == 0 || sh_ == 0)     exp_res = R_BAD_ADD;
                    else begin
                        if (dut.m_slot != o_slot[r_]) fail("U: slot of old / reused", dut.m_slot, o_slot[r_]);
                        s_old = o_slot[r_]; sd_old = o_side[r_];
                        if (ubkt[r_] == ubkt[n_]) cov_same_bkt_u = cov_same_bkt_u + 1;
                        m_remove(r_);                                   // old first (its way is free again)
                        if (bcnt[ubkt[n_]] >= WAYS) begin
                            exp_res = R_MAP_FULL;
                            cov_u_mapfull = cov_u_mapfull + 1;
                        end else begin
                            exp_res = R_OK;
                            exp_link = level_exists(sd_old, pr_);
                            m_insert(n_, sd_old, pr_, sh_, s_old);
                        end
                    end
            endcase

            if (done_result != exp_res) fail("done_result", {k_[7:0], 4'h0, done_result}, {k_[7:0], 4'h0, exp_res});
            if (k_ == K_ADD && exp_res == R_OK && done_result != R_OK) begin end   // already reported
            inc_mc(exp_res);
            if (done_cycles > m_max) m_max = done_cycles;
            if (exp_link) cov_link = cov_link + 1;

            if (cnt_ok         != mc[0]) fail("cnt_ok", cnt_ok, mc[0]);
            if (cnt_unknown    != mc[1]) fail("cnt_unknown", cnt_unknown, mc[1]);
            if (cnt_dup        != mc[2]) fail("cnt_dup", cnt_dup, mc[2]);
            if (cnt_bad_add    != mc[3]) fail("cnt_bad_add", cnt_bad_add, mc[3]);
            if (cnt_bad_qty    != mc[4]) fail("cnt_bad_qty", cnt_bad_qty, mc[4]);
            if (cnt_overfill   != mc[5]) fail("cnt_overfill", cnt_overfill, mc[5]);
            if (cnt_overcancel != mc[6]) fail("cnt_overcancel", cnt_overcancel, mc[6]);
            if (cnt_map_full   != mc[7]) fail("cnt_map_full", cnt_map_full, mc[7]);
            if (cnt_no_slot    != mc[8]) fail("cnt_no_slot", cnt_no_slot, mc[8]);
            if (max_cycles     != m_max) fail("max_cycles", max_cycles, m_max);

            // ---- slot accounting (no leak, no double use) ----
            if (dut.fl_free_count + nlive != CAP) fail("free_count + live != 2^SLOT_W-1", dut.fl_free_count, CAP - nlive);
            if (dut.map_occupancy != nlive)        fail("map occupancy != live", dut.map_occupancy, nlive);
            if (dut.fl_cnt_empty != 0)             fail("free_list alloc while empty", dut.fl_cnt_empty, 0);
            if (dut.fl_cnt_bad_free != 0)          fail("free_list bad free", dut.fl_cnt_bad_free, 0);
            check_store;
            if (clean) check_levels;

            // ---- coverage + cycle table ----
            cov[k_][exp_res] = cov[k_][exp_res] + 1;
            if (done_cycles < c_min[k_][exp_res]) c_min[k_][exp_res] = done_cycles;
            if (done_cycles > c_max[k_][exp_res]) c_max[k_][exp_res] = done_cycles;
            if (period > p_max[k_][exp_res]) p_max[k_][exp_res] = period;
            if (period > worst_period) worst_period = period;
            last_res = done_result; last_cycles = done_cycles;
            n_done = n_done + 1;
        end
    endtask

    // ---------------- every-cycle protocol checks ----------------
    always @(negedge clk) if (checking && !rst) begin
        if (dut.state == S_LOAD && !msg_valid)          fail("S_LOAD without msg_valid", 0, 1);
        if (dut.map_req_valid && !ready)                fail("map request while !ready", 1, 0);
        if ((dut.state == S_A_MAP || dut.state == S_R_MAP || dut.state == S_U_MAP1 || dut.state == S_U_MAP2)
            && !dut.map_resp_valid)                     fail("no map response in its state", dut.state, 0);
        if ((dut.state == S_R_NODE || dut.state == S_U_MAP2) && !dut.st_rd_valid)
                                                        fail("no store data in its state", dut.state, 0);
        if (dut.state == S_A_LVL && !(dut.m_side ? dut.a_resp_valid : dut.b_resp_valid))
                                                        fail("no level_book response in S_A_LVL", dut.state, 0);
        if (dut.b_resp_valid && dut.b_drop || dut.a_resp_valid && dut.a_drop)     cov_drop = cov_drop + 1;
        if (dut.b_resp_valid && dut.b_reject || dut.a_resp_valid && dut.a_reject) cov_reject = cov_reject + 1;

        if (done_valid) begin
            if (!inflight) fail("done_valid without a message", 1, 0);
            if (q_done == q_tail) fail("done_valid but nothing queued", 1, 0);
            else check_done;
            inflight = 0; t_last_done = ts;
        end
        // the pop itself can't be sampled race-free at negedge (the driver pushes at negedge too);
        // S_LOAD is exactly one edge after the pop edge, so: pop edge = ts - 1
        if (dut.state == S_LOAD) begin
            if (inflight) fail("second pop before done", 1, 0);
            inflight = 1; t_pop = ts - 1;
            if (t_pop == t_last_done) cov_b2b = cov_b2b + 1;
        end
    end

    // ---------------- driver helpers ----------------
    function integer rnd(input integer n);
        rnd = {$random(seed)} % n;
    endfunction

    task wait_idle;   // queue drained and the last message done
        integer t;
        begin
            t = 0;
            while ((q_done != q_tail || inflight) && t < 1000) begin @(negedge clk); t = t + 1; end
            if (t >= 1000) fail("wait_idle timeout", q_done, q_tail);
            @(negedge clk);
        end
    endtask

    integer dref [0:NDIR-1];
    task dir(input [2:0] k, input integer a, input integer b, input s, input [31:0] sh, input [31:0] p,
             input [3:0] exp_r);
        begin
            push(k, dref[a], dref[b], s, sh, p);
            wait_idle;
            if (last_res != exp_r) fail("directed result", {k, 4'h0, last_res}, {k, 4'h0, exp_r});
        end
    endtask

    // directed level check, independent of the model: side, entry g, price, agg, cnt, head ref, tail ref
    task dlvl(input s, input integer g, input [31:0] p, input [63:0] agg, input integer c, input integer h, input integer t);
        reg [E_W-1:0] e;
        begin
            e = lvl(s, g);
            if (!e_vld(e))              fail("directed: level vld", g, 1);
            if (e_price(e) != p)        fail("directed: level price", e_price(e), p);
            if (e_agg(e) != agg)        fail("directed: level agg", e_agg(e), agg);
            if (e_cnt(e) != c)          fail("directed: level cnt", e_cnt(e), c);
            if (e_head(e) != o_slot[dref[h]]) fail("directed: level head", e_head(e), o_slot[dref[h]]);
            if (e_tail(e) != o_slot[dref[t]]) fail("directed: level tail", e_tail(e), o_slot[dref[t]]);
        end
    endtask
    task dnone(input s, input integer g);
        if (e_vld(lvl(s, g))) fail("directed: level should be empty", g, 0);
    endtask

    task do_reset;
        begin
            checking = 0;
            rst = 1;
            repeat (3) @(negedge clk);
            q_tail = 0; q_pop = 0; q_done = 0; inflight = 0;
            model_reset;
            rst = 0;
            while (!ready) @(negedge clk);
            if (dut.fl_free_count != CAP) fail("free_count after reset", dut.fl_free_count, CAP);
            if (bid_vld || ask_vld) fail("levels after reset", {bid_vld, ask_vld}, 0);
            @(negedge clk);
            checking = 1;
        end
    endtask

    // random reference picks
    function integer pick_live(input integer dummy);
        integer t, c;
        begin
            c = rnd(NREF);
            for (t = 0; t < 16 && !live[c]; t = t + 1) c = rnd(NREF);
            pick_live = c;
        end
    endfunction
    function integer pick_free(input integer dummy);
        integer t, c;
        begin
            c = rnd(NREF);
            for (t = 0; t < 4 && live[c]; t = t + 1) c = rnd(NREF);
            pick_free = c;
        end
    endfunction
    function [31:0] rprice(input integer np);
        integer x;
        begin
            x = rnd(100);
            rprice = (x == 0) ? 0 : P(rnd(np));
        end
    endfunction
    function [31:0] rqty(input integer dummy);
        integer x;
        begin
            x = rnd(100);
            if (x == 0)      rqty = 0;
            else if (x == 1) rqty = 32'hF000_0000 + rnd(1000);     // agg must exceed 32 bits
            else             rqty = 1 + rnd(40);
        end
    endfunction

    task gen_one(input integer np);
        integer x, r, nr, y;
        reg [31:0] q;
        begin
            x = rnd(100);
            if (x < 40) begin                                         // A
                r = rnd(10) < 8 ? pick_free(0) : pick_live(0);
                push(K_ADD, r, 0, rnd(2), rqty(0), rprice(np));
            end else if (x < 64) begin                                // E/C (kind EXEC) or X (CANCEL)
                r = pick_live(0);
                y = rnd(100);
                if (y < 30)      q = o_qty[r];
                else if (y < 70) q = (o_qty[r] > 1) ? 1 + rnd(o_qty[r] - 1) : 1;
                else if (y < 88) q = o_qty[r] + 1 + rnd(5);
                else if (y < 94) q = 0;
                else             q = rnd(60);
                push(x < 52 ? K_EXEC : K_CANCEL, r, 0, rnd(2), q, $random(seed));
            end else if (x < 80) begin                                // D
                r = rnd(10) < 9 ? pick_live(0) : rnd(NREF);
                push(K_DELETE, r, 0, rnd(2), $random(seed), $random(seed));
            end else begin                                            // U
                r = rnd(10) < 9 ? pick_live(0) : rnd(NREF);
                y = rnd(100);
                nr = (y < 8) ? pick_live(0) : (y < 11) ? r : pick_free(0);
                push(K_REPLACE, r, nr, rnd(2), rqty(0), rprice(np));
            end
        end
    endtask

    task random_phase(input integer nmsg, input integer np);
        integer sent, b;
        begin
            sent = 0;
            while (sent < nmsg) begin
                @(negedge clk);
                if (q_pop == q_tail && q_tail - q_done < 4 && rnd(100) < 60) begin
                    b = 1 + rnd(4);
                    for (j = 0; j < b; j = j + 1) gen_one(np);
                    sent = sent + b;
                end
            end
            wait_idle;
        end
    endtask

    task drain;   // delete every live order, then the book must be empty and every slot free
        integer k;
        begin
            for (k = 0; k < NREF; k = k + 1)
                if (live[k]) begin
                    push(K_DELETE, k, 0, 0, 0, 0);
                    if (q_tail - q_done >= 8) wait_idle;
                end
            wait_idle;
            if (nlive != 0)                     fail("drain: model not empty", nlive, 0);
            if (dut.fl_free_count != CAP)       fail("drain: free_count", dut.fl_free_count, CAP);
            if (bid_vld || ask_vld)             fail("drain: levels left", {bid_vld, ask_vld}, 0);
        end
    endtask

    // ---------------- main ----------------
    reg [B_W-1:0] tgt;
    integer kk, rr, ok_cov;
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("book_engine_tb SLOT_W=%0d N=%0d B_W=%0d WAYS=%0d CNT_W=%0d SEED=%0d", SLOT_W, N, B_W, WAYS, CNT_W, seed);
        for (kk = 0; kk < 5; kk = kk + 1)
            for (rr = 0; rr < 9; rr = rr + 1) begin
                cov[kk][rr] = 0; c_min[kk][rr] = 99; c_max[kk][rr] = 0; p_max[kk][rr] = 0;
            end

        // universe: random refs; hot refs and directed refs forced into chosen buckets
        // (flip the lowest chunk: hash(r ^ d) = hash(r) ^ d for d in the lowest chunk)
        for (kk = 0; kk < NREF; kk = kk + 1) begin
            uref[kk] = {$random(seed), $random(seed)};
            if (kk < NHOT || kk >= NREF - NDIR) begin
                tgt = (kk < NHOT) ? (kk / 5) * 37 + 3 : (kk - (NREF - NDIR)) + 200;
                uref[kk][B_W-1:0] = uref[kk][B_W-1:0] ^ fhash(uref[kk]) ^ tgt;
            end
            ubkt[kk] = fhash(uref[kk]);
            if (kk < NHOT || kk >= NREF - NDIR) if (ubkt[kk] != tgt) fail("TB: bucket forcing", ubkt[kk], tgt);
        end
        for (kk = 0; kk < NREF; kk = kk + 1)
            for (rr = kk + 1; rr < NREF; rr = rr + 1)
                if (uref[kk] == uref[rr]) fail("TB: duplicate ref in universe", kk, rr);
        for (kk = 0; kk < NDIR; kk = kk + 1) dref[kk] = NREF - NDIR + kk;

        // ---------------- D: directed ----------------
        phase = 0; clean = 1;
        do_reset;
        //   ref idx:  0..9 = D0..D9    P(1) "10", P(2) "11", P(3) "12"
        dir(K_ADD, 0, 0, 0, 100, P(1), R_OK);                 // A bid 100 @ 10
        dlvl(0, 0, P(1), 100, 1, 0, 0);
        if (last_cycles != 4) fail("directed: ADD new level done_cycles", last_cycles, 4);
        dir(K_ADD, 1, 0, 0, 50, P(1), R_OK);                  // A bid 50 @ 10 -> same level, tail
        dlvl(0, 0, P(1), 150, 2, 0, 1);
        if (last_cycles != 5) fail("directed: ADD existing level done_cycles", last_cycles, 5);
        dir(K_ADD, 2, 0, 0, 70, P(2), R_OK);                  // A bid 70 @ 11 -> new best
        dlvl(0, 0, P(2), 70, 1, 2, 2);
        dlvl(0, 1, P(1), 150, 2, 0, 1);
        if (bid_price != P(2) || bid_agg != 70) fail("directed: best bid", bid_price, P(2));
        dir(K_EXEC, 0, 0, 1, 30, 0, R_OK);                    // E partial (msg_side ignored)
        dlvl(0, 1, P(1), 120, 2, 0, 1);
        dir(K_EXEC, 0, 0, 0, 70, 0, R_OK);                    // E exact -> D0 gone
        dlvl(0, 1, P(1), 50, 1, 1, 1);
        dir(K_EXEC, 1, 0, 0, 51, 0, R_OVERFILL);              // E too many -> unchanged
        dlvl(0, 1, P(1), 50, 1, 1, 1);
        dir(K_CANCEL, 1, 0, 0, 20, 0, R_OK);                  // X partial
        dlvl(0, 1, P(1), 30, 1, 1, 1);
        dir(K_CANCEL, 1, 0, 0, 31, 0, R_OVERCANCEL);          // X too many -> unchanged
        dlvl(0, 1, P(1), 30, 1, 1, 1);
        // 3-order ask level at "12": D3 D4 D5
        dir(K_ADD, 3, 0, 1, 10, P(3), R_OK);
        dir(K_ADD, 4, 0, 1, 20, P(3), R_OK);
        dir(K_ADD, 5, 0, 1, 30, P(3), R_OK);
        dlvl(1, 0, P(3), 60, 3, 3, 5);
        dir(K_DELETE, 4, 0, 0, 0, 0, R_OK);                   // D middle
        dlvl(1, 0, P(3), 40, 2, 3, 5);
        dir(K_ADD, 4, 0, 1, 20, P(3), R_OK);                  // -> D3 D5 D4
        dlvl(1, 0, P(3), 60, 3, 3, 4);
        dir(K_DELETE, 3, 0, 0, 0, 0, R_OK);                   // D head
        dlvl(1, 0, P(3), 50, 2, 5, 4);
        dir(K_ADD, 3, 0, 1, 10, P(3), R_OK);                  // -> D5 D4 D3
        dir(K_DELETE, 3, 0, 0, 0, 0, R_OK);                   // D tail
        dlvl(1, 0, P(3), 50, 2, 5, 4);
        dir(K_DELETE, 6, 0, 0, 0, 0, R_UNKNOWN);              // D unknown
        // U same price: D5 -> D6 at "12" goes to the TAIL, keeps D5's slot
        rr = o_slot[dref[5]];
        dir(K_REPLACE, 5, 6, 0, 25, P(3), R_OK);
        dlvl(1, 0, P(3), 45, 2, 4, 6);
        if (o_slot[dref[6]] != rr || dut.m_slot != rr) fail("directed: U must reuse the slot", dut.m_slot, rr);
        // U new price: D4 -> D7 at "11"; msg_side = 0 (bid) on purpose: the side comes from the node (ask)
        dir(K_REPLACE, 4, 7, 0, 5, P(2), R_OK);
        dlvl(1, 0, P(2), 5, 1, 7, 7);
        dlvl(1, 1, P(3), 25, 1, 6, 6);
        dnone(1, 2);
        dir(K_REPLACE, 0, 8, 0, 5, P(2), R_UNKNOWN);          // U unknown old
        dir(K_REPLACE, 6, 7, 0, 5, P(2), R_DUP);              // U new ref live
        dir(K_REPLACE, 6, 6, 0, 5, P(2), R_DUP);              // U old == new
        dir(K_REPLACE, 6, 8, 0, 0, P(2), R_BAD_ADD);          // U shares 0
        dir(K_ADD, 8, 0, 0, 10, 0, R_BAD_ADD);                // A price 0
        dir(K_ADD, 8, 0, 0, 0, P(1), R_BAD_ADD);              // A shares 0
        dir(K_EXEC, 6, 0, 0, 0, 0, R_BAD_QTY);                // E shares 0
        dir(K_ADD, 6, 0, 0, 10, P(1), R_DUP);                 // A duplicate ref
        dlvl(1, 1, P(3), 25, 1, 6, 6);                        // nothing changed by the rejects
        // oracle check-order probes (RTL behaviour expected here; counted as deviations)
        dir(K_ADD, 6, 0, 0, 10, 0, R_BAD_ADD);                // live ref + price 0: oracle says dup_ref
        dir(K_CANCEL, 0, 0, 0, 0, 0, R_BAD_QTY);              // unknown ref + shares 0: oracle says unknown_ref
        if (dev_badadd_dup != 1 || dev_badqty_unk != 1)       // E shares 0 on D6 above was live: not counted
            fail("directed: deviation counters", {dev_badadd_dup[15:0], dev_badqty_unk[15:0]}, 32'h0001_0001);
        // the counters are checked against the model at every done; spot-check one by hand:
        // BAD_ADD = U shares 0, A price 0, A shares 0, A live ref + price 0
        if (cnt_bad_add != ((4 > CNT_MAX) ? CNT_MAX : 4)) fail("directed: cnt_bad_add", cnt_bad_add, 4);
        drain;
        $display("  directed done (%0d messages)", n_done);

        // ---------------- R1: random clean ----------------
        phase = 1;
        random_phase(N_CLEAN, N);
        $display("  clean random done: %0d messages, max live %0d", n_done, max_live);
        drain;

        // ---------------- R2: reset, random dirty ----------------
        phase = 2; clean = 0;
        do_reset;
        random_phase(N_DIRTY, NPMAX);
        $display("  dirty random done: %0d messages, degraded=%0d", n_done, degraded);

        // ---------------- coverage ----------------
        for (rr = 0; rr < 9; rr = rr + 1) begin
            ok_cov = 0;
            for (kk = 0; kk < 5; kk = kk + 1) ok_cov = ok_cov + cov[kk][rr];
            if (ok_cov == 0 && !(rr == R_NO_SLOT && !SMALL)) fail("coverage: result code never seen", rr, 1);
        end
        if (cov[K_REPLACE][R_OK] == 0)   fail("coverage: U ok", 0, 1);
        if (cov_u_mapfull == 0)          fail("coverage: U MAP_FULL (reused slot freed)", 0, 1);
        if (cov_link == 0)               fail("coverage: ADD linked to existing level", 0, 1);
        if (cov_b2b == 0)                fail("coverage: back-to-back pop", 0, 1);
        if (cov_drop == 0)               fail("coverage: level drop", 0, 1);
        if (cov_reject == 0)             fail("coverage: level reject", 0, 1);
        if (SMALL && cov_sat == 0)       fail("coverage: counter saturation", 0, 1);
        if (worst_period > BUDGET)       fail("cycle budget exceeded", worst_period, BUDGET);

        // ---------------- report ----------------
        $display("  cycle table: done_cycles = LOAD..DONE (DUT counter, checked against edges); period = pop to pop incl. S_IDLE");
        $display("    kind     result       n      done_cycles   period(max)");
        for (kk = 0; kk < 5; kk = kk + 1)
            for (rr = 0; rr < 9; rr = rr + 1)
                if (cov[kk][rr] != 0)
                    $display("    %-8s %-11s %6d   %2d..%2d        %2d", kname(kk), rname(rr), cov[kk][rr],
                             c_min[kk][rr], c_max[kk][rr], p_max[kk][rr]);
        $display("  worst period %0d cycles vs budget %0d; max_cycles (DUT) = %0d", worst_period, BUDGET, max_cycles);
        $display("  coverage: link %0d, U map_full %0d, U same-bucket %0d, back-to-back %0d, drops %0d, rejects %0d, saturations %0d, max live %0d",
                 cov_link, cov_u_mapfull, cov_same_bkt_u, cov_b2b, cov_drop, cov_reject, cov_sat, max_live);
        $display("  ORACLE ORDER DEVIATION: A live ref + price/shares 0 -> BAD_ADD (oracle dup_ref): %0d times",
                 dev_badadd_dup);
        $display("  ORACLE ORDER DEVIATION: E/C/X unknown ref + shares 0 -> BAD_QTY (oracle unknown_ref): %0d times",
                 dev_badqty_unk);
        $display("  info: A live ref while no slot -> NO_SLOT (hardware limit, masks dup_ref): %0d times", info_noslot_dup);
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    function [8*8-1:0] kname(input integer k);
        case (k) 0: kname = "ADD"; 1: kname = "EXEC"; 2: kname = "CANCEL"; 3: kname = "DELETE"; default: kname = "REPLACE"; endcase
    endfunction
    function [8*11-1:0] rname(input integer r);
        case (r) 0: rname = "OK"; 1: rname = "UNKNOWN"; 2: rname = "DUP"; 3: rname = "BAD_ADD"; 4: rname = "BAD_QTY";
                 5: rname = "OVERFILL"; 6: rname = "OVERCANCEL"; 7: rname = "MAP_FULL"; default: rname = "NO_SLOT"; endcase
    endfunction

    initial begin
        #(10 * 40 * (N_CLEAN + N_DIRTY + 4000));
        $display("FAIL timeout");
        $finish;
    end
endmodule
