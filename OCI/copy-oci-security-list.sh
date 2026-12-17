#!/usr/bin/env bash
#
# copy-oci-security-list.sh - Copy an OCI Security List to a target VCN
#
# Author: Ronaldo Takara
# Version: 1.0.1
#
# What it does:
#   Fetches a source Security List, extracts its ingress and egress
#   rules, shows a consolidated summary, and creates a new Security
#   List with the same rules in the target compartment/VCN. This
#   replaces the manual flow of downloading the list, splitting the
#   rules with jq into intermediate files, and creating the new list
#   by hand - typical when replicating network rules to a DR region
#   or a new environment.
#
# Safety design:
#   - Dry-run by default. Nothing is created without --apply.
#   - One summary and one confirmation before creation.
#   - Warns about rules open to 0.0.0.0/0 on sensitive ports.
#   - Detects an existing Security List with the same name in the
#     target VCN and refuses to duplicate it.
#   - Creation is never auto-retried.
#   - Logs never contain OCIDs, IP addresses, or raw API output.
#
# Usage:
#   ./copy-oci-security-list.sh \
#       --source-sl-id OCID \
#       --target-compartment-id OCID \
#       --target-vcn-id OCID \
#       --name NEW_SL_NAME \
#       [--profile NAME] [--source-region REGION] [--target-region REGION] \
#       [--apply]
#
# OCIDs can also come from the environment: SOURCE_SL_ID,
# TARGET_COMPARTMENT_ID, TARGET_VCN_ID. They are used locally only
# and are never printed or logged.

set -uo pipefail

PROFILE="${OCI_PROFILE:-DEFAULT}"
SOURCE_SL_ID="${SOURCE_SL_ID:-}"
TARGET_COMPARTMENT_ID="${TARGET_COMPARTMENT_ID:-}"
TARGET_VCN_ID="${TARGET_VCN_ID:-}"
SL_NAME=""
SOURCE_REGION=""
TARGET_REGION=""
APPLY=0
LOG_FILE="copy-oci-security-list_$(date '+%Y%m%d-%H%M%S').log"
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT

export PYTHONWARNINGS="ignore:CryptographyDeprecationWarning"

# On Windows, jq.exe emits CRLF line endings. A trailing carriage return
# glued to an OCID makes the OCI API reject it as an invalid ID, so all
# jq output is normalized to Unix line endings here.
jq() {
    command jq "$@" | tr -d '\r'
}


usage() {
    sed -n '3,41p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --apply) APPLY=1; shift ;;
        --profile) PROFILE="$2"; shift 2 ;;
        --source-sl-id) SOURCE_SL_ID="$2"; shift 2 ;;
        --target-compartment-id) TARGET_COMPARTMENT_ID="$2"; shift 2 ;;
        --target-vcn-id) TARGET_VCN_ID="$2"; shift 2 ;;
        --name) SL_NAME="$2"; shift 2 ;;
        --source-region) SOURCE_REGION="$2"; shift 2 ;;
        --target-region) TARGET_REGION="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

redact() {
    sed -E 's/ocid1\.[A-Za-z0-9._-]+/[redacted]/g; s/([0-9]{1,3}\.){3}[0-9]{1,3}(\/[0-9]{1,2})?/[ip]/g'
}

log_info() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log_error() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $1" | tee -a "$LOG_FILE" >&2
}

# Retries are safe for reads only.
oci_read() {
    local output_file="$1"; shift
    local attempt
    for attempt in 1 2 3; do
        if "$@" > "$output_file" 2> "$TEMP_DIR/oci_error.log"; then
            return 0
        fi
        log_info "Read attempt $attempt failed: $(redact < "$TEMP_DIR/oci_error.log" | head -c 300)"
        sleep 5
    done
    return 1
}

region_args() {
    local region="$1"
    if [ -n "$region" ]; then
        printf '%s\n' "--region" "$region"
    fi
}

command -v oci > /dev/null 2>&1 || { log_error "OCI CLI not installed."; exit 1; }
command -v jq > /dev/null 2>&1 || { log_error "jq not installed."; exit 1; }

missing=0
[ -z "$SOURCE_SL_ID" ] && { log_error "Missing --source-sl-id (or SOURCE_SL_ID)."; missing=1; }
[ -z "$TARGET_COMPARTMENT_ID" ] && { log_error "Missing --target-compartment-id (or TARGET_COMPARTMENT_ID)."; missing=1; }
[ -z "$TARGET_VCN_ID" ] && { log_error "Missing --target-vcn-id (or TARGET_VCN_ID)."; missing=1; }
[ -z "$SL_NAME" ] && { log_error "Missing --name for the new Security List."; missing=1; }
[ "$missing" -eq 1 ] && exit 2

log_info "OCI Security List copy tool v1.0.1 (mode: $([ "$APPLY" -eq 1 ] && echo APPLY || echo DRY-RUN))"

# --- Fetch source and extract rules (the old manual step) ----------------

SOURCE_FILE="$TEMP_DIR/source_sl.json"
mapfile -t SOURCE_REGION_ARGS < <(region_args "$SOURCE_REGION")
if ! oci_read "$SOURCE_FILE" oci network security-list get \
        --profile "$PROFILE" "${SOURCE_REGION_ARGS[@]}" \
        --security-list-id "$SOURCE_SL_ID" --output json; then
    log_error "Could not fetch the source Security List. Check the ID, profile, and region."
    exit 1
