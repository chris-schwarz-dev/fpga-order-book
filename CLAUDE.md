# CLAUDE.md — instructions for AI sessions on this repo

## How to work with the owner
Owner is building this for hardware/low-latency-trading interview prep. **Understanding is as important
as working code.** Act as teacher + pair programmer:
- Explain the "why" of each design choice; prefer small worked examples over finished modules.
- Split of work (changed 2026-11-16, again 2026-11-21): the owner writes the RTL modules; Claude writes the
  testbenches (+ Python vector generators, `run_tests.sh` entries) and, when the owner asks, fixes RTL bugs
  (done once: the rejected-order bug in `book_engine`, 2026-11-21). Each TB must be shown to fail on a
  mutated DUT (mutation test) before it counts. The per-module specs with pseudocode that Claude wrote
  earlier were removed on 2026-11-21: the RTL and its testbenches are the reference. Keep the README's
  authorship section true when this split changes.
- Any latency/timing claim must be measured (sim timing, internal counter, later a scope), never asserted.
- Flag uncertainty explicitly instead of guessing.

## Decisions already made (don't relitigate)
ITCH 5.0 as feed protocol; cut-through parsing; true price-time priority; timestamps at first byte in /
order accepted / last byte out; per-order (id, side, price, qty, seq) + per-level aggregate qty and a
BRAM linked list; pre-trade risk gate; one portable core behind a thin per-board PHY adapter
(RMII for Tang Nano 20K, RGMII for Colorlight); Python oracle + Python frame parser built before RTL.

## Where things are
- `docs/roadmap.md` — build order (core first, Ethernet second) and current milestones.
- `docs/architecture.md` — module layout + interfaces + open questions (proposal v1, 2026-10-10).
- `docs/known_issues.md` — open issues (timing); `docs/scope_plan.md` — oscilloscope plan (2026-11-21).
- `docs/hardware/colorlight-5a-75b.md` — board limits; items tagged [unconfirmed] must be verified
  against the owner's actual board version before use.
- Fundamentals ladder files (UART, counter + testbenches) currently live in the sibling repo
  `ml_fpga/rtl/` and have NOT been copied here yet.

## Learning material (where theory vs design docs go)
- Theory to learn and retain (CDC, Gray code, hashing, linked lists, ITCH semantics) lives in the sibling
  repo `pi-learning` -> Obsidian vault (skills: `teach-claude`, `visualize`, `project-prep`). Run those
  skills from `pi-learning`; do not copy them or duplicate theory notes into this repo.
- Diagrams/docs describing THIS design (block diagrams, FSMs, pointer timing, op sequences) live in
  `docs/` as Mermaid (or WaveDrom/ASCII for timing).

## Status log
- 2026-10-03: repo created; roadmap + board notes written; sync FIFO testbench is the owner's next task
  (answer the 4 CDC questions first: partial-update on binary pointers, Gray code property, why 2 flops
  protect 1 bit but not a bus, which side computes full/empty).
- 2026-11-10: M0 prim TBs written, all 24 param runs pass (`rtl/sim/run_tests.sh`). Python: oracle done;
  test_codec, itch/replay, gen/stimulus written. Owner's next task: write `python/itch/codec.py` until
  `python -m pytest python/tests -q` is green.
- 2026-11-16: work split changed (owner: RTL only; Claude: TBs, vector generators, run_tests entries; each TB mutation-tested).
  In simulation (all benches in `rtl/sim/run_tests.sh` pass): M0 prims, ITCH parser, MoldUDP64, book engine, core_top (latency
  measured), replay_bram + top_v2, eth_mac + eth_udp_rx, rgmii_rx_phy + top_m3, risk_gate, udp_tx, event_formatter.
  Not written: eth_mac_tx, rgmii_tx_phy, top_v1, board .lpf/build.sh, python/send_data.py.
  Nothing has run on the board yet; the yosys LUT-mapping crash is still open.
- 2026-11-18: owner's eth_mac_tx / rgmii_tx_phy / rx_to_core drafts were still outlines; Claude translated and
  fixed them on request and wrote top_v1 (wiring, decisions in its header). New benches, all mutation-tested and passing: eth_mac_tx, rgmii_tx_phy, rx_to_core,
  top_v1 (422 msgs end to end, records == oracle per message, core latency 24..47 cycles in sim).
  `python/send_data.py` written (+ tests/test_send_data.py; full Python suite 225 pass). Still open: board .lpf +
  build.sh for top_m3/top_v1, the yosys LUT-mapping crash; nothing has run on the board yet.
- 2026-11-19: yosys crash root-caused (abc9's xaiger2 writer opens a binary file in text mode on Windows -> CRLF
  corruption -> yosys-abc segfault); workaround = classic `abc -lut 4:7` (header of `rtl/synth_check.sh`).
  Added `rtl/board/colorlight_5a75b_v82.lpf` (probe = C4, HUB75 J1, [unconfirmed]), `rtl/build/build.sh`
  (refuses unpinned ports), `python/tools/uart_read.py` (+ test). Measured after routing (nextpnr, speed 7):
  top_m3 builds; rx_clk 81 MHz < 125 (eth_udp_rx checksum chain; stats_uart char mux also ~80 MHz).
  top_v1 builds but 96% LUTs, core_clk 23 MHz (order_store BRAM out -> engine -> level_book, 34 of 45 ns routing);
  level_book's price/agg/head/tail/cnt arrays become registers, not BRAM. Owner's RTL tasks: those three.
  OK for the board now: top_m3 STEP=1/2 (blinks). Gate-level core_top (abc-mapped, -nobram) == oracle on 42 msgs;
  yosys's DP16KD sim model is an empty shell, so gate-level sims must use -nobram.
