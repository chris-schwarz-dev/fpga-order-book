# Known issues (open)

Found in the review of 2026-11-20. Limitations that are design choices are in the README, "Known
limitations".

## 1. `top_v2` does not fit the ECP5-25F at N = 16, and the core misses 125 MHz (timing)

Reproduce (from `build/sim`, where `run_tests.sh` leaves `replay.hex`; `$readmemh` resolves relative to
the working directory):

```
rtl/sim/run_tests.sh top_v2          # generates build/sim/replay.hex
cd build/sim && ../../rtl/build/build.sh top_v2           # N = 16
cd build/sim && ../../rtl/build/build.sh top_v2 "N=8"     # N = 8
```

Measured 2026-11-20 (OSS CAD Suite, yosys with `abc` LUT mapping, nextpnr-ecp5 `--25k --speed 7`):

| N | LUT4 (TRELLIS_COMB) | FF | DP16KD | result |
|---|---|---|---|---|
| 16 | 28,292 / 24,288 (116%) | 8,604 (35%) | 24 / 56 | no legal placement |
| 8 | 19,690 / 24,288 (81%) | 7,068 (29%) | 24 / 56 | placed and routed, core_clk Fmax 24.9 MHz |

The constraint is 125 MHz (`CORE_HZ`, the PLL). Critical path at N = 8: 40.1 ns (14.5 ns logic, 25.6 ns
routing), from the `order_store` BRAM read port through the engine's compare (carry chain into
`m_result`) into `level_book`'s update logic, ending at the clock enable of a level register. That is a
BRAM read, a 32-bit compare and a parallel N-way level update in one cycle.

Consequences:
- The simulation cycle counts (README, "Measured") are valid as cycles; they cannot be converted to ns
  at 125 MHz until the core closes timing there.
- `top_v2.bit` built at N = 8 would run with a 125 MHz PLL and a 25 MHz-capable core: wrong results,
  not just slow ones. Either lower the PLL (`ecppll -o`, set `CORE_HZ` to match)
  or pipeline the path (register the store data before the compare, and the compare result before the
  level update).
- The LUT count grows with N because every level compares in parallel (`level_book`'s registers replace
  memories: yosys warns "Replacing memory \price with list of registers").
