# Concept: Gemini-Generated 3D Event Visualization

## Overview
A powerful addition to the DAS CERAWeek Demo would be using Gemini to dynamically generate 3D spatial visualizations of anomaly events. Instead of relying purely on pre-built Grafana dashboards, the system can leverage the `gemini-assessor` to read the exact 3D spatial footprint of an event from Postgres and autonomously write an interactive HTML/JS visualization (using libraries like Plotly.js).

This beautifully demonstrates **Generative AI acting on structured edge data** to create custom situational awareness tools in real-time.

---

## Data Foundation

With the V14 updates, the `edge-uplink` service correctly maps both `detected_magnitude` (peak strain) and `peak_depth_m` into the `event_detections` table in Postgres. 

Because we have the 2D surface coordinates of the wells in `well_definitions`, combining these tables yields the exact 3D location and intensity of the signal at every affected well.

### The SQL Query
When an event resolves, `gemini-assessor` can execute this query to build the spatial array:

```sql
SELECT 
    w.well_id, 
    w.location->>'lat' as lat, 
    w.location->>'lon' as lon, 
    MAX(d.detected_magnitude) as peak_strain, 
    AVG(d.peak_depth_m) as depth_m
FROM event_detections d
JOIN well_definitions w ON d.well_id = w.well_id
WHERE d.event_id = 'EVT-XXXXX'
GROUP BY w.well_id, w.location->>'lat', w.location->>'lon';
```

**Example JSON Output:**
```json
[
  {"well_id": "INJ-01", "lat": 31.85, "lon": -102.3, "peak_strain": 1.5, "depth_m": 250.0},
  {"well_id": "MON-01", "lat": 31.86, "lon": -102.2, "peak_strain": 0.05, "depth_m": 260.0}
]
```

---

## Implementation Steps

### 1. Extend the Gemini Assessor
Modify `gemini-assessor/gemini_assessor_poller.py` to:
1. Run the spatial SQL query above when it processes a `RESOLVED` event.
2. Convert the SQL result to a JSON string.
3. Pass the JSON string into a new specialized prompt template.

### 2. The Visualization Prompt
Design a strict prompt instructing Gemini to act as a data visualization engineer. The prompt should explicitly require Plotly.js and enforce raw HTML output without markdown wrapping.

**Example Prompt:**
```text
You are an expert data visualization engineer for a subsurface operations center.
I will provide you with a JSON array representing the spatial footprint of a subsurface anomaly. 
Each object contains the well name, its Lat/Lon coordinates, the depth of the anomaly in meters, and the peak strain magnitude.

Your task is to generate a complete, standalone HTML file that uses Plotly.js to render a 3D scatter plot.
Requirements:
1. The X and Y axes must be the Lat and Lon.
2. The Z axis must be the Depth (inverted, so deeper values are lower).
3. The size and color of the bubbles must correspond to the peak_strain.
4. Add hover text showing the well_id and the exact magnitude.

Data:
{SPATIAL_JSON}

Output ONLY the raw, functional HTML code. Do not include markdown code blocks like ```html.
```

### 3. Rendering the Artifact
Once `gemini-assessor` receives the HTML string from Gemini, it needs a way to present it to the user.

**Options for display:**
1. **Static File Server:** Save the output to a shared volume (e.g., `/var/www/html/events/EVT-XXXXX.html`) served by an Nginx container. Provide a link to this file in the Grafana dashboard's event details panel.
2. **Postgres Storage + UI Endpoint:** Store the raw HTML string in a new column in `anomaly_assessments` (e.g., `ai_visualization_html`). Expose an endpoint in `das-web-ui` (e.g., `/visualize/<event_id>`) that fetches the HTML from Postgres and renders it directly in the browser.
3. **Grafana Dynamic Text Panel:** If the Grafana Dynamic Text plugin is installed, it can render raw HTML directly from a Postgres query, allowing the 3D plot to appear natively inside the dashboard.

---

## Expected Visual Signatures
Because the V14 physics engine is mathematically deterministic, the Gemini 3D plots will clearly illustrate the physical differences between event types:

- **Pressure Leaks (`packer_bypass`):** A massive red bubble deep on a single injection well, with virtually nothing on the surrounding monitoring wells.
- **Local Microseismic:** A large bubble at the source, with exponentially smaller, shallower bubbles spreading out spherically to nearby wells.
- **Regional Plane Waves:** A flat, field-wide "disk" of equally sized bubbles hitting all 12 wells simultaneously at a similar depth. 
