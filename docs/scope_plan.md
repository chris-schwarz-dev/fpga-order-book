# Oscilloscope plan (order book on the Colorlight 5A-75B)

Written 2026-11-21 for the first scope session. Nothing in this repository has run on the board yet; this
plan is what to measure first, in what order, and how to read the results. Items marked **[verify]** are
things I could not confirm from sources and the session itself has to settle.

## What we want to know

| # | Question | Why it matters |
|---|---|---|
| Q1 | Does the board show the same latency as the internal cycle counter and the simulation? | Every latency number in the README is simulated cycles so far. |
| Q2 | At which clock frequency does the core really fail, and does that match the nextpnr report? | `top_v2` reports 23.6 MHz post-route at N = 8 against the 125 MHz design target (`docs/known_issues.md`). The ml_fpga project showed that the report and the board can disagree by 40% (130 MHz reported, 81 MHz on the board). |
| Q3 | Which kind of message limits the clock: simple ones (delete, cancel) or those that change the level array (add at a new price, replace)? | Tells us which path to pipeline first. |
| Q4 | What is the sustained message rate (throughput), as opposed to the latency of one message? | The line-rate budget is 21 cycles per message (`docs/architecture.md`). |
| Q5 | For V1: how long from the start of a frame on port A to the engine finishing it? | The wire-to-book number the project is about. |

## Equipment and rules

- A scope with at least 100 MHz bandwidth and 4 channels covers everything on the HUB75 pins (the
  signals are toggles at most 1.6 MHz at the test pattern and square waves at the core clock / 16 or
  slower). Probing RGMII (125 MHz DDR) would need 500 MHz or more and 10x passive probes with a spring
  ground; **we do not need it for Q1-Q4**.
- Probe the HUB75 header **J1**: the data pins are `C4 D4 E4 (GND) D3 F5 E3` in the LiteX table
  (`rtl/board/colorlight_5a75b_v82.lpf`, **[verify]** with the test bitstream below: the table is for
  revision 8.0, LiteX uses it unchanged for 8.2). Use the GND pin of the same header for the probe ground.
- The HUB75 outputs pass through 3.3 V to 5 V level shifters: the scope sees 5 V swings, output only. Set
  the trigger level around 2.5 V. The shifters add a delay of some nanoseconds, about equal on all
  channels; step 1 measures the difference between channels and it is subtracted later.
- Everything is loaded into SRAM (`openFPGALoader`), not flash, so a bad bitstream is gone after a power cycle.

## Signals on the pins

| Pin (LiteX name) | `top_v2` (replay from BRAM) | `top_v1` (Ethernet) |
|---|---|---|
| `probe` (C4) | high from the first byte of message `PROBE_IDX` entering the core to its `done_valid` | same |
| `dbg[0]` (D4) | toggles when a message starts entering the core | RX frame active, port A (after the RGMII input stage) |
| `dbg[1]` (E4) | toggles when the engine finishes a message | toggles when the engine finishes a message |
| `dbg[2]` (D3) | core clock / 16 | TX frame active, port B |

Toggles instead of pulses: a one-cycle pulse is 8 ns wide at 125 MHz (50 ns at 20 MHz); a toggle is a
square wave that any scope shows, and the time between two edges is the message period.

## Step 0: before touching the board

1. Confirm the board revision and the PHY chip marking (`docs/hardware/colorlight-5a-75b.md` lists both as
   unconfirmed).
2. Build the three bitstreams (from the repository root, Git Bash):

   ```
   rtl/sim/run_tests.sh top_v2                                  # writes build/sim/replay.hex
   rtl/build/build.sh top_scope_test "MODE=0"                   # pin identification
   rtl/build/build.sh top_scope_test "MODE=1"                   # skew
   cd build/sim && CORE_MHZ=20 ../../rtl/build/build.sh top_v2 "N=8"   # core at 20 MHz
   ```

   `CORE_MHZ` regenerates the PLL (`ecppll`), sets `CORE_HZ` to match (UART divisor, stats period, replay
   autostart) and uses it as the nextpnr target. N = 16 does not fit the chip; N = 8 does (89% of the logic
   cells).

