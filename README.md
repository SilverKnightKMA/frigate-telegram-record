# Frigate Telegram Record

A lightweight containerized service that automatically downloads video clips from your Frigate NVR and sends them to Telegram. The service intelligently manages recording history to prevent duplicates, validates video quality, and provides error notifications. Additionally, a web dashboard is available for monitoring statistics and recording history.

## ✨ Features

- **Automated Video Recording**: Periodically checks Frigate for missing time slots and downloads corresponding clips
- **Dual Operating Modes**: 
  - `record` mode: Sends regular video clips at configurable intervals
  - `timelapse` mode: Creates time-compressed videos from HLS streams
- **Smart Duplicate Prevention**: Uses SQLite database to track sent videos and avoid duplicates
- **Video Validation**: Verifies clip size, MIME type, and duration before sending
- **Intelligent Error Handling**: 
  - Retry mechanism with exponential backoff for Telegram rate limits
  - Error notifications to designated Telegram chat
  - Automatic recovery notifications when previously failed recordings succeed
- **Multi-Camera Support**: Configure multiple cameras with individual Telegram destinations
- **Topic/Thread Support**: Send videos to specific forum topics in Telegram groups
- **Hardware Acceleration**: VAAPI support for efficient timelapse generation
- **Web Dashboard**: A user-friendly interface for monitoring camera statistics and recording history

## 🔍 How It Works?

The service operates on a time-slot based system:

1. **Time Division**: Divides time into configurable slots (e.g., 15 minutes per slot)
2. **Gap Detection**: Checks the SQLite database to find missing/unsent time slots
3. **Clip Download**: Requests clips from Frigate using the API endpoint:
   ```
   /api/<camera>/start/<start_ts>/end/<end_ts>/clip.mp4
   ```
4. **Validation**: Verifies the downloaded clip meets quality criteria
5. **Telegram Delivery**: Sends validated clips to configured Telegram chats/threads
6. **History Tracking**: Records successful sends in the `sent_ranges` table and failures in `alert_history`

## 📦 Prerequisites

Before you begin, ensure you have:

