#!/usr/bin/env bash
# =============================================================================
# validate-extended-narrative.sh — Long-Running Narrative Generator
# Version: 1.1 (2026-03-10)
#
# PURPOSE:
#   Injects all 5 event types across 6 wells with realistic narrative
#   escalation patterns (swarm → seismic stress → integrity failure → recovery).
#   Pure load-generator: Does not block to verify Postgres state.
#   Leaves a rich Postgres dataset for Gemini RAG multi-event causal reasoning.
#
#   Also confirms gdc/go-simulator is running at the expected Hz rate.
#
# USAGE:
#   bash system-tests/validate-extended-narrative.sh [OPTIONS]
#
# OPTIONS:
#   --broker <IP>       MQTT broker IP (default: <TF_MQTT_RELAY_IP>)
#   --port <PORT>       MQTT port (default: 1883)
#   --use-k8s-token     Extract token from K8s secret das-security-token
#   --token <TOKEN>     Explicit MQTT token
#   --no-clear          Skip initial DB clear (useful to append to existing data)
#   --loops <N>         Number of times to run the narrative sequence (default: 1)
# =============================================================================

set -euo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────
BROKER="${MQTT_BROKER:-<TF_MQTT_RELAY_IP>}"
PORT="${MQTT_PORT:-1883}"
USE_K8S_TOKEN=false
TOKEN=""
SKIP_CLEAR=false
LOOPS=1

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
BOLD='\033[1m'
RESET='\033[0m'

# ── Counters & Storage ────────────────────────────────────────────────────────
TOTAL_EVENTS=0
START_TIME=$(date +%s)

# Array to hold the list of triggered events for final summary
# Format: "Timestamp | Event_Type | Well | Intensity"
declare -a TRIGGERED_EVENTS_LOG=()

# ── Argument Parsing ──────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --broker)        BROKER="$2";        shift 2 ;;
    --port)          PORT="$2";          shift 2 ;;
    --token)         TOKEN="$2";         shift 2 ;;
    --loops)         LOOPS="$2";         shift 2 ;;
    --use-k8s-token) USE_K8S_TOKEN=true; shift   ;;
    --no-clear)      SKIP_CLEAR=true;    shift   ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

if [[ "$USE_K8S_TOKEN" == "true" ]]; then
  TOKEN=$(kubectl get secret das-security-token -n gdc-das-dev \
    -o jsonpath='{.data.token}' 2>/dev/null | base64 -d) || true
  if [[ -z "$TOKEN" ]]; then
    echo -e "${RED}❌ Failed to extract das-security-token from K8s${RESET}"
    exit 1
  fi
  echo -e "  ${GREEN}🔐 Token extracted from das-security-token (${#TOKEN} chars)${RESET}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

# ── Helper Functions ──────────────────────────────────────────────────────────
header() {
  echo ""
  echo -e "${BOLD}${CYAN}╔══════════════════════════════════════════════════════════════╗${RESET}"
  printf "${BOLD}${CYAN}║  %-61s║${RESET}\n" "$1"
  echo -e "${BOLD}${CYAN}╚══════════════════════════════════════════════════════════════╝${RESET}"
}

phase() {
  echo ""
  echo -e "${BOLD}${MAGENTA}━━━ $1${RESET}"
}

step()  { echo -e "\n${BOLD}▶ $1${RESET}"; }
ok()    { echo -e "  ${GREEN}✅  $1${RESET}"; }
warn()  { echo -e "  ${YELLOW}⚠️   $1${RESET}"; }
fail()  { echo -e "  ${RED}❌  $1${RESET}"; }
info()  { echo -e "  ${CYAN}ℹ️   $1${RESET}"; }

