package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"cloud.google.com/go/bigquery"
	pb "github.com/bdau-goog/gdc-das-cs/proto/das/v1"
	_ "github.com/lib/pq"
	amqp "github.com/rabbitmq/amqp091-go"
	"google.golang.org/protobuf/proto"
)

// Config holds service configuration
type Config struct {
	RabbitMQURL       string
	PostgresConnStr   string
	QueueAnalyzer     string
	QueueSimulator    string
	QueueColdStore    string
	BatchSize         int
	FlushInterval     time.Duration
	BQProjectID       string
	BQDatasetID       string
	BQTableID         string
}

func loadConfig() *Config {
	rabbitUser := os.Getenv("RABBITMQ_USER")
	rabbitPass := os.Getenv("RABBITMQ_PASS")
	rabbitHost := os.Getenv("RABBITMQ_HOST")
	rabbitPort := os.Getenv("RABBITMQ_PORT")
	
	if rabbitHost == "" { rabbitHost = "rabbitmq" }

	// KUBERNETES TRAP: If a service is named 'rabbitmq', K8s injects RABBITMQ_PORT="tcp://IP:PORT"
	// This breaks amqp.Dial if naive usage. Detect and sanitize.
	if strings.HasPrefix(rabbitPort, "tcp://") || rabbitPort == "" {
		log.Printf("⚠️ Detected K8s service env var pollution: RABBITMQ_PORT='%s'. Defaulting to 5672.", rabbitPort)
		rabbitPort = "5672"
	}

	if rabbitUser == "" { rabbitUser = "guest" }
	if rabbitPass == "" { rabbitPass = "guest" }

	// FORCE RESOLUTION: Resolve hostname to IP to avoid net.Dial issues with certain DNS setups
	// This fixes the "lookup ...:tcp: no such host" error seen in GDC environments
	if ip := net.ParseIP(rabbitHost); ip == nil {
		log.Printf("🔍 Resolving RabbitMQ host '%s'...", rabbitHost)
		addrs, err := net.LookupHost(rabbitHost)
		if err == nil && len(addrs) > 0 {
			log.Printf("✅ Resolved '%s' to IP: %s", rabbitHost, addrs[0])
			rabbitHost = addrs[0]
		} else {
			log.Printf("⚠️ Failed to resolve '%s': %v. Using hostname as-is.", rabbitHost, err)
		}
	}

	pgHost := os.Getenv("POSTGRES_HOST")
	pgUser := os.Getenv("POSTGRES_USER")
	pgPass := os.Getenv("POSTGRES_PASSWORD")
	pgDB := os.Getenv("POSTGRES_DB")

	if pgHost == "" { pgHost = "127.0.0.1" }
	if pgUser == "" { pgUser = "postgres" }
	if pgPass == "" { pgPass = "postgres" }
	if pgDB == "" { pgDB = "das_hot_store_v13" }

	bqProject := os.Getenv("BQ_PROJECT_ID")
	bqDataset := os.Getenv("BQ_DATASET_ID")
	bqTable := os.Getenv("BQ_TABLE_ID")
	if bqProject == "" { bqProject = "ceraweek-03363036-project-3" }
	if bqDataset == "" { bqDataset = "das_cold_store" }
	if bqTable == "" { bqTable = "raw_strain_data" }

	return &Config{
		RabbitMQURL:     fmt.Sprintf("amqp://%s:%s@%s:%s/", rabbitUser, rabbitPass, rabbitHost, rabbitPort),
		PostgresConnStr: fmt.Sprintf("host=%s user=%s password=%s dbname=%s sslmode=disable", pgHost, pgUser, pgPass, pgDB),
		QueueAnalyzer:   "das.storage.analyzer",
		QueueSimulator:  "das.storage.simulator",
		QueueColdStore:  "das.cold.data",
		BatchSize:       50,
		FlushInterval:   5 * time.Second,
		BQProjectID:     bqProject,
		BQDatasetID:     bqDataset,
		BQTableID:       bqTable,
	}
}

