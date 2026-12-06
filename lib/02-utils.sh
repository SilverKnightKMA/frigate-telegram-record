#!/bin/bash

# ==============================================================================
# UTILITIES MODULE
# Purpose: Helper functions for logging, DB access, data formatting, and monitoring.
# ==============================================================================

# System preparation
mkdir -p "$DATA_DIR"
mkdir -p "$TEMP_DIR"
mkdir -p "$KEEP_FAILED_DIR"

# [Ops] Heartbeat helpers
# Purpose: each daemon touches a per-mode heartbeat (healthcheck granularity) plus the legacy shared one.
touch_heartbeat() {
    touch "$DATA_DIR/.heartbeat" 2>/dev/null
    if [ -n "${MODE:-}" ]; then touch "$DATA_DIR/.heartbeat_${MODE}" 2>/dev/null; fi
}

# [Ops] Wait for a background child while keeping the heartbeat fresh
# Purpose: a single ffmpeg render or curl upload can run longer than the Docker HEALTHCHECK window.
# Usage: some_command & ; wait_with_heartbeat $! ; rc=$?
wait_with_heartbeat() {
    local pid="$1"
    local period=${HEARTBEAT_TOUCH_SEC:-15}
    while kill -0 "$pid" 2>/dev/null; do
        touch_heartbeat
        # sleep in background so SIGTERM can be trapped immediately
        sleep "$period" &
        wait $! 2>/dev/null
    done
    wait "$pid"
}

# [Ops] Purge kept files that are older than KEEP_FAILED_HOURS
cleanup_keep_dir() {
    [ -d "$KEEP_FAILED_DIR" ] || return 0
    if [ "${KEEP_FAILED_HOURS:-0}" -gt 0 ]; then
        find "$KEEP_FAILED_DIR" -type f -name '*.mp4' -mmin +$(( KEEP_FAILED_HOURS * 60 )) -delete 2>/dev/null
    fi
}

# [Ops] Boolean helper: true|yes|1|on (case-insensitive) → return 0
is_true() {
    local v="${1:-}"
    v=$(echo "$v" | tr '[:upper:]' '[:lower:]')
    case "$v" in true|yes|1|on) return 0 ;; *) return 1 ;; esac
}

# [Ops] Minimal HTML escaping for Telegram parse_mode=HTML captions
html_escape() {
    sed -e 's/&/\&/g' -e 's/</\</g' -e 's/>/\>/g' <<< "$1"
}

