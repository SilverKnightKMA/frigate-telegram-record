#!/bin/bash

# ==============================================================================
# TELEGRAM MODULE
# Purpose: Handle all Telegram API interactions and error notifications.
#
# Design notes
#  - The bot token is passed to curl through a config file fed on stdin (-K) instead of the URL,
#    so it never shows up in `ps` / /proc/<pid>/cmdline of the curl process.
#  - Every API call has --connect-timeout; sendVideo also has --max-time and a stall detector
#    (--speed-limit/--speed-time), so a dead connection can never hang a worker forever.
#  - Exit codes of curl are captured correctly (declare first, assign separately: `local x=$(cmd)`
#    would mask the command's exit status with the one of the `local` builtin).
# ==============================================================================

# curl wrapper: tg_curl <method> [curl args...]
tg_curl() {
    local method="$1"; shift
    curl -K <(printf 'url = "%s/bot%s/%s"\n' "$TELEGRAM_API_URL" "$BOT_TOKEN" "$method") \
        --connect-timeout "${TELEGRAM_CONNECT_TIMEOUT:-20}" "$@"
}

# curl exit codes that are worth retrying (DNS, connect, timeout, TLS, reset, partial transfer)
tg_retryable_curl_exit() {
    case "$1" in
        5|6|7|16|18|28|35|52|55|56|92) return 0 ;;
        *) return 1 ;;
    esac
}

send_reaction() {
    local chat_id="$1"
    local msg_id="$2"
    local emoji="$3"

    if [ -z "$msg_id" ] || [ "$msg_id" == "0" ]; then return; fi

    local payload
    payload=$(jq -nc --arg chat "$chat_id" --argjson mid "$msg_id" --arg emoji "$emoji" \
        '{chat_id: ($chat | if test("^-?[0-9]+$") then tonumber else . end), message_id: $mid, reaction: [{type: "emoji", emoji: $emoji}], is_big: true}') || return
    tg_curl setMessageReaction -s --max-time 30 -H "Content-Type: application/json" -d "$payload" > /dev/null
}

