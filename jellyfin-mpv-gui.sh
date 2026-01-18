#!/usr/bin/env bash
# Launch mpv with Jellyfin browser

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Default configuration (can override with env vars)
export JELLYFIN_URL="${JELLYFIN_URL:-https://jellyfin.eiko.blue}"
export JELLYFIN_USER="${JELLYFIN_USER:-Nova}"
export JELLYFIN_PASS="${JELLYFIN_PASS:-1234five}"
export RESOLUTION="${RESOLUTION:-original}"
export SUBTITLE_MODE="${SUBTITLE_MODE:-auto}"

exec mpv --idle=yes --force-window=yes --script="$SCRIPT_DIR/jellyfin.lua" "$@"
