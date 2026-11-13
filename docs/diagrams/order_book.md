# Order book: data structures and operations

Python reference (**built**): `python/book/oracle.py`.
Hardware version (**planned**, M4): `order_map`, `order_store`, `free_list` and `level_book` from `docs/architecture.md` §6.
The two must produce the same `dump()` output for every message. That match is how the RTL gets verified.

## 1. Price-time priority by example

The best bid is the highest buy price and the best ask is the lowest sell price. Within one price, the order
that arrived first is first in the queue and gets executed first.

```mermaid
flowchart LR
    subgraph BIDS["Bids (buy) — best = highest"]
        direction TB
        B1["100.02 | agg 300 | ref7(100) → ref9(200)"]
        B2["100.01 | agg 500 | ref3(500)"]
        B3["100.00 | agg 150 | ref1(50) → ref4(100)"]
    end
    subgraph ASKS["Asks (sell) — best = lowest"]
        direction TB
        S1["100.03 | agg 200 | ref8(200)"]
        S2["100.04 | agg 700 | ref2(300) → ref5(400)"]
    end
    B1 -. "spread = 0.01" .- S1
```

Each level keeps the **aggregate qty** (the sum of its orders) and a **FIFO queue** of the orders at that price, in arrival order.

## 2. Structures in hardware (planned)

```mermaid
flowchart LR
    REF["order ref (64 bit)<br/>from E/C/X/D/U"] --> MAP["order_map<br/>hash table<br/>ref → slot"]
    MAP --> STORE
    FREE["free_list<br/>FIFO of free slots"] -- "alloc on Add" --> STORE
    STORE -- "free on remove" --> FREE
    subgraph STORE["order_store (BRAM), 1 node per slot"]
        N["side | price | qty | prev | next"]
    end
    subgraph LB["level_book[side] (registers, sorted)"]
        L0["L0 best: price, agg_qty, head, tail, count"]
        L1["L1: ..."]
        LN["L(N-1): ..."]
    end
    LB -- "head / tail slot" --> STORE
```

Why each piece exists:
- **order_map**: cancel, delete, execute and replace carry only the `ref`, so we need ref → where the order lives.
- **free_list**: BRAM has no `malloc`. A FIFO preloaded with every slot index works as an allocator that costs 1 cycle.
- **doubly linked list** (`prev`/`next`): a cancel in the middle of a queue unlinks in O(1) with no list walk.
  That keeps latency constant, which matters more here than saving the extra pointer.
- **level_book in registers**: comparing all N prices in parallel finds or inserts a level in one cycle.
  `sorted_insert` (M0) is the rehearsal for this.

## 3. A doubly linked queue at one level

```mermaid
flowchart LR
    LV["level 100.00<br/>head=s3 tail=s12"] --> S3
    S3["s3 ref1<br/>prev=∅ next=s7"] <--> S7["s7 ref4<br/>prev=s3 next=s12"]
    S7 <--> S12["s12 ref6<br/>prev=s7 next=∅"]
    LV -.-> S12
```

Unlinking `s7`: `s3.next = s12`, `s12.prev = s3`. That is two node writes and no level change except
`agg_qty` and `count`. If the removed node is the head or the tail, the level's `head`/`tail` changes instead.

## 4. Operation flow

```mermaid
flowchart TB
    MSG{"message type"}
    MSG -- "A / F" --> A1["alloc slot from free_list"] --> A2["write node (side, price, qty)"] --> A3{"level for price exists?"}
    A3 -- no --> A4["insert level (sorted)"] --> A5
    A3 -- yes --> A5["append node at level tail"] --> A6["level agg_qty += qty"] --> A7["order_map[ref] = slot"]

    MSG -- "E / C / X" --> R1["slot = order_map[ref]"] --> R2["read node"] --> R3{"n > node.qty?"}
    R3 -- yes --> ERR["error: overfill / overcancel<br/>(count, don't corrupt)"]
    R3 -- no --> R4["node.qty -= n<br/>level agg_qty -= n"] --> R5{"node.qty == 0?"}
    R5 -- no --> DONE["done"]
    R5 -- yes --> D2

    MSG -- "D" --> D1["slot = order_map[ref]"] --> D2["read node, unlink from level"] --> D3["level agg_qty -= qty"] --> D4{"level empty?"}
    D4 -- yes --> D5["remove level"] --> D6
    D4 -- no --> D6["free slot, delete order_map[ref]"]

    MSG -- "U" --> U1["D(old_ref) but remember side"] --> U2["A(new_ref, side, new price, new qty)<br/>→ back of queue"]
```

## 5. Hazards (what makes this hard in hardware)

```mermaid
sequenceDiagram
    participant M1 as msg n (cancel ref7)
    participant ST as order_store BRAM
    participant M2 as msg n+1 (execute ref7)
    M1->>ST: read node s4 (cycle t)
    M2->>ST: read node s4 (cycle t+1)
    ST-->>M1: qty=100 (t+1)
    ST-->>M2: qty=100 (t+2)  ← stale!
    M1->>ST: write qty=60 (t+2)
    Note over M2: M2 computed from 100, not 60:<br/>needs a stall or forwarding
```

Back-to-back messages that touch the **same order or the same level** must either stall until the
first write lands, or forward the new value. Picking one and justifying it is a design decision for M4.
