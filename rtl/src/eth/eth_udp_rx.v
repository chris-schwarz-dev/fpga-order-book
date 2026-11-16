`timescale 1ns/1ps
module eth_udp_rx #(
    parameter [47:0] MY_MAC  = 48'h02_00_00_00_00_02,
    parameter [31:0] MY_IP   = 32'hC0_A8_0A_02,
    parameter [15:0] MY_PORT = 16'd6000,
    parameter        PROMISC = 0,
    parameter        CNT_W   = 16
)(
    input  wire             clk,
    input  wire             rst,
    input  wire [7:0]       in_data,            // from eth_mac
    input  wire             in_valid,
    input  wire             in_sop,
    input  wire             in_eop,
    input  wire             in_err,
    output reg  [7:0]       out_data,           // UDP payload, 1 packet per sop..eop
    output reg              out_valid,
    output reg              out_sop,
    output reg              out_eop,
    output reg              out_err,
    output reg  [CNT_W-1:0] cnt_ok, cnt_not_mine, cnt_not_ip, cnt_csum, cnt_port, cnt_len, cnt_mac_err
);
    reg [10:0] idx;              // byte index inside the frame (max 1514)
    reg        in_frame;
    reg        drop;             // decided: this frame is not ours / broken
    reg [2:0]  why;              // which counter to bump at the end (first failing check wins)
    reg [7:0]  prev;             // previous byte: 16-bit fields = {prev, in_data} on the odd byte
    reg [16:0] csum;             // one's-complement accumulator (1 carry bit)
    reg [15:0] ip_len, udp_len;
    reg [16:0] pay_end;          // FIX: was [10:0]. udp_len + 33 goes up to 65568; a wrapped value made a short
                                 //      frame with a huge (lying) udp_len look "complete". 17 bits hold every value.
    reg        held_vld;         // 1-byte hold register (see 2b)
    reg [7:0]  held;
    reg        held_first;

    wire [15:0] w16 = {prev, in_data};           // valid on odd idx
    wire [7:0]  b   = in_data;
    wire [10:0] i   = in_sop ? 11'd0 : idx;     // index of THIS byte

    // FIX: everything below was pseudocode; translated to Verilog.
    localparam [2:0] W_NONE = 0, W_NOT_MINE = 1, W_NOT_IP = 2, W_CSUM = 3, W_PORT = 4, W_LEN = 5;
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};

    // ---- one's-complement sum: nxt_csum includes THIS byte's word (spec 2a: the check at byte 33 needs it)
    wire        csum_byte = i[0] && (i >= 15) && (i <= 33);          // odd byte = 2nd byte of a header word
    wire [16:0] csum_add  = {1'b0, csum[15:0]} + {1'b0, w16};
    wire [15:0] nxt_csum  = csum_add[15:0] + csum_add[16];            // end-around carry (cannot carry again)

    // pay_end is written at byte 39; at byte 39 itself use the value being written (the nxt_ trick)
    wire [16:0] pay_end_now = (i == 39) ? {1'b0, w16} + 17'd33 : pay_end;

    // ---- the check for THIS byte (spec 2a table), as a combinational reason code
    reg [2:0] fail_code;
    always @(*) begin
        fail_code = W_NONE;
        if (i <= 5) begin
            if (!PROMISC && b != MY_MAC[(5 - i) * 8 +: 8]) fail_code = W_NOT_MINE;
        end
        else if (i == 13) begin if (w16 != 16'h0800) fail_code = W_NOT_IP; end
        else if (i == 14) begin if (b != 8'h45) fail_code = W_NOT_IP; end
        else if (i == 21) begin if (w16[13] || w16[12:0] != 0) fail_code = W_NOT_IP; end   // MF, offset
        else if (i == 23) begin if (b != 8'd17) fail_code = W_NOT_IP; end
        else if (i >= 30 && i <= 33) begin
            if (b != MY_IP[(33 - i) * 8 +: 8]) fail_code = W_NOT_MINE;
            else if (i == 33 && nxt_csum != 16'hFFFF) fail_code = W_CSUM;
        end
        else if (i == 37) begin if (w16 != MY_PORT) fail_code = W_PORT; end
        else if (i == 39) begin if (w16 != ip_len - 16'd20 || w16 < 16'd8) fail_code = W_LEN; end
    end

    // FIX: "fail() keeps the FIRST reason" must also hold for a decision made at the eop of this same
    //      byte, so drop/why are used through their _now values (register OR this byte's result).
    wire       drop_now = (drop && !in_sop) || (fail_code != W_NONE);
    wire [2:0] why_now  = (drop && !in_sop) ? why : fail_code;
    wire       is_pay   = (i >= 42) && ({6'd0, i} <= pay_end_now);
    wire       complete = (i >= 39) && ({6'd0, i} >= pay_end_now);    // every payload byte has arrived

    function [CNT_W-1:0] inc(input [CNT_W-1:0] c);
        inc = (c == CNT_MAX) ? c : c + 1'b1;
    endfunction

    always @(posedge clk) begin
        out_valid <= 0;
        out_sop <= 0;
        out_eop <= 0;
        out_err <= 0;
        if (rst) begin
            in_frame <= 0;
            held_vld <= 0;
            idx <= 0;
            drop <= 0;
            cnt_ok <= 0; cnt_not_mine <= 0; cnt_not_ip <= 0; cnt_csum <= 0;
            cnt_port <= 0; cnt_len <= 0; cnt_mac_err <= 0;
        end
        else if (in_valid && (in_sop || in_frame)) begin
            in_frame <= !in_eop;
            idx <= (i == 11'd2047) ? i : i + 1'b1;
            prev <= b;
            if (in_sop)         csum <= 0;
            else if (csum_byte) csum <= {1'b0, nxt_csum};
            if (i == 17) ip_len <= w16;
            if (i == 39) begin
                udp_len <= w16;
                pay_end <= pay_end_now;
            end

            if (in_sop) begin                                  // new frame: forget the old verdict
                drop <= (fail_code != W_NONE);
                why <= fail_code;
                held_vld <= 0;
            end
            else if (!drop && fail_code != W_NONE) begin       // keep the FIRST reason
                drop <= 1;
                why <= fail_code;
            end

            // ---- 2b: payload out. FIX: hold only the LAST payload byte (its verdict may come later, when
            //      the frame is padded); every other byte goes out 1 cycle after it arrived. The pseudocode
            //      held every byte, which needs TWO output words in the eop cycle (held + this one).
            if (!drop_now && is_pay) begin
                if ({6'd0, i} == pay_end_now && !in_eop) begin  // last payload byte, padding follows
                    held <= b;
                    held_vld <= 1;
                    held_first <= (i == 42);
                end
                else begin
                    out_valid <= 1;
                    out_data <= b;
                    out_sop <= (i == 42);
                    if (in_eop) begin
                        out_eop <= 1;
                        out_err <= complete ? in_err : 1'b1;   // eop inside the payload = cut short
                    end
                end
            end

            if (in_eop) begin
                held_vld <= 0;
                if (in_err) cnt_mac_err <= inc(cnt_mac_err);  // every frame the MAC flagged, whatever else
                if (drop_now) begin
                    case (why_now)
                        W_NOT_MINE: cnt_not_mine <= inc(cnt_not_mine);
                        W_NOT_IP:   cnt_not_ip   <= inc(cnt_not_ip);
                        W_CSUM:     cnt_csum     <= inc(cnt_csum);
                        W_PORT:     cnt_port     <= inc(cnt_port);
                        W_LEN:      cnt_len      <= inc(cnt_len);
                        default: ;
                    endcase
                end
                else if (!complete) cnt_len <= inc(cnt_len);    // frame ended inside the header or payload
                else begin
                    if (held_vld) begin                         // padded frame: release the last payload byte
                        out_valid <= 1;
                        out_data <= held;
                        out_sop <= held_first;
                        out_eop <= 1;
                        out_err <= in_err;
                    end
                    if (!in_err) cnt_ok <= inc(cnt_ok);
                end
            end
        end
    end
endmodule
