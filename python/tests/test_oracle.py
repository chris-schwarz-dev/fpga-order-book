"""Unit tests for the Python reference order book (python/book/oracle.py).

Run from the repo root:   python -m pytest python/tests -q

Every expected value below was derived by hand from the ITCH 5.0 rules,
never copied from oracle output (otherwise a test only confirms the bug).

Decisions these tests pin down (change test + oracle together if you disagree):
  - dump(): one line per level "<side> <price> <agg_qty> <n_orders>", bids best-first,
    then asks best-first, joined with "\\n", no trailing newline; empty book -> "".
  - execute/cancel of more shares than remain -> REJECTED ('overfill'/'overcancel'), book unchanged.
  - queue(side, price) of a non-existent level -> [].
  - A failed message never changes the book (validate everything first, then mutate).
  - strict=True raises BookError(kind); strict=False counts errors[kind] and returns False.
"""
import random
from collections import defaultdict

import pytest

from book.oracle import Book, BookError


# --------------------------------------------------------------------------- helpers
def px(dollars):
    """ITCH price: integer = dollars * 10000. round(), not int(): int(100.07*10000) == 1000699."""
    return round(dollars * 10000)


P99, P100, P101, P102, P103 = (px(d) for d in (99, 100, 101, 102, 103))


def apply(book, m):
    """Apply one compact message tuple; returns the method's bool result."""
    kind, args = m[0], m[1:]
    if kind == 'A':
        return book.add(*args)          # ('A', ref, side, price, qty)
    if kind == 'E':
        return book.execute(*args)      # ('E', ref, qty)
    if kind == 'X':
        return book.cancel(*args)       # ('X', ref, qty)
    if kind == 'D':
        return book.delete(*args)       # ('D', ref)
    if kind == 'U':
        return book.replace(*args)      # ('U', old_ref, new_ref, price, qty)
    raise ValueError(f"unknown test message kind {kind!r}")


def run(book, msgs):
    """Apply all messages, checking invariants after EVERY message."""
    for m in msgs:
        apply(book, m)
        book.check()
    return book


def dump_of(*lines):
    return "\n".join(lines)


# --------------------------------------------------------------------------- group 1: adds
def test_empty_book():
    b = Book()
    assert b.dump() == ""
    assert b.best('B') is None
    assert b.best('S') is None
    assert b.queue('B', P100) == []
    b.check()


def test_add_returns_true():
    assert Book().add(1, 'B', P100, 100) is True


def test_single_bid():
    b = run(Book(), [('A', 1, 'B', P100, 100)])
    assert b.best('B') == (P100, 100)
    assert b.best('S') is None
    assert b.dump() == dump_of("B 1000000 100 1")
    assert b.queue('B', P100) == [1]


def test_same_price_aggregates_in_time_order():
    b = run(Book(), [('A', 1, 'B', P100, 100),
                     ('A', 2, 'B', P100, 50)])
    assert b.best('B') == (P100, 150)
    assert b.dump() == dump_of("B 1000000 150 2")
    assert b.queue('B', P100) == [1, 2]


def test_bids_sorted_best_first():
    b = run(Book(), [('A', 1, 'B', P99, 10),
                     ('A', 2, 'B', P101, 20),
                     ('A', 3, 'B', P100, 30)])
    assert b.best('B') == (P101, 20)
    assert b.dump() == dump_of("B 1010000 20 1",
                               "B 1000000 30 1",
                               "B 990000 10 1")


def test_asks_sorted_best_first():
    b = run(Book(), [('A', 1, 'S', P102, 10),
                     ('A', 2, 'S', P101, 20),
                     ('A', 3, 'S', P103, 30)])
    assert b.best('S') == (P101, 20)
    assert b.dump() == dump_of("S 1010000 20 1",
                               "S 1020000 10 1",
                               "S 1030000 30 1")


