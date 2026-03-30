# MQTT Trigger Service - User Guide

**Component:** `mqtt-gateway`
**Script:** `mqtt-gateway/trigger.py`

The MQTT Gateway allows you to inject simulated events into the DAS system manually or programmatically. 

In the V14 architecture, port-forwarding to the isolated GDC cluster is deprecated. Instead, we route triggers through the public `mqtt-relay` on GKE, which securely bridges them down to the `mqtt-gateway` on GDC.

---

## 🚀 Quick Start

Use the system validation wrapper script to automatically handle the relay routing and K8s secret extraction:

```bash
bash system-tests/validate_5detector.sh \
  --broker <TF_MQTT_RELAY_IP> \
  --port 1883 \
  --use-k8s-token
```

To run the raw python trigger script against the cloud relay:
```bash
python3 mqtt-gateway/trigger.py \
  --broker <TF_MQTT_RELAY_IP> --port 1883 \
  --type microseismic_local \
  --well-id VW4 \
  --token "$(kubectl get secret das-security-token -n gdc-das-dev -o jsonpath='{.data.MQTT_TRIGGER_TOKEN}' | base64 -d)"
```

---

## 🛠️ CLI Options (trigger.py)

### Physics & Well Restrictions
As defined in the `.clinerules/01_architecture.md` and enforced by the system:
1. **Regional Events:** `--type microseismic_regional` MUST use `--well-id FIELD`. They simulate far-field plane waves.
2. **Local Events:** `--type microseismic_local` MUST specify a distinct well (e.g. `VW4`, `CCS1`). You cannot use `FIELD`.
3. **Leaks:** All three leak types (`surface_casing_leak`, `aquifer_breach`, `packer_bypass`) MUST occur on an injection well (`CCS1`, `CCS2`, `CCS5`). Monitoring wells (`VW1` etc.) are passive instruments and cannot leak.

| Argument | Default | Description |
| :--- | :--- | :--- |
| `--well-id` | `CCS1` | Target well ID. Valid: `CCS1`, `CCS2`, `CCS5` (Injection), `VW1`, `VW2`, `VW4`, `VW5`, `GM1` (Monitoring), or `FIELD` (regional only). |
| `--type` | `surface_casing_leak` | Event Type: `surface_casing_leak`, `aquifer_breach`, `packer_bypass`, `microseismic_local`, `microseismic_regional` |
| `--intensity` | `1.5` | Magnitude (Seismic: max 2.5) or Leak Rate (Pressure: max 5.0) |
| `--duration` | `5` | Duration in **minutes** (Leaks only). Ignored for seismic bursts. |
| `--broker` | `<TF_MQTT_RELAY_IP>` | MQTT Broker Host (GKE Relay) |
| `--port` | `1883` | MQTT Broker Port |
| `--token` | `None` | Required security token for the GDC bridge. Can also be set via `MQTT_TOKEN` env var. |

---

## 📋 Examples & Payloads

### 1. Local Microseismic Event
Simulates a short burst event near a specific well (spherical wave propagation).

**Command:**
```bash
python3 mqtt-gateway/trigger.py \
  --broker <TF_MQTT_RELAY_IP> \
  --token <YOUR_TOKEN> \
  --well-id VW4 \
  --type microseismic_local \
  --intensity 1.2
```

**Payload (JSON):**
```json
{
  "well_id": "VW4",
  "anomaly_type": "microseismic_local",
  "intensity": 1.2,
  "duration_m": 5  // Ignored by simulator for burst events
}
```

**Expected Result:**
- **DAS Simulator:** Generates a short (~1s) strain burst on channel corresponding to random depth.
- **Go Analyzer:** Detects event, classifies as `microseismic_local`.
- **Dashboard:** Shows "Local Event" status.

---

### 2. Regional Microseismic Event (Random Epicenter)
Simulates a far-field event originating from a random coordinate in the field (spherical/plane wave propagation).

**Command:**
```bash
python3 mqtt-gateway/trigger.py \
  --broker <TF_MQTT_RELAY_IP> \
  --token <YOUR_TOKEN> \
  --well-id FIELD \
  --type microseismic_regional \
  --intensity 1.2
```

**Payload (JSON):**
```json
{
  "well_id": "FIELD",
  "anomaly_type": "microseismic_regional",
  "intensity": 1.2,
  "duration_m": 5
}
```

**Expected Result:**
- **DAS Simulator:** Generates a random 3D epicenter. Calculates propagation delays to all wells based on distance.
- **Go Analyzer:** Detects signals arriving at different times. Correlates them into a single event. Classifies as `microseismic_regional`.
- **Dashboard:** "Wavefront Propagation" panel shows arrival times and intensities for each well.

---

### 3. Aquifer Breach (Mid-Bore / Aquifer)
Simulates a sustained fluid leak at a specific depth (~300m).

**Command:**
```bash
python3 mqtt-gateway/trigger.py \
  --broker <TF_MQTT_RELAY_IP> \
  --token <YOUR_TOKEN> \
  --well-id CCS2 \
  --type aquifer_breach \
  --intensity 2.5 \
  --duration 10
```

**Payload (JSON):**
```json
{
  "well_id": "CCS2",
  "anomaly_type": "aquifer_breach",
  "intensity": 2.5,
  "duration_m": 10
}
```

**Expected Result:**
- **DAS Simulator:** Generates continuous noise at ~300m depth on `CCS2` for 10 minutes.
- **Go Analyzer:** Detects sustained event. Classifies as `aquifer_breach`.
- **Dashboard:** Shows active leak alert.

---

### 4. Packer Bypass (Deep / Packer)
Simulates a leak at the injection packer depth (~2150m).

**Command:**
```bash
python3 mqtt-gateway/trigger.py \
  --broker <TF_MQTT_RELAY_IP> \
  --token <YOUR_TOKEN> \
  --well-id CCS5 \
  --type packer_bypass \
  --intensity 2.0
```

**Payload (JSON):**
```json
{
  "well_id": "CCS5",
  "anomaly_type": "packer_bypass",
  "intensity": 2.0,
  "duration_m": 5
}
```

---

## 🔌 Direct MQTT Injection

If you are building a custom integration, you can publish directly to the GKE relay without the Python script. **You must include the secure token in your JSON payload**, otherwise the `mqtt-bridge` will drop the message before it reaches GDC.

*   **Topic:** `demo/trigger`
*   **Format:** JSON
*   **Required Fields:** `well_id`, `anomaly_type`, `token`

```bash
# Example using mosquitto_pub
mosquitto_pub -h <TF_MQTT_RELAY_IP> -p 1883 -t "demo/trigger" \
  -m '{"well_id": "CCS1", "anomaly_type": "packer_bypass", "intensity": 5.0, "token": "your-secure-token"}'
```
