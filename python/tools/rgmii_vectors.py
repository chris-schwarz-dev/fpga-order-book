"""Test vectors for rtl/sim/eth/rgmii_rx_phy_tb.v and rtl/sim/top/top_m3_tb.v (spec: docs/specs/m3_hello_wire.md).

Usage (from python/):   python -m tools.rgmii_vectors [--seed 1] [-n 40] [-o ../build/sim]

One input word per rxc CYCLE (= one byte on the GMII side of the PHY adapter): {dv, er, data} = 10 bits.
The TB turns each word into two RGMII half-cycles:
    rising edge : rxd = data[3:0], ctl = dv        falling edge: rxd = data[7:4], ctl = dv ^ er
Between frames dv = 0 and the data/er bits are random: that is the in-band status the RTL8211F puts on the
wires, which the adapter must pass on and eth_mac must ignore.

Writes (all $readmemh-readable)
  rgmii_in.hex   / rgmii_n.hex / rgmii_cnt.hex   PHY bench: MAC counters  ok crc runt long rxer pre
  top_in.hex     / top_n.hex   / top_cnt.hex      top_m3 bench: the 13 stats values (6 MAC + 7 UDP counters)
The PHY stream additionally contains frames the UDP counters have no clean answer for (runt, long, bad
preamble, dying preamble). The top stream has only frames whose effect on every counter is known.
"""
import argparse
import random
import sys
from pathlib import Path

from net.frames import crc32_eth
from tools import udp_vectors
from tools.udp_vectors import COUNTERS

MAC = ('ok', 'crc', 'runt', 'long', 'rxer', 'pre')
MIN_FRAME, MAX_FRAME = 64, 1518


class Wire:
    """One thing on the wire: preamble + SFD + body (dst MAC .. FCS), or a broken variant of it."""
    def __init__(self, body, why, er_at=None, pre='ok', udp=None):
        self.body, self.why, self.er_at, self.pre = bytes(body), why, er_at, pre
        self.udp = udp or {}                        # effect on the UDP counters

    def mac_counter(self):
        if self.pre == 'bad':
            return 'pre'
        if self.pre == 'die':
            return None
        n = len(self.body)
        if self.er_at is not None:
            return 'rxer'
        if n < MIN_FRAME:
            return 'runt'
        if n > MAX_FRAME:
            return 'long'
        return 'crc' if crc32_eth(self.body[:-4]).to_bytes(4, 'little') != self.body[-4:] else 'ok'

    def words(self, rng, gap):
        w = []
        for _ in range(gap):                         # idle: dv = 0, rest = in-band status garbage
            w.append((rng.randrange(2) << 8) | rng.randrange(256))
        if self.pre == 'die':
            pre = [0x55] * rng.randint(1, 5)         # dv drops before the SFD
        else:
            pre = [0x55] * 7 + [0xD5]
            if self.pre == 'bad':
                pre[rng.randint(0, 6)] = 0x54        # a byte that is neither 55 nor the SFD
        for b in pre:
            w.append((1 << 9) | b)
        if self.pre != 'die':
            for i, b in enumerate(self.body):
                w.append((1 << 9) | (int(i == self.er_at) << 8) | b)
        return w


def with_fcs(data):
    return bytes(data) + crc32_eth(bytes(data)).to_bytes(4, 'little')


def build(n, seed, extras):
    rng = random.Random(seed)
    frames, _ = udp_vectors.build(n, seed)
    out = []
    for fr in frames:
        if fr.why.startswith('cut'):                 # eth_mac only delivers whole frames
            continue
        er_at = rng.randrange(len(fr.data) + 4) if fr.err else None
        out.append(Wire(with_fcs(fr.data), fr.why, er_at, udp=fr.cnt))
    # a good UDP frame with one FCS bit flipped: MAC crc + 1, UDP sees in_err -> mac_err + 1 (and nothing else)
    good = [f for f in frames if f.why == 'good']
    for i in range(3):
        b = bytearray(with_fcs(good[i].data))
        b[-1 - i] ^= 1 << i
        out.append(Wire(b, 'bad FCS', udp={'mac_err': 1}))
    if extras:
        for ln in (10, 30, 45):                      # runts, valid FCS: 14 + 4 .. 49 bytes < 64
            out.append(Wire(with_fcs(bytes(rng.randrange(256) for _ in range(ln))), f'runt {ln + 4}'))
        out.append(Wire(with_fcs(bytes(rng.randrange(256) for _ in range(1600))), 'long 1604'))
        out.append(Wire(with_fcs(good[0].data), 'bad preamble', pre='bad'))
        out.append(Wire(with_fcs(good[0].data), 'dies in preamble', pre='die'))
        out.append(Wire(with_fcs(good[1].data), 'preamble ok again', udp=good[1].cnt))
    rng.shuffle(out)
    return rng, out


def write(out, rng, name, outdir, udp):
    words, exp = [], dict.fromkeys(['m_' + k for k in MAC] + ['u_' + k for k in COUNTERS], 0)
    words += [(rng.randrange(2) << 8) | rng.randrange(256) for _ in range(80)]   # idle lead-in
    for fw in out:
        words += fw.words(rng, 12 + rng.randrange(8))
        c = fw.mac_counter()
        if c:
            exp['m_' + c] += 1
        for k, v in fw.udp.items():
            exp['u_' + k] += v
    words += [(rng.randrange(2) << 8) | rng.randrange(256) for _ in range(40)]   # idle tail
    (outdir / f'{name}_in.hex').write_text(''.join(f"{w:03x}\n" for w in words))
    (outdir / f'{name}_n.hex').write_text(f"{len(words):08x}\n")
    keys = ['m_' + k for k in MAC] + (['u_' + k for k in COUNTERS] if udp else [])
    (outdir / f'{name}_cnt.hex').write_text(''.join(f"{exp[k]:08x} // {k}\n" for k in keys))
    return len(words), {k: exp[k] for k in keys}


def main(argv=None):
    ap = argparse.ArgumentParser(description="RGMII / top_m3 test vectors")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('-n', type=int, default=60, help="size of the udp_vectors run this is built from")
    ap.add_argument('-o', '--out', default=str(Path(__file__).resolve().parents[2] / 'build' / 'sim'))
    a = ap.parse_args(argv)
    outdir = Path(a.out)
    outdir.mkdir(parents=True, exist_ok=True)
    for name, extras, udp in (('rgmii', True, False), ('top', False, True)):
        rng, frames = build(a.n, a.seed, extras)
        nw, exp = write(frames, rng, name, outdir, udp)
        print(f"rgmii_vectors {name}: {len(frames)} frames, {nw} cycles, counters {exp}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
