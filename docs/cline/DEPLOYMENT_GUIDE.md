# Kubernetes Deployment Guide - Kustomize Architecture

**Last Updated:** 2026-03-03
**Applies To:** go-analyzer, go-simulator, edge-uplink, and all active Kubernetes services

## Quick Reference: Unified Start Scripts

We now use unified start scripts to handle building, pushing, and deploying services to either **Cloud (GKE)** or **Edge (GDC)**.

### Deploying to GKE (Cloud)

```bash
# 1. Set environment variables
export DEPLOY_ENV=dev
export DEPLOY_VERSION=v1.0

# 2. Run the start script
./go-analyzer/start-go-analyzer.sh
```

### Deploying to GDC (Edge)

```bash
# 1. Set environment variables
# Note: For GDC, we still deploy the 'dev' overlay, but your kubeconfig must target the GDC cluster
export DEPLOY_ENV=dev
export DEPLOY_VERSION=v1.0

# 2. Run the start script
./go-analyzer/start-go-analyzer.sh
```

### What the Scripts Do
1.  **Build** the Docker image with the specified `VERSION`.
2.  **Push** the image to Artifact Registry.
3.  **Update** the `kustomization.yaml` in `k8s/overlays/${DEPLOY_ENV}` with the new image tag.
4.  **Deploy** using `kubectl apply -k k8s/overlays/${DEPLOY_ENV}`.
5.  **Wait** for rollout to complete.

---

## Configuration Changes (Manual)

If you just need to update configuration without rebuilding images:

```bash
# 1. Edit the overlay config for your environment
vi go-analyzer/k8s/overlays/dev/config.yaml

# 2. Apply with kustomize
kubectl apply -k go-analyzer/k8s/overlays/dev

# 3. Verify ConfigMap hash changed
kubectl get configmap -n gdc-das-dev | grep go-analyzer-config

# 4. Confirm rollout completed
kubectl rollout status deployment/go-analyzer -n gdc-das-dev
```

---

## Understanding Kustomize Configuration Architecture

### File Hierarchy & Concept

In the V14 Disconnected Ops architecture, **every service has a standardized `dev` overlay**. Overlays are used purely for environment configuration injection (e.g. injecting the correct `config.yaml` as a ConfigMap), **not** for determining which cluster to deploy to. 

Deployment targets (GDC vs GKE) are handled strictly by your active `kubectl` context, as the services themselves are fundamentally pinned to their architectural location by design (e.g., `mqtt-bridge` only ever runs on the Edge). 

```
go-analyzer/
├── config.yaml                        # ❌ LOCAL ONLY - Baked into Docker image
├── k8s/
│   ├── base/
│   │   ├── config.yaml               # ❌ DO NOT EDIT - Base template
│   │   ├── deployment.yaml           # Base deployment manifest
│   │   └── kustomization.yaml        # Base kustomization config
│   └── overlays/
│       └── dev/                      # ✅ STANDARD TARGET
│           ├── config.yaml           # Injected config
│           └── kustomization.yaml
```

### How It Works

1. **Kustomize reads:** `k8s/overlays/{env}/config.yaml`
2. **Generates ConfigMap** with content hash: `go-analyzer-config-{hash}`
3. **Updates deployment** to reference new ConfigMap hash
4. **Kubernetes detects** hash change and restarts pods automatically

### Key Concept: ConfigMap Hashing

**Before config change:**
```
configmap/go-analyzer-config-f4fhgck86m
```

**After config change:**
```
configmap/go-analyzer-config-6gck4b756t  # ← Hash changed!
```

**Result:** Pod automatically restarts with new configuration.

## Common Mistakes to Avoid

### ❌ Mistake 1: Editing Root config.yaml

```bash
# This DOES NOT affect Kubernetes deployments:
vi go-analyzer/config.yaml
```

**Why:** Root config.yaml is baked into Docker images but overridden by ConfigMaps in Kubernetes.

**Fix:** Edit the overlay config instead.

### ❌ Mistake 2: Using kubectl apply -f

```bash
# This ignores overlays and environment specifics:
kubectl apply -f go-analyzer/k8s/base/deployment.yaml
```

**Why:** You lose config injection, image tagging, and environment patches.

**Fix:** Always use `kubectl apply -k path/to/overlay`.

## Environment-Specific Settings

When editing configuration for services, keep the following infrastructure differences in mind depending on which cluster the service runs on:

| Setting | GKE Context | GDC Context | Reason |
|---------|-----------|----------------------|--------|
| `postgres_host` | `127.0.0.1` | `127.0.0.1` | Both use local `cloud-sql-proxy` sidecar |
| `storageClassName` | `standard-rwo` | `robin-immediate` | Different storage providers |
| `imagePullSecrets` | (None) | `gdc-image-puller` | GDC nodes need explicit auth |
| `mqtt_bridge_host` | (N/A) | `10.x.x.x` | Edge mqtt-bridge forwards to Edge mqtt-gateway |

### Static IP Injection
If you are deploying external services (`mqtt-relay`, `das-web-trigger`, `plotly-visualizer`), they use static IPs defined in `terraform`.
Before applying their Kustomize manifests, always run:
```bash
./scripts/inject-terraform-ips.sh
```
This replaces the `<TF_...>` placeholders in the base yaml files with the live IPs provisioned by GCP.

### Adding New Config Parameters

When adding a new config parameter (e.g., `new_feature_enabled`):

1. Add to base config (template):
   ```bash
   vi k8s/base/config.yaml
   ```

2. Add to the `dev` overlay (and `prod` if it exists for that service):
   ```bash
   vi k8s/overlays/dev/config.yaml
   ```

3. Set environment-appropriate values.

## Troubleshooting

### Problem: Pod not restarting after config change

**Symptoms:**
- ConfigMap hash changed
- But pod shows old "Age" in `kubectl get pods`

**Solution:**
```bash
# Force restart the deployment
kubectl rollout restart deployment/go-analyzer -n gdc-das-dev

# Wait for completion
kubectl rollout status deployment/go-analyzer -n gdc-das-dev
```

## Best Practices

1. **Always use kustomize:** Never apply raw manifests with `kubectl apply -f`
2. **Verify hash changes:** Check ConfigMap hash to confirm config updated
3. **Check logs immediately:** Verify new configuration in logs after deployment
4. **Use start scripts:** They handle the tedious image tagging and kustomize editing for you.

## References

- `.clinerules/` - Required reading for architecture rules
- `cline/activeContext.md` - Current deployment state and active bug tracker
