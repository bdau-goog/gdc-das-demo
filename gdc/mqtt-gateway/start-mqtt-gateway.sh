#!/bin/bash
# Deploy mqtt-gateway
# Note: mqtt-gateway uses third-party images (eclipse-mosquitto, python:3.9-slim)
# No custom image build needed - just deploy the kustomize overlay
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

SERVICE_NAME="mqtt-gateway"
ENV="${DEPLOY_ENV:-dev}"

echo "============================================"
echo "  Deploying ${SERVICE_NAME} to ${ENV}"
echo "============================================"
echo "Note: ${SERVICE_NAME} uses third-party images, no build step needed."

# Deploy using kustomize
OVERLAY_DIR="${SCRIPT_DIR}/k8s/overlays/${ENV}"
if [ ! -d "$OVERLAY_DIR" ]; then
  echo "Error: Overlay directory $OVERLAY_DIR does not exist."
  exit 1
fi

kubectl apply -k "$OVERLAY_DIR"

echo "Waiting for rollout..."
kubectl rollout status deployment/${SERVICE_NAME} -n gdc-das-dev --timeout=120s

echo "============================================"
echo "  ${SERVICE_NAME} deployed successfully!"
echo "============================================"
kubectl get pods -n gdc-das-dev -l app=${SERVICE_NAME}