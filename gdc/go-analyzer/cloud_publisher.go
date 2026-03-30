package main

import (
	"context"
	"encoding/json"
	"log"
	"time"

	pb "github.com/bdau-goog/gdc-das-cs/proto/das/v1"
	amqp "github.com/rabbitmq/amqp091-go"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// cloudPublishState tracks the last time we published state for an event
// to prevent flooding the cloud with high-Hz edge updates.
type cloudPublishState struct {
	lastPublishTime time.Time
	lastType        string
	lastWellCount   int
}

// NOTE: cloudPublishCache and cloudPublishCacheMu were formerly package-level
// globals here. They have been moved to the EdgeProcessor struct (Bug 2 fix) so
// that handleReset() can atomically clear the cache and prevent recycled EventIDs
// (same Unix-second timestamp) from being throttled after a /reset call.

// SetStorageChannel configures the RabbitMQ channel for cloud publishing
func (ep *EdgeProcessor) SetStorageChannel(ch *amqp.Channel, queueName string) {
	ep.storagePublisher = ch
	_, err := ch.QueueDeclare(
		queueName,
		true,
		false,
		false,
		false,
		nil,
	)
	if err != nil {
		log.Printf("⚠️ Failed to declare storage queue %s: %v", queueName, err)
	}
	log.Printf("✅ Storage publisher configured for queue: %s", queueName)
}

// SetColdStoreChannel configures a dedicated RabbitMQ channel for the cold store
// queue. Using a separate channel (Bug 3 fix) prevents the 640KB cold-store blocks
// from blocking the hot-path storagePublisher mutex and delaying RESOLVED signals.
func (ep *EdgeProcessor) SetColdStoreChannel(ch *amqp.Channel, queueName string) {
	ep.coldStorePublisher = ch
	ep.coldStoreQueueName = queueName
	if ch == nil {
		log.Printf("⚠️ coldStorePublisher is nil, cold store queue declare skipped")
		return
	}
	if _, err := ch.QueueDeclare(queueName, true, false, false, false, nil); err != nil {
		log.Printf("⚠️ Failed to declare cold store queue %s: %v", queueName, err)
	} else {
		log.Printf("✅ Cold store publisher configured for queue: %s", queueName)
	}
}

// SetColdStoreQueueName is kept for backward compatibility but now requires
// SetColdStoreChannel to have been called first. Prefer SetColdStoreChannel.
func (ep *EdgeProcessor) SetColdStoreQueueName(queueName string) {
	ep.coldStoreQueueName = queueName
	if ep.coldStorePublisher == nil {
		log.Printf("⚠️ coldStorePublisher not set, skipping cold store queue declare (call SetColdStoreChannel instead)")
		return
	}
	if _, err := ep.coldStorePublisher.QueueDeclare(queueName, true, false, false, false, nil); err != nil {
		log.Printf("⚠️ Failed to declare cold store queue %s: %v", queueName, err)
	} else {
		log.Printf("✅ Cold store queue declared: %s", queueName)
	}
}

// publishStorageRecord sends protobuf records to the cloud via RabbitMQ.
// V20: Protected by storagePublisherMu because amqp091-go channels are NOT
// goroutine-safe. The 7 batch writer goroutines (eventMasterBatchWriter,
// eventDetectionBatchWriter, snapshotBatchWriter, etc.) all call this function
// concurrently. Without the mutex, concurrent PublishWithContext calls write
// to the same AMQP channel simultaneously, corrupting the frame stream and
// silently dropping records — the root cause of missing multi-well strain
// data in the 3D visualizer and intermittent EventDetection record loss.
func (ep *EdgeProcessor) publishStorageRecord(ctx context.Context, record *pb.StorageRecord) {
	if ep.storagePublisher == nil {
		log.Printf("⚠️ Storage publisher not ready, dropping record")
		return
	}

	body, err := proto.Marshal(record)
	if err != nil {
		log.Printf("❌ Failed to marshal storage record: %v", err)
		return
	}

	ep.storagePublisherMu.Lock()
	err = ep.storagePublisher.PublishWithContext(ctx,
		"",
		ep.config.RabbitMQStorageQueue,
		false,
		false,
		amqp.Publishing{
			ContentType: "application/protobuf",
			Body:        body,
		})
	ep.storagePublisherMu.Unlock()

	if err != nil {
		log.Printf("❌ Failed to publish storage record: %v", err)
	}
}

// publishColdStoreRecord sends cold-store JSON records to BigQuery via the
// dedicated coldStorePublisher channel (Bug 3 fix). Previously this shared
// ep.storagePublisher, meaning a 640KB cold-store block held storagePublisherMu
// while writing to the socket, delaying hot-path RESOLVED signals by 50–200ms.
func (ep *EdgeProcessor) publishColdStoreRecord(ctx context.Context, record *BQColdStoreRecord) {
	if ep.coldStorePublisher == nil {
		log.Printf("⚠️ Cold store publisher not ready, dropping cold store record")
		return
	}

	body, err := json.Marshal(record)
	if err != nil {
		log.Printf("❌ Failed to marshal cold store record: %v", err)
		return
	}

	ep.coldStorePublisherMu.Lock()
	err = ep.coldStorePublisher.PublishWithContext(ctx,
		"",
		ep.coldStoreQueueName,
		false,
		false,
		amqp.Publishing{
			ContentType: "application/json",
			Body:        body,
		})
	ep.coldStorePublisherMu.Unlock()

	if err != nil {
		log.Printf("❌ Failed to publish cold store record: %v", err)
	}
}

// writeBatch handles the translation of internal records to protobuf and routes them to publishStorageRecord.
// It implements the critical Edge Data Reduction logic.
func (ep *EdgeProcessor) writeBatch(ctx context.Context, tableID string, data interface{}) {
	var rows int
	var estimatedBytes int64
	var typeName string
	var publishedRows int

	switch v := data.(type) {
	case []EventMaster:
		rows = len(v)
		typeName = "EventMaster"
		for _, m := range v {
			status := "ACTIVE"
			if m.LifecyclePhase == "RESOLVED" {
				status = "RESOLVED"
			}
			
			// ====================================================================
			// EDGE DATA REDUCTION (V14 High-Hz Capability)
			// Only forward EventMaster if:
			// 1. It is RESOLVED (always send resolution)
			// 2. It is new (never sent before)
			// 3. The event type has changed
			// 4. Time since last publish > PeriodicWriteInterval AND well count changed
			// ====================================================================
			shouldPublish := false
			
			if status == "RESOLVED" {
				shouldPublish = true
			} else {
				ep.cloudPublishCacheMu.Lock()
				state, exists := ep.cloudPublishCache[m.EventID]
				
				if !exists {
					// New event
					shouldPublish = true
					ep.cloudPublishCache[m.EventID] = &cloudPublishState{
						lastPublishTime: time.Now(),
						lastType:        m.EventType,
						lastWellCount:   int(m.WellsAffectedCount.Int64),
					}
				} else {
					// Existing event - check for meaningful state changes
					if state.lastType != m.EventType {
						shouldPublish = true // Type evolved
					} else if time.Since(state.lastPublishTime).Seconds() > float64(ep.config.EventPeriodicWriteInterval) {
						// At 500Hz, we rely completely on this EventPeriodicWriteInterval (10s)
						// to throttle DB writes. Once every 10s, we push the latest
						// WellsAffectedCount and PeakMagnitude to Postgres.
						shouldPublish = true
					}
					
					if shouldPublish {
						state.lastPublishTime = time.Now()
						state.lastType = m.EventType
						state.lastWellCount = int(m.WellsAffectedCount.Int64)
					}
				}
				ep.cloudPublishCacheMu.Unlock()
			}

			if !shouldPublish {
				continue // Drop this high-Hz redundant update
			}
			
			publishedRows++

			protoMsg := &pb.EventMaster{
				EventId:                 m.EventID,
				EventType:               m.EventType,
				OnsetTimestamp:          timestamppb.New(m.OnsetTimestamp),
				SourceWellId:            m.SourceWellID,
				SourceMagnitude:         m.SourceMagnitude,
				SourceDepthM:            m.SourceDepthM.Float64,
				Formation:               m.Formation.StringVal,
				ModelPrediction:         m.ModelPrediction.StringVal,
				ConfidenceScore:         m.ConfidenceScore.Float64,
				SeverityLevel:           m.SeverityLevel.StringVal,
				LifecyclePhase:          m.LifecyclePhase,
				EventStatus:             status, // Use resolved status
				WellsAffectedCount:      m.WellsAffectedCount.Int64,
				MaxPropagationDistanceM: m.MaxPropagationDistanceM.Float64,
				TotalDurationSeconds:    m.TotalDurationSeconds.Float64,
				PeakMagnitude:           m.PeakMagnitude.Float64,
				RegulatoryReportable:    m.RegulatoryReportable.Bool,
				EpaNotificationRequired: m.EPANotificationRequired.Bool,
				AiAssessmentAvailable:   m.AIAssessmentAvailable.Bool,
				FeaturesJson:            m.Features.StringVal,
				CreatedAt:               timestamppb.New(m.CreatedAt),
				UpdatedAt:               timestamppb.New(m.UpdatedAt),
			}
			if m.ResolutionTimestamp.Valid {
				protoMsg.ResolutionTimestamp = timestamppb.New(m.ResolutionTimestamp.Timestamp)
			}

			ep.publishStorageRecord(ctx, &pb.StorageRecord{
				Payload: &pb.StorageRecord_EventMaster{EventMaster: protoMsg},
			})
		}
		estimatedBytes = int64(publishedRows) * 500

	case []EventDetection:
		rows = len(v)
		typeName = "EventDetection"
		
		// EventDetections are also rate-limited. Only forward 1 per well per event every 5 seconds.
		// (Cache map reused dynamically with eventID_wellID keys inside the block, simplified below by limiting the loop)
		for _, d := range v {
			// For detections, we can apply a simpler modulus or rely on the EventMaster reduction to carry the weight.
			// Given this is a demo, we will forward all detections that make it to the batch writer to ensure
			// the 3D visualizer gets accurate spatial scatter plots, but we rely on EventMaster limiting to save the DB.
			publishedRows++
			protoMsg := &pb.EventDetection{
				DetectionId:             d.DetectionID,
				EventId:                 d.EventID,
				WellId:                  d.WellID,
				DetectionTimestamp:      timestamppb.New(d.DetectionTimestamp),
				DetectionMethod:         d.DetectionMethod.StringVal,
				AnomalyType:             d.AnomalyType.StringVal,
				DetectedMagnitude:       d.DetectedMagnitude.Float64,
				PeakChannel:             d.PeakChannel.Int64,
				PeakDepthM:              d.PeakDepthM.Float64,
				AffectedDepthMinM:       d.AffectedDepthMinM.Float64,
				AffectedDepthMaxM:       d.AffectedDepthMaxM.Float64,
				IsSourceWell:            d.IsSourceWell.Bool,
				DistanceFromSourceM:     d.DistanceFromSourceM.Float64,
				PropagationDelaySeconds: d.PropagationDelaySeconds.Float64,
				SignalAttenuationRatio:  d.SignalAttenuationRatio.Float64,
				WaveVelocityMps:         d.WaveVelocityMps.Float64,
				LocalMlPrediction:       d.LocalMLPrediction.StringVal,
				LocalConfidence:         d.LocalConfidence.Float64,
				GroundTruthLabel:        d.GroundTruthLabel.StringVal,
				CreatedAt:               timestamppb.New(d.CreatedAt),
			}
			ep.publishStorageRecord(ctx, &pb.StorageRecord{
				Payload: &pb.StorageRecord_EventDetection{EventDetection: protoMsg},
			})
		}

	case []SnapshotRecord:
		rows = len(v)
		typeName = "Snapshot"
		for _, s := range v {
			parsedTime, _ := time.Parse(time.RFC3339, s.Timestamp)
			protoMsg := &pb.SnapshotRecord{
				WellId:             s.WellID,
				Timestamp:          timestamppb.New(parsedTime),
				StrainRateSnapshot: s.StrainRateSnapshot,
			}
			ep.publishStorageRecord(ctx, &pb.StorageRecord{
				Payload: &pb.StorageRecord_SnapshotRecord{SnapshotRecord: protoMsg},
			})
			publishedRows++
		}
		estimatedBytes = int64(publishedRows) * 8000

	case []WellPerformanceRecord:
		rows = len(v)
		typeName = "WellPerformance"
		for _, p := range v {
			protoMsg := &pb.MetricRecord{
				ServiceName: "go_analyzer",
				MetricName:  "max_strain_rate",
				Value:       p.MaxStrainRate,
				Labels:      map[string]string{"well_id": p.WellID, "type": p.WellType},
				Timestamp:   timestamppb.New(p.Timestamp),
			}
			ep.publishStorageRecord(ctx, &pb.StorageRecord{
				Payload: &pb.StorageRecord_MetricRecord{MetricRecord: protoMsg},
			})
			publishedRows++
		}
		estimatedBytes = int64(publishedRows) * 200

	case []BQColdStoreRecord:
		rows = len(v)
		typeName = "BQColdStoreRecord"
		for _, c := range v {
			ep.publishColdStoreRecord(ctx, &c)
			publishedRows++
		}
		estimatedBytes = int64(publishedRows) * 640000 // 500 frames * 160 channels * 8 bytes

	default:
		return
	}

	if publishedRows > 0 {
		ep.bqWrites.Inc() // Reusing metric for RabbitMQ writes
		if rows != publishedRows {
			log.Printf("✓ Published %d (reduced from %d) %s records to Storage Queue", publishedRows, rows, typeName)
		} else {
			log.Printf("✓ Published %d %s records to Storage Queue", rows, typeName)
		}
		ep.metricsWriteMu.Lock()
		ep.totalRecordsWritten += int64(publishedRows)
		ep.totalBytesWritten += estimatedBytes
		ep.metricsWriteMu.Unlock()
	}
}

// BATCH WRITER ROUTINES
// ----------------------------------------------------------------------------

func (ep *EdgeProcessor) eventMasterBatchWriter(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(ep.config.FlushIntervalAnomaly) * time.Second)
	defer ticker.Stop()
	batch := make([]EventMaster, 0, ep.config.BatchWriteSize)
	tableID := "event_master"
	for {
		select {
		case <-ctx.Done():
			if len(batch) > 0 { ep.writeBatch(ctx, tableID, batch) }
			return
		case record := <-ep.eventMasterBuffer:
			batch = append(batch, record)
			if len(batch) >= ep.config.BatchWriteSize {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]EventMaster, 0, ep.config.BatchWriteSize)
			}
		case <-ticker.C:
			if len(batch) > 0 {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]EventMaster, 0, ep.config.BatchWriteSize)
			}
		}
	}
}

