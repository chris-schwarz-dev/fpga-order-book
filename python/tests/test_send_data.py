import time

import pytest

import send_data as sd
from gen.stimulus import generate
from itch.codec import encode
from net import mold
from net.frames import parse_frame, read_pcap


def _msgs(n=500, seed=1):
    return [encode(m) for m in generate(n, seed=seed)]


def _check_invariants(msgs, packets, max_payload, first_seq=1):
    assert [m for _, ms in packets for m in ms] == msgs                      # all messages, in order
    assert packets[0][0] == first_seq
    for (s0, m0), (s1, _) in zip(packets, packets[1:]):
        assert s1 == s0 + len(m0)                                            # seq counts messages
    for seq, ms in packets:
        assert len(mold.encode_packet("S", seq, ms)) <= max_payload


@pytest.mark.parametrize("max_count", [None, 1, 7])
@pytest.mark.parametrize("max_payload", [sd.MAX_MOLD_BYTES, 100])
def test_pack_invariants(max_count, max_payload):
    msgs = _msgs()
    packets = sd.pack(msgs, max_payload, max_count)
    _check_invariants(msgs, packets, max_payload)
    if max_count:
        assert all(len(ms) <= max_count for _, ms in packets)
    if max_count == 1:
        assert len(packets) == len(msgs)


def test_pack_fills_packets():
    # a packet is closed only when the next message would not fit
    msgs = _msgs()
    packets = sd.pack(msgs, 200)
    for (seq, ms), (_, nxt) in zip(packets, packets[1:]):
        size = len(mold.encode_packet("S", seq, ms))
        assert size + 2 + len(nxt[0]) > 200


def test_pack_edges():
    assert sd.pack([]) == []
    m = b"X" * 30
    exact = mold.HEADER_LEN + 2 + len(m)
    assert sd.pack([m], exact) == [(1, [m])]
    with pytest.raises(ValueError):
        sd.pack([m], exact - 1)
    assert sd.pack([m, m], first_seq=1000) == [(1000, [m, m])]
    with pytest.raises(ValueError):
        sd.pack([m], max_count=0)


def test_end_session_header():
    b = sd.encode_end_session("ORDERBOOK1", 42)
    assert len(b) == mold.HEADER_LEN
    assert mold.decode_packet(b) == ("ORDERBOOK1", 42, mold.END_SESSION, [])


def _read(path):
    return [parse_frame(f, has_fcs=False) for _, f in read_pcap(path)]


def test_pcap_end_to_end(tmp_path, capsys):
    out = tmp_path / "feed.pcap"
    assert sd.main(["pcap", "--gen", "200", "-o", str(out)]) == 0
    frames = _read(out)
    msgs = _msgs(200)
    assert [bytes(m) for f in frames for m in f.msgs] == msgs
    assert len(frames) == len(sd.pack(msgs))
    assert frames[0].dst_port == sd.DEFAULT_DST_PORT
    assert "next expected seq 201" in capsys.readouterr().out


def test_pcap_one_message_per_frame(tmp_path):
    out = tmp_path / "f.pcap"
    sd.main(["pcap", "--directed", "--max-count", "1", "-o", str(out)])
    frames = _read(out)
    assert [f.seq for f in frames] == list(range(1, len(frames) + 1))


def test_drop_every_leaves_seq_gaps(tmp_path):
    out = tmp_path / "d.pcap"
    sd.main(["pcap", "--gen", "300", "--max-count", "5", "--drop-every", "3", "-o", str(out)])
    packets = sd.pack(_msgs(300), max_count=5)
    kept = [p for i, p in enumerate(packets) if (i + 1) % 3 != 0]
    frames = _read(out)
    assert [(f.seq, f.count) for f in frames] == [(s, len(m)) for s, m in kept]
    gaps = [b.seq - (a.seq + a.count) for a, b in zip(frames, frames[1:])]
    assert set(gaps) <= {0, 5}                      # a gap is exactly one dropped packet's messages
    assert gaps.count(5) == len(packets) // 3 - (len(packets) % 3 == 0)


def test_heartbeat_and_end_session(tmp_path):
    out = tmp_path / "h.pcap"
    sd.main(["pcap", "--gen", "50", "--max-count", "5", "--heartbeat-every", "4", "--end-session",
             "-o", str(out)])
    frames = _read(out)
    hb = [f for f in frames if f.count == 0]
    eos = [f for f in frames if f.count == mold.END_SESSION]
    assert len(hb) == (10 - 1) // 4                 # 10 packets, heartbeats before packet 4 and 8
    for h in hb:                                    # a heartbeat carries the seq of the next packet
        nxt = frames[frames.index(h) + 1]
        assert h.seq == nxt.seq
    assert len(eos) == 3 and all(e.seq == 51 for e in eos)


def test_pacer_rate():
    p = sd.Pacer(1000)
    t0 = time.perf_counter()
    for _ in range(200):
        p.wait()
    assert 0.19 <= time.perf_counter() - t0 <= 0.25
