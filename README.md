# FPGA Order Book

A bounded-depth limit order book in Verilog for a Colorlight 5A-75B (Lattice ECP5-25F), built as a
learning project: a hardware **book builder** that applies an ITCH 5.0 feed (add, execute, cancel,
delete, replace) to a top-N price-level book with time priority inside each level, cut-through ITCH
parsing, and hardware timestamps for per-stage latency. It does not match orders: an ITCH feed describes
a book the exchange has already matched (`docs/architecture.md` §0, question 1). A matching unit on top of
the same data structures is future work.

- **V1:** ITCH over real Ethernet (RGMII, MoldUDP64), parsed cut-through, applied to the book; book
  events go out the second port as UDP records.
- **V2:** the same core fed from on-chip BRAM — isolates engine latency from PHY/network latency.
- **Scope:** top N price levels × M resident orders per level, 1–few symbols, BRAM only (no SDRAM).
- **Validation:** hardware book state is diffed against a Python reference book fed the same ITCH input.

Open toolchain: Icarus Verilog, GTKWave, yosys, nextpnr-ecp5, prjtrellis, openFPGALoader
(OSS CAD Suite).

## Authorship (human vs. LLM)

The goal is experience with FPGA development and an understanding of order-book dynamics and HFT
infrastructure. Who wrote what:

- **By me:** the first versions of the core book modules (`order_map`, `order_store`, `free_list`,
  `level_book`, `book_engine`, `itch_parser`), the Ethernet and UDP modules (`eth_udp_rx`,
  `moldudp64_rx`, `eth_mac_tx`, `rgmii_tx_phy`, `rx_to_core`, `udp_tx`), the basic building blocks in
  `rtl/src/prim/`, and the ITCH codec `python/itch/codec.py`. Claude Code found bugs in them and suggested
  improvements.
- **By Claude Code, from my drafts and outlines:** `core_top`, the V1 and V2 top levels and their helpers
  (`event_formatter`, `latency_readout`, `replay_bram`, `stats_uart`).
- **By Claude Code:** the testbenches and test-vector generators written since 2026-11-16 (each one is
  checked against a deliberately broken copy of the module, a mutation test), the build and bring-up
  scripts, the board pin file, the documentation, and the fix for the rejected-order bug in `book_engine`
  (2026-11-21, `tracked` bit; the git history shows the exact change).
- Design-level decisions (ITCH 5.0 as the feed, cut-through parsing, price-time priority, top-N levels in
  registers, one portable core behind a thin PHY adapter) are mine; `docs/roadmap.md` records them.

An earlier version of this repository also contained per-module specifications with pseudocode written by
Claude Code. They were removed on 2026-11-21; the RTL and its testbenches are the reference now.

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

**V1** (`rtl/src/top/top_v1.v`) puts the Ethernet path in front of the same core: `rgmii_rx_phy` →
`eth_mac` (preamble, CRC-32) → `eth_udp_rx` → `moldudp64_rx` → `rx_to_core` (async FIFO into the core
clock), and `event_formatter` → `udp_tx` → `eth_mac_tx` → `rgmii_tx_phy` on the way out. `risk_gate`
(a pre-trade size/price-collar check, milestone M6) is written and tested on its own but not wired into
any top level: a book builder sends no orders for it to check. Packet layering, the ITCH message set, clock-domain crossing and where the latency
timestamps are taken are drawn in [`docs/diagrams/`](docs/diagrams/README.md).

## Status

Everything has run in simulation only, not yet on the board. The M3 bring-up bitstreams build
(`rtl/build/build.sh top_m3 "STEP=1"`). `top_v2` does not fit the ECP5-25F at N = 16 and misses
125 MHz at N = 8; see [`docs/known_issues.md`](docs/known_issues.md).

## Verification

`python/book/` is a reference order book (the oracle). The `core` testbench replays
generated ITCH messages through the RTL, dumps the book state and diffs it against the oracle fed the
same messages (`rtl/sim/run_tests.sh`).

## Run the tests

Needs [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build) (Icarus Verilog) and Python 3.
From Git Bash, set `OSS_CAD` if the suite isn't in the script's default location:

```bash
rtl/sim/run_tests.sh              # every testbench and parameter set (56 runs)
rtl/sim/run_tests.sh book_engine  # one bench
```

Each run prints `pass` or `FAIL`. The exit code is the number of failing runs.

## Measured

Simulation, `book_engine` bench (SLOT_W=10, N=16), cycles from popping a message to `done_valid`
(`done_cycles`) and the full period including the idle state; budget 21 cycles per message (the shortest
ITCH message at line rate, `docs/architecture.md` §3):

| kind | result | done_cycles | period |
|---|---|---|---|
| ADD | OK | 4-5 | 7 |
| EXEC / CANCEL / DELETE | OK | 4 | 6 |
| REPLACE | OK | 8-9 | 11 |
| any | rejected early (bad field) | 1 | 3 |

These are cycles. They are not ns until the core closes timing at a known clock (`docs/known_issues.md`
§2: 24.9 MHz post-route at N = 8 today, against a 125 MHz target).

## Known limitations

- **Top-N levels only.** An order whose price ranks below all N levels of a full side is rejected by
  `level_book`: the engine still stores and maps it, so executes and cancels find it, but no level counts
  it (`tracked` bit per slot; a later cancel does not touch another order's level). A level that falls off
  the end of a full side when a better price arrives is dropped. Both set the sticky `degraded` flag: from
  then on a level that comes back into the top N can miss the quantity of orders that were ignored, and the
  orders of a dropped level can still be reduced against a new level at the same price. The book is exact
  as long as `degraded` is 0. Full depth would need a second tier in BRAM.
- **MoldUDP64 gaps: count and continue.** No retransmission request. A packet that partly overlaps what
  was already received is dropped whole and counted as a duplicate, so its new messages are lost; the loss
  is counted (`cnt_gap`, `cnt_lost`) only when the next packet arrives.
- **Frame check after apply.** Messages are parsed cut-through and the Ethernet CRC verdict comes with
  the last byte of the frame, so in a frame that fails the CRC only the last ITCH message is rejected
  (`cnt_err`); the messages before it in the same frame have already been applied, and nothing rolls them
  back.
- **Replace is not atomic on a full map bucket.** The old order is removed before the new reference is
  inserted; if the new bucket is full, the old order is gone and the new one is not added
  (`R_MAP_FULL`).
- **No double-free check in `free_list`.** The engine never frees a slot twice (checked after every
  message by the random bench), but `free_list` itself would hand the slot out twice; detecting it needs a
  `2^SLOT_W`-bit allocated map.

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

## License

MIT, see [LICENSE](LICENSE). The Nasdaq specifications referenced in `docs/reference/` are not included.
