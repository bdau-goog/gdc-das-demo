#!/bin/bash
# Mirror Official RabbitMQ image to GDC Artifact Registry
# Run this from a machine with docker.io access (e.g., your laptop)

set -e

PROJECT_ID="ceraweek-03363036-project-3"
REGION="us-central1"
REPO="gdc-das"

echo "=== Mirroring Official RabbitMQ to Artifact Registry ==="
echo ""

# Pull official RabbitMQ from Docker Hub
echo "Pulling rabbitmq:3.13-management..."
docker pull rabbitmq:3.13-management

# Tag for Artifact Registry
echo "Tagging for ${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}..."
docker tag rabbitmq:3.13-management \
  ${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}/rabbitmq:3.13-management

# Configure docker auth
echo "Configuring Docker authentication..."
gcloud auth configure-docker ${REGION}-docker.pkg.dev

# Push to Artifact Registry
echo "Pushing to Artifact Registry..."
docker push ${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}/rabbitmq:3.13-management

echo ""
echo "✓ Image successfully mirrored!"
echo "✓ Image: ${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}/rabbitmq:3.13-management"