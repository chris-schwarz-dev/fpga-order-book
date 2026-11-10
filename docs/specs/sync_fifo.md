# Spec — `sync_fifo`  (rtl/src/prim/sync_fifo.v)

**Why it exists here:** message queue between parser and engine, event queue, and the free-list of order
slots (a FIFO preloaded with all slot indices). Single clock domain.

## Parameters
| Name | Meaning | Constraint |
|---|---|---|
| `DATA_W` | word width | ≥ 1 |
| `DEPTH` | number of words | power of two (state why you need that, or lift it and say what it costs) |

## Ports
| Port | Dir | Meaning |
|---|---|---|
| `clk`, `rst` | in | reset convention = repo convention (write it in your header comment) |
| `wr_en`, `wr_data` | in | push |
| `full` | out | no space; a push now would be refused |
| `rd_en` | in | pop |
| `rd_data`, `rd_valid` | out | `rd_data` is valid **in the cycle where `rd_valid` is high**; define exactly how many cycles after `rd_en` that is, and document it in the header |
| `empty` | out | nothing to pop |
| `count` | out | optional; if present, define whether it is pre- or post-update |

## Behaviour (the contract)
1. Words come out in the order they went in, unmodified.
2. Sustained throughput: one push **and** one pop every cycle when neither full nor empty.
3. A push while `full` is ignored; a pop while `empty` is ignored. **Neither may change stored
   contents, pointers, or flags in any way other than "nothing happened".**
4. `full` and `empty` must be correct *every cycle*, including the cycle after reset release and the
   cycles where a push and a pop happen together. Decide, and write down, what push+pop in the same
   cycle does when the FIFO is exactly full and when it is exactly empty.
5. After reset: empty, not full, no stale `rd_valid`.
6. Storage must infer as block RAM for `DEPTH ≥ 512`, `DATA_W = 32` (check the yosys `synth_ecp5`
   stat output — record the number of `DP16KD` in your notes). For small depths, LUT-RAM is acceptable.

## Deliverables
- `rtl/src/prim/sync_fifo.v`
- `rtl/sim/prim/sync_fifo_tb.v` — **self-checking** (prints PASS/FAIL, nonzero exit on fail), contains a
  reference model/scoreboard and randomized stimulus in addition to any directed cases. *You* decide the
  test list. Run with two different parameter sets.

## Before you start (answer in your own words, show me)
1. Two pointer-based ways to know full vs empty (extra pointer bit vs. count register): what does each
   cost, and which did you pick?
2. Why can't the FIFO be read in the same cycle it is written to an empty FIFO "for free" with a
   registered-read BRAM? What would you have to add to get first-word-fall-through?

## Decisions (2026-11-10)
- **Full/empty:** pointers carry one extra bit (`$clog2(DEPTH)+1` bits). Empty = pointers equal;
  full = MSBs differ, rest equal. Chosen over a count register: no redundant state, and it is the same
  scheme `async_fifo` uses (with Gray code). `count`, if provided, is derived as `wr_ptr - rd_ptr`.
  Consequence: `DEPTH` must be a power of two.
- **Push/pop acceptance:** push accepted iff `wr_en && !full`; pop accepted iff `rd_en && !empty`.
  So at exactly full, push+pop = pop only; at exactly empty, push+pop = push only.
- **Read timing:** standard (not first-word-fall-through): `rd_valid` is high one cycle after an accepted
  pop. FWFT, needed for valid/ready buses at M4, will be a separate wrapper (output register + prefetch).
- DP16KD read-during-write on the same address: not needed for this FIFO. The low pointer bits are
  equal only when empty (pop refused) or full (push refused), so a same-address read+write cannot
  happen. Still open for other BRAM users (book engine).

## Results (2026-11-10)
- TB `rtl/sim/prim/sync_fifo_tb.v` passes for DEPTH=4/DATA_W=8 and DEPTH=512/DATA_W=32 (seed 1).
- Synth (DEPTH=512, DATA_W=32): **1 DP16KD**, 21 TRELLIS_FF (2×10 pointer bits + rd_valid;
  rd_data is absorbed into the DP16KD output register).
- Bug injection: TB fails on push-ignores-full, pop-ignores-empty, address-with-extra-bit,
  full-from-MSB-only, rd_valid-from-rd_en, rd_valid-not-reset. It passes with `wr_ptr` written
  blocking (`=`), because nothing else reads `wr_ptr` at the same edge: a style bug, not a
  functional one in this module.

## Tooling
- Simulate: `rtl/sim/run_tests.sh sync_fifo` (runs both parameter sets: DEPTH=4/DATA_W=8 and
  DEPTH=512/DATA_W=32; TB top module `sync_fifo_tb` must declare `DEPTH` and `DATA_W` parameters and
  print `ALL PASS` / `FAIL`).
- BRAM check: `rtl/synth_check.sh sync_fifo "DEPTH=512 DATA_W=32" rtl/src/prim/sync_fifo.v`
  (RAM/FF counts valid, LUT counts not — see script header).

## Acceptance
Your TB passes; a TB bug-injection check (you deliberately break one thing in the RTL, e.g. flag timing,
and your TB must fail) shows the TB can actually catch errors; BRAM inference confirmed.
