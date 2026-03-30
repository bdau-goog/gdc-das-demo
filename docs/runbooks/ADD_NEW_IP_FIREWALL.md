# Runbook: Adding New IPs to Allow External Access

This runbook describes how to add new IP addresses to the firewall to grant external operators or systems access to the `gke/das-web-ui`, `gke/das-web-trigger`, and `gke/mqtt-relay` services.

These services run behind GKE Classic Regional External Network TCP/UDP Load Balancers (Layer 4). Because they don't use GCP Identity-Aware Proxy (IAP), access is secured strictly via IP allow-listing configured in the Kubernetes `Service` manifests using the `loadBalancerSourceRanges` field.

> **CRITICAL RULE:** Do **never** edit the GKE-generated firewall rules directly in the GCP Cloud Console. The GKE `service-controller` will overwrite manual edits. All changes must be made via Kubernetes manifests and applied via GitOps (`kubectl apply -k`).

---

## Method 1: Permanent Update via Code (Preferred)

This method ensures the new IP is saved in the repository and will persist across deployments. 

### Step 1: Locate the target `service.yaml` files
You will need to update the `loadBalancerSourceRanges` block in the appropriate Kubernetes overlay files. 

Depending on your environment (e.g., `dev` or `prod`), look for the service patches in the `k8s/overlays/` directories. 

Typically, the relevant files are:
*   **gke/das-web-ui:** `gke/das-web-ui/k8s/overlays/<env>/service-patch.yaml` or `gke/das-web-ui/k8s/base/service.yaml`
*   **gke/das-web-trigger:** `gke/das-web-trigger/k8s/overlays/<env>/service-patch.yaml` or `gke/das-web-trigger/k8s/base/service.yaml`
*   **gke/mqtt-relay:** `gke/mqtt-relay/k8s/overlays/<env>/service-patch.yaml` or `gke/mqtt-relay/k8s/base/service.yaml`

### Step 2: Edit the `loadBalancerSourceRanges`
Open the file and add the new IP address (in CIDR notation, e.g., `/32` for a single IP) to the list. 

**Example:**
```yaml
apiVersion: v1
kind: Service
metadata:
  name: gke/das-web-ui
spec:
  type: LoadBalancer
  externalTrafficPolicy: Local
  loadBalancerSourceRanges:
  - 24.144.199.150/32    # Existing IP
  - 72.23.47.114/32      # Existing IP
  - 203.0.113.50/32      # <-- ADD NEW IP HERE
```

### Step 3: Apply the Changes
Apply the updated Kustomize configuration to the cluster:

```bash
# Example for dev environment
kubectl apply -k gke/das-web-ui/k8s/overlays/dev
kubectl apply -k gke/das-web-trigger/k8s/overlays/dev
kubectl apply -k gke/mqtt-relay/k8s/overlays/dev
```

### Step 4: Commit and Push
Commit your changes to the Git repository to ensure GDC and GKE remain synchronized.
```bash
git add .
git commit -m "chore(firewall): allowed new IP 203.0.113.50 for ui and relay access"
git push
```

---

## Method 2: Temporary Hot-Patch at Runtime

If you need to quickly grant temporary access (e.g., during a live demo or troubleshooting session) without running a full Kustomize deployment, you can patch the service directly. 

> **WARNING:** Runtime patches will be overwritten the next time `kubectl apply -k` is run. Use Method 1 for permanent access.

### The Command
Use `kubectl patch` to dynamically update the `loadBalancerSourceRanges` array. **You must include all existing IPs** you wish to retain, plus the new one.

```bash
# 1. Update gke/das-web-ui
kubectl patch svc gke/das-web-ui -n gdc-das-dev -p \
  '{"spec": {"loadBalancerSourceRanges": ["24.144.199.150/32", "72.23.47.114/32", "203.0.113.50/32"]}}'

# 2. Update gke/das-web-trigger
kubectl patch svc gke/das-web-trigger -n gdc-das-dev -p \
  '{"spec": {"loadBalancerSourceRanges": ["24.144.199.150/32", "72.23.47.114/32", "203.0.113.50/32"]}}'

# 3. Update gke/mqtt-relay
kubectl patch svc gke/mqtt-relay -n gdc-das-dev -p \
  '{"spec": {"loadBalancerSourceRanges": ["24.144.199.150/32", "72.23.47.114/32", "203.0.113.50/32"]}}'
```

---

## Troubleshooting: How to Find Your True Public IP

Because these services use `externalTrafficPolicy: Local` (to bypass Kube-Proxy SNAT), the cluster sees the true public IP of the caller. If a user is blocked and unsure of their egress IP (e.g., they are behind a corporate NAT), you can discover it:

1. **Temporarily open the firewall for the specific service:**
   ```bash
   kubectl patch svc gke/mqtt-relay -n gdc-das-dev -p '{"spec": {"loadBalancerSourceRanges": ["0.0.0.0/0"]}}'
   ```
2. **Have the user connect.**
3. **Read the pod logs to find their IP:**
   ```bash
   kubectl logs -n gdc-das-dev -l app=gke/mqtt-relay | grep "New client"
   ```
   *(Look for the IP in the output, e.g., `...connected from ::ffff:203.0.113.50...`)*
4. **Lock the firewall back down immediately using their discovered IP:**
   ```bash
   kubectl patch svc gke/mqtt-relay -n gdc-das-dev -p '{"spec": {"loadBalancerSourceRanges": ["203.0.113.50/32"]}}'
   ```

For more in-depth architectural details on LoadBalancer security, refer to `cline/SECURING_EXTERNAL_CONNECTIVITY.md`.