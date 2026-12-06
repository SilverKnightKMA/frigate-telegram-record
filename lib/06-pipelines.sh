#!/bin/bash

# ==============================================================================
# PIPELINE MODULE
# Purpose: Orchestrates the download/rendering, validation, and sending process.
#
# Encoder abstraction (timelapse)
#  TIMELAPSE_HW is resolved once by detect_hw_encoder (05-core.sh):
#    vaapi → ffmpeg (libva)           : -hwaccel vaapi + scale_vaapi + h264_vaapi (Intel iGPU, optional)
#    cpu   → ffmpeg (apk)              : libx264 — the default; frame-grab render decodes 1 IDR per output frame
#  Rendered clips whose Telegram upload fails are KEPT on disk (KEEP_FAILED_DIR) so the next
#  retry only re-uploads instead of re-downloading / re-rendering.
# ==============================================================================

# --- Recording source: Frigate's recording segments on disk -------------------------------------------
# RECORD_SOURCE=auto|disk|frigate (see 01-config.sh). The disk path concatenates the segments Frigate already wrote
# (<RECORDINGS_DIR>/<date>/<hour>/<cam>/<MM.SS>.mp4, 10 s each) with the bundled ffmpeg instead of asking Frigate's
# clip.mp4 export (ffmpeg 8, hangs on starved audio tracks). Video is copied, audio is re-encoded to AAC when the
# track is healthy and dropped when it is not: go2rtc's long-session audio fade leaves a segment with ONE AAC packet
# at a huge negative pts, which breaks every muxer that trusts its timestamps.
record_source_mode() {
    case "${RECORD_SOURCE:-auto}" in
        disk) echo disk ;;
        frigate|clip) echo frigate ;;
        *) if [ -d "$RECORDINGS_DIR" ]; then echo disk; else echo frigate; fi ;;
    esac
}

