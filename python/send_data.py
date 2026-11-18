"""Feed sender: ITCH messages -> MoldUDP64 packets -> pcap file, UDP socket, or raw Ethernet.

Modes:
  pcap  write frames to a pcap (no network; open in Wireshark, feed testbenches)
  udp   OS socket: we send the Mold packet, Windows adds UDP/IPv4/Ethernet headers
  raw   our exact frames from net/frames.py via Npcap (needs `pip install scapy` + Npcap)

Mold sequence numbers count MESSAGES: next packet seq = seq + count.
Spec: docs/specs/sender.md. Run from python/:
  python send_data.py pcap --gen 1000 --seed 1 -o ../build/feed.pcap
  python send_data.py udp  --itch ../build/stim.itch --dst-ip 192.168.10.2 --pps 1000
"""
import argparse
import gzip
import socket
import sys
import time
from collections import Counter

from gen.stimulus import generate, directed
from itch.codec import encode, iter_frames, _u, _alpha
from net import mold
from net.frames import (Endpoints, build_eth, build_frame, build_ipv4, build_udp, ip4, mac,
                        parse_frame, read_pcap, write_pcap)

# ---- constants ------------------------------------------------------------------
MTU = 1500                                  # max IPv4 packet on standard Ethernet
IPV4_UDP_HDR = 20 + 8
MAX_MOLD_BYTES = MTU - IPV4_UDP_HDR         # 1472: whole Mold packet incl. its 20 B header
ETH_HDR = 14
MIN_FRAME_NO_FCS = 60
WIRE_OVERHEAD = 8 + 4 + 12                  # preamble+SFD, FCS, inter-frame gap (line-rate math)
LINE_RATE_BPS = 1_000_000_000

DEFAULT_SESSION = "ORDERBOOK1"              # Mold session is alpha 10
DEFAULT_SRC_MAC, DEFAULT_DST_MAC = "02:00:00:00:00:01", "02:00:00:00:00:02"   # PC, board (eth_udp_rx MY_MAC)
DEFAULT_SRC_IP, DEFAULT_DST_IP = "192.168.10.1", "192.168.10.2"               # PC, board (eth_udp_rx MY_IP)
DEFAULT_SRC_PORT, DEFAULT_DST_PORT = 5000, 6000                               # dst = eth_udp_rx MY_PORT

ARP_NOTE = """\
udp mode and ARP: Windows sends nothing until it knows the board's MAC, and the board does not
answer ARP. Add a static entry once (admin PowerShell, use your adapter name):
  netsh interface ipv4 add neighbors "Ethernet" 192.168.10.2 02-00-00-00-00-02
Windows fills in a real (non-zero) UDP checksum; the RX path ignores it."""


# ---- message source ---------------------------------------------------------------
def load_messages(args):
    """Source -> list of ITCH message bytes (kept as bytes: real files contain types the codec
    does not decode, and those must still be sent)."""
    if args.itch:
        opener = gzip.open if args.itch.endswith(".gz") else open
        with opener(args.itch, "rb") as f:
            msgs = [bytes(m) for m in iter_frames(f)]
        if args.limit:
            msgs = msgs[:args.limit]
    elif args.directed:
        msgs = [encode(m) for m, _ok in directed()]
    else:
        msgs = [encode(m) for m in generate(args.gen, seed=args.seed)]
    if not msgs:
        raise SystemExit("no messages")
    return msgs


