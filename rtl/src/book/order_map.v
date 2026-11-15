`timescale 1ns/1ps
module order_map #(
    parameter SLOT_W = 10,
    parameter B_W    = 9,
    parameter WAYS   = 4,
    parameter CNT_W  = 16
)(
    input  wire              clk,
    input  wire              rst,
    output reg               ready,
    input  wire              req_valid,
    input  wire [1:0]        req_op,
    input  wire [63:0]       req_ref,
    input  wire [SLOT_W-1:0] req_slot,
    output reg               resp_valid,
    output reg  [1:0]        resp_op,
    output reg  [63:0]       resp_ref,
    output reg               resp_hit,
    output reg  [SLOT_W-1:0] resp_slot,
    output reg               resp_full,
    output reg  [CNT_W-1:0]  cnt_full,
    output reg  [CNT_W-1:0]  cnt_dup,
    output reg  [CNT_W-1:0]  cnt_miss,
    output reg  [SLOT_W:0]   occupancy
);
    localparam [1:0] LOOKUP = 0, INSERT = 1, DELETE = 2;
    localparam E  = 1 + 64 + SLOT_W;       // one way: {valid, ref, slot}, valid is the MSB
    localparam BW = WAYS * E;
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    localparam NCH = (64 + B_W - 1) / B_W; // FIX: ceil(64/B_W) chunks, not 64/B_W (that drops the top bits)

    reg mem_we;
    reg [B_W-1:0] mem_wr_addr;
    reg [BW-1:0] mem_wr_data;
    wire mem_re;
    wire [B_W-1:0] mem_rd_addr;
    wire [BW-1:0] bucket;                  // driven by the BRAM, never assign it yourself
    bram_sdp #(.DATA_W(BW), .DEPTH(2**B_W), .RDW_MODE("NEW")) mem (
        .clk(clk), .rst(rst),
        .we(mem_we), .wr_addr(mem_wr_addr), .wr_data(mem_wr_data),
        .re(mem_re), .rd_addr(mem_rd_addr), .rd_data(bucket), .rd_valid());
    reg s1_valid;
    reg [1:0] s1_op;
    reg [63:0] s1_ref;
    reg [SLOT_W-1:0]  s1_slot;
    reg [B_W-1:0] s1_idx;
    reg clearing;
    reg [B_W-1:0] clr_addr;
    reg [WAYS-1:0]    v, hit;
    reg any_hit, any_free;
    reg [$clog2(WAYS)-1:0] hit_w, free_w;
    reg [BW-1:0] new_bucket;
    reg do_write;
    integer w;


    function [B_W-1:0] hash(input [63:0] r);
        reg [NCH*B_W-1:0] p;
        integer k;
        begin
            p = r;
            hash = 0;
            for (k = 0; k < NCH; k = k + 1)
                hash = hash ^ p[k*B_W +: B_W];
        end
    endfunction

    assign mem_re      = req_valid && ready;
    assign mem_rd_addr = hash(req_ref);


    always @(*) begin
        for (w = 0; w < WAYS; w = w + 1) begin
            v[w]   = bucket[w*E + E-1];
            hit[w] = v[w] && (bucket[w*E + SLOT_W +: 64] == s1_ref);   
        end
        any_hit  = |hit;                   
        any_free = ~&v;                    
        hit_w  = 0;
        free_w = 0;
        for (w = WAYS-1; w >= 0; w = w - 1) begin
            if (hit[w])  hit_w  = w;
            if (!v[w])   free_w = w;
        end

        new_bucket = bucket;
        do_write   = 0;
        case (s1_op)                      
            LOOKUP: begin
            end
            INSERT: begin
                if (any_hit) begin         
                end
                else if (!any_free) begin  
                end
                else begin
                    
                    new_bucket[free_w*E +: E] = {1'b1, s1_ref, s1_slot};
                    do_write = 1;
                end
            end
            DELETE: begin
                if (any_hit) begin
                    new_bucket[hit_w*E + E-1] = 1'b0;
                    do_write = 1;
                end
            end
            default: begin
            end
        endcase

        if (clearing) begin
            mem_we      = 1;
            mem_wr_addr = clr_addr;
            mem_wr_data = 0;
        end
        else begin
            mem_we      = s1_valid && do_write;
            mem_wr_addr = s1_idx;
            mem_wr_data = new_bucket;
        end

    end

    always @(posedge clk) begin
    if (rst) begin
        
        clearing <= 1;  
        clr_addr <= 0;  
        ready <= 0;
        s1_valid <= 0;  
        resp_valid <= 0;  
        resp_hit <= 0;  
        resp_full <= 0;
        cnt_full <= 0;  
        cnt_dup <= 0;  
        cnt_miss <= 0;  
        occupancy <= 0;                     // FIX: missing ';'
    end
    else begin
        // FIX: Verilog 'if' needs (cond) and begin/end, not 'if cond:' + indentation.
        //      Without begin/end only the first statement would be inside the if.
        if (clearing) begin
            clr_addr <= clr_addr + 1;
            if (clr_addr == 2**B_W - 1) begin
                  clearing <= 0;
                  ready <= 1;
            end
        end


        s1_valid <= req_valid && ready;
        s1_op <= req_op;  
        s1_ref <= req_ref;  
        s1_slot <= req_slot;
        s1_idx <= mem_rd_addr;                 
        resp_valid <= s1_valid;
        resp_op <= s1_op;  
        resp_ref <= s1_ref;
        resp_hit  <= any_hit;
        resp_full <= (s1_op == INSERT) && !any_hit && !any_free;
        resp_slot <= (s1_op == INSERT) ? s1_slot : bucket[hit_w*E +: SLOT_W];
        
        // FIX: pseudocode lines translated. inc(c) = saturating: only add 1 if c != CNT_MAX.
        if (s1_valid) begin
            if (s1_op == INSERT && any_hit && cnt_dup != CNT_MAX)
                cnt_dup <= cnt_dup + 1;
            if (s1_op == INSERT && !any_hit && !any_free && cnt_full != CNT_MAX)
                cnt_full <= cnt_full + 1;
            if ((s1_op == LOOKUP || s1_op == DELETE) && !any_hit && cnt_miss != CNT_MAX)
                cnt_miss <= cnt_miss + 1;
            if (s1_op == INSERT && do_write)
                occupancy <= occupancy + 1;
            if (s1_op == DELETE && do_write)
                occupancy <= occupancy - 1;
        end
    end                                     // FIX: closes 'else' (the begin/end pairs were one short)
    end
endmodule
