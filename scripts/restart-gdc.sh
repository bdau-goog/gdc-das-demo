#!/bin/bash
# =========================================================================
# Script: restart-gdc.sh
# Purpose: Restart the full GDC edge stack WITHOUT rebuilding Docker images.
#          Uses the image tags already recorded in each kustomization.yaml.
#
# Use this to:
#   - Restart pods after a config change (secret rotation, env var update)
#   - Recover from a CrashLoopBackOff without triggering a full rebuild
#   - Force a fresh pod replacement (rollingUpdate)
#
# To rebuild all services from scratch (first deploy or full demo reset):
#   bash scripts/rebuild-gdc.sh
#
# To deploy NEW code for a single service: run that service's ./start-<service>.sh
# =========================================================================

set -e

NAMESPACE="gdc-das-dev"
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "========================================================"
echo " GDC Edge Stack Restart (no image rebuild)"
echo " Using image tags from kustomization.yaml overlays"
echo "========================================================"

GDC_SERVICES=(
    "go-simulator"
    "go-analyzer"
    "edge-uplink"
    "mqtt-gateway"
    "mqtt-bridge"
)

echo ""
echo "--------------------------------------------------------"
echo " Phase 1: Deleting Deployments"
echo "--------------------------------------------------------"

for svc in "${GDC_SERVICES[@]}"; do
    echo "Deleting deployment: ${svc}..."
    kubectl delete deployment "${svc}" -n "${NAMESPACE}" --ignore-not-found=true
done

echo ""
echo "--------------------------------------------------------"
echo " Phase 2: Applying Kustomize Manifests"
echo "--------------------------------------------------------"

for svc in "${GDC_SERVICES[@]}"; do
    OVERLAY="${PROJECT_ROOT}/gdc/${svc}/k8s/overlays/dev"
    if [ -d "$OVERLAY" ]; then
        echo "Applying ${svc}..."
        kubectl apply -k "$OVERLAY"
    else
        echo "⚠️  Overlay not found for ${svc}: ${OVERLAY}"
    fi
done

echo ""
echo "--------------------------------------------------------"
echo " Phase 3: Waiting for Rollouts"
echo "--------------------------------------------------------"

for svc in "${GDC_SERVICES[@]}"; do
    if kubectl get deployment "${svc}" -n "${NAMESPACE}" >/dev/null 2>&1; then
        echo "Waiting for ${svc}..."
        kubectl rollout status deployment/${svc} -n "${NAMESPACE}" --timeout=120s
    fi
done

echo ""
echo "========================================================"
echo " GDC Stack Restart Complete!"
echo "========================================================"
kubectl get pods -n "${NAMESPACE}"

# ── RabbitMQ password sync (non-destructive) ──────────────────────────────────
# After a restart, ensure the running RabbitMQ password matches Secret Manager.
# This closes any drift window without deleting queues or restarting the cluster.
echo ""
echo "--------------------------------------------------------"
echo " RabbitMQ Password Sync (non-destructive)"
echo "--------------------------------------------------------"
PROJECT_ID="${1:-ceraweek-03363036-project-3}"
KEY_DIR="${HOME}/gdc-keys/${PROJECT_ID}"

if RMQ_PASS=$(gcloud secrets versions access latest \
                  --secret="das-rabbitmq-password" \
                  --project="${PROJECT_ID}" \
                  2>/dev/null) && [ -n "$RMQ_PASS" ]; then
    echo "  🔐 Password from Secret Manager"
elif [ -f "${KEY_DIR}/rabbitmq-password.txt" ]; then
    RMQ_PASS=$(cat "${KEY_DIR}/rabbitmq-password.txt")
    echo "  📁 Password from local file"
else
    echo "  ⚠️  No password source found — skipping RabbitMQ sync."
    RMQ_PASS=""
fi

if [ -n "$RMQ_PASS" ]; then
    if kubectl get pod rabbitmq-server-0 -n "${NAMESPACE}" >/dev/null 2>&1; then
        if kubectl exec -n "${NAMESPACE}" rabbitmq-server-0 -- \
                rabbitmqctl change_password das-processor "${RMQ_PASS}" 2>/dev/null; then
            echo "  ✅ RabbitMQ password synced to Secret Manager value."
        else
            echo "  ⚠️  rabbitmqctl failed (pod may still be starting). Re-run restart-gdc.sh if needed."
        fi
    else
        echo "  ⚠️  rabbitmq-server-0 not found — skipping sync."
    fi
fi
