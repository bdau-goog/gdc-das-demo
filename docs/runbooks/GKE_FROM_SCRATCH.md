# GKE Cloud Stack — From-Scratch Deployment Runbook

**Last updated:** 2026-03-19 (Sanctioned org migration — IAM role requirements, org policy pre-flight, PSA removed, das-puller-sa and maps-api-key pre-flight steps added)
**Applies to:** Standing up the GCP-side of the DAS demo in a fresh Google Cloud project.

This runbook takes you from **zero to a fully operational GKE cloud stack** including all infrastructure, K8s secrets, UI authentication, and MQTT relay with WSS. The application services (go-analyzer, go-simulator, edge-uplink) run on the GDC edge and are covered in `GDC_FROM_SCRATCH.md` — do the GKE side first.

---

## Prerequisites

### Tools required (install once on your workstation)
```bash
# Google Cloud SDK
curl https://sdk.cloud.google.com | bash
gcloud components install gke-gcloud-auth-plugin kubectl

# Terraform ≥ 1.3.0
brew install terraform          # macOS
# OR: https://developer.hashicorp.com/terraform/downloads

# Helm (for Nginx Ingress Controller)
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

# htpasswd (for UI Basic Auth bcrypt hashing)
sudo apt-get install -y apache2-utils    # Debian/Ubuntu
brew install httpd                       # macOS
```

### GCP Access Required
- Project Owner (or Editor + roles/iam.serviceAccountAdmin + roles/compute.networkAdmin)
- Billing account linked to the target project

### ⚠️ Organization Policies (Sanctioned Orgs)
If you are deploying into an enterprise GCP Organization, additional steps are required before `terraform apply` can succeed. Run the pre-flight check first:

```bash
bash scripts/check-org-policies.sh <YOUR_PROJECT_ID>
```

**See `terraform/README.md`** for the complete list of:
- Required IAM roles to grant the deploying account (`roles/editor` + 3 more)
- Org policy constraints that must be cleared by a project owner
- Terraform workspace setup (required if deploying alongside an existing project)

**Critical notes discovered from sanctioned org deployments:**

1. **`constraints/iam.disableServiceAccountKeyCreation`** — A "Restore Default" policy at the project level is NOT sufficient; it inherits enforcement from parent org/folder. A project owner must explicitly run `disable-enforce` to create a project-level override.

2. **`constraints/compute.restrictVpcPeering`** — This is a **list constraint**, not a boolean constraint. `disable-enforce` does not apply. If the constraint is folder-locked, PSA cannot be enabled. **The codebase has been updated to remove PSA entirely** — Cloud SQL uses public IP for all connections. No action needed for this constraint.

3. **`roles/container.admin`** is required (beyond `roles/editor`) for Helm to install the Nginx Ingress Controller — Helm creates and manages ClusterRoles.

4. **`roles/secretmanager.admin`** is required — `roles/editor` intentionally excludes `secretmanager.versions.access`. Terraform needs to read back secret versions after creating them.

---

## Phase 0: Authenticate

```bash
# Clear any legacy service account key overrides
unset GOOGLE_APPLICATION_CREDENTIALS

# Log in as your personal GCP account
gcloud auth login
gcloud auth application-default login --project=<YOUR_PROJECT_ID>
gcloud config set project <YOUR_PROJECT_ID>
```

---

## Phase 1: Repository & Project Preparation

### 1a. Clone and position

```bash
git clone git@github.com:bdau-goog/gdc-das-ceraweek-demo.git
cd ~/gdc-das-ceraweek-demo
git checkout feature/portable-hardening-auth
```

### 1b. If migrating from an old project ID (one-time)

If the codebase still contains references to an old project (`gdc-so`, `ceraweek-03363036-project-3`, etc.), parameterize it:

```bash
./scripts/migrate-gcp-project.sh <OLD_PROJECT_ID> <NEW_PROJECT_ID>
# Example: ./scripts/migrate-gcp-project.sh gdc-so my-new-project-123
```

