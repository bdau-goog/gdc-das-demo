#!/bin/bash
set -e

# Manage CloudSQL via K8s Jobs with cloud-sql-proxy sidecar
# Uses the same pattern as clear-events.sh — no postgres-hot-store service needed
#
# Usage:
#   ./scripts/manage-db.sh setup    # Apply schema V13
#   ./scripts/manage-db.sh seed     # Seed well definitions
#   ./scripts/manage-db.sh wells    # Show well_definitions table
#   ./scripts/manage-db.sh connect  # Interactive psql session
#   ./scripts/manage-db.sh query "SELECT ..."  # Run a single query

CMD=$1
DB_USER="postgres"
DB_NAME="das_hot_store_v13"
NAMESPACE="gdc-das-dev"
JOB_PREFIX="pg-manage"
JOB_NAME="${JOB_PREFIX}-$$"

# Dynamically fetch the connection name from Terraform to avoid hardcoding project IDs
TF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../terraform" && pwd)"
if [ -d "${TF_DIR}" ] && [ -f "${TF_DIR}/terraform.tfstate" ]; then
    CONNECTION_NAME=$(cd "${TF_DIR}" && terraform output -raw cloud_sql_connection_name 2>/dev/null)
fi

if [ -z "$CONNECTION_NAME" ]; then
    echo "❌ Error: Could not determine cloud_sql_connection_name from Terraform."
    echo "   Ensure you have run 'terraform apply' in the terraform/ directory."
    exit 1
fi

# Cleanup function
cleanup_job() {
    echo ""
    echo "🧹 Cleaning up job ${JOB_NAME}..."
    kubectl delete job "${JOB_NAME}" -n "${NAMESPACE}" --ignore-not-found=true 2>/dev/null || true
}

# Generate a K8s Job YAML with cloud-sql-proxy sidecar
generate_job_yaml() {
    local PSQL_COMMAND="$1"
    local INTERACTIVE="$2"
    
    cat <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB_NAME}
  namespace: ${NAMESPACE}
spec:
  template:
    spec:
      serviceAccountName: das-puller-sa
      initContainers:
      - name: cloud-sql-proxy
        image: gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.15.2
        args:
          - "${CONNECTION_NAME}"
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
$(echo "${PSQL_COMMAND}" | sed 's/^/            /')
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
}

# Run a non-interactive job (setup, seed, query)
run_job() {
    local PSQL_COMMAND="$1"
    local DESCRIPTION="$2"
    
    echo "🔧 ${DESCRIPTION}"
    echo ""
    
    # Clean up any previous job with same name
    kubectl delete job "${JOB_NAME}" -n "${NAMESPACE}" --ignore-not-found=true 2>/dev/null || true
    
    # Generate and apply job
    generate_job_yaml "${PSQL_COMMAND}" "false" | kubectl apply -f -
    
    # Wait a few seconds for the Kubernetes API server to register the job and pods
    sleep 3
    
    echo "⏳ Waiting for job to complete (max 120 seconds)..."
    # Autopilot can take 10-30s to pull images on a fresh node, or even scale up a node, so give it ample time
    if kubectl wait --for=condition=complete "job/${JOB_NAME}" -n "${NAMESPACE}" --timeout=180s; then
        echo "✅ Job completed successfully!"
        echo ""
        echo "--- Output ---"
        kubectl logs -n "${NAMESPACE}" -l "job-name=${JOB_NAME}" -c psql --tail=100
    else
        echo "❌ Job failed or timed out."
        echo ""
        echo "--- psql logs ---"
        kubectl logs -n "${NAMESPACE}" -l "job-name=${JOB_NAME}" -c psql --tail=50
        echo ""
        echo "--- cloud-sql-proxy logs ---"
        kubectl logs -n "${NAMESPACE}" -l "job-name=${JOB_NAME}" -c cloud-sql-proxy --tail=20
        cleanup_job
        exit 1
    fi
    
    cleanup_job
}

