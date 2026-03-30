# ============================================================================
# SERVICE ACCOUNTS & IAM
# ============================================================================

# We create the 5 Service Accounts for the GDC/GKE stack.

locals {
  service_accounts = {
    "gdc-image-puller" = {
      description = "Pulls Docker images from Artifact Registry"
      roles = [
        "roles/artifactregistry.reader"
        # writer intentionally omitted — edge nodes must never push images
      ]
    }
    "das-store-sa" = {
      description = "Writes edge data to Cloud SQL and BigQuery WORM"
      roles = [
        "roles/cloudsql.client",
        "roles/bigquery.dataEditor",
        "roles/bigquery.jobUser"
      ]
    }
    "das-assessor-sa" = {
      description = "Accesses Vertex AI and RAG Engine from the cloud"
      roles = [
        "roles/aiplatform.user"
      ]
    }
    "das-logger-sa" = {
      description = "Legacy BigQuery WORM Access"
      roles = [
        "roles/bigquery.dataEditor",
        "roles/bigquery.jobUser"
      ]
    }
    "das-viewer-sa" = {
      description = "Legacy Grafana Cloud SQL Read-Only"
      roles = [
        "roles/cloudsql.client"
      ]
    }
  }

  # Flatten the map for role bindings
  sa_role_bindings = flatten([
    for sa_name, sa_info in local.service_accounts : [
      for role in sa_info.roles : {
        sa_name = sa_name
        role    = role
      }
    ]
  ])
}

# 1. Create the Service Accounts
resource "google_service_account" "sa" {
  for_each     = local.service_accounts
  account_id   = each.key
  display_name = each.value.description
  project      = var.project_id

  depends_on = [google_project_service.apis]
}

# 2. Bind the IAM Roles to the Project
resource "google_project_iam_member" "sa_bindings" {
  for_each = {
    for binding in local.sa_role_bindings : "${binding.sa_name}-${binding.role}" => binding
  }

  project = var.project_id
  role    = each.value.role
  member  = "serviceAccount:${google_service_account.sa[each.value.sa_name].email}"
}

# 3. Generate JSON Keys
resource "google_service_account_key" "sa_keys" {
  for_each           = local.service_accounts
  service_account_id = google_service_account.sa[each.key].name
}

# 4. Save JSON Keys locally so `scripts/provision-k8s-secrets.sh` still works perfectly
resource "local_file" "sa_key_files" {
  for_each = local.service_accounts
  
  # Expand ~ to the absolute path or just use the literal string if path.module is better
  # Terraform local_file handles ~ if it's evaluated by bash, but in HCL it might be literal.
  # Using pathexpand() resolves `~` to the home directory.
  # We append the project_id to the path to prevent overwriting keys from other projects.
  filename        = pathexpand("${var.gdc_keys_dir}/${var.project_id}/${each.key}.json")
  content         = base64decode(google_service_account_key.sa_keys[each.key].private_key)
  file_permission = "0600"
}
