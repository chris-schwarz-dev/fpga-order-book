# Ethernet path: from wire to ITCH message

## 1. Layering: one frame, five protocols

An exchange feed packs several ITCH messages into one MoldUDP64 packet, then puts that packet inside one
UDP datagram, which goes inside one IPv4 packet, which goes inside one Ethernet frame.

```mermaid
flowchart LR
    subgraph ETH["Ethernet II frame"]
        direction LR
        PRE["Preamble + SFD<br/>8 B<br/>(PHY/MAC only)"]
        EH["Eth header<br/>14 B<br/>dst MAC, src MAC, EtherType 0x0800"]
        subgraph IP["IPv4 packet"]
            direction LR
            IH["IPv4 header<br/>20 B<br/>len, TTL, proto=17, checksum, src/dst IP"]
            subgraph UDP["UDP datagram"]
                direction LR
                UH["UDP header<br/>8 B<br/>ports, length, checksum=0"]
                subgraph MOLD["MoldUDP64 packet"]
                    direction LR
                    MH["Mold header<br/>20 B<br/>session, seq, count"]
                    B1["len 2 B | ITCH msg"]
                    B2["len 2 B | ITCH msg"]
                    BN["..."]
                end
            end
        end
        FCS["FCS<br/>4 B<br/>CRC-32"]
    end
    PRE --> EH --> IH --> UH --> MH --> B1 --> B2 --> BN --> FCS
```

| Layer | Header bytes | Key fields we check | Source |
|---|---|---|---|
| Ethernet II | 14 (+4 FCS at the end) | EtherType = 0x0800, FCS = CRC-32 | IEEE 802.3 |
| IPv4 | 20 (no options) | version 4, IHL, total length, not fragmented, proto 17, header checksum | RFC 791 |
| UDP | 8 | dst port, length (checksum 0 = "not used", legal on IPv4) | RFC 768 |
| MoldUDP64 | 20 | session (10 B), sequence of 1st msg (8 B), message count (2 B) | `docs/reference/moldudp64-spec.pdf` |
| ITCH block | 2 + msg | 2-byte length, then the message | same |

The minimum Ethernet payload is 46 B, and shorter payloads are **padded with zeros**. Our own frames never
need it: IPv4 + UDP + Mold headers alone are 48 B, so even a heartbeat with 0 messages is a 62 B frame
(measured with `build_frame`). The receiver must still use the IPv4 **total length** field, not the frame
length, to find where the real data ends. Other senders pad short frames, and capture tools or NICs may
append trailer bytes.

## 2. Python model: build top-down, parse bottom-up (built: `python/net/`)

```mermaid
flowchart TB
    subgraph BUILD["build_frame()  (sender)"]
        direction TB
        M["ITCH messages (bytes)"] --> ME["mold.encode_packet<br/>+20 B header, 2 B length per msg"]
        ME --> U["build_udp<br/>+8 B"]
        U --> I["build_ipv4<br/>+20 B, header checksum"]
        I --> E["build_eth<br/>+14 B, pad to 46 B payload,<br/>optional FCS"]
    end
    subgraph PARSE["parse_frame()  (receiver / oracle side)"]
        direction TB
        F["frame bytes"] --> C{"FCS ok?"}
        C -- no --> X1["raise BadFCS"]
        C -- yes --> T{"EtherType IPv4?"}
        T -- no --> S1["Skipped"]
        T -- yes --> H{"IPv4 header valid?<br/>checksum, lengths,<br/>not fragmented"}
        H -- no --> X2["raise ValueError"]
        H -- yes --> P{"proto UDP?"}
        P -- no --> S2["Skipped"]
        P -- yes --> L["cut at IPv4 total length<br/>(drops padding)"]
        L --> MD["mold.decode_packet"] --> OUT["Frame(.., msgs)"]
    end
    E -. "wire / pcap" .-> F
```

## 3. Cut-through receive and the late FCS (planned: `eth_mac_rx`, `eth_udp_rx`)

The FCS is the **last** 4 bytes of the frame. A store-and-forward receiver waits for it before it uses
any byte. A cut-through receiver forwards each byte as it arrives and finds out at the end whether the
whole frame was good. That saves one frame time of latency. The cost is that everything downstream must
be able to **undo or discard** work if `err` arrives with `eop`.

```mermaid
sequenceDiagram
    participant PHY as RGMII PHY
    participant MAC as eth_mac_rx
    participant UDP as eth_udp_rx
    participant MOLD as moldudp64_rx
    participant CORE as itch_parser / book

    PHY->>MAC: preamble + SFD
    Note over MAC: strip, start CRC
    PHY->>MAC: header bytes
    MAC->>UDP: byte, sop
    Note over UDP: check dst MAC / EtherType /<br/>IP / port as they pass
    PHY->>MAC: payload bytes
    MAC->>UDP: bytes (cut-through)
    UDP->>MOLD: payload bytes
    MOLD->>CORE: ITCH message bytes
    Note over CORE: parsing already started
    PHY->>MAC: FCS (last 4 bytes)
    alt CRC matches
        MAC->>UDP: eop, err=0
        UDP->>MOLD: eop, err=0
        MOLD->>CORE: commit
    else CRC mismatch
        MAC->>UDP: eop, err=1
        UDP->>MOLD: eop, err=1
        MOLD->>CORE: discard uncommitted messages, count drop
    end
```

Open design question (answer it before M7): at what point does the core **commit** a message to the book?
If it commits as soon as the message is parsed, it never waits for the FCS, but a corrupted frame can then
change the book. A common rule is to wait for `eop` with no `err` before committing. That costs latency only
for the *last* message in the frame.

## 4. CRC-32 (built in Python, planned in RTL as `crc32_byte`)

```mermaid
flowchart LR
    A["crc = 0xFFFFFFFF"] --> B["for each byte:<br/>crc ^= byte"]
    B --> C["8 times:<br/>if crc&1: crc = (crc>>1) ^ 0xEDB88320<br/>else crc >>= 1"]
    C --> B
    B --> D["crc ^ 0xFFFFFFFF"]
    D --> E["sent little-endian<br/>(LSB first)"]
```

The reflected polynomial `0xEDB88320` gives the same result as `zlib.crc32`, so `zlib` serves as the test
oracle. In RTL the 8-step inner loop is unrolled into one combinational stage, so it costs 1 byte per clock.
