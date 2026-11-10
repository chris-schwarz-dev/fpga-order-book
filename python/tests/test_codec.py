"""Unit tests for the ITCH 5.0 codec (python/itch/codec.py).

Run from the repo root:   python -m pytest python/tests/test_codec.py -q

Every expected byte string below was written by hand from the ITCH 5.0 spec field tables
(offsets/lengths), field by field, never copied from codec output.

API these tests pin down (see the pseudocode for the full contract):
  - LENGTHS: dict type-char -> message length in bytes (the ITCH "length" of each message).
  - Message classes: frozen dataclasses, keyword-only, header fields locate/tracking/ts default 0,
    class attribute TYPE = the type char.
  - encode(msg) -> bytes            exactly LENGTHS[msg.TYPE] bytes, big-endian, alpha space-padded.
  - decode(buf) -> msg              buf is exactly ONE message; strips the alpha padding.
  - frame(msg_bytes) -> bytes       BinaryFILE framing: 2-byte big-endian length, then the message.
  - iter_frames(stream) -> iterator of message bytes from a binary file object.
  - Anything that does not fit (value range, alpha length, side/printable char, unknown type,
    wrong length, truncated file) -> ValueError. Never silently truncate or pad numbers.
"""
import io
import random

import pytest

from itch.codec import (LENGTHS, AddOrder, AddOrderMPID, OrderExecuted, OrderExecutedWithPrice,
                        OrderCancel, OrderDelete, OrderReplace, encode, decode, frame, iter_frames)


def hx(s):
    """Hex groups -> bytes. Per line, tokens are read until the first non-hex token; the rest of
    the line is a comment naming the field (so comments must not start with a hex-only word)."""
    out = []
    for line in s.splitlines():
        for tok in line.split():
            if not all(c in "0123456789abcdefABCDEF" for c in tok):
                break
            out.append(tok)
    return bytes.fromhex("".join(out))


# Common header used by all vectors: locate=0x1234, tracking=5, ts=0x3A4C8B12FF01 (6 bytes)
HDR = dict(locate=0x1234, tracking=5, ts=0x3A4C8B12FF01)
HDR_HEX = "1234  0005  3A4C8B12FF01"

# (message, expected bytes) -- one per type, field by field in spec order
VECTORS = {
    'A': (AddOrder(**HDR, ref=0xABCDEF, side='S', shares=300, stock='MSFT', price=1000700),
          hx("41" + HDR_HEX + """
             0000000000ABCDEF       ref
             53                     side 'S'
             0000012C               shares 300
             4D53465420202020       'MSFT' + 4 spaces
             000F44FC               price 100.0700 * 10000 = 1000700""")),
    'F': (AddOrderMPID(**HDR, ref=1, side='B', shares=1, stock='A', price=100, attribution='NSDQ'),
          hx("46" + HDR_HEX + """
             0000000000000001       ref
             42                     side 'B'
             00000001               shares
             4120202020202020       'A' + 7 spaces
             00000064               price 0.0100
             4E534451               attribution 'NSDQ'""")),
    'E': (OrderExecuted(**HDR, ref=0x0102030405060708, shares=255, match=99),
          hx("45" + HDR_HEX + """
             0102030405060708       ref  (big-endian: 01 first)
             000000FF               shares
             0000000000000063       match number 99""")),
    'C': (OrderExecutedWithPrice(**HDR, ref=0xABCDEF, shares=50, match=100, printable=True,
                                 price=99999999),
          hx("43" + HDR_HEX + """
             0000000000ABCDEF       ref
             00000032               shares 50
             0000000000000064       match 100
             59                     printable 'Y'
             05F5E0FF               execution price 9999.9999""")),
    'X': (OrderCancel(**HDR, ref=0xFF, shares=65536),
          hx("58" + HDR_HEX + """
             00000000000000FF       ref
             00010000               cancelled shares 65536""")),
    'D': (OrderDelete(**HDR, ref=0xFFFFFFFFFFFFFFFF),
          hx("44" + HDR_HEX + """
             FFFFFFFFFFFFFFFF       ref (max 64-bit)""")),
    'U': (OrderReplace(**HDR, old_ref=0xABCDEF, new_ref=0xABCDF0, shares=1000, price=1000000),
          hx("55" + HDR_HEX + """
             0000000000ABCDEF       original ref
             0000000000ABCDF0       new ref
             000003E8               shares 1000
             000F4240               price 100.0000""")),
}


# --------------------------------------------------------------------------- lengths / layout
def test_lengths_table():
    assert LENGTHS == {'A': 36, 'F': 40, 'E': 31, 'C': 36, 'X': 23, 'D': 19, 'U': 35}


@pytest.mark.parametrize("t", sorted(VECTORS))
def test_vector_has_spec_length(t):
    """Guards the hand-written vectors themselves."""
    assert len(VECTORS[t][1]) == LENGTHS[t]


@pytest.mark.parametrize("t", sorted(VECTORS))
def test_type_attribute(t):
    assert VECTORS[t][0].TYPE == t


