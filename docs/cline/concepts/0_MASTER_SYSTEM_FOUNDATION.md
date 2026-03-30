# Master System Foundation: Physics & Architecture

**Project:** GDC-DAS Carbon Sequestration Monitoring
**Version:** 1.0 (Synthesized Jan 2026)
**Purpose:** Defines the scientific and architectural axioms that govern the system. Future development must align with these principles.

---

## 1. The Scientific Axiom: "Digital Twin of IBDP"
The system is not a generic simulator; it is a calibrated digital twin of the **Illinois Basin-Decatur Project (IBDP)**. All default parameters are derived from peer-reviewed literature from this real-world CCS project.

### 1.1 Geological Ground Truth
We model the stratigraphy of Decatur, Illinois.
*   **Reservoir (Mt. Simon Sandstone):**
    *   Depth: ~2,150m.
    *   Velocity ($V_p$): **3,800 m/s**. Derived from 22% porosity (Castagna et al. 1993).
    *   Attenuation ($Q$): **50**. Standard for clean sandstone.
*   **Caprock (Maquoketa Shale):**
    *   Depth: ~1,500m.
    *   Velocity: **3,000 m/s**.
    *   Attenuation: **35**. Higher energy loss due to shale composition.
*   **Overburden (Glacial Drift):**
    *   Depth: 0-200m.
    *   Velocity: **2,000 m/s**.
    *   Attenuation: **20**. Rapid signal decay in unconsolidated sediment.

### 1.2 Wave Propagation Physics
We do not use simple distance decay. We implement a **Dual Propagation Model** to accurately represent seismic physics:
1.  **Plane Wave (Regional Events >5km):**
    *   No geometric spreading ($1/r$ term removed).
    *   Simulates far-field tectonic activity affecting the entire array uniformly.
2.  **Spherical Wave (Local Events <2km):**
    *   Geometric spreading: $1/(r + 10)$.
    *   The $+10m$ offset prevents mathematical singularity at the source while maintaining near-field realism.

### 1.3 Detection Statistics
Our detection thresholds are statistically rigorous, not arbitrary.
*   **Fast Detection (Acoustic):** **3.0σ** (Standard deviations above baseline). This corresponds to a **99.7% confidence interval**, matching standard microseismic monitoring protocols.
*   **Baseline Hygiene:** We exclude the last 3 seconds of data from baseline calculation to prevent event "ramp-up" from polluting the noise floor.

---

## 2. The Architectural Axiom: "Intelligent Edge, Resilient Cloud"

### 2.2 The "Cloud" (GCP)
The Cloud is responsible for **Assessment**, **Storage**, and **Visualization**.
*   **Gemini Assessor (GEM):** The "AI Analyst" (Offline).
    *   Role shifted to offline/batch analysis in V13.
*   **The "Hot Path" (Visualization - V13 Postgres-Centric):**
    *   **Architecture:** `Edge (GA/DS)` → `Postgres` → `Grafana`.
    *   **Decision:** We eliminated the multi-hop chain. Postgres is the Single Source of Truth.
    *   **Replication:** `Postgres` → `DAS Data Service` → `BigQuery` (Cold Storage).

---

## 3. Future Development Framework

### 3.1 The "Caprock Gap" (Immediate Risk)
*   **Problem:** The Physics Engine handles Leaks and Microseismicity well. It **does not** have a heuristic for **Caprock Integrity** breaches.
*   **Risk:** We rely 100% on the legacy XGBoost model for this critical class, which is known to fail.
*   **Directive:** Future work MUST either (A) Retrain the ML model with specific spectral signatures, or (B) Add a Physics Rule (e.g., Depth < 1600m & Magnitude > 1.5).

### 3.2 Advanced Analytics (Triangulation)
*   **Status:** Analyzed but Deferred.
*   **Foundation:** We have the math (TDOA / Least Squares) and the data (well coordinates).
*   **Trigger:** Implement only when 3D source localization becomes a business requirement (e.g., for Fracking use cases).

