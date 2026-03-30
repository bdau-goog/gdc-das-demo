# Recommended RAG Document Additions

To maximize the impact of the dual-plane AI Field Advisor (which bridges live Postgres SQL data with static RAG knowledge), the corpus should be expanded with documents that provide strict protocols, engineering specifications, and regulatory frameworks.

When the AI has access to these documents, it can cross-reference live anomalous events with the exact response required by law or engineering best practice.

## 1. Site-Specific Architecture & History (IBDP / Maroa)
These documents teach the AI about the physical constraints of the field, enabling it to map live coordinate data to actual geological formations.

*   **"Illinois Basin Decatur Project Final Subsurface Technical Report"** (NETL)
    *   *Purpose:* Crucial for the AI to understand the baseline seismicity and history of the site before the simulator events.
*   **"IBDP Microseismic Monitoring Network Design and Operation"**
    *   *Purpose:* Teaches the AI exactly why the VW (Verification) and GM (Geophysical Monitoring) wells are positioned where they are.
*   **"ADM CCS2 Quality Assurance and Surveillance Plan (QASP)"**
    *   *Purpose:* Provides the AI with the exact physical thresholds (pressure, temperature) used for alarms.

## 2. Regulatory & Compliance (The "Rules")
These documents allow the AI to act as a compliance officer, instantly grading a live event against legal requirements.

*   **"EPA Class VI Underground Injection Control (UIC) Program Guidance"** (EPA)
    *   *Purpose:* The ultimate rulebook. The AI can use this to tell you if a live `surface_casing_leak` violates the permit and what the legal reporting timeline is (e.g., 24-hour verbal notice, 5-day written notice).
*   **"IEAGHG Traffic-Light Protocol for Induced Seismicity in CCS Operations"**
    *   *Purpose:* Teaches the AI how to categorize live `microseismic_local` events (Green/Amber/Red) based on magnitude.

## 3. Engineering & Troubleshooting (The "Fixes")
These documents allow the AI to act as a diagnostic assistant, suggesting physical interventions for digital alerts.

*   **"Fiber Optic Leak Detection Signatures in High-Pressure CO2 Wells"**
    *   *Purpose:* Allows the AI to explain the physics behind why a `packer_bypass` looks the way it does on the DAS array.
*   **"Well Integrity and Corrosion Mitigation in Wet CO2 Environments"**
    *   *Purpose:* Provides the AI with technical solutions (like 13-Chrome tubing replacement) to recommend when you ask it how to fix a detected leak.

## How to Ingest
Whenever you acquire these PDFs, simply drop them into the `docs/rag-documents/` directory and run:

```bash
python scripts/manage_rag_corpus.py --action ingest-all
```

Then commit the PDFs to the repository so they travel with the GitOps state.
