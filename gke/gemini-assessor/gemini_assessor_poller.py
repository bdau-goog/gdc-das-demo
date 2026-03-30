#!/usr/bin/env python3
"""
Gemini LLM Event Assessor - Polling Service (V14.1 - Strategic Advisor)
Monitors CloudSQL for event updates and triggers AI assessment.
Decoupled from Edge gRPC.
"""

import sys
import os
import logging
import time
import json
import yaml
import psycopg2
import vertexai
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from vertexai.generative_models import GenerativeModel, GenerationConfig

# ============================================================================
# CONFIGURATION
# ============================================================================

CONFIG_PATH = os.getenv("ASSESSOR_CONFIG", "/config/gemini_assessor_config.yaml")

def load_config() -> dict:
    try:
        if os.path.exists(CONFIG_PATH):
            with open(CONFIG_PATH, 'r') as f:
                return yaml.safe_load(f)
        return {}
    except Exception as e:
        print(f"ERROR: Failed to load config: {e}")
        return {}

config = load_config()

# GCP Config
GCP_PROJECT = config.get('gcp', {}).get('project_id', os.getenv('GCP_PROJECT'))
GCP_LOCATION = config.get('gcp', {}).get('location', 'us-central1')

# Gemini Config
GEMINI_MODEL = config.get('gemini', {}).get('model', 'gemini-1.5-flash-001')
GEMINI_TEMPERATURE = config.get('gemini', {}).get('temperature', 0.2)
GEMINI_MAX_TOKENS = config.get('gemini', {}).get('max_output_tokens', 450)

# ============================================================================
# PROMPTS (V14.1 - The Strategic Decision Triad)
# ============================================================================

SYSTEM_CONTEXT = """You are a Strategic CCS Risk Advisor providing situational awareness to business stakeholders, investors, and regulatory liaisons for the Illinois Basin-Decatur Project (IBDP) Carbon Capture field.

The audience consists of executives, not real-time field operators. They cannot turn valves, but they direct the operations team and ensure that:
1. Carbon credits remain secure and legitimate.
2. No CO2 is escaping (Containment).
3. EPA Class VI regulations are strictly met.
4. The surrounding community is safe.

The geological context: 
- Reservoir: Mt. Simon Sandstone (~2,150m)
- Caprock: Maquoketa Shale (~1,500m)
- Overburden: Glacial Drift (0-200m)

CRITICAL RULES FOR INTERPRETING EVENTS:
You MUST map the Event Type to one of three specific Decision Postures:

1. microseismic_local -> NO IMMEDIATE ACTION — TREND ANALYSIS REQUIRED
   - Context: Expected rock settling deep in the reservoir. 
   - Warning: While a solitary event is expected, repeated spatial clustering near injection wells may precede mechanical failure. Widespread migration may indicate caprock stress.
   - Action: Prompt the stakeholder to ask the AI Chat-Bot to check for temporal/spatial trends (e.g., "Are events clustering near CCS1?").

2. microseismic_regional -> RESEARCH REQUIRED
   - Context: Ambiguous risk. Broader detection that may indicate regional caprock stress or fault activation.
   - Action: Prompt the stakeholder to ask the AI Chat-Bot to investigate caprock integrity, fault lines, or correlation with recent injection rate hikes.

3. packer_bypass, surface_casing_leak, aquifer_breach -> DEFINITE ACTION REQUIRED
   - Context: Containment threat. Mechanical or geological barriers have failed.
   - Warning: ANY leak or breach is inherently SERIOUS. Even if the duration is short (e.g., 10 seconds), do NOT downplay it. Treat short leaks as critical seal flutters or precursors to catastrophic failure that demand immediate investigation.
   - Action: Give the stakeholder a direct command to issue to operators (e.g., "Halt injection immediately, initiate mechanical integrity protocols").

EVENT DATA:
- Type: {event_type}
- Location: {source_well}
- Depth: {depth_m:.0f}m
- Magnitude: {magnitude:.2f}
- Duration (s): {duration_seconds:.0f}
"""

