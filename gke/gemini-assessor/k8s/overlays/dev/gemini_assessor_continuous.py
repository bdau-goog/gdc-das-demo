#!/usr/bin/env python3
"""
Gemini LLM Event Assessor - Continuous Service Version v11
Runs continuously with configurable interval, reads config from YAML
"""

import os
import sys
import time
import logging
import yaml
from datetime import datetime, timezone
from typing import List, Dict, Optional

from google.cloud import bigquery
import vertexai
from vertexai.generative_models import GenerativeModel, GenerationConfig

# ============================================================================
# Configuration Loading
# ============================================================================

CONFIG_PATH = os.getenv("ASSESSOR_CONFIG", "/config/gemini_assessor_config.yaml")

def load_config() -> dict:
    """Load configuration from YAML file"""
    try:
        with open(CONFIG_PATH, 'r') as f:
            config = yaml.safe_load(f)
        return config
    except Exception as e:
        print(f"ERROR: Failed to load config from {CONFIG_PATH}: {e}")
        sys.exit(1)

config = load_config()

# Extract config values
GCP_PROJECT = config['gcp']['project_id']
GCP_LOCATION = config['gcp']['location']
BQ_DATASET = config['bigquery']['dataset']
BQ_EVENTS_MASTER = config['bigquery']['tables']['events_master']
BQ_EVENT_DETECTIONS = config['bigquery']['tables']['event_detections']
BQ_ASSESSMENTS = config['bigquery']['tables']['assessments']

GEMINI_MODEL = config['gemini']['model']
GEMINI_TEMPERATURE = config['gemini']['temperature']
GEMINI_MAX_TOKENS = config['gemini']['max_output_tokens']
GEMINI_TOP_P = config['gemini']['top_p']
GEMINI_TOP_K = config['gemini']['top_k']

MAX_EVENTS_PER_RUN = config['processing']['max_events_per_run']
RUN_INTERVAL_SECONDS = config['processing']['run_interval_seconds']
LOOKBACK_HOURS = config['processing']['lookback_hours']
RETRY_PAUSE_SECONDS = config['processing']['retry_pause_seconds']
LOG_LEVEL = config['logging']['level']

EVENT_CONTEXTS = config['event_contexts']
PROMPT_TEMPLATE = config['prompt_template']

# ============================================================================
# Logging Setup
# ============================================================================

logging.basicConfig(
    level=getattr(logging, LOG_LEVEL),
    format='%(asctime)s - %(name)s - %(levelname)s - %(message)s',
    handlers=[logging.StreamHandler(sys.stdout)]
)
logger = logging.getLogger(__name__)

# ============================================================================
# Initialize Clients (Global)
# ============================================================================

logger.info("Initializing Vertex AI and BigQuery clients...")
vertexai.init(project=GCP_PROJECT, location=GCP_LOCATION)
bq_client = bigquery.Client(project=GCP_PROJECT)
logger.info(f"✅ Vertex AI initialized (project={GCP_PROJECT}, location={GCP_LOCATION})")
logger.info(f"✅ BigQuery client initialized")

# ============================================================================
# Query Unassessed Events
# ============================================================================

