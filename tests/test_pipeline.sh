#!/bin/bash
# ==============================================================================
# tests/test_pipeline.sh — end-to-end test of the clip pipeline with a mock Frigate and a
# mock Telegram Bot API (no real cameras, no real token).
# Needs: bash curl jq sqlite3 ffmpeg/ffprobe python3  → run it inside the image:
#   docker run --rm --entrypoint bash -v "$PWD/tests:/app/tests:ro" <image> /app/tests/test_pipeline.sh
# ==============================================================================
set -u
cd "$(dirname "$0")/.." || exit 1

WORK=$(mktemp -d)
PIDS=()
cleanup() { for p in "${PIDS[@]:-}"; do kill "$p" 2>/dev/null; done; rm -rf "$WORK"; }
trap cleanup EXIT

free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'; }
wait_port() { local i; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do curl -s -o /dev/null --max-time 1 "$1" && return 0; sleep 0.2; done; return 1; }

# --- fixtures -------------------------------------------------------------------
ffmpeg -v error -y -f lavfi -i testsrc=size=320x240:rate=15 -t 2 -c:v libx264 -pix_fmt yuv420p "$WORK/clip.mp4" || { echo "cannot create test clip"; exit 2; }
CLIP_SIZE=$(stat -c%s "$WORK/clip.mp4")
# the same 2 s as a 2-segment fMP4 HLS VOD (what /vod/.../index.m3u8 returns from the mock)
mkdir -p "$WORK/hls"
ffmpeg -v error -y -f lavfi -i testsrc=size=320x240:rate=15 -t 2 -c:v libx264 -pix_fmt yuv420p -g 30 -sc_threshold 0 \
    -hls_time 2 -hls_playlist_type vod -hls_segment_type fmp4 -hls_segment_filename "$WORK/hls/seg%d.m4s" "$WORK/hls/index.m3u8" || { echo "cannot create hls fixture"; exit 2; }

FPORT=$(free_port); TPORT=$(free_port)
echo '{"default":{"code":200,"body":"{\"ok\":true,\"result\":{\"message_id\":1}}"}}' > "$WORK/tg_scenario.json"
MOCK_FRIGATE_LOG="$WORK/frigate.log" python3 tests/mock_frigate.py "$FPORT" "$WORK/clip.mp4" "$WORK/hls" & PIDS+=($!)
python3 tests/mock_telegram.py "$TPORT" "$WORK/tg_scenario.json" "$WORK/tg.log" & PIDS+=($!)
wait_port "http://127.0.0.1:$FPORT/api/version" || { echo "mock frigate did not start"; exit 2; }
wait_port "http://127.0.0.1:$TPORT/" || { echo "mock telegram did not start"; exit 2; }
export MOCK_FRIGATE_LOG="$WORK/frigate.log"

export MODE=record
export BOT_TOKEN="123456:TEST-TOKEN"
export CAMERAS="Cam A|cam|0|-100123"
export DATA_DIR="$WORK/data"
export TEMP_DIR_BASE="$WORK/tmp"
export KEEP_FAILED_DIR="$WORK/keep"
export ERROR_CHAT_ID="-100999"
export FRIGATE_HOST="http://127.0.0.1:$FPORT"
export TELEGRAM_API_URL="http://127.0.0.1:$TPORT"
export LOOKBACK_HOURS=1 PADDING_SEC=0 MIN_DURATION_PERCENT=50 MIN_FILESIZE_BYTES=1024
export TELEGRAM_RETRY_BACKOFF="1,1,1" TELEGRAM_CONNECT_TIMEOUT=3 TELEGRAM_UPLOAD_MAX_SEC=30
export TELEGRAM_TRANSCODE_MAX_SEC=60 MAX_RETRIES=2 DEBUG=false
export REC_DURATION_MIN=1 SCHEDULER_GAP_THRESHOLD_SEC=10
mkdir -p "$DATA_DIR"

for lib in 01-config 02-utils 03-database 04-telegram 05-core 06-pipelines 07-scheduler; do
    # shellcheck source=/dev/null
    source "lib/$lib.sh"
