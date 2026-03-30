# ============================================================================
# INFRASTRUCTURE SERVICES (Registry, Database, WORM Vault)
# ============================================================================

# 1. Artifact Registry
resource "google_artifact_registry_repository" "docker_repo" {
  provider      = google
  project       = var.project_id
  location      = var.region
  repository_id = "gdc-das"
  description   = "Docker repository for DAS Edge and Cloud workloads"
  format        = "DOCKER"

  depends_on = [google_project_service.apis]
}

# 2. Cloud SQL (Postgres V13 Hot Path)
resource "google_sql_database_instance" "postgres" {
  name             = "das-hot-events-db"
  project          = var.project_id
  region           = var.region
  database_version = "POSTGRES_15"

  settings {
    tier = "db-f1-micro" # Use a small tier for dev/demo. Adjust for production.
    
    # Public IP only: PSA VPC peering is blocked by compute.restrictVpcPeering org
    # policy in this sanctioned org. All connections (GKE + GDC) use the public IP
    # via cloud-sql-proxy without --private-ip. Security is maintained: the proxy
    # handles TLS encryption and IAM auth; raw psql to the public IP is blocked by
    # Cloud SQL's SSL/IAM enforcement.
    ip_configuration {
      ipv4_enabled = true
    }
  }

  deletion_protection = false # Set to true for real production
  depends_on = [google_project_service.apis]
}

resource "google_sql_database" "database" {
  name     = "das_hot_store_v13"
  instance = google_sql_database_instance.postgres.name
  project  = var.project_id
}

resource "google_sql_user" "users" {
  name     = "postgres"
  instance = google_sql_database_instance.postgres.name
  project  = var.project_id
  password = random_password.db_password.result

  # ABANDON: do not attempt to DROP the postgres user on destroy.
  # The postgres role owns objects in das_hot_store_v13 — a SQL-level DROP fails
  # with "role cannot be dropped because some objects depend on it".
  # The Cloud SQL instance deletion (which runs after this resource is abandoned)
  # destroys the entire instance including all users and databases at the GCP level,
  # so no cleanup is needed. Without this, every terraform destroy fails on the user.
  deletion_policy = "ABANDON"
}

# Write the DB password to ~/gdc-keys/<project>/postgres-password.txt 
# so provision-k8s-secrets.sh can pick it up automatically
resource "local_file" "postgres_password_file" {
  filename        = pathexpand("${var.gdc_keys_dir}/${var.project_id}/postgres-password.txt")
  content         = random_password.db_password.result
  file_permission = "0600"
}


# 3. BigQuery WORM Vault (Cold Path)
resource "google_bigquery_dataset" "cold_store" {
  dataset_id  = "das_cold_store"
  project     = var.project_id
  location    = "US" # BigQuery multi-region
  description = "DAS Cold Storage WORM Vault for ML Training"

  depends_on = [google_project_service.apis]
}

resource "google_bigquery_table" "raw_strain_data" {
  dataset_id = google_bigquery_dataset.cold_store.dataset_id
  table_id   = "raw_strain_data"
  project    = var.project_id
  
  description = "Raw acoustic strain snapshots (baseline and events) from GDC Edge"

  # WORM constraint: deletion_protection = true prevents Terraform from wiping the ML training corpus.
  # To destroy a demo environment, manually empty and delete the BQ dataset first, then run terraform destroy.
  deletion_protection = true

  time_partitioning {
    type  = "DAY"
    field = "timestamp"
  }

  # Append-only WORM Vault constraint can be emulated conceptually here,
  # actual row-level WORM is governed by IAM lack of delete/update permissions.
  
  schema = <<EOF
[
  {
    "name": "timestamp",
    "type": "TIMESTAMP",
    "mode": "NULLABLE"
  },
  {
    "name": "snapshot_type",
    "type": "STRING",
    "mode": "NULLABLE"
  },
  {
    "name": "event_id",
    "type": "STRING",
    "mode": "NULLABLE"
  },
  {
    "name": "well_id",
    "type": "STRING",
    "mode": "NULLABLE"
  },
  {
    "name": "duration_ms",
    "type": "INTEGER",
    "mode": "NULLABLE"
  },
  {
    "name": "sample_rate_hz",
    "type": "INTEGER",
    "mode": "NULLABLE"
  },
  {
    "name": "channel_count",
    "type": "INTEGER",
    "mode": "NULLABLE"
  },
  {
    "name": "strain_data",
    "type": "JSON",
    "mode": "NULLABLE"
  }
]
EOF
}
