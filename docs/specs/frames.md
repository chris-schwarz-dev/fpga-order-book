# Spec + test pseudocode: `python/net/frames.py` → `python/tests/test_frames.py` (owner writes the tests)

`frames.py` exists (2026-11-13) but has **no tests yet**. Two later modules use it as their source of
truth: `send_data.py` (frames on the wire) and `tools/mac_vectors.py` (expected output for
`eth_mac_rx_tb`). A bug here would make an RTL testbench pass for the wrong reason. So these tests come
first.

Same style as `test_codec.py`: every expected byte string is **written by hand from the RFC field tables**,
never copied from `build_frame` output.

Run: `PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 python -m pytest python/tests/test_frames.py -q` (from the repo root).

---

## 1. Contract the tests pin down

| Function | Contract |
|---|---|
| `crc32_eth(data)` | equals `zlib.crc32(data)` for any bytes; `b""` → `0` |
| `inet_checksum(data)` | 16-bit ones'-complement of the ones'-complement sum; odd length padded with one `0x00`; a header **with** its correct checksum gives `0`; input is not modified |
| `build_udp/ipv4/eth` | exact header bytes (sections 3–4); `build_eth` pads payload to 46 B; FCS appended little-endian |
| `build_frame` | = `build_eth(build_ipv4(build_udp(mold.encode_packet(...))))` |
| `parse_frame(buf, has_fcs)` | inverse of `build_frame`; malformed → `ValueError` (`BadFCS` for FCS); not IPv4 / not UDP → `Skipped`; cuts at IPv4 total length |
| `write_pcap` / `read_pcap` | round-trip; `read_pcap` accepts both byte orders and the ns magic; rejects pcapng / non-Ethernet / truncated |
| `mac`, `ip4`, `Endpoints` | parse text, reject wrong lengths / values |

---

## 2. Test file layout
```
"""docstring: what is tested, hand-built vectors, how to run"""
IMPORT io, os, random, struct, zlib, pytest
FROM net.frames IMPORT (crc32_eth, inet_checksum, build_udp, build_ipv4, build_eth, build_frame,
                        parse_frame, write_pcap, read_pcap, Endpoints, Skipped, BadFCS, mac, ip4)
FROM net IMPORT mold
FROM itch.codec IMPORT encode, AddOrder, OrderDelete

FUNCTION hx(s): copy the helper from test_codec.py (hex tokens per line, rest = comment)

CFG = Endpoints(dst_mac=mac("02:00:00:00:00:02"), src_mac=mac("02:00:00:00:00:01"),
                src_ip=ip4("192.168.10.1"), dst_ip=ip4("192.168.10.2"),
                src_port=5000, dst_port=6000)

FIXTURE msgs3: three encoded ITCH messages (two AddOrder, one OrderDelete) as bytes
```

---

## 3. Checksums
```
TEST crc_known_value:
    ASSERT crc32_eth(b"123456789") == 0xCBF43926        # the standard CRC-32 "check" value
    ASSERT crc32_eth(b"") == 0

TEST crc_matches_zlib (parametrize seed 0..4):
    rng = random.Random(seed)
    REPEAT 100: data = random bytes, length 0..1600
                ASSERT crc32_eth(data) == zlib.crc32(data)

TEST crc_residue:                                      # the constant eth_mac_rx will rely on
    FOR length IN (0, 1, 60, 1514):
        data  = random bytes of that length
        frame = data + crc32_eth(data).to_bytes(4, 'little')
        ASSERT zlib.crc32(frame) == 0x2144DF1C          # register 0xDEBB20E3, XORed with FFFFFFFF

TEST inet_checksum_known_header:                       # the classic example header (Wikipedia "IPv4
                                                       # header checksum"), checksum field zeroed
    h = hx("4500 0073 0000 4000 4011 0000 c0a8 0001 c0a8 00c7")
    ASSERT inet_checksum(h) == 0xB861
    h_ok = h with bytes 10..11 = B8 61
    ASSERT inet_checksum(h_ok) == 0

TEST inet_checksum_detects_bit_flip:
    FOR every bit position in h_ok: flip it -> ASSERT inet_checksum(...) != 0
    # question for you: is there ANY single-bit flip it misses? any two-bit flip?

TEST inet_checksum_odd_length:
    ASSERT inet_checksum(b"\x01") == inet_checksum(b"\x01\x00")

TEST inet_checksum_does_not_modify_input:
    buf = bytearray(b"\x01\x02\x03"); copy = bytes(buf)
    inet_checksum(buf)
    ASSERT bytes(buf) == copy and len(buf) == 3      # the old .append bug would fail this
```

