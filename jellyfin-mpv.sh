#!/usr/bin/env bash
set -uo pipefail

# Default configuration
JELLYFIN_URL="${JELLYFIN_URL:-https://jellyfin.eiko.blue}"
JELLYFIN_USER="${JELLYFIN_USER:-Nova}"
JELLYFIN_PASS="${JELLYFIN_PASS:-1234five}"
SYNCPLAY_GROUP="${SYNCPLAY_GROUP:-}"  # Auto-join this group if set
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/jellyfin-mpv"
TOKEN_FILE="$CONFIG_DIR/token"
DEVICE_ID="jellyfin-mpv-bash-$(hostname)-$$"
MPV_SOCKET="/tmp/mpv-jellyfin-$$"

# Playback settings
# Resolution: "original", "4k", "1080p", "720p", "480p", "360p", "auto" (adaptive HLS)
RESOLUTION="${RESOLUTION:-original}"
# Max bitrate in kbps (0 = unlimited for direct play)
MAX_BITRATE="${MAX_BITRATE:-0}"
# Subtitle mode: "auto", "off", or language code like "eng"
SUBTITLE_MODE="${SUBTITLE_MODE:-auto}"
# Use HLS for adaptive streaming (true/false)
USE_HLS="${USE_HLS:-false}"

mkdir -p "$CONFIG_DIR"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log() { echo -e "${GREEN}[jellyfin]${NC} $*"; }
sync_log() { echo -e "${CYAN}[syncplay]${NC} $*"; }
warn() { echo -e "${YELLOW}[warning]${NC} $*"; }
error() { echo -e "${RED}[error]${NC} $*" >&2; }

# Cleanup
cleanup() {
    [[ -n "${WS_PID:-}" ]] && kill "$WS_PID" 2>/dev/null
    [[ -n "${MPV_PID:-}" ]] && kill "$MPV_PID" 2>/dev/null
    rm -f "$MPV_SOCKET" "$CONFIG_DIR/syncplay_queue" "$CONFIG_DIR/syncplay_switch"
    rm -f "$CONFIG_DIR/syncplay_queue_items" "$CONFIG_DIR/syncplay_queue_pos" "$CONFIG_DIR/syncplay_queue_ticks"
    rm -f "$CONFIG_DIR/playlist.m3u" "$CONFIG_DIR/playlist_items.json"
    exit 0
}
trap cleanup SIGINT SIGTERM EXIT

# API request helper
api() {
    local method="$1"
    local endpoint="$2"
    shift 2

    local auth="MediaBrowser Client=\"JellyfinMPVBash\", Device=\"$(hostname)\", DeviceId=\"$DEVICE_ID\", Version=\"1.0.0\""

    if [[ -f "$TOKEN_FILE" ]]; then
        auth="$auth, Token=\"$(cat "$TOKEN_FILE")\""
    fi

    curl -s -X "$method" \
        -H "Content-Type: application/json" \
        -H "X-Emby-Authorization: $auth" \
        "$@" \
        "${JELLYFIN_URL}${endpoint}"
}

# Authenticate
authenticate() {
    log "Authenticating as $JELLYFIN_USER..."

    local response
    response=$(api POST "/Users/AuthenticateByName" \
        -d "{\"Username\":\"$JELLYFIN_USER\",\"Pw\":\"$JELLYFIN_PASS\"}")

    local token
    token=$(echo "$response" | jq -r '.AccessToken // empty')

    if [[ -z "$token" ]]; then
        error "Authentication failed"
        echo "$response" | jq . 2>/dev/null || echo "$response"
        return 1
    fi

    echo "$token" > "$TOKEN_FILE"
    echo "$response" | jq -r '.User.Id' > "$CONFIG_DIR/user_id"
    echo "$response" | jq -r '.SessionInfo.Id // empty' > "$CONFIG_DIR/session_id"

    log "Authentication successful"
}

get_user_id() { cat "$CONFIG_DIR/user_id" 2>/dev/null; }
get_token() { cat "$TOKEN_FILE" 2>/dev/null; }

# ============ SYNCPLAY ============

# List available SyncPlay groups
syncplay_list() {
    sync_log "Available SyncPlay groups:"
    local groups
    groups=$(api GET "/SyncPlay/List")

    if [[ "$(echo "$groups" | jq 'length')" == "0" ]]; then
        echo "  (no active groups)"
    else
        echo "$groups" | jq -r '.[] | "  [\(.GroupId | .[0:8])] \(.GroupName) - \(.Participants | length) users"'
    fi
}

# Create a new SyncPlay group
syncplay_new() {
    local group_name="${1:-mpv-syncplay}"
    sync_log "Creating SyncPlay group: $group_name"

    api POST "/SyncPlay/New" -d "{\"GroupName\":\"$group_name\"}"
    sync_log "Group created"
}

