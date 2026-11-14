"""Unit tests for Ethernet/IPv4/UDP framing, checksums and pcap I/O (python/net/frames.py).

Run from the repo root:
    PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 python -m pytest python/tests/test_frames.py -q

Contract: docs/specs/frames.md. Expected header bytes are written by hand from RFC 791 (IPv4),
RFC 768 (UDP), IEEE 802.3 (Ethernet II) and docs/reference/moldudp64-spec.pdf, field by field,
never copied from build_frame output. Known-answer values: CRC-32 check value 0xCBF43926 for
b"123456789"; IPv4 checksum 0xB861 for the classic example header.
"""
import random
import struct
import zlib

import pytest

from itch.codec import AddOrder, OrderDelete, encode
from net import mold
from net.frames import (BadFCS, Endpoints, Skipped, build_eth, build_frame, build_ipv4, build_udp,
                        crc32_eth, inet_checksum, ip4, mac, parse_frame, read_pcap, write_pcap)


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


CFG = Endpoints(dst_mac=mac("02:00:00:00:00:02"), src_mac=mac("02:00:00:00:00:01"),
                src_ip=ip4("192.168.10.1"), dst_ip=ip4("192.168.10.2"),
                src_port=5000, dst_port=6000)

ETH, IP_END = 14, 34              # IPv4 header occupies frame[14:34] (IHL 5)


def rand_bytes(rng, n):
    return bytes(rng.randrange(256) for _ in range(n))


def itch_msgs(n, seed=0):
    """n encoded ITCH messages: alternating adds and deletes."""
    rng = random.Random(seed)
    out = []
    for i in range(n):
        if i % 3 == 2:
            out.append(encode(OrderDelete(ref=i)))
        else:
            out.append(encode(AddOrder(ref=i + 1, side=rng.choice('BS'), shares=rng.randrange(1, 10**6),
                                       stock='TEST', price=rng.randrange(1, 2**32))))
    return out


MSGS3 = itch_msgs(3)


def fix_ip_checksum(frame):
    """Recompute the IPv4 header checksum in place after a test edited the header."""
    hdr_len = max((frame[ETH] & 0x0F) * 4, 12)      # cover the checksum field even for a bad IHL
    frame[24:26] = b"\x00\x00"
    frame[24:26] = inet_checksum(bytes(frame[ETH:ETH + hdr_len])).to_bytes(2, 'big')
    return frame


def good_frame(**kw):
    return bytearray(build_frame(CFG, "S", 1, MSGS3, **kw))


# ---------------------------------------------------------------- 3. checksums

def test_crc_known_value():
    assert crc32_eth(b"123456789") == 0xCBF43926
    assert crc32_eth(b"") == 0


@pytest.mark.parametrize("seed", range(5))
def test_crc_matches_zlib(seed):
    rng = random.Random(seed)
    for _ in range(100):
        data = rand_bytes(rng, rng.randrange(0, 1601))
        assert crc32_eth(data) == zlib.crc32(data)


@pytest.mark.parametrize("length", [0, 1, 60, 1514])
def test_crc_residue(length):
    """CRC over data + its own FCS is a constant: what eth_mac_rx checks against."""
    data = rand_bytes(random.Random(length), length)
    frame = data + crc32_eth(data).to_bytes(4, 'little')
    assert zlib.crc32(frame) == 0x2144DF1C          # = register 0xDEBB20E3 ^ 0xFFFFFFFF


EXAMPLE_HDR = hx("4500 0073 0000 4000 4011 0000 c0a8 0001 c0a8 00c7")


def test_inet_checksum_known_header():
    assert inet_checksum(EXAMPLE_HDR) == 0xB861
    ok = EXAMPLE_HDR[:10] + b"\xB8\x61" + EXAMPLE_HDR[12:]
    assert inet_checksum(ok) == 0


