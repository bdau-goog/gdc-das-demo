"""
plotly-visualizer — DAS 3D Subsurface Digital Twin
v1.30 — Snapshot Query Race Condition Fix:
  Root cause: The previous query `WHERE timestamp <= detection_timestamp ORDER BY timestamp DESC LIMIT 1`
  fetched the most recent snapshot BEFORE detection, which could belong to a completely different,
  recently-resolved event (e.g. a regional plane wave that painted all 160 channels uniformly).
  The current event's event-triggered snapshot is flushed to Postgres within ~5 seconds of detection,
  so on the FIRST render (< 5s after detection), the query returned stale cross-event data.
  On RELOAD (> 5s later), the correct event snapshot was present and was fetched correctly.

  Fix: Replace the open-ended backward query with a ±15-second proximity window, ordered by
  ABS(timestamp - detection_timestamp). This guarantees the closest-in-time snapshot is
  selected regardless of flush timing, and explicitly excludes snapshots from other events
  that ran more than 15 seconds before this detection.
"""

from fastapi import FastAPI, HTTPException
from fastapi.responses import HTMLResponse
import psycopg2
from psycopg2.pool import ThreadedConnectionPool
import psycopg2.extras
import plotly.graph_objects as go
import numpy as np
import os
import json
import logging
from contextlib import contextmanager

app = FastAPI(title="Plotly 3D Visualizer")
logger = logging.getLogger("uvicorn")

DB_HOST = os.getenv("DB_HOST", "127.0.0.1")
DB_PORT = os.getenv("DB_PORT", "5432")
DB_NAME = os.getenv("DB_NAME", "das_hot_store_v13")
DB_USER = os.getenv("DB_USER", "postgres")

FIELD_CENTER_LAT = 39.876963
FIELD_CENTER_LON = -88.893410
MAX_DEPTH_M = 2250

def get_db_password():
    pwd_file = "/secrets/db/password"
    if os.path.exists(pwd_file):
        with open(pwd_file, "r") as f:
            return f.read().strip()
    return os.getenv("DB_PASS", "postgres")

db_pool = None

@app.on_event("startup")
def startup_event():
    global db_pool
    try:
        db_pool = ThreadedConnectionPool(
            minconn=1, maxconn=10,
            host=DB_HOST, port=DB_PORT, dbname=DB_NAME,
            user=DB_USER, password=get_db_password()
        )
        logger.info("Database connection pool initialized.")
    except Exception as e:
        logger.error(f"Failed to initialize database connection pool: {e}")

@app.on_event("shutdown")
def shutdown_event():
    global db_pool
    if db_pool:
        db_pool.closeall()

@contextmanager
def get_db_connection():
    global db_pool
    if not db_pool:
        raise Exception("Database pool is not initialized")
    conn = db_pool.getconn()
    try:
        yield conn
    finally:
        try:
            conn.rollback()
        except Exception:
            pass
        db_pool.putconn(conn)

# ---------------------------------------------------------------------------
# DB Query
# ---------------------------------------------------------------------------

def get_event_data(event_id: str):
    try:
        with get_db_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.DictCursor)
            cur.execute("""
                SELECT e.event_id, e.event_type, e.source_well_id, e.data, e.created_at
                FROM hot_events e WHERE e.event_id = %s
            """, (event_id,))
            row = cur.fetchone()
            if not row:
                return None
            cur.execute("SELECT well_id, well_type, location, zones FROM well_definitions")
            wells = cur.fetchall()
            cur.execute("""
                SELECT well_id, detection_timestamp, peak_depth_m, detected_magnitude
                FROM event_detections WHERE event_id = %s
            """, (event_id,))
            detections = cur.fetchall()
            strain_data = {}
            for det in detections:
                w_id, ts = det['well_id'], det['detection_timestamp']
                # v1.30 FIX: Use a ±15-second proximity window instead of open-ended
                # backward query. The old query (`timestamp <= ts ORDER BY DESC LIMIT 1`)
                # could return a snapshot from a PREVIOUS event that ran minutes before
                # this detection. The event-triggered snapshot for the current event is
                # flushed to Postgres within ~5 seconds of detection. Using ABS proximity
                # ordering captures it even if the flush happens slightly after `ts`.
                cur.execute("""
                    SELECT data FROM hot_snapshots
                    WHERE well_id = %s
                      AND timestamp BETWEEN (%s - interval '15 seconds')
                                       AND (%s + interval '15 seconds')
                    ORDER BY ABS(EXTRACT(EPOCH FROM (timestamp - %s)))
                    LIMIT 1
                """, (w_id, ts, ts, ts))
                snap = cur.fetchone()
                if snap:
                    strain_data[w_id] = snap['data']
            return {
                "event_id": event_id, "event_type": row['event_type'],
                "source_well_id": row['source_well_id'], "event_payload": row['data'],
                "wells": wells, "detections": detections,
                "strain_data": strain_data, "created_at": row['created_at'],
            }
    except Exception as e:
        logger.error(f"DB Error: {e}")
        return None

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def to_local_m(lat, lon, lat_center, lon_center):
    return (lon - lon_center) * 85000, (lat - lat_center) * 111000

