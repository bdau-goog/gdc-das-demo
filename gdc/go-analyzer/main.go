package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"math"
	"net/http"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"cloud.google.com/go/bigquery"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	amqp "github.com/rabbitmq/amqp091-go"
	"gopkg.in/yaml.v3"
	pb "github.com/bdau-goog/gdc-das-cs/proto/das/v1"
	"google.golang.org/protobuf/types/known/timestamppb"
)

type Config struct {
	RabbitMQHost         string `yaml:"rabbitmq_host"`
	RabbitMQPort         int    `yaml:"rabbitmq_port"`
	RabbitMQUser         string `yaml:"rabbitmq_user"`
	RabbitMQPass         string `yaml:"rabbitmq_pass"`
	RabbitMQQueue        string `yaml:"rabbitmq_queue"`
	RabbitMQExchange     string `yaml:"rabbitmq_exchange"`
	RabbitMQRoutingKey   string `yaml:"rabbitmq_routing_key"`
	RabbitMQHeartbeat    int    `yaml:"rabbitmq_heartbeat"`
	RabbitMQPrefetchCount int   `yaml:"rabbitmq_prefetch_count"`
	RabbitMQStorageQueue  string `yaml:"rabbitmq_storage_queue"`
	RabbitMQColdStoreQueue string `yaml:"rabbitmq_cold_store_queue"`

	// BigQuery project — retained for config compatibility. All BQ writes now
	// flow through edge-uplink (WORM vault). The per-table names below are kept
	// in the struct so existing config.yaml files continue to parse without error,
	// but they are no longer read at startup. (Bug 9: removed the Fatalf guard.)
	BQProjectID              string `yaml:"bq_project_id"`
	BQDataset                string `yaml:"bq_dataset"`
	BQEventsMasterTable      string `yaml:"bq_events_master_table"`
	BQEventDetectionsTable   string `yaml:"bq_event_detections_table"`
	BQEventUpdatesTable      string `yaml:"bq_event_updates_table"`
	BQAnomalyEventsTable     string `yaml:"bq_anomaly_events_table"`
	BQWellPerformanceTable   string `yaml:"bq_well_performance_table"`
	BQSnapshotsTable         string `yaml:"bq_snapshots_table"`
	BQPropagationTable       string `yaml:"bq_propagation_table"`

	FlushIntervalAnomaly     int `yaml:"flush_interval_anomaly"`
	FlushIntervalPerformance int `yaml:"flush_interval_performance"`
	FlushIntervalSnapshots   int `yaml:"flush_interval_snapshots"`
	FlushIntervalPropagation int `yaml:"flush_interval_propagation"`

	APIPort string `yaml:"api_port"`

	FastEnabled                 bool    `yaml:"fast_enabled"`
	FastWindowSeconds           int     `yaml:"fast_window_seconds"`
	FastSensitivity             float64 `yaml:"fast_sensitivity"`
	FastMinimumThreshold        float64 `yaml:"fast_minimum_threshold"`
	FastBaselinePercentile      float64 `yaml:"fast_baseline_percentile"`
	FastBaselineExclusion       int     `yaml:"fast_baseline_exclusion_seconds"`

	SlowEnabled                 bool    `yaml:"slow_enabled"`
	SlowShortWindowMinutes      int     `yaml:"slow_short_window_minutes"`
	SlowLongWindowMinutes       int     `yaml:"slow_long_window_minutes"`
	SlowSensitivity             float64 `yaml:"slow_sensitivity"`

	FiberLengthM                float64 `yaml:"fiber_length_m"`
	AffectedDepthThreshold      float64 `yaml:"affected_depth_threshold"`
	GlacialBaseM                float64 `yaml:"glacial_base_m"`
	MaquoketaBaseM              float64 `yaml:"maquoketa_base_m"`

	SparseSnapshotInterval      int `yaml:"sparse_snapshot_interval"`
	TrendSummaryInterval        int `yaml:"trend_summary_interval"`

	EventPeriodicWriteInterval  int  `yaml:"event_periodic_write_interval"`
	EventResolutionTimeoutSec   int  `yaml:"event_resolution_timeout_sec"`
	EventDurations              map[string]int `yaml:"event_durations"`
	HysteresisEnabled           bool `yaml:"hysteresis_enabled"`
	HysteresisSamplesSustained  int  `yaml:"hysteresis_samples_sustained"`
	HysteresisSamplesBurst      int  `yaml:"hysteresis_samples_burst"`

	LogLevel             string `yaml:"log_level"`
	LogDetectedEvents    bool   `yaml:"log_detected_events"`
	LogStatusReports     bool   `yaml:"log_status_reports"`
	LogValidatedEvents   bool   `yaml:"log_validated_events"`
	LogSAOnlyEvents      bool   `yaml:"log_sa_only_events"`
	LogPhysicsScoring    bool   `yaml:"log_physics_scoring"`

	MaxBufferSize            int `yaml:"max_buffer_size"`
	WorkerPoolSize           int `yaml:"worker_pool_size"`
	BatchWriteSize           int `yaml:"batch_write_size"`
}

