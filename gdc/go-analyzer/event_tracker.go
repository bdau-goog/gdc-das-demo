package main

import (
	"context"
	"log"
	"sync"
	"time"

	"cloud.google.com/go/bigquery"
)

type EventTracker struct {
	EventID          string
	EventType        string
	OnsetTime        time.Time
	LastSeenTime     time.Time
	PeakMagnitude    float64
	SourceWell       string
	AffectedWells    map[string]DetectionDetail
	State            string
	LastStrainVector []float64
	StabilityScore   float64
	StabilityBuffer  []float64
	LastCloudSync    time.Time
	mu               sync.Mutex
}

type DetectionDetail struct {
	WellID            string
	WellType          string
	DetectionTime     time.Time
	Magnitude         float64
	PeakChannel       int
	PeakDepthM        float64
	Formation         string
	AffectedDepthMinM float64
	AffectedDepthMaxM float64
}

type EventManager struct {
	events map[string]*EventTracker
	mu     sync.Mutex
}

type WellState struct {
	BaselineLocked        bool
	CachedBaselineMean    float64
	CachedBaselineStd     float64
	LastSnapshot          time.Time
	LastPerformanceWrite  time.Time
	EventStartTime        string
	EventDuration         int
	PeakDuringEvent       float64
	PeakStrainSnapshot    []float64
	EventWriteSequence    int
	LastEventWriteTime    time.Time
	
	ActiveLeakEventID         string
	ActiveMicroseismicEventID string

	ColdStoreBuffer       [][]float64
	LastColdStoreDump     time.Time

	BaselineWindow        []float64
	BaselineMean          float64
	BaselineStdDev        float64
	BaselineThreshold     float64
}

