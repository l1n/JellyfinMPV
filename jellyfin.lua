-- Jellyfin Browser for mpv
-- Full-featured Jellyfin client with SyncPlay support

local mp = require("mp")
local utils = require("mp.utils")
local options = require("mp.options")
local msg = require("mp.msg")

-- ============ CONFIGURATION ============

local config = {
    server = os.getenv("JELLYFIN_URL") or "https://jellyfin.eiko.blue",
    username = os.getenv("JELLYFIN_USER") or "",
    password = os.getenv("JELLYFIN_PASS") or "",
    resolution = os.getenv("RESOLUTION") or "original",
    subtitle_mode = os.getenv("SUBTITLE_MODE") or "auto",
    buffer_secs = tonumber(os.getenv("BUFFER_SECS")) or 15,  -- Buffer this many seconds before starting playback
    -- Prefer subs over dubs: prioritize original/Japanese audio, auto-enable English subs
    audio_lang = os.getenv("AUDIO_LANG") or "ja,jpn,japanese,ko,kor,korean,zh,chi,chinese,und,unknown",
    sub_lang = os.getenv("SUB_LANG") or "en,eng,english",
    device_name = "mpv-jellyfin",
    device_id = "mpv-jellyfin-" .. os.time(),
    config_dir = (os.getenv("XDG_CONFIG_HOME") or os.getenv("HOME") .. "/.config") .. "/jellyfin-mpv",
}

-- State
local state = {
    token = nil,
    user_id = nil,
    authenticated = false,

    -- Browser state
    menu_open = false,
    menu_items = {},
    menu_selected = 1,
    menu_scroll = 0,
    menu_title = "Jellyfin",
    menu_path = {},  -- Stack of {id, title} for navigation
    menu_mode = "browse",  -- browse, search, groups, input

    -- Input state
    input_buffer = "",
    input_prompt = "",
    input_callback = nil,

    -- SyncPlay state
    syncplay_group = nil,
    syncplay_enabled = false,
    last_sync_time = 0,
    buffer_offset = 2,
    consecutive_resyncs = 0,
    skip_sync_until = 0,

    -- Playlist
    current_item_id = nil,
    playlist_items = {},

    -- Preloading
    preloaded_item_id = nil,
    preloaded_url = nil,
}

-- OSD overlay
local overlay = mp.create_osd_overlay("ass-events")

-- Forward declarations
local close_menu, render_menu, load_items, clear_preload, preload_item

-- ============ UTILITIES ============

local function file_exists(path)
    local f = io.open(path, "r")
    if f then f:close() return true end
    return false
end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local content = f:read("*all")
    f:close()
    return content
end

local function write_file(path, content)
    os.execute("mkdir -p " .. config.config_dir)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(content)
    f:close()
    return true
end

local function json_decode(str)
    if not str or str == "" then return nil end
    local ok, result = pcall(utils.parse_json, str)
    if ok then return result end
    return nil
end

local function json_encode(tbl)
    return utils.format_json(tbl)
end

