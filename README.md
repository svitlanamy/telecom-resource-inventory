# Telecom resource inventory

An Oracle SQL project that models a telecom operator's network inventory: the devices, cards and ports installed at each site, the customers and services that use them, and the orders that reserve or release ports.

The setup scripts build the schema and load a generated data set of 50 sites, 250 devices, about 140,000 ports and 90,300 customers. All data is synthetic, and every run produces the same rows.

## Highlights

- **Query tuning, 1 min 43 s to 0.21 s:** I replaced a correlated `EXISTS` with a join, then rewrote a view that was creating 78 million rows. [Results and execution plans](docs/decisions.md#8-split-the-port-location-view-with-union-all)
- **Migration where every row is accounted for:** 27,642 of 27,798 legacy ports loaded, and the other 156 were logged with a reason. [Why bad rows go to error tables](docs/decisions.md#5-bad-rows-go-to-error-tables)
- **Business rules in the database:** an order cannot point to another customer's service. [How a composite foreign key does it](docs/decisions.md#3-an-orders-service-must-belong-to-the-orders-customer)
- **Same input, same result:** two runs of the migration rejected different cards, so I gave duplicates a fixed rule. [The problem and the fix](docs/decisions.md#6-duplicate-serial-number-the-first-position-wins)

All design choices are in the [decision log](docs/decisions.md), and improvements are in the [changelog](CHANGELOG.md).

## Schema

- **Nested hardware:** a slot belongs to either a device or another card, so cards can hold sub-cards.
- **Rules in the database:** constraints and function-based unique indexes enforce, for example, one active service per port and orders that match the service's customer.
- **Assignment history:** past port assignments are kept, not overwritten.

![Nine tables: device, slot, card and port for the equipment; customer, service and service_port; resource_order and order_item](docs/images/tables.png)

See [docs/data_model.md](docs/data_model.md) for the tables and rules. All three diagrams on this page, with more detail on the migrated data, are also in [docs/diagrams.html](docs/diagrams.html): download it and open it in a browser.

## Project structure

| Path | Contents |
| --- | --- |
| `00_setup/01_schema.sql` | Tables, constraints, indexes and comments |
| `00_setup/02_test_data.sql` | Generated test data, optimizer statistics and a summary |
| `01_migration/01_legacy_export.sql` | A legacy inventory export with realistic data problems |
| `01_migration/02_migrate_inventory.sql` | Cleans the export and loads devices, slots, cards and ports |
| `01_migration/03_reconcile.sql` | Checks the loaded data against the export |
| `02_discovery_feed/01_staging_tables.sql` | Staging table for a daily scan, and a log of loaded files (section in progress) |
| `02_discovery_feed/02_scan_views.sql` | Views that clean the scan and report broken ports in use |
| `02_discovery_feed/03_pkg_discovery.sql` | Package `pkg_discovery`: merges port statuses and logs the file |
| `02_discovery_feed/load_scan.py` | Delta load: loads one scan file, runs the merge and archives the file |
| `02_discovery_feed/scans/` | Daily port scans as CSV files, one per day |
| `03_orders_etl/incoming/` | Daily customers and orders as JSON files (section in progress) |
| `03_orders_etl/load_customers.py` | ETL in pandas: cleans and checks new customers, then loads them |
| `03_orders_etl/load_orders.py` | The same for `NEW` and `DISCONNECT` orders; also checks the customer and the service |
| `03_orders_etl/pkg_service_provisioning.sql` | Package that reserves a port, connects the service and disconnects it |
| `docs/data_model.md` | Data model description and diagrams |
| `docs/decisions.md` | Design decisions and the reasons for them |
| `docs/diagrams.html`, `docs/images/` | Table and data flow diagrams |
| `docs/tuning/` | Execution plans before and after tuning |
| `CHANGELOG.md` | Improvements by date |

## Setup

You need an Oracle database, 19c or later, and a user that can create tables, sequences, views and procedures. The scripts were tested on Oracle AI Database 26ai Free.
Start SQL*Plus from the project folder, connect as that user, and run both setup scripts in this order:

```
@00_setup/01_schema.sql
@00_setup/02_test_data.sql
```

The second script ends with a row count for each table. To start over, run both scripts again.

## Section 01: legacy migration

This section moves the inventory of an acquired network (10 sites, 50 devices) into the schema. The export is two flat text tables with problems built in: mixed vendor names and status codes, three slot path formats, duplicate rows, an unknown vendor, a repeated serial number, and ports in a slot with no card.

![Data flow: two staging tables, two cleaning views, then each row is loaded into a table or an error table, followed by reconciliation](docs/images/data_flow.png)

After the setup, run in SQL*Plus:

```
@01_migration/01_legacy_export.sql
@01_migration/02_migrate_inventory.sql
@01_migration/03_reconcile.sql
```

The last script checks that every source row was either loaded or rejected with a reason:

| | Source | Loaded | Rejected | Check |
| --- | --- | --- | --- | --- |
| Devices | 50 | 49 | 1 | PASS |
| Cards | 685 | 670 | 15 | PASS |
| Ports | 27,798 | 27,642 | 156 | PASS |

It also compares the content of cards and ports with the export (0 mismatches) and matches a checksum of all loaded ports. Run it right after the migration, because later orders change port statuses. The migration can be run again: it replaces its previous load.

**Known limits:** the export has no service data, so migrated ports can be `In-Service` with no service assigned. It has no install dates either, so migrated cards get the date of the load.

## Section 02: daily incremental load (in progress)

Each day a network scan arrives as a CSV file. Python loads one file per run; the cleaning and the merge stay in the database. Each file is one transaction, so a file with an error leaves nothing behind. A loaded file moves to `02_discovery_feed/archive/` with the load time in its name, such as `ports_2026-12-22_23122026_153000.csv`; a file with an error stays in `scans/`.

The diagram also shows the customers and orders files from `03_orders_etl`.

![Daily loads: the port scan goes through staging and a merge package; customers and orders are cleaned in Python, then the provisioning package connects or disconnects the service](docs/images/daily_loads.png)

After section 01, run in SQL*Plus:

```
@02_discovery_feed/01_staging_tables.sql
@02_discovery_feed/02_scan_views.sql
@02_discovery_feed/03_pkg_discovery.sql
```

Then in a terminal, from the project folder (the script connects as user `portfolio`; change the name in the script if yours is different):

```
pip install pandas sqlalchemy oracledb
python 02_discovery_feed/load_scan.py ports_2026-12-22.csv
python 02_discovery_feed/load_scan.py ports_2026-12-23.csv
```

Each file changes 2 ports; the counts are in `scan_load_log`. Loading the same file again stops with an error (`ORA-00001`) and changes nothing. To get the sample files back, run `git restore 02_discovery_feed/scans`. Broken ports that are reserved or in use are listed in the view `v_broken_used_port`.
