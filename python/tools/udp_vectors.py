"""Test vectors for rtl/sim/eth/eth_udp_rx_tb.v (spec: docs/specs/eth_udp_rx.md section 3).

Usage (from python/):   python -m tools.udp_vectors [--seed 1] [-n 400] [-o ../build/sim]

Frames are what eth_mac outputs: dst MAC .. end of Ethernet payload (incl. padding), NO preamble, NO FCS.
Writes ($readmemh-readable)
  udp_in.hex    one 12-bit word per frame byte: {out, sop, eop, err, data}
                out = 1: the DUT must output a payload byte exactly 1 cycle after accepting this byte
                (a payload byte; or, for a padded frame, the eop byte that releases the held last byte)
  udp_exp.hex   one line per expected output byte: {sop, eop, err, data} (3 hex)
  udp_n.hex     number of input words, number of output words
  udp_cnt.hex   expected: ok not_mine not_ip csum port len mac_err

Each bad frame breaks exactly ONE thing; the IPv4 checksum is rebuilt after every edit except the
deliberate checksum error (otherwise every bad frame would also be a checksum test).
"""
import argparse
import random
import sys
from pathlib import Path

from itch.codec import encode
from gen.stimulus import generate
from net.frames import (Endpoints, build_frame, build_eth, build_ipv4, build_udp, mac, ip4,
                        inet_checksum, u16)

COUNTERS = ('ok', 'not_mine', 'not_ip', 'csum', 'port', 'len', 'mac_err')
CFG = Endpoints(dst_mac=mac('02:00:00:00:00:02'), src_mac=mac('02:00:00:00:00:01'),
                src_ip=ip4('192.168.10.1'), dst_ip=ip4('192.168.10.2'), src_port=5000, dst_port=6000)
ETH, IP, UDP = 14, 34, 42                     # offsets: IP header, UDP header, UDP payload


def fix_ip_checksum(f):
    f[24:26] = b'\x00\x00'
    f[24:26] = u16(inet_checksum(f[ETH:ETH + 20]))
    return f


class Frame:
    def __init__(self, data, why, payload=None, err=False):
        self.data, self.why, self.err = bytearray(data), why, err
        self.payload = payload                 # None = nothing comes out

    def words(self):
        """-> input words, expected output words."""
        n = len(self.data)
        ins, outs = [], []
        pay = self.payload or b''
        last_pay = UDP + len(pay) - 1
        for i, byte in enumerate(self.data):
            sop, eop = int(i == 0), int(i == n - 1)
            err = int(self.err and eop)
            out = 0
            if pay and UDP <= i <= last_pay:
                held = (i == last_pay and not eop)          # last payload byte with padding behind it
                out = int(not held)
            if pay and eop and i > last_pay:                # eop in the padding: releases the held byte
                out = 1
            ins.append((out << 11) | (sop << 10) | (eop << 9) | (err << 8) | byte)
        if pay:
            cut = n - 1 < last_pay                          # frame ended inside the payload
            got = pay[:n - UDP] if cut else pay
            for k, byte in enumerate(got):
                last = k == len(got) - 1
                outs.append((int(k == 0) << 10) | (int(last) << 9)
                            | (int(last and (cut or self.err)) << 8) | byte)
        return ins, outs


