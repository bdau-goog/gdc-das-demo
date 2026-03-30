#!/bin/bash
set -e

# Clear Event Data from Postgres
# Uses cloud-sql-proxy native sidecar pattern to connect to Cloud SQL
#
# Usage:
#   ./scripts/clear-events.sh                              # Interactive mode
#   ./scripts/clear-events.sh --events                    # Truncate all events
#   ./scripts/clear-events.sh --status RESOLVED           # Delete resolved events only
#   ./scripts/clear-events.sh --status ACTIVE             # Delete active events only
#   ./scripts/clear-events.sh --older-than 60             # Delete events older than 60 minutes
#   ./scripts/clear-events.sh --older-than 30 --status RESOLVED  # Combine filters
#   ./scripts/clear-events.sh --metrics                   # Clear only metrics tables
#   ./scripts/clear-events.sh --ops                       # Clear only ops data
#   ./scripts/clear-events.sh --all                       # Clear all event data

MODE="interactive"
AGE_MINUTES=""
FILTER_STATUS=""

# ── Argument Parsing ─────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --events)   MODE="events";    shift ;;
        --metrics)  MODE="metrics";   shift ;;
        --ops)      MODE="ops";       shift ;;
        --all)      MODE="all";       shift ;;
        --status)
            if [[ -z "$2" || "$2" == --* ]]; then
                echo "❌ --status requires a value (e.g., RESOLVED or ACTIVE)"
                exit 1
            fi
            FILTER_STATUS=$(echo "$2" | tr '[:lower:]' '[:upper:]')
            MODE="filter"
            shift 2
            ;;
        --older-than)
            if [[ -z "$2" || ! "$2" =~ ^[0-9]+$ ]]; then
                echo "❌ --older-than requires a number of minutes (e.g., --older-than 60)"
                exit 1
            fi
            AGE_MINUTES="$2"
            MODE="filter"
            shift 2
            ;;
        --help|-h)
            echo "Usage: $0 [OPTIONS]"
            echo ""
            echo "Bulk clear options (TRUNCATE — removes all rows):"
            echo "  (none)             Interactive mode"
            echo "  --events           Truncate hot_events + anomaly_assessments + hot_snapshots"
            echo "  --metrics          Truncate current_metrics, hot_metrics, hot_snapshots"
            echo "  --ops              Truncate hot_injection_operations"
            echo "  --all              Truncate all of the above"
            echo ""
            echo "Filtered delete options (DELETE WHERE — surgical removal):"
            echo "  --status STATUS    Delete events with this status (RESOLVED, ACTIVE)"
            echo "  --older-than N     Delete events last updated more than N minutes ago"
            echo "  (combinable)       --older-than 30 --status RESOLVED"
            echo ""
            echo "ALWAYS PRESERVED: well_definitions"
            exit 0
            ;;
        *)
            echo "Unknown option: $1  (use --help for usage)"
            exit 1
            ;;
    esac
done

echo "======================================"
echo "Clear Event Data from Postgres V13"
echo "======================================"
echo ""

# ── Interactive mode ──────────────────────────────────────────────────────────
if [ "$MODE" == "interactive" ]; then
    echo "What would you like to clear?"
    echo ""
    echo "  1) Events only        (TRUNCATE hot_events, anomaly_assessments, hot_snapshots)"
    echo "  2) RESOLVED events    (DELETE WHERE status='RESOLVED')"
    echo "  3) ACTIVE events      (DELETE WHERE status='ACTIVE')"
    echo "  4) Events > 60 min    (DELETE WHERE updated_at < NOW()-60m)"
    echo "  5) Metrics only       (TRUNCATE current_metrics, hot_metrics, hot_snapshots)"
    echo "  6) Ops data only      (TRUNCATE hot_injection_operations)"
    echo "  7) All data           (TRUNCATE everything except well_definitions)"
    echo "  8) Cancel"
    echo ""
    read -p "Enter choice [1-8]: " choice
    echo ""
    case $choice in
        1) MODE="events" ;;
        2) MODE="filter"; FILTER_STATUS="RESOLVED" ;;
        3) MODE="filter"; FILTER_STATUS="ACTIVE" ;;
        4) MODE="filter"; AGE_MINUTES="60" ;;
        5) MODE="metrics" ;;
        6) MODE="ops" ;;
        7) MODE="all" ;;
        *) echo "Cancelled."; exit 0 ;;
    esac
fi

