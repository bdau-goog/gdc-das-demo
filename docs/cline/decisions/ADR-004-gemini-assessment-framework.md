# Architecture Decision Record: Gemini Assessment Framework (CERAWeek Demo)

## 1. Context and Goals
During the CERAWeek demo, attendees (business stakeholders, investors, and regulatory liaisons) will trigger events and review the AI-generated assessments in Grafana. The previous LLM assessments were generic, downplayed short-duration leaks as "negligible", and failed to translate physics data into actionable business intelligence.

The primary goals for the new assessment framework are:
1.  **Translate Physics to Business Risk:** The assessments must directly address the "Four Pillars of CCS Risk": Containment, Compliance (EPA Class VI), Commercial (Carbon Credits), and Community Safety.
2.  **Guide the Stakeholder:** Provide executive summaries that guide non-operating stakeholders to issue directives to field operators.
3.  **Bridge to the Chat-Bot:** The demo will eventually include a RAG-supported chat-bot. The static AI assessment must act as a "prompt engineer," explicitly feeding the stakeholder smart, technical questions to ask the chat-bot.

## 2. Constraints & Nuances
*   **The Transient Leak Problem:** In the simulator, a leak may only last 10 seconds. The LLM must NOT dismiss this as "self-correcting." Any pressure leak is inherently serious and must be treated as a precursor to failure (e.g., "seal flutter").
*   **Time-Dependent Microseismicity:** While a single microseismic event is normal, recurring spatial clusters indicate impending caprock failure or pressure leaks. The LLM cannot simply say "No Action Required" for all microseismicity; it must direct the stakeholder to look for temporal/spatial trends.

## 3. The Decision Triad Framework
Every event must be explicitly mapped to one of three macro-postures:

1.  **NO IMMEDIATE ACTION — TREND ANALYSIS REQUIRED**
    *   **Mapping:** `microseismic_local`
    *   **Logic:** Expected rock settling. However, the LLM must explicitly warn that recurring clusters may precede failure, and prompt the stakeholder to use the RAG bot to check historical/spatial trends.
2.  **RESEARCH REQUIRED**
    *   **Mapping:** `microseismic_regional`
    *   **Logic:** Ambiguous risk. May indicate regional caprock stress. The LLM must direct the stakeholder to use the RAG bot to query geological faults or caprock integrity logs.
3.  **DEFINITE ACTION REQUIRED**
    *   **Mapping:** `packer_bypass`, `surface_casing_leak`, `aquifer_breach`
    *   **Logic:** Containment threat. Even transient leaks are critical warning signs. The LLM must provide specific intervention directives (e.g., "Halt injection, initiate MIT testing").

## 4. Multi-Phase Implementation Plan

### Phase 1: Static Prompt Overhaul (Immediate)
*   Rewrite the Gemini prompts in `gemini_assessor_poller.py` to enforce the Decision Triad and the specific event mappings.
*   Update the HTML structure to highlight the recommended posture and specific questions to feed the future RAG bot.

### Phase 2: RAG Chat-Bot Architecture (Future)
*   Build a RAG bot with Text-to-SQL capabilities so it can query `event_detections` and `hot_events` dynamically to answer the temporal trend questions generated in Phase 1.
*   Provide the bot with Vector DB access to well logs (MITs) and geological surveys (IBDP).

### Phase 3: Hot-Path Temporal Aggregation (Future)
*   Modify `go-analyzer` to natively track event clusters over time (e.g., sliding window anomaly detection).
*   Synthesize new composite events (e.g., `microseismic_cluster_warning`) directly in the hot-path so the dashboard flags cumulative risk before a leak occurs.
*   Update `go-simulator` to inject realistic "precursor sequences" (e.g., 3 local microseismic events leading up to a packer bypass).