### 1c. Create local terraform.tfvars (NEVER committed to git)

```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars
```

Edit `terraform/terraform.tfvars`:
```hcl
project_id  = "<project>"
region      = "us-central1"
rag_region  = "us-west1"

# Optional: override DNS hostnames (defaults are das-ops.bdau.io / das-ui.bdau.io)
# das_web_ui_hostname      = "das-ops.mycustomer.example.com"
# das_web_trigger_hostname = "das-ui.mycustomer.example.com"
```

> ⚠️ `terraform.tfvars` is gitignored. It NEVER gets committed. The Terraform script dynamically
> generates a secure DB password and saves it to `~/gdc-keys/<project>/postgres-password.txt` after `terraform apply`.

---

## Phase 2: Infrastructure Provisioning (Terraform)

Terraform provisions: GKE Autopilot (private), Cloud SQL Postgres, BigQuery WORM vault, Artifact Registry, VPC/NAT, static IPs, Service Accounts + JSON keys, TLS certs, and auth credentials.

```bash
cd terraform

# Initialize providers (first time only, or after changing provider versions)
terraform init

# Review the plan
terraform plan

# Apply — takes ~15 minutes on first run (GKE cluster creation)
terraform apply
```

**What gets created:**
| Resource | Notes |
|---|---|
| `das-gke` | GKE Autopilot, private nodes, Shielded VMs |
| `das-hot-events-db` (Cloud SQL Postgres 15) | Public IP (PSA removed — uses cloud-sql-proxy without `--private-ip`) |
| `das_cold_store` (BigQuery) | WORM vault, `deletion_protection = true` |
| `gdc-das` (Artifact Registry) | Docker registry in `us-central1` |
| Static IPs | `mqtt_relay_ip`, `ui_ingress_ip` (one IP for all three UIs via Nginx) |
| SA JSON keys | Written to `~/gdc-keys/<project>/` |
| TLS certs | Written to `~/gdc-keys/<project>/` (self-signed CA + server cert) |
| Auth credentials | Written to `~/gdc-keys/<project>/` (MQTT token, UI password) |

```bash
# View your key output values
terraform output mqtt_relay_ip
terraform output ui_ingress_ip          # All three UIs share this IP
terraform output das_web_ui_hostname    # e.g. das-ops.bdau.io
terraform output das_web_trigger_hostname  # e.g. das-ui.bdau.io

cd ..
```

> ⚠️ **SET DNS NOW** — immediately after `terraform apply`, before doing anything else:
> ```
> <das_web_ui_hostname>       A  <ui_ingress_ip>   # das-web-ui portal
> <das_web_trigger_hostname>   A  <ui_ingress_ip>   # das-web-trigger event UI
> ```
> Both hostnames point at the **same** `ui_ingress_ip`. The Nginx Ingress Controller
> routes by `Host:` header. DNS propagation happens in the background while you continue
> with the remaining phases — it will typically be ready by the time Phase 9 completes.
> For laptop demos with no DNS access, add entries to `/etc/hosts` instead.

---

## Phase 3: Connect kubectl to GKE

```bash
gcloud container clusters get-credentials das-gke \
  --region us-central1 \
  --project <YOUR_PROJECT_ID>

# Verify
kubectl get nodes
```

---

## Phase 4: Install Nginx Ingress Controller

The UIs (`das-web-ui` and `plotly-visualizer`) are protected by Nginx Basic Auth. The Nginx Ingress Controller must be installed before deploying the applications.

```bash
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm repo update

# Get the ui_ingress_ip from Terraform — the Nginx controller claims this static IP
UI_INGRESS_IP=$(cd terraform && terraform output -raw ui_ingress_ip)

helm install ingress-nginx ingress-nginx/ingress-nginx \
  --namespace ingress-nginx \
  --create-namespace \
  --set controller.service.loadBalancerIP="${UI_INGRESS_IP}"

# Wait for the controller to be ready and claim its IP
kubectl wait --namespace ingress-nginx \
  --for=condition=ready pod \
  --selector=app.kubernetes.io/component=controller \
  --timeout=120s

# Verify the external IP matches UI_INGRESS_IP (it may say <pending> for a minute)
kubectl get svc -n ingress-nginx ingress-nginx-controller
```

