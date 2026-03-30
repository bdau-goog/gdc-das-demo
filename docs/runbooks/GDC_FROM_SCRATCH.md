# GDC Edge Stack — From-Scratch Deployment Runbook

**Last updated:** 2026-03-17 (Session 19 — `das-infra-config` ConfigMap for MQTT relay IP; SA key GCP validation in `reset-iam-infrastructure.sh`; RabbitMQ CRD self-healing in `reset-rabbitmq-cluster.sh`)
**Applies to:** Any new or re-provisioned GDC-Connected (bare-metal) cluster
**Namespace:** `gdc-das-dev`

---

## Overview

This runbook deploys the full GDC edge stack onto a brand-new cluster.
The **GKE cloud stack must be running first** — GDC connects to it.

### GDC Edge Components

| Service | Image | Role |
|---|---|---|
| RabbitMQ | `gdc-das/rabbitmq:3.13-management` | Message broker (hot-path AMQP) |
| `gdc/edge-uplink` | git-SHA tagged | Cloud SQL relay (writes events to Postgres) |
| `gdc/go-analyzer` | git-SHA tagged | Spatial physics detection engine |
| `gdc/mqtt-bridge` | git-SHA tagged | Outbound WSS tunnel to GKE mqtt-relay |
| `gdc/go-simulator` | git-SHA tagged | DAS strain data generator (500Hz) |
| `gdc/mqtt-gateway` | `eclipse-mosquitto:2.0` + `python:3.9-slim` | MQTT broker + trigger forwarder |

> **Image tags:** All custom services are tagged with the current git commit SHA by the start scripts.
> The tag is recorded in each service's `k8s/overlays/dev/kustomization.yaml`.

### Prerequisites

On your workstation (Mac or any machine with GDC kubectl access):
- `kubectl` configured pointing at the **GDC** cluster context
- `gcloud` authenticated to project `ceraweek-03363036-project-3`
- `helm` installed
- Repo cloned: `git clone git@github.com:bdau-goog/gdc-das-ceraweek-demo.git ~/gdc-das-ceraweek-demo`
- `docker` configured with `das-gke` context (for building images remotely)

---

## Phase 0 — Verify kubectl Context

```bash
kubectl config current-context
# Must show your GDC context — NOT gke_ceraweek-03363036-project-3_us-central1_das-gke

kubectl cluster-info
# Should show the GDC API server address
```

> ⚠️ **Critical:** Every `kubectl apply` in this runbook targets whichever context is active.
> If this shows the GKE context, switch before continuing.

---

## Phase 1 — Confirm GKE Side Is Running

The GDC edge connects to GKE services. Before deploying GDC, confirm GKE is healthy:
- MQTT relay IP is known (from `terraform output mqtt_relay_ip`)
- `inject-terraform-ips.sh` has been run with **GKE context** (patches YAML with static IPs)
- GCP Secret Manager is populated (happens automatically during `terraform apply`)

```bash
# Confirm SM secrets exist (run from any authenticated machine)
gcloud secrets list --project=ceraweek-03363036-project-3 --filter="name:das-" --format="value(name)"
# Expected: das-mqtt-token, das-mqtt-ca-cert, das-mqtt-server-cert,
#           das-mqtt-server-key, das-rabbitmq-password, das-postgres-password, das-ui-password
```

If the SM secrets are missing, `terraform apply` was not run or did not complete. Fix on the GKE side first.

---

## Phase 2 — IAM Provisioning

Run once to create service accounts and download SA JSON keys to `~/gdc-keys/ceraweek-03363036-project-3/`.

```bash
cd ~/gdc-das-ceraweek-demo
bash scripts/reset-iam-infrastructure.sh ceraweek-03363036-project-3
```

This creates/verifies five service accounts:

| SA Name | IAM Roles | Used By |
|---|---|---|
| `gdc-image-puller` | `artifactregistry.reader` | Image pull on all GDC pods |
| `das-store-sa` | `cloudsql.client`, `bigquery.dataEditor`, `bigquery.jobUser` | `gdc/edge-uplink` |
| `das-logger-sa` | `bigquery.dataEditor`, `bigquery.jobUser` | Legacy (provisioned, not active) |
| `das-assessor-sa` | `aiplatform.user` | GKE-only (provisioned here for portability) |
| `das-viewer-sa` | `cloudsql.client` | GKE-only (provisioned here for portability) |

