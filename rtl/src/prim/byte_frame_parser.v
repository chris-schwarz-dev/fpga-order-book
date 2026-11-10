`timescale 1ns/1ps
module byte_frame_parser #(
    parameter SYNC = 8'hA5,
    parameter MAX_LEN = 32,
    parameter DROP_W = 16,
    localparam LEN_W = $clog2(MAX_LEN+1)
)(
    input wire clk,
    input wire rst,
    input wire [7:0] in_data,
    input wire in_valid,

    output wire [7:0] out_type,
    output reg [7:0] out_data,
    output reg out_valid,
    output reg out_first,
    output reg out_last,
    output reg frame_ok,
    output reg frame_bad,
    output reg [DROP_W-1:0] drop_count
);

    localparam HUNT = 0, TYPE = 1, LEN = 2, PAYLOAD = 3, CHK = 4;
    reg [2:0] state;
    reg [7:0] type_r;
    reg [LEN_W-1:0] remaining;
    reg first;
    reg [7:0] chk_acc;

    always @(posedge clk) begin
        out_valid <= 0;
        out_first <= 0;
        out_last <= 0;
        frame_ok <= 0;
        frame_bad <= 0;
        if (rst==1) begin
            state <= HUNT;
            drop_count <= 0;
        end
        else if (in_valid==1) begin
            case (state)
                HUNT:
                    if (in_data == SYNC) begin
                        state <= TYPE;
                    end
                TYPE: begin
                    type_r <= in_data;
                    chk_acc <= in_data;
                    state <= LEN;
                end

                LEN:
                    if (in_data>MAX_LEN) begin
                        state <= HUNT;
                    end
                    else begin
                        chk_acc <= chk_acc ^ in_data;
                        remaining <= in_data;
                        first <= 1;
                        state <= (in_data ==0 ) ? CHK : PAYLOAD;
                    end 
                
                PAYLOAD: begin
                    out_valid <= 1;
                    out_data <= in_data;
                    out_first <= first;
                    first <= 0;
                    out_last <= (remaining ==1);
                    chk_acc <= chk_acc ^in_data;
                    remaining <= remaining -1;
                    if (remaining==1) begin
                        state <= CHK;
                    end
                end

                CHK: begin
                    if (in_data==chk_acc) begin
                        frame_ok <= 1;
                    end
                    else begin
                        frame_bad <= 1;
                        if (drop_count != {DROP_W{1'b1}}) drop_count<= drop_count +1;
                    end
                    state <= HUNT;
                end

                default: state <= HUNT;

            endcase

        end

    end
    assign out_type = type_r;
endmodule