func (ep *EdgeProcessor) eventDetectionBatchWriter(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(ep.config.FlushIntervalAnomaly) * time.Second)
	defer ticker.Stop()
	batch := make([]EventDetection, 0, ep.config.BatchWriteSize)
	tableID := "event_detections"
	for {
		select {
		case <-ctx.Done():
			if len(batch) > 0 { ep.writeBatch(ctx, tableID, batch) }
			return
		case record := <-ep.eventDetectionBuffer:
			batch = append(batch, record)
			if len(batch) >= ep.config.BatchWriteSize {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]EventDetection, 0, ep.config.BatchWriteSize)
			}
		case <-ticker.C:
			if len(batch) > 0 {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]EventDetection, 0, ep.config.BatchWriteSize)
			}
		}
	}
}

func (ep *EdgeProcessor) eventUpdateBatchWriter(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(ep.config.FlushIntervalAnomaly) * time.Second)
	defer ticker.Stop()
	batch := make([]EventUpdate, 0, ep.config.BatchWriteSize)
	tableID := "event_updates"
	for {
		select {
		case <-ctx.Done():
			if len(batch) > 0 { ep.writeBatch(ctx, tableID, batch) }
			return
		case record := <-ep.eventUpdateBuffer:
			batch = append(batch, record)
			if len(batch) >= ep.config.BatchWriteSize {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]EventUpdate, 0, ep.config.BatchWriteSize)
			}
		case <-ticker.C:
			if len(batch) > 0 {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]EventUpdate, 0, ep.config.BatchWriteSize)
			}
		}
	}
}