> **Note:** All three UI services — `das-web-ui`, `das-web-trigger`, and `plotly-visualizer` —
> are served through this single Nginx controller at `UI_INGRESS_IP`:
> - `das-web-ui` → host rule: `<das_web_ui_hostname>` (default: `das-ops.bdau.io`)
> - `das-web-trigger` → host rule: `<das_web_trigger_hostname>` (default: `das-ui.bdau.io`)
> - `plotly-visualizer` → default backend (no hostname required — reachable at `http://<UI_INGRESS_IP>/`)

---

## Phase 5: Inject IPs & Provision K8s Secrets

This is the key step that bridges Terraform outputs to the Kubernetes cluster. Run it with `kubectl` pointing at GKE.

```bash
# Prerequisites check: htpasswd must be available
which htpasswd || sudo apt-get install -y apache2-utils

bash scripts/inject-terraform-ips.sh
```

**What this does:**
1. Reads all Terraform outputs
2. Saves TLS certs, keys, tokens, and passwords to `~/gdc-keys/<project>/` (never to repo)
3. Patches Kustomize YAML manifests with static IPs and DNS hostnames (safe to commit):
   - `gke/das-web-ui/k8s/base/ingress.yaml` — injects `das_web_ui_hostname`
   - `gke/das-web-trigger/k8s/base/ingress.yaml` — injects `das_web_trigger_hostname`
4. Creates these K8s secrets **and ConfigMaps** in `gdc-das-dev` namespace:
   - `mqtt-relay-tls` — server cert/key for Mosquitto WSS listener
   - `mqtt-relay-ca` — CA cert for GDC bridge TLS verification
   - `mqtt-token` — Terraform-generated MQTT auth token (for trigger scripts)
   - `das-security-token` — Same token (for bridge validation)
   - `ui-basic-auth` — bcrypt hash of Terraform-generated UI password
   - `rabbitmq-credentials` — Terraform-generated RabbitMQ password (user: `das-processor`)
   - **`das-infra-config`** *(ConfigMap)* — `mqtt-relay-host` and `plotly-visualizer-url`; consumed by pod env vars via `configMapKeyRef` (replaces sed-based IP injection in YAMLs)

> ⚠️ **RabbitMQ deployment ordering:** `inject-terraform-ips.sh` MUST be run (creating the
> `rabbitmq-credentials` secret) before `kubectl apply -k gdc/rabbitmq-op/...` on the GDC side.
> The `RabbitmqCluster` spec reads `RABBITMQ_DEFAULT_PASS` from this secret at pod startup.

After it completes, commit the IP-patched manifests:
```bash
git add -p    # Review carefully — IPs only, no secrets
git commit -m "chore: inject static IPs from terraform apply"
git push
```

### Optional: save your Maps API key for plotly-visualizer
```bash
echo "YOUR_GOOGLE_OR_MAPBOX_MAPS_API_KEY" > ~/gdc-keys/<YOUR_PROJECT_ID>/maps-api-key.txt
```

---

## Phase 6: Provision Remaining K8s Secrets

Provisions SA JSON keys, Postgres credentials, RabbitMQ credentials, and the Maps API key into the cluster. Reads the files that Terraform (and the inject script) already saved to `~/gdc-keys/<project>/`.

```bash
bash scripts/provision-k8s-secrets.sh <YOUR_PROJECT_ID>
```

Verify all expected secrets exist:
```bash
kubectl get secrets -n gdc-das-dev
```

Expected secrets: `gcr-json-key`, `das-store-key`, `das-logger-key`, `das-assessor-key`, `das-viewer-key`, `postgres-credentials`, `rabbitmq-credentials`, `maps-api-key`, `mqtt-relay-tls`, `mqtt-relay-ca`, `mqtt-token`, `das-security-token`, `ui-basic-auth`.

