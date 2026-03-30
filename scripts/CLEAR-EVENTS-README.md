# Clear Event Data Process Documentation

**Purpose:** Clear event data from Postgres while preserving operational data (well definitions, injection operations).  
**Last Updated:** 2026-02-11

---

## Quick Start

```bash
# Interactive mode (choose what to clear)
./scripts/clear-events.sh

# Or use flags for non-interactive:
./scripts/clear-events.sh --events   # Clear events only
./scripts/clear-events.sh --metrics  # Clear metrics only
./scripts/clear-events.sh --ops      # Clear ops data only
./scripts/clear-events.sh --all      # Clear everything
```

**That's it!** The script handles everything automatically with confirmation prompts.

---

## How It Works

### Connection Pattern: Cloud SQL Auth Proxy Sidecar

The script creates a Kubernetes Job with a **cloud-sql-proxy native sidecar** that connects to Cloud SQL:

```
┌─────────────────────────────────────────┐
│  Kubernetes Job                         │
│                                         │
│  ┌─────────────────┐  ┌──────────────┐ │
│  │ cloud-sql-proxy  │  │    psql      │ │
│  │ (init sidecar)   │  │  (main job)  │ │
│  │                  │  │              │ │
│  │ → Cloud SQL Auth │  │ → 127.0.0.1 │ │
│  │ → ceraweek-03363036-project-3:...     │  │ → port 5432 │ │
│  └─────────────────┘  └──────────────┘ │
└─────────────────────────────────────────┘
```

**Connection Details:**
- **Project:** `ceraweek-03363036-project-3`
- **Connection Name:** `ceraweek-03363036-project-3:us-central1:das-hot-events-db`
- **Database:** `das_hot_store_v13`
- **User:** `postgres`
- **Password:** From K8s secret `postgres-credentials` (key: `password`)
- **SA Key:** From K8s secret `das-store-key` (key: `key.json`)
- **App connects to:** `127.0.0.1:5432` (through the sidecar proxy)

**⚠️ NOTE:** There is NO `postgres-hot-store` K8s Service. That was deleted during the cloud-sql-proxy migration. All database access goes through per-pod sidecar proxies.

---

### The Process (6 Steps)

#### Step 1: Generate Dynamic Job YAML
The script generates a temporary YAML file at `/tmp/clear-postgres-events-dynamic.yaml` with the appropriate SQL commands based on the selected mode.

#### Step 2: Remove Any Existing Job
```bash
kubectl delete job clear-postgres-events-v13-dynamic -n gdc-das-dev --ignore-not-found=true
```
Kubernetes Jobs are immutable once created; we must delete before recreating.

#### Step 3: Create the Cleanup Job
```bash
kubectl apply -f /tmp/clear-postgres-events-dynamic.yaml
```
Creates a Job with cloud-sql-proxy sidecar + psql container.

#### Step 4: Wait for Completion
```bash
kubectl wait --for=condition=complete job/clear-postgres-events-v13-dynamic -n gdc-das-dev --timeout=60s
```
Usually completes in 10-15 seconds.

#### Step 5: Check Results
```bash
kubectl logs -n gdc-das-dev -l job-name=clear-postgres-events-v13-dynamic -c psql
```

**Expected Output (--all mode):**
```
       table_name                    | count
-------------------------------------+-------
 hot_events                          |     0
 anomaly_assessments                 |     0
 current_metrics                     |     0
 hot_snapshots                       |     0
 hot_metrics                         |     0
 well_definitions (PRESERVED)        |    12
 hot_injection_operations            |     0
```

#### Step 6: Cleanup
The script automatically deletes the Job and temp file.

---

## Clearing Modes

| Mode | Flag | Tables Cleared | Tables Preserved |
|------|------|---------------|-----------------|
| **Events** | `--events` | hot_events, anomaly_assessments | metrics, snapshots, well_definitions, ops |
| **Metrics** | `--metrics` | current_metrics, hot_metrics, hot_snapshots | events, well_definitions, ops |
| **Ops** | `--ops` | hot_injection_operations | events, metrics, well_definitions |
| **All** | `--all` | All of the above | well_definitions only |

