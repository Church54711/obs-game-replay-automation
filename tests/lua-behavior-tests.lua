-- This file is appended to the production chunk to exercise its local functions
-- without adding test-only exports or hooks to the recipient script.
kernel32 = {
    GetTickCount64 = function() return fixture.now * 1000 end,
    OpenProcess = function(_, _, pid) if fixture.alive[pid] then return { pid = pid } end end,
    GetExitCodeProcess = function(handle, code) code[0] = fixture.alive[handle.pid] and 259 or (fixture.exit_codes[handle.pid] or 0); return 1 end,
    CloseHandle = function() fixture.closed = fixture.closed + 1; return 1 end,
    TerminateProcess = function(handle) fixture.alive[handle.pid] = false; fixture.terminated = fixture.terminated + 1; return 1 end,
    WaitForSingleObject = function() return 0 end,
}
-- Update checks: no process or network. The fake curl is pid 50.
updates.locations = function() return { system = [[C:\Windows\System32]], temp = [[C:\Temp\]], pid = 7 } end
updates.spawn = function(application, command, directory)
    if fixture.spawn_fails then return nil end
    table.insert(fixture.spawned, { application = application, command = command, directory = directory })
    fixture.alive[50] = true
    return { pid = 50 }
end
updates.read_output = function(path) fixture.read_path = path; return fixture.update_response end
updates.remove_output = function(path) table.insert(fixture.removed, path) end
updates.has_launcher = function() return fixture.launcher end
updates.open_url = function(url) fixture.opened = url; return true end
updates.start_updater = function(path) fixture.updater = path; return true end
directory_exists = function(path) return path == [[C:\Replays]] or path == [[D:\Replays]] end
get_foreground_game_window = function() return fixture.foreground end
read_file = function() return fixture.raw end
controls.free_bytes = function() return 100 * 1073741824 end
-- Environment expansion is covered by the real Win32 conversion code during
-- normal load; test inputs below use explicit absolute paths.
expand_environment_strings = function(value) return value end

function fixture.reset()
    user_store.disabled = true; user_store.ready = false; user_store.error = nil
    controls.paused = false; controls.ignored = {}; controls.overrides = {}; controls.disk_cache = {}
    controls.last_saved = ""; controls.save_requested_at = nil; controls.notice = ""; controls.fallback_root = ""
    controls.active_info = nil; controls.last_detected = nil; controls.storage_warning = nil
    -- Like OBS, the dialog settings start with the script defaults.
    controls.settings = { output_root = [[C:\Replays]], game_capture_source = "Game Capture", game_audio_source = "Game Audio",
        update_checks = true }
    updates.latest, updates.checked_at, updates.next_at, updates.process = nil, nil, nil, nil
    updates.failed, updates.logged, updates.start_error, updates.installed = false, nil, nil, "0.9.0"
    fixture.spawned, fixture.removed, fixture.exit_codes, fixture.terminated = {}, {}, {}, 0
    fixture.update_response, fixture.launcher, fixture.spawn_fails = nil, true, false
    fixture.opened, fixture.read_path, fixture.updater = nil, nil, nil
    controls.low_space_gib = 5; controls.sound = false; controls.last_storage_warning = nil
    controls.editor_loaded_key = nil; controls.write_probe = nil; controls.write_probe_root = nil
    controls.message = "Waiting for a game"; fixture.scene = nil
    fixture.config_save_result = nil; controls.rendered_setup_states = nil; controls.never_capture_shown = nil
    controls.free_bytes = function() return 100 * 1073741824 end
    fixture.saves = 0; fixture.saved_path = ""
    if fixture.closed then prune_game_identities(true) end
    clear_active_game_state(); clear_replay_routing_state()
    fixture.now = 100; fixture.closed = 0; fixture.alive = { [1] = true, [2] = true }
    fixture.active = false; fixture.starts = 0; fixture.stops = 0; fixture.updates = 0
    fixture.defer_start = false; fixture.defer_stop = false; fixture.logs = {}
    fixture.profile_name = "Original"
    fixture.profile = { ["Output.Mode"] = "Simple", ["SimpleOutput.FilePath"] = [[C:\Recordings]],
        ["SimpleOutput.RecRBTime"] = 30, ["SimpleOutput.RecRB"] = false, ["AdvOut.RecRBTime"] = 45 }
    fixture.sources = {
        ["Game Capture"] = { id = "game_capture", settings = { window = "", anti_cheat_hook = false } },
        ["Game Audio"] = { id = "wasapi_process_output_capture", settings = { window = "" } },
    }
    fixture.output = { directory = [[C:\Recordings]], format = "%CCYY-%MM/%DD %hh-%mm-%ss" }
    fixture.info = { pid = 1, exe = "game.exe", title = "Game Alpha", class_name = "Fixture", hwnd = 10, is_fullscreen = true, is_excluded = false }
    fixture.foreground = fixture.info
    fixture.callback = on_frontend_event
    fixture.raw = "root_folder=C:\\Replays\ndefault_replay_seconds=120\n"
    output_root = [[C:\Replays]]; replay_seconds = 120
    game_capture_source = "Game Capture"; game_audio_source = "Game Audio"
    game_rules = {}; game_overrides = {}; excluded_exes = {}
    configuration_revision = 0; process_identities = {}; identity_last_pruned_at = 0
    profile_default_replay_seconds = nil; profile_changes = {}
    replay_state = { owned = false, starting = false, stopping = false, expected_stop = false,
        paused_process = nil, ready = false, profile_changing = false }
    config_last_raw = nil; config_last_checked_at = 0; config_pending_raw = nil; config_last_error = nil
    base_settings = nil; stable_poll_count = 1; fullscreen_only = true
    start_replay_buffer = true; restart_replay_buffer_on_game_change = true
    stop_replay_buffer_when_game_exits = true; game_exit_stop_delay_seconds = 0
    missing_source_warnings = {}
end
function fixture.select(info)
    info = info or fixture.info
    local name, override, key = resolve_game_identity(info)
    configure_for_game(info, name, override, key, build_window_identity_key(info))
end
function fixture.test(name, run)
    fixture.reset()
    local ok, err = pcall(run)
    if not ok then error(name .. ": " .. tostring(err)) end
    table.insert(fixture.results, "PASS " .. name)
end