// BQColdStoreRecord matches the WORM Vault JSON layout
type BQColdStoreRecord struct {
	Timestamp      time.Time `bigquery:"timestamp"`
	SnapshotType   string    `bigquery:"snapshot_type"`
	EventID        string    `bigquery:"event_id"`
	WellID         string    `bigquery:"well_id"`
	DurationMs     int       `bigquery:"duration_ms"`
	SampleRateHz   int       `bigquery:"sample_rate_hz"`
	ChannelCount   int       `bigquery:"channel_count"`
	StrainDataJSON string    `bigquery:"strain_data"`
}

type UplinkService struct {
	config     *Config
	db         *sql.DB
	bqClient   *bigquery.Client
	conn       *amqp.Connection
	ch         *amqp.Channel
	msgCount   int64
	totalBytes int64
	mu         sync.Mutex
}

func NewUplinkService(cfg *Config) *UplinkService {
	return &UplinkService{config: cfg}
}

func (s *UplinkService) StartMetricsReporter() {
	ticker := time.NewTicker(5 * time.Second)
	go func() {
		for range ticker.C {
			if s.db == nil {
				continue
			}
			s.mu.Lock()
			count := s.msgCount
			bytesWritten := s.totalBytes
			s.mu.Unlock()

			gbWritten := float64(bytesWritten) / 1e9

			query := `
				INSERT INTO current_metrics (service_name, metric_name, value, updated_at)
				VALUES ($1, $2, $3, NOW())
				ON CONFLICT (service_name, metric_name) 
				DO UPDATE SET value = EXCLUDED.value, updated_at = NOW()
			`
			
			// Retry wrapper for metrics (protects against transient cloud-sql-proxy drops)
			maxRetries := 3
			for i := 0; i < maxRetries; i++ {
				_, err := s.db.Exec(query, "edge_uplink", "cloud_db_transactions", float64(count))
				if err == nil {
					break // Success
				}
				if i == maxRetries-1 {
					log.Printf("⚠️ Failed to write cloud_db_transactions to Postgres after %d retries: %v", maxRetries, err)
				}
				time.Sleep(500 * time.Millisecond) // Short backoff
			}

			for i := 0; i < maxRetries; i++ {
				_, err2 := s.db.Exec(query, "go_analyzer", "data_sent_cloud_gb", gbWritten)
				if err2 == nil {
					break // Success
				}
				if i == maxRetries-1 {
					log.Printf("⚠️ Failed to write data_sent_cloud_gb to Postgres after %d retries: %v", maxRetries, err2)
				}
				time.Sleep(500 * time.Millisecond) // Short backoff
			}
		}
	}()
}

func (s *UplinkService) ConnectDB() error {
	var err error
	s.db, err = sql.Open("postgres", s.config.PostgresConnStr)
	if err != nil {
		return err
	}
	// Connection Pool Tuning (V14.9 - Public Internet Route):
	// Because the cloud-sql-proxy routes over the public internet to a Load Balancer,
	// intermediate NATs/Firewalls frequently drop silent idle connections.
	s.db.SetMaxOpenConns(100)
	
	// Keep idle connections VERY small to force the pool to close sockets quickly
	// rather than letting them sit around and rot behind NAT state timeouts.
	s.db.SetMaxIdleConns(5)
	
	// Hard-kill connections frequently before the typical 5-15 min NAT timeout.
	s.db.SetConnMaxLifetime(4 * time.Minute)
	
	// Close idle connections aggressively
	s.db.SetConnMaxIdleTime(2 * time.Minute)

	return s.db.Ping()
}

func (s *UplinkService) ConnectBigQuery(ctx context.Context) error {
	var err error
	s.bqClient, err = bigquery.NewClient(ctx, s.config.BQProjectID)
	if err != nil {
		return err
	}
	return nil
}

func (s *UplinkService) ConnectRabbitMQ() error {
	var err error
	s.conn, err = amqp.Dial(s.config.RabbitMQURL)
	if err != nil {
		return err
	}

	s.ch, err = s.conn.Channel()
	if err != nil {
		return err
	}

	// Ensure queues exist (idempotent, handled by operator, but good safety)
	_, err = s.ch.QueueDeclare(s.config.QueueAnalyzer, true, false, false, false, nil)
	if err != nil { return err }
	_, err = s.ch.QueueDeclare(s.config.QueueSimulator, true, false, false, false, nil)
	if err != nil { return err }
	_, err = s.ch.QueueDeclare(s.config.QueueColdStore, true, false, false, false, nil)
	if err != nil { return err }

	return nil
}

