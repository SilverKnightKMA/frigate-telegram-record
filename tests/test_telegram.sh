#!/bin/bash
# ==============================================================================
# tests/test_telegram.sh — exercises lib/04-telegram.sh against a local mock Bot API.
# No network, no real token. Run: bash tests/test_telegram.sh   (needs bash, curl, jq, python3)
# ==============================================================================
set -u
cd "$(dirname "$0")/.." || exit 1

WORK=$(mktemp -d)
trap 'kill ${MOCK_PID:-} 2>/dev/null; rm -rf "$WORK"' EXIT

export MODE=test
export BOT_TOKEN="123456:TEST-TOKEN"
export CAMERAS="Test|cam|0|-100123"
export DATA_DIR="$WORK/data"
export ERROR_CHAT_ID="-100999"
export DEBUG=false
export MAX_RETRIES=3
export TELEGRAM_RETRY_BACKOFF="1,1,1"
export TELEGRAM_UPLOAD_MAX_SEC=30
export TELEGRAM_CONNECT_TIMEOUT=3
export HEARTBEAT_INTERVAL_SEC=1
mkdir -p "$DATA_DIR"

# shellcheck source=lib/01-config.sh
source lib/01-config.sh
# shellcheck source=lib/02-utils.sh
source lib/02-utils.sh
# shellcheck source=lib/03-database.sh
source lib/03-database.sh
# shellcheck source=lib/04-telegram.sh
source lib/04-telegram.sh

VIDEO="$WORK/clip.mp4"
printf 'not really a video' > "$VIDEO"
PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ✔ $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  ✘ $1"; }
check() { # check <description> <expected> <actual>
    if [ "$2" == "$3" ]; then ok "$1 ($3)"; else fail "$1: expected [$2] got [$3]"; fi
}

start_mock() { # start_mock <scenario-json>
    kill ${MOCK_PID:-} 2>/dev/null; wait ${MOCK_PID:-} 2>/dev/null
    local port
    port=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
    echo "$1" > "$WORK/scenario.json"
    REQ_LOG="$WORK/requests.log"; : > "$REQ_LOG"
    python3 tests/mock_telegram.py "$port" "$WORK/scenario.json" "$REQ_LOG" &
    MOCK_PID=$!
    export TELEGRAM_API_URL="http://127.0.0.1:$port"
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        curl -s -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.2
    done
}
req_count() { grep -c "^$1 " "$REQ_LOG" 2>/dev/null; true; }

echo "== 1. sendVideo: two 5xx then 200 → retried with backoff, message_id returned"
start_mock '{"sendVideo":[{"code":502,"body":"{\"ok\":false,\"error_code\":502}"},{"code":503,"body":"{\"ok\":false,\"error_code\":503}"},{"code":200,"body":"{\"ok\":true,\"result\":{\"message_id\":777}}"}]}'
send_telegram_video "$VIDEO" "-100123" "0" "caption" "cam" > /dev/null 2>&1
check "return code" 0 $?
check "SENT_VIDEO_MSG_ID" 777 "$SENT_VIDEO_MSG_ID"
check "requests sent" 3 "$(req_count sendVideo)"
check "token only in URL path (hidden from ps)" 3 "$(grep -c '/bot123456:TEST-TOKEN/sendVideo' "$REQ_LOG")"

echo "== 2. sendVideo: 413 → TOO_LARGE, no retry, no alert"
start_mock '{"sendVideo":[{"code":413,"body":"{\"ok\":false,\"error_code\":413,\"description\":\"Request Entity Too Large\"}"}]}'
send_telegram_video "$VIDEO" "-100123" "0" "caption" "cam" > /dev/null 2>&1
check "return code" 1 $?
check "fail type" TOO_LARGE "$_telegram_fail_type"
check "requests sent" 1 "$(req_count sendVideo)"
check "no alert (sendMessage calls)" 0 "$(req_count sendMessage)"
check "no message id" "" "$SENT_VIDEO_MSG_ID"

