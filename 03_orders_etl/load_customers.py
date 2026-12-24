# 03_orders_etl/load_customers.py
# etl: reads new customers from a json file, cleans and checks them in pandas,
# and loads only the good, new ones. bad rows go to a file with the reason.
# running the same file again loads nothing.
#
# setup:  pip install pandas sqlalchemy oracledb
# run:    python 03_orders_etl/load_customers.py customers_2026-12-23.json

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

# 1. extract: read the file, and the customers we already have
customers = pd.read_json(file_path)
existing = pd.read_sql("select customer_id from customer", engine)
print("extract:", len(customers), "rows in the file")

# 2. transform
# clean: remove spaces, use upper case for the id and the type
customers["customer_id"] = customers["customer_id"].str.strip().str.upper()
customers["name"] = customers["name"].str.strip()
customers["customer_type"] = customers["customer_type"].str.strip().str.upper()

# check: write a reason next to every bad row
good_id = customers["customer_id"].str.fullmatch(r"CA\.\d{3}\.\d{3}\.\d{3}", na=False)
good_type = customers["customer_type"].isin(["B2C", "B2B"])

customers["reason"] = ""
customers.loc[customers["name"].isna(), "reason"] = "name is missing"
customers.loc[~good_type, "reason"] = "unknown customer type"   # ~ means not
customers.loc[~good_id, "reason"] = "bad customer id"

# split: bad rows and good rows
rejected = customers[customers["reason"] != ""]
good = customers[customers["reason"] == ""].drop(columns="reason")

# keep each customer once, and only if it is not in the database yet
unique = good.drop_duplicates("customer_id")
new = unique[~unique["customer_id"].isin(existing["customer_id"])]
print("transform:", len(rejected), "rejected,", len(good) - len(unique), "duplicates,",
      len(unique) - len(new), "already in the database")

# 3. load: one transaction, so all new customers are saved or none
with engine.begin() as connection:
    new.to_sql("customer", connection, if_exists="append", index=False)
print("load:", len(new), "new customers")

# 4. save the bad rows and archive the file, with the date and time in the name
load_time = datetime.now().strftime("%d%m%Y_%H%M%S")
new_name = file_name.replace(".json", "_" + load_time)

if len(rejected) > 0:
    os.makedirs("03_orders_etl/rejected", exist_ok=True)
    rejected.to_csv("03_orders_etl/rejected/" + new_name + ".csv", index=False)

os.makedirs("03_orders_etl/archive", exist_ok=True)
shutil.move(file_path, "03_orders_etl/archive/" + new_name + ".json")
print("archive:", new_name + ".json")
