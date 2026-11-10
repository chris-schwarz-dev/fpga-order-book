"""Stimulus generator: ITCH 5.0 message streams for the oracle and (later) the RTL testbenches.

Usage (from python/):
    python -m gen.stimulus -n 10000 --seed 1 -o build/stim.itch [--invalid 0.02] [--directed]
    python -m itch.replay build/stim.itch --every 1000          # replay it through the oracle

Output file: BinaryFILE framing (2-byte big-endian length + message), same as NASDAQ samples,
so itch/replay.py reads both.

Two sources
  generate()  random stream that a real feed could send: every E/C/X/D/U refers to a LIVE order,
              never over-executes/over-cancels, refs and match numbers are unique and increasing,
              timestamps strictly increase. With p_invalid > 0, that fraction is replaced by
              messages the book must REJECT (unknown ref, overfill, overcancel, dup ref) -- for
              error-path tests; a real feed never sends these.
  directed()  short hand-built sequence hitting the corners the RTL will get wrong first:
              queue of several orders on one level, head/middle/tail removal, level emptied and
              re-created, replace to the same price (back of queue), full vs partial execute,
              extreme values (ref 2^64-1, price 2^32-1, shares 2^32-1).

Bias on purpose (unlike a real feed): few price levels and few live orders, so queues are long,
levels empty and reappear often, and the "remove" paths run as often as "add".

The generator tracks live orders in its own dict, NOT through book/oracle.py, so the oracle can
check the stream instead of agreeing with itself.
"""
import argparse
import random
import sys
from collections import Counter

from itch.codec import (AddOrder, AddOrderMPID, OrderExecuted, OrderExecutedWithPrice,
                        OrderCancel, OrderDelete, OrderReplace, encode, frame)

TICK = 100                    # $0.01 in ITCH price units (dollars * 10000)
MARKET_OPEN_NS = 34_200 * 10**9   # 09:30:00.000000000 in ns since midnight

# relative weights of the message kinds when there is at least one live order
WEIGHTS = {'A': 30, 'F': 5, 'E': 15, 'C': 5, 'X': 12, 'D': 18, 'U': 15}


class Stream:
    """Holds the per-stream counters so every message gets a valid header."""

    def __init__(self, rng, locate, stock, start_ts=MARKET_OPEN_NS, start_ref=1):
        self.rng = rng
        self.locate = locate
        self.stock = stock
        self.ts = start_ts
        self.next_ref = start_ref
        self.next_match = 1
        self.live = {}                    # ref -> [side, price, qty]

    def hdr(self):
        self.ts += self.rng.randint(1, 2000)
        return dict(locate=self.locate, tracking=0, ts=self.ts)

    def new_ref(self):
        r = self.next_ref
        self.next_ref += 1
        return r

    def new_match(self):
        r = self.next_match
        self.next_match += 1
        return r


def _price(rng, side, base, n_levels):
    """Bids at or below base, asks above it: the book never crosses (the oracle does not match)."""
    k = rng.randrange(n_levels)
    return base - k * TICK if side == 'B' else base + (k + 1) * TICK


def _qty_part(rng, have):
    """Half the time the whole remaining qty (order disappears), else a strict part of it."""
    if have == 1 or rng.random() < 0.5:
        return have
    return rng.randint(1, have - 1)


