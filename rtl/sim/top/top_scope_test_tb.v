// top_scope_test_tb -- checks the frequencies and the skew-free mode of top_scope_test.
// Run: rtl/sim/run_tests.sh top_scope_test   (MODE=0: distinct frequencies | MODE=1: all pins identical)
`timescale 1ns/1ps

module top_scope_test_tb;
    parameter MODE = 0;

    reg clk25 = 0;
    always #20 clk25 = ~clk25;          // 25 MHz
    wire uart_tx, probe;
    wire [2:0] dbg;
    top_scope_test #(.MODE(MODE)) dut (.clk25(clk25), .btn_n(1'b1), .uart_tx(uart_tx), .probe(probe), .dbg(dbg));

    integer errors = 0;
    integer cycles = 0;
    integer last_edge [0:3];
    integer period [0:3];
    reg [3:0] prev;
    wire [3:0] pins = {dbg, probe};
    integer k;

    initial begin
        for (k = 0; k < 4; k = k + 1) begin last_edge[k] = -1; period[k] = 0; end
        prev = 4'bx;
    end

    // measure the time between two rising edges of each pin, in clk25 cycles
    always @(posedge clk25) begin
        cycles <= cycles + 1;
        prev <= pins;
        for (k = 0; k < 4; k = k + 1)
            if (prev[k] === 1'b0 && pins[k] === 1'b1) begin
                if (last_edge[k] >= 0) period[k] = cycles - last_edge[k];
                last_edge[k] = cycles;
            end
        if (MODE == 1 && prev !== 4'bx && !(pins === 4'b0000 || pins === 4'b1111)) begin
            errors = errors + 1;
            $display("FAIL: pins differ in MODE 1: %b", pins);
        end
        if (uart_tx !== 1'b1) begin errors = errors + 1; $display("FAIL: uart_tx not idle"); end
    end

    task expect_period(input integer pin, input integer want);
        begin
            if (period[pin] != want) begin
                errors = errors + 1;
                $display("FAIL: pin %0d period %0d clk25 cycles, expected %0d", pin, period[pin], want);
            end
        end
    endtask

    initial begin
        #(40 * 70000);
        if (MODE == 0) begin
            expect_period(0, 2048);     // probe  = cnt[10]
            expect_period(1, 4096);     // dbg[0] = cnt[11]
            expect_period(2, 8192);     // dbg[1] = cnt[12]
            expect_period(3, 16);       // dbg[2] = cnt[3]
        end else begin
            for (k = 0; k < 4; k = k + 1) expect_period(k, 1024);
        end
        if (errors == 0) $display("ALL PASS");
        $finish;
    end
endmodule
