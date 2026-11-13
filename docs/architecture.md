# Architecture — modules, interfaces, budgets

Status: **proposal v1 (2026-10-10)**. Everything here is a plan, not a measurement. Numbers tagged
**[estimate]** must be replaced by measured values; items tagged **[verify]** come from my memory of an
external spec and must be checked against the source document before you rely on them.

Rules of the repo still apply: you write the RTL and testbenches; specs here say *what* a module must do,
never *how*. Specs deliberately do not list every edge case — finding them is part of the exercise.

---

## 0. Open questions found while writing this (decide before M4)

These are **not** among the decisions already made in `CLAUDE.md`; they are gaps I found.

1. **Book builder or matching engine?** An ITCH feed describes a book the *exchange* already matched:
   `E` (executed) names the resting order; nothing "crosses". The README/roadmap also say "matched",
   "acks/fills", "risk gate", which is exchange-side or order-entry behaviour. These are two different
   machines sharing one data structure:
   - **(a) Book builder** (feed handler): apply add/cancel/delete/execute/replace, expose best bid/ask.
     No matching. This is exactly what the Python oracle in M1 models.
   - **(b) Matching engine**: an incoming add that crosses the spread sweeps resting orders in
     price-time order and emits fills.
   **Recommendation:** build (a) first (M4a), then add a `match_unit` stage on top (M4b) that only
   triggers when an add crosses. Same level array + linked lists, so (b) is an extension, not a rewrite.
   Record your decision in `docs/roadmap.md`.
2. **UDP framing.** Real ITCH over UDP is wrapped in **MoldUDP64**. Plan assumes it (module
   `moldudp64_rx`). If you would rather send bare ITCH messages one-per-UDP-datagram, that module
   disappears and the parser input starts at the datagram payload.
3. **Singly vs doubly linked order list per level.** Singly linked = cheaper node, but cancel/delete of
   a mid-list order needs a walk (variable latency, bad for a latency project). Doubly linked = O(1)
   unlink, one more pointer per node. Recommendation: doubly linked. You should be able to argue this.
4. **Timestamp across clock domains** (see §5). Choose a method and quantify its error.

---

## 1. Layered view

```
 ┌──────────────────────── board-specific ────────────────────────┐
 │  rgmii_rx_phy ─ eth_mac_rx ─ eth_udp_rx ─ moldudp64_rx          │  rx_clk domain (125 MHz, from PHY)
 └───────────────────────────────┬────────────────────────────────┘
                                 │ byte_stream
                          async_fifo  (rx_clk → core_clk)
                                 │ byte_stream
 V2 (BRAM replay) ───────────────┤   <- replay_bram plugs in HERE, after the FIFO
                                 ▼
 ┌─────────────────────── portable core (core_clk) ───────────────────────┐
 │ itch_parser ─ msg_fifo ─ risk_gate* ─ book_engine ─ event_fifo          │
 │                              │            │                              │
 │                         order_map    level_book[bid]/[ask]               │
 │                         order_store  free_list                           │
 │ ts_counter ───────────────── timestamps tagged at 3 points ───────────  │
 └───────────────────────────────┬────────────────────────────────────────┘
                                 │ event bus
                          async_fifo  (core_clk → tx_clk)
 ┌───────────────────────────────┴────────────────────────────────┐
 │  event_formatter ─ udp_tx/eth_mac_tx (CRC32) ─ rgmii_tx_phy      │  tx_clk domain
 └────────────────────────────────────────────────────────────────┘
 debug side-channel (any time): book_dump → UART   (reuse dump_ctrl/uart_tx pattern from ml_fpga)
```
`*` risk gate position depends on decision 0.1; see module table.

Board-specific code = only the left/right PHY boxes + constraints (`.lpf`). Everything between is shared
with the Tang Nano 20K target (M8), which swaps the PHY boxes for an RMII adapter.

## 2. Interface conventions (decide once, use everywhere)

| Name | Signals | Used between | Backpressure? |
|---|---|---|---|
| `byte_stream` | `data[7:0]`, `valid`, `sop`, `eop`, `err` (valid with `eop`) | MAC → UDP → Mold → async FIFO → parser | **No `ready`** on the wire side. A wire cannot be stalled; overflow must be *detected and counted*, never silent. |
| `msg bus` | `valid`, `ready`, `type`, `ref`, `side`, `qty`, `price`, `new_ref`, `ts_in` | parser → msg_fifo → risk → engine | Yes (valid/ready) |
| `event bus` | `valid`, `ready`, `kind` (ack/reject/fill/cancel-ack), `ref`, `price`, `qty`, `ts_in`, `ts_acc` | engine → event_fifo → formatter | Yes |

