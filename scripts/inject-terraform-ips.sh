#!/bin/bash
# ==================================================================================
# DAS TERRAFORM IP & SECRET INJECTION SCRIPT
# ==================================================================================
# Extracts Terraform outputs and injects:
#   1. Static IPs      → Kustomize YAML manifests (safe to commit, no secrets)
#   2. TLS certs/keys  → ~/gdc-keys/<project>/ then Kubernetes Secrets
#   3. Auth tokens     → ~/gdc-keys/<project>/ then Kubernetes Secrets
#   4. UI passwords    → ~/gdc-keys/<project>/ then Kubernetes Secrets
#
# ⚠️  Secrets NEVER touch the git working tree. Nothing sensitive is written
#     into any path tracked by this repository.
#
# USAGE: bash scripts/inject-terraform-ips.sh
# PREREQS:
#   - terraform apply has been run in terraform/
#   - kubectl context is pointing at the target cluster (GKE or GDC)
#   - htpasswd is available: sudo apt-get install apache2-utils
# ==================================================================================

set -e

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${PROJECT_ROOT}/terraform"
NAMESPACE="gdc-das-dev"

echo "================================================================================"
echo "💉 DAS TERRAFORM IP & SECRET INJECTION"
echo "================================================================================"

# ── Preflight checks ────────────────────────────────────────────────────────────

if [ ! -f "${TF_DIR}/terraform.tfstate" ] && [ ! -d "${TF_DIR}/.terraform" ]; then
    echo "❌ Error: No Terraform state found in ${TF_DIR}."
    echo "   Run 'cd terraform && terraform apply' first."
    exit 1
fi

if ! command -v htpasswd &>/dev/null; then
    echo "❌ Error: 'htpasswd' is not installed."
    echo "   Install with: sudo apt-get install -y apache2-utils"
    exit 1
fi

if ! command -v kubectl &>/dev/null; then
    echo "❌ Error: 'kubectl' is not found in PATH."
    exit 1
fi

# ── Determine project ID and key storage directory ──────────────────────────────

PROJECT_ID=$(grep 'project_id' "${TF_DIR}/terraform.tfvars" 2>/dev/null | awk -F'"' '{print $2}')
if [ -z "$PROJECT_ID" ]; then
    echo "❌ Error: Could not determine project_id from terraform/terraform.tfvars"
    echo "   Ensure terraform.tfvars exists with a valid project_id entry."
    exit 1
fi

KEY_DIR="${HOME}/gdc-keys/${PROJECT_ID}"
mkdir -p "${KEY_DIR}"
chmod 700 "${KEY_DIR}"

echo "🔒 All secrets will be stored in: ${KEY_DIR}"
echo "   (Outside the repo — never committed to git)"
echo ""

# ── Fetch all Terraform outputs ──────────────────────────────────────────────────

cd "${TF_DIR}"
echo "📡 Fetching Terraform outputs..."

MQTT_RELAY_IP=$(terraform output -raw mqtt_relay_ip)
UI_INGRESS_IP=$(terraform output -raw ui_ingress_ip)
CLOUD_SQL_CONN=$(terraform output -raw cloud_sql_connection_name)
UI_USERNAME=$(terraform output -raw demo_ui_username)
DAS_WEB_UI_HOSTNAME=$(terraform output -raw das_web_ui_hostname)
DAS_WEB_TRIGGER_HOSTNAME=$(terraform output -raw das_web_trigger_hostname)

if [ -z "$MQTT_RELAY_IP" ] || [ -z "$UI_INGRESS_IP" ] || [ -z "$CLOUD_SQL_CONN" ]; then
    echo "❌ Error: One or more required Terraform outputs are empty."
    echo "   Check that 'terraform apply' completed successfully."
    exit 1
fi

echo "🔹 MQTT Relay IP:            ${MQTT_RELAY_IP}"
echo "🔹 UI Ingress IP:            ${UI_INGRESS_IP}"
echo "🔹 Cloud SQL Connection:     ${CLOUD_SQL_CONN}"
echo "🔹 das-web-ui hostname:      ${DAS_WEB_UI_HOSTNAME}"
echo "🔹 das-web-trigger hostname: ${DAS_WEB_TRIGGER_HOSTNAME}"
echo ""

