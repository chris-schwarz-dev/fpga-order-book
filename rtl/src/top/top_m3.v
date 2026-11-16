`timescale 1ns/1ps
module top_m3 #(
    parameter STEP = 3,           
    parameter SIM = 0,
    parameter DELAY_TAPS = 80,
    parameter BAUD = 115_200,
    parameter STATS_PERIOD = 125_000_000
)(
    input  wire       clk25,       
    input  wire       eth_rxc,     
    input  wire       eth_rx_ctl,  
    input  wire [3:0] eth_rxd,     
    output wire       led_tx       
);
    localparam NV = 13;

    reg [7:0] por25 = 0;
    always @(posedge clk25) begin
         if (!por25[7]) begin 
            por25 <= por25 + 1;
         end
    end
    wire rst25 = !por25[7];

    wire rx_clk, rx_dv, rx_er;  wire [7:0] rx_data;
    wire rst_rx;
    rgmii_rx_phy #(.DELAY_TAPS(DELAY_TAPS), .SIM(SIM)) u_phy (.rgmii_rxc(eth_rxc), .rgmii_rx_ctl(eth_rx_ctl),
        .rgmii_rxd(eth_rxd), .rx_clk(rx_clk), .rx_data(rx_data), .rx_dv(rx_dv), .rx_er(rx_er));
    reset_sync u_rst_rx (.clk(rx_clk), .arst_in(rst25), .rst_out(rst_rx));

   
    wire [7:0] m_data;  wire m_valid, m_sop, m_eop, m_err;
    wire [31:0] cnt_ok, cnt_crc, cnt_runt, cnt_long, cnt_rxer, cnt_pre;
    eth_mac #(.CNT_W(32)) u_mac (.clk(rx_clk), .rst(rst_rx), .rx_data(rx_data), .rx_dv(rx_dv), .rx_er(rx_er),
        .out_data(m_data), .out_valid(m_valid), .out_sop(m_sop), .out_eop(m_eop), .out_err(m_err),
        .cnt_ok(cnt_ok), .cnt_crc(cnt_crc), .cnt_runt(cnt_runt), .cnt_long(cnt_long),
        .cnt_rxer(cnt_rxer), .cnt_pre(cnt_pre));

 
    wire [7:0] u_data;  wire u_valid, u_sop, u_eop, u_err;
    wire [31:0] u_ok, u_not_mine, u_not_ip, u_csum, u_port, u_len, u_mac_err;
    eth_udp_rx #(.CNT_W(32)) u_udp (.clk(rx_clk), .rst(rst_rx),
        .in_data(m_data), .in_valid(m_valid), .in_sop(m_sop), .in_eop(m_eop), .in_err(m_err),
        .out_data(u_data), .out_valid(u_valid), .out_sop(u_sop), .out_eop(u_eop), .out_err(u_err),
        .cnt_ok(u_ok), .cnt_not_mine(u_not_mine), .cnt_not_ip(u_not_ip), .cnt_csum(u_csum),
        .cnt_port(u_port), .cnt_len(u_len), .cnt_mac_err(u_mac_err));


    reg [26:0] div25 = 0;
    reg [26:0] divrx = 0;
    always @(posedge clk25)  begin
        div25 <= div25 + 1;
    end
    always @(posedge rx_clk) begin
        divrx <= divrx + 1;   
    end 
    wire [NV*32-1:0] values;
    assign values[0*32 +: 32] = cnt_ok;
    assign values[1*32 +: 32] = cnt_crc;     
    assign values[2*32 +: 32] = cnt_runt;
    assign values[3*32 +: 32] = cnt_long;   
    assign values[4*32 +: 32] = cnt_rxer;    
    assign values[5*32 +: 32] = cnt_pre;
    assign values[6*32 +: 32] = u_ok;        
    assign values[7*32 +: 32] = u_not_mine;  
    assign values[8*32 +: 32] = u_not_ip;
    assign values[9*32 +: 32] = u_csum;   
    assign values[10*32 +: 32] = u_port;      
    assign values[11*32 +: 32] = u_len;
    assign values[12*32 +: 32] = u_mac_err;
    wire uart_w;
    stats_uart #(.NV(NV), .CLK_HZ(125_000_000), .BAUD(BAUD), .PERIOD(STATS_PERIOD))
               u_stats (.clk(rx_clk), .rst(rst_rx), .values(values), .tx(uart_w));

    assign led_tx = STEP == 1 ? div25[24] : STEP == 2 ? divrx[26] : uart_w;
endmodule