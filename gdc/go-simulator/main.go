package main

import (
	"encoding/json"
	"fmt"
	"log"
	"math"
	"math/rand"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	pb "github.com/bdau-goog/gdc-das-cs/proto/das/v1"
	amqp "github.com/rabbitmq/amqp091-go"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
	"gopkg.in/yaml.v3"
)

// ============================================================================
// CONFIGURATION
// ============================================================================

type Config struct {
	Wells              map[string]WellConfig  `yaml:"wells"`
	DAS                DASConfig              `yaml:"das_system"`
	RabbitMQLocal      map[string]interface{} `yaml:"rabbitmq_local"`
	RabbitMQML         map[string]interface{} `yaml:"rabbitmq_ml"`
	RabbitMQ           map[string]interface{} `yaml:"rabbitmq"` // fallback
	AnomalyModels      map[string]interface{} `yaml:"anomaly_models"`
	ResolutionProfiles map[string]interface{} `yaml:"resolution_profiles"`
}

type WellConfig struct {
	WellType    string                 `yaml:"well_type"`
	// Alias stores the legacy logical ID (e.g. "INJ-01", "MON-09") for backward
	// compatibility with MQTT developers and any tooling that still uses the old
	// naming convention. Canonical well IDs are the config map keys (CCS1, VW1 …).
	// The alias resolver (WellAliasMap) silently maps old → new at runtime.
	Alias       string                 `yaml:"alias"`
	Coordinates map[string]float64     `yaml:"coordinates"`
	Depths      map[string]float64     `yaml:"depths"`
	Operations  map[string]interface{} `yaml:"operations"`
	Monitoring  map[string]interface{} `yaml:"monitoring"`
}

func (wc *WellConfig) GetFormation() string {
	if formation, ok := wc.Operations["formation"].(string); ok && formation != "" {
		return formation
	}
	if formation, ok := wc.Monitoring["formation"].(string); ok && formation != "" {
		return formation
	}
	return "Unknown"
}

func (wc *WellConfig) GetPosition3D(depth float64) []float64 {
	x := wc.Coordinates["x_offset_m"]
	y := wc.Coordinates["y_offset_m"]
	var z float64
	if depth != 0 {
		z = depth
	} else {
		z = wc.Depths["monitoring_depth_m"]
	}
	return []float64{x, y, z}
}

type DASConfig struct {
	SamplingRateHZ      int     `yaml:"sampling_rate_hz"`
	Channels            int     `yaml:"channels"`
	FiberLengthM        float64 `yaml:"fiber_length_m"`
	MinimumSourceStrain float64 `yaml:"minimum_source_strain"`
	GaThresholdURL      string  `yaml:"ga_threshold_url"`
	DemoIntensityFloor  float64 `yaml:"demo_intensity_floor"`
}

// ============================================================================
// FORMATION PHYSICS
// ============================================================================

type FormationProperties struct {
	PWaveVelocityMps   float64
	SWaveVelocityMps   float64
	QP                 float64
	QS                 float64
	QFrequencyExponent float64
}

var Formations = map[string]FormationProperties{
	"Mt. Simon Sandstone": {3800, 2200, 50, 40, 0.2},
	"Maquoketa Shale":     {3000, 1700, 35, 25, 0.25},
	"Glacial Drift":       {2000, 800, 20, 10, 0.15},
}

// ============================================================================
// PHYSICS ENGINE
// ============================================================================

type PhysicsEngine struct {
	Config *Config
}

func NewPhysicsEngine(config *Config) *PhysicsEngine {
	return &PhysicsEngine{Config: config}
}

func (pe *PhysicsEngine) ConvertIntensityToStrain(anomalyType string, intensity float64, model map[string]interface{}) float64 {
	interp, ok := model["intensity_interpretation"].(string)
	if !ok {
		interp = "dimensionless"
	}

	switch interp {
	case "seismic_magnitude":
		return math.Pow(10, intensity-1)
	case "leak_rate":
		return intensity * 0.001
	case "strain_rate":
		return intensity * (600.0 / 86400.0) * 100.0 * 1e-6
	default:
		return intensity
	}
}

func (pe *PhysicsEngine) CalcDistance3D(pos1, pos2 []float64) float64 {
	return math.Sqrt(math.Pow(pos1[0]-pos2[0], 2) + math.Pow(pos1[1]-pos2[1], 2) + math.Pow(pos1[2]-pos2[2], 2))
}

func (pe *PhysicsEngine) CalcHorizontalDistance(pos1, pos2 []float64) float64 {
	return math.Sqrt(math.Pow(pos1[0]-pos2[0], 2) + math.Pow(pos1[1]-pos2[1], 2))
}

func (pe *PhysicsEngine) CalculatePropagation(sourcePos, targetPos []float64, formation string, intensity float64, propModel string, freqHz float64) map[string]float64 {
	props, ok := Formations[formation]
	if !ok {
		props = Formations["Mt. Simon Sandstone"]
	}

	// For a vertical well, the closest point on the well to the source event
	// is exactly at the same depth as the source. Therefore, the minimum 3D
	// distance from the source to the fiber is just the horizontal distance.
	distHoriz := pe.CalcHorizontalDistance(sourcePos, targetPos)
	dist3D := distHoriz
	if dist3D < 1.0 {
		dist3D = 1.0 // prevent singularity if event is exactly on the well
	}

	arrivalTimeS := dist3D / props.PWaveVelocityMps

	var geomAtten float64
	var matAtten float64

	if propModel == "plane_wave" {
		geomAtten = 1.0
		// A plane wave from a distant source (Regional) hits the entire field
		// with roughly the same material attenuation.
		// We override matAtten so the gradient across wells stays near 1.0.
		matAtten = 0.5 // Constant baseline attenuation for regional
	} else {
		geomAtten = 1.0 / (dist3D + 10.0)
		qEffective := props.QP * math.Pow(freqHz/1.0, props.QFrequencyExponent)
		matAtten = math.Exp(-math.Pi * freqHz * arrivalTimeS / qEffective)
	}

	amplitude := intensity * geomAtten * matAtten

	return map[string]float64{
		"arrival_time_s":        arrivalTimeS,
		"amplitude":             amplitude,
		"distance_3d_m":         dist3D,
		"distance_horizontal_m": distHoriz,
		"wave_velocity_mps":     props.PWaveVelocityMps,
	}
}

