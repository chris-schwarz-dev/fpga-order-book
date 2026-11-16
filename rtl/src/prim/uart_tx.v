// uart_tx.v
// Baud-rate divider + FSM (idle -> load -> shift-out ->
// idle). Hand-written, not reused from an existing core.


module uart_tx #(
    parameter CLKS_PER_BIT = 234,
    parameter DATA_WIDTH = 8
)
(
    input wire clk,
    input wire rst,
    input wire tx_start,
    input wire [DATA_WIDTH-1:0] tx_data,
    output wire tx_busy,
    output reg tx

);
    localparam IDLE=2'd0, START = 2'd1, DATA = 2'd2, STOP = 2'd3;
    reg [1:0] state;
    
    reg [$clog2(DATA_WIDTH)-1:0] counter;
    reg [$clog2(CLKS_PER_BIT)-1:0] cycle_counter;
    reg [DATA_WIDTH-1:0] data_reg;
    
    assign tx_busy = (state != IDLE);
  
    always @(posedge clk) begin
        if (rst==1) begin
            state <= IDLE;
            counter <= 0;
            cycle_counter <=0;
            tx <=1;
        end
        else begin 
            cycle_counter <= cycle_counter +1;
            case (state)
                IDLE: begin
                    tx <= 1;
                    if (tx_start==1) begin
                        cycle_counter<=0;
                        counter <= 0;
                        state <=START;
                        data_reg <=tx_data;
                    end
                end

                START: begin
                    tx<=0;
                    if (cycle_counter==CLKS_PER_BIT - 1) begin
                        cycle_counter <= 0;
                        state <= DATA;
                        
                    end
                end

                DATA: begin
                    tx <= data_reg[counter];
                    if (cycle_counter==CLKS_PER_BIT - 1) begin
                        counter <= counter + 1;
                        cycle_counter <=0;
                        if (counter == DATA_WIDTH-1)
                        begin
                            counter <=0;
                            state <= STOP;
                            cycle_counter <=0;
                        end
                    end
                end

                STOP: begin
                    tx <=1;
                    if (cycle_counter == CLKS_PER_BIT - 1) begin
                        cycle_counter <=0;
                        state <= IDLE;
                    end
                end
            endcase
            
        end

    end
endmodule