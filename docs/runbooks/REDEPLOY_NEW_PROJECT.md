# Runbook: Redeploy to a New GCP Project / Org

**Use this when:** The previous GCP project has been deleted (or you are deploying to a fresh org/project
for a new demo cycle) and you need to bring the full stack up from scratch.

**Estimated time:** ~45–60 min (most of which is GKE cluster provisioning).

---

## Phase 0 — Clean Up Stale Terraform State (if a previous project existed)

If a previous project was deleted without running `terraform destroy`, the local state file will
reference dead resources. Running `terraform plan` against a deleted project produces 404 errors on
every resource. Wipe the state first:

```bash
cd terraform

# Remove stale state and all backup copies
rm -f terraform.tfstate \
       terraform.tfstate.backup \
       terraform.tfstate.*.backup \
       tf.plan

# Verify default workspace is now empty (should show "* default" with no resources)
terraform workspace list
```

Remove the stale local key cache for the old project (SA keys and TF-generated secrets are useless
once the project is gone):

```bash
rm -rf ~/gdc-keys/<OLD_PROJECT_ID>/
```

---

## Phase 1 — Grant IAM Roles on the New Project

The account running `terraform apply` and `rebuild-gke.sh` needs these four roles. A project Owner
can grant them once before proceeding:

```bash
PROJECT=<YOUR_NEW_PROJECT_ID>
MEMBER="user:<YOUR_EMAIL>"   # or group:<GROUP_EMAIL>

for ROLE in \
  roles/editor \
  roles/resourcemanager.projectIamAdmin \
  roles/secretmanager.admin \
  roles/container.admin; do
  gcloud projects add-iam-policy-binding "$PROJECT" \
    --member="$MEMBER" --role="$ROLE"
done
```

| Role | Required for |
|---|---|
| `roles/editor` | Compute, GKE, Cloud SQL, Artifact Registry, SA creation, BigQuery |
| `roles/resourcemanager.projectIamAdmin` | Terraform creates IAM bindings for service accounts |
| `roles/secretmanager.admin` | Read Secret Manager version state (excluded from `editor`) |
| `roles/container.admin` | Helm needs `container.clusterRoles.delete` for Nginx Ingress |

---

## Phase 2 — Org Policy Pre-Flight Check

If deploying into a GCP organization, org policies can silently block `terraform apply`.
Run the pre-flight check script first:

```bash
bash scripts/check-org-policies.sh <YOUR_NEW_PROJECT_ID>
```

### Policies that MUST be cleared (project Owner action)

**Allow SA key creation** (required — GDC bare metal cannot use Workload Identity):
```bash
gcloud resource-manager org-policies disable-enforce \
    constraints/iam.disableServiceAccountKeyCreation \
    --project=<YOUR_NEW_PROJECT_ID>
```

**Allow external IPs** (required — MQTT relay and Nginx Ingress use static IPs):
```bash
gcloud resource-manager org-policies disable-enforce \
    constraints/compute.vmExternalIpAccess \
    --project=<YOUR_NEW_PROJECT_ID>
```

**Disable Shielded VM requirement** (only if org blocks GKE Autopilot node creation):
```bash
gcloud resource-manager org-policies disable-enforce \
    constraints/compute.requireShieldedVm \
    --project=<YOUR_NEW_PROJECT_ID>
```

> **Note on VPC Peering:** Cloud SQL PSA has been removed from this codebase. All Cloud SQL
> connections use the public IP via `cloud-sql-proxy`. No VPC peering policy override is needed.

---

## Phase 3 — Configure and Apply Terraform

```bash
cd terraform

# 1. Set your new project ID (terraform.tfvars is gitignored — never committed)
#    Copy from example if starting completely fresh:
cp terraform.tfvars.example terraform.tfvars

# Edit terraform.tfvars — at minimum set project_id:
#   project_id  = "<YOUR_NEW_PROJECT_ID>"
#   region      = "us-central1"
#   rag_region  = "us-west1"
#   das_web_ui_hostname      = "das-cw-ops.bdau.io"   # or your chosen hostname
#   das_web_trigger_hostname = "das-cw-ui.bdau.io"

# 2. Authenticate
gcloud auth application-default login

# 3. Initialize (downloads providers; safe to re-run)
terraform init

# 4. Preview what will be created
terraform plan

# 5. Apply (~20–30 min — GKE cluster dominates)
terraform apply
```

Terraform provisions: GKE cluster, Cloud SQL Postgres, Artifact Registry, BigQuery WORM vault,
VPC/NAT, static IPs (MQTT relay + Nginx Ingress), Secret Manager secrets (RabbitMQ password,
DB password, MQTT token, UI password, TLS certs), IAM service accounts + key files.

SA JSON keys are saved to `~/gdc-keys/<project_id>/` automatically by the `local_file` resources.