> Note: `grafana-admin-credentials` is no longer created — Grafana is not part of this stack.

---

## Phase 6.5: K8s Pre-flight (Sanctioned Orgs)

> **Required if deploying to a new project where `rebuild-gke.sh` has never run before.**
> The DB seeding jobs (Phase 7) reference `das-puller-sa` which is created by `rebuild-gke.sh` in Phase 9.
> Create it manually now so Phase 7 can proceed. `rebuild-gke.sh` will reconcile it when it runs.

```bash
# Create the service account that DB setup jobs reference
kubectl create serviceaccount das-puller-sa -n gdc-das-dev
kubectl patch serviceaccount das-puller-sa -n gdc-das-dev \
  -p '{"imagePullSecrets": [{"name": "gcr-json-key"}]}'

# Create maps-api-key secret (provision-k8s-secrets.sh warns but does not auto-create it)
# Replace PLACEHOLDER with your real Maps/Mapbox API key if you have one; leave as placeholder otherwise.
# plotly-visualizer will start without a real key — the 3D wellbore view works but the base map is blank.
kubectl create secret generic maps-api-key -n gdc-das-dev \
  --from-literal=key="PLACEHOLDER_NO_MAP_KEY"
```

---

## Phase 7: Database Seeding

The Cloud SQL instance is accessed via the Cloud SQL Auth Proxy sidecar. Seed the schema and well data using K8s Jobs:

```bash
# Create tables (hot_events, well_definitions, current_metrics, etc.)
./scripts/manage-db.sh setup

# Insert IBDP well coordinate data (CCS1, VW1, VW2, VW4, VW5, GM1, CCS2, CCS5)
./scripts/manage-db.sh seed

# Verify
./scripts/manage-db.sh wells
```

---

## Phase 8: RAG Corpus Setup (Vertex AI — us-west1)

The `gemini-assessor` needs a Vertex AI RAG corpus for context-aware event narrative generation.

```bash
# Create the corpus in us-west1 (us-central1 has capacity limits for new corpora)
python docs/rag-documents/scripts/manage_rag_corpus.py --action create

# Note the returned corpus ID:
# projects/<PROJECT_NUM>/locations/us-west1/ragCorpora/<ID>

# Ingest PDFs and reference documents
python docs/rag-documents/scripts/manage_rag_corpus.py \
  --action ingest-all \
  --corpus "projects/<PROJECT_NUM>/locations/us-west1/ragCorpora/<ID>"
```

Update the `RAG_CORPUS_NAME` env var in `gke/gemini-assessor/k8s/overlays/dev/kustomization.yaml` if the corpus ID changed from the previous deployment.

---

## Phase 9: Deploy GKE Microservices

Build all images fresh (git SHA tagged), push to Artifact Registry, and deploy via Kustomize.
Simulator starts last (after all consumers are running):

```bash
bash scripts/rebuild-gke.sh
```

> **Duration:** ~10-15 minutes (Docker builds on `das-gke` context).
> After it completes, commit the updated kustomization.yaml overlay files and `git push`.

**Verify all pods are Running:**
```bash
kubectl get pods -n gdc-das-dev -w
```

Expected pods:
| Pod | Expected status |
|---|---|
| `das-web-trigger-*` | Running (2 containers: app + cloud-sql-proxy) |
| `das-web-ui-*` | Running |
| `plotly-visualizer-*` | Running (2 containers: app + cloud-sql-proxy) |
| `gemini-assessor-*` | Running |
| `mqtt-relay-*` | Running |

---

## Phase 10: Validate the Stack

