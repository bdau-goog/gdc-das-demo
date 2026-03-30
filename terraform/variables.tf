variable "demo_ui_username" {
  description = "The username for the Basic Auth login to the demo UIs"
  type        = string
  default     = "demo-admin"
}

variable "project_id" {
  description = "The GCP Project ID where resources will be created."
  type        = string
}

variable "region" {
  description = "The primary region for resources (Cloud SQL, Artifact Registry, GKE)."
  type        = string
  default     = "us-central1"
}

variable "rag_region" {
  description = "The region for the Vertex AI RAG Corpus (Google often restricts this in us-central1)."
  type        = string
  default     = "us-west1"
}

variable "gke_cluster_name" {
  description = "The name of the GKE cluster."
  type        = string
  default     = "das-gke"
}

variable "gdc_keys_dir" {
  description = "The local directory where Service Account JSON keys will be saved."
  type        = string
  default     = "~/gdc-keys"
}

variable "das_web_ui_hostname" {
  description = "DNS hostname for the das-web-ui portal. Point an A record at ui_ingress_ip."
  type        = string
  default     = "das-ops.bdau.io"
}

variable "das_web_trigger_hostname" {
  description = "DNS hostname for the das-web-trigger event injection UI. Point an A record at ui_ingress_ip."
  type        = string
  default     = "das-ui.bdau.io"
}
