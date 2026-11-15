

`timescale 1ns/1ps

module level_book #(
    parameter N=16,
    SLOT_W = 10,
    ASCENDING = 0,
    CNT_W=16
)(
    input wire clk,
    input wire rst,
    input wire op_valid,
    input wire [1:0] op,
    input wire [31:0] op_price,
    input wire [31:0] op_qty,
    input wire [SLOT_W-1:0] op_slot,
    input wire [SLOT_W-1:0] op_prev,
    input wire [SLOT_W-1:0] op_next,

    output reg resp_valid,
    output reg [1:0] resp_op,
    output reg resp_hit,
    output reg resp_new,
    output reg [SLOT_W-1:0] resp_prev_tail,
    output reg resp_level_gone,
    output reg resp_miss,
    output reg resp_drop,
    output reg resp_reject,
    output wire best_vld,
    output wire [32+SLOT_W-1:0] best_agg,           // AGG_W bits
    output wire [31:0] best_price,
    output wire [N*(1+32+(32+SLOT_W)+SLOT_W+SLOT_W+(SLOT_W+1))-1:0] levels,   // N * E_W, entry k = {vld, price, agg, head, tail, cnt}
    output reg [CNT_W-1:0] cnt_drop,
    output reg [CNT_W-1:0] cnt_reject,
    output reg [CNT_W-1:0] cnt_miss,
    output reg [CNT_W-1:0] cnt_underflow,
    output reg degraded
);

    localparam [1:0] ADD = 0, REDUCE = 1, REMOVE = 2;
    localparam AGG_W = 32 + SLOT_W;
    localparam E_W = 1 + 32 + AGG_W + SLOT_W + SLOT_W + (SLOT_W+1);
    localparam K_W = $clog2(N+1);                   // holds 0..N (pos can be N)
    localparam [SLOT_W-1:0] NULL = {SLOT_W{1'b1}};
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};

    reg [N-1:0] vld;
    reg [31:0] price [0:N-1];
    reg [AGG_W-1:0] agg [0:N-1];
    reg [SLOT_W-1:0] head [0:N-1];
    reg [SLOT_W-1:0] tail [0:N-1];
    reg [SLOT_W:0] cnt [0:N-1];

    reg [N-1:0] eq;
    reg [N-1:0] better;
    reg hit;
    reg [K_W-1:0] hit_k;
    reg [K_W-1:0] pos;
    reg full;

    reg [AGG_W-1:0] h_agg_sub;      // agg of the hit level after "-= qty", clamped at 0
    reg underflow;
    reg do_hit_upd;                 // write the updated hit entry in place (no shift)
    reg do_insert;
    reg do_remove_lvl;
    reg drop;
    reg reject;
    reg miss;
    reg [AGG_W-1:0] upd_agg;
    reg [SLOT_W-1:0] upd_head;
    reg [SLOT_W-1:0] upd_tail;
    reg [SLOT_W:0] upd_cnt;

    integer k;  // loop variable for the always @(*) block
    integer j;  // loop variable for the always @(posedge clk) block

    function [K_W-1:0] popcount(input [N-1:0] v);
        integer b;
        begin
            popcount = 0;
            for (b = 0; b < N; b = b + 1) popcount = popcount + v[b];
        end
    endfunction

    always @(*) begin
    for (k = 0; k < N; k = k + 1) begin
    eq[k] = vld[k] && price[k] == op_price;
    better[k] = vld[k] && (ASCENDING ? price[k] < op_price : price[k] > op_price);
    end

    hit = |eq;
    hit_k = 0;
    for (k = N-1; k >= 0; k = k - 1) if (eq[k]) hit_k = k;
    pos = popcount(better);
    full = vld[N-1];


    h_agg_sub = (op_qty > agg[hit_k]) ? {AGG_W{1'b0}} : agg[hit_k] - op_qty;
    underflow = 0;
    do_hit_upd = 0;
    do_insert = 0;
    do_remove_lvl = 0;
    drop = 0;
    reject = 0;
    miss = 0;
    upd_agg = agg[hit_k];
    upd_head = head[hit_k];
    upd_tail = tail[hit_k];
    upd_cnt = cnt[hit_k];

    case (op)
    ADD: begin
    if (hit) begin                     // ADD,  hit:  e[hit_k].agg += qty; .cnt += 1; .tail = slot        resp_prev_tail = old tail
        do_hit_upd = 1;
        upd_agg = agg[hit_k] + op_qty;
        upd_cnt = cnt[hit_k] + 1;
        upd_tail = op_slot;
    end
    else begin                         // ADD, !hit:
        if (full && pos == N)          // full and pos == N -> reject (worse than all N levels), nothing changes
            reject = 1;
        else begin                     // else insert at pos:  k < pos keep | k == pos {1, price, qty, slot, slot, 1} | k > pos take e[k-1]
            do_insert = 1;
            drop = full;               // if full: old e[N-1] falls off -> resp_drop, cnt_drop++, degraded <= 1
        end
    end
    end
    REDUCE: begin
    if (hit) begin                     // REDUCE, hit: e[hit_k].agg -= qty   (qty > agg: clamp to 0, cnt_underflow++)
        do_hit_upd = 1;
        upd_agg = h_agg_sub;
        underflow = op_qty > agg[hit_k];
    end
    else miss = 1;
    end
    REMOVE: begin
    if (hit) begin                     // REMOVE, hit:
        upd_agg = h_agg_sub;          // agg -= qty (clamped);
        underflow = op_qty > agg[hit_k];
        upd_cnt = cnt[hit_k] - 1;     // cnt -= 1;
        if (op_slot == head[hit_k]) begin
             upd_head = op_next;
        end

        if (op_slot == tail[hit_k]) begin
            upd_tail = op_prev;
        end

        if (upd_cnt == 0) begin

             do_remove_lvl = 1;       // k < hit_k keep | k >= hit_k take e[k+1];

        end
        else do_hit_upd = 1;
    end
    else miss = 1;                     // REDUCE/REMOVE, !hit: resp_miss, cnt_miss++, nothing changes
    end
    default: ;                         // op 3 is unused: nothing happens
    endcase
    end


    always @(posedge clk) begin
    resp_valid <= 0;
    if (rst==1) begin
        vld <= 0;
        cnt_drop <= 0;
        cnt_reject <= 0;
        cnt_miss <= 0;
        cnt_underflow <= 0;
        degraded <= 0;
        resp_op <= 0; resp_hit <= 0; resp_new <= 0; resp_prev_tail <= NULL;
        resp_level_gone <= 0; resp_miss <= 0; resp_drop <= 0; resp_reject <= 0;
    end
    else if (op_valid==1) begin
        for (j = 0; j < N; j = j + 1) begin
            if (do_insert) begin
                if (j == pos) begin
                    vld[j] <= 1; price[j] <= op_price; agg[j] <= op_qty;
                    head[j] <= op_slot; tail[j] <= op_slot; cnt[j] <= 1;
                end
                else if (j > pos) begin
                    vld[j] <= vld[(j==0) ? 0 : j-1]; price[j] <= price[(j==0) ? 0 : j-1]; agg[j] <= agg[(j==0) ? 0 : j-1];
                    head[j] <= head[(j==0) ? 0 : j-1]; tail[j] <= tail[(j==0) ? 0 : j-1]; cnt[j] <= cnt[(j==0) ? 0 : j-1];
                end
            end
            else if (do_remove_lvl) begin
                if (j >= hit_k) begin
                    if (j == N-1) vld[j] <= 0;
                    else begin
                        vld[j] <= vld[(j==N-1) ? j : j+1]; price[j] <= price[(j==N-1) ? j : j+1]; agg[j] <= agg[(j==N-1) ? j : j+1];
                        head[j] <= head[(j==N-1) ? j : j+1]; tail[j] <= tail[(j==N-1) ? j : j+1]; cnt[j] <= cnt[(j==N-1) ? j : j+1];
                    end
                end
            end
            else if (do_hit_upd && j == hit_k) begin
                agg[j] <= upd_agg; head[j] <= upd_head; tail[j] <= upd_tail; cnt[j] <= upd_cnt;
            end
        end

        resp_valid <= 1;
        resp_op <= op;
        resp_hit <= hit;
        resp_new <= do_insert;
        resp_prev_tail <= hit ? tail[hit_k] : NULL;
        resp_level_gone <= do_remove_lvl;
        resp_miss <= miss;
        resp_drop <= drop;
        resp_reject <= reject;
        if (drop) begin
            degraded <= 1;
            if (cnt_drop != CNT_MAX) cnt_drop <= cnt_drop + 1;
        end
        if (reject && cnt_reject != CNT_MAX) cnt_reject <= cnt_reject + 1;
        if (miss && cnt_miss != CNT_MAX) cnt_miss <= cnt_miss + 1;
        if (underflow && cnt_underflow != CNT_MAX) cnt_underflow <= cnt_underflow + 1;
    end
    end

    assign best_vld = vld[0];
    assign best_price = price[0];
    assign best_agg = agg[0];

    genvar g;
    generate for (g = 0; g < N; g = g + 1) begin : g_levels
        assign levels[g*E_W +: E_W] = {vld[g], price[g], agg[g], head[g], tail[g], cnt[g]};
    end
    endgenerate










endmodule