### Check UI access (Basic Auth)
```bash
UI_INGRESS_IP=$(cd terraform && terraform output -raw ui_ingress_ip)
DAS_WEB_UI_HOST=$(cd terraform && terraform output -raw das_web_ui_hostname)
DAS_WEB_TRIGGER_HOST=$(cd terraform && terraform output -raw das_web_trigger_hostname)
UI_USER=$(cd terraform && terraform output -raw demo_ui_username)
UI_PASS=$(cat ~/gdc-keys/<YOUR_PROJECT_ID>/ui-password.txt)

# plotly-visualizer — default backend (no Host header needed)
curl -u "${UI_USER}:${UI_PASS}" http://${UI_INGRESS_IP}/

# das-web-ui — host-based routing (DNS must resolve or use -H flag)
curl -u "${UI_USER}:${UI_PASS}" http://${DAS_WEB_UI_HOST}/
# If DNS not yet propagated, force the Host header:
curl -u "${UI_USER}:${UI_PASS}" -H "Host: ${DAS_WEB_UI_HOST}" http://${UI_INGRESS_IP}/

# das-web-trigger — host-based routing
curl -u "${UI_USER}:${UI_PASS}" http://${DAS_WEB_TRIGGER_HOST}/
# If DNS not yet propagated, force the Host header:
curl -u "${UI_USER}:${UI_PASS}" -H "Host: ${DAS_WEB_TRIGGER_HOST}" http://${UI_INGRESS_IP}/
```

### Check MQTT relay (token-based auth test)
```bash
MQTT_IP=$(cd terraform && terraform output -raw mqtt_relay_ip)
TOKEN=$(kubectl get secret mqtt-token -n gdc-das-dev -o jsonpath='{.data.token}' | base64 -d)

# Inject a test event (plain TCP from within GKE — no TLS needed for :1883)
python gdc/mqtt-gateway/trigger.py \
  --broker "${MQTT_IP}" \
  --token "${TOKEN}" \
  --well CCS1 \
  --event surface_casing_leak \
  --intensity 1.5
```

### Run the E2E validation suite
```bash
bash system-tests/validate_5detector.sh \
  --broker "${MQTT_IP}" \
  --port 1883 \
  --use-k8s-token
```

### IoT / Arduino test (plain TCP, no auth at transport layer)
```bash
# Any MQTT client can publish — must include token in JSON payload:
# mosquitto_pub -h <MQTT_IP> -p 1883 -t demo/trigger \
#   -m '{"well_id":"CCS1","anomaly_type":"surface_casing_leak","intensity":1.5,"duration_m":60,"token":"<TOKEN>"}'
```

---

## Phase 11: Edge Cutover (Point GDC at new GKE)

After the GKE stack is healthy, deploy the GDC edge stack. Switch to the GDC kubectl context for all steps below.

> ⚠️ **IMPORTANT:** `inject-terraform-ips.sh` runs ONLY with **GKE context**. It requires
> Terraform state and creates GKE-specific secrets. Do NOT run it with the GDC context.
> The GDC cluster gets its secrets from GCP Secret Manager via `provision-k8s-secrets.sh`.

1. **Get the MQTT Relay IP** (from GKE context or Terraform):
   ```bash
   kubectl --context=gke_ceraweek-03363036-project-3_us-central1_das-gke \
     get svc mqtt-relay -n gdc-das-dev \
     -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
   # OR: cd terraform && terraform output -raw mqtt_relay_ip
   ```

2. **Switch to GDC kubectl context:**
   ```bash
   kubectl config use-context <GDC_CONTEXT>
   kubectl config current-context   # Verify — must NOT show das-gke
   ```

3. **Provision GDC K8s secrets** (reads TF-generated values from Secret Manager):
   ```bash
   bash scripts/provision-k8s-secrets.sh ceraweek-03363036-project-3
   ```

4. **Deploy GDC edge services** (full rebuild: RabbitMQ + all app services):
   ```bash
   bash scripts/rebuild-gdc.sh
   ```

5. **Verify bridge connectivity:**
   ```bash
   kubectl logs -n gdc-das-dev -l app=mqtt-bridge -f
   # Expected: "☁️ Connected to Cloud Broker" and "🔐 TLS enabled"
   ```

---

## Teardown