def test_both_sides_bids_then_asks():
    b = run(Book(), [('A', 1, 'B', P100, 10),
                     ('A', 2, 'B', P99, 20),
                     ('A', 3, 'S', P101, 30),
                     ('A', 4, 'S', P102, 40)])
    assert b.dump() == dump_of("B 1000000 10 1",
                               "B 990000 20 1",
                               "S 1010000 30 1",
                               "S 1020000 40 1")


def test_depth_truncates_dump_only():
    b = run(Book(depth=2), [('A', 1, 'B', P99, 10),
                            ('A', 2, 'B', P100, 20),
                            ('A', 3, 'B', P101, 30)])
    assert b.dump() == dump_of("B 1010000 30 1",
                               "B 1000000 20 1")
    assert b.queue('B', P99) == [1]          # level still exists, just not dumped


# --------------------------------------------------------------------------- group 2: E / X / D
def test_partial_execute():
    b = run(Book(), [('A', 1, 'B', P100, 100),
                     ('E', 1, 30)])
    assert b.dump() == dump_of("B 1000000 70 1")
    assert b.queue('B', P100) == [1]


def test_partial_execute_keeps_priority():
    b = run(Book(), [('A', 1, 'B', P100, 100),
                     ('A', 2, 'B', P100, 100),
                     ('E', 1, 30)])
    assert b.queue('B', P100) == [1, 2]
    assert b.dump() == dump_of("B 1000000 170 2")


def test_full_execute_removes_order_and_level():
    b = run(Book(), [('A', 1, 'B', P100, 100),
                     ('E', 1, 100)])
    assert b.dump() == ""
    assert b.best('B') is None
    assert b.queue('B', P100) == []
    with pytest.raises(BookError) as e:
        b.execute(1, 1)
    assert e.value.kind == 'unknown_ref'


def test_full_execute_keeps_others_on_level():
    b = run(Book(), [('A', 1, 'B', P100, 100),
                     ('A', 2, 'B', P100, 50),
                     ('E', 1, 100)])
    assert b.queue('B', P100) == [2]
    assert b.dump() == dump_of("B 1000000 50 1")


def test_partial_cancel_keeps_priority():
    b = run(Book(), [('A', 1, 'S', P101, 100),
                     ('A', 2, 'S', P101, 100),
                     ('X', 1, 30)])
    assert b.queue('S', P101) == [1, 2]
    assert b.dump() == dump_of("S 1010000 170 2")


def test_cancel_to_zero_removes_order():
    b = run(Book(), [('A', 1, 'S', P101, 100),
                     ('X', 1, 100)])
    assert b.dump() == ""
    assert b.best('S') is None


def test_delete_middle_of_queue():
    b = run(Book(), [('A', 1, 'B', P100, 10),
                     ('A', 2, 'B', P100, 20),
                     ('A', 3, 'B', P100, 30),
                     ('D', 2)])
    assert b.queue('B', P100) == [1, 3]
    assert b.dump() == dump_of("B 1000000 40 2")


def test_delete_head_and_tail_of_queue():
    b = run(Book(), [('A', 1, 'B', P100, 10),
                     ('A', 2, 'B', P100, 20),
                     ('A', 3, 'B', P100, 30),
                     ('D', 1),
                     ('D', 3)])
    assert b.queue('B', P100) == [2]
    assert b.dump() == dump_of("B 1000000 20 1")


def test_delete_last_order_removes_level():
    b = run(Book(), [('A', 1, 'B', P100, 10),
                     ('A', 2, 'B', P99, 20),
                     ('D', 1)])
    assert b.best('B') == (P99, 20)
    assert b.dump() == dump_of("B 990000 20 1")


def test_level_reappears_after_empty():
    b = run(Book(), [('A', 1, 'B', P100, 10),
                     ('D', 1),
                     ('A', 2, 'B', P100, 5)])
    assert b.queue('B', P100) == [2]
    assert b.dump() == dump_of("B 1000000 5 1")


