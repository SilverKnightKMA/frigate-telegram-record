# syntax=docker/dockerfile:1.7
# ==============================================================================
# frigate-telegram-record — all-in-one image (record + timelapse + web dashboard)
#
# ffmpeg + ffprobe 7.1.x with NVENC/NVDEC, VAAPI and libx264 come from a PREBUILT image:
# docker/ffmpeg-hw.Dockerfile, built once per version (~15 min) and published as
# ghcr.io/silverknightkma/ffmpeg-hw:<ffmpeg>-<headers>. nv-codec-headers 12.1.x = NVENC API 12.1,
# the maximum supported by the NVIDIA 535 driver. Bump the build-arg FFMPEG_HW_IMAGE to switch
# versions (e.g. after a driver upgrade to 580+). The distro ffmpeg is NOT installed (no NVENC,
# ~600 MB of llvm/mesa deps).
#
# Runtime: Debian slim (glibc is REQUIRED for the NVIDIA driver libraries; Alpine/musl cannot
# load libcuda/libnvidia-encode). libva2 + the Intel media driver provide VAAPI on iGPU hosts,
# python3 + waitress serve the web dashboard, the bash pipeline runs record + timelapse in one
# container (MODE=all).
# ==============================================================================
ARG DEBIAN_IMAGE=debian:bookworm-slim
ARG FFMPEG_HW_IMAGE=ghcr.io/silverknightkma/ffmpeg-hw:7.1.6-n12.1.14.1

# Prebuilt ffmpeg/ffprobe (see docker/ffmpeg-hw.Dockerfile). ARG expansion in FROM is official.
FROM ${FFMPEG_HW_IMAGE} AS ffmpeg-hw

FROM ${DEBIAN_IMAGE}
ARG TARGETARCH
ARG DEBIAN_FRONTEND=noninteractive
LABEL org.opencontainers.image.source="https://github.com/SilverKnightKMA/frigate-telegram-record" \
      org.opencontainers.image.description="Frigate → Telegram clip recorder, timelapse renderer and web dashboard (all-in-one, VAAPI/NVENC hardware encoding)"

# bash pipeline + web dashboard (python3/flask/waitress from apt, no pip). jq parses Telegram JSON.
# libva2 + vainfo probe VAAPI; intel-media-va-driver-non-free (VAAPI for Intel iGPU) lives in the
# non-free component and only exists on amd64, so it is installed only there.
RUN set -eux; \
    if [ "$TARGETARCH" = "amd64" ]; then \
        sed -i 's/^Components: main$/Components: main non-free non-free-firmware/' /etc/apt/sources.list.d/debian.sources; \
    fi; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        bash curl ca-certificates coreutils file jq sqlite3 tzdata libva2 libva-drm2 vainfo \
        python3 python3-flask python3-waitress; \
    if [ "$TARGETARCH" = "amd64" ]; then apt-get install -y --no-install-recommends intel-media-va-driver-non-free; fi; \
    rm -rf /var/lib/apt/lists/*

ENV HEARTBEAT_MAX_AGE_SEC=300 \
    DATA_DIR=/app/data \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY --from=ffmpeg-hw /usr/local/bin/ffmpeg /usr/local/bin/ffmpeg
COPY --from=ffmpeg-hw /usr/local/bin/ffprobe /usr/local/bin/ffprobe
# The NVENC binary of the app (FFMPEG_NVENC_BIN) is this same ffmpeg
RUN ln -s /usr/local/bin/ffmpeg /usr/local/bin/ffmpeg-nvenc
COPY lib/ /app/lib/
COPY web/ /app/web/
COPY app.sh healthcheck.sh /app/
RUN chmod +x /app/app.sh /app/healthcheck.sh /app/web/run_web.sh /app/lib/*.sh && mkdir -p /app/data /app/config

HEALTHCHECK --interval=60s --timeout=10s --start-period=180s --retries=3 CMD ["/bin/bash", "/app/healthcheck.sh"]
ENTRYPOINT ["/bin/bash", "/app/app.sh"]
