# Spec + pseudocode: `python/send_data.py` — feed sender (owner writes)

Architecture name: `tools/sender` (`docs/architecture.md` §4b). Milestone **M3** (hello-wire spike), and
it gets reused in **M7** (end-to-end). Builds on `itch/codec.py`, `net/mold.py`, `net/frames.py`,
`gen/stimulus.py`.

**Job:** take a stream of ITCH messages, pack them into MoldUDP64 packets the way an exchange would, and
either (a) write them to a pcap file, (b) send them as UDP to the board, or (c) send exact raw Ethernet
frames. Count everything, so the M3 check "frames received by the board == frames sent" has a trustworthy
number on the sender side.

Run (from `python/`):
```
python send_data.py pcap --gen 1000 --seed 1 -o build/feed.pcap
python send_data.py udp  --itch build/stim.itch --dst-ip 192.168.10.2 --dst-port 6000 --pps 1000
python send_data.py raw  --gen 1000 --iface "Ethernet" --dst-mac 02:00:00:00:00:02 ...
```

---

## File layout

| # | Section | Contents |
|---|---|---|
| 1 | Module docstring | What, the three modes, units |
| 2 | Imports | `argparse`, `socket`, `time`, `sys`, `collections.Counter` + project modules |
| 3 | Constants | sizes, defaults |
| 4 | `load_messages(args)` | source → list of ITCH message **bytes** |
| 5 | `pack(msgs, max_payload, max_count)` | messages → list of `(seq, [msg bytes])` packets |
| 6 | `Pacer` | hold a packets-per-second rate on Windows |
| 7 | `Stats` | counters + summary print |
| 8 | Senders | `send_pcap`, `send_udp`, `send_raw` |
| 9 | Fault injection | `--drop-every`, `--heartbeat-every`, `--end-session` |
| 10 | `main(argv)` | argparse, wire it together |

---

## 1. Module docstring
```
"""Feed sender: ITCH messages -> MoldUDP64 packets -> pcap file, UDP socket, or raw Ethernet.
Modes:
  pcap  write frames to a pcap (no network; open in Wireshark, feed testbenches)
  udp   OS socket: we send the Mold packet, Windows adds UDP/IPv4/Ethernet headers
  raw   our exact frames from net/frames.py via Npcap (needs `pip install scapy` + Npcap)
Mold sequence numbers count MESSAGES: next packet seq = seq + count.
"""
```

## 2. Imports
```
IMPORT argparse, socket, sys, time
FROM collections IMPORT Counter
FROM itch.codec IMPORT encode, iter_frames
FROM net IMPORT mold
FROM net.frames IMPORT Endpoints, build_frame, write_pcap, mac, ip4, ETH_MIN_PAYLOAD
FROM gen.stimulus IMPORT generate, directed
# scapy is imported INSIDE send_raw only, so pcap/udp modes work without it
```

## 3. Constants
```
MTU            = 1500                       # max IPv4 packet on standard Ethernet
IPV4_UDP_HDR   = 20 + 8
MAX_MOLD_BYTES = MTU - IPV4_UDP_HDR         # 1472: whole Mold packet incl. its 20 B header
WIRE_OVERHEAD  = 8 + 4 + 12                 # preamble+SFD, FCS, inter-frame gap (bytes on the wire,
                                            # not in our frame bytes) -> for line-rate math
DEFAULT_SESSION = "ORDERBOOK1"              # 10 chars max (Mold session is alpha 10)
DEFAULT_SRC_PORT, DEFAULT_DST_PORT = 5000, 6000
```