1. **Frigate NVR**: A running Frigate instance with configured cameras
2. **Telegram Bot**: 
   - Create a bot via [@BotFather](https://t.me/BotFather) and obtain the bot token
   - Add the bot to your target chat/group
   - Get your chat ID (use [@userinfobot](https://t.me/userinfobot) or check Telegram group settings)
3. **Docker**: Docker and Docker Compose installed on your system
4. **(Optional) Hardware Acceleration**: For timelapse mode, ensure `/dev/dri/renderD128` is accessible

## 🚀 Quick Start

### Method 1: Using Docker Compose (Recommended)

1. **Clone or download this repository**:
   ```bash
   git clone https://github.com/SilverKnightKMA/frigate-telegram-record.git
   cd frigate-telegram-record
   ```

2. **Create your configuration file**:
   ```bash
   cp config.env.example config.env
   ```

3. **Edit `config.env` with your settings**:
   - `BOT_TOKEN`: Your Telegram bot token
   - `FRIGATE_HOST`: Your Frigate server URL
   - `CAMERAS`: Camera configurations

4. **Review and customize** `docker-compose.yml` if needed

5. **Start the service**:
   ```bash
   docker-compose up -d
   ```

6. **Check the logs**:
   ```bash
   docker-compose logs -f
   ```

### Method 2: Using Docker Run

Build and run manually:

```bash
# Build the image
docker build -t frigate-telegram-record .

# Run the container
docker run -d \
  --name frigate-telegram-record \
  -v $(pwd)/data:/app/data \
  -e BOT_TOKEN=your_telegram_bot_token_here \
  -e CAMERAS=Readable_name|camera_id|thread_id|chat_id \
  -e FRIGATE_HOST=http://192.168.1.x:5000 \
  frigate-telegram-record
```

## ⚙️ Configuration

### Essential Environment Variables

| Variable | Description | Example | Required |
|----------|-------------|---------|----------|
| `BOT_TOKEN` | Telegram bot token from @BotFather | `123456789:ABCdef...` | ✅ Yes |
| `CAMERAS` | Camera configurations (see format below) | `Front\|front_door\|2\|-100123` | ✅ Yes |
| `FRIGATE_HOST` | Frigate server URL | `http://192.168.1.100:5000` | ✅ Yes |
| `ERROR_CHAT_ID` | Chat ID for error notifications | `-1001234567890` | ✅ Yes |
| `MODE` | Operating mode | `record` or `timelapse` | No (default: `record`) |

### Camera Configuration Format

The `CAMERAS` variable uses a specific format to configure multiple cameras:

```
DisplayName|frigate_camera_name|thread_id|chat_id
```

- **DisplayName**: Human-readable name shown in Telegram
- **frigate_camera_name**: Camera name as configured in Frigate
- **thread_id**: Topic/thread ID in Telegram (leave empty if not using topics)
- **chat_id**: Telegram chat ID where videos will be sent

**Multiple cameras** are separated by semicolons (`;`):

```bash
CAMERAS=Front Door|front_door|2|-1001234567890;Back Yard|back_yard|3|-1001234567890;Garage|garage||-1009876543210
```

### Additional Configuration Options

For a complete list of available configuration options, see [config.env.example](config.env.example). Key options include:

- **Recording Settings**:
  - `REC_DURATION_MIN`: Duration of each clip in minutes (default: 15)
  - `MIN_DURATION_PERCENT`: Minimum valid duration percentage (default: 90)

- **Timelapse Settings**:
  - `TIMELAPSE_HOURS`: Duration of each timelapse block (default: 6)
  - `TIMELAPSE_QUALITY`: Encoding quality (default: 24, lower = better)

- **Notification Settings**:
  - `NOTIFY_ON_RECOVERY`: Send recovery notifications (default: true)
  - `ALERT_REPEAT`: Resend alerts for same time slot (default: false)

- **Performance Tuning**:
  - `MAX_CONCURRENT_TASKS`: Maximum parallel operations (default: 2)
  - `RETENTION_DAYS`: Database record retention (default: 30)

## 🎮 Operating Modes

### Record Mode (Default)

Continuously monitors Frigate and sends video clips at regular intervals.

```bash
MODE=record
REC_DURATION_MIN=15  # Send 15-minute clips
```

### Timelapse Mode

Creates time-compressed videos from HLS streams. **CPU-only by default** (`TIMELAPSE_CODEC=libx264`, no GPU, no
device mapping — for a x600 timelapse it matches hardware encoders in quality with ~1.4× smaller files for a few
CPU-minutes per block). Hardware encoders (VAAPI on Intel iGPU, NVENC on NVIDIA) stay available through
`TIMELAPSE_CODEC=auto|h264_vaapi|h264_nvenc` — see "Timelapse encoding" below.

```bash
MODE=timelapse
TIMELAPSE_HOURS=6     # 6 hours of footage
TIMELAPSE_SPEED=60    # 60x speed (1 hour = 1 minute)
```

### All-in-One Mode (recommended)

`MODE=all` runs the record daemon, the timelapse daemon **and** the web dashboard inside one container
(what used to be three containers). A small supervisor restarts any child that exits, each daemon keeps its
own lock file, temp directory and heartbeat, and `docker stop` is forwarded gracefully.

```bash
MODE=all
WEB_PORT=8080        # dashboard (waitress WSGI); set WEB_TOKEN to protect it
```

### Test Modes

Run a single cycle and exit (useful for testing configuration):

- `MODE=test`: Test record mode
- `MODE=test_timelapse`: Test timelapse mode

## 🖥️ Web Dashboard

The web dashboard provides a user-friendly interface for monitoring camera statistics and recording history.

### Features

- Overview of total cameras, successful recordings, timelapse videos, and errors
- Detailed statistics per camera
- Recent activity logs
- Interactive charts for storage trends, error distribution, and more

### Quick Start

With `MODE=all` the dashboard is already part of the main container — publish `WEB_PORT` (the compose file maps it to `8888`) and open `http://<host>:8888`.
Set `WEB_TOKEN=<secret>` to protect it: the first visit to `http://<host>:8888/login?token=<secret>` stores an HttpOnly cookie and the dashboard works as usual; API clients may send `X-Auth-Token` or `?token=`.
`/metrics` exposes Prometheus counters (`frigate_telegram_events_total{type,status,fail_type}`, `frigate_telegram_last_event_age_seconds`, …).

If you prefer the separate image, keep the `frigate-web-dashboard` service from `docker-compose.legacy.yml`:

   ```yaml
   frigate-web-dashboard:
     image: ghcr.io/silverknightkma/frigate-telegram-record-web:latest
     container_name: frigate-web-dashboard
     restart: unless-stopped
     ports:
       - "8080:8080"
     volumes:
       - ./data:/app/data   # rw: WAL readers need the -shm file next to the DB
     environment:
       - DB_FILE=/app/data/video_history.sqlite
       - WEB_PORT=8080
   ```

2. Access the dashboard at `http://localhost:8080`.

For more details, see the [web dashboard README](web/README.md).

### Screenshots

![Record](docs/record.png)

![Timelapse](docs/timelapse.png)

![Error Log](docs/error.png)

![Error Solved](docs/solved.png)

## 🔧 Advanced Usage

### Running Both Record and Timelapse

Use `MODE=all` (one container, see above). The previous two-container layout is kept in `docker-compose.legacy.yml`:

```bash
docker-compose -f docker-compose.legacy.yml up -d frigate-telegram-record frigate-telegram-timelapse
```

### Timelapse encoding: CPU-only (default) vs hardware

Timelapse rendering decodes **one keyframe per output frame** (frame-grab render, see below), so the encoder only ever sees
`TIMELAPSE_HOURS × 3600 × TIMELAPSE_FPS / TIMELAPSE_SPEED` frames — e.g. 1080 for a 6 h block at x600/30 fps. That is why
the **recommended setting is `TIMELAPSE_CODEC=libx264`**: no GPU, no driver coupling, and on the measured 2304×1296 HEVC
camera x264 `veryfast` beat the Pascal NVENC of a GRID P4 at equal SSIM with ~1.4× fewer bits (and ~4× smaller files than
NVENC `constqp 24` at the same quality *number*). Cost: ≈0.2 CPU-s per encoded frame → ≈7 CPU-min per 6 h block per
camera including the keyframe decode (37 CPU-s measured for a 30 min block), wall time bounded by how fast Frigate serves
the HLS segments, not by the encoder.

Hardware encoding is **optional** (`TIMELAPSE_CODEC=auto`, detected at start-up with a real 1-second encode). It pays off
only for low-speed timelapses (e.g. x30 = 1 frame per second, where keyframes every 2 s no longer suffice and the whole
stream must be decoded) **and** a GPU that actually has a decoder (NVDEC / QuickSync):

| Host | `TIMELAPSE_CODEC=auto` picks | Requirements |
|------|------------------------------|--------------|
| Intel iGPU (VAAPI) | `h264_vaapi` (same ffmpeg, `--enable-vaapi` + `intel-media-va-driver-non-free`) | map `/dev/dri/renderD128` into the container |
| NVIDIA (NVENC) | `h264_nvenc` (prebuilt ffmpeg 7.1 + NVENC API 12.1) | GPU reservation in compose (`deploy.resources.reservations.devices`, i.e. `--gpus all`) + `NVIDIA_DRIVER_CAPABILITIES=compute,video,utility`; driver **535** or newer. ffmpeg 8+/headers 13 would need driver 580 — rebuild `docker/ffmpeg-hw.Dockerfile` after a driver upgrade |
| any host (CPU-only, default) | `libx264` | nothing — no GPU, no device mapping |

Decode side (`NVENC_DECODE=auto`): NVDEC (`h264_cuvid`/`hevc_cuvid`) is used when the GPU has it. Many vGPU profiles do
not — the GRID P4-4Q exposes NVENC but `cuvidCreateDecoder` returns `CUDA_ERROR_NOT_SUPPORTED` — so there (and always in
the CPU-only mode) the **frame-grab render** (`TIMELAPSE_SEEK=auto`) is used: for every output frame only the HLS segment
holding it is downloaded and its first IDR decoded (≈0.3–0.7 s per 4MP HEVC frame on one core), the raw frames are piped
into a single encoder, output is exact CFR. Cost: ≈7–16 CPU-min per 6 h block per camera instead of ≈90 min for a
whole-stream CPU decode. `NVENC_DECODE=keyframe` (or `TIMELAPSE_SEEK=false`) keeps the single-ffmpeg whole-stream path.

Intel iGPU host:

1. Ensure your user has access to the GPU device:
   ```bash
   sudo usermod -aG video $(whoami)
   ```
2. Add the `/dev/dri/renderD128` device mapping in `docker-compose.yml` (and remove the `runtime: nvidia` lines).

### Custom Telegram API Server

If you're using a local Telegram Bot API server:

```bash
TELEGRAM_API_URL=http://your-local-api-server:8081
```

---

## 🖥️ Running Locally (without Docker) ⚙️

You can run the service directly on a host (Linux or WSL). Requirements include: `bash`, `ffmpeg`, `file`, `sqlite` (or `sqlite3`), `jq`, `coreutils`, and `tzdata`. Example steps (Debian/Ubuntu):

```bash
sudo apt update && sudo apt install -y bash ffmpeg file sqlite3 jq coreutils ca-certificates tzdata
git clone https://github.com/SilverKnightKMA/frigate-telegram-record.git
cd frigate-telegram-record
cp config.env.example config.env   # or place your file at ./config/config.env
mkdir -p ./data
# Edit config.env or set env vars (BOT_TOKEN, FRIGATE_HOST, CAMERAS, etc.)
MODE=record BOT_TOKEN=... FRIGATE_HOST=http://<frigate-host>:5000 ./app.sh
# For a single test cycle
MODE=test ./app.sh
```

Notes:
- The app will use `./data` (or `/app/data` inside a container) for the database, logs, and temporary files. Ensure it is writable.
- The Docker `HEALTHCHECK` inspects `/app/data/.heartbeat`. When running locally, ensure the service can create/update a `.heartbeat` file in the data directory.

For running the web dashboard locally, see `web/README.md`. Install Python dependencies with `pip install -r web/requirements.txt`, set `DB_FILE` and run `python web_dashboard.py`.

## 🧩 Docker build & hardware acceleration notes

- The image is **Debian slim based** (glibc): the NVIDIA driver libraries injected by the nvidia container runtime (`libcuda.so.1`, `libnvidia-encode.so.1`, `libnvcuvid.so.1`) are glibc binaries and do not load on Alpine/musl — that was verified the hard way (`dlvsym` / `__register_atfork` missing, segfault with `gcompat`).
- `ffmpeg` and `ffprobe` are **not** taken from the distro: Debian's ffmpeg has no NVENC and drags in ~600 MB of llvm/mesa/icu. They come from a small prebuilt image, [`docker/ffmpeg-hw.Dockerfile`](docker/ffmpeg-hw.Dockerfile) (ffmpeg 7.1.x compiled once with `--enable-nvdec --enable-cuvid --enable-nvenc --enable-libx264 --enable-vaapi --enable-openssl`, nv-codec-headers 12.1.x = NVENC API 12.1, the newest API supported by driver 535; both tarballs sha256-pinned), published as `ghcr.io/silverknightkma/ffmpeg-hw:<ffmpeg>-<headers>` and copied in by the main `Dockerfile`. `/usr/local/bin/ffmpeg-nvenc` is a symlink to the same binary (`FFMPEG_NVENC_BIN`).
- Rebuilding that image takes ~15 min (12 threads) and is needed only when the versions change — e.g. after a driver upgrade to 580+: edit the `ARG`s in `docker/ffmpeg-hw.Dockerfile` (versions + sha256) and run:

  ```bash
  docker build -f docker/ffmpeg-hw.Dockerfile -t ghcr.io/silverknightkma/ffmpeg-hw:7.1.6-n12.1.14.1 .
  docker build -t frigate-telegram-record:local .      # main image, fast
  ```
- The Intel media driver (`intel-media-va-driver-non-free`) is installed only when building for `amd64` (via the `TARGETARCH` build-arg). If you need VAAPI acceleration, build/run on `amd64` and map `/dev/dri/renderD128` into the container.

## 🧾 License

This project is released under the **MIT License**. See the `LICENSE` file for details.
