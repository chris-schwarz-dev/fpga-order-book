"""Test vectors for rtl/sim/itch/itch_parser_tb.v (spec: docs/specs/itch_parser.md section 4).

Usage (from python/):   python -m tools.parser_vectors [--seed 1] [-n 3000] [-o ../build/sim]

Writes (all $readmemh-readable, '//' comments allowed):
  parser_in.hex    one 11-bit word per byte: {sop, eop, err, data[7:0]} (3 hex digits).
                   The TB adds the in_valid gaps; it does NOT add or remove bytes.
  parser_exp.hex   one line per packet (= per sop word, same order), 69 hex digits:
                   class[3:0] kind[3:0] type[7:0] locate[15:0] ts[47:0] ref[63:0] new_ref[63:0]
                   side[3:0] shares[31:0] price[31:0]
                   class: 0 MSG (emit, or ovf if out_ready=0 at eop), 1 OTHER, 2 LEN, 3 SIDE, 4 ERR,
                          5 NOEOP (no eop: counted as LEN when the next sop arrives)
                   The record fields are only meaningful for class MSG (else 0).
  parser_n.hex     2 words: number of words, number of packets
  parser_cnt.hex   6 words: expected msg other len side err ovf for ONE pass with out_ready = 1
                   (computed here independently of the TB's model, as a cross-check)

Expected records come from the Msg objects (codec fields), NOT from a second byte parser,
so a field-offset mistake in the RTL cannot be copied into the expectation.
"""
import argparse
import random
import sys
from pathlib import Path

from itch.codec import encode, LENGTHS
from gen.stimulus import generate, directed

C_MSG, C_OTHER, C_LEN, C_SIDE, C_ERR, C_NOEOP = range(6)
KIND = {'A': 0, 'F': 0, 'E': 1, 'C': 1, 'X': 2, 'D': 3, 'U': 4}
OTHER_TYPES = "SRHYLVWKJhPQBINO"
ZERO = dict(kind=0, type=0, locate=0, ts=0, ref=0, new_ref=0, side=0, shares=0, price=0)


def record(m):
    """Expected parser output for a good message, from the codec object."""
    t = m.TYPE
    return dict(kind=KIND[t], type=ord(t), locate=m.locate, ts=m.ts,
                ref=m.old_ref if t == 'U' else m.ref,
                new_ref=m.new_ref if t == 'U' else 0,
                side=1 if t in 'AF' and m.side == 'S' else 0,
                shares=m.shares if t in 'AFECXU' else 0,
                price=m.price if t in 'AFU' else 0)          # C's execution price is NOT captured


def pkt(data, cls, rec=None, eop=True, err=False, why=''):
    return dict(data=bytes(data), cls=cls, rec=rec or ZERO, eop=eop, err=err, why=why)


def classify(data, err):
    """Spec precedence at eop: other, err, len, side. Only used to assert that the hand-made
    packets below really are what their label says (catches mistakes in THIS file)."""
    t = chr(data[0])
    if t not in LENGTHS:
        return C_OTHER
    if err:
        return C_ERR
    if len(data) != LENGTHS[t]:
        return C_LEN
    if t in 'AF' and data[19] not in b'BS':
        return C_SIDE
    return C_MSG


