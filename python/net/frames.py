"""Ethernet II / IPv4 / UDP framing around MoldUDP64 packets, plus CRC32 and classic pcap I/O.

Build:  ITCH msgs -> mold.encode_packet -> build_udp -> build_ipv4 -> build_eth  (top-down)
Parse:  frame bytes -> check FCS -> Eth -> IPv4 -> UDP -> mold.decode_packet       (bottom-up)

Addresses are raw bytes (MAC = 6 bytes, IPv4 = 4 bytes); ports are ints. All header ints big-endian.
Malformed input -> ValueError. A well-formed frame that is simply not ours (not IPv4, not UDP) -> Skipped.
"""
import struct

from net import mold
from itch.codec import _get_u

ETHERTYPE_IPV4 = 0x0800
IPPROTO_UDP = 17
ETH_HDR_LEN = 14
IPV4_HDR_LEN = 20
UDP_HDR_LEN = 8
ETH_MIN_PAYLOAD = 46
FCS_LEN = 4

IP_FLAG_DF = 0x4000           # don't fragment
IP_FLAG_MF = 0x2000           # more fragments
IP_FRAG_OFFSET = 0x1FFF

PCAP_MAGIC_US = 0xA1B2C3D4    # timestamps in microseconds
PCAP_MAGIC_NS = 0xA1B23C4D    # timestamps in nanoseconds
LINKTYPE_ETHERNET = 1


class BadFCS(ValueError):
    pass


class Skipped:
    """Frame was well formed but is not an IPv4/UDP frame for us."""
    def __init__(self, reason):
        self.reason = reason

    def __repr__(self):
        return f"Skipped({self.reason!r})"


class Endpoints:
    """Who sends to whom. Used by build_frame."""
    def __init__(self, *, dst_mac, src_mac, src_ip, dst_ip, src_port, dst_port):
        self.dst_mac = _check_len(dst_mac, 6, "MAC")
        self.src_mac = _check_len(src_mac, 6, "MAC")
        self.src_ip = _check_len(src_ip, 4, "IPv4 address")
        self.dst_ip = _check_len(dst_ip, 4, "IPv4 address")
        self.src_port = src_port
        self.dst_port = dst_port


class Frame:
    """Result of parse_frame."""
    def __init__(self, *, dst_mac, src_mac, src_ip, dst_ip, ttl, ident,
                 src_port, dst_port, session, seq, count, msgs):
        self.dst_mac = dst_mac
        self.src_mac = src_mac
        self.src_ip = src_ip
        self.dst_ip = dst_ip
        self.ttl = ttl
        self.ident = ident
        self.src_port = src_port
        self.dst_port = dst_port
        self.session = session
        self.seq = seq
        self.count = count
        self.msgs = msgs

    def __eq__(self, other):
        return type(self) is type(other) and self.__dict__ == other.__dict__

    def __repr__(self):
        return f"Frame({self.__dict__})"


def _check_len(b, n, what):
    b = bytes(b)
    if len(b) != n:
        raise ValueError(f"{what} must be {n} bytes, got {len(b)}")
    return b


def u16(v):
    return v.to_bytes(2, 'big')


def mac(text):
    """'02:00:00:00:00:01' -> 6 bytes."""
    return _check_len(bytes.fromhex(text.replace(':', '').replace('-', '')), 6, "MAC")


def ip4(text):
    """'192.168.1.50' -> 4 bytes."""
    parts = [int(p) for p in text.split('.')]
    if len(parts) != 4 or any(p < 0 or p > 255 for p in parts):
        raise ValueError(f"bad IPv4 address {text!r}")
    return bytes(parts)


def crc32_eth(data):
    crc = 0xFFFFFFFF
    for b in data:
        crc = crc ^ b
        for i in range(0, 8):
            if crc & 1:
                crc = (crc >> 1) ^ 0xEDB88320
            else:
                crc = crc >> 1
    return crc ^ 0xFFFFFFFF

def inet_checksum(data):
    data = bytes(data)
    if len(data) % 2 == 1:
        data += b'\x00'
    s = 0
    for i in range(0, len(data), 2):
        s += (data[i] << 8) | data[i + 1]

    while s> 0xFFFF:
        s = ( s & 0xFFFF) + (s>> 16)
    return (~s) & 0xFFFF

def build_udp(src_port, dst_port, payload):
    length = UDP_HDR_LEN + len(payload)
    checksum = 0
    return u16(src_port) + u16(dst_port) + u16(length) + u16(checksum) + payload

def build_ipv4(src_ip, dst_ip, payload, ident=0, ttl=64):
    total_len = IPV4_HDR_LEN + len(payload)
    hdr = bytearray(bytes([0x45, 0x00]) + u16(total_len) + u16(ident) + u16(IP_FLAG_DF)
                    + bytes([ttl, IPPROTO_UDP]) + u16(0) + src_ip + dst_ip)

    hdr[10:12] = u16(inet_checksum(hdr))

    return bytes(hdr) + payload


def build_eth(dst_mac, src_mac, payload, with_fcs):
    if len(payload) < ETH_MIN_PAYLOAD:
            payload += bytes(ETH_MIN_PAYLOAD - len(payload))
    frame = dst_mac + src_mac + u16(ETHERTYPE_IPV4) + payload
    if with_fcs:
        frame += crc32_eth(frame).to_bytes(4, 'little')
    return frame