type EventMaster struct {
	EventID                  string
	EventType                string
	OnsetTimestamp           time.Time
	ResolutionTimestamp      bigquery.NullTimestamp
	SourceWellID             string
	SourceMagnitude          float64
	SourceDepthM             bigquery.NullFloat64
	Formation                bigquery.NullString
	ModelPrediction          bigquery.NullString
	ConfidenceScore          bigquery.NullFloat64
	SeverityLevel            bigquery.NullString
	LifecyclePhase           string
	EventStatus              bigquery.NullString
	WellsAffectedCount       bigquery.NullInt64
	MaxPropagationDistanceM  bigquery.NullFloat64
	TotalDurationSeconds     bigquery.NullFloat64
	PeakMagnitude            bigquery.NullFloat64
	RegulatoryReportable     bigquery.NullBool
	EPANotificationRequired  bigquery.NullBool
	AIAssessmentAvailable    bigquery.NullBool
	Features                 bigquery.NullString
	CreatedAt                time.Time
	UpdatedAt                time.Time
}

type EventDetection struct {
	DetectionID              string
	EventID                  string
	WellID                   string
	DetectionTimestamp       time.Time
	DetectionMethod          bigquery.NullString
	AnomalyType              bigquery.NullString
	DetectedMagnitude        bigquery.NullFloat64
	PeakChannel              bigquery.NullInt64
	PeakDepthM               bigquery.NullFloat64
	AffectedDepthMinM        bigquery.NullFloat64
	AffectedDepthMaxM        bigquery.NullFloat64
	IsSourceWell             bigquery.NullBool
	DistanceFromSourceM      bigquery.NullFloat64
	PropagationDelaySeconds  bigquery.NullFloat64
	SignalAttenuationRatio   bigquery.NullFloat64
	WaveVelocityMps          bigquery.NullFloat64
	LocalMLPrediction        bigquery.NullString
	LocalConfidence          bigquery.NullFloat64
	GroundTruthLabel         bigquery.NullString
	CreatedAt                time.Time
}

type EventUpdate struct {
	EventID                   string
	UpdateSequence            int
	UpdateTimestamp           time.Time
	UpdateType                bigquery.NullString
	CurrentStatus             bigquery.NullString
	CurrentMagnitude          bigquery.NullFloat64
	CurrentPhase              bigquery.NullString
	CumulativeDurationSeconds bigquery.NullFloat64
	WellsCurrentlyAffected    bigquery.NullInt64
	MaxMagnitudeObserved      bigquery.NullFloat64
	CreatedAt                 time.Time
}