To fully destroy the GCP-side infrastructure:

> ⚠️ BigQuery has `deletion_protection = true`. You must manually empty and delete
> the `das_cold_store` dataset before running `terraform destroy`, or the destroy
> will fail on the table resource.

```bash
# Step 1: Manually delete the BigQuery dataset (WORM vault — confirm this is intentional)
bq rm -r -f <YOUR_PROJECT_ID>:das_cold_store

# Step 2: Terraform destroy (k8s_teardown provisioner runs first — deletes namespace + waits 30s)
cd terraform
terraform destroy
```

---

## Secret Reference

All secrets live in `~/gdc-keys/<project>/` — never in the repo.

| File | Contents | Used by |
|---|---|---|
| `gdc-image-puller.json` | SA key | Docker image pulls on GDC |
| `das-store-sa.json` | SA key | edge-uplink → Cloud SQL + BigQuery |
| `das-assessor-sa.json` | SA key | gemini-assessor → Vertex AI |
| `das-viewer-sa.json` | SA key | plotly-visualizer → Cloud SQL (read) |
| `das-logger-sa.json` | SA key | Legacy BQ logger |
| `postgres-password.txt` | DB password | provision-k8s-secrets.sh |
| `mqtt-ca.crt` | Root CA cert | Distribute to IoT/edge devices |
| `mqtt-server.crt` | MQTT relay TLS cert | K8s secret: mqtt-relay-tls |
| `mqtt-server.key` | MQTT relay TLS key (0600) | K8s secret: mqtt-relay-tls |
| `mqtt-token.txt` | 32-char auth token (0600) | K8s secrets: mqtt-token, das-security-token |
| `ui-password.txt` | UI Basic Auth password (0600) | K8s secret: ui-basic-auth |
| `rabbitmq-password.txt` | RabbitMQ das-processor password (0600) | K8s secret: rabbitmq-credentials; RabbitmqCluster via override.statefulSet |
| `maps-api-key.txt` | Maps API key (manual) | K8s secret: maps-api-key |

---

## Troubleshooting

### Pod stuck in `Init:0/1` or `CrashLoopBackOff`
```bash
kubectl describe pod <POD_NAME> -n gdc-das-dev
kubectl logs <POD_NAME> -n gdc-das-dev -c cloud-sql-proxy   # Check proxy
kubectl logs <POD_NAME> -n gdc-das-dev -c <APP_CONTAINER>   # Check app
```

### Cloud SQL proxy error "instance does not have IP of type PRIVATE"
The cloud-sql-proxy sidecar has `--private-ip` in its args but PSA is not configured.
PSA has been removed from this codebase — the proxy should NOT use `--private-ip`.

```bash
# Verify no --private-ip in the failing deployment's proxy args:
kubectl get deployment <NAME> -n gdc-das-dev -o jsonpath='{.spec.template.spec.initContainers[0].args}'
# If --private-ip appears, it's in the K8s YAML. Remove it and re-apply.
# Also check scripts/manage-db.sh generate_job_yaml() function.
```

### MQTT bridge not connecting (GDC side)
```bash
kubectl logs -n gdc-das-dev -l app=mqtt-bridge -f
# "TLS enabled but CLOUD_CA_CERT not found" → mqtt-relay-ca secret not created
#   Fix: re-run provision-k8s-secrets.sh with GDC context active

# socket.timeout / Connection refused on port 443 → das-infra-config ConfigMap has wrong IP or is missing
#   Diagnose:
kubectl get configmap das-infra-config -n gdc-das-dev -o jsonpath='{.data.mqtt-relay-host}'
#   Should show the current GKE mqtt-relay LoadBalancer IP.
#   If wrong or missing: re-run provision-k8s-secrets.sh (reads IP from gke/mqtt-relay/k8s/base/service.yaml)
#   Then: kubectl rollout restart deployment/mqtt-bridge -n gdc-das-dev
```

