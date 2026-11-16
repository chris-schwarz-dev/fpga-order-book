// uart_rx_tb.v
//
// Testbench for uart_rx.v. uart_rx_check runs the full test list against
// one uart_rx instance; uart_rx_tb (top) runs it for
//   CLKS_PER_BIT = 4   (sender drift +-2%)
//   CLKS_PER_BIT = 5   (+-2%, odd: HALF_BIT rounds down)
//   CLKS_PER_BIT = 16  (+-3%)
//   CLKS_PER_BIT = 234 (+-4%, the real board value, 27 MHz / 115200)
// CLKS_PER_BIT = 2 is not run: with an asynchronous line, half a bit is
// one cycle, which is less than the sampling uncertainty of the input.
//
// The line is driven by either
//   - a behavioral sender model: timing in simulation time units, not
//     clock cycles, so it can run at any baud (fast/slow sender), and
//     each frame starts at a different phase relative to clk -- the
//     line is asynchronous, like the real pin; or
//   - the (already tested) uart_tx, for a loopback test.
//
// A monitor records every rx_valid pulse, and fails on: rx_valid or
// rx_error longer than one cycle, X on either, anything but 0 on either
// during reset, and rx_data changing without rx_valid. Decoded bytes are
// compared in order against the bytes sent.
//
// Tests:
//   1. single frames at the exact rate: 41 00 FF A5 5A 01 80
//   2. back-to-back frames (stop bit exactly 1 bit, no idle gap)
//   3. back-to-back, sender DRIFT% fast (stop bit shortest in real time)
//   4. back-to-back, sender DRIFT% slow
//   5. glitch shorter than half a bit -> ignored (no valid, no error)
//   6. framing error (stop bit = 0) -> one rx_error pulse, byte not
//      delivered. A phantom 0xFF right after is tolerated with a NOTE:
//      the low stop bit looks like a new start bit to a receiver that
//      goes straight back to IDLE (known v1 limit).
//   7. rst in the middle of a frame -> no output, next frame clean
//   8. loopback from uart_tx, 16 frames back-to-back
//
// Clock period is 100 time units (always #50), so fractional bit times
// for the drifted sender are whole numbers.
//
// Run from rtl/sim:
//   iverilog -o uart_rx_tb.vvp uart_rx_tb.v ../src/uart_rx.v ../src/uart_tx.v
//   vvp uart_rx_tb.vvp