type AnomalyRecord struct {
	Timestamp                time.Time
	WellID                   string
	EventID                  string
	AnomalyType              string
	Magnitude                float64
	PeakChannel              int
	PeakDepthM               float64
	Formation                bigquery.NullString
	AffectedDepthMinM        float64
	AffectedDepthMaxM        float64
	UpdateSequence           int
	EventStatus              string
	LifecyclePhase           string
	EndTimestamp             bigquery.NullTimestamp
	DetectionTimestamp       bigquery.NullTimestamp
	ModelPrediction          bigquery.NullString
	ConfidenceScore          bigquery.NullFloat64
	SeverityLevel            bigquery.NullString
	ResolutionType           bigquery.NullString
	InterventionTimestamp    bigquery.NullTimestamp
	ResolutionDurationS      bigquery.NullFloat64
	IsPeriodicUpdate         bool
	GroundTruthLabel         bigquery.NullString
	CreatedAt                bigquery.NullTimestamp
	UpdatedAt                bigquery.NullTimestamp
}

type WellPerformanceRecord struct {
	Timestamp           time.Time
	WellID              string
	WellType            string
	Formation           string
	MaxStrainRate       float64
	RMSStrainRate       float64
	ProcessingTimestamp time.Time
}

type SnapshotRecord struct {
	Timestamp          string
	WellID             string
	StrainRateSnapshot []float64
}

// BQColdStoreRecord defines the JSON structure for BigQuery raw strain data
type BQColdStoreRecord struct {
	Timestamp      string    `json:"timestamp"`
	SnapshotType   string    `json:"snapshot_type"`
	EventID        string    `json:"event_id,omitempty"`
	WellID         string    `json:"well_id"`
	DurationMs     int       `json:"duration_ms"`
	SampleRateHz   int       `json:"sample_rate_hz"`
	ChannelCount   int       `json:"channel_count"`
	StrainDataJSON string    `json:"strain_data"`
}

type PropagationRecord struct {
	EventID                 string
	SourceWellID            string
	DetectingWellID         string
	DetectionTimestamp      time.Time
	HorizontalDistanceM     float64
	TheoreticalArrivalTimeS float64
	DetectedMagnitude       float64
	ExpectedMagnitude       float64
	MagnitudeRatio          float64
	Formation               string
	WaveVelocityMps         float64
	IsSourceWell            bool
}

type DASMessage struct {
	Timestamp     string        `json:"timestamp"`
	WellID        string        `json:"well_id"`
	WellType      string        `json:"well_type"`
	Formation     string        `json:"formation"`
	StrainRate    []float64     `json:"strain_rate"`
	SchemaVersion string        `json:"schema_version"`
	GroundTruth   []GroundTruth `json:"ground_truth"`
}

type GroundTruth struct {
	EventID             string  `json:"event_id"`
	DetectionMethod     string  `json:"detection_method"`
	Type                string  `json:"type"`
	SourceWell          string  `json:"source_well"`
	IsSourceWell        bool    `json:"is_source_well"`
	HorizontalDistanceM float64 `json:"horizontal_distance_m"`
	Lifecycle           string  `json:"lifecycle"`
}

type EdgeProcessor struct {
	config    *Config
	storagePublisher   *amqp.Channel
	storagePublisherMu sync.Mutex // V20: protects storagePublisher from concurrent goroutine writes.
	// amqp091-go channels are NOT goroutine-safe. All 7 batch writer goroutines
	// call publishStorageRecord concurrently — without this mutex, concurrent
	// PublishWithContext calls corrupt the AMQP frame stream, silently dropping
	// EventDetection and SnapshotRecord messages (root cause of missing multi-well
	// strain data in the 3D visualizer).

	// Bug 3 fix: dedicated channel for the cold-store queue so 640KB cold-store
	// blocks do not block storagePublisherMu and delay hot-path RESOLVED signals.
	coldStorePublisher   *amqp.Channel
	coldStorePublisherMu sync.Mutex

	// Bug 2 fix: cloudPublishCache moved from package-level to struct so
	// handleReset() can atomically clear it, preventing recycled EventIDs from
	// being throttled after a /reset call.
	cloudPublishCache   map[string]*cloudPublishState
	cloudPublishCacheMu sync.Mutex

	ctx       context.Context

	eventManager *EventManager
	wellStates   map[string]*WellState
	wellStatesMu sync.Mutex

	eventMasters   map[string]*EventMaster
	eventMastersMu sync.Mutex

	eventTimestamps map[int64]string
	eventMu         sync.Mutex

	burstTrackersMu sync.Mutex

	eventMasterBuffer    chan EventMaster
	eventDetectionBuffer chan EventDetection
	eventUpdateBuffer    chan EventUpdate
	anomalyBuffer        chan AnomalyRecord
	performanceBuffer    chan WellPerformanceRecord
	snapshotBuffer       chan SnapshotRecord
	propagationBuffer    chan PropagationRecord
	coldStoreBuffer      chan BQColdStoreRecord

	httpServer *http.Server

	messagesProcessed prometheus.Counter
	eventsDetected    prometheus.Counter
	mlPredictions     prometheus.Counter
	bqWrites          prometheus.Counter

	startTime           time.Time
	lastMessageTime     time.Time
	messageCount        int64
	lastMessageCount    int64
	lastRateCalcTime    time.Time
	currentRate         float64
	bqWriteCounts       map[string]int64
	metricsMu           sync.Mutex

	totalRecordsWritten  int64
	totalBytesWritten    int64
	eventsDetectedCount  int64
	metricsWriteMu       sync.Mutex
	
	coldStoreQueueName   string
}