Keys land in `~/gdc-keys/ceraweek-03363036-project-3/`:
```
~/gdc-keys/ceraweek-03363036-project-3/
├── gdc-image-puller.json   ← Image pull auth for all GDC pods
├── das-store-sa.json       ← Cloud SQL + BigQuery auth for edge-uplink
├── das-logger-sa.json
├── das-assessor-sa.json
└── das-viewer-sa.json
```

---

## Phase 3 — Provision Kubernetes Secrets

This script reads TF-generated secrets (passwords, certs, tokens) from **GCP Secret Manager**
and SA JSON keys from `~/gdc-keys/ceraweek-03363036-project-3/`. It is machine-agnostic — no files need to
be copied from the GKE VM.

```bash
# With GDC kubectl context active:
bash scripts/provision-k8s-secrets.sh ceraweek-03363036-project-3
```

**What this creates in `gdc-das-dev`:**

| Secret | Source | Used By |
|---|---|---|
| `gcr-json-key` | `gdc-image-puller.json` (local) | All pods (imagePullSecrets) |
| `das-store-key` | `das-store-sa.json` (local) | `edge-uplink` cloud-sql-proxy |
| `das-logger-key` | `das-logger-sa.json` (local) | Legacy |
| `das-assessor-key` | `das-assessor-sa.json` (local) | Legacy |
| `das-viewer-key` | `das-viewer-sa.json` (local) | Legacy |
| `rabbitmq-credentials` | `das-rabbitmq-password` from SM | go-simulator, go-analyzer, edge-uplink, mqtt-bridge |
| `postgres-credentials` | `das-postgres-password` from SM | edge-uplink |
| `mqtt-relay-ca` | `das-mqtt-ca-cert` from SM | mqtt-bridge (TLS verification) |
| `mqtt-token` | `das-mqtt-token` from SM | trigger scripts |
| `das-security-token` | `das-mqtt-token` from SM (same value) | mqtt-bridge, go-analyzer |
| `mqtt-relay-creds` | `das-mqtt-token` from SM (as password) | mqtt-bridge → mqtt-relay auth |
| `maps-api-key` | `maps-api-key.txt` (local, optional) | Not used on GDC |
| *(ConfigMap)* `das-infra-config` | `gke/mqtt-relay/k8s/base/service.yaml` (committed) | `mqtt-bridge` (`CLOUD_BROKER_HOST` via `configMapKeyRef`) |

> **If SM secrets are not found:** The script falls back to local files in `~/gdc-keys/ceraweek-03363036-project-3/`.
> A warning is printed for each missing secret. Fix by running `terraform apply` on the GKE side.

> **`das-infra-config`:** This ConfigMap is created by `provision-k8s-secrets.sh`. It reads the
> MQTT relay IP directly from `gke/mqtt-relay/k8s/base/service.yaml` in the repo (always current
> after `inject-terraform-ips.sh` ran on the GKE VM and the result was `git commit`/`push`).
> If the MQTT relay IP changes, `git pull` then re-run `provision-k8s-secrets.sh`.

**Verify all secrets and ConfigMaps exist:**
```bash
kubectl get secret -n gdc-das-dev \
  gcr-json-key das-store-key rabbitmq-credentials postgres-credentials \
  mqtt-relay-ca mqtt-token das-security-token mqtt-relay-creds
# All 8 should be present with recent AGE timestamps

kubectl get configmap das-infra-config -n gdc-das-dev -o jsonpath='{.data}' | python3 -m json.tool
# Expected: {"mqtt-relay-host": "<RELAY_IP>", "plotly-visualizer-url": "http://..."}
```

---

## Phase 4 — Mirror RabbitMQ Image (First-Time Only)

GDC nodes pull images only from Artifact Registry. RabbitMQ must be mirrored once.

```bash
# Check if already mirrored
gcloud artifacts docker images list \
  us-central1-docker.pkg.dev/ceraweek-03363036-project-3/gdc-das \
  --filter="package=rabbitmq"

# If not present, mirror from Docker Hub:
bash gdc/rabbitmq-op/mirror-rabbitmq-image.sh
```

---

## Phase 5 — Full GDC Rebuild

This single command handles everything in the correct order:

- **Phase 0:** RabbitMQ cluster reset (reads SM password → wipes Mnesia → fresh init → topology)
- **Phase 1:** Teardown all app deployments
- **Phase 2:** Build + push + deploy (in consumer-before-producer order):
  1. `edge-uplink` — downstream consumer, no upstream dependency
  2. `go-analyzer` — must be running before simulator starts producing
  3. `mqtt-bridge` — independent GKE relay connection
  4. `go-simulator` — **LAST** — producer starts when all consumers are ready
- **Phase 3:** Deploy `mqtt-gateway` (third-party eclipse-mosquitto, no build)

