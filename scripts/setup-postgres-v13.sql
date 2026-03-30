-- PostgreSQL Schema V13 (Postgres-Centric Hot Path)
-- Authoritative Store for Live Dashboard & Operations
-- Optimized for High-Throughput Ingest & JSONB Flexibility

-- DB Creation (Run manually if needed)
-- CREATE DATABASE das_hot_store_v13;
-- \c das_hot_store_v13

-- ============================================================================
-- 1. HOT EVENTS (Active & Recently Resolved)
-- ============================================================================
CREATE TABLE IF NOT EXISTS hot_events (
    event_id TEXT PRIMARY KEY,
    status TEXT NOT NULL,         -- ACTIVE, RESOLVED, ARCHIVED
    event_type TEXT NOT NULL,     -- microseismic, leak, etc.
    source_well_id TEXT NOT NULL,
    data JSONB NOT NULL,          -- Full event payload (magnitude, depth, ML confidence)
    replicated_at TIMESTAMP,      -- For sync tracking
    created_at TIMESTAMP DEFAULT NOW(),
    updated_at TIMESTAMP DEFAULT NOW()
);

-- Index for dashboard filtering "Show me active leaks"
CREATE INDEX IF NOT EXISTS idx_hot_events_status_type ON hot_events(status, event_type);
CREATE INDEX IF NOT EXISTS idx_hot_events_updated_at ON hot_events(updated_at DESC);

-- ============================================================================
-- 1.5. CURRENT METRICS (Latest System Metrics - UPSERT Pattern)
-- ============================================================================
-- Stores the most recent value for each metric (no historical data)
-- Uses UPSERT to update same rows in place (prevents table bloat)
CREATE TABLE IF NOT EXISTS current_metrics (
    service_name VARCHAR(100),
    metric_name VARCHAR(100),
    value DOUBLE PRECISION NOT NULL,
    labels JSONB DEFAULT '{}',
    updated_at TIMESTAMP DEFAULT NOW(),
    PRIMARY KEY (service_name, metric_name)
);

COMMENT ON TABLE current_metrics IS 'Latest metric values (UPSERT pattern, no historical data)';
COMMENT ON COLUMN current_metrics.service_name IS 'Service: go-simulator, go-analyzer';
COMMENT ON COLUMN current_metrics.metric_name IS 'Metric: total_data_generated_tb, events_detected_total, data_sent_cloud_gb';
COMMENT ON COLUMN current_metrics.value IS 'Latest value';
COMMENT ON COLUMN current_metrics.updated_at IS 'Last update timestamp (for staleness detection)';

-- ============================================================================
-- 2. HOT SNAPSHOTS (High-Volume Baseline Data)
-- ============================================================================
-- Retention: ~1 hour (managed by cleanup job)
CREATE TABLE IF NOT EXISTS hot_snapshots (
    id SERIAL PRIMARY KEY,
    well_id TEXT NOT NULL,
    timestamp TIMESTAMP NOT NULL,
    data JSONB NOT NULL,          -- Array of strain rates [0.001, -0.002, ...]
    replicated_at TIMESTAMP,      -- For sync tracking
    created_at TIMESTAMP DEFAULT NOW()
);

-- Index for "Show me last 10s of waterfall for Well X"
CREATE INDEX IF NOT EXISTS idx_hot_snapshots_well_time ON hot_snapshots(well_id, timestamp DESC);

