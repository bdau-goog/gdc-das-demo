# GDC DAS Infrastructure Automation (Terraform)

This directory contains the Infrastructure-as-Code (IaC) to automatically provision the Google Cloud Foundation for the GDC DAS environment.

By running this Terraform, you will automatically provision:
1. All required GCP APIs
2. GKE Cluster (`das-gke`)
3. Artifact Registry Docker Repository (`gdc-das`)
4. Cloud SQL PostgreSQL Database (`das-hot-events-db`)
5. BigQuery WORM Vault (`das_cold_store`)
6. IAM Service Accounts & Role Bindings

Crucially, this Terraform generates the JSON keys for the service accounts and saves them to `~/gdc-keys/` locally, meaning your existing Kubernetes deployment scripts (`scripts/provision-k8s-secrets.sh`) will continue to work perfectly without modification.

## Prerequisites
- Terraform ≥ 1.3.0 installed
- `gcloud` CLI authenticated to an account with the IAM roles listed below on the target project
- A fresh GCP Project created with billing linked

### 🔑 Required IAM Roles for the Deploying Account

The account or group running `terraform apply` and `rebuild-gke.sh` needs these roles on the project.
Grant them once before proceeding (a project owner can run this):

```bash
PROJECT=<YOUR_PROJECT_ID>
MEMBER="user:<YOUR_EMAIL>"   # or group:<GROUP_EMAIL>

for ROLE in \
  roles/editor \
  roles/resourcemanager.projectIamAdmin \
  roles/secretmanager.admin \
  roles/container.admin; do
  gcloud projects add-iam-policy-binding $PROJECT \
    --member="$MEMBER" --role="$ROLE"
done
```

**Why each role:**
| Role | Required for |
|---|---|
| `roles/editor` | Compute, GKE, Cloud SQL, AR, SA creation, Cloud NAT, BigQuery |
| `roles/resourcemanager.projectIamAdmin` | `terraform apply` creates IAM bindings for service accounts |
| `roles/secretmanager.admin` | `roles/editor` intentionally excludes reading secret values — needed by Terraform for Secret Manager version state |
| `roles/container.admin` | Helm needs `container.clusterRoles.delete` to install Nginx Ingress Controller |

### ⚠️ Organization Policy Overrides

If deploying into an enterprise GCP organization, org policies may block `terraform apply`.
Use `scripts/check-org-policies.sh <PROJECT_ID>` to check all constraints before starting.

#### Policies that MUST be cleared (project owner action required)

**1. Allow Service Account Key Creation** — Required for GDC Edge workload auth (no Workload Identity on bare metal):
```bash
# ⚠️ IMPORTANT: "Restore Default" is NOT sufficient if the org/folder enforces this.
# You MUST run disable-enforce to create an explicit project-level override.
gcloud resource-manager org-policies disable-enforce \
    constraints/iam.disableServiceAccountKeyCreation --project=<YOUR_PROJECT_ID>
```

**2. Allow External IPs for VMs** — Required for MQTT relay and Nginx Ingress static IPs:
```bash
gcloud resource-manager org-policies disable-enforce \
    constraints/compute.vmExternalIpAccess --project=<YOUR_PROJECT_ID>
```

**3. Disable Shielded VM Requirement** *(conditional)* — Only needed if org blocks GKE Autopilot node creation:
```bash
gcloud resource-manager org-policies disable-enforce \
    constraints/compute.requireShieldedVm --project=<YOUR_PROJECT_ID>
```

#### VPC Peering constraint — special case

`constraints/compute.restrictVpcPeering` is required for Cloud SQL Private Service Access (PSA).
However, in some sanctioned orgs this constraint is locked at the folder level and **cannot be overridden
at the project level** — even by a project owner.

**If `disable-enforce` or `set-policy allValues:ALLOW` fails or the folder lock cannot be removed:**
Cloud SQL PSA has already been removed from this codebase. All connections (GKE + GDC) use
the Cloud SQL **public IP** via `cloud-sql-proxy` without `--private-ip`. Security is maintained:
the proxy handles TLS encryption and IAM authentication regardless of IP path. No action needed.

**If you have a standard org where VPC peering is allowed:**
```bash
# This is a list constraint — disable-enforce does not apply.
# Use set-policy with allValues: ALLOW instead:
cat > /tmp/vpc-peering-policy.yaml << 'EOF'
constraint: constraints/compute.restrictVpcPeering
listPolicy:
  allValues: ALLOW
EOF
gcloud resource-manager org-policies set-policy /tmp/vpc-peering-policy.yaml \
    --project=<YOUR_PROJECT_ID>
```
Note: Re-adding PSA to the Terraform config would require restoring the resources removed in
`terraform/network.tf` and `terraform/services.tf` and re-adding `--private-ip` to proxy sidecars.

### 🗂️ Terraform Workspaces — Deploying to Multiple Projects

The `terraform/terraform.tfstate` file tracks a single deployment. If you need to deploy to a
**different project** without destroying the existing one, use Terraform workspaces:

```bash
cd terraform

# Check which workspace is active (default = das-demo-tf or original project)
terraform workspace list

# Create an isolated workspace for the new project (empty state, no conflicts)
terraform workspace new <short-name>   # e.g. ceraweek-03363036

# Verify the new workspace is active
terraform workspace show

# terraform apply now uses a separate state file — existing project is untouched
terraform apply
```

To switch back to the original deployment:
```bash
# ⚠️ Always update terraform.tfvars to match the target workspace project before running any plan/apply
terraform workspace select default
```

> `*.tfstate` and `terraform.tfstate.d/` are both gitignored — workspace state never enters the repo.

## How to Deploy

### 1. Authenticate to Google Cloud
```bash
gcloud auth application-default login
```

### 2. Configure Variables
Copy the example variables file and fill in your details:
```bash
cp terraform.tfvars.example terraform.tfvars
```
Edit `terraform.tfvars` and set your `project_id` and region settings.

### 3. Apply the Infrastructure
```bash
terraform init
terraform plan
terraform apply
```

### 4. Next Steps
Once the `terraform apply` finishes, the CLI will print a list of next steps. You will need to:
1. Run `./scripts/migrate-gcp-project.sh gdc-so <NEW_PROJECT_ID>` from the repo root to update your codebase.
2. Run your existing K8s deployment scripts.