def build_frame(cfg, mold_session, mold_seq, itch_msgs, with_fcs=False, ident=0):
    packet = mold.encode_packet(mold_session, mold_seq, itch_msgs)
    return build_eth(cfg.dst_mac, cfg.src_mac,
                     build_ipv4(cfg.src_ip, cfg.dst_ip,
                                build_udp(cfg.src_port, cfg.dst_port, packet), ident=ident),
                     with_fcs)


def parse_frame(buf, has_fcs):
    buf = bytes(buf)
    if has_fcs:
        if len(buf) < ETH_HDR_LEN + FCS_LEN:
            raise ValueError("frame too short for FCS")
        fcs = int.from_bytes(buf[-4:], 'little')
        if crc32_eth(buf[:-4]) != fcs:
            raise BadFCS("FCS mismatch")
        buf = buf[:-4]

    if len(buf) < ETH_HDR_LEN:
        raise ValueError("short Ethernet header")

    dst_mac, src_mac = buf[0:6], buf[6:12]
    ethertype = _get_u(buf, 12, 2)
    if ethertype != ETHERTYPE_IPV4:
        return Skipped("ethertype")
    ip = buf[14:]

    if len(ip) < IPV4_HDR_LEN:
        raise ValueError("short IPv4 header")
    version, ihl = ip[0] >> 4, ip[0] & 0x0F
    if version != 4:
        raise ValueError("not IPv4")
    if ihl < 5 or ihl * 4 > len(ip):
        raise ValueError("bad IHL")
    if inet_checksum(ip[:ihl * 4]) != 0:
        raise ValueError("bad IPv4 header checksum")
    total_len = _get_u(ip, 2, 2)
    if total_len < ihl * 4 or total_len > len(ip):
        raise ValueError("bad IPv4 total length")
    flags_frag = _get_u(ip, 6, 2)
    if flags_frag & (IP_FLAG_MF | IP_FRAG_OFFSET):
        raise ValueError("fragmented IPv4 packet not supported")
    if ip[9] != IPPROTO_UDP:
        return Skipped("protocol")

    ip_payload = ip[ihl * 4 : total_len]          # total_len, NOT len(buf): drops Ethernet padding
    udp = ip_payload
    if len(udp) < UDP_HDR_LEN:
        raise ValueError("short UDP header")
    udp_len = _get_u(udp, 4, 2)
    if udp_len != len(ip_payload):
        raise ValueError("UDP length does not match IPv4 payload")
    mold_bytes = udp[8 : udp_len]

    session, seq, count, msgs = mold.decode_packet(mold_bytes)
    return Frame(dst_mac=dst_mac, src_mac=src_mac,
                 src_ip=ip[12:16], dst_ip=ip[16:20], ttl=ip[8], ident=_get_u(ip, 4, 2),
                 src_port=_get_u(udp, 0, 2), dst_port=_get_u(udp, 2, 2),
                 session=session, seq=seq, count=count, msgs=msgs)

def write_pcap(path, frames, timestamps=None):
    """frames: list of Ethernet frames WITHOUT FCS. timestamps: seconds (float), default 1 us apart."""
    if timestamps is None:
        timestamps = [i * 1e-6 for i in range(len(frames))]
    if len(timestamps) != len(frames):
        raise ValueError("one timestamp per frame")
    with open(path, 'wb') as f:
        # little-endian global header: magic, v2.4, thiszone, sigfigs, snaplen, linktype
        f.write(struct.pack('<IHHiIII', PCAP_MAGIC_US, 2, 4, 0, 0, 65535, LINKTYPE_ETHERNET))
        for frame, ts in zip(frames, timestamps):
            sec = int(ts)
            usec = round((ts - sec) * 1_000_000)
            if usec == 1_000_000:
                sec, usec = sec + 1, 0
            f.write(struct.pack('<IIII', sec, usec, len(frame), len(frame)))
            f.write(frame)


def read_pcap(path):
    """Generator of (timestamp_seconds, frame_bytes)."""
    with open(path, 'rb') as f:
        ghdr = f.read(24)
        if len(ghdr) < 24:
            raise ValueError("short pcap global header")
        for endian in ('<', '>'):
            magic = struct.unpack(endian + 'I', ghdr[:4])[0]
            if magic in (PCAP_MAGIC_US, PCAP_MAGIC_NS):
                break
        else:
            raise ValueError("not a classic pcap file (pcapng is not supported)")
        frac = 1e-9 if magic == PCAP_MAGIC_NS else 1e-6
        linktype = struct.unpack(endian + 'I', ghdr[20:24])[0]
        if linktype != LINKTYPE_ETHERNET:
            raise ValueError(f"linktype {linktype} is not Ethernet")

        while True:
            rhdr = f.read(16)
            if not rhdr:
                return                                  # clean EOF
            if len(rhdr) < 16:
                raise ValueError("truncated pcap record header")
            sec, sub, incl_len, orig_len = struct.unpack(endian + 'IIII', rhdr)
            data = f.read(incl_len)
            if len(data) < incl_len:
                raise ValueError("truncated pcap record")
            yield (sec + sub * frac, data)
