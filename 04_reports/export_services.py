# 04_reports/export_services.py
# exports the services by month report to a csv file for the tableau dashboard.
# running it again replaces the file with the current numbers.
# run services_by_month.sql first: it creates the views.
#
# setup:  pip install pandas sqlalchemy oracledb
# run:    python 04_reports/export_services.py

import getpass
import os

import pandas as pd
from sqlalchemy import create_engine

file_path = "04_reports/services_by_month.csv"

# airflow gives the password and the host in environment variables;
# when run by hand, the script asks for the password and uses localhost
password = os.environ.get("ORACLE_PASSWORD") or getpass.getpass("oracle password: ")
host = os.environ.get("ORACLE_HOST", "localhost")
engine = create_engine("oracle+oracledb://" + host + ":1521/?service_name=FREEPDB1",
                       connect_args={"user": "portfolio", "password": password})

# 1. read the view; the calculations are already done in sql
report = pd.read_sql("select * from v_services_by_month order by month, service_type, customer_type, bandwidth_mbps", engine)
print("read:", len(report), "rows")

# 2. save it as csv
report.to_csv(file_path, index=False)
print("saved:", file_path)
