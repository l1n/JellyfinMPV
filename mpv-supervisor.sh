#!/usr/bin/env bash
# Simple mpv supervisor script
# Restarts mpv on crash, handles signals gracefully

set -uo pipefail

URL="${1:-}"
TITLE="${2:-Jellyfin}"
ITEM_ID="${3:-}"

if [[ -z "$URL" ]]; then
    echo "Usage: $0 <url> [title] [item_id]"
    exit 1
fi

# Configuration
MAX_RESTARTS=3
RESTART_DELAY=2
MPV_PID=""
RESTART_COUNT=0

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log() { echo -e "${GREEN}[supervisor]${NC} $*"; }
warn() { echo -e "${YELLOW}[supervisor]${NC} $*"; }
error() { echo -e "${RED}[supervisor]${NC} $*"; }

# Cleanup on exit
cleanup() {
    log "Shutting down..."
    if [[ -n "$MPV_PID" ]] && kill -0 "$MPV_PID" 2>/dev/null; then
        kill "$MPV_PID" 2>/dev/null
        wait "$MPV_PID" 2>/dev/null
    fi
    exit 0
}

trap cleanup SIGINT SIGTERM EXIT

# Start mpv
start_mpv() {
    log "Starting mpv..."
    log "Title: $TITLE"

    mpv \
        --title="$TITLE" \
        --force-window=yes \
        --idle=no \
        --keep-open=no \
        --input-ipc-server=/tmp/mpv-jellyfin-$$  \
        --cache=yes \
        --cache-secs=30 \
        --demuxer-max-bytes=500MiB \
        --demuxer-max-back-bytes=100MiB \
        --hwdec=auto \
        --vo=gpu \
        --audio-display=no \
        --osd-level=1 \
        --osd-duration=2000 \
        --osd-font-size=32 \
        --sub-auto=fuzzy \
        --save-position-on-quit=no \
        "$URL" &

    MPV_PID=$!
    log "mpv started with PID: $MPV_PID"
}

# Monitor mpv
monitor() {
    while true; do
        if ! kill -0 "$MPV_PID" 2>/dev/null; then
            wait "$MPV_PID" 2>/dev/null
            EXIT_CODE=$?

            if [[ $EXIT_CODE -eq 0 ]]; then
                log "mpv exited normally"
                return 0
            elif [[ $EXIT_CODE -eq 4 ]]; then
                # User quit (q key)
                log "mpv quit by user"
                return 0
            else
                warn "mpv exited with code: $EXIT_CODE"

                RESTART_COUNT=$((RESTART_COUNT + 1))
                if [[ $RESTART_COUNT -ge $MAX_RESTARTS ]]; then
                    error "Max restarts ($MAX_RESTARTS) reached. Giving up."
                    return 1
                fi

                warn "Restarting in $RESTART_DELAY seconds... (attempt $RESTART_COUNT/$MAX_RESTARTS)"
                sleep "$RESTART_DELAY"
                start_mpv
            fi
        fi
        sleep 1
    done
}

# Main
log "Supervisor starting"
start_mpv
monitor
log "Supervisor exiting"