func NewEdgeProcessor(ctx context.Context, config *Config) (*EdgeProcessor, error) {
	messagesProcessed := prometheus.NewCounter(prometheus.CounterOpts{
		Name: "das_messages_processed_total",
		Help: "Total number of DAS messages processed",
	})

	eventsDetected := prometheus.NewCounter(prometheus.CounterOpts{
		Name: "das_events_detected_total",
		Help: "Total number of events detected",
	})

	bqWrites := prometheus.NewCounter(prometheus.CounterOpts{
		Name: "das_bq_writes_total",
		Help: "Total number of BigQuery writes",
	})

	prometheus.MustRegister(messagesProcessed, eventsDetected, bqWrites)

	ep := &EdgeProcessor{
		config:                config,
		ctx:                   ctx,
		eventManager:          &EventManager{events: make(map[string]*EventTracker)},
		wellStates:            make(map[string]*WellState),
		eventMasters:          make(map[string]*EventMaster),
		eventTimestamps:       make(map[int64]string),
		// Bug 2 fix: initialize cloudPublishCache on the struct (not package-level)
		cloudPublishCache:     make(map[string]*cloudPublishState),
		eventMasterBuffer:     make(chan EventMaster, config.MaxBufferSize),
		eventDetectionBuffer:  make(chan EventDetection, config.MaxBufferSize),
		eventUpdateBuffer:     make(chan EventUpdate, config.MaxBufferSize),
		anomalyBuffer:         make(chan AnomalyRecord, config.MaxBufferSize),
		performanceBuffer:     make(chan WellPerformanceRecord, config.MaxBufferSize),
		snapshotBuffer:        make(chan SnapshotRecord, config.MaxBufferSize),
		propagationBuffer:     make(chan PropagationRecord, config.MaxBufferSize),
		coldStoreBuffer:       make(chan BQColdStoreRecord, config.MaxBufferSize),
		messagesProcessed:     messagesProcessed,
		eventsDetected:        eventsDetected,
		bqWrites:              bqWrites,
		startTime:             time.Now(),
		lastRateCalcTime:      time.Now(),
		bqWriteCounts:         make(map[string]int64),
	}

	log.Printf("⚠️ State hydration disabled (Disconnected Mode). Analyzer starts with empty state.")

	go ep.eventMasterBatchWriter(ctx)
	go ep.eventDetectionBatchWriter(ctx)
	go ep.eventUpdateBatchWriter(ctx)
	go ep.anomalyBatchWriter(ctx)
	go ep.performanceBatchWriter(ctx)
	go ep.snapshotBatchWriter(ctx)
	go ep.propagationBatchWriter(ctx)
	go ep.coldStoreBatchWriter(ctx)

	go ep.StartHTTPServer()
	go ep.eventResolutionChecker(ctx)
	go ep.writeCurrentMetricsToDB(ctx)

	log.Printf("✓ Edge processor initialized with v13 schema (Postgres Hot Path)")
	log.Printf("⚙️ CONFIG: FastMinimumThreshold = %f", config.FastMinimumThreshold)
	log.Printf("⚙️ CONFIG: FastSensitivity = %f", config.FastSensitivity)

	return ep, nil
}