# build_recordings_playlist <src> <start_ts> <end_ts> <listfile> → prints the number of segments in the list.
# ffmpeg concat format; the first/last entries get inpoint/outpoint so the clip matches the window like Frigate's export.
build_recordings_playlist() {
    local src="$1" start_ts="$2" end_ts="$3" list="$4"
    local margin=12 h dir f mm ss nominal n=0
    local -a files=() nominals=()
    local h0=$(( (start_ts - margin) / 3600 * 3600 )) h1=$(( end_ts / 3600 * 3600 ))
    for (( h = h0; h <= h1; h += 3600 )); do
        dir="$RECORDINGS_DIR/$(TZ="$RECORDINGS_TZ" date -d "@$h" '+%Y-%m-%d/%H')"
        [ -d "$dir/$src" ] || continue
        for f in "$dir/$src/"[0-9][0-9].[0-9][0-9].mp4; do      # glob expands sorted
            [ -f "$f" ] || continue
            f=${f##*/}
            mm=$((10#${f:0:2})); ss=$((10#${f:3:2}))
            nominal=$(( h + mm * 60 + ss ))
            (( nominal + margin <= start_ts || nominal >= end_ts )) && continue
            files+=("$dir/$src/$f"); nominals+=("$nominal")
        done
    done
    n=${#files[@]}
    : > "$list"
    (( n )) || { echo 0; return; }
    # inpoint/outpoint trim the window like Frigate's own export (with -c copy the cut lands on the next keyframe/packet)
    {
        for (( i = 0; i < n; i++ )); do
            echo "file '${files[$i]}'"
            (( i == 0 && nominals[$i] < start_ts )) && echo "inpoint $(( start_ts - nominals[$i] ))"
            (( i == n - 1 )) && echo "outpoint $(( end_ts - nominals[$i] ))"
        done
    } > "$list"
    echo "$n"
}

# audio_track_healthy <segment> → 0 when the file has an audio track that is usable (≥5 packets, first pts > -1 s)
audio_track_healthy() {
    local out n first
    # csv=p=0 occasionally carries a trailing comma on a line → strip it; "N/A" pts → not usable
    out=$(nice -n 10 ffprobe -v error -select_streams a:0 -show_entries packet=pts_time -of csv=p=0 "$1" 2>/dev/null | tr -d ',' | grep -v '^$') || return 1
    [ -n "$out" ] || return 1
    n=$(printf '%s\n' "$out" | wc -l)
    first=$(printf '%s\n' "$out" | head -n 1)
    [ "$n" -ge 5 ] && [[ "$first" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] && awk -v p="$first" 'BEGIN { exit !(p > -1.0) }'
}

# download_clip_disk <src> <start_ts> <end_ts> <filepath> → prints 200 | 404 (no segments) | 408 (timeout) | 000 (error)
download_clip_disk() {
    local src="$1" start_ts="$2" end_ts="$3" filepath="$4"
    local dl_start=$(( start_ts - PADDING_SEC )) dl_end=$(( end_ts + PADDING_SEC ))
    local list="${TEMP_DIR}/concat_${src}_${start_ts}_${end_ts}.txt"
    local flog="${TEMP_DIR}/concat_${src}_${start_ts}_${end_ts}.log"
    local n rc f healthy=1
    local -a amap=(-an) probe

    n=$(build_recordings_playlist "$src" "$dl_start" "$dl_end" "$list")
    log_debug "[$src] Recordings source: $RECORDINGS_DIR ($n segments for $(date -d @$dl_start '+%H:%M:%S')-$(date -d @$dl_end '+%H:%M:%S'))"
    if [ "${n:-0}" -eq 0 ]; then
        log "[$src] ⚠️ No recording segments found in $RECORDINGS_DIR for this window"
        _dl_error="no segments in $RECORDINGS_DIR"
        rm -f "$list"
        echo "404"
        return
    fi

    # Audio: only when RECORD_AUDIO != drop and the track is healthy in the first and a middle segment
    if [ "${RECORD_AUDIO:-auto}" != "drop" ]; then
        mapfile -t probe < <(sed -n "s/^file '\(.*\)'$/\1/p" "$list" | awk -v m=$(( n / 2 + 1 )) 'NR==1 || NR==m')
        for f in "${probe[@]}"; do
            audio_track_healthy "$f" || healthy=0
        done
        if [ $healthy -eq 1 ]; then
            amap=(-c:a aac -b:a "${RECORD_AUDIO_BITRATE:-64k}" -af aresample=async=1:first_pts=0)
        elif [ "${RECORD_AUDIO:-auto}" == "keep" ]; then
            amap=(-c:a copy)
        else
            log "[$src] 🔇 Audio track missing/starved in the recordings → exporting video only"
        fi
    fi

    nice -n 10 timeout "${DOWNLOAD_MAX_SEC:-600}" ffmpeg -y -hide_banner -loglevel error -protocol_whitelist pipe,file \
        -f concat -safe 0 -i "$list" -c:v copy "${amap[@]}" -movflags +faststart -f mp4 "$filepath" > "$flog" 2>&1
    rc=$?
    rm -f "$list"
    if [ $rc -eq 0 ] && [ -s "$filepath" ]; then
        _dl_error=""
        rm -f "$flog"
        echo "200"
        return
    fi
    _dl_error="ffmpeg exit $rc"
    rm -f "$filepath"
    if [ $rc -eq 124 ]; then
        log "[$src] ⚠️ Export from recording segments timed out after ${DOWNLOAD_MAX_SEC:-600}s"
        echo "408"
    else
        log "[$src] ⚠️ Export from recording segments failed (ffmpeg exit $rc): $(tail -n 2 "$flog" 2>/dev/null | tr '\n' ' ')"
        echo "000"
    fi
    rm -f "$flog"
}

# Downloads clip from Frigate API with padding. Prints the HTTP status code (408 = timeout, 000 = network error)
download_clip() {
    local src="$1"
    local start_ts="$2"
    local end_ts="$3"
    local filepath="$4"

    if [ "$(record_source_mode)" == "disk" ]; then
        download_clip_disk "$src" "$start_ts" "$end_ts" "$filepath"
        return
    fi

    local dl_start_ts=$(( start_ts - PADDING_SEC ))
    local dl_end_ts=$(( end_ts + PADDING_SEC ))
    local url="${FRIGATE_HOST}/api/${src}/start/${dl_start_ts}/end/${dl_end_ts}/clip.mp4"

    log_debug "[$src] Downloading clip from: $url"
    log_debug "[$src] Saving to: $filepath"

    # [Ops] Process Priority & Network Timeout
    # Purpose: Use 'nice' to prevent download I/O from blocking main system threads.
    # NOTE: declare first, assign separately. `local http_code=$(curl …)` would hide curl's exit code.
    local http_code curl_exit
    http_code=$(nice -n 10 curl -s -L --connect-timeout "${TELEGRAM_CONNECT_TIMEOUT:-20}" --max-time "${DOWNLOAD_MAX_SEC:-600}" -o "$filepath" --write-out "%{http_code}" "$url")
    curl_exit=$?

    if [ $curl_exit -ne 0 ]; then
        _dl_error="Curl exit $curl_exit"
        if [ $curl_exit -eq 28 ]; then
            log "[$src] ⚠️ Download timed out after ${DOWNLOAD_MAX_SEC:-600}s"
            http_code="408"
        else
            log "[$src] ⚠️ Download network error (curl exit $curl_exit)"
            http_code="000"
        fi
        rm -f "$filepath"
    else
        _dl_error=""
    fi
    echo "$http_code"
}

# Re-encodes a smaller copy of a clip with libx264 (CPU) so it fits the Bot API upload limit.
# Replaces $filepath in place on success. Only used when TELEGRAM_TRANSCODE_FALLBACK=true.
transcode_for_telegram() {
    local filepath="$1"
    local src="$2"
    local small="${filepath%.mp4}.small.mp4"
    local height="${TELEGRAM_TRANSCODE_HEIGHT:-720}"

    log "[$src] 🔄 Transcoding a smaller copy for the Bot API limit (libx264 CPU, height <= ${height}px)..."
    nice -n 10 timeout "${TELEGRAM_TRANSCODE_MAX_SEC:-1800}" ffmpeg -y -v error -i "$filepath" \
        -vf "scale=-2:'min(${height},ih)'" -c:v libx264 -preset veryfast -crf "${TELEGRAM_TRANSCODE_CRF:-28}" \
        -an -movflags +faststart "$small" >> "$TEMP_DIR/transcode_${src}.log" 2>&1
    local rc=$?
    if [ $rc -eq 0 ] && [ -s "$small" ]; then
        mv -f "$small" "$filepath"
        log "[$src] 🔄 Transcoded copy: $(stat -c%s "$filepath") bytes"
        return 0
    fi
    rm -f "$small"
    log "[$src] Transcode failed (rc=$rc): $(tail -n 2 "$TEMP_DIR/transcode_${src}.log" 2>/dev/null | tr '\n' ' ')"
    return 1
}

execute_clip_pipeline() {
    local cam_name="$1"
    local src="$2"
    local start_ts="$3"
    local end_ts="$4"
    local run_mode="$5"
    local tid="$6"
    local chat_id="$7"

    # [Dashboard Update] Start timer for performance tracking
    local pipe_start=$(date +%s)
    _pipe_did_work=0

    log_debug "[$src] execute_clip_pipeline START: $(date -d @$start_ts '+%Y-%m-%d %H:%M') - $(date -d @$end_ts '+%H:%M')"

    # 1. CORE GATEKEEPER CHECK
    # Reset gatekeeper globals
    _gatekeeper_fail="false"
    _gatekeeper_reason=""
    _gatekeeper_prev_alert_sent=1

    if ! check_source_gatekeeper "$src" "$start_ts" "$end_ts" "record"; then
        # [FIX] If gatekeeper blocked but needs first-time alert, send it
        if [ "$_gatekeeper_fail" == "true" ] && [ "$_gatekeeper_prev_alert_sent" -eq 0 ]; then
            local pipe_duration=$(( $(date +%s) - pipe_start ))
            trigger_failure_alert "$src" "$start_ts" "$end_ts" "DOWNLOAD" "$_gatekeeper_reason" "$run_mode" "0" "0" "$pipe_duration"
        fi
        return
    fi

    # 2. SETUP & IDENTIFICATION
    local date_file=$(date -d @$start_ts '+%Y%m%d')
    local start_file=$(date -d @$start_ts '+%H%M')
    local end_file=$(date -d @$end_ts '+%H%M')
    local filename="${src}_${date_file}_${start_file}_${end_file}_${run_mode}.mp4"
    local filepath="$TEMP_DIR/$filename"
    local kept_file="$KEEP_FAILED_DIR/$filename"
    local display_date=$(date -d @$start_ts '+%Y-%m-%d')
    local display_start=$(date -d @$start_ts '+%H:%M')
    local display_end=$(date -d @$end_ts '+%H:%M')
    local expected_duration=$(( end_ts - start_ts ))
    local cam_html
    cam_html=$(html_escape "$cam_name")

    local dl_start_ts=$(( start_ts - PADDING_SEC ))
    local dl_end_ts=$(( end_ts + PADDING_SEC ))
    local url="${FRIGATE_HOST}/api/${src}/start/${dl_start_ts}/end/${dl_end_ts}/clip.mp4"

    # 2b. RE-USE A KEPT FILE from a previous failed upload (no re-download needed)
    local http_code="200"
    local reused_kept=0
    if [ -s "$kept_file" ]; then
        log "[$src] ♻️ Re-using kept file from previous failed upload ($(stat -c%s "$kept_file") bytes)"
        nice -n 10 mv "$kept_file" "$filepath"
        reused_kept=1
    fi

    if [ $reused_kept -eq 0 ]; then
        # === OPTIMIZATION: Check Remote Size Before Download (Frigate clip.mp4 export only) ===
        # The disk source muxes the segments straight into TEMP_DIR, there is no Content-Length to compare.
        if [ "$(record_source_mode)" == "disk" ]; then
            log_debug "[$src] Pre-check skipped: local recording segments ($RECORDINGS_DIR)"
        else
        # Attempt to get Content-Length via HEAD request. Added -L to follow redirects.
        # [Ops] Added Timeout to HEAD request
        local header_dump=$(curl -sI -L --connect-timeout 10 --max-time 10 "$url")
        local remote_size=$(echo "$header_dump" | grep -i "Content-Length" | awk '{print $2}' | tr -d '\r')
        local header_status=$(echo "$header_dump" | head -n 1 | awk '{print $2}')

        # Check validity
        if [[ "$remote_size" =~ ^[0-9]+$ ]] && [ "$remote_size" -gt 0 ]; then
            # Retrieve the maximum filesize recorded in DB for this slot
            local db_max_size=$(sqlite3 "$DB_FILE" "SELECT MAX(filesize) FROM events WHERE camera='$src' AND start_ts=$start_ts AND end_ts=$end_ts;")
            db_max_size=${db_max_size:-0}

            if [ "$remote_size" -le "$db_max_size" ]; then
                log "[$src] ⏭️ Skipping Download: Remote size ($remote_size bytes) <= DB record ($db_max_size bytes)."
                return
            else
                log_debug "[$src] Remote size ($remote_size) > DB record ($db_max_size). Proceeding with download."
            fi
        else
            # Reason analysis for log
            if [ "$header_status" != "200" ] && [ -n "$header_status" ]; then
                log_debug "[$src] Pre-check skipped: HTTP Status $header_status"
            else
                log_debug "[$src] Pre-check skipped: Server using Chunked Encoding (No Content-Length)."
            fi
        fi
        # =======================================================
        fi

        log_debug "[$src] File path: $filepath"

        # 3. GENERATE VIDEO (Download)
        _pipe_did_work=1
        http_code=$(download_clip "$src" "$start_ts" "$end_ts" "$filepath")
    else
        _pipe_did_work=1
    fi

    log_debug "[$src] Download HTTP code: $http_code"

    # [Dashboard Update] Calc duration for later blocks
    local pipe_duration=$(( $(date +%s) - pipe_start ))

    if [ "$http_code" == "200" ]; then
        local current_filesize=$(stat -c%s "$filepath" 2>/dev/null || echo 0)

        if validate_video "$filepath"; then

            # 4. CHECK DURATION & STATUS
            log_debug "[$src] Expected duration: ${expected_duration}s"

            check_duration_and_status "$src" "$filepath" "$expected_duration" "$start_ts" "$end_ts"

            log_debug "[$src] Status: $_status, actual: $_actual, formatted: ${_fmt_actual}/${_fmt_expected} (${_percent}%)"

            if [ "$_status" == "skip" ]; then
                # [FIX] If duration=0, still trigger alert for first-time notification
                if [ "$_actual" -eq 0 ]; then
                    pipe_duration=$(( $(date +%s) - pipe_start ))
                    trigger_failure_alert "$src" "$start_ts" "$end_ts" "DURATION" "Video Corrupt/Empty (Duration: 0s)" "$run_mode" "0" "$current_filesize" "$pipe_duration"
                fi
                log_debug "[$src] Skipping video due to status"
                rm -f "$filepath"
                return
            fi

            # Prepare DB placeholder so we can include EventID in the caption
            local current_ts=$(date +%s)
            local placeholder_msg_b64=$(echo "Pending" | base64 -w 0)
            local insert_sql="INSERT INTO events (camera, type, status, start_ts, end_ts, created_at, message, msg_id, duration, filesize, process_sec, search_text, alert_sent) VALUES ('$src', 'RECORD', 'PENDING', $start_ts, $end_ts, $current_ts, '$placeholder_msg_b64', 0, 0, 0, 0, 'Record Pending', 0); SELECT last_insert_rowid();"
            local event_id=$(sqlite3 -cmd ".timeout $DB_TIMEOUT_MS" "$DB_FILE" "$insert_sql")
            event_id=${event_id:-0}

            # 5. SEND TELEGRAM (include EventID in caption)  [cam_name is HTML-escaped: parse_mode=HTML]
            local caption="📷 <b>${cam_html}</b>
📅 $display_date
⏰ ${display_start} - ${display_end}
⏳ Duration: ${_fmt_actual} / ${_fmt_expected} (${_percent}%)
🆔 <b>EventID:</b> ${event_id}"

            log_debug "[$src] Caption prepared (EventID=${event_id}), sending to Telegram..."

            local send_ok=0
            if send_telegram_video "$filepath" "$chat_id" "$tid" "$caption" "$src"; then
                send_ok=1
            elif [ "${_telegram_fail_type:-}" == "TOO_LARGE" ] && is_true "${TELEGRAM_TRANSCODE_FALLBACK:-false}"; then
                # Optional: one smaller re-encode (CPU) when the file exceeds the Bot API limit
                if transcode_for_telegram "$filepath" "$src"; then
                    current_filesize=$(stat -c%s "$filepath" 2>/dev/null || echo 0)
                    if send_telegram_video "$filepath" "$chat_id" "$tid" "$caption" "$src"; then send_ok=1; fi
                fi
            fi

            if [ $send_ok -eq 1 ]; then
                log_debug "[$src] Video sent successfully, msg_id: $SENT_VIDEO_MSG_ID"

                # Recalculate duration after send
                pipe_duration=$(( $(date +%s) - pipe_start ))

                if [ "$run_mode" == "record" ]; then

                    # 5a. FAILURE HANDLING (Partial)
                    if [ "$_status" == "partial" ]; then
                        # Update placeholder to FAILED with DURATION
                        local fail_msg_b64=$(echo "Partial Video (Duration: ${_fmt_actual})" | base64 -w 0)
                        if [ -n "${event_id:-}" ] && [ "$event_id" -ne 0 ]; then
                            db_exec "UPDATE events SET status='FAILED', fail_type='DURATION', message='$fail_msg_b64', duration=$_actual, filesize=$current_filesize, process_sec=$pipe_duration, alert_sent=0 WHERE id=$event_id;"
                        fi
                        trigger_failure_alert "$src" "$start_ts" "$end_ts" "DURATION" "Partial Video (Duration: ${_fmt_actual})" "$run_mode" "$_actual" "$current_filesize" "$pipe_duration"
                    else
                        # 5b. SUCCESS HANDLING & RECOVERY
                        local current_ts2=$(date +%s)
                        local sent_msg_id="${SENT_VIDEO_MSG_ID:-0}"
                        local msg_b64=$(echo "Record Sent" | base64 -w 0)

                        handle_recovery_actions "$src" "$start_ts" "$end_ts"

                        # Update placeholder event with success details
                        db_exec "UPDATE events SET status='SUCCESS', created_at=$current_ts2, msg_id=$sent_msg_id, message='$msg_b64', duration=$_actual, filesize=$current_filesize, process_sec=$pipe_duration, search_text='Record Sent', alert_sent=0 WHERE id=$event_id;"
                        log "[$src] ✅ Success (MsgID: $sent_msg_id, EventID: ${event_id:-unknown}, Size: $current_filesize, Process: ${pipe_duration}s)."
                    fi
                else
                    log "[$src] Sent (Test Mode)."
                fi
                rm -f "$filepath"
            else
                pipe_duration=$(( $(date +%s) - pipe_start ))
                # Update placeholder to FAILED with the precise upload failure type
                local fail_type="${_telegram_fail_type:-TELEGRAM}"
                local fail_reason="Failed to send Video"
                if [ -n "${_telegram_error:-}" ]; then fail_reason="Failed to send Video: ${_telegram_error}"; fi
                local fail_msg_b64=$(echo "$fail_reason" | base64 -w 0)
                if [ -n "${event_id:-}" ] && [ "$event_id" -ne 0 ]; then
                    db_exec "UPDATE events SET status='FAILED', fail_type='$fail_type', message='$fail_msg_b64', duration=$_actual, filesize=$current_filesize, process_sec=$pipe_duration, alert_sent=0 WHERE id=$event_id;"
                fi
                # Keep the validated clip for the next cycle: retry = upload only
                if is_true "${KEEP_FAILED_ON_UPLOAD_FAIL:-true}"; then
                    nice -n 10 mv "$filepath" "$kept_file" 2>/dev/null && log "[$src] 💾 Clip kept for retry: $kept_file"
                fi
                trigger_failure_alert "$src" "$start_ts" "$end_ts" "$fail_type" "$fail_reason" "$run_mode" "$_actual" "$current_filesize" "$pipe_duration"
            fi
        else
            pipe_duration=$(( $(date +%s) - pipe_start ))
            trigger_failure_alert "$src" "$start_ts" "$end_ts" "VALIDATION" "File Check Failed (Size: $current_filesize)" "$run_mode" "0" "$current_filesize" "$pipe_duration"
        fi
    elif [ "$http_code" == "404" ]; then
        trigger_failure_alert "$src" "$start_ts" "$end_ts" "DOWNLOAD" "Frigate 404 (Video Not Found)" "$run_mode" "0" "0" "$pipe_duration"
    elif [ "$http_code" == "408" ]; then
        trigger_failure_alert "$src" "$start_ts" "$end_ts" "DOWNLOAD" "Timeout (Frigate Slow/Down)" "$run_mode" "0" "0" "$pipe_duration"
    elif [ "$http_code" == "000" ]; then
        trigger_failure_alert "$src" "$start_ts" "$end_ts" "DOWNLOAD" "Network Error reaching Frigate (${_dl_error:-curl})" "$run_mode" "0" "0" "$pipe_duration"
    else
        trigger_failure_alert "$src" "$start_ts" "$end_ts" "DOWNLOAD" "HTTP Error $http_code" "$run_mode" "0" "0" "$pipe_duration"
    fi

    rm -f "$filepath"
}

# --- Timelapse rendering ---------------------------------------------------------

# True when the frame-grab render should be used (TIMELAPSE_SEEK=auto|true|false): in the CPU (libx264) mode, because
# decoding only 1 IDR per output frame is far cheaper than decoding the whole stream. TIMELAPSE_SEEK=false keeps the
# single-ffmpeg whole-stream path (every frame decoded; only useful for low speeds where keyframes are too sparse).
seek_mode_enabled() {
    [ "${TIMELAPSE_SEEK:-auto}" != "false" ] || return 1
    [ "$TIMELAPSE_HW" == "cpu" ]
}

# Frame-grab render for the CPU-only libx264 mode. Decoding a whole chunk on the CPU costs ~0.3 s per 4MP HEVC frame
# (GOP 2 s → ~90 min per 6 h block), so instead only the HLS segment holding each output frame is downloaded and its
# FIRST IDR decoded (≈0.3-0.7 s/frame → ≈7-16 CPU-min per 6 h block), piping the raw frames into ONE libx264 encoder.
# Output is exact CFR: frame k = source time k*speed/fps (no GOP jitter). Missing recordings repeat the previous
# frame (keeps the timing). Globals: _seek_ok, _seek_missing (subshell-only; the parent reads "$out.seekstat").
render_chunk_seek() {
    local url="$1" out="$2" w="$3" h="$4" dur="$5"
    local base="${url%/index.m3u8}"
    local bin="${TIMELAPSE_FFMPEG_BIN:-ffmpeg}"
    local fps="$TIMELAPSE_FPS" speed="$TIMELAPSE_SPEED"
    local -a enc=(-c:v libx264 -preset "${X264_PRESET:-veryfast}" -crf "$TIMELAPSE_QUALITY" -pix_fmt yuv420p
                  -g $(( fps * 2 )) -an)
    local frame_bytes=$(( w * h * 3 / 2 ))
    local nframes=$(( dur * fps / speed ))
    local dir
    dir=$(mktemp -d "${TEMP_DIR:?}/seek.XXXXXX") || return 1
    _seek_ok=0; _seek_missing=0
    if ! curl -fsS --max-time 60 -o "$dir/p.m3u8" "$url"; then
        _gen_error="Playlist fetch failed (HTTP)"; rm -rf "$dir"; return 1
    fi
    local init
    init=$(sed -n 's/.*#EXT-X-MAP:URI="\([^"]*\)".*/\1/p' "$dir/p.m3u8")
    if [ -z "$init" ] || ! curl -fsS --max-time 60 -o "$dir/init.mp4" "$base/$init"; then
        _gen_error="Init segment missing (no recordings in this window?)"; rm -rf "$dir"; return 1
    fi
    # segment index: "<start_sec> <name>" from the cumulative EXTINF durations
    awk '/^#EXTINF:/ {sub(/^#EXTINF:/, ""); sub(/,.*/, ""); d = $0 + 0; t0 = s; s += d; next}
         /^[^#]/ {printf "%.3f %s\n", t0, $0}' "$dir/p.m3u8" > "$dir/idx.txt"
    log_debug "[seek] $(wc -l < "$dir/idx.txt") HLS segments, grabbing $nframes frames (${w}x${h}, 1 per $(( speed / fps ))s of source)"

    local fifo="$dir/fifo"
    mkfifo "$fifo"
    nice -n 10 "$bin" -hide_banner -loglevel error -y -f rawvideo -pix_fmt nv12 -s "${w}x${h}" -r "$fps" -i "$fifo" \
        "${enc[@]}" "$out" &
    local enc_pid=$!
    exec 7>"$fifo" || { rm -rf "$dir"; return 1; }
    local k t seg n="" last=""
    for ((k = 0; k < nframes; k++)); do
        [ $(( k % 30 )) -eq 0 ] && touch_heartbeat
        t=$(awk -v k="$k" -v sp="$speed" -v f="$fps" 'BEGIN {printf "%.3f", k * sp / f}')
        seg=$(awk -v t="$t" '$1 <= t { n = $2; next } { exit } END { print n }' "$dir/idx.txt")
        n=0
        if [ -n "$seg" ] && curl -fsS --max-time 60 -o "$dir/seg.m4s" "$base/$seg" 2>/dev/null; then
            cat "$dir/init.mp4" "$dir/seg.m4s" > "$dir/s.mp4"
            timeout 60 "$bin" -hide_banner -loglevel error -skip_frame nokey -i "$dir/s.mp4" -frames:v 1 \
                -vf "scale=${w}:${h}" -f rawvideo -pix_fmt nv12 -y "$dir/frame.raw" >/dev/null 2>&1
            n=$(stat -c %s "$dir/frame.raw" 2>/dev/null || echo 0)
            [ "$n" -ne "$frame_bytes" ] && n=0
        fi
        if [ "$n" -eq "$frame_bytes" ]; then
            cat "$dir/frame.raw" >&7; last="$dir/frame.raw"; _seek_ok=$((_seek_ok + 1))
        elif [ -n "$last" ]; then
            cat "$last" >&7; _seek_missing=$((_seek_missing + 1))
        else
            _seek_missing=$((_seek_missing + 1))     # nothing recorded yet at the start of the chunk
        fi
    done
    exec 7>&-
    local rc=0
    wait "$enc_pid" || rc=$?
    rm -rf "$dir"
    echo "$_seek_ok $_seek_missing $rc" > "$out.seekstat"   # read by the parent (this runs in a subshell)
    [ "$rc" -eq 0 ] && [ "$_seek_ok" -gt 0 ]
}

# Builds the ffmpeg argument list for ONE chunk render according to TIMELAPSE_HW.
# Result is stored in the global array RENDER_ARGS. Input-specific options (reconnect, genpts) are shared.
build_render_args() {
    local url="$1"
    local out="$2"
    local w="$3"
    local h="$4"
    local speed="$TIMELAPSE_SPEED"
    local fmt="${TIMELAPSE_PIXEL_FORMAT:-nv12}"

    local input_opts=(
        -analyzeduration 30M -probesize 30M
        -err_detect ignore_err
        -fflags +genpts+discardcorrupt
        -reconnect 1 -reconnect_at_eof 1 -reconnect_streamed 1 -reconnect_delay_max 5
    )

    RENDER_ARGS=()
    case "$TIMELAPSE_HW" in
        vaapi)
            RENDER_ARGS=(
                "${input_opts[@]}"
                -init_hw_device vaapi=intel:"$VAAPI_DEVICE"
                -hwaccel vaapi -hwaccel_device intel -hwaccel_output_format vaapi
                -filter_hw_device intel
                -i "$url"
                -vf "setpts=PTS/$speed,scale_vaapi=w=${w}:h=${h}:format=$fmt"
                -r "$TIMELAPSE_FPS"
                -c:v h264_vaapi -qp "$TIMELAPSE_QUALITY"
                -an "$out"
            )
            ;;
        cpu)
            # whole-stream path (TIMELAPSE_SEEK=false): every frame is decoded, setpts rewrites the timestamps and
            # -fps_mode cfr picks the frames for an exact TIMELAPSE_FPS stream regardless of the camera GOP length.
            RENDER_ARGS=(
                "${input_opts[@]}"
                -i "$url"
                -vf "setpts=PTS/$speed,scale=${w}:${h}"
                -r "$TIMELAPSE_FPS" -fps_mode cfr
                -c:v libx264 -preset "${X264_PRESET:-veryfast}" -crf "$TIMELAPSE_QUALITY" -pix_fmt yuv420p
                -g $(( TIMELAPSE_FPS * 2 ))
                -an "$out"
            )
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# Generates timelapse by concatenating HLS chunks rendered with the detected hardware encoder
# Features: Dynamic Resolution, Segment parsing, Chunking, Auto-Resume & Smart Jump, Heartbeat while rendering
# Returns: 0=success, 1=fail
generate_timelapse_video() {
    local camera_name="$1"
    local start_ts="$2"
    local end_ts="$3"
    local output_file="$4"

    local job_temp_dir="${TEMP_DIR}/timelapse_${camera_name}_${start_ts}"
    mkdir -p "$job_temp_dir"

    local concat_list="$job_temp_dir/concat_list.txt"
    local ffmpeg_log="$job_temp_dir/ffmpeg_err.log"
    local cursor=$start_ts
    local count=1
    local success=0
    local chunk_sec=${TIMELAPSE_CHUNK_SIZE_SEC:-3600}

    _gen_error=""
    _had_crash="false"

    log "[$camera_name] Processing Timelapse: $(date -d @$start_ts '+%H:%M') -> $(date -d @$end_ts '+%H:%M') (Speed: x$TIMELAPSE_SPEED, Encoder: $TIMELAPSE_HW)"

    local init_url="${FRIGATE_HOST}/vod/${camera_name}/start/${start_ts}/end/${end_ts}/index.m3u8"

    # [Ops] 1A. MEASURE RESOLUTION
    log_debug "[$camera_name] Measuring video stream resolution..."
    local res=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 "$init_url" 2>/dev/null | head -n 1)

    if [ -z "$res" ] || ! echo "$res" | grep -qE '^[0-9]+x[0-9]+$'; then
        res="1920x1080"
    fi
    local hw_w=$(echo "$res" | cut -d'x' -f1)
    local hw_h=$(echo "$res" | cut -d'x' -f2)
    log_debug "[$camera_name] Scale template locked at: ${hw_w}x${hw_h}"

    # [Ops] 1B. MEASURE SEGMENT DURATION
    log_debug "[$camera_name] Measuring HLS segment duration..."
    local target_dur=$(curl -s --max-time 15 "$init_url" | grep -m1 "#EXT-X-TARGETDURATION" | cut -d':' -f2 | tr -d '\r')
    if [ -z "$target_dur" ] || ! echo "$target_dur" | grep -qE '^[0-9]+$'; then
        target_dur=10
    fi
    local blind_jump_sec=$target_dur
    log_debug "[$camera_name] Dynamic Blind Jump step locked at: ${blind_jump_sec}s"

    # Render parts
    while [ "$cursor" -lt "$end_ts" ]; do
        if [ "$cursor" -ge "$((end_ts - target_dur))" ]; then
            log_debug "[$camera_name] Reached the end zone. Breaking loop."
            break
        fi

        # Calculate target for this specific chunk (1-hour max to bypass Frigate API limits)
        local current_target=$((cursor + chunk_sec))
        if [ "$current_target" -gt "$end_ts" ]; then
            current_target=$end_ts
        fi

        local chunk_file="$job_temp_dir/part_${count}.mp4"
        local url="${FRIGATE_HOST}/vod/${camera_name}/start/${cursor}/end/${current_target}/index.m3u8"

        log_debug "[$camera_name] Processing chunk $count: $cursor -> $current_target"

        if ! build_render_args "$url" "$chunk_file" "$hw_w" "$hw_h"; then
            _gen_error="No usable encoder (TIMELAPSE_HW=$TIMELAPSE_HW)"
            break
        fi

        # Run in the background so the Docker heartbeat keeps beating during long renders
        touch_heartbeat
        if seek_mode_enabled; then
            # frames decoded on the CPU: frame-grab render (1 segment + 1 IDR per output frame)
            ( render_chunk_seek "$url" "$chunk_file" "$hw_w" "$hw_h" $(( current_target - cursor )) ) >> "$ffmpeg_log" 2>&1 &
            local ff_pid=$!
            wait_with_heartbeat "$ff_pid"
            local exit_code=$?
            if [ -f "$chunk_file.seekstat" ]; then
                local grab_ok grab_missing
                read -r grab_ok grab_missing _ < "$chunk_file.seekstat"
                rm -f "$chunk_file.seekstat"
                log "INFO: [$camera_name] chunk $count frame grab: frames=$grab_ok repeated(gaps)=$grab_missing"
            fi
        else
            nice -n 10 timeout "${TIMELAPSE_CHUNK_TIMEOUT_SEC:-3600}" "$TIMELAPSE_FFMPEG_BIN" -y -v warning \
                "${RENDER_ARGS[@]}" >> "$ffmpeg_log" 2>&1 &
            local ff_pid=$!
            wait_with_heartbeat "$ff_pid"
            local exit_code=$?
        fi

        local partial_dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$chunk_file" 2>/dev/null || echo 0)
        partial_dur=$(printf "%.0f" "$partial_dur" 2>/dev/null || echo 0)

        if [ $exit_code -eq 0 ] && [ "$partial_dur" -gt 0 ]; then
            echo "file '$chunk_file'" >> "$concat_list"
            log_debug "[$camera_name] Chunk $count reached its target smoothly (${partial_dur}s output)."
            cursor=$current_target
        else
            if [ "$partial_dur" -gt 0 ]; then
                echo "file '$chunk_file'" >> "$concat_list"
                local processed_source=$(( partial_dur * TIMELAPSE_SPEED ))
                log "[$camera_name] ⚠️ Crash at chunk $count. Saved ${partial_dur}s. Resuming next chunk from +${processed_source}s."
                cursor=$(( cursor + processed_source + (target_dur / 2) ))
                _had_crash="true"
                if [ -z "$_gen_error" ]; then _gen_error="Recovered mid-stream crash"; fi
            else
                local space_status=$(df -h "$TEMP_DIR" | tail -1)
                log "[$camera_name] ⚠️ Chunk $count failed immediately (Bad Segment). Smart jumping +${blind_jump_sec}s. TEMP: $space_status."
                cursor=$(( cursor + blind_jump_sec ))
                _had_crash="true"
                if [ -z "$_gen_error" ]; then _gen_error="Chunk failed: $(tail -n 1 "$ffmpeg_log" 2>/dev/null | cut -c1-120)"; fi
            fi
        fi
        count=$((count + 1))
    done

    # Concatenate all processed chunks into final file
    if [ -f "$concat_list" ] && [ -s "$concat_list" ]; then
        log "[$camera_name] Concatenating timelapse parts..."
        nice -n 10 timeout 600 ffmpeg -y -v error -f concat -safe 0 -i "$concat_list" -c copy -movflags +faststart "$output_file" >> "$ffmpeg_log" 2>&1
        if [ $? -eq 0 ]; then
            success=1
        else
             local log_tail=$(tail -n 2 "$ffmpeg_log" | tr '\n' ' ')
             _gen_error="Concat Fail: ${log_tail:0:100}"
        fi
    else
         if [ -z "$_gen_error" ]; then _gen_error="All chunks failed"; fi
         if [ -s "$ffmpeg_log" ]; then _gen_error="$_gen_error: $(tail -n 1 "$ffmpeg_log" | cut -c1-120)"; fi
    fi

    rm -rf "$job_temp_dir"

    if [ $success -eq 1 ]; then return 0; else return 1; fi
}

execute_timelapse_pipeline() {
    local cam_name="$1"
    local src="$2"
    local start_ts="$3"
    local end_ts="$4"
    local run_mode="$5"
    local original_tid="$6"
    local chat_id="$7"

    # [Dashboard Update] Start timer
    local pipe_start=$(date +%s)
    _pipe_did_work=0

    # [LOGGING] Add detailed START log to match Record pipeline
    log_debug "[$src] execute_timelapse_pipeline START: $(date -d @$start_ts '+%Y-%m-%d %H:%M') - $(date -d @$end_ts '+%H:%M')"

    # 0. HARDWARE ENCODER GATE (hardware-only by default, see TIMELAPSE_ALLOW_CPU)
    if [ "$TIMELAPSE_HW" == "none" ]; then
        log "[$src] ⛔ Timelapse skipped: no hardware encoder available (TIMELAPSE_ALLOW_CPU=false)."
        return 1
    fi

    # 1. SETUP & IDENTIFICATION
    local target_tid="${TIMELAPSE_THREAD_ID:-$original_tid}"

    # DB Check #1: Prevent duplicate processing if already successful
    if [ "$run_mode" == "timelapse" ]; then
        local exists=$(db_count "SELECT count(*) FROM events WHERE camera='$src' AND start_ts=$start_ts AND end_ts=$end_ts AND type='TIMELAPSE' AND status='SUCCESS';")
        if [ "$exists" -gt 0 ]; then return 0; fi
    fi

    # 2. CORE GATEKEEPER CHECK
    # Reset gatekeeper globals
    _had_crash="false"
    _gatekeeper_fail="false"
    _gatekeeper_reason=""
    _gatekeeper_prev_alert_sent=1

    if ! check_source_gatekeeper "$src" "$start_ts" "$end_ts" "timelapse"; then
        # [FIX] If gatekeeper blocked but needs first-time alert, send it
        if [ "$_gatekeeper_fail" == "true" ] && [ "$_gatekeeper_prev_alert_sent" -eq 0 ]; then
            local pipe_duration=$(( $(date +%s) - pipe_start ))
            trigger_failure_alert "$src" "$start_ts" "$end_ts" "DOWNLOAD" "$_gatekeeper_reason" "$run_mode" "0" "0" "$pipe_duration"
        fi
        return 1
    fi

    local date_str=$(date -d @$start_ts '+%Y%m%d_%H%M')
    local filename="timelapse_${src}_${date_str}.mp4"
    local filepath="$TEMP_DIR/$filename"
    local kept_file="$KEEP_FAILED_DIR/$filename"
    local display_date=$(date -d @$start_ts '+%Y-%m-%d')
    local display_start=$(date -d @$start_ts '+%H:%M')
    local display_end=$(date -d @$end_ts '+%H:%M')
    local pipeline_success=0
    local cam_html
    cam_html=$(html_escape "$cam_name")

    # 2b. RE-USE A KEPT FILE from a previous failed upload (no re-render needed)
    local gen_status=1
    _pipe_did_work=1
    if [ -s "$kept_file" ]; then
        log "[$src] ♻️ Re-using kept timelapse from previous failed upload ($(stat -c%s "$kept_file") bytes)"
        nice -n 10 mv "$kept_file" "$filepath"
        gen_status=0
    else
        # 3. GENERATE VIDEO (Render)
        # _gen_error variable is populated inside this function on failure
        generate_timelapse_video "$src" "$start_ts" "$end_ts" "$filepath"
        gen_status=$?
    fi

    if [ $gen_status -eq 0 ]; then

        local current_filesize=$(stat -c%s "$filepath" 2>/dev/null || echo 0)

        # 4. CHECK DURATION & STATUS
        local total_real_seconds=$(( end_ts - start_ts ))
        local speed=${TIMELAPSE_SPEED:-60}
        local expected_duration=$(( total_real_seconds / speed ))

        check_duration_and_status "$src" "$filepath" "$expected_duration" "$start_ts" "$end_ts"

        if [ "$_status" == "skip" ]; then
            rm -f "$filepath"
            return 1 # Fail status required for retry loop
        fi

        # Prepare DB placeholder so we can include EventID in the caption
        local current_ts=$(date +%s)
        local placeholder_msg_b64=$(echo "Pending" | base64 -w 0)
        local insert_sql="INSERT INTO events (camera, type, status, start_ts, end_ts, created_at, message, msg_id, duration, filesize, process_sec, search_text, alert_sent) VALUES ('$src', 'TIMELAPSE', 'PENDING', $start_ts, $end_ts, $current_ts, '$placeholder_msg_b64', 0, 0, 0, 0, 'Timelapse Pending', 0); SELECT last_insert_rowid();"
        local event_id=$(sqlite3 -cmd ".timeout $DB_TIMEOUT_MS" "$DB_FILE" "$insert_sql")
        event_id=${event_id:-0}

        # 5. SEND TELEGRAM (include EventID in caption)  [cam_name is HTML-escaped]
        local total_hours=$(( total_real_seconds / 3600 ))
        local caption="🎞️ <b>TIMELAPSE (${total_hours} h)</b>
📷 ${cam_html}
📅 $display_date
⏰ $display_start - $display_end
⏩ Speed: x$speed
⏳ Duration: ${_fmt_actual} / ${_fmt_expected} (${_percent}%)
🆔 <b>EventID:</b> ${event_id}"

        local send_ok=0
        if send_telegram_video "$filepath" "$chat_id" "$target_tid" "$caption" "$src"; then
            send_ok=1
        elif [ "${_telegram_fail_type:-}" == "TOO_LARGE" ] && is_true "${TELEGRAM_TRANSCODE_FALLBACK:-false}"; then
            if transcode_for_telegram "$filepath" "$src"; then
                current_filesize=$(stat -c%s "$filepath" 2>/dev/null || echo 0)
                if send_telegram_video "$filepath" "$chat_id" "$target_tid" "$caption" "$src"; then send_ok=1; fi
            fi
        fi

        if [ $send_ok -eq 1 ]; then
            # Recalculate duration after send
            local pipe_duration=$(( $(date +%s) - pipe_start ))

            if [ "$run_mode" == "timelapse" ]; then

                # 5a. FAILURE HANDLING (Partial)
                if [ "$_status" == "partial" ]; then
                        local final_fail_type="DURATION"
                        local final_reason="Partial Timelapse (Duration: ${_fmt_actual})"

                        if [ "$_had_crash" == "true" ]; then
                            final_fail_type="CRASH_PARTIAL"
                            if [ -n "${_gen_error:-}" ]; then
                                final_reason="Crashed midway: ${_gen_error}. Result: ${_fmt_actual}"
                            else
                                final_reason="Crashed/Aborted midway. Result: ${_fmt_actual}"
                            fi
                        fi

                        if [ -n "${event_id:-}" ] && [ "$event_id" -ne 0 ]; then
                            local fail_msg_b64=$(echo "$final_reason" | base64 -w 0)
                            db_exec "UPDATE events SET status='FAILED', fail_type='$final_fail_type', message='$fail_msg_b64', duration=$_actual, filesize=$current_filesize, process_sec=$pipe_duration, alert_sent=0 WHERE id=$event_id;"
                        fi

                        trigger_failure_alert "$src" "$start_ts" "$end_ts" "$final_fail_type" "$final_reason" "$run_mode" "$_actual" "$current_filesize" "$pipe_duration"
                        pipeline_success=0
                else
                    # 5b. SUCCESS HANDLING & RECOVERY
                    local current_ts2=$(date +%s)
                    local sent_msg_id="${SENT_VIDEO_MSG_ID:-0}"
                    local msg_b64=$(echo "Timelapse Sent" | base64 -w 0)

                    handle_recovery_actions "$src" "$start_ts" "$end_ts"

                    # Update placeholder event with success details
                    if [ -n "${event_id:-}" ] && [ "$event_id" -ne 0 ]; then
                        db_exec "UPDATE events SET status='SUCCESS', created_at=$current_ts2, msg_id=$sent_msg_id, message='$msg_b64', duration=$_actual, filesize=$current_filesize, process_sec=$pipe_duration, search_text='Timelapse Sent', alert_sent=0 WHERE id=$event_id;"
                    else
                        # Fallback insert if placeholder missing
                        db_exec "INSERT INTO events (camera, type, status, start_ts, end_ts, created_at, message, msg_id, duration, filesize, process_sec, search_text, alert_sent) VALUES ('$src', 'TIMELAPSE', 'SUCCESS', $start_ts, $end_ts, $current_ts2, '$msg_b64', $sent_msg_id, $_actual, $current_filesize, $pipe_duration, 'Timelapse Sent', 0);"
                    fi
                    log "[$src] ✅ Timelapse Success (MsgID: $sent_msg_id, EventID: ${event_id:-unknown}, Size: $current_filesize, Process: ${pipe_duration}s)."
                    pipeline_success=1
                fi
            else
                log "[$src] Timelapse Sent (Test Mode)."
                pipeline_success=1
            fi
            rm -f "$filepath"
        else
            local pipe_duration=$(( $(date +%s) - pipe_start ))
            # Update placeholder to failed with the precise upload failure type
            local fail_type="${_telegram_fail_type:-TELEGRAM}"
            local fail_reason="Failed to send Timelapse"
            if [ -n "${_telegram_error:-}" ]; then fail_reason="Failed to send Timelapse: ${_telegram_error}"; fi
            local fail_msg_b64=$(echo "$fail_reason" | base64 -w 0)
            if [ -n "${event_id:-}" ] && [ "$event_id" -ne 0 ]; then
                db_exec "UPDATE events SET status='FAILED', fail_type='$fail_type', message='$fail_msg_b64', filesize=$current_filesize, process_sec=$pipe_duration, alert_sent=0 WHERE id=$event_id;"
            fi
            # Keep the rendered timelapse for the next cycle: retry = upload only
            if is_true "${KEEP_FAILED_ON_UPLOAD_FAIL:-true}"; then
                nice -n 10 mv "$filepath" "$kept_file" 2>/dev/null && log "[$src] 💾 Timelapse kept for retry: $kept_file"
            fi
            trigger_failure_alert "$src" "$start_ts" "$end_ts" "$fail_type" "$fail_reason" "$run_mode" "$_actual" "$current_filesize" "$pipe_duration"
            pipeline_success=0
        fi

    else
        # Handle FAIL code (1) or others
        local pipe_duration=$(( $(date +%s) - pipe_start ))
        # [Ops] Use the captured error detail from _gen_error instead of generic message
        local fail_reason="${_gen_error:-Failed to generate Timelapse}"
        trigger_failure_alert "$src" "$start_ts" "$end_ts" "RENDER" "$fail_reason" "$run_mode" "0" "0" "$pipe_duration"
        pipeline_success=0
    fi

    rm -f "$filepath"

    if [ $pipeline_success -eq 1 ]; then return 0; else return 1; fi
}
