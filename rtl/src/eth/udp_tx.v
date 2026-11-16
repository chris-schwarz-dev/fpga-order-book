`timescale 1ns/1ps
// udp_tx -- Ethernet + IPv4 + UDP headers in front of a fixed-length payload (spec: docs/specs/udp_tx.md)
//   packet = 42 header bytes (constants, incl. the IPv4 checksum computed at elaboration) + PAY_LEN payload bytes.
//   FIXED length => ip_len / udp_len are constants; ident = 0 with DF set => the IPv4 header checksum is constant.
//   UDP checksum = 0 (allowed over IPv4). No FCS, no preamble, no padding: eth_mac_tx adds those.
//
// Handshakes (both valid/ready):
//   payload in : a packet starts when pay_valid is seen in IDLE (pay_sop is expected there, else cnt_err).
//                pay_ready is 0 during the 42 header cycles: the producer HOLDS its first byte meanwhile.
//   frame out  : out_valid/out_data/out_sop/out_eop are registered and held while out_valid && !out_ready.
//                Once a frame has started, out_valid stays 1 until its eop (the MAC sees no gap): a payload byte
//                that is not there in time is replaced by 00 and the packet is counted in cnt_err.
// Errors (each packet counted once in cnt_err; the frame is still sent with exactly PAY_LEN payload bytes):
//   no sop on the first byte | eop too early (rest padded with 00, rest of the producer's packet NOT read) |
//   no eop on byte PAY_LEN | pay_valid low while a byte was needed (underrun: 00 is sent).
// FIX (vs pseudocode): the pseudocode had two modules in one file; event_formatter now lives in top/.
module udp_tx #(
    parameter [47:0] DST_MAC  = 48'h02_00_00_00_00_01,
    parameter [47:0] SRC_MAC  = 48'h02_00_00_00_00_02,
    parameter [31:0] DST_IP   = 32'hC0_A8_0A_01,
    parameter [31:0] SRC_IP   = 32'hC0_A8_0A_02,
    parameter [15:0] SRC_PORT = 16'd6001,
    parameter [15:0] DST_PORT = 16'd6001,
    parameter        PAY_LEN  = 32
)(
    input  wire       clk,
    input  wire       rst,

    input  wire [7:0] pay_data,
    input  wire       pay_valid,
    input  wire       pay_sop,
    input  wire       pay_eop,
    output wire       pay_ready,

    output reg  [7:0] out_data,
    output reg        out_valid,
    output reg        out_sop,
    output reg        out_eop,
    input  wire       out_ready,                       // eth_mac_tx.in_ready
    output reg  [15:0] cnt_pkts,
    output reg  [15:0] cnt_err
);
    localparam [15:0] IP_LEN  = 20 + 8 + PAY_LEN;
    localparam [15:0] UDP_LEN = 8 + PAY_LEN;
    localparam integer HDR_LEN = 42;

    // IPv4 header checksum: ones' complement of the sum of the 10 header words (checksum word = 0)
    function [15:0] ip_csum(input dummy);
        reg [31:0] s;
        begin
            s = 32'h4500 + IP_LEN + 32'h0000 + 32'h4000 + 32'h4011
              + SRC_IP[31:16] + SRC_IP[15:0] + DST_IP[31:16] + DST_IP[15:0];
            s = s[15:0] + s[31:16];
            s = s[15:0] + s[31:16];
            ip_csum = ~s[15:0];
        end
    endfunction
    localparam [15:0] CSUM = ip_csum(1'b0);

    // header bytes, byte 0 in the top bits
    localparam [HDR_LEN*8-1:0] HDR = {
        DST_MAC, SRC_MAC, 16'h0800,                         // Ethernet II, IPv4
        8'h45, 8'h00, IP_LEN, 16'h0000, 16'h4000,           // version/IHL, DSCP, total length, ident 0, DF
        8'h40, 8'h11, CSUM, SRC_IP, DST_IP,                 // TTL 64, UDP, checksum, addresses
        SRC_PORT, DST_PORT, UDP_LEN, 16'h0000               // UDP: ports, length, checksum 0
    };

    localparam [1:0] S_IDLE = 2'd0, S_HDR = 2'd1, S_PAY = 2'd2;
    reg [1:0]  state;
    reg [5:0]  hidx;                                         // 0..41
    reg [15:0] pidx;                                         // payload byte 0..PAY_LEN-1
    reg        pkt_err, ended;                               // ended: no more producer bytes are read this packet

    localparam [15:0] LAST = PAY_LEN - 1;
    wire can_load = !out_valid || out_ready;
    assign pay_ready = (state == S_PAY) && can_load && !ended;

    reg e;                                                   // this packet's error flag, including this cycle
    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE;
            out_valid <= 0;
            out_sop <= 0;
            out_eop <= 0;
            out_data <= 0;
            hidx <= 0;
            pidx <= 0;
            pkt_err <= 0;
            ended <= 0;
            cnt_pkts <= 0;
            cnt_err <= 0;
        end
        else begin
            if (out_valid && out_ready) begin                // the register is free again (may be refilled below)
                out_valid <= 0;
                out_sop <= 0;
                out_eop <= 0;
            end
            case (state)
                S_IDLE: if (pay_valid) begin
                    state <= S_HDR;
                    hidx <= 0;
                    pidx <= 0;
                    ended <= 0;
                    pkt_err <= !pay_sop;
                end
                S_HDR: if (can_load) begin
                    out_data <= HDR[(HDR_LEN - 1 - hidx) * 8 +: 8];
                    out_valid <= 1;
                    out_sop <= (hidx == 0);
                    out_eop <= 0;
                    if (hidx == HDR_LEN - 1) state <= S_PAY;
                    else                     hidx <= hidx + 1'b1;
                end
                S_PAY: if (can_load) begin
                    e = pkt_err;
                    out_valid <= 1;
                    out_sop <= 0;
                    out_eop <= (pidx == LAST);
                    if (!ended && pay_valid) begin           // a real payload byte, read now
                        out_data <= pay_data;
                        if (pay_eop != (pidx == LAST)) e = 1;
                        if (pay_eop) ended <= 1;
                    end
                    else begin                               // padding: early eop was seen, or the producer is late
                        out_data <= 8'h00;
                        if (!ended) begin
                            e = 1;                           // underrun
                            ended <= 1;
                        end
                    end
                    pkt_err <= e;
                    if (pidx == LAST) begin
                        state <= S_IDLE;
                        if (cnt_pkts != 16'hFFFF) cnt_pkts <= cnt_pkts + 1'b1;
                        if (e && cnt_err != 16'hFFFF) cnt_err <= cnt_err + 1'b1;
                    end
                    else pidx <= pidx + 1'b1;
                end
                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