// GenerateMicroseismicSignature computes the instantaneous strain for a wave passing a well.
// We pass the local intensity (calculated based on time-of-arrival) so that waves
// crossing the field do not artificially lose amplitude simply because they arrive later.
func (pe *PhysicsEngine) GenerateMicroseismicSignature(anomaly map[string]interface{}, well WellConfig, das DASConfig, localIntensity float64) []float64 {
	sourcePos := anomaly["source_location"].([]float64)
	targetPos := well.GetPosition3D(0)
	formation := anomaly["formation"].(string)

	propModel, _ := anomaly["propagation_model"].(string)
	if propModel == "" {
		propModel = "spherical_wave"
	}

	prop := pe.CalculatePropagation(sourcePos, targetPos, formation, localIntensity, propModel, 30.0)

	channels := das.Channels
	fiberLength := das.FiberLengthM
	eventDepth := sourcePos[2]

	peakChannel := int((eventDepth / fiberLength) * float64(channels))
	if peakChannel < 0 {
		peakChannel = 0
	}
	if peakChannel >= channels {
		peakChannel = channels - 1
	}

	// Physics fix: A plane wave (regional) hits the entire fiber broadly.
	// A spherical wave (local) hits a localized section.
	var width float64
	if propModel == "plane_wave" {
		width = float64(channels) * 5.0 // Massive width = nearly uniform strain across fiber
	} else {
		// Bug Fix: 15% width created massive vertical lines for point-source events.
		// A width of 0.02 (2%) on a 2240m well represents roughly 45m of vertical
		// spatial extent for a microseismic burst.
		width = float64(channels) * 0.02
	}

	strain := make([]float64, channels)
	noiseLevel, ok := anomaly["variability"].(float64)
	if !ok {
		noiseLevel = 0.1
	}

	for i := range strain {
		gaussian := math.Exp(-math.Pow(float64(i-peakChannel), 2) / (2 * math.Pow(width/2, 2)))
		noise := rand.NormFloat64()*noiseLevel + 1.0
		strain[i] = prop["amplitude"] * gaussian * noise
	}

	return strain
}

func (pe *PhysicsEngine) GeneratePressureLeakSignature(anomaly map[string]interface{}, wellID string, well WellConfig, das DASConfig) []float64 {
	channels := das.Channels
	strain := make([]float64, channels)

	if wellID != anomaly["source_well_id"].(string) {
		return strain
	}

	fiberLength := das.FiberLengthM
	leakDepth := anomaly["source_location"].([]float64)[2]

	leakChannel := int((leakDepth / fiberLength) * float64(channels))
	if leakChannel < 0 {
		leakChannel = 0
	}
	if leakChannel >= channels {
		leakChannel = channels - 1
	}

	width := float64(channels) * 0.05
	baseIntensity := anomaly["current_intensity"].(float64)
	variation := rand.NormFloat64() * baseIntensity * 0.1

	amplitude := baseIntensity + variation
	if amplitude < 0 {
		amplitude = 0
	}
	if peakInt, ok := anomaly["peak_intensity"].(float64); ok && amplitude > peakInt {
		amplitude = peakInt
	}

	for i := range strain {
		gaussian := math.Exp(-math.Pow(float64(i-leakChannel), 2) / (2 * math.Pow(width/2, 2)))
		strain[i] = gaussian * amplitude
	}

	return strain
}

func (pe *PhysicsEngine) GenerateStrainSlowSignature(anomaly map[string]interface{}, well WellConfig, das DASConfig) []float64 {
	sourcePos := anomaly["source_location"].([]float64)
	targetPos := well.GetPosition3D(0)

	distHoriz := pe.CalcHorizontalDistance(sourcePos, targetPos)
	decayConstant := 500.0
	distanceFactor := math.Exp(-distHoriz / decayConstant)

	channels := das.Channels
	strain := make([]float64, channels)

	if distanceFactor < 0.01 {
		return strain
	}

	eventDepth := sourcePos[2]
	fiberLength := das.FiberLengthM

	centerChannel := int((eventDepth / fiberLength) * float64(channels))
	width := float64(channels) * 0.3
	intensity := anomaly["current_intensity"].(float64)

	for i := range strain {
		gaussian := math.Exp(-math.Pow(float64(i-centerChannel), 2) / (2 * math.Pow(width/2, 2)))
		strain[i] = intensity * gaussian * distanceFactor
	}

	return strain
}

// ============================================================================
// STATE MANAGEMENT
// ============================================================================

type StateManager struct {
	Config          *Config
	Physics         *PhysicsEngine
	ActiveAnomalies []map[string]interface{}
	Mutex           sync.Mutex
	Simulator       *DASSimulator // For callback to get threshold + alias map
}

func NewStateManager(config *Config, physics *PhysicsEngine) *StateManager {
	return &StateManager{
		Config:          config,
		Physics:         physics,
		ActiveAnomalies: make([]map[string]interface{}, 0),
	}
}

func (sm *StateManager) RecoverStateFromPostgres() {
	log.Printf("⚠️ State recovery disabled in V14 Disconnected Ops (No direct Postgres access)")
}

func (sm *StateManager) PublishStatusUpdate(eventID, status string) {
	if sm.Simulator != nil {
		sm.Simulator.PublishEventStatusUpdate(eventID, status)
	}
}

