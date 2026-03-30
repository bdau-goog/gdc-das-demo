#!/bin/bash
# =============================================================================
# Script: reset-rabbitmq-cluster.sh
# Purpose: Tear down and rebuild the RabbitMQ *cluster* from scratch,
#          ensuring it is initialized with the current Terraform-generated
#          password from GCP Secret Manager. The RabbitMQ Cluster Operator
#          must already be running (installed by deploy-rabbitmq-operator-gdc-connected.sh).
#
# Steps:
#   1. Read password from GCP Secret Manager (or ~/gdc-keys/<project>/ fallback)
#   2. Sync rabbitmq-credentials K8s secret
#   3. Delete RabbitmqCluster CR + PVC (forces clean Mnesia wipe)
#   4. Redeploy cluster (initializes with current password)
#   5. Wait for ready, then configure topology (exchanges, queues, bindings)
#
# Called by:
#   rebuild-gdc.sh  — Phase 0, before app service teardown
#   manually        — when credential drift is suspected
# =============================================================================

set -e

NAMESPACE="gdc-das-dev"
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROJECT_ID="${1:-ceraweek-03363036-project-3}"
KEY_DIR="${HOME}/gdc-keys/${PROJECT_ID}"

echo "========================================================"
echo " RabbitMQ Cluster Reset"
echo " SM Password → K8s Secret → Clean Cluster → Topology"
echo "========================================================"

# ── Read password from Secret Manager (local file fallback) ──────────────────
echo ""
echo "🔐 Reading RabbitMQ password..."
if RMQ_PASS=$(gcloud secrets versions access latest \
                  --secret="das-rabbitmq-password" \
                  --project="${PROJECT_ID}" \
                  2>/dev/null) && [ -n "$RMQ_PASS" ]; then
    echo "   ✅ Secret Manager: das-rabbitmq-password"
elif [ -f "${KEY_DIR}/rabbitmq-password.txt" ]; then
    RMQ_PASS=$(cat "${KEY_DIR}/rabbitmq-password.txt")
    echo "   📁 Local fallback: ${KEY_DIR}/rabbitmq-password.txt"
else
    echo "   ❌ No password source found."
    echo "   Run 'cd terraform && terraform apply' to populate Secret Manager."
    exit 1
fi

# ── Sync rabbitmq-credentials K8s secret ─────────────────────────────────────
echo ""
echo "🔹 Syncing rabbitmq-credentials K8s secret..."
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic rabbitmq-credentials \
    --namespace="${NAMESPACE}" \
    --from-literal=username="das-processor" \
    --from-literal=password="${RMQ_PASS}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ Secret synced"

# ── Ensure RabbitMQ Cluster Operator CRD is registered ───────────────────────
# The operator pod may survive a GDC cluster reset/reprovisioning while the
# CRDs are wiped. If rabbitmqclusters.rabbitmq.com is not found, re-apply the
# official operator manifest (which is idempotent and installs both CRDs and the
# operator deployment). This makes reset-rabbitmq-cluster.sh self-healing for
# the "operator pod exists but CRD missing" state.
echo ""
echo "🔍 Checking RabbitMQ Cluster Operator CRD..."
if ! kubectl get crd rabbitmqclusters.rabbitmq.com &>/dev/null; then
    # CRD is missing. Distinguish two sub-cases for clear observability:
    #   a) Operator deployment already running (pod survived a GDC reset that wiped CRDs)
    #      → re-applying cluster-operator.yml is idempotent for the deployment,
    #        but creates the missing CRDs. No pod restart occurs.
    #   b) Operator deployment also missing → full install from scratch.
    if kubectl get deployment rabbitmq-cluster-operator -n "${NAMESPACE}" &>/dev/null 2>&1; then
        echo "   ⚠️  CRD missing but operator deployment is still running."
        echo "      (GDC reprovisioning wiped CRDs while operator pod survived.)"
        echo "      Re-applying cluster-operator.yml to restore missing CRDs (idempotent)..."
    else
        echo "   ⚠️  CRD and operator deployment both absent — performing full operator install..."
    fi
    curl -fsSL "https://github.com/rabbitmq/cluster-operator/releases/latest/download/cluster-operator.yml" \
        -o /tmp/rmq-cluster-operator.yml
    sed "s/namespace: rabbitmq-system/namespace: ${NAMESPACE}/g" \
        /tmp/rmq-cluster-operator.yml > /tmp/rmq-cluster-operator-mod.yml
    kubectl apply -f /tmp/rmq-cluster-operator-mod.yml
    rm -f /tmp/rmq-cluster-operator.yml /tmp/rmq-cluster-operator-mod.yml
    echo "   ⏳ Waiting for operator deployment to become available..."
    kubectl wait --for=condition=available --timeout=180s \
        deployment/rabbitmq-cluster-operator -n "${NAMESPACE}"
    echo "   ✅ Operator and CRD reinstalled"
else
    echo "   ✅ CRD present"
fi