# --------------------------------------------------------------------------- group 3: replace
def test_replace_moves_to_new_price():
    b = run(Book(), [('A', 1, 'B', P100, 100),
                     ('U', 1, 5, P101, 80)])
    assert b.dump() == dump_of("B 1010000 80 1")
    assert b.queue('B', P100) == []
    assert b.queue('B', P101) == [5]
    with pytest.raises(BookError) as e:
        b.delete(1)
    assert e.value.kind == 'unknown_ref'


def test_replace_loses_priority_same_price():
    b = run(Book(), [('A', 1, 'B', P100, 100),
                     ('A', 2, 'B', P100, 100),
                     ('U', 1, 3, P100, 100)])
    assert b.queue('B', P100) == [2, 3]
    assert b.dump() == dump_of("B 1000000 200 2")


def test_replace_keeps_side():
    b = run(Book(), [('A', 1, 'S', P101, 10),
                     ('U', 1, 2, P102, 10)])
    assert b.best('B') is None
    assert b.dump() == dump_of("S 1020000 10 1")


def test_replace_into_existing_level_goes_to_back():
    b = run(Book(), [('A', 1, 'B', P100, 10),
                     ('A', 2, 'B', P101, 20),
                     ('U', 1, 3, P101, 30)])
    assert b.queue('B', P101) == [2, 3]
    assert b.dump() == dump_of("B 1010000 50 2")


# --------------------------------------------------------------------------- group 4: errors
SETUP = [('A', 1, 'B', P100, 10),
         ('A', 2, 'B', P100, 20)]

ERROR_CASES = [
    # (expected kind,   messages before,  failing message)
    ('unknown_ref', SETUP, ('E', 99, 1)),
    ('unknown_ref', SETUP, ('X', 99, 1)),
    ('unknown_ref', SETUP, ('D', 99)),
    ('unknown_ref', SETUP, ('U', 99, 5, P101, 10)),
    ('dup_ref',     SETUP, ('A', 1, 'S', P101, 10)),
    ('dup_ref',     SETUP, ('U', 1, 2, P101, 10)),     # new ref already live -> old must survive
    ('overfill',    SETUP, ('E', 1, 11)),
    ('overcancel',  SETUP, ('X', 1, 11)),
    ('bad_qty',     SETUP, ('E', 1, 0)),
    ('bad_qty',     SETUP, ('X', 1, 0)),
    ('bad_add',     SETUP, ('A', 3, 'B', P100, 0)),     # zero shares
    ('bad_add',     SETUP, ('A', 3, 'B', 0, 10)),       # zero price
    ('bad_add',     SETUP, ('A', 3, 'Z', P100, 10)),    # bad side
    ('bad_add',     SETUP, ('U', 1, 3, P101, 0)),       # replace with zero shares
]
ERROR_IDS = [f"{k}-{m[0]}{i}" for i, (k, _, m) in enumerate(ERROR_CASES)]


@pytest.mark.parametrize("kind,before,bad", ERROR_CASES, ids=ERROR_IDS)
def test_strict_raises_and_leaves_book_unchanged(kind, before, bad):
    b = run(Book(strict=True), before)
    snap = (b.dump(), b.queue('B', P100), b.queue('B', P101))
    with pytest.raises(BookError) as e:
        apply(b, bad)
    assert e.value.kind == kind
    assert (b.dump(), b.queue('B', P100), b.queue('B', P101)) == snap
    b.check()


@pytest.mark.parametrize("kind,before,bad", ERROR_CASES, ids=ERROR_IDS)
def test_nonstrict_counts_and_leaves_book_unchanged(kind, before, bad):
    b = run(Book(strict=False), before)
    snap = (b.dump(), b.queue('B', P100), b.queue('B', P101))
    assert apply(b, bad) is False
    assert b.errors.get(kind, 0) == 1
    assert sum(b.errors.values()) == 1
    assert (b.dump(), b.queue('B', P100), b.queue('B', P101)) == snap
    b.check()


