# 05_airflow/dags/daily_inventory_load.py
# runs the three daily loads in order: port scan, customers, orders,
# then exports the two reports to csv files

import pendulum
from airflow.providers.standard.operators.bash import BashOperator
from airflow.sdk import DAG, Param


# the date you choose in the trigger window, or the date of the run if it is empty
load_date = "{{ params.load_date or ds }}"


def load_task(name, script, folder, file_name):
    # "exit 99" means: no file for this day, so airflow marks the task as skipped
    return BashOperator(
        task_id=name,
        cwd="/project",
        bash_command=f"test -f {folder}/{file_name} || exit 99; python {script} {file_name}",
        trigger_rule="none_failed",   # run after a skipped task, but not after a failed one
    )

with DAG(
    dag_id="daily_inventory_load",
    schedule="0 7 * * *",   # every day at 07:00
    start_date=pendulum.datetime(2026, 12, 23, tz="America/New_York"),
    catchup=False,          # do not run all the missed days
    max_active_runs=1,
    params={"load_date": Param(None, type=["null", "string"], format="date")},
):
    load_scan = load_task("load_scan", "02_discovery_feed/load_scan.py",
                          "02_discovery_feed/scans", f"ports_{load_date}.csv")
    load_customers = load_task("load_customers", "03_orders_etl/load_customers.py",
                               "03_orders_etl/incoming", f"customers_{load_date}.json")
    load_orders = load_task("load_orders", "03_orders_etl/load_orders.py",
                            "03_orders_etl/incoming", f"orders_{load_date}.json")
    # the export reads from the database, so there is no input file to check

    export_report = BashOperator(
        task_id="export_report",
        cwd="/project",
        bash_command="python 04_reports/export_report.py",
        trigger_rule="none_failed",   # run after a skipped task, but not after a failed one
    )
    
    export_services = BashOperator(
        task_id="export_services",
        cwd="/project",
        bash_command="python 04_reports/export_services.py",
        trigger_rule="none_failed",   # run after a skipped task, but not after a failed one
    )
                            
    load_scan >> load_customers >> load_orders >> [export_services, export_report]