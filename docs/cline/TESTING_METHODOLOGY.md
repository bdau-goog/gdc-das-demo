# Discrete Testing Methodology

This document outlines the methodology used to trigger and evaluate the 6
discrete event types against the `go-analyzer` v12.0 6-Detector Parallel
Classifier.

> **TL;DR:** Use the automated script.  See `cline/DAS_QUICKSTART.md` for
> copy-paste commands.  This document explains the why.

---

## Prerequisites

1. **MQTT Broker access** — either via GKE NodePort or port-forward:
   ```bash
   # Option A: NodePort (on cluster network)
   BROKER=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
   PORT=$(kubectl get svc mqtt-gateway -n gdc-das-dev -o jsonpath='{.spec.ports[0].nodePort}')

   # Option B: port-forward (any machine)
   kubectl port-forward -n gdc-das-dev svc/mqtt-gateway 31884:1883 &
   BROKER="localhost" && PORT=31884
   ```

2. **Database access** — the `check-postgres-events` job reads `hot_events`
   via the `cloud-sql-proxy` sidecar.  No manual psql or port-forwarding
   required.

---

## 0. Recommended: Run the Automated Script

The stress-test script handles DB clear, trigger sequencing, log checking, and
DB verification automatically:

```bash
# Single validation pass (~6 minutes):
bash system-tests/validate_6detector.sh

# Multi-pass stress test:
bash system-tests/validate_6detector.sh --passes 3

# Custom broker:
bash system-tests/validate_6detector.sh --broker $BROKER --port $PORT
```

The script logs the full MQTT JSON payload before each trigger and outputs a
coloured pass/fail summary with exit code.

---

## 1. Prepare the Environment

Clear the database before every test run to avoid false correlations:
```bash
echo "y" | bash scripts/clear-events.sh --events
```

For surgical cleanup during demos (without wiping everything):
```bash
bash scripts/clear-events.sh --status RESOLVED   # remove old resolved events
bash scripts/clear-events.sh --status ACTIVE     # remove stuck active events
bash scripts/clear-events.sh --older-than 30     # remove events > 30 min old
```

---

## 2. Trigger Events Discretely

**Critical timing rules** — the two event slots (`ActiveLeakEventID` and
`ActiveMicroseismicEventID`) enforce sequential ordering within each category.
Violating timing causes signals to merge into a single event.

### Deployed Resolution Timeouts (empirically confirmed)

| Event type | Silence timeout | Total lifetime (`--duration 1`) |
|---|---|---|
| All leak types | 15 s | **~75 s** |
| microseismic_local / regional | 3 s | **~4–8 s** |

> Note: The on-disk `go-analyzer/config.yaml` shows different values (45 s / 5 s / 10 s).
> The deployed ConfigMap has the shorter values above.  Check `Timeout Config:` in
> resolution log lines to verify the running cluster's actual values.

### Group A: Leak Events
*Expected: Instant classification, wellCount=1, SourceWell=CCS1.*
*Wait **80 s minimum** between each leak trigger.*

```bash
# Event 1: Surface Casing Leak (peakDepth < 50m)
python3 mqtt-gateway/trigger.py --broker $BROKER --port $PORT \
  --well-id CCS1 --type surface_casing_leak --intensity 1.5 --duration 1
# → MQTT: { "well_id": "CCS1", "anomaly_type": "surface_casing_leak", "intensity": 1.5, "duration_m": 1 }

# Event 2: Aquifer Breach (200m < peakDepth < 500m)
python3 mqtt-gateway/trigger.py --broker $BROKER --port $PORT \
  --well-id CCS1 --type aquifer_breach --intensity 1.5 --duration 1
# → MQTT: { "well_id": "CCS1", "anomaly_type": "aquifer_breach", "intensity": 1.5, "duration_m": 1 }

# Event 3: Packer Bypass (any depth, catch-all)
python3 mqtt-gateway/trigger.py --broker $BROKER --port $PORT \
  --well-id CCS1 --type packer_bypass --intensity 1.5 --duration 1
# → MQTT: { "well_id": "CCS1", "anomaly_type": "packer_bypass", "intensity": 1.5, "duration_m": 1 }
```

### Group B: Microseismic Events
*Expected: Multi-well classification. CATEGORY CROSSING from packer_bypass is NORMAL.*
*Wait **15 s minimum** between each seismic trigger (20 s after swarm).*

