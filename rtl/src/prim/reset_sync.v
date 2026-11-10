`timescale 1ns/1ps
module reset_sync #(
    parameter STAGES = 2
)(
    input wire clk,
    input wire arst_in,
    output wire rst_out
);

    reg [STAGES-1:0] chain;

    always @(posedge clk or posedge arst_in) begin
        if (arst_in==1) begin
            chain <= {STAGES{1'b1}};
        end
        else begin
            chain <= {chain[STAGES-2:0], 1'b0};
        end

    end
    assign rst_out = chain[STAGES-1];




endmodule