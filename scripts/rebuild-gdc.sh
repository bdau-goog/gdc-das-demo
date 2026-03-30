#!/bin/bash
# =========================================================================
# Script: rebuild-gdc.sh
# Purpose: Full teardown and rebuild of the GDC edge stack from scratch.
#          Destroys all running deployments, builds every custom service
#          image fresh (tagged with the current git SHA), pushes to
#          Artifact Registry, and deploys. Safe to run on a running cluster
#          or on a brand-new one with an empty registry.
#
# Use this to:
#   - First-time deployment into a fresh cluster or fresh registry
#   - Full demo reset between customer sessions
#   - Recovery from an unknown or corrupt state
#
# For a lightweight restart after a config/secret change (no image rebuild):
#   bash scripts/restart-gdc.sh
# =========================================================================

set -e

NAMESPACE="gdc-das-dev"
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ---- Atomicity guard -------------------------------------------------------
# Phase 1 tears down ALL services unconditionally. Phase 3 (third-party images)
# must ALWAYS run, even if a Phase 2 start script fails. Without this, mqtt-gateway
# gets deleted in Phase 1 but never re-applied if Phase 2 exits early.
# The trap ensures Phase 3 always executes on exit (success or failure).
PHASE3_DONE=false
apply_third_party() {
    if [ "$PHASE3_DONE" = true ]; then return; fi
    PHASE3_DONE=true
    echo ""
    echo "--------------------------------------------------------"
    echo " Phase 3: Deploy Third-Party Services (No Build)"
    echo "--------------------------------------------------------"
    MQTT_GW_OVERLAY="${PROJECT_ROOT}/gdc/mqtt-gateway/k8s/overlays/dev"
    if [ -d "$MQTT_GW_OVERLAY" ]; then
        echo "  Applying mqtt-gateway (eclipse-mosquitto:2.0)..."
        kubectl apply -k "$MQTT_GW_OVERLAY"
        echo "  ✅ mqtt-gateway applied."
    else
        echo "⚠️  Overlay not found: ${MQTT_GW_OVERLAY}"
    fi
}
trap apply_third_party EXIT
# ----------------------------------------------------------------------------

echo "========================================================"
echo " GDC Edge Stack — Full Rebuild"
echo " Teardown → Build → Push → Deploy"
echo "========================================================"

PROJECT_ID="${1:-ceraweek-03363036-project-3}"

echo ""
echo "--------------------------------------------------------"
echo " Phase 0: RabbitMQ Cluster Reset"
echo " (Always rebuilt first — password from Secret Manager)"
echo "--------------------------------------------------------"
bash "${PROJECT_ROOT}/gdc/rabbitmq-op/reset-rabbitmq-cluster.sh" "${PROJECT_ID}"

GDC_ALL_SERVICES=(
    "go-simulator"
    "go-analyzer"
    "edge-uplink"
    "mqtt-gateway"
    "mqtt-bridge"
)

# Custom-image services: build+push via their start scripts, in dependency order.
# mqtt-gateway uses eclipse-mosquitto (third-party) — no build step.
# Order matters: consumers must be running before the simulator (producer) starts.
GDC_BUILDABLE_SERVICES=(
    "edge-uplink"    # 1. downstream consumer of analyzer — no upstream dependency
    "go-analyzer"    # 2. consumer of simulator data — must be ready before producer
    "mqtt-bridge"    # 3. independent GKE relay connection
    "go-simulator"   # 4. LAST — producer starts only when all consumers are ready
)

echo ""
echo "--------------------------------------------------------"
echo " Phase 1: Teardown — Deleting All Deployments"
echo "--------------------------------------------------------"

for svc in "${GDC_ALL_SERVICES[@]}"; do
    echo "  Deleting deployment: ${svc}..."
    kubectl delete deployment "${svc}" -n "${NAMESPACE}" --ignore-not-found=true
done
echo "  ✅ All deployments deleted."

echo ""
echo "--------------------------------------------------------"
echo " Phase 2: Build, Push, and Deploy (Custom Services)"
echo "--------------------------------------------------------"

for svc in "${GDC_BUILDABLE_SERVICES[@]}"; do
    START_SCRIPT="${PROJECT_ROOT}/gdc/${svc}/start-${svc}.sh"
    if [ -f "$START_SCRIPT" ]; then
        echo ""
        echo ">>> Building and deploying: ${svc}"
        bash "$START_SCRIPT"
    else
        echo "❌ Start script not found for ${svc}: ${START_SCRIPT}"
        exit 1
    fi
done

# Phase 3 runs here on success path (trap also fires on exit but PHASE3_DONE guards double-run)
apply_third_party

echo ""
echo "========================================================"
echo " GDC Full Rebuild Complete!"
echo "========================================================"
kubectl get pods -n "${NAMESPACE}"

echo ""
echo "--------------------------------------------------------"
echo " ⚠️  Git Reminder"
echo "--------------------------------------------------------"
echo " The start scripts updated kustomization.yaml files with"
echo " new git-SHA image tags. Commit and push to keep"
echo " GDC ↔ GKE GitOps state in sync:"
echo ""
echo "   git add gdc/go-simulator/k8s/overlays/dev/kustomization.yaml \\"
echo "           gdc/go-analyzer/k8s/overlays/dev/kustomization.yaml \\"
echo "           gdc/edge-uplink/k8s/overlays/dev/kustomization.yaml \\"
echo "           gdc/mqtt-bridge/k8s/overlays/dev/kustomization.yaml"
echo "   git commit -m 'chore(gdc): rebuild — update overlay image tags to current SHA'"
echo "   git push"
