// bit_sync -- multi-flop synchroniser for a single-bit LEVEL signal (spec: docs/specs/async_fifo.md)
//
// d_in:    asynchronous to clk; must come straight from a flop in the source domain
//          (no combinational logic in front) and stay stable for several clk cycles.
//          NOT for pulses shorter than a clk period, NOT for buses.
// q_out:   d_in delayed by STAGES clk edges (+ up to 1 for sampling phase).
// STAGES:  >= 2. TODO justify the default for core_clk (~100-125 MHz).
// Reset:   none (TODO decide: q_out is X / random for the first STAGES cycles after power-up).
`timescale 1ns/1ps

module bit_sync #(
    parameter STAGES = 2
) (
    input  wire clk,
    input  wire d_in,
    output wire q_out
);

    reg [STAGES-1:0] sync;

    always @(posedge clk) begin
        sync <= {sync[STAGES-2:0], d_in};
    end

    assign q_out = sync[STAGES-1];

endmodule
