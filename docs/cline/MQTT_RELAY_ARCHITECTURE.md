# MQTT Relay / Bridge / Gateway — Architecture & Operations Guide

**Version:** V14 (2026-03-03)  
**Status:** ✅ DEPLOYED & VALIDATED  
**Audience:** Engineers operating the GDC/GKE split demo environment

---

## 1. Problem Statement

In the V14 GDC/GKE split topology, the MQTT gateway (`mqtt-gateway`) that receives event triggers lives on **GDC Bare Metal** — a private cluster with no inbound public IP. Engineers and automated test scripts run on **GKE** or a **Mac** that has no direct IP route into GDC's internal cluster network.

The original workaround — `kubectl port-forward -n gdc-das-dev svc/mqtt-gateway 31884:1883` — is unreliable in practice:
- The K8s API-server proxy drops connections under load
- GDC VPN fluctuations cause silent timeouts mid-test
- The port-forward must be restarted manually between script runs, breaking automated validation

The **mqtt-relay/bridge** pattern solves this with a permanent, self-healing outbound tunnel from GDC to a stable GKE public IP.

---

## 2. Architecture

```
┌─────────────────────────────────────────────────────────────────────┐
│  Mac / GKE (test origin)                                            │
│                                                                     │
│  validate_5detector.sh                                              │
│  └─ trigger.py --broker <TF_MQTT_RELAY_IP> --port 1883 --token <token>    │
│                  │                                                  │
│                  │  publish to demo/trigger (plain MQTT TCP 1883)  │
│                  ▼                                                  │
│  ┌──────────────────────────────────────────────────────────────┐  │
│  │  mqtt-relay  (GKE, namespace: gdc-das-dev)                   │  │
│  │  eclipse-mosquitto:2.0                                        │  │
│  │  LoadBalancer IP: <TF_MQTT_RELAY_IP>                                 │  │
│  │  • Port 1883 — plain MQTT TCP (for trigger publishers)       │  │
│  │  • Port 9001 — WebSocket MQTT (for bridge subscriber)        │  │
│  │  • allow_anonymous true (transit broker; security at bridge) │  │
│  └────────────────────────┬─────────────────────────────────────┘  │
└───────────────────────────┼─────────────────────────────────────────┘
                            │  WebSocket MQTT subscribe (outbound from GDC)
                            │  relay-user / <password from mqtt-relay-creds>
                            │
┌───────────────────────────┼─────────────────────────────────────────┐
│  GDC Bare Metal           ▼                                         │
│                                                                     │
│  ┌──────────────────────────────────────────────────────────────┐  │
│  │  mqtt-bridge  (GDC, namespace: gdc-das-dev)                  │  │
│  │  bridge.py                                                    │  │
│  │                                                               │  │
│  │  1. Subscribes to demo/trigger on relay via WS port 9001     │  │
│  │  2. Validates payload['token'] == EXPECTED_TOKEN             │  │
│  │     → Drops message if token missing or wrong               │  │
│  │     → Strips token before forwarding if valid               │  │
│  │  3. Publishes cleaned payload to mqtt-gateway:1883           │  │
│  └────────────────────────┬─────────────────────────────────────┘  │
│                           │  plain MQTT publish (cluster-internal)  │
│                           ▼                                         │
│  ┌──────────────────────────────────────────────────────────────┐  │
│  │  mqtt-gateway  (GDC, namespace: gdc-das-dev)                 │  │
│  │  • Container 1: eclipse-mosquitto:2.0 (port 1883)            │  │
│  │    allow_anonymous true (internal only)                      │  │
│  │  • Container 2: gateway.py                                   │  │
│  │    Subscribes to demo/trigger on localhost:1883              │  │
│  │    HTTP POSTs payload to go-simulator:5000/trigger           │  │
│  └────────────────────────┬─────────────────────────────────────┘  │
│                           │  HTTP POST /trigger                     │
│                           ▼                                         │
│  ┌──────────────────────────────────────────────────────────────┐  │
│  │  go-simulator  (GDC)                                         │  │
│  │  Generates DAS strain data for the event type                │  │
│  └──────────────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────────────┘
```

**Key design principle:** The mqtt-bridge makes an **outbound** WebSocket connection from GDC to GKE. GDC never needs inbound connectivity. The tunnel is persistent (`loop_forever()`) and reconnects automatically.

---

## 3. Security Model

### Layer 1 — Transport (mqtt-relay Mosquitto)
The relay uses `allow_anonymous true`. This is intentional: the relay is a **transit broker**, not a security gate. Any machine that can reach `<TF_MQTT_RELAY_IP>:1883` can publish a message. The relay does not validate credentials or payloads.

