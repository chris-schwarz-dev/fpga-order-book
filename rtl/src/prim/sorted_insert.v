`timescale 1ns/1ps
module sorted_insert #(
    parameter N = 8,
    parameter KEY_W = 16,
    parameter ASCENDING =0

)(
    input wire clk,
    input wire rst,
    input wire op_valid,
    input wire op_insert,
    input wire [KEY_W-1:0] op_key,
    
    output reg op_done,
    output reg op_found,
    output reg op_rejected,
    output wire best_valid,
    output wire [KEY_W-1:0] best_key,
    output wire [$clog2(N+1)-1:0] count,
    output wire [N*KEY_W-1:0] entries
);


    localparam KEEP = 0, NEW_KEY = 1, FROM_ABOVE = 2;

    reg [KEY_W-1:0] key [0:N-1];
    reg [N-1:0] vld;

    reg [N-1:0] above;
    reg [N-1:0] eq;
    reg found;
    reg prev_above;
    reg [1:0] ins_src [0:N-1];
    reg insert_fits;
    reg [N-1:0] at_or_below;

    integer i;  // loop variable for the always @(*) block
    integer j;  // loop variable for the always @(posedge clk) block (never share one between blocks)

    function [$clog2(N+1)-1:0] popcount(input [N-1:0] v);
        integer k;
        begin
            popcount = 0;
            for (k = 0; k < N; k = k + 1) popcount = popcount + v[k];
        end
    endfunction

    always @(*) begin
        for (i = 0; i < N; i = i + 1) begin
            above[i] = vld[i] && ((ASCENDING==1) ? (key[i] < op_key) : (key[i] > op_key));
            eq[i] = vld[i] && (key[i] == op_key);
        end

        found = 0;
        for (i = 0; i < N; i = i + 1) begin
            found = found || eq[i];
        end

        for (i = 0; i < N; i = i + 1) begin
            prev_above = (i==0) ? 0 : above[i-1];
            if (above[i]==1) begin
                ins_src[i] = KEEP;
            end
            else begin
                if (i==0 || prev_above==1) begin
                    ins_src[i]= NEW_KEY;
                end
                else begin
                    ins_src[i] = FROM_ABOVE;
                end
            end
        end

        insert_fits = (vld[N-1]==0) || (above[N-1]==0);

        at_or_below[0] = eq[0];
        for (i = 1; i < N; i = i + 1) begin
            at_or_below[i] = at_or_below[i-1] || eq[i];
        end
    end



    always @(posedge clk) begin
        op_done <= 0;
        op_found <= 0;
        op_rejected <= 0;
        if (rst ==1) begin
            vld<=0;
        end

        else begin
            if (op_valid ==1) begin
                    op_done <= 1;
                    op_found <= found;

                    if (op_insert==1) begin 
                        if (found==1) begin
                        
                        end
                        else begin
                            if (insert_fits ==0) begin
                                op_rejected <=1;
                            end
                            else begin
                                for (j = 0; j < N; j = j + 1) begin
                                    case (ins_src[j])
                                    KEEP: ;

                                    NEW_KEY: begin
                                        key[j]<= op_key;
                                        vld[j] <= 1;
                                    end
                                    
                                    FROM_ABOVE: begin
                                        key[j] <= key[(j==0) ? 0 : j-1];
                                        vld[j] <= vld[(j==0) ? 0 : j-1];
                                    end
                                    default: ;
                                    endcase
                                end
                            end

                        end
                    end
                    else begin
                        if (~found) begin
                            op_rejected <= 1;
                        end
                        else begin
                            for (j = 0; j < N; j = j + 1) begin
                                if (at_or_below[j]==1) begin
                                    key[j] <= (j== N-1) ? {KEY_W{1'bx}} : key[(j== N-1) ? j : j+1];
                                    vld[j] <= (j== N-1) ? 0 : vld[(j== N-1) ? j : j+1];
                                end
                            end

                        end

                    end

            end
            

        end
        


    end
    assign best_valid = vld[0];
    assign best_key = key[0];
    assign count = popcount(vld);

    



    genvar g;
    generate for (g = 0; g < N; g = g + 1) begin : g_entries
        assign entries[g*KEY_W +: KEY_W] = key[g];
    end
    endgenerate
endmodule