// resolveWellAlias translates an incoming well identifier to the canonical
// config key used internally and on the wire.
//
// Canonical IDs are the IBDP real-world names (CCS1, CCS2, CCS5, VW1 …).
// Legacy logical IDs (INJ-01, MON-01 …) are accepted as aliases for backward
// compatibility with MQTT developers and existing tooling.
// Case-insensitive lookup is attempted as a fallback.
//
// If no alias entry is found the input is returned unchanged.
func (sm *StateManager) resolveWellAlias(wellID string) string {
	if sm.Simulator == nil {
		return wellID
	}
	// Exact match first (covers CCS1, INJ-01, VW1, MON-01, etc.)
	if canonicalID, ok := sm.Simulator.WellAliasMap[wellID]; ok {
		if canonicalID != wellID {
			log.Printf("🔀 WELL ALIAS: %q → %q (legacy ID → canonical IBDP name)", wellID, canonicalID)
		}
		return canonicalID
	}
	// Case-insensitive fallback
	upper := strings.ToUpper(wellID)
	if canonicalID, ok := sm.Simulator.WellAliasMap[upper]; ok {
		log.Printf("🔀 WELL ALIAS (case-fold): %q → %q", wellID, canonicalID)
		return canonicalID
	}
	return wellID
}

func (sm *StateManager) TriggerAnomaly(wellID, anomalyType string, intensity, durationM, variability float64) (string, error) {
	// Resolve alias before any lookup — accepts both canonical IBDP names (CCS1, VW1 …)
	// and legacy logical IDs (INJ-01, MON-01 …).
	wellID = sm.resolveWellAlias(wellID)

	modelRaw, ok := sm.Config.AnomalyModels[anomalyType]
	if !ok {
		return "", fmt.Errorf("unknown anomaly type: %s", anomalyType)
	}
	model := modelRaw.(map[string]interface{})

	// V14 Demo Enhancement: Enforce minimum intensity to guarantee cross-well propagation
	// for the new Spatial-First classifier in go-analyzer.
	if intensity < sm.Config.DAS.DemoIntensityFloor && sm.Config.DAS.DemoIntensityFloor > 0 {
		log.Printf("🔗 Demo intensity floor applied: %.2f -> %.2f (forces propagation)", intensity, sm.Config.DAS.DemoIntensityFloor)
		intensity = sm.Config.DAS.DemoIntensityFloor
	}

	// Server-side intensity bounds enforcement.
	// The per-event-type intensity_range in das_simulator_config.yaml defines the
	// physically realistic operating envelope for this field. Any external trigger
	// (MQTT, REST, test script) that exceeds the ceiling is silently clamped here.
	//
	// Physics context (seismic_magnitude interpretation: 10^(intensity-1)):
	//   intensity 2.5 = ML 2.5 = 31.6 µε  — demo sweet spot
	//   intensity 3.0 = ML 3.0 = 100  µε  — Illinois EPA stop-work threshold
	//   intensity 4.5 = ML 4.5 = 3162 µε  — major earthquake (impossible at Decatur ADM)
	//
	// The ceiling in config is set to 2.5. This clamp is the last line of defence
	// before the strain amplitude is computed and injected into the RabbitMQ pipeline.
	if rangeRaw, ok := model["intensity_range"].([]interface{}); ok && len(rangeRaw) == 2 {
		var intensityMin, intensityMax float64
		switch v := rangeRaw[0].(type) {
		case float64:
			intensityMin = v
		case int:
			intensityMin = float64(v)
		}
		switch v := rangeRaw[1].(type) {
		case float64:
			intensityMax = v
		case int:
			intensityMax = float64(v)
		}
		if intensityMax > 0 && intensity > intensityMax {
			log.Printf("⚠️ INTENSITY CLAMPED [%s]: %.2f → %.2f (config ceiling — physically unrealistic above this value)",
				anomalyType, intensity, intensityMax)
			intensity = intensityMax
		}
		if intensity < intensityMin {
			log.Printf("⚠️ INTENSITY CLAMPED [%s]: %.2f → %.2f (config floor)",
				anomalyType, intensity, intensityMin)
			intensity = intensityMin
		}
	}

	if anomalyType == "microseismic_regional" && wellID != "FIELD" {
		log.Printf("⚠️ Regional event requested on specific well '%s'. Forcing FIELD.", wellID)
		wellID = "FIELD"
	}

	var sourcePos []float64
	var formation string

	if wellID == "FIELD" {
		// Random epicenter, miles outside the field
		// This generates measurable time delays as the plane wave crosses the field horizontally.
		minX, maxX, minY, maxY := 1e9, -1e9, 1e9, -1e9
		for _, w := range sm.Config.Wells {
			x := w.Coordinates["x_offset_m"]
			y := w.Coordinates["y_offset_m"]
			if x < minX {
				minX = x
			}
			if x > maxX {
				maxX = x
			}
			if y < minY {
				minY = y
			}
			if y > maxY {
				maxY = y
			}
		}
		margin := 5000.0
		sourcePos = []float64{
			minX - margin + rand.Float64()*(maxX-minX+2*margin),
			minY - margin + rand.Float64()*(maxY-minY+2*margin),
			1000.0 + rand.Float64()*4000.0,
		}

		// Pick first formation
		for _, w := range sm.Config.Wells {
			formation = w.GetFormation()
			break
		}
	} else {
		well, ok := sm.Config.Wells[wellID]
		if !ok {
			return "", fmt.Errorf("unknown well: %s", wellID)
		}

		sourcePos = well.GetPosition3D(0)

		if strings.Contains(anomalyType, "leak") || strings.Contains(anomalyType, "breach") || strings.Contains(anomalyType, "bypass") {
			targetDepth := well.Depths["monitoring_depth_m"]
			if anomalyType == "surface_casing_leak" {
				targetDepth = 10.0
			} else if anomalyType == "aquifer_breach" {
				targetDepth = 300.0
			}
			sourcePos[2] = targetDepth
		}
		formation = well.GetFormation()
	}

	strainAmp := sm.Physics.ConvertIntensityToStrain(anomalyType, intensity, model)

	// Apply dynamic threshold floor from GA if available
	floor := 0.005
	if sm.Simulator != nil {
		sm.Simulator.ThresholdLock.RLock()
		floor = sm.Simulator.GADetectionFloor
		sm.Simulator.ThresholdLock.RUnlock()
	}

	// V14 Fix: Add 50% safety buffer to the floor to guarantee that
	// random walk and negative static noise don't drag the peak
	// back below the analyzer's threshold.
	safeFloor := floor * 1.5

	if strainAmp < safeFloor {
		log.Printf("🔗 Closed-loop safe floor applied: %.6f → %.6f", strainAmp, safeFloor)
		strainAmp = safeFloor
	}

	lifecycle := "SUSTAINED"
	if l, ok := model["lifecycle"].(string); ok {
		lifecycle = l
	}

	eventID := fmt.Sprintf("%s_%s_%d", wellID, anomalyType, time.Now().Unix())

	burstDur := 2.0
	if bd, ok := model["burst_duration_s"].(float64); ok {
		burstDur = bd
	} else if bdi, ok := model["burst_duration_s"].(int); ok {
		burstDur = float64(bdi)
	}

	typeCat, _ := model["type"].(string)
	propModel, _ := model["propagation_model"].(string)
	if propModel == "" {
		propModel = "spherical_wave"
	}

	anomaly := map[string]interface{}{
		"id":                    eventID,
		"type":                  anomalyType,
		"type_category":         typeCat,
		"source_well_id":        wellID,
		"source_location":       sourcePos,
		"formation":             formation,
		"peak_intensity":        strainAmp,
		"current_intensity":     strainAmp,
		"target_intensity":      strainAmp,
		"duration_minutes":      durationM,
		"variability":           variability,
		"status":                "BURST",
		"start_time":            time.Now().UnixNano() / int64(time.Millisecond),
		"lifecycle":             lifecycle,
		"burst_duration_s":      burstDur,
		"propagation_model":     propModel,
		"resolution_state":      nil,
		"resolution_duration_s": 0.0,
		"resolution_curve":      "",
		"resolution_start_time": int64(0),
	}

	if lifecycle == "SUSTAINED" {
		anomaly["status"] = "STABLE"
	}

	sm.Mutex.Lock()
	sm.ActiveAnomalies = append(sm.ActiveAnomalies, anomaly)
	sm.Mutex.Unlock()

	log.Printf("🎯 TRIGGERED: %s at %s (ID: %s, lifecycle: %s)", anomalyType, wellID, eventID, lifecycle)
	return eventID, nil
}

