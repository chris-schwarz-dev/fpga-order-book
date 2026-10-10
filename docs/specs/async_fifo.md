# Spec — `async_fifo`  (rtl/src/prim/async_fifo.v, + `bit_sync.v`)

**Why it exists here:** the three unrelated clock domains (`rx_clk`, `core_clk`, `tx_clk`, see
`docs/architecture.md` §5). Gate for M0 and for everything Ethernet.

## Parameters
`DATA_W`, `DEPTH` (power of two) — same meaning as `sync_fifo`.

## Ports
| Port | Dir | Domain |
|---|---|---|
| `wr_clk`, `wr_rst` | in | write |
| `wr_en`, `wr_data` | in | write |
| `full` | out | write |
| `rd_clk`, `rd_rst` | in | read |
| `rd_en` | in | read |
| `rd_data`, `rd_valid` | out | read |
| `empty` | out | read |

`bit_sync` (separate small module): `clk`, `d_in`, `q_out` — N-stage flop chain for **single-bit level
signals only**. Number of stages is a parameter; you justify your default.

## Behaviour (the contract)
1. Same data contract as `sync_fifo`: order preserved, nothing lost, nothing duplicated, no corruption.
2. `full` is generated **only** from write-domain logic; `empty` **only** from read-domain logic. Each
   uses a *synchronised copy* of the other side's pointer.
3. The FIFO may report `full`/`empty` *conservatively late* (e.g. "still full" for a few write cycles
   after space was freed). It must **never** report not-full when full, nor not-empty when empty. In
   your notes explain why a late flag is safe and an early flag is not.
4. A pointer that crosses domains must be in a form where any sampled value is a valid pointer (old or
   new, never a third value). You choose the encoding; you justify it.
5. Independent resets: each domain's reset only touches that domain's state, and you define what
   happens if the two resets are released at different times. State your assumption and what you do
   about it (reset synchroniser? require simultaneous release?).
6. Full throughput claim: one word/write-cycle when the reader keeps up. State the **measured** minimum
   write→read latency in read-clock cycles (do not assert it; measure it in your TB and report it).

## Deliverables
- `async_fifo.v`, `bit_sync.v`
- `async_fifo_tb.v` — self-checking, **at least three unrelated clock ratios** including one with the
  writer faster and one with the reader faster, plus a non-integer ratio and a phase offset. Randomised
  idle gaps on both sides. A scoreboard checks every word. Report the observed maximum fill level for
  each ratio.

## Before you start (these are the 4 CDC questions from `CLAUDE.md` — answer them first)
1. What goes wrong if a multi-bit **binary** pointer is sampled by another clock while it is changing?
2. What property of **Gray code** fixes that?
3. Why do two flops protect **1 bit** but not a **bus**?
4. Which side computes `full`, which computes `empty`, and why?

## Acceptance
Passes all ratios; bug-injection check (e.g. swap Gray for binary and show your TB or a directed test
catches it — if it does *not*, your TB is too weak and you need a stress case that provokes it);
write up the measured latency and max fill.

## Known limitation to be honest about
Simulation in Icarus has no metastability. A TB passing proves the *protocol*, not the *CDC safety*.
Say so in your notes; the safety argument is the Gray-code + synchroniser reasoning above.
