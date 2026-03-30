# RAG Validation Test Questions

Use these questions in the **"General Advisory"** chat mode within the DAS Web UI to verify that the Gemini chat assistant is correctly retrieving and referencing the documents ingested into the Vertex AI RAG Corpus. 

These questions target specific domain knowledge related to the Alphabet/ADM partnership, the Maroa Expansion Site, and EPA Class VI regulations. If RAG is working correctly, Gemini will cite specific entities, metrics, or regulatory procedures found in the ingested seed PDFs, rather than responding with generic industry principles.

---

### 1. Broadwing & Project Identity
> *"What is the Broadwing Energy Center, and what is the nature of the Alphabet-LCI-ADM Partnership?"*

**Expected RAG Behavior:** The model should explicitly identify Broadwing as the natural gas power plant / carbon capture facility associated with Google's Clean Firm Power Agreement, distinguishing it from legacy ADM operations.

### 2. Geographic & Well Focus
> *"Which specific wells are designated for the Maroa Expansion Site to support the Broadwing project?"*

**Expected RAG Behavior:** The model should name wells **CCS4, CCS5, CCS6, and CCS7**. It should **not** focus on CCS1 or CCS2 (which are excluded via the negative system constraint).

### 3. Regulatory Response (EPA Class VI)
> *"According to the EPA orders and Class VI guidance for the Decatur site, what immediate actions are required if a surface casing leak or packer bypass is detected on one of the injection wells?"*

**Expected RAG Behavior:** The model should reference specific regulatory stop-work thresholds or reporting timelines (e.g., immediate cessation of injection, mechanical integrity testing, or reporting to the EPA within specific hour windows) as defined in the ingested EPA documents or emergency response plans.

### 4. Technical Hardware & Instrumentation
> *"What are the specifications and depths for the monitoring wells (e.g., VW-series) used to track the CO2 plume at the Maroa site?"*

**Expected RAG Behavior:** The model should retrieve specific well completion depths, geological formations (like the Mt. Simon Sandstone or Eau Claire caprock), and the instrumentation used (such as Distributed Acoustic Sensing / DAS fiber).

### 5. Cost Estimates & Operational Planning
> *"Based on the ADM Maroa Cost Estimates and PISC plans, what are the primary cost drivers for post-injection site care and site closure?"*

**Expected RAG Behavior:** The model should reference specific line items or financial estimates detailed in the `ADM_Maroa_Cost_Estimates.pdf` and `ADM_Maroa_PISC_and_Site_Closure_Plan.pdf` documents.

### 6. Emergency & Remedial Response
> *"What is the protocol outlined in the Emergency and Remedial Response Plan if an aquifer breach into an Underground Source of Drinking Water (USDW) is suspected?"*

**Expected RAG Behavior:** The model should pull exact mitigation procedures from `ADM_Maroa_Emergency_and_Remedial_Response_Plan.pdf`, such as pressure bleed-off, groundwater sampling protocols, and agency notification requirements.

### 7. Well Plugging & Abandonment
> *"What materials and methods are required by the Injection Well Plugging Plan for the Maroa Expansion wells once operations cease?"*

**Expected RAG Behavior:** The model should detail the specific cement grades, plug lengths, and verification tests (like tagging the plug) specified in the `ADM_Maroa_Injection_Well_Plugging_Plan.pdf`.

---

### How to Evaluate the Responses
- **Generic (RAG failure):** *"In typical carbon capture projects, a casing leak requires shutting down the well and notifying authorities."*
- **RAG Successful:** *"According to the ADM Maroa Emergency and Remedial Response Plan, a suspected casing leak on CCS5 requires immediate shutdown of the Broadwing injection pump, isolation of the wellhead, and notification to the EPA Region 5 Director within 24 hours..."*