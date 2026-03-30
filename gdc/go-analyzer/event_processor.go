package main

import (
	"encoding/json"
	"fmt"
	"log"
	"math"
	"time"

	"cloud.google.com/go/bigquery"
	pb "github.com/bdau-goog/gdc-das-cs/proto/das/v1"
	amqp "github.com/rabbitmq/amqp091-go"
	"google.golang.org/protobuf/proto"
)

// writePerformanceMetrics extracts standard performance data
func (ep *EdgeProcessor) writePerformanceMetrics(wellID, wellType string, strainRate []float64, timestamp, formation string) {
	maxStrain := 0.0
	for _, val := range strainRate {
		if val > maxStrain {
			maxStrain = val
		}
	}

	sumSquares := 0.0
	for _, val := range strainRate {
		sumSquares += val * val
	}
	rmsStrain := math.Sqrt(sumSquares / float64(len(strainRate)))

	parsedTime, _ := time.Parse(time.RFC3339, timestamp)

	select {
	case ep.performanceBuffer <- WellPerformanceRecord{
		Timestamp:           parsedTime,
		WellID:              wellID,
		WellType:            wellType,
		Formation:           formation,
		MaxStrainRate:       maxStrain,
		RMSStrainRate:       rmsStrain,
		ProcessingTimestamp: time.Now(),
	}:
	default:
	}
}

// createEventMasterInMemoryLocked must be called with eventMastersMu Locked
func (ep *EdgeProcessor) createEventMasterInMemoryLocked(eventID, sourceWell, eventType string,
	magnitude float64, timestamp time.Time, formation string, peakDepthM float64,
	groundTruth []GroundTruth) {

	if _, exists := ep.eventMasters[eventID]; exists {
		log.Printf("🔄 Event master already exists for %s (multi-well detection)", eventID)
		return
	}

	severity := "MEDIUM"
	effectiveType := eventType

	switch effectiveType {
	case "surface_casing_leak", "aquifer_breach":
		severity = "CRITICAL"
	case "packer_bypass":
		severity = "HIGH"
	case "microseismic_local":
		if peakDepthM < 500.0 {
			severity = "CRITICAL"
		} else if magnitude > 1.5 {
			severity = "HIGH"
		} else {
			severity = "LOW"
		}
	case "microseismic_regional":
		severity = "LOW"
	case "normal_operations":
		severity = "LOW"
	default:
		if magnitude > 0.01 {
			severity = "HIGH"
		} else if magnitude > 0.005 {
			severity = "MEDIUM"
		} else {
			severity = "LOW"
		}
	}

	master := &EventMaster{
		EventID:                 eventID,
		EventType:               eventType,
		OnsetTimestamp:          timestamp,
		SourceWellID:            sourceWell,
		SourceMagnitude:         magnitude,
		SourceDepthM:            bigquery.NullFloat64{Float64: peakDepthM, Valid: peakDepthM > 0},
		Formation:               bigquery.NullString{StringVal: formation, Valid: formation != ""},
		LifecyclePhase:          "ACTIVE",
		EventStatus:             bigquery.NullString{StringVal: "EVOLVING", Valid: true},
		SeverityLevel:           bigquery.NullString{StringVal: severity, Valid: true},
		WellsAffectedCount:      bigquery.NullInt64{Int64: 1, Valid: true},
		PeakMagnitude:           bigquery.NullFloat64{Float64: magnitude, Valid: true},
		RegulatoryReportable:    bigquery.NullBool{Bool: magnitude > 0.01, Valid: true},
		EPANotificationRequired: bigquery.NullBool{Bool: magnitude > 0.01, Valid: true},
		CreatedAt:               time.Now(),
		UpdatedAt:               time.Now(),
	}

	ep.eventMasters[eventID] = master

	select {
	case ep.eventMasterBuffer <- *master:
		log.Printf("💾 INITIAL WRITE: Event master %s written to Postgres (type=%s, wells=1)",
			eventID, eventType)
	default:
		log.Printf("⚠️ Master buffer full for initial write of event %s", eventID)
	}
}

