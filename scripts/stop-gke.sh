#!/bin/bash
# 'set -e' is removed so the script doesn't exit on a single failure, 
# though --ignore-not-found handles the most common 'failure' case.

NAMESPACE="gdc-das-dev"

echo "🛑 Deleting Data-Path Services in order..."

# List of deployments to remove in specific order
deployments=(
    "das-web-trigger"
    "mqtt-relay"
    "gemini-assessor"
    "plotly-visualizer"
    "das-web-ui"
)

for deploy in "${deployments[@]}"; do
    echo "   Processing $deploy..."
    # --ignore-not-found prevents the "Error from server (NotFound)" message
    kubectl delete deployment "$deploy" -n "$NAMESPACE" --ignore-not-found=true
done

echo "⏳ Waiting for pods to terminate..."
# Optional: wait for deletion to finalize to prevent 'stale' connections 
# when you restart the services in the next session.
kubectl wait --for=delete pod -l "app.kubernetes.io/part-of=gdc-das" -n "$NAMESPACE" --timeout=30s 2>/dev/null || true

echo "✅ All data-path services stopped (or were not running)."
