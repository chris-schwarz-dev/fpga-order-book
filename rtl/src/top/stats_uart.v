`timescale 1ns/1ps
// stats_uart -- prints NV 32-bit values as text every PERIOD cycles (spec: docs/specs/m3_hello_wire.md section 2)
//   one line per value "NN=xxxxxxxx\r\n" (NN = index, 2 hex digits; value 8 hex digits), then "\r\n"
//   All values are snapshotted in ONE cycle, so a block shows one instant. Uses prim/uart_tx.
module stats_uart #(
    parameter NV = 8,
    parameter CLK_HZ = 125_000_000,
    parameter BAUD = 115_200,
    parameter PERIOD = 125_000_000          // 1 s at 125 MHz (counted from the end of the previous block)
)(
    input  wire             clk,
    input  wire             rst,
    input  wire [NV*32-1:0] values,          // value i = values[i*32 +: 32]
    output wire             tx
);
    reg [31:0] timer;
    reg [NV*32-1:0] snap;
    reg [7:0] vi;                            // value index 0..NV-1, NV = the blank line
    reg [3:0] ci;                            // char index: 0,1 id; 2 '='; 3..10 hex; 11 CR; 12 LF
    reg busy_line;                           // printing a block
    reg start, wait_busy;
    reg [7:0] ch;
    reg [7:0] tx_byte;                       // FIX (vs spec): the byte handed to uart_tx, latched with start
    reg [31:0] v;
    wire tx_busy;
    localparam [7:0] CR = 8'h0d, LF = 8'h0a;

    uart_tx #(.CLKS_PER_BIT(CLK_HZ / BAUD), .DATA_WIDTH(8)) u_tx (
        .clk(clk), .rst(rst), .tx_start(start), .tx_data(tx_byte), .tx_busy(tx_busy), .tx(tx));

    function [7:0] HEX(input [3:0] n);  HEX = (n < 10) ? 8'h30 + n : 8'h61 + n - 10;  endfunction

    always @(*) begin                        // the character for (vi, ci)
        v = (vi < NV) ? snap[vi*32 +: 32] : 32'd0;
        if (vi == NV)      ch = (ci == 0) ? CR : LF;
        else if (ci == 0)  ch = HEX(vi[7:4]);
        else if (ci == 1)  ch = HEX(vi[3:0]);
        else if (ci == 2)  ch = "=";
        else if (ci <= 10) ch = HEX(v[(10 - ci) * 4 +: 4]);
        else if (ci == 11) ch = CR;
        else               ch = LF;
    end

    // Handshake with uart_tx (checked in prim/uart_tx.v): tx_busy = (state != IDLE), and the state leaves
    // IDLE on the edge that samples tx_start -> tx_busy rises ONE cycle after start. wait_busy bridges it.
    // FIX (vs spec): the spec advanced ci in the same edge as start <= 1, so when uart_tx sampled tx_data
    //      one cycle later, the combinational ch already showed the NEXT character. tx_byte <= ch latches
    //      the right one. Also: wait_busy is cleared on its own (top level), not only inside the block,
    //      otherwise the flag left over from the last LF would deadlock the next block.
    always @(posedge clk) begin
        start <= 0;
        if (rst) begin
            timer <= 0;
            busy_line <= 0;
            wait_busy <= 0;
        end
        else begin
            if (wait_busy && tx_busy) wait_busy <= 0;            // uart_tx has taken the byte
            if (!busy_line) begin
                if (timer == PERIOD - 1) begin
                    timer <= 0;
                    snap <= values;
                    vi <= 0;
                    ci <= 0;
                    busy_line <= 1;
                end
                else timer <= timer + 1;
            end
            else if (!wait_busy && !tx_busy && !start) begin
                tx_byte <= ch;
                start <= 1;
                wait_busy <= 1;
                if (vi == NV) begin                              // blank line: CR LF, then done
                    if (ci == 1) busy_line <= 0;
                    else         ci <= ci + 1;
                end
                else if (ci == 12) begin
                    ci <= 0;
                    vi <= vi + 1;
                end
                else ci <= ci + 1;
            end
        end
    end
endmodule
