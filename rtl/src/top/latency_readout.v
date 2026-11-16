`timescale 1ns/1ps
// FIX: split out of rtl/top_v2.v (spec: docs/specs/top_v2.md section 3); pseudocode -> Verilog.
module latency_readout #(
    parameter TS_W = 32,
    parameter NB = 16,                          // histogram bins
    parameter BIN_SHIFT = 2                     // bin width = 2**BIN_SHIFT cycles
)(
    input  wire            clk,
    input  wire            rst,
    input  wire            done_valid,
    input  wire [TS_W-1:0] done_ts_in,
    input  wire [TS_W-1:0] done_ts_out,
    output reg  [31:0]     n,                   // messages measured
    output reg  [31:0]     lat_min,             // reset to all ones
    output reg  [31:0]     lat_max,
    output reg  [47:0]     lat_sum,             // mean = sum / n, computed in Python (no divider in hardware)
    output reg  [NB*32-1:0] hist                // bin k = latencies in [k<<BIN_SHIFT, (k+1)<<BIN_SHIFT); last bin = everything above
);
    wire [TS_W-1:0] lat = done_ts_out - done_ts_in;      // modulo 2**TS_W: right across one wrap

    // FIX: `k = ...; if k > NB-1: k = NB-1` is a variable assigned inside a clocked block in the
    //      pseudocode. As a wire it is plain combinational logic (a shift and a compare), no extra flop.
    wire [TS_W-1:0] bin_raw = lat >> BIN_SHIFT;
    wire [31:0]     k       = (bin_raw > NB - 1) ? NB - 1 : bin_raw;

    integer j;
    always @(posedge clk) begin
        if (rst) begin
            n <= 0;
            lat_min <= 32'hFFFF_FFFF;
            lat_max <= 0;
            lat_sum <= 0;
            hist <= 0;
        end
        else if (done_valid) begin
            n <= n + 1;
            lat_sum <= lat_sum + lat;
            if (lat < lat_min) lat_min <= lat;
            if (lat > lat_max) lat_max <= lat;
            // note: same as hist[k*32 +: 32] <= ... + 1; the loop just makes the hardware visible
            //       (NB adders, each enabled when its bin is hit).
            for (j = 0; j < NB; j = j + 1)
                if (k == j) hist[j*32 +: 32] <= hist[j*32 +: 32] + 1;
        end
    end
endmodule
