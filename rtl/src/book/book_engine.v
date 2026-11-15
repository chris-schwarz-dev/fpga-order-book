Step 1: file skeleton

Copy the header, localparams, the m_* latches and the order_map / free_list / order_store instances from docs/specs/book_engine.md §3, lines 61–181. Add one register the spec forgets: reg [SLOT_W-1:0] t_lat;.

The spec leaves the level_book instances as /* ... */. Here they are complete, matched to your level_book.v ports:
    // ---- level_book x2 ----
    reg               lb_valid;  reg lb_side;  reg [1:0] lb_op;
    reg  [31:0]       lb_price, lb_qty;   reg [SLOT_W-1:0] lb_slot, lb_prev, lb_next;
    wire b_resp_valid, b_hit, b_new, b_gone, b_miss, b_drop, b_reject, b_degraded;
    wire a_resp_valid, a_hit, a_new, a_gone, a_miss, a_drop, a_reject, a_degraded;
    wire [1:0] b_resp_op, a_resp_op;
    wire [SLOT_W-1:0] b_prev_tail, a_prev_tail;
    wire [CNT_W-1:0] b_cnt_drop, b_cnt_reject, b_cnt_miss, b_cnt_under;
    wire [CNT_W-1:0] a_cnt_drop, a_cnt_reject, a_cnt_miss, a_cnt_under;

    level_book #(.N(N), .SLOT_W(SLOT_W), .ASCENDING(0), .CNT_W(CNT_W)) u_bid (
        .clk(clk), .rst(rst), .op_valid(lb_valid && lb_side == 0), .op(lb_op),
        .op_price(lb_price), .op_qty(lb_qty), .op_slot(lb_slot), .op_prev(lb_prev), .op_next(lb_next),
        .resp_valid(b_resp_valid), .resp_op(b_resp_op), .resp_hit(b_hit), .resp_new(b_new),
        .resp_prev_tail(b_prev_tail), .resp_level_gone(b_gone), .resp_miss(b_miss),
        .resp_drop(b_drop), .resp_reject(b_reject),
        .best_vld(bid_vld), .best_agg(bid_agg), .best_price(bid_price), .levels(bid_levels),
        .cnt_drop(b_cnt_drop), .cnt_reject(b_cnt_reject), .cnt_miss(b_cnt_miss),
        .cnt_underflow(b_cnt_under), .degraded(b_degraded));

    level_book #(.N(N), .SLOT_W(SLOT_W), .ASCENDING(1), .CNT_W(CNT_W)) u_ask (
        .clk(clk), .rst(rst), .op_valid(lb_valid && lb_side == 1), .op(lb_op),
        .op_price(lb_price), .op_qty(lb_qty), .op_slot(lb_slot), .op_prev(lb_prev), .op_next(lb_next),
        .resp_valid(a_resp_valid), .resp_op(a_resp_op), .resp_hit(a_hit), .resp_new(a_new),
        .resp_prev_tail(a_prev_tail), .resp_level_gone(a_gone), .resp_miss(a_miss),
        .resp_drop(a_drop), .resp_reject(a_reject),
        .best_vld(ask_vld), .best_agg(ask_agg), .best_price(ask_price), .levels(ask_levels),
        .cnt_drop(a_cnt_drop), .cnt_reject(a_cnt_reject), .cnt_miss(a_cnt_miss),
        .cnt_underflow(a_cnt_under), .degraded(a_degraded));

    wire [SLOT_W-1:0] prev_tail = m_side ? a_prev_tail : b_prev_tail;   // valid in S_A_LVL
    assign ready    = map_ready;
    assign degraded = b_degraded | a_degraded;
(Your level_book already returns prev_tail = NULL on a reject or a new level, so a rejected ADD is never linked.)

Step 2: always @(*), the requests

