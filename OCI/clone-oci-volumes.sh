#!/usr/bin/env bash
#
# clone-oci-volumes.sh - Clone boot and block volumes of an OCI instance
#
# Authors: Rodrigo Viegas and Ronaldo Takara
# Version: 3.1.1
#
# What it does:
#   Discovers compartments dynamically across the tenancy tree, lets the
#   operator pick a compartment and one or more instances (for example
#   "1", "1,3,5", "1-4", or "all"), finds the boot volume (with
#   attachment fallback) and attached block volumes of each, shows one
#   consolidated plan, and clones everything after a single confirmation.
#
# Safety design:
#   - Dry-run by default. Nothing is created without --apply.
#   - Retries only on read operations. Clone creation is never retried
#     automatically, so a timeout cannot silently duplicate a clone.
#   - Selection input is validated against the list size.
#   - Logs never contain OCIDs or raw API output. Errors are redacted.
#   - Existing clone names are detected before creation.
#   - Summary shows volume sizes and warns when the instance is running.
#
# Usage:
#   ./clone-oci-volumes.sh [--apply] [--profile NAME]
#                          [--prefix PREFIX] [--tenancy-ocid OCID]
#
# Tenancy OCID resolution order: --tenancy-ocid, $TENANCY_OCID,
# then the "tenancy" entry of the selected profile in ~/.oci/config.
# The OCID is used locally only and is never printed or logged.

set -uo pipefail

PROFILE="${OCI_PROFILE:-DEFAULT}"
CLONE_PREFIX="CLONE"
TENANCY_OCID="${TENANCY_OCID:-}"
APPLY=0
LOG_FILE="clone-oci-volumes_$(date '+%Y%m%d-%H%M%S').log"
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
    sed -n '3,33p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --apply) APPLY=1; shift ;;
        --profile) PROFILE="$2"; shift 2 ;;
        --prefix) CLONE_PREFIX="$2"; shift 2 ;;
        --tenancy-ocid) TENANCY_OCID="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# --- Logging (never writes OCIDs or raw API output) ---------------------

redact() {
    sed -E 's/ocid1\.[A-Za-z0-9._-]+/[redacted]/g'
}

log_info() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

log_error() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $1" | tee -a "$LOG_FILE" >&2
}

# --- OCI helpers ---------------------------------------------------------

# Retries are safe for reads only. Creation calls must not use this.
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

# Creation runs exactly once. A failure is reported, never auto-retried,
# so a slow API cannot produce duplicate clones.
oci_create() {
    local output_file="$1"; shift
    if "$@" > "$output_file" 2> "$TEMP_DIR/oci_error.log"; then
        return 0
    fi
    log_error "Create failed: $(redact < "$TEMP_DIR/oci_error.log" | head -c 500)"
    return 1
}

resolve_tenancy_ocid() {
    if [ -n "$TENANCY_OCID" ]; then
        return 0
    fi
    local config="$HOME/.oci/config"
    if [ -f "$config" ]; then
        TENANCY_OCID="$(awk -v profile="[$PROFILE]" '
            $0 == profile { in_profile = 1; next }
            /^\[/ { in_profile = 0 }
            in_profile && /^tenancy[[:space:]]*=/ {
                sub(/^tenancy[[:space:]]*=[[:space:]]*/, "")
                print
                exit
            }' "$config")"
    fi
    [ -n "$TENANCY_OCID" ]
}

valid_clone_name() {
    local name="$1"
    case "$name" in
        *[!A-Za-z0-9_-]*|"") return 1 ;;
    esac
    [ "${#name}" -le 50 ]
}

# Reads a 1-based selection and validates it against the list size.
# Echoes the validated number, or returns 1. "v" echoes "v".
read_selection() {
    local count="$1" prompt="$2" input
    echo "$prompt" >&2
    read -r input
    if [ "$input" = "v" ]; then
        echo "v"
        return 0
    fi
    case "$input" in
        *[!0-9]*|"") return 1 ;;
    esac
    if [ "$input" -lt 1 ] || [ "$input" -gt "$count" ]; then
        return 1
    fi
    echo "$input"
}