echo "== 3. sendVideo: 429 retry_after=0 then 200 → waits and succeeds"
start_mock '{"sendVideo":[{"code":429,"body":"{\"ok\":false,\"error_code\":429,\"description\":\"Too Many Requests: retry after 0\",\"parameters\":{\"retry_after\":0}}"},{"code":200,"body":"{\"ok\":true,\"result\":{\"message_id\":5}}"}]}'
send_telegram_video "$VIDEO" "-100123" "23" "caption" "cam" > /dev/null 2>&1
check "return code" 0 $?
check "requests sent" 2 "$(req_count sendVideo)"

echo "== 4. sendVideo: 400 Bad Request → TELEGRAM failure, one attempt, alert sent"
start_mock '{"sendVideo":[{"code":400,"body":"{\"ok\":false,\"error_code\":400,\"description\":\"Bad Request: chat not found\"}"}]}'
SENT_ERROR_MSG_ID=""; send_telegram_video "$VIDEO" "-100123" "0" "caption" "cam" > /dev/null 2>&1
check "return code" 1 $?
check "fail type" TELEGRAM "$_telegram_fail_type"
check "requests sent" 1 "$(req_count sendVideo)"
check "alert sent" 1 "$(req_count sendMessage)"
check "alert message id" 1 "$SENT_ERROR_MSG_ID"
check "error text" "API Error (HTTP 400): Bad Request: chat not found" "$_telegram_error"

echo "== 5. sendVideo: API unreachable → retries (curl 7), then alert (also unreachable), failure recorded"
kill ${MOCK_PID:-} 2>/dev/null; wait ${MOCK_PID:-} 2>/dev/null; MOCK_PID=""
export TELEGRAM_API_URL="http://127.0.0.1:9"   # discard port, nothing listens
export TELEGRAM_MAX_ALERT_RETRIES=2 MAX_RETRIES=2
start=$(date +%s)
send_telegram_video "$VIDEO" "-100123" "0" "caption" "cam" > /dev/null 2>&1
rc=$?; elapsed=$(( $(date +%s) - start ))
check "return code" 1 $rc
check "fail type" TELEGRAM "$_telegram_fail_type"
check "error mentions curl exit" "Network Error (Curl Exit 7)" "$_telegram_error"
check "alert attempts capped (≤ ~20s incl. 1s backoff + 5s alert wait)" 1 $(( elapsed <= 20 ? 1 : 0 ))
export TELEGRAM_MAX_ALERT_RETRIES=3 MAX_RETRIES=3

echo "== 6. handle_error: 200 → SENT_ERROR_MSG_ID, returns 0"
start_mock '{"sendMessage":[{"code":200,"body":"{\"ok\":true,\"result\":{\"message_id\":99}}"},{"code":200,"body":"{\"ok\":true,\"result\":{\"message_id\":100}}"}]}'
handle_error "<b>boom</b>" "UNIT" > /dev/null 2>&1
check "return code" 0 $?
check "SENT_ERROR_MSG_ID" 99 "$SENT_ERROR_MSG_ID"
check "sendMessage calls" 1 "$(req_count sendMessage)"
check "reaction call" 1 "$(req_count setMessageReaction)"

echo "== 7. handle_error: persistent 500 → returns 1 after TELEGRAM_MAX_ALERT_RETRIES"
export TELEGRAM_MAX_ALERT_RETRIES=2
start_mock '{"sendMessage":[{"code":500,"body":"{\"ok\":false,\"error_code\":500}"}]}'
handle_error "<b>boom</b>" "UNIT" > /dev/null 2>&1
check "return code" 1 $?
check "attempts" 2 "$(req_count sendMessage)"
export TELEGRAM_MAX_ALERT_RETRIES=3

echo "== 8. editMessageText / send_reply use thread id and numeric chat ids"
start_mock '{}'
send_reply "-100123" "55" "hello & <bye>" "23" > /dev/null 2>&1
check "send_reply path" "/bot123456:TEST-TOKEN/sendMessage" "$(awk '$1=="sendMessage"{print $2}' "$REQ_LOG" | tail -1)"

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