def _valid(s, base, n_levels, max_live):
    rng = s.rng
    if not s.live:
        kind = 'A'
    elif len(s.live) >= max_live:
        kind = rng.choice('ECXDU')        # full: only messages that shrink or keep the count
    else:
        kind = rng.choices(list(WEIGHTS), weights=list(WEIGHTS.values()))[0]

    if kind in ('A', 'F'):
        side = rng.choice('BS')
        price = _price(rng, side, base, n_levels)
        qty = rng.randint(1, 500)
        ref = s.new_ref()
        s.live[ref] = [side, price, qty]
        if kind == 'A':
            return AddOrder(**s.hdr(), ref=ref, side=side, shares=qty, stock=s.stock, price=price)
        return AddOrderMPID(**s.hdr(), ref=ref, side=side, shares=qty, stock=s.stock, price=price,
                            attribution=rng.choice(['NSDQ', 'GSCO', 'MSCO', 'UBSS']))

    ref = rng.choice(list(s.live))
    side, price, qty = s.live[ref]
    if kind == 'D':
        del s.live[ref]
        return OrderDelete(**s.hdr(), ref=ref)
    if kind == 'U':
        new = s.new_ref()
        # 30 %: same price -> must go to the BACK of its own level (priority lost)
        new_price = price if rng.random() < 0.3 else _price(rng, side, base, n_levels)
        new_qty = rng.randint(1, 500)
        del s.live[ref]
        s.live[new] = [side, new_price, new_qty]
        return OrderReplace(**s.hdr(), old_ref=ref, new_ref=new, shares=new_qty, price=new_price)

    n = _qty_part(rng, qty)
    if n == qty:
        del s.live[ref]
    else:
        s.live[ref][2] = qty - n
    if kind == 'E':
        return OrderExecuted(**s.hdr(), ref=ref, shares=n, match=s.new_match())
    if kind == 'C':
        # C carries the PRINT price, which may differ from the book price (here: up to 2 ticks off)
        return OrderExecutedWithPrice(**s.hdr(), ref=ref, shares=n, match=s.new_match(),
                                      printable=rng.random() < 0.8,
                                      price=price + rng.randint(-2, 2) * TICK)
    return OrderCancel(**s.hdr(), ref=ref, shares=n)


def _invalid(s):
    """A message the book must reject. Does not change s.live."""
    rng = s.rng
    unknown = s.next_ref + 1_000_000 + rng.randrange(1000)      # never issued
    choices = ['unknown_E', 'unknown_X', 'unknown_D', 'unknown_U']
    if s.live:
        choices += ['overfill', 'overcancel', 'dup_add', 'dup_replace']
    k = rng.choice(choices)
    if k == 'unknown_E':
        return OrderExecuted(**s.hdr(), ref=unknown, shares=1, match=s.new_match())
    if k == 'unknown_X':
        return OrderCancel(**s.hdr(), ref=unknown, shares=1)
    if k == 'unknown_D':
        return OrderDelete(**s.hdr(), ref=unknown)
    if k == 'unknown_U':
        return OrderReplace(**s.hdr(), old_ref=unknown, new_ref=s.new_ref(), shares=1, price=TICK)
    ref = rng.choice(list(s.live))
    side, price, qty = s.live[ref]
    if k == 'overfill':
        return OrderExecuted(**s.hdr(), ref=ref, shares=qty + 1, match=s.new_match())
    if k == 'overcancel':
        return OrderCancel(**s.hdr(), ref=ref, shares=qty + rng.randint(1, 10))
    if k == 'dup_add':
        return AddOrder(**s.hdr(), ref=ref, side=side, shares=1, stock=s.stock, price=price)
    other = [r for r in s.live if r != ref]
    if not other:                                               # need 2 live orders for this one
        return OrderDelete(**s.hdr(), ref=unknown)
    return OrderReplace(**s.hdr(), old_ref=ref, new_ref=rng.choice(other), shares=1, price=price)


def generate_labeled(n, seed=1, locate=1, stock='TEST', base=100 * 10000, n_levels=6,
                     max_live=40, p_invalid=0.0, start_ts=MARKET_OPEN_NS, start_ref=1):
    """n messages as a list of (msg, expect_ok). expect_ok False = the book must reject it.
    start_ts/start_ref: continue after another sequence (e.g. directed()) without going back in time."""
    s = Stream(random.Random(seed), locate, stock, start_ts, start_ref)
    out = []
    for _ in range(n):
        if p_invalid and s.rng.random() < p_invalid:
            out.append((_invalid(s), False))
        else:
            out.append((_valid(s, base, n_levels, max_live), True))
    return out


def generate(n, **kw):
    """n messages; see generate_labeled for the keyword arguments."""
    return [m for m, _ in generate_labeled(n, **kw)]


