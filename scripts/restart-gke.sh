#!/bin/bash
# =========================================================================
# Script: restart-gke.sh
# Purpose: Restart the full GKE stack WITHOUT rebuilding Docker images.
#          Uses the image tags already recorded in each kustomization.yaml.
#
# Use this to:
#   - Restart pods after a config change (K8s secret rotation, env var update)
#   - Recover from a CrashLoopBackOff without triggering a full rebuild
#   - Force a fresh pod replacement (rollingUpdate)
#
# To rebuild all services from scratch (first deploy or full demo reset):
#   bash scripts/rebuild-gke.sh
#
# To deploy NEW code for a single service: run that service's ./start-<service>.sh
# =========================================================================

set -e

NAMESPACE="gdc-das-dev"
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "========================================================"
echo " GKE Stack Restart (no image rebuild)"
echo " Using image tags from kustomization.yaml overlays"
echo "========================================================"

GKE_SERVICES=(
    "das-web-ui"
    "plotly-visualizer"
    "gemini-assessor"
    "mqtt-relay"
    "das-web-trigger"
)

echo ""
echo "--------------------------------------------------------"
echo " Phase 1: Deleting Deployments"
echo "--------------------------------------------------------"

for svc in "${GKE_SERVICES[@]}"; do
    echo "Deleting deployment: ${svc}..."
    kubectl delete deployment "${svc}" -n "${NAMESPACE}" --ignore-not-found=true
done

echo ""
echo "--------------------------------------------------------"
echo " Phase 2: Applying Kustomize Manifests"
echo "--------------------------------------------------------"

for svc in "${GKE_SERVICES[@]}"; do
    OVERLAY="${PROJECT_ROOT}/gke/${svc}/k8s/overlays/dev"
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

for svc in "${GKE_SERVICES[@]}"; do
    # mqtt-relay uses third-party image; check it exists before waiting
    if kubectl get deployment "${svc}" -n "${NAMESPACE}" >/dev/null 2>&1; then
        echo "Waiting for ${svc}..."
        kubectl rollout status deployment/${svc} -n "${NAMESPACE}" --timeout=120s
    fi
done

echo ""
echo "========================================================"
echo " GKE Stack Restart Complete!"
echo "========================================================"
kubectl get pods -n "${NAMESPACE}"