@pytest.mark.parametrize("t", sorted(VECTORS))
def test_encode_exact_bytes(t):
    msg, wire = VECTORS[t]
    assert encode(msg) == wire


@pytest.mark.parametrize("t", sorted(VECTORS))
def test_decode_exact_bytes(t):
    msg, wire = VECTORS[t]
    assert decode(wire) == msg


@pytest.mark.parametrize("t", sorted(VECTORS))
def test_decode_accepts_bytearray_and_memoryview(t):
    msg, wire = VECTORS[t]
    assert decode(bytearray(wire)) == msg
    assert decode(memoryview(wire)) == msg


def test_header_offsets():
    """type @0, locate @1..2, tracking @3..4, timestamp @5..10 -- same for every type."""
    for t, (msg, _) in VECTORS.items():
        b = encode(msg)
        assert b[0:1] == t.encode()
        assert b[1:3] == b"\x12\x34"
        assert b[3:5] == b"\x00\x05"
        assert b[5:11] == b"\x3A\x4C\x8B\x12\xFF\x01"


def test_big_endian_small_values():
    """Value 1 must land in the LAST byte of each field (little-endian would put it first)."""
    b = encode(OrderCancel(locate=1, tracking=1, ts=1, ref=1, shares=1))
    assert b == hx("58 0001 0001 000000000001 0000000000000001 00000001")


def test_defaults_header_zero():
    b = encode(OrderDelete(ref=7))
    assert b == hx("44 0000 0000 000000000000 0000000000000007")


# --------------------------------------------------------------------------- timestamp (6 bytes)
def test_timestamp_max_48_bit_roundtrip():
    m = OrderDelete(ts=(1 << 48) - 1, ref=1)
    b = encode(m)
    assert b[5:11] == b"\xFF" * 6
    assert decode(b) == m


def test_timestamp_end_of_day_fits():
    """ts = ns since midnight; 24 h = 86_400e9 ns < 2^48 (~ 281e12), so 6 bytes suffice."""
    m = OrderDelete(ts=86_400 * 10**9 - 1, ref=1)
    assert decode(encode(m)) == m


def test_timestamp_overflow_rejected():
    with pytest.raises(ValueError):
        encode(OrderDelete(ts=1 << 48, ref=1))


# --------------------------------------------------------------------------- alpha fields
@pytest.mark.parametrize("stock, padded", [
    ("A",        b"A       "),
    ("AAPL",     b"AAPL    "),
    ("ABCDEFGH", b"ABCDEFGH"),
    ("BRK A",    b"BRK A   "),     # inner space is data, only trailing spaces are padding
])
def test_stock_padding(stock, padded):
    m = AddOrder(ref=1, side='B', shares=1, stock=stock, price=1)
    b = encode(m)
    assert b[24:32] == padded
    assert decode(b).stock == stock


def test_stock_too_long_rejected():
    with pytest.raises(ValueError):
        encode(AddOrder(ref=1, side='B', shares=1, stock="ABCDEFGHI", price=1))


def test_stock_non_ascii_rejected():
    with pytest.raises(ValueError):
        encode(AddOrder(ref=1, side='B', shares=1, stock="ÄPPL", price=1))


def test_attribution_padding():
    m = AddOrderMPID(ref=1, side='B', shares=1, stock="X", price=1, attribution="GS")
    b = encode(m)
    assert b[36:40] == b"GS  "
    assert decode(b).attribution == "GS"


# --------------------------------------------------------------------------- price / qty ranges
def test_price_is_integer_times_10000():
    """The codec never sees dollars: 123.4567 is passed as 1234567 and stored as that integer."""
    m = AddOrder(ref=1, side='B', shares=1, stock="X", price=1234567)
    assert encode(m)[32:36] == (1234567).to_bytes(4, 'big')


def test_price_max_32_bit():
    m = AddOrder(ref=1, side='B', shares=1, stock="X", price=0xFFFFFFFF)
    assert decode(encode(m)) == m


@pytest.mark.parametrize("bad", [
    AddOrder(ref=1, side='B', shares=1, stock="X", price=1 << 32),
    AddOrder(ref=1, side='B', shares=1 << 32, stock="X", price=1),
    AddOrder(ref=1 << 64, side='B', shares=1, stock="X", price=1),
    AddOrder(ref=-1, side='B', shares=1, stock="X", price=1),
    AddOrder(locate=1 << 16, ref=1, side='B', shares=1, stock="X", price=1),
    AddOrder(tracking=-1, ref=1, side='B', shares=1, stock="X", price=1),
    OrderReplace(old_ref=1, new_ref=2, shares=1, price=-5),
    OrderExecuted(ref=1, shares=1, match=1 << 64),
], ids=["price", "shares", "ref", "neg_ref", "locate", "neg_tracking", "neg_price", "match"])
def test_out_of_range_rejected(bad):
    with pytest.raises(ValueError):
        encode(bad)


