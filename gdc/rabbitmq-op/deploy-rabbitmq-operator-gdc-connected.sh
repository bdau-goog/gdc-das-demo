#!/bin/bash
# Deploy RabbitMQ using Official Cluster Operator with Helm for GDC-Connected
# Target: GDC-Connected (gdc-das-dev namespace, robin-immediate storage)

set -e

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

OPERATOR_NAMESPACE="gdc-das-dev"
CLUSTER_NAMESPACE="gdc-das-dev"
PROJECT_ID="${1:-ceraweek-03363036-project-3}"
KEY_DIR="${HOME}/gdc-keys/${PROJECT_ID}"

echo -e "${BLUE}=== RabbitMQ Cluster Operator Deployment (GDC-Connected) ===${NC}"
echo ""

# Check prerequisites
if ! command -v kubectl &> /dev/null; then
    echo -e "${RED}Error: kubectl not found${NC}"
    exit 1
fi

if ! command -v helm &> /dev/null; then
    echo -e "${RED}Error: helm not found${NC}"
    exit 1
fi

echo -e "${GREEN}✓ Prerequisites checked${NC}"
echo ""

# Create namespaces
echo -e "${YELLOW}Creating namespaces...${NC}"
kubectl create namespace $CLUSTER_NAMESPACE --dry-run=client -o yaml | kubectl apply -f -
echo -e "${GREEN}✓ Namespaces ready${NC}"

# ── Read password from Secret Manager (local file fallback) ──────────────────
# Must happen BEFORE applying the RabbitmqCluster so rabbitmq-credentials exists
# at first-boot initialization. RabbitMQ reads RABBITMQ_DEFAULT_PASS from this
# secret and stores it in Mnesia on first startup.
echo -e "${YELLOW}Reading RabbitMQ password from Secret Manager...${NC}"
if RMQ_PASS=$(gcloud secrets versions access latest \
                  --secret="das-rabbitmq-password" \
                  --project="${PROJECT_ID}" \
                  2>/dev/null) && [ -n "$RMQ_PASS" ]; then
    echo -e "${GREEN}✓ Password from Secret Manager (das-rabbitmq-password)${NC}"
elif [ -f "${KEY_DIR}/rabbitmq-password.txt" ]; then
    RMQ_PASS=$(cat "${KEY_DIR}/rabbitmq-password.txt")
    echo -e "${GREEN}✓ Password from local file: ${KEY_DIR}/rabbitmq-password.txt${NC}"
else
    echo -e "${RED}❌ No password source found.${NC}"
    echo -e "${RED}   Run 'cd terraform && terraform apply' to populate Secret Manager.${NC}"
    exit 1
fi

echo -e "${YELLOW}Creating/updating rabbitmq-credentials secret...${NC}"
kubectl create secret generic rabbitmq-credentials \
    --namespace="${CLUSTER_NAMESPACE}" \
    --from-literal=username="das-processor" \
    --from-literal=password="${RMQ_PASS}" \
    --dry-run=client -o yaml | kubectl apply -f -
echo -e "${GREEN}✓ rabbitmq-credentials created/updated${NC}"
echo ""

# Install RabbitMQ Cluster Operator via Helm
echo -e "${YELLOW}Installing RabbitMQ Cluster Operator...${NC}"
helm repo add bitnami-oci https://marketplace.azurecr.io/helm/v1/repo 2>/dev/null || true
helm repo update 2>/dev/null || true

# Install using official operator (Cluster Operator)
# Download and modify to use the correct namespace
echo -e "${YELLOW}Downloading and configuring Operator for namespace $OPERATOR_NAMESPACE...${NC}"
curl -L "https://github.com/rabbitmq/cluster-operator/releases/latest/download/cluster-operator.yml" -o cluster-operator.yml
# Use portable sed pattern (works on both Linux and macOS)
sed "s/namespace: rabbitmq-system/namespace: $OPERATOR_NAMESPACE/g" cluster-operator.yml > cluster-operator-mod.yml
mv cluster-operator-mod.yml cluster-operator.yml
kubectl apply -f cluster-operator.yml
rm cluster-operator.yml

echo -e "${GREEN}✓ Operator installed in $OPERATOR_NAMESPACE${NC}"
echo ""

# Wait for operator to be ready
echo -e "${YELLOW}Waiting for operator to be ready...${NC}"
kubectl wait --for=condition=available --timeout=300s \
  deployment/rabbitmq-cluster-operator \
  -n $OPERATOR_NAMESPACE 2>/dev/null || \
  kubectl wait --for=condition=available --timeout=300s \
  deployment/rabbitmq-cluster-operator \
  -n default

echo -e "${GREEN}✓ Operator ready${NC}"
echo ""

# Deploy RabbitMQ Cluster (GDC-Connected Overlay)
echo -e "${YELLOW}Deploying RabbitMQ cluster (gdc-connected)...${NC}"
# Use Kustomize to apply the overlay (adjust path if running from root)
OVERLAY_PATH="gdc/rabbitmq-op/k8s/overlays/gdc"
if [ ! -d "$OVERLAY_PATH" ]; then
    OVERLAY_PATH="k8s/overlays/gdc" # Fallback if running from rabbitmq-op/
fi
kubectl apply -k "$OVERLAY_PATH"
echo -e "${GREEN}✓ Cluster configuration applied${NC}"

