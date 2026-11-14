// crc32_byte_tb -- self-checking testbench for rtl/src/eth/crc32_byte.v
// Run: rtl/sim/run_tests.sh crc32_byte        Seed: vvp ... +SEED=<n>
//
// How it checks
//   1. Known answer: register from FFFFFFFF over ASCII "123456789", complemented, must be 0xCBF43926
//      (the standard CRC-32 "check" value; same number zlib.crc32 gives). Independent of this TB's model.
//   2. Residue: random frames of 0/1/60/1514 bytes; FCS = ~register, appended LSB first; the register
//      over frame + FCS must end at 0xDEBB20E3 -- the constant eth_mac compares against.
//   3. Random: 100000 (crc_in, data) pairs vs a bit-serial reference function in this TB.
//   4. Corners: all-zero and all-one inputs, every single data bit alone.
`timescale 1ns/1ps

module crc32_byte_tb;
    reg  [31:0] crc_in = 0;
    reg  [7:0]  data = 0;
    wire [31:0] crc_out;

    crc32_byte dut (.crc_in(crc_in), .data(data), .crc_out(crc_out));

    integer seed = 1, errors = 0;

    task fail(input [8*14-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL t=%0t %0s: dut=%0h expected=%0h", $time, what, got, exp);
        end
    endtask

    // bit-serial reference (reflected CRC-32, poly 0xEDB88320), one byte, no init / final xor
    function [31:0] crc_ref(input [31:0] c_in, input [7:0] b);
        integer k;
        reg [31:0] c;
        begin
            c = c_in ^ {24'b0, b};
            for (k = 0; k < 8; k = k + 1) c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
            crc_ref = c;
        end
    endfunction

    // apply one byte to the DUT, compare with the reference, return the DUT's result
    reg [31:0] r;
    task step(input [31:0] c, input [7:0] b, output [31:0] res);
        begin
            crc_in = c; data = b;
            #1;
            if (crc_out !== crc_ref(c, b)) fail("crc_out", crc_out, crc_ref(c, b));
            res = crc_out;
        end
    endtask

    reg [8*9-1:0] check_str = "123456789";
    reg [31:0] c, fcs;
    integer i, n, li;
    integer lens [0:3];

    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("crc32_byte_tb SEED=%0d", seed);
        lens[0] = 0; lens[1] = 1; lens[2] = 60; lens[3] = 1514;

        // 1. known answer
        c = 32'hFFFFFFFF;
        for (i = 0; i < 9; i = i + 1) step(c, check_str[8*(8-i) +: 8], c);
        if (~c !== 32'hCBF43926) fail("check value", ~c, 32'hCBF43926);

        // 2. residue over frame + its own FCS
        for (li = 0; li < 4; li = li + 1) begin
            c = 32'hFFFFFFFF;
            for (i = 0; i < lens[li]; i = i + 1) step(c, $random(seed), c);
            fcs = ~c;
            for (i = 0; i < 4; i = i + 1) step(c, fcs[8*i +: 8], c);      // LSB first
            if (c !== 32'hDEBB20E3) fail("residue", c, 32'hDEBB20E3);
        end

        // 3. random pairs
        for (n = 0; n < 100000; n = n + 1) step($random(seed), $random(seed), r);

        // 4. corners
        step(32'h0, 8'h00, r);
        if (r !== 32'h0) fail("zero in", r, 0);
        step(32'hFFFFFFFF, 8'hFF, r);
        for (i = 0; i < 8; i = i + 1) step(32'h0, 8'h01 << i, r);
        for (i = 0; i < 32; i = i + 1) step(32'h1 << i, 8'h00, r);

        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
