# ============================================================================
# KUBERNETES ENGINE (GKE Autopilot)
# ============================================================================

resource "google_container_cluster" "primary" {
  name     = var.gke_cluster_name
  project  = var.project_id
  location = var.region

  # Enable GKE Autopilot (fully managed, secure-by-default, pay-per-pod)
  enable_autopilot = true

  network    = google_compute_network.vpc_network.name
  subnetwork = google_compute_subnetwork.vpc_subnetwork.name

  # VPC-native clustering (required for Autopilot)
  ip_allocation_policy {
    cluster_secondary_range_name  = "pod-ranges"
    services_secondary_range_name = "service-ranges"
  }

  # Explicitly force Private Nodes to comply with Org Policy
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = "172.16.0.0/28"
  }

  # Allow external kubectl access to the control plane (protected by IAM)
  # Without this, all external IPs are blocked and kubectl times out.
  master_authorized_networks_config {
    cidr_blocks {
      cidr_block   = "0.0.0.0/0"
      display_name = "Allow-all-external"
    }
  }

  # Autopilot allows passing a minimal node_config to set Secure Boot for all auto-provisioned nodes
  node_config {
    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }

  deletion_protection = false
  depends_on          = [google_project_service.apis]

  # GKE Autopilot auto-provisions and manages node pools, node_config attributes
  # (gvnic, reservation_affinity, kubelet_config, etc.) and node versions.
  # Without this block, Terraform detects drift between the minimal node_config
  # in this file and the live Autopilot-managed configuration, triggering a
  # spurious ForceNew replacement on every subsequent plan.
  lifecycle {
    ignore_changes = [
      node_config,
      node_pool,
      node_version,
      initial_node_count,
    ]
  }
}
