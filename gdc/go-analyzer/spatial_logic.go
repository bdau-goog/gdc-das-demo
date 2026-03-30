package main

import (
	"log"
	"math"
	"sort"
)

// ============================================================================
// PHYSICS ENGINE (V12.1 Spatial-First + Well-Type Guard)
// ============================================================================

// Cosine Similarity between two vectors
func calculateCosineSimilarity(v1, v2 []float64) float64 {
	if len(v1) != len(v2) || len(v1) == 0 {
		return 0.0
	}
	
	dotProduct := 0.0
	norm1 := 0.0
	norm2 := 0.0
	
	for i := 0; i < len(v1); i++ {
		dotProduct += v1[i] * v2[i]
		norm1 += v1[i] * v1[i]
		norm2 += v2[i] * v2[i]
	}
	
	if norm1 == 0 || norm2 == 0 {
		return 0.0
	}
	
	return dotProduct / (math.Sqrt(norm1) * math.Sqrt(norm2))
}

// classifySpatial implements the Continuous Scoring Architecture.
// Instead of rigid boolean cliffs, it calculates distance-from-ideal for all
// event parameters, mapping physical similarity to a continuous [0, 1] confidence.
// classifySpatial implements the Continuous Scoring Architecture.
// It maps physical similarity to a continuous [0, 1] confidence.
// If duration > 5.0s, seismic event types are physically impossible and scored at 0.0.
func classifySpatial(affectedWells map[string]DetectionDetail, stabilityScore float64, duration float64) string {
	wellCount := len(affectedWells)

	var maxMag, sumMag float64
	var peakDepth float64
	var detectingWellType string
	var sourceDepthSpread float64

	// 1. Extract physical features of the current frame
	for _, detail := range affectedWells {
		if detail.Magnitude > maxMag {
			maxMag = detail.Magnitude
			peakDepth = detail.PeakDepthM
			detectingWellType = detail.WellType
			sourceDepthSpread = math.Abs(detail.AffectedDepthMaxM - detail.AffectedDepthMinM)
		}
		sumMag += detail.Magnitude
	}
	
	meanMag := sumMag / float64(wellCount)
	gradient := 1.0
	if wellCount > 1 {
		gradient = maxMag / meanMag
	}

	// 2. Score mapping function: Returns a normalized score 0.0 to 1.0
	// For each parameter, we define an ideal target and a penalty weight.
	scoreFn := func(idealGrad, gradWeight, idealStab, stabWeight, idealSpread, spreadWeight float64) float64 {
		gradPenalty := math.Abs(gradient - idealGrad) * gradWeight
		stabPenalty := math.Abs(stabilityScore - idealStab) * stabWeight
		spreadPenalty := math.Abs(sourceDepthSpread - idealSpread) * spreadWeight
		
		totalPenalty := gradPenalty + stabPenalty + spreadPenalty
		return 1.0 / (1.0 + totalPenalty) // Normalized 0-1
	}

	scores := make(map[string]float64)

	// -------------------------------------------------------------------------
	// EXPERT 1: LEAK (packer_bypass, surface_casing_leak, aquifer_breach)
	// Physics: Massive attenuation (high gradient), stable sustained flow, narrow spatial spread
	// -------------------------------------------------------------------------
	if detectingWellType == "injection" {
		// If wellCount == 1, gradient is 1.0, but it perfectly matches a non-propagating leak
		effectiveGrad := gradient
		if wellCount == 1 {
			effectiveGrad = 50.0 // Force ideal match for isolated leaks
		}
		
		// Leak Ideal: Grad=50 (massive attenuation), Stab=1.0 (constant flow)
		// Spread=250m (the vertical physical length of the noise along the fiber, NOT the depth)
		//
		// V20 REVERT: spreadPenalty coefficient restored to 0.005 (original correct value).
		//
		// History of the overcorrection:
		//   V14.3  (coeff=0.005): Worked correctly. leak score ~0.71 at stability=1.0 → beats
		//                         microseismic_local provisional (0.55). Leaks classified correctly.
		//   V14.14 (coeff=0.05):  Misdiagnosis. Session attributed misclassification to "336m
		//                         seismic burst spread" but the simulator had ALREADY been fixed
		//                         from 0.15→0.02 width (336m→70m bursts) in V12.2. The 0.05
		//                         coefficient was calibrated against a ghost problem. At 0.05,
		//                         genuine leaks score ~0.21, which is BELOW the 0.55 provisional —
		//                         leaks can NEVER win, and all three leak types are permanently
		//                         misclassified as microseismic_local.
		//
		// With 0.005 (restored):
		//   Seismic burst (70m spread):  1/(1+180*0.005) = 0.526 < 0.55 provisional ← local wins ✓
		//   Genuine leak  (168m spread): 1/(1+82*0.005)  = 0.709 > 0.55 provisional ← leak wins ✓
		//   Surface casing (98m spread): 1/(1+152*0.005)*1.1 = 0.625 > 0.55 ← leak wins ✓
		//
		// The seismic→leak temporal guard (5s duration block) provides a second defensive
		// layer for any edge-case burst that might briefly exceed the provisional threshold.
		gradPenalty := math.Max(0, 50.0 - effectiveGrad) * 0.1 // Only penalize if gradient is low
		stabPenalty := math.Abs(stabilityScore - 1.0) * 5.0
		spreadPenalty := math.Abs(sourceDepthSpread - 250.0) * 0.005
		
		leakScore := 1.0 / (1.0 + gradPenalty + stabPenalty + spreadPenalty)
		
		// Depth routing
		if peakDepth < 50.0 {
			scores["surface_casing_leak"] = leakScore * 1.1 // Depth specific bonus
		} else if peakDepth > 200.0 && peakDepth < 500.0 {
			scores["aquifer_breach"] = leakScore * 1.1
		} else {
			scores["packer_bypass"] = leakScore
		}
	} else {
		// It is physically impossible to have a casing leak on a passive monitoring well
		scores["packer_bypass"] = 0.0
	}

	// -------------------------------------------------------------------------
	// EXPERT 2: MICROSEISMIC LOCAL
	// Physics: Inverse distance attenuation (medium gradient), stable fracture, broad spread
	// Temporal Invariant: Seismic bursts resolve in < 5.0 seconds. 
	// -------------------------------------------------------------------------
	if duration > 5.0 {
		scores["microseismic_local"] = 0.0 // Physically impossible
	} else {
		// Local Ideal: Grad=15.0, Stab=1.0, Spread=336m
		// V14.14 Fix: Updated ideal spread to exactly match go-simulator's spherical wave
		// footprint (0.15 * 160 channels = 24 channels = 336m).
		if wellCount == 1 {
			// Single well provisional. Must be higher than the leak penalty floor (0.18)
			// but low enough to easily lose to regional/leaks if physics shift.
			scores["microseismic_local"] = 0.55
		} else {
			// Local gradient penalty: High penalty if gradient drops too low (looks like regional)
			gradPenalty := 0.0
			if gradient < 15.0 {
				gradPenalty = math.Abs(15.0 - gradient) * 0.2 // Stronger penalty for low gradient
			} else {
				gradPenalty = math.Abs(15.0 - gradient) * 0.05 // Weak penalty for very high gradient
			}
			stabPenalty := math.Abs(stabilityScore - 1.0) * 5.0
			spreadPenalty := math.Abs(sourceDepthSpread - 336.0) * 0.002
			
			scores["microseismic_local"] = 1.0 / (1.0 + gradPenalty + stabPenalty + spreadPenalty)
		}
	}

	// -------------------------------------------------------------------------
	// EXPERT 3: MICROSEISMIC REGIONAL
	// Physics: Plane wave (gradient near 1.0), highly stable, broad spread
	// Temporal Invariant: Seismic bursts resolve in < 5.0 seconds.
	// -------------------------------------------------------------------------
	if duration > 5.0 {
		scores["microseismic_regional"] = 0.0 // Physically impossible
	} else if wellCount >= 4 {
		// Regional Ideal: Grad=1.0, Stab=1.0, Spread=2000m
		// Plane waves illuminate the full DAS fiber column (~2240m). Using 2000m as ideal
		// gives near-zero spread penalty for correct plane wave signals, while keeping
		// the penalty meaningful enough to separate from narrow point-source events.
		scores["microseismic_regional"] = scoreFn(1.0, 2.0, 1.0, 5.0, 2000.0, 0.001)
	} else {
		scores["microseismic_regional"] = 0.0 // Needs field-wide data
	}

	// -------------------------------------------------------------------------
	// WINNER SELECTION
	// -------------------------------------------------------------------------
	var bestType string
	var bestScore float64 = -1.0

	for t, s := range scores {
		if s > bestScore {
			bestScore = s
			bestType = t
		}
	}

	// Log confident cross-category overrides (e.g. Leak winning on multi-well)
	if wellCount > 1 && (bestType == "packer_bypass" || bestType == "aquifer_breach" || bestType == "surface_casing_leak") {
		log.Printf("🗳️ CONTINUOUS SCORING WINS: Leak (%s: %.2f) > Seismic [%.2f/%.2f] (Wells=%d, Grad=%.1f, Stab=%.2f, Spread=%.0fm)",
			bestType, bestScore, scores["microseismic_local"], scores["microseismic_regional"],
			wellCount, gradient, stabilityScore, sourceDepthSpread)
	}

	// Fallback safety
	if bestType == "" {
		return "microseismic_local"
	}

	return bestType
}

