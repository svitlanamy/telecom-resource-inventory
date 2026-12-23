# Telecom resource inventory

An Oracle SQL project that models a telecom operator's network inventory: the devices, cards and ports installed at each site, the customers and services that use them, and the orders that reserve or release ports.

The setup scripts build the schema and load a generated data set of 50 sites, 250 devices, about 140,000 ports and 90,300 customers. All data is synthetic, and every run produces the same rows.

## Schema highlights

- **Nested hardware:** a slot belongs to either a device or another card, so cards can hold sub-cards.
- **Rules in the database:** constraints and function-based unique indexes enforce, for example, one active service per port and orders that match the service's customer.
- **Assignment history:** past port assignments are kept, not overwritten.

See [docs/data_model.md](docs/data_model.md) for the tables, rules and entity relationship diagram.

## Project structure

| Path | Contents |
| --- | --- |
| `00_setup/01_schema.sql` | Tables, constraints, indexes and comments |
| `00_setup/02_test_data.sql` | Generated test data, optimizer statistics and a summary |
| `docs/data_model.md` | Data model description and diagrams |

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
   docker exec -it oracle-free sqlplus inventory@//localhost/FREEPDB1
   ```

4. In SQL*Plus, run both scripts in this order:

   ```
   @/tmp/00_setup/01_schema.sql
   @/tmp/00_setup/02_test_data.sql
   ```

The second script ends with a row count for each table. To start over, run both scripts again.