def test_inet_checksum_detects_every_single_bit_flip():
    ok = bytearray(EXAMPLE_HDR[:10] + b"\xB8\x61" + EXAMPLE_HDR[12:])
    for bit in range(len(ok) * 8):
        bad = bytearray(ok)
        bad[bit // 8] ^= 1 << (bit % 8)
        assert inet_checksum(bytes(bad)) != 0, bit


def test_inet_checksum_odd_length():
    assert inet_checksum(b"\x01") == inet_checksum(b"\x01\x00")


def test_inet_checksum_does_not_modify_input():
    buf = bytearray(b"\x01\x02\x03")
    inet_checksum(buf)
    assert buf == bytearray(b"\x01\x02\x03")


# ---------------------------------------------------------------- 4. builders

# Smallest frame we ever send: Mold heartbeat, session "TEST", seq 1, 0 messages.
# IPv4 checksum by hand: 4500+0030+0000+4000+4011+0000+c0a8+0a01+c0a8+0a02 = 0x25A94
#                        fold: 0x5A94 + 0x2 = 0x5A96, complement = 0xA569
HEARTBEAT = hx("""
    02 00 00 00 00 02                 dst MAC
    02 00 00 00 00 01                 src MAC
    08 00                             EtherType IPv4
    45                                version 4, IHL 5
    00                                TOS
    00 30                             total length 20 + 8 + 20 = 48
    00 00                             identification
    40 00                             flags DF, fragment offset 0
    40                                TTL 64
    11                                protocol 17 = UDP
    a5 69                             header checksum (hand-computed above)
    c0 a8 0a 01                       src IP 192.168.10.1
    c0 a8 0a 02                       dst IP 192.168.10.2
    13 88                             src port 5000
    17 70                             dst port 6000
    00 1c                             UDP length 8 + 20 = 28
    00 00                             UDP checksum 0 = not used
    54 45 53 54 20 20 20 20 20 20     session "TEST" + 6 spaces
    00 00 00 00 00 00 00 01           seq 1
    00 00                             count 0 = heartbeat
""")


def test_heartbeat_frame_bytes():
    assert len(HEARTBEAT) == 62                     # 48 B payload >= 46: no padding
    assert build_frame(CFG, "TEST", 1, []) == HEARTBEAT


def test_heartbeat_frame_with_fcs():
    f = build_frame(CFG, "TEST", 1, [], with_fcs=True)
    assert f[:62] == HEARTBEAT
    assert f[62:] == zlib.crc32(HEARTBEAT).to_bytes(4, 'little')


def test_build_eth_pads_short_payload():
    f = build_eth(CFG.dst_mac, CFG.src_mac, b"\xAB" * 10, with_fcs=False)
    assert len(f) == 60
    assert f[14:24] == b"\xAB" * 10
    assert f[24:] == bytes(36)                      # zero bytes, not the character '0'


@pytest.mark.parametrize("n, frame_len", [(45, 60), (46, 60), (47, 61)])
def test_build_eth_padding_boundary(n, frame_len):
    assert len(build_eth(CFG.dst_mac, CFG.src_mac, bytes(n), with_fcs=False)) == frame_len


@pytest.mark.parametrize("n", [0, 1, 100])
def test_udp_header(n):
    u = build_udp(1, 2, bytes(n))
    assert u[:8] == hx("0001 0002") + (8 + n).to_bytes(2, 'big') + b"\x00\x00"
    assert len(u) == 8 + n


@pytest.mark.parametrize("n", [0, 1, 1472])
def test_ipv4_header(n):
    ip = build_ipv4(CFG.src_ip, CFG.dst_ip, bytes(n), ident=0x1234, ttl=1)
    assert inet_checksum(ip[:20]) == 0
    assert ip[0] == 0x45
    assert ip[2:4] == (20 + n).to_bytes(2, 'big')
    assert ip[4:6] == b"\x12\x34"
    assert ip[6:8] == b"\x40\x00"
    assert ip[8] == 1 and ip[9] == 17
    assert ip[12:16] == CFG.src_ip and ip[16:20] == CFG.dst_ip
    assert len(ip) == 20 + n


# ---------------------------------------------------------------- 5. round trip

@pytest.mark.parametrize("with_fcs", [False, True])
@pytest.mark.parametrize("n_msgs", [0, 1, 3, 60])
def test_roundtrip(n_msgs, with_fcs):
    msgs = itch_msgs(n_msgs, seed=n_msgs)
    f = build_frame(CFG, "SESS", 12345, msgs, with_fcs=with_fcs)
    p = parse_frame(f, has_fcs=with_fcs)
    assert [bytes(m) for m in p.msgs] == msgs
    assert (p.session, p.seq, p.count) == ("SESS", 12345, n_msgs)
    assert p.src_mac == CFG.src_mac and p.dst_mac == CFG.dst_mac
    assert p.src_ip == CFG.src_ip and p.dst_ip == CFG.dst_ip
    assert (p.src_port, p.dst_port) == (5000, 6000)


def test_parse_ignores_trailer_bytes():
    """Padding / NIC trailer after the IPv4 packet must be cut off via IPv4 total length."""
    f = build_frame(CFG, "S", 1, MSGS3) + bytes(10)
    assert [bytes(m) for m in parse_frame(f, False).msgs] == MSGS3


# ---------------------------------------------------------------- 6. negative

def test_bad_fcs_data_bit():
    f = good_frame(with_fcs=True)
    f[20] ^= 0x01
    with pytest.raises(BadFCS):
        parse_frame(bytes(f), True)


def test_bad_fcs_fcs_bit():
    f = good_frame(with_fcs=True)
    f[-1] ^= 0x80
    with pytest.raises(BadFCS):
        parse_frame(bytes(f), True)


@pytest.mark.parametrize("buf, has_fcs", [(bytes(10), False), (bytes(3), True), (bytes(17), True)])
def test_too_short(buf, has_fcs):
    with pytest.raises(ValueError):
        parse_frame(buf, has_fcs)


def test_not_ipv4_is_skipped():
    f = good_frame()
    f[12:14] = b"\x86\xDD"                          # IPv6
    assert isinstance(parse_frame(bytes(f), False), Skipped)


def test_not_udp_is_skipped():
    f = good_frame()
    f[ETH + 9] = 6                                  # TCP
    fix_ip_checksum(f)                              # so the protocol check, not the checksum, decides
    assert isinstance(parse_frame(bytes(f), False), Skipped)


def test_bad_ip_checksum():
    f = good_frame()
    f[ETH + 8] ^= 0x01                              # TTL changed, checksum left stale
    with pytest.raises(ValueError, match="checksum"):
        parse_frame(bytes(f), False)


# `match` pins WHICH check rejected the frame: without it, removing one check can go unnoticed
# because a later check happens to reject the same frame (found by planting bugs in frames.py).
@pytest.mark.parametrize("edit, match", [
    pytest.param(lambda f: f.__setitem__(ETH, 0x65), "not IPv4", id="version6"),
    pytest.param(lambda f: f.__setitem__(ETH, 0x44), "IHL", id="ihl4"),
    pytest.param(lambda f: f.__setitem__(slice(ETH + 2, ETH + 4),
                                         (len(f) - ETH + 1).to_bytes(2, 'big')),
                 "total length", id="total_len_too_big"),
    pytest.param(lambda f: f.__setitem__(slice(ETH + 2, ETH + 4), (19).to_bytes(2, 'big')),
                 "total length", id="total_len_below_header"),
    pytest.param(lambda f: f.__setitem__(slice(ETH + 6, ETH + 8), b"\x20\x00"),
                 "fragmented", id="more_fragments"),
    pytest.param(lambda f: f.__setitem__(slice(ETH + 6, ETH + 8), b"\x00\x01"),
                 "fragmented", id="frag_offset"),
])
def test_bad_ipv4_header(edit, match):
    f = good_frame()
    edit(f)
    fix_ip_checksum(f)
    with pytest.raises(ValueError, match=match):
        parse_frame(bytes(f), False)


def test_udp_length_mismatch():
    f = good_frame()
    n = int.from_bytes(f[38:40], 'big')
    f[38:40] = (n + 1).to_bytes(2, 'big')
    with pytest.raises(ValueError, match="UDP length"):
        parse_frame(bytes(f), False)


def test_mold_truncated():
    """Cut the last ITCH message short but keep IPv4/UDP lengths consistent: Mold must reject it."""
    f = good_frame()[:-5]
    f[ETH + 2:ETH + 4] = (len(f) - ETH).to_bytes(2, 'big')
    f[38:40] = (len(f) - IP_END).to_bytes(2, 'big')
    fix_ip_checksum(f)
    with pytest.raises(ValueError):
        parse_frame(bytes(f), False)


# ---------------------------------------------------------------- 7. pcap

def test_pcap_roundtrip(tmp_path):
    frames = [build_frame(CFG, "S", i, MSGS3) for i in range(1, 6)]
    ts = [0.0, 0.5, 1.000001, 2.25, 3.999999]
    p = tmp_path / "a.pcap"
    write_pcap(p, frames, ts)
    got = list(read_pcap(p))
    assert [g[1] for g in got] == frames
    assert all(abs(g[0] - t) < 1e-6 for g, t in zip(got, ts))


def test_pcap_default_timestamps(tmp_path):
    p = tmp_path / "d.pcap"
    write_pcap(p, [HEARTBEAT, HEARTBEAT])
    assert [round(t, 9) for t, _ in read_pcap(p)] == [0.0, 1e-6]


def test_pcap_global_header_bytes(tmp_path):
    p = tmp_path / "h.pcap"
    write_pcap(p, [], [])
    assert p.read_bytes() == hx("""
        d4 c3 b2 a1     magic 0xA1B2C3D4, little-endian
        02 00 04 00     version 2.4
        00 00 00 00     thiszone
        00 00 00 00     sigfigs
        ff ff 00 00     snaplen 65535
        01 00 00 00     linktype 1 = Ethernet
    """)


def test_pcap_big_endian_nanoseconds(tmp_path):
    p = tmp_path / "be.pcap"
    p.write_bytes(struct.pack('>IHHiIII', 0xA1B23C4D, 2, 4, 0, 0, 65535, 1)
                  + struct.pack('>IIII', 1, 500, len(HEARTBEAT), len(HEARTBEAT)) + HEARTBEAT)
    [(ts, data)] = list(read_pcap(p))
    assert data == HEARTBEAT
    assert ts == pytest.approx(1 + 500e-9, abs=1e-12)


def test_pcap_timestamp_count_mismatch(tmp_path):
    with pytest.raises(ValueError):
        write_pcap(tmp_path / "x.pcap", [HEARTBEAT], [0.0, 1.0])


GHDR = struct.pack('<IHHiIII', 0xA1B2C3D4, 2, 4, 0, 0, 65535, 1)
REC = struct.pack('<IIII', 0, 0, len(HEARTBEAT), len(HEARTBEAT)) + HEARTBEAT


@pytest.mark.parametrize("content", [
    pytest.param(b"", id="empty"),
    pytest.param(b"\x0a\x0d\x0d\x0a" + bytes(20), id="pcapng"),
    pytest.param(struct.pack('<IHHiIII', 0xA1B2C3D4, 2, 4, 0, 0, 65535, 101), id="linktype_raw_ip"),
    pytest.param(GHDR + REC[:8], id="record_header_cut"),
    pytest.param(GHDR + REC[:-1], id="record_data_cut"),
])
def test_pcap_rejects(tmp_path, content):
    p = tmp_path / "bad.pcap"
    p.write_bytes(content)
    with pytest.raises(ValueError):
        list(read_pcap(p))                          # generator: errors appear on iteration


# ---------------------------------------------------------------- 8. address helpers

def test_mac_parse():
    assert mac("02:00:00:00:00:01") == bytes([2, 0, 0, 0, 0, 1])
    assert mac("02-00-00-00-00-01") == bytes([2, 0, 0, 0, 0, 1])
    with pytest.raises(ValueError):
        mac("02:00")


def test_ip4_parse():
    assert ip4("192.168.10.1") == bytes([192, 168, 10, 1])
    for bad in ("256.0.0.1", "1.2.3", "a.b.c.d", "1.2.3.-1"):
        with pytest.raises(ValueError):
            ip4(bad)


def test_endpoints_reject_bad_lengths():
    with pytest.raises(ValueError):
        Endpoints(dst_mac=bytes(5), src_mac=bytes(6), src_ip=bytes(4), dst_ip=bytes(4),
                  src_port=1, dst_port=2)
    with pytest.raises(ValueError):
        Endpoints(dst_mac=bytes(6), src_mac=bytes(6), src_ip=bytes(3), dst_ip=bytes(4),
                  src_port=1, dst_port=2)