local function url_encode(str)
    if not str then return "" end
    str = string.gsub(str, "([^%w%-_.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return str
end

-- ============ API CLIENT ============

local function api_request(method, endpoint, body, expect_empty)
    local auth_header = string.format(
        'MediaBrowser Client="%s", Device="%s", DeviceId="%s", Version="1.0.0"',
        config.device_name,
        config.device_name,
        config.device_id
    )
    if state.token then
        auth_header = auth_header .. string.format(', Token="%s"', state.token)
    end

    local args = {
        "/usr/bin/curl", "-s", "-X", method,
        "-H", "Content-Type: application/json",
        "-H", "X-Emby-Authorization: " .. auth_header,
    }

    if body then
        table.insert(args, "-d")
        table.insert(args, body)
    end

    local url = config.server .. endpoint
    table.insert(args, url)

    msg.debug("API: " .. method .. " " .. endpoint)

    local result = mp.command_native({
        name = "subprocess",
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
        args = args,
    })

    if not result then
        msg.error("API request failed: subprocess returned nil")
        mp.osd_message("API Error: subprocess failed", 3)
        return nil
    end

    msg.verbose("API status: " .. tostring(result.status))
    msg.verbose("API stdout length: " .. tostring(result.stdout and #result.stdout or 0))
    msg.verbose("API stderr: " .. tostring(result.stderr or ""))

    if result.status ~= 0 then
        msg.error("API request failed: status=" .. tostring(result.status) .. " stderr=" .. (result.stderr or ""))
        mp.osd_message("API Error: status " .. tostring(result.status), 3)
        return nil
    end

    -- Some POST endpoints return 204 No Content, which is success
    if not result.stdout or result.stdout == "" then
        if expect_empty then
            return true  -- Success, but no content
        end
        msg.warn("API returned empty response for " .. endpoint)
        return nil
    end

    local decoded = json_decode(result.stdout)
    if not decoded then
        msg.error("Failed to parse JSON: " .. result.stdout:sub(1, 200))
        mp.osd_message("API Error: invalid JSON", 3)
    end

    return decoded
end

local function api_get(endpoint)
    return api_request("GET", endpoint, nil)
end

local function api_post(endpoint, body, expect_empty)
    local body_str = body and json_encode(body) or "{}"
    return api_request("POST", endpoint, body_str, expect_empty)
end

-- ============ AUTHENTICATION ============

local function load_token()
    local token = read_file(config.config_dir .. "/token")
    local user_id = read_file(config.config_dir .. "/user_id")
    if token and user_id then
        state.token = token:gsub("%s+", "")
        state.user_id = user_id:gsub("%s+", "")
        state.authenticated = true
        return true
    end
    return false
end

local function save_token()
    write_file(config.config_dir .. "/token", state.token)
    write_file(config.config_dir .. "/user_id", state.user_id)
end

local function authenticate(username, password)
    local body = json_encode({
        Username = username,
        Pw = password
    })

    local response = api_request("POST", "/Users/AuthenticateByName", body)

    if response and response.AccessToken then
        state.token = response.AccessToken
        state.user_id = response.User.Id
        state.authenticated = true
        save_token()
        mp.osd_message("Logged in as " .. response.User.Name, 2)
        return true
    else
        mp.osd_message("Authentication failed", 3)
        return false
    end
end

local function ensure_auth()
    if state.authenticated then
        msg.debug("Already authenticated")
        return true
    end

    if load_token() then
        msg.info("Loaded saved token")
        return true
    end

    -- Try auto-login with env credentials
    if config.username ~= "" and config.password ~= "" then
        msg.info("Attempting auto-login as " .. config.username)
        return authenticate(config.username, config.password)
    end

    msg.error("No credentials available")
    mp.osd_message("Not authenticated. Set JELLYFIN_USER and JELLYFIN_PASS", 3)
    return false
end

-- ============ PLAYBACK ============

local function get_playback_url(item_id, start_ticks)
    if not ensure_auth() then return nil end

    local playback_info = api_get("/Items/" .. item_id .. "/PlaybackInfo?UserId=" .. state.user_id)
    if not playback_info or not playback_info.MediaSources then return nil end

    local media_source_id = playback_info.MediaSources[1].Id
    local params = "mediaSourceId=" .. media_source_id .. "&api_key=" .. state.token

    if config.resolution == "original" then
        params = params .. "&static=true"
    elseif config.resolution == "auto" then
        -- HLS adaptive
        local url = config.server .. "/Videos/" .. item_id .. "/master.m3u8?" .. params
        url = url .. "&videoCodec=h264&audioCodec=aac"
        return url
    else
        params = params .. "&static=false&videoCodec=h264&audioCodec=aac"
        local heights = { ["4k"] = 2160, ["1080p"] = 1080, ["720p"] = 720, ["480p"] = 480, ["360p"] = 360 }
        local h = heights[config.resolution]
        if h then
            params = params .. "&maxHeight=" .. h .. "&maxWidth=" .. math.floor(h * 16 / 9)
        end
    end

    if start_ticks and start_ticks > 0 then
        params = params .. "&startTimeTicks=" .. start_ticks
    end

    return config.server .. "/Videos/" .. item_id .. "/stream?" .. params
end

local function get_subtitle_url(item_id, index)
    return config.server .. "/Videos/" .. item_id .. "/" .. item_id .. "/Subtitles/" .. index .. "/Stream.vtt?api_key=" .. state.token
end

local function play_item(item_id, start_ticks)
    if not ensure_auth() then return end

    local item = api_get("/Users/" .. state.user_id .. "/Items/" .. item_id)
    if not item then
        mp.osd_message("Failed to get item info", 2)
        return
    end

    -- Check for resume position from Jellyfin if not specified
    if not start_ticks or start_ticks == 0 then
        local user_data = item.UserData
        if user_data and user_data.PlaybackPositionTicks and user_data.PlaybackPositionTicks > 0 then
            start_ticks = user_data.PlaybackPositionTicks
            local pos_sec = math.floor(start_ticks / 10000000)
            mp.osd_message(string.format("Resuming at %d:%02d", math.floor(pos_sec/60), pos_sec%60), 2)
        end
    end

    local item_type = item.Type

    -- Handle containers
    if item_type == "Series" or item_type == "Season" or item_type == "BoxSet" or
       item_type == "Folder" or item_type == "CollectionFolder" or item_type == "UserView" then
        -- Navigate into folder
        table.insert(state.menu_path, { id = item_id, title = item.Name })
        load_items(item_id)
        return
    end

    -- Use preloaded URL if available and no resume position
    local url
    if state.preloaded_item_id == item_id and state.preloaded_url and (not start_ticks or start_ticks == 0) then
        url = state.preloaded_url
        msg.info("Using preloaded URL")
    else
        url = get_playback_url(item_id, start_ticks)
    end

    if not url then
        mp.osd_message("Failed to get playback URL", 2)
        return
    end

    state.current_item_id = item_id
    clear_preload()  -- Clear any preloaded items
    close_menu()

    -- Load the file
    mp.commandv("loadfile", url)

    -- Seek to resume position after file loads
    if start_ticks and start_ticks > 0 then
        local start_sec = math.floor(start_ticks / 10000000)
        msg.info("Will seek to resume position: " .. start_sec .. "s")
        -- Use a one-time handler to seek after file loads
        local function seek_on_load()
            mp.unregister_event(seek_on_load)
            msg.info("Seeking to " .. start_sec .. "s")
            mp.commandv("seek", start_sec, "absolute")
        end
        mp.register_event("file-loaded", seek_on_load)
    end

    -- Set title
    mp.set_property("force-media-title", item.Name)

    -- Handle subtitles
    if config.resolution == "original" then
        local playback_info = api_get("/Items/" .. item_id .. "/PlaybackInfo?UserId=" .. state.user_id)
        if playback_info and playback_info.MediaSources then
            local streams = playback_info.MediaSources[1].MediaStreams or {}
            for _, stream in ipairs(streams) do
                if stream.Type == "Subtitle" then
                    local sub_url = get_subtitle_url(item_id, stream.Index)
                    mp.commandv("sub-add", sub_url, "auto", stream.DisplayTitle or stream.Language or "Unknown")
                end
            end
        end
    end

    -- If in SyncPlay, signal ready
    if state.syncplay_enabled then
        syncplay_ready(item_id, start_ticks or 0)
    end

    mp.osd_message("Playing: " .. item.Name, 2)
end

-- Preload item URL when hovering (for faster playback start)
preload_item = function(item_id)
    if not item_id or item_id == state.preloaded_item_id then return end
    if not ensure_auth() then return end

    -- Check if item is playable (not a folder)
    local item = state.menu_items[state.menu_selected]
    if not item or not item.item then return end

    local item_type = item.item.Type
    if item_type == "Series" or item_type == "Season" or item_type == "BoxSet" or
       item_type == "Folder" or item_type == "CollectionFolder" or item_type == "UserView" then
        return  -- Don't preload folders
    end

    -- Fetch URL in background
    msg.debug("Preloading item: " .. item_id)

    local url = get_playback_url(item_id, nil)
    if url then
        state.preloaded_item_id = item_id
        state.preloaded_url = url
        -- Append to playlist so mpv starts buffering
        mp.commandv("loadfile", url, "append")
        msg.info("Preloaded: " .. (item.name or item_id))
    end
end

-- Clear preloaded items from playlist
clear_preload = function()
    if state.preloaded_item_id then
        -- Remove appended items from playlist (keep only current or none)
        local count = mp.get_property_number("playlist-count") or 0
        for i = count, 2, -1 do
            mp.commandv("playlist-remove", i - 1)
        end
        state.preloaded_item_id = nil
        state.preloaded_url = nil
    end
end

-- ============ BROWSING ============

local function load_libraries()
    mp.osd_message("Loading libraries...", 1)

    if not ensure_auth() then
        msg.error("Not authenticated")
        state.menu_items = {{ id = nil, name = "Authentication failed - check credentials", type = "---" }}
        state.menu_title = "Jellyfin - Error"
        return
    end

    msg.info("Fetching libraries for user: " .. state.user_id)
    local response = api_get("/Users/" .. state.user_id .. "/Views")

    if not response then
        msg.error("Failed to get libraries response")
        state.menu_items = {{ id = nil, name = "Failed to connect to server", type = "---" }}
        state.menu_title = "Jellyfin - Error"
        return
    end

    if not response.Items then
        msg.error("No Items in response")
        state.menu_items = {{ id = nil, name = "No libraries found", type = "---" }}
        state.menu_title = "Jellyfin - Error"
        return
    end

    state.menu_items = {}
    for _, item in ipairs(response.Items) do
        table.insert(state.menu_items, {
            id = item.Id,
            name = item.Name,
            type = "Library",
            item = item
        })
    end

    if #state.menu_items == 0 then
        state.menu_items = {{ id = nil, name = "No libraries found", type = "---" }}
    end

    msg.info("Loaded " .. #state.menu_items .. " libraries")
    state.menu_title = "Jellyfin Libraries"
    state.menu_selected = 1
    state.menu_scroll = 0
end

load_items = function(parent_id)
    if not ensure_auth() then return end

    local endpoint = "/Users/" .. state.user_id .. "/Items?SortBy=SortName&SortOrder=Ascending&Recursive=false"
    if parent_id then
        endpoint = endpoint .. "&ParentId=" .. parent_id
    end

    local response = api_get(endpoint)
    if not response or not response.Items then return end

    state.menu_items = {}
    for _, item in ipairs(response.Items) do
        local type_short = (item.Type or "???"):sub(1, 3)
        table.insert(state.menu_items, {
            id = item.Id,
            name = item.Name,
            type = type_short,
            item = item
        })
    end

    state.menu_selected = 1
    state.menu_scroll = 0

    if #state.menu_path > 0 then
        state.menu_title = state.menu_path[#state.menu_path].title
    else
        state.menu_title = "Jellyfin Libraries"
    end
end

local function load_resume()
    if not ensure_auth() then return end

    local response = api_get("/Users/" .. state.user_id .. "/Items/Resume?Limit=20&Recursive=true&MediaTypes=Video")
    if not response or not response.Items then return end

    state.menu_items = {}
    for _, item in ipairs(response.Items) do
        local name = item.Name
        if item.SeriesName then
            name = item.SeriesName .. " - " .. name
        end
        table.insert(state.menu_items, {
            id = item.Id,
            name = name,
            type = (item.Type or "???"):sub(1, 3),
            item = item,
            resume_ticks = item.UserData and item.UserData.PlaybackPositionTicks or 0
        })
    end

    state.menu_title = "Continue Watching"
    state.menu_selected = 1
    state.menu_scroll = 0
end

local function do_search(query)
    if not ensure_auth() then return end

    local endpoint = "/Users/" .. state.user_id .. "/Items?searchTerm=" .. url_encode(query) .. "&Recursive=true&Limit=30"
    local response = api_get(endpoint)
    if not response or not response.Items then return end

    state.menu_items = {}
    for _, item in ipairs(response.Items) do
        local name = item.Name
        if item.SeriesName then
            name = item.SeriesName .. " - " .. name
        end
        table.insert(state.menu_items, {
            id = item.Id,
            name = name,
            type = (item.Type or "???"):sub(1, 3),
            item = item
        })
    end

    state.menu_title = "Search: " .. query
    state.menu_selected = 1
    state.menu_scroll = 0
    state.menu_mode = "browse"
end

-- ============ SYNCPLAY ============

local function load_syncplay_groups()
    if not ensure_auth() then return end

    local response = api_get("/SyncPlay/List")
    if not response then return end

    state.menu_items = {}
    for _, group in ipairs(response) do
        table.insert(state.menu_items, {
            id = group.GroupId,
            name = group.GroupName .. " (" .. #(group.Participants or {}) .. " users)",
            type = "Grp",
            group = group
        })
    end

    if #state.menu_items == 0 then
        table.insert(state.menu_items, { id = nil, name = "(No active groups)", type = "---" })
    end

    state.menu_title = "SyncPlay Groups"
    state.menu_selected = 1
    state.menu_scroll = 0
    state.menu_mode = "groups"
end

local function syncplay_join(group_id)
    if not ensure_auth() then return end

    api_post("/SyncPlay/Join", { GroupId = group_id })
    state.syncplay_group = group_id
    state.syncplay_enabled = true

    mp.osd_message("Joined SyncPlay group", 2)

    -- Check if group is playing something
    syncplay_check_playback()
end

local function syncplay_leave()
    if not state.syncplay_enabled then return end

    api_post("/SyncPlay/Leave", {})
    state.syncplay_group = nil
    state.syncplay_enabled = false

    mp.osd_message("Left SyncPlay group", 2)
end

local function syncplay_ready(item_id, position_ticks)
    api_post("/SyncPlay/Ready", {
        IsPlaying = true,
        ItemId = item_id,
        PositionTicks = position_ticks,
        PlaylistItemId = item_id
    })
end

local function syncplay_pause()
    if not state.syncplay_enabled then return end
    api_post("/SyncPlay/Pause", {})
end

local function syncplay_unpause()
    if not state.syncplay_enabled then return end
    api_post("/SyncPlay/Unpause", {})
end

local function syncplay_seek(position_ticks)
    if not state.syncplay_enabled then return end
    api_post("/SyncPlay/Seek", { PositionTicks = position_ticks })
end

local function syncplay_check_playback()
    if not state.syncplay_enabled then return end

    local sessions = api_get("/Sessions")
    if not sessions then return end

    -- Find a session with active playback
    for _, session in ipairs(sessions) do
        if session.NowPlayingItem then
            local item_id = session.NowPlayingItem.Id
            local item_name = session.NowPlayingItem.Name
            local position_ticks = (session.PlayState and session.PlayState.PositionTicks) or 0

            -- Add buffer offset
            position_ticks = position_ticks + (state.buffer_offset * 10000000)

            mp.osd_message("Syncing to: " .. item_name, 2)

            -- Signal ready first
            syncplay_ready(item_id, position_ticks)

            -- Then play
            play_item(item_id, position_ticks)
            return
        end
    end

    mp.osd_message("No active playback in group", 2)
end

-- ============ SCREENSHOTS ============

local function screenshot_to_clipboard()
    -- Take screenshot to temp file, then copy to clipboard (macOS)
    local tmp_path = "/tmp/mpv-screenshot.png"
    mp.commandv("screenshot-to-file", tmp_path, "subtitles")

    -- Copy to clipboard using osascript (macOS)
    local cmd = string.format(
        'osascript -e \'set the clipboard to (read (POSIX file "%s") as JPEG picture)\'',
        tmp_path
    )
    os.execute(cmd)
    mp.osd_message("Screenshot copied to clipboard", 1)
    msg.info("Screenshot copied to clipboard: " .. tmp_path)
end

-- ============ PLAYBACK REPORTING ============

local progress_timer = nil
local last_reported_position = 0  -- Track last known position for end-of-file reporting

local function report_playback_start(item_id)
    if not ensure_auth() then return end

    local result = api_post("/Sessions/Playing", {
        ItemId = item_id,
        CanSeek = true,
        IsPaused = mp.get_property_bool("pause") or false,
        PositionTicks = math.floor((mp.get_property_number("time-pos") or 0) * 10000000)
    }, true)  -- expect empty response
    msg.info("Reported playback start for " .. item_id .. " - result: " .. tostring(result))
    if result then
        mp.osd_message("Jellyfin: playback started", 1)
    end
end

local function report_playback_progress()
    if not state.current_item_id then
        msg.debug("Progress report skipped: no current_item_id")
        return
    end
    if not ensure_auth() then return end

    local pos = mp.get_property_number("time-pos") or 0
    local paused = mp.get_property_bool("pause") or false

    -- Track last known position for end-of-file reporting
    if pos > 0 then
        last_reported_position = pos
    end

    local result = api_post("/Sessions/Playing/Progress", {
        ItemId = state.current_item_id,
        CanSeek = true,
        IsPaused = paused,
        PositionTicks = math.floor(pos * 10000000)
    }, true)  -- expect empty response
    msg.info("Reported progress: " .. string.format("%.0f", pos) .. "s for " .. state.current_item_id .. " - result: " .. tostring(result))
end

local function report_playback_stop(item_id, position_ticks)
    if not ensure_auth() then return end

    -- Send final progress update to ensure position is saved
    -- (the Stopped endpoint may not save position on some Jellyfin versions)
    api_post("/Sessions/Playing/Progress", {
        ItemId = item_id,
        CanSeek = true,
        IsPaused = true,
        PositionTicks = position_ticks or 0
    }, true)

    local result = api_post("/Sessions/Playing/Stopped", {
        ItemId = item_id,
        PositionTicks = position_ticks or 0
    }, true)  -- expect empty response
    msg.info("Reported playback stopped for " .. item_id .. " at " .. tostring(position_ticks) .. " ticks - result: " .. tostring(result))
end

local function start_progress_timer()
    if progress_timer then progress_timer:kill() end
    -- Report progress every 10 seconds
    progress_timer = mp.add_periodic_timer(10, report_playback_progress)
end

local function stop_progress_timer()
    if progress_timer then
        progress_timer:kill()
        progress_timer = nil
    end
end

-- SyncPlay sync timer
local sync_timer = nil

local function syncplay_sync()
    if not state.syncplay_enabled then return end
    if not state.current_item_id then return end

    local now = os.time()
    if now < state.skip_sync_until then return end

    local sessions = api_get("/Sessions")
    if not sessions then return end

    for _, session in ipairs(sessions) do
        if session.NowPlayingItem and session.NowPlayingItem.Id == state.current_item_id then
            local group_pos = ((session.PlayState and session.PlayState.PositionTicks) or 0) / 10000000
            local group_paused = session.PlayState and session.PlayState.IsPaused

            local my_pos = mp.get_property_number("time-pos") or 0
            local my_paused = mp.get_property_bool("pause")

            local drift = math.abs(group_pos - my_pos)

            -- Resync if drifted more than 2 seconds
            if drift > 2 then
                -- Track consecutive resyncs
                if (now - state.last_sync_time) < 30 then
                    state.consecutive_resyncs = state.consecutive_resyncs + 1
                    if state.consecutive_resyncs >= 2 then
                        state.buffer_offset = math.min(state.buffer_offset + 1, 10)
                        mp.osd_message("Buffering trouble, offset: " .. state.buffer_offset .. "s", 2)
                    end
                else
                    state.consecutive_resyncs = 0
                end
                state.last_sync_time = now

                local seek_to = group_pos + state.buffer_offset
                mp.set_property_number("time-pos", seek_to)
                mp.osd_message(string.format("Resync: %.0fs drift, seeking to %.0fs", drift, seek_to), 1)
            end

            -- Sync pause state
            if group_paused and not my_paused then
                mp.set_property_bool("pause", true)
            elseif not group_paused and my_paused then
                mp.set_property_bool("pause", false)
            end

            return
        end
    end
end

local function start_sync_timer()
    if sync_timer then sync_timer:kill() end
    sync_timer = mp.add_periodic_timer(3, syncplay_sync)
end

local function stop_sync_timer()
    if sync_timer then
        sync_timer:kill()
        sync_timer = nil
    end
end

-- ============ OSD MENU RENDERING ============

render_menu = function()
    if not state.menu_open then
        overlay:remove()
        return
    end

    local lines = {}
    local visible_items = 15

    -- Title
    local title = state.menu_title
    if state.syncplay_enabled then
        title = title .. " [SyncPlay]"
    end
    table.insert(lines, "{\\b1\\fs28}" .. title .. "{\\b0}")
    table.insert(lines, "{\\fs20\\1c&H888888&}" .. string.rep("-", 50))

    -- Input mode
    if state.menu_mode == "input" then
        table.insert(lines, "{\\fs22\\1c&HFFFFFF&}" .. state.input_prompt .. state.input_buffer .. "_")
    else
        -- Items
        local start_idx = state.menu_scroll + 1
        local end_idx = math.min(start_idx + visible_items - 1, #state.menu_items)

        for i = start_idx, end_idx do
            local item = state.menu_items[i]

            local prefix = "  "
            local color = "\\1c&HCCCCCC&"

            if i == state.menu_selected then
                prefix = "> "
                color = "\\1c&H00FFFF&"
            end

            local type_tag = ""
            if item.type and item.type ~= "Library" and item.type ~= "Grp" and item.type ~= "---" then
                type_tag = "[" .. item.type .. "] "
            end

            local display = prefix .. type_tag .. (item.name or "???")
            if #display > 55 then
                display = display:sub(1, 52) .. "..."
            end

            table.insert(lines, "{\\fs22" .. color .. "}" .. display)
        end

        -- Pad empty lines
        for i = end_idx - start_idx + 1, visible_items - 1 do
            table.insert(lines, "")
        end

        -- Scroll indicator
        if #state.menu_items > 0 then
            table.insert(lines, "{\\fs18\\1c&H888888&}" .. string.format("(%d/%d)", state.menu_selected, #state.menu_items))
        end
    end

    -- Help line
    table.insert(lines, "")
    if state.menu_mode == "input" then
        table.insert(lines, "{\\fs18\\1c&H888888&}Enter: confirm  Esc: cancel")
    elseif state.menu_mode == "groups" then
        table.insert(lines, "{\\fs18\\1c&H888888&}Enter: join  Backspace: back  Esc: close")
    else
        table.insert(lines, "{\\fs18\\1c&H888888&}Up/Down: nav  Enter: select  Backspace: back")
        table.insert(lines, "{\\fs18\\1c&H888888&}s: search  g: groups  r: resume  Esc: close")
    end

    -- Build ASS string with simple positioning
    local ass = "{\\an7\\pos(50,50)\\fs22\\1c&HFFFFFF&\\bord2\\shad1}"
    ass = ass .. table.concat(lines, "\\N")

    overlay.data = ass
    overlay:update()
end

-- ============ MENU NAVIGATION ============

local function open_menu()
    if not ensure_auth() then return end

    state.menu_open = true
    state.menu_mode = "browse"
    state.menu_path = {}

    load_libraries()
    render_menu()
end

local preload_timer = nil

close_menu = function()
    state.menu_open = false
    state.menu_mode = "browse"
    overlay:remove()

    -- Cancel pending preload and clear preloaded items
    if preload_timer then
        preload_timer:kill()
        preload_timer = nil
    end
    clear_preload()
end

local function schedule_preload()
    -- Cancel any pending preload
    if preload_timer then
        preload_timer:kill()
        preload_timer = nil
    end

    -- Schedule preload after 0.5s of hovering
    local item = state.menu_items[state.menu_selected]
    if item and item.id then
        preload_timer = mp.add_timeout(0.5, function()
            preload_item(item.id)
            preload_timer = nil
        end)
    end
end

local function menu_up()
    if state.menu_selected > 1 then
        state.menu_selected = state.menu_selected - 1
        if state.menu_selected <= state.menu_scroll then
            state.menu_scroll = math.max(0, state.menu_scroll - 1)
        end
        schedule_preload()
    end
    render_menu()
end

local function menu_down()
    if state.menu_selected < #state.menu_items then
        state.menu_selected = state.menu_selected + 1
        if state.menu_selected > state.menu_scroll + 15 then
            state.menu_scroll = state.menu_scroll + 1
        end
        schedule_preload()
    end
    render_menu()
end

local function menu_select()
    if state.menu_mode == "input" then
        if state.input_callback then
            state.input_callback(state.input_buffer)
        end
        state.menu_mode = "browse"
        render_menu()
        return
    end

    local item = state.menu_items[state.menu_selected]
    if not item or not item.id then return end

    if state.menu_mode == "groups" then
        syncplay_join(item.id)
        close_menu()
        return
    end

    -- Play or navigate
    local item_data = item.item
    if item_data then
        local item_type = item_data.Type
        if item_type == "Series" or item_type == "Season" or item_type == "BoxSet" or
           item_type == "Folder" or item_type == "CollectionFolder" or item_type == "UserView" then
            table.insert(state.menu_path, { id = item.id, title = item.name })
            load_items(item.id)
            render_menu()
            return
        end
    end

    -- Play with resume position if available
    local start_ticks = item.resume_ticks or 0
    play_item(item.id, start_ticks)
end

local function menu_back()
    if state.menu_mode == "input" then
        state.menu_mode = "browse"
        render_menu()
        return
    end

    if state.menu_mode == "groups" then
        state.menu_mode = "browse"
        load_libraries()
        render_menu()
        return
    end

    if #state.menu_path > 0 then
        table.remove(state.menu_path)
        if #state.menu_path > 0 then
            load_items(state.menu_path[#state.menu_path].id)
        else
            load_libraries()
        end
        render_menu()
    else
        close_menu()
    end
end

local function start_input(prompt, callback)
    state.menu_mode = "input"
    state.input_prompt = prompt
    state.input_buffer = ""
    state.input_callback = callback
    render_menu()
end

local function menu_search()
    start_input("Search: ", function(query)
        if query and query ~= "" then
            do_search(query)
            render_menu()
        end
    end)
    render_menu()
end

local function menu_groups()
    load_syncplay_groups()
    render_menu()
end

local function menu_resume()
    load_resume()
    render_menu()
end

-- ============ INPUT HANDLING ============

local function handle_char(char)
    if state.menu_mode == "input" then
        state.input_buffer = state.input_buffer .. char
        render_menu()
        return true
    end
    return false
end

local function handle_backspace()
    if state.menu_mode == "input" and #state.input_buffer > 0 then
        state.input_buffer = state.input_buffer:sub(1, -2)
        render_menu()
        return true
    end
    return false
end

-- ============ MPV EVENT HOOKS ============

local last_pause_state = nil
local last_position = 0

local function on_pause_change(_, paused)
    if not state.syncplay_enabled then return end
    if paused == last_pause_state then return end

    last_pause_state = paused
    state.skip_sync_until = os.time() + 5

    if paused then
        syncplay_pause()
    else
        syncplay_unpause()
    end
end

local function on_seek()
    if not state.syncplay_enabled then return end

    local pos = mp.get_property_number("time-pos") or 0
    local diff = math.abs(pos - last_position)

    if diff > 3 then
        state.skip_sync_until = os.time() + 5
        syncplay_seek(math.floor(pos * 10000000))
    end

    last_position = pos
end

local function on_file_loaded()
    last_pause_state = mp.get_property_bool("pause")
    last_position = mp.get_property_number("time-pos") or 0
    last_reported_position = last_position  -- Initialize with starting position

    msg.info("File loaded event - current_item_id: " .. tostring(state.current_item_id))

    if state.syncplay_enabled then
        start_sync_timer()
    end

    -- Report playback to Jellyfin
    if state.current_item_id then
        msg.info("Reporting playback start...")
        report_playback_start(state.current_item_id)
        start_progress_timer()
    else
        msg.warn("No current_item_id set, playback not reported to Jellyfin")
    end

    -- Auto-generate thumbnails in background (even for long videos)
    mp.add_timeout(1, function()
        mp.command("script-binding generate-thumbnails")
        msg.info("Triggered thumbnail generation")
    end)
end

-- Track position changes continuously for accurate end-of-file reporting
local last_logged_pos = 0
local function on_time_pos_change(_, pos)
    if pos and pos > 0 then
        last_reported_position = pos
        -- Log every 30 seconds for debugging
        if math.floor(pos / 30) > math.floor(last_logged_pos / 30) then
            msg.info("Position tracking: " .. string.format("%.0f", pos) .. "s (item: " .. tostring(state.current_item_id) .. ")")
            last_logged_pos = pos
        end
    end
end

local pending_stop_report = nil  -- Store item to report on shutdown

local function on_end_file(event)
    stop_sync_timer()
    stop_progress_timer()

    msg.info("End file event - reason: " .. tostring(event.reason))
    msg.info("End file event - current_item_id: " .. tostring(state.current_item_id))
    msg.info("End file event - last_reported_position: " .. tostring(last_reported_position))

    -- Report playback stopped
    if state.current_item_id then
        -- Use last reported position if current position is unavailable (common at end-of-file)
        local pos = mp.get_property_number("time-pos")
        msg.info("End file event - time-pos from mpv: " .. tostring(pos))
        if not pos or pos == 0 then
            pos = last_reported_position
        end

        -- If position is still 0, save for shutdown handler (last resort)
        if pos == 0 then
            pending_stop_report = {item_id = state.current_item_id}
            msg.warn("Position is 0, will try to report on shutdown")
            -- DON'T reset last_reported_position - shutdown handler needs it
        else
            msg.info("Reporting playback stop at position " .. string.format("%.0f", pos) .. "s")
            report_playback_stop(state.current_item_id, math.floor(pos * 10000000))
            -- Reset for next playback
            last_reported_position = 0
            last_logged_pos = 0
        end

        state.current_item_id = nil
    else
        msg.warn("No current_item_id set, stop not reported to Jellyfin")
    end
end

local function on_shutdown()
    -- Last chance to report playback stop
    if pending_stop_report then
        local pos = last_reported_position
        msg.info("Shutdown: last_reported_position = " .. tostring(pos))
        if pos and pos > 0 then
            msg.info("Shutdown: reporting stop at " .. string.format("%.0f", pos) .. "s")
            report_playback_stop(pending_stop_report.item_id, math.floor(pos * 10000000))
        else
            msg.warn("Shutdown: no position to report (pos=" .. tostring(pos) .. ")")
        end
        pending_stop_report = nil
        last_reported_position = 0
    end
end

-- ============ KEY BINDINGS ============

local function setup_bindings()
    -- Menu toggle
    mp.add_key_binding("b", "jellyfin-browse", function()
        if state.menu_open then
            close_menu()
        else
            open_menu()
        end
    end)

    -- Menu navigation (active when menu is open) - repeatable for holding keys
    mp.add_key_binding("UP", "jellyfin-up", function()
        if state.menu_open then menu_up()
        else mp.command("add volume 2") end
    end, { repeatable = true })
    mp.add_key_binding("DOWN", "jellyfin-down", function()
        if state.menu_open then menu_down()
        else mp.command("add volume -2") end
    end, { repeatable = true })
    mp.add_key_binding("k", "jellyfin-up-k", function()
        if state.menu_open and state.menu_mode ~= "input" then menu_up()
        elseif state.menu_open then handle_char("k")
        -- no default mpv binding for k
        end
    end, { repeatable = true })
    mp.add_key_binding("j", "jellyfin-down-j", function()
        if state.menu_open and state.menu_mode ~= "input" then menu_down()
        elseif state.menu_open then handle_char("j")
        else mp.command("cycle sub") end  -- mpv default: cycle subtitles
    end, { repeatable = true })
    mp.add_key_binding("ENTER", "jellyfin-select", function()
        if state.menu_open then menu_select() end
    end)
    mp.add_key_binding("ESC", "jellyfin-close", function()
        if state.menu_open then close_menu() end
    end)
    mp.add_key_binding("BS", "jellyfin-backspace", function()
        if state.menu_open then
            if not handle_backspace() then
                menu_back()
            end
        end
    end)

    -- Menu shortcuts
    mp.add_key_binding("/", "jellyfin-search-slash", function()
        if state.menu_open and state.menu_mode ~= "input" then
            menu_search()
        end
    end)
    mp.add_key_binding("s", "jellyfin-search", function()
        if state.menu_open and state.menu_mode ~= "input" then
            menu_search()
        elseif state.menu_open then
            handle_char("s")
        else
            mp.command("screenshot")  -- mpv default
        end
    end)
    mp.add_key_binding("g", "jellyfin-groups", function()
        if state.menu_open and state.menu_mode ~= "input" then
            menu_groups()
        elseif state.menu_open then
            handle_char("g")
        end
    end)
    mp.add_key_binding("r", "jellyfin-resume", function()
        if state.menu_open and state.menu_mode ~= "input" then
            menu_resume()
        elseif state.menu_open then
            handle_char("r")
        end
    end)
    mp.add_key_binding("q", "jellyfin-quit-menu", function()
        if state.menu_open and state.menu_mode ~= "input" then
            close_menu()
        elseif state.menu_open then
            handle_char("q")
        else
            -- Pass through to mpv's default quit
            mp.command("quit")
        end
    end)
    mp.add_key_binding("h", "jellyfin-back-h", function()
        if state.menu_open and state.menu_mode ~= "input" then
            menu_back()
        elseif state.menu_open then
            handle_char("h")
        end
    end)
    mp.add_key_binding("l", "jellyfin-select-l", function()
        if state.menu_open and state.menu_mode ~= "input" then
            menu_select()
        elseif state.menu_open then
            handle_char("l")
        else
            mp.command("ab-loop")  -- mpv default: A-B loop
        end
    end)
    mp.add_key_binding("L", "jellyfin-leave", function()
        if state.menu_open and state.menu_mode ~= "input" then
            syncplay_leave()
            render_menu()
        end
    end)

    -- Text input for search (exclude keys with special bindings)
    local special_keys = { s=1, g=1, r=1, l=1, b=1, q=1, h=1, j=1, k=1, ["/"] = 1 }
    for i = 32, 126 do
        local char = string.char(i)
        if not special_keys[char] then
            mp.add_key_binding(char, "jellyfin-char-" .. i, function()
                if state.menu_open then handle_char(char) end
            end)
        end
    end
    mp.add_key_binding("SPACE", "jellyfin-space", function()
        if state.menu_open and state.menu_mode == "input" then
            handle_char(" ")
        elseif not state.menu_open then
            -- Pass through to mpv's default pause/play toggle
            mp.command("cycle pause")
        end
    end)
end

-- ============ INITIALIZATION ============

local function init()
    msg.info("Jellyfin browser loaded")
    msg.info("Server: " .. config.server)
    msg.info("User: " .. (config.username ~= "" and config.username or "(not set)"))
    msg.info("Config dir: " .. config.config_dir)

    -- Set buffer/cache settings for streaming (don't block on initial buffer)
    if config.buffer_secs > 0 then
        mp.set_property_number("cache-secs", config.buffer_secs)
        mp.set_property_number("demuxer-readahead-secs", config.buffer_secs)
        mp.set_property("cache-pause-initial", "no")  -- Don't wait for buffer before starting
        msg.info("Buffer: " .. config.buffer_secs .. "s")
    end

    -- Set audio/subtitle language preferences (prefer subs over dubs)
    mp.set_property("alang", config.audio_lang)
    mp.set_property("slang", config.sub_lang)
    mp.set_property("sub-auto", "fuzzy")  -- Auto-load external subs
    mp.set_property_bool("sub-visibility", true)  -- Show subs by default
    msg.info("Audio preference: " .. config.audio_lang)
    msg.info("Subtitle preference: " .. config.sub_lang)

    -- Window settings
    mp.set_property("window-maximized", "yes")  -- Start maximized
    mp.set_property("osc", "no")  -- Disable built-in OSC (thumbnail script provides custom one)

    setup_bindings()

    -- MPV event hooks for SyncPlay and playback tracking
    mp.observe_property("pause", "bool", on_pause_change)
    mp.observe_property("time-pos", "number", on_time_pos_change)  -- Track position for end-of-file reporting
    mp.register_event("file-loaded", on_file_loaded)
    mp.register_event("end-file", on_end_file)
    mp.register_event("seek", on_seek)
    mp.register_event("shutdown", on_shutdown)  -- Last chance to report position

    -- Try to load saved auth
    if load_token() then
        msg.info("Loaded existing auth token")
    else
        msg.info("No saved token, will authenticate on first use")
    end

    -- Check if launched via URL handler with an item ID
    local item_id = os.getenv("JELLYFIN_ITEM_ID")
    if item_id and item_id ~= "" then
        msg.info("Launched via URL handler for item: " .. item_id)
        state.current_item_id = item_id
    else
        -- Auto-resume most recent item, or open menu if none
        mp.add_timeout(0.5, function()
            if not ensure_auth() then
                open_menu()
                return
            end

            -- Check for resume items
            local response = api_get("/Users/" .. state.user_id .. "/Items/Resume?Limit=1&Recursive=true&MediaTypes=Video")
            if response and response.Items and #response.Items > 0 then
                local item = response.Items[1]
                local resume_ticks = item.UserData and item.UserData.PlaybackPositionTicks or 0
                local name = item.Name
                if item.SeriesName then
                    name = item.SeriesName .. " - " .. name
                end
                msg.info("Auto-resuming: " .. name)
                mp.osd_message("Resuming: " .. name, 2)
                play_item(item.Id, resume_ticks)
                -- Keep menu open so user can see what's playing
                open_menu()
            else
                msg.info("No resume items, opening menu")
                open_menu()
            end
        end)
    end
end

init()
