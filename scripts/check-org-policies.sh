#!/bin/bash
# =============================================================================
# DAS Demo — Org Policy Pre-Flight Check
# =============================================================================
# Checks every GCP Organization Policy constraint known to affect
# gdc-das-ceraweek-demo deployment. Walks the full resource hierarchy
# (project → folders → org) for each constraint so inherited enforcement
# is caught — not just project-level policies.
#
# Compatible with Google Cloud SDK 556.0.0.
# Uses: gcloud resource-manager org-policies describe
#       gcloud org-policies describe  (v2 API, for managed constraints)
#
# Usage:  bash scripts/check-org-policies.sh [PROJECT_ID]
# Default project: ceraweek-03363036-project-3
#
# Prerequisites:
#   gcloud auth login && gcloud auth application-default login
#   Roles needed: resourcemanager.projects.getOrgPolicy (at project + org)
# =============================================================================

set -uo pipefail

PROJECT_ID="${1:-ceraweek-03363036-project-3}"

# Numeric project number — required by the v2 org-policies API.
# String project IDs like "my-project-123" are rejected; only numeric IDs work.
PROJECT_NUM=""

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
RESET='\033[0m'

# ── Counters ──────────────────────────────────────────────────────────────────
BLOCKED=0
CLEAR=0
UNKNOWN=0

# ── Banner ────────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}═══════════════════════════════════════════════════════════════════${RESET}"
echo -e "${BOLD}  GDC-DAS Org Policy Pre-Flight Check${RESET}"
echo -e "${BOLD}  Project: ${CYAN}${PROJECT_ID}${RESET}"
echo -e "${BOLD}═══════════════════════════════════════════════════════════════════${RESET}"
echo ""

# ── Resolve resource hierarchy ────────────────────────────────────────────────
# Walks project → folders → org so every level is checked for each constraint.
# Resolve numeric project number for v2 API (gcloud org-policies)
PROJECT_NUM=$(gcloud projects describe "$PROJECT_ID" \
    --format='value(projectNumber)' 2>/dev/null || true)
if [ -z "$PROJECT_NUM" ]; then
    echo -e "${YELLOW}  ⚠️  Could not resolve numeric project number — Group 3 (v2 API) checks will be skipped.${RESET}"
fi

echo -e "${DIM}  Resolving resource hierarchy for ${PROJECT_ID} (number: ${PROJECT_NUM:-unknown})...${RESET}"
ANCESTORS=()
FOLDER_IDS=()
ORG_ID=""

while IFS=',' read -r res_id res_type; do
    case "$res_type" in
        project)    ANCESTORS+=("project:${res_id}") ;;
        folder)     ANCESTORS+=("folder:${res_id}"); FOLDER_IDS+=("${res_id}") ;;
        organization) ORG_ID="$res_id"; ANCESTORS+=("organization:${res_id}") ;;
    esac
done < <(gcloud projects get-ancestors "$PROJECT_ID" \
    --format='csv[no-heading](id,type)' 2>/dev/null)

if [ -z "$ORG_ID" ]; then
    echo -e "${YELLOW}  ⚠️  Could not resolve org ancestor. Hierarchy check will be project-level only.${RESET}"
fi

echo -e "${DIM}  Hierarchy: $(IFS=' → '; echo "${ANCESTORS[*]}")${RESET}"
echo ""

# ── Core check function ───────────────────────────────────────────────────────
# Walks up the hierarchy from project; stops at the first level where the
# constraint is explicitly set. Reports enforcement state and source level.