> ⚠️ **Pre-flight checklist — must be done BEFORE `rebuild-gdc.sh`:**
> 1. `git pull` — ensure the repo is current (SA key validation and CRD fixes are in HEAD)
> 2. `bash scripts/reset-iam-infrastructure.sh ceraweek-03363036-project-3` — validates SA keys are active in GCP;
>    auto-regenerates any stale key files in `~/gdc-keys/ceraweek-03363036-project-3/`
> 3. `bash scripts/provision-k8s-secrets.sh ceraweek-03363036-project-3` — creates/refreshes all K8s secrets
>    **including `das-infra-config` ConfigMap** which `mqtt-bridge` depends on
>
> Skipping these steps causes `ImagePullBackOff` (stale SA key) and `mqtt-bridge` startup failures.

```bash
cd ~/gdc-das-ceraweek-demo
bash scripts/rebuild-gdc.sh
```

> **Duration:** ~10-15 minutes (Go compilation + docker push for 4 services).

> **docker context:** On macOS, builds run on the remote `das-gke` docker context.
> Ensure `docker context use das-gke` is configured, or set `DOCKER_CONTEXT=das-gke`.

> **RAPT auth:** If you get `"cannot prompt during non-interactive execution"` during docker push,
> your Google Workspace session has expired. Fix:
> ```bash
> gcloud auth login
> gcloud config set project ceraweek-03363036-project-3
> gcloud auth configure-docker us-central1-docker.pkg.dev
> ```
> Then re-run `rebuild-gdc.sh`.

After rebuild completes, commit the updated image tags:

```bash
git add gdc/edge-uplink/k8s/overlays/dev/kustomization.yaml \
        gdc/go-analyzer/k8s/overlays/dev/kustomization.yaml \
        gdc/mqtt-bridge/k8s/overlays/dev/kustomization.yaml \
        gdc/go-simulator/k8s/overlays/dev/kustomization.yaml
git commit -m "chore(gdc): rebuild — update overlay image tags to current SHA"
git push
```

---

## Phase 6 — Verify All Pods Running

```bash
kubectl get pods -n gdc-das-dev
```

Expected:

```
NAME                                         READY   STATUS    RESTARTS   AGE
go-simulator-<hash>                          1/1     Running   0          Xm
go-analyzer-<hash>                           1/1     Running   0          Xm
edge-uplink-<hash>                           2/2     Running   0          Xm   ← app + cloud-sql-proxy
mqtt-gateway-<hash>                          2/2     Running   0          Xm   ← broker + converter
mqtt-bridge-<hash>                           1/1     Running   0-3        Xm   ← see note below
rabbitmq-server-0                            1/1     Running   0          Xm
rabbitmq-cluster-operator-<hash>             1/1     Running   0          Xd
```

> **`mqtt-bridge` RESTARTS 2-3 is normal** during a fresh cluster startup. `bridge.py` has no
> startup retry loop — if the first TCP connect to the relay times out (common when all services
> start simultaneously), the process exits and Kubernetes restarts it. By restart 2-3 the relay
> is reachable and the pod stays healthy. If RESTARTS exceeds 5 and the pod keeps crashing,
> check logs: `kubectl logs -n gdc-das-dev -l app=mqtt-bridge --previous`

### Verify each service

```bash
# edge-uplink: Cloud SQL proxy connects via PUBLIC IP (no VPN/Interconnect on GDC)
kubectl logs -n gdc-das-dev -l app=edge-uplink -c cloud-sql-proxy --tail=10
# Expected: "Listening on 127.0.0.1:5432" (NOT connection refused)

kubectl logs -n gdc-das-dev -l app=edge-uplink -c edge-uplink --tail=10
# Expected: "Connected to RabbitMQ" and "Connected to Postgres"

# go-analyzer: must be consuming from RabbitMQ
kubectl logs -n gdc-das-dev -l app=go-analyzer --tail=20
# Expected: "Edge processor initialized", "Connected to RabbitMQ"

# go-simulator: producing at 500Hz
kubectl logs -n gdc-das-dev -l app=go-simulator --tail=10
# Expected: "Server started on :5000", "Connected to RabbitMQ"

# mqtt-bridge: connected to both local and cloud brokers
kubectl logs -n gdc-das-dev -l app=mqtt-bridge --tail=15
# Expected:
# 🔐 Token validation ENABLED
# 🏠 Connected to Local Broker
# ☁️  Connected to Cloud Broker
```

---

## Phase 7 — End-to-End Validation

### 7a. Single event trigger