# ---- packing ----------------------------------------------------------------------
def pack(msgs, max_payload=MAX_MOLD_BYTES, max_count=None, first_seq=1):
    """Messages -> list of (seq, [msg bytes]); each packet's Mold encoding is <= max_payload bytes."""
    if max_count is not None and max_count < 1:
        raise ValueError("max_count must be >= 1")
    if max_count is not None and max_count >= mold.END_SESSION:
        raise ValueError("max_count must be < 0xFFFF (that count means end of session)")
    packets = []
    seq = first_seq
    cur, size = [], mold.HEADER_LEN
    for m in msgs:
        block = 2 + len(m)                                  # 2-byte length prefix + message
        if mold.HEADER_LEN + block > max_payload:
            raise ValueError("single message of %d bytes does not fit in one packet" % len(m))
        full_by_size = size + block > max_payload
        full_by_count = max_count is not None and len(cur) == max_count
        if cur and (full_by_size or full_by_count):
            packets.append((seq, cur))
            seq += len(cur)                                 # seq counts messages, not packets
            cur, size = [], mold.HEADER_LEN
        cur.append(m)
        size += block
    if cur:
        packets.append((seq, cur))
    return packets


def encode_end_session(session, seq):
    """Mold end-of-session packet: count = 0xFFFF, no messages (encode_packet cannot express it)."""
    return _alpha(session, 10) + _u(seq, 8) + _u(mold.END_SESSION, 2)


def frame_len_for(mold_bytes):
    """Ethernet frame length (no FCS) that carries this Mold packet, padded to the 60-byte minimum."""
    return max(ETH_HDR + IPV4_UDP_HDR + len(mold_bytes), MIN_FRAME_NO_FCS)


# ---- pacing -------------------------------------------------------------------------
class Pacer:
    """Hold a packets-per-second rate on Windows: time.sleep has ~1-15 ms resolution, so sleep most
    of the wait and spin the rest. Deadlines advance from the previous DEADLINE, not from 'now', so one
    OS hiccup is caught up afterwards instead of lowering the average rate forever."""

    def __init__(self, pps):
        self.period_ns = round(1e9 / pps) if pps else 0
        self.next_ns = None

    def wait(self):
        if self.period_ns == 0:
            return
        now = time.perf_counter_ns()
        if self.next_ns is None:
            self.next_ns = now
        remaining = self.next_ns - now
        if remaining > 2_000_000:
            time.sleep((remaining - 1_000_000) / 1e9)
        while time.perf_counter_ns() < self.next_ns:
            pass
        self.next_ns += self.period_ns


# ---- statistics ---------------------------------------------------------------------
class Stats:
    def __init__(self):
        self.packets = self.messages = self.frame_bytes = self.wire_bytes = 0
        self.dropped_on_purpose = self.dropped_msgs = self.heartbeats = self.end_sessions = 0
        self.types = Counter()
        self.t_first_ns = self.t_last_ns = None
        self.last_seq = None
        self.next_seq = None

    def record(self, frame_len, seq, msgs, t_ns):
        self.packets += 1
        self.messages += len(msgs)
        self.frame_bytes += frame_len
        self.wire_bytes += max(frame_len, MIN_FRAME_NO_FCS) + WIRE_OVERHEAD
        for m in msgs:
            self.types[chr(m[0])] += 1
        if self.t_first_ns is None:
            self.t_first_ns = t_ns
        self.t_last_ns = t_ns
        self.last_seq = seq
        self.next_seq = seq + len(msgs)

    def summary(self):
        dur_s = (self.t_last_ns - self.t_first_ns) / 1e9 if self.packets > 1 else 0.0
        lines = [
            "packets sent      %d" % self.packets,
            "messages sent     %d  (%.2f per packet)" % (self.messages, self.messages / max(self.packets, 1)),
            "types             " + " ".join("%s=%d" % (t, n) for t, n in sorted(self.types.items())),
        ]
        if dur_s > 0:
            mbps = self.wire_bytes * 8 / dur_s / 1e6
            lines += ["rate              %.0f pps, %.2f Mbit/s on the wire (%.3f %% of 1 Gb/s)"
                      % ((self.packets - 1) / dur_s, mbps, 100 * mbps * 1e6 / LINE_RATE_BPS)]
        lines += [
            "dropped on purpose %d packets, %d messages" % (self.dropped_on_purpose, self.dropped_msgs),
            "heartbeats        %d" % self.heartbeats,
            "end-of-session    %d" % self.end_sessions,
            "last seq sent     %s" % self.last_seq,
            "next expected seq %s   <- the board's expected_seq must match" % self.next_seq,
        ]
        return "\n".join(lines)