check_constraint() {
    local constraint="$1"
    local reason="$2"
    local use_v2="${3:-false}"   # use gcloud org-policies (v2) for managed constraints

    echo -e "${BOLD}  ${constraint}${RESET}"
    echo -e "${DIM}  → ${reason}${RESET}"

    local found=false

    for ancestor in "${ANCESTORS[@]}"; do
        local level_type="${ancestor%%:*}"
        local level_id="${ancestor##*:}"
        local output exit_code

        if [ "$use_v2" = "true" ]; then
            # v2 API requires numeric IDs, not string project IDs.
            # --project=projects/NUMERIC  --folder=folders/ID  --organization=organizations/ID
            local resource_arg
            case "$level_type" in
                project)
                    if [ -z "$PROJECT_NUM" ]; then
                        echo -e "  ${YELLOW}⚠️   v2 API skipped (no numeric project number) — check manually${RESET}"
                        UNKNOWN=$((UNKNOWN + 1))
                        echo ""
                        return
                    fi
                    resource_arg="--project=projects/${PROJECT_NUM}"
                    ;;
                folder)       resource_arg="--folder=folders/${level_id}" ;;
                organization) resource_arg="--organization=organizations/${level_id}" ;;
            esac
            output=$(gcloud org-policies describe "$constraint" \
                $resource_arg 2>&1) && exit_code=0 || exit_code=$?
        else
            # v1 API: standard --project / --folder / --organization flags
            output=$(gcloud resource-manager org-policies describe "$constraint" \
                "--${level_type}=${level_id}" 2>&1) && exit_code=0 || exit_code=$?
        fi

        # Skip if policy is not explicitly set at this level
        # (non-zero exit or contains known "not set" phrases)
        if [ $exit_code -ne 0 ]; then
            if echo "$output" | grep -qi "no org policy\|not found\|does not have\|NOT_FOUND\|PERMISSION_DENIED"; then
                continue   # Not set at this level — try parent
            else
                # Unexpected failure (permissions, bad constraint name, etc.)
                echo -e "  ${YELLOW}⚠️   QUERY FAILED at ${level_type} ${level_id} — skipping level${RESET}"
                echo -e "${DIM}      $(echo "$output" | head -1)${RESET}"
                continue
            fi
        fi

        # Policy is set at this level — determine state
        found=true
        local level_label="${level_type} ${level_id}"

        # ── Restore Default policy ──────────────────────────────────────────
        # When describe returns ONLY constraint + etag with no policy body,
        # GCP has a "Restore Default" policy in effect at this level.
        # This means: use the constraint's built-in Google default behaviour,
        # which for every constraint we check is "not enforced / allow all".
        # This is NOT the same as "inherit from parent" — it is an explicit
        # project-level override that resets enforcement regardless of what
        # parent org/folders enforce.
        local has_policy_body
        has_policy_body=$(echo "$output" | \
            grep -cE "booleanPolicy:|listPolicy:|spec:|enforced:|allowedValues:|deniedValues:|allValues:" \
            2>/dev/null || true)
        if [ "${has_policy_body}" -eq 0 ] && echo "$output" | grep -q "etag:"; then
            echo -e "  ${GREEN}✅  RESTORE DEFAULT at ${level_label}${RESET}"
            echo -e "${DIM}      Explicit project-level reset: uses Google's built-in default (not enforced / allow all).${RESET}"
            echo -e "${DIM}      This overrides any org/folder-level enforcement above it.${RESET}"
            CLEAR=$((CLEAR + 1))
            break
        fi

        # ── v1 boolean policy ───────────────────────────────────────────────
        if echo "$output" | grep -q "enforced: true"; then
            echo -e "  ${RED}❌  ENFORCED at ${level_label} — blocks deployment${RESET}"
            if [ "$use_v2" = "true" ]; then
                echo -e "  ${YELLOW}    ⚡ Managed constraint — project-level override may require Org Admin.${RESET}"
                echo    "      Attempt project override:"
                echo    "      gcloud org-policies reset ${constraint} \\"
                echo    "          --project=projects/${PROJECT_ID}"
            else
                echo -e "  ${YELLOW}    Override at project level:${RESET}"
                echo    "      gcloud resource-manager org-policies disable-enforce \\"
                echo    "          ${constraint} --project=${PROJECT_ID}"
            fi
            BLOCKED=$((BLOCKED + 1))

        elif echo "$output" | grep -q "enforced: false"; then
            echo -e "  ${GREEN}✅  EXPLICITLY NOT ENFORCED at ${level_label} — OK${RESET}"
            CLEAR=$((CLEAR + 1))

        elif echo "$output" | grep -qi "booleanPolicy: {}"; then
            echo -e "  ${GREEN}✅  RESET TO DEFAULT at ${level_label} — OK${RESET}"
            CLEAR=$((CLEAR + 1))

        # ── v1/v2 list policy ───────────────────────────────────────────────
        elif echo "$output" | grep -qi "allValues: ALLOW\|allowAll: true"; then
            echo -e "  ${GREEN}✅  ALLOW ALL at ${level_label} — OK${RESET}"
            CLEAR=$((CLEAR + 1))

        elif echo "$output" | grep -qi "allValues: DENY\|denyAll: true"; then
            echo -e "  ${RED}❌  DENY ALL list policy at ${level_label} — blocks deployment${RESET}"
            echo -e "  ${YELLOW}    Override at project level:${RESET}"
            echo    "      gcloud resource-manager org-policies disable-enforce \\"
            echo    "          ${constraint} --project=${PROJECT_ID}"
            BLOCKED=$((BLOCKED + 1))

        elif echo "$output" | grep -q "deniedValues:"; then
            echo -e "  ${RED}❌  DENY LIST at ${level_label} — check if required values are denied${RESET}"
            echo -e "${DIM}$(echo "$output" | grep -A5 "deniedValues:" | sed 's/^/      /')${RESET}"
            BLOCKED=$((BLOCKED + 1))

        elif echo "$output" | grep -q "allowedValues:"; then
            echo -e "  ${YELLOW}⚠️   ALLOW LIST at ${level_label} — verify required values are included${RESET}"
            echo -e "${DIM}$(echo "$output" | grep -A10 "allowedValues:" | head -8 | sed 's/^/      /')${RESET}"
            UNKNOWN=$((UNKNOWN + 1))

        # ── v2 spec.rules format ────────────────────────────────────────────
        elif echo "$output" | grep -q "enforce: true"; then
            echo -e "  ${RED}❌  ENFORCED (v2) at ${level_label} — blocks deployment${RESET}"
            BLOCKED=$((BLOCKED + 1))

        elif echo "$output" | grep -q "enforce: false"; then
            echo -e "  ${GREEN}✅  NOT ENFORCED (v2) at ${level_label} — OK${RESET}"
            CLEAR=$((CLEAR + 1))

        else
            echo -e "  ${YELLOW}⚠️   SET at ${level_label} — inspect manually${RESET}"
            echo -e "${DIM}$(echo "$output" | grep -v '^$' | head -8 | sed 's/^/      /')${RESET}"
            UNKNOWN=$((UNKNOWN + 1))
        fi
        break  # Found policy at this level — do not check parents
    done

    if [ "$found" = false ]; then
        echo -e "  ${GREEN}✅  NOT SET in hierarchy — default behaviour applies (OK for this constraint)${RESET}"
        CLEAR=$((CLEAR + 1))
    fi
    echo ""
}