Reset: one convention for the whole repo (sync, active-high or active-low — pick the one `ml_fpga` uses,
write it in the module header comment). Every async crossing gets its own per-domain reset
synchronisation.

## 3. Throughput budget (derive this, don't trust it)

Gigabit Ethernet delivers 1 byte per 125 MHz cycle. ITCH message sizes (verified against
`docs/reference/itch-5.0-spec.pdf`, 2026-11-13): Delete `D` 19 B, Cancel `X` 23 B, Add `A` 36 B, Executed `E` 31 B,
Replace `U` 35 B. MoldUDP64 prefixes each message with a 2-byte length.

Worst sustained rate = many tiny messages packed in one packet: 19 + 2 = **21 cycles per message**
**[estimate, from the sizes above]**. That is the *budget* for `book_engine`: its **average** cost per
operation must stay under it, with `msg_fifo` absorbing bursts. Requirement R1: engine worst-case
cycles/op is measured in sim (M4) and reported next to this number. If an op ever exceeds the budget
sustained, the FIFO fills and you must define what happens (count + drop, never corrupt).

## 4. Module inventory

Directory proposal under `rtl/src/`: `prim/`, `eth/`, `itch/`, `book/`, `risk/`, `top/`.
"ml_fpga" column = how much of the pattern you already own.

| Module | Dir | Purpose | Key spec points | Milestone | ml_fpga |
|---|---|---|---|---|---|
| `sync_fifo` | prim | Decouple stages in one clock domain; free-list; msg/event queues | 1 word/cycle both ports, never corrupt on overflow/underflow, BRAM-inferable | M0 → **spec'd** | partial (BRAM style) |
| `async_fifo` | prim | Cross rx_clk→core_clk→tx_clk | Gray pointers, full in write domain, empty in read domain | M0 → **spec'd** | new |
| `bit_sync` | prim | 2-flop synchroniser for single-bit levels (resets, status) | Level signals only, never buses | M0 (inside async_fifo) | new |
| `bram_sdp` | prim | Inference-friendly simple dual-port RAM | 1-cycle registered read; documented read-during-write behaviour | M0/M1 | yes (`image_bram`) |
| `byte_frame_parser` | prim | Toy: cut-through parse of a made-up framed byte stream | FSM, resync after bad frame | M0 → **spec'd** | partial (cmd_ctrl) |
| `sorted_insert` | prim | Toy: N-entry sorted register array, parallel compare + shift | 1-op/cycle insert/remove, reports best | M0 → **spec'd** | new |
| `ts_counter` | prim | Free-running hardware timestamp | Width/wrap documented; sampled across domains per §5 | M5 | yes (`cycle_counter`) |
| `crc32_byte` | eth | CRC-32 over a byte stream (FCS) | Checked against Python (`zlib.crc32`) test vectors | M3/M7 | new |
| `rgmii_rx_phy` | eth | DDR input → byte stream in rx_clk | Uses `IDDRX1F`; delay handling per board (see hw doc) | M3 | new |
| `rgmii_tx_phy` | eth | byte stream → DDR output | Uses `ODDRX1F`; TX clock/delay per board | M7 | new |
| `mdio_ctrl` | eth | Read/write PHY registers | Only if the PHY strap config needs it | M3 (maybe) | new |
| `eth_mac_rx` | eth | Strip preamble/SFD, check FCS, flag bad frames | Cut-through: bytes flow out before FCS known; `err` on `eop` | M7 | new |
| `eth_udp_rx` | eth | Parse Eth/IPv4/UDP headers, filter MAC/port | Header-field FSM, drops non-matching frames, counters | M7 | new |
| `moldudp64_rx` | itch | Strip 20 B Mold header, split length-prefixed messages | Emits message boundaries; tracks sequence number, flags gaps | M4 | new |
| `itch_parser` | itch | Bytes → decoded message record | Cut-through; type-dependent field offsets; unknown types skipped by length | M4 | new |
| `msg_fifo` | itch | Burst absorber parser → engine | = `sync_fifo`, sized by you from §3 | M4 | — |
| `order_map` | book | `order_ref (64 b)` → slot index | Hash + collision handling (bucketed or probe); bounded lookup time; overflow counter | M4 | new |
| `free_list` | book | Pool of free order slots | = `sync_fifo` preloaded with all indices at reset | M4 | — |
| `order_store` | book | Per-slot node: side, price, qty, seq, prev, next | BRAM; one read + one write port; hazard rules in §6 | M4 | partial |
| `level_book` ×2 | book | Per side: sorted levels (price, aggregate qty, head, tail, count) | Find-or-insert, remove-when-empty, best-level readout; N levels | M4 | new (builds on `sorted_insert`) |
| `book_engine` | book | FSM sequencing add/cancel/delete/execute/replace over the structures | Per-op cycle counts documented; backpressure on msg bus | M4 | partial (sequencer) |
| `match_unit` | book | Crossing add sweeps best opposite levels in price-time order, emits fills | Only if decision 0.1(b) | M4b | new |
| `risk_gate` | risk | Pre-trade checks: max qty, price collar, max outstanding | Combinational compare + registered verdict; reject event with reason code | M6 | new |
| `event_formatter` | eth | Event record → UDP payload bytes | Fixed binary layout, defined in `docs/` | M7 | partial |
| `eth_mac_tx` / `udp_tx` | eth | Add headers, FCS, preamble, IFG | Min frame padding, IPv4 checksum | M7 | new |
| `replay_bram` | top | V2 source: ITCH bytes in BRAM drive the same `byte_stream` | `$readmemh` image from Python; loop/once modes | M5 | yes (`image_bram`) |
| `book_dump` | top | Dump book state over UART in the oracle's dump format | Format identical to the Python dump (that is the diff target) | M4 | yes (`dump_ctrl`) |
| `top_v2` / `top_v1` | top | Wiring only | No logic beyond reset/clock plumbing | M5 / M7 | yes |

