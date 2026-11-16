"""Test vectors for rtl/sim/risk/risk_gate_tb.v (spec: docs/specs/risk_gate.md).

Usage (from python/):   python -m tools.risk_vectors [--seed 1] [-n 3000] [-o ../build/sim]

The oracle below is the rule table of the spec written as a function; the RTL is compared against it.
The configuration is SMALL on purpose so that every boundary (and the 'ask + COLLAR wraps' case) is reachable:
    PRICE_W 10, QTY_W 8, MAX_QTY 100, COLLAR 20, MIN_PRICE 2, MAX_PRICE 1000        (the TB uses the same numbers)
Writes
  risk_in.hex   one request per line, 42 bits = 11 hex digits:
                {kill, side, price[9:0], qty[7:0], bid_vld, ask_vld, bid[9:0], ask[9:0]}
  risk_exp.hex  one line per request: reason (0 pass, 1 kill, 2 qty, 3 price, 4 no ref, 5 collar)
  risk_n.hex    number of requests
  risk_cnt.hex  expected counters: pass kill qty price noref collar
"""
import argparse
import random
import sys
from pathlib import Path

PRICE_W, QTY_W = 10, 8
MAX_QTY, COLLAR, MIN_PRICE, MAX_PRICE = 100, 20, 2, 1000
PMAX, QMAX = (1 << PRICE_W) - 1, (1 << QTY_W) - 1
NAMES = ('pass', 'kill', 'qty', 'price', 'noref', 'collar')


def decide(kill, side, price, qty, bid_vld, ask_vld, bid, ask):
    """Reason code, rule order = the table in the spec (python ints: no overflow, by construction)."""
    if kill:
        return 1
    if qty == 0 or qty > MAX_QTY:
        return 2
    if price < MIN_PRICE or price > MAX_PRICE:
        return 3
    if not (bid_vld if side else ask_vld):
        return 4
    if side:                                   # sell: not more than COLLAR below the best bid
        return 5 if price + COLLAR < bid else 0
    return 5 if price > ask + COLLAR else 0    # buy: not more than COLLAR above the best ask


def build(n, seed):
    rng = random.Random(seed)
    reqs = []

    def add(kill, side, price, qty, bv, av, bid, ask):
        reqs.append((int(kill), side, price, qty, int(bv), int(av), bid, ask))

    # directed: every rule at and next to its limit, both sides
    for side in (0, 1):
        for q in (0, 1, MAX_QTY - 1, MAX_QTY, MAX_QTY + 1, QMAX):
            add(0, side, 500, q, 1, 1, 495, 505)
        for p in (0, 1, MIN_PRICE - 1, MIN_PRICE, MIN_PRICE + 1, MAX_PRICE - 1, MAX_PRICE, MAX_PRICE + 1, PMAX):
            add(0, side, p, 10, 1, 1, 50, 60)
    for d in (-1, 0, 1):                       # buy exactly at / one over ask + COLLAR; sell at bid - COLLAR +- 1
        add(0, 0, 600 + COLLAR + d, 10, 1, 1, 590, 600)
        add(0, 1, 600 - COLLAR + d, 10, 1, 1, 600, 610)
    add(0, 0, 3, 10, 1, 1, 1, 1)               # far below the market: a resting buy is fine
    add(0, 1, 999, 10, 1, 1, 400, 410)         # far above: a resting sell is fine
    add(0, 0, 1000, 10, 1, 1, 990, PMAX - 5)   # ask + COLLAR = 1038 wraps in 10 bits: must still pass
    add(0, 0, 1000, 10, 1, 0, 990, 0)          # no ask -> NO_REF for a buy
    add(0, 1, 500, 10, 0, 1, 0, 505)           # no bid -> NO_REF for a sell
    add(0, 0, 500, 10, 0, 1, 0, 505)           # a buy needs the ASK; a missing bid is fine
    add(0, 1, 500, 10, 1, 0, 495, 0)           # a sell needs the BID
    add(1, 0, 500, 10, 1, 1, 495, 505)         # kill on a good request
    add(1, 0, 0, 0, 0, 0, 0, 0)                # kill on a bad request: the reason stays KILL
    add(0, 0, 0, 0, 0, 0, 0, 0)                # everything wrong: qty comes first
    add(0, 0, 0, 10, 0, 0, 0, 0)               # price before no-ref
    add(0, 1, 5, 10, 1, 1, 100, 110)           # sell far below the bid
    # random, biased to the limits
    for _ in range(n):
        side = rng.randrange(2)
        bv, av = rng.random() < 0.9, rng.random() < 0.9
        bid, ask = rng.randint(1, PMAX), rng.randint(1, PMAX)
        ref = bid if side else ask
        if rng.random() < 0.6:
            price = max(0, min(PMAX, ref + rng.choice([-1, 0, 1]) * COLLAR + rng.randint(-2, 2)))
        else:
            price = rng.randint(0, PMAX)
        if rng.random() < 0.4:
            qty = rng.choice([0, 1, MAX_QTY, MAX_QTY + 1, rng.randint(0, QMAX)])
        else:
            qty = rng.randint(1, MAX_QTY)
        add(rng.random() < 0.03, side, price, qty, bv, av, bid, ask)
    return reqs


def pack(r):
    kill, side, price, qty, bv, av, bid, ask = r
    return kill << 41 | side << 40 | price << 30 | qty << 22 | bv << 21 | av << 20 | bid << 10 | ask


def main(argv=None):
    ap = argparse.ArgumentParser(description="risk_gate test vectors")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('-n', type=int, default=3000)
    ap.add_argument('-o', '--out', default=str(Path(__file__).resolve().parents[2] / 'build' / 'sim'))
    a = ap.parse_args(argv)
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    reqs = build(a.n, a.seed)
    reasons = [decide(*r) for r in reqs]
    cnt = [reasons.count(i) for i in range(6)]
    assert all(cnt), cnt                       # every reason occurs
    (out / 'risk_in.hex').write_text(''.join(f"{pack(r):011x}\n" for r in reqs))
    (out / 'risk_exp.hex').write_text(''.join(f"{x:x}\n" for x in reasons))
    (out / 'risk_n.hex').write_text(f"{len(reqs):08x}\n")
    (out / 'risk_cnt.hex').write_text(''.join(f"{c:08x} // {k}\n" for c, k in zip(cnt, NAMES)))
    print(f"risk_vectors: {len(reqs)} requests, {dict(zip(NAMES, cnt))}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
