"""Replay an ITCH 5.0 BinaryFILE through the Python reference book (book/oracle.py).

Usage (from python/):
    python -m itch.replay FILE [--symbol AAPL | --locate 13] [--every N] [--depth 5] [--limit N] [--strict]

FILE: NASDAQ BinaryFILE (each message = 2-byte big-endian length + message), plain or .gz.
      Our own streams from gen/stimulus.py use the same framing.

What it does
  - Reads frames one at a time (sample files are several GB: never load the whole file).
  - Picks one instrument:  --locate N directly, or --symbol S. With --symbol, the locate is learned
    from the Stock Directory message 'R' (stock at offset 11..18), falling back to the first A/F
    carrying that stock. Messages before the locate is known are skipped.
  - Types outside the subset (S, R, H, P, Q, ...) are counted and skipped, never decoded.
  - A/F -> add, E -> execute, C -> execute (C's price is the PRINT price, the order stays at its
    book price), X -> cancel, D -> delete, U -> replace (loses priority, keeps side).
  - Book runs with strict=False by default: starting mid-day or filtering can make refs unknown;
    those are counted in book.errors instead of aborting. --strict aborts on the first one.
  - Prints the L2 dump every --every applied messages and at the end, plus counts and errors.

Without --symbol/--locate every instrument goes into ONE book. Only meaningful for our own
single-symbol stimulus files; for real data always filter.
"""
import argparse
import gzip
import sys
from collections import Counter

from book.oracle import Book, BookError
from itch.codec import LENGTHS, decode, iter_frames

STOCK_DIRECTORY = ord('R')
R_STOCK = slice(11, 19)          # Stock Directory: stock locate at 1..2, stock at 11..18


def apply(book, m):
    """Apply one decoded message to the book; returns the book method's result."""
    t = m.TYPE
    if t in ('A', 'F'):
        return book.add(m.ref, m.side, m.price, m.shares)
    if t in ('E', 'C'):
        return book.execute(m.ref, m.shares)
    if t == 'X':
        return book.cancel(m.ref, m.shares)
    if t == 'D':
        return book.delete(m.ref)
    if t == 'U':
        return book.replace(m.old_ref, m.new_ref, m.price, m.shares)
    raise ValueError(f"no book action for type {t!r}")


def open_binary(path):
    return gzip.open(path, 'rb') if str(path).endswith('.gz') else open(path, 'rb')


def replay(stream, book, locate=None, symbol=None, every=0, limit=0, out=sys.stdout):
    """Drive `book` from a BinaryFILE stream. Returns a Counter of what happened.

    Counter keys: 'frames', 'applied', 'rejected', 'other_type:<c>', 'other_locate', 'before_locate'.
    """
    stats = Counter()
    sym_bytes = symbol.ljust(8).encode('ascii') if symbol else None
    for raw in iter_frames(stream):
        if limit and stats['frames'] >= limit:
            break
        stats['frames'] += 1
        if not raw:
            stats['empty_frame'] += 1
            continue
        t = chr(raw[0])

        if t not in LENGTHS:
            stats[f'other_type:{t}'] += 1
            if locate is None and sym_bytes and raw[0] == STOCK_DIRECTORY and raw[R_STOCK] == sym_bytes:
                locate = int.from_bytes(raw[1:3], 'big')
                print(f"# {symbol} -> locate {locate} (from Stock Directory)", file=out)
            continue

        m = decode(raw)
        if locate is None and sym_bytes and t in ('A', 'F') and m.stock == symbol:
            locate = m.locate
            print(f"# {symbol} -> locate {locate} (from first add, no 'R' seen)", file=out)
        if locate is None and sym_bytes:
            stats['before_locate'] += 1
            continue
        if locate is not None and m.locate != locate:
            stats['other_locate'] += 1
            continue

        stats[t] += 1
        if apply(book, m):
            stats['applied'] += 1
            if every and stats['applied'] % every == 0:
                print(f"# after {stats['applied']} applied (frame {stats['frames']}, ts {m.ts})", file=out)
                print(book.dump() or "(empty)", file=out)
        else:
            stats['rejected'] += 1
    return stats


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument('file')
    g = ap.add_mutually_exclusive_group()
    g.add_argument('--symbol', help="stock symbol, e.g. AAPL")
    g.add_argument('--locate', type=int, help="stock locate code")
    ap.add_argument('--every', type=int, default=0, help="print dump every N applied messages")
    ap.add_argument('--depth', type=int, default=5, help="levels per side in the dump")
    ap.add_argument('--limit', type=int, default=0, help="stop after N frames (0 = all)")
    ap.add_argument('--strict', action='store_true', help="abort on the first book error")
    a = ap.parse_args(argv)

    book = Book(depth=a.depth, strict=a.strict)
    with open_binary(a.file) as f:
        try:
            stats = replay(f, book, locate=a.locate, symbol=a.symbol, every=a.every, limit=a.limit)
        except BookError as e:
            print(f"BookError: {e.kind}", file=sys.stderr)
            return 1
    book.check()

    print("# final book")
    print(book.dump() or "(empty)")
    print("# counts")
    for k in sorted(stats):
        print(f"{k:16s} {stats[k]}")
    print("# book errors")
    for k in sorted(book.errors):
        print(f"{k:16s} {book.errors[k]}")
    if not book.errors:
        print("(none)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
