#!/usr/bin/env python3
"""
Gemini LLM Event Assessor - gRPC Service (V2 - Stakeholder Focus)
Three-phase assessment system for CCS field stakeholders.
"""

import sys
import os
import logging
import grpc
import time
import json
import yaml
from concurrent import futures
from datetime import datetime, timezone

# Add proto generated path
sys.path.append(os.path.join(os.path.dirname(__file__), 'proto_generated'))
import das_assessment_pb2
import das_assessment_pb2_grpc

import psycopg2
import vertexai
from vertexai.generative_models import GenerativeModel, GenerationConfig

# ============================================================================
# CONFIGURATION
# ============================================================================

CONFIG_PATH = os.getenv("ASSESSOR_CONFIG", "/config/gemini_assessor_config.yaml")
GRPC_PORT = int(os.getenv("GRPC_PORT", 50051))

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
GEMINI_MAX_TOKENS = config.get('gemini', {}).get('max_output_tokens', 350)

# ============================================================================
# PROMPT TEMPLATES (V2 - Stakeholder Focus)
# ============================================================================

DEFAULT_PROMPT_INITIAL = """You are providing situational awareness to CCS field stakeholders.

AUDIENCE: Energy industry executives.

EVENT DETECTION:
- Type: {event_type}
- Location: {source_well}
- Depth: {depth_m:.0f}m
- Magnitude: {magnitude:.2f}
- Wells Detecting: {wells_count}

OUTPUT FORMAT (Markdown):
**EXECUTIVE SUMMARY:** [2-3 sentences describing exactly what happened in plain English. State the event type, location, and immediate physical implication.]

**SEVERITY:** [IMMEDIATE ACTION / INVESTIGATION NEEDED / ROUTINE MONITORING / NORMAL OPERATIONS]

**CONTAINMENT:** [State clearly if the injection zone is secure.]

**OPERATIONAL PROTOCOLS:** [What is the system doing? e.g. "Auto-shut-in triggered" or "Monitoring continues".]

**COMPLIANCE:** [EPA Class VI reporting requirements.]

Rules:
- NO EMOJIS anywhere.
- NO MARKDOWN HEADERS (like ## or ###).
- Use bold keys (e.g. **SEVERITY:**).
- Keep it professional, concise, and direct.
"""

DEFAULT_PROMPT_MID_EVENT = """You are providing a status update to CCS field stakeholders.

AUDIENCE: Energy industry executives.

EVENT STATUS:
- Type: {event_type}
- Duration: {duration_seconds:.0f}s
- Stability: {stability:.2f} (0.0=burst, 1.0=sustained)

PREVIOUS: "{previous_assessment}"

OUTPUT FORMAT (Markdown):
**EXECUTIVE SUMMARY:** [Update on how the event is evolving. Is it stabilizing, growing, or unchanged?]

**SEVERITY:** [Current severity status]

**CONTAINMENT:** [Current containment status]

**OPERATIONAL PROTOCOLS:** [Ongoing response actions]

**COMPLIANCE:** [Regulatory update]

Rules:
- NO EMOJIS anywhere.
- NO MARKDOWN HEADERS (like ## or ###).
- Use bold keys.
- Highlight changes from the previous update.
"""

DEFAULT_PROMPT_POST_EVENT = """You are providing a post-event summary to CCS field stakeholders.

AUDIENCE: Energy industry executives.

EVENT RESOLUTION:
- Type: {event_type}
- Total Duration: {duration_seconds:.0f}s
- Peak Magnitude: {magnitude:.2f}

OUTPUT FORMAT (Markdown):
**EXECUTIVE SUMMARY:** [Final conclusion. Describe the full event lifecycle from start to finish and its ultimate resolution.]

**SEVERITY:** [Final severity classification]

**CONTAINMENT:** [Final confirmation of field integrity.]

**OPERATIONAL PROTOCOLS:** [Conclusion of response.]

**COMPLIANCE:** [Final documentation and reporting instructions.]

Rules:
- NO EMOJIS anywhere.
- NO MARKDOWN HEADERS (like ## or ###).
- Use bold keys.
- Provide definitive closure.
"""

# Load prompts from config or use defaults
PROMPT_INITIAL = config.get('prompts', {}).get('initial', DEFAULT_PROMPT_INITIAL)
PROMPT_MID_EVENT = config.get('prompts', {}).get('mid_event', DEFAULT_PROMPT_MID_EVENT)
PROMPT_POST_EVENT = config.get('prompts', {}).get('post_event', DEFAULT_PROMPT_POST_EVENT)