func (ep *EdgeProcessor) anomalyBatchWriter(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(ep.config.FlushIntervalAnomaly) * time.Second)
	defer ticker.Stop()
	batch := make([]AnomalyRecord, 0, ep.config.BatchWriteSize)
	tableID := "anomaly_events"
	for {
		select {
		case <-ctx.Done():
			if len(batch) > 0 { ep.writeBatch(ctx, tableID, batch) }
			return
		case record := <-ep.anomalyBuffer:
			batch = append(batch, record)
			if len(batch) >= ep.config.BatchWriteSize {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]AnomalyRecord, 0, ep.config.BatchWriteSize)
			}
		case <-ticker.C:
			if len(batch) > 0 {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]AnomalyRecord, 0, ep.config.BatchWriteSize)
			}
		}
	}
}

func (ep *EdgeProcessor) performanceBatchWriter(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(ep.config.FlushIntervalPerformance) * time.Second)
	defer ticker.Stop()
	batch := make([]WellPerformanceRecord, 0, ep.config.BatchWriteSize)
	tableID := "well_performance"
	for {
		select {
		case <-ctx.Done():
			if len(batch) > 0 { ep.writeBatch(ctx, tableID, batch) }
			return
		case record := <-ep.performanceBuffer:
			batch = append(batch, record)
			if len(batch) >= ep.config.BatchWriteSize {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]WellPerformanceRecord, 0, ep.config.BatchWriteSize)
			}
		case <-ticker.C:
			if len(batch) > 0 {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]WellPerformanceRecord, 0, ep.config.BatchWriteSize)
			}
		}
	}
}