## 4. `load_messages(args) -> list[bytes]`
```
FUNCTION load_messages(args):
    IF args.itch:                                    # BinaryFILE: 2-byte length + message
        OPEN args.itch (gzip if it ends in .gz) as binary stream
        msgs = [bytes(m) FOR m IN iter_frames(stream)]
        IF args.limit: msgs = msgs[:args.limit]
    ELIF args.directed:
        msgs = [encode(m) FOR (m, ok) IN directed()]
    ELSE:                                            # --gen N (default 1000)
        msgs = [encode(m) FOR m IN generate(args.gen, seed=args.seed)]
    IF msgs is empty: RAISE SystemExit("no messages")
    RETURN msgs
```
Why bytes and not objects: the sender doesn't care about message meaning, and real files contain types
our codec doesn't decode (`S`, `R`, ...), which must still be sent.

## 5. `pack(msgs, max_payload=MAX_MOLD_BYTES, max_count=None, first_seq=1) -> list[(seq, [bytes])]`
Pure function. **This is the one to unit-test hardest.**
```
FUNCTION pack(msgs, max_payload, max_count, first_seq):
    packets = []
    seq = first_seq
    cur = []                                         # messages in the packet being filled
    size = mold.HEADER_LEN                           # 20

    FOR m IN msgs:
        block = 2 + len(m)                           # 2-byte length prefix + message
        IF mold.HEADER_LEN + block > max_payload:
            RAISE ValueError("single message does not fit in one packet")
        full_by_size  = size + block > max_payload
        full_by_count = max_count is not None AND len(cur) == max_count
        IF cur AND (full_by_size OR full_by_count):
            packets.append((seq, cur))
            seq += len(cur)                          # seq counts messages, not packets
            cur, size = [], mold.HEADER_LEN
        cur.append(m)
        size += block

    IF cur: packets.append((seq, cur))
    RETURN packets
```
Invariants (assert them in your test):
- concatenating all packet message lists gives back `msgs` exactly, in order
- `packets[i+1].seq == packets[i].seq + len(packets[i].msgs)`
- every encoded packet satisfies `len(mold.encode_packet(...)) <= max_payload`
- with `max_count=1`, there is one message per packet (useful for M3: one frame per message is easy to count)

## 6. `Pacer` — hold a rate on Windows
`time.sleep()` on Windows has a resolution of about 1–15 ms, so at 10 000 pps (100 µs per packet) sleeping
gives garbage. Use a **deadline** schedule and busy-wait for the last bit:
```
CLASS Pacer:
    INIT(pps):
        self.period_ns = 0 IF pps is None/0 ELSE round(1e9 / pps)
        self.next_ns = None

    METHOD wait():
        IF self.period_ns == 0: RETURN               # unpaced: as fast as possible
        now = time.perf_counter_ns()
        IF self.next_ns is None: self.next_ns = now
        remaining = self.next_ns - now
        IF remaining > 2_000_000:                    # > 2 ms: sleep most of it
            time.sleep((remaining - 1_000_000) / 1e9)
        WHILE time.perf_counter_ns() < self.next_ns: PASS     # spin the rest
        self.next_ns += self.period_ns               # schedule from the DEADLINE, not from now
                                                     # -> no drift accumulates
```
Question: why `next_ns += period` and not `next_ns = now + period`? What happens to the average rate
after one 20 ms OS hiccup in each case?

## 7. `Stats`
```
CLASS Stats:
    fields: packets, messages, frame_bytes, wire_bytes, dropped_on_purpose,
            heartbeats, types = Counter(), t_first_ns, t_last_ns

    METHOD record(frame_len, msgs, t_ns):
        packets += 1; messages += len(msgs)
        frame_bytes += frame_len
        wire_bytes  += max(frame_len, 60) + WIRE_OVERHEAD   # 60 = min frame w/o FCS
        FOR m IN msgs: types[chr(m[0])] += 1
        t_first_ns = t_first_ns OR t_ns; t_last_ns = t_ns

    METHOD summary() -> str:
        dur_s = (t_last_ns - t_first_ns) / 1e9   (guard: 0 if 1 packet)
        lines:
          packets, messages, msgs/packet avg
          per-type counts sorted by type char
          achieved pps, achieved Mbit/s on the wire = wire_bytes*8/dur_s/1e6
          % of 1 Gb/s line rate
          dropped_on_purpose, heartbeats
          last seq sent, next expected seq      <- the board's counters must match these
```
The frame length for `udp` mode is not known by the socket, so compute it: `14 + 20 + 8 + len(mold_bytes)`
(padded to 60).

