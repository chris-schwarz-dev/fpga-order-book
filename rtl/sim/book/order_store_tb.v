// order_store_tb -- self-checking testbench for rtl/src/book/order_store.v
// Run: rtl/sim/run_tests.sh order_store   (SLOT_W=10 and SLOT_W=4)
// Seed: vvp ... +SEED=<n>
//
// How it checks
//   - Shadow memory: m_side/m_price/m_qty/m_prev/m_next[slot], updated at every posedge with
//     that edge's writes (blocking), THEN the read of the same edge samples the shadow.
//     So the expected read data is "the memory after this cycle's writes" = RDW "NEW".
//     Each field has a written-flag: a slot never written reads X in the DUT (BRAM is not
//     cleared, spec question 3) and is not compared.
//   - Every negedge: rd_valid == (rd_en one edge earlier && !rst), and when valid every
//     written field == shadow. This runs during ALL tests, including the list tests.
//
// Test list
//   T1 rst only clears rd_valid (read issued in the reset cycle -> no rd_valid)
//   T2 port test, 50k cycles: random rd_en / data_we / prev_we / next_we, each write's
//      slot = the read slot 30 % of the time (RDW "NEW" on all three memories)
//   T3 directed list ops on list 0: ADD to empty (no 2nd-cycle write), remove middle,
//      remove head, remove tail, remove the only node
//   T4 random list ops: 4 lists, ADD at tail 45 % / REMOVE random member 40 % / PARTIAL 15 %,
//      driven with the spec B4 sequences using the prev/next the DUT returns;
//      after EVERY op walk every list head->tail via rd_next and tail->head via rd_prev:
//      same members, same order as the model, NULL at both ends, data == model
//   Coverage gate: RDW collisions on each memory, every remove position, ADD to empty.
`timescale 1ns/1ps

module order_store_tb;
    parameter SLOT_W = 4;
    localparam NSLOT = 1 << SLOT_W;
    localparam [SLOT_W-1:0] NULL = {SLOT_W{1'b1}};
    localparam integer USABLE  = NSLOT - 1;
    localparam integer NLIST   = 4;
    localparam integer MAXLIVE = (USABLE < 48) ? USABLE : 48;   // keeps the walks short
    localparam integer N_PORT  = 50000;
    localparam integer N_LIST  = 3000;

    // ---------------- DUT ----------------
    reg clk = 0;
    always #5 clk = ~clk;

    reg              rst = 1;
    reg              rd_en = 0;
    reg [SLOT_W-1:0] rd_slot = 0;
    wire             rd_valid, rd_side;
    wire [31:0]      rd_price, rd_qty;
    wire [SLOT_W-1:0] rd_prev, rd_next;
    reg              data_we = 0, data_side = 0;
    reg [SLOT_W-1:0] data_slot = 0;
    reg [31:0]       data_price = 0, data_qty = 0;
    reg              prev_we = 0, next_we = 0;
    reg [SLOT_W-1:0] prev_slot = 0, prev_val = 0, next_slot = 0, next_val = 0;

    order_store #(.SLOT_W(SLOT_W)) dut (
        .clk(clk), .rst(rst),
        .rd_en(rd_en), .rd_slot(rd_slot), .rd_valid(rd_valid), .rd_side(rd_side),
        .rd_price(rd_price), .rd_qty(rd_qty), .rd_prev(rd_prev), .rd_next(rd_next),
        .data_we(data_we), .data_slot(data_slot), .data_side(data_side),
        .data_price(data_price), .data_qty(data_qty),
        .prev_we(prev_we), .prev_slot(prev_slot), .prev_val(prev_val),
        .next_we(next_we), .next_slot(next_slot), .next_val(next_val)
    );

    // ---------------- shadow memory ----------------
    reg              m_side  [0:NSLOT-1];
    reg [31:0]       m_price [0:NSLOT-1];
    reg [31:0]       m_qty   [0:NSLOT-1];
    reg [SLOT_W-1:0] m_prev  [0:NSLOT-1];
    reg [SLOT_W-1:0] m_next  [0:NSLOT-1];
    reg              w_data  [0:NSLOT-1];
    reg              w_prev  [0:NSLOT-1];
    reg              w_next  [0:NSLOT-1];

    reg              e_valid = 0;
    reg              e_side, e_wd, e_wp, e_wn;
    reg [31:0]       e_price, e_qty;
    reg [SLOT_W-1:0] e_prev, e_next, e_slot;

    integer seed = 1;
    integer errors = 0;
    integer checking = 0;
    integer n_reads = 0, n_rdw_data = 0, n_rdw_prev = 0, n_rdw_next = 0;

    task fail(input [8*24-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL t=%0t %0s: dut=%0h expected=%0h (slot %0d)", $time, what, got, exp, e_slot);
        end
    endtask

    always @(posedge clk) begin : model
        // 1) this edge's writes (bram_sdp writes even during rst, so the model does too)
        if (data_we) begin
            m_side[data_slot] = data_side; m_price[data_slot] = data_price;
            m_qty[data_slot] = data_qty;   w_data[data_slot] = 1;
        end
        if (prev_we) begin m_prev[prev_slot] = prev_val; w_prev[prev_slot] = 1; end
        if (next_we) begin m_next[next_slot] = next_val; w_next[next_slot] = 1; end
        // 2) this edge's read sees the memory AFTER the writes (RDW "NEW")
        e_valid = rd_en && !rst;
        if (rd_en) begin
            e_slot  = rd_slot;
            e_side  = m_side[rd_slot];  e_price = m_price[rd_slot]; e_qty = m_qty[rd_slot];
            e_prev  = m_prev[rd_slot];  e_next  = m_next[rd_slot];
            e_wd    = w_data[rd_slot];  e_wp    = w_prev[rd_slot];  e_wn = w_next[rd_slot];
            if (!rst) begin
                n_reads = n_reads + 1;
                if (data_we && data_slot == rd_slot) n_rdw_data = n_rdw_data + 1;
                if (prev_we && prev_slot == rd_slot) n_rdw_prev = n_rdw_prev + 1;
                if (next_we && next_slot == rd_slot) n_rdw_next = n_rdw_next + 1;
            end
        end
    end

    task check;
        begin
            if (checking) begin
                if (rd_valid !== e_valid) fail("rd_valid", rd_valid, e_valid);
                if (e_valid) begin
                    if (e_wd && rd_side  !== e_side)  fail("rd_side",  rd_side,  e_side);
                    if (e_wd && rd_price !== e_price) fail("rd_price", rd_price, e_price);
                    if (e_wd && rd_qty   !== e_qty)   fail("rd_qty",   rd_qty,   e_qty);
                    if (e_wp && rd_prev  !== e_prev)  fail("rd_prev",  rd_prev,  e_prev);
                    if (e_wn && rd_next  !== e_next)  fail("rd_next",  rd_next,  e_next);
                end
            end
        end
    endtask

    task tick;
        begin
            @(negedge clk);
            check;
            rst = 0; rd_en = 0; data_we = 0; prev_we = 0; next_we = 0;
            // random values on idle ports: must be ignored when the enable is 0
            rd_slot = $random(seed); data_slot = $random(seed); data_price = $random(seed);
            data_qty = $random(seed); data_side = $random(seed);
            prev_slot = $random(seed); prev_val = $random(seed);
            next_slot = $random(seed); next_val = $random(seed);
        end
    endtask

    function chance(input integer pct);
        chance = (({$random(seed)} % 100) < pct);
    endfunction

    // ---------------- list model (what book_engine + level_book keep) ----------------
    integer lst  [0:NLIST*NSLOT-1];   // list l, position i -> slot
    integer llen [0:NLIST-1];
    integer pool [0:NSLOT-1];         // free slots (stack)
    integer pn;
    reg              o_side  [0:NSLOT-1];
    reg [31:0]       o_price [0:NSLOT-1];
    reg [31:0]       o_qty   [0:NSLOT-1];
    integer n_add_empty = 0, n_rm_head = 0, n_rm_mid = 0, n_rm_tail = 0, n_rm_only = 0;
    integer n_partial = 0, n_walk_nodes = 0;

    // read node s: values on rd_* when the task returns (checked against the shadow by tick)
    reg              r_side;
    reg [31:0]       r_price, r_qty;
    reg [SLOT_W-1:0] r_prev, r_next;
    task read_node(input integer s);
        begin
            tick; rd_en = 1; rd_slot = s;
            tick;
            r_side = rd_side; r_price = rd_price; r_qty = rd_qty; r_prev = rd_prev; r_next = rd_next;
        end
    endtask

    function integer live_n;
        input dummy;
        integer l;
        begin
            live_n = 0;
            for (l = 0; l < NLIST; l = l + 1) live_n = live_n + llen[l];
        end
    endfunction

    // ADD(slot, t = old tail): cycle 1 three writes @slot, cycle 2 next_mem[t] = slot
    task do_add(input integer l);
        integer s, t;
        begin
            pn = pn - 1; s = pool[pn];
            t = (llen[l] > 0) ? lst[l*NSLOT + llen[l] - 1] : NULL;
            o_side[s] = $random(seed); o_price[s] = $random(seed); o_qty[s] = $random(seed);
            if (t == NULL) n_add_empty = n_add_empty + 1;
            tick;
            data_we = 1; data_slot = s; data_side = o_side[s]; data_price = o_price[s]; data_qty = o_qty[s];
            prev_we = 1; prev_slot = s; prev_val = t;
            next_we = 1; next_slot = s; next_val = NULL;
            if (t != NULL) begin
                tick;
                next_we = 1; next_slot = t; next_val = s;
            end
            lst[l*NSLOT + llen[l]] = s;
            llen[l] = llen[l] + 1;
        end
    endtask

    // REMOVE(slot): read the node, then ONE cycle of neighbour writes using the DUT's prev/next
    task do_remove(input integer l, input integer idx);
        integer s, ep, en, i;
        begin
            s  = lst[l*NSLOT + idx];
            ep = (idx > 0) ? lst[l*NSLOT + idx - 1] : NULL;
            en = (idx < llen[l] - 1) ? lst[l*NSLOT + idx + 1] : NULL;
            if (llen[l] == 1)            n_rm_only = n_rm_only + 1;
            else if (idx == 0)           n_rm_head = n_rm_head + 1;
            else if (idx == llen[l] - 1) n_rm_tail = n_rm_tail + 1;
            else                         n_rm_mid  = n_rm_mid + 1;
            read_node(s);
            if (r_prev !== ep) fail("remove: node.prev", r_prev, ep);
            if (r_next !== en) fail("remove: node.next", r_next, en);
            tick;
            if (r_prev != NULL) begin next_we = 1; next_slot = r_prev; next_val = r_next; end
            if (r_next != NULL) begin prev_we = 1; prev_slot = r_next; prev_val = r_prev; end
            for (i = idx; i < llen[l] - 1; i = i + 1) lst[l*NSLOT + i] = lst[l*NSLOT + i + 1];
            llen[l] = llen[l] - 1;
            pool[pn] = s; pn = pn + 1;
        end
    endtask

    // PARTIAL(slot, q): read the node, write {same side, same price, new qty}
    task do_partial(input integer l, input integer idx);
        integer s;
        begin
            s = lst[l*NSLOT + idx];
            read_node(s);
            o_qty[s] = $random(seed);
            tick;
            data_we = 1; data_slot = s; data_side = r_side; data_price = r_price; data_qty = o_qty[s];
            n_partial = n_partial + 1;
        end
    endtask

    // walk list l both ways, compare with the model
    task walk(input integer l);
        integer i, cur, ep, en;
        begin
            // head -> tail via next
            cur = (llen[l] > 0) ? lst[l*NSLOT] : NULL;
            for (i = 0; i < llen[l] && cur != NULL; i = i + 1) begin
                if (cur !== lst[l*NSLOT + i]) fail("walk fwd: member", cur, lst[l*NSLOT + i]);
                read_node(cur);
                n_walk_nodes = n_walk_nodes + 1;
                ep = (i > 0) ? lst[l*NSLOT + i - 1] : NULL;
                en = (i < llen[l] - 1) ? lst[l*NSLOT + i + 1] : NULL;
                if (r_prev  !== ep)         fail("walk fwd: prev", r_prev, ep);
                if (r_next  !== en)         fail("walk fwd: next", r_next, en);
                if (r_side  !== o_side[cur])  fail("walk: side",  r_side,  o_side[cur]);
                if (r_price !== o_price[cur]) fail("walk: price", r_price, o_price[cur]);
                if (r_qty   !== o_qty[cur])   fail("walk: qty",   r_qty,   o_qty[cur]);
                cur = r_next;
            end
            if (i != llen[l]) fail("walk fwd: length", i, llen[l]);
            // tail -> head via prev
            cur = (llen[l] > 0) ? lst[l*NSLOT + llen[l] - 1] : NULL;
            for (i = llen[l] - 1; i >= 0 && cur != NULL; i = i - 1) begin
                if (cur !== lst[l*NSLOT + i]) fail("walk back: member", cur, lst[l*NSLOT + i]);
                read_node(cur);
                cur = r_prev;
            end
            if (i != -1) fail("walk back: length", llen[l] - 1 - i, llen[l]);
        end
    endtask

    task walk_all;
        integer l;
        begin
            for (l = 0; l < NLIST; l = l + 1) walk(l);
        end
    endtask

    // ---------------- stimulus ----------------
    integer i, l, r, s, sel;

    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("order_store_tb SLOT_W=%0d SEED=%0d", SLOT_W, seed);
        for (i = 0; i < NSLOT; i = i + 1) begin w_data[i] = 0; w_prev[i] = 0; w_next[i] = 0; end
        @(posedge clk);
        checking = 1;

        // ---- T1 rst clears rd_valid only ----
        tick; rst = 1; data_we = 1; data_slot = 3; data_qty = 32'h1234; rd_en = 1; rd_slot = 3;
        tick; rst = 1;
        tick; rd_en = 1; rd_slot = 3;     // after reset: the write made during rst must be there
        tick;
        tick;

        // ---- T2 port test (RDW "NEW" on every memory) ----
        for (i = 0; i < N_PORT; i = i + 1) begin
            tick;
            rd_en = chance(60);
            if (chance(40)) begin data_we = 1; if (chance(30)) data_slot = rd_slot; end
            if (chance(40)) begin prev_we = 1; if (chance(30)) prev_slot = rd_slot; end
            if (chance(40)) begin next_we = 1; if (chance(30)) next_slot = rd_slot; end
        end
        tick;

        // ---- list model init ----
        pn = 0;
        for (s = USABLE - 1; s >= 0; s = s - 1) begin pool[pn] = s; pn = pn + 1; end
        for (l = 0; l < NLIST; l = l + 1) llen[l] = 0;

        // ---- T3 directed on list 0 ----
        do_add(0); walk_all;                       // ADD to empty (t = NULL)
        do_add(0); do_add(0); walk_all;            // 3 nodes
        do_remove(0, 1); walk_all;                 // middle
        do_add(0); walk_all;
        do_remove(0, 0); walk_all;                 // head
        do_remove(0, llen[0] - 1); walk_all;       // tail
        do_remove(0, 0); walk_all;                 // only node
        if (llen[0] != 0) fail("T3 list 0 not empty", llen[0], 0);
        do_add(0); walk_all;                       // ADD to empty again (stale pointers in memory)

        // ---- T4 random list ops ----
        for (i = 0; i < N_LIST; i = i + 1) begin
            r = {$random(seed)} % 100;
            l = {$random(seed)} % NLIST;
            if ((r < 45 || live_n(0) == 0) && pn > 0 && live_n(0) < MAXLIVE) do_add(l);
            else begin
                // pick a non-empty list
                sel = 0;
                while (llen[l] == 0 && sel < NLIST) begin l = (l + 1) % NLIST; sel = sel + 1; end
                if (llen[l] > 0) begin
                    if (r < 85 || pn == 0 || live_n(0) >= MAXLIVE) do_remove(l, {$random(seed)} % llen[l]);
                    else do_partial(l, {$random(seed)} % llen[l]);
                end
            end
            walk_all;
        end
        tick;
        tick;
        checking = 0;

        $display("coverage: reads=%0d rdw_data=%0d rdw_prev=%0d rdw_next=%0d add_empty=%0d rm_head=%0d rm_mid=%0d rm_tail=%0d rm_only=%0d partial=%0d walked_nodes=%0d",
                 n_reads, n_rdw_data, n_rdw_prev, n_rdw_next, n_add_empty,
                 n_rm_head, n_rm_mid, n_rm_tail, n_rm_only, n_partial, n_walk_nodes);
        if (n_rdw_data == 0 || n_rdw_prev == 0 || n_rdw_next == 0 || n_add_empty == 0 ||
            n_rm_head == 0 || n_rm_mid == 0 || n_rm_tail == 0 || n_rm_only == 0 || n_partial == 0) begin
            $display("FAIL coverage: a corner case was never exercised");
            errors = errors + 1;
        end

        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #(10 * (N_PORT + N_LIST * (4 * MAXLIVE * 2 + 20) + 1000));
        $display("FAIL timeout");
        $finish;
    end
endmodule
