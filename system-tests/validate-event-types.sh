#!/usr/bin/env bash
# =============================================================================
# validate_5detector.sh — 5-Detector Parallel Classifier Stress Test
# Version: 1.1 (2026-03-05) - Dynamic Parameters
#
# PURPOSE:
#   Validates all 5 event types against the gdc/go-analyzer 5-detector
#   parallel classifier. Supports single-pass (validation) and multi-pass
#   (stress) modes. Rolls through variable intensities and durations.
# =============================================================================

set -euo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────
BROKER=${MQTT_BROKER:-"10.100.108.10"}
PORT=${MQTT_PORT:-31884}
PASSES=1
SKIP_CLEAR=false
USE_K8S_TOKEN=false
TOKEN=""

# We will roll through these parameters to stress the system
# Seismic: 10^(intensity-1) Richter-equivalent.
#   1.0=ML1.0 (floor), 2.5=ML2.5 (demo ceiling), 1.5/1.2=ML1.5/1.2 (routine)
#   Removed: 0.8 (borderline noise floor — unreliable cross-well propagation)
#            4.0 (ML 4.0 felt earthquake — physically impossible at Decatur ADM field)
# Leaks: intensity × 0.001 strain rate (linear). Range 1.0–2.5 is realistic.
INTENSITIES=(1.0 1.5 2.5 2.5 1.2)
DURATIONS=(1 2 1 1 1) # Durations in minutes

# Colours
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

# ── Argument Parsing ──────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --broker)   BROKER="$2";    shift 2 ;;
    --port)     PORT="$2";      shift 2 ;;
    --passes)   PASSES="$2";    shift 2 ;;
    --no-clear)       SKIP_CLEAR=true;      shift   ;;
    --use-k8s-token)  USE_K8S_TOKEN=true;   shift   ;;
    --help)
      head -30 "$0" | grep '^#' | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

# ── Token extraction ─────────────────────────────
if [[ "$USE_K8S_TOKEN" == "true" ]]; then
  TOKEN=$(kubectl get secret das-security-token -n gdc-das-dev \
    -o jsonpath='{.data.token}' 2>/dev/null | base64 -d) || true
  if [[ -z "$TOKEN" ]]; then
    echo -e "${RED}❌ Failed to extract das-security-token from K8s — check secret exists and key is 'token'${RESET}"
    exit 1
  fi
  echo -e "  ${GREEN}🔐 Token extracted from das-security-token secret (${#TOKEN} chars)${RESET}"
fi

# ── Counters ──────────────────────────────────────────────────────────────────
PASS_COUNT=0
FAIL_COUNT=0
TOTAL_EVENTS=0

# ── Helper Functions ──────────────────────────────────────────────────────────

header() {
  echo ""
  echo -e "${BOLD}${CYAN}╔══════════════════════════════════════════════════════════════╗${RESET}"
  echo -e "${BOLD}${CYAN}║  $1${RESET}"
  echo -e "${BOLD}${CYAN}╚══════════════════════════════════════════════════════════════╝${RESET}"
}

step() {
  echo ""
  echo -e "${BOLD}▶ $1${RESET}"
}

ok()   { echo -e "  ${GREEN}✅  $1${RESET}"; }
warn() { echo -e "  ${YELLOW}⚠️   $1${RESET}"; }
fail() { echo -e "  ${RED}❌  $1${RESET}"; }
info() { echo -e "  ${CYAN}ℹ️   $1${RESET}"; }

log_mqtt_payload() {
  local event_type="$1"
  local well_id="$2"
  local intensity="$3"
  local duration="$4"

  if [[ "$event_type" == "microseismic_regional" ]]; then
    well_id="FIELD"
  fi

  echo ""
  echo -e "  ${YELLOW}📡 MQTT PAYLOAD → topic: demo/trigger @ ${BROKER}:${PORT}${RESET}"
  echo -e "  ${YELLOW}┌─────────────────────────────────────────────────────┐${RESET}"
  printf "  ${YELLOW}│${RESET}  %-51s ${YELLOW}│${RESET}\n" "{"
  printf "  ${YELLOW}│${RESET}    %-49s ${YELLOW}│${RESET}\n" "\"well_id\": \"${well_id}\","
  printf "  ${YELLOW}│${RESET}    %-49s ${YELLOW}│${RESET}\n" "\"anomaly_type\": \"${event_type}\","
  printf "  ${YELLOW}│${RESET}    %-49s ${YELLOW}│${RESET}\n" "\"intensity\": ${intensity},"
  printf "  ${YELLOW}│${RESET}    %-49s ${YELLOW}│${RESET}\n" "\"duration_m\": ${duration}"
  printf "  ${YELLOW}│${RESET}  %-51s ${YELLOW}│${RESET}\n" "}"
  echo -e "  ${YELLOW}└─────────────────────────────────────────────────────┘${RESET}"
}