### Layer 2 — Application (mqtt-bridge token validation)
`bridge.py` is the security gate. Before forwarding any message to GDC, it:

1. Parses the JSON payload
2. Checks `payload['token']` against `EXPECTED_TOKEN` (from `das-security-token` K8s secret)
3. **Drops** the message silently if token is missing or incorrect
4. **Strips** the `token` field from the payload before publishing to `mqtt-gateway`

`gateway.py` (the final consumer on GDC) never sees or validates the token — it receives a clean payload with only the fields it expects (`well_id`, `anomaly_type`, `intensity`, `duration_m`).

### Why not enforce at the relay?
Standard Mosquitto cannot inspect message payloads — authentication is MQTT CONNECT-level only. To gate on payload content, a custom application layer is required. `bridge.py` already IS that custom application layer (it sits between cloud and edge), making it the correct and minimal place to implement this check.

### Non-JSON payloads
`bridge.py` drops all non-JSON messages unconditionally (cannot validate token → cannot forward safely). This is logged as a warning.

---

## 4. Component Inventory

| Component | Location | Type | Image |
|---|---|---|---|
| `mqtt-relay` | GKE | Deployment + LoadBalancer Service | `eclipse-mosquitto:2.0` |
| `mqtt-bridge` | GDC | Deployment | `us-central1-docker.pkg.dev/ceraweek-03363036-project-3/gdc-das/mqtt-bridge:latest` |
| `mqtt-gateway` | GDC | Deployment (2-container pod) | `eclipse-mosquitto:2.0` + `python:3.9-slim` |

---

## 5. K8s Manifests

### mqtt-relay (GKE)
```
mqtt-relay/k8s/
├── base/
│   ├── deployment.yaml     — eclipse-mosquitto:2.0 pod
│   ├── service.yaml        — LoadBalancer, loadBalancerIP: <TF_MQTT_RELAY_IP>
│   │                         port 1883 (MQTT TCP) + 9001 (WebSocket)
│   ├── mosquitto.conf      — allow_anonymous true, password_file for bridge auth
│   └── kustomization.yaml
└── overlays/dev/
    └── kustomization.yaml  — namespace: gdc-das-dev
```

**Deploy:**
```bash
kubectl apply -k mqtt-relay/k8s/overlays/dev
```

### mqtt-bridge (GDC)
```
mqtt-bridge/k8s/
├── base/
│   ├── deployment.yaml     — bridge container with all env vars
│   └── kustomization.yaml  — image: mqtt-bridge:latest
└── overlays/gdc-connected/
    └── kustomization.yaml  — namespace: gdc-das-dev
```

**Deploy:**
```bash
kubectl apply -k mqtt-bridge/k8s/overlays/gdc-connected
```

---

## 6. Required Secrets

### On GKE (for mqtt-relay deployment)
| Secret | Purpose | Key(s) |
|---|---|---|
| `mqtt-relay-auth` | Mosquitto passwd file for `relay-user` (bridge subscriber auth) | `passwd` |

### On GDC (for mqtt-bridge deployment)
| Secret | Purpose | Key(s) |
|---|---|---|
| `mqtt-relay-creds` | Bridge's credentials to authenticate to relay | `username`, `password` |
| `rabbitmq-credentials` | Bridge's credentials to publish to mqtt-gateway local broker | `username`, `password` |
| `das-security-token` | Security token validated in payload by bridge | `token` |

**Verify secrets exist on GDC:**
```bash
kubectl get secret mqtt-relay-creds das-security-token rabbitmq-credentials -n gdc-das-dev
```

---

## 7. Environment Variables (mqtt-bridge)

| Variable | Source | Description |
|---|---|---|
| `CLOUD_BROKER_HOST` | Hardcoded `<TF_MQTT_RELAY_IP>` | mqtt-relay IP |
| `CLOUD_BROKER_PORT` | Hardcoded `9001` | WebSocket port on relay |
| `RELAY_USER` | `mqtt-relay-creds` secret | Username for relay subscriber auth |
| `RELAY_PASS` | `mqtt-relay-creds` secret | Password for relay subscriber auth |
| `LOCAL_BROKER_HOST` | Hardcoded `mqtt-gateway` | K8s service DNS of local Mosquitto |
| `LOCAL_BROKER_PORT` | Hardcoded `1883` | Local Mosquitto port |
| `LOCAL_USER` | `rabbitmq-credentials` secret | Ignored (gateway allows anonymous) |
| `LOCAL_PASS` | `rabbitmq-credentials` secret | Ignored (gateway allows anonymous) |
| `EXPECTED_TOKEN` | `das-security-token` secret | Token that must appear in payload |

