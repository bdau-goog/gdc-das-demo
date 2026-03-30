# ============================================================================
# VPC NETWORK
# ============================================================================

resource "google_compute_network" "vpc_network" {
  name                    = "das-vpc"
  project                 = var.project_id
  auto_create_subnetworks = false
  depends_on              = [google_project_service.apis]
}

resource "google_compute_subnetwork" "vpc_subnetwork" {
  name          = "das-subnet"
  project       = var.project_id
  region        = var.region
  network       = google_compute_network.vpc_network.id
  ip_cidr_range = "10.0.0.0/16"

  # Required for Private GKE clusters
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "pod-ranges"
    ip_cidr_range = "10.1.0.0/16"
  }

  secondary_ip_range {
    range_name    = "service-ranges"
    ip_cidr_range = "10.2.0.0/20"
  }
}

# ============================================================================
# STATIC IP ADDRESSES FOR EXTERNAL SERVICES
# ============================================================================

resource "google_compute_address" "mqtt_relay_ip" {
  name   = "mqtt-relay-static-ip"
  project = var.project_id
  region = var.region
}

# NOTE: das_web_trigger_ip removed — das-web-trigger now routes through the shared
# Nginx Ingress Controller (ui_ingress_ip) as a ClusterIP service.
# Run 'terraform apply' to release the reserved regional IP and stop billing.

resource "google_compute_address" "ui_ingress_ip" {
  name   = "ui-ingress-static-ip"
  project = var.project_id
  region = var.region
}

# ============================================================================
# CLOUD NAT (Allows private GKE nodes to pull external images/updates)
# ============================================================================
resource "google_compute_router" "router" {
  name    = "das-router"
  project = var.project_id
  region  = var.region
  network = google_compute_network.vpc_network.id
}

resource "google_compute_router_nat" "nat" {
  name                               = "das-nat"
  project                            = var.project_id
  region                             = var.region
  router                             = google_compute_router.router.name
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

# ============================================================================
# PRIVATE SERVICE ACCESS (PSA) — REMOVED (sanctioned org constraint)
# ============================================================================
# compute.restrictVpcPeering is enforced at the folder level in this org and
# cannot be overridden at the project level. PSA requires this peering.
# Resolution: Cloud SQL uses public IP for all connections (GKE + GDC).
# Security posture is maintained: all access still routes through the Cloud SQL
# Auth Proxy with TLS and IAM authentication — only the network path differs.
# This is identical to the GDC edge-uplink path which has always used public IP.
