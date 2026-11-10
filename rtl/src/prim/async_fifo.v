// async_fifo -- dual-clock FIFO, Gray-coded pointers (spec: docs/specs/async_fifo.md)
// TODO header: reset assumption, read latency, measured write->read latency, DEPTH >= 4
`timescale 1ns/1ps

module async_fifo #(
    parameter DATA_W = 4,
    parameter DEPTH = 8,
    localparam ADDR_W = $clog2(DEPTH)
)(
    input wire wr_clk,
    input wire wr_rst,
    input wire wr_en,
    input wire [DATA_W-1:0] wr_data,
    output wire full,

    input wire rd_clk,
    input wire rd_rst,
    input wire rd_en,
    output reg [DATA_W-1:0] rd_data,
    output reg rd_valid,
    output wire empty
);

    function [ADDR_W:0] to_gray(input [ADDR_W:0] b);
        to_gray = b ^ (b >> 1);
    endfunction

    reg [DATA_W-1:0] mem [0:DEPTH-1];

    reg [ADDR_W:0] wr_bin;
    reg [ADDR_W:0] wr_gray;
    reg [ADDR_W:0] rq1_rd_gray;
    reg [ADDR_W:0] rq2_rd_gray;

    reg [ADDR_W:0] rd_bin;
    reg [ADDR_W:0] rd_gray;
    reg [ADDR_W:0] wq1_wr_gray;
    reg [ADDR_W:0] wq2_wr_gray;

    wire do_push;
    wire do_pop;

    assign full = (wr_gray == {~rq2_rd_gray[ADDR_W:ADDR_W-1], rq2_rd_gray[ADDR_W-2:0]});
    assign do_push = wr_en && !full;

    always @(posedge wr_clk) begin
        if (wr_rst ==1) begin
            wr_bin <= 0;
            wr_gray <=0;
            rq1_rd_gray <=0;
            rq2_rd_gray <=0;
        end
        else begin
            rq1_rd_gray <= rd_gray;
            rq2_rd_gray <= rq1_rd_gray;
            if (do_push==1) begin
                mem[wr_bin[ADDR_W-1:0]] <= wr_data;
                wr_bin <= wr_bin + 1;
                wr_gray <= to_gray(wr_bin + 1);
            end

        end

    end

    assign empty = (rd_gray == wq2_wr_gray);
    assign do_pop = rd_en && !empty;

    always @(posedge rd_clk) begin
        if (rd_rst==1) begin
            rd_bin <=0;
            rd_gray <=0;
            wq1_wr_gray <= 0;
            wq2_wr_gray <= 0;
            rd_valid <=0;
        end
        else begin
            wq1_wr_gray <= wr_gray;
            wq2_wr_gray <= wq1_wr_gray;
            rd_valid <= do_pop;
            if (do_pop==1 ) begin
                rd_data <= mem[rd_bin[ADDR_W-1:0]];
                rd_bin <= rd_bin +1;
                rd_gray <= to_gray(rd_bin +1);
            end
        end

    end



endmodule