done
init_db

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ✔ $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  ✘ $1"; }
check() { if [ "$2" == "$3" ]; then ok "$1 ($3)"; else fail "$1: expected [$2] got [$3]"; fi; }
sql()  { sqlite3 "$DB_FILE" "$1"; }
frigate_gets() { grep -c "^GET .*clip.mp4" "$WORK/frigate.log" 2>/dev/null; true; }
tg_count() { grep -c "^$1 " "$WORK/tg.log" 2>/dev/null; true; }
run_pipe() { # run_pipe <src> <start> <end>
    execute_clip_pipeline "Cam A" "$1" "$2" "$3" record 0 -100123 > "$WORK/pipe.out" 2>&1
}
restart_tg() { # restart_tg <scenario-json>
    for i in "${!PIDS[@]}"; do kill "${PIDS[$i]}" 2>/dev/null; done; wait 2>/dev/null
    : > "$WORK/frigate.log"; : > "$WORK/tg.log"
    MOCK_FRIGATE_LOG="$WORK/frigate.log" python3 tests/mock_frigate.py "$FPORT" "$WORK/clip.mp4" "$WORK/hls" & PIDS=($!)
    echo "$1" > "$WORK/tg_scenario.json"
    python3 tests/mock_telegram.py "$TPORT" "$WORK/tg_scenario.json" "$WORK/tg.log" & PIDS+=($!)
    wait_port "http://127.0.0.1:$FPORT/api/version"; wait_port "http://127.0.0.1:$TPORT/"
}
NOW=$(date +%s)

echo "== 1. happy path: download → validate → send → SUCCESS row"
S1=$((NOW - 100)); E1=$((S1 + 2)); run_pipe cam "$S1" "$E1"
check "row status" SUCCESS "$(sql "SELECT status FROM events WHERE camera='cam' AND start_ts=$S1 AND end_ts=$E1;")"
check "msg_id stored" 1 "$(sql "SELECT msg_id FROM events WHERE camera='cam' AND start_ts=$S1;")"
check "duration stored (≈2s)" 2 "$(sql "SELECT duration FROM events WHERE camera='cam' AND start_ts=$S1;")"
check "filesize stored" "$CLIP_SIZE" "$(sql "SELECT filesize FROM events WHERE camera='cam' AND start_ts=$S1;")"
check "sendVideo body carried the file (> $CLIP_SIZE bytes)" 1 "$([ "$(awk '$1=="sendVideo"{print $3}' "$WORK/tg.log" | head -n1)" -gt "$CLIP_SIZE" ] && echo 1 || echo 0)"
check "temp dir cleaned" 0 "$(find "$TEMP_DIR" -name '*.mp4' 2>/dev/null | wc -l)"
check "no alert" 0 "$(tg_count sendMessage)"
GETS=$(frigate_gets); run_pipe cam "$S1" "$E1"
check "second run of a sent slot does not download again" "$GETS" "$(frigate_gets)"
check "rows for slot" 1 "$(sql "SELECT COUNT(*) FROM events WHERE camera='cam' AND start_ts=$S1;")"

echo "== 2. Frigate 404 → DOWNLOAD failure row + one alert"
S2=$((NOW - 200)); E2=$((S2 + 2)); run_pipe missing "$S2" "$E2"
check "row status" FAILED "$(sql "SELECT status FROM events WHERE camera='missing' AND start_ts=$S2;")"
check "fail_type" DOWNLOAD "$(sql "SELECT fail_type FROM events WHERE camera='missing' AND start_ts=$S2;")"
check "alert sent" 1 "$(tg_count sendMessage)"

echo "== 3. Frigate unreachable → curl exit mapped to 000 → DOWNLOAD failure 'Network Error'"
S3=$((NOW - 300)); E3=$((S3 + 2))
FRIGATE_HOST_SAVED="$FRIGATE_HOST"; FRIGATE_HOST="http://127.0.0.1:9"; run_pipe cam "$S3" "$E3"; FRIGATE_HOST="$FRIGATE_HOST_SAVED"
check "row status" FAILED "$(sql "SELECT status FROM events WHERE camera='cam' AND start_ts=$S3;")"
check "fail_type" DOWNLOAD "$(sql "SELECT fail_type FROM events WHERE camera='cam' AND start_ts=$S3;")"
# unreachable host → the VOD pre-check gets curl HTTP 000 → DOWNLOAD row whose reason carries the HTTP code
check "reason says Frigate unreachable (HTTP 000)" 1 "$(sql "SELECT message FROM events WHERE camera='cam' AND start_ts=$S3;" | base64 -d 2>/dev/null | grep -c 'Unreachable (HTTP 000')"

echo "== 4. Telegram 413 → TOO_LARGE row, no retry, clip kept for upload-only retry"
restart_tg '{"sendVideo":[{"code":413,"body":"{\"ok\":false,\"error_code\":413,\"description\":\"Request Entity Too Large\"}"}]}'
S4=$((NOW - 400)); E4=$((S4 + 2)); run_pipe cam "$S4" "$E4"
check "row status" FAILED "$(sql "SELECT status FROM events WHERE camera='cam' AND start_ts=$S4;")"
check "fail_type" TOO_LARGE "$(sql "SELECT fail_type FROM events WHERE camera='cam' AND start_ts=$S4;")"
check "no retry" 1 "$(tg_count sendVideo)"
check "clip kept on disk" "$CLIP_SIZE" "$(stat -c%s "$KEEP_FAILED_DIR"/cam_*_record.mp4 2>/dev/null | head -n1)"
check "alert sent" 1 "$(tg_count sendMessage)"

