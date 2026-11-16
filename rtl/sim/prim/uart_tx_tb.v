// uart_tx_tb.v
//
// Testbench for uart_tx.v. uart_tx_check runs the full test list against
// one uart_tx instance; uart_tx_tb (top) runs it for CLKS_PER_BIT =
//   2   -- smallest legal value (1-bit cycle counter)
//   4   -- power of 2: an "== CLKS_PER_BIT" end-of-bit compare never fires
//   5   -- non-power of 2
//   234 -- the real board value (27 MHz / 115200 baud)
//
// Checking is done by a line monitor: a strict, cycle-exact receiver that
// samples tx at every negedge and fails on anything that isn't a clean
// 8N1 frame (start bit exactly CLKS_PER_BIT cycles, every data bit
// constant for exactly CLKS_PER_BIT cycles, stop bit >= CLKS_PER_BIT
// cycles, idle exactly 1 -- X/Z count as failures). Decoded bytes are
// compared against the bytes the driver got accepted, in order, so a lost,
// extra, or corrupted frame fails too.
//
// Tests:
//   1. tx = 1 and tx_busy = 0 during reset, tx_start during rst ignored
//   2. line idles at 1
//   3. single frames: 0x41 0x00 0xFF 0xA5 0x5A 0x01 0x80 (bit order, all-0/1)
//   4. tx_data randomized every cycle mid-frame -> byte must be latched
//   5. tx_start pulsed repeatedly while busy -> ignored, frame intact
//   6. back-to-back with tx_start held high -> stop bit never cut short
//   7. rst mid-frame -> line back to 1, busy 0, next frame clean
// A busy monitor checks every completed frame holds tx_busy high for
// exactly 10 * CLKS_PER_BIT cycles. Every send also checks tx_busy is
// high right after the accepting edge, and flips tx_data right after
// acceptance.
//
// Timing convention: DUT inputs driven with non-blocking assignments right
// after @(posedge clk), outputs checked at the following negedge.
//
// Run from rtl/sim:
//   iverilog -o uart_tx_tb.vvp uart_tx_tb.v ../src/uart_tx.v
//   vvp uart_tx_tb.vvp