func (sm *StateManager) ResolveEvent(eventID, resType string, wellID string) (map[string]interface{}, error) {
	// Resolve alias so resolve calls using legacy IDs (e.g. "INJ-03") work correctly.
	wellID = sm.resolveWellAlias(wellID)

	sm.Mutex.Lock()
	defer sm.Mutex.Unlock()

	var target map[string]interface{}
	var simulatorEventID string

	// Phase 3: Event Mapping Resolution
	// In V14 disconnected ops, simulator cannot query DB directly to resolve analyzer event_id.
	// Falling back to well_id lookup.
	if simulatorEventID != "" {
		for _, a := range sm.ActiveAnomalies {
			if a["id"] == simulatorEventID {
				target = a
				log.Printf("✅ EVENT MAPPING: Found in-memory anomaly using simulator_event_id=%s", simulatorEventID)
				break
			}
		}
	}

	// Direct match fallback
	if target == nil {
		for _, a := range sm.ActiveAnomalies {
			if a["id"] == eventID {
				target = a
				break
			}
		}
	}

	// Well ID fallback
	if target == nil && wellID != "" {
		log.Printf("Event %s not found via mapping, looking for active event on well %s", eventID, wellID)
		for _, a := range sm.ActiveAnomalies {
			if a["source_well_id"] == wellID && a["lifecycle"] == "SUSTAINED" && a["resolution_state"] == nil {
				target = a
				break
			}
		}
	}

	if target == nil {
		return nil, fmt.Errorf("event %s not found or already resolved", eventID)
	}
	if target["lifecycle"].(string) == "BURST" {
		return nil, fmt.Errorf("cannot resolve BURST event")
	}
	if target["resolution_state"] != nil {
		return nil, fmt.Errorf("event already resolving")
	}

	profileRaw, ok := sm.Config.ResolutionProfiles[resType]
	if !ok {
		return nil, fmt.Errorf("unknown resolution type: %s", resType)
	}
	profile := profileRaw.(map[string]interface{})

	dur := 0.0
	if d, ok := profile["duration_s"].(float64); ok {
		dur = d
	} else if d, ok := profile["duration_s"].(int); ok {
		dur = float64(d)
	}
	curve := "linear"
	if c, ok := profile["curve"].(string); ok {
		curve = c
	}

	target["resolution_state"] = "RESOLVING"
	target["resolution_duration_s"] = dur
	target["resolution_curve"] = curve
	target["resolution_start_time"] = time.Now().UnixNano() / int64(time.Millisecond)

	log.Printf("🧯 RESOLVING: %s with %s", eventID, resType)
	go sm.PublishStatusUpdate(eventID, "RESOLVING")

	return map[string]interface{}{
		"event_id":            eventID,
		"resolution_type":     resType,
		"expected_duration_s": dur,
		"curve":               curve,
	}, nil
}