func (ep *EdgeProcessor) StartHTTPServer() {
	mux := http.NewServeMux()

	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.Write([]byte("OK"))
	})

	mux.HandleFunc("/reset", ep.handleReset)
	mux.HandleFunc("/metrics", ep.handleMetrics)
	mux.HandleFunc("/status", ep.handleMetrics)
	mux.HandleFunc("/detection_threshold", ep.handleDetectionThreshold)

	mux.Handle("/prometheus", promhttp.Handler())

	ep.httpServer = &http.Server{
		Addr:    ":" + ep.config.APIPort,
		Handler: mux,
	}

	log.Printf("✓ HTTP server starting on :%s", ep.config.APIPort)

	if err := ep.httpServer.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Printf("HTTP server error: %v", err)
	}
}

func (ep *EdgeProcessor) handleReset(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	ep.metricsMu.Lock()
	ep.messageCount = 0
	ep.lastMessageCount = 0
	ep.startTime = time.Now()
	ep.metricsMu.Unlock()

	ep.eventMastersMu.Lock()
	ep.eventMasters = make(map[string]*EventMaster)
	ep.eventMastersMu.Unlock()

	ep.wellStatesMu.Lock()
	ep.wellStates = make(map[string]*WellState)
	ep.wellStatesMu.Unlock()

	ep.eventManager.mu.Lock()
	ep.eventManager.events = make(map[string]*EventTracker)
	ep.eventManager.mu.Unlock()

	// Bug 2 fix: clear the publish-rate-limiting cache so re-injected events
	// with recycled EventIDs (same Unix-second timestamp) are not throttled.
	ep.cloudPublishCacheMu.Lock()
	ep.cloudPublishCache = make(map[string]*cloudPublishState)
	ep.cloudPublishCacheMu.Unlock()

	log.Println("🔄 System state, counters, and cloudPublishCache reset via API")
	w.WriteHeader(http.StatusOK)
	w.Write([]byte("Reset complete"))
}

func (ep *EdgeProcessor) handleMetrics(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Access-Control-Allow-Origin", "*")

	ep.metricsMu.Lock()

	now := time.Now()
	elapsed := now.Sub(ep.lastRateCalcTime).Seconds()
	if elapsed >= 5.0 {
		messagesDelta := ep.messageCount - ep.lastMessageCount
		ep.currentRate = float64(messagesDelta) / elapsed
		ep.lastMessageCount = ep.messageCount
		ep.lastRateCalcTime = now
	}

	messageCount := ep.messageCount
	currentRate := ep.currentRate
	uptime := now.Sub(ep.startTime).Seconds()

	bqCounts := make(map[string]int64)
	for k, v := range ep.bqWriteCounts {
		bqCounts[k] = v
	}

	ep.metricsMu.Unlock()

	ep.eventMastersMu.Lock()
	activeCount := 0
	resolvedCount := 0
	burstCount := 0
	sustainedCount := 0
	evolvingCount := 0
	stableCount := 0
	devolvingCount := 0

	for _, master := range ep.eventMasters {
		if master.LifecyclePhase == "RESOLVED" {
			resolvedCount++
		} else {
			activeCount++
		}

		if master.EventStatus.Valid {
			switch master.EventStatus.StringVal {
			case "EVOLVING":
				evolvingCount++
				sustainedCount++
			case "STABLE":
				stableCount++
				sustainedCount++
			case "DEVOLVING":
				devolvingCount++
				sustainedCount++
			default:
				burstCount++
			}
		}
	}

	totalEvents := activeCount + resolvedCount
	ep.eventMastersMu.Unlock()

	baselineRecordsWritten := messageCount / 10
	reductionPercent := 0.0
	if messageCount > 0 {
		reductionPercent = (1.0 - float64(baselineRecordsWritten)/float64(messageCount)) * 100.0
	}

	detectionRate := 0.0
	if uptime > 0 {
		detectionRate = (float64(totalEvents) / uptime) * 60.0
	}

	response := map[string]interface{}{
		"edge_processing": map[string]interface{}{
			"messages_processed":   messageCount,
			"messages_per_second":  currentRate,
			"uptime_s":             uptime,
		},
		"baseline_reduction": map[string]interface{}{
			"messages_evaluated":         messageCount,
			"baseline_records_written":   baselineRecordsWritten,
			"reduction_percent":          reductionPercent,
		},
		"event_detection": map[string]interface{}{
			"total_events_detected": totalEvents,
			"active_events":         activeCount,
			"resolved_events":       resolvedCount,
		},
		"lifecycle_tracking": map[string]interface{}{
			"burst_total":      burstCount,
			"sustained_total":  sustainedCount,
			"evolving":         evolvingCount,
			"stable":           stableCount,
			"devolving":        devolvingCount,
			"resolved":         resolvedCount,
		},
		"bigquery_writes": map[string]interface{}{
			"anomaly_events":     bqCounts["anomaly_events"],
			"event_masters":      len(ep.eventMasters),
			"well_performance":   bqCounts["well_performance"],
			"snapshots":          bqCounts["snapshots"],
			"propagation":        bqCounts["propagation"],
		},
		"detection_rate_per_min": detectionRate,
	}

	json.NewEncoder(w).Encode(response)
}