func isLeakEventType(eventType string) bool {
	return eventType == "surface_casing_leak" || 
		   eventType == "aquifer_breach" || 
		   eventType == "packer_bypass"
}

func (ep *EdgeProcessor) publishAssessmentRequest(eventID, status, classification, sourceWell string,
	duration, stability, magnitude, depth float64, wellCount int) {
	// REMOVED for V14 Disconnected Ops
	// Assessment is now triggered by Cloud Polling.
	// The event update (Active -> Resolved) published to Storage Queue will trigger the assessment.
}

// ============================================================================
// UTILITY FUNCTIONS
// ============================================================================

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

func calculateMetrics(strainRate []float64) (mean, peak float64, peakChannel int) {
	sum := 0.0
	peak = 0.0
	peakChannel = 0
	
	for i, val := range strainRate {
		sum += val
		absVal := math.Abs(val)
		if absVal > peak {
			peak = absVal
			peakChannel = i
		}
	}
	
	mean = sum / float64(len(strainRate))
	return
}

func calculateStdDev(values []float64, mean float64) float64 {
	sumSquares := 0.0
	for _, val := range values {
		diff := val - mean
		sumSquares += diff * diff
	}
	return math.Sqrt(sumSquares / float64(len(values)))
}

func countActiveChannels(strainRate []float64, threshold float64) int {
	count := 0
	for _, val := range strainRate {
		if val > threshold {
			count++
		}
	}
	return count
}

