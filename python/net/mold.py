from itch.codec import _u, _alpha, _get_u, _get_alpha, frame


HEADER_LEN = 20
HEARTBEAT = 0
END_SESSION = 0xFFFF

def encode_packet(session, seq, msgs):
    if len(msgs) >= END_SESSION:
        raise ValueError("too many messages")

    out = _alpha(session, 10) + _u(seq, 8) + _u(len(msgs), 2)
    for m in msgs:
        out+= frame(m)

    return out



def decode_packet(buf):
    buf = bytes(buf)
    if len(buf) < HEADER_LEN:
        raise ValueError("short header")
    session = _get_alpha(buf, 0, 10)
    seq = _get_u(buf, 10, 8)
    count = _get_u(buf, 18, 2)
    if count == END_SESSION:
        return (session, seq, count, [])

    msgs = []
    off = HEADER_LEN
    for i in range(count):
        if off +2 > len(buf):
            raise   ValueError("truncated length field")

        n  = _get_u(buf, off, 2)
        if off +2 + n > len(buf):
            raise ValueError("truncated message")
        msgs.append(buf[off +2 : off+2+n])
        off += 2+ n
    if off != len(buf):
        raise ValueError("trailing bytes")
    return (session, seq, count, msgs)



