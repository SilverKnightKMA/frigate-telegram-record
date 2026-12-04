# syntax=docker/dockerfile:1.7
# ==============================================================================
# ffmpeg-hw — ffmpeg 7.1.x + ffprobe with NVENC/NVDEC, VAAPI and libx264 (glibc, Debian),
# built once and reused by frigate-telegram-record.
#
#   docker build -f docker/ffmpeg-hw.Dockerfile -t ghcr.io/silverknightkma/ffmpeg-hw:7.1.6-n12.1.14.1 .
#
# Compiled from source (~15 min on 12 threads) against nv-codec-headers 12.1.x: NVENC API 12.1 is
# the newest API supported by the NVIDIA 535 driver (ffmpeg 8+ / headers 13 need driver 580).
# It replaces the distro ffmpeg entirely (Debian's ffmpeg has no NVENC and drags in ~600 MB of
# llvm/mesa/icu). glibc is mandatory: libcuda/libnvidia-encode are glibc binaries and do not load
# on Alpine/musl. Tag = <ffmpeg>-<headers>; rebuild only when those versions change.
# On non-amd64 targets the image carries stubs that exit 127 (NVENC needs amd64), so the main
# image can COPY from it on every platform.
# ==============================================================================
ARG DEBIAN_IMAGE=debian:bookworm-slim

FROM --platform=$BUILDPLATFORM ${DEBIAN_IMAGE} AS build
ARG TARGETARCH
ARG DEBIAN_FRONTEND=noninteractive
ARG FFMPEG_VERSION=7.1.6
ARG FFMPEG_SHA256=d1406dea139dba8b99409d78222272fe25fe30cc5dad7e11c70874f45e4ed17f
ARG NVHEADERS_VERSION=n12.1.14.1
ARG NVHEADERS_SHA256=f40c8a27417eb2688412da32985e382e811196311c4d103d1fcaafad2876cfc1
# libx264 is linked statically (the libx264-dev .so symlink is removed; --pkg-config-flags=--static
# pulls x264's private -lpthread/-lm so the link test resolves against libx264.a): the resulting
# binary only depends on glibc + libva + libssl, so it never breaks when libx264 changes.
RUN set -eux; \
    if [ "$TARGETARCH" = "amd64" ]; then \
        apt-get update; \
        apt-get install -y --no-install-recommends build-essential nasm pkg-config curl ca-certificates xz-utils libx264-dev libva-dev libssl-dev; \
        rm -rf /var/lib/apt/lists/*; \
        rm -f /usr/lib/x86_64-linux-gnu/libx264.so; \
        cd /tmp; \
        curl -fsSLo nv.tar.gz "https://github.com/FFmpeg/nv-codec-headers/archive/refs/tags/${NVHEADERS_VERSION}.tar.gz"; \
        echo "${NVHEADERS_SHA256}  nv.tar.gz" | sha256sum -c -; \
        tar xf nv.tar.gz; \
        make -C "nv-codec-headers-${NVHEADERS_VERSION}" install PREFIX=/usr/local; \
        curl -fsSLo ff.tar.xz "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"; \
        echo "${FFMPEG_SHA256}  ff.tar.xz" | sha256sum -c -; \
        tar xf ff.tar.xz; \
        cd "ffmpeg-${FFMPEG_VERSION}"; \
        export PKG_CONFIG_PATH=/usr/local/lib/pkgconfig:/usr/lib/x86_64-linux-gnu/pkgconfig; \
        ./configure --prefix=/opt/ffmpeg-hw \
            --enable-gpl --enable-nonfree \
            --enable-nvdec --enable-cuvid --enable-nvenc --enable-libx264 \
            --enable-vaapi --enable-openssl \
            --disable-doc --disable-debug --disable-ffplay \
            --disable-shared --enable-static --disable-autodetect --enable-ffnvcodec \
            --pkg-config-flags=--static; \
        make -j"$(nproc)"; \
        make install; \
        strip /opt/ffmpeg-hw/bin/ffmpeg /opt/ffmpeg-hw/bin/ffprobe; \
        rm -rf /tmp/*; \
    else \
        mkdir -p /opt/ffmpeg-hw/bin; \
        for b in ffmpeg ffprobe; do printf '#!/bin/sh\necho "%s-hw: not built for %s (NVIDIA NVENC needs amd64)" >&2; exit 127\n' "$b" "$TARGETARCH" > "/opt/ffmpeg-hw/bin/$b"; chmod +x "/opt/ffmpeg-hw/bin/$b"; done \
    fi

# Only the binaries (libva2 + the Intel driver live in the runtime image, see ../Dockerfile)
FROM ${DEBIAN_IMAGE}
COPY --from=build /opt/ffmpeg-hw/bin/ffmpeg /usr/local/bin/ffmpeg
COPY --from=build /opt/ffmpeg-hw/bin/ffprobe /usr/local/bin/ffprobe
LABEL org.opencontainers.image.source="https://github.com/SilverKnightKMA/frigate-telegram-record" \
      org.opencontainers.image.description="ffmpeg/ffprobe 7.1 with NVENC/NVDEC, VAAPI and libx264 (glibc), used by frigate-telegram-record"