func (s *UplinkService) StartConsumer(queueName string) {
	msgs, err := s.ch.Consume(
		queueName,
		"",
		false, // manual ack
		false,
		false,
		false,
		nil,
	)
	if err != nil {
		log.Fatalf("Failed to register consumer for %s: %v", queueName, err)
	}

	log.Printf("✅ Started consumer for %s", queueName)

	// Spin up a pool of workers to handle messages concurrently
	// This prevents a single hanging DB transaction from freezing the entire pipeline
	workerCount := 5
	for i := 0; i < workerCount; i++ {
		go func(workerID int) {
			for d := range msgs {
				var err error
				if queueName == s.config.QueueColdStore {
					err = s.processColdStoreMessage(d.Body)
				} else {
					err = s.processMessage(d.Body)
				}
				
				if err != nil {
					log.Printf("❌ Worker %d: Error processing message from %s: %v", workerID, queueName, err)
					
					// If the error is a context deadline exceeded (NAT dropped connection),
					// or a transient DB error, we MUST requeue the message so it's not lost.
					// We only Ack(false) (discard) if it's a hard schema/unmarshal failure.
					if strings.Contains(err.Error(), "context deadline exceeded") || 
					   strings.Contains(err.Error(), "connection") ||
					   strings.Contains(err.Error(), "EOF") ||
					   strings.Contains(err.Error(), "temporary") {
						log.Printf("⚠️ Worker %d: Transient DB/BQ error detected. Nacking and requeuing.", workerID)
						d.Nack(false, true) // Requeue
						time.Sleep(2 * time.Second) // Backoff before retrying
					} else {
						// Unrecoverable (e.g. malformed JSON, missing column)
						log.Printf("🗑️ Worker %d: Unrecoverable error. Discarding message.", workerID)
						d.Ack(false) 
					}
				} else {
					d.Ack(false)
				}
			}
			log.Printf("⚠️ Worker %d for %s stopped", workerID, queueName)
		}(i)
	}
}

// processColdStoreMessage deserialises a cold-store JSON message from go-analyzer
// and inserts it into the BigQuery WORM vault.
//
// Bug 1 fix (P0): The previous implementation used bare map[string]interface{}
// type assertions such as payload["snapshot_type"].(string) with no ok-guard.
// Any malformed AMQP message — e.g. a missing field or a numeric value sent as
// an integer instead of float64 — causes an unrecovered panic that kills the
// entire edge-uplink process. The fix unmarshals directly into a typed local
// struct, performs explicit field validation, and returns a descriptive error
// instead of panicking. The worker's existing Nack/Ack error-routing logic then
// decides whether to requeue or discard the message.
func (s *UplinkService) processColdStoreMessage(body []byte) error {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// Use a typed struct to avoid panic-inducing bare type assertions.
	// BQColdStoreRecord uses bigquery tags, not json tags, so define a local decoder.
	var msg struct {
		Timestamp    string `json:"timestamp"`
		SnapshotType string `json:"snapshot_type"`
		EventID      string `json:"event_id"`
		WellID       string `json:"well_id"`
		DurationMs   int    `json:"duration_ms"`
		SampleRateHz int    `json:"sample_rate_hz"`
		ChannelCount int    `json:"channel_count"`
		StrainData   string `json:"strain_data"`
	}
	if err := json.Unmarshal(body, &msg); err != nil {
		return fmt.Errorf("json unmarshal error: %w", err)
	}

	// Validate required fields explicitly — return a structured error instead of
	// a nil-pointer dereference or interface conversion panic.
	if msg.Timestamp == "" || msg.SnapshotType == "" || msg.WellID == "" {
		return fmt.Errorf("missing required fields (timestamp=%q, snapshot_type=%q, well_id=%q)",
			msg.Timestamp, msg.SnapshotType, msg.WellID)
	}

	ts, err := time.Parse(time.RFC3339, msg.Timestamp)
	if err != nil {
		return fmt.Errorf("invalid timestamp format: %w", err)
	}

	record := BQColdStoreRecord{
		Timestamp:      ts,
		SnapshotType:   msg.SnapshotType,
		EventID:        msg.EventID,
		WellID:         msg.WellID,
		DurationMs:     msg.DurationMs,
		SampleRateHz:   msg.SampleRateHz,
		ChannelCount:   msg.ChannelCount,
		StrainDataJSON: msg.StrainData,
	}

	inserter := s.bqClient.Dataset(s.config.BQDatasetID).Table(s.config.BQTableID).Inserter()
	if err := inserter.Put(ctx, []*BQColdStoreRecord{&record}); err != nil {
		return fmt.Errorf("bigquery insert error: %w", err)
	}

	s.mu.Lock()
	s.msgCount++
	s.totalBytes += int64(len(body))
	s.mu.Unlock()

	return nil
}