PROMPT_TEMPLATE = SYSTEM_CONTEXT + """
OUTPUT FORMAT (HTML):
<h3><span style="color:#4db8ff">Executive Summary</span></h3>
<p>[Clear, jargon-light explanation of the event. If it's a leak/breach, emphasize the inherent severity of the anomaly regardless of its duration or size.]</p>

<h3><span style="color:#ffffff; background-color:#333333; padding: 2px 6px; border-radius: 3px;">Decision Posture: [Insert exact Posture from rules above]</span></h3>

<h3><span style="color:#ff4d4d">Containment & Compliance Risk</span></h3>
<p>[Assess the risk to CO2 containment, public safety, and carbon credit integrity. Mention specific geological strata if relevant. State whether this jeopardizes EPA Class VI compliance.]</p>

<h3><span style="color:#00ffcc">Recommended Stakeholder Actions</span></h3>
<p>[What business or directive actions should the stakeholder take? E.g., "Direct the field team to halt injection," or "Log for routine compliance audit."]</p>

<h3><span style="color:#ffcc00">Further Research Needed (Chat-Bot Prompts)</span></h3>
<p>[Suggest specific questions the stakeholder should type into the RAG Chat-Bot to investigate further. e.g., "Query the chat assistant: 'Show me the trend of microseismic events near CCS1 over the last 72 hours'" or "Query the chat assistant: 'What is the historical failure rate of packers in this well?'"]</p>

Rules:
- Use strictly valid HTML tags as shown above.
- NO EMOJIS anywhere.
- Adopt a highly authoritative, advisory tone.
"""

# ============================================================================
# LOGGING
# ============================================================================

logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s - %(name)s - %(levelname)s - %(message)s',
    handlers=[logging.StreamHandler(sys.stdout)]
)
logger = logging.getLogger("gemini-poller")

