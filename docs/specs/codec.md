# Spec + pseudocode: `python/itch/codec.py` (owner writes)

Status 2026-11-10: tests (`python/tests/test_codec.py`, 88 tests), `python/itch/replay.py` and
`python/gen/stimulus.py` are written and were validated against a throwaway codec (all pass; 8 planted
codec bugs all caught). `codec.py` itself is the owner's task -- this file is the contract.

Run: `python -m pytest python/tests -q` from the repo root. `python/itch/` needs no `__init__.py`
(same as `book/`).

**Verified 2026-11-13:** all offsets/lengths below match `docs/reference/itch-5.0-spec.pdf` (sections 1.3-1.4).
BinaryFILE framing (2-byte big-endian length per message) is a NASDAQ file convention, not part of the
ITCH spec itself; it is identical to the MoldUDP64 message block (`docs/reference/moldudp64-spec.pdf`).

---

## Byte layout (offset:width, all ints unsigned big-endian)

| Off | 0 | 1 | 3 | 5 | 11 | 19 | 20 | 23 | 24 | 27 | 31 | 32 | 36 | Total |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| A | type:1 | locate:2 | tracking:2 | ts:6 | ref:8 | side:1 | shares:4 | | stock:8 | | | price:4 | | 36 |
| F | " | " | " | " | ref:8 | side:1 | shares:4 | | stock:8 | | | price:4 | attribution:4 | 40 |
| E | " | " | " | " | ref:8 | shares:4 | | match:8 | | | | | | 31 |
| C | " | " | " | " | ref:8 | shares:4 | | match:8 | | | printable:1 | price:4 | | 36 |
| X | " | " | " | " | ref:8 | shares:4 | | | | | | | | 23 |
| D | " | " | " | " | ref:8 | | | | | | | | | 19 |
| U | " | " | " | " | old_ref:8 | new_ref:8 (19..26) | | | | shares:4 | price:4 | | | 35 |

## File layout

| # | Section | Contents |
|---|---|---|
| 1 | Module docstring | What, units, error policy |
| 2 | Imports | `dataclass`, `ClassVar` |
| 3 | Constants | `LENGTHS`, `HEADER_LEN` |
| 4 | Message classes | `Msg` + 7 subclasses |
| 5 | Field helpers | `_u`, `_alpha`, `_side`, `_get_u`, `_get_alpha` |
| 6 | `encode(m)` | Msg -> bytes |
| 7 | `decode(buf)` | bytes -> Msg |
| 8 | Framing | `frame(b)`, `iter_frames(stream)` |

---

## 1. Module docstring

```
"""ITCH 5.0 codec, subset A/F/E/C/X/D/U.
Units: price = integer dollars*10000, ts = ns since midnight (48 bit), all ints unsigned big-endian.
Alpha fields (stock, attribution) are left-justified, right-padded with spaces.
Anything that does not fit -> ValueError. Never truncate, never pad numbers.
"""
```

## 2. Imports

```
FROM dataclasses IMPORT dataclass
FROM typing IMPORT ClassVar
```

## 3. Constants

```
HEADER_LEN = 11                      # type 1 + locate 2 + tracking 2 + ts 6

LENGTHS = dict:
    'A' -> 36
    'F' -> 40
    'E' -> 31
    'C' -> 36
    'X' -> 23
    'D' -> 19
    'U' -> 35
```

## 4. Message classes

Every class: `@dataclass(frozen=True, kw_only=True)`.

| Decorator part | Why |
|---|---|
| `frozen=True` | Messages are values: `==`, hashable, nobody mutates a decoded message |
| `kw_only=True` | Base has defaults, subclasses don't -> without kw_only: "non-default argument follows default argument" |

```
CLASS Msg:                                  # base, never encoded itself
    locate:   int = 0
    tracking: int = 0
    ts:       int = 0

CLASS AddOrder(Msg):
    TYPE: ClassVar[str] = 'A'               # ClassVar -> NOT a dataclass field, not in __init__/==
    ref:    int
    side:   str                             # 'B' or 'S'
    shares: int
    stock:  str                             # unpadded, e.g. "AAPL"
    price:  int

CLASS AddOrderMPID(AddOrder):               # inherits all A fields
    TYPE: ClassVar[str] = 'F'
    attribution: str                        # unpadded, e.g. "GS"

CLASS OrderExecuted(Msg):
    TYPE: ClassVar[str] = 'E'
    ref:    int
    shares: int
    match:  int

CLASS OrderExecutedWithPrice(OrderExecuted):
    TYPE: ClassVar[str] = 'C'
    printable: bool
    price:     int                          # PRINT price, not the book price

CLASS OrderCancel(Msg):
    TYPE: ClassVar[str] = 'X'
    ref:    int
    shares: int                             # shares CANCELLED (delta, not remaining)

CLASS OrderDelete(Msg):
    TYPE: ClassVar[str] = 'D'
    ref: int

CLASS OrderReplace(Msg):
    TYPE: ClassVar[str] = 'U'
    old_ref: int
    new_ref: int
    shares:  int
    price:   int
```