def build(n, seed):
    rng = random.Random(seed)
    pool = [encode(m) for m in generate(n * 12, seed=seed, start_ref=100)]
    pi = 0
    seq = 1
    frames, exp = [], dict.fromkeys(COUNTERS, 0)

    def good_frame(k=None):
        nonlocal pi, seq
        k = k or rng.randint(1, 20)
        msgs, pi = pool[pi:pi + k], pi + k
        assert len(msgs) == k, "message pool exhausted"
        f = build_frame(CFG, 'SESSION001', seq, msgs, ident=seq & 0xFFFF)
        seq += k
        return bytearray(f), bytes(f[UDP:UDP + int.from_bytes(f[38:40], 'big') - 8])

    def add(fr, **cnt):
        fr.cnt = cnt                            # this frame's counter effect (rgmii_vectors uses it)
        frames.append(fr)
        for c, v in cnt.items():
            exp[c] += v

    def bad(edit, why, counter):
        f, _ = good_frame()
        edit(f)
        if counter != 'csum':
            fix_ip_checksum(f)
        add(Frame(f, why), **{counter: 1})

    def small(payload, why, err=False):
        f = bytearray(build_eth(CFG.dst_mac, CFG.src_mac,
                                build_ipv4(CFG.src_ip, CFG.dst_ip, build_udp(5000, 6000, payload)), False))
        add(Frame(f, why, payload or None, err), **({'mac_err': 1} if err else {'ok': 1}))

    def set_bytes(off, val):
        def e(f):
            f[off:off + len(val)] = val
        return e

    def lying_length():
        # ip_len / udp_len agree with each other but claim 2075 payload bytes in a ~150-byte frame.
        # 42 + 2075 - 9 = 2108 = 2048 + 60: an 11-bit pay_end wraps to 60 and the frame looks complete.
        f, _ = good_frame()
        f[16:18], f[38:40] = u16(2095), u16(2075)
        fix_ip_checksum(f)
        claimed = bytes(f[UDP:]) + bytes(2075 - 8 - (len(f) - UDP))
        add(Frame(f, 'lying length (2075 claimed)', claimed), len=1)

    cases = [
        lying_length,
        lambda: bad(set_bytes(0, mac('02:00:00:00:00:03')), 'other dst MAC', 'not_mine'),
        lambda: bad(set_bytes(0, b'\xff' * 6), 'broadcast MAC', 'not_mine'),
        lambda: bad(set_bytes(12, b'\x86\xdd'), 'ethertype IPv6', 'not_ip'),
        lambda: bad(set_bytes(14, b'\x46'), 'IHL 6', 'not_ip'),
        lambda: bad(set_bytes(20, u16(0x6000)), 'DF + MF set', 'not_ip'),
        lambda: bad(set_bytes(20, u16(0x0001)), 'fragment offset 1', 'not_ip'),
        lambda: bad(set_bytes(23, b'\x06'), 'protocol TCP', 'not_ip'),
        lambda: bad(lambda f: f.__setitem__(slice(24, 26), u16((int.from_bytes(f[24:26], 'big') + 1) & 0xFFFF)),
                    'IPv4 checksum + 1', 'csum'),
        lambda: bad(set_bytes(30, ip4('192.168.10.3')), 'other dst IP', 'not_mine'),
        lambda: bad(set_bytes(36, u16(6001)), 'other port', 'port'),
        lambda: bad(lambda f: f.__setitem__(slice(38, 40), u16(int.from_bytes(f[38:40], 'big') + 1)),
                    'UDP length != ip_len - 20', 'len'),
        # ip_len 27 and udp_len 7 agree (7 == 27 - 20): only the ">= 8" check can catch it
        lambda: bad(lambda f: (set_bytes(16, u16(27))(f), set_bytes(38, u16(7))(f)), 'UDP length 7 (< 8)', 'len'),
        lambda: small(bytes(rng.randrange(256) for _ in range(4)), 'tiny payload, padded'),
        lambda: small(b'', 'empty UDP payload, padded'),
        lambda: small(bytes(rng.randrange(256) for _ in range(3)), 'tiny payload, padded, in_err', err=True),
    ]

    while pi < n * 10:
        r = rng.random()
        if r < 0.5:
            f, p = good_frame()
            add(Frame(f, 'good', p), ok=1)
        elif r < 0.56:
            f, p = good_frame()
            add(Frame(f, 'good, in_err on eop', p, err=True), mac_err=1)
        elif r < 0.62:                                           # cut inside the payload
            f, p = good_frame()
            add(Frame(f[:rng.randint(UDP + 1, len(f) - 1)], 'cut in payload', p), len=1)
        elif r < 0.65:                                           # cut inside the header
            f, _ = good_frame()
            add(Frame(f[:rng.randint(1, UDP)], 'cut in header'), len=1)
        elif r < 0.67:                                           # not ours AND in_err: both counters
            f, _ = good_frame()
            f[36:38] = u16(7000)
            fix_ip_checksum(f)
            add(Frame(f, 'other port + in_err', err=True), port=1, mac_err=1)
        else:
            rng.choice(cases)()
    for c in cases:                                              # every case at least once
        c()
    return frames, exp


def write(frames, exp, out):
    out.mkdir(parents=True, exist_ok=True)
    ins, outs = [], []
    for fr in frames:
        a, b = fr.words()
        ins += a
        outs += b
    assert sum(w >> 11 for w in ins) == len(outs)
    (out / 'udp_in.hex').write_text(''.join(f"{w:03x}\n" for w in ins))
    (out / 'udp_exp.hex').write_text(''.join(f"{w:03x}\n" for w in outs))
    (out / 'udp_n.hex').write_text(f"{len(ins):08x}\n{len(outs):08x}\n")
    (out / 'udp_cnt.hex').write_text(''.join(f"{exp[k]:08x} // {k}\n" for k in COUNTERS))
    return len(ins), len(outs)


def main(argv=None):
    ap = argparse.ArgumentParser(description="eth_udp_rx test vectors")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('-n', type=int, default=400, help="size of the run (approx. frames)")
    ap.add_argument('-o', '--out', default=str(Path(__file__).resolve().parents[2] / 'build' / 'sim'))
    a = ap.parse_args(argv)
    frames, exp = build(a.n, a.seed)
    nw, no = write(frames, exp, Path(a.out))
    print(f"udp_vectors: {len(frames)} frames, {nw} bytes in, {no} bytes out, counters {exp}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