`default_nettype none

module uart_tx_check #(
    parameter CLKS_PER_BIT = 4
) (
    output reg done,
    output reg [31:0] fails
);

    localparam MAX_BYTES = 32;

    reg clk;
    reg rst;
    reg tx_start;
    reg [7:0] tx_data;
    wire tx_busy;
    wire tx;

    uart_tx #(
        .CLKS_PER_BIT(CLKS_PER_BIT),
        .DATA_WIDTH(8)
    ) dut (
        .clk(clk),
        .rst(rst),
        .tx_start(tx_start),
        .tx_data(tx_data),
        .tx_busy(tx_busy),
        .tx(tx)
    );

    initial clk = 0;
    always #1 clk = ~clk;

    // bytes the DUT accepted (driver side) and bytes decoded off the line
    // (monitor side), in order
    reg [7:0] sent [0:MAX_BYTES-1];
    reg [7:0] got [0:MAX_BYTES-1];
    integer n_sent;
    integer n_got;

    integer i;
    integer j;

    // ---------------- line monitor ----------------
    reg mon_en;
    integer k;
    integer b;
    reg [7:0] byte_acc;

    always begin : monitor
        @(negedge clk);
        if (mon_en) begin
            if (rst) begin
                if (tx !== 1'b1) begin
                    $display("FAIL (CPB=%0d, t=%0t): tx = %b during reset", CLKS_PER_BIT, $time, tx);
                    fails = fails + 1;
                end
            end
            else if (tx === 1'b0) begin : frame
                // this sample is start-bit cycle 0
                for (k = 1; k < CLKS_PER_BIT; k = k + 1) begin
                    @(negedge clk);
                    if (rst) disable frame;
                    if (tx !== 1'b0) begin
                        $display("FAIL (CPB=%0d, t=%0t): start bit only %0d cycles", CLKS_PER_BIT, $time, k);
                        fails = fails + 1;
                        disable frame;
                    end
                end
                for (b = 0; b < 8; b = b + 1) begin
                    for (k = 0; k < CLKS_PER_BIT; k = k + 1) begin
                        @(negedge clk);
                        if (rst) disable frame;
                        if (k == 0)
                            byte_acc[b] = tx;
                        else if (tx !== byte_acc[b]) begin
                            $display("FAIL (CPB=%0d, t=%0t): data bit %0d changed after %0d cycles",
                                     CLKS_PER_BIT, $time, b, k);
                            fails = fails + 1;
                            disable frame;
                        end
                    end
                end
                // a stop bit shorter than CLKS_PER_BIT puts the next start
                // bit inside this window
                for (k = 0; k < CLKS_PER_BIT; k = k + 1) begin
                    @(negedge clk);
                    if (rst) disable frame;
                    if (tx !== 1'b1) begin
                        $display("FAIL (CPB=%0d, t=%0t): stop bit = %b at cycle %0d", CLKS_PER_BIT, $time, tx, k);
                        fails = fails + 1;
                        disable frame;
                    end
                end
                if (n_got < MAX_BYTES) got[n_got] = byte_acc;
                n_got = n_got + 1;
            end
            else if (tx !== 1'b1) begin
                $display("FAIL (CPB=%0d, t=%0t): idle line = %b", CLKS_PER_BIT, $time, tx);
                fails = fails + 1;
            end
        end
    end

    // ---------------- busy monitor ----------------
    // Every completed frame keeps tx_busy high for exactly 10 bit times
    // (start + 8 data + stop): a fixed frame time is what the sequencer
    // and the cycle-count determinism claim rely on. A frame cut off by
    // rst is not checked.
    integer busy_cycles;

    always @(negedge clk) begin
        if (rst) begin
            busy_cycles = 0;
        end
        else if (tx_busy === 1'b1) begin
            busy_cycles = busy_cycles + 1;
        end
        else begin
            if (busy_cycles != 0 && busy_cycles != 10 * CLKS_PER_BIT) begin
                $display("FAIL (CPB=%0d, t=%0t): tx_busy high for %0d cycles, expected %0d",
                         CLKS_PER_BIT, $time, busy_cycles, 10 * CLKS_PER_BIT);
                fails = fails + 1;
            end
            busy_cycles = 0;
        end
    end

    // ---------------- driver ----------------

    // wait for !tx_busy, offer d for exactly one cycle, check busy rose on
    // the accepting edge, then scramble tx_data (the frame must not care)
    task send;
        input [7:0] d;
        begin
            @(negedge clk);
            while (tx_busy !== 1'b0) @(negedge clk);
            @(posedge clk);
            tx_start <= 1;
            tx_data <= d;
            @(posedge clk);               // accepting edge
            tx_start <= 0;
            tx_data <= ~d;
            @(negedge clk);
            if (tx_busy !== 1'b1) begin
                $display("FAIL (CPB=%0d, t=%0t): tx_busy = %b right after accepting %h",
                         CLKS_PER_BIT, $time, tx_busy, d);
                fails = fails + 1;
            end
            sent[n_sent] = d;
            n_sent = n_sent + 1;
        end
    endtask

    task wait_idle;
        begin
            @(negedge clk);
            while (tx_busy !== 1'b0) @(negedge clk);
            // let the monitor finish the stop bit
            repeat (2 * CLKS_PER_BIT) @(negedge clk);
        end
    endtask

    initial begin
        done = 0;
        fails = 0;
        n_sent = 0;
        n_got = 0;
        mon_en = 0;

        rst = 1;
        tx_start = 0;
        tx_data = 0;

        // --- 1. reset: monitor checks tx = 1 from the first reset edge on;
        // tx_start held high during rst must not start a frame
        @(posedge clk);
        mon_en = 1;
        tx_start <= 1;
        tx_data <= 8'h00;
        repeat (3) begin
            @(negedge clk);
            if (tx_busy !== 1'b0) begin
                $display("FAIL (CPB=%0d, t=%0t): tx_busy = %b during reset", CLKS_PER_BIT, $time, tx_busy);
                fails = fails + 1;
            end
        end
        @(posedge clk);
        rst <= 0;
        tx_start <= 0;

        // --- 2. idle
        repeat (3 * CLKS_PER_BIT) @(negedge clk);

        // --- 3. single frames
        send(8'h41);
        send(8'h00);
        send(8'hFF);
        send(8'hA5);
        send(8'h5A);
        send(8'h01);
        send(8'h80);

        // --- 4. tx_data random every cycle while the frame is going out
        send(8'hC3);
        repeat (10 * CLKS_PER_BIT) begin
            @(posedge clk);
            tx_data <= $random;
        end

        // --- 5. tx_start pulses while busy (8 pulses over the first ~8 bit
        // times, all well before busy can fall) -- must be ignored
        send(8'h3C);
        repeat (8) begin
            repeat (CLKS_PER_BIT - 1) @(posedge clk);
            tx_start <= 1;
            tx_data <= 8'hEE;
            @(posedge clk);
            tx_start <= 0;
        end

        // --- 6. back-to-back, tx_start held high the whole time. Next byte
        // is presented as soon as the previous one is accepted.
        wait_idle;
        @(posedge clk);
        tx_start <= 1;
        tx_data <= 8'h11;
        for (i = 0; i < 4; i = i + 1) begin
            @(negedge clk);
            while (tx_busy !== 1'b1) @(negedge clk);    // byte i accepted
            sent[n_sent] = 8'h11 * (i + 1);
            n_sent = n_sent + 1;
            @(posedge clk);
            if (i == 3)
                tx_start <= 0;
            else
                tx_data <= 8'h11 * (i + 2);
            @(negedge clk);
            while (tx_busy !== 1'b0) @(negedge clk);
        end

        // --- 7. reset in the middle of a frame (during data bit 2)
        wait_idle;
        send(8'h96);
        repeat (3 * CLKS_PER_BIT) @(posedge clk);
        rst <= 1;
        @(posedge clk);                   // reset edge
        @(negedge clk);
        if (tx_busy !== 1'b0) begin
            $display("FAIL (CPB=%0d, t=%0t): tx_busy = %b after mid-frame reset", CLKS_PER_BIT, $time, tx_busy);
            fails = fails + 1;
        end
        @(posedge clk);
        rst <= 0;
        n_sent = n_sent - 1;              // 0x96 was aborted, never expected
        send(8'h69);                      // clean frame after abort

        // --- compare everything that went out
        wait_idle;
        if (n_got !== n_sent) begin
            $display("FAIL (CPB=%0d): decoded %0d frames, expected %0d", CLKS_PER_BIT, n_got, n_sent);
            fails = fails + 1;
        end
        for (j = 0; j < n_sent && j < n_got; j = j + 1) begin
            if (got[j] !== sent[j]) begin
                $display("FAIL (CPB=%0d): frame %0d = %h, expected %h", CLKS_PER_BIT, j, got[j], sent[j]);
                fails = fails + 1;
            end
        end

        done = 1;
    end

endmodule


module uart_tx_tb;

    wire done2, done4, done5, done234;
    wire [31:0] fails2, fails4, fails5, fails234;

    uart_tx_check #(.CLKS_PER_BIT(2))   c2   (.done(done2),   .fails(fails2));
    uart_tx_check #(.CLKS_PER_BIT(4))   c4   (.done(done4),   .fails(fails4));
    uart_tx_check #(.CLKS_PER_BIT(5))   c5   (.done(done5),   .fails(fails5));
    uart_tx_check #(.CLKS_PER_BIT(234)) c234 (.done(done234), .fails(fails234));

    // safety net -- fails loudly instead of hanging forever (a DUT stuck
    // in a state never finishes its checker)
    initial begin
        #500000;
        $display("FAIL: timed out (done: cpb2=%b cpb4=%b cpb5=%b cpb234=%b)",
                 done2, done4, done5, done234);
        $finish;
    end

    initial begin
        wait (done2 && done4 && done5 && done234);
        if (fails2 + fails4 + fails5 + fails234 == 0)
            $display("ALL PASS");
        $finish;
    end

endmodule

`default_nettype wire
