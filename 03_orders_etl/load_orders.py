# 03_orders_etl/load_orders.py
# etl: reads NEW and DISCONNECT orders from a json file, cleans and checks them in pandas,
# and loads only the good, new ones. bad rows go to a file with the reason.
# running the same file again loads nothing.
# run load_customers.py first: an order needs its customer in the database.
#
# setup:  pip install pandas sqlalchemy oracledb
# run:    python 03_orders_etl/load_orders.py orders_2026-12-23.json

import getpass
import os
import shutil
import sys
from datetime import datetime

import pandas as pd
from sqlalchemy import create_engine

file_name = sys.argv[1]   # the file name typed after the script name
file_path = "03_orders_etl/incoming/" + file_name

# airflow gives the password and the host in environment variables;
# when run by hand, the script asks for the password and uses localhost
password = os.environ.get("ORACLE_PASSWORD") or getpass.getpass("oracle password: ")
host = os.environ.get("ORACLE_HOST", "localhost")
engine = create_engine("oracle+oracledb://" + host + ":1521/?service_name=FREEPDB1",
                       connect_args={"user": "portfolio", "password": password})

# 1. extract: read the file, and the orders, customers and working services we already have
orders = pd.read_json(file_path, convert_dates=False)
existing = pd.read_sql("select order_id from resource_order", engine)
customers = pd.read_sql("select customer_id from customer", engine)
services = pd.read_sql("select service_id, customer_id from service where status in ('Active', 'Suspended')", engine)
print("extract:", len(orders), "rows in the file")

# 2. transform
# clean: remove spaces, use upper case
orders["order_id"] = orders["order_id"].str.strip().str.upper()
orders["customer_id"] = orders["customer_id"].str.strip().str.upper()
orders["order_type"] = orders["order_type"].str.strip().str.upper()

# text to date; "coerce" makes a missing or wrong date empty instead of stopping
orders["created_at"] = pd.to_datetime(orders["created_at"], format="%Y-%m-%d %H:%M:%S", errors="coerce")

# the service number; a file with only NEW orders may not have this column
if "service_id" not in orders:
    orders["service_id"] = None
orders["service_id"] = pd.to_numeric(orders["service_id"], errors="coerce")

# left join to services: "_merge" is "both" when the customer really has this service
orders = orders.merge(services, on=["service_id", "customer_id"], how="left", indicator=True)

# check: write a reason next to every bad row
good_id = orders["order_id"].str.fullmatch(r"RO\.\d{3}\.\d{3}\.\d{3}", na=False)
good_type = orders["order_type"].isin(["NEW", "DISCONNECT"])   # MODIFY is not handled yet
good_customer = orders["customer_id"].isin(customers["customer_id"])

# a DISCONNECT order needs a working service of this customer; a NEW order has no service yet
bad_disconnect = (orders["order_type"] == "DISCONNECT") & (orders["_merge"] != "both")
bad_new = (orders["order_type"] == "NEW") & orders["service_id"].notna()

orders["reason"] = ""
orders.loc[orders["created_at"].isna(), "reason"] = "date is missing or wrong"
orders.loc[bad_disconnect, "reason"] = "customer has no such active service"
orders.loc[bad_new, "reason"] = "NEW order must not have a service"
orders.loc[~good_customer, "reason"] = "unknown customer"   # ~ means not
orders.loc[~good_type, "reason"] = "unknown order type"
orders.loc[~good_id, "reason"] = "bad order id"

orders = orders.drop(columns="_merge")

# split: bad rows and good rows
rejected = orders[orders["reason"] != ""]
good = orders[orders["reason"] == ""].drop(columns="reason")

# keep each order once, and only if it is not in the database yet
unique = good.drop_duplicates("order_id")
new = unique[~unique["order_id"].isin(existing["order_id"])]
print("transform:", len(rejected), "rejected,", len(good) - len(unique), "duplicates,",
      len(unique) - len(new), "already in the database")

# 3. load: one transaction, so all new orders are saved or none
with engine.begin() as connection:
    new.to_sql("resource_order", connection, if_exists="append", index=False)
print("load:", len(new), "new orders")

# 4. save the bad rows and archive the file, with the date and time in the name
load_time = datetime.now().strftime("%d%m%Y_%H%M%S")
new_name = file_name.replace(".json", "_" + load_time)

if len(rejected) > 0:
    os.makedirs("03_orders_etl/rejected", exist_ok=True)
    rejected.to_csv("03_orders_etl/rejected/" + new_name + ".csv", index=False)

os.makedirs("03_orders_etl/archive", exist_ok=True)
shutil.move(file_path, "03_orders_etl/archive/" + new_name + ".json")
print("archive:", new_name + ".json")
