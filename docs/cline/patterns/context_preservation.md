# Pattern: Context Preservation Strategy (The "Triad")

**Context:**
AI sessions are ephemeral. To maintain long-term project continuity, we rely on "Documentation as Memory."

**The Triad:**
We maintain three specific artifacts to convey state to future sessions.

## 1. The Foundation (Immutable Context)
*   **File:** `cline/concepts/0_MASTER_SYSTEM_FOUNDATION.md`
*   **Purpose:** Defines the "Constitution" of the project—Physics axioms, Architecture choices, and immutable constraints.
*   **Update Frequency:** Rare (only on major architectural pivots).
*   **Usage:** Read by Rule #0 at the start of every session.

## 2. The Strategy (Backlog & Status)
*   **File:** `cline/ROADMAP.md`
*   **Purpose:** The Kanban board. Tracks what is Done, what is Active, and what is Next.
*   **Update Frequency:** Every session (check off completed tasks).
*   **Usage:** Determines *what* to work on next.

## 3. The Operation (Immediate State)
*   **File:** `cline/V12_HANDOFF_LATEST.md`
*   **Purpose:** The "Save Game" state. Captures transient details like "Service X is stopped", "DB was just cleared", or "Deploying v1.3".
*   **Update Frequency:** **End of every session.**
*   **Usage:** Tells the next AI exactly where to pick up the tools.

## Protocol
1.  **Start:** Read Foundation -> Read Roadmap -> Read Handoff.
2.  **Work:** Execute tasks.
3.  **End:** Update Roadmap (mark done) -> Write Handoff (capture state).