func (ep *EdgeProcessor) writeEventDetection(eventID, wellID string,
	magnitude float64, timestamp time.Time, isSource bool,
	distance float64, peakChannel int, peakDepthM float64,
	formation string, affectedDepthMin, affectedDepthMax float64,
	groundTruth []GroundTruth) {

	detectionID := fmt.Sprintf("%s_%s_%d", eventID, wellID, timestamp.Unix())

	var gtJSON bigquery.NullString
	if len(groundTruth) > 0 {
		gtBytes, _ := json.Marshal(groundTruth)
		gtJSON = bigquery.NullString{StringVal: string(gtBytes), Valid: true}
	}

	detection := EventDetection{
		DetectionID:             detectionID,
		EventID:                 eventID,
		WellID:                  wellID,
		DetectionTimestamp:      timestamp,
		DetectionMethod:         bigquery.NullString{StringVal: "threshold", Valid: true},
		AnomalyType:             bigquery.NullString{StringVal: "fast_acoustic", Valid: true},
		DetectedMagnitude:       bigquery.NullFloat64{Float64: magnitude, Valid: true},
		PeakChannel:             bigquery.NullInt64{Int64: int64(peakChannel), Valid: true},
		PeakDepthM:              bigquery.NullFloat64{Float64: peakDepthM, Valid: true},
		AffectedDepthMinM:       bigquery.NullFloat64{Float64: affectedDepthMin, Valid: true},
		AffectedDepthMaxM:       bigquery.NullFloat64{Float64: affectedDepthMax, Valid: true},
		IsSourceWell:            bigquery.NullBool{Bool: isSource, Valid: true},
		DistanceFromSourceM:     bigquery.NullFloat64{Float64: distance, Valid: true},
		GroundTruthLabel:        gtJSON,
		CreatedAt:               time.Now(),
	}

	select {
	case ep.eventDetectionBuffer <- detection:
	default:
		log.Printf("⚠️ Event detection buffer full for %s/%s", eventID, wellID)
	}
}