# Join a SyncPlay group
syncplay_join() {
    local group_id="$1"

    # Expand short ID
    if [[ ${#group_id} -eq 8 ]]; then
        local full_id
        full_id=$(api GET "/SyncPlay/List" | jq -r ".[] | select(.GroupId | startswith(\"$group_id\")) | .GroupId" | head -1)
        [[ -n "$full_id" ]] && group_id="$full_id"
    fi

    sync_log "Joining SyncPlay group: $group_id"
    api POST "/SyncPlay/Join" -d "{\"GroupId\":\"$group_id\"}"
    echo "$group_id" > "$CONFIG_DIR/syncplay_group"
    sync_log "Joined group"

    # Don't send Ready here - wait until mpv is actually at the correct position
    # The Ready signal is sent in play_syncplay_at_position() after mpv starts
}

# Check for queued item from SyncPlay and play it
syncplay_check_and_play() {
    local group_id
    group_id=$(cat "$CONFIG_DIR/syncplay_group" 2>/dev/null)

    if [[ -z "$group_id" ]]; then
        return 1
    fi

    sync_log "Checking group playback state..."

    # First check if we have queue info from WebSocket (preferred - has full playlist)
    local playlist_pos=0
    if [[ -f "$CONFIG_DIR/syncplay_queue" ]]; then
        local queue_data
        queue_data=$(cat "$CONFIG_DIR/syncplay_queue")
        local ws_item_id ws_ticks ws_pos
        ws_item_id=$(echo "$queue_data" | cut -d'|' -f1)
        ws_ticks=$(echo "$queue_data" | cut -d'|' -f2)
        ws_pos=$(echo "$queue_data" | cut -d'|' -f3)
        [[ -n "$ws_pos" ]] && playlist_pos="$ws_pos"

        if [[ -n "$ws_item_id" && "$ws_item_id" != "null" ]]; then
            sync_log "Using queue from WebSocket"
            sync_log "Signaling ready..."
            api POST "/SyncPlay/Ready" \
                -d "{\"IsPlaying\":true,\"ItemId\":\"$ws_item_id\",\"PositionTicks\":$ws_ticks,\"PlaylistItemId\":\"$ws_item_id\"}" >/dev/null

            play_syncplay_at_position "$ws_item_id" "$ws_ticks" "$playlist_pos"
            return 0
        fi
    fi

    # Fallback: Query Sessions API to find active playback in the SyncPlay group
    local sessions
    sessions=$(api GET "/Sessions")

    # Find a session that's playing something (has NowPlayingItem)
    # We look for any session with active playback
    local playing_session
    playing_session=$(echo "$sessions" | jq -r '[.[] | select(.NowPlayingItem != null)][0]')

    if [[ -z "$playing_session" || "$playing_session" == "null" ]]; then
        sync_log "No active playback found in any session"
        return 1
    fi

    local item_id item_name position_ticks is_paused
    item_id=$(echo "$playing_session" | jq -r '.NowPlayingItem.Id')
    item_name=$(echo "$playing_session" | jq -r '.NowPlayingItem.Name')
    position_ticks=$(echo "$playing_session" | jq -r '.PlayState.PositionTicks // 0')
    is_paused=$(echo "$playing_session" | jq -r '.PlayState.IsPaused // false')

    if [[ -n "$item_id" && "$item_id" != "null" ]]; then
        sync_log "Found active playback: $item_name"
        sync_log "Position: $((position_ticks / 10000000))s (paused: $is_paused)"

        # Signal ready IMMEDIATELY with current position to minimize group pause
        sync_log "Signaling ready at current position..."
        api POST "/SyncPlay/Ready" \
            -d "{\"IsPlaying\":true,\"ItemId\":\"$item_id\",\"PositionTicks\":$position_ticks,\"PlaylistItemId\":\"$item_id\"}" >/dev/null

        # Now start mpv at that position
        play_syncplay_at_position "$item_id" "$position_ticks" "$playlist_pos"
        return 0
    fi

    sync_log "Group has no active playback"
    return 1
}

# Play at a specific position (for sync join) - loops to handle item switches
play_syncplay_at_position() {
    local item_id="$1"
    local start_ticks="${2:-0}"
    local playlist_pos="${3:-0}"

    # Clean up any old switch file
    rm -f "$CONFIG_DIR/syncplay_switch"

    # Check if we have a full playlist to load
    local have_playlist=false
    local playlist_items=""
    if [[ -f "$CONFIG_DIR/syncplay_queue_items" ]]; then
        playlist_items=$(cat "$CONFIG_DIR/syncplay_queue_items")
        local plen
        plen=$(echo "$playlist_items" | jq 'length' 2>/dev/null || echo "0")
        [[ "$plen" -gt 1 ]] && have_playlist=true
    fi

    # Buffer offset to compensate for buffering/seek time
    local buffer_offset=2

    while true; do
        local start_secs=$((start_ticks / 10000000 + buffer_offset))
        local user_id
        user_id=$(get_user_id)

        if [[ ${#item_id} -eq 8 ]]; then
            local full_id
            full_id=$(find_full_id "$item_id")
            [[ -n "$full_id" ]] && item_id="$full_id"
        fi

        local item_info
        item_info=$(api GET "/Users/$user_id/Items/$item_id")
        local title
        title=$(echo "$item_info" | jq -r '.Name')

        if $have_playlist; then
            local total
            total=$(echo "$playlist_items" | jq 'length')
            log "Playing: $title (${playlist_pos}/${total}, syncing to ${start_secs}s)"
        else
            log "Playing: $title (syncing to position ${start_secs}s)"
        fi

        local url
        url=$(get_playback_url "$item_id")

        # Build mpv command with subtitle support
        local mpv_args=(
            --title="$title"
            --input-ipc-server="$MPV_SOCKET"
            --force-window=yes
            --keep-open=no
            --cache=yes
            --cache-secs=30
            --demuxer-max-bytes=500MiB
            --hwdec=auto
            --vo=gpu
            --start="$start_secs"
        )

        # Add external subtitles if using direct play
        if [[ "$RESOLUTION" == "original" && "$MAX_BITRATE" == "0" ]]; then
            local subs
            subs=$(get_external_subtitles "$item_id")
            local sub_count=0
            while IFS='|' read -r idx lang sub_url; do
                [[ -n "$sub_url" ]] && mpv_args+=(--sub-file="$sub_url") && ((sub_count++))
            done <<< "$subs"

            case "$SUBTITLE_MODE" in
                off) mpv_args+=(--sid=no) ;;
                auto)
                    # Use smart subtitle selection
                    local best_sub
                    best_sub=$(get_best_subtitle_index "$item_id")
                    if [[ "$best_sub" != "-1" && -n "$best_sub" ]]; then
                        # Find the sub-file index (1-based in mpv) for this stream index
                        local mpv_sid=1
                        while IFS='|' read -r idx lang sub_url; do
                            if [[ "$idx" == "$best_sub" ]]; then
                                mpv_args+=(--sid="$mpv_sid")
                                log "Auto-selected subtitle track $best_sub"
                                break
                            fi
                            [[ -n "$sub_url" ]] && ((mpv_sid++))
                        done <<< "$subs"
                    else
                        mpv_args+=(--sid=no)
                    fi
                    ;;
                *) mpv_args+=(--slang="$SUBTITLE_MODE") ;;
            esac
        fi

        # Start mpv with the current item
        mpv "${mpv_args[@]}" "$url" &
        MPV_PID=$!

        sleep 1

        # If we have a playlist, append remaining items to mpv
        if $have_playlist; then
            sync_log "Loading playlist into mpv..."
            local i=0
            while IFS= read -r pid; do
                [[ -z "$pid" || "$pid" == "null" ]] && continue
                # Skip the current item (already playing)
                if [[ $i -ne $playlist_pos ]]; then
                    local purl
                    purl=$(get_playback_url "$pid")
                    mpv_loadfile "$purl" "append"
                fi
                ((i++))
            done < <(echo "$playlist_items" | jq -r '.[]')
            sync_log "Playlist loaded ($i items)"
        fi

        # Start sync monitoring for local pause/seek/track changes -> group sync
        monitor_mpv_for_sync "$item_id" "$playlist_pos" &

        wait $MPV_PID 2>/dev/null
        MPV_PID=""

        # Check if we need to switch to a different item
        if [[ -f "$CONFIG_DIR/syncplay_switch" ]]; then
            local switch_data
            switch_data=$(cat "$CONFIG_DIR/syncplay_switch")
            rm -f "$CONFIG_DIR/syncplay_switch"

            item_id=$(echo "$switch_data" | cut -d'|' -f1)
            local new_pos_secs=$(echo "$switch_data" | cut -d'|' -f2)
            playlist_pos=$(echo "$switch_data" | cut -d'|' -f3)
            [[ -z "$playlist_pos" ]] && playlist_pos=0
            start_ticks=$((new_pos_secs * 10000000))

            # Reload playlist items if they changed
            if [[ -f "$CONFIG_DIR/syncplay_queue_items" ]]; then
                playlist_items=$(cat "$CONFIG_DIR/syncplay_queue_items")
                local plen
                plen=$(echo "$playlist_items" | jq 'length' 2>/dev/null || echo "0")
                [[ "$plen" -gt 1 ]] && have_playlist=true || have_playlist=false
            fi

            sync_log "Switching to new item..."
            # Signal ready for the new item
            api POST "/SyncPlay/Ready" \
                -d "{\"IsPlaying\":true,\"ItemId\":\"$item_id\",\"PositionTicks\":$start_ticks,\"PlaylistItemId\":\"$item_id\"}" >/dev/null
        else
            # User closed mpv or playback ended normally
            break
        fi
    done
}

# Leave SyncPlay group
syncplay_leave() {
    sync_log "Leaving SyncPlay group"
    api POST "/SyncPlay/Leave"
    rm -f "$CONFIG_DIR/syncplay_group"
}

# Send SyncPlay commands
syncplay_play() {
    api POST "/SyncPlay/Unpause" >/dev/null
}

syncplay_pause() {
    api POST "/SyncPlay/Pause" >/dev/null
}

syncplay_seek() {
    local position_ticks="$1"  # In ticks (1 second = 10000000 ticks)
    api POST "/SyncPlay/Seek" -d "{\"PositionTicks\":$position_ticks}" >/dev/null
}

# Set item for SyncPlay queue
syncplay_set_queue() {
    local item_id="$1"
    sync_log "Setting SyncPlay queue to: $item_id"
    api POST "/SyncPlay/SetNewQueue" \
        -d "{\"PlayingQueue\":[\"$item_id\"],\"PlayingItemPosition\":0,\"StartPositionTicks\":0}" >/dev/null
}

# Request next track in SyncPlay
syncplay_next() {
    api POST "/SyncPlay/NextItem" -d "{\"PlaylistItemId\":\"\"}" >/dev/null
}

# Request previous track in SyncPlay
syncplay_prev() {
    api POST "/SyncPlay/PreviousItem" -d "{\"PlaylistItemId\":\"\"}" >/dev/null
}

# Set playlist position in SyncPlay
syncplay_set_playlist_pos() {
    local playlist_item_id="$1"
    api POST "/SyncPlay/SetPlaylistItem" -d "{\"PlaylistItemId\":\"$playlist_item_id\"}" >/dev/null
}

# ============ PLAYLIST MANAGEMENT ============

PLAYLIST_FILE="$CONFIG_DIR/playlist.m3u"
PLAYLIST_ITEMS_FILE="$CONFIG_DIR/playlist_items.json"
CURRENT_PLAYLIST_HASH=""

# Build playlist file from array of item IDs
build_playlist() {
    local items_json="$1"
    local start_pos="${2:-0}"

    sync_log "Building playlist..."

    # Save items for reference
    echo "$items_json" > "$PLAYLIST_ITEMS_FILE"

    # Build M3U playlist
    echo "#EXTM3U" > "$PLAYLIST_FILE"

    local user_id
    user_id=$(get_user_id)
    local count=0

    # Parse each item and generate URL
    while IFS= read -r item_id; do
        [[ -z "$item_id" || "$item_id" == "null" ]] && continue

        # Get item info
        local item_info
        item_info=$(api GET "/Users/$user_id/Items/$item_id" 2>/dev/null)
        local title
        title=$(echo "$item_info" | jq -r '.Name // "Unknown"')
        local duration
        duration=$(echo "$item_info" | jq -r '.RunTimeTicks // 0')
        duration=$((duration / 10000000))

        # Generate playback URL
        local url
        url=$(get_playback_url "$item_id")

        # Add to playlist
        echo "#EXTINF:$duration,$title" >> "$PLAYLIST_FILE"
        echo "#EXTVLCOPT:item-id=$item_id" >> "$PLAYLIST_FILE"
        echo "$url" >> "$PLAYLIST_FILE"

        ((count++))
        sync_log "  Added: $title"
    done < <(echo "$items_json" | jq -r '.[]')

    sync_log "Playlist built with $count items"

    # Calculate hash for change detection
    CURRENT_PLAYLIST_HASH=$(echo "$items_json" | md5sum | cut -d' ' -f1)

    echo "$count"
}

# Get item ID from playlist position
get_playlist_item_id() {
    local pos="$1"
    if [[ -f "$PLAYLIST_ITEMS_FILE" ]]; then
        jq -r ".[$pos] // empty" "$PLAYLIST_ITEMS_FILE"
    fi
}

# Load playlist into mpv (after mpv is running)
load_playlist_into_mpv() {
    local start_pos="${1:-0}"

    if [[ ! -f "$PLAYLIST_ITEMS_FILE" ]]; then
        return 1
    fi

    local user_id
    user_id=$(get_user_id)

    # Clear current playlist except playing item
    # Then append all items
    local items
    items=$(cat "$PLAYLIST_ITEMS_FILE")
    local count
    count=$(echo "$items" | jq 'length')

    local i=0
    while IFS= read -r item_id; do
        [[ -z "$item_id" || "$item_id" == "null" ]] && continue

        # Skip if this is the currently playing item (index 0 in mpv)
        if [[ $i -eq $start_pos ]]; then
            ((i++))
            continue
        fi

        local url
        url=$(get_playback_url "$item_id")
        mpv_loadfile "$url" "append"
        ((i++))
    done < <(echo "$items" | jq -r '.[]')

    # If we need to set position
    if [[ $start_pos -gt 0 ]]; then
        mpv_playlist_set_pos "$start_pos"
    fi
}

# Update playlist in mpv when queue changes
update_mpv_playlist() {
    local new_items_json="$1"
    local new_pos="${2:-0}"

    local new_hash
    new_hash=$(echo "$new_items_json" | md5sum | cut -d' ' -f1)

    if [[ "$new_hash" == "$CURRENT_PLAYLIST_HASH" ]]; then
        # Same playlist, just check position
        local current_mpv_pos
        current_mpv_pos=$(mpv_playlist_pos)
        if [[ "$current_mpv_pos" != "$new_pos" ]]; then
            sync_log "Playlist position changed: $current_mpv_pos -> $new_pos"
            mpv_playlist_set_pos "$new_pos"
        fi
        return 0
    fi

    sync_log "Playlist changed, rebuilding..."

    # For now, signal a full reload by writing to switch file
    # with special marker for playlist reload
    local current_item
    current_item=$(echo "$new_items_json" | jq -r ".[$new_pos] // empty")
    if [[ -n "$current_item" ]]; then
        echo "$current_item|0|playlist" > "$CONFIG_DIR/syncplay_switch"

        # Save new playlist
        echo "$new_items_json" > "$PLAYLIST_ITEMS_FILE"
        CURRENT_PLAYLIST_HASH="$new_hash"
    fi
}

# ============ MPV IPC ============

mpv_command() {
    echo "$1" | socat - "$MPV_SOCKET" 2>/dev/null
}

mpv_get_property() {
    local prop="$1"
    echo "{\"command\":[\"get_property\",\"$prop\"]}" | socat - "$MPV_SOCKET" 2>/dev/null | jq -r '.data // empty'
}

mpv_set_property() {
    local prop="$1"
    local value="$2"
    echo "{\"command\":[\"set_property\",\"$prop\",$value]}" | socat - "$MPV_SOCKET" 2>/dev/null
}

mpv_seek() {
    local pos="$1"
    echo "{\"command\":[\"seek\",\"$pos\",\"absolute\"]}" | socat - "$MPV_SOCKET" 2>/dev/null
}

mpv_pause() {
    mpv_set_property "pause" "true"
}

mpv_unpause() {
    mpv_set_property "pause" "false"
}

# Playlist controls
mpv_playlist_pos() {
    mpv_get_property "playlist-pos"
}

mpv_playlist_count() {
    mpv_get_property "playlist-count"
}

mpv_playlist_set_pos() {
    local pos="$1"
    mpv_set_property "playlist-pos" "$pos"
}

mpv_playlist_next() {
    echo '{"command":["playlist-next"]}' | socat - "$MPV_SOCKET" 2>/dev/null
}

mpv_playlist_prev() {
    echo '{"command":["playlist-prev"]}' | socat - "$MPV_SOCKET" 2>/dev/null
}

mpv_loadfile() {
    local url="$1"
    local mode="${2:-append}"  # append, append-play, replace
    echo "{\"command\":[\"loadfile\",\"$url\",\"$mode\"]}" | socat - "$MPV_SOCKET" 2>/dev/null
}

mpv_playlist_clear() {
    echo '{"command":["playlist-clear"]}' | socat - "$MPV_SOCKET" 2>/dev/null
}

mpv_playlist_remove() {
    local idx="$1"
    echo "{\"command\":[\"playlist-remove\",\"$idx\"]}" | socat - "$MPV_SOCKET" 2>/dev/null
}

# ============ WEBSOCKET HANDLER ============

# Handle incoming WebSocket messages for SyncPlay
handle_ws_message() {
    local msg="$1"
    local msg_type
    msg_type=$(echo "$msg" | jq -r '.MessageType // empty')

    case "$msg_type" in
        SyncPlayCommand)
            local command
            command=$(echo "$msg" | jq -r '.Data.Command')

            case "$command" in
                Unpause|Play)
                    sync_log "Received: Play"
                    mpv_unpause
                    ;;
                Pause)
                    sync_log "Received: Pause"
                    mpv_pause
                    ;;
                Seek)
                    local pos_ticks
                    pos_ticks=$(echo "$msg" | jq -r '.Data.PositionTicks // 0')
                    local pos_secs=$((pos_ticks / 10000000))
                    sync_log "Received: Seek to ${pos_secs}s"
                    mpv_seek "$pos_secs"
                    ;;
                NextItem)
                    sync_log "Received: Next track"
                    mpv_playlist_next
                    ;;
                PreviousItem)
                    sync_log "Received: Previous track"
                    mpv_playlist_prev
                    ;;
            esac
            ;;
        SyncPlayGroupUpdate)
            local update_type
            update_type=$(echo "$msg" | jq -r '.Data.Type')

            case "$update_type" in
                GroupJoined)
                    sync_log "Successfully joined SyncPlay group"
                    ;;
                PlayQueue)
                    # Full playlist update
                    sync_log "Group update: PlayQueue"

                    # Extract the full queue - handle both formats
                    local queue_items
                    queue_items=$(echo "$msg" | jq -r '
                        if .Data.Data.PlayingQueue[0].ItemId then
                            [.Data.Data.PlayingQueue[].ItemId]
                        else
                            .Data.Data.PlayingQueue
                        end
                    ')

                    local playlist_pos
                    playlist_pos=$(echo "$msg" | jq -r '.Data.Data.PlayingItemIndex // 0')

                    local start_ticks
                    start_ticks=$(echo "$msg" | jq -r '.Data.Data.StartPositionTicks // 0')

                    local queue_len
                    queue_len=$(echo "$queue_items" | jq 'length')
                    sync_log "Queue has $queue_len items, position: $playlist_pos"

                    # Save full queue info for playlist management
                    echo "$queue_items" > "$CONFIG_DIR/syncplay_queue_items"
                    echo "$playlist_pos" > "$CONFIG_DIR/syncplay_queue_pos"
                    echo "$start_ticks" > "$CONFIG_DIR/syncplay_queue_ticks"

                    # Write current item for immediate playback
                    local current_item
                    current_item=$(echo "$queue_items" | jq -r ".[$playlist_pos] // empty")
                    if [[ -n "$current_item" && "$current_item" != "null" ]]; then
                        echo "$current_item|$start_ticks|$playlist_pos" > "$CONFIG_DIR/syncplay_queue"
                    fi
                    ;;
                StateUpdate)
                    local state
                    state=$(echo "$msg" | jq -r '.Data.Data.State // empty')
                    sync_log "Group update: State=$state"
                    ;;
                UserJoined)
                    local user
                    user=$(echo "$msg" | jq -r '.Data.Data // "Someone"')
                    sync_log "$user joined the group"
                    ;;
                UserLeft)
                    local user
                    user=$(echo "$msg" | jq -r '.Data.Data // "Someone"')
                    sync_log "$user left the group"
                    ;;
                GroupLeft)
                    sync_log "Left the SyncPlay group"
                    rm -f "$CONFIG_DIR/syncplay_group"
                    ;;
                NotInGroup)
                    sync_log "Not in a SyncPlay group"
                    ;;
                *)
                    sync_log "Group update: $update_type"
                    ;;
            esac
            ;;
        ForceKeepAlive|KeepAlive)
            # Server requests keepalive - connection stays alive while we're reading
            ;;
    esac
}