def test_float_rejected():
    """A float price means someone forgot the *10000 conversion -- fail loudly."""
    with pytest.raises(ValueError):
        encode(AddOrder(ref=1, side='B', shares=1, stock="X", price=100.07))


# --------------------------------------------------------------------------- enum chars
@pytest.mark.parametrize("side", ['b', 'X', '', 'BS'])
def test_bad_side_rejected_on_encode(side):
    with pytest.raises(ValueError):
        encode(AddOrder(ref=1, side=side, shares=1, stock="X", price=1))


def test_bad_side_rejected_on_decode():
    wire = bytearray(VECTORS['A'][1])
    wire[19] = ord('Z')
    with pytest.raises(ValueError):
        decode(wire)


def test_printable_no():
    m = OrderExecutedWithPrice(ref=1, shares=1, match=1, printable=False, price=1)
    assert encode(m)[31:32] == b"N"
    assert decode(encode(m)).printable is False


def test_bad_printable_rejected_on_decode():
    wire = bytearray(VECTORS['C'][1])
    wire[31] = ord('?')
    with pytest.raises(ValueError):
        decode(wire)


# --------------------------------------------------------------------------- decode errors
def test_decode_unknown_type():
    """'S' (system event) is valid ITCH but outside the subset -> ValueError; the caller filters."""
    with pytest.raises(ValueError):
        decode(b"S" + bytes(11))


@pytest.mark.parametrize("t", sorted(VECTORS))
def test_decode_wrong_length(t):
    wire = VECTORS[t][1]
    with pytest.raises(ValueError):
        decode(wire[:-1])
    with pytest.raises(ValueError):
        decode(wire + b"\x00")


def test_decode_empty():
    with pytest.raises(ValueError):
        decode(b"")


# --------------------------------------------------------------------------- round trips
def rand_alpha(rng, n_max):
    n = rng.randint(1, n_max)
    return "".join(rng.choice("ABCDEFGHIJKLMNOPQRSTUVWXYZ.") for _ in range(n))


def random_message(rng):
    h = dict(locate=rng.randrange(1 << 16), tracking=rng.randrange(1 << 16), ts=rng.randrange(1 << 48))
    ref = lambda: rng.randrange(1 << 64)
    u32 = lambda: rng.randrange(1 << 32)
    t = rng.choice("AFECXDU")
    if t == 'A':
        return AddOrder(**h, ref=ref(), side=rng.choice("BS"), shares=u32(), stock=rand_alpha(rng, 8), price=u32())
    if t == 'F':
        return AddOrderMPID(**h, ref=ref(), side=rng.choice("BS"), shares=u32(), stock=rand_alpha(rng, 8),
                            price=u32(), attribution=rand_alpha(rng, 4))
    if t == 'E':
        return OrderExecuted(**h, ref=ref(), shares=u32(), match=ref())
    if t == 'C':
        return OrderExecutedWithPrice(**h, ref=ref(), shares=u32(), match=ref(),
                                      printable=rng.random() < 0.5, price=u32())
    if t == 'X':
        return OrderCancel(**h, ref=ref(), shares=u32())
    if t == 'D':
        return OrderDelete(**h, ref=ref())
    return OrderReplace(**h, old_ref=ref(), new_ref=ref(), shares=u32(), price=u32())


@pytest.mark.parametrize("seed", range(5))
def test_random_roundtrip(seed):
    rng = random.Random(seed)
    for _ in range(2000):
        m = random_message(rng)
        b = encode(m)
        assert len(b) == LENGTHS[m.TYPE]
        assert b[0:1] == m.TYPE.encode()
        assert decode(b) == m
        assert encode(decode(b)) == b


# --------------------------------------------------------------------------- BinaryFILE framing
def test_frame_prefix():
    wire = VECTORS['D'][1]
    assert frame(wire) == b"\x00\x13" + wire          # 19 = 0x0013, big-endian


def test_iter_frames_roundtrip():
    msgs = [VECTORS[t][1] for t in "AFECXDU"]
    stream = io.BytesIO(b"".join(frame(m) for m in msgs))
    assert list(iter_frames(stream)) == msgs


def test_iter_frames_passes_unknown_types_through():
    """Framing knows nothing about message types: a real file has S/R/H/P/... in between."""
    other = b"S" + bytes(11)
    stream = io.BytesIO(frame(other) + frame(VECTORS['D'][1]))
    assert list(iter_frames(stream)) == [other, VECTORS['D'][1]]


def test_iter_frames_empty_stream():
    assert list(iter_frames(io.BytesIO(b""))) == []


@pytest.mark.parametrize("cut", [1, 2, 10])
def test_iter_frames_truncated(cut):
    """cut=1: half a length field; cut=2: length but no body; cut=10: partial body."""
    data = frame(VECTORS['D'][1]) + frame(VECTORS['X'][1])
    good_len = len(frame(VECTORS['D'][1]))
    stream = io.BytesIO(data[:good_len + cut])
    it = iter_frames(stream)
    assert next(it) == VECTORS['D'][1]                 # the complete one still comes out first
    with pytest.raises(ValueError):
        next(it)