# ── Extract all secrets to ~/gdc-keys/<project>/ ────────────────────────────────
# Uses 'terraform output -raw' which correctly handles PEM newlines.
# Nothing below writes into the git working tree.

echo "🔐 Extracting secrets to ${KEY_DIR}/ ..."

terraform output -raw mqtt_ca_cert      > "${KEY_DIR}/mqtt-ca.crt"
terraform output -raw mqtt_server_cert  > "${KEY_DIR}/mqtt-server.crt"
terraform output -raw mqtt_server_key   > "${KEY_DIR}/mqtt-server.key"
terraform output -raw mqtt_token        > "${KEY_DIR}/mqtt-token.txt"
terraform output -raw demo_ui_password  > "${KEY_DIR}/ui-password.txt"
terraform output -raw rabbitmq_password > "${KEY_DIR}/rabbitmq-password.txt"
terraform output -raw db_password       > "${KEY_DIR}/postgres-password.txt"

# Lock down private material
chmod 600 "${KEY_DIR}/mqtt-server.key"      \
          "${KEY_DIR}/mqtt-token.txt"        \
          "${KEY_DIR}/ui-password.txt"       \
          "${KEY_DIR}/rabbitmq-password.txt" \
          "${KEY_DIR}/postgres-password.txt"

echo "   ✅ mqtt-ca.crt              (CA cert — distribute to edge devices)"
echo "   ✅ mqtt-server.crt          (relay server cert)"
echo "   ✅ mqtt-server.key          (relay server private key, mode 0600)"
echo "   ✅ mqtt-token.txt           (MQTT auth token, mode 0600)"
echo "   ✅ ui-password.txt          (UI Basic Auth password, mode 0600)"
echo "   ✅ rabbitmq-password.txt    (RabbitMQ das-processor password, mode 0600)"
echo "   ✅ postgres-password.txt    (Cloud SQL Postgres password, mode 0600)"
echo ""

cd "${PROJECT_ROOT}"

# ── Patch Kustomize manifests — K8s service/ingress resource fields only ─────────
# NOTE: Application-level env vars (CLOUD_BROKER_HOST, PLOTLY_VISUALIZER_URL) are
# no longer injected via sed. They are delivered via the das-infra-config ConfigMap
# created in the K8s secrets section below, so pods always get the current value
# without any YAML mutation or placeholder brittleness.
# Only true K8s resource fields (loadBalancerIP, Ingress host) remain as sed.

echo "📝 Patching Kustomize manifests with static IPs..."

# 1. MQTT Relay Service — loadBalancerIP (K8s Service field — must live in YAML)
sed -i.bak "s/loadBalancerIP: .*/loadBalancerIP: ${MQTT_RELAY_IP}/g" \
    gke/mqtt-relay/k8s/base/service.yaml

# 2. UIs — update the Nginx Ingress controller install comment (informational only)
sed -i.bak "s|set controller.service.loadBalancerIP=.*|set controller.service.loadBalancerIP=${UI_INGRESS_IP}|g" \
    gke/plotly-visualizer/k8s/base/ingress.yaml

# 3. Inject hostnames into Nginx Ingress host rules (K8s Ingress resource field).
#    Idempotent: pattern matches any current hostname value — not a one-time placeholder.
#    Works on a fresh checkout and on every subsequent re-run regardless of current value.
sed -i.bak "s/- host: .*/- host: ${DAS_WEB_UI_HOSTNAME}/" \
    gke/das-web-ui/k8s/base/ingress.yaml
sed -i.bak "s/- host: .*/- host: ${DAS_WEB_TRIGGER_HOSTNAME}/" \
    gke/das-web-trigger/k8s/base/ingress.yaml