### 4a. RTL modules implied elsewhere but missing above (added 2026-11-10)
| Module | Dir | Purpose | Key spec points | Milestone | ml_fpga |
|---|---|---|---|---|---|
| `reset_sync` | prim | Per-domain reset synchroniser (§2 requires one per async domain) | Async assert / sync deassert or fully sync — choose and justify; `bit_sync` is for levels only | M0/M3 | partial (`clk_reset_gen`) |
| `clk_gen` | top | PLL wrapper producing core_clk / tx_clk | ECP5 `EHXPLLL`; lock feeds reset release | M3/M5 | partial (Gowin rPLL) |
| `symbol_filter` | itch | ITCH carries every stock; book is per symbol | Filter on stock locate (or decide multi-symbol and say what it costs) | M4 | new |
| `event_fifo` | book | Burst absorber engine → formatter (in §1 diagram) | = `sync_fifo` | M4 | — |
| `stats_counters` | top | Where "overflow is counted, never silent" lives | Drop/gap/overflow/collision counters, readable over UART | M4/M5 | new |
| `latency_readout` | top | Turn timestamp pairs into numbers you can read | min/max/histogram over N messages, out over UART | M5 | partial (`cycle_counter`) |
| `uart_tx` | prim | Debug/dump output | Copy owner's `ml_fpga/rtl/src/uart_tx.v` | M4 | yes |
| `arp_responder` / `udp_echo` | eth | M3 hello-wire spike (ARP so the host can address the board, echo to prove RX+TX) | Spike quality; may be thrown away | M3 | new |

**Conditional modules** (exist only depending on decisions): `match_unit` (§0.1 = matching engine),
`moldudp64_rx` (§0.2 = MoldUDP64), `risk_gate` position (§0.1), `host_ctrl_rx` (roadmap port-B decision:
host→FPGA control/parameters, M7+).

### 4b. Python modules (`python/`, built before the RTL they check)
| Module | Purpose | Milestone | Who writes it |
|---|---|---|---|
| `itch/codec` | Encode/decode ITCH 5.0 subset (A/F/D/X/E/C/U) | M1 | Claude |
| `book/oracle` | Reference book, price-time priority; defines the book-dump format | M1 | **Owner** (core logic), Claude scaffolds + tests |
| `itch/replay` | Read a sample ITCH file, drive the oracle | M1 | Claude |
| `gen/stimulus` | Random valid message streams + edge cases | M1/M4 | Claude |
| `net/frames` | Eth/IPv4/UDP(+Mold) parse/build, CRC32, pcap in/out | M2 | Claude |
| `tools/sender` | Send frames to the board | M3/M7 | Claude |
| `tools/hexgen` | `$readmemh` images for `replay_bram` and testbenches | M4/M5 | Claude |
| `tools/diff_dump` | Compare RTL dump (sim or UART) vs oracle, per message | M4 | Claude |