func (ep *EdgeProcessor) handleDetectionThreshold(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Access-Control-Allow-Origin", "*")

	perWell := make(map[string]map[string]float64)

	ep.wellStatesMu.Lock()
	for wellID, state := range ep.wellStates {
		adaptive := state.BaselineThreshold
		effective := math.Max(adaptive, ep.config.FastMinimumThreshold)
		perWell[wellID] = map[string]float64{
			"adaptive_threshold":  adaptive,
			"effective_threshold": effective,
		}
	}
	ep.wellStatesMu.Unlock()

	response := map[string]interface{}{
		"global_floor":               ep.config.FastMinimumThreshold,
		"per_well":                   perWell,
		"recommended_source_minimum": ep.config.FastMinimumThreshold * 1.67,
	}
	json.NewEncoder(w).Encode(response)
}

func (ep *EdgeProcessor) writeCurrentMetricsToDB(ctx context.Context) {
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()

	log.Printf("✓ Current metrics publisher started (every 5s)")

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			ep.metricsWriteMu.Lock()
			eventsDetected := ep.eventsDetectedCount
			totalBytes := ep.totalBytesWritten
			ep.metricsWriteMu.Unlock()

			dataSentGB := float64(totalBytes) / 1e9

			ep.publishStorageRecord(ctx, &pb.StorageRecord{
				Payload: &pb.StorageRecord_MetricRecord{
					MetricRecord: &pb.MetricRecord{
						ServiceName: "go_analyzer",
						MetricName:  "events_detected_total",
						Value:       float64(eventsDetected),
						Timestamp:   timestamppb.Now(),
					},
				},
			})

			ep.publishStorageRecord(ctx, &pb.StorageRecord{
				Payload: &pb.StorageRecord_MetricRecord{
					MetricRecord: &pb.MetricRecord{
						ServiceName: "go_analyzer",
						MetricName:  "data_sent_cloud_gb",
						Value:       dataSentGB,
						Timestamp:   timestamppb.Now(),
					},
				},
			})
		}
	}
}

