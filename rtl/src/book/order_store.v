
`timescale 1ns/1ps

module order_store #(
    parameter SLOT_W = 10
)(
    input wire clk,
    input wire rst,

    input wire rd_en,
    input wire [SLOT_W-1:0] rd_slot,
    output wire rd_valid,
    output wire rd_side,
    output wire [31:0] rd_price,
    output wire [31:0] rd_qty,
    output wire [SLOT_W-1:0] rd_prev,
    output wire [SLOT_W-1:0] rd_next,

    input wire data_we,
    input wire [SLOT_W-1:0] data_slot,
    input wire data_side,
    input wire [31:0] data_price,
    input wire [31:0] data_qty,

    input wire prev_we,
    input wire [SLOT_W-1:0] prev_slot,
    input wire [SLOT_W-1:0] prev_val,

    input wire next_we,
    input wire [SLOT_W-1:0] next_slot,
    input wire [SLOT_W-1:0] next_val
);

    wire [64:0] data_q;

    // data_mem[slot] = {side, price, qty}   prev_mem[slot] = prev   next_mem[slot] = next
    // read: all three at rd_slot -> whole node 1 cycle later
    // module = 3 instances + wiring; the engine sequences:
    bram_sdp #(.DATA_W(65), .DEPTH(2**SLOT_W), .RDW_MODE("NEW")) u_data (
        .clk(clk), .rst(rst),
        .we(data_we), .wr_addr(data_slot), .wr_data({data_side, data_price, data_qty}),
        .re(rd_en), .rd_addr(rd_slot), .rd_data(data_q), .rd_valid(rd_valid)
    );

    bram_sdp #(.DATA_W(SLOT_W), .DEPTH(2**SLOT_W), .RDW_MODE("NEW")) u_prev (
        .clk(clk), .rst(rst),
        .we(prev_we), .wr_addr(prev_slot), .wr_data(prev_val),
        .re(rd_en), .rd_addr(rd_slot), .rd_data(rd_prev), .rd_valid()
    );

    bram_sdp #(.DATA_W(SLOT_W), .DEPTH(2**SLOT_W), .RDW_MODE("NEW")) u_next (
        .clk(clk), .rst(rst),
        .we(next_we), .wr_addr(next_slot), .wr_data(next_val),
        .re(rd_en), .rd_addr(rd_slot), .rd_data(rd_next), .rd_valid()
    );

    assign {rd_side, rd_price, rd_qty} = data_q;

    // ADD(slot, t = prev_tail):  c1: data@slot, prev_mem[slot]=t, next_mem[slot]=NULL
    //                         c2: if t != NULL: next_mem[t] = slot
    // REMOVE(n):                 c1: if n.prev!=NULL: next_mem[n.prev]=n.next
    //                             if n.next!=NULL: prev_mem[n.next]=n.prev
    // PARTIAL(n, q):             c1: data@slot = {n.side, n.price, q}

endmodule
