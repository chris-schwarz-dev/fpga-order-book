"""Test vectors for rtl/sim/itch/moldudp64_rx_tb.v (spec: docs/specs/moldudp64_rx.md section 4).

Usage (from python/):   python -m tools.mold_vectors [--seed 1] [-n 300] [-o ../build/sim]

Writes ($readmemh-readable)
  mold_in.hex    one 12-bit word per payload byte: {out, sop, eop, err, data[7:0]}
                 out = 1: this byte must appear on the output exactly 1 cycle after it is accepted
  mold_exp.hex   one line per expected OUTPUT byte: {sop, eop, err, data} (3 hex) + seq (16 hex)
  mold_n.hex     number of input words, number of expected output words
  mold_cnt.hex   expected: pkt hb eos gap dup session trunc trail err_pkt lost expected_seq (16 hex each)

Expectations come from how each packet was BUILT (which bytes are message bytes, which case was injected),
never from a byte-level model of the receiver, so an RTL mistake cannot be copied into the expectation.
"""
import argparse
import random
import sys
from pathlib import Path

from itch.codec import encode
from gen.stimulus import generate

COUNTERS = ('pkt', 'hb', 'eos', 'gap', 'dup', 'session', 'trunc', 'trail', 'err_pkt', 'lost')


def header(session, seq, count):
    return session.encode().ljust(10)[:10] + seq.to_bytes(8, 'big') + count.to_bytes(2, 'big')


class Pkt:
    """data, out flag per byte, expected output words (sop, eop, err, byte, seq), eop/err of the packet."""
    def __init__(self, session, seq, msgs, why):
        self.data = bytearray(header(session, seq, len(msgs)))
        self.out = [0] * 20
        self.words = []
        self.msg_end = []                       # index (in data) of the last byte of each message
        for j, m in enumerate(msgs):
            self.data += len(m).to_bytes(2, 'big')
            self.out += [0, 0]
            for k, byte in enumerate(m):
                self.words.append([int(k == 0), int(k == len(m) - 1), 0, byte, seq + j])
                self.out.append(1)
            self.data += m
            self.msg_end.append(len(self.data) - 1)
        self.eop, self.err, self.why = True, False, why

    def cut(self, keep):
        """Keep the first `keep` bytes. A message byte that is now last but was not its message's last
        becomes eop + err (cut short); the dropped bytes produce nothing."""
        n_out = sum(self.out[:keep])
        self.data, self.out, self.words = self.data[:keep], self.out[:keep], self.words[:n_out]
        last = keep - 1
        if self.out[last] and last not in self.msg_end:
            self.words[-1][1] = 1
            self.words[-1][2] = 1
        return self


