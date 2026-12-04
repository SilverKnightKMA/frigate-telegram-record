#!/bin/bash
# ==============================================================================
# Docker HEALTHCHECK
# Checks that every daemon expected for the running MODE has refreshed its heartbeat recently.
#   MODE=record            → .heartbeat_record
#   MODE=timelapse         → .heartbeat_timelapse
#   MODE=all               → .heartbeat_record AND .heartbeat_timelapse (web is restarted by the supervisor)
#   test / test_timelapse  → short-lived, always healthy
# Heartbeats are refreshed every HEARTBEAT_TOUCH_SEC while a daemon waits on ffmpeg/curl children,
# and at least every HEARTBEAT_INTERVAL_SEC while sleeping, so a stale file means a real hang.
# ==============================================================================
DATA_DIR="${DATA_DIR:-/app/data}"
MAX_AGE="${HEARTBEAT_MAX_AGE_SEC:-300}"
MODE="${MODE:-record}"

case "$MODE" in
    test|test_timelapse) echo "healthcheck: $MODE is a one-shot mode"; exit 0 ;;
    record) expected="record" ;;
    timelapse) expected="timelapse" ;;
    all) expected="record timelapse" ;;
    *) expected="" ;;
esac

now=$(date +%s)
status=0
for m in $expected; do
    hb="$DATA_DIR/.heartbeat_${m}"
    if [ ! -f "$hb" ]; then
        echo "healthcheck: no heartbeat for '$m' yet ($hb)"
        status=1
        continue
    fi
    mt=$(stat -c %Y "$hb" 2>/dev/null || echo 0)
    age=$(( now - mt ))
    if [ "$age" -gt "$MAX_AGE" ]; then
        echo "healthcheck: daemon '$m' heartbeat is ${age}s old (max ${MAX_AGE}s)"
        status=1
    else
        echo "healthcheck: '$m' ok (${age}s)"
    fi
done
exit $status