func (sm *StateManager) UpdateAnomalies() {
	sm.Mutex.Lock()
	defer sm.Mutex.Unlock()

	currentMs := time.Now().UnixNano() / int64(time.Millisecond)
	active := make([]map[string]interface{}, 0)

	for _, anom := range sm.ActiveAnomalies {
		startMs := anom["start_time"].(int64)
		elapsedS := float64(currentMs-startMs) / 1000.0

		if anom["resolution_state"] == "RESOLVING" {
			resStart := anom["resolution_start_time"].(int64)
			resElapsedS := float64(currentMs-resStart) / 1000.0
			dur := anom["resolution_duration_s"].(float64)

			progress := resElapsedS / dur
			if progress > 1.0 {
				progress = 1.0
			}

			curve := anom["resolution_curve"].(string)
			decay := 1.0 - progress
			if curve == "immediate" {
				if progress > 0.1 {
					decay = 0
				} else {
					decay = 1.0
				}
			} else if curve == "exponential" {
				decay = math.Exp(-3.0 * progress)
			}

			pk := anom["peak_intensity"].(float64)
			anom["current_intensity"] = pk * decay

			if anom["current_intensity"].(float64) < 0.001 || progress >= 1.0 {
				anom["resolution_state"] = "RESOLVED"
				anom["current_intensity"] = 0.0
				log.Printf("✅ RESOLVED: %s after %.1fs", anom["id"], resElapsedS)
				continue // drop
			}
			active = append(active, anom)

		} else if anom["lifecycle"] == "BURST" {
			burstDur := anom["burst_duration_s"].(float64)
			// ADDED: 5.0 second propagation buffer to allow far-field waves to cross the entire field.
			// The local envelope logic in ProcessMessage handles the actual amplitude decay based
			// on arrival time. If we delete the event globally based solely on burstDur, waves from
			// distant epicenters (microseismic_regional) are deleted from memory before they physically
			// arrive at the wells.
			if elapsedS < burstDur+5.0 {
				decay := math.Exp(-elapsedS / (burstDur / 3.0))
				pk := anom["peak_intensity"].(float64)
				anom["current_intensity"] = pk * decay
				active = append(active, anom)
			}
		} else if anom["lifecycle"] == "SUSTAINED" {
			durM := anom["duration_minutes"].(float64)
			if elapsedS/60.0 < durM {
				pk := anom["peak_intensity"].(float64)
				vr := anom["variability"].(float64)
				val := pk * (1.0 + rand.NormFloat64()*vr)
				if val < pk*0.8 {
					val = pk * 0.8
				}
				if val > pk*1.2 {
					val = pk * 1.2
				}
				anom["current_intensity"] = val
				active = append(active, anom)
			} else {
				log.Printf("✅ EXPIRED: %s", anom["id"])
			}
		}
	}

	sm.ActiveAnomalies = active
}

func (sm *StateManager) GetActiveAnomalies() []map[string]interface{} {
	sm.Mutex.Lock()
	defer sm.Mutex.Unlock()
	res := make([]map[string]interface{}, len(sm.ActiveAnomalies))
	for i, a := range sm.ActiveAnomalies {
		copy := make(map[string]interface{})
		for k, v := range a {
			copy[k] = v
		}
		res[i] = copy
	}
	return res
}

// ============================================================================
// SIMULATOR MAIN ENGINE
// ============================================================================

type DASSimulator struct {
	Config        *Config
	Physics       *PhysicsEngine
	State         *StateManager
	ConnLocal     *amqp.Connection
	ChanLocal     *amqp.Channel
	StorageChan   *amqp.Channel
	APIPort       int
	Noise         map[string][]float64
	TotalMsgs     int64
	TotalBytes    int64 // Track data volume
	// CurrentRate is the rolling messages-per-second rate, updated every 5s by
	// the statusTicker in Run(). Protected by MsgLock.
	CurrentRate      float64
	LastRateCalcMsgs int64
	MsgLock          sync.Mutex
	StartTime        time.Time
	// GADetectionFloor is the live detection threshold received from go-analyzer.
	GADetectionFloor float64
	ThresholdLock    sync.RWMutex
	// WellAliasMap provides backward-compatible name resolution so that triggers
	// using legacy logical IDs (INJ-01, MON-01 …) are silently mapped to the
	// canonical IBDP well names (CCS1, VW1 …) used on the wire and in the database.
	//
	// Pre-loaded at startup (read-only thereafter — no mutex needed):
	//   "CCS1"   → "CCS1"   (identity — canonical name passes through unchanged)
	//   "INJ-01" → "CCS1"   (legacy alias → canonical)
	//   "inj-01" → "CCS1"   (upper-cased at lookup time)
	//
	// To add further aliases, add an `alias` field to the well in the config YAML.
	WellAliasMap map[string]string

	// V20: AMQP channel mutexes.
	// amqp091-go channels are NOT goroutine-safe for concurrent writes.
	// ChanLocalMu serializes per-well publishes from the concurrent goroutines in Run().
	// StorageChanMu serializes PublishEventStatusUpdate and PublishMetricsToRabbitMQ
	// which can be called from separate goroutines simultaneously.
	ChanLocalMu   sync.Mutex
	StorageChanMu sync.Mutex
}

// buildWellAliasMap constructs the alias lookup table from the parsed config.
// Called once at startup; thereafter read-only (no mutex needed).
//
// For each well, the config map key (canonical IBDP name) resolves to itself.
// If the well has an `alias` field (legacy logical ID), that also resolves to
// the canonical name.
func buildWellAliasMap(wells map[string]WellConfig) map[string]string {
	m := make(map[string]string, len(wells)*2)
	for canonicalID, wc := range wells {
		// Identity mapping — canonical name resolves to itself.
		m[canonicalID] = canonicalID
		// Legacy alias (e.g. "INJ-01") → canonical name (e.g. "CCS1").
		if wc.Alias != "" {
			m[wc.Alias] = canonicalID
			// Upper-cased version so the resolver's case-insensitive fallback
			// can skip a second map lookup.
			m[strings.ToUpper(wc.Alias)] = canonicalID
		}
	}
	return m
}

func NewDASSimulator(configFile string, apiPort int) (*DASSimulator, error) {
	data, err := os.ReadFile(configFile)
	if err != nil {
		return nil, fmt.Errorf("read config: %v", err)
	}

	var config Config
	if err := yaml.Unmarshal(data, &config); err != nil {
		return nil, fmt.Errorf("parse config: %v", err)
	}

	// Environment overrides
	if host := os.Getenv("RABBITMQ_HOST"); host != "" {
		if config.RabbitMQLocal == nil {
			config.RabbitMQLocal = make(map[string]interface{})
		}
		config.RabbitMQLocal["host"] = host
	}
	if user := os.Getenv("RABBITMQ_USER"); user != "" {
		if config.RabbitMQLocal == nil {
			config.RabbitMQLocal = make(map[string]interface{})
		}
		config.RabbitMQLocal["username"] = user
	}
	if pass := os.Getenv("RABBITMQ_PASS"); pass != "" {
		if config.RabbitMQLocal == nil {
			config.RabbitMQLocal = make(map[string]interface{})
		}
		config.RabbitMQLocal["password"] = pass
	}

	phys := NewPhysicsEngine(&config)
	state := NewStateManager(&config, phys)

	aliasMap := buildWellAliasMap(config.Wells)

	// Log the alias table at startup so operators can verify the mapping.
	log.Printf("📋 Well alias map loaded (%d entries):", len(aliasMap))
	for alias, canonical := range aliasMap {
		if alias != canonical {
			log.Printf("   %q → %q  (legacy → canonical)", alias, canonical)
		}
	}

	sim := &DASSimulator{
		Config:           &config,
		Physics:          phys,
		State:            state,
		APIPort:          apiPort,
		StartTime:        time.Now(),
		Noise:            make(map[string][]float64),
		GADetectionFloor: config.DAS.MinimumSourceStrain,
		WellAliasMap:     aliasMap,
	}
	if sim.GADetectionFloor == 0 {
		sim.GADetectionFloor = 0.005
	}
	state.Simulator = sim

	for wid := range config.Wells {
		n := make([]float64, config.DAS.Channels)
		for i := range n {
			n[i] = rand.NormFloat64() * 0.0001
		}
		sim.Noise[wid] = n
	}

	return sim, nil
}

