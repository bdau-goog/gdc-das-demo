# Pattern: Image Versioning and Preventing Stale Deployments

## How It Works — Git SHA Auto-Tagging

**You never choose a version number.** Every `./start-<service>.sh` call automatically
tags the image with the current `git commit SHA`. No decision required.

The **kustomization.yaml overlay** is the single source of truth for what is deployed.
The `./start-<service>.sh` script is the only actor that modifies it.

---

## The Workflow

```
1. Make your code changes
2. git add -A && git commit -m "fix: describe your change"
3. ./gke/das-web-ui/start-das-web-ui.sh   ← or whichever service changed
```

The start script automatically:
- Reads the current git SHA: `VERSION=$(git rev-parse --short HEAD)` → e.g. `8dde44c`
- Builds and pushes `us-central1-docker.pkg.dev/.../das-web-ui:8dde44c`
- Writes `newTag: 8dde44c` into `kustomization.yaml` via `kustomize edit set image`
- Applies via `kubectl apply -k`
- Forces `kubectl rollout restart` to guarantee the new image is pulled
- Waits for the rollout to complete

Each service has its own version line. Rebuilding `das-web-ui` never affects `go-analyzer`.

---

## What If I Run Without Committing?

The script warns you and continues:
```
⚠️  Uncommitted changes detected. Tag '8dde44c' reflects the last commit.
   For the tag to match your changes: git add -A && git commit first.
```

The image is built and deployed, but the tag reflects the *previous* commit's SHA.
For a forge-ahead project this is fine in practice — just commit first for accuracy.

---

## reset-gke.sh and reset-gdc.sh do NOT Rebuild

The reset scripts apply existing kustomize manifests (using the SHA already in
`kustomization.yaml`) and wait for rollouts. **No `docker build`, no `docker push`.**

Use reset scripts for:
- Restarting pods after a K8s secret rotation
- Recovering from a CrashLoopBackOff without a code change
- Redeploying after `inject-terraform-ips.sh` changed manifest IPs

To deploy new code, always use `./start-<service>.sh`.

---

## What's Currently Deployed?

```bash
# Single service — what SHA is the running pod using?
kubectl get pods -n gdc-das-dev -l app=das-web-ui \
  -o jsonpath='{.items[0].spec.containers[?(@.name=="das-web-ui")].image}'

# What SHA does kustomization.yaml specify?
grep newTag gke/das-web-ui/k8s/overlays/dev/kustomization.yaml

# All services at once:
grep -r "newTag:" gke/*/k8s/overlays/dev/kustomization.yaml \
                  gdc/*/k8s/overlays/dev/kustomization.yaml 2>/dev/null
```

---

## Why `kustomize edit set image` Instead of `:latest`

**`:latest` problem:** Kubernetes only pulls `:latest` if `imagePullPolicy: Always` AND
the pod is restarted. If the pod keeps running, `:latest` is never re-pulled. You can't
tell from the pod spec which *specific* build is running.

**`kustomize edit set image` advantage:** The SHA tag in `kustomization.yaml` creates a
permanent, auditable record. `git log kustomization.yaml` gives you a complete deployment
history. Two different builds of the same service are always distinguishable.

---

## Force Rollout Restart

Every `start-*.sh` script ends with:
```bash
kubectl rollout restart deployment/${SERVICE_NAME} -n gdc-das-dev
kubectl rollout status  deployment/${SERVICE_NAME} -n gdc-das-dev --timeout=120s
```

Even with `imagePullPolicy: Always`, Kubernetes will NOT restart a running pod when
`kubectl apply -k` sees the same deployment spec (e.g., same tag). The explicit rollout
restart triggers a pod replacement unconditionally.

---

## Service imagePullPolicy Audit

| Service | App Container | imagePullPolicy | Status |
|---|---|---|---|
| `gdc/go-analyzer` | analyzer | Always | ✅ |
| `gdc/go-simulator` | go-simulator | Always | ✅ |
| `gdc/edge-uplink` | edge-uplink | Always | ✅ |
| `gdc/mqtt-bridge` | bridge | Always | ✅ |
| `gke/das-web-trigger` | das-web-trigger | Always | ✅ |
| `gke/das-web-ui` | das-web-ui | (default: IfNotPresent) | ✅ OK — rollout restart handles it |
| `gke/gemini-assessor` | gemini-assessor | Always | ✅ |
| `gke/plotly-visualizer` | plotly-visualizer | (default: IfNotPresent) | ✅ OK — rollout restart handles it |
| `gdc/mqtt-gateway` converter | python:3.9-slim | IfNotPresent | ✅ OK (third-party image) |
| `gke/mqtt-relay` | eclipse-mosquitto | IfNotPresent | ✅ OK (third-party image) |

**Rule:** All `us-central1-docker.pkg.dev/ceraweek-03363036-project-3/gdc-das/*` images use
`imagePullPolicy: Always`. Third-party images (cloud-sql-proxy, python:3.9-slim, eclipse-mosquitto)
use `IfNotPresent`.

---

## Debugging Checklist

If a deployment doesn't reflect your code changes:

1. **Check what SHA is actually running:**
   ```bash
   kubectl get pods -n gdc-das-dev -l app=MY-APP \
     -o jsonpath='{.items[0].spec.containers[?(@.name=="MY-CONTAINER")].image}'
   ```

2. **Check what SHA kustomization.yaml specifies:**
   ```bash
   grep newTag gke/MY-SERVICE/k8s/overlays/dev/kustomization.yaml
   ```

3. **If the SHA is stale (start script was not re-run):**
   Commit your changes and re-run `./start-<service>.sh`.

4. **If the SHA is correct but content is stale:**
   Force rollout restart:
   ```bash
   kubectl rollout restart deployment/MY-SERVICE -n gdc-das-dev
   ```

5. **Confirm the running container has your changes:**
   ```bash
   kubectl exec -n gdc-das-dev deploy/MY-SERVICE -c MY-CONTAINER -- \
     grep -c "expected-content" /app/my-file
   ```