# ── Tear down the RabbitmqCluster CR ─────────────────────────────────────────
echo ""
echo "🗑️  Deleting RabbitmqCluster CR..."
kubectl delete -k "${PROJECT_ROOT}/gdc/rabbitmq-op/k8s/overlays/gdc" \
    --ignore-not-found=true 2>/dev/null || true

echo "   Waiting for rabbitmq-server-0 to terminate..."
kubectl wait --for=delete pod/rabbitmq-server-0 \
    -n "${NAMESPACE}" --timeout=120s 2>/dev/null || true
echo "   ✅ Cluster CR deleted"

# ── Delete PVC (wipes Mnesia DB → forces clean password initialization) ───────
echo ""
echo "🗑️  Deleting RabbitMQ PVC (Mnesia wipe)..."
kubectl delete pvc -l app.kubernetes.io/name=rabbitmq \
    -n "${NAMESPACE}" --ignore-not-found=true 2>/dev/null || true
kubectl delete pvc persistence-rabbitmq-server-0 \
    -n "${NAMESPACE}" --ignore-not-found=true 2>/dev/null || true
echo "   ✅ PVC deleted"

# ── Redeploy cluster ─────────────────────────────────────────────────────────
echo ""
echo "🚀 Redeploying RabbitmqCluster..."
kubectl apply -k "${PROJECT_ROOT}/gdc/rabbitmq-op/k8s/overlays/gdc"
echo "   ✅ Cluster manifest applied"

# ── Wait for cluster to be ready ─────────────────────────────────────────────
echo ""
echo "⏳ Waiting for RabbitMQ cluster to be ready (up to 5 minutes)..."
if ! kubectl wait --for=condition=AllReplicasReady --timeout=300s \
        rabbitmqcluster/rabbitmq -n "${NAMESPACE}" 2>/dev/null; then
    echo "   AllReplicasReady condition not available, waiting for pod..."
    kubectl wait --for=condition=ready pod/rabbitmq-server-0 \
        -n "${NAMESPACE}" --timeout=300s
fi
echo "   ✅ RabbitMQ ready"

# ── Configure topology ────────────────────────────────────────────────────────
echo ""
echo "⚙️  Configuring topology (exchanges, queues, bindings)..."
sleep 10

# Clean up any leftover topology init pod from a previous run
kubectl delete pod rabbitmq-topology-init -n "${NAMESPACE}" --ignore-not-found=true 2>/dev/null || true

kubectl run rabbitmq-topology-init --rm -i --restart=Never \
    --image=curlimages/curl \
    --namespace="${NAMESPACE}" \
    -- sh << EOF
sleep 5
BASE="http://rabbitmq.${NAMESPACE}.svc.cluster.local:15672"
AUTH="das-processor:${RMQ_PASS}"

echo "Configuring RabbitMQ topology at \$BASE ..."

# Exchanges
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/exchanges/%2F/das.strain.data"      -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/exchanges/%2F/das.control.events"   -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/exchanges/%2F/das.anomaly.events"   -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/exchanges/%2F/das.ml_training.data" -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/exchanges/%2F/das.storage"          -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'

# Queues
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/queues/%2F/streaming-analyzer-queue" -H "Content-Type: application/json" -d '{"durable":true}'
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/queues/%2F/ml-data-logger-queue"     -H "Content-Type: application/json" -d '{"durable":true}'
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/queues/%2F/das.storage.analyzer"     -H "Content-Type: application/json" -d '{"durable":true}'
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/queues/%2F/das.storage.simulator"    -H "Content-Type: application/json" -d '{"durable":true}'

# Bindings
curl -sf -o /dev/null -u "\$AUTH" -X POST "\${BASE}/api/bindings/%2F/e/das.strain.data/q/streaming-analyzer-queue"    -H "Content-Type: application/json" -d '{"routing_key":"strain.#"}'
curl -sf -o /dev/null -u "\$AUTH" -X POST "\${BASE}/api/bindings/%2F/e/das.ml_training.data/q/ml-data-logger-queue"   -H "Content-Type: application/json" -d '{"routing_key":"strain.ml.#"}'
curl -sf -o /dev/null -u "\$AUTH" -X POST "\${BASE}/api/bindings/%2F/e/das.storage/q/das.storage.analyzer"            -H "Content-Type: application/json" -d '{"routing_key":"analyzer.#"}'
curl -sf -o /dev/null -u "\$AUTH" -X POST "\${BASE}/api/bindings/%2F/e/das.storage/q/das.storage.simulator"           -H "Content-Type: application/json" -d '{"routing_key":"simulator.#"}'

# Queue policy
curl -sf -o /dev/null -u "\$AUTH" -X PUT "\${BASE}/api/policies/%2F/das-queue-policy" \
  -H "Content-Type: application/json" \
  -d '{"pattern":".*","definition":{"queue-mode":"lazy"},"priority":1,"apply-to":"queues"}'

echo "Topology configured."
EOF

echo "   ✅ Topology configured"

echo ""
echo "========================================================"
echo " RabbitMQ Cluster Reset Complete!"
echo "========================================================"
