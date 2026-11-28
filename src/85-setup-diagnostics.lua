-- User-triggered setup actions and a local, continuously refreshed status page.
-- No server, network listener, desktop capture, or retained property pointers.
-- What the checklist checks. While the Scripts dialog is being edited, OBS
-- calls modified callbacks immediately but script_update only after a delay,
-- so the checklist reads pending values from the dialog's settings. Without
-- a ready preferences store the legacy sidecar overrides those values, so the
-- live settings are used instead.
function controls.setup_targets(settings)
    if not settings or (not user_store.ready and not user_store.disabled) then
        return {root = output_root, root_valid = true, capture = game_capture_source, audio = game_audio_source}
    end
    local root = clean_root_path(obs.obs_data_get_string(settings, "output_root"))
    return {root = root, root_valid = root ~= "" and is_absolute_windows_path(root),
        capture = trim(obs.obs_data_get_string(settings, "game_capture_source")),
        audio = trim(obs.obs_data_get_string(settings, "game_audio_source"))}
end
function controls.health(targets)
    targets = targets or controls.setup_targets()
    local result = {capture=false, audio=false, capture_exists=false, audio_exists=false,
        capture_in_scene=false, audio_in_scene=false, save_hotkey=false,
        destination=targets.root_valid ~= false and directory_exists(targets.root)}
    local scene_source = obs.obs_frontend_get_current_scene()
    local scene = scene_source and obs.obs_scene_from_source(scene_source) or nil
    for _, entry in ipairs({{"capture",targets.capture,"game_capture"}, {"audio",targets.audio,"wasapi_process_output_capture"}}) do
        local source = entry[2] ~= "" and obs.obs_get_source_by_name(entry[2]) or nil
        if source then
            result[entry[1] .. "_exists"] = not obs.obs_source_removed(source)
            result[entry[1]] = result[entry[1] .. "_exists"] and obs.obs_source_get_unversioned_id(source) == entry[3]
            result[entry[1] .. "_in_scene"] = scene ~= nil and obs.obs_scene_find_source_recursive(scene, entry[2]) ~= nil
            obs.obs_source_release(source)
        end
    end
    if scene_source then obs.obs_source_release(scene_source) end
    if controls.hotkeys.save then
        local keys = obs.obs_hotkey_save(controls.hotkeys.save.id)
        result.save_hotkey = keys ~= nil and obs.obs_data_array_count(keys) > 0
        if keys then obs.obs_data_array_release(keys) end
    end
    local profile = obs.obs_frontend_get_profile_config()
    local section = profile and (obs.config_get_string(profile,"Output","Mode") == "Advanced" and "AdvOut" or "SimpleOutput") or nil
    result.buffer_enabled = section ~= nil and obs.config_get_bool(profile, section, "RecRB")
    result.profile_seconds = section and obs.config_get_int(profile, section, "RecRBTime") or 0
    -- OBS creates the replay output only when outputs are reset (startup or
    -- Settings > Apply), so the profile flag alone does not mean it is usable.
    local output = obs.obs_frontend_get_replay_buffer_output()
    result.buffer_output = output ~= nil
    if output then obs.obs_output_release(output) end
    return result
end

