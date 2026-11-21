`timescale 1ns/1ps
module ts_counter #(parameter TS_W = 32) (input wire clk, input wire rst, output reg [TS_W-1:0] ts);
    always @(posedge clk) ts <= rst ? 0 : ts + 1;
endmodule
