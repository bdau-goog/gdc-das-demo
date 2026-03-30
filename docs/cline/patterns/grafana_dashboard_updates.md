# Pattern: Updating Grafana Dashboards

**Context:**
The Grafana instance in this project (`gdc-das`) is deployed via Helm and uses **Dashboard Provisioning**.

**The Problem:**
Updating a dashboard via the Grafana API (or UI) is **ephemeral**.
*   The Provisioner loads dashboards from Kubernetes `ConfigMap`s at startup (or periodically).
*   If you modify a dashboard in the UI/API, the Provisioner will eventually **overwrite** your changes with the (old) version from the ConfigMap.

**The Solution:**
To permanently update a dashboard, you must update the **ConfigMap**.

**Procedure:**
1.  **Modify JSON:** Edit the dashboard JSON file locally (e.g., `grafana-db/hot-events-v12.json`).
2.  **Update ConfigMap:**
    ```bash
    kubectl create configmap grafana-dashboards \
      --from-file=grafana-db/ \
      -n gdc-das-dev \
      --dry-run=client -o yaml | kubectl apply -f -
    ```
3.  **Restart Grafana:** (Required to force immediate reload)
    ```bash
    kubectl rollout restart deployment/grafana-dev -n gdc-das-dev
    ```

**Rule of Thumb:**
Always treat the JSON file in `grafana-db/` as the Source of Truth, not the live dashboard.