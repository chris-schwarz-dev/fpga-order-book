# Spec + pseudocode: M6 `risk_gate` (pre-trade check) — owner writes the RTL, Claude writes the TB

Milestone **M6**. A pure combinational-check-plus-one-register block between "a strategy/host wants to send an
order" and "the order leaves the FPGA". It does not know about Ethernet or the book: it gets a request and
the current top of book, and answers pass / reject + reason **one cycle later**. Roadmap: size/price collar.
Status of the numbers below: **design proposal** (nothing in the roadmap fixes them); change them in the spec first.

## Interface
```verilog
module risk_gate #(
    parameter PRICE_W   = 32,
    parameter QTY_W     = 32,
    parameter CNT_W     = 32,
    parameter [QTY_W-1:0]   MAX_QTY    = 10_000,      // largest single order
    parameter [PRICE_W-1:0] COLLAR     = 5_000,       // max distance from the reference price, price units (1/10000 $)
    parameter [PRICE_W-1:0] MIN_PRICE  = 1,           // hard floor (price 0 is never sane)
    parameter [PRICE_W-1:0] MAX_PRICE  = 32'h000F_FFFF
)(
    input  wire             clk, rst,
    input  wire             kill,                     // 1 = reject everything (a switch, e.g. a button or a host command)
    // request
    input  wire             req_valid,
    input  wire             req_side,                 // 0 = buy, 1 = sell  (same encoding as the book)
    input  wire [PRICE_W-1:0] req_price,
    input  wire [QTY_W-1:0]   req_qty,
    // reference: current top of book (from core_top bid_*/ask_*)
    input  wire             bid_vld, ask_vld,
    input  wire [PRICE_W-1:0] bid_price, ask_price,
    // decision, 1 cycle after the request
    output reg              dec_valid,
    output reg              dec_pass,
    output reg  [3:0]       dec_reason,               // 0 = pass, see table
    output reg  [CNT_W-1:0] cnt_pass, cnt_kill, cnt_qty, cnt_price, cnt_noref, cnt_collar   // saturating
);
```

## Rules (first failing rule decides the reason, checked in this order)
| Code | Reason | Condition |
|---|---|---|
| 0 | pass | none of the below |
| 1 | KILL | `kill` |
| 2 | BAD_QTY | `req_qty == 0` or `req_qty > MAX_QTY` |
| 3 | BAD_PRICE | `req_price < MIN_PRICE` or `req_price > MAX_PRICE` |
| 4 | NO_REF | the side needs a reference price and the book has none (rule below) |
| 5 | COLLAR | farther than `COLLAR` from the reference price, in the *aggressive* direction (rule below) |

**Reference price:** a buy is compared against the best **ask**, a sell against the best **bid** (the price you
would trade at right now). If that side is empty → NO_REF.
**Collar (one-sided on purpose):** a buy must satisfy `req_price <= ask + COLLAR`; a sell
`req_price + COLLAR >= bid`. A buy far *below* the market is harmless (it just rests), a buy far *above* it is the
fat-finger that crosses the whole book. Written as additions, not `ask - COLLAR`, so nothing underflows. Think
about whether `ask + COLLAR` can overflow `PRICE_W` for your `MAX_PRICE`.

## Pseudocode
```
wire q_bad   = (req_qty == 0) | (req_qty > MAX_QTY)
wire p_bad   = (req_price < MIN_PRICE) | (req_price > MAX_PRICE)
wire has_ref = req_side ? bid_vld : ask_vld
wire [PRICE_W:0] limit_buy  = ask_price + COLLAR            # one bit wider: no overflow
wire [PRICE_W:0] limit_sell = req_price + COLLAR            # compare against bid_price
wire collar_bad = req_side ? (limit_sell < bid_price) : (req_price > limit_buy)

reason = kill ? 1 : q_bad ? 2 : p_bad ? 3 : !has_ref ? 4 : collar_bad ? 5 : 0    # priority = the table order

always @(posedge clk):
    dec_valid <= 0
    if rst: counters <= 0
    elif req_valid:
        dec_valid  <= 1
        dec_pass   <= (reason == 0)
        dec_reason <= reason
        counters: cnt_pass++ if reason == 0 else cnt_rej[reason]++     # saturating, like the other blocks
```
The gate is **not** allowed to skip the check when `kill` is set and the request is also bad: the reason shown is
KILL because of the priority order, so the counters stay explainable.

## What the TB will check (Claude writes it)
Directed: each rule at its boundary (qty 0, 1, MAX, MAX+1; price MIN-1, MIN, MAX, MAX+1; collar exactly at and one
over the limit for buy and sell; empty side; kill with a bad request). Random: a Python function with the same
table as the oracle, 1 request per cycle and with gaps; decision exactly one cycle after `req_valid`; counters
sum to the number of requests; saturation with a small `CNT_W`. Mutations: `>=` for `>`, collar on the wrong side,
`bid`/`ask` swapped, priority order swapped.

## Questions
1. Why one-sided collar and not `|req - ref| <= COLLAR`? What order would the symmetric version let through?
2. The gate has one cycle of latency. Where in the egress path does it go: before the order is formatted into a
   packet, or after? What would change in the latency table (`docs/roadmap.md` M7)?
3. The reference price comes from the book *right now*; the request was made a few cycles ago. Which race is
   that, and why is it acceptable for a collar but not for a fill decision?
4. Position limits (max net long/short) are not in this spec. What state would they need, and why does that make
   the gate no longer a "one register" block?