# ── Confirm Simulator Hz Rate ─────────────────────────────────────────────────
check_sim_rate() {
  step "Confirming gdc/go-simulator throughput rate..."

  local sim_metrics=""
  sim_metrics=$(kubectl exec -n gdc-das-dev deployment/gdc/go-simulator -- \
    wget -qO- http://localhost:5000/metrics 2>/dev/null || echo "")

  if [[ -n "$sim_metrics" ]]; then
    local hz wells msgs_per_s
    hz=$(echo "$sim_metrics" \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(int(d.get('rate_hz_per_well',0)))" 2>/dev/null || echo "0")
    wells=$(echo "$sim_metrics" \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(int(d.get('total_wells',0)))" 2>/dev/null || echo "0")
    msgs_per_s=$(echo "$sim_metrics" \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(round(d.get('messages_per_second',0)))" 2>/dev/null || echo "0")

    local total_expected=$(( hz * wells ))
    echo ""
    echo -e "  ${BOLD}┌─ Simulator Throughput ───────────────────────────────────┐${RESET}"
    printf "  ${BOLD}│${RESET}  Hz per well       : ${BOLD}%-34s${RESET}${BOLD}│${RESET}\n" "${hz} Hz"
    printf "  ${BOLD}│${RESET}  Active wells      : ${BOLD}%-34s${RESET}${BOLD}│${RESET}\n" "${wells}"
    printf "  ${BOLD}│${RESET}  Expected rate     : ${BOLD}%-34s${RESET}${BOLD}│${RESET}\n" "${total_expected} msgs/sec"
    printf "  ${BOLD}│${RESET}  Measured msgs/sec : ${BOLD}%-34s${RESET}${BOLD}│${RESET}\n" "${msgs_per_s} msgs/sec"
    echo -e "  ${BOLD}└──────────────────────────────────────────────────────────┘${RESET}"

    if [[ "$hz" -ge 400 ]]; then
      ok "Simulator confirmed at ${hz} Hz ✓ (${msgs_per_s} msgs/sec observed)"
    elif [[ "$hz" -gt 0 ]]; then
      warn "Simulator at ${hz} Hz — expected ≥ 400. ConfigMap may not have reloaded."
    else
      warn "Hz=0 from metrics endpoint — simulator may still be initializing"
    fi
  else
    warn "Could not reach /metrics endpoint — falling back to startup log"
    local log_hz=""
    log_hz=$(kubectl logs -n gdc-das-dev deployment/gdc/go-simulator --tail=100 2>/dev/null \
      | grep "Starting High-Performance Go Simulator" | tail -1 \
      | grep -oE "[0-9]+ Hz" | grep -oE "[0-9]+" || echo "")

    if [[ -n "$log_hz" ]]; then
      ok "Startup log confirms: ${log_hz} Hz"
    fi
  fi
}

# ── Fire MQTT Trigger ─────────────────────────────────────────────────────────
fire_trigger() {
  local event_type="$1"
  local well_id="$2"
  local intensity="$3"
  local duration="${4:-1}"

  local extra_args=""
  local display_well="$well_id"
  if [[ "$event_type" == "microseismic_regional" ]]; then
    display_well="FIELD"
  else
    extra_args="--well-id $well_id"
  fi

  echo -e "${BOLD}${CYAN}╭───────────────────────────────────────────────────────────────╮${RESET}"
  info "▸ Firing ${BOLD}${event_type}${RESET} @ ${BOLD}${display_well}${RESET} | intensity=${intensity} | duration=${duration}m"
  
  # Construct and print the exact MQTT command
  local cmd_str="python3 gdc/mqtt-gateway/trigger.py --broker $BROKER --port $PORT $extra_args --type $event_type --intensity $intensity --duration $duration"
  if [[ -n "$TOKEN" ]]; then
    cmd_str="$cmd_str --token <SECRET>"
  fi
  echo -e "  ${YELLOW}MQTT Command:${RESET} ${cmd_str}"

  # Fire the MQTT trigger
  PYTHONWARNINGS="ignore" python3 "${PROJECT_ROOT}/gdc/mqtt-gateway/trigger.py" \
    --broker "$BROKER" \
    --port  "$PORT" \
    $extra_args \
    --type  "$event_type" \
    --intensity "$intensity" \
    --duration  "$duration" \
    ${TOKEN:+--token "$TOKEN"} 2>&1 \
    | grep -E "(✅|❌|Triggered)" | sed 's/^/  /' || true

  # Log for final summary
  local timestamp=$(date '+%H:%M:%S')
  TRIGGERED_EVENTS_LOG+=("${timestamp} | ${event_type} | ${display_well} | ${intensity}")
  TOTAL_EVENTS=$(( TOTAL_EVENTS + 1 ))
  echo -e "${BOLD}${CYAN}╰───────────────────────────────────────────────────────────────╯${RESET}"
}

# ── Pacing Logic (Replacing synchronous DB verification) ──────────────────────
# Burst events resolve in ~7-10s (burst duration + 5s resolution timeout).
# We sleep 12s to ensure the event cleanly resolves in the backend before firing the next.
wait_burst() {
  local event_label="$1"
  info "Sleeping 12s to let ${event_label} resolve..."
  sleep 12
}

# Sustained events: duration_m × 60s + 10s margin.
wait_sustained() {
  local duration_m="$1"
  local event_label="$2"
  local wait_secs=$(( duration_m * 60 + 10 ))
  info "Sleeping ${wait_secs}s to let ${event_label} resolve..."
  sleep "$wait_secs"
}

# ── Dynamic Event Generation ──────────────────────────────────────────────────
# Generates a random event based on type probability (50/50 split Seismic/Leaks)
generate_random_event() {
  local index="$1"
  local wells=("CCS1" "CCS2" "CCS5" "VW1" "VW2" "VW4" "VW5" "GM1")
  local inj_wells=("CCS1" "CCS2" "CCS5")
  
  local rand_type=$(( RANDOM % 100 ))
  
  if (( rand_type < 35 )); then
    # 35% chance: microseismic_local
    local well=${wells[$(( RANDOM % ${#wells[@]} ))]}
    local int=$(awk -v min=0.5 -v max=2.5 'BEGIN{srand(); print min+rand()*(max-min)}')
    local int_fmt=$(printf "%.1f" $int)
    step "[$index] Random: microseismic_local @ $well (ML $int_fmt)"
    fire_trigger "microseismic_local" "$well" "$int_fmt"
    wait_burst "Random local [$index]"
    
  elif (( rand_type < 50 )); then
    # 15% chance: microseismic_regional
    local int=$(awk -v min=1.5 -v max=2.5 'BEGIN{srand(); print min+rand()*(max-min)}')
    local int_fmt=$(printf "%.1f" $int)
    step "[$index] Random: microseismic_regional FIELD (ML $int_fmt)"
    fire_trigger "microseismic_regional" "FIELD" "$int_fmt"
    wait_burst "Random regional [$index]"
    
  elif (( rand_type < 70 )); then
    # 20% chance: packer_bypass
    local well=${inj_wells[$(( RANDOM % ${#inj_wells[@]} ))]}
    local int=$(awk -v min=0.5 -v max=3.0 'BEGIN{srand(); print min+rand()*(max-min)}')
    local int_fmt=$(printf "%.1f" $int)
    step "[$index] Random: packer_bypass @ $well (rate $int_fmt)"
    fire_trigger "packer_bypass" "$well" "$int_fmt" "1"
    wait_sustained 1 "Random packer bypass [$index]"
    
  elif (( rand_type < 85 )); then
    # 15% chance: aquifer_breach
    local well=${inj_wells[$(( RANDOM % ${#inj_wells[@]} ))]}
    local int=$(awk -v min=0.5 -v max=3.5 'BEGIN{srand(); print min+rand()*(max-min)}')
    local int_fmt=$(printf "%.1f" $int)
    step "[$index] Random: aquifer_breach @ $well (rate $int_fmt)"
    fire_trigger "aquifer_breach" "$well" "$int_fmt" "1"
    wait_sustained 1 "Random aquifer breach [$index]"
    
  else
    # 15% chance: surface_casing_leak
    local well=${inj_wells[$(( RANDOM % ${#inj_wells[@]} ))]}
    local int=$(awk -v min=1.0 -v max=4.5 'BEGIN{srand(); print min+rand()*(max-min)}')
    local int_fmt=$(printf "%.1f" $int)
    step "[$index] Random: surface_casing_leak @ $well (rate $int_fmt)"
    fire_trigger "surface_casing_leak" "$well" "$int_fmt" "1"
    wait_sustained 1 "Random surface leak [$index]"
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# MAIN
# ─────────────────────────────────────────────────────────────────────────────

header "Narrative Generator — v14 GDC Edge Stack"
echo ""
echo -e "  ${BOLD}Broker    :${RESET} ${BROKER}:${PORT}"
echo -e "  ${BOLD}Loops     :${RESET} ${LOOPS}"
echo -e "  ${BOLD}Purpose   :${RESET} Narrative DB enrichment for Gemini RAG + randomized scaling"
echo ""

# ── Step 0: Confirm Simulator Throughput ──────────────────────────────────────
header "Step 0 — Simulator Throughput Confirmation"
check_sim_rate

# ── Step 1: Clear DB ──────────────────────────────────────────────────────────
if [[ "$SKIP_CLEAR" == "false" ]]; then
  header "Step 1 — Clear hot_events"
  step "Truncating events table..."
  echo "y" | bash "${PROJECT_ROOT}/scripts/clear-events.sh" --events 2>&1 \
    | grep -E "(✅|cleared|CLEAR|Deleted|truncated)" || true
  ok "DB cleared — ready for narrative dataset"
  sleep 2
fi

for (( i=1; i<=LOOPS; i++ )); do
  header "Narrative Loop $i of $LOOPS"
  
  # ─────────────────────────────────────────────────────────────────────────────
  # PHASE 1  Background Microseismic Swarm
  # ─────────────────────────────────────────────────────────────────────────────
  header "Phase 1 (Loop $i) — Background Microseismic Swarm"
  phase "Routine injection-induced seismicity — CCS1, CCS2, CCS5"

  step "microseismic_local CCS1 (ML 1.2 — nominal background)"
  fire_trigger "microseismic_local" "CCS1" "1.2"
  wait_burst "CCS1 background"

  step "microseismic_local CCS5 (ML 1.0 — minimal)"
  fire_trigger "microseismic_local" "CCS5" "1.0"
  wait_burst "CCS5 background"

  step "microseismic_local CCS2 (ML 1.4 — moderate)"
  fire_trigger "microseismic_local" "CCS2" "1.4"
  wait_burst "CCS2 background"

  # ─────────────────────────────────────────────────────────────────────────────
  # PHASE 2  Far-Field Regional Event
  # ─────────────────────────────────────────────────────────────────────────────
  header "Phase 2 (Loop $i) — Far-Field Regional Tectonic Event"
  phase "ML 2.4 plane wave — illuminates full fiber array simultaneously"

  step "microseismic_regional FIELD (ML 2.4)"
  fire_trigger "microseismic_regional" "FIELD" "2.4"
  wait_burst "Regional M2.4 plane wave"

  # ─────────────────────────────────────────────────────────────────────────────
  # PHASE 3  Escalating Pressure Events & Aquifer Breach — CCS2
  # ─────────────────────────────────────────────────────────────────────────────
  header "Phase 3 (Loop $i) — Escalating Pressure Events at CCS2"
  phase "Seismic ramp followed by Aquifer Breach at Mahomet depth"

  step "microseismic_local CCS2 (ML 1.5 — early stress)"
  fire_trigger "microseismic_local" "CCS2" "1.5"
  wait_burst "CCS2 stress ramp 1"

  step "microseismic_local CCS2 (ML 2.1 — elevated)"
  fire_trigger "microseismic_local" "CCS2" "2.1"
  wait_burst "CCS2 stress ramp 2"

  step "aquifer_breach CCS2 (intensity=2.2, duration=1min)"
  fire_trigger "aquifer_breach" "CCS2" "2.2" "1"
  wait_sustained 1 "CCS2 aquifer breach"

  # ─────────────────────────────────────────────────────────────────────────────
  # PHASE 4  Packer Seal Failure — CCS1
  # ─────────────────────────────────────────────────────────────────────────────
  header "Phase 4 (Loop $i) — Packer Bypass Failure at CCS1"
  phase "Packer seal failure following Phase 3 stress sequence — 1min sustained"

  step "packer_bypass CCS1 (intensity=1.8, duration=1min)"
  fire_trigger "packer_bypass" "CCS1" "1.8" "1"
  wait_sustained 1 "CCS1 packer bypass"

  # ─────────────────────────────────────────────────────────────────────────────
  # PHASE 5  Randomized Event Generation
  # Adds variability and chaos to the narrative stream.
  # ─────────────────────────────────────────────────────────────────────────────
  header "Phase 5 (Loop $i) — Randomized Operational Events"
  phase "Triggering 5 random events to enhance dataset variability"
  
  for r in {1..5}; do
    generate_random_event "$r/5"
  done
  
  # ─────────────────────────────────────────────────────────────────────────────
  # PHASE 6  Surface Casing Leak — CCS5
  # ─────────────────────────────────────────────────────────────────────────────
  header "Phase 6 (Loop $i) — Surface Casing Leak at CCS5"
  phase "Wellhead integrity failure — 1min sustained | CRITICAL severity"

  step "surface_casing_leak CCS5 (intensity=2.5, duration=1min)"
  fire_trigger "surface_casing_leak" "CCS5" "2.5" "1"
  wait_sustained 1 "CCS5 surface casing leak"

  # ─────────────────────────────────────────────────────────────────────────────
  # PHASE 7  Field Stabilization & Post-Incident Seismicity
  # ─────────────────────────────────────────────────────────────────────────────
  header "Phase 7 (Loop $i) — Field Stabilization & Post-Incident Seismicity"
  phase "Seismic stress redistribution following multi-well integrity events"

  step "microseismic_regional FIELD (ML 2.0 — post-incident response)"
  fire_trigger "microseismic_regional" "FIELD" "2.0"
  wait_burst "Regional post-incident"

  step "microseismic_local VW4 (ML 1.1 — Maroa North sentinel)"
  fire_trigger "microseismic_local" "VW4" "1.1"
  wait_burst "VW4 stabilization"

done

END_TIME=$(date +%s)
ELAPSED=$(( END_TIME - START_TIME ))
ELAPSED_MIN=$(( ELAPSED / 60 ))
ELAPSED_SEC=$(( ELAPSED % 60 ))

header "GENERATION COMPLETE"
echo ""
echo -e "  Events triggered : ${BOLD}${TOTAL_EVENTS}${RESET}"
echo -e "  Elapsed          : ${BOLD}${ELAPSED_MIN}m ${ELAPSED_SEC}s${RESET}"
echo ""

# ── Print Final Chronological Log (Newest to Oldest) ──────────────────────────
header "Triggered Event Summary (Newest to Oldest)"
echo ""
printf "  ${BOLD}%-10s | %-25s | %-10s | %-10s${RESET}\n" "TIME" "TYPE" "SOURCE" "INTENSITY"
echo "  ----------------------------------------------------------------------"

# Loop array backwards
for (( idx=${#TRIGGERED_EVENTS_LOG[@]}-1 ; idx>=0 ; idx-- )) ; do
  echo "  ${TRIGGERED_EVENTS_LOG[idx]}"
done
echo ""

echo -e "  ${GREEN}${BOLD}🎯 DATASET GENERATED (${LOOPS} LOOPS) — DB ENRICHED FOR GEMINI RAG${RESET}"
echo ""
echo -e "  ${CYAN}To verify classification accuracy:${RESET}"
echo -e "  1. Open dashboard at das-cwd.bdau.io to review the generated events"
echo -e "  2. Compare the dashboard stream against the summary table above"
echo ""
exit 0
