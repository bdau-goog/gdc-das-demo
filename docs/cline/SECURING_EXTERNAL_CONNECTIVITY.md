# Securing External Connectivity (GCP LoadBalancers)

**Version:** V14 (2026-03-03)
**Audience:** Platform / DevOps Engineers

---

## 1. The Challenge

When deploying services to GKE using a generic `type: LoadBalancer` Service (without specific Ingress or Internal annotations), GKE provisions a **Classic Regional External Network TCP/UDP Load Balancer (Layer 4)**.

Because it operates at Layer 4, it cannot utilize GCP's **Identity-Aware Proxy (IAP)**, which requires a Global External Application Load Balancer (Layer 7 / HTTP(S)).

To secure these endpoints (like `mqtt-relay` and `das-mqtt-ui`) from the public internet without IAP, we must apply **Network Firewall Rules** directly to the Load Balancer to restrict access to explicitly allowed Source IP addresses.

---

## 2. The Kubernetes-Native Solution

You should **never** edit the GKE-generated firewall rules directly in the GCP Cloud Console. The GKE `service-controller` continually reconciles state and will overwrite manual firewall edits.

Instead, the security configuration must be defined in the Kubernetes `Service` manifest using the `loadBalancerSourceRanges` array.

### Example Manifest

```yaml
apiVersion: v1
kind: Service
metadata:
  name: das-mqtt-ui
  labels:
    app: das-mqtt-ui
spec:
  type: LoadBalancer
  externalTrafficPolicy: Local          # CRITICAL for SNAT bypass (see Section 3)
  loadBalancerSourceRanges:             # The Firewall Allow-List
  - 24.144.199.150/32                   # Operator IP 1
  - 72.23.47.114/32                     # Operator IP 2
  - 24.56.254.197/32                    # GDC NAT Gateway IP
  ports:
  - port: 80
    targetPort: 8080
    name: http
  selector:
    app: das-mqtt-ui
```

---

## 3. The Kube-Proxy SNAT Problem

By default, Kubernetes Services use `externalTrafficPolicy: Cluster`. 
Under this default, when external traffic hits a node, if the destination pod is not running on that specific node, Kube-Proxy forwards the packet to the correct node. To ensure the return traffic routes correctly, Kube-Proxy performs Source Network Address Translation (SNAT) on the packet, replacing the caller's public IP with the internal IP of the node (e.g., `10.100.108.10`).

**Why this breaks Firewall rules:**
If the pod (e.g., Mosquitto) only sees internal IPs, then K8s cannot accurately enforce the `loadBalancerSourceRanges` block, because the original public Source IP has been masked before the final evaluation happens.

**The Fix:**
Changing the policy to `externalTrafficPolicy: Local` forces the cloud Load Balancer to only send traffic to nodes that are actively running the target pod. This entirely bypasses Kube-Proxy's cross-node routing, prevents the SNAT, and preserves the true external client IP all the way down to the application layer.

---

## 4. Addressing Silent TCP Drops over NAT (Half-Open Connections)

When long-lived database connections are routed across public networks or NAT Gateways (e.g., from `edge-uplink` in GDC to Cloud SQL in GKE), aggressive NAT state reapers can silently drop idle TCP connections without sending a `RST` packet.

This causes "half-open" connections where the client application hangs indefinitely waiting for a TCP ACK that will never arrive, resulting in massive pipeline delays (often exactly matching the OS TCP Keepalive timeout, e.g., ~5 minutes).

### The Solution: Context Timeouts and Fail-Fast Retries

To survive public network routing, the edge client must enforce strict application-layer timeouts on all database transactions and properly requeue messages when the timeout hits.

**Example implementation (`edge-uplink/main.go`):**
```go
// 1. Enforce strict 5-second timeout on the DB transaction
ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
defer cancel()

tx, err := s.db.BeginTx(ctx, nil)
// ...
err = s.writeEventMaster(ctx, tx, payload)

// 2. Catch the timeout and Nack to requeue the message safely
if err != nil {
    if strings.Contains(err.Error(), "context deadline exceeded") {
        log.Printf("Transient DB error (NAT drop). Requeuing.")
        d.Nack(false, true) // Requeue
        time.Sleep(2 * time.Second)
    } else {
        d.Ack(false) // Hard failure, discard
    }
}
```
This forces the application to realize the tunnel is dead in 5 seconds instead of 5 minutes, protecting the throughput of the data pipeline.

---

## 5. Discovering True Client IPs (Troubleshooting)

If you are unsure of the exact egress IP your systems are using (e.g., if a remote cluster sits behind a dynamic NAT Gateway), you can discover it using this sequence:

1. **Open the firewall temporarily:**
   Remove the `loadBalancerSourceRanges` block, or patch it to `["0.0.0.0/0"]` to let all traffic through.

2. **Ensure Local routing is active:**
   Verify `externalTrafficPolicy: Local` is set on the Service.

3. **Force a new connection:**
   Restart the client pod (e.g., `kubectl delete pod -l app=mqtt-bridge -n gdc-das-dev`). *Note: Changing the traffic policy does not sever active TCP connections, so you must force a reconnect to see the new routing behavior.*

4. **Read the logs:**
   Check the server logs for the new connection event. Because SNAT is disabled, the true public IP will be visible:
   ```bash
   kubectl logs -n gdc-das-dev -l app=mqtt-relay | grep "New client"
   # Output: 1772541144: New client connected from ::ffff:24.56.254.197:55533...
   ```

5. **Lock it down:**
   Take the discovered IP (`24.56.254.197`) and add it to the `loadBalancerSourceRanges` array in your `service.yaml`, then apply.

---

## 6. Hot-Patching Firewalls at Runtime

If you need to quickly grant temporary access to a new operator without running a full Kustomize deployment, you can patch the service directly in the cluster:

```bash
kubectl patch svc mqtt-relay -n gdc-das-dev -p \
  '{"spec": {"loadBalancerSourceRanges": ["24.144.199.150/32", "72.23.47.114/32", "24.56.254.197/32"]}}'
```

*Note: Runtime patches will be overwritten on the next `kubectl apply -k` unless the changes are also committed to the repository's `service.yaml`.*