truncate_name() {
    printf '%s' "$1" | cut -c1-50
}

# --- Discovery -----------------------------------------------------------

COMPARTMENT_OCID=""
COMPARTMENT_NAME=""
INSTANCES_FILE=""
SELECTED_INDICES=()

# Consolidated clone plan: parallel arrays, one entry per volume.
PLAN_KIND=()        # boot | block
PLAN_INSTANCE=()    # instance display name
PLAN_STATE=()       # instance lifecycle state
PLAN_SOURCE=()      # source volume OCID (never printed or logged)
PLAN_NAME=()        # clone display name

select_compartment() {
    local file="$TEMP_DIR/compartments.json"
    log_info "Listing compartments across the tenancy tree..."
    if ! oci_read "$file" oci iam compartment list \
            --compartment-id "$TENANCY_OCID" --profile "$PROFILE" \
            --compartment-id-in-subtree true --all; then
        log_error "Could not list compartments. Check OCI credentials and connectivity."
        exit 1
    fi

    # The root compartment is not returned by the list call, so it is
    # offered explicitly as the first option.
    local names=("(root compartment)")
    local ids=("$TENANCY_OCID")
    local name id
    while IFS=$'\t' read -r name id; do
        names+=("$name")
        ids+=("$id")
    done < <(jq -r '.data[] | select(."lifecycle-state" == "ACTIVE") | [.name, .id] | @tsv' "$file")

    while true; do
        log_info "Available compartments:"
        local i
        for i in "${!names[@]}"; do
            printf '%2d - %s\n' "$((i + 1))" "${names[$i]}" | tee -a "$LOG_FILE"
        done
        local selection
        if selection="$(read_selection "${#names[@]}" "Enter the compartment number:")" \
                && [ "$selection" != "v" ]; then
            COMPARTMENT_OCID="${ids[$((selection - 1))]}"
            COMPARTMENT_NAME="${names[$((selection - 1))]}"
            log_info "Selected compartment: $COMPARTMENT_NAME"
            return 0
        fi
        log_error "Invalid number. Try again."
    done
}

# Parses a multi-selection such as "1", "1,3,5", "1-4", "1,3-5" or
# "all". Fills SELECTED_INDICES with validated, deduplicated 1-based
# indices. Returns 1 on invalid input, 2 when the operator goes back.
parse_multi_selection() {
    local input="$1" count="$2"
    SELECTED_INDICES=()
    input="$(printf '%s' "$input" | tr -d '[:space:]')"
    if [ "$input" = "v" ]; then
        return 2
    fi
    if [ "$input" = "all" ] || [ "$input" = "todas" ]; then
        local i
        for ((i = 1; i <= count; i++)); do
            SELECTED_INDICES+=("$i")
        done
        return 0
    fi
    [ -n "$input" ] || return 1

    local parts part start end n
    IFS=',' read -ra parts <<< "$input"
    for part in "${parts[@]}"; do
        if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            start="${BASH_REMATCH[1]}"
            end="${BASH_REMATCH[2]}"
            if [ "$start" -lt 1 ] || [ "$end" -gt "$count" ] || [ "$start" -gt "$end" ]; then
                return 1
            fi
            for ((n = start; n <= end; n++)); do
                SELECTED_INDICES+=("$n")
            done
        elif [[ "$part" =~ ^[0-9]+$ ]]; then
            if [ "$part" -lt 1 ] || [ "$part" -gt "$count" ]; then
                return 1
            fi
            SELECTED_INDICES+=("$part")
        else
            return 1
        fi
    done

    # Deduplicate while preserving order.
    local deduped=() seen=" " idx
    for idx in "${SELECTED_INDICES[@]}"; do
        case "$seen" in
            *" $idx "*) ;;
            *) deduped+=("$idx"); seen="$seen$idx " ;;
        esac
    done
    SELECTED_INDICES=("${deduped[@]}")
    [ "${#SELECTED_INDICES[@]}" -gt 0 ]
}