fixture.test("missing and wrong-type sources do not start; late sources recover", function()
    local sources = fixture.sources; fixture.sources = {}
    fixture.select(); assert(fixture.starts == 0)
    fixture.sources = sources; fixture.sources["Game Audio"].id = "wrong"
    fixture.select(); assert(fixture.starts == 0)
    fixture.sources["Game Audio"].id = "wasapi_process_output_capture"
    fixture.select(); assert(fixture.starts == 1 and replay_state.owned)
end)
fixture.test("manual stop stays stopped; manual restart is user owned", function()
    fixture.select()
    obs.obs_frontend_replay_buffer_stop()
    fixture.select(); fixture.select()
    assert(fixture.starts == 1 and not fixture.active)
    obs.obs_frontend_replay_buffer_start()
    assert(not replay_state.owned)
    fixture.alive[1] = false; maybe_stop_replay_buffer_after_game_exit(fixture.now)
    assert(fixture.active)
end)
fixture.test("already-running user buffer is not restarted or stopped on exit", function()
    fixture.active = true
    fixture.select()
    assert(fixture.stops == 0 and fixture.starts == 0)
    fixture.alive[1] = false; maybe_stop_replay_buffer_after_game_exit(fixture.now)
    assert(fixture.active and fixture.stops == 0)
end)
fixture.test("active exclusion applies while the game is in the background", function()
	assert(load_text_config(true))
    fixture.select()
    fixture.raw = "root_folder=C:\\Replays\n[game_overrides]\ngame.exe=enabled=false\n"
    fixture.foreground = nil; fixture.now = fixture.now + 10
    poll_foreground_game()
    assert(fixture.active)
    fixture.now = fixture.now + 6; poll_foreground_game()
    assert(not fixture.active and active_game_pid == nil)
    assert(fixture.sources["Game Capture"].settings.window == "")
end)
fixture.test("recreated sources are retargeted without repeated updates", function()
    fixture.select(); local before = fixture.updates
    fixture.select(); assert(fixture.updates == before)
    fixture.sources["Game Capture"].settings = { window = "", anti_cheat_hook = false }
    fixture.sources["Game Audio"].settings = { window = "" }
    fixture.select(); assert(fixture.updates == before + 2)
    assert(fixture.sources["Game Capture"].settings.window ~= "")
end)
fixture.test("profile changes refresh defaults and preserve recording paths", function()
    fixture.select()
    on_frontend_event(obs.OBS_FRONTEND_EVENT_PROFILE_CHANGING)
    fixture.profile_name = "Advanced"
    fixture.profile = { ["Output.Mode"] = "Advanced", ["SimpleOutput.RecRBTime"] = 30,
        ["AdvOut.RecRBTime"] = 90, ["SimpleOutput.FilePath"] = [[D:\Recordings]] }
    on_frontend_event(obs.OBS_FRONTEND_EVENT_PROFILE_CHANGED)
    replay_seconds = nil; fixture.select()
    assert(active_replay_seconds == 90)
    assert(fixture.profile["SimpleOutput.FilePath"] == [[D:\Recordings]])
    assert(fixture.profile["AdvOut.RecRBTime"] == 90)
end)
fixture.test("A to B to A retains the original game folder", function()
    fixture.select()
    fixture.select({ pid = 2, exe = "other.exe", title = "Other", class_name = "Other", hwnd = 20 })
    fixture.info.title = "Changed title"
    fixture.select()
    assert(active_game_name == "Game Alpha")
    fixture.alive[1] = false; fixture.now = fixture.now + 20; prune_game_identities(false)
    assert(process_identities["1|game.exe"] == nil)
    fixture.alive[1] = true
    assert(resolve_game_identity(fixture.info) == "Changed title")
end)
fixture.test("profile changes are temporary and do not overwrite user edits", function()
    fixture.defer_start = true; fixture.select()
    assert(fixture.profile["SimpleOutput.FilePath"] == [[C:\Replays]])
    fixture.profile["SimpleOutput.FilePath"] = [[D:\User Edit]]
    fixture.active = true; on_frontend_event(obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STARTED)
    assert(fixture.profile["SimpleOutput.FilePath"] == [[D:\User Edit]])
    assert(fixture.profile["SimpleOutput.RecRB"] == false)
    assert(fixture.profile["SimpleOutput.RecRBTime"] == 30)
    assert(fixture.profile["AdvOut.RecFilePath"] == nil)
end)
fixture.test("restart waits for asynchronous stop completion", function()
    fixture.select(); fixture.defer_stop = true
    fixture.select({ pid = 2, exe = "other.exe", title = "Other", class_name = "Other", hwnd = 20 })
    fixture.now = fixture.now + 3; maybe_start_pending_replay_buffer()
    assert(fixture.starts == 1)
    fixture.active = false; on_frontend_event(obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STOPPED)
    maybe_start_pending_replay_buffer()
    assert(fixture.starts == 2 and replay_state.owned)
end)
fixture.test("failed start times out without repeated dialogs or changed profile", function()
    fixture.defer_start = true; fixture.select()
    fixture.now = fixture.now + 16; maybe_start_pending_replay_buffer(); fixture.select()
    assert(fixture.starts == 1 and replay_state.paused_process ~= nil)
    assert(fixture.profile["SimpleOutput.FilePath"] == [[C:\Recordings]])
end)
fixture.test("invalid and unreadable config retains the last valid settings", function()
    assert(load_text_config(true))
    fixture.raw = "root_folder=C:\\Replays\ndefault_replay_seconds=oops\n"
    fixture.now = fixture.now + 6; assert(not load_text_config())
    assert(replay_seconds == 120)
    fixture.raw = nil; fixture.now = fixture.now + 6; assert(not load_text_config())
    assert(replay_seconds == 120)
    fixture.raw = ""; fixture.now = fixture.now + 6; assert(not load_text_config())
    assert(replay_seconds == 120)
end)
fixture.test("valid config edits require two stable reads", function()
    assert(load_text_config(true))
    fixture.raw = "root_folder=D:\\Replays\ndefault_replay_seconds=240\n"
    fixture.now = fixture.now + 6; assert(not load_text_config())
    assert(replay_seconds == 120)
    fixture.now = fixture.now + 6; assert(load_text_config())
    assert(replay_seconds == 240 and output_root == [[D:\Replays]])
end)
fixture.test("config rejects typos, invalid paths, duplicate and unbounded values", function()
    for _, text in ipairs({
        "root_folder=C:relative", "fullscreen_only=maybe", "default_replay_seconds=1e309",
        "default_replay_seconds=-1", "[unexpected]\nroot_folder=C:\\Replays",
        "root_folder=C:\\Replays\noutput_root=D:\\Replays", "[game_overrides]\ngame.exe=replay_seconds=oops",
        "[game_overrides]\ngame.exe=unknwon=true"
    }) do assert(not validate_text_config(text), text) end
end)
fixture.test("lazy replay routing preserves date format without repeated prefixes", function()
    fixture.select(); fixture.select()
    assert(fixture.output.format == "Game Alpha/%CCYY-%MM/%DD %hh-%mm-%ss")
    assert(fixture.output.directory == [[C:\Replays]])
    assert(fixture.profile["SimpleOutput.FilePath"] == [[C:\Recordings]])
end)
fixture.test("disabled OBS replay output waits without changing the profile", function()
    fixture.output = nil
    fixture.select(); fixture.select()
    assert(fixture.starts == 0 and fixture.profile["SimpleOutput.FilePath"] == [[C:\Recordings]])
    fixture.output = { directory = [[C:\Recordings]], format = "%CCYY" }
    fixture.select(); assert(fixture.starts == 1)
end)
fixture.test("excluded game cancels a start already in flight", function()
    fixture.defer_start = true; fixture.select()
    deactivate_active_game()
    assert(replay_state.starting and pending_replay_start_until > fixture.now)
    fixture.active = true; on_frontend_event(obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STARTED)
    assert(not fixture.active and fixture.stops == 1)
    assert(fixture.profile["SimpleOutput.FilePath"] == [[C:\Recordings]])
end)
fixture.test("unavailable destination stops an owned buffer and later recovers", function()
    fixture.select(); output_root = [[E:\Missing]]; fixture.select()
    assert(not fixture.active and active_game_pid == nil)
    output_root = [[C:\Replays]]; fixture.select()
    assert(fixture.active and fixture.starts == 2)
end)
fixture.test("pause and resume stop only an owned buffer", function()
    fixture.select(); controls.pause(); poll_foreground_game()
    assert(not fixture.active and controls.paused and fixture.starts == 1)
    controls.resume(); poll_foreground_game()
    assert(fixture.active and fixture.starts == 2)
    fixture.reset(); fixture.active = true; fixture.select(); controls.pause()
    assert(fixture.active and fixture.stops == 0)
    assert(fixture.output.format == "%CCYY-%MM/%DD %hh-%mm-%ss")
end)
fixture.test("session ignore persists through polls and resume clears it", function()
    fixture.select(); controls.ignore(); poll_foreground_game(); poll_foreground_game()
    assert(not fixture.active and controls.ignored["1|game.exe"])
    controls.resume(); poll_foreground_game(); assert(fixture.active)
end)
fixture.test("background source loss stops buffer and source replacement recovers", function()
    fixture.select(); local audio = fixture.sources["Game Audio"]
    fixture.foreground = nil; fixture.sources["Game Audio"] = nil
    poll_foreground_game(); assert(not fixture.active)
    fixture.sources["Game Audio"] = audio; poll_foreground_game(); assert(fixture.active)
end)
fixture.test("removed sources retained by OBS are not treated as ready", function()
    fixture.select(); fixture.sources["Game Audio"].removed = true
    fixture.select(); assert(not fixture.active and controls.source_warning:find("Game Audio"))
    fixture.sources["Game Audio"].removed = false
    fixture.select(); assert(fixture.active)
end)
fixture.test("fallback requires explicit configuration and returns to primary", function()
    output_root = [[E:\Missing]]; fixture.select(); assert(not fixture.active)
    controls.fallback_root = [[D:\Replays]]; fixture.select()
    assert(fixture.active and active_output_root == [[D:\Replays]])
    output_root = [[C:\Replays]]; fixture.select(); fixture.now = fixture.now + 3; fixture.select()
    assert(active_output_root == [[C:\Replays]])
end)
fixture.test("low-space warning is cached and clears after recovery", function()
    controls.free_bytes = function() return 1073741824 end
    controls.check_storage([[C:\Replays]])
    assert(controls.storage_warning:find("Low space"))
    local logs = #fixture.logs; controls.check_storage([[C:\Replays]]); assert(#fixture.logs == logs)
    controls.free_bytes = function() return 100 * 1073741824 end
    fixture.now = fixture.now + 16; controls.check_storage([[C:\Replays]])
    assert(controls.storage_warning == nil)
end)
fixture.test("save confirmation uses actual output path; unconfirmed save warns", function()
    controls.save_replay(); assert(fixture.saves == 0)
    fixture.select(); controls.save_replay(); controls.save_replay(); assert(fixture.saves == 1)
    fixture.saved_path = [[C:\Replays\Game Alpha\clip.mkv]]
    on_frontend_event(obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_SAVED)
    assert(controls.last_saved == fixture.saved_path and controls.save_requested_at == nil)
    controls.save_replay(); fixture.now = fixture.now + 31; controls.check_save_timeout()
    assert(controls.notice:find("not confirmed") and controls.save_requested_at == nil)
end)
fixture.test("editor persists overrides without rewriting sidecar and can remove them", function()
    fixture.select(); controls.use_current()
    local settings, raw = controls.settings, fixture.raw
    settings.editor_folder = "Edited Game"; settings.editor_seconds = 77
    settings.editor_fullscreen = false; settings.editor_enabled = true
    controls.apply_editor(false)
    assert(settings.ui_game_overrides:find("replay_seconds=77", 1, true))
    assert(fixture.raw == raw)
    local name, rule = resolve_game_identity(fixture.info)
    assert(name == "Edited Game" and rule.replay_seconds == 77 and rule.fullscreen_only == false)
    controls.apply_editor(true)
    assert(resolve_game_identity(fixture.info) == "Game Alpha")
end)
fixture.test("editor validates input and merges sidecar-only options", function()
    fixture.select(); controls.use_current()
    local s = controls.settings
    s.editor_exe = "bad\n.exe"; controls.apply_editor(false)
    assert(s.ui_game_overrides == nil)
    s.editor_exe = "game.exe"; s.editor_seconds = 120; s.editor_folder = "Good"
    game_overrides = parse_game_overrides("game.exe=anti_cheat_hook=true;root_folder=D:\\Replays")
    controls.apply_editor(false)
    local rule = find_game_override(fixture.info)
    assert(rule.anti_cheat_hook == true and rule.root_folder == [[D:\Replays]])
    s.editor_enabled = false; controls.apply_editor(false); poll_foreground_game()
    assert(not fixture.active)
end)
fixture.test("Use current game preserves false fullscreen defaults", function()
    fullscreen_only = false; fixture.select(); controls.use_current()
    assert(controls.settings.editor_fullscreen == false)
end)
fixture.test("status displays state, destination, and confirmed clip", function()
    fixture.select(); controls.last_saved = [[C:\Replays\last.mkv]]
    local props = { automation_status = {} }; controls.refresh(props)
    assert(props.automation_status.text:find("Game Alpha", 1, true))
    assert(props.automation_status.text:find(controls.last_saved, 1, true))
    controls.pause(); controls.refresh(props)
    assert(props.automation_status.text:find("paused"))
end)
local function top_level_names(props)
    local names = {}
    for _, property in ipairs(props._order) do names[#names + 1] = property.name end
    return table.concat(names, ",")
end
fixture.test("panel groups every stored preference and hides advanced settings by default", function()
    controls.settings.show_advanced = false
    local props = script_properties()
    assert(top_level_names(props) == "group_update,group_setup,group_status,group_basics,group_games,show_advanced,group_advanced,group_maintenance",
        "Unexpected layout: " .. top_level_names(props))
    assert(not props.group_update.visible, "Update group shown with no update")
    for key in pairs(user_store.fields) do
        -- Editor rules are edited through the editor fields, not as raw text.
        if key ~= "ui_game_overrides" then assert(obs.obs_properties_get(props, key), "Preference has no control: " .. key) end
    end
    for _, key in ipairs({"output_root", "game_capture_source", "game_audio_source", "default_replay_seconds"}) do
        assert(props.group_basics.content[key], "Basic setting is not under Basics: " .. key)
    end
    assert(not props.group_advanced.visible and props.group_advanced.content.match_priority)
    controls.settings.show_advanced = true
    assert(props.show_advanced.modified(props, props.show_advanced, controls.settings))
    assert(props.group_advanced.visible)
    local priority = obs.obs_properties_get(props, "match_priority")
    assert(priority.kind == "list" and #priority.items == 3 and priority.items[1].value == 2, "Match priority is not a labelled list")
    -- Pause and Resume replace each other.
    assert(obs.obs_properties_get(props, "pause").visible and not obs.obs_properties_get(props, "resume").visible)
    controls.pause(); controls.refresh(props)
    assert(not obs.obs_properties_get(props, "pause").visible and obs.obs_properties_get(props, "resume").visible)
end)
fixture.test("setup checklist names each fix and collapses when complete", function()
    fixture.sources = {}
    local props = script_properties()
    local text = obs.obs_properties_get(props, "setup_status").text
    assert(text:find('no Game Capture source named "Game Capture"', 1, true), text)
    assert(text:find("Replay buffer is off", 1, true), text)
    assert(obs.obs_properties_get(props, "create_sources").visible and obs.obs_properties_get(props, "enable_buffer").visible)
    assert(not obs.obs_properties_get(props, "prepare_folder").visible, "Existing folder offered a create button")

    fixture.reset()
    fixture.sources["Game Capture"].id = "image_source"
    assert(controls.setup_text():find('"Game Capture" is not a Game Capture source', 1, true))

    fixture.reset()
    fixture.scene = { items = { ["Game Capture"] = true, ["Game Audio"] = true } }
    controls.enable_replay_buffer()
    assert(fixture.profile["SimpleOutput.RecRB"] == true and controls.notice:find("Restart OBS", 1, true))
    fixture.output = nil
    assert(controls.setup_text():find("has not created it yet", 1, true))
    fixture.output = { directory = [[C:\Recordings]], format = "%CCYY" }
    props = script_properties()
    assert(obs.obs_properties_get(props, "setup_status").text:find("Setup complete", 1, true))
    for _, name in ipairs({"create_sources", "prepare_folder", "enable_buffer"}) do
        assert(not obs.obs_properties_get(props, name).visible, "Fix button shown after setup: " .. name)
    end
    assert(obs.obs_properties_get(props, "check_setup").visible)
    output_root = [[E:\Missing]]
    assert(controls.setup_text():find("Create the clip folder", 1, true))
end)
fixture.test("turning on the replay buffer survives restoring startup settings", function()
    fixture.profile["SimpleOutput.RecRB"] = false
    profile_changes = { { profile = "Original", section = "SimpleOutput", key = "RecRB", kind = "bool",
        original = false, applied = true, had_user_value = true } }
    controls.enable_replay_buffer()
    restore_profile_settings()
    assert(fixture.profile["SimpleOutput.RecRB"] == true)
end)
fixture.test("never capture writes a rule that outranks the default and can be undone", function()
    fixture.select(); assert(fixture.active and replay_state.owned)
    local props = script_properties()
    controls.never_capture(); controls.refresh(props)
    assert(not fixture.active, "Never capture left the owned buffer running")
    assert(controls.settings.ui_game_overrides == "game.exe=enabled=false", controls.settings.ui_game_overrides)
    poll_foreground_game(); assert(not fixture.active)
    local saved = obs.obs_properties_get(props, "editor_saved")
    assert(#saved.items == 2 and saved.items[2].label:find("never captured", 1, true))
    -- Selecting the saved rule loads it into the editor; re-firing does not reload.
    controls.settings.editor_saved = "game.exe"
    assert(saved.modified(props, saved, controls.settings))
    assert(controls.settings.editor_exe == "game.exe" and controls.settings.editor_enabled == false)
    controls.settings.editor_enabled = true
    assert(not saved.modified(props, saved, controls.settings))
    assert(controls.settings.editor_enabled == true, "Refreshing the dialog discarded an unapplied edit")
    controls.apply_editor(false)
    poll_foreground_game(); assert(fixture.active, "Re-allowed game did not start")
end)
fixture.test("editor rules may leave the folder and replay length automatic", function()
    fixture.select(); controls.use_current()
    local s = controls.settings
    assert(s.editor_seconds == 0, "Use current game pinned the default replay length")
    s.editor_folder = ""; s.editor_fullscreen = false
    controls.apply_editor(false)
    assert(s.ui_game_overrides == "game.exe=fullscreen_only=false;enabled=true", s.ui_game_overrides)
    assert(s.editor_saved == "game.exe")
    local name, rule = resolve_game_identity(fixture.info)
    assert(name == "Game Alpha" and rule.replay_seconds == nil and rule.fullscreen_only == false)
    controls.apply_editor(true)
    assert(s.ui_game_overrides == "" and s.editor_saved == "")
end)

fixture.test("match priority labels use OBS window_priority values", function()
    local props = script_properties()
    local values = {}
    for _, item in ipairs(obs.obs_properties_get(props, "match_priority").items) do values[item.label] = item.value end
    assert(values["Window title must match"] == 1, "Title-only must be WINDOW_PRIORITY_TITLE (1)")
    assert(values["Match title, otherwise find window of same type"] == 0, "Same type must be WINDOW_PRIORITY_CLASS (0)")
    assert(values["Match title, otherwise find window of same executable"] == 2)
end)
fixture.test("New rule clears the editor and reopening keeps unapplied edits", function()
    fixture.select(); controls.use_current()
    local s = controls.settings
    s.editor_folder = "Alpha Clips"; controls.apply_editor(false)
    local props = script_properties()
    local saved = obs.obs_properties_get(props, "editor_saved")
    s.editor_saved = ""
    assert(saved.modified(props, saved, s))
    assert(s.editor_exe == "" and s.editor_folder == "" and s.editor_enabled == true, "New rule kept the previous rule's fields")
    -- script_load seeds the guard from the stored selection, so reopening the
    -- dialog after a restart does not reload the rule over unapplied edits.
    s.editor_saved = "game.exe"; s.editor_folder = "Unapplied"
    controls.editor_loaded_key = obs.obs_data_get_string(s, "editor_saved")
    assert(not saved.modified(props, saved, s) and s.editor_folder == "Unapplied")
end)
fixture.test("Use current game leaves the folder automatic and says where clips go", function()
    fixture.select(); controls.use_current()
    assert(controls.settings.editor_folder == "", "Use current game pinned the automatic folder")
    assert(controls.notice:find('"Game Alpha"', 1, true), controls.notice)
end)
fixture.test("never capture also turns off title rules and names its target", function()
    fixture.select()
    local s = controls.settings
    s.editor_exe = "game.exe"; s.editor_title = "game alpha"; s.editor_folder = ""; s.editor_seconds = 0
    s.editor_fullscreen = true; s.editor_enabled = true
    controls.apply_editor(false)
    local props = script_properties()
    assert(obs.obs_properties_get(props, "never_capture").text == "Never capture game.exe")
    controls.never_capture()
    assert(controls.notice:find('turned off its title rules "game alpha"', 1, true), controls.notice)
    poll_foreground_game(); fixture.now = fixture.now + 3; poll_foreground_game()
    assert(not fixture.active, "A title-specific allow rule resumed capture")
    assert(find_game_override(fixture.info).enabled == false)
end)
fixture.test("never capture scopes Java apps to the window title", function()
    local java = { pid = 2, exe = "javaw.exe", title = "Some Tool | Settings", class_name = "Fixture", hwnd = 20, is_fullscreen = true, is_excluded = false }
    controls.last_detected = java
    assert(controls.never_capture_label() == 'Never capture javaw.exe titled "some tool | settings"', controls.never_capture_label())
    controls.never_capture()
    assert((controls.settings.ui_game_overrides or "") == "", "A title a rule cannot store was saved as a broader match")
    assert(controls.notice:find("cannot store", 1, true), controls.notice)
    java.title = "Some Tool"; controls.never_capture()
    assert(controls.settings.ui_game_overrides == "javaw.exe|some tool=enabled=false", controls.settings.ui_game_overrides)
    local other = { pid = 2, exe = "javaw.exe", title = "Minecraft 1.21", hwnd = 21 }
    assert(find_game_override(other) == nil, "Excluding one Java app excluded every Java game")
end)
fixture.test("a refused settings save leaves editor rules unchanged", function()
    fixture.select(); controls.use_current()
    local s = controls.settings
    s.editor_folder = "Kept"; controls.apply_editor(false)
    local before, rules = s.ui_game_overrides, #controls.overrides
    local save, disabled = user_store.save, user_store.disabled
    user_store.disabled = false
    user_store.save = function() controls.notice = "Settings not saved: Invalid per-game rules"; return false end
    local ok, err = pcall(function()
        s.editor_folder = "Changed"; controls.apply_editor(false)
        assert(s.ui_game_overrides == before and #controls.overrides == rules, "Failed save left unsaved rules in settings")
        assert(controls.notice == "Settings not saved: Invalid per-game rules", controls.notice)
    end)
    user_store.save, user_store.disabled = save, disabled
    assert(ok, err)
end)
fixture.test("a failed profile save keeps the replay buffer button available", function()
    fixture.config_save_result = -1
    controls.enable_replay_buffer()
    assert(fixture.profile["SimpleOutput.RecRB"] == false and controls.notice:find("Could not save", 1, true))
    local props = script_properties()
    assert(obs.obs_properties_get(props, "enable_buffer").visible)
end)
fixture.test("changing Basics refreshes the checklist from pending dialog values", function()
    local s = controls.settings
    s.output_root = [[C:\Replays]]; s.game_capture_source = "Game Capture"; s.game_audio_source = "Game Audio"
    fixture.scene = { items = { ["Game Capture"] = true, ["Game Audio"] = true } }
    local props = script_properties()
    local capture = obs.obs_properties_get(props, "game_capture_source")
    s.game_capture_source = "Other Capture"
    assert(capture.modified(props, capture, s), "Changing the source did not refresh the checklist")
    assert(obs.obs_properties_get(props, "setup_status").text:find('no Game Capture source named "Other Capture"', 1, true))
    assert(obs.obs_properties_get(props, "create_sources").visible)
    assert(not capture.modified(props, capture, s), "An unchanged checklist still forced a dialog refresh")
end)

fixture.test("never capture acts only on the app its button names", function()
    local first = { pid = 1, exe = "first.exe", title = "First", hwnd = 30, is_fullscreen = true, is_excluded = false }
    local second = { pid = 2, exe = "second.exe", title = "Second", hwnd = 31, is_fullscreen = true, is_excluded = false }
    controls.last_detected = first
    local props = script_properties()
    local button = obs.obs_properties_get(props, "never_capture")
    assert(button.text == "Never capture first.exe")
    controls.last_detected = second -- the user played something else meanwhile
    button.callback(props)
    assert((controls.settings.ui_game_overrides or "") == "", "Excluded an app the button did not name")
    assert(controls.notice:find("now second.exe", 1, true) and button.text == "Never capture second.exe", controls.notice)
    button.callback(props)
    assert(controls.settings.ui_game_overrides == "second.exe=enabled=false", controls.settings.ui_game_overrides)
end)
fixture.test("never capture uses the title rules match for a running Java app", function()
    local java = { pid = 2, exe = "javaw.exe", title = "My Java App - Project 2", hwnd = 40, is_fullscreen = true, is_excluded = false }
    process_identities[build_process_identity_key(java)] = { title = "My Java App", exe = "javaw.exe" }
    controls.last_detected = java
    controls.never_capture()
    assert(controls.settings.ui_game_overrides == "javaw.exe|my java app=enabled=false", controls.settings.ui_game_overrides)
    process_identities = {}
end)
fixture.test("re-allowing an app reminds the user of title rules still turned off", function()
    fixture.select()
    local s = controls.settings
    s.editor_exe = "game.exe"; s.editor_title = "game alpha"; s.editor_folder = ""; s.editor_seconds = 0
    s.editor_fullscreen = true; s.editor_enabled = true
    controls.apply_editor(false)
    controls.never_capture()
    s.editor_exe = "game.exe"; s.editor_title = ""; s.editor_enabled = true
    controls.apply_editor(false)
    assert(controls.notice:find('title rules "game alpha" are still turned off', 1, true), controls.notice)
end)
fixture.test("checklist handles partial, empty, and relative Basics values", function()
    local s = controls.settings
    s.output_root = [[C:\Replays]]; s.game_capture_source = "Other Capture"; s.game_audio_source = "Game Audio"
    fixture.scene = { items = { ["Game Capture"] = true, ["Game Audio"] = true } }
    local props = script_properties()
    local capture = obs.obs_properties_get(props, "game_capture_source")
    capture.modified(props, capture, s)
    s.game_capture_source = "Other Captur"
    assert(not capture.modified(props, capture, s), "Typing in the same failing state rebuilt the dialog")
    assert(obs.obs_properties_get(props, "setup_status").text:find('"Other Captur"', 1, true), "Checklist text was not kept current")
    s.game_capture_source = ""
    assert(capture.modified(props, capture, s))
    local text = obs.obs_properties_get(props, "setup_status").text
    assert(text:find("Enter the name of your Game Capture source", 1, true), text)
    assert(not obs.obs_properties_get(props, "create_sources").visible, "Offered to create a source with an empty name")
    s.game_capture_source = "Game Capture"; s.output_root = "Replays"
    local folder = obs.obs_properties_get(props, "output_root")
    assert(folder.modified(props, folder, s))
    text = obs.obs_properties_get(props, "setup_status").text
    assert(text:find("Choose a full clip folder path", 1, true) and not text:find("Setup complete", 1, true), text)
    assert(not obs.obs_properties_get(props, "prepare_folder").visible)
end)
fixture.test("checklist uses live settings while the legacy sidecar is in charge", function()
    user_store.disabled = false; user_store.ready = false
    local targets = controls.setup_targets({ output_root = [[D:\Elsewhere]], game_capture_source = "Dialog Capture" })
    user_store.disabled = true
    assert(targets.root == output_root and targets.capture == game_capture_source, "Checklist ignored the sidecar's values")
end)

fixture.test("rules Never capture saves can be edited and removed", function()
    for _, exe in ipairs({"notepad++.exe", "cemu (vulkan).exe"}) do
        fixture.reset()
        controls.last_detected = { pid = 3, exe = exe, title = "Tool", hwnd = 50, is_fullscreen = true, is_excluded = false }
        controls.never_capture()
        assert(controls.settings.ui_game_overrides == exe .. "=enabled=false", controls.settings.ui_game_overrides)
        controls.settings.editor_saved = exe
        local props = script_properties()
        local saved = obs.obs_properties_get(props, "editor_saved")
        saved.modified(props, saved, controls.settings)
        controls.apply_editor(true)
        assert(controls.settings.ui_game_overrides == "", "Could not remove a saved rule for " .. exe .. ": " .. controls.notice)
    end
end)
fixture.test("never capture wins over a broader title allow rule", function()
    local s = controls.settings
    for _, title in ipairs({"minecraft 1.21", "minecraft"}) do
        s.editor_exe = "javaw.exe"; s.editor_title = title; s.editor_folder = ""; s.editor_seconds = 0
        s.editor_fullscreen = true; s.editor_enabled = true
        controls.apply_editor(false)
    end
    local java = { pid = 2, exe = "javaw.exe", title = "Minecraft 1.21", hwnd = 60, is_fullscreen = true, is_excluded = false }
    controls.last_detected = java
    controls.never_capture()
    assert(find_game_override(java).enabled == false, "An earlier broader allow rule kept the window eligible")
    assert(controls.notice:find("Never capturing", 1, true), controls.notice)
end)
fixture.test("Use current game uses the title detection matches against", function()
    local s = controls.settings
    s.editor_exe = "javaw.exe"; s.editor_title = "project a"; s.editor_folder = "A Clips"; s.editor_seconds = 0
    s.editor_fullscreen = true; s.editor_enabled = true
    controls.apply_editor(false)
    local java = { pid = 2, exe = "javaw.exe", title = "Project B", hwnd = 70, is_fullscreen = true, is_excluded = false }
    process_identities[build_process_identity_key(java)] = { title = "Project A", exe = "javaw.exe" }
    controls.last_detected = java
    controls.use_current()
    assert(s.editor_folder == "A Clips" and s.editor_saved == "javaw.exe|project a", s.editor_folder .. " / " .. s.editor_saved)
    assert(controls.notice:find('"A Clips"', 1, true), controls.notice)
    assert(controls.never_capture_label() == 'Never capture javaw.exe titled "project a"', controls.never_capture_label())
    process_identities = {}
end)
fixture.test("refresh and fix buttons use the values shown in Basics", function()
    local s = controls.settings
    fixture.scene = { items = { ["Game Capture"] = true, ["Game Audio"] = true } }
    local props = script_properties()
    s.game_capture_source = ""
    controls.refresh(props)
    assert(obs.obs_properties_get(props, "setup_status").text:find("Enter the name of your Game Capture source", 1, true),
        "Refresh replaced the warning with the last applied values")
    controls.create_sources()
    assert(controls.notice:find("Enter both capture source names", 1, true), controls.notice)
    s.game_capture_source = "Game Capture"; s.output_root = [[D:\NewClips]]
    local created, mkdir = nil, user_store.mkdir
    user_store.mkdir = function(path) created = path; return true end
    local ok, err = pcall(controls.prepare_folder)
    user_store.mkdir = mkdir
    assert(ok, err)
    assert(created == [[D:\NewClips]], "Create the clip folder used the old folder: " .. tostring(created))
end)

local function editor_apply(exe, title, folder, enabled)
    local s = controls.settings
    s.editor_exe = exe; s.editor_title = title; s.editor_folder = folder; s.editor_seconds = 0
    s.editor_fullscreen = true; s.editor_enabled = enabled
    controls.apply_editor(false)
end
fixture.test("undoing an app-wide Never capture lets its title rules apply again", function()
    editor_apply("game.exe", "dlc", "DLC Clips", true)
    controls.last_detected = { pid = 1, exe = "game.exe", title = "Game Alpha", hwnd = 80, is_fullscreen = true, is_excluded = false }
    controls.never_capture()
    editor_apply("game.exe", "", "", true)
    editor_apply("game.exe", "dlc", "DLC Clips", true)
    local rule = find_game_override({ exe = "game.exe", title = "Game DLC" })
    assert(rule.folder == "DLC Clips", "The app-wide rule shadowed the title rule: " .. controls.settings.ui_game_overrides)
end)
fixture.test("a Java exclusion does not shadow a more specific allowed title", function()
    editor_apply("javaw.exe", "minecraft 1.21", "", true)
    controls.last_detected = { pid = 2, exe = "javaw.exe", title = "Minecraft", hwnd = 81, is_fullscreen = true, is_excluded = false }
    controls.never_capture()
    assert(find_game_override({ exe = "javaw.exe", title = "Minecraft" }).enabled == false)
    assert(find_game_override({ exe = "javaw.exe", title = "Minecraft 1.21" }).enabled == true,
        "Excluding a broader title disabled an explicitly allowed one: " .. controls.settings.ui_game_overrides)
end)
fixture.test("never capture clears the detected app by process, not by table", function()
    fixture.select()
    local again = {}
    for key, value in pairs(fixture.info) do again[key] = value end
    controls.last_detected = again -- a later poll stored a fresh table for the same window
    controls.never_capture()
    assert(controls.last_detected == nil and controls.never_capture_label():find("none detected", 1, true))
end)
fixture.test("Check setup reports the same items as the checklist", function()
    fixture.profile["SimpleOutput.RecRB"] = true
    fixture.scene = { items = { ["Game Capture"] = true, ["Game Audio"] = true } }
    controls.settings.output_root = "Clips"
    controls.check_setup()
    assert(controls.notice:find("1 item", 1, true), controls.notice)
end)

fixture.test("never capture refuses when it would override a more specific allow rule", function()
    editor_apply("javaw.exe", "minecraft 1.21", "", true)
    editor_apply("javaw.exe", "mine", "", true) -- a newer, broader rule listed first
    local before = controls.settings.ui_game_overrides
    controls.last_detected = { pid = 2, exe = "javaw.exe", title = "Minecraft", hwnd = 90, is_fullscreen = true, is_excluded = false }
    controls.never_capture()
    assert(controls.settings.ui_game_overrides == before, "Never capture overrode an allowed title: " .. controls.settings.ui_game_overrides)
    assert(controls.notice:find('your rule for "minecraft 1.21"', 1, true), controls.notice)
end)
fixture.test("an app already excluded by its rules is not offered again", function()
    local app = { pid = 3, exe = "tool.exe", title = "Tool", hwnd = 91, is_fullscreen = true, is_excluded = false }
    controls.last_detected = app
    controls.never_capture()
    controls.last_detected = app -- a later poll while it stays in front
    assert(controls.never_capture_label():find("none detected", 1, true), controls.never_capture_label())
end)
fixture.test("adding sources refuses one name for both sources", function()
    controls.settings.game_audio_source = "Game Capture"
    fixture.scene = { items = {} }
    controls.create_sources()
    assert(controls.notice:find("different names", 1, true), controls.notice)
end)

fixture.test("editor updates and removes rules written with spaces around |", function()
    controls.settings.ui_game_overrides = "game.exe | campaign=enabled=true"
    controls.overrides = parse_game_overrides(controls.settings.ui_game_overrides)
    editor_apply("game.exe", "campaign", "Campaign", true)
    assert(controls.settings.ui_game_overrides == "game.exe|campaign=folder=Campaign;fullscreen_only=true;enabled=true",
        controls.settings.ui_game_overrides)
    controls.apply_editor(true)
    assert(controls.settings.ui_game_overrides == "", controls.settings.ui_game_overrides)
end)
fixture.test("the checklist reports a preferences error that stops automation", function()
    fixture.profile["SimpleOutput.RecRB"] = true
    fixture.scene = { items = { ["Game Capture"] = true, ["Game Audio"] = true } }
    assert(controls.setup_text():find("Setup complete", 1, true))
    user_store.error = "Settings file is corrupt"
    local text = controls.setup_text()
    user_store.error = nil
    assert(text:find("Automation is stopped: Settings file is corrupt", 1, true) and not text:find("Setup complete", 1, true), text)
end)

-- Update notices. Production parses with OBS's JSON reader; this stand-in
-- reads flat string and boolean members, enough for the release fields used.
local function with_release_parser(run)
    local original = obslua.obs_data_create_from_json
    obslua.obs_data_create_from_json = function(json)
        local data = {}
        for key, value in json:gmatch('"([%w_]+)":"([^"]*)"') do data[key] = value end
        for key, value in json:gmatch('"([%w_]+)":(%a+)') do data[key] = value == "true" end
        return data
    end
    local ok, err = pcall(run)
    obslua.obs_data_create_from_json = original
    if not ok then error(err, 0) end
end
local function release(tag, prerelease)
    return '{"html_url":"https://example.invalid","tag_name":"' .. tag .. '","draft":false,"prerelease":'
        .. tostring(prerelease == true) .. ',"body":"Notes"}'
end
local function finish_fake_curl(exit_code)
    fixture.alive[50] = false; fixture.exit_codes[50] = exit_code or 0
    updates.tick()
end
fixture.test("update versions compare as numbers and reject prerelease tags", function()
    assert(updates.is_newer("0.10.0", "0.9.0") and updates.is_newer("1.0.0", "0.99.99") and updates.is_newer("v0.9.1", "0.9.0"))
    assert(not updates.is_newer("0.9.0", "0.9.0") and not updates.is_newer("0.8.9", "0.9.0"))
    assert(not updates.parse("1.0.0-beta.1") and not updates.parse("1.0") and not updates.parse("1234567.0.0") and not updates.parse(nil))
end)
fixture.test("a due check runs curl hidden and a newer release appears at the top of the panel", function()
    updates.next_at = os.time() - 1
    updates.tick()
    assert(#fixture.spawned == 1, "Due check did not start")
    local run = fixture.spawned[1]
    assert(run.application == [[C:\Windows\System32\curl.exe]] and run.directory == [[C:\Temp\]], run.application)
    for _, part in ipairs({"curl.exe -q ", "--proto =https --proto-redir =https", "--max-time 20",
        "--user-agent obs-game-replay-automation/0.9.0", "--output obs-game-replay-update-7-",
        " https://api.github.com/repos/Church54711/obs-game-replay-automation/releases/latest"}) do
        assert(run.command:find(part, 1, true), "Command is missing " .. part .. ": " .. run.command)
    end
    updates.tick()
    assert(#fixture.spawned == 1, "A second check started while one was running")
    fixture.update_response = release("v0.10.0")
    with_release_parser(function() finish_fake_curl(0) end)
    local output = fixture.removed[1]
    assert(output and output:find([[C:\Temp\obs-game-replay-update-7-]], 1, true) and fixture.read_path == output, tostring(output))
    assert(updates.latest == "0.10.0" and updates.available() and not updates.failed)
    assert(math.abs(updates.next_at - (os.time() + 86400)) <= 2, "Next check is not a day away")
    assert(fixture.logs[#fixture.logs]:find("0.10.0 is available", 1, true), fixture.logs[#fixture.logs])
    updates.tick()
    assert(#fixture.spawned == 1, "Checked again before a day passed")

    local props = script_properties()
    assert(props._order[1].name == "group_update" and props.group_update.visible)
    local text = obs.obs_properties_get(props, "update_text").text
    assert(text:find("Version 0.10.0 is available (you have 0.9.0)", 1, true) and text:find("close OBS", 1, true), text)
    assert(obs.obs_properties_get(props, "install_update").visible)
    assert(controls.status_text():find("Update available: version 0.10.0", 1, true))
    obs.obs_properties_get(props, "install_update").callback(props)
    assert(fixture.updater == "Update OBS Game Replay Automation.cmd" and fixture.opened == nil, tostring(fixture.updater))
    assert(controls.notice:find("close OBS and choose Retry", 1, true), controls.notice)
    -- Without the installed updater, the group offers the release page instead.
    fixture.launcher = false; controls.refresh(props)
    assert(not obs.obs_properties_get(props, "install_update").visible)
    assert(obs.obs_properties_get(props, "update_notes").text == "Open the 0.10.0 release page")
    obs.obs_properties_get(props, "update_notes").callback(props)
    assert(fixture.opened == "https://github.com/Church54711/obs-game-replay-automation/releases/tag/v0.10.0", tostring(fixture.opened))
end)
fixture.test("automatic checks can be turned off, and a failed check retries hours later", function()
    controls.settings.update_checks = false
    updates.next_at = os.time() - 1
    updates.tick()
    assert(#fixture.spawned == 0, "Disabled checks still ran")
    controls.settings.update_checks = true
    updates.tick(); finish_fake_curl(22)
    assert(updates.failed and updates.latest == nil and #fixture.removed == 1)
    assert(math.abs(updates.next_at - (os.time() + 21600)) <= 2, "Failure did not schedule a retry")
    local props = script_properties()
    assert(not props.group_update.visible)
end)
fixture.test("a stuck check is stopped after its timeout", function()
    updates.next_at = os.time() - 1
    updates.tick()
    fixture.now = fixture.now + 10; updates.tick()
    assert(updates.process and fixture.terminated == 0, "Check stopped too early")
    -- Stopping never waits on the video thread; the next tick cleans up.
    fixture.now = fixture.now + 25; updates.tick()
    assert(updates.process and fixture.terminated == 1, "Stuck check was not stopped")
    updates.tick()
    assert(updates.process == nil and updates.failed and #fixture.removed == 1 and fixture.read_path == nil)
end)
fixture.test("automatic checks wait while a game is detected", function()
    updates.next_at = os.time() - 1
    fixture.select()
    updates.tick()
    assert(#fixture.spawned == 0, "Checked during a game")
    clear_active_game_state()
    updates.tick()
    assert(#fixture.spawned == 1, "Check did not run after the game")
end)
fixture.test("check now reports the result, and same or older releases show nothing", function()
    local function check(response)
        fixture.update_response = response
        updates.check_now()
        assert(controls.notice:find("Checking for updates", 1, true), controls.notice)
        finish_fake_curl(0)
    end
    with_release_parser(function()
        fixture.select() -- an explicit check runs even during a game
        check(release("v0.9.0"))
        assert(controls.notice == "You have the latest version (0.9.0).", controls.notice)
        check(release("v0.8.0"))
        assert(not updates.available() and not script_properties().group_update.visible)
        check(release("v1.0.0", true))
        assert(controls.notice:find("Could not check for updates", 1, true) and updates.latest == "0.8.0", controls.notice)
        check(release("v0.9.1"))
        assert(controls.notice:find("0.9.1 is available", 1, true), controls.notice)
    end)
    fixture.spawn_fails = true; updates.check_now()
    assert(controls.notice:find([[could not run curl.exe from C:\Windows\System32]], 1, true), controls.notice)
    updates.installed = "@" .. "PACKAGE_VERSION@"
    assert(not updates.enabled())
    updates.check_now()
    assert(controls.notice == "Update checks need a released build", controls.notice)
end)
fixture.test("a cached answer shows without a request and sets the next check", function()
    local exists, read = user_store.exists, obslua.obs_data_create_from_json_file
    local cached = nil
    user_store.directory, user_store.path = [[C:\Settings]], [[C:\Settings\settings.json]]
    user_store.exists = function(path) return path == [[C:\Settings\update-check.json]] end
    obslua.obs_data_create_from_json_file = function() return cached end
    local ok, err = pcall(function()
        local now = os.time()
        cached = { latestVersion = "0.10.0", checkedAt = now - 3600 }
        updates.load_cache()
        assert(updates.available() and updates.next_at == now - 3600 + 86400, "Fresh cache was not used")
        cached = { latestVersion = "0.10.0", checkedAt = now - 90000 }
        updates.load_cache()
        assert(math.abs(updates.next_at - (now + 60)) <= 2, "Stale cache did not schedule a check")
        cached = { latestVersion = "0.10.0", checkedAt = now + 5000 }
        updates.load_cache()
        assert(math.abs(updates.next_at - (now + 60)) <= 2, "Future timestamp blocked checks")
    end)
    user_store.exists, obslua.obs_data_create_from_json_file = exists, read
    user_store.directory, user_store.path = nil, nil
    if not ok then error(err, 0) end
end)

prune_game_identities(true)
return table.concat(fixture.results, "\n") .. "\nLua behavioral tests passed: " .. #fixture.results