# 4. Cloud SQL connection name in cloud-sql-proxy args.
#    This is a positional arg to the proxy binary (not an env var), so ConfigMap
#    injection cannot be used. Pattern matches any valid "project:region:instance" string.
for DEPLOY_YAML in \
    gke/das-web-trigger/k8s/base/deployment.yaml \
    gke/plotly-visualizer/k8s/base/deployment.yaml \
    gke/gemini-assessor/k8s/base/deployment.yaml \
    gke/das-web-ui/k8s/base/deployment.yaml \
    gdc/edge-uplink/k8s/base/deployment.yaml; do
    sed -i.bak "s|\"[a-z0-9_-]*:[a-z0-9_-]*:[a-z0-9_-]*\"|\"${CLOUD_SQL_CONN}\"|g" "${DEPLOY_YAML}"
done

# Clean up sed backup files
find . -name "*.bak" -type f -delete

echo "   ✅ mqtt-relay service.yaml       → loadBalancerIP: ${MQTT_RELAY_IP}"
echo "   ✅ plotly-visualizer ingress.yaml → Nginx controller IP: ${UI_INGRESS_IP}"
echo "   ✅ das-web-ui ingress.yaml        → host: ${DAS_WEB_UI_HOSTNAME}"
echo "   ✅ das-web-trigger ingress.yaml   → host: ${DAS_WEB_TRIGGER_HOSTNAME}"
echo "   ✅ Cloud SQL connection name      → ${CLOUD_SQL_CONN}"
echo "   (CLOUD_BROKER_HOST, PLOTLY_VISUALIZER_URL → via das-infra-config ConfigMap)"
echo ""

# ── Create / update Kubernetes Secrets ───────────────────────────────────────────
# All secrets are created directly from ~/gdc-keys/<project>/.
# Nothing is piped from repo-tracked files.

echo "☸️  Creating Kubernetes Secrets and ConfigMaps in namespace: ${NAMESPACE} ..."
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

# --- das-infra-config ConfigMap (Terraform-derived values consumed by pods as env vars)
#     Replaces all sed-based env var injection in deployment YAMLs. Idempotent.
#     Consumers:
#       gdc/mqtt-bridge  → CLOUD_BROKER_HOST  (mqtt-relay-host)
#       gke/das-web-ui   → PLOTLY_VISUALIZER_URL (plotly-visualizer-url)
echo "🔹 das-infra-config ConfigMap..."
kubectl create configmap das-infra-config \
    --from-literal=mqtt-relay-host="${MQTT_RELAY_IP}" \
    --from-literal=plotly-visualizer-url="http://${UI_INGRESS_IP}" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ das-infra-config"
echo "      mqtt-relay-host          = ${MQTT_RELAY_IP}"
echo "      plotly-visualizer-url    = http://${UI_INGRESS_IP}"

# --- MQTT Relay TLS (used by gke/mqtt-relay pod to serve WSS on :443)
echo "🔹 mqtt-relay-tls ..."
kubectl create secret generic mqtt-relay-tls \
    --from-file=ca.crt="${KEY_DIR}/mqtt-ca.crt" \
    --from-file=tls.crt="${KEY_DIR}/mqtt-server.crt" \
    --from-file=tls.key="${KEY_DIR}/mqtt-server.key" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ mqtt-relay-tls"

# --- MQTT CA cert (used by gdc/mqtt-bridge to validate the relay's self-signed cert)
echo "🔹 mqtt-relay-ca ..."
kubectl create secret generic mqtt-relay-ca \
    --from-file=ca.crt="${KEY_DIR}/mqtt-ca.crt" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ mqtt-relay-ca"

# --- MQTT Token (Terraform-generated; replaces hardcoded 'ceraweek-demo-token')
#     Created as BOTH 'mqtt-token' (trigger scripts) and 'das-security-token'
#     (service-side validation) so they are guaranteed to match.
MQTT_TOKEN_VALUE=$(cat "${KEY_DIR}/mqtt-token.txt")

echo "🔹 mqtt-token ..."
kubectl create secret generic mqtt-token \
    --from-literal=token="${MQTT_TOKEN_VALUE}" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ mqtt-token"

