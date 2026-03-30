# GDC Distributed Acoustic Sensing (DAS) Demo

**Carbon Sequestration Monitoring at the Edge**

This repository contains the complete infrastructure-as-code, microservices, and AI-driven UI for a highly realistic, end-to-end demonstration of Google Distributed Cloud (GDC) Bare Metal and Google Kubernetes Engine (GKE) working together. 

The demo simulates a Carbon Capture and Storage (CCS) facility based on real-world geological parameters from the Illinois Basin-Decatur Project. It processes high-frequency (500Hz) synthetic Distributed Acoustic Sensing (DAS) strain data at the Edge, analyzes it locally for microseismic events and pressure leaks, and securely uplinks confirmed anomalies to Google Cloud for GenAI assessment and 3D visualization.

---

## 🏗️ Architecture Overview

The system is split across two environments to demonstrate the "Intelligent Edge, Resilient Cloud" pattern:

### 1. The Edge (GDC Bare Metal)
Runs locally at the simulated drill site. Handles the massive data volume of raw fiber-optic strain data, preventing cloud bandwidth saturation.
* **Go Simulator:** Generates realistic, physics-based acoustic wave propagation across 8 wells at 500Hz.
* **Go Analyzer:** Analyzes the raw strain data in real-time, detecting spatial anomalies and classifying them into 5 distinct event types (e.g., `microseismic_local`, `surface_casing_leak`).
* **Edge Uplink:** Securely pushes verified event metadata directly to Cloud SQL via a Cloud SQL Auth Proxy sidecar.
* **MQTT Gateway/Bridge:** Allows physical IoT devices (like an Arduino IMU wand) to trigger specific anomalies in the simulator.

### 2. The Cloud (GKE)
Provides persistent storage, advanced AI assessment, and global visibility.
* **Postgres (Cloud SQL):** The hot-store source of truth for all detected events.
* **DAS Web UI (`das-web-ui`):** The primary operator dashboard. Features a map view, live event feed, and a Gemini-powered "AI Field Advisor" chatbot grounded in regulatory documents and live database state.
* **3D Visualizer (`plotly-visualizer`):** Renders the subsurface wellbores and event propagation in a 3D Plotly iframe.
* **Event Trigger UI (`das-web-trigger`):** A web interface to inject specific anomalies into the Edge simulator on demand.
* **Gemini Assessor:** Runs asynchronously to summarize and assess the severity of new events.

---

## 🚀 Getting Started

Deploying this demo from scratch takes about **45–60 minutes** (mostly waiting for the GKE cluster to provision). The deployment is heavily automated via Terraform and shell scripts.

### Step 1: Read the Foundation
Before deploying, understand the physics and constraints of the system:
* 📖 [Master System Foundation](docs/cline/concepts/0_MASTER_SYSTEM_FOUNDATION.md) — The scientific axioms and architectural rules.
* 📖 [START_HERE.md](START_HERE.md) — The single source of truth for component status, ports, and operational commands.

### Step 2: Provision Infrastructure
You will need a fresh Google Cloud Project. Start by running the comprehensive runbook to set up Terraform, IAM, and networking:
* 🛠️ **[Runbook: Redeploy to a New Project](docs/runbooks/REDEPLOY_NEW_PROJECT.md)**
  * *This guide walks you through: Clearing stale state, granting IAM roles, bypassing Org Policies, running `terraform apply`, and injecting secrets safely.*

### Step 3: Deploy to GKE & GDC
Once Terraform completes, you build and deploy the application layer. (These steps are detailed at the bottom of the Redeploy Runbook).
1. `bash scripts/rebuild-gke.sh`
2. `bash scripts/rebuild-gdc.sh`

### Step 4: Access the UIs
Terraform dynamically generates an Nginx Basic Auth password and static IPs.
* **DAS Operations Portal:** `http://<your-ui-hostname>/`
* **Event Trigger UI:** `http://<your-trigger-hostname>/`

To get your UI password:
```bash
gcloud secrets versions access latest --secret=das-ui-password --project=<YOUR_PROJECT_ID>
```

---

## 🧪 Running the Demo

Once everything is online, you need to populate the system with events.

### Option A: Web Trigger
Visit the **Event Trigger UI** and inject a specific anomaly (e.g., `packer_bypass` on `CCS1`). Watch it appear in the Operations Portal ~5 seconds later.

### Option B: Automated Narrative Script
To generate a rich history of events for the AI chatbot to analyze, run the narrative script:
```bash
BROKER=$(kubectl get svc mqtt-relay -n gdc-das-dev -o jsonpath='{.status.loadBalancer.ingress[0].ip}')

bash system-tests/validate-extended-narrative.sh \
  --broker "$BROKER" --port 1883 --use-k8s-token --loops 2 --no-clear
```

### Option C: Physical IoT Device
Flash the provided Arduino sketch (`arduino/das_imu_trigger/das_imu_trigger.ino`) to an Arduino UNO WiFi R2 to trigger events via physical gestures (twisting, shaking) during live presentations.

---

## 🔐 Security & "Portable Hardening"

This repository uses a "Portable Hardening" approach. To make the demo easy to deploy in strictly sanctioned Org environments without custom DNS or complex VPNs:
* **No Unauthenticated Access:** UIs are exposed via Nginx Ingress but protected by auto-generated Basic Auth passwords.
* **No Raw TCP:** IoT MQTT traffic uses WebSockets (WSS) over port 443 with Terraform-generated TLS certificates.
* **No Checked-In Secrets:** All passwords, certs, and tokens are generated in the cloud, stored in GCP Secret Manager, and dynamically injected into K8s Secrets locally. **No secrets ever touch the git history.**

See [Securing External Connectivity](docs/cline/SECURING_EXTERNAL_CONNECTIVITY.md) for more details.
