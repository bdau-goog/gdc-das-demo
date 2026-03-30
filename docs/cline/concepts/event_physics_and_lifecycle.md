# Event Physics & Lifecycle Logic

**Component:** `go-analyzer`
**Last Updated:** Jan 2026

## Overview
The Event Lifecycle is managed by `go-analyzer` using a "Smart Hybrid Correlation" strategy. This system handles the variance between short-duration burst events (Microseismic) and long-duration sustained events (Leaks), and includes a mechanism to override erratic ML predictions with deterministic physics rules.

## 1. Smart Hybrid Correlation
Logic for determining if a signal is a *new* event or part of an *existing* one.

*   **Microseismic Events:**
    *   **Window:** Tight (±2 seconds).
    *   **Behavior:** If a signal stops and restarts >2s later, it is a new event.
*   **Sustained Events (Leak, Degradation):**
    *   **Window:** State-Based (Infinite while active).
    *   **Behavior:** If an event is classified as "Sustained", any new signal on that well is merged into the existing `event_id`. This prevents "infinite duplication" of long-running leaks.

## 2. The Physics Engine "Fix"
The XGBoost ML model is used for the *initial* prediction but is known to be unreliable (often defaulting to `microseismic`). The Physics Engine corrects this on every update.

### Metrics
*   **Stability Score (0.0 - 1.0):** Calculated using Cosine Similarity of the strain vector over a rolling window.
    *   1.0 = Perfectly stable (static leak).
    *   0.0 = Chaotic (random noise or fracture).
*   **Duration:** Time since event onset.

### Classification Rules (`classifyEvent`)
1.  **Transient (< 5s):**
    *   Stability < 0.6 → `microseismic_local`
    *   Stability ≥ 0.6 → `microseismic_regional`
2.  **Sustained (> 5s):**
    *   Stability > 0.85 → **`pressure_leak`** (High Stability)
    *   Stability > 0.60 → **`wellbore_degradation`** (Moderate Stability)
    *   Stability ≤ 0.60 → **`aseismic_strain`** (Low Stability)

### The Override Logic
If the Event Type is `unknown` or `microseismic`, and the Physics Engine detects a "Sustained" signature (Duration > 5s), it **forces** the type to update (e.g., to `pressure_leak`).
**This "fixes" the issue where XGBoost mislabels leaks as microseismic events.**

## 3. Current Gaps
*   **Caprock Integrity:** The Physics Engine has no rule for this. It relies entirely on XGBoost. If XGBoost fails, these events are likely misclassified as `aseismic_strain`.