# ============================================================================
# LOGGING
# ============================================================================

logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s - %(name)s - %(levelname)s - %(message)s',
    handlers=[logging.StreamHandler(sys.stdout)]
)
logger = logging.getLogger("gemini-grpc")

# ============================================================================
# AUTHENTICATION INTERCEPTOR
# ============================================================================

class AuthInterceptor(grpc.ServerInterceptor):
    def __init__(self):
        self.auth_token = os.getenv("AUTH_TOKEN")
        if not self.auth_token:
            logger.warning("⚠️ WARNING: AUTH_TOKEN not set. Security is DISABLED.")

    def intercept_service(self, continuation, handler_call_details):
        if not self.auth_token:
            return continuation(handler_call_details)

        metadata = dict(handler_call_details.invocation_metadata)
        token = metadata.get('x-auth-token')

        if token != self.auth_token:
            logger.warning(f"⛔ Blocked unauthorized request (Token: {token})")
            def abort(environ, start_response):
                start_response('401 Unauthorized', [('Content-Type', 'text/plain')])
                return [b'Unauthorized']
            return grpc.unary_unary_rpc_method_handler(
                lambda request, context: context.abort(grpc.StatusCode.UNAUTHENTICATED, 'Invalid Token')
            )

        return continuation(handler_call_details)

# ============================================================================
# SERVICE IMPLEMENTATION
# ============================================================================

