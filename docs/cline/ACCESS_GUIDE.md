# Service Access Guide (Port Forwarding)

This guide explains how to access the GDC services running in the Kubernetes cluster from your local machine (e.g., laptop or jump host).

Since GDC services are typically exposed via `NodePort` or `LoadBalancer` IPs that might not be reachable from your network zone, using `kubectl port-forward` creates a secure tunnel directly to the service.

## 🚀 Quick Start (Automated)

We have provided a helper script to forward all necessary ports at once.

```bash
# Make executable (first time only)
chmod +x scripts/port-forward-all.sh

# Run the tunnel
./scripts/port-forward-all.sh
```

**Keep the terminal window open** to maintain the connection.

---

## 🔌 Service Endpoints

Once the tunnel script is running, you can access the following services:

| Service | Local URL | Port Mapping | Description |
| :--- | :--- | :--- | :--- |
| **DAS Web UI** | [http://localhost:8080](http://localhost:8080) | `8080` → `80` | Web interface for monitoring and managing events. |
| **Grafana Dashboard** | [http://localhost:3000](http://localhost:3000) | `3000` → `80` | Visualization dashboard. Login with credentials from `postgres-credentials` secret. |
| **Go Simulator API** | [http://localhost:5000](http://localhost:5000) | `5000` → `5000` | REST API for programmatic event injection. |
| **MQTT Gateway** | `localhost:1883` | `1883` → `1883` | MQTT Broker for ingesting external triggers. |

---

## 🛠️ Manual Port Forwarding

If you prefer to forward services individually:

### 1. DAS Web UI
```bash
kubectl port-forward -n gdc-das-dev service/das-web-ui 8080:80
```

### 2. Grafana
```bash
kubectl port-forward -n gdc-das-dev service/grafana-dev 3000:80
```

### 3. MQTT Gateway
```bash
kubectl port-forward -n gdc-das-dev service/mqtt-gateway 1883:1883
```

### 4. Go Simulator
```bash
kubectl port-forward -n gdc-das-dev service/go-simulator 5000:5000
```