## 5. Clock domains and the timestamp problem

| Domain | Source | Contains |
|---|---|---|
| `rx_clk` | PHY, 125 MHz | RGMII RX, MAC RX, UDP RX, Mold RX |
| `core_clk` | PLL from board oscillator | parser → engine → events, `ts_counter` |
| `tx_clk` | FPGA-generated 125 MHz | event formatter, MAC TX, RGMII TX |

Even though all three are *nominally* 125 MHz, they are unrelated clocks: treat every crossing as
asynchronous.

Your decision "timestamp at first byte in / order accepted / last byte out" has a trap: the first byte
is seen in `rx_clk`, the counter lives in `core_clk`. Subtracting counters from two unrelated clocks is
meaningless. Candidate methods (choose one, document it, **quantify the error in cycles**):
- sample a Gray-coded copy of the core counter in the rx domain (error of a couple of cycles);
- run a counter per domain and carry the rx-domain value through the FIFO as sideband (then "accepted"
  and "first byte" are in different time bases — what does that do to your latency number?);
- capture in rx domain only for what you can honestly measure there, and measure the rest externally.

## 6. Book engine: data structures and the hazards you will meet

Structures (per symbol):
- `level_book[side]`: N sorted entries in **registers** (parallel compare is the point). Each entry:
  price, aggregate qty, head slot, tail slot, order count. Bids sorted high→low, asks low→high.
- `order_store`: BRAM, one node per resident order; doubly linked per level (decision 0.3).
- `order_map`: ref → slot. Needed because Cancel/Delete/Execute/Replace carry only the order ref,
  **not** the price or side — you must look those up.
- `free_list`: FIFO of free slot indices.

Operation sketches (**which structure is touched in which order** — *you* derive cycle counts):

| Message | Touches |
|---|---|
| Add | alloc slot → write node → find-or-insert level → append at level tail → qty += |
| Delete | map lookup → read node → unlink → level qty -= → if level empty remove level → free slot → map delete |
| Cancel (partial) | map lookup → read node → node qty -= → level qty -= (no unlink unless qty hits 0) |
| Execute | same shape as partial cancel; full execution behaves like Delete |
| Replace | Delete(old) + Add(new, new ref, may lose time priority — check the ITCH rule) |

Hazards to design for (classic pipeline bugs; an interview favourite):
- Two back-to-back messages touching the **same order or same level** while the first write has not
  landed. Choose: stall, or forward. State which and why.
- BRAM read latency of 1 cycle → every pointer chase costs a cycle; the list walk you avoid with
  doubly-linked is the cost you pay in pointer-update writes.
- Level removal while another op holds that level's index. Sorted-array shifts move indices.
- Hash collision in `order_map` with the table full: define the failure behaviour.

## 7. BRAM budget — worked example, to be redone by you

ECP5-25F: 1008 kbit. Example order node: side 1 + price 32 + qty 32 + seq 32 + prev 12 + next 12 +
ref 64 (for hash-collision compare) ≈ 185 bits. × 4096 slots ≈ **740 kbit [estimate]** — most of the
chip before FIFOs, MAC buffers, and the hash table index. Therefore:
- first synthesis target: **1024 slots**, scale up only with a measured BRAM report;
- ask which fields are *needed* (is `seq` needed if list order = time order? is `price` needed in the node
  if it can be recovered from the level?). Each removed field is a design-choice talking point.
Verify the real block count with the yosys/nextpnr utilisation report; EBR width/depth aspect ratios
mean bits-arithmetic underestimates blocks.

## 8. Build order mapped to the roadmap

M0 prim/ (specs in `docs/specs/`) → M1/M2 Python (oracle, parsers; define the book dump format first —
it is the contract `book_dump` must meet) → M3 `rgmii_rx_phy` + `crc32_byte` spike → M4
`itch_parser`/`order_map`/`level_book`/`book_engine` in sim → M5 `replay_bram` + `ts_counter` on board →
M6 `risk_gate` → M7 full MAC/TX path → M8 RMII adapter.