## Step 1: calibrate the setup (30 minutes, no design involved)

`top_scope_test` is a counter on the 25 MHz clock and nothing else.

- **MODE 0**: each pin carries a different frequency (probe 12.2 kHz, `dbg[0]` 6.1 kHz, `dbg[1]` 3.05 kHz,
  `dbg[2]` 1.5625 MHz). This identifies the physical pins and confirms that the pin file is right.
- **MODE 1**: all four pins come from the same flop. Connect all four channels, trigger on one, and
  measure the delay of each other channel relative to it at the rising and the falling edge. That is the
  channel skew (probe, cable and level shifter). Write the numbers down; later time differences between
  channels are corrected by them.
- Measure the rise time too: if the 1.5625 MHz signal is rounded, the level shifter is the bandwidth limit,
  not the FPGA.

## Step 2: is the clock what we think (Q1, Q2 groundwork)

Load `top_v2` built with `CORE_MHZ=20`. Measure `dbg[2]` with the scope's frequency counter:
`f_core = 16 x f(dbg[2])`. It should read 20 MHz within the counter's accuracy. If it does not, the PLL
(or the 25 MHz oscillator, which is only believed to be 25 MHz, **[verify]**) is wrong and nothing below
can be trusted.

## Step 3: latency of one message (Q1)

At 20 MHz one cycle is 50 ns. In simulation (`rtl/sim/run_tests.sh top_v2`, default replay of 422
messages, `PROBE_IDX = 100`) the probe pulse is **44 cycles = 2.2 us** wide, which is the engine
latency from the first byte of message 100 to its `done_valid` (the internal counter says 43; the pulse is
one cycle longer by construction). The 20 MHz board must show the same width.

- Trigger on the rising edge of `probe`, measure the pulse width. Expected 44 x 50 ns = 2200 ns (+/- one
  cycle, +/- the skew from step 1).
- Equal: the internal counter and the simulation are right, and the latency claim in cycles is verified
  on hardware. Different by a few cycles: something differs between simulation and board (reset release,
  PLL lock, the replay start); find it before going on. Different by a large factor: a wrong clock (step 2).
- Repeat with other message kinds: `PROBE_IDX` is a parameter of `top_v2`; pick indices of an add to a new
  price, an add to an existing level, a delete, a cancel and a replace from
  `build/sim/oracle_dump.txt` (one `# <index> <type> <result>` line per message) and rebuild. The engine
  cycle table (README, "Measured") says ADD 4-5, EXEC/CANCEL/DELETE 4, REPLACE 8-9 cycles inside the
  engine, plus the parser and FIFO in front.

## Step 4: throughput (Q4)

`dbg[0]` and `dbg[1]` toggle once per message at the input and at the end of the engine. With the replay at
full rate (`GAP = 0`) the half period of `dbg[1]` is the message period. The engine alone needs 6 to 11
cycles per message (README); the ITCH messages in the replay are 19 to 36 bytes plus 2 length bytes, so the
parser (one byte per cycle, 21 to 38 cycles per message) is the limit, not the engine. The scope shows which: if the period of `dbg[0]` and `dbg[1]`
are equal and follow the byte count of the messages, the parser limits; if `dbg[1]` lags behind and the
message queue fills (`msgq_high_water` in the UART statistics), the engine does.

## Step 5: where does the clock fail (Q2, Q3)

The aim is the highest clock at which the board still produces a correct book, and which operation fails
first.

1. Build at `CORE_MHZ` = 20, 22, 24, 26, 28, 30, 35, 40 (`ecppll` picks the nearest achievable value; read
   the real one from `dbg[2]`). Each build takes a few minutes.
2. At each frequency run the replay three times (button or autostart) and read the UART statistics
   (`python/tools/uart_read.py`): the final book must equal the oracle's (`python/tools/diff_dump.py`), and
   the counters (`unknown`, `dup`, `bad_*`, `overfill`) must match the simulation's. A failing run shows up
   as a different book or counter, not as a crash.
3. Record the highest passing and the lowest failing frequency, and the temperature (the chip warms up over
   minutes; run the highest passing point again after 10 minutes).
