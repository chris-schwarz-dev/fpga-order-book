// itch_parser_tb -- self-checking testbench for rtl/src/itch/itch_parser.v
// Run: rtl/sim/run_tests.sh itch_parser   (CNT_W=16 and CNT_W=3; the runner first calls
//      python -m tools.parser_vectors, which writes build/sim/parser_*.hex)
// Seed: vvp ... +SEED=<n>  (stall/out_ready pattern; the byte stream itself comes from the Python seed)
//
// How it checks
//   - Expected records come from Python (codec objects, not a second parser), one line per packet
//     with its class: MSG / OTHER / LEN / SIDE / ERR / NOEOP (see python/tools/parser_vectors.py).
//   - The TB model only decides what Python cannot know in advance: WHEN things happen. At every
//     posedge it looks at the byte the DUT samples at that same edge and predicts
//       * out_valid in the next cycle (MSG class, eop accepted, out_ready = 1) and the full record
//       * every counter (saturating at 2**CNT_W-1), including cnt_ovf (MSG with out_ready = 0)
//       * out_ts_in = ts_now of the cycle the sop was accepted (ts_now = free-running cycle counter)
//   - Checked at every negedge: out_valid == expected (so out_valid can be neither late, early nor
//     repeated), the record when valid, all 6 counters every cycle.
//
// Phases
//   1  whole stream, in_valid dropped 30% of cycles (also inside messages), out_ready = 1;
//      at the end the TB's counter model is cross-checked against Python's parser_cnt.hex
//   2  whole stream back-to-back (1 byte/cycle). MEASURES sop -> out_valid per type (must be LEN)
//   3  whole stream, 10% stalls, out_ready random 50% -> cnt_ovf
//   4  reset in the middle of a message (x3) and once with the eop byte on the bus; then resend
//      from that packet: counters restart at 0, the half message must not leak into the next one
//   All phases: eop cycle -> out_valid cycle MEASURED (must be 1).
//   Garbage (random data/sop/eop/err) is driven whenever in_valid = 0.
//   Coverage gate: FAIL if any class, ovf, a stall inside a message, an orphan byte or the
//   "missing eop + 1-byte message" double-count case never happened.
`timescale 1ns/1ps

module itch_parser_tb;
    parameter TS_W  = 32;
    parameter CNT_W = 16;
    localparam integer CNT_MAX = (1 << CNT_W) - 1;
    localparam integer MAXW = 400000;
    localparam integer MAXP = 20000;
    localparam [3:0] C_MSG = 0, C_OTHER = 1, C_LEN = 2, C_SIDE = 3, C_ERR = 4, C_NOEOP = 5;
    localparam PATH = "../../../build/sim/";

    // ---------------- DUT ----------------
    reg clk = 0;
    always #5 clk = ~clk;

    reg             rst = 1;
    reg  [7:0]      in_data = 0;
    reg             in_valid = 0, in_sop = 0, in_eop = 0, in_err = 0;
    reg  [TS_W-1:0] ts_now = 0;
    reg             out_ready = 1;
    wire            out_valid;
    wire [2:0]      out_kind;
    wire [7:0]      out_type;
    wire [15:0]     out_locate;
    wire [47:0]     out_ts;
    wire [63:0]     out_ref, out_new_ref;
    wire            out_side;
    wire [31:0]     out_shares, out_price;
    wire [TS_W-1:0] out_ts_in;
    wire [CNT_W-1:0] cnt_msg, cnt_other, cnt_len, cnt_side, cnt_err, cnt_ovf;

    itch_parser #(.TS_W(TS_W), .CNT_W(CNT_W)) dut (
        .clk(clk), .rst(rst),
        .in_data(in_data), .in_valid(in_valid), .in_sop(in_sop), .in_eop(in_eop), .in_err(in_err),
        .ts_now(ts_now), .out_ready(out_ready),
        .out_valid(out_valid), .out_kind(out_kind), .out_type(out_type), .out_locate(out_locate),
        .out_ts(out_ts), .out_ref(out_ref), .out_new_ref(out_new_ref), .out_side(out_side),
        .out_shares(out_shares), .out_price(out_price), .out_ts_in(out_ts_in),
        .cnt_msg(cnt_msg), .cnt_other(cnt_other), .cnt_len(cnt_len), .cnt_side(cnt_side),
        .cnt_err(cnt_err), .cnt_ovf(cnt_ovf)
    );

    // ts_now: free-running cycle counter (NBA -> the DUT and the model both see the old value at an edge)
    always @(posedge clk) ts_now <= ts_now + 1;

    // ---------------- vectors ----------------
    reg [10:0]  in_mem  [0:MAXW-1];
    reg [275:0] exp_mem [0:MAXP-1];
    reg [31:0]  n_mem   [0:1];
    reg [31:0]  cnt_mem [0:5];
    integer     pk_start[0:MAXP];        // word index of each packet's sop (+ end sentinel)
    integer     NW, NP;

    // ---------------- driver state (set at negedge, read by the model at the next posedge) -------
    integer drv_pk = -1;                 // packet the word on the bus belongs to

    // ---------------- reference model ----------------
    integer m_in_msg = 0, m_pk = -1;
    reg [TS_W-1:0] m_ts_in = 0;
    integer cyc = 0, m_sop_cyc = 0, m_eop_cyc = 0;
    integer e_msg = 0, e_other = 0, e_len = 0, e_side = 0, e_err = 0, e_ovf = 0;
    integer t_msg = 0, t_other = 0, t_len = 0, t_side = 0, t_err = 0, t_ovf = 0;   // never resynced
    reg         exp_valid = 0;
    reg [271:0] exp_rec = 0;
    reg [TS_W-1:0] exp_ts_in = 0;
    integer     exp_pk = 0;

    integer seed = 1;
    integer errors = 0;
    integer checking = 0;
    integer phase = 0;
    // measurements
    integer lat_eop_min = 1 << 30, lat_eop_max = -1;
    integer lat_sop_min [0:7];
    integer lat_sop_max [0:7];
    integer n_lat_sop = 0;
    // coverage
    integer n_cls [0:5];
    integer n_ovf_seen = 0, n_stall_in_msg = 0, n_orphan = 0, n_double = 0, n_records = 0;
    integer n_resets_mid = 0, n_sat = 0;

    task fail(input [8*28-1:0] what, input [63:0] got, input [63:0] exp);
        begin
            errors = errors + 1;
            if (errors <= 10)
                $display("FAIL t=%0t phase %0d pkt %0d %0s: dut=%0h expected=%0h",
                         $time, phase, exp_pk, what, got, exp);
        end
    endtask

    function integer sat(input integer v);
        sat = (v > CNT_MAX) ? CNT_MAX : v;
    endfunction

    function integer type_slot(input [7:0] t);
        case (t)
            "A": type_slot = 0; "F": type_slot = 1; "E": type_slot = 2; "C": type_slot = 3;
            "X": type_slot = 4; "D": type_slot = 5; "U": type_slot = 6; default: type_slot = 7;
        endcase
    endfunction

    function integer len_of(input [7:0] t);
        case (t)
            "A": len_of = 36; "F": len_of = 40; "E": len_of = 31; "C": len_of = 36;
            "X": len_of = 23; "D": len_of = 19; "U": len_of = 35; default: len_of = 0;
        endcase
    endfunction

    task model_reset;
        begin
            m_in_msg = 0; m_pk = -1;
            e_msg = 0; e_other = 0; e_len = 0; e_side = 0; e_err = 0; e_ovf = 0;
            t_msg = 0; t_other = 0; t_len = 0; t_side = 0; t_err = 0; t_ovf = 0;
        end
    endtask

    // Model update at the clock edge, from the inputs the DUT samples at that same edge.
    always @(posedge clk) begin : model
        reg [3:0] cls;
        exp_valid = 0;
        if (rst) begin
            model_reset;
            checking = 1;
        end else if (in_valid && (in_sop || m_in_msg)) begin
            if (in_sop) begin
                if (m_in_msg) begin
                    begin e_len = e_len + 1; t_len = t_len + 1; end                     // previous message lost its eop
                    if (in_eop) n_double = n_double + 1;   // ... and this 1-byte one ends now
                end
                m_pk = drv_pk; m_ts_in = ts_now; m_sop_cyc = cyc;
            end
            m_in_msg = 1;
            if (in_eop) begin
                m_in_msg = 0;
                m_eop_cyc = cyc;
                cls = exp_mem[m_pk][275:272];
                exp_pk = m_pk;
                case (cls)
                    C_MSG: if (out_ready) begin
                               exp_valid = 1; exp_rec = exp_mem[m_pk][271:0]; exp_ts_in = m_ts_in;
                               begin e_msg = e_msg + 1; t_msg = t_msg + 1; end
                           end else begin
                               begin e_ovf = e_ovf + 1; t_ovf = t_ovf + 1; end n_ovf_seen = n_ovf_seen + 1;
                           end
                    C_OTHER: begin e_other = e_other + 1; t_other = t_other + 1; end
                    C_LEN:   begin e_len = e_len + 1; t_len = t_len + 1; end
                    C_SIDE:  begin e_side = e_side + 1; t_side = t_side + 1; end
                    C_ERR:   begin e_err = e_err + 1; t_err = t_err + 1; end
                    default: begin
                        errors = errors + 1;
                        $display("FAIL vector file: eop inside NOEOP packet %0d", m_pk);
                    end
                endcase
                n_cls[cls] = n_cls[cls] + 1;
            end
        end else if (in_valid) begin
            n_orphan = n_orphan + 1;
        end
        if (!rst && !in_valid && m_in_msg) n_stall_in_msg = n_stall_in_msg + 1;
        cyc = cyc + 1;
    end

    // Output check, at negedge (settled).
    task check;
        integer lat, ts;
        begin
            if (checking) begin
                if (out_valid !== exp_valid) fail("out_valid", out_valid, exp_valid);
                if (exp_valid && out_valid === 1'b1) begin
                    n_records = n_records + 1;
                    if (out_kind   !== exp_rec[271:268]) fail("out_kind",   out_kind,   exp_rec[271:268]);
                    if (out_type   !== exp_rec[267:260]) fail("out_type",   out_type,   exp_rec[267:260]);
                    if (out_locate !== exp_rec[259:244]) fail("out_locate", out_locate, exp_rec[259:244]);
                    if (out_ts     !== exp_rec[243:196]) fail("out_ts",     out_ts,     exp_rec[243:196]);
                    if (out_ref    !== exp_rec[195:132]) fail("out_ref",    out_ref,    exp_rec[195:132]);
                    if (out_new_ref!== exp_rec[131:68])  fail("out_new_ref",out_new_ref,exp_rec[131:68]);
                    if (out_side   !== exp_rec[64])      fail("out_side",   out_side,   exp_rec[64]);
                    if (out_shares !== exp_rec[63:32])   fail("out_shares", out_shares, exp_rec[63:32]);
                    if (out_price  !== exp_rec[31:0])    fail("out_price",  out_price,  exp_rec[31:0]);
                    if (out_ts_in  !== exp_ts_in)        fail("out_ts_in",  out_ts_in,  exp_ts_in);
                    // latency, measured in bus cycles: eop on the bus in cycle k -> out_valid in cycle k+lat
                    lat = cyc - m_eop_cyc;
                    if (lat < lat_eop_min) lat_eop_min = lat;
                    if (lat > lat_eop_max) lat_eop_max = lat;
                    if (phase == 2) begin
                        ts = type_slot(exp_rec[267:260]);
                        lat = cyc - m_sop_cyc;
                        if (lat < lat_sop_min[ts]) lat_sop_min[ts] = lat;
                        if (lat > lat_sop_max[ts]) lat_sop_max[ts] = lat;
                        n_lat_sop = n_lat_sop + 1;
                        if (lat != len_of(exp_rec[267:260])) fail("sop->out_valid at full rate", lat, len_of(exp_rec[267:260]));
                    end
                end
                // on a counter mismatch: report once, then resync the model to the DUT so one
                // missed/extra increment does not turn into an error on every later cycle
                if (cnt_msg   !== sat(e_msg))   begin fail("cnt_msg",   cnt_msg,   sat(e_msg));   if (cnt_msg   < CNT_MAX) e_msg   = cnt_msg;   end
                if (cnt_other !== sat(e_other)) begin fail("cnt_other", cnt_other, sat(e_other)); if (cnt_other < CNT_MAX) e_other = cnt_other; end
                if (cnt_len   !== sat(e_len))   begin fail("cnt_len",   cnt_len,   sat(e_len));   if (cnt_len   < CNT_MAX) e_len   = cnt_len;   end
                if (cnt_side  !== sat(e_side))  begin fail("cnt_side",  cnt_side,  sat(e_side));  if (cnt_side  < CNT_MAX) e_side  = cnt_side;  end
                if (cnt_err   !== sat(e_err))   begin fail("cnt_err",   cnt_err,   sat(e_err));   if (cnt_err   < CNT_MAX) e_err   = cnt_err;   end
                if (cnt_ovf   !== sat(e_ovf))   begin fail("cnt_ovf",   cnt_ovf,   sat(e_ovf));   if (cnt_ovf   < CNT_MAX) e_ovf   = cnt_ovf;   end
                if (e_len > CNT_MAX || e_msg > CNT_MAX) n_sat = n_sat + 1;
            end
        end
    endtask

    // one clock: wait for negedge, check, then the caller sets the next inputs
    task tick;
        begin
            @(negedge clk);
            check;
        end
    endtask

    task drive_idle;
        begin
            in_valid = 0;
            in_data = $random(seed); in_sop = $random(seed); in_eop = $random(seed); in_err = $random(seed);
        end
    endtask

    // drive word w (stall_pct: chance of an idle cycle before it; ready_pct: out_ready=1 chance)
    task send(input integer w, input integer stall_pct, input integer ready_pct);
        begin
            while (($random(seed) & 32'h7fffffff) % 100 < stall_pct) begin
                tick;
                drive_idle;
                out_ready = (($random(seed) & 32'h7fffffff) % 100) < ready_pct;
            end
            tick;
            {in_sop, in_eop, in_err, in_data} = in_mem[w];
            in_valid = 1;
            if (in_mem[w][10]) drv_pk = drv_pk + 1;
            out_ready = (($random(seed) & 32'h7fffffff) % 100) < ready_pct;
        end
    endtask

    task idle(input integer n);
        integer k;
        begin
            for (k = 0; k < n; k = k + 1) begin tick; drive_idle; out_ready = 1; end
        end
    endtask

    // send words [w0, w1)
    task stream(input integer w0, input integer w1, input integer stall_pct, input integer ready_pct);
        integer w;
        begin
            for (w = w0; w < w1; w = w + 1) send(w, stall_pct, ready_pct);
        end
    endtask

    task do_reset(input integer n);
        integer k;
        begin
            for (k = 0; k < n; k = k + 1) begin tick; rst = 1; drive_idle; end
            tick; rst = 0;
        end
    endtask

    // packet index p -> drv_pk must be p-1 before its sop is driven
    task restart_at(input integer p);
        begin
            drv_pk = p - 1;
        end
    endtask

    integer i, p, w, half, k;
    initial begin
        if ($value$plusargs("SEED=%d", seed)) ;
        $display("itch_parser_tb: TS_W=%0d CNT_W=%0d SEED=%0d", TS_W, CNT_W, seed);
        for (i = 0; i < MAXW; i = i + 1) in_mem[i] = 0;
        $readmemh({PATH, "parser_n.hex"}, n_mem);
        $readmemh({PATH, "parser_cnt.hex"}, cnt_mem);
        NW = n_mem[0]; NP = n_mem[1];
        if (NW === 32'bx || NW > MAXW || NP > MAXP || NW == 0) begin
            $display("FAIL vectors missing or too big (NW=%0d NP=%0d): run python -m tools.parser_vectors", NW, NP);
            $finish;
        end
        $readmemh({PATH, "parser_in.hex"}, in_mem, 0, NW - 1);
        $readmemh({PATH, "parser_exp.hex"}, exp_mem, 0, NP - 1);
        p = 0;
        for (i = 0; i < NW; i = i + 1) if (in_mem[i][10]) begin pk_start[p] = i; p = p + 1; end
        pk_start[p] = NW;
        if (p != NP) begin
            $display("FAIL vector files disagree: %0d sop words, %0d packets", p, NP);
            $finish;
        end
        for (i = 0; i < 8; i = i + 1) begin lat_sop_min[i] = 1 << 30; lat_sop_max[i] = -1; end
        for (i = 0; i < 6; i = i + 1) n_cls[i] = 0;
        $display("  %0d words, %0d packets", NW, NP);

        do_reset(3);

        // ---- phase 1: 30% stalls, out_ready = 1 ----
        phase = 1; restart_at(0);
        stream(0, NW, 30, 100);
        idle(3);
        if (t_msg != cnt_mem[0] || t_other != cnt_mem[1] || t_len != cnt_mem[2] ||
            t_side != cnt_mem[3] || t_err != cnt_mem[4] || t_ovf != cnt_mem[5]) begin
            errors = errors + 1;
            $display("FAIL TB model vs parser_cnt.hex: model %0d %0d %0d %0d %0d %0d, python %0d %0d %0d %0d %0d %0d",
                     t_msg, t_other, t_len, t_side, t_err, t_ovf,
                     cnt_mem[0], cnt_mem[1], cnt_mem[2], cnt_mem[3], cnt_mem[4], cnt_mem[5]);
        end

        // ---- phase 2: back-to-back, measure sop -> out_valid ----
        phase = 2; restart_at(0);
        stream(0, NW, 0, 100);
        idle(3);

        // ---- phase 3: 10% stalls, random out_ready ----
        phase = 3; restart_at(0);
        stream(0, NW, 10, 50);
        idle(3);

        // ---- phase 4: reset in the middle of a message, then resend from that packet ----
        phase = 4;
        for (k = 0; k < 4; k = k + 1) begin
            // a packet with at least 10 bytes
            p = (($random(seed) & 32'h7fffffff) % (NP - 300));
            while (pk_start[p + 1] - pk_start[p] < 10) p = p + 1;
            restart_at(p);
            if (k < 3) half = (pk_start[p + 1] - pk_start[p]) / 2;
            else       half = pk_start[p + 1] - pk_start[p] - 1;      // stop right before the last byte
            stream(pk_start[p], pk_start[p] + half, 10, 100);
            if (k == 3) begin
                // reset asserted while the LAST byte (eop if the packet has one) is on the bus
                tick;
                {in_sop, in_eop, in_err, in_data} = in_mem[pk_start[p] + half];
                in_valid = 1; rst = 1;
                tick; rst = 0; drive_idle;
            end else begin
                do_reset(2);
            end
            n_resets_mid = n_resets_mid + 1;
            restart_at(p);
            stream(pk_start[p], pk_start[p + 200], 10, 80);
            idle(3);
        end

        idle(5);

        // ---- report ----
        $display("  records checked %0d; classes msg %0d other %0d len %0d side %0d err %0d; ovf %0d",
                 n_records, n_cls[0], n_cls[1], n_cls[2], n_cls[3], n_cls[4], n_ovf_seen);
        $display("  stalls inside a message %0d, orphan bytes %0d, noeop+1-byte double count %0d, mid-message resets %0d",
                 n_stall_in_msg, n_orphan, n_double, n_resets_mid);
        $display("  MEASURED eop cycle -> out_valid cycle: min %0d max %0d (expected: 1)", lat_eop_min, lat_eop_max);
        $display("  MEASURED sop -> out_valid at 1 byte/cycle (phase 2, %0d records):", n_lat_sop);
        $display("    A %0d..%0d  F %0d..%0d  E %0d..%0d  C %0d..%0d  X %0d..%0d  D %0d..%0d  U %0d..%0d",
                 lat_sop_min[0], lat_sop_max[0], lat_sop_min[1], lat_sop_max[1], lat_sop_min[2], lat_sop_max[2],
                 lat_sop_min[3], lat_sop_max[3], lat_sop_min[4], lat_sop_max[4], lat_sop_min[5], lat_sop_max[5],
                 lat_sop_min[6], lat_sop_max[6]);
        if (lat_eop_min != 1 || lat_eop_max != 1) begin
            errors = errors + 1; $display("FAIL eop -> out_valid latency is not exactly 1");
        end
        for (i = 0; i < 7; i = i + 1)
            if (lat_sop_max[i] < 0) begin errors = errors + 1; $display("FAIL coverage: no phase-2 record of type %0d", i); end
        for (i = 0; i < 5; i = i + 1)
            if (n_cls[i] == 0) begin errors = errors + 1; $display("FAIL coverage: class %0d never seen", i); end
        if (n_ovf_seen == 0)     begin errors = errors + 1; $display("FAIL coverage: no ovf"); end
        if (n_stall_in_msg == 0) begin errors = errors + 1; $display("FAIL coverage: no stall inside a message"); end
        if (n_orphan == 0)       begin errors = errors + 1; $display("FAIL coverage: no orphan byte"); end
        if (n_double == 0)       begin errors = errors + 1; $display("FAIL coverage: missing eop + 1-byte message never happened"); end
        if (CNT_W <= 4 && n_sat == 0) begin errors = errors + 1; $display("FAIL coverage: counters never saturated"); end
        if (errors == 0) $display("ALL PASS");
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #100_000_000;
        $display("FAIL timeout");
        $finish;
    end
endmodule
