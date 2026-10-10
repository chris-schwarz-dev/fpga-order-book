# Spec — `sorted_insert`  (rtl/src/prim/sorted_insert.v)  — M0 toy

**Why it exists here:** this is the heart of `level_book`: keep N price levels sorted so the best price
is always entry 0, using **parallel comparison and a shift** in one cycle instead of a loop. The toy has
keys only; the real module later adds aggregate qty and list pointers per entry.

## Parameters
`N` (number of entries, try 8), `KEY_W` (try 16). Bid-style ordering: **descending**, largest key = best
= entry 0. Add a parameter or a mirrored instance later for the ask side (ascending) — your call how.

## Ports
| Port | Dir | Meaning |
|---|---|---|
| `clk`, `rst` | in | |
| `op_valid` | in | an operation is presented this cycle |
| `op_insert` | in | 1 = find-or-insert `op_key`, 0 = remove `op_key` |
| `op_key[KEY_W-1:0]` | in | |
| `op_done` | out | operation result visible (define latency; the goal is 1 cycle) |
| `op_found` | out | key already existed (insert → no change in count) / key existed (remove) |
| `op_rejected` | out | insert when array is full and key is not present, or remove of absent key |
| `best_valid`, `best_key` | out | entry 0 and whether it exists |
| `count` | out | number of valid entries |
| `entries` (flattened) | out | read-only view of the array, for the testbench |

## Behaviour (the contract)
1. The array is always strictly descending among valid entries, with valid entries packed at the low
   indices. (This invariant is what your TB checks after **every** op.)
2. Insert of an existing key: no change, `op_found = 1`. (In the real book this will become "add qty to
   that level".)
3. Insert of a new key: placed at the correct position, lower entries shifted down by one.
4. Insert into a full array with a key **better** than the worst entry: decide the policy — drop the
   worst (the real book keeps only the top N levels!) or reject. You pick, document, and say what it
   implies for a cancel that later targets a dropped level. This is an open design problem of the whole
   project, not a toy detail.
5. Remove: entries below shift up by one; removing an absent key is rejected.
6. One operation per cycle, back-to-back, no bubble.
7. Combinational depth: report what limits your clock when N grows (synthesise N = 8, 16, 32 and note
   LUTs and the nextpnr max-frequency estimate for each — a table of three rows in your notes).

## Deliverables
- `sorted_insert.v`
- `sorted_insert_tb.v` — self-checking against a **behavioural model written in the TB or in Python**
  (your choice; a Python-generated op list + expected state dump read by the TB is the better practice
  run for M1). Random ops with a small key range so collisions/duplicates/full/empty all occur often.
- The LUT / fmax table from point 7.

## Questions to answer first
1. For one new key, how does each entry decide in parallel whether it should (a) keep its value,
   (b) take the new key, (c) take its upper neighbour's value? Write the three conditions in words.
2. What changes for the ask side?
3. Why is a register array (not BRAM) the right storage here, and at what N does that stop being true?

## Acceptance
TB passes with invariant checked after every op; policy for 'full' written down; table delivered.