-- ============================================================================
-- 3. HOT METRICS (System Health & Performance)
-- ============================================================================
-- Retention: ~24 hours
CREATE TABLE IF NOT EXISTS hot_metrics (
    id SERIAL PRIMARY KEY,
    service_name TEXT NOT NULL,   -- gdc/go-analyzer, go-simulator
    metric_name TEXT NOT NULL,    -- msg_rate, processing_latency
    value DOUBLE PRECISION NOT NULL,
    labels JSONB,                 -- {"well_id": "A-01"}
    timestamp TIMESTAMP NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_hot_metrics_lookup ON hot_metrics(service_name, metric_name, timestamp DESC);

-- ============================================================================
-- 4. WELL DEFINITIONS (Static Reference)
-- ============================================================================
CREATE TABLE IF NOT EXISTS well_definitions (
    well_id TEXT PRIMARY KEY,
    well_type TEXT NOT NULL,      -- injector, monitor
    location JSONB NOT NULL,      -- {"lat": ..., "lon": ...}
    zones JSONB NOT NULL,         -- {"caprock": [1400, 1500]}
    updated_at TIMESTAMP DEFAULT NOW()
);

-- ============================================================================
-- 5. OPS SIMULATOR DATA (Hot Injection Operations)
-- ============================================================================
-- Retention: ~24 hours
CREATE TABLE IF NOT EXISTS hot_injection_operations (
    timestamp TIMESTAMP NOT NULL,
    well_id TEXT NOT NULL,
    well_type TEXT NOT NULL,
    
    -- Operational Metrics
    injection_rate_tons_day DOUBLE PRECISION,
    target_rate_tons_day DOUBLE PRECISION,
    cumulative_co2_tons DOUBLE PRECISION,
    wellhead_pressure_psi DOUBLE PRECISION,
    bottomhole_pressure_psi DOUBLE PRECISION,
    formation_pressure_psi DOUBLE PRECISION,
    
    -- Temperatures
    wellhead_temp_f DOUBLE PRECISION,
    formation_temp_f DOUBLE PRECISION,
    
    -- Business & Efficiency (V13.1)
    pump_power_kw DOUBLE PRECISION,
    cumulative_revenue_usd DOUBLE PRECISION,
    capacity_utilization_percent DOUBLE PRECISION,
    injection_efficiency_tons_psi DOUBLE PRECISION,
    
    -- Status
    injection_status TEXT,
    uptime_hours DOUBLE PRECISION,
    
    replicated_at TIMESTAMP,
    created_at TIMESTAMP DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_hot_ops_well_time ON hot_injection_operations(well_id, timestamp DESC);

-- ============================================================================
-- 6. AI ASSESSMENTS (Gemini Hot Path)
-- ============================================================================
CREATE TABLE IF NOT EXISTS anomaly_assessments (
    event_id TEXT PRIMARY KEY,
    ai_assessment TEXT,
    ai_visualization_html TEXT,
    ai_assessment_timestamp TIMESTAMP,
    model_used TEXT,
    tokens_used INTEGER,
    generation_time_seconds DOUBLE PRECISION,
    assessment_version INTEGER DEFAULT 1,
    replicated_at TIMESTAMP,
    created_at TIMESTAMP DEFAULT NOW(),
    updated_at TIMESTAMP DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_assessments_event_id ON anomaly_assessments(event_id);

-- ============================================================================
-- 7. CLEANUP FUNCTIONS (TTL)
-- ============================================================================
CREATE OR REPLACE FUNCTION cleanup_hot_data()
RETURNS void AS $_$
BEGIN
    -- Keep snapshots for 7 days (Weekly Analysis)
    DELETE FROM hot_snapshots WHERE created_at < NOW() - INTERVAL '7 days';
    
    -- Keep metrics for 7 days (Weekly Analysis)
    DELETE FROM hot_metrics WHERE timestamp < NOW() - INTERVAL '7 days';
    
    -- Archive resolved events after 7 days
    DELETE FROM hot_events WHERE status = 'RESOLVED' AND updated_at < NOW() - INTERVAL '7 days';
END;
$_$ LANGUAGE plpgsql;

-- ============================================================================
-- 8. EVENT DETECTIONS (V13.1 Granular Tracking)
-- ============================================================================
-- Added for Regional Event visualization (Wavefront arrival)
CREATE TABLE IF NOT EXISTS event_detections (
    detection_id TEXT PRIMARY KEY,
    event_id TEXT NOT NULL,
    well_id TEXT NOT NULL,
    detection_timestamp TIMESTAMP NOT NULL,
    detected_magnitude DOUBLE PRECISION,
    peak_depth_m DOUBLE PRECISION,
    distance_from_source_m DOUBLE PRECISION,
    created_at TIMESTAMP DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_detections_event_id ON event_detections(event_id);
CREATE INDEX IF NOT EXISTS idx_detections_well_id ON event_detections(well_id);
