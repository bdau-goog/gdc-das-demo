# DAS System Verification Scripts (V14)

## Overview

This directory contains scripts to validate the edge-to-cloud DAS event detection, processing, and Postgres database persistence pipeline. All scripts route through the `gke/mqtt-relay` tunnel on GKE down to the GDC edge cluster.

## Active Scripts

### 1. `validate-event-types.sh` (Core System Validation)
This is the primary automated test script to validate the gdc/go-analyzer 5-detector parallel classification engine. It triggers all 5 physical event types across variable intensity levels to stress test physics extraction, state machine guards, and database persistence.

**Features:**
- Real-time Kubernetes log tailing for immediate feedback.
- Uses `scripts/check-events.yaml` to spin up a K8s Job that directly queries the Cloud SQL Postgres database, proving the events traversed the full edge-to-cloud path.
- Supports looping via `--passes N`.

**Usage:**
```bash
# Standard run (through the relay):
./system-tests/validate-event-types.sh --broker <TF_MQTT_RELAY_IP> --port 1883 --use-k8s-token

# Run 3 passes to stress-test the system:
./system-tests/validate-event-types.sh --broker <TF_MQTT_RELAY_IP> --port 1883 --use-k8s-token --passes 3
```

### 2. `validate-extended-narrative.sh` (RAG Dataset Generation)
A specialized 20-minute causal scenario generator. It fires 15 interrelated events sequentially (e.g., regional swarms leading to stress ramps, culminating in compound multi-well integrity failures).

**Purpose:**
Used strictly for populating the Postgres database with rich, causally-linked operational history before a demo, giving the Gemini RAG AI something complex to analyze during cross-event interrogation.

**Usage:**
```bash
./system-tests/validate-extended-narrative.sh --broker <TF_MQTT_RELAY_IP> --port 1883 --use-k8s-token
```

### 3. `validate-demo-rag-population.sh` (Quick Demo Setup)
A faster alternative to the extended narrative. It fires a sequence of 6 structurally significant events in rapid succession to populate the event table and trigger Gemini event assessments prior to a demo session, ensuring the dashboard is populated with recent data.

## Expected Results
See `EXPECTED_RESULTS.md` for the technical specifications of what each physical event type mathematically looks like when queried from the Postgres database.

## Troubleshooting

If events fail verification or do not appear in the database:

**1. Check gdc/mqtt-bridge logs (GDC):**
Did the trigger successfully pass from GKE down to GDC via the secure WebSocket tunnel?
```bash
kubectl logs -n gdc-das-dev deployment/gdc/mqtt-bridge --tail=100
```

**2. Check gdc/go-analyzer logs (GDC):**
Did the physics engine see the event and classify it?
```bash
kubectl logs -n gdc-das-dev deployment/gdc/go-analyzer --tail=100
```

**3. Check gdc/edge-uplink logs (GDC):**
Did the data reduction layer forward the state change to Cloud SQL over the VPN?
```bash
kubectl logs -n gdc-das-dev deployment/gdc/edge-uplink -c gdc/edge-uplink --tail=100