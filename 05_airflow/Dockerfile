# Airflow with the Oracle driver.
# pandas and sqlalchemy are already in the base image.
# Naming the airflow version again stops pip from changing it.
FROM apache/airflow:3.4.1-python3.12
RUN pip install --no-cache-dir apache-airflow==3.4.1 oracledb==26.2.0
