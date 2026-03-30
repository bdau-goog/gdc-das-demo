"""
DAS Web UI — FastAPI Service
Phase 1: Data API (all endpoints).
Phase 2: Full dashboard served from dashboard.html.
Phase 3: /api/chat — Vertex AI RAG + Text-to-SQL + SSE streaming.
v1.30 — Context-aware chat: pre-fetched event context, field-wide status,
         event-type domain lookup, and client-supplied conversation history
         all injected into the synthesis prompt for grounded, conversational AI.
"""

import json
import logging
import re
import yaml
import os
import queue as sync_queue
import threading
from contextlib import contextmanager
from typing import Optional

import psycopg2
import psycopg2.extras
from psycopg2.pool import ThreadedConnectionPool
from fastapi import FastAPI, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import HTMLResponse, JSONResponse
from pydantic import BaseModel
from sse_starlette.sse import EventSourceResponse

# ============================================================================
# APPLICATION SETUP
# ============================================================================

app = FastAPI(
    title="DAS Web UI",
    description="GDC Carbon Sequestration Monitoring — Web Interface with RAG Chat",
    version="1.30.0",
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
logger = logging.getLogger("das-web-ui")

# ============================================================================
# CONFIGURATION
# ============================================================================

DB_HOST = os.getenv("DB_HOST", "127.0.0.1")
DB_PORT = os.getenv("DB_PORT", "5432")
DB_NAME = os.getenv("DB_NAME", "das_hot_store_v13")
DB_USER = os.getenv("DB_USER", "postgres")

PLOTLY_VISUALIZER_URL = os.getenv("PLOTLY_VISUALIZER_URL", "http://34.72.14.74").rstrip("/")

GCP_PROJECT     = os.getenv("GCP_PROJECT",     "das-demo-tf")
GCP_LOCATION    = os.getenv("GCP_LOCATION",    "us-central1")
RAG_LOCATION    = os.getenv("RAG_LOCATION",    "us-west1")
GEMINI_MODEL    = os.getenv("GEMINI_MODEL",    "gemini-2.5-flash")
RAG_CORPUS_NAME = os.getenv("RAG_CORPUS_NAME", "")

_DASHBOARD_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dashboard.html")

# ============================================================================
# EVENT-TYPE DOMAIN CONTEXT (static lookup — injected per event type)
# ============================================================================

EVENT_TYPE_CONTEXT = {
    "surface_casing_leak": (
        "A surface casing leak indicates CO\u2082 bypassing the production casing through tubing "
        "connections, corroded casing, or failed cement — detected as a sustained acoustic signal "
        "at shallow depth (~10m). Under EPA Class VI rules, confirmed casing/tubing failure is a "
        "reportable integrity violation requiring immediate remediation and potential stop-work order."
    ),
    "aquifer_breach": (
        "An aquifer breach indicates cross-formational fluid migration toward an Underground Source "
        "of Drinking Water (USDW). This is the highest-consequence event category under the UIC "
        "Class VI programme — emergency notification to EPA and Illinois EPA is required within "
        "24 hours of confirmed detection."
    ),
    "packer_bypass": (
        "A packer bypass indicates sustained pressure loss through a failed downhole packer seal, "
        "allowing CO\u2082 to migrate along the annular space outside the production tubing. "
        "Manifests as a sustained acoustic signal across multiple depth zones of the injection well. "
        "Requires downhole remediation and integrity test before resuming injection."
    ),
    "microseismic_local": (
        "A local microseismic event is a point-source seismic burst (spherical wave) from discrete "
        "fracture slip near the injection well — normal during pressure cycling. Illinois EPA mandates "
        "stop-work if magnitude exceeds ML 3.0 (approximately 31.6 \u00b5\u03b5 at sensor). "
        "Single-well detection with rapid amplitude falloff across monitoring array."
    ),
    "microseismic_regional": (
        "A regional microseismic event is a far-field plane wave illuminating the full DAS fiber "
        "array simultaneously. Originates outside the storage formation (tectonic or industrial). "
        "Not directly caused by injection operations but must be logged per site MRV plan "
        "requirements and correlated with the regional seismic network."
    ),
}

# ============================================================================
# DATABASE POOL
# ============================================================================

def get_db_password() -> str:
    pwd_file = "/secrets/db/password"
    if os.path.exists(pwd_file):
        with open(pwd_file) as f:
            return f.read().strip()
    return os.getenv("DB_PASS", "postgres")


db_pool: Optional[ThreadedConnectionPool] = None
_vertex_ready = False
_rag_region_lock = threading.Lock()


@app.on_event("startup")
def startup_event():
    global db_pool, _vertex_ready

    try:
        db_pool = ThreadedConnectionPool(
            minconn=2,
            maxconn=10,
            host=DB_HOST,
            port=int(DB_PORT),
            dbname=DB_NAME,
            user=DB_USER,
            password=get_db_password(),
        )
        logger.info("DB pool initialized")
    except Exception as e:
        logger.error(f"DB pool init failed: {e}")

    if GCP_PROJECT:
        try:
            import vertexai
            vertexai.init(project=GCP_PROJECT, location=GCP_LOCATION)
            _vertex_ready = True
            logger.info(f"Vertex AI initialized: project={GCP_PROJECT} location={GCP_LOCATION} model={GEMINI_MODEL}")
        except Exception as e:
            logger.warning(f"Vertex AI init failed (chat will degrade gracefully): {e}")


@app.on_event("shutdown")
def shutdown_event():
    if db_pool:
        db_pool.closeall()
        logger.info("DB pool closed")


@contextmanager
def get_db_connection():
    if not db_pool:
        raise RuntimeError("DB pool not initialized")
    conn = db_pool.getconn()
    try:
        yield conn
    finally:
        try:
            conn.rollback()
        except Exception:
            pass
        db_pool.putconn(conn)


# ============================================================================
# DASHBOARD
# ============================================================================

@app.get("/", response_class=HTMLResponse)
async def index():
    with open(_DASHBOARD_PATH) as f:
        return HTMLResponse(content=f.read())


@app.get("/api/config")
async def get_config():
    return {
        "plotly_url":          PLOTLY_VISUALIZER_URL,
        "refresh_interval_ms": 10000,
    }


@app.get("/api/demo-prompts")
async def get_demo_prompts():
    """
    Returns the pre-loaded chatbot questions shown in the 💡 cheat sheet popup.
    Reads from the 'demo_prompts' key in the prompts ConfigMap
    (gke/das-web-ui/k8s/base/prompts.yaml). Updating the ConfigMap and running
    'kubectl apply -k' changes the prompts without an image rebuild.
    Falls back to an empty list if the key is absent.
    """
    prompts = _load_prompts()
    return {"prompts": prompts.get("demo_prompts", [])}


# ============================================================================
# DATA ENDPOINTS
# ============================================================================

@app.get("/api/metrics")
async def get_metrics():
    try:
        with get_db_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute("""
                SELECT
                    MAX(CASE WHEN service_name='go_simulator'
                                  AND metric_name='total_data_generated_gb'
                             THEN value END) AS edge_gb,
                    MAX(CASE WHEN service_name='go_analyzer'
                                  AND metric_name='data_sent_cloud_gb'
                             THEN value END) AS cloud_gb,
                    MAX(CASE WHEN service_name='go_simulator'
                                  AND metric_name='messages_per_second'
                             THEN value END) AS sim_rate,
                    MAX(CASE WHEN service_name='go_simulator'
                                  AND metric_name='total_messages_generated'
                             THEN value END) AS sim_total_msgs
                FROM current_metrics
            """)
            row      = cur.fetchone()
            edge_gb  = float(row["edge_gb"]  or 0.0)
            cloud_gb = float(row["cloud_gb"] or 0.0)
            denom    = max(edge_gb, 1e-9)
            reduction_pct = round((1.0 - cloud_gb / denom) * 100.0, 6)
            # $0.50/GB enterprise cellular/satellite transfer (conservative blended rate for
            # remote/industrial field sites) + $0.023/GB/month GCS Standard Storage
            # (actual GCS pricing as of 2026; previous $0.20 was ~10x actual).
            savings_usd   = round((edge_gb - cloud_gb) * (0.50 + 0.023), 2)

            sim_rate       = float(row["sim_rate"]       or 0.0)
            sim_total_msgs = int(row["sim_total_msgs"]   or 0)

            cur.execute("SELECT COUNT(*) AS cnt FROM hot_events WHERE status = 'ACTIVE'")
            events_active = cur.fetchone()["cnt"]
            cur.execute("SELECT COUNT(*) AS cnt FROM hot_events")
            events_detected = cur.fetchone()["cnt"]

            return {
                "edge_gb":         round(edge_gb, 3),
                "cloud_gb":        round(cloud_gb, 3),
                "reduction_pct":   reduction_pct,
                "savings_usd":     savings_usd,
                "sim_rate":        round(sim_rate, 1),
                "sim_total_msgs":  sim_total_msgs,
                "events_active":   events_active,
                "events_detected": events_detected,
            }
    except Exception as e:
        logger.error(f"/api/metrics error: {e}")
        raise HTTPException(status_code=500, detail=str(e))


@app.get("/api/events/latest")
async def get_latest_event():
    try:
        with get_db_connection() as conn:
            cur = conn.cursor()
            cur.execute("SELECT event_id FROM hot_events ORDER BY created_at DESC LIMIT 1")
            row = cur.fetchone()
            return {"event_id": row[0] if row else None}
    except Exception as e:
        logger.error(f"/api/events/latest error: {e}")
        raise HTTPException(status_code=500, detail=str(e))


@app.get("/api/events")
async def get_events():
    try:
        with get_db_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute("""
                SELECT
                    event_id,
                    created_at,
                    GREATEST(0, EXTRACT(EPOCH FROM (
                        CASE WHEN status = 'RESOLVED' THEN updated_at ELSE NOW() END
                        - created_at
                    ))::INTEGER)                              AS duration_s,
                    event_type,
                    source_well_id,
                    COALESCE((data->>'wells_affected_count')::INTEGER, 1) AS wells_count,
                    status
                FROM hot_events
                ORDER BY created_at DESC
                LIMIT 50
            """)
            rows = cur.fetchall()
        result = []
        for r in rows:
            r = dict(r)
            r["created_at"] = r["created_at"].isoformat() if r["created_at"] else None
            result.append(r)
        return {"events": result}
    except Exception as e:
        logger.error(f"/api/events error: {e}")
        raise HTTPException(status_code=500, detail=str(e))


@app.get("/api/assessment/{event_id}")
async def get_assessment(event_id: str, detail: str = "full"):
    """Returns Gemini HTML assessment for a specific event. Null if not yet assessed."""
    try:
        with get_db_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute("""
                SELECT ai_assessment, model_used, created_at
                FROM anomaly_assessments
                WHERE event_id = %s
                ORDER BY created_at DESC
                LIMIT 1
            """, (event_id,))
            row = cur.fetchone()
        if not row:
            return {"assessment": None, "model_used": None, "created_at": None}

        assessment_html = row["ai_assessment"]

        if detail in ["short", "terse"] and _vertex_ready and assessment_html:
            try:
                from vertexai.generative_models import GenerativeModel, GenerationConfig
                model = GenerativeModel(GEMINI_MODEL)
                prompt = (
                    "You are a technical editor summarising a Gemini AI assessment for a carbon "
                    "sequestration field event. Produce a condensed version that uses the EXACT "
                    "SAME HTML STRUCTURE as the original, but with 1-2 sentences per section.\n\n"
                    "Output this exact structure — no other sections:\n"
                    "<h3>Decision Posture: [COPY THE EXACT POSTURE PHRASE FROM THE ORIGINAL — "
                    "e.g. 'DEFINITE ACTION REQUIRED' or 'RESEARCH REQUIRED' or 'MONITORING ONLY']</h3>\n"
                    "<p>[1 sentence explaining why this posture was assigned.]</p>\n"
                    "<h3>Event Summary</h3>\n"
                    "<p>[1-2 sentences: event type, source well by canonical IBDP name "
                    "(CCS1/CCS2/CCS5/VW1/VW2/VW4/VW5/GM1), severity, depth if available.]</p>\n"
                    "<h3>Risk & Recommended Action</h3>\n"
                    "<p>[1-2 sentences combining the key risk finding and the immediate recommended "
                    "action from the original.]</p>\n\n"
                    "Rules:\n"
                    "- Copy the Decision Posture phrase EXACTLY as it appears in the original.\n"
                    "- Use only plain HTML. No markdown. No additional <h3> sections.\n"
                    "- Do NOT include a 'Further Research Needed' section.\n"
                    "- Well names: ONLY use CCS1, CCS2, CCS5, VW1, VW2, VW4, VW5, or GM1. "
                    "Never INJ-01, INJ-02, INJ-03, MON-01, MON-02, MON-03, or any legacy alias.\n\n"
                    "Original assessment to summarise:\n\n"
                    + assessment_html
                )
                resp = model.generate_content(
                    prompt,
                    generation_config=GenerationConfig(temperature=0.1, max_output_tokens=2048),
                )
                if resp.text:
                    assessment_html = resp.text.strip()
            except Exception as e:
                logger.warning(f"Failed to dynamically summarize assessment: {e}")

        return {
            "assessment": assessment_html,
            "model_used": row["model_used"],
            "created_at": row["created_at"].isoformat() if row["created_at"] else None,
        }
    except Exception as e:
        logger.error(f"/api/assessment/{event_id} error: {e}")
        raise HTTPException(status_code=500, detail=str(e))


# ============================================================================
# PHASE 3 — CHAT ENGINE INTERNALS
# ============================================================================

def _load_prompts():
    """Load prompts from ConfigMap with fallbacks."""
    prompts = {
        "schema_context": """You have read-only access to a Postgres database (das_hot_store_v13) for a
carbon-sequestration Distributed Acoustic Sensing (DAS) monitoring system.

Schema:
  hot_events(event_id TEXT PRIMARY KEY, event_type TEXT, source_well_id TEXT, status TEXT, data JSONB)
  event_detections(detection_id TEXT PRIMARY KEY, event_id TEXT, well_id TEXT,
                   detected_magnitude FLOAT, peak_depth_m FLOAT, distance_from_source_m FLOAT)
  well_definitions(well_id TEXT PRIMARY KEY, well_type TEXT, location JSONB)
  anomaly_assessments(id SERIAL, event_id TEXT, ai_assessment TEXT, created_at TIMESTAMPTZ)
  current_metrics(service_name TEXT, metric_name TEXT, value FLOAT, updated_at TIMESTAMPTZ)

Rules:
- Generate ONLY a single SELECT statement. No DML/DDL.
- Return ONLY raw SQL.
- DO NOT invent well names. Valid wells: CCS1, CCS2, CCS5, VW1, VW2, VW4, VW5, GM1.
""",
        "event_hint": "\nThe user is viewing event_id={event_id!r}. If the user asks specifically about this event, filter by event_id. For general/trend questions, do NOT filter by event_id.\n",
        "synthesis_prompt": """You are a Staff Engineer specialising in Distributed Acoustic Sensing (DAS) and carbon sequestration monitoring.
Respond as this expert. Be precise, concise, and authoritative. Use plain prose.

CRITICAL CONSTRAINTS:
- Focus on the Illinois Basin-Decatur Project (IBDP). Reference Mt. Simon Sandstone and Eau Claire.
- Well naming — STRICT: NEVER use INJ-01/02/03 or MON-01/02/03/04/09. ALWAYS use CCS1, CCS2, CCS5, VW1, VW2, VW4, VW5, GM1.
- Do not invent incidents. Rely only on provided data.""",
        "demo_prompts": [],
    }
    try:
        if os.path.exists("/app/config/prompts.yaml"):
            with open("/app/config/prompts.yaml", "r") as f:
                loaded = yaml.safe_load(f)
                if loaded:
                    prompts.update(loaded)
    except Exception as e:
        logger.error(f"Failed to load prompts.yaml: {e}")
    return prompts


def _fetch_event_context(event_id: str) -> dict:
    """
    Pre-fetch comprehensive event data for the chat synthesis prompt.
    Runs 3 deterministic SQL queries (no LLM involved) to ensure Gemini
    always has full event details when an event is in context.
    Returns {} on any failure — chat degrades gracefully.
    """
    if not event_id or not db_pool:
        return {}
    try:
        with get_db_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

            cur.execute("""
                SELECT event_id, event_type, source_well_id, status,
                       created_at, updated_at, data,
                       GREATEST(0, EXTRACT(EPOCH FROM (
                           COALESCE(updated_at, NOW()) - created_at
                       ))::INTEGER) AS duration_s
                FROM hot_events WHERE event_id = %s
            """, (event_id,))
            event_row = cur.fetchone()
            if not event_row:
                return {}
            event_row = dict(event_row)
            for k in ('created_at', 'updated_at'):
                if event_row.get(k) and hasattr(event_row[k], 'isoformat'):
                    event_row[k] = event_row[k].isoformat()

            cur.execute("""
                SELECT d.well_id, d.detected_magnitude, d.peak_depth_m,
                       d.distance_from_source_m, w.well_type
                FROM event_detections d
                LEFT JOIN well_definitions w ON w.well_id = d.well_id
                WHERE d.event_id = %s
                ORDER BY d.detected_magnitude DESC NULLS LAST
            """, (event_id,))
            detections = [dict(r) for r in (cur.fetchall() or [])]

            cur.execute("""
                SELECT ai_assessment FROM anomaly_assessments
                WHERE event_id = %s ORDER BY created_at DESC LIMIT 1
            """, (event_id,))
            assess_row = cur.fetchone()
            assessment_text = ""
            if assess_row and assess_row["ai_assessment"]:
                raw = re.sub(r'<[^>]+>', ' ', assess_row["ai_assessment"])
                assessment_text = re.sub(r'\s+', ' ', raw).strip()[:1200]

        logger.info(f"_fetch_event_context OK: event={event_id}, detections={len(detections)}")
        return {
            "event": event_row,
            "detections": detections,
            "assessment_summary": assessment_text,
        }
    except Exception as e:
        logger.warning(f"_fetch_event_context failed (non-fatal): {e}")
        return {}


def _fetch_field_status() -> dict:
    """
    Fetch field-wide situational awareness for the synthesis prompt.
    Provides the last 10 events and 24h aggregate counts regardless of
    which event (if any) the user has selected.
    Returns {} on failure — chat degrades gracefully.
    """
    if not db_pool:
        return {}
    try:
        with get_db_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

            cur.execute("""
                SELECT event_type, source_well_id, status, created_at,
                       COALESCE((data->>'wells_affected_count')::INTEGER, 1) AS wells_detecting,
                       GREATEST(0, EXTRACT(EPOCH FROM (
                           COALESCE(updated_at, NOW()) - created_at
                       ))::INTEGER) AS duration_s
                FROM hot_events
                ORDER BY created_at DESC LIMIT 10
            """)
            recent = []
            for r in (cur.fetchall() or []):
                r = dict(r)
                if r.get('created_at') and hasattr(r['created_at'], 'isoformat'):
                    r['created_at'] = r['created_at'].isoformat()
                recent.append(r)

            cur.execute("""
                SELECT h.event_type,
                       COUNT(DISTINCT h.event_id) AS event_count,
                       ROUND(COALESCE(MAX(d.detected_magnitude), 0)::numeric, 2) AS max_magnitude
                FROM hot_events h
                LEFT JOIN event_detections d ON d.event_id = h.event_id
                WHERE h.created_at > NOW() - INTERVAL '24 hours'
                GROUP BY h.event_type
                ORDER BY event_count DESC
            """)
            aggregates = [dict(r) for r in (cur.fetchall() or [])]

        logger.info(f"_fetch_field_status OK: {len(recent)} recent, {len(aggregates)} types")
        return {"recent_events": recent, "aggregates": aggregates}
    except Exception as e:
        logger.warning(f"_fetch_field_status failed (non-fatal): {e}")
        return {}


def _run_text_to_sql(question: str, event_id: Optional[str]) -> dict:
    if not _vertex_ready:
        return {"sql": None, "rows": [], "error": "Vertex AI not initialized"}
    try:
        from vertexai.generative_models import GenerativeModel, GenerationConfig

        prompts = _load_prompts()
        event_hint = (
            prompts["event_hint"].format(event_id=event_id)
            if event_id else ""
        )
        sql_prompt = (
            f"{prompts['schema_context']}"
            f"{event_hint}"
            f"\nUser question: {question}\n\n"
            "Generate a single SQL SELECT query to answer this question:"
        )

        model = GenerativeModel(GEMINI_MODEL)
        sql_resp = model.generate_content(
            sql_prompt,
            generation_config=GenerationConfig(temperature=0.0, max_output_tokens=512),
        )
        raw_sql = sql_resp.text.strip()

        if raw_sql.startswith("```"):
            lines = raw_sql.split("\n")
            if lines[0].startswith("```"): lines = lines[1:]
            if lines and lines[-1].startswith("```"): lines = lines[:-1]
            raw_sql = "\n".join(lines).strip()

        if raw_sql == "NO_SQL" or not raw_sql.upper().lstrip().startswith("SELECT"):
            return {"sql": None, "rows": [], "error": None}

        with get_db_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute("SET LOCAL default_transaction_read_only = on")
            cur.execute(raw_sql)
            rows_raw = cur.fetchall() or []
            rows = []
            for row in rows_raw:
                r = {}
                for k, v in dict(row).items():
                    if hasattr(v, "isoformat"):
                        r[k] = v.isoformat()
                    elif isinstance(v, (str, int, float, bool, type(None))):
                        r[k] = v
                    else:
                        r[k] = str(v)
                rows.append(r)

        logger.info(f"Text-to-SQL OK: {len(rows)} rows, sql={raw_sql[:80]!r}")
        return {"sql": raw_sql, "rows": rows, "error": None}

    except Exception as e:
        logger.warning(f"Text-to-SQL failed (non-fatal): {e}")
        return {"sql": None, "rows": [], "error": str(e)}


def _run_rag_retrieval(question: str) -> list:
    if not _vertex_ready or not RAG_CORPUS_NAME:
        return []
    try:
        import vertexai
        from vertexai.preview import rag

        with _rag_region_lock:
            if RAG_LOCATION != GCP_LOCATION:
                vertexai.init(project=GCP_PROJECT, location=RAG_LOCATION)
            response = rag.retrieval_query(
                rag_resources=[rag.RagResource(rag_corpus=RAG_CORPUS_NAME)],
                text=question,
                rag_retrieval_config=rag.RagRetrievalConfig(top_k=5),
            )
            if RAG_LOCATION != GCP_LOCATION:
                vertexai.init(project=GCP_PROJECT, location=GCP_LOCATION)

        chunks = [
            ctx.text.strip()
            for ctx in response.contexts.contexts
            if ctx.text and ctx.text.strip()
        ]
        logger.info(f"RAG retrieval OK: {len(chunks)} chunks from {RAG_LOCATION}")
        return chunks
    except Exception as e:
        logger.warning(f"RAG retrieval failed (non-fatal): {e}")
        try:
            if RAG_LOCATION != GCP_LOCATION:
                import vertexai
                vertexai.init(project=GCP_PROJECT, location=GCP_LOCATION)
        except Exception:
            pass
        return []


def _build_synthesis_prompt(
    question: str,
    event_id: Optional[str],
    sql_result: dict,
    rag_chunks: list,
    event_context: dict = None,
    field_status: dict = None,
    history: list = None,
) -> str:
    prompts = _load_prompts()
    parts = [prompts["synthesis_prompt"], ""]

    if history:
        parts += ["--- CONVERSATION HISTORY ---"]
        for turn in history[-6:]:
            role = "User" if turn.get("role") == "user" else "Assistant"
            text = str(turn.get("text", ""))[:600].strip()
            if text:
                parts.append(f"{role}: {text}")
        parts += ["---", ""]

    if field_status and field_status.get("recent_events"):
        parts += ["--- FIELD STATUS (last 10 events) ---"]
        for ev in field_status["recent_events"]:
            ts = (ev.get("created_at") or "")[:16]
            status = ev.get("status", "?")
            etype = ev.get("event_type", "?")
            well = ev.get("source_well_id", "?")
            wells = ev.get("wells_detecting", 1)
            dur = ev.get("duration_s", 0)
            parts.append(f"  {status:10s}  {etype:25s}  {well:6s}  {wells} wells  {dur//60}m{dur%60}s  ({ts})")
        if field_status.get("aggregates"):
            parts.append("24-hour summary by type:")
            for ag in field_status["aggregates"]:
                parts.append(
                    f"  {ag.get('event_type','?'):25s}  count={ag.get('event_count',0)}  "
                    f"max_magnitude={ag.get('max_magnitude','-')} \u00b5\u03b5"
                )
        parts += ["---", ""]
    elif not field_status or not field_status.get("recent_events"):
        parts += ["(No events in database yet — monitoring pipeline may be initializing.)", ""]

    if event_context and event_context.get("event"):
        ev = event_context["event"]
        etype = ev.get("event_type", "unknown")
        duration_s = int(ev.get("duration_s") or 0)
        parts += ["--- CURRENT EVENT CONTEXT (live Postgres data) ---"]
        parts.append(f"Event ID  : {ev.get('event_id','?')}")
        parts.append(f"Type      : {etype}")
        parts.append(f"Source    : {ev.get('source_well_id','?')}")
        parts.append(f"Status    : {ev.get('status','?')}")
        parts.append(f"Duration  : {duration_s//60}m {duration_s%60}s")

        detections = event_context.get("detections") or []
        if detections:
            parts.append(f"Detections ({len(detections)} wells):")
            for d in detections:
                mag = f"{float(d.get('detected_magnitude') or 0):.2f} \u00b5\u03b5"
                depth = f"{float(d.get('peak_depth_m') or 0):.0f}m" if d.get('peak_depth_m') else ""
                dist = f"{float(d.get('distance_from_source_m') or 0):.0f}m from source" if d.get('distance_from_source_m') else ""
                wtype = d.get('well_type') or ''
                parts.append(f"  {d.get('well_id','?'):6s} ({wtype:10s}) — {mag}  {depth}  {dist}")

        if etype in EVENT_TYPE_CONTEXT:
            parts.append("Domain context:")
            parts.append(f"  {EVENT_TYPE_CONTEXT[etype]}")

        if event_context.get("assessment_summary"):
            parts.append("Gemini Assessment Summary (excerpt):")
            parts.append(f"  {event_context['assessment_summary']}")

        parts += ["---", ""]

    elif event_id:
        parts += [f"Context: the user is viewing event_id={event_id!r}. (Event detail unavailable — DB may be unreachable.)", ""]

    if sql_result.get("rows"):
        parts += [
            "--- LIVE DATABASE RESULTS ---",
            f"Query: {sql_result['sql']}",
            f"Returned {len(sql_result['rows'])} row(s):",
            json.dumps(sql_result["rows"][:20], indent=2),
            "",
        ]
    elif sql_result.get("error"):
        parts += [f"(Live data query failed: {sql_result['error']})", ""]
    elif sql_result.get("sql") is not None:
        parts += [
            f"(Live query returned 0 rows for: {str(sql_result.get('sql',''))[:120]}. "
            "The database may not yet contain events matching this question.)",
            "",
        ]

    if rag_chunks:
        parts += ["--- REFERENCE DOCUMENTS (Vertex AI RAG Corpus) ---"]
        for i, chunk in enumerate(rag_chunks, 1):
            parts.append(f"[{i}] {chunk}")
        parts.append("")

    parts += [f"User question: {question}"]
    return "\n".join(parts)


# ============================================================================
# CHAT ENDPOINT
# ============================================================================

class ChatRequest(BaseModel):
    message: str
    event_id: Optional[str] = None
    history: list = []


@app.post("/api/chat")
async def chat(request: ChatRequest, req: Request):
    import asyncio

    if not _vertex_ready:
        async def _fallback():
            yield {"data": f"Gemini chat not configured. Model target: {GEMINI_MODEL}."}
            yield {"event": "done", "data": ""}
        return EventSourceResponse(_fallback())

    async def token_stream():
        loop = asyncio.get_event_loop()

        sql_future = loop.run_in_executor(
            None, _run_text_to_sql, request.message, request.event_id
        )
        rag_future = loop.run_in_executor(
            None, _run_rag_retrieval, request.message
        )
        field_future = loop.run_in_executor(
            None, _fetch_field_status
        )

        if request.event_id:
            evt_future = loop.run_in_executor(
                None, _fetch_event_context, request.event_id
            )
            sql_result, rag_chunks, field_status, event_context = await asyncio.gather(
                sql_future, rag_future, field_future, evt_future
            )
        else:
            sql_result, rag_chunks, field_status = await asyncio.gather(
                sql_future, rag_future, field_future
            )
            event_context = {}

        prompt = _build_synthesis_prompt(
            question=request.message,
            event_id=request.event_id,
            sql_result=sql_result,
            rag_chunks=rag_chunks,
            event_context=event_context,
            field_status=field_status,
            history=request.history,
        )

        q: sync_queue.Queue = sync_queue.Queue()

        def _gemini_worker():
            try:
                from vertexai.generative_models import GenerativeModel, GenerationConfig
                model = GenerativeModel(GEMINI_MODEL)
                config = GenerationConfig(temperature=0.2, max_output_tokens=2048)
                for chunk in model.generate_content(prompt, generation_config=config, stream=True):
                    if chunk.text:
                        q.put(("token", chunk.text))
                q.put(("done", None))
            except Exception as exc:
                logger.error(f"Gemini streaming error: {exc}")
                q.put(("error", str(exc)))

        worker = threading.Thread(target=_gemini_worker, daemon=True)
        worker.start()

        while True:
            if await req.is_disconnected():
                logger.info("Chat SSE client disconnected")
                break
            try:
                kind, data = await asyncio.to_thread(q.get, True, 0.1)
            except sync_queue.Empty:
                continue

            if kind == "token":
                yield {"data": data}
            elif kind == "done":
                yield {"event": "done", "data": ""}
                break
            elif kind == "error":
                yield {"event": "error", "data": data}
                break

        worker.join(timeout=5)

    return EventSourceResponse(token_stream())


# ============================================================================
# HEALTH CHECK
# ============================================================================

@app.get("/health")
async def health():
    return {
        "status":       "ok",
        "service":      "das-web-ui",
        "version":      "1.30.0",
        "vertex_ready": _vertex_ready,
        "gemini_model": GEMINI_MODEL,
        "rag_corpus":   RAG_CORPUS_NAME or "(not configured)",
    }