echo "== 5. retry: kept file reused (no download), 413 again → transcode fallback → SUCCESS"
restart_tg '{"sendVideo":[{"code":413,"body":"{\"ok\":false,\"error_code\":413,\"description\":\"Request Entity Too Large\"}"},{"code":200,"body":"{\"ok\":true,\"result\":{\"message_id\":42}}"}]}'
TELEGRAM_TRANSCODE_FALLBACK=true run_pipe cam "$S4" "$E4"
check "kept file consumed" 0 "$(ls "$KEEP_FAILED_DIR"/*.mp4 2>/dev/null | wc -l)"
check "no new download" 0 "$(frigate_gets)"
check "row upgraded to SUCCESS" SUCCESS "$(sql "SELECT status FROM events WHERE camera='cam' AND start_ts=$S4;")"
# the stored size is the transcoded file (differs from the original; for a 2 s 320x240 fixture x264 is not necessarily smaller)
check "transcoded size stored (differs from original)" 1 "$(sql "SELECT filesize FROM events WHERE camera='cam' AND start_ts=$S4;" | awk -v o="$CLIP_SIZE" '{print ($1 != o && $1 > 0) ? 1 : 0}')"
check "resend carried the transcoded file" 1 "$(awk '/^sendVideo /{n=$3} END{print (n > 0 && n != '"$CLIP_SIZE"') ? 1 : 0}' "$WORK/tg.log")"
TELEGRAM_TRANSCODE_FALLBACK=false

echo "== 6. gatekeeper: a TOO_LARGE slot is not retried when the fallback is off"
restart_tg '{"sendVideo":[{"code":413,"body":"{\"ok\":false,\"error_code\":413,\"description\":\"Request Entity Too Large\"}"}]}'
S6=$((NOW - 500)); E6=$((S6 + 2)); run_pipe cam "$S6" "$E6"; run_pipe cam "$S6" "$E6"
check "sendVideo calls (first run only)" 1 "$(tg_count sendVideo)"
check "kept file still there" 1 "$(ls "$KEEP_FAILED_DIR"/*.mp4 2>/dev/null | wc -l)"

echo "== 7. backfill caps (process_camera_batch, 1-min slots, LOOKBACK_HOURS=1)"
restart_tg '{"default":{"code":200,"body":"{\"ok\":true,\"result\":{\"message_id\":7}}"}}'
MAX_BACKFILL_SLOTS=2 process_camera_batch "Cam A|cam|0|-100123" "$((NOW - 600))" 1 record > "$WORK/batch.out" 2>&1
check "cap message" 1 "$(grep -c "Backfill cap reached (2/2" "$WORK/batch.out")"
check "exactly 2 clips downloaded" 2 "$(frigate_gets)"
: > "$WORK/frigate.log"
BACKFILL_MAX_AGE_HOURS=1 process_camera_batch "Cam A|cam|0|-100123" "$((NOW - 7200))" 1 record > "$WORK/batch2.out" 2>&1
check "old window → nothing back-filled" 0 "$(frigate_gets)"
check "summary line" 1 "$(grep -c "Check complete (0 pipeline(s) run)" "$WORK/batch2.out")"

echo "== 8. timelapse, CPU-only mode: libx264 + frame-grab render from the mock VOD (no GPU)"
TIMELAPSE_CODEC=libx264 detect_hw_encoder > "$WORK/detect.out" 2>&1
check "encoder resolved (no GPU needed)" cpu "$TIMELAPSE_HW"
TIMELAPSE_SPEED=600 TIMELAPSE_FPS=30 TIMELAPSE_QUALITY=24
generate_timelapse_video cam "$S1" $(( S1 + 600 )) "$WORK/tl.mp4" > "$WORK/tl.out" 2>&1; tl_rc=$?
check "render rc" 0 "$tl_rc"
check "frames (600 s / 600x speed × 30 fps = 30)" 30 "$(ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames -of csv=p=0 "$WORK/tl.mp4" 2>/dev/null)"
check "codec h264 (libx264)" h264 "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$WORK/tl.mp4" 2>/dev/null)"
check "resolution kept (320x240)" 320x240 "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 "$WORK/tl.mp4" 2>/dev/null)"
check "frame-grab path used" 1 "$(grep -c "frame grab: frames=" "$WORK/tl.out")"
unset TIMELAPSE_SPEED TIMELAPSE_FPS TIMELAPSE_QUALITY

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
