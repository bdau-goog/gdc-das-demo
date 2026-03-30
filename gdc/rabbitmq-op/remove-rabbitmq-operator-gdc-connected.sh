#!/bin/bash
# Remove RabbitMQ from GDC-Connected
# Reverses the actions of deploy-rabbitmq-operator-gdc-connected.sh

set -e

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

OPERATOR_NAMESPACE="rabbitmq-system"
CLUSTER_NAMESPACE="gdc-das-dev"

echo -e "${BLUE}=== Removing RabbitMQ from GDC-Connected ===${NC}"
echo ""

# 1. Delete RabbitMQ Cluster
echo -e "${YELLOW}Deleting RabbitMQ Cluster...${NC}"
CLUSTER_KUSTOMIZE="gdc/rabbitmq-op/k8s/overlays/gdc"
if [ ! -d "$CLUSTER_KUSTOMIZE" ]; then
    CLUSTER_KUSTOMIZE="k8s/overlays/gdc" # Fallback
fi

if kubectl get rabbitmqcluster rabbitmq -n $CLUSTER_NAMESPACE &> /dev/null; then
    kubectl delete -k "$CLUSTER_KUSTOMIZE"
    echo -e "${GREEN}✓ RabbitMQ Cluster deleted${NC}"
else
    echo -e "${GREEN}✓ RabbitMQ Cluster not found${NC}"
fi

# 2. Delete Topology
echo -e "${YELLOW}Deleting Topology resources...${NC}"
TOPOLOGY_MANIFEST="gdc/rabbitmq-op/k8s/base/rabbitmq-topology.yaml"
if [ ! -f "$TOPOLOGY_MANIFEST" ]; then
    TOPOLOGY_MANIFEST="k8s/base/rabbitmq-topology.yaml" # Fallback
fi

if [ -f "$TOPOLOGY_MANIFEST" ]; then
    kubectl delete -f "$TOPOLOGY_MANIFEST" --ignore-not-found
    echo -e "${GREEN}✓ Topology deleted${NC}"
fi

# 3. Uninstall Operator
echo -e "${YELLOW}Uninstalling RabbitMQ Cluster Operator...${NC}"
kubectl delete -f "https://github.com/rabbitmq/cluster-operator/releases/latest/download/cluster-operator.yml" --ignore-not-found
echo -e "${GREEN}✓ Operator uninstalled${NC}"

# 4. Delete Operator Namespace
echo -e "${YELLOW}Deleting Operator Namespace ($OPERATOR_NAMESPACE)...${NC}"
kubectl delete namespace $OPERATOR_NAMESPACE --ignore-not-found
echo -e "${GREEN}✓ Operator Namespace deleted${NC}"

# 5. Optional: Cluster Namespace Cleanup
echo -e "${YELLOW}Note: Namespace '$CLUSTER_NAMESPACE' was NOT deleted as it contains the application stack.${NC}"

echo ""
echo -e "${GREEN}=== Removal Complete ===${NC}"
