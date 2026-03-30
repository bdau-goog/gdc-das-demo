# ============================================================================
# DESTROY-TIME PROVISIONERS (GUARANTEED CLEAN TEARDOWN)
# ============================================================================

# This resource ensures that K8s resources (like Ingress NEGs and Pods holding
# active Postgres connections) are gracefully deleted BEFORE Terraform attempts
# to destroy the GKE cluster, the VPC, or the Cloud SQL instance.
#
# If we don't do this, Terraform destroy will fail with "networkEndpointGroups in use"
# or "database is being accessed by other users".

resource "null_resource" "k8s_teardown" {
  # Triggers use ONLY stable variable values — NOT computed attributes like .id.
  # Using google_container_cluster.primary.id caused the null_resource to be
  # destroyed+recreated on every terraform apply (computed value drift), which
  # re-ran the destroy provisioner and deleted the K8s namespace unintentionally.
  # The destroy provisioner fires only when these stable values change (i.e., never
  # in normal operation — only on a genuine cluster rename or project migration).
  triggers = {
    cluster_name = var.gke_cluster_name
    project_id   = var.project_id
    region       = var.region
  }

  provisioner "local-exec" {
    when    = destroy
    command = <<EOT
      echo "Initiating pre-destroy Kubernetes teardown..."
      
      # 1. Authenticate to the cluster
      gcloud container clusters get-credentials ${self.triggers.cluster_name} --region ${self.triggers.region} --project ${self.triggers.project_id}
      
      # 2. Force delete the namespace to purge all Ingress rules (NEGs) and Pods (DB connections)
      kubectl delete namespace gdc-das-dev --ignore-not-found=true --timeout=120s
      
      # 3. Wait a moment for the cloud load balancers and DB connections to actually detach
      echo "Waiting 30 seconds for Cloud Load Balancers to release network endpoints..."
      sleep 30
      
      echo "Pre-destroy teardown complete."
    EOT
  }

  # Ensure this resource is created AFTER the cluster is up,
  # meaning it will be destroyed BEFORE the cluster goes down.
  depends_on = [
    google_container_cluster.primary,
    google_sql_database_instance.postgres
  ]
}