Note: F inherits from A, so `isinstance(f_msg, AddOrder)` is True -- but dataclass `==` also compares
the class, so an A and an F with equal fields are NOT equal. Dispatch on `m.TYPE`, not `isinstance`.

## 5. Field helpers (private)

| Function | Parameters | Returns | ValueError when |
|---|---|---|---|
| `_u(v, n)` | v value, n width in bytes | n bytes BE | not int, bool, v < 0, v >= 2^(8n) |
| `_alpha(s, n)` | s str, n width | n bytes, right-padded | not str, non-ASCII, len > n, trailing space |
| `_side(c)` | c str | 1 byte | c not in ('B', 'S') |
| `_get_u(buf, off, n)` | buf bytes, off, n | int | never (length checked before) |
| `_get_alpha(buf, off, n)` | buf, off, n | str, trailing spaces removed | non-ASCII bytes |

```
FUNCTION _u(v, n):
    IF type of v is not int OR v is a bool:   # bool subclasses int; True as a price = bug
        RAISE ValueError("expected int, got <type>")
    IF v < 0 OR v >= 1 << (8*n):
        RAISE ValueError("<v> does not fit in <n> bytes")
    RETURN v.to_bytes(n, 'big')
```
Why check yourself: `to_bytes` raises **OverflowError** (not ValueError) with no field info, and a float
gives AttributeError.

```
FUNCTION _alpha(s, n):
    IF s is not a str:                     RAISE ValueError
    IF NOT s.isascii():                    RAISE ValueError("non-ASCII")
    IF len(s) > n:                         RAISE ValueError("too long")
    IF s != s.rstrip(' '):                 RAISE ValueError("trailing space")   # would not survive round trip
    RETURN s.ljust(n, ' ').encode('ascii')
```
Why reject trailing spaces: `"AB "` encodes identically to `"AB"` and decodes back as `"AB"` ->
`decode(encode(m)) != m`.

```
FUNCTION _side(c):
    IF c not in ('B', 'S'):  RAISE ValueError("side")     # tuple, not 'BS' ('BS' in 'BS' is True!)
    RETURN c.encode('ascii')

FUNCTION _get_u(buf, off, n):
    RETURN int.from_bytes(buf[off : off+n], 'big')

FUNCTION _get_alpha(buf, off, n):
    raw = buf[off : off+n]
    TRY text = raw.decode('ascii')  EXCEPT UnicodeDecodeError -> RAISE ValueError("non-ASCII alpha")
    RETURN text.rstrip(' ')                # rstrip, NOT strip: "BRK A" keeps its inner space,
                                           # a leading space would be data, not padding
```

## 6. `encode(m) -> bytes`

| Parameter | Type | Meaning |
|---|---|---|
| m | instance of one of the 7 classes | message to serialise |
| returns | bytes | exactly `LENGTHS[m.TYPE]` bytes |

```
FUNCTION encode(m):
    t = getattr(m, 'TYPE', None)
    IF t not in LENGTHS:  RAISE ValueError("not an encodable message")

    out = bytearray()
    # --- header, identical for every type (offsets 0..10)
    APPEND t.encode('ascii')                 # @0  type     1
    APPEND _u(m.locate,   2)                 # @1  locate   2
    APPEND _u(m.tracking, 2)                 # @3  tracking 2
    APPEND _u(m.ts,       6)                 # @5  ts       6

    # --- body, in spec order
    IF t == 'A' OR t == 'F':
        APPEND _u(m.ref, 8)                  # @11
        APPEND _side(m.side)                 # @19
        APPEND _u(m.shares, 4)               # @20
        APPEND _alpha(m.stock, 8)            # @24
        APPEND _u(m.price, 4)                # @32
        IF t == 'F':
            APPEND _alpha(m.attribution, 4)  # @36

    ELIF t == 'E' OR t == 'C':
        APPEND _u(m.ref, 8)                  # @11
        APPEND _u(m.shares, 4)               # @19
        APPEND _u(m.match, 8)                # @23
        IF t == 'C':
            IF m.printable is not a bool: RAISE ValueError("printable must be bool")
            APPEND b'Y' if m.printable else b'N'   # @31
            APPEND _u(m.price, 4)            # @32

    ELIF t == 'X':
        APPEND _u(m.ref, 8)                  # @11
        APPEND _u(m.shares, 4)               # @19

    ELIF t == 'D':
        APPEND _u(m.ref, 8)                  # @11

    ELIF t == 'U':
        APPEND _u(m.old_ref, 8)              # @11
        APPEND _u(m.new_ref, 8)              # @19
        APPEND _u(m.shares, 4)               # @27
        APPEND _u(m.price, 4)                # @31

    ASSERT len(out) == LENGTHS[t]            # catches YOUR mistakes (missing field), not user input
    RETURN bytes(out)
```

## 7. `decode(buf) -> Msg`

