"""Read stats_uart blocks from the board and print them as a table.

Usage (from python/, needs `pip install pyserial`):
    python -m tools.uart_read COM5 --names m3          # one table per block, with the delta since the last block
    python -m tools.uart_read COM5 --names v1 --once   # print one block and exit (for scripts)

stats_uart prints, every PERIOD cycles, one line per value and then an empty line:
    "NN=xxxxxxxx\\r\\n"   NN = value index (2 hex digits), xxxxxxxx = value (8 hex digits)
All values of a block were snapshotted in the same clock cycle on the board.
"""
import argparse
import re
import sys

LINE = re.compile(r"^([0-9a-fA-F]{2})=([0-9a-fA-F]{8})$")


def _m5_names():
    """top_v2 header comment: 25 fixed values, NB = 16 histogram bins, DUMP = 5 levels per side."""
    n = ["n_msgs", "ok", "unknown", "dup", "bad_add", "bad_qty", "overfill", "overcancel", "map_full", "no_slot",
         "p_msg", "p_other", "p_len", "p_side", "p_err", "p_ovf", "filtered",
         "msgq_high_water", "max_cycles", "degraded",
         "lat_n", "lat_min", "lat_max", "lat_sum_lo", "lat_sum_hi"]
    n += ["hist%d" % i for i in range(16)]
    for side in ("bid", "ask"):
        for k in range(5):
            n += ["%s_price_%d" % (side, k), "%s_agg_%d" % (side, k), "%s_cnt_%d" % (side, k)]
    return n


# Same order as the `values` concatenation in each top (index 0 first). Keep in sync with the RTL headers.
NAMES = {
    "m3": ["mac_ok", "mac_crc", "mac_runt", "mac_long", "mac_rxer", "mac_pre",              # top_m3.v
           "udp_ok", "udp_not_mine", "udp_not_ip", "udp_csum", "udp_port", "udp_len", "udp_mac_err"],
    "m5": _m5_names(),                                                                      # top_v2.v
    "v1": ["rx_mac_ok", "rx_mac_crc", "rx_udp_ok", "mold_pkt", "mold_gap", "mold_lost",     # top_v1.v
           "rxq_ovf", "mold_expected_seq",
           "p_msg", "p_err", "p_len", "p_ovf", "c_ok", "c_unknown", "msgq_high_water", "max_cycles",
           "lat_n", "lat_min", "lat_max", "lat_sum_lo", "lat_sum_hi",
           "ev_events", "ev_dropped", "udp_tx_pkts", "mac_tx_frames", "mac_tx_drop", "snapshots"],
}


def blocks(lines):
    """Group text lines into blocks {index: value}. A block ends at an empty line.

    Lines that do not match the format (UART noise, a block cut at start-up) are counted in
    block["_bad"] instead of being silently dropped.
    """
    cur, bad = {}, 0
    for raw in lines:
        s = raw.strip()
        if not s:
            if cur or bad:
                cur["_bad"] = bad
                yield cur
            cur, bad = {}, 0
            continue
        m = LINE.match(s)
        if m:
            cur[int(m.group(1), 16)] = int(m.group(2), 16)
        else:
            bad += 1


def table(block, names, prev=None):
    """Format one block. Values wrap at 32 bits, so the delta is taken modulo 2**32."""
    out = []
    for i in sorted(k for k in block if k != "_bad"):
        name = names[i] if i < len(names) else "v%d" % i
        v = block[i]
        d = "" if prev is None or i not in prev else "%+d" % ((v - prev[i]) % (1 << 32))
        out.append("%2d %-18s %10d  0x%08x  %s" % (i, name, v, v, d))
    if block.get("_bad"):
        out.append("   (%d malformed lines)" % block["_bad"])
    return "\n".join(out)


def _serial_lines(port, baud):
    import serial                                       # imported here so the tests do not need pyserial
    with serial.Serial(port, baud, timeout=None) as s:
        while True:
            yield s.readline().decode("ascii", errors="replace")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("port")
    ap.add_argument("--names", choices=sorted(NAMES), default="m3")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--once", action="store_true")
    a = ap.parse_args(argv)
    prev, first = None, True
    for b in blocks(_serial_lines(a.port, a.baud)):
        if first:                                        # the first block may have started mid-way
            first = False
            if 0 not in b:
                continue
        print(table(b, NAMES[a.names], prev), flush=True)
        print(flush=True)
        if a.once:
            return 0
        prev = b
    return 0


if __name__ == "__main__":
    sys.exit(main())