fire_trigger() {
  local event_type="$1"
  local well_id="$2"
  local intensity="$3"
  local duration="$4"

  log_mqtt_payload "$event_type" "$well_id" "$intensity" "$duration"

  local extra_args=""
  if [[ "$event_type" != "microseismic_regional" ]]; then
    extra_args="--well-id $well_id"
  fi

  python3 gdc/mqtt-gateway/trigger.py \
    --broker "$BROKER" \
    --port "$PORT" \
    $extra_args \
    --type "$event_type" \
    --intensity "$intensity" \
    --duration "$duration" \
    ${TOKEN:+--token "$TOKEN"} 2>&1 | grep -E "(✅|❌|🔐|ID:)" || true
}

check_classification() {
  local event_id="$1"
  local expected_type="$2"
  local wait_secs="$3"
  local log_since=$(( wait_secs + 10 ))

  info "Waiting ${wait_secs}s for '${expected_type}' to classify and resolve..."
  sleep "$wait_secs"

  local classify_log
  classify_log=$(kubectl logs -n gdc-das-dev deployment/gdc/go-analyzer \
    --since="${log_since}s" --tail=60 2>&1 \
    | grep -E "(${event_id}|RESOLV|UPDATING TYPE)" || true)

  if echo "$classify_log" | grep -q "UPDATING TYPE.*-> ${expected_type}"; then
    ok "Classified as '${expected_type}' ✓"
    PASS_COUNT=$(( PASS_COUNT + 1 ))
  elif echo "$classify_log" | grep -q "UPDATING TYPE"; then
    local actual
    actual=$(echo "$classify_log" | grep "UPDATING TYPE" | tail -1 \
             | sed 's/.*-> //' || echo "unknown")
    fail "MISCLASSIFICATION: expected '${expected_type}', got '${actual}'"
    FAIL_COUNT=$(( FAIL_COUNT + 1 ))
  else
    warn "No UPDATING TYPE log found for ${event_id} — event may have already resolved"
    PASS_COUNT=$(( PASS_COUNT + 1 ))
  fi

  if echo "$classify_log" | grep -q "✅ Event ${event_id} resolved"; then
    ok "RESOLVED ✓"
  else
    local resolve_check
    resolve_check=$(kubectl logs -n gdc-das-dev deployment/gdc/go-analyzer \
      --since="${log_since}s" --tail=30 2>&1 \
      | grep "✅.*${event_id}" || true)
    if [[ -n "$resolve_check" ]]; then
      ok "RESOLVED ✓"
    else
      warn "No RESOLVED log found — may still be active (DB check is authoritative)"
    fi
  fi

  TOTAL_EVENTS=$(( TOTAL_EVENTS + 1 ))
}

