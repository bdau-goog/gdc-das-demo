#!/bin/bash
# ==================================================================================
# DAS K8S SECRETS PROVISIONING SCRIPT
# ==================================================================================
# Creates all Kubernetes secrets in the target cluster.
#
# TF-GENERATED SECRETS (passwords, TLS certs, tokens):
#   Read from GCP Secret Manager (primary) or ~/gdc-keys/<project>/ (fallback).
#   Secret Manager is populated automatically by 'terraform apply'.
#   Any machine authenticated with 'gcloud auth' and secretmanager.secretAccessor
#   on the project can run this script — no file copying needed.
#
# SA JSON KEYS (image pull, Cloud SQL, BigQuery):
#   Always read from ~/gdc-keys/<project>/ (written by reset-iam-infrastructure.sh).
#
# USAGE:
#   bash scripts/provision-k8s-secrets.sh <project_id>
#   bash scripts/provision-k8s-secrets.sh ceraweek-03363036-project-3
# ==================================================================================

set -e

PROJECT_ID=${1:-gdc-so}
KEY_DIR="$HOME/gdc-keys/$PROJECT_ID"
NAMESPACE="gdc-das-dev"

echo "================================================================================"
echo "☸️  PROVISIONING KUBERNETES SECRETS ☸️"
echo "Target Namespace: $NAMESPACE"
echo "Project Context:  $PROJECT_ID"
echo "Key Source:       GCP Secret Manager (ceraweek-03363036-project-3) + local fallback: $KEY_DIR"
echo "================================================================================"

# ----------------------------------------------------------------------------------
# Secret Manager helper
# Usage: VALUE=$(sm_read "das-secret-name" "/path/to/local/fallback")
# Tries Secret Manager first; falls back to local file; warns if both missing.
# ----------------------------------------------------------------------------------
sm_read() {
    local secret_id="$1"
    local fallback_file="$2"
    local value=""

    if value=$(gcloud secrets versions access latest \
                   --secret="${secret_id}" \
                   --project="${PROJECT_ID}" \
                   2>/dev/null) && [ -n "$value" ]; then
        echo "   🔐 Secret Manager: ${secret_id}" >&2
    elif [ -f "${fallback_file}" ]; then
        value=$(cat "${fallback_file}")
        echo "   📁 Local fallback: ${fallback_file}" >&2
    else
        echo "   ⚠️  Not found: Secret Manager '${secret_id}' or local '${fallback_file}'" >&2
        echo "   ⚠️  Run 'cd terraform && terraform apply' to populate Secret Manager." >&2
        value=""
    fi
    printf '%s' "$value"
}

# ----------------------------------------------------------------------------------
# Read all TF-generated secrets upfront (SM primary, local file fallback)
# ----------------------------------------------------------------------------------
echo ""
echo "🔍 Reading TF-generated secrets..."
MQTT_TOKEN=$(sm_read "das-mqtt-token"        "${KEY_DIR}/mqtt-token.txt")
MQTT_CA=$(sm_read    "das-mqtt-ca-cert"      "${KEY_DIR}/mqtt-ca.crt")
RMQ_PASS=$(sm_read   "das-rabbitmq-password" "${KEY_DIR}/rabbitmq-password.txt")
PG_PASS=$(sm_read    "das-postgres-password" "${KEY_DIR}/postgres-password.txt")

# ----------------------------------------------------------------------------------
# Namespace
# ----------------------------------------------------------------------------------
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

# ----------------------------------------------------------------------------------
# 1. Image Pull Secret (from local SA key — written by reset-iam-infrastructure.sh)
# ----------------------------------------------------------------------------------
echo "🔹 Creating gcr-json-key..."
if [ -f "$KEY_DIR/gdc-image-puller.json" ]; then
    kubectl create secret docker-registry gcr-json-key \
        --docker-server=us-central1-docker.pkg.dev \
        --docker-username=_json_key \
        --docker-password="$(cat $KEY_DIR/gdc-image-puller.json)" \
        --namespace="$NAMESPACE" \
        --dry-run=client -o yaml | kubectl apply -f -
    echo "   ✅ Secret created"
else
    echo "   ❌ Missing key: $KEY_DIR/gdc-image-puller.json"
    echo "      Run: bash scripts/reset-iam-infrastructure.sh $PROJECT_ID"
