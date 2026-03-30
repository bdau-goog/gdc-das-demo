# DAS Event Classification - Physics-Based Architecture (CERAweek Refactor)

⚠️ **IMPORTANT: KUBERNETES-ONLY DEPLOYMENT**
This service MUST be deployed to Kubernetes. Local execution is NOT supported.
All deployment, testing, and operation happens in the K8s cluster.

## Architecture (Post-CERAweek Refactor)

```
GDC Edge:                          GCP Cloud:
  DAS → go_analyzer ─────network───→ BigQuery (ceraweek-03363036-project-3)
         ↓                            ↓
    ML sidecar                   Training data
    (XGBoost)                         ↓
                                  train_xgboost.py
                                      ↓
                                  model.bst
                                      ↓
                              Bake into container
                                      ↓
                              Deploy to GDC
```

## Event Classification: Physics-Based (3D Decision Tree)

**CERAweek Refactor: ML service is BYPASSED - Physics classification is primary**

Classification based on:
- **Spatial Width**: Fraction of wells affected (regional vs local)
- **Stability Score**: Signal pattern consistency (chaotic vs stable)
- **Duration**: Event persistence (burst vs sustained)

### Classes:
- **microseismic_regional** - Affects >80% of wells (>9.6/12 wells)
- **pressure_leak** - High stability (>0.85) AND sustained (>5s)
- **microseismic_local** - Default for short, local, chaotic events

**Features field populated for explainability** (spatial_width, stability_score, duration_s, etc.)

## Files You Need (Kubernetes Deployment)

### Core Files (Required)
- `go_analyzer.go` - Main analyzer with physics-based classification
- `Dockerfile.go-analyzer` - Go analyzer container
- `Dockerfile.go-analyzer` - Analyzer container image
- `config.yaml` - Configuration (ml_enabled: false)
- `k8s/` - Kubernetes manifests

## Deployment Workflow (KUBERNETES ONLY)

### 1. Build Container

```bash
cd /home/admin_bdau_altostrat_com/gdc-das-cs/go-analyzer

# Build Docker image
docker build --platform linux/amd64 -f Dockerfile.go-analyzer -t us-central1-docker.pkg.dev/ceraweek-03363036-project-3/gdc-das/go-analyzer:latest .

# Push to registry
docker push us-central1-docker.pkg.dev/ceraweek-03363036-project-3/gdc-das/go-analyzer:latest
```

### 2. Update ConfigMap

```bash
# Update config with ml_enabled: false
kubectl create configmap go-analyzer-config \
    --from-file=config.yaml \
    --namespace=gdc-das-dev \
    --dry-run=client -o yaml | kubectl apply -f -
```

### 3. Deploy to Kubernetes

```bash
# Apply deployment
kubectl apply -k k8s/overlays/dev

# Wait for rollout
kubectl rollout status deployment/go-analyzer -n gdc-das-dev
```

### 4. Verify Deployment

```bash
# Check pods
kubectl get pods -n gdc-das-dev -l app=go-analyzer

# Check analyzer logs (should show "ML disabled")
kubectl logs -n gdc-das-dev -l app=go-analyzer -c analyzer -f

# Expected logs:
# ℹ️  ML disabled - using physics-based classification only
# ✓ Connected to RabbitMQ
# ✓ Waiting for messages...

# Check health endpoint
POD=$(kubectl get pod -n gdc-das-dev -l app=go-analyzer -o jsonpath="{.items[0].metadata.name}")
kubectl exec -n gdc-das-dev $POD -c analyzer -- wget -qO- http://localhost:5001/health
```

## Archived Files (ML Legacy - No Longer Used)

**CERAweek Refactor eliminated ML dependency:**

- `train_xgboost.py` - ML training (archived)
- `xgboost_inference_service.py` - ML service (archived)
- `model.bst` - Trained model (archived)
- `metadata.json` - Model metadata (archived)
- `Dockerfile.ml-service` - ML container (archived)
- `go_analyzer_ml_client.go` - ML client (kept for backward compat)

**Physics-based classification is now primary** - no ML training or service needed.

## Configuration

**CRITICAL:** Edit `config.yaml` before deployment:

```yaml
# ML Service (MUST be disabled for CERAweek refactor)
ml_enabled: false  # ⚠️ Set to false - ML is bypassed
ml_service_url: http://localhost:8080
ml_batch_size: 20

# BigQuery (in GCP)
bq_project_id: ceraweek-03363036-project-3
bq_dataset: carbon_sequestration_dev  # Use _dev for development
```

**Never run this service locally** - always deploy to Kubernetes cluster.

## Troubleshooting

**Analyzer still looking for ML service:**
```bash
# 1. Verify config has ml_enabled: false
kubectl get configmap go-analyzer-config -n gdc-das-dev -o yaml | grep ml_enabled

# 2. Check logs for "ML disabled" message
kubectl logs -n gdc-das-dev -l app=go-analyzer -c analyzer | grep ML

# 3. Restart deployment if needed
kubectl rollout restart deployment/go-analyzer -n gdc-das-dev
```

**Events not appearing in BigQuery:**
- Check analyzer logs: `kubectl logs -n gdc-das-dev -l app=go-analyzer -c analyzer`
- Verify Postgres connection (v13 uses Postgres hot path)
- Check config.yaml has correct bq_project_id and dataset

## ⚠️ DEPLOYMENT REMINDERS

1. **ALWAYS deploy to Kubernetes** - Never run locally
2. **ConfigMap MUST have ml_enabled: false**
3. **Rebuild Docker image** after code changes
4. **Update both ConfigMap AND image** when deploying
5. **Use namespace gdc-das-dev** for development
