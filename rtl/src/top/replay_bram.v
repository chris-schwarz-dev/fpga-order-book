`timescale 1ns/1ps
// FIX: split out of rtl/top_v2.v (one module per file, spec path docs/specs/top_v2.md section 1)
module replay_bram #(
    parameter DEPTH = 16384,                    // bytes; 16 KB = 128 kbit [estimate: 8 EBR at 2048x9]
    parameter INIT_FILE = "replay.hex",
    parameter GAP = 0                           // idle cycles between messages (0 = full rate)
)(
    input  wire       clk,
    input  wire       rst,
    input  wire       start,                    // pulse: play the image once from address 0
    output reg  [7:0] out_data,
    output reg        out_valid,
    output reg        out_sop,
    output reg        out_eop,
    output wire       out_err,                  // always 0
    output reg        busy,
    output reg        done,                     // sticky after the end marker
    output reg [31:0] n_msgs                    // messages sent (for the TB / stats)
);
    localparam ADDR_W = $clog2(DEPTH);
    localparam [2:0] S_IDLE = 0, S_LEN_HI = 1, S_LEN_LO = 2, S_MSG = 3, S_GAP = 4, S_END = 5;

    reg [2:0] state;
    reg [ADDR_W-1:0] addr;
    reg [7:0]  len_hi;
    reg [15:0] left;
    reg        first;
    reg [15:0] gap_cnt;
    wire [7:0] q;  wire q_vld;
    reg        re;

    bram_sdp #(.DATA_W(8), .DEPTH(DEPTH), .INIT_FILE(INIT_FILE)) u_img (
        .clk(clk), .rst(rst), .we(1'b0), .wr_addr({ADDR_W{1'b0}}), .wr_data(8'd0),
        .re(re), .rd_addr(addr), .rd_data(q), .rd_valid(q_vld));
    assign out_err = 1'b0;

    // FIX: pseudocode -> Verilog. Read-ahead rule: `addr` is always the NEXT address to read; a read
    //      issued in cycle t (re = 1) delivers q in cycle t+1, and that q is consumed by the state the FSM
    //      is in at t+1. So every state that consumes a byte AND has a successor byte issues the next
    //      read in the same cycle. The pseudocode's re = "not IDLE/END/GAP" was one cycle off at both
    //      ends of a gap: it issued a read in the cycle of the last message byte (its q then arrives in
    //      S_GAP and is lost) and none in the last gap cycle (S_LEN_HI then has no q).
    wire [15:0] len_now = {len_hi, q};
    always @(*) begin
        case (state)
            S_IDLE:   re = start;
            S_LEN_HI: re = 1'b1;                                   // prefetch len_lo
            S_LEN_LO: re = (len_now != 0);                         // prefetch the first message byte
            S_MSG:    re = (left != 1) || (GAP == 0);              // last byte: next len_hi only without a gap
            S_GAP:    re = (gap_cnt == GAP - 1);                   // last gap cycle: prefetch len_hi
            default:  re = 1'b0;
        endcase
    end

    always @(posedge clk) begin
        out_valid <= 0;
        out_sop <= 0;
        out_eop <= 0;
        if (rst) begin
            state <= S_IDLE;
            busy <= 0;
            done <= 0;
            n_msgs <= 0;
            addr <= 0;
        end
        else begin
            if (re) addr <= addr + 1'b1;
            case (state)
                S_IDLE:
                    if (start) begin                               // re = 1 reads address 0 (addr is 0 here)
                        busy <= 1;
                        done <= 0;
                        n_msgs <= 0;
                        state <= S_LEN_HI;
                    end
                S_LEN_HI: begin
                    len_hi <= q;
                    state <= S_LEN_LO;
                end
                S_LEN_LO: begin
                    left <= len_now;
                    first <= 1;
                    state <= (len_now == 0) ? S_END : S_MSG;       // 00 00 = end marker
                end
                S_MSG: begin
                    out_valid <= 1;
                    out_data <= q;
                    out_sop <= first;
                    first <= 0;
                    left <= left - 1'b1;
                    if (left == 1) begin
                        out_eop <= 1;
                        n_msgs <= n_msgs + 1;
                        gap_cnt <= 0;
                        state <= (GAP != 0) ? S_GAP : S_LEN_HI;
                    end
                end
                S_GAP: begin
                    gap_cnt <= gap_cnt + 1'b1;
                    if (gap_cnt == GAP - 1) state <= S_LEN_HI;
                end
                S_END: begin
                    busy <= 0;
                    done <= 1;
                    addr <= 0;                                     // ready for the next start
                    state <= S_IDLE;
                end
                default: state <= S_IDLE;
            endcase
        end
    end
endmodule