fi

# ----------------------------------------------------------------------------------
# 2. Application SA Keys (from local files — written by reset-iam-infrastructure.sh)
# ----------------------------------------------------------------------------------
create_sa_secret() {
    local secret_name=$1
    local key_file=$2
    echo "🔹 Creating $secret_name..."
    if [ -f "$KEY_DIR/$key_file" ]; then
        kubectl create secret generic "$secret_name" \
            --from-file=key.json="$KEY_DIR/$key_file" \
            --namespace="$NAMESPACE" \
            --dry-run=client -o yaml | kubectl apply -f -
        echo "   ✅ Secret created"
    else
        echo "   ❌ Missing key: $key_file (run reset-iam-infrastructure.sh)"
    fi
}

create_sa_secret "das-store-key"    "das-store-sa.json"
create_sa_secret "das-logger-key"   "das-logger-sa.json"
create_sa_secret "das-assessor-key" "das-assessor-sa.json"
create_sa_secret "das-viewer-key"   "das-viewer-sa.json"

# ----------------------------------------------------------------------------------
# 3. Database & App Credentials (TF-generated — from Secret Manager or local file)
# ----------------------------------------------------------------------------------
echo "🔹 Creating rabbitmq-credentials..."
if [ -n "$RMQ_PASS" ]; then
    kubectl create secret generic rabbitmq-credentials \
        --namespace="$NAMESPACE" \
        --from-literal=username="das-processor" \
        --from-literal=password="${RMQ_PASS}" \
        --dry-run=client -o yaml | kubectl apply -f -
    echo "   ✅ Secret created"
else
    echo "   ⚠️  Skipping rabbitmq-credentials — no value available."
fi

echo "🔹 Creating postgres-credentials..."
if [ -n "$PG_PASS" ]; then
    kubectl create secret generic postgres-credentials \
        --namespace="$NAMESPACE" \
        --from-literal=username="postgres" \
        --from-literal=password="${PG_PASS}" \
        --dry-run=client -o yaml | kubectl apply -f -
    echo "   ✅ Secret created"
else
    echo "   ⚠️  Skipping postgres-credentials — no value available."
fi

echo "🔹 Creating maps-api-key..."
MAPS_KEY_FILE="$KEY_DIR/maps-api-key.txt"
if [ -f "$MAPS_KEY_FILE" ]; then
    kubectl create secret generic maps-api-key \
        --namespace="$NAMESPACE" \
        --from-file=api_key="$MAPS_KEY_FILE" \
        --dry-run=client -o yaml | kubectl apply -f -
    echo "   ✅ Secret created using $MAPS_KEY_FILE"
else
    echo "   ⚠️  No API key found at $MAPS_KEY_FILE"
    echo "   ⚠️  Creating a dummy placeholder key. Mapbox/Google Maps will fail to load."
    kubectl create secret generic maps-api-key \
        --namespace="$NAMESPACE" \
        --from-literal=api_key="DUMMY_KEY_MISSING" \
        --dry-run=client -o yaml | kubectl apply -f -
fi

# ----------------------------------------------------------------------------------
# 4. MQTT / Security Secrets (TF-generated — from Secret Manager or local file)
# ----------------------------------------------------------------------------------
if [ -n "$MQTT_TOKEN" ]; then
    echo "🔹 Creating das-security-token..."
    kubectl create secret generic das-security-token \
        --namespace="$NAMESPACE" \
        --from-literal=token="${MQTT_TOKEN}" \
        --dry-run=client -o yaml | kubectl apply -f -
    echo "   ✅ Secret created"

    echo "🔹 Creating mqtt-token..."
    kubectl create secret generic mqtt-token \
        --namespace="$NAMESPACE" \
        --from-literal=token="${MQTT_TOKEN}" \
        --dry-run=client -o yaml | kubectl apply -f -
    echo "   ✅ Secret created"
else
    echo "   ⚠️  Skipping mqtt-token and das-security-token — no value available."
    echo "   ⚠️  Run 'cd terraform && terraform apply' to populate Secret Manager."
fi

