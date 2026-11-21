# Roadmap — build order and why

**Principle:** understanding > functionality. Each milestone ends with (a) a self-checking testbench or
Python test written by the owner, (b) a measured number or diff against an oracle, (c) the owner able to
explain the design choice out loud (interview prep).

## Recommended order: order-book core first, Ethernet second

Reasons:
1. **The core is the interview content.** Price-time priority, BRAM linked lists, cut-through parsing,
   per-stage latency are the talking points. Ethernet is plumbing.
2. **V2 (BRAM-fed) exists precisely to decouple the two.** Build V2's shape first and the core never
   depends on PHY bring-up luck.
3. **Ethernet bring-up has the highest hardware-debug risk** (RGMII delays, pinout per board version).
   Do it with a working core waiting behind it, so every failure is localized.
4. A Python oracle + Python frame parser exist before RTL: cheap, and they define "correct".

Mitigation for the risk of leaving Ethernet too late: do one tiny **"hello wire" spike** early (M3
below) so the PHY/pinout unknowns surface while the core is still simple.

## Milestones

| # | Milestone | Done when |
|---|---|---|
| M0 | Fundamentals ladder: comb logic, counter, UART (done) → sync FIFO → async FIFO → byte-stream frame parser → toy sorted-insert | Self-checking TBs written by owner; async FIFO tested with unrelated clock ratios |
| M1 | **Python reference order book** (price-time priority, add/cancel/execute/replace) + ITCH 5.0 message parser + sample-file replay | Unit tests; book state dump format defined (this is the diff target later) |
| M2 | **Python Ethernet/IPv4/UDP frame parser + frame builder** (pcap in/out) | Parses a real capture; CRC32 verified |
| M3 | **Hello-wire spike** on the Colorlight: RGMII RX → count/blink, then ARP/UDP echo. Fix pinout + PHY delay questions in `docs/hardware` | Measured: frames received count matches sender; hardware version recorded |
| M4 | Matching core in sim: BRAM-backed levels + per-level linked list, ITCH-subset input, cut-through | Hardware-sim book state == Python book state on the same input, per-message |
| M5 | **V2 on board**: core fed from BRAM replay; hardware timestamp counter; read latency out | Latency in cycles measured by internal counter AND cross-checked externally (scope/logic analyzer) |
| M6 | Pre-trade risk gate (size/price collar) | Directed + randomized tests vs Python |
| M7 | **V1**: RGMII MAC (RX+TX, CRC32) + async FIFO into core; acks/fills out the 2nd port | End-to-end: Python sender → port A → acks on port B; per-stage latency table (wire→accepted→egress) |
| M8 | Tang Nano 20K + RMII adapter (optional second target) | Same core, different adapter only |

**Status 2026-11-20:** what M4 built is a **book builder** (option (a) of `docs/architecture.md` §0,
question 1): it applies the feed, it does not match crossing orders. Matching (option (b), a `match_unit`)
is not started; the decision to build it or not is still open. Hardware runs (M5, M7) have not happened
yet; open issues in `docs/known_issues.md`.

## M1 / M2 breakdown (Python side, no hardware needed)

Owner writes all code; each step ends with owner-written tests.

| Step | Task | Check |
|---|---|---|
| M1.1 | ITCH 5.0 decoder for the book-affecting messages: Add (A, F), Executed (E, C), Cancel (X), Delete (D), Replace (U). Skip the rest by length. | Hand-built byte strings round-trip; field offsets derived by owner from the spec table |
| M1.2 | ITCH encoder (inverse of M1.1) | `decode(encode(msg)) == msg` for random messages |
| M1.3 | Stream reader: 2-byte length-prefixed messages from a file, generator-based, tolerant of unknown types | Parses a small real-data slice without error; counts per message type |
| M1.4 | Reference book: per-order table + per-price FIFO queue, both sides, price-time priority | Directed tests: partial cancel, replace loses priority, delete last order at a level, executed against a missing id |
| M1.5 | Book-state dump format (best bid/ask, per-level qty, per-level order queue) | Format defined by `Book.dump()` in `python/book/oracle.py`; deterministic output |
| M1.6 | Simulated-message generator with a seed, biased toward edge cases | Same seed gives same stream; book invariants hold after every message |
| M1.7 | Replay real slice and record stats: max live orders, max price levels, message mix | Numbers recorded here; they drive BRAM sizing for M4 |
| M2.1 | MoldUDP64 wrap, then UDP, IPv4, Ethernet II framing and parsing, plus pcap read/write | Opens in Wireshark; CRC32 matches |

## Port usage (open decision — owner changed their mind this session)

Original plan: port A = market-data/order ingest, port B = acks/fills egress.
New idea: port B = control/strategy side (update book software, run ML/strategies on a host).

These are compatible if port B carries both: egress acks/fills **and** (later) host→FPGA control
messages. For the interview, the clean story is **hot path (port A→core→port B) stays in hardware;
strategies/ML run on a host that consumes port B and sends parameters back.** Keep ML out of the
fabric hot path. Decide before M7; record the decision here.

## Reference docs
- `docs/architecture.md` — module inventory, interfaces, clock domains, budgets, open questions
- `docs/known_issues.md`, `docs/scope_plan.md` — open issues and the oscilloscope plan
- `docs/hardware/colorlight-5a-75b.md` — board facts, limits, what is still unconfirmed
- `docs/diagrams/` — Mermaid diagrams: Ethernet layering, ITCH, order book, FPGA pipeline
- `docs/reference/` — primary specs: ITCH 5.0, MoldUDP64 (PDFs from nasdaqtrader.com)
