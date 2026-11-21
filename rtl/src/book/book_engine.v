`timescale 1ns/1ps
module book_engine #(
    parameter SLOT_W = 10,
    parameter N      = 16,          // levels per side
    parameter B_W    = 9,           // order_map buckets = 2**B_W
    parameter WAYS   = 4,
    parameter TS_W   = 32,
    parameter CNT_W  = 16
)(
    input  wire              clk,
    input  wire              rst,
    input  wire [TS_W-1:0]   ts_now,

    // ---- from msg_fifo (sync_fifo pop interface, fields unpacked in core_top) ----
    input  wire              msg_empty,
    output reg               msg_pop,
    input  wire              msg_valid,       // = msg_fifo.rd_valid, 1 cycle after msg_pop
    input  wire [2:0]        msg_kind,        // K_ADD 0, K_EXEC 1, K_CANCEL 2, K_DELETE 3, K_REPLACE 4
    input  wire [63:0]       msg_ref,         // U: old ref
    input  wire [63:0]       msg_new_ref,
    input  wire              msg_side,        // 0 = B, 1 = S (A/F only)
    input  wire [31:0]       msg_shares,
    input  wire [31:0]       msg_price,
    input  wire [TS_W-1:0]   msg_ts_in,

    // ---- one record per finished message ----
    output reg               done_valid,
    output reg  [2:0]        done_kind,
    output reg  [3:0]        done_result,
    output reg  [TS_W-1:0]   done_ts_in,
    output reg  [TS_W-1:0]   done_ts_out,     // ts_now in S_DONE
    output reg  [4:0]        done_cycles,     // cycles from S_LOAD to S_DONE (measured cost per op)

    // ---- book state (for core_top, dump, TB) ----
    output wire              bid_vld,
    output wire [31:0]       bid_price,
    output wire [32+SLOT_W-1:0] bid_agg,
    output wire              ask_vld,
    output wire [31:0]       ask_price,
    output wire [32+SLOT_W-1:0] ask_agg,
    output wire [N*(4*SLOT_W+66)-1:0] bid_levels,  // level_book.levels, entry = {vld, price, agg, head, tail, cnt}
    output wire [N*(4*SLOT_W+66)-1:0] ask_levels,
    output wire              ready,           // order_map finished its clear walk
    output wire              degraded,        // either level_book dropped a level

    // ---- counters (saturating) ----
    output reg  [CNT_W-1:0]  cnt_ok,
    output reg  [CNT_W-1:0]  cnt_unknown,
    output reg  [CNT_W-1:0]  cnt_dup,
    output reg  [CNT_W-1:0]  cnt_bad_add,
    output reg  [CNT_W-1:0]  cnt_bad_qty,
    output reg  [CNT_W-1:0]  cnt_overfill,
    output reg  [CNT_W-1:0]  cnt_overcancel,
    output reg  [CNT_W-1:0]  cnt_map_full,
    output reg  [CNT_W-1:0]  cnt_no_slot,
    output reg  [4:0]        max_cycles       // worst done_cycles seen
);

    localparam [2:0] K_ADD = 0, K_EXEC = 1, K_CANCEL = 2, K_DELETE = 3, K_REPLACE = 4;
    localparam [3:0] R_OK = 0, R_UNKNOWN = 1, R_DUP = 2, R_BAD_ADD = 3, R_BAD_QTY = 4,
                     R_OVERFILL = 5, R_OVERCANCEL = 6, R_MAP_FULL = 7, R_NO_SLOT = 8;
    localparam [1:0] M_LOOKUP = 0, M_INSERT = 1, M_DELETE = 2;          // order_map ops
    localparam [1:0] L_ADD = 0, L_REDUCE = 1, L_REMOVE = 2;             // level_book ops
    localparam [SLOT_W-1:0] NULL = {SLOT_W{1'b1}};
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};

    localparam [3:0] S_IDLE = 0, S_LOAD = 1,
                     S_A_W1 = 2, S_A_MAP = 3, S_A_LVL = 4, S_A_LINK = 5,
                     S_R_W1 = 6, S_R_MAP = 7, S_R_NODE = 8,
                     S_U_W1 = 9, S_U_MAP1 = 10, S_U_MAP2 = 11, S_U_INS = 12,
                     S_DONE = 13;

    reg [3:0] state;

    // latched message
    reg [2:0]  m_kind;   reg [63:0] m_ref, m_new_ref;   reg m_side;
    reg [31:0] m_shares, m_price;   reg [TS_W-1:0] m_ts_in;
    reg [SLOT_W-1:0] m_slot;        // slot of the order being worked on
    reg        m_reuse;             // U: the new order reuses the old order's slot (no alloc)
    reg [3:0]  m_result;
    reg [4:0]  m_cycles;
    reg [SLOT_W-1:0] t_lat;         // was used but never declared (old tail, latched in S_A_LVL)
    reg        over, full, partial; // S_R_NODE decode, set in always @(*), read in the clocked block
    reg        do_remove;           // REMOVE_NODE requested (S_R_NODE full / S_U_MAP2), see end of always @(*)

    // ---- order_map ----
    reg               map_req_valid;   reg [1:0] map_req_op;
    reg  [63:0]       map_req_ref;     reg [SLOT_W-1:0] map_req_slot;
    wire              map_ready, map_resp_valid, map_resp_hit, map_resp_full;
    wire [1:0]        map_resp_op;     wire [63:0] map_resp_ref;  wire [SLOT_W-1:0] map_resp_slot;
    wire [CNT_W-1:0]  map_cnt_full, map_cnt_dup, map_cnt_miss;  wire [SLOT_W:0] map_occupancy;
    order_map #(.SLOT_W(SLOT_W), .B_W(B_W), .WAYS(WAYS), .CNT_W(CNT_W)) u_map (
        .clk(clk), .rst(rst), .ready(map_ready),
        .req_valid(map_req_valid), .req_op(map_req_op), .req_ref(map_req_ref), .req_slot(map_req_slot),
        .resp_valid(map_resp_valid), .resp_op(map_resp_op), .resp_ref(map_resp_ref),
        .resp_hit(map_resp_hit), .resp_slot(map_resp_slot), .resp_full(map_resp_full),
        .cnt_full(map_cnt_full), .cnt_dup(map_cnt_dup), .cnt_miss(map_cnt_miss), .occupancy(map_occupancy));

    // ---- free_list ----
    reg               fl_alloc, fl_free_valid;   reg [SLOT_W-1:0] fl_free_slot;
    wire              fl_alloc_ready;  wire [SLOT_W-1:0] fl_alloc_slot;  wire [SLOT_W:0] fl_free_count;
    wire [CNT_W-1:0]  fl_cnt_empty, fl_cnt_bad_free;
    free_list #(.SLOT_W(SLOT_W), .CNT_W(CNT_W)) u_free (
        .clk(clk), .rst(rst), .alloc(fl_alloc), .alloc_ready(fl_alloc_ready), .alloc_slot(fl_alloc_slot),
        .free_valid(fl_free_valid), .free_slot(fl_free_slot), .free_count(fl_free_count),
        .cnt_empty(fl_cnt_empty), .cnt_bad_free(fl_cnt_bad_free));

    // ---- order_store ----
    reg               st_rd_en;        reg [SLOT_W-1:0] st_rd_slot;
    wire              st_rd_valid, st_rd_side;  wire [31:0] st_rd_price, st_rd_qty;
    wire [SLOT_W-1:0] st_rd_prev, st_rd_next;
    reg               st_data_we;      reg [SLOT_W-1:0] st_data_slot;  reg st_data_side;
    reg  [31:0]       st_data_price, st_data_qty;
    reg               st_prev_we;      reg [SLOT_W-1:0] st_prev_slot, st_prev_val;
    reg               st_next_we;      reg [SLOT_W-1:0] st_next_slot, st_next_val;
    order_store #(.SLOT_W(SLOT_W)) u_store (
        .clk(clk), .rst(rst),
        .rd_en(st_rd_en), .rd_slot(st_rd_slot), .rd_valid(st_rd_valid), .rd_side(st_rd_side),
        .rd_price(st_rd_price), .rd_qty(st_rd_qty), .rd_prev(st_rd_prev), .rd_next(st_rd_next),
        .data_we(st_data_we), .data_slot(st_data_slot), .data_side(st_data_side),
        .data_price(st_data_price), .data_qty(st_data_qty),
        .prev_we(st_prev_we), .prev_slot(st_prev_slot), .prev_val(st_prev_val),
        .next_we(st_next_we), .next_slot(st_next_slot), .next_val(st_next_val));

    // ---- level_book x2: one shared request bus, op_valid steered by side ----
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
    wire              lvl_reject = m_side ? a_reject : b_reject;        // valid in S_A_LVL

    // level_book rejects an ADD whose price ranks below all N levels of a full side. Such an order is still
    // stored and mapped (so E/C/X/D/U find it and free its slot) but no level counts it. `tracked` remembers
    // that per slot: a later REDUCE/REMOVE for an untracked order must not reach level_book, or it would
    // subtract from whatever level has been created at the same price since.
    // A reject also sets `degraded`: from then on a level that comes into the top N later can miss the
    // rejected orders' quantity (the same top-N limit as a dropped level).
    // The bit is read into a register one state early (S_R_MAP / S_U_MAP1, when m_slot is loaded), so it is a
    // plain flop on the path that enables the level registers.
    reg tracked_mem [0:(1<<SLOT_W)-1];                  // written in S_A_LVL
    reg node_tracked;                                   // valid in S_R_NODE / S_U_MAP2
    reg rej_seen;

    assign ready    = map_ready;
    assign degraded = b_degraded | a_degraded | rej_seen;



always @(*) begin

    msg_pop = 0;
    map_req_valid = 0;  
    map_req_op = M_LOOKUP;  
    map_req_ref = m_ref;  
    map_req_slot = m_slot;
    fl_alloc = 0;  
    fl_free_valid = 0;  
    fl_free_slot = m_slot;
    st_rd_en = 0;  
    st_rd_slot = map_resp_slot;
    st_data_we = 0;  
    st_data_slot = m_slot;  
    st_data_side = m_side;
    st_data_price = m_price;  
    st_data_qty = m_shares;
    st_prev_we = 0;  
    st_prev_slot = m_slot;  
    st_prev_val = NULL;
    st_next_we = 0;  
    st_next_slot = m_slot;  
    st_next_val = NULL;
    lb_valid = 0;  
    lb_side = m_side;  
    lb_op = L_ADD;  
    lb_price = m_price;  
    lb_qty = m_shares;
    lb_slot = m_slot;  
    lb_prev = NULL;  
    lb_next = NULL;
    over = 0;
    full = 0;
    partial = 0;
    do_remove = 0;

    case (state)

        S_IDLE:  
            msg_pop = ready && !msg_empty;

        S_LOAD:  
            case (msg_kind)
            K_ADD:     
                if (msg_price != 0 && msg_shares != 0 && fl_alloc_ready) begin
                    map_req_valid = 1;
                    map_req_op = M_INSERT;
                    map_req_ref = msg_ref;
                    map_req_slot = fl_alloc_slot;
                end
            K_EXEC, K_CANCEL, K_DELETE:
                    if (msg_kind == K_DELETE || msg_shares != 0) begin
                        map_req_valid = 1;
                        map_req_op = M_LOOKUP;
                        map_req_ref = msg_ref;
                    end
            K_REPLACE: begin
                map_req_valid = 1;
                map_req_op = M_LOOKUP;
                map_req_ref = msg_ref;
            end
            default: ;                           
            endcase

    
        S_A_W1: ;
        
        S_A_MAP: begin
            if (!map_resp_hit && !map_resp_full) begin
                fl_alloc = !m_reuse;                     
                lb_valid = 1; 
                lb_op = L_ADD;
            end            
            if (map_resp_full && m_reuse) begin
                fl_free_valid = 1;
            end                      
        end
        S_A_LVL: begin
        st_data_we = 1;                          
            st_prev_we = 1;  
            st_prev_val = prev_tail;    
            st_next_we = 1;  
            st_next_val = NULL;         
        end
        S_A_LINK: begin
            st_next_we = 1;  
            st_next_slot = t_lat;  
            st_next_val = m_slot;
        end


        S_R_W1: ;
        S_R_MAP: 
            if (map_resp_hit)  begin 
                st_rd_en = 1;
            end
        S_R_NODE: begin
            over    = (m_kind != K_DELETE) && (m_shares > st_rd_qty);
            full    = !over && (m_kind == K_DELETE || m_shares == st_rd_qty);
            partial = !over && !full;
            if (full)   begin
                do_remove = 1;
                fl_free_valid = 1;
            end
            if (partial)begin 
                st_data_we = 1;  
                st_data_side = st_rd_side;
                st_data_price = st_rd_price;  
                st_data_qty = st_rd_qty - m_shares;
                lb_valid = node_tracked;
                lb_op = L_REDUCE;  
                lb_side = st_rd_side;
                lb_price = st_rd_price;  
                lb_qty = m_shares;
            end
        end

        S_U_W1: begin
            map_req_valid = 1;
            map_req_op = M_LOOKUP;
            map_req_ref = m_new_ref;
        end
        S_U_MAP1: 
            if (map_resp_hit)  begin
                st_rd_en = 1;
            end           
        S_U_MAP2: 
            if (!map_resp_hit && m_price != 0 && m_shares != 0) begin
            do_remove = 1;              // but WITHOUT fl_free (the slot is reused)
            end
        S_U_INS: begin
            map_req_valid = 1;
            map_req_op = M_INSERT;
            map_req_ref = m_new_ref;
            map_req_slot = m_slot;
        end
        S_DONE: ;
        default: ;
    endcase

// REMOVE_NODE (2f): node n = st_rd_* (valid in S_R_NODE / S_U_MAP2).
// was a task called from this block. @(*) is NOT sensitive to signals read only inside a task
//      body, so when st_rd_prev/st_rd_next changed the block did not re-run and drove the PREVIOUS
//      read's pointers (sim only: synthesis builds the right logic -> sim/synth mismatch).
//      Same "unlink logic exists once" property, written inline behind a flag.
if (do_remove) begin
    lb_valid = node_tracked;                 // an order level_book never counted is not removed from it
    lb_op = L_REMOVE;  
    lb_side = st_rd_side;  
    lb_price = st_rd_price;  
    lb_qty = st_rd_qty;
    lb_slot = m_slot;  
    lb_prev = st_rd_prev;  
    lb_next = st_rd_next;
    if (st_rd_prev != NULL) begin
         st_next_we = 1;  
         st_next_slot = st_rd_prev;  
         st_next_val = st_rd_next;
    end
    if (st_rd_next != NULL)  begin 
        st_prev_we = 1;  
        st_prev_slot = st_rd_next;  
        st_prev_val = st_rd_prev;
    end
    map_req_valid = 1;  
    map_req_op = M_DELETE;  
    map_req_ref = m_ref;
end
    end



always @(posedge clk) begin
    if (rst) begin
        state <= S_IDLE;  
        done_valid <= 0;  
        m_reuse <= 0;  
        rej_seen <= 0;
        max_cycles <= 0;
        cnt_ok <= 0;
        cnt_unknown <= 0;
        cnt_dup <= 0;
        cnt_bad_add <= 0;
        cnt_bad_qty <= 0;
        cnt_overfill <= 0;
        cnt_overcancel <= 0;
        cnt_map_full <= 0;
        cnt_no_slot <= 0;
    end else begin
        done_valid <= 0;                                   
        if (state != S_IDLE) begin
             m_cycles <= m_cycles + 1;
        end    

        case (state)
            S_IDLE:  
                if (msg_pop)  begin
                    m_cycles <= 0;  
                    state <= S_LOAD;
                end

            S_LOAD: begin
                m_kind <= msg_kind;
                m_ref <= msg_ref;  
                m_new_ref <= msg_new_ref;
                m_side <= msg_side;  
                m_shares <= msg_shares;  
                m_price <= msg_price;
                m_ts_in <= msg_ts_in;  
                m_reuse <= 0;
                case (msg_kind)
                    K_ADD:  
                        if (msg_price == 0 || msg_shares == 0) begin
                            m_result <= R_BAD_ADD;
                            state <= S_DONE;
                        end
                        else if (!fl_alloc_ready)   begin       
                            m_result <= R_NO_SLOT; 
                            state <= S_DONE;
                        end
                        else begin 
                            m_slot <= fl_alloc_slot;  
                            state <= S_A_W1;
                        end
                    K_EXEC, K_CANCEL, K_DELETE:
                            if (msg_kind != K_DELETE && msg_shares == 0) begin
                                 m_result <= R_BAD_QTY;
                                 state <= S_DONE;
                            end
                            else  begin
                                state <= S_R_W1;
                            end
                    K_REPLACE: state <= S_U_W1;
                    default:
                        state <= S_DONE;
                endcase
            end


            S_A_W1:  state <= S_A_MAP;
            S_A_MAP: if (map_resp_hit)       begin m_result <= R_DUP;      state <= S_DONE;  end
                    else if (map_resp_full)  begin m_result <= R_MAP_FULL; state <= S_DONE;  end
                    else                     state <= S_A_LVL;
            S_A_LVL: begin t_lat <= prev_tail;
                    tracked_mem[m_slot] <= !lvl_reject;
                    if (lvl_reject) rej_seen <= 1;
                    if (prev_tail != NULL)   state <= S_A_LINK;
                    else                     begin m_result <= R_OK; state <= S_DONE; end
                    end
            S_A_LINK: begin m_result <= R_OK;  state <= S_DONE; end

            S_R_W1:  state <= S_R_MAP;
            S_R_MAP: if (!map_resp_hit) begin m_result <= R_UNKNOWN; state <= S_DONE; end
                    else               begin m_slot <= map_resp_slot; node_tracked <= tracked_mem[map_resp_slot]; state <= S_R_NODE; end
            S_R_NODE: begin m_result <= over ? ((m_kind == K_EXEC) ? R_OVERFILL : R_OVERCANCEL) : R_OK;
                    state <= S_DONE;
                    end

            S_U_W1:   state <= S_U_MAP1;
            S_U_MAP1: if (!map_resp_hit) begin m_result <= R_UNKNOWN; state <= S_DONE; end
                    else               begin m_slot <= map_resp_slot; node_tracked <= tracked_mem[map_resp_slot]; state <= S_U_MAP2; end
            S_U_MAP2: if (map_resp_hit)                     begin m_result <= R_DUP;     state <= S_DONE; end
                    else if (m_price == 0 || m_shares == 0) begin m_result <= R_BAD_ADD; state <= S_DONE; end
                    else begin m_side <= st_rd_side;  m_ref <= m_new_ref;  m_reuse <= 1;
                            state <= S_U_INS;
                    end
            S_U_INS:  state <= S_A_W1;                        // then the ADD path

            S_DONE:  begin done_valid <= 1;  done_kind <= m_kind;  done_result <= m_result;
                    done_ts_in <= m_ts_in;  done_ts_out <= ts_now;  done_cycles <= m_cycles;
                    if (m_cycles > max_cycles)  max_cycles <= m_cycles;
                    // inc(c) = saturating: only add 1 if c != CNT_MAX
                    case (m_result)
                        R_OK:         if (cnt_ok         != CNT_MAX) cnt_ok         <= cnt_ok + 1;
                        R_UNKNOWN:    if (cnt_unknown    != CNT_MAX) cnt_unknown    <= cnt_unknown + 1;
                        R_DUP:        if (cnt_dup        != CNT_MAX) cnt_dup        <= cnt_dup + 1;
                        R_BAD_ADD:    if (cnt_bad_add    != CNT_MAX) cnt_bad_add    <= cnt_bad_add + 1;
                        R_BAD_QTY:    if (cnt_bad_qty    != CNT_MAX) cnt_bad_qty    <= cnt_bad_qty + 1;
                        R_OVERFILL:   if (cnt_overfill   != CNT_MAX) cnt_overfill   <= cnt_overfill + 1;
                        R_OVERCANCEL: if (cnt_overcancel != CNT_MAX) cnt_overcancel <= cnt_overcancel + 1;
                        R_MAP_FULL:   if (cnt_map_full   != CNT_MAX) cnt_map_full   <= cnt_map_full + 1;
                        R_NO_SLOT:    if (cnt_no_slot    != CNT_MAX) cnt_no_slot    <= cnt_no_slot + 1;
                        default: ;
                    endcase
                    state <= S_IDLE;
                    end
            default: state <= S_IDLE;
        endcase
    end
end
endmodule