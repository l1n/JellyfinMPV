# JellyfinMPV - Developer Notes

## Project Structure

```
/Users/novalinium/Documents/mpvjellyfin/
├── jellyfin.lua              # Main mpv Lua script (browser, SyncPlay, playback reporting)
├── flake.nix                 # Nix flake for development environment
└── CLAUDE.md                 # This file

/Applications/JellyfinMPV.app/
├── Contents/
│   ├── Info.plist            # App metadata, URL scheme registration (jellyfin://)
│   ├── MacOS/
│   │   ├── JellyfinMPV       # Shell script launcher
│   │   └── JellyfinMPV-handler  # Python URL handler
│   └── Resources/
│       ├── jellyfin.lua      # Copy of main script
│       ├── AppIcon.icns      # Combined Jellyfin+MPV icon
│       └── scripts/          # Bundled mpv scripts
│           ├── mpv_thumbnail_script_client_osc.lua
│           ├── mpv_thumbnail_script_server.lua (x3 workers)
│           └── mpv_crop_script.lua

~/.config/jellyfin-mpv/
├── token                     # Saved auth token
├── user_id                   # Saved user ID
└── handler.log               # URL handler debug log
```

## Jellyfin API

### Authentication

Header format:
```
X-Emby-Authorization: MediaBrowser Client="mpv-jellyfin", Device="mpv-jellyfin", DeviceId="unique-id", Version="1.0.0", Token="ACCESS_TOKEN"
```

#### Login
```
POST /Users/AuthenticateByName
Body: {"Username": "...", "Pw": "..."}
Response: {"AccessToken": "...", "User": {"Id": "...", "Name": "..."}}
```

### Browsing

#### Get Libraries (User Views)
```
GET /Users/{userId}/Views
Response: {"Items": [{"Id": "...", "Name": "...", "Type": "CollectionFolder"}]}
```

#### List Items in Folder
```
GET /Users/{userId}/Items?ParentId={parentId}&SortBy=SortName&SortOrder=Ascending&Recursive=false
Response: {"Items": [...], "TotalRecordCount": N}
```

#### Search
```
GET /Users/{userId}/Items?searchTerm={query}&Recursive=true&Limit=30
```

#### Get Item Details
```
GET /Users/{userId}/Items/{itemId}
Response: Full item metadata including UserData (playback position, play count, etc.)
```

#### Resume (Continue Watching)
```
GET /Users/{userId}/Items/Resume?Limit=20&Recursive=true&MediaTypes=Video
Response: {"Items": [...]}  # Only items with PlaybackPositionTicks > 0
```

### Playback

#### Get Playback Info
```
GET /Items/{itemId}/PlaybackInfo?UserId={userId}
Response: {"MediaSources": [{"Id": "...", "MediaStreams": [...]}]}
```

#### Stream URL Format
```
GET /Videos/{itemId}/stream?mediaSourceId={sourceId}&api_key={token}&static=true
# static=true = direct stream (no transcoding)
# Add startTimeTicks={ticks} to start at position
```

#### Subtitle URL
```
GET /Videos/{itemId}/{itemId}/Subtitles/{streamIndex}/Stream.vtt?api_key={token}
```

### Playback Reporting

**Important**: These endpoints return 204 No Content on success.

#### Report Playback Start
```
POST /Sessions/Playing
Body: {
    "ItemId": "...",
    "CanSeek": true,
    "IsPaused": false,
    "PositionTicks": 0
}
```

#### Report Progress (every 10 seconds)
```
POST /Sessions/Playing/Progress
Body: {
    "ItemId": "...",
    "CanSeek": true,
    "IsPaused": false,
    "PositionTicks": N
}
```

#### Report Playback Stop
```
POST /Sessions/Playing/Stopped
Body: {
    "ItemId": "...",
    "PositionTicks": N  # Final position - THIS IS WHAT SAVES RESUME POSITION
}
```

### SyncPlay

#### List Groups
```
GET /SyncPlay/List
Response: [{"GroupId": "...", "GroupName": "...", "Participants": [...]}]
```

#### Join Group
```
POST /SyncPlay/Join
Body: {"GroupId": "..."}
```

#### Leave Group
```
POST /SyncPlay/Leave
```

#### Signal Ready
```
POST /SyncPlay/Ready
Body: {"IsPlaying": true, "ItemId": "...", "PositionTicks": N}
```

#### Pause/Unpause
```
POST /SyncPlay/Pause
POST /SyncPlay/Unpause
```

#### Seek
```
POST /SyncPlay/Seek
Body: {"PositionTicks": N}
```

## Time Units

Jellyfin uses "ticks" for time:
- **1 tick = 100 nanoseconds**
- **1 second = 10,000,000 ticks**
- Convert: `seconds * 10000000 = ticks`
- Convert: `ticks / 10000000 = seconds`

## mpv Lua Script Notes

### Key State Variables
- `state.current_item_id` - Currently playing Jellyfin item ID (for playback reporting)
- `state.menu_open` - Whether browser overlay is visible
- `state.syncplay_enabled` - Whether in SyncPlay mode
- `last_reported_position` - Last known playback position (for end-of-file reporting)

### Event Flow
1. `on_file_loaded` - File starts playing → report start, begin progress timer
2. `on_time_pos_change` - Position changes → track for end-of-file
3. `on_end_file` - Playback ends → report stop with final position

### Known Issues
- `time-pos` returns nil/0 at end-of-file, so we track position continuously
- Progress timer runs every 10 seconds
- Position observer updates `last_reported_position` on every frame

### Preloading
When hovering over menu items for 0.5s, the script:
1. Fetches playback URL
2. Appends to mpv playlist (triggers buffering)
3. Uses preloaded URL when item is selected

## URL Scheme

Registered: `jellyfin://`

Formats:
- `jellyfin://{32-char-item-id}`
- `jellyfin://play/{item-id}`

Handler extracts item ID, fetches info, launches mpv with stream URL.

## Bundled Scripts

### mpv_thumbnail_script
- Generates seek preview thumbnails
- Requires `osc=no` (provides custom OSC)
- Multiple server copies = parallel thumbnail generation
- Press `T` to manually generate

### mpv_crop_script
- Press `c` to crop, `x` for guides, Enter to save
