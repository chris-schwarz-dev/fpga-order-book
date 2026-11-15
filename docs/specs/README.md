# Module specs — index and build order

One file per module, or per small group of modules. Each spec has: the job, the interface, **pseudocode**,
the test vectors / testbench plan, and questions to answer before writing code. The owner writes the
RTL, the testbenches and most tools. Specs say *what*, and the pseudocode gets close to *how*.

**Pseudocode convention (RTL specs from M4 on):** a near-Verilog skeleton. The `module` header, ports with
widths, declarations and submodule instances are real Verilog. Inside the `always` blocks, lines are
pseudocode to translate: `inc(c)` = saturating increment (`if (c != CNT_MAX) c <= c + 1`),
`a <= b; c <= d` on one line = separate statements, `#` starts a comment.

Status: **done** = RTL/code + TB pass in `rtl/sim/run_tests.sh` / pytest; **RTL** = RTL written and
checked by a scratch sim, owner TB missing; **spec** = only this spec exists.

## Build order
| # | Milestone | Spec | Files | Status |
|---|---|---|---|---|
| 1 | M0 | `sync_fifo.md`, `async_fifo.md`, `byte_frame_parser.md`, `sorted_insert.md` | `rtl/src/prim/` | done |
| 2 | M1 | `codec.md` | `python/itch/codec.py` | done |
| 3 | M2 | `frames.md` | `python/net/frames.py` | done |
| 4 | M3 (sim) | `eth_mac_rx.md` | `crc32_byte.v`, `eth_mac.v` | done |
| 5 | M3 | `sender.md` | `python/send_data.py` | spec |
| 6 | M4 | `itch_parser.md` | `itch_parser.v` + `parser_vectors.py` + TB | RTL |
| 7 | M4 | `order_map.md` | `order_map.v` + `order_map_model.py` + TB | spec |
| 8 | M4 | `level_book.md` | `level_book.v` + TB | RTL |
| 9 | M4 | `order_store.md` | `free_list.v`, `order_store.v` + TBs | RTL |
| 10 | M4 | `book_engine.md` | `book_engine.v` + TB | spec |
| 11 | M4 | `core_top.md` | `core_top.v`, `core_tb.v`, `hexgen.py`, `diff_dump.py` | spec |
| 12 | M4 | `moldudp64_rx.md` | `moldudp64_rx.v` + `mold_vectors.py` + TB | spec |
| 13 | M3 (board) | `m3_hello_wire.md` | `rgmii_rx_phy.v`, `stats_uart.v`, `top_m3.v`, `.lpf`, `build.sh`, `uart_read.py` | spec |
| 14 | M3 / M7 | `eth_udp_rx.md` | `eth_udp_rx.v` + `udp_vectors.py` + TB | spec |
| 15 | M5 | `top_v2.md` | `replay_bram.v`, `ts_counter.v`, `latency_readout.v`, `top_v2.v` | spec |

M3 on the board (row 13) can happen any time after the yosys LUT-mapping problem is fixed. It is
independent of the M4 core and de-risks the hardware early (roadmap).

## Not specced yet (on purpose)
These depend on numbers or decisions that M4/M5 produce. Writing them now would mean guessing.
- **M6 `risk_gate`**: needs decision 0.1 (book builder vs matching engine), and what it gates.
- **M7 TX side** (`event_formatter`, `eth_mac_tx`/`udp_tx`, `rgmii_tx_phy`) and the RX→core
  `async_fifo` hookup: needs the event format and the port-B decision (`roadmap.md`).
- **M4b `match_unit`**: only if decision 0.1 becomes (b).
- **M8** Tang Nano 20K RMII adapter: optional.

## How the pieces connect
```
M3:  RGMII pins -> rgmii_rx_phy -> eth_mac -> eth_udp_rx -> counters -> stats_uart -> UART
M4:  (sim) bytes -> itch_parser -> msg_fifo -> book_engine{order_map, order_store, free_list, level_book x2}
                                                     -> dump per message == Python oracle
M5:  replay_bram -> core_top -> latency_readout + book -> stats_uart -> UART   (board, one clock)
M7:  M3 chain -> moldudp64_rx -> async_fifo -> core_top -> events -> TX chain -> port B
```