# =============================================================================
# GROUP 1 — Documented in terraform/README.md
# =============================================================================
echo -e "${BOLD}${CYAN}━━━ GROUP 1: Documented in terraform/README.md ━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
echo ""

check_constraint \
    "constraints/iam.disableServiceAccountKeyCreation" \
    "SA JSON keys required for GDC edge auth (no Workload Identity on bare metal)"

check_constraint \
    "constraints/compute.vmExternalIpAccess" \
    "Two external static IPs required: mqtt_relay_ip (MQTT WSS) and ui_ingress_ip (Nginx)"

check_constraint \
    "constraints/compute.restrictVpcPeering" \
    "Private Service Access (PSA) VPC peering required for Cloud SQL private IP"

check_constraint \
    "constraints/compute.requireShieldedVm" \
    "GKE Autopilot node provisioning (stack enables Secure Boot, but enforcement form may conflict)"

# =============================================================================
# GROUP 2 — Not documented; commonly enforced in sanctioned enterprise orgs
# =============================================================================
echo -e "${BOLD}${CYAN}━━━ GROUP 2: Common Enterprise Blockers (not in README) ━━━━━━━━━━━━━━${RESET}"
echo ""

check_constraint \
    "constraints/compute.restrictCloudNatUsage" \
    "GKE Autopilot private nodes route all egress (AR, Vertex AI, BQ) via Cloud NAT"

check_constraint \
    "constraints/compute.restrictLoadBalancerCreationForTypes" \
    "Needs Classic Regional External TCP/UDP LBs for MQTT relay and Nginx Ingress"

check_constraint \
    "constraints/gcp.resourceLocations" \
    "Stack requires us-central1 (GKE/SQL/Gemini) AND us-west1 (Vertex AI RAG corpus)"

check_constraint \
    "constraints/iam.allowedPolicyMemberDomains" \
    "Restricts which identity domains can receive IAM bindings"

check_constraint \
    "constraints/compute.restrictVpnPeerIPs" \
    "May affect outbound routing from private GKE nodes through Cloud NAT"

check_constraint \
    "constraints/compute.disableInternetGatewayAccess" \
    "Private GKE nodes need internet egress via Cloud NAT"

