#!/bin/bash
# Build, push, and deploy mqtt-bridge
#
# Tag is set automatically to the current git commit SHA.
# No manual version decision needed — just commit your changes, then run this script.
# Note: linux/amd64 platform forced for GDC bare-metal compatibility.
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

REGISTRY="us-central1-docker.pkg.dev/ceraweek-03363036-project-3/gdc-das"
SERVICE_NAME="mqtt-bridge"
ENV="${DEPLOY_ENV:-dev}"
NAMESPACE="gdc-das-dev"
OVERLAY_DIR="${SCRIPT_DIR}/k8s/overlays/${ENV}"

# Auto-tag with the current git commit SHA.
VERSION=$(git -C "${PROJECT_ROOT}" rev-parse --short HEAD)
IMAGE="${REGISTRY}/${SERVICE_NAME}:${VERSION}"

if ! git -C "${PROJECT_ROOT}" diff --quiet HEAD 2>/dev/null; then
    echo "⚠️  Uncommitted changes detected. Tag '${VERSION}' reflects the last commit."
    echo "   For the tag to match your changes: git add -A && git commit first."
fi

OS_TYPE=$(uname -s)
if [ "$OS_TYPE" = "Darwin" ]; then
  CONTEXT="${DOCKER_CONTEXT:-das-gke}"
else
  CONTEXT="${DOCKER_CONTEXT:-}"
fi
DOCKER_CMD="docker${CONTEXT:+ --context ${CONTEXT}}"

echo "============================================"
echo "  Building ${SERVICE_NAME}:${VERSION}"
echo "============================================"

# Force linux/amd64 for GDC bare-metal compatibility
echo "Building image: ${IMAGE}"
$DOCKER_CMD build --platform linux/amd64 -t "${IMAGE}" "${SCRIPT_DIR}"

echo "Pushing image: ${IMAGE}"
$DOCKER_CMD push "${IMAGE}"

echo "============================================"
echo "  Deploying ${SERVICE_NAME}"
echo "============================================"

if ! kubectl get secret mqtt-relay-creds -n "${NAMESPACE}" >/dev/null 2>&1; then
    echo "❌ Error: Secret 'mqtt-relay-creds' not found in namespace '${NAMESPACE}'."
    echo "   Run: bash scripts/provision-k8s-secrets.sh <project_id>"
    exit 1
fi

echo "Updating kustomization.yaml: ${SERVICE_NAME}:${VERSION}"
(cd "$OVERLAY_DIR" && kustomize edit set image "${REGISTRY}/${SERVICE_NAME}:${VERSION}")

kubectl apply -k "$OVERLAY_DIR"

echo "Forcing deployment restart to pull new image..."
kubectl rollout restart deployment/${SERVICE_NAME} -n "${NAMESPACE}"

echo "Waiting for rollout (mqtt-bridge restarts 2-3x on fresh cluster — see runbook)..."
kubectl rollout status deployment/${SERVICE_NAME} -n "${NAMESPACE}" --timeout=120s || {
    echo "⚠️  mqtt-bridge rollout timed out — expected on fresh cluster startup."
    echo "   bridge.py has no retry loop; pod self-heals once relay is reachable (~60s)."
    echo "   Continuing deployment — go-simulator will be deployed next."
}

echo "============================================"
echo "  ${SERVICE_NAME}:${VERSION} deployed!"
echo "============================================"
kubectl get pods -n "${NAMESPACE}" -l app=${SERVICE_NAME}
echo ""
echo "Monitor bridge logs with:"
echo "  kubectl logs -n ${NAMESPACE} -l app=${SERVICE_NAME} -f"