func (s *UplinkService) processMessage(body []byte) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	var record pb.StorageRecord
	if err := proto.Unmarshal(body, &record); err != nil {
		return fmt.Errorf("unmarshal error: %w", err)
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin tx: %w", err)
	}
	defer tx.Rollback()

	switch payload := record.Payload.(type) {
	case *pb.StorageRecord_EventMaster:
		err = s.writeEventMaster(ctx, tx, payload.EventMaster)
	case *pb.StorageRecord_EventDetection:
		err = s.writeEventDetection(ctx, tx, payload.EventDetection)
	case *pb.StorageRecord_EventUpdate:
		err = s.writeEventUpdate(ctx, tx, payload.EventUpdate)
	case *pb.StorageRecord_MetricRecord:
		err = s.writeMetric(ctx, tx, payload.MetricRecord)
	case *pb.StorageRecord_SnapshotRecord:
		err = s.writeSnapshot(ctx, tx, payload.SnapshotRecord)
	case *pb.StorageRecord_WellTelemetry:
		err = s.writeWellTelemetry(ctx, tx, payload.WellTelemetry)
	default:
		return fmt.Errorf("unknown payload type")
	}

	if err != nil {
		return err
	}

	err = tx.Commit()
	if err == nil {
		s.mu.Lock()
		s.msgCount++
		s.totalBytes += int64(len(body))
		s.mu.Unlock()
	}
	return err
}

// ----------------------------------------------------------------------------
// DB WRITERS
// ----------------------------------------------------------------------------

func (s *UplinkService) writeEventMaster(ctx context.Context, tx *sql.Tx, m *pb.EventMaster) error {
	// Reconstruct data JSON from fields if needed, or use FeaturesJson
	// The original schema had a 'data' JSONB column. 
	// We might need to marshal the whole proto to JSON for that column if expected.
	// But let's assume FeaturesJson maps to features.
	
	// Construct the 'data' JSON object expected by dashboards and AI Assessor (matching V13 schema)
	
	// Try to parse FeaturesJson so it nests as an object instead of an escaped string
	var featuresObj map[string]interface{}
	if m.FeaturesJson != "" {
		_ = json.Unmarshal([]byte(m.FeaturesJson), &featuresObj)
	}

	dataMap := map[string]interface{}{
		"event_id": m.EventId,
		"event_type": m.EventType,
		"source_well_id": m.SourceWellId,
		"source_magnitude": m.SourceMagnitude,
		"source_depth_m": m.SourceDepthM,
		"formation": m.Formation,
		"model_prediction": m.ModelPrediction,
		"confidence_score": m.ConfidenceScore,
		"severity_level": m.SeverityLevel,
		"lifecycle_phase": m.LifecyclePhase,
		"event_status": m.EventStatus,
		"wells_affected_count": m.WellsAffectedCount,
		"max_propagation_distance_m": m.MaxPropagationDistanceM,
		"total_duration_seconds": m.TotalDurationSeconds,
		"peak_magnitude": m.PeakMagnitude,
		"regulatory_reportable": m.RegulatoryReportable,
		"epa_notification_required": m.EpaNotificationRequired,
		"ai_assessment_available": m.AiAssessmentAvailable,
	}

	if featuresObj != nil {
		dataMap["features"] = featuresObj
	} else {
		dataMap["features"] = m.FeaturesJson
	}

	dataJSON, _ := json.Marshal(dataMap)

	// Convert proto timestamp to time.Time so we can rely on logical event ordering
	// rather than arbitrary arrival times.
	eventUpdatedAt := m.UpdatedAt.AsTime()

	// =========================================================================
	// V21 Fix: Simplified UPSERT to resolve multi-worker fast-resolution drops.
	// We drop the strict temporal constraints to guarantee the record lands in 
	// the database regardless of whether the RESOLVED packet arrived before the
	// ACTIVE packet due to RabbitMQ parallel worker variance on 1m duration events.
	// =========================================================================

	query := `
		INSERT INTO hot_events (event_id, status, event_type, source_well_id, data, updated_at)
		VALUES ($1, $2, $3, $4, $5, $6)
		ON CONFLICT (event_id) DO UPDATE SET
			status         = EXCLUDED.status,
			event_type     = EXCLUDED.event_type,
			source_well_id = EXCLUDED.source_well_id,
			data           = EXCLUDED.data,
			updated_at     = EXCLUDED.updated_at
		WHERE
		  -- Still allow RESOLVED to override any state
		  EXCLUDED.status = 'RESOLVED'
		  OR (
		      hot_events.status NOT IN ('RESOLVED', 'DISMISSED', 'EXPIRED')
		      -- Only apply strictly newer data unless we are forcing a terminal state
		      AND (hot_events.updated_at <= EXCLUDED.updated_at OR EXCLUDED.status IN ('RESOLVING', 'STABLE'))
		  )
	`
	
	_, err := tx.ExecContext(ctx, query,
		m.EventId,
		m.EventStatus,
		m.EventType,
		m.SourceWellId,
		dataJSON,
		eventUpdatedAt,
	)
	return err
}