---

## Phase 4 — Migrate Codebase Project ID References

If the old project ID is still hardcoded in Kustomize YAMLs, Dockerfiles, or scripts, replace it:

```bash
# From the repo root
bash scripts/migrate-gcp-project.sh <OLD_PROJECT_ID> <YOUR_NEW_PROJECT_ID>

# Review the diff before committing
git diff

# Commit the migration
git add -A
git commit -m "chore: migrate project references to <YOUR_NEW_PROJECT_ID>"
git push
```

> Skip this step if the project ID has never been hardcoded, or if this is a fully fresh clone.

---

## Phase 5 — Inject Terraform IPs + Provision All K8s Secrets

This script extracts all Terraform outputs → `~/gdc-keys/<project_id>/`, patches Kustomize YAMLs
with static IPs, and creates every K8s secret directly from `~/gdc-keys/` — nothing sensitive
touches the repo working tree.

```bash
# Must run BEFORE kubectl apply-k (especially before RabbitMQ deploy)
bash scripts/inject-terraform-ips.sh
```

Then provision the remaining secrets (SA keys, image-pull, Postgres, Maps API key):

```bash
bash scripts/provision-k8s-secrets.sh <YOUR_NEW_PROJECT_ID>
```

> ⚠️ **RabbitMQ ordering constraint:** `inject-terraform-ips.sh` MUST complete and create the
> `rabbitmq-credentials` K8s secret BEFORE `kubectl apply -k gdc/rabbitmq-op/...` is executed.
> If RabbitMQ starts without the secret it will initialize with no password.

---

## Phase 6 — Build and Deploy GKE Services

```bash
# Builds all GKE images, pushes to Artifact Registry, deploys via kubectl apply -k
bash scripts/rebuild-gke.sh
```

Verify all pods are Running (2/2 for services with sidecars):

```bash
kubectl get pods -n gdc-das-dev
```

---

## Phase 7 — Build and Deploy GDC Edge Services

Only after GKE is fully healthy:

```bash
# Builds all GDC images, pushes to Artifact Registry, deploys to GDC context
bash scripts/rebuild-gdc.sh
```

If RabbitMQ fails to start (Robin CSI issues on bare metal), run the reset script:

```bash
bash gdc/rabbitmq-op/reset-rabbitmq-cluster.sh <YOUR_NEW_PROJECT_ID>
kubectl rollout restart deployment/go-analyzer -n gdc-das-dev
```

---

## Phase 8 — DNS, Validation, and Demo Data

### Point DNS at new IPs

```bash
# Get the new static IPs assigned by Terraform
cd terraform
terraform output mqtt_relay_ip      # → update MQTT_BROKER in Arduino sketch
terraform output ui_ingress_ip      # → point das-cw-ops.bdau.io + das-cw-ui.bdau.io A records here
```

For local demos without DNS: add entries to `/etc/hosts`:
```
<ui_ingress_ip>  das-cw-ops.bdau.io  das-cw-ui.bdau.io
```

### Seed demo events (populate AI chat data)

```bash
BROKER=$(kubectl get svc mqtt-relay -n gdc-das-dev -o jsonpath='{.status.loadBalancer.ingress[0].ip}')

# 20-min narrative chain — populates Postgres + RAG chat grounding data
bash system-tests/validate-extended-narrative.sh \
  --broker "$BROKER" --port 1883 --use-k8s-token --loops 2 --no-clear
```

### Retrieve UI password

```bash
gcloud secrets versions access latest \
  --secret=das-ui-password \
  --project=<YOUR_NEW_PROJECT_ID>
```

### Run full system validation

```bash
# 5-type classifier stress test (sequential, waits for each event to resolve)
bash system-tests/validate-event-types.sh \
  --broker "$BROKER" --port 1883 --use-k8s-token
```

---

## Summary Checklist

```
- [ ] Phase 0: Wiped stale terraform.tfstate + ~/gdc-keys/<old-project>/
- [ ] Phase 1: IAM roles granted on new project (editor, projectIamAdmin, secretmanager.admin, container.admin)
- [ ] Phase 2: Org policy pre-flight passed (SA keys, external IPs, Shielded VM)
- [ ] Phase 3: terraform.tfvars updated → terraform apply succeeded
- [ ] Phase 4: migrate-gcp-project.sh run (if old ID was hardcoded) → committed + pushed
- [ ] Phase 5: inject-terraform-ips.sh + provision-k8s-secrets.sh completed
- [ ] Phase 6: rebuild-gke.sh — all GKE pods Running
- [ ] Phase 7: rebuild-gdc.sh — all GDC pods Running (RabbitMQ healthy)
- [ ] Phase 8: DNS updated, demo events seeded, UI password retrieved, validation passed
```