func findAffectedChannels(strainRate []float64, threshold float64) []int {
	affected := []int{}
	for i, val := range strainRate {
		if val > threshold {
			affected = append(affected, i)
		}
	}
	if len(affected) == 0 {
		affected = []int{0, len(strainRate) - 1}
	}
	return affected
}

func calculateMedian(values []float64) float64 {
	n := len(values)
	if n == 0 {
		return 0.0
	}
	
	sorted := make([]float64, n)
	copy(sorted, values)
	sort.Float64s(sorted)
	
	if n%2 == 1 {
		return sorted[n/2]
	}
	return (sorted[n/2-1] + sorted[n/2]) / 2.0
}

func calculateMAD(values []float64, median float64) float64 {
	deviations := make([]float64, len(values))
	for i, v := range values {
		deviations[i] = math.Abs(v - median)
	}
	return calculateMedian(deviations)
}

// ROBUST STATISTICS: Using Median Absolute Deviation (MAD)
func calculateRobustBaseline(strainRate []float64, locked bool, cachedMedian, cachedSigma float64) (median, sigma float64) {
	if locked {
		return cachedMedian, cachedSigma
	}
	
	median = calculateMedian(strainRate)
	mad := calculateMAD(strainRate, median)
	
	sigma = 1.4826 * mad
	
	return median, sigma
}

// ============================================================================
