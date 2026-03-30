# Reference Architecture and How It's Built

**Intended Audience:** Business and Technology Leaders at CERAWeek 2026
**Topic:** Real-Time Distributed Acoustic Sensing (DAS) over Google Distributed Cloud

---

## 1. What is DAS and Why It Matters in Energy
Distributed Acoustic Sensing (DAS) transforms standard fiber-optic cables into thousands of highly sensitive, continuous microphones. By shooting laser pulses down a fiber string and measuring the backscatter, operators can "listen" to minute acoustic and strain changes deep underground. 

In the energy sector—specifically for **Carbon Capture and Sequestration (CCS)**, geothermal, and advanced drilling—DAS provides unprecedented situational awareness. It allows us to monitor the mechanical integrity of wellbores, track fluid migration, and detect microseismic events (like rock fracturing or fault slips) in real-time. The challenge? A single DAS interrogator generates massive amounts of data—often gigabytes per minute—making it impossible to simply send raw data to the cloud for analysis over standard remote field connections.

## 2. The Solution: Edge-to-Cloud Topology
To solve this data gravity problem, Google has built a Reference Architecture spanning the **Google Distributed Cloud (GDC)** at the physical field site and the **Google Kubernetes Engine (GKE)** in the public cloud.

*   **The Edge (GDC Bare Metal):** Placed directly at the wellsite. It absorbs the massive, high-frequency firehose of raw fiber data. It computes the complex physics locally to detect anomalies, instantly dropping 99.99% of the noise, and retaining only highly valuable "events."
*   **The Cloud (GKE):** The secure, centralized hub. It receives the distilled event data from the edge, archives it for regulatory compliance, and powers advanced AI analysis and enterprise-wide visualization.

## 3. The Attendee Journey: From Trigger to Insight
When an attendee triggers an event at the demo, they are initiating a journey across this Edge-to-Cloud architecture:

**Step 1: The Event Injection (The Trigger)**
When you select an event (like a "Packer Bypass Leak" or "Microseismic Swarm") on the iPad, an MQTT message is sent to the **DAS Simulator** running on the GDC Edge. The Simulator acts as a digital twin of the Illinois Basin-Decatur Project, instantly generating mathematically accurate, high-frequency acoustic wave data across a simulated 12-well fiber array. 

**Step 2: Edge Processing (The Intelligence)**
This raw data stream (running at 6,000 measurements per second) floods into the **Go-Analyzer**, our local physics engine. 
*   *The Magic:* The Analyzer uses continuous spatial-scoring algorithms to instantaneously identify the exact type, magnitude, and depth of the anomaly. 
*   *The Value:* Instead of trying to push gigabytes of raw noise over the internet, the **Edge-Uplink** component distills the data, sending only a few kilobytes of critical state changes (the "Event") across a secure tunnel to the cloud. We achieve a **160,000:1 data reduction ratio** right at the wellhead.

**Step 3: Cloud Aggregation (The Single Source of Truth)**
The distilled event lands in our **Cloud SQL PostgreSQL Database** hosted on GKE. This database acts as the single, authoritative source of truth for the entire enterprise, powering both real-time dashboards and long-term regulatory compliance logs.

**Step 4: AI Assessment (The Advisor)**
As soon as the event hits the database, the **Gemini Assessor** wakes up. It reads the raw physical metadata (depth, magnitude, duration, spatial spread) and uses Vertex AI to generate a strategic executive summary. It translates complex geophysics into clear business risk, containment status, and operational recommendations.

**Step 5: Enterprise Visualization (The Dashboard)**
Finally, the **DAS Web UI** brings it all together for the user:
*   A live, rolling stream of detected events.
*   A **Plotly 3D Digital Twin**, generating interactive, spatial representations of the acoustic strain propagating through the geological strata.
*   The **Gemini Event Assessment** panel, offering an executive readout and an interactive RAG (Retrieval-Augmented Generation) Chatbot loaded with hundreds of pages of real-world EPA permits and site engineering documents, ready to answer complex questions about the specific well or field.

---
*This architecture demonstrates how Google Distributed Cloud brings hyper-scale intelligence to the disconnected edge, empowering operators to safely manage critical energy infrastructure with AI.*