-- Each required check has an id, a state, and the action that fixes it, so
-- the panel can show only the buttons that are useful right now.
function controls.setup_checks(health, targets)
    targets = targets or controls.setup_targets()
    health = health or controls.health(targets)
    local checks = {}
    local function add(id, state, text, action)
        checks[#checks + 1] = {id = id, state = state, ok = state == "ok", text = text, action = action}
    end
    for _, entry in ipairs({{"capture", targets.capture, "Game Capture"}, {"audio", targets.audio, "Application Audio Capture"}}) do
        local key, name, kind = entry[1], entry[2], entry[3]
        if name == "" then
            add(key, "empty", "Enter the name of your " .. kind .. " source under Basics.")
        elseif health[key] and health[key .. "_in_scene"] then
            add(key, "ok", kind .. ' source "' .. name .. '" is in the current scene')
        elseif health[key .. "_exists"] and not health[key] then
            add(key, "type", '"' .. name .. '" is not ' .. (kind:match("^[AEIOU]") and "an " or "a ") .. kind .. " source. Pick a different source under Basics.")
        elseif health[key] then
            add(key, "scene", kind .. ' source "' .. name .. '" is not in the current scene. Click "Add missing capture sources".', "create_sources")
        else
            add(key, "missing", "There is no " .. kind .. ' source named "' .. name .. '". Click "Add missing capture sources".', "create_sources")
        end
    end
    if targets.root_valid == false then
        add("folder", "invalid", "Choose a full clip folder path, starting with a drive letter, under Basics.")
    elseif not health.destination then
        add("folder", "missing", 'The clip folder does not exist yet. Click "Create the clip folder".', "prepare_folder")
    elseif controls.write_probe == false and controls.write_probe_root == targets.root then
        add("folder", "unwritable", "Cannot write to the clip folder. Check its permissions or choose another folder under Basics.")
    else
        add("folder", "ok", "Clip folder is ready")
    end
    if not health.buffer_enabled then
        add("buffer", "off", 'Replay buffer is off in this OBS profile. Click "Turn on the replay buffer".', "enable_buffer")
    elseif not health.buffer_output then
        add("buffer", "pending", "Replay buffer is turned on but OBS has not created it yet. Restart OBS. If it stays unavailable, "
            .. "your recording format (Lossless or Custom Output (FFmpeg)) does not support a replay buffer.")
    else
        add("buffer", "ok", "Replay buffer is enabled")
    end
    -- A preferences error stops automation (see poll_foreground_game).
    if user_store.error then add("settings", "error", "Automation is stopped: " .. user_store.error) end
    local complete = true
    for _, check in ipairs(checks) do complete = complete and check.ok end
    return checks, complete, health
end
-- The checklist text, a summary of every check's state (which also decides
-- the visible buttons), and the set of fix buttons to show.
function controls.setup_view(settings)
    local checks, complete, health = controls.setup_checks(nil, controls.setup_targets(settings))
    local states, needed = {}, {}
    for _, check in ipairs(checks) do
        states[#states + 1] = check.id .. "=" .. check.state
        if not check.ok and check.action then needed[check.action] = true end
    end
    local text = "✓ Setup complete. Automation is ready for your next game."
    if not complete then
        local lines = {"Finish these steps before automation can save clips:"}
        for _, check in ipairs(checks) do lines[#lines + 1] = (check.ok and "✓ " or "✗ ") .. check.text end
        if not health.save_hotkey then
            lines[#lines + 1] = 'Tip: assign a key to "Save replay with confirmation" in OBS Settings > Hotkeys.'
        end
        text = table.concat(lines, "\n")
    end
    return text, table.concat(states, ";"), needed
end
function controls.setup_text(settings)
    return (controls.setup_view(settings))
end
controls.setup_actions = {"prepare_folder", "create_sources", "enable_buffer"}
function controls.update_setup_visibility(props, needed)
    for _, name in ipairs(controls.setup_actions) do
        local property = obs.obs_properties_get(props, name)
        if property then obs.obs_property_set_visible(property, needed[name] == true) end
    end
end
-- Updates the checklist and returns true only when a check's state changed.
-- Rebuilding the dialog moves the text cursor, so typing a source name does
-- not redraw on every keystroke; the new text shows on the next refresh.
function controls.render_setup(props, settings)
    local setup = obs.obs_properties_get(props, "setup_status")
    if not setup then return false end
    local text, states, needed = controls.setup_view(settings)
    obs.obs_property_set_description(setup, text)
    if states == controls.rendered_setup_states then return false end
    controls.rendered_setup_states = states
    controls.update_setup_visibility(props, needed)
    return true
end
function controls.on_basics_changed(props, property, settings)
    return controls.render_setup(props, settings)
end
function controls.check_setup()
    local targets = controls.setup_targets(controls.settings)
    controls.write_probe, controls.write_probe_root = false, targets.root
    if targets.root_valid ~= false and directory_exists(targets.root) then
        local path = targets.root .. "\\.obs-replay-write-check-" .. tostring(math.floor(now_seconds()*1000))
        controls.write_probe = user_store.write_text(path, "OBS replay write check")
        if controls.write_probe then kernel32.DeleteFileW(utf8_to_wide(path)) end
    end
    local checks, complete = controls.setup_checks(nil, targets)
    local remaining = 0
    for _, check in ipairs(checks) do if not check.ok then remaining = remaining + 1 end end
    controls.notice = complete and "Setup check passed; a test file was written to the clip folder"
        or ("Setup needs attention: " .. remaining .. (remaining == 1 and " item" or " items") .. " in the checklist above")
end
function controls.prepare_folder()
    -- Act on the folder the checklist shows, which may not be applied yet.
    local root = controls.setup_targets(controls.settings).root
    if not is_absolute_windows_path(root) then controls.notice = "Choose a full clip folder path under Basics first"; return end
    if not user_store.mkdir(root) then controls.notice = "Could not create the clip folder: " .. root; return end
    controls.check_setup()
end
function controls.enable_replay_buffer()
    local profile = obs.obs_frontend_get_profile_config()
    if not profile then controls.notice = "Cannot access the current OBS profile"; return end
    local section = obs.config_get_string(profile, "Output", "Mode") == "Advanced" and "AdvOut" or "SimpleOutput"
    local previous = obs.config_get_bool(profile, section, "RecRB")
    obs.config_set_bool(profile, section, "RecRB", true)
    -- Write through a temporary file and keep a backup, so an interrupted
    -- write cannot truncate the user's profile.
    if obs.config_save_safe(profile, "tmp", "bak") ~= 0 then
        -- Keep the panel truthful: a failed save leaves the setting off and the
        -- button available.
        obs.config_set_bool(profile, section, "RecRB", previous)
        controls.notice = "Could not save the OBS profile. Turn on the replay buffer in Settings > Output instead."
        obs.script_log(obs.LOG_WARNING, controls.notice)
        return
    end
    -- This is a lasting user choice. Drop any temporary startup change to the
    -- same key so restoring startup settings cannot turn it back off.
    local kept = {}
    for _, change in ipairs(profile_changes) do
        if not (change.section == section and change.key == "RecRB") then kept[#kept + 1] = change end
    end
    profile_changes = kept
    controls.notice = "Replay buffer turned on in profile \"" .. tostring(obs.obs_frontend_get_current_profile())
        .. "\". Restart OBS to finish enabling it."
    obs.script_log(obs.LOG_INFO, controls.notice)
end
function controls.create_sources()
    if obs.obs_frontend_recording_active() or obs.obs_frontend_streaming_active() then
        controls.notice = "Finish recording or streaming before adding sources"; return
    end
    local targets = controls.setup_targets(controls.settings)
    if targets.capture == "" or targets.audio == "" then
        controls.notice = "Enter both capture source names under Basics first"; return
    end
    if targets.capture == targets.audio then
        controls.notice = "Use different names for the Game Capture and Application Audio Capture sources"; return
    end
    local wanted = {{targets.capture, "game_capture"}, {targets.audio, "wasapi_process_output_capture"}}
    local scene_source = obs.obs_frontend_get_current_scene()
    local scene = scene_source and obs.obs_scene_from_source(scene_source) or nil
    if not scene then
        if scene_source then obs.obs_source_release(scene_source) end
        controls.notice = "Select a scene in OBS first"; return
    end
    -- Validate both names before adding either source. Never replace a source
    -- belonging to the user or silently rename their scene content.
    for _, entry in ipairs(wanted) do
        local source = obs.obs_get_source_by_name(entry[1])
        if source then
            local valid = obs.obs_source_get_unversioned_id(source) == entry[2] and not obs.obs_source_removed(source)
            obs.obs_source_release(source)
            if not valid then obs.obs_source_release(scene_source); controls.notice = '"' .. entry[1] .. '" is already used by a different kind of source; pick another name under Basics'; return end
        end
    end
    local complete = true
    for _, entry in ipairs(wanted) do
        local source = obs.obs_get_source_by_name(entry[1])
        if not source then
            local settings = obs.obs_data_create()
            obs.obs_data_set_string(settings, "window", "")
            obs.obs_data_set_string(settings, "capture_mode", "window")
            obs.obs_data_set_bool(settings, "anti_cheat_hook", false)
            source = obs.obs_source_create(entry[2], entry[1], settings, nil)
            obs.obs_data_release(settings)
        end
        if source then
            if not obs.obs_scene_find_source_recursive(scene, entry[1]) then
                if not obs.obs_scene_add(scene, source) then complete = false end
            end
            obs.obs_source_release(source)
        else complete = false end
    end
    obs.obs_source_release(scene_source)
    obs.obs_frontend_save()
    controls.notice = complete and "Capture sources are ready in the current scene" or "A source could not be created; check the OBS log"
end
function controls.html_escape(text)
    return tostring(text):gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;"):gsub('"',"&quot;")
end
function controls.live_status_tick()
    if user_store.disabled or not user_store.ready or not user_store.directory then return end
    local text = controls.status_text() .. "\n\n" .. controls.setup_text()
    local timestamp = os.time()
    if text == controls.last_status_text and controls.last_status_time and timestamp - controls.last_status_time < 5 then return end
    local html = '<!doctype html><html lang="en"><meta charset="utf-8"><meta http-equiv="refresh" content="1">'
        .. '<meta name="viewport" content="width=device-width,initial-scale=1"><title>Replay automation status</title>'
        .. '<style>body{margin:0;padding:24px;background:#151a22;color:#e6edf3;font:16px/1.6 system-ui}'
        .. 'h1{font-size:22px;margin:0 0 16px}pre{white-space:pre-wrap;overflow-wrap:anywhere;font:inherit}'
        .. 'small{color:#aab7c4}</style><h1>Replay automation</h1><pre>' .. controls.html_escape(text)
        .. '</pre><small id="heartbeat">Live while OBS is running. Use OBS Tools &gt; Scripts for controls.</small>'
        .. '<script>if(Date.now()/1000-' .. timestamp .. '>15){document.getElementById("heartbeat").textContent="Status is stale. OBS may have stopped.";document.querySelector("pre").style.opacity=".5"}</script></html>'
    if user_store.write_text(user_store.directory .. "\\status.html", html) then controls.last_status_text, controls.last_status_time = text, timestamp end
end
function controls.open_status()
    controls.last_status_text = nil; controls.live_status_tick()
    if not user_store.directory then controls.notice = "Settings folder is unavailable"; return end
    local path = user_store.directory .. "\\status.html"
    if not user_store.exists(path) then controls.notice = "Could not write the live status page"; return end
    controls.shell.ShellExecuteW(nil, utf8_to_wide("open"), utf8_to_wide(path), nil, nil, 1)
end
function controls.export_diagnostics()
    if not user_store.directory then controls.notice = "Settings folder is unavailable"; return end
    local health = controls.health()
    local report = obs.obs_data_create()
    obs.obs_data_set_int(report, "schemaVersion", 1)
    obs.obs_data_set_string(report, "scriptVersion", "@PACKAGE_VERSION@")
    obs.obs_data_set_string(report, "obsVersion", obs.obs_get_version_string())
    obs.obs_data_set_string(report, "platform", "windows-x64")
    obs.obs_data_set_bool(report, "settingsLoaded", user_store.ready)
    obs.obs_data_set_bool(report, "settingsError", user_store.error ~= nil)
    obs.obs_data_set_bool(report, "paused", controls.paused)
    obs.obs_data_set_bool(report, "bufferActive", obs.obs_frontend_replay_buffer_active())
    obs.obs_data_set_bool(report, "bufferOwned", replay_state.owned)
    obs.obs_data_set_bool(report, "waitingForStart", replay_state.starting)
    obs.obs_data_set_bool(report, "gameDetected", controls.last_detected ~= nil)
    obs.obs_data_set_bool(report, "clipConfirmed", controls.last_saved ~= "")
    obs.obs_data_set_bool(report, "lowSpaceWarning", controls.storage_warning ~= nil)
    obs.obs_data_set_bool(report, "fallbackActive", controls.fallback_warning ~= nil)
    local _, complete = controls.setup_checks(health)
    obs.obs_data_set_bool(report, "setupComplete", complete)
    obs.obs_data_set_bool(report, "updateChecks", updates.enabled())
    obs.obs_data_set_bool(report, "updateAvailable", updates.available())
    for key,value in pairs(health) do
        if type(value) == "boolean" then obs.obs_data_set_bool(report, key, value)
        else obs.obs_data_set_int(report, key, value) end
    end
    -- Deliberate allowlist: no paths, process/window/source names, raw log
    -- messages, OBS credentials, game rules, or scene/profile contents.
    local path = user_store.directory .. "\\diagnostics.json"
    local ok = obs.obs_data_save_json_safe(report, path, "tmp", "bak")
    obs.obs_data_release(report)
    controls.notice = ok and ("Diagnostic report saved: " .. path .. " (no personal paths or game names inside)") or "Could not save diagnostic report"
end
function controls.add_setup_properties(props)
    obs.obs_properties_add_text(props, "setup_status", controls.setup_text(controls.settings), obs.OBS_TEXT_INFO)
    for _, action in ipairs({
        {"create_sources","Add missing capture sources to the current scene",controls.create_sources},
        {"prepare_folder","Create the clip folder",controls.prepare_folder},
        {"enable_buffer","Turn on the replay buffer in this OBS profile",controls.enable_replay_buffer},
        {"check_setup","Check setup again (includes a folder write test)",controls.check_setup},
    }) do
        local fn = action[3]
        obs.obs_properties_add_button(props, action[1], action[2], function(p) fn(); return controls.refresh(p) end)
    end
    controls.rendered_setup_states = nil
    controls.render_setup(props, controls.settings)
end
function controls.add_maintenance_properties(props)
    obs.obs_properties_add_text(props, "settings_location", "Preferences file: " .. (user_store.path or "initializing"), obs.OBS_TEXT_INFO)
    obs.obs_properties_add_path(props, "settings_transfer_path", "Import/export file", obs.OBS_PATH_FILE_SAVE, "JSON (*.json)", nil)
    obs.obs_properties_add_button(props, "export_settings", "Export settings", function(p) user_store.transfer(false); return controls.refresh(p) end)
    obs.obs_properties_add_button(props, "import_settings", "Import settings (backs up current file)", function(p) user_store.transfer(true); return controls.refresh(p) end)
    for _, action in ipairs({
        {"live_status","Open live status page",controls.open_status},
        {"diagnostics","Export diagnostic report (no personal paths or game names)",controls.export_diagnostics},
    }) do
        local fn = action[3]
        obs.obs_properties_add_button(props, action[1], action[2], function(p) fn(); return controls.refresh(p) end)
    end
    describe(obs.obs_properties_add_bool(props, "update_checks", "Check for updates once a day"),
        "Asks GitHub (api.github.com) for the newest release, using Windows' curl.exe. Nothing about your settings, folders, or games is sent.")
    obs.obs_properties_add_button(props, "check_updates_now", "Check for updates now", function(p) updates.check_now(); return controls.refresh(p) end)
end
