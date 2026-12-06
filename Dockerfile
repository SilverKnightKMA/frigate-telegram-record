# syntax=docker/dockerfile:1.7
# ==============================================================================
# frigate-telegram-record — all-in-one image (record + timelapse + web dashboard)
#
# Alpine. ffmpeg + ffprobe come straight from apk (6.1: libx264, H.264/HEVC, HLS fMP4, VAAPI):
# no custom ffmpeg build is needed because the timelapse decodes ONE keyframe per output frame
# (frame-grab render) and encodes with libx264 on the CPU (~7 CPU-min per 6 h block per camera at
# x600). NVIDIA NVENC/NVDEC is not supported: the NVIDIA driver libraries are glibc-only and do not
# load on musl, and on a GRID P4 vGPU they brought no benefit over x264 (measured, see README).
#
# VAAPI (Intel iGPU) stays optional: libva-utils (vainfo) probes the device, intel-media-driver (iHD)
# is only published for amd64. python3 + waitress serve the web dashboard; setpriv drops to
# PUID/PGID; the bash pipeline runs record + timelapse in one container (MODE=all).
# ==============================================================================
ARG ALPINE_IMAGE=alpine:3.21
FROM ${ALPINE_IMAGE}
ARG TARGETARCH
LABEL org.opencontainers.image.source="https://github.com/SilverKnightKMA/frigate-telegram-record" \
      org.opencontainers.image.description="Frigate → Telegram clip recorder, timelapse renderer and web dashboard (all-in-one; CPU-only by default, optional Intel VAAPI)"

RUN apk add --no-cache \
        bash \
        ca-certificates \
        coreutils \
        curl \
        ffmpeg \
        file \
        jq \
        libva-utils \
        python3 \
        py3-flask \
        py3-waitress \
        setpriv \
        sqlite \
        tzdata \
    && if [ "$TARGETARCH" = "amd64" ]; then apk add --no-cache intel-media-driver intel-gmmlib; fi

ENV HEARTBEAT_MAX_AGE_SEC=300 \
    DATA_DIR=/app/data \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY lib/ /app/lib/
COPY web/ /app/web/
COPY app.sh healthcheck.sh /app/
RUN chmod +x /app/app.sh /app/healthcheck.sh /app/web/run_web.sh /app/lib/*.sh && mkdir -p /app/data /app/config

HEALTHCHECK --interval=60s --timeout=10s --start-period=180s --retries=3 CMD ["/bin/bash", "/app/healthcheck.sh"]
ENTRYPOINT ["/bin/bash", "/app/app.sh"]