```bash
# Event 4: Microseismic Local (spherical wave, gradient≥4.0, stability≥0.90)
# Expected SourceWell: CCS1
python3 mqtt-gateway/trigger.py --broker $BROKER --port $PORT \
  --well-id CCS1 --type microseismic_local --intensity 1.5 --duration 1
# → MQTT: { "well_id": "CCS1", "anomaly_type": "microseismic_local", "intensity": 1.5, "duration_m": 1 }

# Event 5: Microseismic Regional (plane wave, gradient<4.0, stability≥0.85)
# Expected SourceWell: FIELD — trigger.py forces this regardless of --well-id
python3 mqtt-gateway/trigger.py --broker $BROKER --port $PORT \
  --type microseismic_regional --intensity 1.5 --duration 1
# → MQTT: { "well_id": "FIELD", "anomaly_type": "microseismic_regional", "intensity": 1.5, "duration_m": 1 }

# Event 6: Microseismic Swarm (spherical wave, gradient 3.0–4.0, stability<0.90)
# Expected SourceWell: CCS1
python3 mqtt-gateway/trigger.py --broker $BROKER --port $PORT \
  --well-id CCS1 --type microseismic_swarm --intensity 1.5 --duration 1
# → MQTT: { "well_id": "CCS1", "anomaly_type": "microseismic_swarm", "intensity": 1.5, "duration_m": 1 }
```

---

## 3. Evaluation

### Step A: Watch Analyzer Logs Live
```bash
kubectl logs -n gdc-das-dev deployment/go-analyzer -f \
  | grep -E "(EVT|RESOLV|UPDAT|✅|🐞|INITIAL|CATEGORY)"
```

**Expected log signatures:**

| Event | Key log lines |
|---|---|
| Leak (all 3) | `INITIAL WRITE: ...type=unknown, wells=1` → `UPDATING TYPE: unknown -> <leak_type>` → `✅ resolved ...Timeout Config: 15s` |
| microseismic_local | `UPDATING TYPE: unknown -> packer_bypass` → `CATEGORY CROSSING: packer_bypass -> microseismic_local` → `✅ resolved ...Timeout Config: 3s` |
| microseismic_regional | `UPDATING TYPE: unknown -> microseismic_regional` → `DEBUG CLASSIFY: ...Type=microseismic_regional NewClass=microseismic_regional` (repeated, no oscillation) → `✅ resolved ...Timeout Config: 3s` |

### Step B: Check Database State
```bash
kubectl delete job check-postgres-events -n gdc-das-dev --ignore-not-found=true
kubectl apply -f scripts/check-events.yaml
kubectl wait --for=condition=complete job/check-postgres-events -n gdc-das-dev --timeout=90s
kubectl logs -n gdc-das-dev -l job-name=check-postgres-events -c psql
```

**Expected output (clean run):**
```
 event_id       | event_type            | source_well_id | status
----------------+-----------------------+----------------+----------
 EVT-XXXXXXXXXX | surface_casing_leak   | CCS1           | RESOLVED
 EVT-XXXXXXXXXX | aquifer_breach        | CCS1           | RESOLVED
 EVT-XXXXXXXXXX | packer_bypass         | CCS1           | RESOLVED
 EVT-XXXXXXXXXX | microseismic_local    | CCS1           | RESOLVED
 EVT-XXXXXXXXXX | microseismic_regional | FIELD          | RESOLVED
(6 rows)
```

---

## 4. Timing Violation Consequences

If timing rules are not followed the system degrades gracefully (no crash,
no stuck events) but produces fewer events with potentially merged types:

| Violation | Consequence |
|---|---|
| Two leak types within 80 s | One event in DB, type = whichever depth signal dominated |
| Two seismic types within 15 s | One event in DB, type = whichever multi-well propagation won |
| Leak + seismic within 5 s | Seismic wins — CATEGORY CROSSING reclassifies the leak |
| `--intensity > 2.5` | Clamped by simulator server-side bounds (max 2.5) |
| `--duration 60` | Simulator runs 60 **minutes** — event stays ACTIVE the whole time |

---

## 5. Physics Scoring Telemetry (v12.0+)

To debug classification decisions in real-time, enable physics scoring logs:
1. Edit `go-analyzer/config.yaml`
2. Set `log_physics_scoring: true`
3. Re-deploy: `kubectl apply -k go-analyzer/k8s/overlays/dev`

Logs will output per-tick scoring:
```
```
