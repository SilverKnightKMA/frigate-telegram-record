#!/bin/bash

# ==============================================================================
# CONFIGURATION MODULE
# Purpose: Load environment variables and define global constants.
# ==============================================================================

# Load environment variables from config file if not already set
CONFIG_FILE="${CONFIG_FILE:-}"
if [ -z "$CONFIG_FILE" ]; then
    if [ -f "./config/config.env" ]; then
        CONFIG_FILE="./config/config.env"
    else
        CONFIG_FILE="/app/config/config.env"
    fi
fi

load_config() {
    if [ -f "$CONFIG_FILE" ]; then
        echo "[INFO] Loading config from file: $CONFIG_FILE"
        while IFS='=' read -r key value; do
            if [[ $key =~ ^# ]] || [[ -z $key ]]; then continue; fi
            key=$(echo "$key" | xargs)
            value=$(echo "$value" | xargs)
            # Only export if not already set in environment
            if [ -z "${!key}" ]; then export "$key=$value"; fi
        done < "$CONFIG_FILE"
    fi
}
load_config

export TZ="${TZ:-Asia/Ho_Chi_Minh}"
FRIGATE_HOST="${FRIGATE_HOST:-http://127.0.0.1:5000}"
TELEGRAM_API_URL="${TELEGRAM_API_URL:-https://api.telegram.org}"

if [ -z "${DATA_DIR:-}" ]; then
    if [ -d "./data" ]; then DATA_DIR="./data"; else DATA_DIR="/app/data"; fi
fi

REC_DURATION_MIN="${REC_DURATION_MIN:-15}"
TEST_REC_DURATION_MIN="${TEST_REC_DURATION_MIN:-1}"
MODE="${MODE:-record}"

# [Ops] Lock File Definition
# Purpose: Unique lock per mode allows running 'record' and 'timelapse' in parallel
# (also used by the all-in-one supervisor: /tmp/app_all.lock).
LOCK_FILE="/tmp/app_${MODE}.lock"

# [Ops] Temp directory per mode
# Purpose: record and timelapse daemons never share a scratch dir (each cleans its own on exit).
# Default lives in tmpfs (/dev/shm) to avoid disk I/O; point TEMP_DIR at disk when RAM is tight.
TEMP_DIR_BASE="${TEMP_DIR_BASE:-/dev/shm/frigate_clips}"
if [ -z "${TEMP_DIR:-}" ]; then
    if [ "$MODE" == "all" ]; then TEMP_DIR="${TEMP_DIR_BASE}_all"; else TEMP_DIR="${TEMP_DIR_BASE}_${MODE}"; fi
fi

# [Ops] Keep-file-on-upload-failure
# Purpose: when Telegram upload fails the rendered/downloaded clip is kept on disk and re-used on the
# next retry, so a retry costs only the upload instead of a full re-download/re-render.
KEEP_FAILED_DIR="${KEEP_FAILED_DIR:-$DATA_DIR/keep_failed}"
KEEP_FAILED_HOURS="${KEEP_FAILED_HOURS:-24}"       # files older than this are purged (0 = keep forever)

LOG_FILE="$DATA_DIR/execution.log"
DB_FILE="$DATA_DIR/video_history.sqlite"

# --- TUNING CONFIG ---
RETENTION_DAYS="${RETENTION_DAYS:-30}"
ALERT_RETENTION_HOURS="${ALERT_RETENTION_HOURS:-720}"
ALERT_REPEAT="${ALERT_REPEAT:-false}" # Controls if alerts are resent for the same time slot
LOOKBACK_HOURS="${LOOKBACK_HOURS:-168}"
MAX_CONCURRENT_TASKS="${MAX_CONCURRENT_TASKS:-5}" # Limit concurrent background jobs
PADDING_SEC="${PADDING_SEC:-5}"
MAX_RETRIES="${MAX_RETRIES:-5}" # Retries for Video Upload (network errors, 5xx, rate limits)
SLOT_MAX_RETRIES="${SLOT_MAX_RETRIES:-24}" # Per-slot cap for TELEGRAM failures (0 = unlimited) before a slot is abandoned

# [Ops] Backfill protection
# Purpose: a fresh/lost DB would otherwise make the service try to back-fill the whole LOOKBACK window
# (thousands of clips) in one go. 0 = unlimited (legacy behaviour).
MAX_BACKFILL_SLOTS="${MAX_BACKFILL_SLOTS:-0}"   # max missing slots processed per camera per cycle
BACKFILL_MAX_AGE_HOURS="${BACKFILL_MAX_AGE_HOURS:-0}" # ignore gaps older than this (0 = unlimited)

# [NEW] Validation & System Tuning
MIN_FILESIZE_BYTES="${MIN_FILESIZE_BYTES:-1024}" # Minimum valid video size in bytes
DB_TIMEOUT_MS="${DB_TIMEOUT_MS:-30000}" # SQLite busy timeout in milliseconds
SCHEDULER_GAP_THRESHOLD_SEC="${SCHEDULER_GAP_THRESHOLD_SEC:-10}" # Min gap size to trigger gap-fill recording
MIN_TEMP_SPACE_MB="${MIN_TEMP_SPACE_MB:-500}" # Minimum free space required in TEMP_DIR

# [Ops] Healthcheck & Heartbeat Tuning
# Purpose: Define how often the script updates its status and how lenient the check is.
# HEARTBEAT_INTERVAL_SEC: Max sleep duration in 'smart_wait' before waking up to touch .heartbeat
HEARTBEAT_INTERVAL_SEC="${HEARTBEAT_INTERVAL_SEC:-60}"
HEARTBEAT_TOUCH_SEC="${HEARTBEAT_TOUCH_SEC:-15}" # heartbeat refresh period while waiting on ffmpeg/curl children

# [Ops] Resource Monitoring Limits
# Purpose: Define thresholds for log rotation and disk space safety checks to prevent system exhaustion.
MAX_LOG_SIZE_BYTES="${MAX_LOG_SIZE_BYTES:-10485760}" # 10MB default limit for log file
MIN_DISK_SPACE_MB="${MIN_DISK_SPACE_MB:-500}"        # Minimum free space required (in MB) to start operations

DEBUG="${DEBUG:-false}" # Enable detailed debug logging
NOTIFY_ON_RECOVERY="${NOTIFY_ON_RECOVERY:-true}" # Controls notification behavior upon recovery
MIN_DURATION_PERCENT="${MIN_DURATION_PERCENT:-90}" # Threshold for success percentage

# --- TIMELAPSE SETTINGS ---
TIMELAPSE_THREAD_ID="${TIMELAPSE_THREAD_ID:-33}" 
TIMELAPSE_HOURS="${TIMELAPSE_HOURS:-6}"        
TIMELAPSE_SPEED="${TIMELAPSE_SPEED:-600}"      
TIMELAPSE_FPS="${TIMELAPSE_FPS:-30}"           
TIMELAPSE_QUALITY="${TIMELAPSE_QUALITY:-24}" 
VAAPI_DEVICE="${VAAPI_DEVICE:-/dev/dri/renderD128}"
TIMELAPSE_CHUNK_SIZE_SEC="${TIMELAPSE_CHUNK_SIZE_SEC:-3600}"
TIMELAPSE_LOOKBACK_HOURS="${TIMELAPSE_LOOKBACK_HOURS:-720}"
TIMELAPSE_RETRY_SLEEP_SEC="${TIMELAPSE_RETRY_SLEEP_SEC:-3600}"
TIMELAPSE_STRICT_RETRY="${TIMELAPSE_STRICT_RETRY:-false}"

# [NEW] Timelapse Advanced Tuning
TIMELAPSE_MIN_DURATION_SEC="${TIMELAPSE_MIN_DURATION_SEC:-60}" # Smart Skip threshold
# TIMELAPSE_CODEC: libx264 (recommended, default in compose) | auto | h264_vaapi
#   libx264 = CPU-only, no GPU; auto = VAAPI if $VAAPI_DEVICE answers, else CPU only when TIMELAPSE_ALLOW_CPU=true
#   (rendering never silently falls back to CPU). h264_vaapi = force Intel iGPU.
TIMELAPSE_CODEC="${TIMELAPSE_CODEC:-auto}"
TIMELAPSE_ALLOW_CPU="${TIMELAPSE_ALLOW_CPU:-false}"
TIMELAPSE_PIXEL_FORMAT="${TIMELAPSE_PIXEL_FORMAT:-nv12}" # Pixel format for scaling filter
TIMELAPSE_SEEK="${TIMELAPSE_SEEK:-auto}"           # auto|true|false: frame-grab render (1 IDR per output frame) for the CPU mode
X264_PRESET="${X264_PRESET:-veryfast}"             # libx264 preset for the CPU-only timelapse mode
TIMELAPSE_CHUNK_TIMEOUT_SEC="${TIMELAPSE_CHUNK_TIMEOUT_SEC:-3600}" # wall-clock cap per 1-h source chunk
DOWNLOAD_MAX_SEC="${DOWNLOAD_MAX_SEC:-600}"    # clip download timeout (Frigate clip.mp4 export or local segment concat)

# [NEW] Recording source for the record pipeline (clips sent to Telegram)
#   auto    (default) read Frigate's recording segments directly from RECORDINGS_DIR when that path is mounted,
#           otherwise fall back to Frigate's /api/<cam>/start/<ts>/end/<ts>/clip.mp4 export.
#   disk    recording segments only (fail if RECORDINGS_DIR is missing).
#   frigate Frigate's clip.mp4 export only (legacy path; hangs on Frigate 0.18.3 for cameras whose audio starved).
# Why: Frigate 0.18 exports with ffmpeg 8 and hangs on segments with a starved AAC track (go2rtc long-session audio
# fade); the segments themselves concat fine with the bundled ffmpeg. Mount the storage read-only:
#   - <frigate-storage>/recordings:/media/frigate/recordings:ro
RECORD_SOURCE="${RECORD_SOURCE:-auto}"
RECORDINGS_DIR="${RECORDINGS_DIR:-/media/frigate/recordings}"
RECORDINGS_TZ="${RECORDINGS_TZ:-UTC}"             # timezone of Frigate's recordings/<date>/<hour> dirs (= Frigate container TZ)
RECORD_AUDIO="${RECORD_AUDIO:-auto}"              # auto = keep audio only when the track is healthy | keep | drop
RECORD_AUDIO_BITRATE="${RECORD_AUDIO_BITRATE:-64k}"
# Runtime state of encoder detection (set by detect_hw_encoder): vaapi | cpu | none
TIMELAPSE_HW=""
TIMELAPSE_FFMPEG_BIN=""

# [NEW] Telegram Tuning
TELEGRAM_MAX_ALERT_RETRIES="${TELEGRAM_MAX_ALERT_RETRIES:-3}"
ERROR_CHAT_ID="${ERROR_CHAT_ID:-}"            # chat that receives failure alerts (empty = local log only)
ERROR_THREAD_ID="${ERROR_THREAD_ID:-}" # Retries for Error Text Alerts
TELEGRAM_CONNECT_TIMEOUT="${TELEGRAM_CONNECT_TIMEOUT:-20}"     # TCP/TLS connect timeout for API calls
TELEGRAM_UPLOAD_MAX_SEC="${TELEGRAM_UPLOAD_MAX_SEC:-1800}"     # hard wall-clock cap per sendVideo attempt
TELEGRAM_RETRY_BACKOFF="${TELEGRAM_RETRY_BACKOFF:-5,15,30,60,120}" # sleep between retries of transient errors
# When a clip is rejected as too large for the Bot API (413), optionally re-encode a smaller copy with
# libx264 (CPU!) and send that. Off by default because a local Bot API server accepts up to 2 GB.
TELEGRAM_TRANSCODE_FALLBACK="${TELEGRAM_TRANSCODE_FALLBACK:-false}"
TELEGRAM_TRANSCODE_HEIGHT="${TELEGRAM_TRANSCODE_HEIGHT:-720}"   # target height of the smaller copy
TELEGRAM_TRANSCODE_CRF="${TELEGRAM_TRANSCODE_CRF:-28}"
TELEGRAM_TRANSCODE_MAX_SEC="${TELEGRAM_TRANSCODE_MAX_SEC:-1800}"
KEEP_FAILED_ON_UPLOAD_FAIL="${KEEP_FAILED_ON_UPLOAD_FAIL:-true}" # keep validated clips for upload-only retries

# Runtime scratch globals (set by the pipelines, read by callers)
_dl_error=""
_telegram_fail_type=""
_telegram_error=""
RENDER_ARGS=()
_pipe_did_work=0
_seek_ok=0; _seek_missing=0
_window_launched=0

# [NEW] Web dashboard (used by MODE=all)
WEB_HOST="${WEB_HOST:-0.0.0.0}"
WEB_PORT="${WEB_PORT:-8080}"
WEB_THREADS="${WEB_THREADS:-8}"
WEB_TOKEN="${WEB_TOKEN:-}" # optional shared secret: dashboard requires ?token=..., X-Auth-Token or cookie

# [NEW] Crash / Retry Tuning
# CRASH_MAX_RETRIES: Maximum retry attempts for CRASH_PARTIAL.
#   Special: Set CRASH_MAX_RETRIES=0 to allow unlimited retries.
CRASH_MAX_RETRIES="${CRASH_MAX_RETRIES:-3}"
# Global variables to store Telegram Message IDs for recovery logic
SENT_ERROR_MSG_ID=""
SENT_VIDEO_MSG_ID=""

# Parse Cameras
IFS=';' read -ra CAMERA_ARRAY <<< "$CAMERAS"