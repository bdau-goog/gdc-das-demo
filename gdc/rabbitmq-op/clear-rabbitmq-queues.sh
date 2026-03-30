#!/bin/bash
# RabbitMQ Queue Clearing Script for DAS System

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
NAMESPACE="gdc-das-dev"
RABBITMQ_POD="rabbitmq-server-0"

echo -e "${BLUE}=== RabbitMQ Queue Clearing Script ===${NC}"
echo ""

# Function to check if kubectl is available
check_kubectl() {
    if ! command -v kubectl &> /dev/null; then
        echo -e "${RED}Error: kubectl is not installed or not in PATH${NC}"
        exit 1
    fi
    echo -e "${GREEN}✓ kubectl found${NC}"
}

# Function to check RabbitMQ pod status
check_rabbitmq() {
    echo -e "${YELLOW}Checking RabbitMQ pod status...${NC}"
    if ! kubectl get pod -n $NAMESPACE $RABBITMQ_POD &> /dev/null; then
        echo -e "${RED}Error: RabbitMQ pod '$RABBITMQ_POD' not found in namespace '$NAMESPACE'${NC}"
        exit 1
    fi
    echo -e "${GREEN}✓ RabbitMQ pod found${NC}"
}

# Function to list all queues
list_queues() {
    echo -e "${YELLOW}Current queues:${NC}"
    kubectl exec -n $NAMESPACE $RABBITMQ_POD -- rabbitmqctl list_queues name messages messages_ready messages_unacknowledged
}

# Function to purge a specific queue
purge_queue() {
    local queue_name=$1
    echo -e "${YELLOW}Purging queue: ${queue_name}${NC}"
    kubectl exec -n $NAMESPACE $RABBITMQ_POD -- rabbitmqctl purge_queue "$queue_name"
    echo -e "${GREEN}✓ Queue '${queue_name}' purged${NC}"
}

# Function to delete a specific queue
delete_queue() {
    local queue_name=$1
    echo -e "${YELLOW}Deleting queue: ${queue_name}${NC}"
    kubectl exec -n $NAMESPACE $RABBITMQ_POD -- rabbitmqctl delete_queue "$queue_name"
    echo -e "${GREEN}✓ Queue '${queue_name}' deleted${NC}"
}

# Function to purge all queues
purge_all_queues() {
    echo -e "${YELLOW}Getting list of all queues...${NC}"
    
    # Get all queue names (skip header line)
    local queues=$(kubectl exec -n $NAMESPACE $RABBITMQ_POD -- rabbitmqctl list_queues -q name | tail -n +2)
    
    if [ -z "$queues" ]; then
        echo -e "${GREEN}No queues to purge${NC}"
        return
    fi
    
    echo -e "${YELLOW}Found queues:${NC}"
    echo "$queues"
    echo ""
    
    # Purge each queue
    while IFS= read -r queue; do
        if [ -n "$queue" ]; then
            purge_queue "$queue"
        fi
    done <<< "$queues"
    
    echo -e "${GREEN}✓ All queues purged${NC}"
}

# Function to show menu
show_menu() {
    echo ""
    echo -e "${BLUE}=== Queue Management Options ===${NC}"
    echo "1. List all queues"
    echo "2. Purge streaming-analyzer-queue (clear messages, keep queue)"
    echo "3. Delete streaming-analyzer-queue (remove completely)"
    echo "4. Purge ALL queues (clear messages from all queues)"
    echo "5. Exit"
    echo ""
}

# Main execution
main() {
    check_kubectl
    check_rabbitmq
    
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
                echo -e "${RED}WARNING: This will delete the queue completely!${NC}"
                read -p "Are you sure? (y/N): " -n 1 -r
                echo ""
                if [[ $REPLY =~ ^[Yy]$ ]]; then
                    delete_queue "streaming-analyzer-queue"
                else
                    echo "Cancelled"
                fi
                ;;
            4)
                echo ""
                echo -e "${RED}WARNING: This will purge ALL queues!${NC}"
                read -p "Are you sure? (y/N): " -n 1 -r
                echo ""
                if [[ $REPLY =~ ^[Yy]$ ]]; then
                    purge_all_queues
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

# Command-line options for automation
if [ "$1" = "--purge-all" ]; then
    check_kubectl
    check_rabbitmq
    purge_all_queues
    exit 0
elif [ "$1" = "--purge-sa" ]; then
    check_kubectl
    check_rabbitmq
    purge_queue "streaming-analyzer-queue"
    exit 0
elif [ "$1" = "--list" ]; then
    check_kubectl
    check_rabbitmq
    list_queues
    exit 0
fi

main
