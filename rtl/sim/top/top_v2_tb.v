// top_v2_tb -- end-to-end testbench for rtl/src/top/top_v2.v (spec: docs/specs/top_v2.md section 6)
// Run: rtl/sim/run_tests.sh top_v2   (PRE: python -m tools.hexgen --n 400 --out ../build/sim/m5)
//
// The whole M5 top runs with SIM = 1 (core_clk = the TB clock instead of the PLL): button sync, autostart,
// replay_bram -> core_top -> latency_readout -> stats_uart -> uart_tx pin. The TB DECODES THE UART PIN
// (8 cycles per bit in sim) and checks the first stats block snapshotted after the replay finished:
//   - book (5 levels per side: price, agg, cnt) == the LAST block of oracle_dump.txt
//   - n_msgs == messages in the image; engine result counters == the oracle's result counts
//   - parser: p_msg == messages, other/len/side/err/ovf == 0; filtered 0; degraded 0
//   - latency n/min/max/sum and all histogram bins == the TB's own computation from done_ts_in/out
// Also checked every cycle: replay_bram has its BRAM byte (q_vld) in every state that consumes one.
// MEASURED: probe pulse width vs that message's ts_out - ts_in (must be exactly +1, see top_v2.v).
`timescale 1ns/1ps

module top_v2_tb;
    parameter GAP = 0;
    localparam PATH = "../../../build/sim/m5/";
    localparam integer CPB = 8;                 // CORE_HZ / BAUD below
    localparam integer NB = 16, DUMP = 5, NV = 25 + NB + 2 * 3 * DUMP;
    localparam integer PROBE_IDX = 100;

    reg clk = 0;
    always #4 clk = ~clk;
    reg btn_n = 1;
    wire uart_pin, probe;

    top_v2 #(.SIM(1), .GAP(GAP), .INIT_FILE({PATH, "replay.hex"}), .CORE_HZ(125_000_000), .BAUD(125_000_000 / CPB),
             .STATS_PERIOD(2000), .AUTOSTART(200), .PROBE_IDX(PROBE_IDX)) dut (
        .clk25(clk), .btn_n(btn_n), .uart_tx(uart_pin), .probe(probe));

    integer errors = 0;
    task fail(input [8*56-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 30) $display("FAIL t=%0t %0s: dut=%0d expected=%0d", $time, what, got, exp);
        end
    endtask

    integer cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;

    // ---------------- oracle: result counts + final book ----------------
    reg [31:0] n_mem [0:1];
    integer NBYTES, NM;
    integer res_cnt [0:15];
    integer ob_p [0:1][0:DUMP-1], ob_a [0:1][0:DUMP-1], ob_c [0:1][0:DUMP-1], ob_n [0:1];
    task read_oracle;
        integer fd, r, idx, res, p, a, c, s;
        reg [8*8-1:0] tok, typ;
        begin
            for (r = 0; r < 16; r = r + 1) res_cnt[r] = 0;
            fd = $fopen({PATH, "oracle_dump.txt"}, "r");
            if (fd == 0) begin $display("FAIL: no oracle_dump.txt"); $finish; end
            while ($fscanf(fd, "%s", tok) == 1) begin
                if (tok == "#") begin
                    r = $fscanf(fd, "%d %s %d", idx, typ, res);
                    res_cnt[res] = res_cnt[res] + 1;
                    ob_n[0] = 0; ob_n[1] = 0;                    // a new block: forget the previous book
                end else begin
                    s = (tok == "S");
                    r = $fscanf(fd, "%d %d %d", p, a, c);
                    if (ob_n[s] < DUMP) begin
                        ob_p[s][ob_n[s]] = p; ob_a[s][ob_n[s]] = a; ob_c[s][ob_n[s]] = c;
                        ob_n[s] = ob_n[s] + 1;
                    end
                end
            end
            $fclose(fd);
        end
    endtask

    // ---------------- TB's own latency statistics (from the engine's done records) ----------------
    integer n_done = 0, lmin = 32'h7fffffff, lmax = 0, lat, probe_lat = -1, b;
    reg [47:0] lsum = 0;
    integer hist_tb [0:NB-1];
    initial for (b = 0; b < NB; b = b + 1) hist_tb[b] = 0;
    always @(posedge clk) if (dut.done_valid) begin
        lat = dut.done_ts_out - dut.done_ts_in;
        if (n_done == PROBE_IDX) probe_lat = lat;
        if (lat < lmin) lmin = lat;
        if (lat > lmax) lmax = lat;
        lsum = lsum + lat;
        b = lat >> 2;
        if (b > NB - 1) b = NB - 1;
        hist_tb[b] = hist_tb[b] + 1;
        n_done = n_done + 1;
    end

    // ---------------- probe width ----------------
    integer probe_cycles = 0, probe_pulses = 0;
    reg probe_d = 0;
    always @(posedge clk) begin
        if (probe) probe_cycles = probe_cycles + 1;
        if (probe && !probe_d) probe_pulses = probe_pulses + 1;
        probe_d <= probe;
    end

    // ---------------- replay_bram read-ahead check ----------------
    always @(posedge clk)
        if (!dut.rst && (dut.u_replay.state == 1 || dut.u_replay.state == 2 || dut.u_replay.state == 3)
            && dut.u_replay.q_vld !== 1'b1)
            fail("replay_bram: no BRAM byte in a consuming state", dut.u_replay.state, 0);

    // ---------------- UART decoder: 8N1, CPB cycles per bit, sample in the middle ----------------
    reg [7:0] line [0:15];
    integer   llen = 0, k, block_start = -1, line_start = 0, nvals = 0, t_done = -1, checked = 0;
    reg [31:0] val [0:NV-1];
    reg [7:0]  ch;

    function [3:0] nib(input [7:0] c);
        nib = (c >= "a") ? c - "a" + 10 : c - "0";
    endfunction

    initial begin : uart_rx
        integer bit_i, id;
        reg [31:0] v;
        forever begin
            @(negedge uart_pin);                                  // start bit
            if (llen == 0) line_start = cyc;
            repeat (CPB / 2) @(posedge clk);
            if (uart_pin !== 1'b0) fail("uart: start bit glitch", uart_pin, 0);
            for (bit_i = 0; bit_i < 8; bit_i = bit_i + 1) begin
                repeat (CPB) @(posedge clk);
                ch[bit_i] = uart_pin;                             // LSB first
            end
            repeat (CPB) @(posedge clk);
            if (uart_pin !== 1'b1) fail("uart: stop bit", uart_pin, 1);
            if (ch != 8'h0a) begin
                if (llen < 16) line[llen] = ch;
                llen = llen + 1;
            end else begin                                        // end of line
                if (llen == 1 && line[0] == 8'h0d) begin           // blank line: block complete
                    if (block_start > t_done + 20 && t_done >= 0 && nvals == NV) check_block;
                    block_start = -1; nvals = 0;
                end else if (llen == 12 && line[2] == "=" && line[11] == 8'h0d) begin
                    if (block_start < 0) block_start = line_start;
                    id = {nib(line[0]), nib(line[1])};
                    v = 0;
                    for (k = 3; k <= 10; k = k + 1) v = {v[27:0], nib(line[k])};
                    if (id != nvals) fail("uart: line index out of order", id, nvals);
                    if (id < NV) val[id] = v;
                    nvals = nvals + 1;
                end else fail("uart: malformed line, length", llen, 12);
                llen = 0;
            end
        end
    end

    task chk(input integer i, input [8*24-1:0] name, input [31:0] exp);
        begin
            if (val[i] !== exp) begin
                errors = errors + 1;
                if (errors <= 30) $display("FAIL stats[%0d] %0s: uart=%0d expected=%0d", i, name, val[i], exp);
            end
        end
    endtask

    task check_block;
        integer s, g, base;
        begin
            chk(0, "n_msgs", NM);
            chk(1, "ok", res_cnt[0]);          chk(2, "unknown", res_cnt[1]);   chk(3, "dup", res_cnt[2]);
            chk(4, "bad_add", res_cnt[3]);     chk(5, "bad_qty", res_cnt[4]);   chk(6, "overfill", res_cnt[5]);
            chk(7, "overcancel", res_cnt[6]);  chk(8, "map_full", 0);           chk(9, "no_slot", 0);
            chk(10, "p_msg", NM);  chk(11, "p_other", 0);  chk(12, "p_len", 0);  chk(13, "p_side", 0);
            chk(14, "p_err", 0);   chk(15, "p_ovf", 0);    chk(16, "filtered", 0); chk(19, "degraded", 0);
            chk(20, "lat_n", n_done);  chk(21, "lat_min", lmin);  chk(22, "lat_max", lmax);
            chk(23, "lat_sum_lo", lsum[31:0]);  chk(24, "lat_sum_hi", lsum[47:32]);
            for (g = 0; g < NB; g = g + 1) chk(25 + g, "hist bin", hist_tb[g]);
            for (s = 0; s < 2; s = s + 1)
                for (g = 0; g < DUMP; g = g + 1) begin
                    base = 25 + NB + 3 * DUMP * s + 3 * g;
                    chk(base + 0, s ? "ask price" : "bid price", g < ob_n[s] ? ob_p[s][g] : 0);
                    chk(base + 1, s ? "ask agg"   : "bid agg",   g < ob_n[s] ? ob_a[s][g] : 0);
                    chk(base + 2, s ? "ask cnt"   : "bid cnt",   g < ob_n[s] ? ob_c[s][g] : 0);
                end
            checked = 1;
            $display("  stats block checked (snapshot after replay done): n_msgs %0d, book %0d bid / %0d ask levels",
                     val[0], ob_n[0], ob_n[1]);
            $display("  MEASURED (GAP=%0d): latency first byte -> done min %0d max %0d mean %0.2f cycles; msgq_high_water %0d; max_cycles %0d",
                     GAP, val[21], val[22], 1.0 * lsum / n_done, val[17], val[18]);
            $display("  MEASURED probe: %0d pulse(s), width %0d cycles; message %0d ts_out - ts_in = %0d (expected width = +1)",
                     probe_pulses, probe_cycles, PROBE_IDX, probe_lat);
            if (probe_pulses != 1)            fail("probe pulses", probe_pulses, 1);
            if (probe_cycles != probe_lat + 1) fail("probe width vs ts difference + 1", probe_cycles, probe_lat + 1);
            if (errors == 0) $display("ALL PASS");
            else             $display("FAIL: %0d errors", errors);
            $finish;
        end
    endtask

    initial begin
        $readmemh({PATH, "replay_n.hex"}, n_mem);
        NBYTES = n_mem[0]; NM = n_mem[1];
        $display("top_v2_tb: GAP=%0d image %0d bytes, %0d messages", GAP, NBYTES, NM);
        if (NBYTES > 16384) begin $display("FAIL: replay image larger than REPLAY_DEPTH"); $finish; end
        read_oracle;
        wait (dut.r_done === 1'b1 && n_done == NM);
        t_done = cyc;
        if (dut.n_msgs != NM) fail("replay n_msgs", dut.n_msgs, NM);
        $display("  replay done at cycle %0d", t_done);
    end

    initial begin                                             // watchdog: ~3 stats blocks
        #(64'd8 * 400_000);
        $display("FAIL: timeout (t_done %0d, checked %0d)", t_done, checked);
        $finish;
    end
endmodule