## 8. Senders
All three share one loop. Only the "emit" step differs:
```
FUNCTION run(packets, emit, pacer, stats, args):
    FOR i, (seq, msgs) IN enumerate(packets):
        IF args.heartbeat_every AND i > 0 AND i % args.heartbeat_every == 0:
            pacer.wait(); emit(seq, []) ; stats.heartbeats += 1     # count=0, carries next seq
        IF args.drop_every AND (i + 1) % args.drop_every == 0:
            stats.dropped_on_purpose += 1
            CONTINUE                                  # seq still advances -> board must see a gap
        pacer.wait()
        t = time.perf_counter_ns()
        n_bytes = emit(seq, msgs)
        stats.record(n_bytes, msgs, t)
    IF args.end_session:
        next_seq = last seq + len(last msgs)
        REPEAT 3 times: emit_end(next_seq)            # count = 0xFFFF, no messages
```
Note: `mold.encode_packet` cannot express count 0xFFFF (it raises when `len(msgs) >= END_SESSION`). For
end-of-session, build the 20 header bytes yourself: `_alpha(session,10) + _u(seq,8) + _u(0xFFFF,2)`.
Better still, add an `encode_end_session(session, seq)` to `mold.py`.

### 8a. `send_pcap`
```
FUNCTION make_pcap_emitter(cfg, session, frames_out, ts_out):
    emit(seq, msgs):
        f = build_frame(cfg, session, seq, msgs, with_fcs=False)   # pcap linktype 1 = no FCS
        frames_out.append(f); ts_out.append(time.perf_counter_ns() / 1e9)
        RETURN len(f)
AFTER run: write_pcap(args.out, frames_out, ts_out - ts_out[0])
```
Self-check after writing (cheap, catches a whole class of bugs): read the file back with `read_pcap`,
`parse_frame` every frame, concatenate `msgs` and compare with the input list. Fail loudly on mismatch.

### 8b. `send_udp` — the M3 default
```
FUNCTION make_udp_emitter(args, session):
    sock = socket.socket(AF_INET, SOCK_DGRAM)
    sock.bind((args.src_ip OR "0.0.0.0", args.src_port))           # fixed src port: board can filter/echo
    sock.setsockopt(SOL_SOCKET, SO_SNDBUF, 4 MiB)
    emit(seq, msgs):
        payload = mold.encode_packet(session, seq, msgs)
        sent = sock.sendto(payload, (args.dst_ip, args.dst_port))
        IF sent != len(payload): RAISE OSError("short send")
        RETURN max(14 + 20 + 8 + len(payload), 60)
```
**The ARP problem.** Windows will not send a UDP packet until it knows the board's MAC, and in M3 step 1 the
board can't answer ARP. Add a static neighbour entry once (admin PowerShell):
```
netsh interface ipv4 add neighbors "Ethernet" 192.168.10.2 02-00-00-00-00-02
```
Put this in the `--help` epilog. Windows also fills in a real UDP checksum (non-zero). That is fine, and
your RX path may ignore it, but write down that you ignore it.

### 8c. `send_raw` — exact bytes (optional, needs Npcap + scapy)
```
FUNCTION make_raw_emitter(args, cfg, session):
    TRY: FROM scapy.all IMPORT conf
    EXCEPT ImportError: RAISE SystemExit("raw mode needs: pip install scapy, and Npcap installed")
    s = conf.L2socket(iface=args.iface)              # open ONCE; sendp() per packet is ~100x slower
    emit(seq, msgs):
        f = build_frame(cfg, session, seq, msgs, with_fcs=False)   # the NIC appends the FCS
        s.send(f)
        RETURN len(f)
```
Why it is worth having: only raw mode can send frames that the OS would never send, such as a wrong dst MAC,
a wrong EtherType, a bad IPv4 checksum, or a wrong UDP port. Those are exactly the cases `eth_udp_rx` must
drop and count. Limit: a normal NIC always computes the FCS, so **bad-FCS frames cannot be sent this way**.
Those get tested in simulation from the pcap instead.