# Start WebSocket listener for SyncPlay
start_websocket() {
    local token
    token=$(get_token)
    local device_id="$DEVICE_ID"

    # Build WebSocket URL - convert https to wss, http to ws
    local ws_url="${JELLYFIN_URL/https:/wss:}"
    ws_url="${ws_url/http:/ws:}"
    ws_url="${ws_url}/socket?api_key=${token}&deviceId=${device_id}"

    sync_log "Connecting WebSocket to: $ws_url"

    # Start websocat in background and process messages
    (
        websocat -t "$ws_url" 2>/dev/null | while IFS= read -r line; do
            handle_ws_message "$line"
        done
    ) &
    WS_PID=$!

    sync_log "WebSocket connected (PID: $WS_PID)"
}

# ============ PLAYBACK ============

# Convert resolution name to height
resolution_to_height() {
    case "$1" in
        4k|2160p) echo "2160" ;;
        1080p) echo "1080" ;;
        720p) echo "720" ;;
        480p) echo "480" ;;
        360p) echo "360" ;;
        *) echo "" ;;  # original/empty = no limit
    esac
}

# Get playback info including streams
get_playback_info() {
    local item_id="$1"
    local user_id
    user_id=$(get_user_id)

    if [[ ${#item_id} -eq 8 ]]; then
        item_id=$(find_full_id "$item_id")
    fi

    api GET "/Items/$item_id/PlaybackInfo?UserId=$user_id"
}

# List available streams (audio/subtitle) for an item
list_streams() {
    local item_id="$1"
    local playback_info
    playback_info=$(get_playback_info "$item_id")

    echo ""
    log "Available streams for item:"

    # Audio streams
    echo -e "\n${BLUE}Audio tracks:${NC}"
    echo "$playback_info" | jq -r '.MediaSources[0].MediaStreams[] | select(.Type == "Audio") | "  [\(.Index)] \(.Language // "und") - \(.DisplayTitle // .Codec) \(if .IsDefault then "(default)" else "" end)"'

    # Subtitle streams
    echo -e "\n${BLUE}Subtitle tracks:${NC}"
    echo "$playback_info" | jq -r '.MediaSources[0].MediaStreams[] | select(.Type == "Subtitle") | "  [\(.Index)] \(.Language // "und") - \(.DisplayTitle // .Codec) \(if .IsDefault then "(default)" else "" end) \(if .IsExternal then "(external)" else "" end)"'

    # Video info
    echo -e "\n${BLUE}Video:${NC}"
    echo "$playback_info" | jq -r '.MediaSources[0].MediaStreams[] | select(.Type == "Video") | "  \(.Width)x\(.Height) \(.Codec) \(if .BitRate then "@ \(.BitRate / 1000000 | floor)Mbps" else "" end)"'
}

# Get subtitle URL for external subtitles
get_subtitle_url() {
    local item_id="$1"
    local subtitle_index="$2"
    local token
    token=$(get_token)

    echo "${JELLYFIN_URL}/Videos/$item_id/$item_id/Subtitles/$subtitle_index/Stream.vtt?api_key=$token"
}

# Get playback URL with resolution/transcode support
get_playback_url() {
    local item_id="$1"
    local audio_index="${2:-}"
    local subtitle_index="${3:-}"
    local user_id
    user_id=$(get_user_id)
    local token
    token=$(get_token)

    if [[ ${#item_id} -eq 8 ]]; then
        item_id=$(find_full_id "$item_id")
    fi

    local playback_info
    playback_info=$(api GET "/Items/$item_id/PlaybackInfo?UserId=$user_id")
    local media_source_id
    media_source_id=$(echo "$playback_info" | jq -r '.MediaSources[0].Id')

    # Use HLS for adaptive streaming
    if [[ "$USE_HLS" == "true" || "$RESOLUTION" == "auto" ]]; then
        # HLS master playlist - mpv will auto-select quality based on bandwidth
        local url="${JELLYFIN_URL}/Videos/$item_id/master.m3u8"
        local params="mediaSourceId=$media_source_id&api_key=$token"
        params="$params&videoCodec=h264"
        params="$params&audioCodec=aac"
        params="$params&transcodingMaxAudioChannels=2"
        params="$params&segmentContainer=ts"
        params="$params&minSegments=1"
        params="$params&breakOnNonKeyFrames=true"

        # Add audio/subtitle selection
        [[ -n "$audio_index" ]] && params="$params&audioStreamIndex=$audio_index"
        [[ -n "$subtitle_index" && "$subtitle_index" != "-1" ]] && params="$params&subtitleStreamIndex=$subtitle_index"

        echo "${url}?${params}"
        return
    fi

    # Build URL based on resolution setting
    local url="${JELLYFIN_URL}/Videos/$item_id/stream"
    local params="mediaSourceId=$media_source_id&api_key=$token"

    local max_height
    max_height=$(resolution_to_height "$RESOLUTION")

    if [[ -z "$max_height" && "$MAX_BITRATE" == "0" ]]; then
        # Direct play - original quality
        params="$params&static=true"
    else
        # Transcoding requested
        params="$params&static=false"
        params="$params&videoCodec=h264"
        params="$params&audioCodec=aac"

        if [[ -n "$max_height" ]]; then
            params="$params&maxHeight=$max_height"
            # Auto-calculate width for 16:9
            local max_width=$((max_height * 16 / 9))
            params="$params&maxWidth=$max_width"
        fi

        if [[ "$MAX_BITRATE" != "0" ]]; then
            params="$params&videoBitRate=$((MAX_BITRATE * 1000))"
            params="$params&audioBitRate=192000"
        fi
    fi

    # Add audio stream selection
    if [[ -n "$audio_index" ]]; then
        params="$params&audioStreamIndex=$audio_index"
    fi

    # Add subtitle stream selection (for burned-in subs during transcode)
    if [[ -n "$subtitle_index" && "$subtitle_index" != "-1" ]]; then
        params="$params&subtitleStreamIndex=$subtitle_index"
    fi

    echo "${url}?${params}"
}

# Get external subtitle files for an item
get_external_subtitles() {
    local item_id="$1"
    local playback_info
    playback_info=$(get_playback_info "$item_id")
    local token
    token=$(get_token)

    # Get external subtitle streams
    echo "$playback_info" | jq -r --arg url "$JELLYFIN_URL" --arg token "$token" --arg id "$item_id" '
        .MediaSources[0].MediaStreams[]
        | select(.Type == "Subtitle")
        | "\(.Index)|\(.Language // "und")|\($url)/Videos/\($id)/\($id)/Subtitles/\(.Index)/Stream.vtt?api_key=\($token)"
    '
}

# Get best subtitle index based on Jellyfin defaults and audio language
get_best_subtitle_index() {
    local item_id="$1"
    local playback_info
    playback_info=$(get_playback_info "$item_id")

    # Check Jellyfin's default subtitle stream
    local default_sub
    default_sub=$(echo "$playback_info" | jq -r '.MediaSources[0].DefaultSubtitleStreamIndex // empty')

    if [[ -n "$default_sub" && "$default_sub" != "null" ]]; then
        echo "$default_sub"
        return
    fi

    # Get audio language
    local audio_lang
    audio_lang=$(echo "$playback_info" | jq -r '
        .MediaSources[0].MediaStreams[]
        | select(.Type == "Audio")
        | select(.IsDefault == true or .Index == 0)
        | .Language // "eng"
    ' | head -1)

    # If audio is not English, find best English subtitle
    if [[ "$audio_lang" != "eng" && "$audio_lang" != "en" ]]; then
        # Prefer non-SDH English subs, then any English
        local best_eng
        best_eng=$(echo "$playback_info" | jq -r '
            [.MediaSources[0].MediaStreams[]
            | select(.Type == "Subtitle")
            | select(.Language == "eng" or .Language == "en")]
            | sort_by(if .DisplayTitle | test("SDH|CC|Forced"; "i") then 1 else 0 end)
            | .[0].Index // empty
        ')

        if [[ -n "$best_eng" && "$best_eng" != "null" ]]; then
            echo "$best_eng"
            return
        fi
    fi

    # No subtitle needed or found
    echo "-1"
}

find_full_id() {
    local short_id="$1"
    local user_id
    user_id=$(get_user_id)

    # Try searching for items that start with the short ID
    # First try a direct search
    local result
    result=$(api GET "/Users/$user_id/Items?Recursive=true&SearchTerm=&Limit=500&Fields=Path" | \
        jq -r ".Items[] | select(.Id | startswith(\"$short_id\")) | .Id" | head -1)

    if [[ -n "$result" ]]; then
        echo "$result"
        return
    fi

    # Fallback: try each library
    local libraries
    libraries=$(api GET "/Users/$user_id/Views" | jq -r '.Items[].Id')
    for lib_id in $libraries; do
        result=$(api GET "/Users/$user_id/Items?ParentId=$lib_id&Recursive=true&Limit=500" | \
            jq -r ".Items[] | select(.Id | startswith(\"$short_id\")) | .Id" | head -1)
        if [[ -n "$result" ]]; then
            echo "$result"
            return
        fi
    done

    # Not found - return the short ID and hope for the best
    echo "$short_id"
}

# Play with SyncPlay support
play_syncplay() {
    local item_id="$1"
    local audio_idx="${2:-}"
    local sub_idx="${3:-}"
    local user_id
    user_id=$(get_user_id)

    if [[ ${#item_id} -eq 8 ]]; then
        local full_id
        full_id=$(find_full_id "$item_id")
        [[ -n "$full_id" ]] && item_id="$full_id"
    fi

    local item_info
    item_info=$(api GET "/Users/$user_id/Items/$item_id")
    local title
    title=$(echo "$item_info" | jq -r '.Name')
    local item_type
    item_type=$(echo "$item_info" | jq -r '.Type')

    # Handle containers
    case "$item_type" in
        Series|Season|BoxSet|Folder|CollectionFolder|UserView)
            log "Listing contents of: $title"
            list_items "$item_id"
            return 0
            ;;
    esac

    log "Playing: $title"
    [[ "$RESOLUTION" != "original" ]] && log "Resolution: $RESOLUTION"

    local url
    url=$(get_playback_url "$item_id" "$audio_idx" "$sub_idx")

    # If in SyncPlay group, set the queue for everyone
    if [[ -f "$CONFIG_DIR/syncplay_group" ]]; then
        syncplay_set_queue "$item_id"
    fi

    # Build mpv command with subtitle support
    local mpv_args=(
        --title="$title"
        --input-ipc-server="$MPV_SOCKET"
        --force-window=yes
        --keep-open=no
        --cache=yes
        --cache-secs=30
        --demuxer-max-bytes=500MiB
        --hwdec=auto
        --vo=gpu
        --pause
    )

    # Add external subtitles if using direct play (not transcoding with burned subs)
    if [[ "$RESOLUTION" == "original" && "$MAX_BITRATE" == "0" ]]; then
        local subs
        subs=$(get_external_subtitles "$item_id")
        local sub_count=0
        while IFS='|' read -r idx lang sub_url; do
            if [[ -n "$sub_url" ]]; then
                mpv_args+=(--sub-file="$sub_url")
                ((sub_count++))
            fi
        done <<< "$subs"

        if [[ $sub_count -gt 0 ]]; then
            log "Loaded $sub_count subtitle track(s)"
            # Set default subtitle based on SUBTITLE_MODE
            case "$SUBTITLE_MODE" in
                off)
                    mpv_args+=(--sid=no)
                    ;;
                auto)
                    # Use smart subtitle selection
                    local best_sub
                    best_sub=$(get_best_subtitle_index "$item_id")
                    if [[ "$best_sub" != "-1" && -n "$best_sub" ]]; then
                        local mpv_sid=1
                        while IFS='|' read -r idx lang sub_url; do
                            if [[ "$idx" == "$best_sub" ]]; then
                                mpv_args+=(--sid="$mpv_sid")
                                log "Auto-selected subtitle track $best_sub"
                                break
                            fi
                            [[ -n "$sub_url" ]] && ((mpv_sid++))
                        done <<< "$subs"
                    else
                        mpv_args+=(--sid=no)
                    fi
                    ;;
                *)
                    mpv_args+=(--slang="$SUBTITLE_MODE")
                    ;;
            esac
        fi
    fi

    # Start mpv
    log "Starting mpv..."
    mpv "${mpv_args[@]}" "$url" &
    MPV_PID=$!

    # Wait for socket
    sleep 1

    # If in SyncPlay, signal ready and wait for sync
    if [[ -f "$CONFIG_DIR/syncplay_group" ]]; then
        sync_log "Signaling ready to SyncPlay group..."
        api POST "/SyncPlay/Ready" \
            -d "{\"IsPlaying\":true,\"ItemId\":\"$item_id\",\"PositionTicks\":0,\"PlaylistItemId\":\"$item_id\"}" >/dev/null

        # Start monitoring mpv for local pause/seek to sync with group
        monitor_mpv_for_sync "$item_id" &
    else
        # Not in SyncPlay, just unpause
        sleep 0.5
        mpv_unpause
    fi

    wait $MPV_PID 2>/dev/null
    MPV_PID=""
}

# Get current group playback state from Sessions API
get_group_state() {
    local sessions
    sessions=$(api GET "/Sessions" 2>/dev/null)

    local playing_session
    playing_session=$(echo "$sessions" | jq -r '[.[] | select(.NowPlayingItem != null)][0]' 2>/dev/null)

    if [[ -n "$playing_session" && "$playing_session" != "null" ]]; then
        local item_id item_name pos_ticks is_paused
        item_id=$(echo "$playing_session" | jq -r '.NowPlayingItem.Id // empty')
        item_name=$(echo "$playing_session" | jq -r '.NowPlayingItem.Name // empty')
        pos_ticks=$(echo "$playing_session" | jq -r '.PlayState.PositionTicks // 0')
        is_paused=$(echo "$playing_session" | jq -r '.PlayState.IsPaused // false')
        echo "$item_id|$item_name|$((pos_ticks / 10000000))|$is_paused"
    fi
}

# Monitor mpv state and send to SyncPlay
monitor_mpv_for_sync() {
    local current_item_id="$1"
    local current_playlist_pos="${2:-0}"
    local last_pause=""
    local last_pos=0
    local last_mpv_playlist_pos="$current_playlist_pos"
    local sync_counter=0
    local user_seeking=false
    local user_track_change=false
    local skip_resync_until=0  # Skip resync after local state changes
    local buffer_offset=2      # Adaptive buffer offset
    local consecutive_resyncs=0
    local last_resync_time=0

    while kill -0 $MPV_PID 2>/dev/null; do
        local now
        now=$(date +%s)
        local pause_state
        pause_state=$(mpv_get_property "pause")
        local pos
        pos=$(mpv_get_property "time-pos" | cut -d. -f1)

        # Check for local playlist position change (user pressed next/prev)
        local mpv_ppos
        mpv_ppos=$(mpv_playlist_pos)
        if [[ -n "$mpv_ppos" && "$mpv_ppos" != "$last_mpv_playlist_pos" && -n "$last_mpv_playlist_pos" ]]; then
            local ppos_diff=$((mpv_ppos - last_mpv_playlist_pos))
            if [[ $ppos_diff -eq 1 ]]; then
                sync_log "Local: Next track"
                syncplay_next
                user_track_change=true
            elif [[ $ppos_diff -eq -1 ]]; then
                sync_log "Local: Previous track"
                syncplay_prev
                user_track_change=true
            else
                # Jumped to a specific position
                sync_log "Local: Jumped to track $mpv_ppos"
                # Get item ID for this position and set it
                local jump_item
                jump_item=$(get_playlist_item_id "$mpv_ppos")
                if [[ -n "$jump_item" ]]; then
                    syncplay_set_playlist_pos "$jump_item"
                fi
                user_track_change=true
            fi
            last_mpv_playlist_pos="$mpv_ppos"
            current_playlist_pos="$mpv_ppos"
            # Update current item ID
            current_item_id=$(get_playlist_item_id "$mpv_ppos")
            skip_resync_until=$((now + 5))  # Skip resync for 5 seconds
        fi

        # Detect local pause/unpause and send to group
        if [[ "$pause_state" != "$last_pause" && -n "$last_pause" ]]; then
            if [[ "$pause_state" == "true" ]]; then
                sync_log "Local: Pause"
                syncplay_pause
            else
                sync_log "Local: Play"
                syncplay_play
            fi
            skip_resync_until=$((now + 5))  # Skip resync for 5 seconds after play/pause
        fi
        last_pause="$pause_state"

        # Detect local seek (more than 3 seconds difference) and send to group
        if [[ -n "$pos" && -n "$last_pos" && "$user_track_change" == "false" ]]; then
            local diff=$((pos - last_pos))
            diff=${diff#-}  # abs
            if [[ $diff -gt 3 && $diff -lt 1000 ]]; then
                local ticks=$((pos * 10000000))
                sync_log "Local: Seek to ${pos}s"
                syncplay_seek "$ticks"
                user_seeking=true
                skip_resync_until=$((now + 5))  # Skip resync for 5 seconds after seek
            else
                user_seeking=false
            fi
        fi
        [[ -n "$pos" ]] && last_pos="$pos"
        user_track_change=false

        # Periodic resync from group state (every 5 seconds)
        ((sync_counter++))
        if [[ $sync_counter -ge 10 && "$user_seeking" == "false" && $now -ge $skip_resync_until ]]; then
            sync_counter=0
            local group_state
            group_state=$(get_group_state)
            if [[ -n "$group_state" ]]; then
                local group_item_id group_item_name group_pos group_paused
                group_item_id=$(echo "$group_state" | cut -d'|' -f1)
                group_item_name=$(echo "$group_state" | cut -d'|' -f2)
                group_pos=$(echo "$group_state" | cut -d'|' -f3)
                group_paused=$(echo "$group_state" | cut -d'|' -f4)

                # Check if group switched to a different file
                if [[ -n "$group_item_id" && "$group_item_id" != "$current_item_id" ]]; then
                    sync_log "Group switched to: $group_item_name"

                    # Find the new playlist position
                    local new_ppos=0
                    if [[ -f "$CONFIG_DIR/syncplay_queue_items" ]]; then
                        local items
                        items=$(cat "$CONFIG_DIR/syncplay_queue_items")
                        new_ppos=$(echo "$items" | jq -r "to_entries | .[] | select(.value == \"$group_item_id\") | .key" | head -1)
                        [[ -z "$new_ppos" ]] && new_ppos=0
                    fi

                    # Signal that we need to switch - write to file for main process
                    echo "$group_item_id|$group_pos|$new_ppos" > "$CONFIG_DIR/syncplay_switch"
                    # Kill mpv so main loop picks up the switch
                    kill $MPV_PID 2>/dev/null
                    return
                fi

                if [[ -n "$group_pos" && -n "$pos" ]]; then
                    local drift=$((group_pos - pos))
                    drift=${drift#-}  # abs

                    # Resync if drifted more than 2 seconds
                    if [[ $drift -gt 2 ]]; then
                        # Track consecutive resyncs to adapt buffer
                        local time_since_last=$((now - last_resync_time))
                        if [[ $time_since_last -lt 30 ]]; then
                            # Resyncing again within 30s - increase buffer
                            ((consecutive_resyncs++))
                            if [[ $consecutive_resyncs -ge 2 ]]; then
                                buffer_offset=$((buffer_offset + 1))
                                [[ $buffer_offset -gt 10 ]] && buffer_offset=10  # Cap at 10s
                                sync_log "Buffering trouble detected, increasing offset to ${buffer_offset}s"
                            fi
                        else
                            # Been stable for a while - gradually reduce buffer
                            consecutive_resyncs=0
                            if [[ $buffer_offset -gt 2 && $time_since_last -gt 60 ]]; then
                                ((buffer_offset--))
                                sync_log "Stable playback, reducing offset to ${buffer_offset}s"
                            fi
                        fi
                        last_resync_time=$now

                        # Seek ahead to compensate for buffering time
                        local seek_to=$((group_pos + buffer_offset))
                        sync_log "Resyncing: drift ${drift}s, seeking to ${seek_to}s (group +${buffer_offset}s)"
                        mpv_seek "$seek_to"
                        last_pos="$seek_to"
                    fi
                fi

                # Sync pause state with group
                if [[ "$group_paused" == "true" && "$pause_state" != "true" ]]; then
                    mpv_pause
                elif [[ "$group_paused" == "false" && "$pause_state" == "true" ]]; then
                    mpv_unpause
                fi
            fi
        fi

        sleep 0.5
    done
}

# ============ TAB COMPLETION ============

# Store current items for completion
COMPLETION_ITEMS=()
COMPLETION_GROUPS=()
COMPLETION_COMMANDS=("q" "quit" "exit" "b" "back" "s" "search" "g" "groups" "j" "join" "l" "leave" "n" "new" "r" "resume" "help")

# Update completion list with current visible items
update_completion_items() {
    local parent_id="${1:-}"
    local user_id
    user_id=$(get_user_id)

    COMPLETION_ITEMS=()

    if [[ -z "$parent_id" ]]; then
        # Libraries
        while IFS= read -r id; do
            [[ -n "$id" ]] && COMPLETION_ITEMS+=("$id")
        done < <(api GET "/Users/$user_id/Views" | jq -r '.Items[].Id | .[0:8]')
    else
        # Items in folder
        while IFS= read -r id; do
            [[ -n "$id" ]] && COMPLETION_ITEMS+=("$id")
        done < <(api GET "/Users/$user_id/Items?ParentId=$parent_id&Recursive=false" | jq -r '.Items[].Id | .[0:8]')
    fi
}

# Update SyncPlay groups for completion
update_completion_groups() {
    COMPLETION_GROUPS=()
    while IFS= read -r id; do
        [[ -n "$id" ]] && COMPLETION_GROUPS+=("$id")
    done < <(api GET "/SyncPlay/List" 2>/dev/null | jq -r '.[].GroupId | .[0:8]')
}

# Completion function for readline
_jellyfin_complete() {
    local cur="${READLINE_LINE:0:$READLINE_POINT}"
    local word="${cur##* }"
    local first_word="${cur%% *}"
    local completions=()

    # Complete commands if at start
    if [[ "$cur" != *" "* ]]; then
        for cmd in "${COMPLETION_COMMANDS[@]}"; do
            [[ "$cmd" == "$word"* ]] && completions+=("$cmd")
        done
        for item in "${COMPLETION_ITEMS[@]}"; do
            [[ "$item" == "$word"* ]] && completions+=("$item")
        done
    else
        # Context-aware completion based on command
        case "$first_word" in
            j|join)
                # Complete group IDs for join
                update_completion_groups
                for grp in "${COMPLETION_GROUPS[@]}"; do
                    [[ "$grp" == "$word"* ]] && completions+=("$grp")
                done
                ;;
            *)
                # Complete item IDs
                for item in "${COMPLETION_ITEMS[@]}"; do
                    [[ "$item" == "$word"* ]] && completions+=("$item")
                done
                ;;
        esac
    fi

    if [[ ${#completions[@]} -eq 1 ]]; then
        # Single match - complete it
        local prefix="${cur%$word}"
        READLINE_LINE="${prefix}${completions[0]} "
        READLINE_POINT=${#READLINE_LINE}
    elif [[ ${#completions[@]} -gt 1 ]]; then
        # Multiple matches - show them
        echo
        printf '%s  ' "${completions[@]}"
        echo
        # Redraw prompt
        echo -n "> $READLINE_LINE"
    fi
}

# Set up readline completion
setup_completion() {
    bind -x '"\t": _jellyfin_complete' 2>/dev/null || true
}

# ============ BROWSING ============

list_libraries() {
    local user_id
    user_id=$(get_user_id)
    log "Libraries:"

    local response
    response=$(api GET "/Users/$user_id/Views")

    # Display and cache for completion
    COMPLETION_ITEMS=()
    while IFS= read -r line; do
        echo "$line"
        # Extract ID from the line format "  [xxxxxxxx] Name"
        local id="${line:3:8}"
        [[ -n "$id" && "$id" != "        " ]] && COMPLETION_ITEMS+=("$id")
    done < <(echo "$response" | jq -r '.Items[] | "  [\(.Id | .[0:8])] \(.Name)"')
}

list_items() {
    local parent_id="${1:-}"
    local user_id
    user_id=$(get_user_id)
    local params="SortBy=SortName&SortOrder=Ascending&Recursive=false"
    [[ -n "$parent_id" ]] && params="$params&ParentId=$parent_id"

    local response
    response=$(api GET "/Users/$user_id/Items?$params")

    # Display and cache for completion
    COMPLETION_ITEMS=()
    while IFS= read -r line; do
        echo "$line"
        # Extract ID from the line format "  [xxxxxxxx] [Typ] Name"
        local id="${line:3:8}"
        [[ -n "$id" && "$id" != "        " ]] && COMPLETION_ITEMS+=("$id")
    done < <(echo "$response" | jq -r '.Items[] | "  [\(.Id | .[0:8])] [\(.Type | .[0:3])] \(.Name)"')
}

search() {
    local query="$1"
    local user_id
    user_id=$(get_user_id)
    local encoded
    encoded=$(python3 -c "import urllib.parse; print(urllib.parse.quote('$query'))" 2>/dev/null || echo "$query")
    log "Searching: $query"
    api GET "/Users/$user_id/Items?searchTerm=$encoded&Recursive=true&Limit=20" | \
        jq -r '.Items[] | "  [\(.Id | .[0:8])] [\(.Type | .[0:3])] \(.Name) \(if .SeriesName then "(\(.SeriesName))" else "" end)"'
}

resume() {
    local user_id
    user_id=$(get_user_id)
    log "Continue Watching:"
    api GET "/Users/$user_id/Items/Resume?Limit=10&Recursive=true&MediaTypes=Video" | \
        jq -r '.Items[] | "  [\(.Id | .[0:8])] \(.Name) \(if .SeriesName then "(\(.SeriesName))" else "" end)"'
}

# ============ INTERACTIVE BROWSER ============

browse() {
    local current_id=""
    local history=()
    local in_syncplay=false

    [[ -f "$CONFIG_DIR/syncplay_group" ]] && in_syncplay=true

    # Set up tab completion
    setup_completion

    while true; do
        echo ""
        if [[ -z "$current_id" ]]; then
            list_libraries
        else
            list_items "$current_id"
        fi

        echo ""
        if $in_syncplay; then
            echo -e "${CYAN}[SyncPlay active]${NC}"
        fi
        echo -e "${BLUE}Commands: [id] enter/play, [b]ack, [s]earch, [g]roups, [j]oin, [l]eave, [n]ew, [q]uit  (id? for completion)${NC}"
        read -erp "> " cmd args || break  # -e for readline, Ctrl+D exits

        # Handle completion request (word ending with ?)
        if [[ "$cmd" == *"?" ]]; then
            local partial="${cmd%?}"
            local matches=()
            for item in "${COMPLETION_ITEMS[@]}"; do
                [[ "$item" == "$partial"* ]] && matches+=("$item")
            done
            if [[ ${#matches[@]} -eq 0 ]]; then
                echo "No matches for '$partial'"
            elif [[ ${#matches[@]} -eq 1 ]]; then
                cmd="${matches[0]}"
                echo "→ $cmd"
            else
                echo "Matches: ${matches[*]}"
                continue
            fi
        fi

        case "$cmd" in
            q|quit|exit) break ;;
            "") continue ;;  # Empty input, just redraw
            b|back)
                if [[ ${#history[@]} -gt 0 ]]; then
                    current_id="${history[-1]}"
                    unset 'history[-1]'
                else
                    current_id=""
                fi
                ;;
            s|search)
                [[ -z "$args" ]] && read -rp "Search: " args
                search "$args"
                ;;
            g|groups)
                syncplay_list
                ;;
            j|join)
                [[ -z "$args" ]] && {
                    syncplay_list
                    read -rp "Group ID: " args
                }
                syncplay_join "$args"
                start_websocket
                in_syncplay=true
                syncplay_check_and_play
                ;;
            l|leave)
                syncplay_leave
                in_syncplay=false
                ;;
            n|new)
                [[ -z "$args" ]] && read -rp "Group name: " args
                syncplay_new "${args:-mpv-syncplay}"
                start_websocket
                in_syncplay=true
                ;;
            r|resume)
                resume
                ;;
            *)
                if [[ -n "$cmd" ]]; then
                    local item_type
                    item_type=$(api GET "/Users/$(get_user_id)/Items/$(find_full_id "$cmd" 2>/dev/null || echo "$cmd")" 2>/dev/null | jq -r '.Type // "unknown"')

                    case "$item_type" in
                        Movie|Episode|Video|MusicVideo|Audio)
                            play_syncplay "$cmd"
                            ;;
                        Series|Season|BoxSet|Folder|CollectionFolder|UserView)
                            history+=("$current_id")
                            if [[ ${#cmd} -eq 8 ]]; then
                                current_id=$(find_full_id "$cmd")
                            else
                                current_id="$cmd"
                            fi
                            ;;
                        unknown) error "Item not found: $cmd" ;;
                        *) warn "Unknown type: $item_type" ;;
                    esac
                fi
                ;;
        esac
    done
}

# ============ MAIN ============

usage() {
    cat << 'EOF'
Jellyfin MPV SyncPlay Client

Usage: ./jellyfin-mpv.sh [command] [args]

Commands:
  (none)          Login if needed, then browse
  login           Authenticate with server
  browse          Interactive browser with SyncPlay

  SyncPlay:
  groups          List SyncPlay groups
  join <id>       Join a SyncPlay group (auto-syncs to current playback)
  new [name]      Create new SyncPlay group
  leave           Leave current SyncPlay group

  Playback:
  play <id>       Play item (synced if in group)
  search <query>  Search for items
  resume          Continue watching
  streams <id>    Show available audio/subtitle tracks for an item

Environment:
  JELLYFIN_URL    Server (default: https://jellyfin.eiko.blue)
  JELLYFIN_USER   Username (default: Nova)
  JELLYFIN_PASS   Password (default: 1234five)
  SYNCPLAY_GROUP  Auto-join this group ID on start

  Resolution & Quality:
  RESOLUTION      Resolution: original, auto, 4k, 1080p, 720p, 480p, 360p (default: original)
                  Use "auto" for adaptive HLS that adjusts quality based on network
  MAX_BITRATE     Max bitrate in kbps, 0 for unlimited (default: 0)
  USE_HLS         Force HLS streaming for adaptive bitrate (default: false)

  Subtitles:
  SUBTITLE_MODE   Subtitle mode: auto, off, or language code like "eng" (default: auto)

Examples:
  ./jellyfin-mpv.sh                           # Browse and play
  ./jellyfin-mpv.sh join 8b6c172a             # Join group and sync to current playback
  RESOLUTION=720p ./jellyfin-mpv.sh play abc  # Play at 720p
  SUBTITLE_MODE=jpn ./jellyfin-mpv.sh         # Prefer Japanese subtitles
EOF
}

main() {
    case "${1:-}" in
        login|auth) authenticate ;;
        browse|b) browse ;;
        groups|g) syncplay_list ;;
        join|j)
            syncplay_join "${2:?Group ID required}"
            start_websocket
            syncplay_check_and_play
            # Stay in browse mode to keep connection alive
            browse
            ;;
        new|n)
            syncplay_new "${2:-mpv-syncplay}"
            start_websocket
            ;;
        leave|l) syncplay_leave ;;
        play|p) play_syncplay "${2:?Item ID required}" ;;
        search|s) search "${2:?Query required}" ;;
        resume|r) resume ;;
        streams|info)
            [[ -z "${2:-}" ]] && { error "Usage: $0 streams <item_id>"; exit 1; }
            list_streams "$2"
            ;;
        help|-h|--help) usage ;;
        "")
            # Default flow: login -> auto-join syncplay -> browse
            [[ ! -f "$TOKEN_FILE" ]] && authenticate

            # Auto-join syncplay group if configured
            if [[ -n "$SYNCPLAY_GROUP" ]]; then
                syncplay_join "$SYNCPLAY_GROUP"
                start_websocket
                syncplay_check_and_play
            fi

            browse
            ;;
        *) error "Unknown: $1"; usage; exit 1 ;;
    esac
}

main "$@"