select_instances() {
    INSTANCES_FILE="$TEMP_DIR/instances.json"
    log_info "Listing instances in compartment $COMPARTMENT_NAME..."
    if ! oci_read "$INSTANCES_FILE" oci compute instance list \
            --profile "$PROFILE" --compartment-id "$COMPARTMENT_OCID" --all; then
        log_error "Could not list instances. Check credentials and permissions."
        exit 1
    fi

    local count
    count="$(jq '.data | length' "$INSTANCES_FILE")"
    if [ "$count" -eq 0 ]; then
        log_error "No instances found in compartment $COMPARTMENT_NAME."
        return 1
    fi

    while true; do
        log_info "Available instances:"
        jq -r '.data[] | "\(.["display-name"]) [\(.["lifecycle-state"])]"' "$INSTANCES_FILE" \
            | nl -w2 -s" - " | tee -a "$LOG_FILE"
        echo "Select instances: one number (1), several (1,3,5), a range (1-4)," >&2
        echo "'all' for every instance, or 'v' to go back:" >&2
        local input
        read -r input
        parse_multi_selection "$input" "$count"
        local rc=$?
        if [ "$rc" -eq 2 ]; then
            return 1
        fi
        if [ "$rc" -eq 0 ]; then
            log_info "Selected ${#SELECTED_INDICES[@]} instance(s)."
            return 0
        fi
        log_error "Invalid selection. Examples: 1 | 1,3,5 | 1-4 | all"
    done
}

FOUND_BOOT_OCID=""
FOUND_BLOCK_OCIDS=()

find_boot_volume() {
    local instance_ocid="$1" instance_name="$2"
    FOUND_BOOT_OCID=""
    local file="$TEMP_DIR/instance.json"
    if ! oci_read "$file" oci compute instance get \
            --profile "$PROFILE" --instance-id "$instance_ocid"; then
        log_error "[$instance_name] Could not get instance details."
        return 1
    fi

    FOUND_BOOT_OCID="$(jq -r '.data["boot-volume-id"] // empty' "$file")"
    if [ -n "$FOUND_BOOT_OCID" ]; then
        return 0
    fi

    # Fallback: look at boot volume attachments.
    local ad attach_file="$TEMP_DIR/boot_attachments.json"
    ad="$(jq -r '.data["availability-domain"] // empty' "$file")"
    if [ -n "$ad" ] && oci_read "$attach_file" oci compute boot-volume-attachment list \
            --profile "$PROFILE" --compartment-id "$COMPARTMENT_OCID" \
            --instance-id "$instance_ocid" --availability-domain "$ad" --all; then
        FOUND_BOOT_OCID="$(jq -r \
            '[.data[] | select(.["lifecycle-state"] == "ATTACHED")][0]["boot-volume-id"] // empty' \
            "$attach_file")"
    fi

    if [ -n "$FOUND_BOOT_OCID" ]; then
        return 0
    fi
    log_info "[$instance_name] No attached boot volume found."
    return 1
}

find_block_volumes() {
    local instance_ocid="$1" instance_name="$2"
    FOUND_BLOCK_OCIDS=()
    local file="$TEMP_DIR/volume_attachments.json"
    if ! oci_read "$file" oci compute volume-attachment list \
            --profile "$PROFILE" --compartment-id "$COMPARTMENT_OCID" \
            --instance-id "$instance_ocid" --all; then
        log_error "[$instance_name] Could not list volume attachments. Continuing without block volumes."
        return 1
    fi
    local id
    while IFS= read -r id; do
        [ -n "$id" ] && FOUND_BLOCK_OCIDS+=("$id")
    done < <(jq -r '.data[] | select(.["lifecycle-state"] == "ATTACHED") | .["volume-id"]' "$file")
}

