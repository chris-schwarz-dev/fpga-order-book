"""Compare two book dumps block by block. Spec: docs/specs/core_top.md section 4.

Usage (from python/):   python -m tools.diff_dump ../build/sim/rtl_dump.txt ../build/sim/oracle_dump.txt

A block = one "# <idx> <type> <result>" header line + its "B/S <price> <agg> <cnt>" lines.
Exit 0 if identical; else prints the first differing block of both files plus the 3 blocks before it
(the bug is usually one message EARLIER than where the book first looks wrong) and exits 1.
"""
import sys


def parse_blocks(path):
    """-> list of (header, [lines]). Blank lines are ignored, whitespace runs collapsed."""
    blocks = []
    with open(path) as f:
        for raw in f:
            line = ' '.join(raw.split())
            if not line:
                continue
            if line.startswith('#'):
                blocks.append((line, []))
            elif not blocks:
                raise ValueError(f"{path}: level line before the first '#' header: {line!r}")
            else:
                blocks[-1][1].append(line)
    return blocks


def fmt(block):
    h, lines = block
    return [h] + ['  ' + x for x in lines]


def side_by_side(a, b, names):
    la, lb = fmt(a), fmt(b)
    w = max(len(x) for x in la + [names[0]]) + 4
    rows = [f"{names[0]:<{w}}{names[1]}"]
    for i in range(max(len(la), len(lb))):
        x = la[i] if i < len(la) else ''
        y = lb[i] if i < len(lb) else ''
        mark = '' if x == y else '   <--'
        rows.append(f"{x:<{w}}{y}{mark}")
    return '\n'.join(rows)


def diff(a, b, names=('rtl', 'oracle'), context=3):
    """-> (ok, report text)."""
    for i, (x, y) in enumerate(zip(a, b)):
        if x != y:
            out = [f"first difference at block {i}"]
            for k in range(max(0, i - context), i):
                out.append(f"--- block {k} (identical)")
                out += fmt(a[k])
            out.append(f"--- block {i}")
            out.append(side_by_side(x, y, names))
            return False, '\n'.join(out)
    if len(a) != len(b):
        return False, (f"all {min(len(a), len(b))} common blocks identical, but block counts differ: "
                       f"{names[0]} {len(a)}, {names[1]} {len(b)}")
    return True, f"{len(a)} blocks identical"


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 2:
        print(__doc__)
        return 2
    ok, text = diff(parse_blocks(argv[0]), parse_blocks(argv[1]))
    print(("diff_dump PASS: " if ok else "diff_dump FAIL: ") + text)
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
