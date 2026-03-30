# Verified Event Traces & Trigger Guide

**Version:** 1.2 (Feb 2026 Verification)
**Purpose:** Reference logs for a healthy system and instructions for developers to trigger events.

---

## Part 1: Event Lifecycle Traces

This section documents the expected behavior of the system across all components for the three primary event types. Use these logs to validate your own deployments.

### 1. Microseismic Event (Local Burst)
*A short, high-frequency event localized to a single well.*

**Trigger:**
```bash
python3 mqtt-gateway/trigger.py --type microseismic_local --well-id VW4
```

**MQTT Payload:**
```json
{
  "well_id": "VW4",
  "anomaly_type": "microseismic_local",
  "intensity": 1.5,
  "duration_m": 5  // Ignored for bursts
}
```

**System Trace:**
| Component | Log Entry | Time |
| :--- | :--- | :--- |
| **Gateway** | `📩 Received MQTT message: {'well_id': 'VW4', ...}` | T+0s |
| **Simulator** | `🎯 TRIGGERED: microseismic_local at VW4 (lifecycle: BURST)` | T+0s |
| **Analyzer** | `✅ Event EVT-1771701659 resolved (Silence: 3.4s, Active: 1.0s)` | T+4s |
| **Assessor** | `🧠 Assessment Generated for EVT-1771701659 in 12.07s` | T+16s |
| **Grafana** | `RESOLVED | microseismic_local | VW4 | Wells: 1` | T+20s |

---

### 2. Regional Event (Field-Wide)
*A far-field event that propagates across the entire well array.*

**Trigger:**
```bash
python3 mqtt-gateway/trigger.py --type microseismic_regional --well-id FIELD
```

*Note: Regional events implicitly use FIELD as the source.*

**MQTT Payload:**
```json
{
  "well_id": "FIELD",
  "anomaly_type": "microseismic_regional",
  "intensity": 1.5,
  "duration_m": 5
}
```

**System Trace:**
| Component | Log Entry | Time |
| :--- | :--- | :--- |
| **Gateway** | `📩 Received MQTT message: {'well_id': 'FIELD', ...}` | T+0s |
| **Simulator** | `🎯 TRIGGERED: microseismic_regional at FIELD` | T+0s |
| **Analyzer** | `✅ Event EVT-1771701539 resolved (Silence: 3.6s, Active: 1.9s)` | T+5s |
| **Assessor** | `🧠 Assessment Generated for EVT-1771701539 in 11.03s` | T+16s |
| **Grafana** | `RESOLVED | microseismic_regional | FIELD | Wells: 12` | T+20s |

*Note: The "Wells: 12" in Grafana confirms the physics engine correctly propagated the wave to all wells.*

---

### 3. Pressure Leak (Wellhead)
*A continuous fluid leak at surface/wellhead depth. CRITICAL severity.*

**Trigger:**
```bash
python3 mqtt-gateway/trigger.py --type surface_casing_leak --well-id CCS1 --duration 10
```

**MQTT Payload:**
```json
{
  "well_id": "CCS1",
  "anomaly_type": "surface_casing_leak",
  "intensity": 1.5,
  "duration_m": 10
}
```

**System Trace:**
| Component | Log Entry | Time |
| :--- | :--- | :--- |
| **Gateway** | `📩 Received MQTT message: {'well_id': 'CCS1', ...}` | T+0s |
| **Simulator** | `🎯 TRIGGERED: surface_casing_leak at CCS1 (lifecycle: SUSTAINED)` | T+0s |
| **Analyzer** | `✅ Event EVT-1771694887 resolved (Silence: 3.7s, Active: 59.9s)` | T+64s |
| **Assessor** | `🧠 Assessment Generated for EVT-1771694887` (Final Report) | T+80s |

*Note: The multiple Assessor logs confirm the AI is monitoring the leak in real-time before resolution.*

---

## Part 2: Payload Reference Cheat Sheet

Use these JSON payloads when building custom sensors or integrations. Publish to `demo/trigger`.

### Microseismic Events
**1. Local Burst**
```json
{
  "well_id": "VW4",
  "anomaly_type": "microseismic_local",
  "intensity": 1.5
}
```

**2. Regional Event**
```json
{
  "well_id": "FIELD",
  "anomaly_type": "microseismic_regional",
  "intensity": 1.5
}
```

### Pressure Leaks (Sustained)
*Requires `duration_m` (minutes). `intensity` represents leak rate (max 5.0).*

**3. Surface Casing Leak (0m)**
```json
{
  "well_id": "CCS1",
  "anomaly_type": "surface_casing_leak",
  "intensity": 2.5,
  "duration_m": 10
}
```

**4. Aquifer Breach (~300m)**
```json
{
  "well_id": "CCS1",
  "anomaly_type": "aquifer_breach",
  "intensity": 2.5,
  "duration_m": 10
}
```

**5. Packer Bypass (~2150m)**
```json
{
  "well_id": "CCS1",
  "anomaly_type": "packer_bypass",
  "intensity": 2.5,
  "duration_m": 10
}
```

---

## Part 3: Developer Access Guide

### Path A: Internal / Local Dev (No Auth)
*Use this method if you have `kubectl` access to the GDC cluster.*

1.  **Port-Forward the Gateway:**
    ```bash
    kubectl port-forward -n gdc-das-dev service/mqtt-gateway 31884:1883
    ```

2.  **Run Trigger Script:**
    ```bash
    # Ensure you are in the project root
    python3 mqtt-gateway/trigger.py --type microseismic_local
    ```

### Path B: External / User Demo (Auth Required)
*Use this method to trigger events from the internet (Cloud Relay).*

1.  **Get the Password:**
    Retrieve the `relay-user` password from the Edge cluster secret:
    ```bash
    kubectl get secret mqtt-relay-creds -n gdc-das-dev -o jsonpath="{.data.password}" | base64 -d
    ```

2.  **Send Trigger (Mosquitto):**
    Use the public LoadBalancer IP (`<TF_MQTT_RELAY_IP>`).
    ```bash
    mosquitto_pub -h <TF_MQTT_RELAY_IP> -p 1883 \
      -u relay-user -P "YOUR_PASSWORD_HERE" \
      -t demo/trigger \
      -m '{"well_id": "CCS1", "anomaly_type": "packer_bypass", "intensity": 2.5, "duration_m": 10, "token": "<YOUR_TOKEN>"}'
    ```