# Wait for RabbitMQ to be ready in the CLUSTER namespace
echo -e "${YELLOW}Waiting for RabbitMQ cluster to be ready (this may take 2-3 minutes)...${NC}"
kubectl wait --for=condition=AllReplicasReady --timeout=300s \
  rabbitmqcluster/rabbitmq -n $CLUSTER_NAMESPACE

echo -e "${GREEN}✓ RabbitMQ cluster ready${NC}"
echo ""

# Apply topology (Secret definition)
echo -e "${YELLOW}Applying RabbitMQ topology definition...${NC}"
TOPOLOGY_PATH="gdc/rabbitmq-op/k8s/base/rabbitmq-topology.yaml"
if [ ! -f "$TOPOLOGY_PATH" ]; then
    TOPOLOGY_PATH="k8s/base/rabbitmq-topology.yaml" # Fallback
fi
kubectl apply -f "$TOPOLOGY_PATH"
echo -e "${GREEN}✓ Topology definition applied${NC}"

# Configure topology via Management API
echo -e "${YELLOW}Configuring exchanges, queues, and bindings via API...${NC}"
sleep 10

# Retrieve password from secret to avoid hardcoding
RABBITMQ_PASS=$(kubectl get secret rabbitmq-credentials -n $CLUSTER_NAMESPACE -o jsonpath='{.data.password}' | base64 -d)

# If retrieval fails, warn but try default
if [ -z "$RABBITMQ_PASS" ]; then
    echo -e "${RED}Warning: Could not retrieve password from rabbitmq-credentials. Using default 'secure-password'.${NC}"
    RABBITMQ_PASS="secure-password"
fi

kubectl run rabbitmq-config-gdc --rm -i --restart=Never --image=curlimages/curl \
--namespace=$CLUSTER_NAMESPACE \
-- sh << EOF
sleep 10
RABBITMQ_URL="http://rabbitmq.$CLUSTER_NAMESPACE.svc.cluster.local:15672"
AUTH="das-processor:$RABBITMQ_PASS"

echo "Configuring RabbitMQ at \$RABBITMQ_URL..."

# Declare Exchanges
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/exchanges/%2F/das.strain.data" \
  -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/exchanges/%2F/das.control.events" \
  -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/exchanges/%2F/das.anomaly.events" \
  -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/exchanges/%2F/das.ml_training.data" \
  -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'

# Declare Queues
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/queues/%2F/streaming-analyzer-queue" \
  -H "Content-Type: application/json" -d '{"durable":true}'
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/queues/%2F/ml-data-logger-queue" \
  -H "Content-Type: application/json" -d '{"durable":true}'
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/queues/%2F/das.storage.analyzer" \
  -H "Content-Type: application/json" -d '{"durable":true}'
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/queues/%2F/das.storage.simulator" \
  -H "Content-Type: application/json" -d '{"durable":true}'

# Declare Exchanges (Storage)
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/exchanges/%2F/das.storage" \
  -H "Content-Type: application/json" -d '{"type":"topic","durable":true}'

# Create Bindings
curl -sf -o /dev/null -u \$AUTH -X POST "\${RABBITMQ_URL}/api/bindings/%2F/e/das.strain.data/q/streaming-analyzer-queue" \
  -H "Content-Type: application/json" -d '{"routing_key":"strain.#"}'
curl -sf -o /dev/null -u \$AUTH -X POST "\${RABBITMQ_URL}/api/bindings/%2F/e/das.ml_training.data/q/ml-data-logger-queue" \
  -H "Content-Type: application/json" -d '{"routing_key":"strain.ml.#"}'
curl -sf -o /dev/null -u \$AUTH -X POST "\${RABBITMQ_URL}/api/bindings/%2F/e/das.storage/q/das.storage.analyzer" \
  -H "Content-Type: application/json" -d '{"routing_key":"analyzer.#"}'
curl -sf -o /dev/null -u \$AUTH -X POST "\${RABBITMQ_URL}/api/bindings/%2F/e/das.storage/q/das.storage.simulator" \
  -H "Content-Type: application/json" -d '{"routing_key":"simulator.#"}'

# Apply Queue Policies
curl -sf -o /dev/null -u \$AUTH -X PUT "\${RABBITMQ_URL}/api/policies/%2F/das-queue-policy" \
  -H "Content-Type: application/json" \
  -d '{
    "pattern": ".*",
    "definition": {
      "queue-mode": "lazy"
    },
    "priority": 1,
    "apply-to": "queues"
  }'

echo "Topology configured successfully!"
EOF

echo -e "${GREEN}✓ Topology configured${NC}"
echo ""

# Get LoadBalancer IPs
echo -e "${YELLOW}Waiting for LoadBalancer IPs...${NC}"
sleep 10

MGMT_IP=$(kubectl get svc rabbitmq-management-lb -n $CLUSTER_NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "pending")
AMQP_IP=$(kubectl get svc rabbitmq-amqp-lb -n $CLUSTER_NAMESPACE -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "pending")

echo ""
echo -e "${BLUE}=== RabbitMQ Access Information ===${NC}"
echo -e "${GREEN}Management UI: http://${MGMT_IP}:15672${NC}"
echo -e "${GREEN}AMQP Endpoint: amqp://${AMQP_IP}:5672${NC}"
echo -e "${GREEN}Username: das-processor${NC}"
echo -e "${GREEN}Password: (from rabbitmq-credentials secret)${NC}"
echo ""
echo -e "${YELLOW}Note: If IPs show 'pending', check: kubectl get svc -n $CLUSTER_NAMESPACE${NC}"
echo ""
echo -e "${GREEN}=== Deployment Complete! ===${NC}"