### kubectl logs returns `i/o timeout` after a job completes (GKE VM)
GKE auth token expired between `kubectl wait` and `kubectl logs`. Refresh and retry:
```bash
gcloud container clusters get-credentials das-gke --region us-central1 --project ceraweek-03363036-project-3
```

### UI returns 401 for all passwords
The `ui-basic-auth` secret has the placeholder value — `inject-terraform-ips.sh` was not run,
OR a subsequent `kubectl apply -k` overwrote the correct hash (this was a bug fixed in Session 19
by removing `secret-auth.yaml` from both Kustomize bases — `das-web-ui` and `plotly-visualizer`).
```bash
kubectl get secret ui-basic-auth -n gdc-das-dev -o jsonpath='{.data.auth}' | base64 -d
# If it shows "PLACEHOLDER_RUN_INJECT_SCRIPT_FIRST" → run inject-terraform-ips.sh
# Note: secret-auth.yaml exists on disk as developer documentation ONLY.
#       It is intentionally NOT listed in any kustomization.yaml resources list.
#       The ui-basic-auth secret is owned exclusively by inject-terraform-ips.sh.
```

The UI username is **`demo-admin`** (not `das-admin`). Verify with:
```bash
cd terraform && terraform output -raw demo_ui_username
```

### Browser shows `ERR_CONNECTION_REFUSED` on a UI hostname (even though another hostname on the same IP works)
Chrome may have cached a `Strict-Transport-Security` (HSTS) header from a prior HTTPS hit against
the Nginx fake self-signed cert, causing it to silently upgrade all `http://` requests to `https://`.
This was fixed in Session 19 by adding `nginx.ingress.kubernetes.io/hsts: "false"` to all three
ingresses — new browser sessions will not be affected. For an existing affected Chrome profile:

1. Go to `chrome://net-internals/#hsts`
2. Under **Query HSTS/PKP domain** — type the affected hostname and click **Query**
3. If `dynamic_upgrade_mode: FORCE_HTTPS` is shown, the cache is poisoned
4. Under **Delete domain security policies** — type the hostname → click **Delete**
5. Reload `http://<hostname>/` — it will now work

### Gemini chatbot returns 404 "Publisher Model not found"
The `GEMINI_MODEL` env var is set to a model that is not accessible in this project/region.
As of 2026-03-17, **`gemini-2.5-flash` is the only confirmed accessible model** in
`ceraweek-03363036-project-3 / us-central1`. All `gemini-2.0-*` and `gemini-1.5-*` variants return 404.

To probe available models:
```bash
# Returns HTTP 200 if model is accessible, 404 if not
for MODEL in gemini-2.5-flash gemini-2.0-flash-001 gemini-1.5-flash-001; do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    -X POST \
    -H "Authorization: Bearer $(gcloud auth print-access-token --project=ceraweek-03363036-project-3)" \
    -H "Content-Type: application/json" \
    -d '{"contents":[{"role":"user","parts":[{"text":"hi"}]}]}' \
    "https://us-central1-aiplatform.googleapis.com/v1/projects/ceraweek-03363036-project-3/locations/us-central1/publishers/google/models/${MODEL}:generateContent")
  echo "${CODE}  ${MODEL}"
done
```

To update the model without rebuilding:
```bash
# Edit gke/das-web-ui/k8s/base/deployment.yaml: GEMINI_MODEL value
# Then apply:
kubectl apply -k gke/das-web-ui/k8s/overlays/dev
```

### Nginx Ingress not routing
```bash
kubectl get ingress -n gdc-das-dev
kubectl describe ingress das-web-ui -n gdc-das-dev
# Check that ingress-nginx controller pod is running in ingress-nginx namespace
kubectl get pods -n ingress-nginx
```

### `terraform apply` fails with "Error creating Connection"
PSA requires `servicenetworking.googleapis.com` to be enabled. It's now in `main.tf`'s API list
and should auto-enable. If it fails, enable manually:
```bash
gcloud services enable servicenetworking.googleapis.com --project=<YOUR_PROJECT_ID>
```