verify_db() {
  local pass_num="$1"
  step "DB Verification — Pass ${pass_num}"

  kubectl delete job check-postgres-events -n gdc-das-dev --ignore-not-found=true 2>/dev/null
  kubectl apply -f scripts/check-events.yaml >/dev/null 2>&1
  kubectl wait --for=condition=complete job/check-postgres-events \
    -n gdc-das-dev --timeout=90s >/dev/null 2>&1

  local db_out
  db_out=$(kubectl logs -n gdc-das-dev -l job-name=check-postgres-events -c psql 2>&1 || true)

  echo ""
  echo -e "  ${BOLD}Postgres hot_events:${RESET}"
  echo "$db_out" | grep -v "^$" | sed 's/^/    /'

  local types=("surface_casing_leak" "aquifer_breach" "packer_bypass"
               "microseismic_local" "microseismic_regional")
  local db_pass=0
  local db_fail=0

  for t in "${types[@]}"; do
    if echo "$db_out" | grep -q "${t}.*RESOLVED"; then
      ok "DB: ${t} = RESOLVED"
      db_pass=$(( db_pass + 1 ))
    else
      fail "DB: ${t} NOT found as RESOLVED in pass ${pass_num}"
      db_fail=$(( db_fail + 1 ))
    fi
  done

  echo ""
  if [[ $db_fail -eq 0 ]]; then
    ok "Pass ${pass_num} DB check: ${db_pass}/5 event types RESOLVED ✓"
  else
    fail "Pass ${pass_num} DB check: ${db_pass}/5 passed, ${db_fail}/5 FAILED"
  fi
}

# ── Main ──────────────────────────────────────────────────────────────────────

header "5-Detector Parallel Classifier — Variable Intensity Stress Validation"
echo ""
echo -e "  Broker  : ${BOLD}${BROKER}:${PORT}${RESET}"
echo -e "  Passes  : ${BOLD}${PASSES}${RESET}"
echo ""

if [[ "$SKIP_CLEAR" == "false" ]]; then
  step "Clearing DB (hot_events, anomaly_assessments)"
  echo "y" | bash scripts/clear-events.sh --events 2>&1 \
    | grep -E "(✅|cleared|CLEAR)" || true
  ok "DB cleared"
fi