def build_well_js_metadata(wells) -> str:
    well_meta = {}
    for w in wells:
        w_id, w_type = str(w['well_id']), str(w['well_type'])
        loc   = w['location']
        zones = w['zones'] if w['zones'] else {}
        if isinstance(zones, str):
            zones = json.loads(zones)
        entry = {
            "id": w_id, "type": w_type.capitalize(),
            "formation": zones.get("formation", "Unknown"),
            "depth_m": zones.get("monitoring_depth_m", 0),
            "lat": loc.get("lat", 0), "lon": loc.get("lon", 0),
        }
        if w_type == "injection":
            entry["zone"]      = zones.get("injection_zone", "")
            entry["co2_t_day"] = zones.get("co2_capacity_tons_day", "")
        else:
            entry["purpose"] = zones.get("purpose", "")
        well_meta[w_id] = entry
    return json.dumps(well_meta)

# ---------------------------------------------------------------------------
# Geological Zone Planes — returns zone_indices only (reference planes removed)
# ---------------------------------------------------------------------------

IBDP_GEO_ZONES = [
    # (name, top_m, bottom_m, rgba_color)
    # Names kept ≤18 chars — Plotly truncates hover labels beyond this length
    ("Glacial Drift",       5,    40,   "rgba(20, 60, 180, 0.12)"),
    ("Near-Surface",        40,   500,  "rgba(40, 80, 40, 0.04)"),
    ("Caprock",             1000, 1524, "rgba(120, 70, 20, 0.07)"),
    ("Eau Claire",          1524, 1600, "rgba(180, 90, 20, 0.18)"),
    ("Mt. Simon Sandstone", 2000, 2200, "rgba(160, 90, 20, 0.14)"),
    ("Precambrian",         2200, 2250, "rgba(100, 60, 40, 0.25)"),
]

def add_geological_zones(fig, min_x, max_x, min_y, max_y):
    """Add geological zone surfaces. Returns list of trace indices."""
    zone_start = len(fig.data)
    for name, top, bot, color in IBDP_GEO_ZONES:
        for z_val in [-top, -bot]:
            fig.add_trace(go.Surface(
                x=[[min_x, max_x], [min_x, max_x]],
                y=[[min_y, min_y], [max_y, max_y]],
                z=[[z_val, z_val], [z_val, z_val]],
                surfacecolor=[[0, 0], [0, 0]],
                colorscale=[[0, color], [1, color]],
                showscale=False, name=name,
                hoverinfo='name', opacity=0.5,
            ))
    zone_end = len(fig.data)
    return list(range(zone_start, zone_end))

# ---------------------------------------------------------------------------
# Core 3D Figure Builder
# ---------------------------------------------------------------------------