func (s *UplinkService) writeEventDetection(ctx context.Context, tx *sql.Tx, d *pb.EventDetection) error {
	query := `
		INSERT INTO event_detections (detection_id, event_id, well_id, detection_timestamp, detected_magnitude, peak_depth_m, distance_from_source_m, created_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
		ON CONFLICT (detection_id) DO NOTHING
	`
	_, err := tx.ExecContext(ctx, query,
		d.DetectionId,
		d.EventId,
		d.WellId,
		d.DetectionTimestamp.AsTime(),
		d.DetectedMagnitude,
		d.PeakDepthM,
		d.DistanceFromSourceM,
		d.CreatedAt.AsTime(),
	)
	return err
}

func (s *UplinkService) writeEventUpdate(ctx context.Context, tx *sql.Tx, u *pb.EventUpdate) error {
	if u.EventId == "" || u.CurrentStatus == "" {
		return nil
	}
	// Validate against the hot_events CHECK constraint.
	// go-simulator sends "RESOLVING" via EventUpdate (UpdateType=RESOLUTION_INITIATED).
	// We must persist this so dashboards see the RESOLVING→RESOLVED lifecycle,
	// not just an abrupt ACTIVE→RESOLVED jump.
	validStatuses := map[string]bool{
		"ACTIVE": true, "EVOLVING": true, "STABLE": true,
		"RESOLVING": true, "RESOLVED": true, "DISMISSED": true, "EXPIRED": true,
	}
	if !validStatuses[u.CurrentStatus] {
		log.Printf("⚠️ Skipping EventUpdate with unknown status '%s' for event %s", u.CurrentStatus, u.EventId)
		return nil
	}
	// Update status — never downgrade out of a terminal state.
	query := `
		UPDATE hot_events
		SET status = $1, updated_at = NOW()
		WHERE event_id = $2
		  AND status NOT IN ('RESOLVED', 'DISMISSED', 'EXPIRED')
	`
	_, err := tx.ExecContext(ctx, query, u.CurrentStatus, u.EventId)
	return err
}

