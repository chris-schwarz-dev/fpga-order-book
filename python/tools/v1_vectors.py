"""Test vectors for rtl/sim/top/top_v1_tb.v (spec: docs/specs/top_v1.md section 5).

Usage (from python/):   python -m tools.v1_vectors [--n 400] [--seed 1] [--gap 30] [-o ../build/sim]

Messages: hexgen.build (directed() corner cases + random, ~5 % must-reject), one message per frame
(send_data.pack max_count=1), framed exactly as send_data.py sends them (default endpoints, Mold session
ORDERBOOK1, seq from 1), FCS appended: what the PHY delivers on port A.

Writes
  top_v1_in.hex   one word per rxc cycle: {dv, er, data} = 10 bits (same format as rgmii_vectors);
                  idle words carry random in-band status bits, preamble 7 x 55 + D5 before every frame
  top_v1_n.hex    number of words, number of messages
  top_v1_exp.hex  per message: {result[3:0], best_bid_price[31:0], best_ask_price[31:0]} = 17 hex digits,
                  from the oracle (book/oracle.py) AFTER the message; 0 = no level on that side
"""
import argparse
import random
import sys
from pathlib import Path

from book.oracle import Book
from itch.codec import encode
from itch.replay import apply
from net.frames import Endpoints, build_frame, crc32_eth, ip4, mac
from tools.hexgen import RESULT, build
import send_data as sd


def expected(msgs):
    book = Book(depth=5, strict=False)
    out = []
    for m in msgs:
        before = dict(book.errors)
        apply(book, m)
        moved = [k for k, v in book.errors.items() if v != before.get(k, 0)]
        res = RESULT[moved[0] if moved else None]
        bid, ask = book.best('B'), book.best('S')
        out.append((res, bid[0] if bid else 0, ask[0] if ask else 0))
    return out


def frames(msgs):
    cfg = Endpoints(dst_mac=mac(sd.DEFAULT_DST_MAC), src_mac=mac(sd.DEFAULT_SRC_MAC),
                    src_ip=ip4(sd.DEFAULT_SRC_IP), dst_ip=ip4(sd.DEFAULT_DST_IP),
                    src_port=sd.DEFAULT_SRC_PORT, dst_port=sd.DEFAULT_DST_PORT)
    packets = sd.pack([encode(m) for m in msgs], max_count=1)
    out = []
    for seq, ms in packets:
        f = build_frame(cfg, sd.DEFAULT_SESSION, seq, ms, with_fcs=True)
        assert crc32_eth(f[:-4]).to_bytes(4, 'little') == f[-4:]
        out.append(f)
    return out


def words(frs, gap, rng):
    w = []
    for f in frs:
        for _ in range(gap):
            w.append((rng.randrange(2) << 8) | rng.randrange(256))      # dv = 0, in-band status garbage
        for b in [0x55] * 7 + [0xD5] + list(f):
            w.append((1 << 9) | b)
    for _ in range(gap):
        w.append(0)
    return w


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument('--n', type=int, default=400, help="random messages after directed()")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--gap', type=int, default=30, help="idle rxc cycles between frames (>= 12)")
    ap.add_argument('-o', '--out', default=str(Path(__file__).resolve().parents[2] / 'build' / 'sim'))
    a = ap.parse_args(argv)
    if a.gap < 12:
        raise SystemExit("--gap must be >= 12 (inter-frame gap)")

    msgs = build(a.n, a.seed)
    exp = expected(msgs)
    w = words(frames(msgs), a.gap, random.Random(a.seed))
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / 'top_v1_in.hex').write_text(''.join('%03x\n' % x for x in w))
    (out / 'top_v1_n.hex').write_text('%08x\n%08x\n' % (len(w), len(msgs)))
    (out / 'top_v1_exp.hex').write_text(''.join('%01x%08x%08x\n' % e for e in exp))
    print("v1_vectors: %d messages, %d rxc words, %d rejects expected -> %s"
          % (len(msgs), len(w), sum(1 for e in exp if e[0]), out))
    return 0


if __name__ == '__main__':
    sys.exit(main())