def build(n, seed):
    rng = random.Random(seed)
    good = [m for m, _ in directed()] + generate(n, seed=seed, start_ref=100)
    items = [pkt(encode(m), C_MSG, record(m), why='good ' + m.TYPE) for m in good]
    adds = [m for m in good if m.TYPE in 'AF']

    def raw(m):
        return bytearray(encode(m))

    # types outside the subset, random length 1..60
    for _ in range(60):
        b = bytearray([ord(rng.choice(OTHER_TYPES))])
        b += bytes(rng.randrange(256) for _ in range(rng.randint(0, 59)))
        items.append(pkt(b, C_OTHER, why='other'))
    # length errors: last byte cut / one extra byte
    for m in rng.sample(good, 40):
        items.append(pkt(raw(m)[:-1], C_LEN, why='cut ' + m.TYPE))
        items.append(pkt(raw(m) + bytes([rng.randrange(256)]), C_LEN, why='extra ' + m.TYPE))
    # bad side byte (A and F)
    for m in rng.sample(adds, 20):
        b = raw(m)
        b[19] = rng.choice([c for c in range(256) if c not in b'BS'])
        items.append(pkt(b, C_SIDE, why='side ' + m.TYPE))
    # in_err on the eop byte
    for m in rng.sample(good, 30):
        items.append(pkt(raw(m), C_ERR, err=True, why='err ' + m.TYPE))
    # precedence: other beats err, err beats len, len beats side
    items.append(pkt(b'S' + bytes(11), C_OTHER, err=True, why='other+err'))
    items.append(pkt(raw(adds[0])[:-3], C_ERR, err=True, why='err+len'))
    b = raw(adds[1])[:-1]
    b[19] = ord('X')
    items.append(pkt(b, C_LEN, why='len+side'))
    # 1-byte messages
    items.append(pkt(b'A', C_LEN, why='1-byte A'))
    items.append(pkt(b'S', C_OTHER, why='1-byte S'))
    items.append(pkt(b'D', C_LEN, why='1-byte D'))
    # long A: idx must SATURATE at 63. 100 bytes = A + 28 pad + the same A again: a wrapping idx
    # sees bytes 64..99 as i = 0..35, i.e. a complete valid A -> it would EMIT a record (visible even
    # when the counters are saturated). Zero padding would only turn it into a side error.
    items.append(pkt(raw(adds[2]) + bytes(28) + raw(adds[2]), C_LEN, why='100-byte A'))
    items.append(pkt(raw(adds[3]) + bytes(29), C_LEN, why='65-byte A'))
    # missing eop: first part of a message, then directly the next packet's sop
    for m in rng.sample(good, 25):
        b = raw(m)
        items.append(pkt(b[:rng.randint(1, len(b) - 1)], C_NOEOP, eop=False, why='noeop ' + m.TYPE))

    rng.shuffle(items)
    # directed sequence inserted after the shuffle so the neighbours are fixed:
    #   noeop followed by a 1-byte known type -> TWO cnt_len increments in the SAME cycle
    #   noeop, noeop, then a good message (must come out clean)
    m0, m1, m2 = adds[4], adds[5], good[-1]
    seq = [pkt(raw(m0)[:10], C_NOEOP, eop=False, why='noeop then 1-byte A'),
           pkt(b'A', C_LEN, why='1-byte A right after noeop'),
           pkt(raw(m1)[:20], C_NOEOP, eop=False, why='noeop'),
           pkt(raw(m2)[:5], C_NOEOP, eop=False, why='noeop then good'),
           pkt(encode(m2), C_MSG, record(m2), why='good right after noeop')]
    pos = rng.randrange(len(items) // 2)
    items[pos:pos] = seq
    if not items[-1]['eop']:                 # end the stream outside a message
        items.append(pkt(encode(good[0]), C_MSG, record(good[0]), why='good'))

    for it in items:
        if it['eop']:
            assert classify(it['data'], it['err']) == it['cls'], it['why']
    return items, rng


def write(items, rng, out):
    out.mkdir(parents=True, exist_ok=True)
    words, exp = [], []
    cnt = dict(msg=0, other=0, len=0, side=0, err=0, ovf=0)
    name = {C_MSG: 'msg', C_OTHER: 'other', C_LEN: 'len', C_SIDE: 'side', C_ERR: 'err', C_NOEOP: 'len'}
    for k, it in enumerate(items):
        d = it['data']
        for j, byte in enumerate(d):
            sop = int(j == 0)
            eop = int(it['eop'] and j == len(d) - 1)
            err = int(it['err'] and eop)
            words.append((sop << 10) | (eop << 9) | (err << 8) | byte)
        cnt[name[it['cls']]] += 1
        # orphan bytes outside any message (only after an eop, else they would belong to it)
        if it['eop'] and rng.random() < 0.05:
            for _ in range(rng.randint(1, 3)):
                words.append((int(rng.random() < 0.3) << 9) | (int(rng.random() < 0.3) << 8)
                             | rng.randrange(256))
        r = it['rec']
        exp.append(f"{it['cls']:01x}{r['kind']:01x}{r['type']:02x}{r['locate']:04x}{r['ts']:012x}"
                   f"{r['ref']:016x}{r['new_ref']:016x}{r['side']:01x}{r['shares']:08x}{r['price']:08x}"
                   f"  // {k} {it['why']}")
    (out / 'parser_in.hex').write_text('\n'.join(f"{w:03x}" for w in words) + '\n')
    (out / 'parser_exp.hex').write_text('\n'.join(exp) + '\n')
    (out / 'parser_n.hex').write_text(f"{len(words):08x}\n{len(items):08x}\n")
    (out / 'parser_cnt.hex').write_text(''.join(f"{cnt[k]:08x} // {k}\n"
                                                for k in ('msg', 'other', 'len', 'side', 'err', 'ovf')))
    return len(words), cnt


def main(argv=None):
    ap = argparse.ArgumentParser(description="ITCH parser test vectors")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('-n', type=int, default=3000, help="random good messages from gen.stimulus")
    ap.add_argument('-o', '--out', default=str(Path(__file__).resolve().parents[2] / 'build' / 'sim'))
    a = ap.parse_args(argv)
    items, rng = build(a.n, a.seed)
    nw, cnt = write(items, rng, Path(a.out))
    print(f"parser_vectors: {len(items)} packets, {nw} bytes -> {a.out}  one-pass counts {cnt}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