send_reply() {
    local chat_id="$1"
    local msg_id="$2"
    local text="$3"
    local thread_id="$4"

    if [ -z "$msg_id" ] || [ "$msg_id" == "0" ]; then return; fi

    local payload
    payload=$(jq -nc --arg chat "$chat_id" --argjson mid "$msg_id" --arg text "$text" --arg tid "${thread_id:-}" \
        '{chat_id: ($chat | if test("^-?[0-9]+$") then tonumber else . end), text: $text, reply_parameters: {message_id: $mid}}
         + (if $tid == "" then {} else {message_thread_id: ($tid|tonumber)} end)') || return
    tg_curl sendMessage -s --max-time 30 -H "Content-Type: application/json" -d "$payload" > /dev/null
}

edit_message_text() {
    local chat_id="$1"
    local msg_id="$2"
    local text="$3"
    local thread_id="$4"

    if [ -z "$msg_id" ] || [ "$msg_id" == "0" ]; then return; fi

    local args=(
        -s --max-time 30 -X POST
        -d "chat_id=${chat_id}"
        -d "message_id=${msg_id}"
        -d "parse_mode=HTML"
        --data-urlencode "text=${text}"
    )
    if [ -n "$thread_id" ]; then args+=(-d "message_thread_id=${thread_id}"); fi

    tg_curl editMessageText "${args[@]}" > /dev/null
}

# Logs errors locally and sends a notification to Telegram if configured.
handle_error() {
    local msg="$1"
    local context="$2"
    local ts=$(date '+%Y-%m-%d %H:%M:%S')

    SENT_ERROR_MSG_ID=""

    # Clean HTML tags for local log file
    local clean_msg=$(echo "$msg" | sed 's/<[^>]*>//g')
    echo "[$ts] [ERROR] [$context] $clean_msg" | tee -a "$LOG_FILE"

    if [ -n "$ERROR_CHAT_ID" ]; then
        local alert_text=""

        # Use message as-is if it contains HTML tags, otherwise apply template
        if [[ "$msg" == *"<b>"* ]]; then
            alert_text="$msg"
        else
            alert_text="🚨 <b>EXECUTION FAILED</b>
<b>Time:</b> $ts
<b>Context:</b> $context
<b>Error:</b> $msg"
        fi
        # Telegram captions/messages are limited to 4096 chars; keep room for the template
        alert_text="${alert_text:0:3500}"

        local attempt=1
        local max_alert_retries=${TELEGRAM_MAX_ALERT_RETRIES:-3}
        local response_body=$(mktemp)

        while [ $attempt -le $max_alert_retries ]; do
            local args=(
                -s -o "$response_body" -w "%{http_code}" --max-time 60
                -X POST
                -d "chat_id=${ERROR_CHAT_ID}"
                -d "parse_mode=HTML"
                --data-urlencode "text=${alert_text}"
            )
            if [ -n "${ERROR_THREAD_ID:-}" ]; then args+=(-d "message_thread_id=${ERROR_THREAD_ID}"); fi

            local http_code
            http_code=$(tg_curl sendMessage "${args[@]}")
            local curl_exit=$?
            local response_content=$(cat "$response_body" 2>/dev/null)

            if [ $curl_exit -eq 0 ] && [ "$http_code" == "200" ] && json_is_ok "$response_content"; then
                SENT_ERROR_MSG_ID=$(get_json_value "$response_content" "message_id")

                # Add visual reaction to indicate critical error
                if [ -n "$SENT_ERROR_MSG_ID" ]; then
                    send_reaction "$ERROR_CHAT_ID" "$SENT_ERROR_MSG_ID" "🔥"
                fi

                rm -f "$response_body"
                return 0
            fi

            local retry_after
            retry_after=$(get_json_string "$response_content" ".parameters.retry_after")
            if [ -n "$retry_after" ]; then
                local wait_sec=$(( retry_after + ( ( RANDOM % 3 ) + 1 ) ))
                echo "[$ts] [WARN] Alert Rate Limited. Waiting ${wait_sec}s..." >> "$LOG_FILE"
                smart_wait "$wait_sec"
                attempt=$((attempt + 1))
                continue
            fi

            # Telegram server-side error: back off and retry
            if [[ "$http_code" =~ ^5[0-9][0-9]$ ]] && [ $attempt -lt $max_alert_retries ]; then
                echo "[$ts] [WARN] Alert got HTTP $http_code, retrying..." >> "$LOG_FILE"
                smart_wait $(( attempt * 5 ))
                attempt=$((attempt + 1))
                continue
            fi

            if [ $curl_exit -ne 0 ] && tg_retryable_curl_exit "$curl_exit" && [ $attempt -lt $max_alert_retries ]; then
                echo "[$ts] [WARN] Alert network error (curl $curl_exit), retrying..." >> "$LOG_FILE"
                smart_wait $(( attempt * 5 ))
                attempt=$((attempt + 1))
                continue
            fi

            echo "[$ts] [CRITICAL] Alert Failed (HTTP $http_code, curl $curl_exit). Response: ${response_content:0:300}" >> "$LOG_FILE"
            rm -f "$response_body"
            return 1
        done
        echo "[$ts] [CRITICAL] Alert Failed after $max_alert_retries attempts." >> "$LOG_FILE"
        rm -f "$response_body"
        return 1
    fi
}

# Sends a video file to a chat/thread.
# Sets on return:  SENT_VIDEO_MSG_ID (on success)
#                   _telegram_fail_type  (TELEGRAM | TOO_LARGE)
#                   _telegram_error      (short human readable reason)
send_telegram_video() {
    local filepath="$1"
    local chat_id="$2"
    local thread_id="$3"
    local caption="$4"
    local src="$5"

    local filesize=$(stat -c%s "$filepath" 2>/dev/null || echo 0)
    log_debug "[$src] send_telegram_video: chat_id=$chat_id, thread_id=$thread_id, file=$filepath (${filesize} bytes)"

    local attempt=1
    local response_body=$(mktemp)

    SENT_VIDEO_MSG_ID=""
    _telegram_fail_type="TELEGRAM"
    _telegram_error=""

    local backoff
    IFS=',' read -ra backoff <<< "${TELEGRAM_RETRY_BACKOFF:-5,15,30,60,120}"

    while [ $attempt -le "$MAX_RETRIES" ]; do
        if [ $attempt -gt 1 ]; then log "[$src] Retry $attempt/$MAX_RETRIES..."; fi

        local args=(
            -s -o "$response_body" -w "%{http_code}"
            -X POST
            -F "chat_id=${chat_id}"
            -F "video=@${filepath};type=video/mp4"
            -F "caption=${caption}"
            -F "parse_mode=HTML"
            -F "supports_streaming=true"
            --connect-timeout "${TELEGRAM_CONNECT_TIMEOUT:-20}"
            --max-time "${TELEGRAM_UPLOAD_MAX_SEC:-1800}"
            --speed-limit 1024 --speed-time 60
        )
        if [ -n "$thread_id" ]; then args+=(-F "message_thread_id=${thread_id}"); fi

        log_debug "[$src] Sending video (attempt $attempt)..."
        local http_code curl_exit
        http_code=$(tg_curl sendVideo "${args[@]}")
        curl_exit=$?
        local response_content
        response_content=$(cat "$response_body" 2>/dev/null)

        log_debug "[$src] HTTP Code: $http_code, Curl Exit: $curl_exit"
        if [ "${DEBUG}" == "true" ]; then
            log_debug "[$src] Response: ${response_content:0:300}..."
        fi

        # --- Network level failure (DNS/connect/timeout/reset/stall) ---
        if [ $curl_exit -ne 0 ]; then
            log "[$src] ⚠️ Curl failed (Exit Code: $curl_exit) on attempt $attempt/$MAX_RETRIES."
            if [ $attempt -lt "$MAX_RETRIES" ] && tg_retryable_curl_exit "$curl_exit"; then
                sleep_backoff "$attempt" "${backoff[@]}"
                attempt=$((attempt + 1))
                continue
            fi
            _telegram_error="Network Error (Curl Exit $curl_exit)"
            handle_error "[TELEGRAM] $_telegram_error" "SEND|$src"
            rm -f "$response_body"
            return 1
        fi

        # --- Success ---
        if [ "$http_code" == "200" ] && json_is_ok "$response_content"; then
            SENT_VIDEO_MSG_ID=$(get_json_value "$response_content" "message_id")
            rm -f "$response_body"
            return 0
        fi

        # --- Rate limit: Telegram tells us how long to wait ---
        local retry_after
        retry_after=$(get_json_string "$response_content" ".parameters.retry_after")
        if [ -n "$retry_after" ] && [[ "$retry_after" =~ ^[0-9]+$ ]]; then
            local wait_sec=$(( retry_after + 1 ))
            log "[$src] ⚠️ Rate Limited. Waiting ${wait_sec}s."
            smart_wait "$wait_sec"
            attempt=$((attempt + 1))
            continue
        fi

        # --- Too large for the Bot API (50 MB official, 2 GB local server): never retry the same file ---
        local desc
        desc=$(get_json_string "$response_content" ".description")
        if [ "$http_code" == "413" ] || echo "$desc" | grep -qiE "too large|too big"; then
            _telegram_fail_type="TOO_LARGE"
            _telegram_error="File too large for Telegram Bot API (HTTP $http_code, ${filesize} bytes): ${desc}"
            log "[$src] 🚫 $_telegram_error"
            rm -f "$response_body"
            return 1
        fi

        # --- Telegram server side error: retry with backoff ---
        if [[ "$http_code" =~ ^5[0-9][0-9]$ ]] && [ $attempt -lt "$MAX_RETRIES" ]; then
            log "[$src] ⚠️ Telegram server error (HTTP $http_code). Backing off before retry."
            sleep_backoff "$attempt" "${backoff[@]}"
            attempt=$((attempt + 1))
            continue
        fi

        # --- Other API error (400 bad request, 403 blocked, 422, ...): do not hammer the API ---
        _telegram_error="API Error (HTTP $http_code): ${desc:-${response_content:0:200}}"
        handle_error "[TELEGRAM] $_telegram_error" "SEND|$src"
        rm -f "$response_body"
        return 1
    done

    rm -f "$response_body"
    _telegram_error="Gave up after $MAX_RETRIES attempts"
    handle_error "[TELEGRAM] $_telegram_error" "SEND_TIMEOUT|$src"
    return 1
}