func (ep *EdgeProcessor) processEvent(wellID string, wellType string, strainRate []float64,
	timestamp string, formation string, groundTruthAll []GroundTruth) {

	_, currentPeak, peakChannel := calculateMetrics(strainRate)
	peakDepthM := float64(peakChannel) * (ep.config.FiberLengthM / float64(len(strainRate)))

	affectedChannels := findAffectedChannels(strainRate, currentPeak*ep.config.AffectedDepthThreshold)
	affectedDepthMin := float64(affectedChannels[0]) * (ep.config.FiberLengthM / float64(len(strainRate)))
	affectedDepthMax := float64(affectedChannels[len(affectedChannels)-1]) * (ep.config.FiberLengthM / float64(len(strainRate)))

	ep.wellStatesMu.Lock()
	state, exists := ep.wellStates[wellID]
	if !exists {
		state = &WellState{
			LastSnapshot: time.Now(),
		}
		ep.wellStates[wellID] = state
	}
	ep.wellStatesMu.Unlock()

	if state.ActiveLeakEventID == "" && state.ActiveMicroseismicEventID == "" {
		state.updateBaseline(currentPeak)
	}

	var threshold float64
	var baselineMean, baselineStd float64
	if len(state.BaselineWindow) >= 600 {
		threshold = math.Max(state.BaselineThreshold, ep.config.FastMinimumThreshold)
		baselineMean = state.BaselineMean
		baselineStd = state.BaselineStdDev
	} else {
		baselineMean, baselineStd = calculateRobustBaseline(strainRate,
			state.BaselineLocked, state.CachedBaselineMean, state.CachedBaselineStd)
		threshold = math.Max(baselineMean+ep.config.FastSensitivity*baselineStd,
			ep.config.FastMinimumThreshold)
	}

	isAboveThreshold := currentPeak > threshold

	if isAboveThreshold {
		parsedTime, _ := time.Parse(time.RFC3339, timestamp)
		eventTimestamp := parsedTime.Unix()
		var eventID string
		var foundExisting bool

		var eventType string = "unknown"

		if state.ActiveLeakEventID != "" {
			ep.eventManager.mu.Lock()
			if t, exists := ep.eventManager.events[state.ActiveLeakEventID]; exists && t.State == "DETECTED" && isLeakEventType(t.EventType) {
				eventID = state.ActiveLeakEventID
				foundExisting = true
			} else {
				log.Printf("🔧 Self-healing stale ActiveLeakEventID=%s for well=%s", state.ActiveLeakEventID, wellID)
				state.ActiveLeakEventID = ""
			}
			ep.eventManager.mu.Unlock()
		}
		if !foundExisting && state.ActiveMicroseismicEventID != "" {
			ep.eventManager.mu.Lock()
			if t, exists := ep.eventManager.events[state.ActiveMicroseismicEventID]; exists && t.State == "DETECTED" && !isLeakEventType(t.EventType) {
				eventID = state.ActiveMicroseismicEventID
				foundExisting = true
			} else {
				log.Printf("🔧 Self-healing stale ActiveMicroseismicEventID=%s for well=%s", state.ActiveMicroseismicEventID, wellID)
				state.ActiveMicroseismicEventID = ""
			}
			ep.eventManager.mu.Unlock()
		}

		if !foundExisting {
			ep.eventMastersMu.Lock()
			for id, master := range ep.eventMasters {
				if master.LifecyclePhase != "ACTIVE" {
					continue
				}

				timeDiff := math.Abs(parsedTime.Sub(master.OnsetTimestamp).Seconds())

				if timeDiff <= 5.0 {
					eventID = id
					foundExisting = true
					break
				}
			}

			if !foundExisting {
				eventID = fmt.Sprintf("EVT-%d", eventTimestamp)

				// PRE-CLASSIFY before the initial Postgres write. This prevents
				// "unknown" from ever being persisted as a permanent event type.
				//
				// Root cause of EVT-*|unknown|ACTIVE orphan bug (2026-03-04):
				// If go-analyzer restarts after the initial INSERT but before the
				// standard classifySpatial pass executes (and updates the type),
				// the in-memory EventTracker is lost. With no tracker, the resolution
				// checker never fires, leaving Postgres permanently stuck at "unknown|ACTIVE".
				//
				// Fix: Run classifySpatial on a single-well snapshot HERE so the very
				// first INSERT always carries the correct physics-derived type.
				initialAffectedWells := map[string]DetectionDetail{
					wellID: {
						WellID:            wellID,
						WellType:          wellType,
						DetectionTime:     parsedTime,
						Magnitude:         currentPeak,
						PeakChannel:       peakChannel,
						PeakDepthM:        peakDepthM,
						Formation:         formation,
						AffectedDepthMinM: affectedDepthMin,
						AffectedDepthMaxM: affectedDepthMax,
					},
				}
				eventType = classifySpatial(initialAffectedWells, 0.0, 0.0)
				log.Printf("🔬 PRE-CLASSIFY new event %s on %s (%s): initial type=%s", eventID, wellID, wellType, eventType)

				ep.createEventMasterInMemoryLocked(eventID, wellID, eventType, currentPeak,
					parsedTime, formation, peakDepthM, groundTruthAll)

				ep.metricsWriteMu.Lock()
				ep.eventsDetectedCount++
				ep.metricsWriteMu.Unlock()
			}
			ep.eventMastersMu.Unlock()
		}

		ep.eventManager.mu.Lock()
		defer ep.eventManager.mu.Unlock()

		tracker, exists := ep.eventManager.events[eventID]

		if !exists {
			tracker = &EventTracker{
				EventID:          eventID,
				EventType:        eventType,
				OnsetTime:        parsedTime,
				LastSeenTime:     parsedTime,
				PeakMagnitude:    currentPeak,
				SourceWell:       wellID,
				AffectedWells:    make(map[string]DetectionDetail),
				State:            "DETECTED",
				LastStrainVector: make([]float64, len(strainRate)),
				StabilityScore:   0.0,
				StabilityBuffer:  make([]float64, 0),
			}
			copy(tracker.LastStrainVector, strainRate)
			ep.eventManager.events[eventID] = tracker

			// ================================================================
			// IMMEDIATE ACTIVE-WELL REGISTRATION (V21 — Leak Detection Fix)
			//
			// Problem introduced by V20's unconditional seismic→leak guard:
			//
			// The guard correctly blocks transitions for 5s (no wellCount
			// restriction). However, shouldUpdate=false during the guard window
			// means ActiveMicroseismicEventID is never set (it's only written
			// inside the shouldUpdate block). The time-based event lookup uses
			// timeDiff <= 5.0s — exactly the guard duration. When the next frame
			// arrives at t=5.001s, timeDiff exceeds 5.0s, the loop finds nothing,
			// and a BRAND NEW event is created with duration=0, resetting the
			// guard. This infinite cycle permanently prevents leak classification.
			//
			// Fix: Register the new event in ActiveMicroseismicEventID immediately
			// so all subsequent frames use the direct ID lookup path (bypassing
			// the time-window search). The baseline also stops updating, which
			// is correct — the signal is above threshold due to an active event.
			// When the guard finally opens (duration >= 5s), shouldUpdate fires,
			// which then moves the ID from ActiveMicroseismicEventID to
			// ActiveLeakEventID as expected.
			// ================================================================
			ep.wellStatesMu.Lock()
			if ws, ok := ep.wellStates[wellID]; ok {
				ws.ActiveMicroseismicEventID = eventID
			}
			ep.wellStatesMu.Unlock()
		}

		tracker.mu.Lock()

		if wellID == tracker.SourceWell || tracker.SourceWell == "FIELD" {
			if len(tracker.LastStrainVector) > 0 {
				similarity := calculateCosineSimilarity(strainRate, tracker.LastStrainVector)

				tracker.StabilityBuffer = append(tracker.StabilityBuffer, similarity)
				if len(tracker.StabilityBuffer) > 5 {
					tracker.StabilityBuffer = tracker.StabilityBuffer[1:]
				}

				sumStable := 0.0
				for _, s := range tracker.StabilityBuffer {
					sumStable += s
				}
				tracker.StabilityScore = sumStable / float64(len(tracker.StabilityBuffer))
			}
			if len(tracker.LastStrainVector) != len(strainRate) {
				tracker.LastStrainVector = make([]float64, len(strainRate))
			}
			copy(tracker.LastStrainVector, strainRate)
		}

		if parsedTime.After(tracker.LastSeenTime) {
			tracker.LastSeenTime = parsedTime
		}
		if parsedTime.Before(tracker.OnsetTime) {
			tracker.OnsetTime = parsedTime
		}

		if currentPeak > tracker.PeakMagnitude {
			tracker.PeakMagnitude = currentPeak
		}

		existingDetail, hasWell := tracker.AffectedWells[wellID]
		if !hasWell || currentPeak > existingDetail.Magnitude {
			// V23 FIX: Prevent transient deep-well noise from overwriting the peak depth of a sustained surface leak.
			// If an event is already classified as a leak (which means its physical geometry is established),
			// we lock the PeakDepthM to its initial value, ignoring random baseline noise at other depths
			// that might artificially spike higher as the true signal adapts to the baseline over 60 seconds.
			finalPeakDepthM := peakDepthM
			if hasWell && isLeakEventType(tracker.EventType) {
				finalPeakDepthM = existingDetail.PeakDepthM
			}

			detectionDetail := DetectionDetail{
				WellID:            wellID,
				WellType:          wellType,
				DetectionTime:     parsedTime,
				Magnitude:         currentPeak,
				PeakChannel:       peakChannel,
				PeakDepthM:        finalPeakDepthM,
				Formation:         formation,
				AffectedDepthMinM: affectedDepthMin,
				AffectedDepthMaxM: affectedDepthMax,
			}
			tracker.AffectedWells[wellID] = detectionDetail
		}

		wellCount := len(tracker.AffectedWells)

		duration := parsedTime.Sub(tracker.OnsetTime).Seconds()
		newClass := classifySpatial(tracker.AffectedWells, tracker.StabilityScore, duration)

		shouldUpdate := false

		if tracker.EventType == "unknown" {
			shouldUpdate = true
		} else if isLeakEventType(tracker.EventType) && isLeakEventType(newClass) {
			// Intra-leak reclassification (e.g. packer_bypass → surface_casing_leak):
			// allow freely — depth routing within the same physical category.
			if tracker.EventType != newClass {
				shouldUpdate = true
			}
		} else if !isLeakEventType(tracker.EventType) && !isLeakEventType(newClass) {
			// Intra-seismic reclassification (e.g. microseismic_local → regional):
			// allow freely — more wells joining legitimately upgrades the classification.
			if tracker.EventType != newClass {
				shouldUpdate = true
			}
		} else {
			// CROSS-CATEGORY transition (seismic ↔ leak).
			if tracker.EventType != newClass {
			// ================================================================
			// DURATION GUARD — block seismic → leak transition on burst events.
			//
			// Physics invariant: a genuine pressure leak is sustained for
			// 60-120s minimum. A seismic burst resolves in <3s. Blocking
			// ANY seismic→leak crossing for the first 5s provides a 3.3×
			// safety margin against burst duration — sufficient to distinguish
			// a transient burst from a sustained wellbore failure.
			//
			// NOTE (V22 Architecture Re-alignment):
			// Leak→Seismic reversions are NO LONGER blocked here in the state
			// machine. They are mathematically impossible at the spatial_logic
			// layer because duration > 5.0s hard-clamps seismic scores to 0.0.
			// ================================================================
			isSeismicToLeak := !isLeakEventType(tracker.EventType) && isLeakEventType(newClass)
			eventDuration := parsedTime.Sub(tracker.OnsetTime).Seconds()

			if isSeismicToLeak && eventDuration < 5.0 {
				log.Printf("🛡️ BLOCKED seismic→leak transition (%s→%s) after %.2fs — duration guard active, waiting for sustained signal (Wells=%d, Stab=%.2f)",
					tracker.EventType, newClass, eventDuration, wellCount, tracker.StabilityScore)
			} else {
				log.Printf("⚠️ CATEGORY CROSSING: %s -> %s (Wells=%d, Duration=%.1fs). Seismic→Leak=%v",
					tracker.EventType, newClass, wellCount, eventDuration, isSeismicToLeak)
				shouldUpdate = true
			}
			}
		}

		if shouldUpdate {
			tracker.EventType = newClass
			eventType = newClass

			if newClass == "microseismic_regional" {
				tracker.SourceWell = "FIELD"
			} else if tracker.SourceWell == "FIELD" {
				tracker.SourceWell = wellID
			}

			ep.wellStatesMu.Lock()
			if isLeakEventType(newClass) {
				ep.wellStates[wellID].ActiveLeakEventID = eventID
				if ep.wellStates[wellID].ActiveMicroseismicEventID == eventID {
					ep.wellStates[wellID].ActiveMicroseismicEventID = ""
				}
			} else {
				ep.wellStates[wellID].ActiveMicroseismicEventID = eventID
				if ep.wellStates[wellID].ActiveLeakEventID == eventID {
					ep.wellStates[wellID].ActiveLeakEventID = ""
				}
			}
			ep.wellStatesMu.Unlock()

			ep.eventMastersMu.Lock()
			if master, exists := ep.eventMasters[eventID]; exists {
				master.EventType = newClass
				master.SourceWellID = tracker.SourceWell
				newSeverity := "MEDIUM"
				switch newClass {
				case "surface_casing_leak", "aquifer_breach":
					newSeverity = "CRITICAL"
				case "packer_bypass":
					newSeverity = "HIGH"
				case "microseismic_local":
					if peakDepthM < 500.0 {
						newSeverity = "CRITICAL"
					} else if currentPeak > 1.5 {
						newSeverity = "HIGH"
					} else {
						newSeverity = "LOW"
					}
				case "microseismic_regional":
					newSeverity = "LOW"
				}
				master.SeverityLevel = bigquery.NullString{StringVal: newSeverity, Valid: true}
				master.UpdatedAt = time.Now()

				select {
				case ep.eventMasterBuffer <- *master:
				default:
					log.Printf("⚠️ Master buffer full for type update of %s", eventID)
				}
			}
			ep.eventMastersMu.Unlock()
		}

		tracker.mu.Unlock()

		ep.eventMastersMu.Lock()
		if master, exists := ep.eventMasters[eventID]; exists {
			master.WellsAffectedCount = bigquery.NullInt64{Int64: int64(wellCount), Valid: true}
			master.UpdatedAt = time.Now()

			spatialWidth := float64(wellCount) / 12.0
			aiConfidence := 0.95
			if spatialWidth > 0.8 {
				aiConfidence = 0.98
			} else if tracker.StabilityScore > 0.85 && duration > 5.0 {
				aiConfidence = 0.96
			}

			features := map[string]interface{}{
				"spatial_width":       spatialWidth,
				"stability_score":     tracker.StabilityScore,
				"duration_s":          duration,
				"active_wells":        wellCount,
				"peak_magnitude":      tracker.PeakMagnitude,
				"ai_confidence_score": aiConfidence,
			}
			featuresJSON, _ := json.Marshal(features)
			master.Features = bigquery.NullString{StringVal: string(featuresJSON), Valid: true}

			// ================================================================
			// HIGH-HZ THROTTLE (Protects Go Channels at 500Hz)
			// We update EventMaster unconditionally in memory above so UI queries
			// stay perfectly accurate. But we only push the record into the
			// Go channel queue if:
			//   1. This is a brand new event
			//   2. The classification type just changed (shouldUpdate)
			//   3. A brand new well just joined (!hasWell)
			//   4. It has been > 1 second since we last synced this event
			//
			// At 500Hz, this drops channel writes from 6,000/sec down to 1/sec
			// per active event, ensuring the batch writer can easily process
			// them and the queue never overflows, preventing lost RESOLVED signals.
			// ================================================================
			shouldSync := false
			if shouldUpdate {
				shouldSync = true
			} else if !hasWell {
				shouldSync = true
			} else if time.Since(tracker.LastCloudSync).Seconds() >= 1.0 {
				shouldSync = true
			}

			if shouldSync {
				tracker.LastCloudSync = time.Now()
				select {
				case ep.eventMasterBuffer <- *master:
				default:
					log.Printf("⚠️ Master buffer full for periodic sync of event %s", eventID)
				}
			}
		}
		ep.eventMastersMu.Unlock()

		// Only write EventDetection once per well to protect go channels.
		// The 3D UI only queries `ORDER BY timestamp DESC LIMIT 1` anyway.
		if !hasWell {
			ep.writeEventDetection(eventID, wellID, currentPeak, parsedTime,
				wellID == tracker.SourceWell, 0.0,
				peakChannel, peakDepthM, formation, affectedDepthMin, affectedDepthMax,
				groundTruthAll)
		}

		// ====================================================================
		// EVENT-TRIGGERED SNAPSHOT (V14.1 Visualization Fix)
		// Always capture strain at the moment of detection, independent of the
		// per-well timer in ProcessMessage(). Timer-based snapshots (10s interval)
		// are too coarse for short-burst events.
		// Throttle: only capture if new well (!hasWell) OR 1s has passed.
		// ====================================================================
		if !hasWell || time.Since(state.LastSnapshot).Seconds() >= 1.0 {
			select {
			case ep.snapshotBuffer <- SnapshotRecord{
				Timestamp:          timestamp,
				WellID:             wellID,
				StrainRateSnapshot: strainRate,
			}:
				state.LastSnapshot = time.Now() // Reset timer to prevent redundant double-write
			default:
				log.Printf("⚠️ Snapshot buffer full for event-triggered snapshot at %s/%s", eventID, wellID)
			}

		}

	} else {
		if ep.config.HysteresisEnabled {
			ep.wellStatesMu.Lock()
			state := ep.wellStates[wellID]
			ep.wellStatesMu.Unlock()

			if state.ActiveLeakEventID != "" || state.ActiveMicroseismicEventID != "" {
			}
		}
	}
}