# ── Build SQL ─────────────────────────────────────────────────────────────────
case $MODE in
    events)
        echo "This script will CLEAR:"
        echo "  - hot_events (all rows)"
        echo "  - anomaly_assessments (all rows)"
        echo "  - hot_snapshots (all rows — V14.1: snapshots are event-correlated;"
        echo "    stale baseline snapshots from prior runs pollute the 3D visualizer)"
        echo ""
        echo "This script will PRESERVE:"
        echo "  - current_metrics, hot_metrics"
        echo "  - well_definitions, hot_injection_operations"
        SQL_COMMANDS="
            TRUNCATE TABLE hot_events CASCADE;
            TRUNCATE TABLE anomaly_assessments CASCADE;
            TRUNCATE TABLE hot_snapshots CASCADE;
        "
        VERIFY_CLEARED="hot_events, anomaly_assessments, hot_snapshots"
        ;;

    filter)
        # Build WHERE clause from optional filters
        WHERE_PARTS=()
        FILTER_DESC=""

        if [[ -n "$FILTER_STATUS" ]]; then
            WHERE_PARTS+=("status = '${FILTER_STATUS}'")
            FILTER_DESC="${FILTER_DESC} status=${FILTER_STATUS}"
        fi
        if [[ -n "$AGE_MINUTES" ]]; then
            WHERE_PARTS+=("updated_at < NOW() - INTERVAL '${AGE_MINUTES} minutes'")
            FILTER_DESC="${FILTER_DESC} older-than=${AGE_MINUTES}m"
        fi

        if [[ ${#WHERE_PARTS[@]} -eq 0 ]]; then
            echo "❌ --filter mode requires at least one of --status or --older-than"
            exit 1
        fi

        WHERE_CLAUSE=$(IFS=' AND '; echo "${WHERE_PARTS[*]}")

        echo "This script will DELETE from hot_events WHERE:"
        for part in "${WHERE_PARTS[@]}"; do
            echo "  - ${part}"
        done
        echo ""
        echo "anomaly_assessments rows linked to deleted events will CASCADE."
        echo ""
        echo "This script will PRESERVE:"
        echo "  - Events NOT matching the filter"
        echo "  - All metrics, ops, well_definitions"

        SQL_COMMANDS="
            DO \$\$
            DECLARE deleted_count INT;
            BEGIN
                DELETE FROM hot_events WHERE ${WHERE_CLAUSE};
                GET DIAGNOSTICS deleted_count = ROW_COUNT;
                RAISE NOTICE 'Deleted % event(s) from hot_events (filter: ${FILTER_DESC})', deleted_count;
            END\$\$;
        "
        VERIFY_CLEARED="hot_events (filtered:${FILTER_DESC})"
        ;;

    metrics)
        echo "This script will CLEAR:"
        echo "  - current_metrics, hot_metrics, hot_snapshots"
        echo ""
        echo "This script will PRESERVE:"
        echo "  - hot_events, anomaly_assessments, well_definitions, hot_injection_operations"
        SQL_COMMANDS="
            TRUNCATE TABLE current_metrics CASCADE;
            TRUNCATE TABLE hot_metrics CASCADE;
            TRUNCATE TABLE hot_snapshots CASCADE;
        "
        VERIFY_CLEARED="current_metrics, hot_metrics, hot_snapshots"
        ;;

    ops)
        echo "This script will CLEAR:"
        echo "  - hot_injection_operations"
        echo ""
        echo "This script will PRESERVE:"
        echo "  - hot_events, anomaly_assessments, current_metrics, hot_metrics, hot_snapshots, well_definitions"
        SQL_COMMANDS="
            TRUNCATE TABLE hot_injection_operations CASCADE;
        "
        VERIFY_CLEARED="hot_injection_operations"
        ;;

    all)
        echo "This script will CLEAR:"
        echo "  - hot_events, anomaly_assessments"
        echo "  - current_metrics, hot_metrics, hot_snapshots"
        echo "  - hot_injection_operations"
        echo ""
        echo "This script will PRESERVE:"
        echo "  - well_definitions"
        SQL_COMMANDS="
            TRUNCATE TABLE hot_events CASCADE;
            TRUNCATE TABLE anomaly_assessments CASCADE;
            TRUNCATE TABLE current_metrics CASCADE;
            TRUNCATE TABLE hot_metrics CASCADE;
            TRUNCATE TABLE hot_snapshots CASCADE;
            TRUNCATE TABLE hot_injection_operations CASCADE;
        "
        VERIFY_CLEARED="hot_events, anomaly_assessments, current_metrics, hot_metrics, hot_snapshots, hot_injection_operations"
        ;;
esac

echo ""
read -p "Continue? (y/n) " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    exit 0
fi

# ── Deploy Job ────────────────────────────────────────────────────────────────
echo ""
echo "Step 1: Generating job configuration..."
cat > /tmp/clear-postgres-events-dynamic.yaml <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: clear-postgres-events-v13-dynamic
  namespace: gdc-das-dev
