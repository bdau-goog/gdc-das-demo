#!/bin/bash
set -e

# ============================================================================
# RAG Demo Population Script
# ============================================================================
# Generates a long, varied sequence of events to populate the Postgres database
# with a rich dataset for Vertex AI (Gemini) Text-to-SQL + RAG chat.
# Designed to create realistic "narrative" patterns (e.g. swarms preceding a leak).
#
# Usage: bash system-tests/validate-demo-rag-population.sh [OPTIONS]
# ============================================================================

USE_K8S_TOKEN=false
MQTT_TOKEN=""

while [[ $# -gt 0 ]]; do
  case $1 in
    --broker)
      export MQTT_BROKER="$2"
      shift 2
      ;;
    --port)
      export MQTT_PORT="$2"
      shift 2
      ;;
    --use-k8s-token)
      USE_K8S_TOKEN=true
      shift
      ;;
    *)
      echo "Unknown option: $1"
      exit 1
      ;;
  esac
done

if [ "$USE_K8S_TOKEN" = true ]; then
  echo "🔑 Fetching MQTT token from Kubernetes secret 'das-security-token'..."
  MQTT_TOKEN=$(kubectl get secret das-security-token -n gdc-das-dev -o jsonpath="{.data.token}" | base64 -d)
  if [ -z "$MQTT_TOKEN" ]; then
    echo "❌ Error: Failed to extract token from secret."
    exit 1
  fi
fi

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
TRIGGER_SCRIPT="python3 $PROJECT_ROOT/gdc/mqtt-gateway/trigger.py"

port="${MQTT_PORT:-31884}"
broker="${MQTT_BROKER:-localhost}"

token_arg=""
if [ -n "$MQTT_TOKEN" ]; then
    token_arg="--token $MQTT_TOKEN"
fi

trigger_event() {
    local well="$1"
    local event_type="$2"
    local intensity="$3"
    local duration="$4"

    local duration_arg=""
    if [ -n "$duration" ]; then
        duration_arg="--duration $duration"
    fi

    echo "========================================================"
    echo "🎯 TRIGGERING: $event_type on $well (Intensity: $intensity)"
    echo "========================================================"
    
    PYTHONWARNINGS="ignore" $TRIGGER_SCRIPT --broker "$broker" --port "$port" $token_arg --well-id "$well" --type "$event_type" --intensity "$intensity" $duration_arg
}

echo "🚀 Starting RAG Demo Dataset Population..."
echo "This script will take approximately 25-30 minutes to complete."
echo "It generates narrative sequences (e.g., escalating swarms leading to asset failure)."
sleep 3

# Sequence 1: Normal operational background noise (Microseismic Swarm)
# Pattern: Low intensity local events across the field
echo -e "\n\n--- PHASE 1: Background Microseismic Swarm ---"
trigger_event "VW1" "microseismic_local" "1.0" ""
sleep 65
trigger_event "VW2" "microseismic_local" "1.2" ""
sleep 65
trigger_event "CCS5" "microseismic_local" "1.1" ""
sleep 65
trigger_event "GM1" "microseismic_local" "1.4" ""
sleep 65

# Sequence 2: Far-field Regional Event (Plane Wave)
# Pattern: A large regional event detected across the array
echo -e "\n\n--- PHASE 2: Regional Tectonic Event ---"
trigger_event "CCS1" "microseismic_regional" "2.4" ""
sleep 70

# Sequence 3: Escalating tension near CCS1
# Pattern: Increasing intensity of microseismic events on a single injection well
echo -e "\n\n--- PHASE 3: Escalating Subsurface Stress near CCS1 ---"
trigger_event "CCS1" "microseismic_local" "1.5" ""
sleep 65
trigger_event "CCS1" "microseismic_local" "1.8" ""
sleep 65
trigger_event "CCS1" "microseismic_local" "2.1" ""
sleep 65
trigger_event "CCS1" "microseismic_local" "2.5" ""
sleep 65

# Sequence 4: Asset Integrity Failure (Packer Bypass on CCS1)
# Pattern: Following the swarm, the packer seal fails
echo -e "\n\n--- PHASE 4: Packer Seal Failure (CCS1) ---"
trigger_event "CCS1" "packer_bypass" "1.8" "1"
sleep 150 # wait for 1m leak to complete + resolve

# Sequence 5: Aquifer Breach on CCS2
# Pattern: An isolated cross-formational flow incident
echo -e "\n\n--- PHASE 5: Aquifer Breach (CCS2) ---"
trigger_event "CCS2" "aquifer_breach" "2.0" "1"
sleep 150

# Sequence 6: Surface Casing Leak on CCS5
# Pattern: A prolonged critical surface leak
echo -e "\n\n--- PHASE 6: Surface Casing Leak (CCS5) ---"
trigger_event "CCS5" "surface_casing_leak" "2.5" "2"
sleep 200 # wait for 2m leak to complete + resolve

# Sequence 7: Post-incident stabilization
echo -e "\n\n--- PHASE 7: Post-Incident Stabilization ---"
trigger_event "VW4" "microseismic_local" "1.1" ""
sleep 65
trigger_event "VW5" "microseismic_local" "1.0" ""
sleep 65

echo "✅ RAG Demo Dataset Population Complete."
echo "The database is now enriched with narrative temporal event sequences."
