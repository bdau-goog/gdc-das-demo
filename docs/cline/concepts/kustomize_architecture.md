# Kustomize & Deployment Architecture

This project uses **Kustomize** to manage Kubernetes manifests across different deployment contexts (Cloud vs. Edge) while maintaining a single "Dev" environment logic.

## 1. Directory Structure

```
service-name/
├── k8s/
│   ├── base/                   # The "Blueprint"
│   │   ├── deployment.yaml     # Common deployment logic
│   │   ├── service.yaml        # Common network ports
│   │   ├── config.yaml         # Default configuration
│   │   └── kustomization.yaml  # Base Kustomize file
│   └── overlays/               # Context-Specific Adaptations
│       ├── dev/                # GKE (Cloud) Context
│       │   ├── kustomization.yaml
│       │   └── config.yaml     # Cloud-specific config overrides
│       └── gdc-connected/      # GDC (Edge) Context
│           ├── kustomization.yaml
│           └── config.yaml     # Edge-specific config (e.g., external IPs)
```

## 2. Base vs. Overlays

### **Base (`k8s/base`)**
*   Contains the core definitions that are shared 90% of the time.
*   Defines the application structure, volume mounts, and secret references.
*   **Key Principle:** The base is "environment agnostic" but assumes a standard Kubernetes capability.

### **Dev Overlay (`k8s/overlays/dev`) - For GKE**
*   **Target:** Google Kubernetes Engine (Cloud).
*   **Role:** Runs the "Cloud" side of the DAS application (Grafana, Gemini Assessor).
*   **Features:**
    *   Uses standard storage classes.
    *   Relies on internal DNS for service discovery (e.g., `gemini-assessor:50051`).
    *   Often uses `:latest` image tags for rapid iteration.

### **GDC Connected Overlay (`k8s/overlays/gdc-connected`) - For GDC**
*   **Target:** Google Distributed Cloud (Edge).
*   **Role:** Runs the "Edge" hot-path (Analyzer, Simulator, RabbitMQ).
*   **Features:**
    *   **Storage:** Explicitly requests `robin-immediate` storage class (critical for GDC).
    *   **Networking:** Configures explicit **External IPs** to reach Cloud services (e.g., `go-analyzer` connects to `34.66.158.175` instead of internal DNS).
    *   **Auth:** Ensures explicit `imagePullSecrets` (`gcr-json-key`) are present.
    *   **Config:** Disables Cloud-specific features like BigQuery writes if they aren't supported or needed on Edge.

## 3. How Scripts Integrate

The deployment scripts are simple wrappers around `kubectl apply -k`.

*   **`deploy-rabbitmq-operator-gdc-connected.sh`**:
    *   Runs: `kubectl apply -k gdc/rabbitmq-op/k8s/overlays/gdc-connected`
    *   Effect: Applies the `base` RabbitMQ definition + the `gdc-connected` patches (StorageClass=robin, Namespace=gdc-das-dev).

*   **Manual Deployment**:
    *   To deploy to GKE: `kubectl apply -k go-analyzer/k8s/overlays/dev`
    *   To deploy to GDC: `kubectl apply -k go-analyzer/k8s/overlays/gdc-connected`

## 4. Summary

We have one logical environment ("Dev"), but we have two **Infrastructure Contexts**:
1.  **Cloud (GKE)**: Where we view data and run AI.
2.  **Edge (GDC)**: Where we ingest data and detect events.

Kustomize allows us to use the **same code** and **same base manifests** for both, applying only the necessary infrastructure patches (IPs, Storage, Secrets) at the last mile.