def build(n, seed):
    rng = random.Random(seed)
    pool = [encode(m) for m in generate(n * 3, seed=seed, start_ref=100)]
    pi = 0

    def take(k):
        nonlocal pi
        out = pool[pi:pi + k]
        pi += k
        assert len(out) == k, "message pool exhausted: raise -n"
        return out

    exp = dict.fromkeys(COUNTERS, 0)
    pkts = []
    session, nxt, hist, n_sess = 'SESSION001', 1, [], 1

    def add(p, **cnt):
        pkts.append(p)
        exp['pkt'] += 1
        for k, v in cnt.items():
            exp[k] += v

    def good(k=None, why='good'):
        nonlocal nxt
        k = k or rng.randint(1, 12)
        p = Pkt(session, nxt, take(k), why)
        nxt += k
        return p

    add(good())                                                  # first packet locks
    hist.append(bytes(pkts[-1].data))
    events = (['good'] * 30 + ['hb', 'gap', 'dup', 'trunc_msg', 'trunc_hdr', 'trunc_len', 'boundary',
              'trail', 'err', 'eos', 'newsession', 'zerolen', 'noeop'] * 3 + ['noeop_1byte'])
    while pi < n:
        ev = rng.choice(events)
        if ev == 'good':
            add(good())
            hist.append(bytes(pkts[-1].data))
        elif ev == 'hb':
            p = Pkt(session, nxt, [], 'heartbeat')
            add(p, hb=1)
        elif ev == 'gap':
            nxt += 5
            add(good(why='after gap of 5'), gap=1, lost=5)
            hist.append(bytes(pkts[-1].data))
        elif ev == 'dup':
            old = rng.choice(hist)
            p = Pkt(session, 0, [], 'dup')
            p.data, p.out, p.words = bytearray(old), [0] * len(old), []
            add(p, dup=1)
        elif ev == 'trunc_msg':                                  # cut inside a message
            p = good(rng.randint(1, 6), 'cut inside a message')
            j = rng.randrange(len(p.msg_end))
            start = (p.msg_end[j - 1] + 1 if j else 20) + 2      # first byte of message j
            if p.msg_end[j] - start < 1:
                add(p); continue
            add(p.cut(rng.randint(start + 1, p.msg_end[j])), trunc=1)   # keep >= 1 byte of msg j, < all
        elif ev == 'trunc_hdr':
            p = Pkt(session, nxt, take(1), 'cut in header')       # header never complete: nxt unchanged
            add(p.cut(rng.randint(1, 19)), trunc=1)
        elif ev == 'trunc_len':
            p = good(rng.randint(1, 4), 'cut in length field')
            add(p.cut(21), trunc=1)
        elif ev == 'boundary':                                   # eop right after a complete message
            p = good(rng.randint(2, 6), 'eop at a message boundary, more promised')
            add(p.cut(p.msg_end[rng.randrange(len(p.msg_end) - 1)] + 1), trunc=1)
        elif ev == 'trail':
            p = good(why='3 trailing bytes')
            p.data += bytes(rng.randrange(256) for _ in range(3))
            p.out += [0, 0, 0]
            add(p, trail=1)
        elif ev == 'err':
            p = good(why='in_err on eop')
            p.err = True
            p.words[-1][2] = 1
            add(p, err_pkt=1)
        elif ev == 'eos':
            p = Pkt(session, nxt, [], 'end of session')
            p.data[18:20] = b'\xff\xff'
            add(p, eos=1)
        elif ev == 'newsession':
            n_sess += 1
            session, nxt, hist = f'SESS{n_sess:06d}', rng.choice([1, rng.randrange(1, 1 << 40)]), []
            add(good(why='new session'), session=1)
            hist.append(bytes(pkts[-1].data))
        elif ev == 'zerolen':                                    # first message has length 0
            k = rng.randint(1, 4)
            msgs = take(k)
            p = Pkt(session, nxt, [], 'zero-length message')
            p.data[18:20] = (k + 1).to_bytes(2, 'big')
            p.data += b'\x00\x00' + b''.join(len(m).to_bytes(2, 'big') + m for m in msgs)
            p.out = [0] * len(p.data)
            nxt += k + 1
            add(p, trunc=1)
        elif ev in ('noeop', 'noeop_1byte'):                     # no eop: cut short, next sop ends it
            p = good(rng.randint(1, 4), 'no eop, cut inside a message')
            start = 22
            if p.msg_end[0] - start < 1:
                add(p); continue
            p.cut(rng.randint(start + 1, p.msg_end[0]))
            p.words[-1][1] = p.words[-1][2] = 0                 # no eop ever comes for that message
            p.eop = False
            add(p, trunc=1)
            if ev == 'noeop_1byte':                              # sop+eop on one byte: +2 in ONE edge
                q = Pkt(session, 0, [], '1-byte packet right after no-eop')
                q.data, q.out = bytearray(b'S'), [0]
                add(q, trunc=1)
            add(good(why='good after no-eop'))
    if not pkts[-1].eop:
        add(good(why='final'))
    return pkts, exp, nxt


def write(pkts, exp, expected_seq, out):
    out.mkdir(parents=True, exist_ok=True)
    words, ew = [], []
    for p in pkts:
        for j, byte in enumerate(p.data):
            sop = int(j == 0)
            eop = int(p.eop and j == len(p.data) - 1)
            err = int(p.err and eop)
            words.append((p.out[j] << 11) | (sop << 10) | (eop << 9) | (err << 8) | byte)
        for s, e, r, b, q in p.words:
            ew.append(f"{(s << 10) | (e << 9) | (r << 8) | b:03x}{q & (2**64 - 1):016x}")
    assert sum(w >> 11 for w in words) == len(ew)
    (out / 'mold_in.hex').write_text(''.join(f"{w:03x}\n" for w in words))
    (out / 'mold_exp.hex').write_text(''.join(f"{x}\n" for x in ew))
    (out / 'mold_n.hex').write_text(f"{len(words):08x}\n{len(ew):08x}\n")
    (out / 'mold_cnt.hex').write_text(''.join(f"{exp[k]:016x} // {k}\n" for k in COUNTERS)
                                      + f"{expected_seq:016x} // expected_seq\n")
    return len(words), len(ew)


def main(argv=None):
    ap = argparse.ArgumentParser(description="moldudp64_rx test vectors")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('-n', type=int, default=1500, help="ITCH messages to use (approximate)")
    ap.add_argument('-o', '--out', default=str(Path(__file__).resolve().parents[2] / 'build' / 'sim'))
    a = ap.parse_args(argv)
    pkts, exp, nxt = build(a.n, a.seed)
    nw, ne = write(pkts, exp, nxt, Path(a.out))
    print(f"mold_vectors: {len(pkts)} packets, {nw} bytes in, {ne} bytes out, counters {exp}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
