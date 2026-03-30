#!/bin/bash
# Build, push, and deploy das-web-ui
#
# Tag is set automatically to the current git commit SHA.
# No manual version decision needed — just commit your changes, then run this script.
#
# Usage:
#   ./start-das-web-ui.sh              # auto-tags with current git SHA
#   DEPLOY_ENV=prod ./start-das-web-ui.sh  # target a different overlay
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

REGISTRY="us-central1-docker.pkg.dev/das-demo-tf/gdc-das"
SERVICE_NAME="das-web-ui"
ENV="${DEPLOY_ENV:-dev}"
OVERLAY_DIR="${SCRIPT_DIR}/k8s/overlays/${ENV}"

# Auto-tag with the current git commit SHA — no manual version decision needed.
VERSION=$(git -C "${PROJECT_ROOT}" rev-parse --short HEAD)
IMAGE="${REGISTRY}/${SERVICE_NAME}:${VERSION}"

# Warn if tree has uncommitted changes — tag reflects last commit, not current state.
if ! git -C "${PROJECT_ROOT}" diff --quiet HEAD 2>/dev/null; then
    echo "⚠️  Uncommitted changes detected. Tag '${VERSION}' reflects the last commit."
    echo "   For the tag to match your changes: git add -A && git commit first."
fi

# Docker context: macOS uses remote das-gke build host; Linux uses local daemon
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

echo "Building image: ${IMAGE}"
$DOCKER_CMD build -t "${IMAGE}" "${SCRIPT_DIR}"

echo "Pushing image: ${IMAGE}"
$DOCKER_CMD push "${IMAGE}"

echo "============================================"
echo "  Deploying ${SERVICE_NAME}"
echo "============================================"

if [ ! -d "$OVERLAY_DIR" ]; then
  echo "Error: Overlay directory ${OVERLAY_DIR} does not exist."
  exit 1
fi

echo "Updating kustomization.yaml: ${SERVICE_NAME}:${VERSION}"
(cd "$OVERLAY_DIR" && kustomize edit set image "${REGISTRY}/${SERVICE_NAME}:${VERSION}")

kubectl apply -k "$OVERLAY_DIR"

echo "Forcing deployment restart to pull new image..."
kubectl rollout restart deployment/${SERVICE_NAME} -n gdc-das-dev

echo "Waiting for rollout..."
kubectl rollout status deployment/${SERVICE_NAME} -n gdc-das-dev --timeout=120s

echo "============================================"
echo "  ${SERVICE_NAME}:${VERSION} deployed!"
echo "============================================"
kubectl get pods -n gdc-das-dev -l app=${SERVICE_NAME}

echo ""
echo "Ingress status:"
kubectl get ingress ${SERVICE_NAME} -n gdc-das-dev
