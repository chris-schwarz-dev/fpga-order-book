# FPGA pipeline: modules, clock domains, timestamps

Module names and status follow `docs/architecture.md` §4. **Built** = RTL + testbench in `rtl/` (M0 prims).
Everything else is **planned**.

## 1. End-to-end block diagram (V1: Ethernet in, Ethernet out)

```mermaid
flowchart LR
    subgraph RX["rx_clk 125 MHz (from PHY)"]
        direction LR
        PHYRX["rgmii_rx_phy<br/>DDR → bytes"] --> MACRX["eth_mac_rx<br/>preamble, FCS"] --> UDPRX["eth_udp_rx<br/>header filter"] --> MOLDRX["moldudp64_rx<br/>seq, split msgs"]
    end
    MOLDRX --> AF1[["async_fifo ✔"]]
    BRAMRP["replay_bram<br/>(V2 source)"] -.-> CORE_IN
    AF1 --> CORE_IN(( ))
    subgraph CORE["core_clk (portable core)"]
        direction LR
        CORE_IN --> PARSE["itch_parser<br/>cut-through"] --> MF[["msg_fifo<br/>(sync_fifo ✔)"]] --> RISK["risk_gate"] --> ENG["book_engine"]
        ENG <--> MAP["order_map"]
        ENG <--> OS["order_store<br/>(bram_sdp ✔)"]
        ENG <--> FL[["free_list<br/>(sync_fifo ✔)"]]
        ENG <--> LB["level_book ×2<br/>(sorted_insert ✔ toy)"]
        ENG --> EF[["event_fifo"]]
        TS["ts_counter"]
    end
    EF --> AF2[["async_fifo ✔"]]
    subgraph TX["tx_clk 125 MHz"]
        direction LR
        FMT["event_formatter"] --> MACTX["udp_tx / eth_mac_tx<br/>CRC32"] --> PHYTX["rgmii_tx_phy"]
    end
    AF2 --> FMT
    ENG -. "debug" .-> DUMP["book_dump → uart_tx"]
```

✔ = built and tested in M0. V2 replaces everything left of the first `async_fifo` with `replay_bram`, so
the core can be measured without a network.

## 2. Why three clock domains and Gray-coded FIFOs

All three clocks are nominally 125 MHz but come from **different oscillators**, so their phase drifts. Any
bus crossing between them can be sampled mid-change. `async_fifo` crosses safely because:

```mermaid
flowchart LR
    subgraph W["write domain"]
        WP["wptr (binary)"] --> WG["wptr Gray"]
        FULL["full = compare wptr_gray<br/>with synced rptr_gray"]
    end
    subgraph R["read domain"]
        RP["rptr (binary)"] --> RG["rptr Gray"]
        EMPTY["empty = compare rptr_gray<br/>with synced wptr_gray"]
    end
    WG -- "2-flop sync" --> EMPTY
    RG -- "2-flop sync" --> FULL
    MEM[("dual-port RAM")]
    W -- "write data" --> MEM -- "read data" --> R
```

- Gray code changes **one bit** per increment. A sync flop that catches the change mid-flight therefore
  resolves to either the old or the new value, never to a wrong value somewhere in between.
- Each side computes its own flag (full on the write side, empty on the read side) from a pointer that may
  be slightly **old**. A stale pointer can only make the flag *pessimistic*: it may report full or empty too
  early, but never too late. That is safe.

## 3. Cut-through parsing FSM (built: `byte_frame_parser`, M0 rehearsal for `itch_parser`)

```mermaid
stateDiagram-v2
    [*] --> HUNT
    HUNT --> HUNT : byte != 0xA5 (discard)
    HUNT --> TYPE : byte == 0xA5
    TYPE --> LEN : latch type
    LEN --> HUNT : len > 32 (abort, count)
    LEN --> CHK : len == 0
    LEN --> PAYLOAD : 1..32
    PAYLOAD --> PAYLOAD : forward byte NOW (cut-through)
    PAYLOAD --> CHK : last payload byte
    CHK --> HUNT : frame_ok / frame_bad pulse
    note right of PAYLOAD
        in_valid low = stall in place,
        no state lost
    end note
```

`itch_parser` follows the same pattern with a different "length" source. The type byte selects the
message length from a table, and field offsets select which bytes go into which register (`ref`, `price`,
...). That way the message record is complete in the cycle its last byte arrives.

## 4. Where latency is measured

```mermaid
sequenceDiagram
    participant W as wire
    participant P as itch_parser
    participant E as book_engine
    participant T as eth_mac_tx
    W->>P: first byte of message (t_in)
    P->>E: decoded message
    E->>E: order accepted in book (t_acc)
    E->>T: event
    T->>W: last byte out (t_out)
    Note over W,T: wire→accepted = t_acc - t_in<br/>accepted→egress = t_out - t_acc
```

`t_in` happens in `rx_clk` while `ts_counter` runs in `core_clk`, and subtracting two unrelated clocks
gives a meaningless number. How the timestamp crosses domains, and how large its error is in cycles, is an
open decision (`docs/architecture.md` §5). Rule for this repo: latency numbers are **measured**, never estimated. So far only simulated cycle counts
exist (README, "Measured"); no latency has been measured on hardware yet.