# [Ops] Backoff sleep used by retry loops (list like 5,15,30,60,120)
sleep_backoff() {
    local attempt=$1; shift
    local delays=("$@")
    local idx=$(( attempt - 1 ))
    if [ "$idx" -ge "${#delays[@]}" ]; then idx=$(( ${#delays[@]} - 1 )); fi
    if [ "$idx" -lt 0 ] || [ "${#delays[@]}" -eq 0 ]; then sleep 5; return; fi
    local d=${delays[$idx]}
    log_debug "Backoff: sleeping ${d}s"
    smart_wait "$d"
}

# [Ops] Enhanced Logging
# Purpose: Routes CRITICAL/ERROR messages to STDERR for container monitoring systems,
# while keeping standard INFO messages on STDOUT.
log() {
    local ts=$(date '+%Y-%m-%d %H:%M:%S')
    local msg="$1"
    
    if [[ "$msg" == *"CRITICAL"* ]] || [[ "$msg" == *"ERROR"* ]]; then
        echo "[$ts] [PID:$$] [ERROR] $msg" >&2
    else
        echo "[$ts] [PID:$$] [INFO] $msg"
    fi
}

log_debug() {
    if [ "${DEBUG}" == "true" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [PID:$$] [DEBUG] $1" >&2
    fi
}

# [Ops] Service Status Export
# Purpose: Writes current operational state to a JSON file for external monitoring agents.
# Consumers: Zabbix, Home Assistant, or Custom Dashboards.
update_service_status() {
    local state="$1" # RUNNING, SLEEPING, ERROR, STARTING
    local message="$2"
    local timestamp=$(date +%s)
    
    # Atomic write to avoid partial reads by external tools
    echo "{\"timestamp\": $timestamp, \"state\": \"$state\", \"message\": \"$message\", \"pid\": $$}" > "$DATA_DIR/status.json.tmp" && \
    mv "$DATA_DIR/status.json.tmp" "$DATA_DIR/status.json"
}

# [Ops] Signal Trap for Graceful Shutdown
# Purpose: Terminates background jobs and cleans resources to ensure safe container stop.
cleanup_on_exit() {
    log "Received termination signal. Stopping background tasks..."
    # [Ops] Status Update on Exit
    update_service_status "STOPPING" "Signal received. Shutting down."
    
    # Send SIGTERM to all active background jobs spawned by this shell
    jobs -p | xargs -r kill -SIGTERM
    wait
    rm -rf "${TEMP_DIR:?}"/*
    rm -f "$LOCK_FILE"
    log "Shutdown complete."
    exit 0
}
# [Ops] Log Rotation Logic
# Purpose: Checks the main log file size and rotates it if it exceeds the configured limit 
# to ensure the file remains manageable and easy to open.
rotate_log_file() {
    if [ -f "$LOG_FILE" ]; then
        local current_size=$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)
        if [ "$current_size" -gt "$MAX_LOG_SIZE_BYTES" ]; then
            log "Log file size ($current_size bytes) exceeds limit ($MAX_LOG_SIZE_BYTES). Rotating..."
            mv "$LOG_FILE" "${LOG_FILE}.old"
            touch "$LOG_FILE"
            log "Log rotation complete. Previous log saved to ${LOG_FILE}.old"
        fi
    fi
}

# [Ops] Disk Space & Writability Check Logic
# Purpose: Verifies available storage and write permissions in both Data and Temp Directories.
# Returns 0 if space is sufficient and writable, 1 if critical issues found.
check_disk_space() {
    # 1. Check Writability (Detect Read-Only Mounts)
    if ! touch "$DATA_DIR/.perm_check" 2>/dev/null; then
        log "CRITICAL: Data directory $DATA_DIR is READ-ONLY or not writable."
        return 1
    fi
    rm -f "$DATA_DIR/.perm_check"

    # 2. Check Data Storage Space (df -k output is in 1K blocks)
    local available_kb=$(df -k "$DATA_DIR" | tail -n 1 | awk '{print $4}')
    local limit_kb=$(( MIN_DISK_SPACE_MB * 1024 ))

    if [ "$available_kb" -lt "$limit_kb" ]; then
        local avail_mb=$(( available_kb / 1024 ))
        log "CRITICAL: Disk space on $DATA_DIR is low! Available: ${avail_mb}MB (Threshold: ${MIN_DISK_SPACE_MB}MB)."
        return 1
    fi

    # 3. Check Temp Directory Space (Critical for video processing in RAM/tmpfs)
    if [ -d "$TEMP_DIR" ]; then
        local temp_avail_kb=$(df -k "$TEMP_DIR" | tail -n 1 | awk '{print $4}')
        local temp_limit_kb=$(( ${MIN_TEMP_SPACE_MB:-500} * 1024 ))
        if [ "$temp_avail_kb" -lt "$temp_limit_kb" ]; then
            local temp_avail_mb=$(( temp_avail_kb / 1024 ))
            log "CRITICAL: Temp space on $TEMP_DIR is critically low! Available: ${temp_avail_mb}MB (Threshold: ${MIN_TEMP_SPACE_MB:-500}MB)."
            return 1
        fi
    fi

    return 0
}

# [Ops] Smart Wait / Sleep
# Purpose: Breaks a long sleep duration into small chunks (controlled by ENV) and updates
# the heartbeat file. This prevents Docker Healthcheck from timing out
# during long idle periods (e.g., waiting for next timelapse block).
smart_wait() {
    local seconds=$1
    local remaining=$seconds

    # Safety check for negative values
    if [ "$seconds" -le 0 ]; then return; fi

    # [CHANGE] Use ENV variable for chunk size instead of hardcoded 60s
    local chunk_size=${HEARTBEAT_INTERVAL_SEC:-60}

    while [ "$remaining" -gt 0 ]; do
        # Update heartbeat to signal liveness
        if [ -n "$DATA_DIR" ]; then touch "$DATA_DIR/.heartbeat"; fi

        local current_chunk=$chunk_size
        if [ "$remaining" -lt "$chunk_size" ]; then current_chunk=$remaining; fi

        # Sleep in background to allow signal trapping (SIGTERM)
        sleep "$current_chunk" &
        wait $!

        remaining=$((remaining - current_chunk))
    done
}

# Executes SQL with a timeout to prevent 'database is locked' errors
db_exec() {
    log_debug "DB_EXEC: $1"
    # [CHANGE] Replaced hardcoded '30000' with DB_TIMEOUT_MS env var
    sqlite3 -cmd ".timeout $DB_TIMEOUT_MS" "$DB_FILE" "$1"
}

# Returns a single numeric value from SQL, defaulting to 0 on failure
db_count() {
    log_debug "DB_COUNT: $1"
    # [CHANGE] Replaced hardcoded '30000' with DB_TIMEOUT_MS env var
    local result=$(sqlite3 -cmd ".timeout $DB_TIMEOUT_MS" "$DB_FILE" "$1" 2>/dev/null)
    if [[ ! "$result" =~ ^[0-9]+$ ]]; then
        log_debug "DB_COUNT result invalid: '$result', returning 0"
        echo "0"
    else
        log_debug "DB_COUNT result: $result"
        echo "$result"
    fi
}

# Extracts a numeric value (e.g. message_id) from a Telegram JSON response using jq.
# Prints an empty string when the key is missing or not a number.
get_json_value() {
    local json="$1"
    local key="$2"
    # Telegram nests ids under .result ({"ok":true,"result":{"message_id":42}}); other callers pass flat objects.
    echo "$json" | jq -r --arg k "$key" '
        (.result[$k] // .[$k] // ([.. | objects | select(has($k)) | .[$k]] | map(select(. != null)) | first)) as $v
        | if $v == null then empty else ($v | tostring) end' 2>/dev/null | head -n 1
}

# Extracts a string value from a Telegram JSON response (empty when missing)
get_json_string() {
    local json="$1"
    local path="$2"   # jq path, e.g. .description or .parameters.retry_after
    echo "$json" | jq -r "($path) // empty" 2>/dev/null | tr -d '\r\n' | head -c 400
}

# True (0) when the JSON response reports ok:true
json_is_ok() {
    echo "$1" | jq -e '.ok == true' >/dev/null 2>&1
}

# Uses ffprobe to get the exact duration of a video file in seconds
get_video_duration() {
    local filepath="$1"
    log_debug "Getting video duration for: $filepath"
    if command -v ffprobe &> /dev/null; then
        local duration=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$filepath" 2>/dev/null | cut -d. -f1)
        # Ensure we return a valid number
        if [[ "$duration" =~ ^[0-9]+$ ]]; then
            log_debug "Video duration: ${duration}s"
            echo "$duration"
        else
            log_debug "ffprobe returned invalid duration: '$duration'"
            echo "0"
        fi
    else
        log_debug "ffprobe not available"
        echo "0"
    fi
}

format_duration() {
    local total_seconds=$1
    local hours=$((total_seconds / 3600))
    local minutes=$(( (total_seconds % 3600) / 60 ))
    local seconds=$((total_seconds % 60))

    if [ "$hours" -gt 0 ]; then
        printf "%dh %02dm %02ds" "$hours" "$minutes" "$seconds"
    elif [ "$minutes" -gt 0 ]; then
        printf "%dm %02ds" "$minutes" "$seconds"
    else
        printf "%ds" "$seconds"
    fi
}

# Calculates a master timestamp aligned to the nearest time block based on timezone.
get_aligned_master_ts() {
    local duration_sec=$1
    local current_ts=$(date +%s)
    local tz_str=$(date +%z)
    local tz_sign=${tz_str:0:1}
    local tz_hour=${tz_str:1:2}
    local tz_min=${tz_str:3:2}
    local tz_offset_sec=$(( (tz_hour * 3600) + (tz_min * 60) ))
    
    if [ "$tz_sign" == "-" ]; then tz_offset_sec=$((tz_offset_sec * -1)); fi
    
    # [Debug] Log calculation inputs to verify timezone offsets
    log_debug "Aligning TS: Current=$current_ts, Offset=$tz_offset_sec, Duration=$duration_sec"

    local local_ts=$((current_ts + tz_offset_sec))
    local aligned_local_end=$(( local_ts - (local_ts % duration_sec) ))
    local master_end_ts=$(( aligned_local_end - tz_offset_sec ))
    
    # [Debug] Log final result
    log_debug "Aligned Master TS: $master_end_ts ($(date -d @$master_end_ts '+%H:%M:%S'))"

    echo "$master_end_ts"
}