func (ep *EdgeProcessor) ProcessMessage(msg *amqp.Delivery) {
	var wellID, wellType, timestamp, formation string
	var strainRate []float64
	var groundTruthAll []GroundTruth

	if msg.ContentType == "application/protobuf" {
		var protoMsg pb.StrainReading
		if err := proto.Unmarshal(msg.Body, &protoMsg); err != nil {
			log.Printf("❌ Error unmarshaling protobuf: %v", err)
			msg.Ack(false)
			return
		}

		wellID = protoMsg.WellId
		wellType = protoMsg.WellType
		strainRate = protoMsg.StrainRate
		timestamp = protoMsg.Timestamp.AsTime().Format(time.RFC3339)
		formation = protoMsg.Formation

		if len(protoMsg.GroundTruth) > 0 {
			groundTruthAll = make([]GroundTruth, len(protoMsg.GroundTruth))
			for i, gt := range protoMsg.GroundTruth {
				groundTruthAll[i] = GroundTruth{
					EventID:             gt.EventId,
					DetectionMethod:     gt.DetectionMethod,
					Type:                gt.Type,
					SourceWell:          gt.SourceWell,
					IsSourceWell:        gt.IsSourceWell,
					HorizontalDistanceM: gt.HorizontalDistanceM,
					Lifecycle:           gt.Lifecycle,
				}
			}
		}

	} else {
		var dasMsg DASMessage
		if err := json.Unmarshal(msg.Body, &dasMsg); err != nil {
			log.Printf("❌ Error unmarshaling json: %v", err)
			msg.Ack(false)
			return
		}

		wellID = dasMsg.WellID
		wellType = dasMsg.WellType
		strainRate = dasMsg.StrainRate
		timestamp = dasMsg.Timestamp
		formation = dasMsg.Formation
		groundTruthAll = dasMsg.GroundTruth
	}

	if len(strainRate) == 0 {
		msg.Ack(false)
		return
	}

	ep.wellStatesMu.Lock()
	state, exists := ep.wellStates[wellID]
	if !exists {
		state = &WellState{
			LastSnapshot: time.Now(),
		}
		ep.wellStates[wellID] = state
	}
	ep.wellStatesMu.Unlock()

	if ep.config.FastEnabled {
		ep.processEvent(wellID, wellType, strainRate, timestamp, formation, groundTruthAll)
	}

	if time.Since(state.LastPerformanceWrite) >= time.Duration(ep.config.FlushIntervalPerformance)*time.Second {
		ep.writePerformanceMetrics(wellID, wellType, strainRate, timestamp, formation)
		state.LastPerformanceWrite = time.Now()
	}

	_, currentPeak, _ := calculateMetrics(strainRate)

	var snapshotInterval int
	if len(state.BaselineWindow) >= 600 && currentPeak <= state.BaselineThreshold {
		snapshotInterval = 60
	} else {
		snapshotInterval = ep.config.SparseSnapshotInterval
	}

	if time.Since(state.LastSnapshot) >= time.Duration(snapshotInterval)*time.Second {
		select {
		case ep.snapshotBuffer <- SnapshotRecord{
			Timestamp:          timestamp,
			WellID:             wellID,
			StrainRateSnapshot: strainRate,
		}:
			state.LastSnapshot = time.Now()
		default:
		}
	}

	// ====================================================================
	// COLD STORE BLOCK BUFFERING (WORM Vault for ML)
	// We want to capture full 1-second continuous blocks (500 frames).
	// In Peacetime: Collect 1 block every 5 minutes.
	// In Wartime: Collect continuous blocks back-to-back.
	// ====================================================================
	isWartime := state.ActiveLeakEventID != "" || state.ActiveMicroseismicEventID != ""
	
	// Should we be collecting frames right now?
	shouldCollect := false
	if isWartime {
		shouldCollect = true // Always collect during an event
	} else if time.Since(state.LastColdStoreDump) >= 5*time.Minute {
		shouldCollect = true // Collect a 1-second block every 5 mins during peacetime
	} else if len(state.ColdStoreBuffer) > 0 && len(state.ColdStoreBuffer) < 500 {
		// If we already started collecting a block, finish it
		shouldCollect = true
	}

	if shouldCollect {
		// Make a copy of the slice to prevent underlying array mutation
		frameCopy := make([]float64, len(strainRate))
		copy(frameCopy, strainRate)
		state.ColdStoreBuffer = append(state.ColdStoreBuffer, frameCopy)

		if len(state.ColdStoreBuffer) >= 500 {
			// Buffer full (1 second of data at 500Hz). Flush to Cold Store!
			strainJSON, _ := json.Marshal(state.ColdStoreBuffer)
			
			snapshotType := "BASELINE"
			eventID := ""
			if state.ActiveLeakEventID != "" {
				snapshotType = "EVENT_TRACE"
				eventID = state.ActiveLeakEventID
			} else if state.ActiveMicroseismicEventID != "" {
				snapshotType = "EVENT_TRACE"
				eventID = state.ActiveMicroseismicEventID
			}

			select {
			case ep.coldStoreBuffer <- BQColdStoreRecord{
				Timestamp:      timestamp,
				SnapshotType:   snapshotType,
				EventID:        eventID,
				WellID:         wellID,
				DurationMs:     1000, // 500 frames = 1000ms = 1 sec
				SampleRateHz:   500,
				ChannelCount:   len(strainRate),
				StrainDataJSON: string(strainJSON),
			}:
				state.LastColdStoreDump = time.Now()
			default:
				log.Printf("⚠️ Cold store buffer FULL, dropping 1s block for %s", wellID)
			}
			
			// Clear buffer
			state.ColdStoreBuffer = make([][]float64, 0)
		}
	} else {
		// Not collecting right now. Ensure buffer is clean.
		if len(state.ColdStoreBuffer) > 0 {
			state.ColdStoreBuffer = make([][]float64, 0)
		}
	}

	ep.messagesProcessed.Inc()

	ep.metricsMu.Lock()
	ep.messageCount++
	ep.lastMessageTime = time.Now()
	ep.metricsMu.Unlock()

	msg.Ack(false)
}

func (state *WellState) updateBaseline(currentMagnitude float64) {
	state.BaselineWindow = append(state.BaselineWindow, currentMagnitude)

	if len(state.BaselineWindow) > 600 {
		state.BaselineWindow = state.BaselineWindow[1:]
	}

	if len(state.BaselineWindow) >= 600 {
		sum := 0.0
		for _, val := range state.BaselineWindow {
			sum += val
		}
		state.BaselineMean = sum / float64(len(state.BaselineWindow))

		sumSquares := 0.0
		for _, val := range state.BaselineWindow {
			diff := val - state.BaselineMean
			sumSquares += diff * diff
		}
		state.BaselineStdDev = math.Sqrt(sumSquares / float64(len(state.BaselineWindow)))

		state.BaselineThreshold = state.BaselineMean + 3*state.BaselineStdDev
	}
}