def _build_3d_figure(data: dict):
    """
    Build the Plotly 3D figure and return (fig, trace_groups) where
    trace_groups = {geo_zones: [], injection: [], monitoring: []}
    Wavefront arrows are rendered for regional events but not tracked as a toggle group.
    """
    fig = go.Figure()
    trace_groups = {"geo_zones": [], "injection": [], "monitoring": []}

    lats = [float(w['location'].get('lat', 0)) for w in data['wells']]
    lons = [float(w['location'].get('lon', 0)) for w in data['wells']]
    lat_center = (min(lats) + max(lats)) / 2
    lon_center  = (min(lons) + max(lons)) / 2

    local_coords = {}
    for w in data['wells']:
        lx, ly = to_local_m(float(w['location'].get('lat', 0)), float(w['location'].get('lon', 0)),
                             lat_center, lon_center)
        local_coords[w['well_id']] = (lx, ly)

    # Bounding box: exclude outliers (|offset|>3000m) so GM1 doesn't collapse the viewport
    main_xs = [c[0] for _, c in local_coords.items() if abs(c[0]) <= 3000 and abs(c[1]) <= 3000]
    main_ys = [c[1] for _, c in local_coords.items() if abs(c[0]) <= 3000 and abs(c[1]) <= 3000]
    min_x = (min(main_xs) if main_xs else -1500) - 300
    max_x = (max(main_xs) if main_xs else  1500) + 300
    min_y = (min(main_ys) if main_ys else -1600) - 300
    max_y = (max(main_ys) if main_ys else  1100) + 300

    # Geological zone surfaces
    geo_idx = add_geological_zones(fig, min_x, max_x, min_y, max_y)
    trace_groups["geo_zones"] = geo_idx

    # Strain normalization
    global_max_strain = max(
        (np.max(np.abs(np.array(s))) for s in data['strain_data'].values() if len(s) > 0),
        default=0.0
    )
    if global_max_strain == 0.0:
        global_max_strain = 1.0

    is_regional = data['event_type'] == 'microseismic_regional'
    colorbar_shown = False

    # Wavefront arrows (regional only) — always rendered, not toggle-controlled
    if is_regional and len(data['detections']) >= 3:
        wells_ts = {d['well_id']: d['detection_timestamp'].timestamp() for d in data['detections']}
        pts = [(local_coords[w][0], local_coords[w][1], t)
               for w, t in wells_ts.items() if w in local_coords]
        if len(pts) >= 3:
            A_mat = np.array([[p[0], p[1], 1] for p in pts])
            b_vec = np.array([p[2] for p in pts])
            res, _, _, _ = np.linalg.lstsq(A_mat, b_vec, rcond=None)
            a, b_val, _ = res
            v_norm = np.sqrt(a**2 + b_val**2)
            if v_norm > 1e-10:
                dir_x, dir_y = a / v_norm, b_val / v_norm
                arrow_z, arrow_length, head_size = 300, 800, 150
                swarm_x, swarm_y, swarm_z = [], [], []
                for gx in np.linspace(min_x, max_x, 4):
                    for gy in np.linspace(min_y, max_y, 4):
                        sx, sy = gx - dir_x * (arrow_length / 2), gy - dir_y * (arrow_length / 2)
                        ex, ey = gx + dir_x * (arrow_length / 2), gy + dir_y * (arrow_length / 2)
                        ang1 = np.arctan2(dir_y, dir_x) + np.pi * 0.85
                        ang2 = np.arctan2(dir_y, dir_x) - np.pi * 0.85
                        swarm_x.extend([sx, ex, ex + head_size*np.cos(ang1), ex, ex + head_size*np.cos(ang2), None])
                        swarm_y.extend([sy, ey, ey + head_size*np.sin(ang1), ey, ey + head_size*np.sin(ang2), None])
                        swarm_z.extend([arrow_z]*5 + [None])
                fig.add_trace(go.Scatter3d(
                    x=swarm_x, y=swarm_y, z=swarm_z, mode='lines',
                    name="Wavefront", line=dict(color='rgba(255,255,255,0.5)', width=6),
                    hoverinfo='skip', showlegend=False))
                fig.add_trace(go.Scatter3d(
                    x=[(min_x+max_x)/2], y=[(min_y+max_y)/2], z=[arrow_z+200],
                    mode='text', text=["PLANE WAVE PROPAGATION"],
                    textposition="top center",
                    textfont=dict(color='rgba(255,255,255,0.8)', size=14),
                    hoverinfo='skip', showlegend=False))

    # Well structures + strain + label markers
    for well in data['wells']:
        w_id   = str(well['well_id'])
        w_type = str(well['well_type'])
        zones  = well['zones'] if well['zones'] else {}
        if isinstance(zones, str):
            zones = json.loads(zones)

        is_injector      = (w_type == 'injection')
        monitoring_depth = float(zones.get('monitoring_depth_m', 2200))
        formation        = zones.get('formation', 'Unknown')
        x, y = local_coords.get(w_id, (0, 0))
        base_color = 'rgba(0,255,255,1.0)' if is_injector else 'rgba(50,220,120,0.85)'
        line_width = 8 if is_injector else 4

        # Hover text
        if is_injector:
            co2       = zones.get('co2_capacity_tons_day', 'N/A')
            zone_name = zones.get('injection_zone', '')
            hover_text = (f"<b>{w_id}</b> — Injection Well<br>"
                          f"Formation: {formation}<br>Zone: {zone_name}<br>"
                          f"Fiber depth: {monitoring_depth:.0f} m<br>"
                          f"CO₂ Capacity: {co2} t/day")
        else:
            purpose = zones.get('purpose', 'Monitoring')
            hover_text = (f"<b>{w_id}</b> — Monitoring Well<br>"
                          f"Formation: {formation}<br>Purpose: {purpose}<br>"
                          f"Fiber depth: {monitoring_depth:.0f} m")

        well_start = len(fig.data)

        # Well structure line
        fig.add_trace(go.Scatter3d(
            x=[x, x], y=[y, y], z=[0, -monitoring_depth],
            mode='lines', name=f"{w_id} Structure",
            line=dict(color=base_color, width=line_width),
            text=[hover_text, hover_text], hoverinfo='text',
            showlegend=True, legendgroup=w_id,
        ))

        # Strain data
        if w_id in data['strain_data']:
            strain_array = np.array(data['strain_data'][w_id])
            if len(strain_array) > 0:
                abs_strain = np.abs(strain_array)

                # Normalize against the global peak of this specific event
                norm_strain = abs_strain / global_max_strain

                # Visual Smoothing for Regional Events (Continuous Envelope)
                if is_regional:
                    # Apply a moving average window to smooth high-frequency noise
                    # out of the visual render, creating a cohesive plane wave tube
                    window_size = max(3, len(norm_strain) // 20)
                    window = np.ones(window_size) / window_size
                    render_strain = np.convolve(norm_strain, window, mode='same')
                else:
                    render_strain = norm_strain

                # Local Peak Relative Cutoff (V29)
                # To prevent "pillars of noise" on ultra-high intensity events where
                # residual ringing exceeds the global 0.5% floor, we calculate the
                # local peak strain for *this specific well*.
                # We only render the top 10% of whatever energy reached this well.
                # This guarantees crisp, concentrated wave bubbles regardless of distance or intensity.

                local_peak = np.max(render_strain)

                # The threshold is 10% of the local peak, BUT it must never fall below
                # the absolute hard-floor of the mathematical physics engine.
                # We enforce an absolute minimum cutoff of 0.5% for seismic and 5% for leaks
                # to prevent rendering perfectly quiet wells.
                abs_floor = 0.005
                if data['event_type'] in ['surface_casing_leak', 'aquifer_breach', 'packer_bypass']:
                    abs_floor = 0.05

                threshold = max(abs_floor, local_peak * 0.10)

                significant = np.where(render_strain > threshold)[0]

                if len(significant) > 0:
                    depths    = [-(i * monitoring_depth / len(strain_array)) for i in significant]
                    f_strain  = render_strain[significant]

                    show_scale = (not colorbar_shown and
                                  (w_id == data['source_well_id'] or data['source_well_id'] == 'FIELD'))
                    if show_scale:
                        colorbar_shown = True

                    sh = [f"{w_id}<br>Depth: {-d:.1f}m<br>Relative Intensity: {s:.2f}"
                          for d, s in zip(depths, f_strain)]

                    cb = dict(title="Relative Intensity (Peak=1.0)", x=0.95, titleside="right") if show_scale else None

                    if is_regional:
                        fig.add_trace(go.Scatter3d(
                            x=[x]*len(depths), y=[y]*len(depths), z=depths,
                            mode='lines', name=f"{w_id} Strain", legendgroup=w_id,
                            line=dict(width=15, color=f_strain, colorscale='Plasma',
                                      cmin=0, cmax=1.0, showscale=show_scale, colorbar=cb),
                            text=sh, hoverinfo='text'))
                    else:
                        # For local events, map bubble size to relative intensity (12 to 32)
                        marker_size = 12 + (f_strain * 20)
                        fig.add_trace(go.Scatter3d(
                            x=[x]*len(depths), y=[y]*len(depths), z=depths,
                            mode='markers', name=f"{w_id} Strain", legendgroup=w_id,
                            marker=dict(size=marker_size, color=f_strain,
                                        colorscale='Plasma', cmin=0, cmax=1.0,
                                        opacity=0.9, showscale=show_scale, colorbar=cb),
                            text=sh, hoverinfo='text'))

        # Tiny invisible marker at wellhead — preserves plotly_click event for label popup.
        # size=4 / opacity=0 means the label text is the only visible element; clicking
        # anywhere near the label fires plotly_click with customdata=w_id.
        fig.add_trace(go.Scatter3d(
            x=[x], y=[y], z=[60],
            mode='markers+text',
            marker=dict(size=4, color=base_color, opacity=0.0, symbol='circle'),
            text=[w_id],
            textposition="top center",
            textfont=dict(color="white", size=10),
            hovertext=[hover_text],
            hoverinfo='text',
            customdata=[w_id],
            showlegend=False,
        ))

        well_end = len(fig.data)
        group = "injection" if is_injector else "monitoring"
        trace_groups[group].extend(range(well_start, well_end))

    fig.update_layout(
        scene=dict(
            dragmode="turntable",
            xaxis_title="Easting (m)", yaxis_title="Northing (m)", zaxis_title="Depth (m)",
            bgcolor="rgb(10,15,20)",
            xaxis=dict(showgrid=True, gridcolor="rgba(255,255,255,0.1)", zeroline=False, showbackground=False),
            yaxis=dict(showgrid=True, gridcolor="rgba(255,255,255,0.1)", zeroline=False, showbackground=False),
            zaxis=dict(showgrid=True, gridcolor="rgba(255,255,255,0.1)", zeroline=False, showbackground=False),
            camera=dict(eye=dict(x=1.1, y=1.1, z=0.4)),
            aspectratio=dict(x=1, y=1, z=1.5),
        ),
        paper_bgcolor="rgb(5,8,12)",
        plot_bgcolor="rgb(5,8,12)",
        font=dict(color="white"),
        margin=dict(l=0, r=0, b=0, t=0),
        showlegend=False,
        # All Plotly hover boxes: uniform dark-grey background, white text.
        # Overrides the default behaviour where Plotly colours the box to match
        # the trace colour (cyan for INJ wells, yellow/plasma for strain markers).
        hoverlabel=dict(
            bgcolor="rgba(45,50,62,0.95)",
            bordercolor="rgba(255,255,255,0.18)",
            font=dict(color="white", size=12),
        ),
    )
    return fig, trace_groups

# ---------------------------------------------------------------------------
# Toggle overlay CSS
# ---------------------------------------------------------------------------

TOGGLE_CSS = """<style>
/* ── Legend Tooltip ── */
.legend-tooltip-container {
    position: absolute; right: 80px; top: 20px; z-index: 2000;
    cursor: help; color: #aaa; font-family: sans-serif; font-size: 16px;
    background: rgba(255,255,255,0.1); border-radius: 50%; width: 24px; height: 24px;
    display: flex; align-items: center; justify-content: center;
}
.legend-tooltip-container:hover { background: rgba(255,255,255,0.2); color: #fff; }
.legend-tooltip-text {
    visibility: hidden; width: 250px; background: rgba(50,55,65,0.96);
    color: #fff; text-align: left; border-radius: 6px; padding: 12px;
    position: absolute; z-index: 2001; top: 120%; right: 0;
    font-size: 12px; font-weight: normal; line-height: 1.4;
    border: 1px solid rgba(255,255,255,0.15); box-shadow: 0px 4px 12px rgba(0,0,0,0.5);
    opacity: 0; transition: opacity 0.2s; backdrop-filter: blur(4px);
}
.legend-tooltip-container:hover .legend-tooltip-text {
    visibility: visible; opacity: 1;
}

html, body { margin:0 !important; padding:0 !important;
             background-color:rgb(5,8,12) !important; overflow:hidden; }

/* ── Well popup — grey bg, white text, consistent with Plotly hoverlabel ── */
#well-popup {
    display:none; position:absolute; top:56px; right:12px;
    background:rgba(50,55,65,0.96); border:1px solid rgba(255,255,255,0.15);
    border-radius:8px; padding:14px 18px; z-index:3000;
    font-family:sans-serif; font-size:12px; color:#fff;
    min-width:230px; max-width:290px; backdrop-filter:blur(4px);
}
#well-popup h3 { margin:0 0 8px 0; font-size:14px; color:#ffffff; font-weight:700; }
#well-popup .row  { margin:4px 0; }
#well-popup .lbl  { color:#bbb; font-size:11px; }
#well-popup .val  { color:#ffffff; }
#well-popup .xbtn {
    position:absolute; top:8px; right:10px; cursor:pointer;
    color:#888; font-size:14px; line-height:1; border:none; background:none;
}

/* ── Toggle control panel ── */
#viz-controls {
    position:absolute; top:50px; left:12px; z-index:2000;
    background:rgba(5,10,18,0.88); border:1px solid rgba(0,255,200,0.2);
    border-radius:6px; padding:8px 12px;
    font-family:sans-serif; font-size:11px; color:#999;
    display:flex; flex-direction:column; gap:5px;
    backdrop-filter:blur(4px);
}
#viz-controls .ctrl-title {
    font-size:10px; color:#555; text-transform:uppercase;
    letter-spacing:1px; margin-bottom:3px; padding-bottom:4px;
    border-bottom:1px solid #1e2a38;
}
#viz-controls label {
    display:flex; align-items:center; gap:6px; cursor:pointer;
    color:#aaa; transition:color 0.15s;
}
#viz-controls label:hover { color:#ddd; }
#viz-controls input[type=checkbox] { accent-color:#00ffcc; cursor:pointer; }
</style>"""

# ---------------------------------------------------------------------------
# Toggle JS (3 groups: geo_zones, injection, monitoring)
# ---------------------------------------------------------------------------

def build_toggle_js(trace_groups: dict, well_meta_js: str, event_id: str) -> str:
    groups_json = json.dumps(trace_groups)
    return f"""<script>
// ── Trace groups for toggle controls ──
const TRACE_GROUPS = {groups_json};
const WELL_META    = {well_meta_js};

function getPlotEl() {{
    return document.querySelector('.js-plotly-plot');
}}

function toggleGroup(groupKey, show) {{
    var gd = getPlotEl();
    if (!gd) return;
    var indices = TRACE_GROUPS[groupKey] || [];
    if (indices.length === 0) return;
    var update = {{visible: indices.map(() => show ? true : false)}};
    Plotly.restyle(gd, update, indices);
}}

// ── Well popup ──
function showWellPopup(wellId) {{
    var m = WELL_META[wellId];
    if (!m) return;
    document.getElementById('popup-title').innerHTML = wellId + ' &mdash; ' + m.type + ' Well';
    var rows = '';
    rows += '<div class="row"><span class="lbl">Formation</span><br><span class="val">' + m.formation + '</span></div>';
    rows += '<div class="row"><span class="lbl">Fiber Depth</span><br><span class="val">' + m.depth_m.toFixed(1) + ' m</span></div>';
    if (m.type === 'Injection') {{
        rows += '<div class="row"><span class="lbl">Injection Zone</span><br><span class="val">' + (m.zone||'N/A') + '</span></div>';
        rows += '<div class="row"><span class="lbl">CO&#8322; Capacity</span><br><span class="val">' + (m.co2_t_day||'N/A') + ' t/day</span></div>';
    }} else {{
        rows += '<div class="row"><span class="lbl">Purpose</span><br><span class="val">' + (m.purpose||'Monitoring') + '</span></div>';
    }}
    rows += '<div class="row" style="margin-top:6px;"><span class="lbl">Coordinates</span><br><span class="val">' + m.lat.toFixed(6) + ', ' + m.lon.toFixed(6) + '</span></div>';
    document.getElementById('popup-body').innerHTML = rows;
    document.getElementById('well-popup').style.display = 'block';
}}

window.addEventListener('load', function() {{
    var gd = getPlotEl();
    if (!gd) return;

    // Re-assert turntable (survives iframe/Grafana context)
    Plotly.relayout(gd, {{'scene.dragmode': 'turntable'}});

    // Click → well popup (fires when label/invisible-dot is clicked)
    gd.on('plotly_click', function(evt) {{
        if (!evt || !evt.points || evt.points.length === 0) return;
        var pt = evt.points[0];
        if (pt.customdata) showWellPopup(pt.customdata);
    }});
}});
</script>"""

# ---------------------------------------------------------------------------
# Overlay HTML (title + 3-toggle panel + well popup)
# ---------------------------------------------------------------------------

def build_overlay_html(event_id: str, event_label: str, source_well: str, ts_str: str) -> str:
    title_div = (
        f"<div style='position:absolute;top:8px;left:12px;z-index:1500;"
        f"font-family:sans-serif;pointer-events:none;'>"
        f"<span style='color:#ffffff;font-size:20px;font-weight:bold;'>{event_id}</span>"
        f"&nbsp;&nbsp;<span style='color:#ffffff;font-size:18px;font-weight:600;'>{event_label}</span><br>"
        f"<span style='color:#ffffff;font-size:13px;'>Source: {source_well}"
        f"&nbsp;|&nbsp;{ts_str} UTC</span></div>"
    )

    toggle_panel = """
<div id="viz-controls">
  <div class="ctrl-title">Display Layers</div>
  <label><input type="checkbox" id="tog-inj" checked
         onchange="toggleGroup('injection', this.checked)"> 🔵 Injection Wells</label>
  <label><input type="checkbox" id="tog-mon" checked
         onchange="toggleGroup('monitoring', this.checked)"> 🟢 Monitoring Wells</label>
  <label><input type="checkbox" id="tog-geo" checked
         onchange="toggleGroup('geo_zones', this.checked)"> 🏔 Geo Layers</label>
</div>"""

    popup_div = """
<div id="well-popup">
  <button class="xbtn" onclick="document.getElementById('well-popup').style.display='none'">✕</button>
  <h3 id="popup-title">Well Details</h3>
  <div id="popup-body"></div>
</div>"""

    legend_info_div = """
<div class="legend-tooltip-container">
  ℹ️
  <span class="legend-tooltip-text">
    <b>Relative Intensity (0-1)</b><br>
    Displays the spatial distribution of an anomaly relative to its own epicenter.
    <br><br>
    <b>1.0 (Yellow):</b> The maximum acoustic strain recorded across the entire field during this specific event.
    <br><br>
    <b>Lower values:</b> The decay of the signal as it propagates away from the source or experiences geological attenuation.
  </span>
</div>"""

    return title_div + toggle_panel + popup_div + legend_info_div

# ---------------------------------------------------------------------------
# Standalone 3D HTML renderer
# ---------------------------------------------------------------------------

def create_3d_html(data, minimal=False) -> str:
    if not data:
        return "<h3>Event not found or missing data</h3>"

    fig, trace_groups = _build_3d_figure(data)

    event_label  = data['event_type'].replace('_', ' ').upper()
    ts_str       = data['created_at'].strftime('%Y-%m-%d %H:%M:%S')
    well_meta_js = build_well_js_metadata(data['wells'])

    raw_html = fig.to_html(include_plotlyjs="cdn", full_html=True)

    # Inject CSS
    raw_html = raw_html.replace("</head>", f"{TOGGLE_CSS}\n</head>")

    # Inject overlays after <body>
    overlays = build_overlay_html(data['event_id'], event_label,
                                   data['source_well_id'], ts_str)
    raw_html = raw_html.replace("<body>", f"<body>{overlays}")

    # Inject JS (toggles + popup + turntable)
    js_block = build_toggle_js(trace_groups, well_meta_js, data['event_id'])
    raw_html = raw_html.replace("</body>", js_block + "\n</body>")

    return raw_html

# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@app.get("/render/3d/{event_id}", response_class=HTMLResponse)
async def render_3d_event(event_id: str, minimal: bool = False):
    """Standalone 3D view — Grafana data link target."""
    data = get_event_data(event_id)
    if not data:
        raise HTTPException(status_code=404, detail="Event not found")
    return HTMLResponse(content=create_3d_html(data, minimal), status_code=200)

@app.get("/health")
async def health_check():
    return {"status": "ok"}
