# Colorlight 5A-75B / 5A-75E — hardware reference

Compiled 2026-10-03 from community sources (links at the bottom). Every fact is tagged:
**[confirmed]** = stated in a source I read, **[unconfirmed]** = plausible but NOT verified —
check the schematic or the board itself before relying on it.

## Which board do I actually own?

**TODO (owner):** read the PCB silkscreen/sticker for the hardware version (v6.1 / v7.0 / v8.0 / v8.2 for
5A-75B; v6.0/v8.0 or v7.1 for 5A-75E) and the PHY chip marking, then fill in here:

- Board: `5A-75B`  Version: `v8.2` (PCB silkscreen, owner 2026-11-14)  PHY marking: read as `8211FP / OB1CSH5 / GP27` (no Realtek "8211FP" exists as far as a search
  found; most likely `8211FD` with the D misread. Re-read with a magnifier or a photo)  FPGA marking: `_____`

## Owner's board: 5A-75B v8.2 (from LiteX, fetched 2026-11-14)

Source: `litex-boards` `platforms/colorlight_5a_75b.py` (last changed 2025-01-04) and
`targets/colorlight_5a_75x.py`, plus `liteeth` `phy/parallel/rgmii/ecp5.py`. LiteX supports `--revision=8.2`
and uses **the v8.0 pinout unchanged** for it. "[LiteX]" = stated in that code. It is the best source
available, but it has not been checked on this board yet.

| Item | v8.2 value | Status |
|---|---|---|
| FPGA device | `LFE5U-25F-7BG256I`: speed grade **7** (v8.0 is grade 6), industrial temp, CABGA256 | [LiteX]; confirm against the chip marking |
| PHY | **Realtek RTL8211FD** (comment on the v8.0 Ethernet pins) | [LiteX]; **read the chip marking** before relying on it |
| Clock | 25 MHz on `P6` | [LiteX] |
| User LED (active low) | `T6` | [LiteX]: use it for the M3 frame-count blink. **Also LiteX's UART TX** ("J19 DATA_LED-"): the LED doubles as the debug UART |
| UART RX | `R7` (the button pin, "J19 KEY+") | [LiteX]; we only need TX |
| User button (active low) | `R7` | [LiteX] |
| SDRAM | 1 × M12L64322A (2M×32), not the 2×1M×16 listed below for older versions | [LiteX] (unused: BRAM-only design) |
| SPI flash | W25Q32JV (32 Mbit) | [LiteX] |

RGMII pins (both PHYs share one MDIO bus; PHY reset `R6` is commented out in LiteX):

| Signal | Port 0 (`eth 0`) | Port 1 (`eth 1`) |
|---|---|---|
| `rx_clk` (from PHY, 125 MHz) | `J1` | `M16` |
| `rx_ctl` | `J2` | `P16` |
| `rx_data[3:0]` | `K2 J3 K1 K3` | `M15 R16 L15 L16` |
| `tx_clk` (from FPGA) | `L1` | `J16` |
| `tx_ctl` | `L2` | `K14` |
| `tx_data[3:0]` | `M2 M1 P1 R1` | `K16 J15 J14 K15` |
| `mdc` / `mdio` | `R5` / `T4` (shared) | same |

RGMII clock delay, as LiteX handles it (this answers the "who adds the 2 ns" question for this board):
- **RX:** the FPGA delays `rx_ctl` and `rx_data` by **2 ns** with `DELAYG` primitives (80 taps × 25 ps,
  `DEL_MODE = "SCLK_ALIGNED"`), and then captures them with `IDDRX1F`.
- **TX:** the colorlight target passes `tx_delay = 0`, so the FPGA adds **no** TX delay. The **PHY's internal TX
  delay** must be on (RTL8211F: set by strap or register; verify).
- LiteEth reads link speed from RGMII **in-band status** (what the PHY drives on RXD between frames). Our
  design must either force 1 Gb or check that status, because at 100 Mb RGMII runs at 25 MHz.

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
- LiteX-boards (pin/clock definitions, authoritative per-revision source), fetched 2026-11-14:
  https://github.com/litex-hub/litex-boards/blob/master/litex_boards/platforms/colorlight_5a_75b.py and
  https://github.com/litex-hub/litex-boards/blob/master/litex_boards/targets/colorlight_5a_75x.py
- LiteEth ECP5 RGMII PHY (delay handling): https://github.com/enjoy-digital/liteeth/blob/master/liteeth/phy/parallel/rgmii/ecp5.py