| Parameter | Type | Meaning |
|---|---|---|
| buf | bytes / bytearray / memoryview | exactly ONE message, no length prefix |
| returns | message instance | |

```
FUNCTION decode(buf):
    buf = bytes(buf)                          # accept bytearray/memoryview; slices are bytes
    IF len(buf) == 0:                RAISE ValueError("empty")
    t = chr(buf[0])                           # buf[0] is an int (65), chr -> 'A'
    IF t not in LENGTHS:             RAISE ValueError("unknown type <t>")   # caller filters S/R/H/...
    IF len(buf) != LENGTHS[t]:       RAISE ValueError("type <t>: length <len> != <LENGTHS[t]>")

    hdr = dict(locate   = _get_u(buf, 1, 2),
               tracking = _get_u(buf, 3, 2),
               ts       = _get_u(buf, 5, 6))

    IF t == 'A' OR t == 'F':
        side = chr(buf[19])
        IF side not in ('B', 'S'):   RAISE ValueError("side")
        body = dict(ref    = _get_u(buf, 11, 8),
                    side   = side,
                    shares = _get_u(buf, 20, 4),
                    stock  = _get_alpha(buf, 24, 8),
                    price  = _get_u(buf, 32, 4))
        IF t == 'A':  RETURN AddOrder(**hdr, **body)
        RETURN AddOrderMPID(**hdr, **body, attribution = _get_alpha(buf, 36, 4))

    IF t == 'E':
        RETURN OrderExecuted(**hdr, ref=_get_u(buf,11,8), shares=_get_u(buf,19,4), match=_get_u(buf,23,8))

    IF t == 'C':
        p = chr(buf[31])
        IF p not in ('Y', 'N'):      RAISE ValueError("printable")
        RETURN OrderExecutedWithPrice(**hdr, ref=_get_u(buf,11,8), shares=_get_u(buf,19,4),
                                      match=_get_u(buf,23,8), printable=(p == 'Y'),
                                      price=_get_u(buf,32,4))

    IF t == 'X':
        RETURN OrderCancel(**hdr, ref=_get_u(buf,11,8), shares=_get_u(buf,19,4))

    IF t == 'D':
        RETURN OrderDelete(**hdr, ref=_get_u(buf,11,8))

    # t == 'U'
    RETURN OrderReplace(**hdr, old_ref=_get_u(buf,11,8), new_ref=_get_u(buf,19,8),
                        shares=_get_u(buf,27,4), price=_get_u(buf,31,4))
```
The length check comes BEFORE any slicing: Python slicing never raises -- `buf[32:36]` on a 30-byte buffer
is `b''` and `int.from_bytes(b'')` is 0. Without the check, a truncated message silently decodes with
price 0 (in hardware: a parser that doesn't count bytes).

## 8. Framing (NASDAQ BinaryFILE)

| Function | Parameters | Returns | ValueError when |
|---|---|---|---|
| `frame(msg_bytes)` | one encoded message | 2-byte BE length + message | len > 65535 |
| `iter_frames(stream)` | binary file object (`open(..,'rb')`, `gzip.open`, `BytesIO`) | iterator of message bytes | file ends mid-length or mid-body |

```
FUNCTION frame(msg_bytes):
    n = len(msg_bytes)
    IF n > 0xFFFF:  RAISE ValueError("message too long for 2-byte length")
    RETURN n.to_bytes(2, 'big') + bytes(msg_bytes)

FUNCTION iter_frames(stream):                 # generator: uses 'yield'
    LOOP forever:
        hdr = stream.read(2)
        IF len(hdr) == 0:  RETURN             # clean EOF exactly between frames
        IF len(hdr) == 1:  RAISE ValueError("truncated length field")
        n = int.from_bytes(hdr, 'big')
        body = stream.read(n)
        IF len(body) < n:  RAISE ValueError("truncated message: want <n>, got <len(body)>")
        YIELD body                            # NOT decoded: types outside the subset pass through
```
Layering: framing passes unknown types through, `decode` rejects them -- same split as the RTL
(`byte_frame_parser` / Mold layer cuts frames, `itch_parser` interprets them).
It must be a generator: a test checks that after a truncated 2nd frame, the 1st still comes out before
the error. Reading everything into a list first would fail it.

---

## Self-check questions (before running the tests)

1. Where is each of the 7 `LENGTHS` values checked? Which test fails if you write `'U': 34`?
2. `'BS'` vs `('B', 'S')`: which input slips through `side in 'BS'`?
3. What does `chr(buf[0])` become if you write `buf[0:1]` by mistake -- does `in LENGTHS` still work?
4. Why `bytes(buf)` first in `decode`? Try a `memoryview` without it.
5. Why `rstrip(' ')` and not `strip()`? (Test: `"BRK A"`.)
6. Why does `decode` reject 'S' instead of `iter_frames` filtering it?
7. What would break if C's price were applied to the book?

Done when `python -m pytest python/tests -q` is all green; then `replay.py` and `stimulus.py` work too
(they only use this API).