def query_unassessed_events(limit: int = MAX_EVENTS_PER_RUN) -> List[Dict]:
    """Query RESOLVED events from events_master that need assessment (v11 schema)"""
    
    query = f"""
    -- v11.3: Query RESOLVED events without assessments (with deduplication and NULL handling)
    WITH latest_events AS (
      SELECT 
        *,
        FIRST_VALUE(model_prediction IGNORE NULLS) OVER (PARTITION BY event_id ORDER BY updated_at DESC ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) as derived_prediction,
        ROW_NUMBER() OVER (PARTITION BY event_id ORDER BY updated_at DESC) as rn
      FROM `{GCP_PROJECT}.{BQ_DATASET}.{BQ_EVENTS_MASTER}`
      WHERE onset_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {LOOKBACK_HOURS} HOUR)
    ),
    source_detections AS (
      SELECT 
        event_id,
        well_id,
        affected_depth_min_m,
        affected_depth_max_m,
        ROW_NUMBER() OVER (PARTITION BY event_id ORDER BY detection_timestamp ASC) as detection_rn
      FROM `{GCP_PROJECT}.{BQ_DATASET}.{BQ_EVENT_DETECTIONS}`
    )
    SELECT 
        le.event_id,
        le.onset_timestamp as timestamp,
        le.resolution_timestamp as end_timestamp,
        le.source_well_id as well_id,
        le.event_type as anomaly_type,
        le.derived_prediction as model_prediction,
        le.confidence_score,
        le.source_magnitude as magnitude,
        le.formation,
        le.source_depth_m as peak_depth_m,
        le.severity_level,
        le.wells_affected_count,
        le.total_duration_seconds,
        
        -- Get depth range from first detection (source well)
        d.affected_depth_min_m,
        d.affected_depth_max_m,
        
        -- Event status
        le.event_status
        
    FROM latest_events le
    LEFT JOIN source_detections d 
      ON le.event_id = d.event_id 
      AND le.source_well_id = d.well_id
      AND d.detection_rn = 1
    LEFT JOIN `{GCP_PROJECT}.{BQ_DATASET}.{BQ_ASSESSMENTS}` a
      ON le.event_id = a.event_id
      
    WHERE le.rn = 1
      AND le.lifecycle_phase = 'RESOLVED'
      AND a.event_id IS NULL
      
    ORDER BY le.onset_timestamp DESC
    LIMIT {limit}
    """
    
    query_job = bq_client.query(query)
    results = list(query_job.result())
    
    events = []
    for row in results:
        events.append(dict(row.items()))
    
    return events

# ============================================================================
# Build Assessment Prompt
# ============================================================================

def build_assessment_prompt(event: Dict) -> str:
    """Build structured prompt for Gemini using template from config"""
    
    # Calculate duration
    duration_str = "Unknown"
    if event.get("end_timestamp") and event.get("timestamp"):
        try:
            duration_seconds = (event["end_timestamp"] - event["timestamp"]).total_seconds()
            if duration_seconds < 60:
                duration_str = f"{int(duration_seconds)} seconds"
            elif duration_seconds < 3600:
                duration_str = f"{int(duration_seconds/60)} minutes"
            else:
                duration_str = f"{duration_seconds/3600:.1f} hours"
        except:
            duration_str = "Unknown"
    
    # Use total_duration_seconds from v11 if available
    if duration_str == "Unknown":
        total_duration = event.get("total_duration_seconds")
        if total_duration:
            if total_duration < 60:
                duration_str = f"{int(total_duration)} seconds"
            elif total_duration < 3600:
                duration_str = f"{int(total_duration/60)} minutes"
            else:
                duration_str = f"{total_duration/3600:.1f} hours"
    
    event_type = event.get("model_prediction") or "unknown"
    context = EVENT_CONTEXTS.get(event_type, {
        "category": "Unknown",
        "severity": "UNKNOWN",
        "business_impact": "Assessment required"
    })
    
    # Safe depth range calculation
    depth_min = event.get("affected_depth_min_m")
    depth_max = event.get("affected_depth_max_m")
    peak_depth = event.get("peak_depth_m") or 0
    
    if depth_min is not None and depth_max is not None:
        depth_range = depth_max - depth_min
        depth_info = f"{peak_depth:.0f}m (range: {depth_min:.0f}-{depth_max:.0f}m, span: {depth_range:.0f}m)"
    else:
        depth_info = f"{peak_depth:.0f}m"
    
    # Wells affected (new in v11)
    wells_affected = event.get("wells_affected_count", 1)
    wells_plural = "s" if wells_affected > 1 else ""
    
    # Confidence score
    confidence = (event.get("confidence_score") or 0) * 100
    
    # Format prompt using template
    prompt = PROMPT_TEMPLATE.format(
        event_id=event["event_id"],
        event_type=event_type,
        confidence=confidence,
        source_well=event.get("well_id", "unknown"),
        wells_affected=wells_affected,
        wells_plural=wells_plural,
        duration=duration_str,
        magnitude=event.get("magnitude", 0),
        depth_info=depth_info,
        formation=event.get("formation", "unknown"),
        severity=context["severity"]
    )
    
    return prompt