# ---- emitters: (seq, msgs) -> frame length; raw(bytes) sends a prebuilt Mold packet --------
class PcapEmitter:
    def __init__(self, cfg, session, path):
        self.cfg, self.session, self.path = cfg, session, path
        self.frames, self.ts = [], []

    def _add(self, frame):
        self.frames.append(frame)
        self.ts.append(time.perf_counter_ns() / 1e9)
        return len(frame)

    def emit(self, seq, msgs):
        return self._add(build_frame(self.cfg, self.session, seq, msgs, with_fcs=False))

    def emit_mold(self, mold_bytes):
        c = self.cfg
        return self._add(build_eth(c.dst_mac, c.src_mac,
                                   build_ipv4(c.src_ip, c.dst_ip, build_udp(c.src_port, c.dst_port, mold_bytes)),
                                   False))

    def close(self):
        t0 = self.ts[0] if self.ts else 0.0
        write_pcap(self.path, self.frames, [t - t0 for t in self.ts])


class UdpEmitter:
    def __init__(self, args, session):
        self.session = session
        self.dst = (args.dst_ip, args.dst_port)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 << 20)
        self.sock.bind((args.src_ip if args.bind_src_ip else "0.0.0.0", args.src_port))

    def emit_mold(self, payload):
        sent = self.sock.sendto(payload, self.dst)
        if sent != len(payload):
            raise OSError("short send: %d of %d bytes" % (sent, len(payload)))
        return frame_len_for(payload)

    def emit(self, seq, msgs):
        return self.emit_mold(mold.encode_packet(self.session, seq, msgs))

    def close(self):
        self.sock.close()


class RawEmitter(PcapEmitter):
    """Exact frames via Npcap; the NIC appends the FCS, so bad-FCS frames cannot be sent this way."""

    def __init__(self, cfg, session, iface):
        super().__init__(cfg, session, None)
        try:
            from scapy.all import conf
        except ImportError:
            raise SystemExit("raw mode needs: pip install scapy, and Npcap installed")
        self.sock = conf.L2socket(iface=iface)          # open once; sendp() per packet is ~100x slower

    def _add(self, frame):
        self.sock.send(frame)
        return len(frame)

    def close(self):
        self.sock.close()


# ---- the send loop -------------------------------------------------------------------
def run(packets, em, session, pacer, stats, args):
    for i, (seq, msgs) in enumerate(packets):
        if args.heartbeat_every and i > 0 and i % args.heartbeat_every == 0:
            pacer.wait()
            em.emit(seq, [])                            # count = 0, carries the next seq
            stats.heartbeats += 1
        if args.drop_every and (i + 1) % args.drop_every == 0:
            stats.dropped_on_purpose += 1               # seq still advances -> the board must see a gap
            stats.dropped_msgs += len(msgs)
            stats.next_seq = seq + len(msgs)
            continue
        pacer.wait()
        t = time.perf_counter_ns()
        n = em.emit(seq, msgs)
        stats.record(n, seq, msgs, t)
    if args.end_session and packets:
        last_seq, last_msgs = packets[-1]
        end = encode_end_session(session, last_seq + len(last_msgs))
        for _ in range(3):
            pacer.wait()
            em.emit_mold(end)
            stats.end_sessions += 1


def self_check_pcap(path, msgs, args):
    """Read the pcap back and compare the messages with the input (minus the deliberately dropped ones)."""
    got, seqs = [], []
    for _ts, f in read_pcap(path):
        fr = parse_frame(f, has_fcs=False)
        if fr.count in (0, mold.END_SESSION):
            continue
        seqs.append((fr.seq, fr.count))
        got.extend(bytes(m) for m in fr.msgs)
    if args.drop_every:
        return seqs                                     # gaps are intended; the test checks them
    if got != msgs:
        raise SystemExit("pcap self-check FAILED: %d messages written, %d read back or content differs"
                         % (len(msgs), len(got)))
    return seqs


