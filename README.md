# FPGA Order Book

A bounded-depth limit order book in Verilog on a Colorlight 5A-75B (Lattice ECP5-25F), built as a
learning project: hardware matching engine with price-time priority, ITCH 5.0 parsing, hardware
timestamps for per-stage latency.

- **V1:** orders arrive over real Ethernet (RGMII), are parsed cut-through, matched, and acks/fills
  go out the second port.
- **V2:** same matching engine fed from on-chip BRAM — isolates engine latency from PHY/network latency.
- **Scope:** top N price levels × M resident orders per level, 1–few symbols, BRAM only (no SDRAM).
- **Validation:** hardware book state is diffed against a Python reference book fed the same ITCH input.

Open toolchain: Icarus Verilog, GTKWave, yosys, nextpnr-ecp5, prjtrellis, openFPGALoader
(OSS CAD Suite).

## Authorship (human vs. LLM)

I wrote the core RTL modules and some of the Python modules (e.g. the ITCH codec
`python/itch/codec.py`) by hand, using Claude Code to find bugs and suggest improvements. The goal is
experience with FPGA development and an understanding of order-book dynamics and HFT infrastructure. Later
versions use Claude to iterate quickly: since 2026-11-16 I write the RTL and Claude writes the testbenches
and test-vector generators.

## Architecture

**V2 (`rtl/src/top/top_v2.v`)** is the wired-up top level. A BRAM image of ITCH messages is replayed
into the core, a free-running cycle counter timestamps each message on its way in and when the book has
applied it, and a UART streams the statistics and the top of book to the host:

```mermaid
flowchart LR
    REP["replay_bram<br/>ITCH image"] -->|bytes| PARSE
    subgraph CORE["core_top"]
        direction LR
        PARSE["itch_parser<br/>cut-through"] --> FILT{"symbol<br/>filter"}
        FILT --> MQ[["sync_fifo<br/>msg queue"]]
        MQ --> ENG["book_engine"]
    end
    TS["ts_counter"] -.->|"ts_now (t_in at first byte)"| PARSE
    TS -.->|"t_out when applied"| ENG
    ENG -->|"done, t_in, t_out"| LAT["latency_readout<br/>min / max / sum / histogram"]
    ENG -->|top-5 levels, error counters| STATS["stats_uart"]
    LAT --> STATS
    STATS -->|UART| HOST["host: python/tools"]
```

`book_engine` keeps the book in four structures: a hash map from the 64-bit ITCH order reference to a
storage slot, a BRAM pool of order nodes linked into a doubly linked FIFO per price level, a free list
that allocates slots in one cycle, and one sorted register array of price levels per side that compares
every level in parallel:

```mermaid
flowchart LR
    MSG["decoded message<br/>Add / Execute / Cancel /<br/>Delete / Replace"] --> ENG["book_engine<br/>FSM"]
    ENG <-->|ref → slot| MAP["order_map<br/>hash table"]
    ENG <-->|alloc / free| FL[["free_list"]]
    ENG <-->|"node: price, qty,<br/>prev, next"| OS[("order_store<br/>BRAM")]
    ENG <-->|"price, agg qty,<br/>head, tail"| BID["level_book<br/>bids (descending)"]
    ENG <--> ASK["level_book<br/>asks (ascending)"]
```

**V1** puts the Ethernet path in front of the same core: `rgmii_rx_phy` → `eth_mac` (preamble, CRC-32)
→ `eth_udp_rx` → `moldudp64_rx` → `async_fifo` into the core clock, with `risk_gate`, `event_formatter`
and `udp_tx` on the way out. These modules are written and pass their own testbenches (the receive half
up to `eth_udp_rx` also as the `top_m3.v` spike). Still missing: the transmit MAC and PHY
(`eth_mac_tx`, `rgmii_tx_phy`) and the V1 top level. So far everything has run in simulation only, not
yet on the board. Packet layering, the ITCH message set, clock-domain crossing and where the latency
timestamps are taken are drawn in [`docs/diagrams/`](docs/diagrams/README.md).

Verification: `python/book/` is a reference order book (the oracle). The `core` testbench replays
generated ITCH messages through the RTL, dumps the book state and diffs it against the oracle fed the
same messages (`rtl/sim/run_tests.sh`).

## Run the tests

Needs [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build) (Icarus Verilog) and Python 3.
From Git Bash, set `OSS_CAD` if the suite isn't in the script's default location:

```bash
rtl/sim/run_tests.sh              # every testbench and parameter set (55 runs)
rtl/sim/run_tests.sh book_engine  # one bench
```

Each run prints `pass` or `FAIL`. The exit code is the number of failing runs.

## Layout

```
rtl/src, rtl/sim   Verilog sources and testbenches
python/            reference order book, ITCH + Ethernet parsers
sim/               scripts / generated sim output (ignored)
docs/              roadmap, architecture, specs, diagrams, reference PDFs
```

How it works, in pictures: [`docs/diagrams/`](docs/diagrams/README.md).

Start with [`docs/roadmap.md`](docs/roadmap.md) and
[`docs/hardware/colorlight-5a-75b.md`](docs/hardware/colorlight-5a-75b.md).
