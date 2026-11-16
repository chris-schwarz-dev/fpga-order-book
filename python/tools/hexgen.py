"""Stimulus -> files for core_tb (M4) and replay_bram (M5). Spec: docs/specs/core_top.md section 3.

Usage (from python/):   python -m tools.hexgen [--n 3000] [--seed 1] [--depth 5] [--out ../build/sim]

Writes
  core_in.hex      one 11-bit word per byte: {sop, eop, err=0, data[7:0]}, "%03x" per line
  core_n.hex       2 words: number of byte words, number of messages (= number of dump blocks)
  oracle_dump.txt  after EVERY message: "# <idx> <type char> <result code>" + Book.dump() lines
  replay.hex       M5: BinaryFILE bytes (2-byte length + message) + 2 zero bytes, "%02x" per line

Result codes = book_engine.md section 2. The oracle's code comes from WHICH errors[kind] counter moved,
so hexgen never re-implements a book rule (the oracle is the only definition of "correct").
"""
import argparse
import sys
from collections import Counter
from pathlib import Path

from book.oracle import Book
from itch.codec import encode
from itch.replay import apply
from gen.stimulus import generate, directed, to_binaryfile

RESULT = {None: 0, 'unknown_ref': 1, 'dup_ref': 2, 'bad_add': 3, 'bad_qty': 4,
          'overfill': 5, 'overcancel': 6}


def stream_words(msgs):
    """One 11-bit word per byte: {sop, eop, err, data}. sop on byte 0, eop on the last, err = 0."""
    words = []
    for m in msgs:
        b = encode(m)
        for i, byte in enumerate(b):
            words.append((int(i == 0) << 10) | (int(i == len(b) - 1) << 9) | byte)
    return words


def oracle_blocks(msgs, depth):
    """One dump block per message, as a string ending in '\\n'."""
    book = Book(depth=depth, strict=False)
    for idx, m in enumerate(msgs):
        before = dict(book.errors)
        apply(book, m)
        moved = [k for k, v in book.errors.items() if v != before.get(k, 0)]
        assert len(moved) <= 1, (idx, moved)          # a message fails for at most one reason
        kind = moved[0] if moved else None
        d = book.dump()
        yield f"# {idx} {m.TYPE} {RESULT[kind]}\n" + (d + "\n" if d else "")


def build(n, seed, directed_only=False, invalid=0.05):
    msgs = [m for m, _ in directed()]
    if not directed_only:
        # start_ref above every ref directed() uses (it uses 1..8 and 2^64-1), timestamps after it
        msgs += generate(n, seed=seed, p_invalid=invalid, start_ref=100,
                         start_ts=msgs[-1].ts + 10)
    return msgs


def main(argv=None):
    ap = argparse.ArgumentParser(description="core_tb stimulus + oracle dump")
    ap.add_argument('--n', type=int, default=3000, help="random messages after directed()")
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--depth', type=int, default=5, help="levels per side in the dump (<= RTL N)")
    ap.add_argument('--invalid', type=float, default=0.05, help="fraction of must-reject messages")
    ap.add_argument('--directed-only', action='store_true')
    ap.add_argument('--out', default=str(Path(__file__).resolve().parents[2] / 'build' / 'sim'))
    a = ap.parse_args(argv)

    msgs = build(a.n, a.seed, a.directed_only, a.invalid)
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    words = stream_words(msgs)
    blocks = list(oracle_blocks(msgs, a.depth))
    (out / 'core_in.hex').write_text(''.join(f"{w:03x}\n" for w in words))
    (out / 'core_n.hex').write_text(f"{len(words):08x}\n{len(msgs):08x}\n")
    (out / 'oracle_dump.txt').write_text(''.join(blocks))
    rb = to_binaryfile(msgs) + bytes(2)
    (out / 'replay.hex').write_text(''.join(f"{b:02x}\n" for b in rb))
    (out / 'replay_n.hex').write_text(f"{len(rb):08x}\n{len(msgs):08x}\n")   # bytes, messages (top_v2_tb)
    if len(rb) > 16384:
        print(f"  NOTE: replay.hex is {len(rb)} bytes > 16384 (replay_bram DEPTH): use --n 400 for M5")

    res = Counter(int(b.split('\n', 1)[0].split()[3]) for b in blocks)
    print(f"hexgen: {len(msgs)} messages, {len(words)} bytes -> {out}")
    print("  types  ", dict(sorted(Counter(m.TYPE for m in msgs).items())))
    print("  results", dict(sorted(res.items())), "(0 ok, 1 unknown, 2 dup, 3 bad_add, 4 bad_qty, "
          "5 overfill, 6 overcancel)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