func (s *DASSimulator) ConnectRabbitMQ() {
	var host, user, pass = "rabbitmq", "guest", "guest"
	if s.Config.RabbitMQLocal != nil {
		if h, ok := s.Config.RabbitMQLocal["host"].(string); ok {
			host = h
		}
		if u, ok := s.Config.RabbitMQLocal["username"].(string); ok {
			user = u
		}
		if p, ok := s.Config.RabbitMQLocal["password"].(string); ok {
			pass = p
		}
	}

	url := fmt.Sprintf("amqp://%s:%s@%s:5672/", user, pass, host)

	for {
		conn, err := amqp.Dial(url)
		if err == nil {
			ch, err2 := conn.Channel()
			storageCh, err3 := conn.Channel()
			if err2 == nil && err3 == nil {
				s.ConnLocal = conn
				s.ChanLocal = ch
				s.StorageChan = storageCh
				ch.ExchangeDeclare("das.strain.data", "topic", true, false, false, false, nil)
				storageCh.QueueDeclare("das.storage.simulator", true, false, false, false, nil)
				log.Printf("✅ Connected to RabbitMQ at %s (Strain + Storage queues)", host)
				return
			}
			conn.Close()
		}
		log.Printf("⚠️ RabbitMQ connect failed: %v. Retrying in 5s...", err)
		time.Sleep(5 * time.Second)
	}
}

func (s *DASSimulator) StartAPI() {
	mux := http.NewServeMux()

	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]interface{}{"status": "healthy", "version": "v14-go-physics"})
	})

	mux.HandleFunc("/trigger", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var data struct {
			WellID      string  `json:"well_id"`
			AnomalyType string  `json:"anomaly_type"`
			Intensity   float64 `json:"intensity"`
			DurationM   float64 `json:"duration_m"`
			Variability float64 `json:"variability"`
		}
		if err := json.NewDecoder(r.Body).Decode(&data); err != nil {
			http.Error(w, err.Error(), 400)
			return
		}

		if data.Intensity == 0 {
			data.Intensity = 0.7
		}
		if data.DurationM == 0 {
			data.DurationM = 5.0
		}
		if data.Variability == 0 {
			data.Variability = 0.1
		}

		// Note: alias resolution happens inside TriggerAnomaly via resolveWellAlias.
		id, err := s.State.TriggerAnomaly(data.WellID, data.AnomalyType, data.Intensity, data.DurationM, data.Variability)
		if err != nil {
			json.NewEncoder(w).Encode(map[string]interface{}{"status": "error", "message": err.Error()})
			return
		}
		json.NewEncoder(w).Encode(map[string]interface{}{"status": "success", "event_id": id})
	})

	mux.HandleFunc("/resolve_event", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var data struct {
			EventID        string `json:"event_id"`
			ResolutionType string `json:"resolution_type"`
			WellID         string `json:"well_id"`
		}
		json.NewDecoder(r.Body).Decode(&data)

		// Note: alias resolution happens inside ResolveEvent via resolveWellAlias.
		res, err := s.State.ResolveEvent(data.EventID, data.ResolutionType, data.WellID)
		if err != nil {
			json.NewEncoder(w).Encode(map[string]interface{}{"status": "error", "message": err.Error()})
			return
		}
		res["status"] = "success"
		json.NewEncoder(w).Encode(res)
	})

	mux.HandleFunc("/wells", func(w http.ResponseWriter, r *http.Request) {
		// Returns all wells with their canonical IBDP names and legacy aliases
		// so external tooling can discover valid names without hardcoding either convention.
		type wellEntry struct {
			CanonicalID string `json:"canonical_id"`
			Alias       string `json:"alias,omitempty"`
			WellType    string `json:"well_type"`
		}
		entries := make([]wellEntry, 0, len(s.Config.Wells))
		for id, wc := range s.Config.Wells {
			entries = append(entries, wellEntry{
				CanonicalID: id,
				Alias:       wc.Alias,
				WellType:    wc.WellType,
			})
		}
		json.NewEncoder(w).Encode(entries)
	})

	mux.HandleFunc("/metrics", func(w http.ResponseWriter, r *http.Request) {
		s.MsgLock.Lock()
		msgs := s.TotalMsgs
		bytesGen := s.TotalBytes
		uptime := time.Since(s.StartTime).Seconds()
		currentRate := s.CurrentRate
		s.MsgLock.Unlock()

		gbGen := float64(bytesGen) / 1e9

		json.NewEncoder(w).Encode(map[string]interface{}{
			"uptime_s":              uptime,
			"messages_sent":         msgs,
			"messages_per_second":   currentRate,
			"raw_data_generated_gb": gbGen,
			"rate_hz_per_well":      s.Config.DAS.SamplingRateHZ,
			"total_wells":           len(s.Config.Wells),
		})
	})

	log.Printf("✅ REST API running on :%d", s.APIPort)
	http.ListenAndServe(fmt.Sprintf(":%d", s.APIPort), mux)
}

