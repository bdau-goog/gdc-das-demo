#!/bin/bash
set -e

NAMESPACE="gdc-das-dev"
ENV="${DEPLOY_ENV:-dev}"

echo "🚀 Starting MQTT Relay (Cloud)..."

# Apply Deployment (Kustomize)
echo "🚀 Applying Relay Deployment..."
DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
kubectl apply -k "${DIR}/k8s/overlays/${ENV}"

echo "✅ Relay Deployed!"
echo "   Monitor logs with: kubectl logs -n $NAMESPACE -l app=mqtt-relay -f"