# ============================================================================
# Generate Assessment
# ============================================================================

def generate_assessment(event: Dict) -> Optional[tuple]:
    """Call Gemini API to generate assessment. Returns (assessment_text, token_count, elapsed_time) or None"""
    try:
        model = GenerativeModel(GEMINI_MODEL)
        prompt = build_assessment_prompt(event)
        
        start_time = time.time()
        response = model.generate_content(
            prompt,
            generation_config=GenerationConfig(
                temperature=GEMINI_TEMPERATURE,
                max_output_tokens=GEMINI_MAX_TOKENS,
                top_p=GEMINI_TOP_P,
                top_k=GEMINI_TOP_K,
            )
        )
        
        elapsed = time.time() - start_time
        
        assessment_text = response.text
        token_count = response.usage_metadata.candidates_token_count
        
        logger.info(f"Generated assessment for {event['event_id']} ({token_count} tokens, {elapsed:.1f}s)")
        logger.debug(f"Assessment: {assessment_text[:100]}...")
        
        return (assessment_text, token_count, elapsed)
        
    except Exception as e:
        logger.error(f"Failed to generate assessment for {event['event_id']}: {str(e)}")
        return None

# ============================================================================
# Write Assessment to BigQuery
# ============================================================================

def write_assessment_to_bq(event_id: str, assessment: str, token_count: int = 0, generation_time: float = 0.0) -> bool:
    """Write assessment to separate assessments table (avoids streaming buffer)"""
    try:
        # Use MERGE to handle duplicates (in case of retries)
        query = f"""
        MERGE `{GCP_PROJECT}.{BQ_DATASET}.{BQ_ASSESSMENTS}` T
        USING (
          SELECT 
            @event_id as event_id,
            @assessment as ai_assessment,
            CURRENT_TIMESTAMP() as ai_assessment_timestamp,
            @model_used as model_used,
            @tokens_used as tokens_used,
            @generation_time as generation_time_seconds
        ) S
        ON T.event_id = S.event_id
        WHEN MATCHED THEN
          UPDATE SET 
            ai_assessment = S.ai_assessment,
            ai_assessment_timestamp = S.ai_assessment_timestamp,
            model_used = S.model_used,
            tokens_used = S.tokens_used,
            generation_time_seconds = S.generation_time_seconds,
            assessment_version = T.assessment_version + 1,
            updated_at = CURRENT_TIMESTAMP()
        WHEN NOT MATCHED THEN
          INSERT (event_id, ai_assessment, ai_assessment_timestamp, model_used, tokens_used, generation_time_seconds, assessment_version, created_at, updated_at)
          VALUES (S.event_id, S.ai_assessment, S.ai_assessment_timestamp, S.model_used, S.tokens_used, S.generation_time_seconds, 1, CURRENT_TIMESTAMP(), CURRENT_TIMESTAMP())
        """
        
        job_config = bigquery.QueryJobConfig(
            query_parameters=[
                bigquery.ScalarQueryParameter("event_id", "STRING", event_id),
                bigquery.ScalarQueryParameter("assessment", "STRING", assessment),
                bigquery.ScalarQueryParameter("model_used", "STRING", GEMINI_MODEL),
                bigquery.ScalarQueryParameter("tokens_used", "INTEGER", token_count),
                bigquery.ScalarQueryParameter("generation_time", "FLOAT", generation_time),
            ]
        )
        
        query_job = bq_client.query(query, job_config=job_config)
        result = query_job.result()
        
        logger.info(f"Wrote assessment to BigQuery for {event_id} ({token_count} tokens, {generation_time:.1f}s)")
        
        return True
        
    except Exception as e:
        logger.error(f"Failed to write assessment for {event_id}: {str(e)}")
        return False

# ============================================================================
# Main Assessment Loop
# ============================================================================

