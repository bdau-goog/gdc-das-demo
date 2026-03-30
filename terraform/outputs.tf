output "gke_cluster_name" {
  description = "The name of the GKE cluster"
  value       = google_container_cluster.primary.name
}

output "cloud_sql_connection_name" {
  description = "Connection name for Cloud SQL Proxy"
  value       = google_sql_database_instance.postgres.connection_name
}

output "artifact_registry_repo" {
  description = "URL for the Docker repository"
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.docker_repo.name}"
}

output "mqtt_relay_ip" {
  description = "Static IP allocated for the MQTT Relay"
  value       = google_compute_address.mqtt_relay_ip.address
}

output "ui_ingress_ip" {
  description = "Static IP allocated for the Nginx Ingress Controller (serves both das-web-ui and plotly-visualizer)"
  value       = google_compute_address.ui_ingress_ip.address
}

output "demo_ui_username" {
  description = "Username for UI Basic Auth"
  value       = var.demo_ui_username
}

output "demo_ui_password" {
  description = "Auto-generated password for UI Basic Auth"
  value       = random_password.demo_ui_password.result
  sensitive   = true
}

output "mqtt_token" {
  description = "Auto-generated secure token for MQTT authentication"
  value       = random_password.mqtt_token.result
  sensitive   = true
}

output "mqtt_ca_cert" {
  description = "Public Root CA Certificate for the Edge to trust"
  value       = tls_self_signed_cert.ca.cert_pem
  sensitive   = true
}

output "mqtt_server_cert" {
  description = "MQTT relay server TLS certificate (signed by the CA)"
  value       = tls_locally_signed_cert.mqtt_server.cert_pem
  sensitive   = true
}

output "mqtt_server_key" {
  description = "MQTT relay server TLS private key"
  value       = tls_private_key.mqtt_server.private_key_pem
  sensitive   = true
}

output "rabbitmq_password" {
  description = "Auto-generated password for the RabbitMQ das-processor user"
  value       = random_password.rabbitmq_password.result
  sensitive   = true
}

output "db_password" {
  description = "Auto-generated password for the Cloud SQL postgres user"
  value       = random_password.db_password.result
  sensitive   = true
}

output "das_web_ui_hostname" {
  description = "DNS hostname for das-web-ui — point an A record at ui_ingress_ip"
  value       = var.das_web_ui_hostname
}

output "das_web_trigger_hostname" {
  description = "DNS hostname for das-web-trigger — point an A record at ui_ingress_ip"
  value       = var.das_web_trigger_hostname
}

output "next_steps" {
  description = "Instructions for next steps"
  value       = <<EOF

1. Service Account JSON keys have been saved to: ${var.gdc_keys_dir}/${var.project_id}
   You can now run 'scripts/provision-k8s-secrets.sh ${var.project_id}' to load them.

2. Run the database seed script:
   ./scripts/manage-db.sh seed

3. If you haven't already, replace 'gdc-so' in your codebase:
   ./scripts/migrate-gcp-project.sh gdc-so ${var.project_id}

4. Create your Vertex AI RAG Corpus manually or via your script:
   python scripts/manage_rag_corpus.py --action ingest-all

EOF
}