func (ep *EdgeProcessor) eventResolutionChecker(ctx context.Context) {
	ticker := time.NewTicker(1 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			ep.eventManager.mu.Lock()
			for eventID, tracker := range ep.eventManager.events {
				timeout := ep.config.EventResolutionTimeoutSec
				if duration, ok := ep.config.EventDurations[tracker.EventType]; ok {
					timeout = duration
				}

				if tracker.State == "DETECTED" && time.Since(tracker.LastSeenTime) > time.Duration(timeout)*time.Second {
					tracker.mu.Lock()
					tracker.State = "RESOLVED"
					tracker.mu.Unlock()

					silenceDuration := time.Since(tracker.LastSeenTime).Seconds()
					totalDuration := tracker.LastSeenTime.Sub(tracker.OnsetTime).Seconds()
					log.Printf("✅ Event %s resolved (Silence: %.1fs, Active Duration: %.1fs, Timeout Config: %ds)", 
						eventID, silenceDuration, totalDuration, timeout)

				// Bug 5 fix: extract sourceDepthM from the detecting well BEFORE building
				// masterRecord so the RESOLVED write does NOT overwrite data["source_depth_m"]
				// with 0. Without this, the Gemini assessor always reads depth_m=0m for all
				// events — because masterRecord previously omitted SourceDepthM, defaulting
				// it to {Float64: 0.0, Valid: false}, which flows through cloud_publisher →
				// edge-uplink → overwrites the Postgres JSONB data field on RESOLVED UPSERTs.
				sourceDepthM := 0.0
				if detail, ok := tracker.AffectedWells[tracker.SourceWell]; ok {
					sourceDepthM = detail.PeakDepthM
				}

				masterRecord := EventMaster{
					EventID:             eventID,
					EventType:           tracker.EventType,
					OnsetTimestamp:      tracker.OnsetTime,
					ResolutionTimestamp: bigquery.NullTimestamp{Timestamp: tracker.LastSeenTime, Valid: true},
					SourceWellID:        tracker.SourceWell,
					SourceMagnitude:     tracker.PeakMagnitude,
					SourceDepthM:        bigquery.NullFloat64{Float64: sourceDepthM, Valid: sourceDepthM > 0},
					LifecyclePhase:      "RESOLVED",
					TotalDurationSeconds: bigquery.NullFloat64{Float64: tracker.LastSeenTime.Sub(tracker.OnsetTime).Seconds(), Valid: true},
					WellsAffectedCount:  bigquery.NullInt64{Int64: int64(len(tracker.AffectedWells)), Valid: true},
					PeakMagnitude:       bigquery.NullFloat64{Float64: tracker.PeakMagnitude, Valid: true},
					CreatedAt:           tracker.OnsetTime,
					UpdatedAt:           time.Now(),
				}
					// V20 Fix: Non-blocking send with explicit warning on drop.
					// The old blocking send (ep.eventMasterBuffer <- masterRecord) held
					// ep.eventManager.mu while waiting for buffer space. If the batch
					// writer goroutines stall (e.g. RabbitMQ down), the buffer fills,
					// this goroutine deadlocks, and ALL message processing in processEvent
					// halts permanently. The non-blocking pattern drops the write (with a
					// loud warning) rather than deadlocking the entire analyzer.
					// Buffer capacity is 10,000 — a drop here is extremely rare in practice.
					select {
					case ep.eventMasterBuffer <- masterRecord:
					default:
						log.Printf("🚨 CRITICAL: eventMasterBuffer FULL — RESOLVED write DROPPED for event %s. Event will remain ACTIVE in DB. Check batch writer health.", eventID)
					}

					ep.eventMastersMu.Lock()
					if master, exists := ep.eventMasters[eventID]; exists {
						master.LifecyclePhase = "RESOLVED"
						master.ResolutionTimestamp = masterRecord.ResolutionTimestamp
						master.TotalDurationSeconds = masterRecord.TotalDurationSeconds
						master.PeakMagnitude = masterRecord.PeakMagnitude
						master.EventStatus = bigquery.NullString{StringVal: "RESOLVED", Valid: true}
						master.UpdatedAt = time.Now()
					}
					ep.eventMastersMu.Unlock()

				// Bug 5 fix: reuse sourceDepthM computed above (was duplicate extraction).
				ep.publishAssessmentRequest(eventID, "RESOLVED", tracker.EventType, tracker.SourceWell,
					tracker.LastSeenTime.Sub(tracker.OnsetTime).Seconds(), tracker.StabilityScore, tracker.PeakMagnitude, sourceDepthM, len(tracker.AffectedWells))

					updateRecord := EventUpdate{
						EventID:                   eventID,
						UpdateTimestamp:           time.Now(),
						UpdateType:                bigquery.NullString{StringVal: "RESOLUTION", Valid: true},
						CurrentStatus:             bigquery.NullString{StringVal: "RESOLVED", Valid: true},
						CurrentMagnitude:          bigquery.NullFloat64{Float64: tracker.PeakMagnitude, Valid: true},
						CumulativeDurationSeconds: bigquery.NullFloat64{Float64: tracker.LastSeenTime.Sub(tracker.OnsetTime).Seconds(), Valid: true},
						WellsCurrentlyAffected:    bigquery.NullInt64{Int64: int64(len(tracker.AffectedWells)), Valid: true},
						MaxMagnitudeObserved:      bigquery.NullFloat64{Float64: tracker.PeakMagnitude, Valid: true},
						CreatedAt:                 time.Now(),
					}
					select {
					case ep.eventUpdateBuffer <- updateRecord:
					default:
						log.Printf("🚨 CRITICAL: eventUpdateBuffer FULL — RESOLUTION update DROPPED for event %s.", eventID)
					}
					
					ep.wellStatesMu.Lock()
					for _, s := range ep.wellStates {
						if s.ActiveLeakEventID == eventID {
							s.ActiveLeakEventID = ""
						}
						if s.ActiveMicroseismicEventID == eventID {
							s.ActiveMicroseismicEventID = ""
						}
					}
					ep.wellStatesMu.Unlock()
				}
			}
			ep.eventManager.mu.Unlock()
		}
	}
}