def directed(locate=1, stock='TEST'):
    """Hand-built corner cases, as (msg, expect_ok). Comments give the level state AFTER the message."""
    P = 100 * 10000
    ts = iter(range(MARKET_OPEN_NS, MARKET_OPEN_NS + 10**6, 10))
    h = lambda: dict(locate=locate, tracking=0, ts=next(ts))
    add = lambda ref, side, price, qty: AddOrder(**h(), ref=ref, side=side, shares=qty, stock=stock, price=price)
    return [
        (add(1, 'B', P, 100), True),                          # B P: [1]
        (add(2, 'B', P, 200), True),                          # B P: [1 2]
        (add(3, 'B', P, 300), True),                          # B P: [1 2 3]
        (add(4, 'B', P, 400), True),                          # B P: [1 2 3 4]  agg 1000
        (OrderExecuted(**h(), ref=1, shares=40, match=1), True),          # partial head: [1 2 3 4] agg 960
        (OrderExecuted(**h(), ref=1, shares=60, match=2), True),          # head gone:    [2 3 4]
        (OrderDelete(**h(), ref=3), True),                                # middle gone:  [2 4]
        (OrderReplace(**h(), old_ref=2, new_ref=5, shares=200, price=P), True),  # same price -> back: [4 5]
        (OrderCancel(**h(), ref=5, shares=200), True),                    # tail gone by cancel: [4]
        (OrderExecutedWithPrice(**h(), ref=4, shares=400, match=3, printable=True, price=P + TICK), True),
                                                                          # level empty, print price != book price
        (add(6, 'B', P, 10), True),                                       # level re-created: [6]
        (add(7, 'S', P + TICK, 5), True),                                 # ask side
        (OrderReplace(**h(), old_ref=7, new_ref=8, shares=6, price=P + 2 * TICK), True),  # ask moves away
        (add(0xFFFFFFFFFFFFFFFF, 'S', 0xFFFFFFFF, 0xFFFFFFFF), True),     # extreme ref/price/qty
        (OrderDelete(**h(), ref=0xFFFFFFFFFFFFFFFF), True),
        (OrderDelete(**h(), ref=0xFFFFFFFFFFFFFFFF), False),              # already gone -> unknown_ref
        (OrderExecuted(**h(), ref=6, shares=11, match=4), False),         # overfill
        (OrderCancel(**h(), ref=6, shares=11), False),                    # overcancel
        (add(6, 'S', P, 1), False),                                       # dup ref
        (OrderReplace(**h(), old_ref=6, new_ref=8, shares=1, price=P), False),  # new ref already live
        (OrderDelete(**h(), ref=6), True),
        (OrderDelete(**h(), ref=8), True),                                # book empty again
    ]


def to_binaryfile(msgs):
    return b"".join(frame(encode(m)) for m in msgs)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Generate an ITCH 5.0 BinaryFILE stimulus stream")
    ap.add_argument('-n', type=int, default=1000, help="number of random messages")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--locate', type=int, default=1)
    ap.add_argument('--stock', default='TEST')
    ap.add_argument('--levels', type=int, default=6, help="price levels per side")
    ap.add_argument('--max-live', type=int, default=40, help="cap on live orders")
    ap.add_argument('--invalid', type=float, default=0.0, help="fraction of must-reject messages")
    ap.add_argument('--directed', action='store_true', help="prepend the directed corner cases")
    ap.add_argument('-o', '--out', required=True)
    a = ap.parse_args(argv)

    labeled = directed(a.locate, a.stock) if a.directed else []
    start_ts = labeled[-1][0].ts if labeled else MARKET_OPEN_NS
    start_ref = 100 if labeled else 1                     # directed() uses refs 1..8 and 2^64-1
    labeled += generate_labeled(a.n, seed=a.seed, locate=a.locate, stock=a.stock,
                                n_levels=a.levels, max_live=a.max_live, p_invalid=a.invalid,
                                start_ts=start_ts, start_ref=start_ref)
    msgs = [m for m, _ in labeled]
    with open(a.out, 'wb') as f:
        f.write(to_binaryfile(msgs))
    types = Counter(m.TYPE for m in msgs)
    n_bad = sum(1 for _, ok in labeled if not ok)
    print(f"wrote {len(msgs)} messages to {a.out}  types {dict(sorted(types.items()))}  must-reject {n_bad}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