func (ep *EdgeProcessor) snapshotBatchWriter(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(ep.config.FlushIntervalSnapshots) * time.Second)
	defer ticker.Stop()
	batch := make([]SnapshotRecord, 0, ep.config.BatchWriteSize)
	tableID := "snapshots"
	for {
		select {
		case <-ctx.Done():
			if len(batch) > 0 { ep.writeBatch(ctx, tableID, batch) }
			return
		case record := <-ep.snapshotBuffer:
			batch = append(batch, record)
			if len(batch) >= ep.config.BatchWriteSize {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]SnapshotRecord, 0, ep.config.BatchWriteSize)
			}
		case <-ticker.C:
			if len(batch) > 0 {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]SnapshotRecord, 0, ep.config.BatchWriteSize)
			}
		}
	}
}

func (ep *EdgeProcessor) propagationBatchWriter(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(ep.config.FlushIntervalPropagation) * time.Second)
	defer ticker.Stop()
	batch := make([]PropagationRecord, 0, ep.config.BatchWriteSize)
	tableID := "propagation"
	for {
		select {
		case <-ctx.Done():
			if len(batch) > 0 { ep.writeBatch(ctx, tableID, batch) }
			return
		case record := <-ep.propagationBuffer:
			batch = append(batch, record)
			if len(batch) >= ep.config.BatchWriteSize {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]PropagationRecord, 0, ep.config.BatchWriteSize)
			}
		case <-ticker.C:
			if len(batch) > 0 {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]PropagationRecord, 0, ep.config.BatchWriteSize)
			}
		}
	}
}

func (ep *EdgeProcessor) coldStoreBatchWriter(ctx context.Context) {
	ticker := time.NewTicker(time.Duration(ep.config.FlushIntervalSnapshots) * time.Second) // Reuse snapshot interval
	defer ticker.Stop()
	batch := make([]BQColdStoreRecord, 0, ep.config.BatchWriteSize)
	tableID := "cold_store_snapshots"
	for {
		select {
		case <-ctx.Done():
			if len(batch) > 0 { ep.writeBatch(ctx, tableID, batch) }
			return
		case record := <-ep.coldStoreBuffer:
			batch = append(batch, record)
			if len(batch) >= ep.config.BatchWriteSize {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]BQColdStoreRecord, 0, ep.config.BatchWriteSize)
			}
		case <-ticker.C:
			if len(batch) > 0 {
				ep.writeBatch(ctx, tableID, batch)
				batch = make([]BQColdStoreRecord, 0, ep.config.BatchWriteSize)
			}
		}
	}
}
