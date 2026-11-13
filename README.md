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
