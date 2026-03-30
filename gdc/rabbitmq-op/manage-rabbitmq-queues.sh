#!/bin/bash
# RabbitMQ Queue Management Script for Helm Deployment

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

NAMESPACE="rabbitmq-system"
RABBITMQ_POD="rabbitmq-0"

echo -e "${BLUE}=== RabbitMQ Queue Management ===${NC}"
echo ""

# Check kubectl
if ! command -v kubectl &> /dev/null; then
    echo -e "${RED}Error: kubectl not found${NC}"
    exit 1
fi

# Check RabbitMQ pod
if ! kubectl get pod -n $NAMESPACE $RABBITMQ_POD &> /dev/null; then
    echo -e "${RED}Error: RabbitMQ pod not found${NC}"
    exit 1
fi

echo -e "${GREEN}✓ RabbitMQ pod found${NC}"
echo ""

# List queues
list_queues() {
    echo -e "${YELLOW}Current queues:${NC}"
    kubectl exec -n $NAMESPACE $RABBITMQ_POD -- rabbitmqctl list_queues name messages messages_ready messages_unacknowledged
}

# Purge queue (clear messages, keep queue)
purge_queue() {
    local queue_name=$1
    echo -e "${YELLOW}Purging queue: ${queue_name}${NC}"
    kubectl exec -n $NAMESPACE $RABBITMQ_POD -- rabbitmqctl purge_queue "$queue_name"
    echo -e "${GREEN}✓ Queue purged${NC}"
}

# Purge all queues
purge_all() {
    echo -e "${YELLOW}Getting all queues...${NC}"
    local queues=$(kubectl exec -n $NAMESPACE $RABBITMQ_POD -- rabbitmqctl list_queues -q name | tail -n +2)
    
    if [ -z "$queues" ]; then
        echo -e "${GREEN}No queues found${NC}"
        return
    fi
    
    echo "$queues"
    echo ""
    
    while IFS= read -r queue; do
        if [ -n "$queue" ]; then
            purge_queue "$queue"
        fi
    done <<< "$queues"
    
    echo -e "${GREEN}✓ All queues purged${NC}"
}

# Menu
show_menu() {
    echo ""
    echo -e "${BLUE}=== Options ===${NC}"
    echo "1. List all queues"
    echo "2. Purge streaming-analyzer-queue"
    echo "3. Purge ml-data-logger-queue"
    echo "4. Purge ALL queues"
    echo "5. Exit"
    echo ""
}

# Main menu loop
main() {
    while true; do
        show_menu
        read -p "Select option (1-5): " choice
        
        case $choice in
            1)
                echo ""
                list_queues
                ;;
            2)
                echo ""
                purge_queue "streaming-analyzer-queue"
                ;;
            3)
                echo ""
                purge_queue "ml-data-logger-queue"
                ;;
            4)
                echo ""
                echo -e "${RED}WARNING: This will purge ALL queues!${NC}"
                read -p "Are you sure? (y/N): " -n 1 -r
                echo ""
                if [[ $REPLY =~ ^[Yy]$ ]]; then
                    purge_all
                else
                    echo "Cancelled"
                fi
                ;;
            5)
                echo "Exiting..."
                exit 0
                ;;
            *)
                echo -e "${RED}Invalid option${NC}"
                ;;
        esac
    done
}

# CLI options
case "$1" in
    --list)
        list_queues
        ;;
    --purge-all)
        purge_all
        ;;
    --purge-sa)
        purge_queue "streaming-analyzer-queue"
        ;;
    --purge-ml)
        purge_queue "ml-data-logger-queue"
        ;;
    *)
        main
        ;;
esac