Every request is a 1-cycle pulse. Defaults come first, then each state turns on only what it needs. Use = everywhere in this block.
always @(*) begin
    // ---- 2a. defaults: everything off, fields point at the latched message ----
    msg_pop = 0
    map_req_valid = 0;  map_req_op = M_LOOKUP;  map_req_ref = m_ref;  map_req_slot = m_slot
    fl_alloc = 0;  fl_free_valid = 0;  fl_free_slot = m_slot
    st_rd_en = 0;  st_rd_slot = map_resp_slot
    st_data_we = 0;  st_data_slot = m_slot;  st_data_side = m_side
                     st_data_price = m_price;  st_data_qty = m_shares
    st_prev_we = 0;  st_prev_slot = m_slot;  st_prev_val = NULL
    st_next_we = 0;  st_next_slot = m_slot;  st_next_val = NULL
    lb_valid = 0;  lb_side = m_side;  lb_op = L_ADD;  lb_price = m_price;  lb_qty = m_sh
                   lb_slot = m_slot;  lb_prev = NULL;  lb_next = NULL

    case (state)
    // ---- 2b. common ----
    S_IDLE:  msg_pop = ready && !msg_empty

    S_LOAD:  // msg_* is valid NOW, m_* is not latched yet -> use msg_* here!
        case (msg_kind)
        K_ADD:     if (msg_price != 0 && msg_shares != 0 && fl_alloc_ready)
                       map INSERT(ref = msg_ref, slot = fl_alloc_slot)    // NO fl_alloc
        K_EXEC, K_CANCEL, K_DELETE:
                   if (msg_kind == K_DELETE || msg_shares != 0)
                       map LOOKUP(ref = msg_ref)
        K_REPLACE: map LOOKUP(ref = msg_ref)                               // old ref
        endcase

    // ---- 2c. ADD path ----
    S_A_W1:  (nothing, the map is working)
    S_A_MAP: if (!map_resp_hit && !map_resp_full)
                 fl_alloc = !m_reuse                     // take the slot only now
                 lb_valid = 1; lb_op = L_ADD             // price/qty/slot = defaults (m_*)
             if (map_resp_full && m_reuse)
                 fl_free_valid = 1                       // U whose re-insert failed: return slot
    S_A_LVL: st_data_we = 1                              // {m_side, m_price, m_shares}
             st_prev_we = 1;  st_prev_val = prev_tail    // prev @ m_slot = old tail
             st_next_we = 1;  st_next_val = NULL         // next @ m_slot = end of list
    S_A_LINK: st_next_we = 1;  st_next_slot = t_lat;  st_next_val = m_slot  // old tail -> me

    // ---- 2d. E / C / X / D path ----
    S_R_W1:  (nothing)
    S_R_MAP: if (map_resp_hit)  st_rd_en = 1             // rd_slot = map_resp_slot (default)
    S_R_NODE:
        over    = (m_kind != K_DELETE) && (m_shares > st_rd_qty)
        full    = !over && (m_kind == K_DELETE || m_shares == st_rd_qty)
        partial = !over && !full
        if (full)    -> REMOVE_NODE (2f) + fl_free_valid = 1
        if (partial) st_data_we = 1;  st_data_side = st_rd_side
                     st_data_price = st_rd_price;  st_data_qty = st_rd_qty - m_shares
                     lb_valid = 1;  lb_op = L_REDUCE;  lb_side = st_rd_side
                     lb_price = st_rd_price;  lb_qty = m_shares

    // ---- 2e. U path ----
    S_U_W1:   map LOOKUP(ref = m_new_ref)                // 2nd lookup, map is pipelined
    S_U_MAP1: if (map_resp_hit)  st_rd_en = 1            // read the OLD node
    S_U_MAP2: // map_resp = answer for NEW ref, st_rd_* = OLD node
        if (!map_resp_hit && m_price != 0 && m_shares != 0)
            -> REMOVE_NODE (2f), but WITHOUT fl_free (the slot is reused)
    S_U_INS:  map INSERT(ref = m_new_ref, slot = m_slot)
    S_DONE:   (nothing)
    endcase
end
2f. REMOVE_NODE (written once in your head, used in two states; n = st_rd_*):
lb_valid = 1;  lb_op = L_REMOVE;  lb_side = n.side;  lb_price = n.price;  lb_qty = n.qty
lb_slot = m_slot;  lb_prev = n.prev;  lb_next = n.next
if (n.prev != NULL)  st_next_we = 1;  st_next_slot = n.prev;  st_next_val = n.next   // prev -> next
if (n.next != NULL)  st_prev_we = 1;  st_prev_slot = n.next;  st_prev_val = n.prev   //
map_req_valid = 1;  map_req_op = M_DELETE;  map_req_ref = m_ref      // answer ignored
over, full and partial need to be declared as reg at the top.

