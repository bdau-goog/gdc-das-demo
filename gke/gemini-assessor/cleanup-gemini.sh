#!/bin/bash

# ============================================================================
# Complete Cleanup Script for Gemini Assessor
# Removes all Kubernetes resources to allow fresh deployment
# ============================================================================

set -e

NAMESPACE="gdc-das-dev"
APP_LABEL="app=gemini-assessor"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

function log_info() {
    echo -e "${BLUE}ℹ️  $1${NC}"
}

function log_success() {
    echo -e "${GREEN}✅ $1${NC}"
}

function log_warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

function log_error() {
    echo -e "${RED}❌ $1${NC}"
}

echo "================================================================================"
log_warning "Gemini Assessor - Complete Cleanup"
echo "================================================================================"
echo ""

log_info "This will delete:"
echo "  - CronJob: gemini-assessments"
echo "  - All jobs with label: $APP_LABEL"
echo "  - All pods with label: $APP_LABEL"
echo ""

read -p "Continue with cleanup? (y/n) " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    log_warning "Cleanup cancelled"
    exit 0
fi

echo ""

# ============================================================================
# 1. Delete Deployment
# ============================================================================
log_info "Step 1/2: Deleting Deployment..."

if kubectl get deployment gemini-assessor -n $NAMESPACE &>/dev/null; then
    kubectl delete deployment gemini-assessor -n $NAMESPACE
    log_success "Deployment deleted"
else
    log_info "Deployment not found (already deleted or never created)"
fi

echo ""

# ============================================================================
# 2. Delete all Pods (in case any are orphaned)
# ============================================================================
log_info "Step 2/2: Deleting all Pods..."

PODS=$(kubectl get pods -n $NAMESPACE -l $APP_LABEL -o name 2>/dev/null || echo "")

if [ -n "$PODS" ]; then
    echo "$PODS" | while read pod; do
        echo "  Deleting: $pod"
    done
    kubectl delete pods -n $NAMESPACE -l $APP_LABEL --force --grace-period=0
    log_success "All pods deleted"
else
    log_info "No pods found"
fi

echo ""

# ============================================================================
# 3. Verify Cleanup
# ============================================================================
log_info "Step 3/2: Verifying cleanup..."
echo ""

# Check Deployment
if kubectl get deployment gemini-assessor -n $NAMESPACE &>/dev/null; then
    log_error "Deployment still exists!"
else
    log_success "Deployment removed"
fi

# Check Pods
POD_COUNT=$(kubectl get pods -n $NAMESPACE -l $APP_LABEL --no-headers 2>/dev/null | wc -l)
if [ "$POD_COUNT" -gt 0 ]; then
    log_warning "Found $POD_COUNT remaining pods"
    kubectl get pods -n $NAMESPACE -l $APP_LABEL
else
    log_success "All pods removed"
fi

echo ""

# ============================================================================
# Optional: Clean Docker Image
# ============================================================================
log_info "Optional: Delete Docker image from Artifact Registry?"
echo "  Image: us-central1-docker.pkg.dev/das-demo-tf/gdc-das/gemini-assessor:v1"
echo ""
read -p "Delete image? (y/n) " -n 1 -r
echo

if [[ $REPLY =~ ^[Yy]$ ]]; then
    log_info "Deleting Docker image..."
    
    if gcloud artifacts docker images delete \
        us-central1-docker.pkg.dev/das-demo-tf/gdc-das/gemini-assessor:v1 \
        --quiet 2>/dev/null; then
        log_success "Docker image deleted"
    else
        log_warning "Image not found or already deleted"
    fi
else
    log_info "Keeping Docker image"
fi

echo ""

# ============================================================================
# Summary
# ============================================================================
echo "================================================================================"
log_success "Cleanup Complete!"
echo "================================================================================"
echo ""

log_info "Kubernetes resources removed:"
echo "  ✓ Deployment: gemini-assessor"
echo "  ✓ All pods with label: $APP_LABEL"
echo ""

log_info "Next steps:"
echo "  1. Redeploy:"
echo "     ./start-gemini-assessor.sh"
echo ""