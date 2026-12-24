# 05_airflow/dags/daily_inventory_load.py
# runs the three daily loads in order: port scan, customers, orders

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
    schedule=None,       # only when you click trigger; the daily time comes later
    max_active_runs=1,   # one run at a time
    params={"load_date": Param(None, type=["null", "string"], format="date")},
):
    load_scan = load_task("load_scan", "02_discovery_feed/load_scan.py",
                          "02_discovery_feed/scans", f"ports_{load_date}.csv")
    load_customers = load_task("load_customers", "03_orders_etl/load_customers.py",
                               "03_orders_etl/incoming", f"customers_{load_date}.json")
    load_orders = load_task("load_orders", "03_orders_etl/load_orders.py",
                            "03_orders_etl/incoming", f"orders_{load_date}.json")

    load_scan >> load_customers >> load_orders