```bash
BROKER=$(kubectl --context=gke_ceraweek-03363036-project-3_us-central1_das-gke \
  get svc mqtt-relay -n gdc-das-dev \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
TOKEN=$(kubectl --context=gke_ceraweek-03363036-project-3_us-central1_das-gke \
  get secret mqtt-token -n gdc-das-dev \
  -o jsonpath='{.data.token}' | base64 -d)

python gdc/mqtt-gateway/trigger.py \
  --broker "$BROKER" --token "$TOKEN" \
  --well-id CCS1 --type surface_casing_leak --intensity 1.5
```

### 7b. Automated 5-detector validation

```bash
bash system-tests/validate_5detector.sh \
  --broker "$BROKER" --port 1883 --use-k8s-token
```

### 7c. Confirm events in Postgres

```bash
kubectl delete job check-postgres-events -n gdc-das-dev --ignore-not-found=true
kubectl apply -f scripts/check-events.yaml
kubectl wait --for=condition=complete job/check-postgres-events -n gdc-das-dev --timeout=90s
kubectl logs -n gdc-das-dev -l job-name=check-postgres-events -c psql
```

---

## Day-2 Operations

### Restart after config/secret change (no image rebuild)

```bash
bash scripts/restart-gdc.sh
```

This re-applies all Kustomize overlays and performs a non-destructive RabbitMQ password sync
(`rabbitmqctl change_password`) to prevent credential drift.

### Deploy updated code for a single service

```bash
bash gdc/<service>/start-<service>.sh
# Example: bash gdc/go-analyzer/start-go-analyzer.sh
```

Builds + pushes (git SHA tag) + deploys + waits. Then `git commit` the kustomization.yaml.

### Reset RabbitMQ only (credentials drifted or topology lost)

```bash
bash gdc/rabbitmq-op/reset-rabbitmq-cluster.sh ceraweek-03363036-project-3
```

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `ImagePullBackOff` on any pod | `gcr-json-key` missing or stale | `bash scripts/reset-iam-infrastructure.sh ceraweek-03363036-project-3` then re-run `provision-k8s-secrets.sh` |
| `edge-uplink` 1/2 — proxy crashlooping | `das-store-key` missing, or proxy args wrong | Check `kubectl logs -c cloud-sql-proxy`; re-run `provision-k8s-secrets.sh` |
| `edge-uplink` — "Waiting for Postgres" (connection refused/reset) | Cloud SQL public IP not enabled (pre-Session 17 deployment) | Confirm `gdc/edge-uplink/k8s/base/deployment.yaml` has no `--private-ip` flag; run `terraform apply -target=google_sql_database_instance.postgres` |
| `go-analyzer` CrashLoopBackOff — "username or password not allowed" | RabbitMQ password drifted from K8s secret | `RMQ_PASS=$(gcloud secrets versions access latest --secret=das-rabbitmq-password --project=ceraweek-03363036-project-3)` → `kubectl exec -n gdc-das-dev rabbitmq-server-0 -- rabbitmqctl change_password das-processor "$RMQ_PASS"` |
| `mqtt-bridge` — FailedMount for `mqtt-relay-ca` | Secret not created on GDC cluster | Re-run `provision-k8s-secrets.sh ceraweek-03363036-project-3` with GDC context |
| `mqtt-gateway` pod missing entirely | `rebuild-gdc.sh` exited in Phase 2 before Phase 3 ran | Re-run `rebuild-gdc.sh` (EXIT trap ensures mqtt-gateway is always applied) |
| Bridge — `Token validation DISABLED` | `das-security-token` secret key not named `token` | Verify: `kubectl get secret das-security-token -n gdc-das-dev -o jsonpath='{.data}'` |
| Bridge — `Cloud Connection Failed: 4` | `mqtt-relay-creds` password mismatch | Re-run `provision-k8s-secrets.sh` (password is Terraform-generated, must match GKE relay) |
| RAPT auth failure during docker push | Google Workspace session control expired | `gcloud auth login && gcloud config set project ceraweek-03363036-project-3 && gcloud auth configure-docker us-central1-docker.pkg.dev` |
| RabbitMQ pod pending — `ImagePullBackOff` | `gcr-json-key` not created before RabbitMQ deployed | Re-run `provision-k8s-secrets.sh`, then `kubectl delete pod rabbitmq-server-0 -n gdc-das-dev` |
| RabbitMQ pending — no `robin-immediate` storage class | Wrong storage class for this cluster | Edit `gdc/rabbitmq-op/k8s/overlays/gdc/rabbitmq-cluster-gdc.yaml` `storageClassName` |
| `ImagePullBackOff 401 Unauthorized` on all custom pods | `gcr-json-key` contains a deleted GCP SA key — `reset-iam-infrastructure.sh` previously skipped key regeneration because the local file existed, even though the GCP key was deleted/rotated | `git pull && bash scripts/reset-iam-infrastructure.sh ceraweek-03363036-project-3` (now auto-detects stale keys) `&& bash scripts/provision-k8s-secrets.sh ceraweek-03363036-project-3` |
| `Error from server (NotFound): post rabbitmqclusters.rabbitmq.com` during rebuild | `rabbitmqclusters.rabbitmq.com` CRD was wiped by a GDC cluster reprovisioning while the operator pod survived | Self-healing: `reset-rabbitmq-cluster.sh` now auto-detects the missing CRD and re-applies the operator YAML. Just re-run `rebuild-gdc.sh` |
| `mqtt-bridge socket.timeout` on port 443 | `das-infra-config` ConfigMap is missing or has a stale relay IP | `kubectl get configmap das-infra-config -n gdc-das-dev -o jsonpath='{.data.mqtt-relay-host}'` — if wrong/missing: `git pull && bash scripts/provision-k8s-secrets.sh ceraweek-03363036-project-3 && kubectl rollout restart deployment/mqtt-bridge -n gdc-das-dev` |
| `mqtt-bridge` RESTARTS: 2-3 immediately after rebuild | Expected startup race — `bridge.py` has no retry loop; relay TCP connect may timeout on first attempt while all services start simultaneously | Normal. Pod self-heals within ~60s. Only investigate if RESTARTS > 5 |