---

## 8. Deployment & Build

### mqtt-relay (GKE — no custom image needed)
```bash
# Deploy directly — uses stock eclipse-mosquitto:2.0
kubectl apply -k mqtt-relay/k8s/overlays/dev

# Verify
kubectl get svc mqtt-relay -n gdc-das-dev
# Expected: EXTERNAL-IP = <TF_MQTT_RELAY_IP>
```

### mqtt-bridge (GDC — custom image, build on das-gke context)
```bash
# Build and push
docker --context das-gke build \
  -t us-central1-docker.pkg.dev/ceraweek-03363036-project-3/gdc-das/mqtt-bridge:latest \
  ./mqtt-bridge

docker --context das-gke push \
  us-central1-docker.pkg.dev/ceraweek-03363036-project-3/gdc-das/mqtt-bridge:latest

# Deploy on GDC
kubectl apply -k mqtt-bridge/k8s/overlays/gdc-connected
kubectl rollout restart deployment/mqtt-bridge -n gdc-das-dev
```

**Note:** `mqtt-bridge/requirements.txt` requires `paho-mqtt>=2.0.0`. The `CallbackAPIVersion.VERSION2` API is not available in paho-mqtt 1.x. Any image built with older paho-mqtt will crash on startup.

---

## 9. Healthy Startup Logs

### mqtt-bridge — expected output
```
🌉 Starting MQTT Bridge Agent...
🔐 Token validation ENABLED (token configured)   ← EXPECTED_TOKEN mounted from secret
⚠️ SSL/TLS Disabled for Cloud Connection (Plain WebSockets)
🏠 Connected to Local Broker                      ← mqtt-gateway:1883 connected
☁️ Connected to Cloud Broker                      ← relay WS tunnel established
📡 Subscribed to demo/trigger                     ← bridge is armed and ready
```

**If you see `Token validation DISABLED`:** The `das-security-token` secret key is not named `token`. Check with:
```bash
kubectl get secret das-security-token -n gdc-das-dev -o jsonpath='{.data}' \
  | python3 -c "import sys,json; print(list(json.load(sys.stdin).keys()))"
```
Then update `key:` in `mqtt-bridge/k8s/base/deployment.yaml` to match.

---

## 10. Triggering Events via the Relay Path

### Standard Invocation (validate_5detector.sh)

```bash
bash system-tests/validate_5detector.sh \
  --broker <TF_MQTT_RELAY_IP> \
  --port 1883 \
  --use-k8s-token
```

**What `--use-k8s-token` does:**
1. Extracts the `das-security-token` from K8s (`kubectl get secret ... | base64 -d`)
2. Passes it to every `trigger.py` invocation via `--token <value>`
3. `trigger.py` adds it to the JSON payload as `{"token": "...", "well_id": "...", ...}`
4. The bridge validates and strips it before local delivery

### Manual trigger.py

```bash
# Option A: pass token explicitly
python3 mqtt-gateway/trigger.py \
  --broker <TF_MQTT_RELAY_IP> \
  --port 1883 \
  --type microseismic_local \
  --well-id CCS1 \
  --token <your-token-value>

# Option B: set MQTT_TOKEN env var (trigger.py reads it automatically)
export MQTT_TOKEN=$(kubectl get secret das-security-token -n gdc-das-dev \
  -o jsonpath='{.data.token}' | base64 -d)

python3 mqtt-gateway/trigger.py \
  --broker <TF_MQTT_RELAY_IP> \
  --port 1883 \
  --type packer_bypass \
  --well-id CCS1

# Option C: write token to token.txt (trigger.py file fallback)
kubectl get secret das-security-token -n gdc-das-dev \
  -o jsonpath='{.data.token}' | base64 -d > token.txt

python3 mqtt-gateway/trigger.py \
  --broker <TF_MQTT_RELAY_IP> \
  --port 1883 \
  --type aquifer_breach \
  --well-id CCS1
```

### Token Resolution Priority in trigger.py
1. `--token <value>` CLI argument (highest priority)
2. `MQTT_TOKEN` environment variable
3. Filesystem: `token.txt` → `/secrets/token` → `~/gdc-keys/das-security-token.txt`

---

## 11. Message Flow — Step by Step

When `trigger.py` fires a `packer_bypass` event:

