#!/bin/bash
# ==================================================================================
# DAS IAM REFACTOR - "Clean Slate" Reset Script
# ==================================================================================
# This script deletes legacy Service Accounts and recreates a minimal, least-privilege
# IAM infrastructure for the GDC DAS deployment.
#
# USAGE: ./scripts/reset-iam-infrastructure.sh
# ==================================================================================

set -e

PROJECT_ID=${1:-gdc-so}
KEY_DIR="$HOME/gdc-keys/$PROJECT_ID"

echo "================================================================================"
echo "⚠️  WARNING: THIS WILL DELETE EXISTING SERVICE ACCOUNTS AND REVOKE ALL KEYS ⚠️"
echo "Project: $PROJECT_ID"
echo "Key Dir: $KEY_DIR"
echo "================================================================================"
# read -p "Are you sure you want to proceed? (y/N) " -n 1 -r
# echo
# if [[ ! $REPLY =~ ^[Yy]$ ]]; then
#     exit 1
# fi

mkdir -p "$KEY_DIR"

# ----------------------------------------------------------------------------------
# Helper Function: Create SA and Bind Roles
# ----------------------------------------------------------------------------------
create_sa() {
    local sa="$1"
    local roles="$2"
    local sa_email="${sa}@${PROJECT_ID}.iam.gserviceaccount.com"
    local key_file="${KEY_DIR}/${sa}.json"

    echo "----------------------------------------------------------------"
    echo "🔹 Processing: $sa"

    # Create SA if missing
    if ! gcloud iam service-accounts describe "$sa_email" --project="$PROJECT_ID" &>/dev/null; then
        gcloud iam service-accounts create "$sa" \
            --display-name="DAS Service Account: $sa" \
            --project="$PROJECT_ID"
        echo "   ✅ Created SA"
    else
        echo "   ℹ️  SA exists"
    fi

    # Bind Roles
    for role in $roles; do
        gcloud projects add-iam-policy-binding "$PROJECT_ID" \
            --member="serviceAccount:${sa_email}" \
            --role="$role" \
            --condition=None \
            --quiet >/dev/null
        echo "   ✅ Bound Role: $role"
    done

    # Generate Key — validate that the local file's key_id is still ACTIVE in GCP.
    # If the file exists but the key has been deleted/rotated in GCP (e.g. by an
    # org-level automatic rotation policy), silently reusing the stale file causes
    # 401 Unauthorized on image pull. We verify before skipping creation.
    local needs_new_key=true
    if [ -f "$key_file" ]; then
        local file_key_id
        file_key_id=$(python3 -c "import json,sys; print(json.load(open('${key_file}'))['private_key_id'])" 2>/dev/null || echo "")
        if [ -n "$file_key_id" ] && \
           gcloud iam service-accounts keys get-public-key "$file_key_id" \
               --iam-account="$sa_email" \
               --project="$PROJECT_ID" \
               --output-file=/dev/null &>/dev/null; then
            echo "   ℹ️  Key already exists locally and is active in GCP: $key_file"
            needs_new_key=false
        else
            echo "   ⚠️  Local key file exists but key is no longer active in GCP — regenerating..."
            rm -f "$key_file"
        fi
    fi
    if [ "$needs_new_key" = true ]; then
        gcloud iam service-accounts keys create "$key_file" \
            --iam-account="$sa_email" \
            --project="$PROJECT_ID"
        echo "   🔑 Generated Key: $key_file"
    fi
}

# ----------------------------------------------------------------------------------
# 1. Cleanup Legacy Infrastructure
# ----------------------------------------------------------------------------------
# Legacy SAs to DELETE (Cleanup)
LEGACY_SAS=("das-ops-sa" "das-analyzer-sa" "grafana")

echo "🧹 Cleaning up legacy Service Accounts..."
for sa in "${LEGACY_SAS[@]}"; do
    SA_EMAIL="${sa}@${PROJECT_ID}.iam.gserviceaccount.com"
    if gcloud iam service-accounts describe "$SA_EMAIL" --project="$PROJECT_ID" &>/dev/null; then
        echo "   - Deleting $sa..."
        gcloud iam service-accounts delete "$SA_EMAIL" --project="$PROJECT_ID" --quiet
    else
        echo "   - $sa already deleted."
    fi
done

# ----------------------------------------------------------------------------------
# 2. Create New Infrastructure (Bash 3.2 compatible)
# ----------------------------------------------------------------------------------
echo "🏗️  Creating new Service Accounts and Keys..."

# Common Infrastructure
# reader only — GDC edge nodes must pull but never push images (CR-09 security fix)
create_sa "gdc-image-puller" "roles/artifactregistry.reader"
create_sa "das-store-sa" "roles/cloudsql.client"
gcloud projects add-iam-policy-binding ${PROJECT_ID} \
    --member="serviceAccount:das-store-sa@${PROJECT_ID}.iam.gserviceaccount.com" \
    --role="roles/bigquery.dataEditor" > /dev/null 2>&1
gcloud projects add-iam-policy-binding ${PROJECT_ID} \
    --member="serviceAccount:das-store-sa@${PROJECT_ID}.iam.gserviceaccount.com" \
    --role="roles/bigquery.jobUser" > /dev/null 2>&1

# Core Services
create_sa "das-logger-sa" "roles/bigquery.dataEditor roles/bigquery.jobUser"

# GKE-Only Services
create_sa "das-assessor-sa" "roles/aiplatform.user"
create_sa "das-viewer-sa" "roles/cloudsql.client"

echo "================================================================================"
echo "✅ IAM Refactor Complete!"
echo "Keys are stored in: $KEY_DIR"
echo "Next Step: Run ./scripts/provision-k8s-secrets.sh to apply these to K8s."
echo "================================================================================"
