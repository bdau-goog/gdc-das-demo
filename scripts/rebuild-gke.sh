#!/bin/bash
# =========================================================================
# Script: rebuild-gke.sh
# Purpose: Full teardown and rebuild of the GKE cloud stack from scratch.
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
#   bash scripts/restart-gke.sh
# =========================================================================

set -e

NAMESPACE="gdc-das-dev"
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ---- Atomicity guard -------------------------------------------------------
# Phase 1 tears down ALL services unconditionally. Phase 3 (third-party images)
# must ALWAYS run, even if a Phase 2 start script fails. Without this, mqtt-relay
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
    MQTT_RELAY_OVERLAY="${PROJECT_ROOT}/gke/mqtt-relay/k8s/overlays/dev"
    if [ -d "$MQTT_RELAY_OVERLAY" ]; then
        echo "  Applying mqtt-relay (eclipse-mosquitto:2.0)..."
        kubectl apply -k "$MQTT_RELAY_OVERLAY"
        echo "  ✅ mqtt-relay applied."
    else
        echo "⚠️  Overlay not found: ${MQTT_RELAY_OVERLAY}"
    fi
}
trap apply_third_party EXIT
# ----------------------------------------------------------------------------

echo "========================================================"
echo " GKE Cloud Stack — Full Rebuild"
echo " Teardown → Build → Push → Deploy"
echo "========================================================"

GKE_ALL_SERVICES=(
    "das-web-ui"
    "plotly-visualizer"
    "gemini-assessor"
    "mqtt-relay"
    "das-web-trigger"
)

# Custom-image services: build+push via their start scripts.
# mqtt-relay uses eclipse-mosquitto (third-party) — no build step.
GKE_BUILDABLE_SERVICES=(
    "das-web-ui"
    "plotly-visualizer"
    "gemini-assessor"
    "das-web-trigger"
)

echo ""
echo "--------------------------------------------------------"
echo " Phase 1: Teardown — Deleting All Deployments"
echo "--------------------------------------------------------"

for svc in "${GKE_ALL_SERVICES[@]}"; do
    echo "  Deleting deployment: ${svc}..."
    kubectl delete deployment "${svc}" -n "${NAMESPACE}" --ignore-not-found=true
done
echo "  ✅ All deployments deleted."

echo ""
echo "--------------------------------------------------------"
echo " Phase 2: Build, Push, and Deploy (Custom Services)"
echo "--------------------------------------------------------"

for svc in "${GKE_BUILDABLE_SERVICES[@]}"; do
    START_SCRIPT="${PROJECT_ROOT}/gke/${svc}/start-${svc}.sh"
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
echo " GKE Full Rebuild Complete!"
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
echo "   git add gke/das-web-ui/k8s/overlays/dev/kustomization.yaml \\"
echo "           gke/plotly-visualizer/k8s/overlays/dev/kustomization.yaml \\"
echo "           gke/gemini-assessor/k8s/overlays/dev/kustomization.yaml \\"
echo "           gke/das-web-trigger/k8s/overlays/dev/kustomization.yaml"
echo "   git commit -m 'chore(gke): rebuild — update overlay image tags to current SHA'"
echo "   git push"