fi

SOURCE_NAME="$(jq -r '.data["display-name"] // "unknown"' "$SOURCE_FILE")"

INGRESS_FILE="$TEMP_DIR/ingress-rules.json"
EGRESS_FILE="$TEMP_DIR/egress-rules.json"
# Strip null fields so the create call receives clean rule objects.
jq '[.data."ingress-security-rules"[] | walk(if type == "object" then with_entries(select(.value != null)) else . end)]' \
    "$SOURCE_FILE" > "$INGRESS_FILE"
jq '[.data."egress-security-rules"[] | walk(if type == "object" then with_entries(select(.value != null)) else . end)]' \
    "$SOURCE_FILE" > "$EGRESS_FILE"

INGRESS_COUNT="$(jq 'length' "$INGRESS_FILE")"
EGRESS_COUNT="$(jq 'length' "$EGRESS_FILE")"

# --- Summary (counts and ports only; no IPs, no OCIDs) --------------------

log_info "Source Security List: $SOURCE_NAME"
log_info "New Security List name: $SL_NAME"
log_info "Ingress rules: $INGRESS_COUNT | Egress rules: $EGRESS_COUNT"

summarize_rules() {
    local label="$1" file="$2"
    jq -r '
        group_by(.protocol)[] |
        "  '"$label"' protocol \(.[0].protocol): \(length) rule(s)"
    ' "$file" 2>/dev/null | tee -a "$LOG_FILE"
    jq -r '
        .[] |
        select(.["tcp-options"] != null) |
        .["tcp-options"]["destination-port-range"] |
        select(. != null) |
        if .min == .max then "  '"$label"' TCP port \(.min)"
        else "  '"$label"' TCP ports \(.min)-\(.max)" end
    ' "$file" 2>/dev/null | sort -u | tee -a "$LOG_FILE"
}

summarize_rules "ingress" "$INGRESS_FILE"
summarize_rules "egress" "$EGRESS_FILE"

# Warn about world-open ingress on sensitive ports.
OPEN_SENSITIVE="$(jq '
    [.[] |
     select(.source == "0.0.0.0/0") |
     select(.["tcp-options"]["destination-port-range"] != null) |
     .["tcp-options"]["destination-port-range"] |
     select(.min <= 22 and .max >= 22 or .min <= 3389 and .max >= 3389)
    ] | length' "$INGRESS_FILE")"
if [ "$OPEN_SENSITIVE" -gt 0 ]; then
    log_info "WARNING: $OPEN_SENSITIVE ingress rule(s) open SSH/RDP to 0.0.0.0/0."
    log_info "The copy preserves them exactly; review whether the target should."
fi

# --- Duplicate check in the target VCN ------------------------------------

mapfile -t TARGET_REGION_ARGS < <(region_args "$TARGET_REGION")
EXISTING_FILE="$TEMP_DIR/existing_sl.json"
if oci_read "$EXISTING_FILE" oci network security-list list \
        --profile "$PROFILE" "${TARGET_REGION_ARGS[@]}" \
        --compartment-id "$TARGET_COMPARTMENT_ID" \
        --vcn-id "$TARGET_VCN_ID" --all; then
    if jq -e --arg name "$SL_NAME" \
            '[.data[] | select(.["display-name"] == $name)] | length > 0' \
            "$EXISTING_FILE" > /dev/null; then
        log_error "A Security List named $SL_NAME already exists in the target VCN. Aborting."
        exit 1
    fi
else
    log_error "Could not list Security Lists in the target VCN. Aborting for safety."
    exit 1
fi

# --- Create (once, after confirmation) -------------------------------------

if [ "$APPLY" -eq 0 ]; then
    log_info "[dry-run] Would create Security List '$SL_NAME' with $INGRESS_COUNT ingress and $EGRESS_COUNT egress rule(s)."
    log_info "DRY-RUN: nothing was created. Re-run with --apply to execute."
    log_info "Done. Log saved to $LOG_FILE"
    exit 0
fi

echo "Create Security List '$SL_NAME' with the rules summarized above? (y/n)" >&2
read -r confirm
if [ "$confirm" != "y" ] && [ "$confirm" != "s" ]; then
    log_info "Creation cancelled by operator."
    exit 0
fi

CREATE_OUT="$TEMP_DIR/create_output.json"
if oci network security-list create \
        --profile "$PROFILE" "${TARGET_REGION_ARGS[@]}" \
        --compartment-id "$TARGET_COMPARTMENT_ID" \
        --vcn-id "$TARGET_VCN_ID" \
        --display-name "$SL_NAME" \
        --egress-security-rules "file://$EGRESS_FILE" \
        --ingress-security-rules "file://$INGRESS_FILE" \
        > "$CREATE_OUT" 2> "$TEMP_DIR/oci_error.log"; then
    log_info "Security List created: $SL_NAME ($INGRESS_COUNT ingress, $EGRESS_COUNT egress)"
else
    log_error "Create failed: $(redact < "$TEMP_DIR/oci_error.log" | head -c 500)"
    exit 1
fi

log_info "Done. Log saved to $LOG_FILE"
