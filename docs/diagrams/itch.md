# ITCH 5.0: what the feed says and what the book does with it

ITCH is the exchange **telling** you about its book. Every message is a fact that has already happened
(an order was added, executed, cancelled). A feed handler copies those facts into its own copy of the book.
Offsets below were checked against `docs/reference/itch-5.0-spec.pdf` (2026-11-13).

## 1. Message subset we decode

Every message starts with the same 11-byte header: `type(1) locate(2) tracking(2) timestamp(6)`.
`locate` identifies the stock, so a per-symbol filter needs only bytes 1..2.

```mermaid
classDiagram
    class Header {
        type : char  [0]
        locate : u16  [1..2]
        tracking : u16  [3..4]
        timestamp : u48 ns since midnight  [5..10]
    }
    class A_AddOrder {
        36 B
        ref : u64 [11]
        side : B/S [19]
        shares : u32 [20]
        stock : alpha8 [24]
        price : u32 x1e-4 [32]
    }
    class F_AddOrderMPID {
        40 B
        A fields + attribution : alpha4 [36]
    }
    class E_Executed {
        31 B
        ref : u64 [11]
        shares : u32 [19]
        match : u64 [23]
    }
    class C_ExecutedWithPrice {
        36 B
        E fields + printable : Y/N [31]
        price : u32 [32]
    }
    class X_Cancel {
        23 B
        ref : u64 [11]
        shares : u32 [19]
    }
    class D_Delete {
        19 B
        ref : u64 [11]
    }
    class U_Replace {
        35 B
        old_ref : u64 [11]
        new_ref : u64 [19]
        shares : u32 [27]
        price : u32 [31]
    }
    Header <|-- A_AddOrder
    A_AddOrder <|-- F_AddOrderMPID
    Header <|-- E_Executed
    E_Executed <|-- C_ExecutedWithPrice
    Header <|-- X_Cancel
    Header <|-- D_Delete
    Header <|-- U_Replace
```

Any other type (`S`, `R`, `H`, `P`, `Q`, ...) is **skipped using its length**, never decoded. One exception:
`R` (Stock Directory) is used by `itch/replay.py` to learn which `locate` belongs to a stock symbol.

## 2. Effect of each message on the book

```mermaid
flowchart LR
    A["A / F<br/>Add"] --> ADD["new order at back of<br/>its price level queue"]
    E["E<br/>Executed"] --> RED["reduce shares of ref<br/>(remove if 0)"]
    C["C<br/>Executed w/ price"] --> RED
    X["X<br/>Cancel (partial)"] --> RED
    D["D<br/>Delete"] --> DEL["remove order completely"]
    U["U<br/>Replace"] --> REP["remove old_ref,<br/>add new_ref at new price/qty<br/>same side, BACK of queue"]
```

Things that are easy to get wrong:
- Only **Add** carries side and price. E/C/X/D/U carry just the order `ref`, so the book has to look the
  order up (this is why `order_map` exists in hardware).
- **C** carries the *print* price. The order itself stays at its book price.
- **U** keeps the side and loses time priority (it goes to the back of the queue), even if the price is unchanged.

## 3. Life cycle of one order

```mermaid
stateDiagram-v2
    [*] --> Live : A / F (ref)
    Live --> Live : E / C / X  partial (shares left > 0)
    Live --> [*] : E / C / X  to zero
    Live --> [*] : D
    Live --> Replaced : U (old_ref)
    Replaced --> [*] : old_ref is dead
    note right of Replaced
        U also creates a NEW order (new_ref)
        that starts its own life in "Live"
    end note
```

## 4. How the feed reaches us

```mermaid
sequenceDiagram
    participant EX as Exchange matching engine
    participant FEED as ITCH feed (MoldUDP64 multicast)
    participant FH as Our feed handler (FPGA)
    participant BOOK as Our book copy

    EX->>FEED: event (add / exec / cancel ...)
    FEED->>FH: Mold packet seq=N, count=k, k ITCH msgs
    FH->>FH: check seq == expected (else gap: count it)
    loop each of k messages
        FH->>BOOK: apply message
    end
    Note over FEED,FH: count = 0: heartbeat (carries next expected seq)<br/>count = 0xFFFF: end of session
```

Sequence numbers count **messages**, not packets: the next packet's `seq` = this `seq + count`. A jump
means lost messages. A real system re-requests them; ours counts the gap and flags it (M4).