func (s *DASSimulator) GenerateWellData(wellID string) ([]byte, error) {
	well := s.Config.Wells[wellID]
	strain := make([]float64, s.Config.DAS.Channels)
	copy(strain, s.Noise[wellID])

	var groundTruth []*pb.GroundTruth

	activeAnomalies := s.State.GetActiveAnomalies()
	for _, anom := range activeAnomalies {
		cat := anom["type_category"].(string)

		if cat == "acoustic-fast" {
			srcPos := anom["source_location"].([]float64)
			tgtPos := well.GetPosition3D(0)
			hDist := s.Physics.CalcHorizontalDistance(srcPos, tgtPos)
			form := anom["formation"].(string)
			props := Formations[form]
			if props.PWaveVelocityMps == 0 {
				props = Formations["Mt. Simon Sandstone"]
			}
			delay := 0.0
			if props.PWaveVelocityMps > 0 {
				delay = hDist / props.PWaveVelocityMps
			}

			elapsedS := float64((time.Now().UnixNano()/int64(time.Millisecond))-anom["start_time"].(int64)) / 1000.0

			if elapsedS >= delay {
				// Local envelope evaluation: The burst envelope passes over the well starting at t=delay.
				localElapsed := elapsedS - delay
				peakInt := anom["peak_intensity"].(float64)
				localIntensity := peakInt

				burstDur := anom["burst_duration_s"].(float64)
				if localElapsed < burstDur {
					localDecay := math.Exp(-localElapsed / (burstDur / 3.0))
					localIntensity = peakInt * localDecay
				} else {
					localIntensity = 0.0 // Burst has fully passed this well
				}

				var maxMag float64
				if localIntensity > 0.001 {
					contrib := s.Physics.GenerateMicroseismicSignature(anom, well, s.Config.DAS, localIntensity)
					for i := range strain {
						strain[i] += contrib[i]
					}

					// Calculate expected mag for truth
					for _, v := range contrib {
						absV := math.Abs(v)
						if absV > maxMag {
							maxMag = absV
						}
					}
				}

				if maxMag > 0.0001 {
					isSource := wellID == anom["source_well_id"].(string)
					detMeth, _ := anom["detection_method"].(string)
					lfc, _ := anom["lifecycle"].(string)
					if lfc == "" {
						lfc = "BURST"
					}

					groundTruth = append(groundTruth, &pb.GroundTruth{
						EventId:             anom["id"].(string),
						Type:                anom["type"].(string),
						SourceWell:          anom["source_well_id"].(string),
						IsSourceWell:        isSource,
						HorizontalDistanceM: hDist,
						DetectionMethod:     detMeth,
						Lifecycle:           lfc,
					})
				}
			}
		} else if cat == "acoustic-sustained" {
			contrib := s.Physics.GeneratePressureLeakSignature(anom, wellID, well, s.Config.DAS)
			for i := range strain {
				strain[i] += contrib[i]
			}

			if wellID == anom["source_well_id"].(string) {
				var maxMag float64
				for _, v := range contrib {
					absV := math.Abs(v)
					if absV > maxMag {
						maxMag = absV
					}
				}

				detMeth, _ := anom["detection_method"].(string)
				lfc, _ := anom["lifecycle"].(string)
				if lfc == "" {
					lfc = "SUSTAINED"
				}

				groundTruth = append(groundTruth, &pb.GroundTruth{
					EventId:             anom["id"].(string),
					Type:                anom["type"].(string),
					SourceWell:          anom["source_well_id"].(string),
					IsSourceWell:        true,
					HorizontalDistanceM: 0.0,
					DetectionMethod:     detMeth,
					Lifecycle:           lfc,
				})
			}
		} else if cat == "strain-slow" {
			contrib := s.Physics.GenerateStrainSlowSignature(anom, well, s.Config.DAS)
			for i := range strain {
				strain[i] += contrib[i]
			}

			srcPos := anom["source_location"].([]float64)
			tgtPos := well.GetPosition3D(0)
			hDist := s.Physics.CalcHorizontalDistance(srcPos, tgtPos)
			distanceFactor := math.Exp(-hDist / 500.0)

			if distanceFactor >= 0.01 {
				var maxMag float64
				for _, v := range contrib {
					absV := math.Abs(v)
					if absV > maxMag {
						maxMag = absV
					}
				}
				isSource := wellID == anom["source_well_id"].(string)
				detMeth, _ := anom["detection_method"].(string)
				lfc, _ := anom["lifecycle"].(string)
				if lfc == "" {
					lfc = "SUSTAINED"
				}

				groundTruth = append(groundTruth, &pb.GroundTruth{
					EventId:             anom["id"].(string),
					Type:                anom["type"].(string),
					SourceWell:          anom["source_well_id"].(string),
					IsSourceWell:        isSource,
					HorizontalDistanceM: hDist,
					DetectionMethod:     detMeth,
					Lifecycle:           lfc,
				})
			}
		}
	}

	msg := &pb.StrainReading{
		Timestamp:     timestamppb.Now(),
		WellId:        wellID,
		WellType:      well.WellType,
		Formation:     well.GetFormation(),
		StrainRate:    strain,
		SchemaVersion: "v14-go-physics",
		GroundTruth:   groundTruth,
	}

	return proto.Marshal(msg)
}

