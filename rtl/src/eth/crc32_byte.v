
`timescale 1ns/1ps
module crc32_byte (
    input wire [31:0] crc_in,
    input wire [7:0] data,
    output reg [31:0] crc_out
);

reg [31:0] c;
integer i;

always @(*) begin
    c = crc_in ^ {24'b0, data};
    for (i = 0; i < 8; i = i + 1) begin
        if (c[0] == 1) begin
            c = (c >> 1) ^ 32'hEDB88320;

        end
        else begin
            c = c >> 1;
        end
    end
    crc_out = c;
end

endmodule