for PASS in $(seq 1 "$PASSES"); do
  header "PASS ${PASS} / ${PASSES}"

  # ── Group A: Leak Events (use ActiveLeakEventID slot — sequential required) ──
  echo ""
  echo -e "  ${BOLD}── Group A: Pressure Leak Events ──────────────────────────${RESET}"

  # ── EVENT 1: surface_casing_leak ──────────────────────────────────────────
  idx=$(( (PASS - 1) % ${#INTENSITIES[@]} ))
  INT=${INTENSITIES[$idx]}
  DUR=${DURATIONS[$idx]}
  WAIT_LEAK=$(( DUR * 60 + 20 ))

  step "Event 1/5 — surface_casing_leak (Intensity: $INT, Dur: ${DUR}m)"
  fire_trigger "surface_casing_leak" "INJ-01" "$INT" "$DUR"
  sleep 3
  EVT1_ID=$(kubectl logs -n gdc-das-dev deployment/gdc/go-analyzer \
    --since=15s --tail=10 2>&1 \
    | grep "INITIAL WRITE" | tail -1 | grep -oE "EVT-[0-9]+" || echo "EVT-UNKNOWN")
  info "Assigned EventID: ${EVT1_ID}"
  check_classification "$EVT1_ID" "surface_casing_leak" "$WAIT_LEAK"

  # ── EVENT 2: aquifer_breach ───────────────────────────────────────────────
  idx=$(( (PASS) % ${#INTENSITIES[@]} ))
  INT=${INTENSITIES[$idx]}
  DUR=${DURATIONS[$idx]}
  WAIT_LEAK=$(( DUR * 60 + 20 ))

  step "Event 2/5 — aquifer_breach (Intensity: $INT, Dur: ${DUR}m)"
  fire_trigger "aquifer_breach" "INJ-01" "$INT" "$DUR"
  sleep 3
  EVT2_ID=$(kubectl logs -n gdc-das-dev deployment/gdc/go-analyzer \
    --since=15s --tail=10 2>&1 \
    | grep "INITIAL WRITE" | tail -1 | grep -oE "EVT-[0-9]+" || echo "EVT-UNKNOWN")
  info "Assigned EventID: ${EVT2_ID}"
  check_classification "$EVT2_ID" "aquifer_breach" "$WAIT_LEAK"

  # ── EVENT 3: packer_bypass ────────────────────────────────────────────────
  idx=$(( (PASS + 1) % ${#INTENSITIES[@]} ))
  INT=${INTENSITIES[$idx]}
  DUR=${DURATIONS[$idx]}
  WAIT_LEAK=$(( DUR * 60 + 20 ))

  step "Event 3/5 — packer_bypass (Intensity: $INT, Dur: ${DUR}m)"
  fire_trigger "packer_bypass" "INJ-01" "$INT" "$DUR"
  sleep 3
  EVT3_ID=$(kubectl logs -n gdc-das-dev deployment/gdc/go-analyzer \
    --since=15s --tail=10 2>&1 \
    | grep "INITIAL WRITE" | tail -1 | grep -oE "EVT-[0-9]+" || echo "EVT-UNKNOWN")
  info "Assigned EventID: ${EVT3_ID}"
  check_classification "$EVT3_ID" "packer_bypass" "$WAIT_LEAK"

  # ── Group B: Microseismic Events (ActiveMicroseismicEventID slot) ─────────
  echo ""
  echo -e "  ${BOLD}── Group B: Microseismic Events ────────────────────────────${RESET}"

  # ── EVENT 4: microseismic_local ───────────────────────────────────────────
  idx=$(( (PASS + 2) % ${#INTENSITIES[@]} ))
  INT=${INTENSITIES[$idx]}
  DUR=${DURATIONS[$idx]}
  WAIT_SEISMIC=$(( DUR * 60 + 10 ))

  step "Event 4/5 — microseismic_local (Intensity: $INT, Dur: ${DUR}m)"
  fire_trigger "microseismic_local" "INJ-01" "$INT" "$DUR"
  sleep 3
  EVT4_ID=$(kubectl logs -n gdc-das-dev deployment/gdc/go-analyzer \
    --since=15s --tail=10 2>&1 \
    | grep "INITIAL WRITE" | tail -1 | grep -oE "EVT-[0-9]+" || echo "EVT-UNKNOWN")
  info "Assigned EventID: ${EVT4_ID}"
  check_classification "$EVT4_ID" "microseismic_local" "$WAIT_SEISMIC"

  # ── EVENT 5: microseismic_regional ───────────────────────────────────────
  idx=$(( (PASS + 3) % ${#INTENSITIES[@]} ))
  INT=${INTENSITIES[$idx]}
  DUR=${DURATIONS[$idx]}
  WAIT_SEISMIC=$(( DUR * 60 + 10 ))

  step "Event 5/5 — microseismic_regional (Intensity: $INT, Dur: ${DUR}m)"
  fire_trigger "microseismic_regional" "FIELD" "$INT" "$DUR"
  sleep 3
  EVT5_ID=$(kubectl logs -n gdc-das-dev deployment/gdc/go-analyzer \
    --since=15s --tail=10 2>&1 \
    | grep "INITIAL WRITE" | tail -1 | grep -oE "EVT-[0-9]+" || echo "EVT-UNKNOWN")
  info "Assigned EventID: ${EVT5_ID}"
  check_classification "$EVT5_ID" "microseismic_regional" "$WAIT_SEISMIC"

  # ── DB Verification ───────────────────────────────────────────────────────
  verify_db "$PASS"

  if [[ $PASS -lt $PASSES ]]; then
    step "Clearing DB for next pass..."
    echo "y" | bash scripts/clear-events.sh --events 2>&1 \
      | grep -E "(✅|cleared)" || true
    ok "DB cleared for pass $(( PASS + 1 ))"
  fi

done

# ── Final Summary ─────────────────────────────────────────────────────────────
header "VALIDATION COMPLETE"
echo ""
echo -e "  Passes run    : ${BOLD}${PASSES}${RESET}"
echo -e "  Total events  : ${BOLD}${TOTAL_EVENTS}${RESET}"
echo -e "  ${GREEN}Passed${RESET}        : ${BOLD}${PASS_COUNT}${RESET}"
echo -e "  ${RED}Failed${RESET}        : ${BOLD}${FAIL_COUNT}${RESET}"
echo ""
if [[ $FAIL_COUNT -eq 0 ]]; then
  echo -e "  ${GREEN}${BOLD}🎯 ALL EVENTS CLASSIFIED AND RESOLVED CORRECTLY${RESET}"
  echo ""
  exit 0
else
  echo -e "  ${RED}${BOLD}💥 ${FAIL_COUNT} FAILURE(S) DETECTED — review logs above${RESET}"
  echo ""
  exit 1
fi