func (s *UplinkService) writeMetric(ctx context.Context, tx *sql.Tx, m *pb.MetricRecord) error {
	labelsJSON, _ := json.Marshal(m.Labels)
	
	// Write to hot_metrics (History)
	query := `
		INSERT INTO hot_metrics (service_name, metric_name, value, labels, timestamp)
		VALUES ($1, $2, $3, $4, $5)
	`
	_, err := tx.ExecContext(ctx, query, m.ServiceName, m.MetricName, m.Value, labelsJSON, m.Timestamp.AsTime())
	if err != nil { return err }

	// Write to current_metrics (Latest)
	queryCurrent := `
		INSERT INTO current_metrics (service_name, metric_name, value, updated_at)
		VALUES ($1, $2, $3, NOW())
		ON CONFLICT (service_name, metric_name) 
		DO UPDATE SET value = EXCLUDED.value, updated_at = NOW()
	`
	_, err = tx.ExecContext(ctx, queryCurrent, m.ServiceName, m.MetricName, m.Value)
	return err
}

func (s *UplinkService) writeSnapshot(ctx context.Context, tx *sql.Tx, sn *pb.SnapshotRecord) error {
	dataJSON, _ := json.Marshal(sn.StrainRateSnapshot)
	query := `
		INSERT INTO hot_snapshots (well_id, timestamp, data)
		VALUES ($1, $2, $3)
	`
	_, err := tx.ExecContext(ctx, query, sn.WellId, sn.Timestamp.AsTime(), dataJSON)
	return err
}

func (s *UplinkService) writeWellTelemetry(ctx context.Context, tx *sql.Tx, wt *pb.WellTelemetry) error {
	query := `
		INSERT INTO hot_injection_operations (
			timestamp, well_id, well_type, 
			injection_rate_tons_day, target_rate_tons_day, cumulative_co2_tons,
			wellhead_pressure_psi, bottomhole_pressure_psi, formation_pressure_psi,
			wellhead_temp_f, formation_temp_f,
			pump_power_kw, cumulative_revenue_usd, capacity_utilization_percent, injection_efficiency_tons_psi,
			injection_status, uptime_hours, last_maintenance
		) VALUES (
			$1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18
		)
	`
	_, err := tx.ExecContext(ctx, query,
		wt.Timestamp.AsTime(),
		wt.WellId,
		wt.WellType,
		wt.InjectionRateTonsDay,
		wt.TargetRateTonsDay,
		wt.CumulativeCo2Tons,
		wt.WellheadPressurePsi,
		wt.BottomholePressurePsi,
		wt.FormationPressurePsi,
		wt.WellheadTempF,
		wt.FormationTempF,
		wt.PumpPowerKw,
		wt.CumulativeRevenueUsd,
		wt.CapacityUtilizationPercent,
		wt.InjectionEfficiencyTonsPsi,
		wt.InjectionStatus,
		wt.UptimeHours,
		wt.LastMaintenance.AsTime(),
	)
	return err
}

func main() {
	log.Println("🚀 Edge Uplink Service Starting...")
	
	config := loadConfig()
	service := NewUplinkService(config)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Wait for DB
	for {
		if err := service.ConnectDB(); err != nil {
			log.Printf("⏳ Waiting for Postgres: %v", err)
			time.Sleep(5 * time.Second)
		} else {
			log.Println("✅ Connected to Postgres")
			break
		}
	}

	// Wait for BigQuery
	for {
		if err := service.ConnectBigQuery(ctx); err != nil {
			log.Printf("⏳ Waiting for BigQuery init: %v", err)
			time.Sleep(5 * time.Second)
		} else {
			log.Println("✅ Initialized BigQuery Client")
			break
		}
	}

	// Wait for RabbitMQ
	for {
		if err := service.ConnectRabbitMQ(); err != nil {
			log.Printf("⏳ Waiting for RabbitMQ: %v", err)
			time.Sleep(5 * time.Second)
		} else {
			log.Println("✅ Connected to RabbitMQ")
			break
		}
	}
	defer service.conn.Close()

	// Start Consumers
	service.StartConsumer(config.QueueAnalyzer)
	service.StartConsumer(config.QueueSimulator)
	service.StartConsumer(config.QueueColdStore) // BQ Immutable Store

	// Start internal metrics reporter
	service.StartMetricsReporter()

	// Keep alive
	quit := make(chan os.Signal, 1)
	signal.Notify(quit, syscall.SIGINT, syscall.SIGTERM)
	<-quit
	log.Println("🛑 Shutting down...")
}
