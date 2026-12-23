# Telecom resource inventory

An Oracle SQL project that models a telecom operator's network inventory: the devices, cards and ports installed at each site, the customers and services that use them, and the orders that reserve or release ports.

The setup scripts build the schema and load a generated data set of 50 sites, 250 devices, about 140,000 ports and 90,300 customers. All data is synthetic, and every run produces the same rows.

## Highlights

- **Query tuning, 1 min 43 s to 0.21 s:** I replaced a correlated `EXISTS` with a join, then rewrote a view that was creating 78 million rows. [Results and execution plans](docs/decisions.md#8-split-the-port-location-view-with-union-all)
- **Migration where every row is accounted for:** 27,802 of 27,958 legacy ports loaded, and the other 156 were logged with a reason. [Why bad rows go to error tables](docs/decisions.md#5-bad-rows-go-to-error-tables)
- **Business rules in the database:** an order cannot point to another customer's service. [How a composite foreign key does it](docs/decisions.md#3-an-orders-service-must-belong-to-the-orders-customer)
- **Same input, same result:** two runs of the migration rejected different cards, so I gave duplicates a fixed rule. [The problem and the fix](docs/decisions.md#6-duplicate-serial-number-the-first-position-wins)

All design choices are in the [decision log](docs/decisions.md), and improvements are in the [changelog](CHANGELOG.md).

## Schema

- **Nested hardware:** a slot belongs to either a device or another card, so cards can hold sub-cards.
- **Rules in the database:** constraints and function-based unique indexes enforce, for example, one active service per port and orders that match the service's customer.
- **Assignment history:** past port assignments are kept, not overwritten.

![Nine tables: device, slot, card and port for the equipment; customer, service and service_port; resource_order and order_item](docs/images/tables.png)

See [docs/data_model.md](docs/data_model.md) for the tables and rules. Both diagrams on this page, with more detail on the migrated data, are also in [docs/diagrams.html](docs/diagrams.html): download it and open it in a browser.

## Project structure

| Path | Contents |
| --- | --- |
| `00_setup/01_schema.sql` | Tables, constraints, indexes and comments |
| `00_setup/02_test_data.sql` | Generated test data, optimizer statistics and a summary |
| `01_migration/01_legacy_export.sql` | A legacy inventory export with realistic data problems |
| `01_migration/02_migrate_inventory.sql` | Cleans the export and loads devices, slots, cards and ports |
| `01_migration/03_reconcile.sql` | Checks the loaded data against the export |
| `02_discovery_feed/01_scan_feed.sql` | A small daily network scan in staging tables (section in progress) |
| `docs/data_model.md` | Data model description and diagrams |
| `docs/decisions.md` | Design decisions and the reasons for them |
| `docs/diagrams.html`, `docs/images/` | Table and data flow diagrams |
| `docs/tuning/` | Execution plans before and after tuning |
| `CHANGELOG.md` | Improvements by date |

## Setup

You need Docker. The scripts target Oracle Database 19c or later and were tested on Oracle AI Database 26ai Free.

> **Warning:** `01_schema.sql` permanently drops any existing tables with the same names (such as `CUSTOMER` and `SERVICE`). Use a dedicated database user.

1. Start Oracle, choosing your own passwords:

   ```
   docker run -d --name oracle-free -p 1521:1521 -e ORACLE_PASSWORD=<admin-password> -e APP_USER=inventory -e APP_USER_PASSWORD=<password> gvenzl/oracle-free
   ```

2. Wait until `docker logs oracle-free` shows `DATABASE IS READY TO USE!`.

3. From the project folder, copy the scripts into the container and connect. Enter the `inventory` password when asked:

   ```
   docker cp 00_setup oracle-free:/tmp/
   docker cp 01_migration oracle-free:/tmp/
   docker exec -it oracle-free sqlplus inventory@//localhost/FREEPDB1
   ```

4. In SQL*Plus, run both setup scripts in this order:

   ```
   @/tmp/00_setup/01_schema.sql
   @/tmp/00_setup/02_test_data.sql
   ```

The second script ends with a row count for each table. To start over, run both scripts again.

## Section 01: legacy migration

This section moves the inventory of an acquired network (10 sites, 50 devices) into the schema. The export is two flat text tables with problems built in: mixed vendor names and status codes, three slot path formats, duplicate rows, an unknown vendor, a repeated serial number, and ports in a slot with no card.

![Data flow: two staging tables, two cleaning views, then each row is loaded into a table or an error table, followed by reconciliation](docs/images/data_flow.png)

After the setup, run in SQL*Plus:

```
@/tmp/01_migration/01_legacy_export.sql
@/tmp/01_migration/02_migrate_inventory.sql
@/tmp/01_migration/03_reconcile.sql
```

The last script checks that every source row was either loaded or rejected with a reason:

| | Source | Loaded | Rejected | Check |
| --- | --- | --- | --- | --- |
| Devices | 50 | 49 | 1 | PASS |
| Cards | 685 | 670 | 15 | PASS |
| Ports | 27,958 | 27,802 | 156 | PASS |

It also compares port types and statuses with the export (0 mismatches) and matches a checksum of all loaded ports. The migration can be run again: it replaces its previous load.

**Known limits:** the export has no service data, so migrated ports can be `IN_USE` with no service assigned. It has no install dates either, so migrated cards get the date of the load.
