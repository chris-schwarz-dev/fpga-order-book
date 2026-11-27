# Diagrams: how this design works

These are Mermaid diagrams, and GitHub renders them inline. They show **this project's** design. They are
not a general textbook (the deeper theory notes live in the separate `pi-learning` vault).

| File | What it explains |
|---|---|
| [ethernet.md](ethernet.md) | How a market-data packet is layered (Ethernet → IPv4 → UDP → MoldUDP64 → ITCH), how we build/parse it, and cut-through receive with a late FCS check |
| [itch.md](itch.md) | The ITCH 5.0 messages we use, what each one does to the book, and the life cycle of one order |
| [order_book.md](order_book.md) | Book data structures (order map, order store, price levels, linked lists), price-time priority, and the steps of each operation |
| [fpga_pipeline.md](fpga_pipeline.md) | The RTL pipeline, clock domains, async FIFO, the frame parser FSM, and where the latency timestamps are taken |

Status tags are used in every diagram:
- **built**: code exists and has tests
- **planned**: specified in `docs/architecture.md`, not written yet

Primary sources (in `docs/reference/`):
- `itch-5.0-spec.pdf`: Nasdaq TotalView-ITCH 5.0
- `moldudp64-spec.pdf`: MoldUDP64 v1.00 (not included, see README.md in this folder)
