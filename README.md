# Telecom resource and service inventory

An Oracle SQL project that models a telecom operator's resource and service inventory: the devices, cards and ports installed at each site, the customers and services that use them, and the orders that reserve or release ports.

The setup scripts build the schema and load a generated data set of 50 sites, 250 devices, about 140,000 ports and 90,300 customers. All data is synthetic, and every run produces the same rows.

[![Tableau dashboard: 84,870 active services, a line that grows from 2019 to 2026, and monthly bars with new services above zero and disconnected services below](docs/images/services_dashboard.png)](https://public.tableau.com/app/profile/svitlana.mykhailenko/viz/Telecomservicesdashboard/Dashboard1)

**[Open the live dashboard on Tableau Public](https://public.tableau.com/app/profile/svitlana.mykhailenko/viz/Telecomservicesdashboard/Dashboard1)**

## Highlights

- **Live Tableau dashboard:** 84,870 active services and their growth since 2019, built on a SQL view with a running total. [See how it works](#dashboard-how-the-service-base-grows)
- **Query tuning, 1 min 43 s to 0.21 s:** I replaced a correlated `EXISTS` with a join, then rewrote a view that was creating 78 million rows. [Results and execution plans](docs/decisions.md#8-split-the-port-location-view-with-union-all)
- **Migration where every row is accounted for:** 27,642 of 27,798 legacy ports loaded, and the other 156 were logged with a reason. [Why bad rows go to error tables](docs/decisions.md#5-bad-rows-go-to-error-tables)
- **Daily loads with Python and SQL:** pandas loads CSV and JSON files, and PL/SQL packages update the inventory. Loading a file twice changes nothing, and every bad order or customer is saved with a reason. [How the daily load works](#section-02-daily-incremental-load)
- **From an order to a working service:** one package reserves a port, connects the service and disconnects it, and two sessions can never reserve the same port. [How row locks prevent it](docs/decisions.md#11-two-sessions-cannot-reserve-the-same-port)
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

<details>
<summary>Show all files and folders</summary>

| Path | Contents |
| --- | --- |
| `00_setup/01_schema.sql` | Tables, constraints, indexes and comments |
| `00_setup/02_test_data.sql` | Generated test data, optimizer statistics and a summary |
| `01_migration/01_legacy_export.sql` | A legacy inventory export with realistic data problems |
| `01_migration/02_migrate_inventory.sql` | Cleans the export and loads devices, slots, cards and ports |
| `01_migration/03_reconcile.sql` | Checks the loaded data against the export |
| `02_discovery_feed/01_staging_tables.sql` | Staging table for a daily scan, and a log of loaded files |
| `02_discovery_feed/02_scan_views.sql` | Views that clean the scan and report broken ports in use |
| `02_discovery_feed/03_pkg_discovery.sql` | Package `pkg_discovery`: merges port statuses and logs the file |
| `02_discovery_feed/load_scan.py` | Delta load: loads one scan file, runs the merge and archives the file |
| `02_discovery_feed/scans/` | Daily port scans as CSV files, one per day |
| `03_orders_etl/incoming/` | Daily customers and orders as JSON files |
| `03_orders_etl/load_customers.py` | ETL in pandas: cleans and checks new customers, then loads them |
| `03_orders_etl/load_orders.py` | The same for `NEW` and `DISCONNECT` orders; also checks the customer and the service |
| `03_orders_etl/pkg_service_provisioning.sql` | Package that reserves a port, connects the service and disconnects it |
| `04_reports/free_ports_by_site.sql` | Report: how many ports each site can still sell |
| `04_reports/export_report.py` | Exports the report to a CSV file |
| `04_reports/services_by_month.sql` | Report: new, disconnected and active services per month |
| `04_reports/export_services.py` | Exports that report to a CSV file for the Tableau dashboard |
| `05_airflow/` | Airflow in Docker with the Oracle driver, to schedule the daily loads |
| `05_airflow/dags/daily_inventory_load.py` | DAG that loads the port scan, customers and orders of one day, then exports the reports |
| `docs/data_model.md` | Data model description and diagrams |
| `docs/decisions.md` | Design decisions and the reasons for them |
| `docs/diagrams.html`, `docs/images/` | Table and data flow diagrams |
| `docs/tuning/` | Execution plans before and after tuning |
| `CHANGELOG.md` | Improvements by date |

</details>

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

## Section 02: daily incremental load

Three files arrive each day: a network scan of the ports (CSV), new customers and new orders (JSON). Python with pandas reads the files, and PL/SQL packages update the inventory.

![Daily loads: the port scan goes through staging and a merge package; customers and orders are cleaned in Python, then the provisioning package connects or disconnects the service](docs/images/daily_loads.png)

### Port scan: load first, clean in the database

`load_scan.py` copies one file into a staging table as it is. The package `pkg_discovery` cleans the rows, updates the port statuses and writes the row counts to `scan_load_log`.

- A port changes from `Free` to `Faulty` when it breaks, and back when it works again. Reserved and used ports are never changed; the broken ones are listed in the view `v_broken_used_port`.
- Each file is one transaction, so a file with an error leaves nothing behind.
- Loading the same file again stops with a clear error (`ORA-20002`, with the date of the first load) and changes nothing.

Each sample file has 88 rows and changes 2 ports.

### Customers and orders: clean in Python, then load

`load_customers.py` and `load_orders.py` clean and check the rows in pandas, and load only the good, new ones. Every rejected row is saved to a file with the reason, such as `unknown customer` or `customer has no such active service`.

| Sample file | Rows | Loaded | Rejected | Duplicates | Already loaded |
| --- | --- | --- | --- | --- | --- |
| Customers, 23 December | 6 | 3 | 1 | 1 | 1 |
| Orders, 23 December | 13 | 5 | 6 | 1 | 1 |
| Customers, 24 December | 6 | 3 | 1 | 1 | 1 |
| Orders, 24 December | 8 | 4 | 2 | 1 | 1 |

Two rows rejected on the first day, a customer with an unknown type and an order without a date, come back corrected on the second day and are loaded.

### From an order to a working service

The package `pkg_service_provisioning` carries out the loaded orders. Each step changes the order, the service and the port in one transaction:

| Step | Order | Service | Port |
| --- | --- | --- | --- |
| `reserve_port` | `New` to `In-Progress` | `Pending` | `Free` to `Reserved` |
| `complete_order` | `Completed` | `Active` | `In-Service` |
| `disconnect_service` | `New` to `Completed` | `Disconnected` | `In-Service` to `Free` |

A disconnected port can be used again, and its old assignment stays as history. Two sessions [cannot reserve the same port](docs/decisions.md#11-two-sessions-cannot-reserve-the-same-port).

### The daily run with Airflow

The Airflow DAG `daily_inventory_load` runs the three load scripts in order for a chosen date. If a file is missing, its step is skipped. If a step fails, the next ones do not run.

![Airflow page of the DAG daily_inventory_load with its five steps and three runs: two are green, and in the last one load_scan is red and the next steps did not run](docs/images/airflow_dag.png)

The red run shows the protection at work: the scan file of that day was already loaded, so the database refused it with `ORA-20002`, and the next steps did not start.

After the loads, two more steps export the reports to CSV files. The DAG runs every day at 07:00 New York time, and it can also be started by hand for any date.

### Run it

<details>
<summary>Show the commands</summary>

After section 01, run in SQL*Plus:

```
@02_discovery_feed/01_staging_tables.sql
@02_discovery_feed/02_scan_views.sql
@02_discovery_feed/03_pkg_discovery.sql
@03_orders_etl/pkg_service_provisioning.sql
```

Then in a terminal, from the project folder. The scripts ask for the password and connect as user `portfolio`; change the name in the scripts if yours is different. Load customers before orders, because an order needs its customer.

```
pip install pandas sqlalchemy oracledb
python 02_discovery_feed/load_scan.py ports_2026-12-22.csv
python 02_discovery_feed/load_scan.py ports_2026-12-23.csv
python 03_orders_etl/load_customers.py customers_2026-12-23.json
python 03_orders_etl/load_orders.py orders_2026-12-23.json
python 02_discovery_feed/load_scan.py ports_2026-12-24.csv
python 03_orders_etl/load_customers.py customers_2026-12-24.json
python 03_orders_etl/load_orders.py orders_2026-12-24.json
```

Then connect one of the new orders and carry out a disconnect in SQL*Plus:

```
exec pkg_service_provisioning.reserve_port('RO.010.094.800', 'SITE-001', 'INTERNET', 100)
exec pkg_service_provisioning.complete_order('RO.010.094.800')
exec pkg_service_provisioning.disconnect_service('RO.010.094.808')
commit;
```

A loaded file moves to an `archive` folder with the load time in its name, such as `ports_2026-12-22_23122026_153000.csv`. To get the sample files back, run `git restore 02_discovery_feed/scans 03_orders_etl/incoming`.

To run the loads with Airflow instead, go to the folder `05_airflow`, copy `env.example` to `.env` and write your password there. Then start it:

```
docker compose up -d --build
```

Open http://localhost:8081, choose `daily_inventory_load`, click Trigger and set `load_date`.

</details>

## Report: free ports by site

The view `v_free_ports_by_site` shows how many ports each site can still sell. It uses the same rules as `reserve_port`, so a free port on a faulty card counts as broken, not free.

After section 01, run in SQL*Plus:

```
@04_reports/free_ports_by_site.sql
```

It lists the 10 sites with the smallest share of free ports for each port type. The first two of each, right after the migration:

| Port type | Site | Total | Used | Broken | Free | Free % |
| --- | --- | --- | --- | --- | --- | --- |
| 10GE | SITE-103 | 60 | 40 | 8 | 12 | 20.0 |
| 10GE | SITE-102 | 40 | 27 | 0 | 13 | 32.5 |
| VDSL2 | SITE-043 | 2,688 | 1,770 | 4 | 914 | 34.0 |
| VDSL2 | SITE-019 | 2,688 | 1,764 | 5 | 919 | 34.2 |

## Dashboard: how the service base grows

The Tableau dashboard [at the top of this page](#telecom-resource-and-service-inventory) shows the active services now, their growth since 2019, and the new and disconnected services per month. One filter switches all three between B2B and B2C.

- **Running total in SQL:** the view `v_services_by_month` counts active services with a window function, `sum(...) over (order by month)`. It keeps a row for months without events, so the line has no gaps.
- **One scale:** new and disconnected services share one axis, so the chart shows the real size of losses next to growth.

To refresh the data, run the report in SQL*Plus:

```
@04_reports/services_by_month.sql
```

Its last query compares the running total with the `service` table, and both numbers must be the same. Then export the data for Tableau:

```
python 04_reports/export_services.py
```