# mqtt-relay-ca: TLS CA certificate used by gdc/mqtt-bridge to verify the GKE
# mqtt-relay server certificate over WSS. Must exist on BOTH clusters.
echo "🔹 Creating mqtt-relay-ca (TLS CA for bridge → relay TLS verification)..."
if [ -n "$MQTT_CA" ]; then
    kubectl create secret generic mqtt-relay-ca \
        --namespace="$NAMESPACE" \
        --from-literal=ca.crt="${MQTT_CA}" \
        --dry-run=client -o yaml | kubectl apply -f -
    echo "   ✅ Secret created"
else
    echo "   ⚠️  Skipping mqtt-relay-ca — no CA cert available."
    echo "   ⚠️  mqtt-bridge will fail to mount its volume without this secret."
fi

# mqtt-relay-creds: Bridge → GKE relay credentials. Relay uses allow_anonymous true
# so the password is not validated by the broker. Token used as password for consistency.
echo "🔹 Creating mqtt-relay-creds (Bridge → GKE Cloud)..."
if [ -n "$MQTT_TOKEN" ]; then
    RELAY_PASS="${MQTT_TOKEN}"
else
    RELAY_PASS=$(openssl rand -hex 16)
    echo "   ⚠️  MQTT token not available; using a generated random value for relay-pass."
fi
kubectl create secret generic mqtt-relay-creds \
    --namespace="$NAMESPACE" \
    --from-literal=username="relay-user" \
    --from-literal=password="${RELAY_PASS}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ Secret created"

# ----------------------------------------------------------------------------------
# 5. Infrastructure ConfigMap (non-secret Terraform-derived values for pod env vars)
# ----------------------------------------------------------------------------------
# das-infra-config holds values consumed by pods via configMapKeyRef:
#   mqtt-relay-host       → gdc/mqtt-bridge CLOUD_BROKER_HOST
#   plotly-visualizer-url → gke/das-web-ui  PLOTLY_VISUALIZER_URL
#
# The authoritative source is inject-terraform-ips.sh (runs on the GKE VM with TF state).
# This fallback path supports GDC from-scratch where Terraform is not available on the Mac:
#   - mqtt-relay-host is read from the committed gke/mqtt-relay/k8s/base/service.yaml
#     (always current because inject-terraform-ips.sh patched it and it was git-committed)
#   - plotly-visualizer-url uses a placeholder (das-web-ui is GKE-only; not needed on GDC)
#
# On GKE, inject-terraform-ips.sh creates the ConfigMap with correct values for both keys.
PROJECT_ROOT_PS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MQTT_RELAY_IP_PS=$(grep 'loadBalancerIP:' "${PROJECT_ROOT_PS}/gke/mqtt-relay/k8s/base/service.yaml" 2>/dev/null \
    | awk '{print $2}' | head -1)

echo "🔹 das-infra-config ConfigMap..."
if [ -n "$MQTT_RELAY_IP_PS" ]; then
    kubectl create configmap das-infra-config \
        --from-literal=mqtt-relay-host="${MQTT_RELAY_IP_PS}" \
        --from-literal=plotly-visualizer-url="http://${MQTT_RELAY_IP_PS}" \
        --namespace="$NAMESPACE" \
        --dry-run=client -o yaml | kubectl apply -f -
    echo "   ✅ das-infra-config (mqtt-relay-host=${MQTT_RELAY_IP_PS})"
    echo "      Run inject-terraform-ips.sh on the GKE VM for the authoritative plotly-visualizer-url"
else
    echo "   ⚠️  Could not read loadBalancerIP from gke/mqtt-relay/k8s/base/service.yaml"
    echo "      Run inject-terraform-ips.sh on the GKE VM first, then git pull here."
fi

# ----------------------------------------------------------------------------------
# 6. Service Account for Image Pulling
# ----------------------------------------------------------------------------------
echo "🔹 Patching default ServiceAccount with imagePullSecrets..."
kubectl patch serviceaccount default \
    -p '{"imagePullSecrets": [{"name": "gcr-json-key"}]}' \
    -n "$NAMESPACE"
echo "   ✅ Patched default SA"

echo "🔹 Creating das-puller-sa..."
kubectl apply -f - <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: das-puller-sa
  namespace: $NAMESPACE
imagePullSecrets:
- name: gcr-json-key
EOF
echo "   ✅ Created das-puller-sa"

echo "================================================================================"
echo "✅ Secrets Provisioning Complete!"
echo "================================================================================"
