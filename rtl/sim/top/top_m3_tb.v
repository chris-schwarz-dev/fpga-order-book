// top_m3_tb -- end-to-end testbench for rtl/src/top/top_m3.v (spec: docs/specs/m3_hello_wire.md sections 2-3)
// Run: rtl/sim/run_tests.sh top_m3   (PRE: python -m tools.rgmii_vectors -> build/sim/top_*.hex)
//
// RGMII pins -> rgmii_rx_phy -> eth_mac -> eth_udp_rx -> counters -> stats_uart -> led_tx pin, all with SIM = 1.
//   Stimulus: top_in.hex, one {dv, er, data} word per rxc cycle, driven as DDR with data changing half-way
//   between the sampling edges (same as rgmii_rx_phy_tb). Frames: good UDP frames of every kind
//   python/tools/udp_vectors makes (wrong MAC/IP/port/protocol/checksum/length), frames with rx_er, frames
//   with a flipped FCS bit; each with the preamble, SFD and FCS a real PHY delivers.
//   The TB DECODES THE UART PIN (CPB rxc cycles per bit) and checks the first stats block whose snapshot
//   was taken after the last frame: the 13 values == top_cnt.hex
//        0 mac_ok 1 mac_crc 2 mac_runt 3 mac_long 4 mac_rxer 5 mac_pre
//        6 udp_ok 7 not_mine 8 not_ip 9 csum 10 port 11 len 12 mac_err
//   Also: STEP = 3 shows the UART on led_tx (idle high), and the block layout "NN=xxxxxxxx\r\n ... \r\n".
`timescale 1ns/1ps

module top_m3_tb;
    parameter STEP = 3;
    localparam integer MAXW = 200000, NV = 13, CPB = 8;
    localparam PATH = "../../../build/sim/";

    reg clk25 = 0;
    always #20 clk25 = ~clk25;                              // 25 MHz
    reg rxc = 0;
    always #4 rxc = ~rxc;                                   // 125 MHz
    reg       ctl = 0;
    reg [3:0] rxd = 0;
    wire      led_tx;

    top_m3 #(.STEP(STEP), .SIM(1), .BAUD(125_000_000 / CPB), .STATS_PERIOD(5000)) dut (
        .clk25(clk25), .eth_rxc(rxc), .eth_rx_ctl(ctl), .eth_rxd(rxd), .led_tx(led_tx));

    reg [9:0]  in_mem [0:MAXW-1];
    reg [31:0] n_mem [0:0];
    reg [31:0] cnt_mem [0:NV-1];
    integer NW, i, errors = 0, cyc = 0, t_done = -1, checked = 0;
    always @(posedge rxc) cyc <= cyc + 1;

    task fail(input [8*40-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t %0s: dut=%0d expected=%0d", $time, what, got, exp);
        end
    endtask

    // ---------------- stimulus ----------------
    initial begin : driver
        reg [9:0] x;
        $readmemh({PATH, "top_n.hex"}, n_mem);
        NW = n_mem[0];
        if (NW > MAXW) begin $display("FAIL: vectors too big"); $finish; end
        $readmemh({PATH, "top_in.hex"}, in_mem, 0, NW - 1);
        $readmemh({PATH, "top_cnt.hex"}, cnt_mem);
        $display("top_m3_tb: STEP=%0d, %0d rxc cycles of stimulus", STEP, NW);
        wait (dut.rst_rx === 1'b0);                          // power-on reset (128 clk25 cycles) is over
        repeat (4) @(posedge rxc);
        for (i = 0; i < NW; i = i + 1) begin
            x = in_mem[i];
            @(negedge rxc); #2; rxd = x[3:0]; ctl = x[9];
            @(posedge rxc); #2; rxd = x[7:4]; ctl = x[9] ^ x[8];
        end
        @(negedge rxc); #2; ctl = 0; rxd = 0;                 // after the last word the line goes idle (not stuck at its last value)
        t_done = cyc;
        $display("  stimulus done at rxc cycle %0d", t_done);
    end

    // ---------------- UART decoder: 8N1, CPB cycles per bit, sample in the middle ----------------
    reg [7:0] line [0:15];
    integer   llen = 0, k, block_start = -1, line_start = 0, nvals = 0, nblocks = 0;
    reg [31:0] val [0:NV-1];
    reg [7:0]  ch;

    function [3:0] nib(input [7:0] c);
        nib = (c >= "a") ? c - "a" + 10 : c - "0";
    endfunction

    initial begin : uart_rx
        integer bit_i, id;
        reg [31:0] v;
        wait (dut.rst_rx === 1'b0);
        forever begin
            @(negedge led_tx);                                // start bit
            if (llen == 0) line_start = cyc;
            repeat (CPB / 2) @(posedge rxc);
            if (led_tx !== 1'b0) fail("uart: start bit glitch", led_tx, 0);
            for (bit_i = 0; bit_i < 8; bit_i = bit_i + 1) begin
                repeat (CPB) @(posedge rxc);
                ch[bit_i] = led_tx;                           // LSB first
            end
            repeat (CPB) @(posedge rxc);
            if (led_tx !== 1'b1) fail("uart: stop bit", led_tx, 1);
            if (ch != 8'h0a) begin
                if (llen < 16) line[llen] = ch;
                llen = llen + 1;
            end else begin                                    // end of line
                if (llen == 1 && line[0] == 8'h0d) begin       // blank line: block complete
                    nblocks = nblocks + 1;
                    if (nvals != NV) fail("block with wrong number of lines", nvals, NV);
                    else if (block_start > t_done + 20 && t_done >= 0) check_block;
                    block_start = -1; nvals = 0;
                end else if (llen == 12 && line[2] == "=" && line[11] == 8'h0d) begin
                    if (block_start < 0) block_start = line_start;
                    id = {nib(line[0]), nib(line[1])};
                    v = 0;
                    for (k = 3; k <= 10; k = k + 1) v = {v[27:0], nib(line[k])};
                    if (id != nvals) fail("uart: line index out of order", id, nvals);
                    if (id < NV) val[id] = v;
                    nvals = nvals + 1;
                end else fail("uart: malformed line, length", llen, 12);
                llen = 0;
            end
        end
    end

    task chk(input integer i, input [8*12-1:0] name);
        begin
            if (val[i] !== cnt_mem[i]) begin
                errors = errors + 1;
                if (errors <= 20) $display("FAIL stats[%0d] %0s: uart=%0d expected=%0d", i, name, val[i], cnt_mem[i]);
            end
        end
    endtask

    task check_block;
        begin
            chk(0, "mac_ok");   chk(1, "mac_crc");  chk(2, "mac_runt"); chk(3, "mac_long");
            chk(4, "mac_rxer"); chk(5, "mac_pre");
            chk(6, "udp_ok");   chk(7, "not_mine"); chk(8, "not_ip");   chk(9, "csum");
            chk(10, "port");    chk(11, "len");     chk(12, "mac_err");
            checked = 1;
            $display("  stats block checked (snapshot after the last frame, %0d blocks seen before it, block started at cycle %0d)",
                     nblocks - 1, block_start);
            $display("  MAC: ok %0d crc %0d runt %0d long %0d rxer %0d pre %0d", val[0], val[1], val[2], val[3], val[4], val[5]);
            $display("  UDP: ok %0d not_mine %0d not_ip %0d csum %0d port %0d len %0d mac_err %0d",
                     val[6], val[7], val[8], val[9], val[10], val[11], val[12]);
            if (errors == 0) $display("ALL PASS");
            else             $display("FAIL: %0d errors", errors);
            $finish;
        end
    endtask

    initial begin
        #(8 * 200000);
        $display("FAIL: timeout (t_done %0d, checked %0d, blocks %0d)", t_done, checked, nblocks);
        $finish;
    end
endmodule
