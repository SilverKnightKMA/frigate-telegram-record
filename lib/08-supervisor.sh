#!/bin/bash

# ==============================================================================
# SUPERVISOR MODULE (MODE=all)
# Purpose: run record + timelapse + web dashboard as child processes of ONE container.
#
#  - each child is the regular app.sh with its own MODE (so lock file, TEMP_DIR, heartbeat and
#    log prefix are per-daemon, exactly like the former 3-container deployment)
#  - the web dashboard is served by waitress (production WSGI) from /app/web
#  - a child that exits is restarted with a growing delay (10s … 5min); SIGTERM/SIGINT to the
#    supervisor is forwarded to all children so `docker stop` is graceful
# ==============================================================================

declare -A SUP_PIDS
declare -A SUP_RESTARTS

supervisor_start_child() {
    local name="$1"
    shift
    "$@" &
    SUP_PIDS[$name]=$!
    log "[supervisor] started '$name' (pid ${SUP_PIDS[$name]})"
}

# Spawns one logical service as a background child (arrays keep values with spaces intact)
supervisor_spawn() {
    local name="$1"
    case "$name" in
        record)
            supervisor_start_child "$name" env MODE=record TEMP_DIR="${TEMP_DIR_BASE}_record" bash /app/app.sh ;;
        timelapse)
            supervisor_start_child "$name" env MODE=timelapse TEMP_DIR="${TEMP_DIR_BASE}_timelapse" bash /app/app.sh ;;
        web)
            supervisor_start_child "$name" env TZ="$TZ" DB_FILE="$DB_FILE" WEB_HOST="$WEB_HOST" WEB_PORT="$WEB_PORT" \
                WEB_THREADS="$WEB_THREADS" WEB_TOKEN="$WEB_TOKEN" bash /app/web/run_web.sh ;;
    esac
}

# Restarts every child that is no longer alive; returns the number of restarts performed
supervisor_reap() {
    local restarted=0
    local name pid rc
    for name in "${!SUP_PIDS[@]}"; do
        pid=${SUP_PIDS[$name]}
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" 2>/dev/null
            rc=$?
            SUP_RESTARTS[$name]=$(( ${SUP_RESTARTS[$name]:-0} + 1 ))
            local delay=$(( ${SUP_RESTARTS[$name]} * 10 ))
            [ "$delay" -gt 300 ] && delay=300
            log "[supervisor] ⚠️ child '$name' exited (code $rc). Restart #$${SUP_RESTARTS[$name]} in ${delay}s..."
            update_service_status "ERROR" "child '$name' exited (code $rc), restarting in ${delay}s"
            smart_wait "$delay"
            supervisor_spawn "$name"
            restarted=$((restarted + 1))
        fi
    done
    return $restarted
}

supervisor_shutdown() {
    log "[supervisor] Shutdown requested. Stopping children..."
    update_service_status "STOPPING" "Supervisor shutting down"
    local name pid
    for name in "${!SUP_PIDS[@]}"; do
        pid=${SUP_PIDS[$name]}
        kill -TERM "$pid" 2>/dev/null
    done
    # give children up to 20s to clean up, then force
    local waited=0
    while [ "$waited" -lt 20 ]; do
        local alive=0
        for name in "${!SUP_PIDS[@]}"; do
            kill -0 "${SUP_PIDS[$name]}" 2>/dev/null && alive=1
        done
        [ "$alive" -eq 0 ] && break
        sleep 1
        waited=$((waited + 1))
    done
    for name in "${!SUP_PIDS[@]}"; do
        kill -KILL "${SUP_PIDS[$name]}" 2>/dev/null
    done
    rm -f "$LOCK_FILE"
    log "[supervisor] Shutdown complete."
    exit 0
}

run_supervisor() {
    log ">>> STARTING ALL-IN-ONE SUPERVISOR (record + timelapse + web) <<<"
    log "[supervisor] record TEMP_DIR=${TEMP_DIR_BASE}_record | timelapse TEMP_DIR=${TEMP_DIR_BASE}_timelapse | web ${WEB_HOST}:${WEB_PORT}"
    trap supervisor_shutdown SIGTERM SIGINT

    update_service_status "RUNNING" "Supervisor: record + timelapse + web"

    local name
    for name in record timelapse web; do
        supervisor_spawn "$name"
        SUP_RESTARTS[$name]=0
    done

    # Reset restart counters after a child has been stable for 1 hour
    local last_reset=$(date +%s)
    while true; do
        touch_heartbeat
        wait -n 2>/dev/null
        supervisor_reap
        local now=$(date +%s)
        if [ $(( now - last_reset )) -gt 3600 ]; then
            for name in "${!SUP_RESTARTS[@]}"; do SUP_RESTARTS[$name]=0; done
            last_reset=$now
        fi
    done
}
