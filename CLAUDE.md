# CLAUDE.md — instructions for AI sessions on this repo

## How to work with the owner
Owner is building this for hardware/low-latency-trading interview prep. **Understanding is as important
as working code.** Act as teacher + pair programmer:
- Explain the "why" of each design choice; prefer small worked examples over finished modules.
- Make the owner write the testbench BEFORE confirming a module works. Let them find their own bugs
  (blocking vs non-blocking, incomplete reset, FIFO full/empty edge cases) — ask questions first.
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
- `docs/specs/` — per-module specs; behaviour only, owner writes RTL + TBs.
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
  test_codec, itch/replay, gen/stimulus written. Owner's next task: write `python/itch/codec.py` from
  `docs/specs/codec.md` until `python -m pytest python/tests -q` is green.
