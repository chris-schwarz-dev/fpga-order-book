`timescale 1ns/1ps
module bram_sdp #(
    parameter DATA_W = 32,
    parameter DEPTH = 1024,
    parameter RDW_MODE = "OLD",
    parameter INIT_FILE = "",
    localparam ADDR_W = $clog2(DEPTH)
)(
    input wire clk,
    input wire rst,
    input wire we,
    input wire [ADDR_W-1:0] wr_addr,
    input wire [DATA_W-1:0] wr_data,
    input wire re,
    input wire [ADDR_W-1:0] rd_addr,
    output wire [DATA_W-1:0] rd_data,
    output reg rd_valid
);


    reg [DATA_W-1:0] mem [0:DEPTH-1];
    reg [DATA_W-1:0] ram_q;
    reg fwd;
    reg [DATA_W-1:0] fwd_data;

    initial begin
        if (INIT_FILE != "") begin
            $readmemh(INIT_FILE, mem);
        end
    end

    always @(posedge clk) begin
        if (we==1) begin
            mem[wr_addr] <= wr_data;
        end
    end

    always @(posedge clk) begin
        if (re==1) begin
            ram_q <= mem[rd_addr];
        end
    end

    always @(posedge clk) begin
        if (rst==1) begin
            rd_valid <=0;
            fwd <= 0;
        end
        else begin
            rd_valid <= re;
            if (re==1) begin
                fwd <= we && (wr_addr == rd_addr);
                fwd_data <= wr_data;
            end
        end
    end

    if (RDW_MODE == "NEW") begin
        assign rd_data = fwd? fwd_data : ram_q;
    end 
    else begin
        assign rd_data = ram_q;
    end





endmodule