class GeminiAssessor:
    def __init__(self):
        self.pg_conn = None
        self.vertex_initialized = False
        self._init_gcp()
        self._connect_postgres()

    def _init_gcp(self):
        try:
            logger.info(f"Initializing Vertex AI ({GCP_PROJECT}/{GCP_LOCATION})...")
            vertexai.init(project=GCP_PROJECT, location=GCP_LOCATION)
            self.vertex_initialized = True
            logger.info("✅ Vertex AI Initialized")
        except Exception as e:
            logger.error(f"❌ Failed to init Vertex AI: {e}")

    def _connect_postgres(self):
        try:
            self.pg_conn = psycopg2.connect(
                host=os.getenv("POSTGRES_HOST", "127.0.0.1"),
                database=os.getenv("POSTGRES_DB", "das_hot_store_v13"),
                user=os.getenv("POSTGRES_USER", "postgres"),
                password=os.getenv("POSTGRES_PASSWORD", "postgres")
            )
            self.pg_conn.autocommit = True
            logger.info("✅ Connected to Postgres")
        except Exception as e:
            logger.error(f"❌ Postgres connection failed: {e}")
            self.pg_conn = None

    def get_db_connection(self):
        if not self.pg_conn or self.pg_conn.closed:
            self._connect_postgres()
            self._ensure_schema()
        return self.pg_conn

    def _ensure_schema(self):
        if not self.pg_conn: return
        try:
            with self.pg_conn.cursor() as cur:
                cur.execute("""
                    ALTER TABLE anomaly_assessments 
                    ADD COLUMN IF NOT EXISTS ai_visualization_html TEXT;
                """)
        except Exception as e:
            logger.error(f"❌ Failed to ensure schema: {e}")

    def process_event(self, row):
        # row: event_id, event_type, source_well_id, data (dict), status, duration, last_ts
        event_id, event_type, source_well, data, status, db_duration, last_ts = row
        
        # We only assess if status is ACTIVE or RESOLVED
        assessment_type = "INITIAL" if status == "ACTIVE" else "POST_EVENT"
            
        logger.info(f"🤔 Processing {event_id} ({status}) -> {assessment_type}")
        
        # Extract features from JSON data
        if not data: data = {}
        magnitude = data.get('peak_magnitude', 0.0)
        depth_m = data.get('source_depth_m', 0.0)
        
        # Prioritize the physics-engine duration if available, else fallback to database insertion age
        physics_duration = data.get('total_duration_seconds')
        duration = physics_duration if physics_duration is not None else db_duration
        
        # Parse features JSON string if present
        features = {}
        if 'features' in data and isinstance(data['features'], str):
            try:
                features = json.loads(data['features'])
            except:
                pass

        # Generate Content
        try:
            prompt = PROMPT_TEMPLATE.format(
                event_type=event_type,
                source_well=source_well,
                depth_m=depth_m,
                magnitude=magnitude,
                duration_seconds=duration if duration else 0
            )

            # Optional: adjust for POST_EVENT nuances by appending a note
            if assessment_type == "POST_EVENT":
                prompt += "\nNote: This event has concluded. Frame the summary as a post-event analysis."

            model = GenerativeModel(GEMINI_MODEL)
            response = model.generate_content(
                prompt,
                generation_config=GenerationConfig(
                    temperature=GEMINI_TEMPERATURE,
                    max_output_tokens=GEMINI_MAX_TOKENS
                )
            )
            
            assessment_text = response.text
            tokens_used = response.usage_metadata.candidates_token_count
            
            self.write_assessment(event_id, assessment_text, tokens_used)
            logger.info(f"✅ Generated {assessment_type} for {event_id}")

        except Exception as e:
            logger.error(f"❌ Generation failed for {event_id}: {e}")

    def write_assessment(self, event_id, text, tokens, visualization_html=None):
        conn = self.get_db_connection()
        if not conn: return
        try:
            with conn.cursor() as cur:
                if visualization_html:
                    cur.execute("""
                        INSERT INTO anomaly_assessments (
                            event_id, ai_assessment, ai_assessment_timestamp, 
                            model_used, tokens_used, ai_visualization_html
                        ) VALUES (%s, %s, NOW(), %s, %s, %s)
                        ON CONFLICT (event_id) DO UPDATE SET
                            ai_assessment = EXCLUDED.ai_assessment,
                            ai_assessment_timestamp = NOW(),
                            model_used = EXCLUDED.model_used,
                            tokens_used = anomaly_assessments.tokens_used + EXCLUDED.tokens_used,
                            ai_visualization_html = EXCLUDED.ai_visualization_html,
                            assessment_version = anomaly_assessments.assessment_version + 1
                    """, (event_id, text, GEMINI_MODEL, tokens, visualization_html))
                else:
                    cur.execute("""
                        INSERT INTO anomaly_assessments (
                            event_id, ai_assessment, ai_assessment_timestamp, 
                            model_used, tokens_used
                        ) VALUES (%s, %s, NOW(), %s, %s)
                        ON CONFLICT (event_id) DO UPDATE SET
                            ai_assessment = EXCLUDED.ai_assessment,
                            ai_assessment_timestamp = NOW(),
                            model_used = EXCLUDED.model_used,
                            tokens_used = anomaly_assessments.tokens_used + EXCLUDED.tokens_used,
                            assessment_version = anomaly_assessments.assessment_version + 1
                    """, (event_id, text, GEMINI_MODEL, tokens))
        except Exception as e:
            logger.error(f"❌ DB Write failed: {e}")

    def run(self):
        logger.info("🚀 Gemini Assessor Polling Service Started (Sequential Processing)")
        
        while True:
            try:
                conn = self.get_db_connection()
                if not conn:
                    time.sleep(5)
                    continue

                with conn.cursor() as cur:
                    # Query logic:
                    # 1. Active events with NO assessment yet, but only after a 10-second
                    #    stabilisation window. This gives the physics engine time to
                    #    populate event_type, peak_magnitude, and duration before the
                    #    LLM sees the data — preventing "benign" initial reads on
                    #    packer_bypass / surface_casing_leak / aquifer_breach events.
                    # 2. Active events whose data has changed since last assessment AND
                    #    at least 30s have passed → re-assess with fresh data so that
                    #    high-severity events are never stuck with a stale assessment
                    #    while still active.
                    # 3. Resolved events that lack a POST_EVENT summary or whose data
                    #    was updated after the last assessment.
                    cur.execute("""
                        SELECT e.event_id, e.event_type, e.source_well_id, e.data, e.status, 
                               EXTRACT(EPOCH FROM (NOW() - e.created_at)) as duration,
                               a.ai_assessment_timestamp
                        FROM hot_events e
                        LEFT JOIN anomaly_assessments a ON e.event_id = a.event_id
                        WHERE 
                            (e.status = 'ACTIVE' AND (
                                (a.ai_assessment_timestamp IS NULL
                                 AND EXTRACT(EPOCH FROM (NOW() - e.created_at)) > 10)
                                OR (
                                    a.ai_assessment_timestamp IS NOT NULL
                                    AND a.ai_assessment_timestamp < e.updated_at
                                    AND NOW() - a.ai_assessment_timestamp > INTERVAL '30 seconds'
                                )
                            ))
                            OR
                            (e.status = 'RESOLVED' AND (
                                a.ai_assessment_timestamp IS NULL 
                                OR a.ai_assessment_timestamp < e.updated_at
                            ))
                    """)
                    rows = cur.fetchall()
                    
                    if rows:
                        logger.info(f"Found {len(rows)} events needing assessment")
                        for row in rows:
                            # Process sequentially to avoid psycopg2 connection ThreadPool contention
                            self.process_event(row)
            
            except Exception as e:
                logger.error(f"Polling loop error: {e}")
                if self.pg_conn:
                    self.pg_conn.close()
                    self.pg_conn = None
            
            time.sleep(1)

if __name__ == '__main__':
    assessor = GeminiAssessor()
    assessor.run()