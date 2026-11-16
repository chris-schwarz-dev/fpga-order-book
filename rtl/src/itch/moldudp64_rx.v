
`timescale 1ns/1ps

module moldudp64_rx #(
    parameter CNT_W = 16
)(
    input  wire             clk,
    input  wire             rst,
    input  wire [7:0]       in_data,
    input  wire             in_valid,
    input  wire             in_sop,
    input  wire             in_eop,
    input  wire             in_err,
    output reg  [7:0]       out_data,
    output reg              out_valid,
    output reg              out_sop,
    output reg              out_eop,
    output reg              out_err,
    output reg  [63:0]      out_seq,
    output reg  [63:0]      expected_seq,
    output reg              locked,
    output reg  [CNT_W-1:0] cnt_pkt, cnt_hb, cnt_eos, cnt_gap, cnt_dup_pkt,
    output reg  [CNT_W-1:0] cnt_session, cnt_trunc, cnt_trail, cnt_err_pkt,
    output reg  [31:0]      cnt_lost
);
    localparam [2:0] S_IDLE = 0, S_HDR = 1, S_LEN_HI = 2, S_LEN_LO = 3, S_MSG = 4, S_SKIP = 5;
    localparam [15:0] EOS = 16'hFFFF;

    reg [2:0]  state;
    reg [4:0]  hdr_idx;
    reg [79:0] session, cur_session;
    reg [63:0] seq;
    reg [15:0] count;
    reg [15:0] len_left;
    reg [7:0]  len_hi;
    reg [63:0] msg_seq;
    reg        first;

    wire [15:0] nxt_count = {count[7:0], in_data};

    // FIX: everything below this line was pseudocode; translated to Verilog.
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    reg        trail_mode;          // FIX: SKIP after a proper end (last msg / heartbeat / EOS): extra bytes = trailing
    reg        trail_seen;          //      cnt_trail counts once per packet

    // FIX: the pseudocode decides with `state`, but on a sop byte that register still holds the
    //      PREVIOUS packet's state. cur / i = state / header index of THIS byte (itch_parser's t / i trick).
    wire [2:0]  cur      = in_sop ? S_HDR : state;
    wire [4:0]  i        = in_sop ? 5'd0  : hdr_idx;
    wire        hdr_done = (cur == S_HDR) && (i == 19);          // header byte 19: decide now
    wire        is_eos   = (nxt_count == EOS);
    wire        relock   = !locked || (session != cur_session);  // session/seq are complete since bytes 9/17
    wire        is_dup   = !relock && (seq < expected_seq);
    wire        is_gap   = !relock && (seq > expected_seq);
    wire [63:0] gap_n    = seq - expected_seq;
    wire [15:0] len_now  = {len_hi, in_data};

    // FIX: "where does the packet go after THIS byte" as one combinational value. Needed for the eop
    //      decision: "truncated" = the packet still owed bytes, i.e. the next state is not IDLE/SKIP.
    //      Reading the register `state` there would be one byte late.
    reg [2:0] nxt_state;
    always @(*) begin
        case (cur)
            S_HDR:    nxt_state = !hdr_done ? S_HDR
                                : (is_eos || is_dup || nxt_count == 0) ? S_SKIP : S_LEN_HI;
            S_LEN_HI: nxt_state = S_LEN_LO;
            S_LEN_LO: nxt_state = (len_now == 0) ? S_SKIP : S_MSG;
            S_MSG:    nxt_state = (len_left != 1) ? S_MSG : (count == 1) ? S_SKIP : S_LEN_HI;
            default:  nxt_state = cur;                          // S_IDLE, S_SKIP
        endcase
    end
    wire open_after = (nxt_state == S_HDR) || (nxt_state == S_LEN_HI) || (nxt_state == S_LEN_LO) || (nxt_state == S_MSG);
    wire open_prev  = (state == S_HDR) || (state == S_LEN_HI) || (state == S_LEN_LO) || (state == S_MSG);

    // FIX: cnt_trunc can have up to TWO reasons in one edge (previous packet never got its eop, AND
    //      this sop byte is also an eop = 1-byte packet). Two "cnt_trunc <= cnt_trunc + 1" in one edge
    //      would give +1 (last NBA wins, the itch_parser bug). So: add them first, assign once.
    wire [1:0] n_trunc = (in_sop && open_prev)                        // packet ended without eop
                       + ((cur == S_LEN_LO) && (len_now == 0))        // zero-length message: malformed
                       + (in_eop && open_after);                      // eop before the packet was complete

    function [CNT_W-1:0] inc(input [CNT_W-1:0] c);                    // saturating +1
        inc = (c == CNT_MAX) ? c : c + 1'b1;
    endfunction

    always @(posedge clk) begin
        out_valid <= 0;
        out_sop <= 0;
        out_eop <= 0;
        out_err <= 0;
        if (rst) begin
            state <= S_IDLE;
            hdr_idx <= 0;
            locked <= 0;
            expected_seq <= 0;
            first <= 0;
            trail_mode <= 0;
            trail_seen <= 0;
            cnt_pkt <= 0; cnt_hb <= 0; cnt_eos <= 0; cnt_gap <= 0; cnt_dup_pkt <= 0;
            cnt_session <= 0; cnt_trunc <= 0; cnt_trail <= 0; cnt_err_pkt <= 0; cnt_lost <= 0;
        end
        else if (in_valid && (in_sop || state != S_IDLE)) begin    // bytes outside a packet are ignored
            state <= in_eop ? S_IDLE : nxt_state;                  // a new packet always restarts (on sop)

            if (n_trunc != 0)
                cnt_trunc <= (cnt_trunc > CNT_MAX - n_trunc) ? CNT_MAX : cnt_trunc + n_trunc;
            if (in_sop) begin
                cnt_pkt <= inc(cnt_pkt);
                trail_mode <= 0;
                trail_seen <= 0;
            end
            if (in_eop && in_err) cnt_err_pkt <= inc(cnt_err_pkt);

            case (cur)
            S_HDR: begin
                hdr_idx <= i + 1'b1;
                if (i <= 9)       session <= {session[71:0], in_data};
                else if (i <= 17) seq     <= {seq[55:0], in_data};
                else              count   <= nxt_count;            // bytes 18, 19
                if (hdr_done) begin
                    if (is_eos) begin
                        cnt_eos <= inc(cnt_eos);
                        trail_mode <= 1;
                    end
                    else if (is_dup) begin                          // seq < expected: old packet, drop whole
                        cnt_dup_pkt <= inc(cnt_dup_pkt);
                    end
                    else begin                                      // accept
                        if (relock) begin
                            if (locked) cnt_session <= inc(cnt_session);
                            locked <= 1;
                            cur_session <= session;
                        end
                        else if (is_gap) begin                      // messages lost
                            cnt_gap <= inc(cnt_gap);
                            cnt_lost <= (gap_n > {32'd0, 32'hFFFF_FFFF - cnt_lost}) ? 32'hFFFF_FFFF
                                                                                    : cnt_lost + gap_n[31:0];
                        end
                        expected_seq <= seq + nxt_count;
                        msg_seq <= seq;
                        if (nxt_count == 0) begin                   // heartbeat
                            cnt_hb <= inc(cnt_hb);
                            trail_mode <= 1;
                        end
                    end
                end
            end
            S_LEN_HI: len_hi <= in_data;
            S_LEN_LO: begin
                len_left <= len_now;
                first <= 1;
            end
            S_MSG: begin                                            // cut-through: out 1 cycle later
                out_valid <= 1;
                out_data <= in_data;
                out_sop <= first;
                first <= 0;
                if (first) out_seq <= msg_seq;
                len_left <= len_left - 1'b1;
                if (len_left == 1) begin                            // last byte of this message
                    out_eop <= 1;
                    msg_seq <= msg_seq + 1'b1;
                    count <= count - 1'b1;
                    if (count == 1) trail_mode <= 1;
                end
                if (in_eop) begin
                    if (len_left != 1) begin                        // message cut short
                        out_eop <= 1;
                        out_err <= 1;
                    end
                    else out_err <= in_err;                         // the bad-frame flag rides on this eop
                end
            end
            S_SKIP:
                if (trail_mode && !trail_seen) begin
                    cnt_trail <= inc(cnt_trail);
                    trail_seen <= 1;
                end
            default: ;
            endcase
        end
    end
endmodule