def run_assessment_cycle():
    """Run one cycle of assessment generation"""
    
    logger.info("")
    logger.info("="*80)
    logger.info("Starting Assessment Cycle")
    logger.info("="*80)
    logger.info(f"Project: {GCP_PROJECT}")
    logger.info(f"Location: {GCP_LOCATION}")
    logger.info(f"Dataset: {BQ_DATASET} (v11 schema: events_master + assessments)")
    logger.info(f"Model: {GEMINI_MODEL}")
    logger.info(f"Max Events: {MAX_EVENTS_PER_RUN}")
    logger.info(f"Max Tokens: {GEMINI_MAX_TOKENS}")
    logger.info(f"Lookback: {LOOKBACK_HOURS} hours")
    logger.info("")
    
    # Query unassessed events
    logger.info("Querying RESOLVED events without assessments...")
    events = query_unassessed_events()
    
    if not events:
        logger.info("No events found to assess")
        logger.info("")
        return 0, 0
    
    logger.info(f"Found {len(events)} events to assess")
    
    # Process each event
    success_count = 0
    error_count = 0
    
    for i, event in enumerate(events, 1):
        logger.info(f"Processing event {i}/{len(events)}: {event['event_id']}")
        
        # Generate assessment
        result = generate_assessment(event)
        
        if result:
            assessment, token_count, gen_time = result
            # Write to BigQuery
            if write_assessment_to_bq(event['event_id'], assessment, token_count, gen_time):
                success_count += 1
            else:
                error_count += 1
        else:
            error_count += 1
        
        # Brief pause between events to avoid rate limits
        if i < len(events):
            time.sleep(RETRY_PAUSE_SECONDS)
    
    # Summary
    logger.info("")
    logger.info("="*80)
    logger.info("Assessment Cycle Complete")
    logger.info("="*80)
    logger.info(f"Processed: {len(events)} events")
    logger.info(f"Success: {success_count}")
    logger.info(f"Errors: {error_count}")
    logger.info("")
    
    return success_count, error_count

# ============================================================================
# Continuous Service Main Loop
# ============================================================================

def main():
    """Main continuous service loop"""
    
    logger.info("="*80)
    logger.info("Gemini Assessment Service - Continuous Mode v11")
    logger.info("="*80)
    logger.info(f"Config: {CONFIG_PATH}")
    logger.info(f"Run Interval: {RUN_INTERVAL_SECONDS}s ({RUN_INTERVAL_SECONDS/60:.1f} minutes)")
    logger.info(f"Project: {GCP_PROJECT}")
    logger.info(f"Model: {GEMINI_MODEL}")
    logger.info(f"Max Tokens: {GEMINI_MAX_TOKENS}")
    logger.info("="*80)
    logger.info("")
    
    cycle_count = 0
    total_success = 0
    total_errors = 0
    
    while True:
        try:
            cycle_count += 1
            logger.info(f"🔄 Cycle #{cycle_count} starting...")
            
            success, errors = run_assessment_cycle()
            total_success += success
            total_errors += errors
            
            logger.info(f"📊 Cumulative Stats: {total_success} success, {total_errors} errors across {cycle_count} cycles")
            logger.info(f"⏰ Next cycle in {RUN_INTERVAL_SECONDS}s ({RUN_INTERVAL_SECONDS/60:.1f} minutes)...")
            logger.info("")
            
            time.sleep(RUN_INTERVAL_SECONDS)
            
        except KeyboardInterrupt:
            logger.info("")
            logger.info("="*80)
            logger.info("Service stopped by user")
            logger.info(f"Total cycles: {cycle_count}")
            logger.info(f"Total success: {total_success}")
            logger.info(f"Total errors: {total_errors}")
            logger.info("="*80)
            break
            
        except Exception as e:
            logger.error(f"Error in main loop: {str(e)}", exc_info=True)
            logger.info(f"Retrying in {RUN_INTERVAL_SECONDS}s...")
            time.sleep(RUN_INTERVAL_SECONDS)

if __name__ == "__main__":
    main()
