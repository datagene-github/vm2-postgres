# VM2 Data Plane (PostgreSQL) - Architecture

## Overview
VM2 hosts two isolated PostgreSQL instances using Docker.

- postgres-prod: port 5432 (datagene_prod)
- postgres-dev: port 5433 (datagene_dev)

Both instances use persistent Docker volumes.

## Consumers
- VM1 (Airflow): connects to dev + prod databases
- VM3 (Superset): connects to reporting/analytics DBs (confirm which one)

## Ports
- 5432: production Postgres
- 5433: development Postgres

## Volumes
- pg_prod_data -> /var/lib/docker/volumes/pg_prod_data/_data
- pg_dev_data  -> /var/lib/docker/volumes/pg_dev_data/_data