---

## Secret Inventory (GDC Complete Reference)

| Secret | Namespace | Created By | Required By |
|---|---|---|---|
| `gcr-json-key` | `gdc-das-dev` | `provision-k8s-secrets.sh` | All pods (imagePullSecrets) |
| `das-store-key` | `gdc-das-dev` | `provision-k8s-secrets.sh` | `edge-uplink` (cloud-sql-proxy SA key) |
| `das-logger-key` | `gdc-das-dev` | `provision-k8s-secrets.sh` | Legacy (provisioned, unused on GDC) |
| `das-assessor-key` | `gdc-das-dev` | `provision-k8s-secrets.sh` | Legacy (provisioned, GKE-only) |
| `das-viewer-key` | `gdc-das-dev` | `provision-k8s-secrets.sh` | Legacy (provisioned, GKE-only) |
| `rabbitmq-credentials` | `gdc-das-dev` | `provision-k8s-secrets.sh` (from SM) | go-simulator, go-analyzer, edge-uplink, mqtt-bridge, RabbitmqCluster |
| `postgres-credentials` | `gdc-das-dev` | `provision-k8s-secrets.sh` (from SM) | `edge-uplink` (Postgres auth) |
| `mqtt-relay-ca` | `gdc-das-dev` | `provision-k8s-secrets.sh` (from SM) | `mqtt-bridge` (CA cert for WSS TLS verification) |
| `das-security-token` | `gdc-das-dev` | `provision-k8s-secrets.sh` (from SM) | `mqtt-bridge` (EXPECTED_TOKEN), `go-analyzer` (AUTH_TOKEN) |
| `mqtt-token` | `gdc-das-dev` | `provision-k8s-secrets.sh` (from SM) | trigger scripts |
| `mqtt-relay-creds` | `gdc-das-dev` | `provision-k8s-secrets.sh` (from SM) | `mqtt-bridge` (RELAY_USER, RELAY_PASS) |
| `maps-api-key` | `gdc-das-dev` | `provision-k8s-secrets.sh` (local file) | Placeholder on GDC (UI is GKE-only) |
| *(ConfigMap)* `das-infra-config` | `gdc-das-dev` | `provision-k8s-secrets.sh` (from `gke/mqtt-relay/k8s/base/service.yaml`) | `mqtt-bridge` (`CLOUD_BROKER_HOST`); `das-web-ui` (`PLOTLY_VISUALIZER_URL`, GKE only) |

> **All TF-generated secrets** (`rabbitmq-credentials`, `postgres-credentials`, `mqtt-relay-ca`,
> `das-security-token`, `mqtt-token`, `mqtt-relay-creds`) are sourced from **GCP Secret Manager**
> (`das-<name>` in project `ceraweek-03363036-project-3`). No file copying between machines needed.
> SA JSON keys (`das-store-key`, etc.) always come from `~/gdc-keys/ceraweek-03363036-project-3/` local files.
