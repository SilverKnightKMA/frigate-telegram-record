#!/bin/bash
# Local functional test for the RECORD_SOURCE=disk path (needs ffmpeg/ffprobe; no sqlite3 needed).
set -u
cd "$(dirname "$0")/.." || exit 1
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export TEMP_DIR="$W/tmp"; mkdir -p "$TEMP_DIR"
export MODE=record BOT_TOKEN="123456:TEST-TOKEN" CAMERAS="Cam D|camd|0|-100123" DATA_DIR="$W/data" TEMP_DIR_BASE="$W/tmp" KEEP_FAILED_DIR="$W/keep" FRIGATE_HOST="http://127.0.0.1:9"
export RECORDINGS_DIR="$W/rec" RECORDINGS_TZ=UTC PADDING_SEC=0 DOWNLOAD_MAX_SEC=120 DEBUG=true
for lib in 01-config 02-utils 06-pipelines; do source "lib/$lib.sh"; done
PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ✔ $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  ✘ $1"; }
check() { if [ "$2" == "$3" ]; then ok "$1 ($3)"; else fail "$1: expected [$2] got [$3]"; fi; }

BASE=$(( $(date +%s) / 3600 * 3600 ))       # top of the current hour (UTC)
D=$(TZ=UTC date -d "@$BASE" '+%Y-%m-%d'); H=$(TZ=UTC date -d "@$BASE" '+%H')
mkdir -p "$RECORDINGS_DIR/$D/$H/camd" "$RECORDINGS_DIR/$D/$H/camv"
# 3 × 4 s segments named like Frigate (<MM.SS>.mp4): generate with %02d, then rename 00.00 / 00.04 / 00.08
mksegs() { # mksegs <outdir> [extra ffmpeg args]
  local od="$1"; shift; mkdir -p "$od/raw"
  ffmpeg -v error -y -f lavfi -i testsrc=size=320x240:rate=15 "$@" -t 12 -c:v libx264 -pix_fmt yuv420p -g 15 \
    -f segment -segment_time 4 -reset_timestamps 1 "$od/raw/%02d.mp4"
  local i=0; for f in "$od"/raw/*.mp4; do mv "$f" "$(printf '%s/%02d.%02d.mp4' "$od" $(( i * 4 / 60 )) $(( i * 4 % 60 )))"; i=$(( i + 1 )); done
  rmdir "$od/raw"
}
mksegs "$RECORDINGS_DIR/$D/$H/camd" -f lavfi -i sine=frequency=440:sample_rate=16000 -c:a aac -ac 1
mksegs "$RECORDINGS_DIR/$D/$H/camv" -an
echo "segments: $(ls "$RECORDINGS_DIR/$D/$H/camd" | tr '\n' ' ')"

echo "== playlist builder"
N=$(build_recordings_playlist camd $((BASE + 2)) $((BASE + 10)) "$W/l.txt")
check "entries (3 segments overlap 2-10s)" 3 "$N"
check "inpoint on first entry" "inpoint 2" "$(sed -n 2p "$W/l.txt")"
check "outpoint on last entry" "outpoint 2" "$(tail -n 1 "$W/l.txt")"
N=$(build_recordings_playlist camd $((BASE + 5)) $((BASE + 8)) "$W/l2.txt")
# 4 s fixture segments: the 12 s overlap margin keeps 00.00 (inpoint beyond its end → ffmpeg skips it)
check "entries (5-8s: 00.00 kept by margin + 00.04)" 2 "$N"
check "inpoint on first entry" "inpoint 5" "$(sed -n 2p "$W/l2.txt")"
check "outpoint on last entry" "outpoint 4" "$(tail -n 1 "$W/l2.txt")"
N=$(build_recordings_playlist camd $((BASE + 3600 + 100)) $((BASE + 3600 + 160)) "$W/l3.txt")
check "empty window → 0" 0 "$N"

echo "== audio health"
check "healthy (aac)" 0 "$(audio_track_healthy "$RECORDINGS_DIR/$D/$H/camd/00.00.mp4"; echo $?)"
check "no audio track" 1 "$(audio_track_healthy "$RECORDINGS_DIR/$D/$H/camv/00.00.mp4"; echo $?)"
check "missing file" 1 "$(audio_track_healthy "$W/nope.mp4"; echo $?)"

echo "== download_clip_disk"
check "mode auto → disk when dir exists" disk "$(RECORD_SOURCE=auto record_source_mode)"
check "mode auto → frigate when dir missing" frigate "$(RECORDINGS_DIR=/nonexistent record_source_mode)"
check "mode frigate" frigate "$(RECORD_SOURCE=frigate record_source_mode)"
CODE=$(download_clip_disk camd $((BASE + 2)) $((BASE + 10)) "$W/o1.mp4" > "$W/o1.log" 2>&1; cat "$W/o1.log" >/dev/null; )
CODE=$(download_clip_disk camd $((BASE + 2)) $((BASE + 10)) "$W/o1.mp4" 2>&1 | tail -n 1)
check "status 200 (audio cam)" 200 "$CODE"
# window 2-10 s: with -c copy the cut lands on the next keyframe/packet (same overshoot semantics as Frigate's export)
check "duration >= 8s (no loss)" 1 "$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$W/o1.mp4" | awk '{d=$1; print (d>=7.9 && d<13) ? 1 : 0}')"
check "audio kept (aac)" "aac" "$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$W/o1.mp4")"
check "video copied (h264)" "h264" "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$W/o1.mp4")"
CODE=$(download_clip_disk camv $((BASE + 2)) $((BASE + 10)) "$W/o2.mp4" 2>&1 | tail -n 1)
check "status 200 (video-only cam)" 200 "$CODE"
check "no audio stream for video-only cam" "" "$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$W/o2.mp4")"
CODE=$(RECORD_AUDIO=drop download_clip_disk camd $((BASE + 2)) $((BASE + 10)) "$W/o3.mp4" 2>&1 | tail -n 1)
check "RECORD_AUDIO=drop → 200" 200 "$CODE"
check "audio dropped" "" "$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$W/o3.mp4")"
CODE=$(download_clip_disk camd $((BASE + 3600 + 100)) $((BASE + 3600 + 160)) "$W/o4.mp4" 2>&1 | tail -n 1)
check "no segments → 404" 404 "$CODE"
check "no file left" 0 "$(ls "$W"/o4.mp4 2>/dev/null | wc -l)"
check "temp cleaned (no concat lists/logs)" 0 "$(ls "$TEMP_DIR" | grep -c concat)"
echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