# =============================================================================
# GROUP 3 — Google-Managed Constraints (v2 API; may need Org Admin)
# =============================================================================
echo -e "${BOLD}${CYAN}━━━ GROUP 3: Google-Managed Constraints (v2 API) ━━━━━━━━━━━━━━━━━━━━${RESET}"
echo ""

check_constraint \
    "constraints/iam.managed.disableServiceAccountKeyCreation" \
    "Managed version of SA key constraint — enforced separately from Group 1 #1" \
    "true"

check_constraint \
    "constraints/compute.managed.restrictClusterCreationMode" \
    "May enforce Autopilot-only or Standard-only GKE cluster creation mode" \
    "true"

check_constraint \
    "constraints/gcp.managed.resourcelocations" \
    "Managed version of resource location restriction" \
    "true"

check_constraint \
    "constraints/compute.managed.allowedVmImages" \
    "May restrict OS images for GKE Autopilot nodes" \
    "true"

# =============================================================================
# BROAD SCAN — All policies on project + org
# =============================================================================
echo -e "${BOLD}${CYAN}━━━ BROAD SCAN: All policies set on this project ━━━━━━━━━━━━━━━━━━━━━${RESET}"
echo ""
echo -e "${DIM}  gcloud resource-manager org-policies list --project=${PROJECT_ID}${RESET}"
gcloud resource-manager org-policies list \
    --project="$PROJECT_ID" \
    --format="table[box](constraint, booleanPolicy.enforced, listPolicy.allValues, updateTime)" \
    2>&1 || echo -e "${YELLOW}  ⚠️  Project-level list failed — check permissions${RESET}"
echo ""

if [ -n "$ORG_ID" ]; then
    echo -e "${BOLD}${CYAN}━━━ BROAD SCAN: All policies set at organization ${ORG_ID} ━━━━━━━━━━━━━${RESET}"
    echo ""
    echo -e "${DIM}  gcloud resource-manager org-policies list --organization=${ORG_ID}${RESET}"
    echo -e "${YELLOW}  (These apply to ALL projects in this org unless overridden at project level)${RESET}"
    echo ""
    gcloud resource-manager org-policies list \
        --organization="$ORG_ID" \
        --format="table[box](constraint, booleanPolicy.enforced, listPolicy.allValues, updateTime)" \
        2>&1 || echo -e "${YELLOW}  ⚠️  Org-level list failed — may need resourcemanager.organizations.getIamPolicy${RESET}"
    echo ""
fi

# =============================================================================
# SUMMARY
# =============================================================================
TOTAL=$((BLOCKED + CLEAR + UNKNOWN))

echo -e "${BOLD}═══════════════════════════════════════════════════════════════════${RESET}"
echo -e "${BOLD}  Summary — ${PROJECT_ID}${RESET}"
echo -e "${BOLD}═══════════════════════════════════════════════════════════════════${RESET}"
echo -e "  ${RED}❌  Enforced / must clear:     ${BLOCKED}${RESET}"
echo -e "  ${GREEN}✅  Clear / OK:                ${CLEAR}${RESET}"
echo -e "  ${YELLOW}⚠️   Unknown / manual check:   ${UNKNOWN}${RESET}"
echo -e "${DIM}      Total constraints checked: ${TOTAL}${RESET}"
echo ""

if [ "$BLOCKED" -gt 0 ]; then
    echo -e "${RED}${BOLD}  ✗ ACTION REQUIRED: ${BLOCKED} constraint(s) block deployment.${RESET}"
    echo -e "${RED}    Clear all ❌ ENFORCED constraints before running terraform apply.${RESET}"
    echo -e "${YELLOW}    Group 3 managed constraints may require Org Admin escalation.${RESET}"
elif [ "$UNKNOWN" -gt 0 ]; then
    echo -e "${YELLOW}${BOLD}  ⚠️  DO NOT ASSUME SAFE: ${UNKNOWN} constraint(s) have ambiguous state.${RESET}"
    echo -e "${YELLOW}    Inspect every ⚠️ entry above and resolve manually before terraform apply.${RESET}"
    echo -e "${YELLOW}    An unknown state may indicate enforcement — treat as blocked until confirmed.${RESET}"
else
    echo -e "${GREEN}${BOLD}  ✓ All constraints clear. Safe to proceed with terraform apply.${RESET}"
fi
echo -e "${BOLD}═══════════════════════════════════════════════════════════════════${RESET}"
echo ""
