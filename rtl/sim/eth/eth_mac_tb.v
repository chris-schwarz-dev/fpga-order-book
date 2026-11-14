// eth_mac_tb -- self-checking testbench for rtl/src/eth/eth_mac.v (+ crc32_byte.v)
// Run: rtl/sim/run_tests.sh eth_mac   (CNT_W=16, and CNT_W=3 to hit counter saturation)
// Seed: vvp ... +SEED=<n>
//
// How it checks (generator-side expectations, NOT a second MAC)
//   - The TB builds the line stream frame by frame as {rx_dv, rx_er, rx_data} words. While building a
//     frame it already knows what the DUT must do with it:
//       n = bytes after the SFD (dst MAC .. FCS)
//       n >= 5 : exactly the first n-4 bytes come out; first has sop, last has eop + err verdict
//       n <= 4 : nothing comes out (no sop, no eop)
//       err     = rx_er seen | n < MIN_FRAME | n > MAX_FRAME | CRC register over the n bytes != DEBB20E3
//       counter = exactly one per frame, priority rxer > runt > long > crc > ok
//     Bad preamble (a byte other than 55/D5 before the SFD) -> nothing out, cnt_pre += 1.
//     Frame dies inside the preamble (rx_dv low before SFD) -> nothing out, no counter.
//   - Monitor (negedge) pops one expected word per out_valid and compares {sop, eop, err, data}.
//   - Protocol checks every cycle: err only with eop; sop/eop/err only with valid; no sop inside a
//     frame; no data outside a frame.
//   - Counters compared after every directed block and at the end: min(expected, 2^CNT_W - 1).
//   - Latency: cycle the first byte after SFD sits on rx_data -> cycle out_sop is high. Printed and
//     required to be constant (a MAC has no reason to vary).
//   - Mid-frame reset: frame cut after 50 bytes, reset, counters must read 0, next frame clean.
//   - rx_dv never drops inside a frame (GMII at 1 Gb/s): a gap in rx_dv IS the end of the frame.
//
// Not done here (spec asks for it, your part): python/tools/mac_vectors.py writing the stream and the
// expected words from net/frames.py, read with $readmemh, so generator and checker are independent.
`timescale 1ns/1ps

module eth_mac_tb;
    parameter CNT_W = 16;
    localparam MIN_FRAME = 64, MAX_FRAME = 1518;
    localparam [CNT_W-1:0] CNT_MAX = {CNT_W{1'b1}};
    localparam OK = 0, CRC = 1, RUNT = 2, LONG = 3, RXER = 4, PREB = 5;

    reg clk = 0;
    always #4 clk = ~clk;                    // 125 MHz

    reg       rst = 1, rx_dv = 0, rx_er = 0;
    reg [7:0] rx_data = 0;
    wire [7:0] out_data;
    wire       out_valid, out_sop, out_eop, out_err;
    wire [CNT_W-1:0] cnt_ok, cnt_crc, cnt_runt, cnt_long, cnt_rxer, cnt_pre;

    eth_mac #(.MIN_FRAME(MIN_FRAME), .MAX_FRAME(MAX_FRAME), .CNT_W(CNT_W)) dut (
        .clk(clk), .rst(rst), .rx_data(rx_data), .rx_dv(rx_dv), .rx_er(rx_er),
        .out_data(out_data), .out_valid(out_valid), .out_sop(out_sop), .out_eop(out_eop),
        .out_err(out_err),
        .cnt_ok(cnt_ok), .cnt_crc(cnt_crc), .cnt_runt(cnt_runt), .cnt_long(cnt_long),
        .cnt_rxer(cnt_rxer), .cnt_pre(cnt_pre)
    );

    // ---------------- stream + expectations ----------------
    reg [9:0]  in_q[$];        // {rx_dv, rx_er, rx_data}
    reg        mark_q[$];      // 1 = first byte after the SFD (latency start)
    reg [10:0] exp_q[$];       // {sop, eop, err, data}
    integer    exp_cnt [0:5];

    reg [7:0] fb [0:4095];     // bytes after the SFD of the frame being built
    integer   fb_n;

    integer seed = 1, errors = 0;
    integer n_frames = 0, n_badpre = 0, n_diepre = 0;
    integer cyc = 0, t_first = -1, lat_min = 1000000, lat_max = -1;
    reg     in_frame = 0, ignore_out = 0;

    task fail(input [8*16-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10) $display("FAIL t=%0t %0s: dut=%0h expected=%0h", $time, what, got, exp);
        end
    endtask

    function [31:0] crc_upd(input [31:0] c_in, input [7:0] b);
        integer k;
        reg [31:0] c;
        begin
            c = c_in ^ {24'b0, b};
            for (k = 0; k < 8; k = k + 1) c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
            crc_upd = c;
        end
    endfunction

    task put(input dv, input er, input [7:0] d, input m);
        begin in_q.push_back({dv, er, d}); mark_q.push_back(m); end
    endtask

    task put_idle(input integer n);
        integer k;
        begin for (k = 0; k < n; k = k + 1) put(0, 0, $random(seed), 0); end
    endtask

    // fb <- random body + correct FCS (LSB first). corrupt: 0 none, 1 flip a body bit, 2 flip an FCS bit
    task make_good(input integer body_len, input integer corrupt);
        integer k, pos;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (k = 0; k < body_len; k = k + 1) begin
                fb[k] = $random(seed);
                c = crc_upd(c, fb[k]);
            end
            c = ~c;
            for (k = 0; k < 4; k = k + 1) fb[body_len + k] = c[8*k +: 8];
            fb_n = body_len + 4;
            if (corrupt == 1 && body_len > 0) begin
                pos = {$random(seed)} % body_len;
                fb[pos] = fb[pos] ^ (8'h01 << ({$random(seed)} % 8));
            end
            if (corrupt == 2) begin
                pos = body_len + {$random(seed)} % 4;
                fb[pos] = fb[pos] ^ (8'h01 << ({$random(seed)} % 8));
            end
        end
    endtask

    // fb <- n random bytes, no valid FCS (tiny / garbage frames)
    task make_raw(input integer n);
        integer k;
        begin for (k = 0; k < n; k = k + 1) fb[k] = $random(seed); fb_n = n; end
    endtask

    // send preamble + SFD + fb[0..fb_n-1] + idle, and record everything the DUT must do with it
    task send_frame(input integer pre_len, input integer er_pos, input integer idle);
        integer k;
        reg [31:0] c;
        reg er_any, bad_crc, runt, too_long, bad;
        begin
            for (k = 0; k < pre_len; k = k + 1) put(1, 0, 8'h55, 0);
            put(1, 0, 8'hD5, 0);
            c = 32'hFFFFFFFF;
            er_any = 0;
            for (k = 0; k < fb_n; k = k + 1) begin
                put(1, k == er_pos, fb[k], k == 0);
                c = crc_upd(c, fb[k]);
                if (k == er_pos) er_any = 1;
            end
            put_idle(idle < 1 ? 1 : idle);

            bad_crc  = (c != 32'hDEBB20E3);
            runt     = (fb_n < MIN_FRAME);
            too_long = (fb_n > MAX_FRAME);
            bad      = er_any | bad_crc | runt | too_long;
            if (fb_n >= 5)
                for (k = 0; k <= fb_n - 5; k = k + 1)
                    exp_q.push_back({k == 0, k == fb_n - 5, (k == fb_n - 5) ? bad : 1'b0, fb[k]});
            if      (er_any)   exp_cnt[RXER] = exp_cnt[RXER] + 1;
            else if (runt)     exp_cnt[RUNT] = exp_cnt[RUNT] + 1;
            else if (too_long) exp_cnt[LONG] = exp_cnt[LONG] + 1;
            else if (bad_crc)  exp_cnt[CRC]  = exp_cnt[CRC]  + 1;
            else               exp_cnt[OK]   = exp_cnt[OK]   + 1;
            n_frames = n_frames + 1;
        end
    endtask

    // pre_len x 55, then one byte that is neither 55 nor D5, then junk with rx_dv high
    task send_badpre(input integer pre_len, input integer junk, input integer idle);
        integer k;
        reg [7:0] b;
        begin
            for (k = 0; k < pre_len; k = k + 1) put(1, 0, 8'h55, 0);
            b = $random(seed);
            while (b == 8'h55 || b == 8'hD5) b = $random(seed);
            put(1, 0, b, 0);
            for (k = 0; k < junk; k = k + 1) put(1, 0, $random(seed), 0);   // may contain D5: must be ignored
            put_idle(idle < 1 ? 1 : idle);
            exp_cnt[PREB] = exp_cnt[PREB] + 1;
            n_badpre = n_badpre + 1;
        end
    endtask

    task send_diepre(input integer pre_len, input integer idle);
        integer k;
        begin
            for (k = 0; k < pre_len; k = k + 1) put(1, 0, 8'h55, 0);
            put_idle(idle < 1 ? 1 : idle);
            n_diepre = n_diepre + 1;
        end
    endtask

    // ---------------- driver ----------------
    reg [9:0] w;
    always @(negedge clk) begin
        if (!rst && in_q.size() > 0) begin
            w = in_q.pop_front();
            {rx_dv, rx_er, rx_data} = w;
            if (mark_q.pop_front()) t_first = cyc;
        end else begin
            rx_dv = 0; rx_er = 0;
            rx_data = $random(seed);                    // must be ignored while rx_dv = 0
        end
    end

    // ---------------- monitor ----------------
    reg [10:0] e;
    always @(posedge clk) cyc <= cyc + 1;
    always @(negedge clk) begin
        if (!rst && !ignore_out) begin
            if (out_err && !out_eop)                         fail("err without eop", out_err, 0);
            if ((out_sop || out_eop || out_err) && !out_valid) fail("flag w/o valid", {out_sop, out_eop, out_err}, 0);
            if (out_valid) begin
                if (out_sop && in_frame)   fail("sop inside frame", 1, 0);
                if (!out_sop && !in_frame) fail("data outside frm", out_data, 0);
                if (exp_q.size() == 0) fail("unexpected out", {out_sop, out_eop, out_err, out_data}, 0);
                else begin
                    e = exp_q.pop_front();
                    if ({out_sop, out_eop, out_err, out_data} !== e)
                        fail("{sop,eop,err,d}", {out_sop, out_eop, out_err, out_data}, e);
                end
                if (out_sop && t_first >= 0) begin
                    if (cyc - t_first < lat_min) lat_min = cyc - t_first;
                    if (cyc - t_first > lat_max) lat_max = cyc - t_first;
                end
                in_frame = (in_frame | out_sop) & ~out_eop;
            end
        end
    end

    task wait_drained;
        begin
            while (in_q.size() > 0) @(posedge clk);
            repeat (4) @(posedge clk);
            if (exp_q.size() != 0) fail("missing outputs", exp_q.size(), 0);
            exp_q.delete();
        end
    endtask

    function [CNT_W-1:0] sat(input integer v);
        sat = (v > CNT_MAX) ? CNT_MAX : v;
    endfunction

    task check_counters;
        begin
            wait_drained;
            if (cnt_ok   !== sat(exp_cnt[OK]))   fail("cnt_ok",   cnt_ok,   exp_cnt[OK]);
            if (cnt_crc  !== sat(exp_cnt[CRC]))  fail("cnt_crc",  cnt_crc,  exp_cnt[CRC]);
            if (cnt_runt !== sat(exp_cnt[RUNT])) fail("cnt_runt", cnt_runt, exp_cnt[RUNT]);
            if (cnt_long !== sat(exp_cnt[LONG])) fail("cnt_long", cnt_long, exp_cnt[LONG]);
            if (cnt_rxer !== sat(exp_cnt[RXER])) fail("cnt_rxer", cnt_rxer, exp_cnt[RXER]);
            if (cnt_pre  !== sat(exp_cnt[PREB])) fail("cnt_pre",  cnt_pre,  exp_cnt[PREB]);
        end
    endtask

    task clear_expected_counters;
        integer k;
        begin for (k = 0; k < 6; k = k + 1) exp_cnt[k] = 0; end
    endtask

    integer i, r, k, n;
    initial begin
        if (!$value$plusargs("SEED=%d", seed)) seed = 1;
        $display("eth_mac_tb CNT_W=%0d SEED=%0d", CNT_W, seed);
        clear_expected_counters;

        // reset: no output, counters cleared
        repeat (3) @(posedge clk);
        @(negedge clk) rst = 0;
        @(negedge clk);
        if (out_valid !== 0 || cnt_ok !== 0 || cnt_crc !== 0 || cnt_runt !== 0 ||
            cnt_long !== 0 || cnt_rxer !== 0 || cnt_pre !== 0)
            fail("after reset", {out_valid, cnt_ok, cnt_pre}, 0);

        // directed: boundaries
        make_good(60, 0);   send_frame(7, -1, 12);     // 64 B: smallest legal frame
        make_good(59, 0);   send_frame(7, -1, 12);     // 63 B: runt with a valid CRC
        make_good(1514, 0); send_frame(7, -1, 12);     // 1518 B: largest legal frame
        make_good(1515, 0); send_frame(7, -1, 12);     // 1519 B: too long
        make_good(2100, 0); send_frame(7, -1, 12);     // len register saturates at 2047
        make_good(100, 1);  send_frame(7, -1, 12);     // bad body bit
        make_good(100, 2);  send_frame(7, -1, 12);     // bad FCS bit
        make_good(100, 0);  send_frame(7, 30, 12);     // rx_er on byte 30
        make_good(100, 0);  send_frame(7, 103, 12);    // rx_er on the last FCS byte
        make_good(50, 1);   send_frame(7, 10, 12);     // runt + bad crc + rx_er: only cnt_rxer counts
        check_counters;

        // directed: preamble variants
        make_good(60, 0);   send_frame(1, -1, 12);     // short preamble 55 D5
        make_good(60, 0);   send_frame(0, -1, 12);     // no preamble, SFD first
        send_badpre(3, 20, 12);                        // 55 55 55 xx ...
        send_badpre(0, 5, 12);                         // garbage byte first
        send_diepre(4, 12);                            // rx_dv drops in the preamble
        make_good(60, 0);   send_frame(7, -1, 12);     // must still work after all of that
        check_counters;

        // directed: tiny frames around the 5-byte delay line, n = 0..8 bytes after SFD
        for (n = 0; n <= 8; n = n + 1) begin make_raw(n); send_frame(7, -1, 3); end
        check_counters;

        // directed: back-to-back, 1 idle cycle between frames
        for (i = 0; i < 5; i = i + 1) begin make_good(60 + i, 0); send_frame(7, -1, 1); end
        for (n = 5; n <= 6; n = n + 1) begin make_raw(n); send_frame(1, -1, 1); end
        check_counters;

        // mid-frame reset: 50 bytes of a frame, reset, then a clean frame
        ignore_out = 1;
        make_good(200, 0);
        for (k = 0; k < 7; k = k + 1) put(1, 0, 8'h55, 0);
        put(1, 0, 8'hD5, 0);
        for (k = 0; k < 50; k = k + 1) put(1, 0, fb[k], 0);
        while (in_q.size() > 0) @(posedge clk);
        @(negedge clk) rst = 1;
        repeat (3) @(posedge clk);
        @(negedge clk) rst = 0;
        in_frame = 0; exp_q.delete(); clear_expected_counters;
        @(negedge clk) ignore_out = 0;
        check_counters;                                     // all must read 0 again
        make_good(80, 0); send_frame(7, -1, 12);
        check_counters;

        // random mix
        for (i = 0; i < 1500; i = i + 1) begin
            r = {$random(seed)} % 100;
            if      (r < 3) send_badpre({$random(seed)} % 8, {$random(seed)} % 30, 1 + {$random(seed)} % 20);
            else if (r < 5) send_diepre(1 + {$random(seed)} % 7, 1 + {$random(seed)} % 20);
            else begin
                if      (r < 12) make_raw({$random(seed)} % 9);
                else if (r < 25) make_good(55 + {$random(seed)} % 11, 0);           // around 64 B
                else if (r < 30) make_good(1508 + {$random(seed)} % 12, 0);         // around 1518 B
                else if (r < 45) make_good({$random(seed)} % 300, 1 + {$random(seed)} % 2);
                else             make_good({$random(seed)} % 300, 0);
                send_frame(({$random(seed)} % 4 == 0) ? {$random(seed)} % 8 : 7,
                           ({$random(seed)} % 20 == 0) ? {$random(seed)} % fb_n : -1,
                           ({$random(seed)} % 3 == 0) ? 1 : 1 + {$random(seed)} % 20);
            end
            if (in_q.size() > 20000) wait_drained;
        end
        check_counters;

        $display("frames=%0d badpre=%0d diepre=%0d  ok=%0d crc=%0d runt=%0d long=%0d rxer=%0d pre=%0d",
                 n_frames, n_badpre, n_diepre, exp_cnt[OK], exp_cnt[CRC], exp_cnt[RUNT],
                 exp_cnt[LONG], exp_cnt[RXER], exp_cnt[PREB]);
        $display("latency first byte after SFD -> out_sop: min=%0d max=%0d cycles", lat_min, lat_max);
        if (lat_min != lat_max) fail("latency varies", lat_max, lat_min);
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