# Run an interactive psql session using kubectl run (with cloud-sql-proxy sidecar job)
run_interactive() {
    echo "🔌 Starting interactive psql session..."
    echo "   Connection: ${CONNECTION_NAME}"
    echo "   Database: ${DB_NAME}"
    echo "   User: ${DB_USER}"
    echo ""
    echo "⚠️  Interactive sessions use kubectl run with a temporary pod."
    echo "   The cloud-sql-proxy sidecar provides the DB connection."
    echo ""
    
    # For interactive, we create the job and then exec into it
    # But since native sidecars in Jobs don't support -it well,
    # we use a simpler approach: create the job YAML with a sleep command,
    # wait for it to be ready, then exec into it
    
    local SLEEP_CMD='echo "Waiting for proxy..." && sleep 5 && echo "Ready. Use: PGPASSWORD=\$(cat /secrets/db/password) psql -h 127.0.0.1 -U postgres -d das_hot_store_v13" && sleep 3600'
    
    # Clean up any previous job
    kubectl delete job "${JOB_NAME}" -n "${NAMESPACE}" --ignore-not-found=true 2>/dev/null || true
    
    generate_job_yaml "${SLEEP_CMD}" "true" | kubectl apply -f -
    
    echo "⏳ Waiting for pod to be ready..."
    sleep 5
    
    # Get the pod name
    POD_NAME=$(kubectl get pods -n "${NAMESPACE}" -l "job-name=${JOB_NAME}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    
    if [ -z "$POD_NAME" ]; then
        echo "❌ Could not find pod for job ${JOB_NAME}"
        cleanup_job
        exit 1
    fi
    
    echo "📎 Pod: ${POD_NAME}"
    echo "⏳ Waiting for pod to be running..."
    kubectl wait --for=condition=ready "pod/${POD_NAME}" -n "${NAMESPACE}" --timeout=60s 2>/dev/null || true
    sleep 3
    
    echo ""
    echo "🚀 Connecting to psql... (type \\q to exit)"
    echo ""
    
    # Exec into the psql container with an interactive shell
    kubectl exec -it -n "${NAMESPACE}" "${POD_NAME}" -c psql -- /bin/sh -c \
        'PGPASSWORD=$(cat /secrets/db/password) psql -h 127.0.0.1 -U postgres -d das_hot_store_v13'
    
    echo ""
    echo "🧹 Cleaning up interactive session..."
    cleanup_job
}

# Main command routing
case "$CMD" in
    setup)
        if [ ! -f "scripts/setup-postgres-v13.sql" ]; then
            echo "❌ scripts/setup-postgres-v13.sql not found!"
            exit 1
        fi
        SQL_CONTENT=$(cat scripts/setup-postgres-v13.sql)
        PSQL_CMD="PGPASSWORD=\"\$(cat /secrets/db/password)\" psql -h 127.0.0.1 -U ${DB_USER} -d ${DB_NAME} <<'EOSQL'
${SQL_CONTENT}
EOSQL"
        run_job "${PSQL_CMD}" "📜 Applying Schema V13..."
        ;;
        
    seed)
        if [ ! -f "scripts/seed-postgres-v13.sql" ]; then
            echo "❌ scripts/seed-postgres-v13.sql not found!"
            exit 1
        fi
        SQL_CONTENT=$(cat scripts/seed-postgres-v13.sql)
        PSQL_CMD="PGPASSWORD=\"\$(cat /secrets/db/password)\" psql -h 127.0.0.1 -U ${DB_USER} -d ${DB_NAME} <<'EOSQL'
${SQL_CONTENT}
EOSQL"
        run_job "${PSQL_CMD}" "🌱 Seeding Well Definitions..."
        ;;
        
    connect)
        run_interactive
        ;;
        
    wells)
        PSQL_CMD="PGPASSWORD=\"\$(cat /secrets/db/password)\" psql -h 127.0.0.1 -U ${DB_USER} -d ${DB_NAME} -c \"
SELECT
  well_id,
  well_type,
  location->>'lat'                        AS lat,
  location->>'lon'                        AS lon,
  zones->>'formation'                     AS formation,
  zones->>'monitoring_depth_m'            AS depth_m,
  COALESCE(zones->>'co2_capacity_tons_day', '-') AS co2_t_day,
  COALESCE(zones->>'purpose', '-')        AS purpose
FROM well_definitions
ORDER BY well_type DESC, well_id;\""
        run_job "${PSQL_CMD}" "🛢️  Well Definitions..."
        ;;

    query)
        SQL="$2"
        if [ -z "$SQL" ]; then
            echo "❌ No SQL query provided!"
            echo "Usage: ./scripts/manage-db.sh query \"SELECT * FROM current_metrics LIMIT 10;\""
            exit 1
        fi
        PSQL_CMD="PGPASSWORD=\"\$(cat /secrets/db/password)\" psql -h 127.0.0.1 -U ${DB_USER} -d ${DB_NAME} -c \"${SQL}\""
        run_job "${PSQL_CMD}" "🔍 Running query..."
        ;;
        
    *)
        echo "================================================================"
        echo "  manage-db.sh — Cloud SQL Database Management"
        echo "================================================================"
        echo ""
        echo "Usage: ./scripts/manage-db.sh [setup|seed|wells|connect|query]"
        echo ""
        echo "Commands:"
        echo "  setup     Apply schema V13 (scripts/setup-postgres-v13.sql)"
        echo "  seed      Seed well definitions (scripts/seed-postgres-v13.sql)"
        echo "  wells     Show all wells (well_id, type, formation, depth, CO2 capacity)"
        echo "  connect   Interactive psql session"
        echo "  query     Run a single SQL query"
        echo ""
        echo "Examples:"
        echo "  ./scripts/manage-db.sh setup"
        echo "  ./scripts/manage-db.sh seed"
        echo "  ./scripts/manage-db.sh wells"
        echo "  ./scripts/manage-db.sh connect"
        echo "  ./scripts/manage-db.sh query \"SELECT COUNT(*) FROM hot_events;\""
        echo ""
        echo "Connection: ${CONNECTION_NAME}"
        echo "Database:   ${DB_NAME}"
        echo "Method:     cloud-sql-proxy sidecar (K8s Job)"
        echo "================================================================"
        ;;
esac