## 9. Fault injection flags (for M4/M7 `moldudp64_rx` tests on hardware)
| Flag | Effect | Board must show |
|---|---|---|
| `--drop-every N` | skip every Nth packet, seq still advances | gap counter += number of messages skipped |
| `--heartbeat-every N` | extra count=0 packet before every Nth packet | no book change, seq check still OK |
| `--end-session` | 3× count=0xFFFF at the end | session-ended flag |
| `--max-count K` | at most K messages per packet | same book, more frames |

## 10. `main(argv=None)`
```
FUNCTION main(argv):
    ap = ArgumentParser(epilog=<ARP note from 8b>)
    sub = ap.add_subparsers(dest="mode", required=True)
    common to all modes:
        source (mutually exclusive): --itch FILE | --gen N (default 1000) | --directed
        --seed (1), --limit, --session (DEFAULT_SESSION), --first-seq (1)
        --max-count, --max-payload (MAX_MOLD_BYTES)
        --pps (0 = unpaced), --drop-every, --heartbeat-every, --end-session
        --src-mac, --dst-mac, --src-ip, --dst-ip, --src-port, --dst-port   (parsed with mac()/ip4())
    pcap: -o/--out (required)
    udp:  --dst-ip required
    raw:  --iface required

    args = ap.parse_args(argv)
    validate: len(session) <= 10; max_payload <= MAX_MOLD_BYTES; pps >= 0
    msgs    = load_messages(args)
    packets = pack(msgs, args.max_payload, args.max_count, args.first_seq)
    cfg     = Endpoints(...)                          # from args, with defaults
    emit    = make_<mode>_emitter(...)
    stats   = Stats(); pacer = Pacer(args.pps)
    run(packets, emit, pacer, stats, args)
    finish mode (write pcap + self-check / close socket)
    PRINT stats.summary()
    RETURN 0

IF __name__ == "__main__": sys.exit(main())
```

---

## Tests to write (`python/tests/test_send_data.py`)
1. `pack`: all four invariants from §5 on `generate(500)`, with `max_count` None/1/7 and a small `max_payload` (e.g. 100).
2. `pack` edge cases: empty list → `[]` (or decide it raises, and test that); one message of exactly
   the maximum size fits, one byte more raises; the `first_seq` offset is respected.
3. pcap mode end-to-end (no network): run `main(["pcap", "--gen", "200", "-o", tmp])`, then read it back
   and check that the messages are identical and that the frame count == the number of packets.
4. `--drop-every 3` in pcap mode: seq values in the file show gaps of exactly the dropped packets'
   message counts.
5. `Pacer` (loose, timing-dependent: mark it slow or skip it in CI): 200 waits at 1000 pps take
   0.19–0.25 s.

## Questions to answer first
1. MoldUDP64 seq numbers count messages. If the sender drops packet `k` with 5 messages, what seq does the
   board see next, and how does `moldudp64_rx` compute "5 lost"?
2. At 1 Gb/s, how many 23-byte `X` messages per second fit if each one goes in its own frame, and how many
   if 60 fit in one frame? (Use `WIRE_OVERHEAD`.) Which number is the engine budget in `architecture.md` §3?
3. Python on Windows probably can't reach line rate. How would you **measure** what rate it actually
   reaches, and why must the M3 "frames received == frames sent" check not depend on the rate?
4. Why does pcap mode write frames **without** FCS, and where would a bad-FCS test frame come from instead?