volume_size_gb() {
    local kind="$1" ocid="$2" file="$TEMP_DIR/volume_get.json"
    if [ "$kind" = "boot" ]; then
        oci_read "$file" oci bv boot-volume get \
            --profile "$PROFILE" --boot-volume-id "$ocid" || { echo "?"; return; }
    else
        oci_read "$file" oci bv volume get \
            --profile "$PROFILE" --volume-id "$ocid" || { echo "?"; return; }
    fi
    jq -r '.data["size-in-gbs"] // "?"' "$file"
}

clone_name_exists() {
    local kind="$1" name="$2" file="$TEMP_DIR/existing_volumes.json"
    if [ "$kind" = "boot" ]; then
        oci_read "$file" oci bv boot-volume list \
            --profile "$PROFILE" --compartment-id "$COMPARTMENT_OCID" --all || return 1
    else
        oci_read "$file" oci bv volume list \
            --profile "$PROFILE" --compartment-id "$COMPARTMENT_OCID" --all || return 1
    fi
    jq -e --arg name "$name" \
        '[.data[] | select(.["display-name"] == $name)] | length > 0' \
        "$file" > /dev/null
}

# --- Consolidated clone plan ----------------------------------------------

build_plan() {
    PLAN_KIND=(); PLAN_INSTANCE=(); PLAN_STATE=(); PLAN_SOURCE=(); PLAN_NAME=()
    local stamp suffix
    stamp="$(date '+%Y%m%d-%H%M%S')"
    suffix="${CLONE_PREFIX}_${stamp}"

    local idx instance_ocid instance_name instance_state i
    for idx in "${SELECTED_INDICES[@]}"; do
        instance_ocid="$(jq -r ".data[$((idx - 1))].id" "$INSTANCES_FILE")"
        instance_name="$(jq -r ".data[$((idx - 1))][\"display-name\"]" "$INSTANCES_FILE")"
        instance_state="$(jq -r ".data[$((idx - 1))][\"lifecycle-state\"]" "$INSTANCES_FILE")"

        find_boot_volume "$instance_ocid" "$instance_name" || true
        find_block_volumes "$instance_ocid" "$instance_name" || true

        if [ -z "$FOUND_BOOT_OCID" ] && [ "${#FOUND_BLOCK_OCIDS[@]}" -eq 0 ]; then
            log_error "[$instance_name] Nothing to clone. Skipping this instance."
            continue
        fi

        if [ -n "$FOUND_BOOT_OCID" ]; then
            PLAN_KIND+=("boot")
            PLAN_INSTANCE+=("$instance_name")
            PLAN_STATE+=("$instance_state")
            PLAN_SOURCE+=("$FOUND_BOOT_OCID")
            PLAN_NAME+=("$(truncate_name "BOOT_${instance_name}_${suffix}")")
        fi
        for i in "${!FOUND_BLOCK_OCIDS[@]}"; do
            PLAN_KIND+=("block")
            PLAN_INSTANCE+=("$instance_name")
            PLAN_STATE+=("$instance_state")
            PLAN_SOURCE+=("${FOUND_BLOCK_OCIDS[$i]}")
            PLAN_NAME+=("$(truncate_name "BLOCK_${instance_name}_${suffix}_$((i + 1))")")
        done
        log_info "[$instance_name] boot: $([ -n "$FOUND_BOOT_OCID" ] && echo yes || echo no), block volumes: ${#FOUND_BLOCK_OCIDS[@]}"
    done
}