func (s *DASSimulator) FetchGAThreshold() {
	url := s.Config.DAS.GaThresholdURL
	if url == "" {
		url = "http://go-analyzer:5001/detection_threshold"
	}

	client := http.Client{Timeout: 5 * time.Second}
	resp, err := client.Get(url)
	if err != nil {
		log.Printf("⚠️ Cannot reach GA threshold endpoint: %v (using floor=%.6f)", err, s.GADetectionFloor)
		return
	}
	defer resp.Body.Close()

	if resp.StatusCode == 200 {
		var data struct {
			RecommendedSourceMinimum float64 `json:"recommended_source_minimum"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&data); err == nil && data.RecommendedSourceMinimum > 0 {
			s.ThresholdLock.Lock()
			s.GADetectionFloor = data.RecommendedSourceMinimum
			s.ThresholdLock.Unlock()
			log.Printf("🔗 GA detection floor updated: %.6f", data.RecommendedSourceMinimum)
		}
	}
}

// PublishEventStatusUpdate publishes a RESOLVING status to the storage queue.
// V20: Protected by StorageChanMu — this function is called from a goroutine
// inside ResolveEvent while PublishMetricsToRabbitMQ may also be publishing
// on the same StorageChan from the status ticker goroutine in Run().
func (s *DASSimulator) PublishEventStatusUpdate(eventID, status string) {
	if s.StorageChan == nil {
		return
	}
	// Publish EventUpdate directly to RabbitMQ so edge-uplink stores it in PG
	record := &pb.StorageRecord{
		Payload: &pb.StorageRecord_EventUpdate{
			EventUpdate: &pb.EventUpdate{
				EventId:         eventID,
				CurrentStatus:   status,
				UpdateTimestamp: timestamppb.Now(),
				UpdateType:      "RESOLUTION_INITIATED",
			},
		},
	}
	body, _ := proto.Marshal(record)
	s.StorageChanMu.Lock()
	s.StorageChan.Publish("", "das.storage.analyzer", false, false, amqp.Publishing{
		ContentType: "application/protobuf",
		Body:        body,
	})
	s.StorageChanMu.Unlock()
}

// PublishMetricsToRabbitMQ publishes simulator metrics to the storage queue.
// V20: Protected by StorageChanMu — called from the status ticker goroutine,
// concurrent with potential PublishEventStatusUpdate calls from resolve goroutines.
func (s *DASSimulator) PublishMetricsToRabbitMQ() {
	if s.StorageChan == nil {
		return
	}

	s.MsgLock.Lock()
	totalMsgs := s.TotalMsgs
	currentRate := s.CurrentRate
	elapsed := time.Since(s.StartTime).Seconds()
	s.MsgLock.Unlock()

	avgMsgSize := 10000.0 // 10KB
	totalDataGb := (float64(totalMsgs) * avgMsgSize) / 1e9
	_ = elapsed

	metrics := []struct {
		Name  string
		Value float64
	}{
		{"total_data_generated_gb", totalDataGb},
		{"messages_per_second", currentRate},
		{"total_messages_generated", float64(totalMsgs)},
	}

	for _, m := range metrics {
		record := &pb.StorageRecord{
			Payload: &pb.StorageRecord_MetricRecord{
				MetricRecord: &pb.MetricRecord{
					ServiceName: "go_simulator",
					MetricName:  m.Name,
					Value:       m.Value,
					Timestamp:   timestamppb.Now(),
				},
			},
		}
		body, _ := proto.Marshal(record)
		s.StorageChanMu.Lock()
		err := s.StorageChan.Publish("", "das.storage.simulator", false, false, amqp.Publishing{
			ContentType: "application/protobuf",
			Body:        body,
		})
		s.StorageChanMu.Unlock()
		if err != nil {
			log.Printf("⚠️ Failed to publish metric %s: %v", m.Name, err)
		}
	}
}

func (s *DASSimulator) Run() {
	go s.ConnectRabbitMQ()
	go s.StartAPI()

	s.FetchGAThreshold()
	s.State.RecoverStateFromPostgres()

	hz := s.Config.DAS.SamplingRateHZ
	if hz == 0 {
		hz = 10
	}
	ticker := time.NewTicker(time.Second / time.Duration(hz))
	defer ticker.Stop()

	// statusTicker fires every 5 seconds. We use the message delta over this
	// fixed window to compute a clean rolling messages_per_second rate.
	const statusIntervalSecs = 5
	statusTicker := time.NewTicker(statusIntervalSecs * time.Second)
	defer statusTicker.Stop()

	thresholdTicker := time.NewTicker(60 * time.Second)
	defer thresholdTicker.Stop()

	log.Printf("🚀 Starting High-Performance Go Simulator at %d Hz", hz)

	for {
		select {
		case <-thresholdTicker.C:
			s.FetchGAThreshold()
		case <-ticker.C:
			s.State.UpdateAnomalies()

			if s.ChanLocal != nil {
				var wg sync.WaitGroup
				var batchBytes int64
				var batchMsgs int64
				var mu sync.Mutex

				for wid := range s.Config.Wells {
					wg.Add(1)
					go func(w string) {
						defer wg.Done()
						body, _ := s.GenerateWellData(w)
						// V20: ChanLocalMu serializes AMQP writes from concurrent per-well goroutines.
						// amqp091-go channels are NOT goroutine-safe; concurrent Publish calls on the
						// same channel corrupt the AMQP frame stream, causing silent message drops.
						s.ChanLocalMu.Lock()
						err := s.ChanLocal.Publish("das.strain.data", "strain."+w, false, false, amqp.Publishing{
							ContentType: "application/protobuf",
							Body:        body,
						})
						s.ChanLocalMu.Unlock()
						if err == nil {
							mu.Lock()
							batchBytes += int64(len(body))
							batchMsgs++
							mu.Unlock()
						}
					}(wid)
				}
				wg.Wait()

				s.MsgLock.Lock()
				s.TotalBytes += batchBytes
				s.TotalMsgs += batchMsgs
				s.MsgLock.Unlock()
			}
		case <-statusTicker.C:
			go s.PublishMetricsToRabbitMQ()

			s.MsgLock.Lock()
			msgs := s.TotalMsgs
			gb := float64(s.TotalBytes) / 1e9
			// Rolling 5-second window rate: delta msgs / interval seconds.
			// This is a first-class field exposed via /metrics so operators
			// can confirm the configured Hz without deriving it.
			delta := msgs - s.LastRateCalcMsgs
			s.CurrentRate = float64(delta) / statusIntervalSecs
			s.LastRateCalcMsgs = msgs
			s.MsgLock.Unlock()

			log.Printf("📊 Status: %d msgs | %.1f msg/s | %.4f GB raw data generated", msgs, s.CurrentRate, gb)
		}
	}
}

func main() {
	configFile := "das_simulator_config.yaml"
	if len(os.Args) > 1 {
		configFile = os.Args[1]
	}

	sim, err := NewDASSimulator(configFile, 5000)
	if err != nil {
		log.Fatalf("Init failed: %v", err)
	}

	sigChan := make(chan os.Signal, 1)
	signal.Notify(sigChan, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigChan
		log.Println("🛑 Shutting down...")
		os.Exit(0)
	}()

	sim.Run()
}
