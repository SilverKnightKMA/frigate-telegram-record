#!/bin/bash
# Serves the dashboard with waitress (production WSGI server). Used by MODE=all and the web image.
set -e
cd "$(dirname "$0")"
export PYTHONUNBUFFERED=1
exec python3 -m waitress --listen="${WEB_HOST:-0.0.0.0}:${WEB_PORT:-8080}" --threads="${WEB_THREADS:-8}" web_dashboard:app