show_summary() {
    log_info "Consolidated clone plan in compartment $COMPARTMENT_NAME:"
    local total=0 size i current_instance=""
    for i in "${!PLAN_NAME[@]}"; do
        if [ "${PLAN_INSTANCE[$i]}" != "$current_instance" ]; then
            current_instance="${PLAN_INSTANCE[$i]}"
            log_info "  Instance $current_instance [${PLAN_STATE[$i]}]"
            if [ "${PLAN_STATE[$i]}" = "RUNNING" ]; then
                log_info "    WARNING: instance is RUNNING. Clones are crash-consistent;"
                log_info "    for application consistency, quiesce writes or stop it first."
            fi
        fi
        size="$(volume_size_gb "${PLAN_KIND[$i]}" "${PLAN_SOURCE[$i]}")"
        log_info "    ${PLAN_KIND[$i]} -> ${PLAN_NAME[$i]} (${size} GB)"
        [ "$size" != "?" ] && total=$((total + size))
    done
    log_info "  Total: ${#PLAN_NAME[@]} clone(s), ${total} GB (storage cost applies while clones exist)"
    if [ "$APPLY" -eq 0 ]; then
        log_info "  DRY-RUN: nothing will be created. Re-run with --apply to execute."
    fi
}

execute_plan() {
    local out="$TEMP_DIR/create_output.json" i name kind
    for i in "${!PLAN_NAME[@]}"; do
        name="${PLAN_NAME[$i]}"
        kind="${PLAN_KIND[$i]}"
        if clone_name_exists "$kind" "$name"; then
            log_error "A $kind volume named $name already exists. Skipping."
            continue
        fi
        if [ "$APPLY" -eq 0 ]; then
            log_info "[dry-run] Would create $kind clone: $name"
            continue
        fi
        log_info "Creating $kind clone: $name"
        if [ "$kind" = "boot" ]; then
            if oci_create "$out" oci bv boot-volume create \
                    --profile "$PROFILE" \
                    --compartment-id "$COMPARTMENT_OCID" \
                    --source-boot-volume-id "${PLAN_SOURCE[$i]}" \
                    --display-name "$name" \
                    --wait-for-state AVAILABLE; then
                log_info "Boot volume clone created: $name"
            fi
        else
            if oci_create "$out" oci bv volume create \
                    --profile "$PROFILE" \
                    --compartment-id "$COMPARTMENT_OCID" \
                    --source-volume-id "${PLAN_SOURCE[$i]}" \
                    --display-name "$name" \
                    --wait-for-state AVAILABLE; then
                log_info "Block volume clone created: $name"
            fi
        fi
    done
}

# --- Main ----------------------------------------------------------------

command -v oci > /dev/null 2>&1 || { log_error "OCI CLI not installed."; exit 1; }
command -v jq > /dev/null 2>&1 || { log_error "jq not installed."; exit 1; }

if ! valid_clone_name "$CLONE_PREFIX"; then
    log_error "Invalid clone prefix: use letters, numbers, '-' or '_' (max 50 chars)."
    exit 2
fi

if ! resolve_tenancy_ocid; then
    log_error "Tenancy OCID not found. Pass --tenancy-ocid, set TENANCY_OCID,"
    log_error "or configure the tenancy entry in ~/.oci/config."
    exit 1
fi

log_info "OCI volume cloning tool v3.1.1 (mode: $([ "$APPLY" -eq 1 ] && echo APPLY || echo DRY-RUN))"

while true; do
    select_compartment
    if select_instances; then
        build_plan
        if [ "${#PLAN_NAME[@]}" -eq 0 ]; then
            log_error "Nothing to clone for the selected instance(s)."
        else
            show_summary
            if [ "$APPLY" -eq 1 ]; then
                echo "Create all ${#PLAN_NAME[@]} clone(s) listed above? (y/n)" >&2
                read -r confirm
                if [ "$confirm" = "y" ] || [ "$confirm" = "s" ]; then
                    execute_plan
                else
                    log_info "Clone creation cancelled by operator."
                fi
            else
                execute_plan
            fi
        fi
    fi
    echo "Choose another compartment? (y/n)" >&2
    read -r again
    [ "$again" = "y" ] || [ "$again" = "s" ] || break
done

log_info "Done. Log saved to $LOG_FILE"