def test_nonstrict_errors_accumulate():
    b = Book(strict=False)
    b.delete(7)
    b.delete(8)
    b.execute(9, 1)
    assert b.errors.get('unknown_ref', 0) == 3


# --------------------------------------------------------------------------- group 5: test the tester
def test_check_catches_wrong_aggregate():
    b = run(Book(), SETUP)
    b.levels['B'][P100].agg_qty += 1
    with pytest.raises(BookError):
        b.check()


def test_check_catches_order_missing_from_queue():
    b = run(Book(), SETUP)
    b.levels['B'][P100].queue.remove(2)
    with pytest.raises(BookError):
        b.check()


def test_check_catches_wrong_order_qty():
    b = run(Book(), SETUP)
    b.orders[1].qty += 5
    with pytest.raises(BookError):
        b.check()


# --------------------------------------------------------------------------- group 6: random vs shadow model
class Shadow:
    """Deliberately different representation: flat dict ref -> [side, price, qty], no levels.
    Only used to compute the expected L2 dump and the expected accept/reject result."""

    def __init__(self):
        self.o = {}

    def apply(self, m):
        k = m[0]
        if k == 'A':
            _, ref, side, price, qty = m
            if ref in self.o or qty <= 0 or price <= 0 or side not in ('B', 'S'):
                return False
            self.o[ref] = [side, price, qty]
            return True
        if k in ('E', 'X'):
            _, ref, n = m
            if ref not in self.o or n <= 0 or n > self.o[ref][2]:
                return False
            self.o[ref][2] -= n
            if self.o[ref][2] == 0:
                del self.o[ref]
            return True
        if k == 'D':
            _, ref = m
            if ref not in self.o:
                return False
            del self.o[ref]
            return True
        if k == 'U':
            _, old, new, price, qty = m
            if old not in self.o or new in self.o or qty <= 0 or price <= 0:
                return False
            side = self.o.pop(old)[0]
            self.o[new] = [side, price, qty]
            return True
        raise ValueError(k)

    def dump(self):
        agg = defaultdict(lambda: [0, 0])
        for side, price, qty in self.o.values():
            agg[(side, price)][0] += qty
            agg[(side, price)][1] += 1
        bids = sorted((p for s, p in agg if s == 'B'), reverse=True)
        asks = sorted(p for s, p in agg if s == 'S')
        lines = [f"B {p} {agg[('B', p)][0]} {agg[('B', p)][1]}" for p in bids]
        lines += [f"S {p} {agg[('S', p)][0]} {agg[('S', p)][1]}" for p in asks]
        return "\n".join(lines)


def random_msg(rng, next_ref):
    """Small ref and price ranges on purpose: collisions, empty levels and errors happen often."""
    ref = rng.randint(1, 30)
    price = rng.choice([P99, P100, P101, P102, P103])
    qty = rng.randint(1, 100)
    r = rng.random()
    if r < 0.40:
        return ('A', ref, rng.choice('BS'), price, qty)
    if r < 0.55:
        return ('E', ref, rng.randint(1, 60))
    if r < 0.70:
        return ('X', ref, rng.randint(1, 60))
    if r < 0.85:
        return ('D', ref)
    return ('U', ref, rng.randint(1, 30), price, qty)


@pytest.mark.parametrize("seed", [1, 2, 3, 4, 5])
def test_random_against_shadow(seed):
    rng = random.Random(seed)
    b = Book(depth=1000, strict=False)
    s = Shadow()
    for step in range(3000):
        m = random_msg(rng, step)
        expect_ok = s.apply(m)
        got_ok = apply(b, m)
        assert got_ok is expect_ok, f"seed {seed} step {step} msg {m}"
        b.check()
        assert b.dump() == s.dump(), f"seed {seed} step {step} msg {m}"