echo "🔹 das-security-token ..."
kubectl create secret generic das-security-token \
    --from-literal=token="${MQTT_TOKEN_VALUE}" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ das-security-token (same Terraform-generated value as mqtt-token)"

# --- UI Basic Auth (bcrypt hash computed here, injected into Nginx)
echo "🔹 ui-basic-auth ..."
UI_PASSWORD=$(cat "${KEY_DIR}/ui-password.txt")
UI_HTPASSWD=$(htpasswd -nbB -C 10 "${UI_USERNAME}" "${UI_PASSWORD}")
kubectl create secret generic ui-basic-auth \
    --from-literal=auth="${UI_HTPASSWD}" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ ui-basic-auth (bcrypt hash for user: ${UI_USERNAME})"

# --- RabbitMQ credentials (Terraform-generated; used by mqtt-bridge, go-analyzer, go-simulator)
#     IMPORTANT: This secret must exist BEFORE deploying the RabbitMQ cluster.
#     The RabbitmqCluster resource reads RABBITMQ_DEFAULT_PASS from this secret via override.
echo "🔹 rabbitmq-credentials ..."
RABBITMQ_PASS=$(cat "${KEY_DIR}/rabbitmq-password.txt")
kubectl create secret generic rabbitmq-credentials \
    --from-literal=username="das-processor" \
    --from-literal=password="${RABBITMQ_PASS}" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo "   ✅ rabbitmq-credentials (Terraform-generated, user: das-processor)"

echo ""
echo "================================================================================"
echo "✅ IP Injection and Secret Provisioning Complete!"
echo ""
echo "   IPs are patched in repo manifests — safe to git commit."
echo "   All secret material lives in ${KEY_DIR}/ and Kubernetes only."
echo ""
echo "   UI login:     Username: ${UI_USERNAME}"
echo "   UI login:     Password: $(cat ${KEY_DIR}/ui-password.txt)"
echo "   MQTT CA cert: ${KEY_DIR}/mqtt-ca.crt  (distribute to IoT/edge devices)"
echo ""
echo "   DNS A records to create (both point at the same IP):"
echo "     ${DAS_WEB_UI_HOSTNAME}      →  ${UI_INGRESS_IP}   (das-web-ui portal)"
echo "     ${DAS_WEB_TRIGGER_HOSTNAME}  →  ${UI_INGRESS_IP}   (das-web-trigger event UI)"
echo "     (plotly-visualizer is reachable at http://${UI_INGRESS_IP}/ with no hostname)"
echo ""
echo "Next steps:"
echo "  1. SET DNS NOW (before rebuild):"
echo "     ${DAS_WEB_UI_HOSTNAME}      A  ${UI_INGRESS_IP}"
echo "     ${DAS_WEB_TRIGGER_HOSTNAME}  A  ${UI_INGRESS_IP}"
echo "     (Or add to /etc/hosts for local demo)"
echo ""
echo "  2. git add -p && git commit  (IP/hostname changes only — verify no secrets slip in)"
echo ""
echo "  3. For EACH cluster (switch kubectl context, then run):"
echo "       bash scripts/provision-k8s-secrets.sh ${PROJECT_ID}"
echo "     ✅ Reads TF-generated secrets (passwords, certs, tokens) from Secret Manager."
echo "     ✅ Reads SA JSON keys from local ~/gdc-keys/${PROJECT_ID}/."
echo "     ✅ No file copying between machines needed."
echo ""
echo "  4. Install Nginx Ingress Controller (if not already installed):"
echo "     helm install ingress-nginx ingress-nginx/ingress-nginx \\"
echo "       --set controller.service.loadBalancerIP=${UI_INGRESS_IP}"
echo ""
echo "  5. Deploy GKE services (builds all images, pushes, deploys):"
echo "     bash scripts/rebuild-gke.sh"
echo ""
echo "  6. Deploy GDC services after GKE is healthy (builds all images, pushes, deploys):"
echo "     bash scripts/rebuild-gdc.sh"
echo "================================================================================"