4. At the first failing frequency, find the failing operation: rebuild with `PROBE_IDX` on messages of each
   kind and see which probe widths change or which counters differ, or use a replay with only one message
   kind (the generator can be asked for directed-only streams).

How to read the result:

| Observation | Conclusion | Next step |
|---|---|---|
| Fails within 10% of the nextpnr value (about 21-26 MHz) | The timing analysis is right; the path is long. | Pipeline between the engine and `level_book` (see below). |
| Works clearly above it (30 MHz and more) | The report is pessimistic (speed grade, placement). | Pick the clock from the board, keep a margin, record the margin. |
| Fails clearly below it | Something is not in the timing model (BRAM, PLL jitter, I/O). | Build variants: N = 4, level array without BRAM data, and see which one moves the limit. |
| Only add-new-level and replace fail first | The level array update is the limit. | Pipeline `level_book`'s compare and shift. |
| Simple deletes fail too | The BRAM read to engine path is the limit. | Register the BRAM output before the engine logic. |
| Probe width differs from 44 cycles at a passing frequency | Simulation and hardware disagree on cycle count. | Investigate before any optimisation. |

## Step 6: V1 and the wire (Q5), only after V2 works

`top_v1` takes ITCH over Ethernet and answers on port B; its TX runs on the core clock, so **the transmit
side is only a legal Ethernet signal when the core clock is the line clock** (125 MHz at 1 Gb/s). With the
core limited to roughly 20-25 MHz the TX output is not valid at 1 Gb/s. Options: a 100 Mb/s link, where
RGMII uses a 25 MHz clock (**[verify]** the RGMII timing for 10/100 Mb/s in the standard before trying;
the PHY must autonegotiate down, e.g. through a switch), or first fix the core clock. Until then the RX
side alone gives something useful:

- `dbg[0]` (RX frame active) rising to `dbg[1]` (engine done) toggle: time from the start of a received
  frame to the engine finishing the message in it. The sparse test traffic from `python/send_data.py` (one
  frame at a time) does not overflow the receive FIFO even with a slow core; bursts will (the counters
  `rxq_ovf` and `mold_gap` in the statistics show it).
- Measure the RGMII link directly only with a fast scope (see "Equipment"): probe `rx_ctl` and `rxc`
  at the PHY side, **[verify]** where those test points are on the board.

## What this plan will and will not prove

- It proves latency and clock limits of this design on this board. It does not prove the design is
  correct in general (the simulation and the oracle do that) or that the design can reach line rate.
- A latency number from the board is only quoted as hardware-measured when the pulse width, the clock from
  `dbg[2]` and the channel skew from step 1 were all recorded in the same session.

## Speed: what the data says so far

`top_v2` at N = 8, 125 MHz target, final RTL (2026-11-21): 23.6 MHz post-route. Critical path 42.4 ns:
5.05 ns BRAM clock-to-output, 9.3 ns logic, **27.6 ns routing (65%)**, ending at the clock enable of the
`level_book` registers. Utilisation is 89% of the logic cells, so routing is congested. Candidate
improvements, in the order I would try them after the scope session has shown which path really limits:

1. **Register the request bus between `book_engine` and `level_book`.** The path now goes BRAM output,
   engine decode, 8-way price compare, popcount, and the update enable of every level register in one
   cycle. A register stage in the middle roughly halves it. Costs one more cycle for adds (ADD 4-5 becomes
   5-6) and replace; the budget is 21 cycles per message.
2. **Narrower fields.** Price 32 bits and aggregate 42 bits per level, times N levels, times two sides.
   Prices relative to a base (ticks) and a 32-bit aggregate shrink the level array by about a quarter and
   relieve routing.
3. **Fewer levels (N = 8)** is already needed for the chip; it halves the compare logic against N = 16.
4. **Toolchain**: the build uses classic `abc` because `abc9` crashes on this Windows build
   (`rtl/synth_check.sh`); the Linux build of OSS CAD Suite (WSL) may allow `abc9`, which usually maps
   faster logic. A cheap experiment, no RTL change.
5. **Cycles**: merging the done and idle states saves two cycles per message; the engine is not the limit
   at the line-rate budget today.