Step 3: always @(posedge clk), state and latches

Use <= everywhere.
always @(posedge clk) begin
    if (rst) begin
        state <= S_IDLE;  done_valid <= 0;  m_reuse <= 0;  max_cycles <= 0
        cnt_ok … cnt_no_slot <= 0          // all 9
    end else begin
        done_valid <= 0                                   // 1-cycle pulse
        if (state != S_IDLE)  m_cycles <= m_cycles + 1    // overwritten below where needed

        case (state)
        S_IDLE:  if (msg_pop)  m_cycles <= 0;  state <= S_LOAD

        S_LOAD:  m_kind <= msg_kind;  m_ref <= msg_ref;  m_new_ref <= msg_new_ref
                 m_side <= msg_side;  m_shares <= msg_shares;  m_price <= msg_price
                 m_ts_in <= msg_ts_in;  m_reuse <= 0
                 case (msg_kind)
                 K_ADD:  if (msg_price == 0 || msg_shares == 0)  m_result <= R_BAD_ADD;
                         else if (!fl_alloc_ready)               m_result <= R_NO_SLOT; state <= S_DONE
                         else  m_slot <= fl_alloc_slot;  state <= S_A_W1
                 K_EXEC, K_CANCEL, K_DELETE:
                         if (msg_kind != K_DELETE && msg_shares == 0)  m_result <= R_BAD
                         else  state <= S_R_W1
                 K_REPLACE: state <= S_U_W1
                 default:   state <= S_DONE                  // see question 6
                 endcase

        // ---- ADD ----
        S_A_W1:  state <= S_A_MAP
        S_A_MAP: if (map_resp_hit)        m_result <= R_DUP;      state <= S_DONE
                 else if (map_resp_full)  m_result <= R_MAP_FULL; state <= S_DONE
                 else                     state <= S_A_LVL
        S_A_LVL: t_lat <= prev_tail
                 if (prev_tail != NULL)   state <= S_A_LINK
                 else                     m_result <= R_OK; state <= S_DONE
        S_A_LINK: m_result <= R_OK;  state <= S_DONE

        // ---- E/C/X/D ----
        S_R_W1:  state <= S_R_MAP
        S_R_MAP: if (!map_resp_hit)  m_result <= R_UNKNOWN; state <= S_DONE
                 else                m_slot <= map_resp_slot; state <= S_R_NODE
        S_R_NODE: m_result <= over ? ((m_kind == K_EXEC) ? R_OVERFILL : R_OVERCANCEL) :
                  state <= S_DONE

        // ---- U ----
        S_U_W1:   state <= S_U_MAP1
        S_U_MAP1: if (!map_resp_hit)  m_result <= R_UNKNOWN; state <= S_DONE
                  else                m_slot <= map_resp_slot; state <= S_U_MAP2
        S_U_MAP2: if (map_resp_hit)                      m_result <= R_DUP;     state <= S_DONE
                  else if (m_price == 0 || m_shares == 0) m_result <= R_BAD_ADD; state <
                  else  m_side <= st_rd_side;  m_ref <= m_new_ref;  m_reuse <= 1
                        state <= S_U_INS
        S_U_INS:  state <= S_A_W1                         // then the ADD path

        // ---- finish ----
        S_DONE:  done_valid <= 1;  done_kind <= m_kind;  done_result <= m_result
                 done_ts_in <= m_ts_in;  done_ts_out <= ts_now;  done_cycles <= m_cycles
                 if (m_cycles > max_cycles)  max_cycles <= m_cycles
                 case (m_result)  R_OK: inc(cnt_ok)  R_UNKNOWN: inc(cnt_unknown)  … one per code
                 state <= S_IDLE
        endcase
    end
end
inc(c) = if (c != CNT_MAX) c <= c + 1, like in order_map.