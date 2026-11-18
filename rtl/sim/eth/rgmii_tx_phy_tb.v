// rgmii_tx_phy_tb -- bench for rtl/src/eth/rgmii_tx_phy.v, SIM = 1 model (spec: docs/specs/eth_tx.md section 3)
// Run: rtl/sim/run_tests.sh rgmii_tx_phy
//
// Random {tx_en, tx_er, tx_data} every cycle. A receiver like the PHY's samples the pins 2 ns after each txc
// edge (= the PHY's internal TX delay): rising -> {ctl, txd} = {tx_en, data[3:0]}, falling -> {tx_en ^ tx_er,
// data[7:4]}. Checks: every (rise, fall) pair belongs to ONE input byte, 1 cycle after it was presented;
// txc is a 50 % clock in phase with clk125 (TXC_SHIFT = 0).
// Loopback: the pins also feed rgmii_rx_phy (SIM) with rxc = txc delayed 2 ns, data undelayed -> rx_data/rx_dv/rx_er must
// reproduce the input stream (fixed latency, found once and then held).
`timescale 1ns/1ps

module rgmii_tx_phy_tb;
    localparam NW = 5000;

    reg clk = 0;
    always #4 clk = ~clk;

    reg  [7:0] tx_data = 0;
    reg        tx_en = 0, tx_er = 0;
    wire       txc, ctl;
    wire [3:0] txd;

    rgmii_tx_phy #(.SIM(1)) dut (.clk125(clk), .clk125_90(clk), .tx_data(tx_data), .tx_en(tx_en), .tx_er(tx_er),
        .rgmii_txc(txc), .rgmii_tx_ctl(ctl), .rgmii_txd(txd));

    // PHY-side view: txc delayed by 2 ns (the internal TX delay), so it samples mid-eye
    wire       rxc_d;  wire ctl_d;  wire [3:0] txd_d;
    assign #2 rxc_d = txc;
    assign ctl_d = ctl;                             // only the CLOCK is delayed (PHY TX delay), data is not
    assign txd_d = txd;
    wire       rx_clk, rx_dv, rx_er;  wire [7:0] rx_data;
    rgmii_rx_phy #(.SIM(1)) u_rx (.rgmii_rxc(rxc_d), .rgmii_rx_ctl(ctl_d), .rgmii_rxd(txd_d),
        .rx_clk(rx_clk), .rx_data(rx_data), .rx_dv(rx_dv), .rx_er(rx_er));

    integer errors = 0, n = 0, i;
    task fail(input [8*40-1:0] what, input integer got, input integer exp);
        begin
            errors = errors + 1;
            if (errors <= 20) $display("FAIL t=%0t %0s: dut=%h expected=%h", $time, what, got, exp);
        end
    endtask

    reg [9:0] hist [0:NW+10];                       // {en, er, data} presented in cycle i
    integer seed = 3;
    initial begin
        for (i = 0; i < NW; i = i + 1) begin
            @(negedge clk);
            tx_data = $random(seed); tx_en = $random(seed); tx_er = (($random(seed) & 7) == 0);
            hist[i] = {tx_en, tx_er, tx_data};
        end
    end

    // pin checker: the rising edge of cycle i+1 shows byte i (index counted from the first posedge after it)
    integer k = 0;
    reg [4:0] rise;
    always @(posedge clk) begin
        #2;
        if (k >= 1 && k <= NW) begin
            rise = {ctl, txd};
            if (rise !== {hist[k-1][9], hist[k-1][3:0]}) fail("rise nibble/ctl", rise, {hist[k-1][9], hist[k-1][3:0]});
            if (txc !== 1'b1) fail("txc high after rising edge", txc, 1);
        end
        k = k + 1;
    end
    always @(negedge clk) begin
        #2;
        if (k >= 2 && k <= NW) begin
            if ({ctl, txd} !== {hist[k-2][9] ^ hist[k-2][8], hist[k-2][7:4]})
                fail("fall nibble/ctl", {ctl, txd}, {hist[k-2][9] ^ hist[k-2][8], hist[k-2][7:4]});
            if (txc !== 1'b0) fail("txc low after falling edge", txc, 0);
            n = n + 1;
        end
    end

    // loopback through rgmii_rx_phy: record its output, then find ONE latency that explains all of it
    // (rx_dv = rising ctl = en, rx_er = rise ^ fall = er)
    reg [9:0] rxs [0:NW+40];
    integer rc = 0, L, ok, lat = -99;
    always @(posedge rx_clk) begin
        if (rc <= NW + 40) rxs[rc] = {rx_dv, rx_er, rx_data};
        rc = rc + 1;
    end
    task check_loopback;
        begin
            for (L = -10; L < 10 && lat == -99; L = L + 1) begin
                ok = 1;
                for (i = 20; i < NW - 20; i = i + 1)
                    if (rxs[i + L] !== hist[i]) ok = 0;
                if (ok) lat = L;
            end
            if (lat == -99) fail("loopback: no fixed latency reproduces the stream", 0, 1);
            else $display("  loopback through rgmii_rx_phy: stream reproduced, rx sample index - tx cycle index = %0d (constant)", lat);
        end
    endtask

    initial begin
        #(8 * (NW + 20));
        if (n != NW - 1) fail("pairs checked", n, NW - 1);
        check_loopback;
        $display("rgmii_tx_phy_tb: %0d (rise, fall) pairs checked", n);
        if (errors == 0) $display("ALL PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
