#!/bin/bash

# ============================================================================
# Reset Gemini Assessments
# Clears existing assessments from Postgres and restarts the service
# ============================================================================

set -e

NAMESPACE="gdc-das-dev"
POD_LABEL="app=gemini-assessor"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

function log_info() {
    echo -e "${BLUE}ℹ️  $1${NC}"
}

function log_success() {
    echo -e "${GREEN}✅ $1${NC}"
}

function log_warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

echo "================================================================================"
log_warning "Reset Gemini Assessments"
echo "================================================================================"
echo ""

log_info "This will:"
echo "  1. Clear all existing rows from 'anomaly_assessments' in Postgres"
echo "  2. Restart the gemini-assessor deployment"
echo ""

read -p "Continue? (y/n) " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    log_warning "Reset cancelled"
    exit 0
fi

echo ""

# ============================================================================
# Step 1: Execute SQL via existing job logic or direct pod exec
# ============================================================================
log_info "Step 1: Clearing assessments from Postgres..."

# Use the existing 'check-postgres-events' logic but injecting a DELETE command
# We create a temporary job to run the psql command
cat <<EOF | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: clear-assessments
  namespace: $NAMESPACE
spec:
  ttlSecondsAfterFinished: 60
  template:
    spec:
      containers:
      - name: psql
        image: postgres:15
        command: ["/bin/sh", "-c"]
        args:
          - |
            export PGPASSWORD=postgres;
            psql -h 127.0.0.1 -U postgres -d das_hot_store_v13 -c "TRUNCATE anomaly_assessments;"
        env:
        - name: PGPASSWORD
          value: "postgres"
      - name: cloud-sql-proxy
        image: gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.14.1
        args:
          - "--structured-logs"
          - "--port=5432"
          - "das-demo-tf:us-central1:das-hot-store-v13"
        securityContext:
          runAsNonRoot: true
        volumeMounts:
        - name: sa-volume
          mountPath: /secrets/service-account
          readOnly: true
        env:
        - name: GOOGLE_APPLICATION_CREDENTIALS
          value: /secrets/service-account/key.json
      volumes:
      - name: sa-volume
        secret:
          secretName: gdc-service-account-key
      restartPolicy: Never
EOF

log_info "Waiting for job to complete..."
kubectl wait --for=condition=complete job/clear-assessments -n $NAMESPACE --timeout=60s

# Cleanup
kubectl delete job clear-assessments -n $NAMESPACE

log_success "Assessments table truncated."
echo ""

# ============================================================================
# Step 2: Restart Service
# ============================================================================
log_info "Step 2: Restarting Assessor..."

if kubectl get deployment gemini-assessor -n $NAMESPACE &>/dev/null; then
    kubectl rollout restart deployment/gemini-assessor -n $NAMESPACE
    log_success "Deployment restarted"
else
    log_info "No Deployment to restart"
fi

echo ""

# ============================================================================
# Summary
# ============================================================================
echo "================================================================================"
log_success "Reset Complete!"
echo "================================================================================"
echo ""
