# 02_discovery_feed/load_scan.py
# It was written to practice python-SQL integration but mostly on Oracle side logic
# delta load: loads one daily scan file into the inventory,
# then moves the file to the archive folder.
# a file that was already loaded is refused, so nothing is loaded twice.
#
# setup:  pip install pandas sqlalchemy oracledb
# run:    python 02_discovery_feed/load_scan.py ports_2026-12-22.csv

import getpass
import os
import shutil
import sys
from datetime import datetime

import pandas as pd
from sqlalchemy import create_engine, text
from sqlalchemy.exc import DatabaseError

file_name = sys.argv[1]   # the file name typed after the script name
file_path = "02_discovery_feed/scans/" + file_name
archive_folder = "02_discovery_feed/archive/"

# 1. read the file into a dataframe (a table in memory); every column is text except the date
scan = pd.read_csv(file_path, dtype=str, parse_dates=["scanned_at"])

# 2. describe the database connection
# airflow gives the password and the host in environment variables;
# when run by hand, the script asks for the password and uses localhost
password = os.environ.get("ORACLE_PASSWORD") or getpass.getpass("oracle password: ")
host = os.environ.get("ORACLE_HOST", "localhost")
engine = create_engine("oracle+oracledb://" + host + ":1521/?service_name=FREEPDB1",
                       connect_args={"user": "portfolio", "password": password})

# 3. load. "begin" is one transaction: commit at the end, rollback after any error
try:
    with engine.begin() as connection:
        connection.execute(text("delete from scan_port_stg"))
        scan.to_sql("scan_port_stg", connection, if_exists="append", index=False)
        connection.execute(text("begin pkg_discovery.process_port_scan(:file_name); end;"), {"file_name": file_name})
except DatabaseError as error:
    # show only the first line of the oracle error; airflow still marks the task as failed
    sys.exit("load failed: " + str(error.orig).splitlines()[0])

print(file_name, "loaded,", len(scan), "rows")

# 4. move the file to the archive, with the date and time in its name.
#    after an error we never get here, so a bad file stays in the scans folder
load_time = datetime.now().strftime("%d%m%Y_%H%M%S")
archive_name = file_name.replace(".csv", "_" + load_time + ".csv")
os.makedirs(archive_folder, exist_ok=True)   # create the folder if it is not there
shutil.move(file_path, archive_folder + archive_name)
print("moved to", archive_folder + archive_name)