**`well_definitions` is ALWAYS preserved** — it contains static well configuration data.

---

## Tables Explained

### Clearable Tables (Event/Metrics Data)

| Table | Purpose | Why Clear |
|-------|---------|-----------|
| **hot_events** | Active and resolved events detected by gdc/go-analyzer | Old events clutter dashboard |
| **anomaly_assessments** | AI assessments from gke/gemini-assessor | Tied to events, no longer relevant |
| **current_metrics** | Latest metric values (data_sent, events_detected) | Reset metrics for fresh start |
| **hot_snapshots** | Baseline snapshots for verification | Old baselines not needed |
| **hot_metrics** | Well performance metrics (rate, magnitude) | Old metrics not needed |
| **hot_injection_operations** | Ops simulator injection data | Historical ops data |

### Always Preserved

| Table | Purpose | Why Preserve |
|-------|---------|-------------|
| **well_definitions** | Well configuration (locations, zones, IDs) | Static infrastructure data, expensive to recreate |

---

## Static YAML Alternative

For simpler use cases, there's also a static YAML file:

```bash
# Apply the static job (clears events + metrics, preserves ops + wells)
kubectl apply -f scripts/clear-postgres-events-v13.yaml

# Wait and check
kubectl wait --for=condition=complete job/clear-postgres-events-v13 -n gdc-das-dev --timeout=60s
kubectl logs -n gdc-das-dev -l job-name=clear-postgres-events-v13 -c psql

# Cleanup
kubectl delete job clear-postgres-events-v13 -n gdc-das-dev
```

This YAML also uses the cloud-sql-proxy sidecar pattern.

---

## Troubleshooting

### Job Fails or Times Out

**Check Job Status:**
```bash
kubectl describe job clear-postgres-events-v13-dynamic -n gdc-das-dev
```

**Check Logs (both containers):**
```bash
# psql container
kubectl logs -n gdc-das-dev -l job-name=clear-postgres-events-v13-dynamic -c psql --tail=50

# cloud-sql-proxy container
kubectl logs -n gdc-das-dev -l job-name=clear-postgres-events-v13-dynamic -c cloud-sql-proxy --tail=20
```

**Common Issues:**

1. **Cloud SQL Proxy Auth Failed:**
   - Check: `kubectl get secret das-store-key -n gdc-das-dev`
   - Fix: Ensure the SA key secret exists and has the correct key

2. **Authentication Failed (psql):**
   - Check: `kubectl get secret postgres-credentials -n gdc-das-dev`
   - Fix: Update secret with correct password

3. **Database Not Found:**
   - Verify database name is `das_hot_store_v13`
   - Check connection name: `ceraweek-03363036-project-3:us-central1:das-hot-events-db`

### Job Stuck in Running State

```bash
kubectl delete job clear-postgres-events-v13-dynamic -n gdc-das-dev --force --grace-period=0
```

---

## When to Use This

**Use Cases:**
1. **Fresh Demo:** Start with clean slate for stakeholder demo
2. **Testing Dashboard:** Verify metrics rebuild correctly from zero
3. **After Bug Fix:** Clear corrupted data after fixing a data issue
4. **System Validation:** Reset to baseline for acceptance testing

**Recovery Time After Clear:**
- **Metrics:** 5-10 seconds (first write from gdc/go-analyzer)
- **Baseline Data:** 10-30 seconds (snapshot writes)
- **Events:** Varies (depends on detection, could be minutes/hours)
- **Full Dashboard:** 1-2 minutes (all panels populated)

**No Service Restart Required** — data flow continues immediately after clear.

---

## Related Tools

- **Database Management:** `./scripts/manage-db.sh` (setup, seed, connect, query)
- **Database Schema:** `scripts/setup-postgres-v13.sql`
- **System Status:** `cline/SYSTEM_STATUS.md`
- **Grafana Dashboard:** http://136.115.239.26