`default_nettype none

module uart_rx_check #(
    parameter CLKS_PER_BIT = 4,
    parameter DRIFT = 2               // sender baud error for tests 3/4, in %
) (
    output reg done,
    output reg [31:0] fails
);

    localparam CLK_PERIOD = 100;
    localparam BIT = CLKS_PER_BIT * CLK_PERIOD;
    localparam BIT_FAST = CLKS_PER_BIT * (100 - DRIFT);
    localparam BIT_SLOW = CLKS_PER_BIT * (100 + DRIFT);
    localparam HALF = CLKS_PER_BIT / 2;
    localparam GLITCH = (HALF / 2 > 1) ? HALF / 2 : 1;    // in clock cycles
    localparam MAX_BYTES = 64;

    reg clk;
    reg rst;

    reg model_line;
    reg loop;

    reg tx_start;
    reg [7:0] tx_data;
    wire tx_busy;
    wire tx_line;

    wire rx_line = loop ? tx_line : model_line;

    wire rx_busy;
    wire [7:0] rx_data;
    wire rx_error;
    wire rx_valid;

    uart_rx #(
        .DATA_WIDTH(8),
        .CLKS_PER_BIT(CLKS_PER_BIT)
    ) dut (
        .clk(clk),
        .rst(rst),
        .rx_pin(rx_line),
        .rx_busy(rx_busy),
        .rx_data(rx_data),
        .rx_error(rx_error),
        .rx_valid(rx_valid)
    );

    uart_tx #(
        .CLKS_PER_BIT(CLKS_PER_BIT),
        .DATA_WIDTH(8)
    ) sender (
        .clk(clk),
        .rst(rst),
        .tx_start(tx_start),
        .tx_data(tx_data),
        .tx_busy(tx_busy),
        .tx(tx_line)
    );

    initial clk = 0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    reg [7:0] sent [0:MAX_BYTES-1];
    reg [7:0] got [0:MAX_BYTES-1];
    integer n_sent;
    integer n_got;
    integer n_err;
    integer n_frames;                 // model frames sent, varies the phase

    integer i;
    integer j;
    integer before_got;
    integer before_err;

    // ---------------- output monitor ----------------
    reg mon_en;
    reg prev_valid;
    reg prev_error;
    reg have_data;
    reg [7:0] last_data;

    always @(negedge clk) begin
        if (mon_en) begin
            if (rst) begin
                if (rx_valid !== 1'b0 || rx_error !== 1'b0) begin
                    $display("FAIL (CPB=%0d, t=%0t): rx_valid=%b rx_error=%b during reset",
                             CLKS_PER_BIT, $time, rx_valid, rx_error);
                    fails = fails + 1;
                end
                prev_valid = 0;
                prev_error = 0;
            end
            else begin
                if (rx_valid !== 1'b0 && rx_valid !== 1'b1) begin
                    $display("FAIL (CPB=%0d, t=%0t): rx_valid = %b", CLKS_PER_BIT, $time, rx_valid);
                    fails = fails + 1;
                end
                if (rx_error !== 1'b0 && rx_error !== 1'b1) begin
                    $display("FAIL (CPB=%0d, t=%0t): rx_error = %b", CLKS_PER_BIT, $time, rx_error);
                    fails = fails + 1;
                end

                if (rx_valid === 1'b1) begin
                    if (prev_valid) begin
                        $display("FAIL (CPB=%0d, t=%0t): rx_valid high for more than one cycle",
                                 CLKS_PER_BIT, $time);
                        fails = fails + 1;
                    end
                    else begin
                        if (n_got < MAX_BYTES) got[n_got] = rx_data;
                        n_got = n_got + 1;
                    end
                    last_data = rx_data;
                    have_data = 1;
                end
                else if (have_data && rx_data !== last_data) begin
                    $display("FAIL (CPB=%0d, t=%0t): rx_data changed %h -> %h without rx_valid",
                             CLKS_PER_BIT, $time, last_data, rx_data);
                    fails = fails + 1;
                    last_data = rx_data;
                end

                if (rx_error === 1'b1) begin
                    if (prev_error) begin
                        $display("FAIL (CPB=%0d, t=%0t): rx_error high for more than one cycle",
                                 CLKS_PER_BIT, $time);
                        fails = fails + 1;
                    end
                    else
                        n_err = n_err + 1;
                end

                prev_valid = (rx_valid === 1'b1);
                prev_error = (rx_error === 1'b1);
            end
        end
    end

    // ---------------- sender model ----------------

    // start the next frame at a phase relative to clk that differs from
    // frame to frame and never lands on a clock edge
    task align;
        begin
            @(posedge clk);
            #(7 + (n_frames * 29) % 86);
        end
    endtask

    // one 8N1 frame, LSB first; bit_t in time units; stop_val 0 forces a
    // framing error. Returns right at the end of the stop bit, so frames
    // sent back to back have no idle gap.
    task frame;
        input [7:0] d;
        input integer bit_t;
        input stop_val;
        integer k;
        begin
            n_frames = n_frames + 1;
            model_line = 0;
            #(bit_t);
            for (k = 0; k < 8; k = k + 1) begin
                model_line = d[k];
                #(bit_t);
            end
            model_line = stop_val;
            #(bit_t);
            model_line = 1;
        end
    endtask

    task expect_byte;
        input [7:0] d;
        begin
            sent[n_sent] = d;
            n_sent = n_sent + 1;
        end
    endtask

    // single frame, exact rate, followed by idle
    task send_one;
        input [7:0] d;
        begin
            align;
            frame(d, BIT, 1);
            expect_byte(d);
            #(2 * BIT);
        end
    endtask

    // 5 frames back to back at bit time bit_t
    task send_burst;
        input integer bit_t;
        begin
            align;
            frame(8'hC3, bit_t, 1);
            frame(8'h3C, bit_t, 1);
            frame(8'h96, bit_t, 1);
            frame(8'h69, bit_t, 1);
            frame(8'hE7, bit_t, 1);
            expect_byte(8'hC3);
            expect_byte(8'h3C);
            expect_byte(8'h96);
            expect_byte(8'h69);
            expect_byte(8'hE7);
            #(2 * BIT);
        end
    endtask

    initial begin
        done = 0;
        fails = 0;
        n_sent = 0;
        n_got = 0;
        n_err = 0;
        n_frames = 0;
        mon_en = 0;
        prev_valid = 0;
        prev_error = 0;
        have_data = 0;
        last_data = 0;

        rst = 1;
        model_line = 1;
        loop = 0;
        tx_start = 0;
        tx_data = 0;

        @(posedge clk);
        mon_en = 1;
        repeat (3) @(posedge clk);
        rst <= 0;
        repeat (2 * CLKS_PER_BIT) @(posedge clk);

        // --- 1. single frames, exact rate
        send_one(8'h41);
        send_one(8'h00);
        send_one(8'hFF);
        send_one(8'hA5);
        send_one(8'h5A);
        send_one(8'h01);
        send_one(8'h80);

        // --- 2/3/4. back to back: exact, fast sender, slow sender
        send_burst(BIT);
        send_burst(BIT_FAST);
        send_burst(BIT_SLOW);

        // --- 5. glitch shorter than half a bit
        before_got = n_got;
        before_err = n_err;
        align;
        model_line = 0;
        #(GLITCH * CLK_PERIOD);
        model_line = 1;
        #(12 * BIT);                  // a glitch taken as a start bit shows up ~9.5 bits later
        if (n_got != before_got || n_err != before_err) begin
            $display("FAIL (CPB=%0d, t=%0t): %0d-cycle glitch produced %0d byte(s), %0d error(s)",
                     CLKS_PER_BIT, $time, GLITCH, n_got - before_got, n_err - before_err);
            fails = fails + 1;
        end
        send_one(8'h5A);              // receiver still fine afterwards

        // --- 6. framing error
        before_got = n_got;
        before_err = n_err;
        align;
        frame(8'hA5, BIT, 0);
        #(12 * BIT);                  // long enough for a phantom frame to finish
        if (n_err != before_err + 1) begin
            $display("FAIL (CPB=%0d, t=%0t): framing error gave %0d rx_error pulse(s), expected 1",
                     CLKS_PER_BIT, $time, n_err - before_err);
            fails = fails + 1;
        end
        if (n_got == before_got + 1 && got[before_got] === 8'hFF) begin
            $display("NOTE (CPB=%0d): phantom 0xFF after the framing error (low stop bit re-read as a start bit)",
                     CLKS_PER_BIT);
            n_got = before_got;
        end
        else if (n_got != before_got) begin
            $display("FAIL (CPB=%0d, t=%0t): framing error delivered %0d byte(s), first = %h",
                     CLKS_PER_BIT, $time, n_got - before_got, got[before_got]);
            fails = fails + 1;
            n_got = before_got;
        end
        n_err = before_err;           // the one expected error is accounted for
        send_one(8'h3C);              // clean frame after the error

        // --- 7. reset during data bit 3 of a frame, released after the
        // frame is over
        before_got = n_got;
        align;
        fork
            frame(8'h81, BIT, 1);
            begin
                repeat (4 * CLKS_PER_BIT) @(posedge clk);
                rst <= 1;
            end
        join
        #(BIT);
        @(posedge clk);
        rst <= 0;
        #(BIT);
        if (n_got != before_got) begin
            $display("FAIL (CPB=%0d, t=%0t): frame interrupted by rst still delivered %0d byte(s)",
                     CLKS_PER_BIT, $time, n_got - before_got);
            fails = fails + 1;
            n_got = before_got;
        end
        send_one(8'h7E);

        // --- 8. loopback: uart_tx -> uart_rx, tx_start held high
        loop = 1;
        @(posedge clk);
        tx_start <= 1;
        tx_data <= 8'h03;
        for (i = 0; i < 16; i = i + 1) begin
            @(negedge clk);
            while (tx_busy !== 1'b1) @(negedge clk);
            expect_byte(8'h03 + 8'h1D * i);
            @(posedge clk);
            if (i == 15)
                tx_start <= 0;
            else
                tx_data <= 8'h03 + 8'h1D * (i + 1);
            @(negedge clk);
            while (tx_busy !== 1'b0) @(negedge clk);
        end
        #(2 * BIT);
        loop = 0;

        // --- compare
        if (n_err != 0) begin
            $display("FAIL (CPB=%0d): %0d unexpected rx_error pulse(s)", CLKS_PER_BIT, n_err);
            fails = fails + 1;
        end
        if (n_got != n_sent) begin
            $display("FAIL (CPB=%0d): received %0d bytes, expected %0d", CLKS_PER_BIT, n_got, n_sent);
            fails = fails + 1;
        end
        for (j = 0; j < n_sent && j < n_got; j = j + 1) begin
            if (got[j] !== sent[j]) begin
                $display("FAIL (CPB=%0d): byte %0d = %h, expected %h", CLKS_PER_BIT, j, got[j], sent[j]);
                fails = fails + 1;
            end
        end

        done = 1;
    end

endmodule


module uart_rx_tb;

    wire done4, done5, done16, done234;
    wire [31:0] fails4, fails5, fails16, fails234;

    uart_rx_check #(.CLKS_PER_BIT(4),   .DRIFT(2)) c4   (.done(done4),   .fails(fails4));
    uart_rx_check #(.CLKS_PER_BIT(5),   .DRIFT(2)) c5   (.done(done5),   .fails(fails5));
    uart_rx_check #(.CLKS_PER_BIT(16),  .DRIFT(3)) c16  (.done(done16),  .fails(fails16));
    uart_rx_check #(.CLKS_PER_BIT(234), .DRIFT(4)) c234 (.done(done234), .fails(fails234));

    // safety net -- fails loudly instead of hanging forever
    initial begin
        #50000000;
        $display("FAIL: timed out (done: cpb4=%b cpb5=%b cpb16=%b cpb234=%b)",
                 done4, done5, done16, done234);
        $finish;
    end

    initial begin
        wait (done4 && done5 && done16 && done234);
        if (fails4 + fails5 + fails16 + fails234 == 0)
            $display("ALL PASS");
        $finish;
    end

endmodule

`default_nettype wire