## 4. Builders: one fully hand-built frame
Build **the smallest frame we ever send**, a Mold heartbeat (session `"TEST"`, seq 1, 0 messages). Write
the expected bytes field by field, from RFC 791 / RFC 768 / the Mold PDF:
```
TEST heartbeat_frame_bytes:
    expected = hx("""
        02 00 00 00 00 02        dst MAC
        02 00 00 00 00 01        src MAC
        08 00                    EtherType IPv4
        45                       version 4, IHL 5
        00                       TOS
        00 30                    total length = 20 + 8 + 20 = 48
        00 00                    identification
        40 00                    flags: DF, fragment offset 0
        40                       TTL 64
        11                       protocol 17 = UDP
        ?? ??                    header checksum   <- compute BY HAND (one's-complement sum of the
                                                      ten 16-bit words above, checksum field = 0)
        c0 a8 0a 01              src IP 192.168.10.1
        c0 a8 0a 02              dst IP 192.168.10.2
        13 88                    src port 5000
        17 70                    dst port 6000
        00 1c                    UDP length = 8 + 20 = 28
        00 00                    UDP checksum 0 = not used
        54 45 53 54 20 20 20 20 20 20     session "TEST" + 6 spaces
        00 00 00 00 00 00 00 01  seq 1
        00 00                    count 0 = heartbeat
    """)
    ASSERT build_frame(CFG, "TEST", 1, []) == expected
    ASSERT len(expected) == 62                          # 48 B payload >= 46: NO padding needed
    with_fcs = build_frame(CFG, "TEST", 1, [], with_fcs=True)
    ASSERT with_fcs[:62] == expected
    ASSERT with_fcs[62:] == zlib.crc32(expected).to_bytes(4, 'little')
```
Work the checksum out on paper before you run the test. If the test fails, find out whether the paper or
the code is wrong, and say which one it was.

```
TEST build_eth_pads_short_payload:                      # padding only happens for non-Mold payloads
    f = build_eth(CFG.dst_mac, CFG.src_mac, b"\xAB" * 10, with_fcs=False)
    ASSERT len(f) == 60
    ASSERT f[14:24] == b"\xAB" * 10 and f[24:] == bytes(36)     # zeros, not b"0"

TEST build_eth_no_padding_at_46:
    ASSERT len(build_eth(..., bytes(46), False)) == 60
    ASSERT len(build_eth(..., bytes(47), False)) == 61

TEST udp_length_field:
    FOR n IN (0, 1, 100): u = build_udp(1, 2, bytes(n)); ASSERT u[4:6] == (8 + n).to_bytes(2,'big')

TEST ipv4_header_checks_out:
    FOR n IN (0, 1, 1472): ip = build_ipv4(CFG.src_ip, CFG.dst_ip, bytes(n), ident=0x1234, ttl=1)
        ASSERT inet_checksum(ip[:20]) == 0
        ASSERT ip[2:4] == (20 + n).to_bytes(2, 'big') and ip[4:6] == b"\x12\x34" and ip[8] == 1
```

## 5. Round trip
```
TEST roundtrip (parametrize n_msgs IN (0, 1, 3, 60), with_fcs IN (False, True)):
    msgs = [encode(...) for n_msgs random valid messages]
    f = build_frame(CFG, "SESS", 12345, msgs, with_fcs=with_fcs)
    p = parse_frame(f, has_fcs=with_fcs)
    ASSERT [bytes(m) for m in p.msgs] == msgs
    ASSERT p.session == "SESS" and p.seq == 12345 and p.count == n_msgs
    ASSERT p.src_ip == CFG.src_ip and p.dst_port == 6000 and p.src_mac == CFG.src_mac

TEST parse_ignores_trailer_bytes:                       # what "cut at total_len" is for
    f = build_frame(CFG, "S", 1, msgs3) + bytes(10)    # NIC trailer / padding from another sender
    ASSERT parse_frame(f, False).msgs == msgs3
```

