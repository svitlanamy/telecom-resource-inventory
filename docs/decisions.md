# Decision log

The main design choices in this project: the problem, the options, and why I chose what I did.

| # | Decision | Area |
| --- | --- | --- |
| 1 | [Slot numbers are unique within their parent](#1-slot-numbers-are-unique-within-their-parent) | Schema |
| 2 | [One active service per port, with history kept](#2-one-active-service-per-port-with-history-kept) | Schema |
| 3 | [An order's service must belong to the order's customer](#3-an-orders-service-must-belong-to-the-orders-customer) | Schema |
| 4 | [Statuses and dates must agree](#4-statuses-and-dates-must-agree) | Schema |
| 5 | [Bad rows go to error tables](#5-bad-rows-go-to-error-tables) | Migration |
| 6 | [Duplicate serial number: the first position wins](#6-duplicate-serial-number-the-first-position-wins) | Migration |
| 7 | [Checksum query: a join instead of EXISTS](#7-checksum-query-a-join-instead-of-exists) | Tuning |
| 8 | [Split the port location view with UNION ALL](#8-split-the-port-location-view-with-union-all) | Tuning |
| 9 | [A slot can be reused after a card is removed](#9-a-slot-can-be-reused-after-a-card-is-removed) | Schema |
| 10 | [Order and customer numbers come from the source system](#10-order-and-customer-numbers-come-from-the-source-system) | Schema |
| 11 | [Two sessions cannot reserve the same port](#11-two-sessions-cannot-reserve-the-same-port) | Provisioning |

## 1. Slot numbers are unique within their parent

**Problem:** a slot belongs to either a device or another card, so one of its two parent columns is always empty. A plain `UNIQUE (device_id, slot_number)` fails: Oracle treats `(NULL, 1)` and `(NULL, 1)` as duplicates, so two different cards could not both have a sub-slot 1.

**Options:**
- Separate tables for device slots and card sub-slots
- One table with function-based unique indexes

**Decision:** one table with two function-based unique indexes. Each index covers only its own kind of slot, because Oracle does not index rows where every key column is NULL. A check constraint makes sure each slot has exactly one parent.

**Why:** one table keeps the hardware tree simple to query, and the database still enforces the rule.

## 2. One active service per port, with history kept

**Problem:** a port can serve only one service at a time, but past assignments must stay for history.

**Options:**
- Store the current service on the port, which loses the history
- Check the rule in application code, which two sessions can break at the same time
- Keep an assignment table with a unique index on active rows only

**Decision:** the `service_port` table, with a unique index on `CASE WHEN assigned_to IS NULL THEN port_id END`.

**Why:** closed assignments are not in the index, so a port can have any number of them, but only one can be open.

**Known limit:** the index does not stop closed periods from overlapping. The procedures that assign ports will have to check that.

## 3. An order's service must belong to the order's customer

**Problem:** `resource_order` had separate foreign keys to `customer` and `service`. Both could be valid while the service belonged to a different customer.

**Options:**
- A trigger that compares the two customers
- Remove `customer_id` from the order, but a new order needs a customer before its service exists
- A composite foreign key

**Decision:** a composite foreign key on `(service_id, customer_id)`, which points to a new unique constraint on `service`.

**Why:** the rule is declared once, with no trigger code to maintain. Oracle skips the check while `service_id` is empty, which is what a new order needs.

## 4. Statuses and dates must agree

**Problem:** the schema accepted a completed order with no completion time, an active service with no activation date, and a disconnect order that named no service.

**Decision:** three check constraints:
- A `COMPLETED` order needs `completed_at`.
- An `ACTIVE` or `SUSPENDED` service needs `activated_at`.
- Only a `NEW` order can have no service.

**Why:** reports on activation and completion times are only right if the dates exist. The rules use columns of a single row, so a check constraint is enough.

## 5. Bad rows go to error tables

**Problem:** the legacy export contains errors: an unknown vendor name, a duplicate serial number, and ports in a slot with no card. A normal `INSERT ... SELECT` stops and undoes the whole statement at the first bad row.

**Options:**
- Filter out bad rows first, which can hide them
- Load row by row in PL/SQL and catch each error, which is slower
- DML error logging (`LOG ERRORS`)

**Decision:** DML error logging into `ERR$_` tables, followed by a reconciliation script.

**Why:** good rows load in one statement, and every rejected row is kept with its reason. The reconciliation checks that source = loaded + rejected.

| | Source | Loaded | Rejected |
| --- | --- | --- | --- |
| Devices | 50 | 49 | 1 |
| Cards | 685 | 670 | 15 |
| Ports | 27,798 | 27,642 | 156 |

## 6. Duplicate serial number: the first position wins

**Problem:** two cards in the export share a serial number. The unique constraint rejects one, but which one depended on the order Oracle read the rows. Two runs on the same data rejected different cards.

**Options:**
- Reject both cards, which also loses all 128 of their ports
- Always keep the first card by hostname and slot

**Decision:** cards are inserted in a fixed order, so the first position is loaded and the later one is rejected.

**Why:** the same input now gives the same result. The rejected card stays in the error table, so the data owner can correct the serial number. I tested this under five optimizer configurations, and the same card was rejected each time.

## 7. Checksum query: a join instead of EXISTS

**Problem:** the checksum in the reconciliation script took 1 min 43 s. Its correlated `EXISTS` ran the port location view again for each of 27,958 source ports, with about 80 million buffer gets.

**Decision:** replace `EXISTS` with a join. Each port appears once on both sides, so the result is the same.

**Result:** 12.8 seconds and about 3,300 buffer gets, with an identical checksum.

**Plans:** [before](tuning/stage1_exists.txt), [after](tuning/stage2_join.txt)

**What did not help:** fresh optimizer statistics made no difference to the time that was left. Decision 8 explains what caused it.

## 8. Split the port location view with UNION ALL

**Problem:** the checksum query still took 12.8 seconds. `v_port_location` found the device with `NVL(s.device_id, ps.device_id)` and built the slot path with `CASE`, so Oracle did not join on them early. It joined on port number alone, which produced 78 million rows, and then filtered them down to 27,802.

**Options:**
- Build the port list once in a materialized `WITH` block, which fixes only this query
- Split the view into two parts with `UNION ALL`: ports on cards in a device, and ports on modules in a sub-slot

**Decision:** split the view. Each part now joins directly on the device key.

**Why:** it fixes the cause, so any query that uses the view can benefit. `UNION ALL` cannot return a port twice, because every slot has exactly one parent (decision 1).

**Result:** 0.21 seconds, with an identical checksum. The view still returns each of the 167,352 ports exactly once.

| Version | Time | Buffer gets | Most rows in one step | Plan |
| --- | --- | --- | --- | --- |
| Correlated `EXISTS` | 1 min 43 s | about 80 million | 147 million, over 27,914 repeats | [stage 1](tuning/stage1_exists.txt) |
| Join | 12.8 s | about 3,300 | 78 million | [stage 2](tuning/stage2_join.txt) |
| Join and `UNION ALL` view | 0.21 s | about 3,600 | 167,352 | [stage 3](tuning/stage3_union_all.txt) |

**Update:** the two parts now live in `v_card_location`, which gives the address of each card, and `v_port_location` is a single join to it. The rows and the checksum are the same, and the query takes about as long (0.18 to 0.25 seconds).

**What I learned:** buffer gets alone did not show the second problem. The join version read few blocks, but spent its time on millions of rows it then threw away.

Each time comes from one normal run on the same data. The times inside the plans are longer or differ slightly, because Oracle was also measuring every step.

## 9. A slot can be reused after a card is removed

**Problem:** a slot could hold only one card, enforced with `UNIQUE (slot_id)`. Removed cards are kept and marked `DECOMMISSIONED`, but they still counted, so a replacement card could not be added to the same slot.

**Options:**
- Delete the old card, but its ports can have service and order history
- Empty its `slot_id`, which loses the record of where it was
- Count only cards that are not decommissioned

**Decision:** a unique index on `CASE WHEN status <> 'DECOMMISSIONED' THEN slot_id END`, the same technique as in decision 2. `v_card_location` also leaves out decommissioned cards, so each address still points to one card. `v_card_all` keeps them, because the migration clean-up must find them too: they still hold their slot.

**Why:** a card swap works, the history stays, and two working cards still cannot share a slot.

**Trade-off:** the old constraint also served as the index for the foreign key, so `slot_id` now needs an index of its own.

## 10. Order and customer numbers come from the source system

**Problem:** orders and customers are created in another system and arrive in daily files. With a key generated here, nothing shows that an order was already loaded, so loading a file twice could create it twice.

**Options:**
- Keep a generated number as the key and store the source number in a unique column
- Use the source number as the primary key

**Decision:** the source number is the primary key, such as `RO.010.000.000` for an order and `CA.000.001.000` for a customer. A check constraint enforces the format.

**Why:** the same order cannot be stored twice, both systems use the same number, and loading an order needs no lookup to translate the customer's number.

**Trade-off:** a text key is longer than a number, so the tables and indexes that refer to it take more space. The key also depends on the source system never changing or reusing a number.

## 11. Two sessions cannot reserve the same port

**Problem:** two people can provision orders at the same site at the same moment. Both would find the same first free port.

**Options:**
- Select a free port, then update it: both sessions can read `FREE` before either one updates it
- `select ... for update`: safe, but the second session waits until the first one commits
- `select ... for update skip locked`: the second session passes over the locked port and takes the next one

**Decision:** `for update skip locked` on the port, and `for update` on the order.

**Why:** each session gets its own port without waiting. The lock on the order stops two sessions from working on the same order.

**Result:** with one session holding its reservation for 8 seconds, a second session reserved a different port in 0.01 seconds.