# ---- CLI -----------------------------------------------------------------------------
def build_parser():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0], epilog=ARP_NOTE,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="mode", required=True)

    def common(p):
        src = p.add_mutually_exclusive_group()
        src.add_argument("--itch", help="BinaryFILE (2-byte length + message), .gz ok")
        src.add_argument("--gen", type=int, default=1000, help="N random valid messages (default 1000)")
        src.add_argument("--directed", action="store_true", help="hand-built corner cases (gen/stimulus.directed)")
        p.add_argument("--seed", type=int, default=1)
        p.add_argument("--limit", type=int)
        p.add_argument("--session", default=DEFAULT_SESSION)
        p.add_argument("--first-seq", type=int, default=1)
        p.add_argument("--max-count", type=int, help="max messages per packet (1 = one frame per message)")
        p.add_argument("--max-payload", type=int, default=MAX_MOLD_BYTES)
        p.add_argument("--pps", type=float, default=0, help="packets per second, 0 = unpaced")
        p.add_argument("--drop-every", type=int, help="skip every Nth packet (seq still advances)")
        p.add_argument("--heartbeat-every", type=int, help="count=0 packet before every Nth packet")
        p.add_argument("--end-session", action="store_true", help="3 x count=0xFFFF at the end")
        p.add_argument("--src-mac", default=DEFAULT_SRC_MAC)
        p.add_argument("--dst-mac", default=DEFAULT_DST_MAC)
        p.add_argument("--src-ip", default=DEFAULT_SRC_IP)
        p.add_argument("--dst-ip", default=DEFAULT_DST_IP)
        p.add_argument("--src-port", type=int, default=DEFAULT_SRC_PORT)
        p.add_argument("--dst-port", type=int, default=DEFAULT_DST_PORT)

    p = sub.add_parser("pcap", help="write a pcap file")
    common(p)
    p.add_argument("-o", "--out", required=True)
    p = sub.add_parser("udp", help="send via the OS UDP socket")
    common(p)
    p.add_argument("--bind-src-ip", action="store_true", help="bind to --src-ip instead of 0.0.0.0")
    p = sub.add_parser("raw", help="send exact frames via Npcap/scapy")
    common(p)
    p.add_argument("--iface", required=True)
    return ap


def main(argv=None):
    args = build_parser().parse_args(argv)
    if len(args.session) > 10:
        raise SystemExit("--session: at most 10 characters")
    if not 0 < args.max_payload <= MAX_MOLD_BYTES:
        raise SystemExit("--max-payload must be 1..%d" % MAX_MOLD_BYTES)
    if args.pps < 0:
        raise SystemExit("--pps must be >= 0")

    msgs = load_messages(args)
    packets = pack(msgs, args.max_payload, args.max_count, args.first_seq)
    cfg = Endpoints(dst_mac=mac(args.dst_mac), src_mac=mac(args.src_mac),
                    src_ip=ip4(args.src_ip), dst_ip=ip4(args.dst_ip),
                    src_port=args.src_port, dst_port=args.dst_port)
    if args.mode == "pcap":
        em = PcapEmitter(cfg, args.session, args.out)
    elif args.mode == "udp":
        em = UdpEmitter(args, args.session)
    else:
        em = RawEmitter(cfg, args.session, args.iface)

    stats = Stats()
    try:
        run(packets, em, args.session, Pacer(args.pps), stats, args)
    finally:
        em.close()
    if args.mode == "pcap":
        self_check_pcap(args.out, msgs, args)
    print(stats.summary())
    return 0


if __name__ == "__main__":
    sys.exit(main())
