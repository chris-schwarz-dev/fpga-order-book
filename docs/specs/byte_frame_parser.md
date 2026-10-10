# Spec — `byte_frame_parser`  (rtl/src/prim/byte_frame_parser.v)  — M0 toy

**Why it exists here:** rehearsal for `moldudp64_rx`, `eth_udp_rx`, and `itch_parser`. Same skills:
byte-at-a-time FSM, **cut-through** (output starts before the frame ends), length-driven payload,
recovery from garbage. You've written UART/command FSMs in `ml_fpga`; the new part is cut-through and
resynchronisation.

## Toy frame format
```
byte 0      : 0xA5          sync marker
byte 1      : type          any value
byte 2      : len           payload length in bytes, 0..32
bytes 3..   : payload       len bytes
last byte   : chk           XOR of type, len, and all payload bytes
```
(Everything fits in one `byte_stream` with no inter-frame gap guarantee: the next `0xA5` may follow
immediately.)

## Ports
| Port | Dir | Meaning |
|---|---|---|
| `clk`, `rst` | in | |
| `in_data[7:0]`, `in_valid` | in | input bytes; `in_valid` may drop in the middle of a frame |
| `out_type[7:0]` | out | frame type, valid from the first payload byte onward |
| `out_data[7:0]`, `out_valid` | out | payload bytes, **forwarded as they arrive** (cut-through) |
| `out_first`, `out_last` | out | marks first / last payload byte of this frame |
| `frame_ok` | out | 1-cycle pulse when the checksum matched |
| `frame_bad` | out | 1-cycle pulse when the checksum failed |
| `drop_count` | out | saturating count of bad frames |

## Behaviour (the contract)
1. Bytes outside a frame (anything that is not `0xA5` while idle) are discarded silently.
2. Payload bytes leave the module **in the same or next cycle they arrive**, i.e. you do **not** buffer
   the frame and wait for the checksum. Consequence: downstream may already have consumed payload of a
   frame that later turns out bad. `frame_bad` is how downstream finds out. In your notes write what a
   downstream consumer would have to do about that — it is the same problem as bad-FCS Ethernet frames
   in cut-through designs.
3. `len = 0` is legal (no payload, checksum still checked).
4. `len > 32` is illegal: abort that frame and return to hunting for `0xA5`. Define where hunting
   restarts (right after the bad sync byte? one byte later?) and justify it.
5. Back-to-back frames with zero gap sustain 1 byte/cycle.
6. `in_valid` low mid-frame stalls the FSM without losing state.
7. After reset: idle, counters cleared, no pulses.

## Deliverables
- `byte_frame_parser.v`
- `byte_frame_parser_tb.v` — self-checking. Drive it from a TB-side frame generator, **plus** at least one
  stream built by a small Python script (`python/` — write the generator there, emit a hex/text file
  the TB reads), so TB and generator are independent. You decide what garbage to inject.
- Measure and report: cycles from first payload byte in to first payload byte out.

## Questions to answer first
1. In which state do you latch `type`, and where does it live while payload streams out?
2. What happens if the byte `0xA5` appears *inside* a payload? Does your FSM mis-resync? Why/why not?
3. What is the minimum state you need? (Name the registers.)

## Acceptance
TB passes on directed + Python-generated random streams; bug-injection check; latency number reported.
