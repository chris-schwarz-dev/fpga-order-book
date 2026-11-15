

`timescale 1ns/1ps

module free_list #(
    parameter SLOT_W = 10,
    parameter CNT_W = 16
)(
    input wire clk,
    input wire rst,
    input wire alloc,
    output wire alloc_ready,
    output wire [SLOT_W-1:0] alloc_slot,
    input wire free_valid,
    input wire [SLOT_W-1:0] free_slot,
    output wire [SLOT_W:0] free_count,
    output reg [CNT_W-1:0] cnt_empty,
    output reg [CNT_W-1:0] cnt_bad_free
);

    localparam [SLOT_W-1:0] NULL = {SLOT_W{1'b1}};
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};

    reg [SLOT_W:0] fresh;
    reg [SLOT_W-1:0] nxt_slot;
    reg nxt_vld;
    reg pending;

    wire take;
    wire need;
    wire fresh_left;
    wire fifo_rd;
    wire fifo_wr;
    wire fifo_full;
    wire fifo_empty;
    wire [SLOT_W-1:0] fifo_q;
    wire fifo_q_vld;
    wire [SLOT_W:0] fifo_count;

    sync_fifo #(.DATA_W(SLOT_W), .DEPTH(2**SLOT_W)) fifo (
        .clk(clk), .rst(rst),
        .wr_en(fifo_wr), .wr_data(free_slot),
        .rd_en(fifo_rd), .full(fifo_full),
        .rd_data(fifo_q), .rd_valid(fifo_q_vld),
        .empty(fifo_empty), .count(fifo_count)
    );

    assign take = alloc && nxt_vld;
    assign need = !nxt_vld || take;
    assign fresh_left = fresh < NULL;
    assign fifo_rd = need && !fresh_left && !fifo_empty && !pending;
    assign fifo_wr = free_valid && free_slot != NULL;
    assign alloc_ready = nxt_vld;
    assign alloc_slot = nxt_slot;
    assign free_count = (NULL - fresh) + fifo_count + nxt_vld + pending;

    always @(posedge clk) begin
    if (rst==1) begin
         fresh<=0;
         nxt_vld<=0;
         pending<=0;
         cnt_empty<=0;
         cnt_bad_free<=0;
    end
    else begin
        if (take== 1) begin
            nxt_vld <= 0;
        end
        if (need && fresh_left) begin
             nxt_slot <= fresh[SLOT_W-1:0];
             nxt_vld <= 1;
             fresh <= fresh+1;
        end
        else if  (fifo_rd == 1) begin
             pending <= 1;
        end
        if (fifo_q_vld==1) begin
            nxt_slot <= fifo_q;
            nxt_vld <= 1;
            pending <= 0;
        end
        if (alloc && !nxt_vld && cnt_empty != CNT_MAX) cnt_empty <= cnt_empty + 1;
        if (free_valid && free_slot == NULL && cnt_bad_free != CNT_MAX) cnt_bad_free <= cnt_bad_free + 1;
    end

    end

endmodule
