// rgmii_rx_phy_tb -- self-checking testbench for rtl/src/eth/rgmii_rx_phy.v (SIM = 1) + eth_mac behind it
// Run: rtl/sim/run_tests.sh rgmii_rx_phy   (PRE: python -m tools.rgmii_vectors -> build/sim/rgmii_*.hex)
//
// What is driven: one word {dv, er, data} per rxc cycle from rgmii_in.hex, turned into DDR like this
//     rising edge  : rxd = data[3:0]   ctl = dv          falling edge : rxd = data[7:4]   ctl = dv ^ er
//   Data changes HALF-WAY between two sampling edges (2 ns before each edge), which is what the 2 ns delay
//   (DELAYG) achieves on the board. Idle words carry random data/er: the PHY's in-band status.
// What is checked
//   1  PHY alone: the output {dv, er, data} sequence == the input sequence, delayed by a constant L cycles
//      (L is measured, then checked to be 1..4). data only where dv = 1; er and dv always. So a swapped
//      nibble, a rise/fall pair split across two bytes, or a wrong rx_er/rx_dv shows up in word 1.
//   2  PHY -> eth_mac: the six MAC counters at the end == rgmii_cnt.hex (ok crc runt long rxer pre), i.e.
//      real frames with FCS (python/net/frames CRC) survive the DDR round trip, bad ones are rejected.
`timescale 1ns/1ps

module rgmii_rx_phy_tb;
    localparam integer MAXW = 200000;
    localparam PATH = "../../../build/sim/";

    reg rxc = 0;
    always #4 rxc = ~rxc;                                   // 125 MHz
    reg       ctl = 0;
    reg [3:0] rxd = 0;
    wire       rx_clk, rx_dv, rx_er;
    wire [7:0] rx_data;

    rgmii_rx_phy #(.SIM(1)) dut (.rgmii_rxc(rxc), .rgmii_rx_ctl(ctl), .rgmii_rxd(rxd),
        .rx_clk(rx_clk), .rx_data(rx_data), .rx_dv(rx_dv), .rx_er(rx_er));

    reg rst = 1;
    wire [7:0] m_data;  wire m_valid, m_sop, m_eop, m_err;
    wire [31:0] cnt_ok, cnt_crc, cnt_runt, cnt_long, cnt_rxer, cnt_pre;
    eth_mac #(.CNT_W(32)) mac (.clk(rx_clk), .rst(rst), .rx_data(rx_data), .rx_dv(rx_dv), .rx_er(rx_er),
        .out_data(m_data), .out_valid(m_valid), .out_sop(m_sop), .out_eop(m_eop), .out_err(m_err),
        .cnt_ok(cnt_ok), .cnt_crc(cnt_crc), .cnt_runt(cnt_runt), .cnt_long(cnt_long),
        .cnt_rxer(cnt_rxer), .cnt_pre(cnt_pre));

    reg [9:0]  in_mem  [0:MAXW-1];
    reg [9:0]  out_mem [0:MAXW+15];
    reg [31:0] n_mem [0:0];
    reg [31:0] cnt_mem [0:5];
    integer NW, ncount = 0, errors = 0, i, L, first_in, first_out, frames_seen = 0;

    task fail(input [8*40-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t %0s: dut=%0h expected=%0h", $time, what, got, exp);
        end
    endtask

    // sampler: one output word per rxc cycle, taken at the falling edge (nothing changes there)
    always @(negedge rxc) begin
        out_mem[ncount] = {rx_dv, rx_er, rx_data};
        ncount = ncount + 1;
    end
    always @(posedge rx_clk) if (m_valid && m_sop) frames_seen = frames_seen + 1;

    initial begin : driver
        reg [9:0] x;
        $readmemh({PATH, "rgmii_n.hex"}, n_mem);
        NW = n_mem[0];
        if (NW > MAXW) begin $display("FAIL: vectors too big"); $finish; end
        $readmemh({PATH, "rgmii_in.hex"}, in_mem, 0, NW - 1);
        $readmemh({PATH, "rgmii_cnt.hex"}, cnt_mem);
        $display("rgmii_rx_phy_tb: %0d rxc cycles of stimulus", NW);
        repeat (3) @(posedge rxc);
        rst = 0;
        for (i = 0; i < NW; i = i + 1) begin
            x = in_mem[i];
            @(negedge rxc); #2; rxd = x[3:0]; ctl = x[9];
            @(posedge rxc); #2; rxd = x[7:4]; ctl = x[9] ^ x[8];
        end
        @(negedge rxc); #2; ctl = 0; rxd = 0;                 // after the last word the line goes idle (not stuck at its last value)
        repeat (12) @(negedge rxc);
        check;
        $finish;
    end

    // The driver starts after 3 posedges, so input word k is put on the wire at negedge index SETUP + k
    // (SETUP = 2). L - SETUP = delay in rxc cycles from "word on the wire" to "word on rx_data".
    localparam integer SETUP = 2;
    task check;
        integer k;
        reg [9:0] e, g;
        begin
            first_in = -1; first_out = -1;
            for (k = 0; k < NW && first_in < 0; k = k + 1) if (in_mem[k][9]) first_in = k;
            for (k = 0; k < ncount && first_out < 0; k = k + 1) if (out_mem[k][9] === 1'b1) first_out = k;
            L = first_out - first_in;
            $display("  MEASURED: first frame byte = word %0d, first rx_dv = 1 at sample %0d -> pipeline %0d rxc cycles (wire -> rx_data)",
                     first_in, first_out, L - SETUP);
            if (first_in < 0 || first_out < 0) fail("no frame seen", first_out, first_in);
            else begin
                if (L - SETUP < 1 || L - SETUP > 4) fail("pipeline delay out of 1..4 cycles", L - SETUP, 1);
                for (k = 0; k < NW; k = k + 1) begin
                    e = in_mem[k];
                    g = out_mem[k + L];
                    if (g[9] !== e[9] || g[8] !== e[8] || (e[9] && g[7:0] !== e[7:0])) begin
                        fail("PHY output word differs (see next line)", k, 0);
                        $display("     word %0d: out dv %b er %b data %h   expected dv %b er %b data %h",
                                 k, g[9], g[8], g[7:0], e[9], e[8], e[7:0]);
                        k = NW;                              // the first mismatch is enough
                    end
                end
            end
            if (cnt_ok   != cnt_mem[0]) fail("MAC cnt_ok",   cnt_ok,   cnt_mem[0]);
            if (cnt_crc  != cnt_mem[1]) fail("MAC cnt_crc",  cnt_crc,  cnt_mem[1]);
            if (cnt_runt != cnt_mem[2]) fail("MAC cnt_runt", cnt_runt, cnt_mem[2]);
            if (cnt_long != cnt_mem[3]) fail("MAC cnt_long", cnt_long, cnt_mem[3]);
            if (cnt_rxer != cnt_mem[4]) fail("MAC cnt_rxer", cnt_rxer, cnt_mem[4]);
            if (cnt_pre  != cnt_mem[5]) fail("MAC cnt_pre",  cnt_pre,  cnt_mem[5]);
            $display("  MAC counters: ok %0d crc %0d runt %0d long %0d rxer %0d pre %0d (%0d frames reached the MAC output)",
                     cnt_ok, cnt_crc, cnt_runt, cnt_long, cnt_rxer, cnt_pre, frames_seen);
            if (errors == 0) $display("ALL PASS");
            else             $display("FAIL: %0d errors", errors);
        end
    endtask

    initial begin #(8 * (200000 + 100)); $display("FAIL: timeout"); $finish; end
endmodule