func main() {
	configFile := "config.yaml"
	if len(os.Args) > 1 {
		configFile = os.Args[1]
	}

	configData, err := os.ReadFile(configFile)
	if err != nil {
		log.Fatalf("Error reading config: %v", err)
	}

	var config Config
	if err := yaml.Unmarshal(configData, &config); err != nil {
		log.Fatalf("Error parsing config: %v", err)
	}

	if config.BatchWriteSize == 0 {
		config.BatchWriteSize = 100
	}
	if config.FlushIntervalPropagation == 0 {
		config.FlushIntervalPropagation = 5
	}

	// Bug 9: removed the BQEventsMasterTable/BQEventDetectionsTable/BQEventUpdatesTable
	// Fatalf guard. All BQ writes now flow through edge-uplink (WORM vault). These
	// struct fields are retained in Config for config.yaml parse compatibility only.

	if host := os.Getenv("RABBITMQ_HOST"); host != "" {
		config.RabbitMQHost = host
	}
	if user := os.Getenv("RABBITMQ_USER"); user != "" {
		config.RabbitMQUser = user
	}
	if pass := os.Getenv("RABBITMQ_PASS"); pass != "" {
		config.RabbitMQPass = pass
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	processor, err := NewEdgeProcessor(ctx, &config)
	if err != nil {
		log.Fatalf("Failed to create processor: %v", err)
	}

	connStr := fmt.Sprintf("amqp://%s:%s@%s:%d/",
		config.RabbitMQUser, config.RabbitMQPass,
		config.RabbitMQHost, config.RabbitMQPort)

	conn, err := amqp.Dial(connStr)
	if err != nil {
		log.Fatalf("Failed to connect to RabbitMQ: %v", err)
	}
	defer conn.Close()

	ch, err := conn.Channel()
	if err != nil {
		log.Fatalf("Failed to open channel: %v", err)
	}
	defer ch.Close()

	if err := ch.Qos(config.RabbitMQPrefetchCount, 0, false); err != nil {
		log.Fatalf("Failed to set QoS: %v", err)
	}

	if err := ch.ExchangeDeclare(
		config.RabbitMQExchange,
		"topic",
		true,
		false,
		false,
		false,
		nil,
	); err != nil {
		log.Fatalf("Failed to declare exchange: %v", err)
	}

	queue, err := ch.QueueDeclare(
		config.RabbitMQQueue,
		true,
		false,
		false,
		false,
		nil,
	)
	if err != nil {
		log.Fatalf("Failed to declare queue: %v", err)
	}

	if err := ch.QueueBind(
		queue.Name,
		config.RabbitMQRoutingKey,
		config.RabbitMQExchange,
		false,
		nil,
	); err != nil {
		log.Fatalf("Failed to bind queue: %v", err)
	}

	// Channel 2: hot-path storage (EventMaster, EventDetection, Snapshots, etc.)
	storageCh, err := conn.Channel()
	if err != nil {
		log.Fatalf("Failed to open storage channel: %v", err)
	}
	defer storageCh.Close()

	// Channel 3 (Bug 3 fix): dedicated cold-store channel so 640KB cold-store
	// blocks do not hold storagePublisherMu and delay hot-path RESOLVED signals.
	coldStoreCh, err := conn.Channel()
	if err != nil {
		log.Fatalf("Failed to open cold store channel: %v", err)
	}
	defer coldStoreCh.Close()

	if config.RabbitMQStorageQueue == "" {
		config.RabbitMQStorageQueue = "das.storage.analyzer"
	}
	if config.RabbitMQColdStoreQueue == "" {
		config.RabbitMQColdStoreQueue = "das.cold.data"
	}

	processor.SetStorageChannel(storageCh, config.RabbitMQStorageQueue)
	// Bug 3 fix: use SetColdStoreChannel (new dedicated channel) instead of
	// SetColdStoreQueueName (which shared storageCh and caused head-of-line blocking).
	processor.SetColdStoreChannel(coldStoreCh, config.RabbitMQColdStoreQueue)

	msgs, err := ch.Consume(
		queue.Name,
		"",
		false,
		false,
		false,
		false,
		nil,
	)
	if err != nil {
		log.Fatalf("Failed to register consumer: %v", err)
	}

	log.Printf("✓ Connected to RabbitMQ, consuming from %s", config.RabbitMQQueue)
	log.Printf("✓ Waiting for messages...")

	sigChan := make(chan os.Signal, 1)
	signal.Notify(sigChan, syscall.SIGINT, syscall.SIGTERM)

	go func() {
		for msg := range msgs {
			processor.ProcessMessage(&msg)
		}
	}()

	<-sigChan
	log.Println("Shutting down gracefully...")
	cancel()

	time.Sleep(2 * time.Second)
	log.Println("Shutdown complete")
}
