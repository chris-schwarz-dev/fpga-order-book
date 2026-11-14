


`timescale 1ns/1ps
module eth_mac #(
    parameter MIN_FRAME = 64,
    parameter MAX_FRAME = 1518,
    parameter CNT_W = 16
)(
    input wire clk,
    input wire rst,
    input wire [7:0] rx_data,
    input wire rx_dv,
    input wire rx_er,

    output reg [7:0] out_data,
    output reg out_valid,
    output reg out_sop,
    output reg out_eop,
    output reg out_err,
    output reg [CNT_W-1:0] cnt_ok,
    output reg [CNT_W-1:0] cnt_crc,
    output reg [CNT_W-1:0] cnt_runt,
    output reg [CNT_W-1:0] cnt_long,
    output reg [CNT_W-1:0] cnt_rxer,
    output reg [CNT_W-1:0] cnt_pre
);

    localparam IDLE = 0, PRE = 1, DATA = 2, DROP = 3;
    localparam [31:0] CRC_RESIDUE = 32'hDEBB20E3;
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    reg [1:0] state;
    reg [7:0] sr [0:4];
    reg [2:0] fill;
    reg [31:0] crc;
    reg [10:0] len;
    reg sent_sop;
    reg er_seen;

    wire [31:0] crc_next;
    crc32_byte u_crc (.crc_in(crc), .data(rx_data), .crc_out(crc_next));

    // verdict for the frame that ends THIS cycle (rx_dv just fell): combinational, not a register
    wire bad_crc  = (crc != CRC_RESIDUE);
    wire runt     = (len < MIN_FRAME);
    wire too_long = (len > MAX_FRAME);
    wire bad      = bad_crc | runt | too_long | er_seen;

    always @(posedge clk) begin
        out_valid <= 0;
        out_sop <= 0;
        out_eop <=0;
        out_err <=0;

        if (rst == 1) begin
            state <= IDLE;
            fill <= 0;
            sent_sop <= 0;
            cnt_ok <= 0;
            cnt_crc <= 0;
            cnt_runt <= 0;
            cnt_long <= 0;
            cnt_rxer <= 0;
            cnt_pre <= 0;

        end
        else begin
            case (state)
                IDLE:
                    if(rx_dv ==1) begin
                        if (rx_data == 8'h55) begin
                            state <= PRE;
                        end
                        else if (rx_data == 8'hD5) begin
                            state <= DATA;              // start_frame
                            crc <= 32'hFFFFFFFF;
                            len <= 0;
                            fill <= 0;
                            sent_sop <= 0;
                            er_seen <= 0;
                        end
                        else begin
                            state <= DROP;
                            if (cnt_pre != CNT_MAX) cnt_pre <= cnt_pre + 1;
                        end
                    end

                PRE:
                    if (rx_dv == 0) begin
                        state <= IDLE;
                    end
                    else if (rx_data == 8'h55) begin
                        state <= PRE;                   // stay
                    end
                    else if (rx_data == 8'hD5) begin
                        state <= DATA;                  // start_frame
                        crc <= 32'hFFFFFFFF;
                        len <= 0;
                        fill <= 0;
                        sent_sop <= 0;
                        er_seen <= 0;
                    end
                    else begin
                        state <= DROP;
                        if (cnt_pre != CNT_MAX) cnt_pre <= cnt_pre + 1;
                    end
                DATA:
                    if (rx_dv == 1) begin
                        crc <= crc_next;
                        if (len != 11'h7FF) len <= len + 1;
                        er_seen <= er_seen | rx_er;
                        if (fill == 5) begin
                            out_data <= sr[4];
                            out_valid <=1;
                            out_sop <= !sent_sop;
                            sent_sop <=1;
                        end
                        sr[4]<=sr[3];
                        sr[3]<=sr[2];
                        sr[2]<=sr[1];
                        sr[1]<=sr[0];
                        sr[0]<=rx_data;
                        if (fill != 5) fill <= fill + 1;
                    end
                    else begin
                        if (fill == 5) begin
                            out_data <= sr[4];
                            out_valid <= 1;
                            out_sop <=!sent_sop;
                            out_eop <=1;
                            out_err<=bad;

                        end
                        // exactly one counter per frame, priority rxer > runt > long > crc > ok
                        if (er_seen) begin
                            if (cnt_rxer != CNT_MAX) cnt_rxer <= cnt_rxer + 1;
                        end
                        else if (runt) begin
                            if (cnt_runt != CNT_MAX) cnt_runt <= cnt_runt + 1;
                        end
                        else if (too_long) begin
                            if (cnt_long != CNT_MAX) cnt_long <= cnt_long + 1;
                        end
                        else if (bad_crc) begin
                            if (cnt_crc != CNT_MAX) cnt_crc <= cnt_crc + 1;
                        end
                        else begin
                            if (cnt_ok != CNT_MAX) cnt_ok <= cnt_ok + 1;
                        end

                        state <= IDLE;
                    end
                DROP:
                    if (rx_dv == 0) begin
                        state <= IDLE;
                    end

            endcase

        end

    end



endmodule