class AssessmentService(das_assessment_pb2_grpc.AssessmentServiceServicer):
    def __init__(self):
        self.pg_conn = None
        self.vertex_initialized = False
        self.last_assessment_time = {}  # event_id -> timestamp
        self.last_assessment_text = {}  # event_id -> assessment text
        self.throttle_sec = 20.0  # UPDATED: 10s → 20s
        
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
                host=os.getenv("POSTGRES_HOST", "127.0.0.1"),  # cloud-sql-proxy sidecar
                database=os.getenv("POSTGRES_DB", "das_hot_store_v13"),
                user=os.getenv("POSTGRES_USER", "postgres"),
                password=os.getenv("POSTGRES_PASSWORD", "postgres")
            )
            self.pg_conn.autocommit = True
            logger.info("✅ Connected to Postgres (Assessments)")
        except Exception as e:
            logger.error(f"❌ Postgres connection failed: {e}")
            self.pg_conn = None

    def determine_assessment_type(self, event_id, duration_seconds, status):
        """Determine which prompt template to use based on event state"""
        
        # POST-EVENT: Always when resolved
        if status == "RESOLVED":
            return "POST_EVENT"
        
        # INITIAL: First time seeing this event
        if event_id not in self.last_assessment_time:
            return "INITIAL"
        
        # MID-EVENT: Ongoing event with throttle expired
        time_since_last = time.time() - self.last_assessment_time[event_id]
        if time_since_last >= self.throttle_sec:
            return "MID_EVENT"
        
        # Skip generation (throttle not expired)
        return None

    def generate_assessment(self, request, assessment_type):
        """Call Gemini API with appropriate prompt template"""
        if not self.vertex_initialized:
            return None
            
        try:
            # Parse hacked metadata: "type|wells=N"
            event_type_raw = request.classification
            wells_count = 1
            event_type = event_type_raw
            
            if "|wells=" in event_type_raw:
                try:
                    parts = event_type_raw.split("|wells=")
                    event_type = parts[0]
                    wells_count = int(parts[1])
                except:
                    wells_count = 1

            # Select prompt template based on assessment type
            if assessment_type == "INITIAL":
                prompt_template = PROMPT_INITIAL
            elif assessment_type == "MID_EVENT":
                prompt_template = PROMPT_MID_EVENT
                # Get previous assessment for context
                prev_text = self.last_assessment_text.get(request.event_id, "None (first update)")
                prompt_template = prompt_template.replace("{previous_assessment}", prev_text)
            else:  # POST_EVENT
                prompt_template = PROMPT_POST_EVENT

            # Format prompt with event data
            prompt = prompt_template.format(
                event_type=event_type,
                source_well=request.source_well,
                depth_m=request.depth_m,
                magnitude=request.peak_magnitude,
                wells_count=wells_count,
                duration_seconds=request.duration_seconds,
                stability=request.stability_score
            )
            
            model = GenerativeModel(GEMINI_MODEL)
            start_time = time.time()
            
            response = model.generate_content(
                prompt,
                generation_config=GenerationConfig(
                    temperature=GEMINI_TEMPERATURE,
                    max_output_tokens=GEMINI_MAX_TOKENS
                )
            )
            
            elapsed = time.time() - start_time
            logger.info(f"🧠 {assessment_type} Assessment Generated for {request.event_id} in {elapsed:.2f}s")
            
            return {
                "assessment_text": response.text,
                "token_count": response.usage_metadata.candidates_token_count,
                "generation_time": elapsed
            }
        except Exception as e:
            logger.error(f"Gemini generation failed: {e}")
            return None

    def write_postgres(self, request, assessment_text, meta):
        """Write to Postgres (Hot Path)"""
        if not self.pg_conn or self.pg_conn.closed:
            self._connect_postgres()
            if not self.pg_conn: return

        try:
            with self.pg_conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO anomaly_assessments (
                        event_id, ai_assessment, ai_assessment_timestamp, 
                        model_used, tokens_used, generation_time_seconds
                    ) VALUES (%s, %s, NOW(), %s, %s, %s)
                    ON CONFLICT (event_id) DO UPDATE SET
                        ai_assessment = EXCLUDED.ai_assessment,
                        ai_assessment_timestamp = NOW(),
                        model_used = EXCLUDED.model_used,
                        updated_at = NOW(),
                        assessment_version = anomaly_assessments.assessment_version + 1
                """, (
                    request.event_id,
                    assessment_text,
                    GEMINI_MODEL,
                    meta.get('token_count', 0),
                    meta.get('generation_time', 0.0)
                ))
            logger.info(f"💾 Saved Assessment to Postgres: {request.event_id}")
        except Exception as e:
            logger.error(f"Postgres write failed: {e}")

    def ReportEvent(self, request_iterator, context):
        """Bidirectional Stream Handler"""
        for request in request_iterator:
            try:
                logger.info(f"📨 Received: {request.event_id} ({request.classification}, status={request.status}, duration={request.duration_seconds:.1f}s)")
                
                # Determine assessment type
                assessment_type = self.determine_assessment_type(
                    request.event_id, 
                    request.duration_seconds, 
                    request.status
                )
                
                if assessment_type is None:
                    # Throttle not expired, skip generation
                    logger.debug(f"⏸️ Skipping {request.event_id} (throttle not expired)")
                    yield das_assessment_pb2.AssessmentResponse(
                        event_id=request.event_id,
                        status="SKIPPED"
                    )
                    continue
                
                # Generate assessment
                assessment_result = self.generate_assessment(request, assessment_type)
                
                if assessment_result:
                    assessment_text = assessment_result['assessment_text']
                    self.last_assessment_time[request.event_id] = time.time()
                    self.last_assessment_text[request.event_id] = assessment_text
                    
                    # Write to Postgres (Hot Path)
                    self.write_postgres(request, assessment_text, assessment_result)
                    
                    yield das_assessment_pb2.AssessmentResponse(
                        event_id=request.event_id,
                        status="PROCESSED"
                    )
                else:
                    yield das_assessment_pb2.AssessmentResponse(
                        event_id=request.event_id,
                        status="ERROR",
                        error_message="Assessment generation failed"
                    )
                
            except Exception as e:
                logger.error(f"Error processing request: {e}")
                yield das_assessment_pb2.AssessmentResponse(
                    event_id=request.event_id,
                    status="ERROR",
                    error_message=str(e)
                )

def serve():
    # Add Auth Interceptor
    interceptors = [AuthInterceptor()]
    server = grpc.server(
        futures.ThreadPoolExecutor(max_workers=10),
        interceptors=interceptors
    )
    
    das_assessment_pb2_grpc.add_AssessmentServiceServicer_to_server(
        AssessmentService(), server
    )
    server.add_insecure_port(f'[::]:{GRPC_PORT}')
    logger.info(f"🚀 gRPC Server started on port {GRPC_PORT} (V2 - Stakeholder Focus, 20s throttle)")
    server.start()
    try:
        while True:
            time.sleep(86400)
    except KeyboardInterrupt:
        server.stop(0)

if __name__ == '__main__':
    serve()
