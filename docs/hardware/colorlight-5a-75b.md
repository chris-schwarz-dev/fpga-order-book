# Colorlight 5A-75B / 5A-75E — hardware reference

Compiled 2026-10-03 from community sources (links at the bottom). Every fact is tagged:
**[confirmed]** = stated in a source I read, **[unconfirmed]** = plausible but NOT verified —
check the schematic or the board itself before relying on it.

## Which board do I actually own?

**TODO (owner):** read the PCB silkscreen/sticker for the hardware version (v6.1 / v7.0 / v8.0 / v8.2 for
5A-75B; v6.0/v8.0 or v7.1 for 5A-75E) and the PHY chip marking, then fill in here:

- Board: `_____`  Version: `_____`  PHY marking: `_____`  FPGA package marking: `_____`

Version matters: **pinout and PHY chip differ between versions**, and RGMII timing/delay handling
depends on the PHY.

## FPGA — Lattice ECP5 LFE5U-25F

| Item | Value | Status |
|---|---|---|
| Part | LFE5U-25F (no SERDES) | confirmed |
| Package | CABGA256 (v7.0, v8.0, v8.2, 5A-75E); CABGA381 (v6.1) | confirmed (chubby75 README) |
| LUT4 | ~24K (24,288) | confirmed (distributor listing) |
| Embedded block RAM | 1008 kbit total (56 × 18 kbit EBR, DP16KD primitive) | total confirmed; 56×18k split is from ECP5 family knowledge — [unconfirmed] |
| Max fabric frequency | ~312 MHz quoted (design-dependent, much lower in practice) | confirmed as a datasheet-style number, treat as ceiling only |
| Toolchain | yosys + nextpnr-ecp5 + prjtrellis, openFPGALoader | confirmed |

**Why BRAM size matters for this project:** 1008 kbit ≈ 126 KB total. A book of N levels × M orders
with (id, side, price, qty, seq, next-ptr) at ~96 bits/order: 4096 orders ≈ 48 KB. Fits, but the
budget is shared with FIFOs, MAC buffers, and timestamp logs. Do the arithmetic per design, don't guess.

## Ethernet

| Item | 5A-75B | 5A-75E | Status |
|---|---|---|---|
| Ports | 2 × RJ45 (1 Gb capable) | 2 × RJ45 | confirmed |
| PHY | Broadcom **B50612D** (per chubby75 5A-75B README, written about v6.1/v7.0) | v6.0/v8.0: Realtek **RTL8211FD**; v7.1: Broadcom B50612D | confirmed for those versions |
| PHY on 5A-75B **v8.0 / v8.2** | unknown | — | **[unconfirmed]** — one source says B50612D for all 5A-75B, community lore says later revisions moved to RTL8211FD. Read the chip marking. |
| MAC interface | RGMII (DDR, 4-bit @125 MHz for 1 Gb; 4-bit @25 MHz for 100 Mb) | same | consistent with LiteEth support for this board; pins [unconfirmed] |
| RGMII delay (who adds the 2 ns clk skew: PHY strap vs FPGA) | depends on PHY strapping | | **[unconfirmed]** — a LiteX commit changed the board's TX delay setting; this is a classic bring-up bug source |
| Magnetics/RJ45 | on board | | confirmed (usable as Ethernet ports without extra hardware) |

Design implication: **RGMII, not RMII.** The Tang Nano 20K plan (RMII via LAN8720 breakout) and this
board need *different PHY adapter modules*; everything behind the adapter (MAC core, parser,
matching engine) is shared.

## Memory and configuration

| Item | 5A-75B | 5A-75E | Status |
|---|---|---|---|
| SDRAM | 2 × 1M×16 (EtronTech EM636165-6G, 166 MHz, on the author's board) | v6.0/v8.0: 1 × 2M×32 (ESMT M12L64322A-5T, 200 MHz); v7.1: 2 × 1M×16 (ESMT M12L16161A-5T) | confirmed. Project goal is to **not use SDRAM** (BRAM-only book). |
| Config flash | 25Q16 (16 Mbit) SPI | 25Q32JV (32 Mbit) SPI | confirmed |

## I/O, programming, power

- **JTAG:** 1 unpopulated 4-pin header with JTAG signals + 1 unpopulated 2-pin header (GND + 3.3 V). Solder
  headers; any FT2232/FT232H/DAP-link-class adapter supported by openFPGALoader works. Confirmed.
- **HUB75 ports:** 8 (5A-75B) / 16 (5A-75E) with 3.3 V→5 V level shifters; "level shifters are wired
  output only" — those pins are **not usable as general bidirectional I/O** without hardware mods. Confirmed.
- Not a dev board: no user LEDs/buttons guaranteed per version; pin names come from community pinout
  tables. [unconfirmed per version]
- System clock oscillator: believed to be 25 MHz on the 5A-75B family. **[unconfirmed]** — verify against
  the pinout for your exact version. RGMII RX clock (125 MHz) comes from the PHY and must be treated as
  its own clock domain.

## Limits that shape the design

1. **~1 Mbit of BRAM** bounds depth × orders-per-level × symbols. Budget per design.
2. **Pinout differs by version** — keep all pin assignments in one per-version `.lpf` file; never in RTL.
3. **PHY differs by version** — keep PHY-specific init (MDIO, delay strap) in the board adapter.
4. **RX clock ≠ core clock** → async FIFO is mandatory at the RGMII boundary (hence the FIFO ladder step).
5. **Output-only level-shifted I/O** — don't plan debug buses on HUB75 pins.
6. nextpnr-ecp5 timing at 125 MHz DDR I/O needs correct IO constraints (DDR primitives `IDDRX1F`/`ODDRX1F`).

## Sources

- q3k/chubby75 — https://github.com/q3k/chubby75 (5a-75b and 5a-75e READMEs)
- trabucayre/chubby75 mirror — https://github.com/trabucayre/chubby75/blob/master/5a-75b/README.md
- Hackaday write-up — https://hackaday.com/2020/01/24/new-part-day-led-driver-is-fpga-dev-board-in-disguise/
- 1BitSquared forum thread — https://forum.1bitsquared.com/t/colorlight-5a-75b-as-a-fpga-development-platform/141
- stm32world wiki — https://stm32world.com/wiki/ColorLight_5A-75B
- LiteX-boards (pin/clock definitions, authoritative per-revision source; I could not fetch it this session — fetch it next time)