## 6. Negative tests (each must raise or skip, never return garbage)
```
helper good = bytearray(build_frame(CFG, "S", 1, msgs3, with_fcs=True))

TEST bad_fcs_data_bit:   flip 1 bit at byte 20         -> pytest.raises(BadFCS)
TEST bad_fcs_fcs_bit:    flip 1 bit in the last byte   -> pytest.raises(BadFCS)
TEST too_short:          parse_frame(b"\x00"*10, False) and (b"\x00"*3, True) -> ValueError
TEST not_ipv4:           EtherType = 0x86DD (IPv6)     -> isinstance(result, Skipped)
TEST not_udp:            protocol byte = 6 (TCP), then FIX the IPv4 checksum -> Skipped
                         # why fix it? otherwise you're testing the checksum check, not the protocol check
TEST bad_ip_checksum:    flip a bit in the TTL, leave the checksum   -> ValueError
TEST bad_version:        first byte 0x65, fix checksum               -> ValueError
TEST bad_ihl:            IHL 4 (first byte 0x44), fix checksum       -> ValueError
TEST total_len_too_big:  total_len = len(ip) + 1, fix checksum       -> ValueError
TEST fragmented:         set the MF flag (0x2000), fix checksum      -> ValueError
TEST udp_len_mismatch:   UDP length field += 1                       -> ValueError
TEST mold_truncated:     cut the last ITCH message short AND fix IPv4 total_len, UDP length, checksum
                         -> ValueError from mold.decode_packet

helper fix_ip_checksum(frame): zero bytes 24..25, recompute inet_checksum over frame[14:34], write back
helper (for has_fcs=True cases) recompute the FCS after editing, or test with has_fcs=False
```

## 7. pcap
```
TEST pcap_roundtrip(tmp_path):
    frames = [build_frame(CFG, "S", i, msgs3) for i in 1..5]
    ts = [0.0, 0.5, 1.000001, 2.25, 3.999999]
    write_pcap(tmp_path/"a.pcap", frames, ts)
    got = list(read_pcap(tmp_path/"a.pcap"))
    ASSERT [g[1] for g in got] == frames
    ASSERT all(abs(g[0] - t) < 1e-6 for g, t in zip(got, ts))

TEST pcap_global_header_bytes(tmp_path):                # hand-built, little-endian
    write_pcap(p, [], [])
    ASSERT p.read_bytes() == hx("d4 c3 b2 a1  02 00  04 00  00 00 00 00  00 00 00 00  ff ff 00 00  01 00 00 00")

TEST pcap_big_endian_and_ns(tmp_path):                  # files other tools write
    build by hand with struct: '>IHHiIII' magic 0xA1B23C4D, then one record '>IIII' (1, 500, len, len) + frame
    got = list(read_pcap(...)); ASSERT got == [(1 + 500e-9, frame)]  (approx on the float)

TEST pcap_rejects(tmp_path) parametrize:
    - first 4 bytes 0A 0D 0D 0A (pcapng)  -> ValueError
    - linktype 101 (raw IP)               -> ValueError
    - record header cut after 8 bytes     -> ValueError
    - record data shorter than incl_len   -> ValueError
    - empty file                          -> ValueError
    NOTE read_pcap is a generator: errors appear only when you iterate -> wrap list(read_pcap(p))
```

## 8. Address helpers
```
TEST mac_parse:  mac("02:00:00:00:00:01") == bytes([2,0,0,0,0,1]); "02-00-..." works too
                 mac("02:00") -> ValueError
TEST ip4_parse:  ip4("192.168.10.1") == bytes([192,168,10,1])
                 "256.0.0.1", "1.2.3", "a.b.c.d" -> ValueError
TEST endpoints_reject: Endpoints(dst_mac=bytes(5), ...) -> ValueError
```

---

## Questions to answer while writing them
1. Why does `parse_ignores_trailer_bytes` prove the parser uses IPv4 total length, and which line of
   `frames.py` would you break to watch it fail? (Break it, run, revert: that's the bug-injection check.)
2. In the negative tests you must "fix the checksum" after an edit. What would a test that forgot to do
   that actually be testing?
3. `inet_checksum` can miss some errors that CRC-32 catches. Name one 2-byte change it cannot detect.
4. Why is it fine for our UDP checksum to be 0, but not for the IPv4 header checksum?
