# ADR-002: V13 Postgres-Centric Hot Path Architecture

## Status
Accepted

## Date
2026-01-27

## Context
The previous V12 architecture relied on a complex "Hot Path" chain: `Go Analyzer -> gRPC -> Gemini Assessor -> Pub/Sub -> Hot Event Store -> Postgres -> Grafana`. This introduced several issues:
1.  **Fragility**: A failure in any of the 6 steps broke the dashboard.
2.  **Latency**: The multiple hops added unnecessary delay.
3.  **Data Consistency**: State was split between BQ (Cold) and Postgres (Hot) with loose synchronization.
4.  **Write Limitations**: Concerns were raised about writing raw data to Postgres.

## Decision
We are pivoting to a **Postgres-Centric Architecture (V13)**.

1.  **Single Source of Truth**: Postgres will act as the authoritative store for all "Hot" data (Events, Metrics, Snapshots).
2.  **Direct Write**: Edge services (`go-simulator` and `go-analyzer`) will write processed data directly to Postgres.
    -   *Note*: Raw high-frequency strain data remains in RabbitMQ (Physics Hot Path) and is NOT written to Postgres. Only reduced snapshots and events are stored.
3.  **Data Replication**: A new `das-data-service` will handle the replication of data from Postgres (Hot) to BigQuery (Cold/Analytics) in the background.
4.  **Control Plane**: The Control UI will be refactored to a Backend-for-Frontend (BFF) pattern using Python/Flask, reading directly from Postgres to ensure the operator sees the true system state.

## Consequences
-   **Positive**:
    -   Drastically reduced complexity (removed 3 services from the critical path).
    -   Improved reliability (Postgres is a robust, proven data hub).
    -   Clear separation of concerns (Hot=Ops, Cold=Analytics).
-   **Negative**:
    -   Postgres becomes a single point of failure (mitigated by Cloud SQL HA).
    -   Requires refactoring of all edge services to include Postgres clients.

## Schema Strategy
-   **Postgres**: Use `JSONB` for flexibility and speed.
-   **BigQuery**: Use structured columns for analytical performance. The Replicator service is responsible for flattening JSONB into structured rows.
