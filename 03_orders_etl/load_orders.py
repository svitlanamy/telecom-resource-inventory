# 03_orders_etl/load_orders.py
# etl: reads new orders from a json file, cleans and checks them in pandas,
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

password = getpass.getpass("oracle password: ")
engine = create_engine("oracle+oracledb://localhost:1521/?service_name=FREEPDB1",
                       connect_args={"user": "portfolio", "password": password})

# 1. extract: read the file, and the orders and customers we already have
orders = pd.read_json(file_path, convert_dates=False)
existing = pd.read_sql("select order_id from resource_order", engine)
customers = pd.read_sql("select customer_id from customer", engine)
print("extract:", len(orders), "rows in the file")

# 2. transform
# clean: remove spaces, use upper case
orders["order_id"] = orders["order_id"].str.strip().str.upper()
orders["customer_id"] = orders["customer_id"].str.strip().str.upper()
orders["order_type"] = orders["order_type"].str.strip().str.upper()

# text to date; "coerce" makes a missing or wrong date empty instead of stopping
orders["created_at"] = pd.to_datetime(orders["created_at"], format="%Y-%m-%d %H:%M:%S", errors="coerce")

# check: write a reason next to every bad row
good_id = orders["order_id"].str.fullmatch(r"RO\.\d{3}\.\d{3}\.\d{3}", na=False)
good_type = orders["order_type"] == "NEW"   # MODIFY and DISCONNECT also need a service, not handled yet
good_customer = orders["customer_id"].isin(customers["customer_id"])

orders["reason"] = ""
orders.loc[orders["created_at"].isna(), "reason"] = "date is missing or wrong"
orders.loc[~good_customer, "reason"] = "unknown customer"   # ~ means not
orders.loc[~good_type, "reason"] = "order type is not NEW"
orders.loc[~good_id, "reason"] = "bad order id"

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
