`timescale 1ns/1ps
module rgmii_rx_phy #(
    parameter DELAY_TAPS = 80,     
    parameter SIM = 0              
)(
    input  wire       rgmii_rxc,
    input  wire       rgmii_rx_ctl,
    input  wire [3:0] rgmii_rxd,
    output wire       rx_clk,
    output reg  [7:0] rx_data,
    output reg        rx_dv,
    output reg        rx_er
);
    assign rx_clk = rgmii_rxc;                         

    wire [4:0] pin = {rgmii_rx_ctl, rgmii_rxd};
    wire [4:0] dly;
    wire [4:0] q_rise, q_fall;

    genvar g;

    generate for (g = 0; g < 5; g = g + 1) begin : g_in
        if (SIM) begin : g_sim
            assign dly[g] = pin[g];                    
            reg r, f, q0, q1;
            always @(posedge rx_clk) begin
                r <= dly[g];
            end
            always @(negedge rx_clk) begin 
                f <= dly[g];
            end
            always @(posedge rx_clk) begin
                q0 <= r; 
                q1 <= f;
            end
            assign q_rise[g] = q0;  
            assign q_fall[g] = q1;
        end else begin : g_hw
            DELAYG #(.DEL_MODE("SCLK_ALIGNED"), .DEL_VALUE(DELAY_TAPS)) u_dly (.A(pin[g]), .Z(dly[g]));
            IDDRX1F u_ddr (.D(dly[g]), .SCLK(rx_clk), .RST(1'b0), .Q0(q_rise[g]), .Q1(q_fall[g]));
        end
    end endgenerate

    always @(posedge rx_clk) begin 
        rx_data <= {q_fall[3:0], q_rise[3:0]};
        rx_dv   <= q_rise[4] ;
        rx_er   <= q_rise[4] ^ q_fall[4];
    end
endmodule