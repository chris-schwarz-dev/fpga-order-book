"""Test vectors for rtl/sim/eth/udp_tx_tb.v and rtl/sim/top/event_formatter_tb.v (spec: docs/specs/udp_tx.md).

Usage (from python/):   python -m tools.tx_vectors [--seed 1] [-n 150] [-o ../build/sim]

udp_tx, for each payload length L in (32, 5)  (the TB parameter PAY_LEN picks the files):
  udptx<L>_in.hex   one producer word per line: {last, sop, eop, data} = 11 bits ("last" = last word of a packet,
                    only the TB driver uses it to place gaps)
  udptx<L>_exp.hex  expected output frame bytes, frames back to back, each 42 + L bytes:
                    dst MAC, src MAC, 0800, build_ipv4(build_udp(payload), ident=0)   (net/frames.py, no padding, no FCS)
  udptx<L>_n.hex    words, packets, expected cnt_err
Packet kinds: good | no sop on the first byte | eop too early (payload zero padded) | no eop on the last byte.

event_formatter:
  ev_in.hex    one event per line, 146 bits = 37 hex digits: {type, reason, side, kill, ts_in, ts_out, price, qty}
  ev_rec.hex   the 32-byte record of that event WITHOUT the sequence number (bytes 4..7 = 0), 64 hex digits, struct.pack
  ev_n.hex     number of events
"""
import argparse
import random
import struct
import sys
from pathlib import Path

from net.frames import build_ipv4, build_udp, u16, mac, ip4

DST_MAC, SRC_MAC = mac('02:00:00:00:00:01'), mac('02:00:00:00:00:02')     # = udp_tx defaults
DST_IP, SRC_IP = ip4('192.168.10.1'), ip4('192.168.10.2')
SRC_PORT = DST_PORT = 6001


def frame(payload):
    ip = build_ipv4(SRC_IP, DST_IP, build_udp(SRC_PORT, DST_PORT, bytes(payload)), ident=0)
    return DST_MAC + SRC_MAC + u16(0x0800) + ip


def udp_tx(length, n, rng):
    words, exp, errs = [], bytearray(), 0
    for i in range(n):
        data = bytes(rng.randrange(256) for _ in range(length))
        kind = rng.choices(['good', 'nosop', 'early', 'noeop'], [0.55, 0.15, 0.15, 0.15])[0]
        if length < 2 and kind == 'early':
            kind = 'good'
        if i < 4:
            kind = ['good', 'nosop', 'early', 'noeop'][i]            # every kind at least once
        sent, payload = data, data
        if kind == 'early':
            k = rng.randint(1, length - 1)                           # eop on byte k-1: k bytes are sent
            sent, payload = data[:k], data[:k] + bytes(length - k)
        for j, b in enumerate(sent):
            sop = int(j == 0 and kind != 'nosop')
            eop = int(j == len(sent) - 1 and kind != 'noeop')
            words.append((int(j == len(sent) - 1) << 10) | (sop << 9) | (eop << 8) | b)
        errs += kind != 'good'
        exp += frame(payload)
    return words, bytes(exp), errs


def event(rng):
    return (rng.randrange(1, 4), rng.randrange(0, 6), rng.randrange(2), rng.randrange(2),
            rng.getrandbits(32), rng.getrandbits(32), rng.getrandbits(32), rng.getrandbits(32))


def record(ev):
    typ, reason, side, kill, ts_in, ts_out, price, qty = ev
    return struct.pack('>BBBBI QQ II', typ, reason, side, kill, 0, ts_in, ts_out, price, qty)


def pack_event(ev):
    typ, reason, side, kill, ts_in, ts_out, price, qty = ev
    return (typ << 138 | reason << 130 | side << 129 | kill << 128 | ts_in << 96 | ts_out << 64
            | price << 32 | qty)


def main(argv=None):
    ap = argparse.ArgumentParser(description="udp_tx / event_formatter test vectors")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('-n', type=int, default=150)
    ap.add_argument('-o', '--out', default=str(Path(__file__).resolve().parents[2] / 'build' / 'sim'))
    a = ap.parse_args(argv)
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    rng = random.Random(a.seed)
    for length in (32, 5):
        words, exp, errs = udp_tx(length, a.n, rng)
        (out / f'udptx{length}_in.hex').write_text(''.join(f"{w:03x}\n" for w in words))
        (out / f'udptx{length}_exp.hex').write_text(''.join(f"{b:02x}\n" for b in exp))
        (out / f'udptx{length}_n.hex').write_text(f"{len(words):08x}\n{a.n:08x}\n{errs:08x}\n")
        print(f"tx_vectors udp_tx L={length}: {a.n} packets, {len(words)} words, {len(exp)} frame bytes, {errs} bad")
    evs = [event(rng) for _ in range(a.n * 4)]
    (out / 'ev_in.hex').write_text(''.join(f"{pack_event(e):037x}\n" for e in evs))
    (out / 'ev_rec.hex').write_text(''.join(record(e).hex() + "\n" for e in evs))
    (out / 'ev_n.hex').write_text(f"{len(evs):08x}\n")
    print(f"tx_vectors event_formatter: {len(evs)} events")
    return 0


if __name__ == '__main__':
    sys.exit(main())
