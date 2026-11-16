// uart_rx.v
//
// Start-bit edge detection + mid-bit sampling (oversample/majority-vote
// or count-to-middle) + shift register. Trickier direction than TX --
// async signal needs synchronizing into the system clock domain first.


module uart_rx #(
    parameter DATA_WIDTH = 8,
    parameter CLKS_PER_BIT = 234
)
(
    input wire clk,
    input wire rst,
    input wire rx_pin,
    output wire rx_busy,
    output reg [DATA_WIDTH-1:0] rx_data,
    output reg rx_error,
    output reg rx_valid
);
    // derived, not a header parameter so it can't be overridden with a
    // value that doesn't match CLKS_PER_BIT
    localparam HALF_BIT = CLKS_PER_BIT / 2;
    localparam IDLE=2'd0, START = 2'd1, DATA = 2'd2, STOP = 2'd3;
    reg [1:0] state;
    reg [$clog2(DATA_WIDTH)-1:0] bit_idx;
    reg [$clog2(CLKS_PER_BIT)-1:0] cycle_counter;
    reg [DATA_WIDTH-1:0] temp_data;
    reg rx_meta;
    reg rx_sync;

    assign rx_busy = (state != IDLE);

    always @(posedge clk) begin
        if (rst==1) begin
            state <= IDLE;
            bit_idx <= 0;
            cycle_counter <= 0;
            rx_meta <= 1;
            rx_sync <= 1;
            rx_valid <=0;
            rx_error <=0;
        end
        else begin
            rx_meta <= rx_pin;
            rx_sync <= rx_meta;
            rx_valid <= 0;
            rx_error <= 0;

            case (state) 
                IDLE: begin
                    if (rx_sync==0) begin
                        cycle_counter <=0;
                        state <= START;
                    end
                end

                START: begin
                    if (cycle_counter == HALF_BIT -1 ) begin
                        cycle_counter <= 0;
                        if (rx_sync==0) begin
                            bit_idx <=0;
                            state <= DATA;
                        end
                        else begin
                            state <= IDLE;
                        end
                    end
                    
                    else begin
                        cycle_counter <= cycle_counter +1;
                    end
                end

                DATA: begin
                    if (cycle_counter == CLKS_PER_BIT -1) begin
                        cycle_counter <= 0;
                        temp_data[bit_idx] <= rx_sync;
                        bit_idx <= bit_idx +1;
                        if (bit_idx == DATA_WIDTH -1) begin
                            state <= STOP;
                        end
                    end
                    else begin
                        cycle_counter <= cycle_counter +1;
                    end
                end

                STOP: begin
                    if (cycle_counter == CLKS_PER_BIT -1) begin
                        if (rx_sync ==1) begin
                            rx_data <= temp_data;
                            rx_valid <= 1;
                        end
                        else begin
                            rx_error <= 1;
                        end
                        state <= IDLE;
                    end
                    else begin
                        cycle_counter <= cycle_counter +1;
                    end
                end

            endcase
        end

    end



endmodule
