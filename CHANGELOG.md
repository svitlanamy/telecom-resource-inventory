# Changelog

Improvements to the project, newest first. The reasons behind the bigger choices are in [docs/decisions.md](docs/decisions.md).

## 2026-12-23

### Network discovery feed (section 02)

**Added**
- A merge that updates port statuses from the daily scan: `Free` to `Faulty` when a port breaks, and back when it works again. Reserved and used ports are never changed; the broken ones are listed in a report. On the sample scan, the first run changes 2 ports and the second run changes 0.
- Two daily port scans as CSV files, the input for the incremental load.
- `load_scan.py`: a Python delta load, one CSV file per run. Row counts are logged, a file that was already loaded is refused, and a loaded file moves to an archive folder.

**Changed**
- The daily scan now arrives as CSV files instead of being generated in SQL. The load covers port statuses.
- The port status logic is in a package, `pkg_discovery`, with one public procedure that Python calls.

### Orders and customers

**Added**
- Sample JSON files with a day of new customers and orders, including typical data problems.
- `load_customers.py`: an ETL script that cleans and checks customers in pandas and loads only new ones. Bad rows go to a file with the reason. From the sample file, 3 of 6 rows are loaded.
- `load_orders.py`: the same steps for `NEW` and `DISCONNECT` orders. It also checks that the customer exists, that a service to disconnect is active and belongs to that customer, and that the date is valid. From the sample file, 5 of 13 rows are loaded.
- `pkg_service_provisioning`: `reserve_port` finds a free port and creates the service; `complete_order` sets the port to `In-Service`, activates the service and closes the order; `disconnect_service` frees the port and keeps the assignment as history.

**Changed**
- The primary keys of orders and customers are now the source system's numbers, such as `RO.010.000.000` and `CA.000.001.000`.

### Airflow

**Added**
- A Docker image with Airflow 3.4.1 and the Oracle driver, and a compose file that starts it for this project. The password stays in a local `.env` file.
- `daily_inventory_load`: a DAG that runs the three daily loads in order for a chosen date. A missing file is skipped, and a failed step stops the next ones.
- The DAG runs every day at 07:00 and exports both reports to CSV after the loads.

**Changed**
- A scan file that was already loaded is refused with a clear message, `ORA-20002`, that says when it was loaded.

### Sample data

**Added**
- Files for one more day, 24 December: a port that broke the day before is repaired, another one breaks, and two corrected rows from the day before are loaded.

### Python scripts

**Changed**
- The five scripts read the password and the database host from the environment variables `ORACLE_PASSWORD` and `ORACLE_HOST`, so a scheduler can run them. By hand, they still ask for the password and use `localhost`.

### Reports

**Added**
- `v_free_ports_by_site`: total, used, broken and free ports for each site and port type, with the same rules as `reserve_port`. The report lists the 10 sites with the smallest share of free ports.
- `export_report.py`: saves the report as a CSV file for a dashboard.
- `v_services_by_month`: new, disconnected and active services per month. A window function makes the running total, and a check compares it with the `service` table.
- `export_services.py`: saves that report as a CSV file.
- A [Tableau dashboard](https://public.tableau.com/app/profile/svitlana.mykhailenko/viz/Telecomservicesdashboard/Dashboard1) of the service base: active services now, growth since 2019, and new and disconnected services on one scale, with a filter by customer type.

### Migration checks

**Added**
- The reconciliation compares the type, model, serial number and status of every loaded card with the export: 0 mismatches.

**Changed**
- The checksum check prints the full numbers and `PASS` or `FAIL`.
- `v_port_location` is created in `02_migrate_inventory.sql`, because later sections use it too.

### Documentation

**Added**
- A diagram of the daily loads: port scan, customers and orders.

**Changed**
- The table and migration diagrams show the current keys, table names and statuses.

### Names and values

**Changed**
- The table that translates legacy values is now `dict_map_src_target_value`.
- Device roles are `CAN` (copper access node) and `EC` (edge concentrator). Hardware statuses are easier to read: devices and cards are `Installed`, ports are `Free`, `Reserved`, `In-Service` or `Faulty`, and removed cards are `Not Available`. Order and service statuses follow the same style, such as `In-Progress` and `Active`.

### Test data

**Changed**
- The Huawei copper nodes are now the MA5600T, which takes VDSL2 boards; the MA5800 is a fiber platform. They have 16 service slots instead of 17, and SCUN control boards with 4 x 1GE ports instead of 8 x 10GE.
- The migration now loads 27,642 of 27,798 ports; the other 156 are still logged with a reason. The tuning results in decisions 7 and 8 were measured before this change.
- The daily scan uses sites 034 and 030 instead of 002 and 018, because the new port numbering moved the services to other ports.

## 2026-12-22

### Network discovery feed (section 02)

**Added**
- A small daily network scan in staging tables, with one example for each kind of change.

**Changed**
- A slot can be used again after its card is decommissioned. The old card keeps its row and history.

### Legacy migration (section 01)

**Added**
- A legacy inventory export with realistic data problems, a migration into the inventory tables, and a reconciliation script. Loaded 27,802 of 27,958 ports; the other 156 are logged with a reason.
- Optimizer statistics are refreshed after the migration.
- `v_port_location` has a `port_name` in slot/sub-slot/port order, such as `10GE 1/0/2`.

**Changed**
- Finding a card by hostname and path is now in one view, `v_card_location`. Loading ports needs one join to find the card instead of five. The clean-up before a re-run uses `v_card_all`, which also includes decommissioned cards, so a re-run works after a card has been decommissioned.
- Removed two reconciliation checks that repeated others; the remaining four cover the same ground.
- The reconciliation checksum went from 1 min 43 s to 0.21 s in two steps: a join instead of a correlated `EXISTS` (12.8 s), then a port location view split with `UNION ALL` (0.21 s). The [execution plans](docs/tuning/) are saved.
- `01_schema.sql` also drops the tables created by the migration, so the whole project can be rebuilt from the start.

**Fixed**
- When two cards share a serial number, the same one is now rejected on every run.
- The export script called `ORA_HASH` directly in PL/SQL, where it is not available. It now runs in SQL.

### Schema and test data (section 00)

**Added**
- The service on an order must belong to the order's customer.
- `MODIFY` and `DISCONNECT` orders must name a service.
- Completed orders must have a completion time, and active or suspended services an activation date.
- The setup script stops at the first error and warns that it drops existing tables.

**Fixed**
- Test data: 14,231 port assignments started before their card was installed. Cards are now installed before the first service starts.
- Test data: 18 modules were older than the card they plug into. Modules now use their parent card's install date.