```
1. trigger.py publishes to <TF_MQTT_RELAY_IP>:1883, topic: demo/trigger
   Payload: {"well_id":"CCS1","anomaly_type":"packer_bypass","intensity":1.5,"duration_m":1,"token":"<token>"}

2. mqtt-relay (GKE Mosquitto) receives and routes to all subscribers on demo/trigger
   (No payload inspection — pure routing)

3. mqtt-bridge (GDC) receives via persistent WebSocket subscription
   → Parses JSON
   → Validates payload['token'] == EXPECTED_TOKEN  ✓
   → Strips token field
   → Publishes to mqtt-gateway:1883, topic: demo/trigger
   Payload: {"well_id":"CCS1","anomaly_type":"packer_bypass","intensity":1.5,"duration_m":1}

4. mqtt-gateway Mosquitto (GDC) routes to gateway.py subscriber

5. gateway.py receives clean payload
   → HTTP POST to go-simulator:5000/trigger

6. go-simulator generates DAS strain data for packer_bypass physics

7. RabbitMQ → go-analyzer → classification → edge-uplink → Cloud SQL → Grafana
```

**Bridge log output for a valid trigger:**
```
📩 Received from Cloud: demo/trigger
✅ Token validated and stripped
🚀 Forwarded to Local: demo/trigger
```

**Bridge log output for an invalid/missing token:**
```
📩 Received from Cloud: demo/trigger
🚫 Dropped message: invalid or missing security token
```

---

## 12. Troubleshooting

| Symptom | Check | Fix |
|---|---|---|
| Bridge crashes on startup with `AttributeError: no attribute 'CallbackAPIVersion'` | `paho-mqtt` version in running image | Rebuild image — `requirements.txt` must have `paho-mqtt>=2.0.0` |
| Bridge shows `❌ Cloud Connection Failed: 4` | `mqtt-relay-creds` secret has wrong credentials | Verify username/password matches `relay-user` entry in `mqtt-relay-auth` passwd file |
| Bridge shows `❌ Local Connection Failed` | `mqtt-gateway` pod not running or DNS not resolving | Check `kubectl get pod -n gdc-das-dev -l app=mqtt-gateway` |
| Bridge logs `🚫 Dropped message: invalid or missing security token` | Token in trigger payload doesn't match `das-security-token` secret | Use `--use-k8s-token` flag or verify `EXPECTED_TOKEN` env var in bridge pod |
| Bridge shows `Token validation DISABLED` on startup | `EXPECTED_TOKEN` env var not set | Secret key name mismatch — check secret field name, update `deployment.yaml` `key:` |
| trigger.py prints `❌ Connection refused` | mqtt-relay not deployed on GKE | `kubectl apply -k mqtt-relay/k8s/overlays/dev` |
| trigger.py sends but simulator doesn't generate event | Check bridge logs — was message forwarded? | If bridge shows `✅ Token validated` but simulator doesn't respond, check `mqtt-gateway` pod and `go-simulator` |

---

## 13. Comparison with Previous Port-Forward Path

| Dimension | Port-Forward | mqtt-relay/bridge |
|---|---|---|
| Reliability | Low — drops on VPN hiccup, API server load | High — persistent outbound WS with auto-reconnect |
| Setup per test run | Manual (`kubectl port-forward &`) | None — tunnel is always-on |
| Works from GKE | Yes (fragile) | Yes (stable) |
| Works from Mac | Yes (fragile) | Yes — via same relay IP |
| Security | None (open tunnel) | Token validated at bridge before GDC entry |
| Test command | `--broker 10.100.108.10 --port 31884` | `--broker <TF_MQTT_RELAY_IP> --port 1883 --use-k8s-token` |

---

## 14. Document References

| Document | Purpose |
|---|---|
| `cline/MQTT_TRIGGER_GUIDE.md` | How to fire individual events (trigger.py CLI reference) |
| `cline/DAS_QUICKSTART.md` | Copy-paste triggers for all 5 event types |
| `system-tests/validate_5detector.sh` | Automated 5-event validation script (use `--use-k8s-token` for relay path) |
| `mqtt-relay/k8s/base/` | Relay K8s manifests |
| `mqtt-bridge/k8s/base/` | Bridge K8s manifests |
| `mqtt-gateway/k8s/base/` | Gateway K8s manifests |
| `mqtt-bridge/bridge.py` | Bridge application code (token validation logic) |
| `mqtt-gateway/trigger.py` | CLI trigger tool (token resolution logic) |

*Created: 2026-03-03*
