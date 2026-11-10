// sync_fifo -- single-clock FIFO (spec: docs/specs/sync_fifo.md)
//
// Reset:      synchronous, active-high rst
// Read:       rd_valid is high 1 cycle after an accepted pop (rd_en && !empty)
// Write:      push accepted iff wr_en && !full
// DEPTH:      must be a power of two (extra-bit pointers: ADDR_W+1 bits)
// count:      combinational, = words stored now (before this cycle's push/pop)
// DEPTH >= 2  (ADDR_W = 0 would give a [-1:0] address)
// Read/write same address never happens: the low pointer bits are equal only when
// empty (pop refused) or full (push refused), so DP16KD read-during-write mode is irrelevant.
`timescale 1ns/1ps

module sync_fifo #(
    parameter  DATA_W = 8,
    parameter  DEPTH  = 4,
    localparam ADDR_W = $clog2(DEPTH)
) (
    input  wire              clk,
    input  wire              rst,
    input  wire              wr_en,
    input  wire [DATA_W-1:0] wr_data,
    input  wire              rd_en,
    output wire              full,
    output reg  [DATA_W-1:0] rd_data,
    output reg               rd_valid,
    output wire              empty,
    output wire [ADDR_W:0]   count
);

    reg [DATA_W-1:0] mem [0:DEPTH-1];
    reg [ADDR_W:0] wr_ptr;
    reg [ADDR_W:0] rd_ptr;
    wire do_push = wr_en && !full;
    wire do_pop  = rd_en && !empty;

    assign empty = (wr_ptr == rd_ptr);
    assign full  = (wr_ptr[ADDR_W] != rd_ptr[ADDR_W]) && (wr_ptr[ADDR_W-1:0] == rd_ptr[ADDR_W-1:0]);
    assign count = wr_ptr - rd_ptr;

    always @(posedge clk) begin
        if (rst) begin
            wr_ptr <= 0;
        end
        else begin
            if (do_push) begin
                mem[wr_ptr[ADDR_W-1:0]] <= wr_data;
                wr_ptr <= wr_ptr + 1;
            end
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            rd_ptr   <= 0;
            rd_valid <= 0;
        end
        else begin
            rd_valid <= do_pop;
            if (do_pop) begin
                rd_data <= mem[rd_ptr[ADDR_W-1:0]];
                rd_ptr  <= rd_ptr + 1;
            end
        end
    end

endmodule