spec:
  template:
    spec:
      serviceAccountName: das-puller-sa
      initContainers:
      - name: cloud-sql-proxy
        image: gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.15.2
        args:
          - "ceraweek-03363036-project-3:us-central1:das-hot-events-db"
          - "--credentials-file=/secrets/cloudsql/key.json"
          - "--health-check"
          - "--http-address=0.0.0.0"
          - "--http-port=9090"
        restartPolicy: Always
        securityContext:
          runAsNonRoot: true
        ports:
        - containerPort: 5432
          protocol: TCP
        startupProbe:
          httpGet:
            path: /startup
            port: 9090
          initialDelaySeconds: 1
          periodSeconds: 2
          failureThreshold: 10
          timeoutSeconds: 5
        livenessProbe:
          httpGet:
            path: /liveness
            port: 9090
          initialDelaySeconds: 0
          periodSeconds: 30
          failureThreshold: 3
          timeoutSeconds: 5
        volumeMounts:
        - name: cloudsql-sa-key
          mountPath: /secrets/cloudsql
          readOnly: true
      containers:
      - name: psql
        image: postgres:14
        command: ["/bin/sh", "-c"]
        args:
          - |
            echo "Clearing selected data from Postgres V13..."
            PGPASSWORD="\$(cat /secrets/db/password)" psql -h 127.0.0.1 -U postgres -d das_hot_store_v13 <<EOF
            ${SQL_COMMANDS}

            SELECT ' hot_events                   ' as table_name, COUNT(*) as row_count FROM hot_events
            UNION ALL SELECT ' anomaly_assessments          ', COUNT(*) FROM anomaly_assessments
            UNION ALL SELECT ' current_metrics              ', COUNT(*) FROM current_metrics
            UNION ALL SELECT ' hot_snapshots                ', COUNT(*) FROM hot_snapshots
            UNION ALL SELECT ' hot_metrics                  ', COUNT(*) FROM hot_metrics
            UNION ALL SELECT ' well_definitions (PRESERVED) ', COUNT(*) FROM well_definitions
            UNION ALL SELECT ' hot_injection_operations     ', COUNT(*) FROM hot_injection_operations;
            EOF
            echo "Selected tables cleared successfully!"
        volumeMounts:
        - name: db-credentials
          mountPath: /secrets/db
          readOnly: true
      restartPolicy: Never
      volumes:
      - name: cloudsql-sa-key
        secret:
          secretName: das-store-key
      - name: db-credentials
        secret:
          secretName: postgres-credentials
  backoffLimit: 1
YAML

echo ""
echo "Step 2: Removing any existing clear-postgres job..."
kubectl delete job clear-postgres-events-v13-dynamic -n gdc-das-dev --ignore-not-found=true

echo ""
echo "Step 3: Creating new clear-postgres job..."
kubectl apply -f /tmp/clear-postgres-events-dynamic.yaml

echo ""
echo "Step 4: Waiting for job to complete (max 120 seconds)..."
if kubectl wait --for=condition=complete job/clear-postgres-events-v13-dynamic -n gdc-das-dev --timeout=120s; then
    echo "✅ Job completed successfully!"
else
    echo "❌ Job failed or timed out. Checking logs..."
    kubectl logs -n gdc-das-dev -l job-name=clear-postgres-events-v13-dynamic -c psql --tail=50
    echo ""
    echo "Cloud SQL Proxy logs:"
    kubectl logs -n gdc-das-dev -l job-name=clear-postgres-events-v13-dynamic -c cloud-sql-proxy --tail=20
    rm /tmp/clear-postgres-events-dynamic.yaml
    exit 1
fi

echo ""
echo "Step 5: Checking results..."
kubectl logs -n gdc-das-dev -l job-name=clear-postgres-events-v13-dynamic -c psql

echo ""
echo "Step 6: Cleaning up..."
kubectl delete job clear-postgres-events-v13-dynamic -n gdc-das-dev
rm /tmp/clear-postgres-events-dynamic.yaml

echo ""
echo "======================================"
echo "✅ Selected data cleared successfully!"
echo "======================================"
echo ""
echo "Cleared: ${VERIFY_CLEARED}"
case $MODE in
    events|metrics|ops) echo "Preserved: well_definitions + other tables not selected" ;;
    filter)             echo "Preserved: events not matching filter + all other tables" ;;
    all)                echo "Preserved: well_definitions only" ;;
esac
echo ""
echo "Dashboard is ready for fresh data collection."
echo "Open Grafana to monitor: http://136.115.239.26"
echo "Dashboard: Hot Path Command Center V13"
