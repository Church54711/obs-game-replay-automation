-- OBS controls backed by shared user preferences; legacy sidecar stays intact.
pcall(ffi.cdef, [[
BOOL GetDiskFreeSpaceExW(const wchar_t *, unsigned long long *, unsigned long long *, unsigned long long *);
BOOL MessageBeep(UINT);
void *ShellExecuteW(void *, const wchar_t *, const wchar_t *, const wchar_t *, const wchar_t *, int);
]])
controls.shell = ffi.load("shell32")

function controls.free_bytes(path)
	local bytes = ffi.new("unsigned long long[1]")
	if kernel32.GetDiskFreeSpaceExW(utf8_to_wide(path), bytes, nil, nil) == 0 then return nil end
	return tonumber(bytes[0])
end

function controls.check_storage(path)
	local cached, now = controls.disk_cache[path], now_seconds()
	if not cached or now - cached.at >= 15 then
		cached = { at = now, bytes = controls.free_bytes(path) }
		controls.disk_cache = { [path] = cached }
		local warning = nil
		if cached.bytes == nil then warning = "Cannot check free space: " .. path
		elseif controls.low_space_gib > 0 and cached.bytes < controls.low_space_gib * 1073741824 then
			warning = string.format("Low space: %.1f GiB free in %s", cached.bytes / 1073741824, path)
		end
		controls.storage_warning = warning
		if warning and warning ~= controls.last_storage_warning then obs.script_log(obs.LOG_WARNING, warning) end
		controls.last_storage_warning = warning
	end
end

function controls.check_save_timeout()
	if controls.save_requested_at and now_seconds() - controls.save_requested_at > 30 then
		controls.save_requested_at = nil
		controls.notice = "Replay save was not confirmed within 30 seconds. Check the destination and OBS log."
		obs.script_log(obs.LOG_WARNING, controls.notice)
	end
end

function controls.on_event(event)
	if event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_SAVING then
		controls.save_requested_at = now_seconds()
	elseif event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_SAVED then
		controls.save_requested_at = nil
		local output = obs.obs_frontend_get_replay_buffer_output()
		if output then
			local data = obs.calldata_create()
			local ok = obs.proc_handler_call(obs.obs_output_get_proc_handler(output), "get_last_replay", data)
			local path = ok and obs.calldata_string(data, "path") or ""
			obs.calldata_destroy(data)
			obs.obs_output_release(output)
			if path and path ~= "" then
				controls.last_saved = path
				controls.notice = "Replay saved: " .. path
				obs.script_log(obs.LOG_INFO, controls.notice)
				if controls.sound then user32.MessageBeep(0x40) end
			else
				controls.notice = "OBS confirmed a replay save, but did not supply its path."
			end
		end
	end
end

function controls.pause()
	controls.paused = true
	deactivate_active_game()
	controls.message = "Automation paused"
	return true
end
function controls.resume()
	controls.paused = false
	replay_state.paused_process = nil
	-- Resume also clears session-only ignores; permanent exclusions remain.
	controls.ignored = {}
	candidate_key, candidate_count = nil, 0
	controls.message = "Automation resumed - waiting for a game"
	return true
end
function controls.ignore()
	local info = active_game_pid and controls.active_info or controls.last_detected
	if info then
		controls.ignored[build_process_identity_key(info)] = true
		deactivate_active_game()
		controls.message = "Ignored for this session: " .. info.exe
	else controls.notice = "No game detected yet" end
	return true
end
function controls.save_replay()
	if obs.obs_frontend_replay_buffer_active() then
		if not controls.save_requested_at then
			controls.save_requested_at = now_seconds()
			obs.obs_frontend_replay_buffer_save()
		end
	else controls.notice = "Cannot save: replay buffer is inactive" end
	return true
end
function controls.open_last()
	if controls.last_saved == "" then controls.notice = "No replay has been saved in this session"; return true end
	local attributes = kernel32.GetFileAttributesW(utf8_to_wide(controls.last_saved))
	if attributes == INVALID_FILE_ATTRIBUTES then controls.notice = "Last clip is no longer available"; return true end
	local result = controls.shell.ShellExecuteW(nil, utf8_to_wide("open"), utf8_to_wide(controls.last_saved), nil, nil, 1)
	if tonumber(ffi.cast("intptr_t", result)) <= 32 then controls.notice = "Windows could not open the last clip" end
	return true
end

function controls.status_text()
	local status = controls.paused and "Automation paused" or controls.message
	return status .. "\nGame: " .. (active_game_name or "None")
		.. "\nDestination: " .. (active_output_folder or output_root)
		.. "\nBuffer: " .. (obs.obs_frontend_replay_buffer_active() and "Active" or "Inactive")
		.. "\nLast save: " .. (controls.last_saved ~= "" and controls.last_saved or "None this session")
		.. (updates.available() and ("\nUpdate available: version " .. updates.latest) or "")
		.. (controls.storage_warning and ("\n" .. controls.storage_warning) or "")
		.. (controls.fallback_warning and ("\n" .. controls.fallback_warning) or "")
		.. (controls.source_warning and ("\n" .. controls.source_warning) or "")
		.. (controls.replay_warning and ("\n" .. controls.replay_warning) or "")
		.. (config_last_error and ("\n" .. config_last_error) or "")
		.. (controls.notice ~= "" and ("\n" .. controls.notice) or "")
end
function controls.refresh(props)
	local property = obs.obs_properties_get(props, "automation_status")
	if property then obs.obs_property_set_description(property, controls.status_text()) end
	controls.render_setup(props, controls.settings)
	controls.update_status_controls(props)
	updates.render(props)
	local saved = obs.obs_properties_get(props, "editor_saved")
	if saved then controls.fill_saved_rules(saved) end
	return true
end
function controls.update_status_controls(props)
	local pause, resume = obs.obs_properties_get(props, "pause"), obs.obs_properties_get(props, "resume")
	local has_ignores = next(controls.ignored) ~= nil or replay_state.paused_process ~= nil
	if pause then obs.obs_property_set_visible(pause, not controls.paused) end
	if resume then obs.obs_property_set_visible(resume, controls.paused or has_ignores) end
	local never = obs.obs_properties_get(props, "never_capture")
	if never then
		obs.obs_property_set_description(never, controls.never_capture_label())
		-- Remember what the button says; a click acts only on that app.
		controls.never_capture_shown = controls.never_capture_key()
	end
end

-- Editor rules are stored as one line per match in ui_game_overrides:
--   game.exe|optional title=folder=Name;replay_seconds=120;fullscreen_only=true;enabled=true
-- Omitted folder/length values fall back to automatic naming and the default.
function controls.rule_key(exe, title)
	return exe .. ((title or "") ~= "" and ("|" .. title) or "")
end
-- Any executable name a rule line can store. Never capture and the editor
-- share it, so every saved rule can also be edited and removed.
function controls.valid_rule_exe(exe)
	return exe:match("%.exe$") ~= nil and exe:sub(1, 1) ~= "#" and not exe:find('[|=;\r\n/:*?"<>]')
		and not exe:find(string.char(92), 1, true)
end
-- Detection matches rules against the window title first seen for a process.
function controls.match_info(info)
	local identity = process_identities[build_process_identity_key(info)]
	if identity and identity.title then return {exe = info.exe, title = identity.title, pid = info.pid} end
	return info
end
function controls.find_editor_rule(key)
	for _, rule in ipairs(controls.overrides) do
		if controls.rule_key(rule.exe, rule.title) == key then return rule end
	end
	return nil
end
local function editor_rule_line(key, rule)
	local parts = {}
	local folder = safe_folder_name(rule.folder or "")
	if folder ~= "" then parts[#parts + 1] = "folder=" .. folder end
	if (rule.replay_seconds or 0) > 0 then parts[#parts + 1] = "replay_seconds=" .. rule.replay_seconds end
	if rule.fullscreen_only ~= nil then parts[#parts + 1] = "fullscreen_only=" .. tostring(rule.fullscreen_only) end
	parts[#parts + 1] = "enabled=" .. tostring(rule.enabled ~= false)
	return key .. "=" .. table.concat(parts, ";")
end
-- Where a rule must go so it wins over broader rules for the same executable
-- (an empty title, or a title it contains) but not over more specific ones.
-- The first matching editor rule applies.
local function specific_rule_position(entries, exe, title)
	for index, entry in ipairs(entries) do
		local text = type(entry) == "string" and entry or entry.line
		local left = text and text:match("^([^=]+)=")
		if left then
			local other_exe, other_title = parse_match_expression(left)
			if other_exe == exe and (other_title == "" or title:find(other_title, 1, true)) then return index end
		end
	end
	return #entries + 1
end
-- Applies {exe, title, rule, remove, specific} changes in one save. Existing
-- rules keep their position unless specific is set; new title rules go first
-- so they win over executable-wide rules (useful when different games share
-- javaw.exe). A failed save leaves the stored rules unchanged.
function controls.write_editor_rules(changes)
	local settings = controls.settings
	local previous = obs.obs_data_get_string(settings, "ui_game_overrides")
	local changed, slots, entries = {}, {}, {}
	for _, change in ipairs(changes) do changed[controls.rule_key(change.exe, change.title)] = true end
	for line in (previous .. "\n"):gmatch("([^\n]*)\n") do
		local existing = line:match("^([^=]+)=")
		-- Normalize like the parser, so "game.exe | title" matches its key.
		local key = existing and controls.rule_key(parse_match_expression(existing))
		if key and changed[key] then
			if not slots[key] then entries[#entries + 1] = {}; slots[key] = entries[#entries] end
		elseif key then entries[#entries + 1] = line end
	end
	for _, change in ipairs(changes) do
		local key = controls.rule_key(change.exe, change.title)
		local line = (not change.remove) and editor_rule_line(key, change.rule) or nil
		if slots[key] and not change.specific then slots[key].line = line
		else
			if slots[key] then slots[key].line = nil end
			if line then
				local at = change.title ~= "" and 1 or (#entries + 1)
				if change.specific then at = specific_rule_position(entries, change.exe, change.title) end
				table.insert(entries, at, line)
			end
		end
	end
	local lines = {}
	for _, entry in ipairs(entries) do
		if type(entry) == "string" then lines[#lines + 1] = entry
		elseif entry.line then lines[#lines + 1] = entry.line end
	end
	local raw = table.concat(lines, "\n")
	obs.obs_data_set_string(settings, "ui_game_overrides", raw)
	if not user_store.disabled then
		controls.notice = ""
		if not user_store.save(settings) then
			obs.obs_data_set_string(settings, "ui_game_overrides", previous)
			controls.notice = user_store.error or (controls.notice ~= "" and controls.notice) or "Game settings could not be saved"
			return false
		end
	end
	controls.overrides = parse_game_overrides(raw)
	configuration_revision = configuration_revision + 1
	return true
end

function controls.select_saved_rule(settings, key)
	controls.editor_loaded_key = key
	obs.obs_data_set_string(settings, "editor_saved", key)
end
function controls.reset_editor(settings)
	obs.obs_data_set_string(settings, "editor_exe", "")
	obs.obs_data_set_string(settings, "editor_title", "")
	obs.obs_data_set_string(settings, "editor_folder", "")
	obs.obs_data_set_int(settings, "editor_seconds", 0)
	obs.obs_data_set_bool(settings, "editor_fullscreen", fullscreen_only == true)
	obs.obs_data_set_bool(settings, "editor_enabled", true)
end
function controls.load_rule(settings, key)
	local rule = controls.find_editor_rule(key)
	if not rule then return false end
	obs.obs_data_set_string(settings, "editor_exe", rule.exe)
	obs.obs_data_set_string(settings, "editor_title", rule.title or "")
	obs.obs_data_set_string(settings, "editor_folder", rule.folder or "")
	obs.obs_data_set_int(settings, "editor_seconds", rule.replay_seconds or 0)
	local require_fullscreen = rule.fullscreen_only
	if require_fullscreen == nil then require_fullscreen = fullscreen_only end
	obs.obs_data_set_bool(settings, "editor_fullscreen", require_fullscreen)
	obs.obs_data_set_bool(settings, "editor_enabled", rule.enabled ~= false)
	return true
end
-- OBS also calls modified callbacks when the dialog opens or refreshes. Only a
-- new selection loads a rule (script_load seeds the current one), so unapplied
-- edits are not overwritten. Choosing "New rule" clears the editor.
function controls.on_saved_selected(props, property, settings)
	local key = obs.obs_data_get_string(settings, "editor_saved")
	if key == controls.editor_loaded_key then return false end
	local had_selection = controls.editor_loaded_key ~= nil
	controls.editor_loaded_key = key
	if key ~= "" then controls.load_rule(settings, key)
	elseif had_selection then controls.reset_editor(settings) end
	return true
end
function controls.fill_saved_rules(property)
	obs.obs_property_list_clear(property)
	obs.obs_property_list_add_string(property, "New rule (or click Use current game)", "")
	for _, rule in ipairs(controls.overrides) do
		local label = rule.exe .. (rule.title ~= "" and (' (title contains "' .. rule.title .. '")') or "")
		if rule.enabled == false then label = label .. " - never captured"
		elseif rule.folder then label = label .. " -> " .. rule.folder end
		obs.obs_property_list_add_string(property, label, controls.rule_key(rule.exe, rule.title))
	end
end

function controls.use_current()
	if not controls.settings then return false end
	local info = active_game_pid and controls.active_info or controls.last_detected
	if not info then controls.notice = "Focus a game first, then return to Scripts"; return true end
	local match = controls.match_info(info)
	local rule = find_game_override(match) or {}
	local title = rule.title
	if title == nil then
		title = ""
		if info.exe == "javaw.exe" or info.exe == "java.exe" then
			-- Suggest the title rules are matched against, up to the first
			-- character a rule cannot store.
			title = trim(((match.title or ""):match("^[^|=;\r\n]*")))
		end
	end
	obs.obs_data_set_string(controls.settings, "editor_exe", info.exe)
	obs.obs_data_set_string(controls.settings, "editor_title", title)
	-- Leave the folder blank unless a rule sets one, so Apply does not pin the
	-- automatic name; the notice says where clips currently go.
	obs.obs_data_set_string(controls.settings, "editor_folder", rule.folder or "")
	obs.obs_data_set_int(controls.settings, "editor_seconds", rule.replay_seconds or 0)
	local require_fullscreen = rule.fullscreen_only
	if require_fullscreen == nil then require_fullscreen = fullscreen_only end
	obs.obs_data_set_bool(controls.settings, "editor_fullscreen", require_fullscreen)
	obs.obs_data_set_bool(controls.settings, "editor_enabled", rule.enabled ~= false)
	local key = controls.rule_key(info.exe:lower(), trim(title):lower())
	controls.select_saved_rule(controls.settings, controls.find_editor_rule(key) and key or "")
	controls.notice = "Loaded " .. info.exe .. '. Its clips currently go to the folder "' .. resolve_game_name(match, rule) .. '".'
	return true
end

function controls.apply_editor(remove)
	local settings = controls.settings
	if not settings then return false end
	local exe = trim(obs.obs_data_get_string(settings, "editor_exe")):lower()
	local title = trim(obs.obs_data_get_string(settings, "editor_title")):lower()
	local folder = trim(obs.obs_data_get_string(settings, "editor_folder"))
	local seconds = tonumber(obs.obs_data_get_int(settings, "editor_seconds")) or 0
	if not controls.valid_rule_exe(exe) or title:find("[\r\n|=;]") then
		controls.notice = "Enter an executable name (game.exe) and a title without |, =, ; or newlines"; return true
	end
	if not remove and (folder:find("[\r\n;=]") or seconds < 0 or seconds > 86400) then
		controls.notice = "Use a folder name without ; or = and a replay length from 0 to 86400 seconds"; return true
	end
	local key = controls.rule_key(exe, title)
	if not controls.write_editor_rules({{exe = exe, title = title, remove = remove, rule = {folder = folder,
		replay_seconds = seconds, fullscreen_only = obs.obs_data_get_bool(settings, "editor_fullscreen"),
		enabled = obs.obs_data_get_bool(settings, "editor_enabled")}}}) then return true end
	controls.select_saved_rule(settings, remove and "" or key)
	local note = ""
	if not remove and title == "" and obs.obs_data_get_bool(settings, "editor_enabled") then
		local off = {}
		for _, rule in ipairs(controls.overrides) do
			if rule.exe == exe and rule.title ~= "" and rule.enabled == false then off[#off + 1] = '"' .. rule.title .. '"' end
		end
		if #off > 0 then note = ". Its title rules " .. table.concat(off, ", ") .. " are still turned off" end
	end
	controls.notice = remove and "Editor rule removed; advanced rules apply again" or ("Saved settings for " .. key .. note)
	return true
end

-- The app "Never capture" would exclude. Java runs many unrelated programs, so
-- like Use current game it is scoped to the window title.
function controls.never_capture_target()
	local info = active_game_pid and controls.active_info or controls.last_detected
	if not info then return nil end
	-- An app whose rules already exclude it is not a target; a later poll may
	-- store it again while it stays in front.
	local rule = find_game_override(controls.match_info(info))
	if rule and rule.enabled == false then return nil end
	local exe = info.exe:lower()
	local title = ""
	if exe == "javaw.exe" or exe == "java.exe" then title = trim((controls.match_info(info).title or ""):lower()) end
	return info, exe, title
end
local function describe_target(exe, title)
	if title == "" then return exe end
	local shown = truncate_utf8_bytes(title, 40)
	return exe .. ' titled "' .. shown .. (shown ~= title and '..."' or '"')
end
function controls.never_capture_key()
	local info, exe, title = controls.never_capture_target()
	return info and controls.rule_key(exe, title) or false
end
function controls.never_capture_label()
	local info, exe, title = controls.never_capture_target()
	if not info then return "Never capture current app (none detected yet)" end
	return "Never capture " .. describe_target(exe, title)
end
-- A permanent opt-out for an app that triggered automation by mistake, saved
-- as editor rules so it outranks default exclusions and can be undone in the
-- per-game editor. An app-wide opt-out also turns off that app's
-- title-specific editor rules, which would otherwise still allow it.
function controls.never_capture()
	if not controls.settings then return false end
	local info, exe, title = controls.never_capture_target()
	local key = info and controls.rule_key(exe, title) or false
	-- The detected app may have changed since the panel was drawn. Never act
	-- on an app other than the one the button names; the refresh relabels it.
	if controls.never_capture_shown ~= nil and controls.never_capture_shown ~= key then
		controls.notice = info and ("The detected app is now " .. describe_target(exe, title) .. ". Check the button, then click it again.")
			or "No app is detected now"
		return true
	end
	if not info then controls.notice = "No game detected yet"; return true end
	if (exe == "javaw.exe" or exe == "java.exe") and title == "" then
		controls.notice = "This Java window has no title to tell it apart from other Java apps. Use Ignore current game for this session instead."
		return true
	end
	if not controls.valid_rule_exe(exe) or title:find("[|=;\r\n]") then
		controls.notice = "This app's name or window title contains characters a rule cannot store. Use Ignore current game for this session instead."
		return true
	end
	if title ~= "" then
		-- The exclusion goes before the first broader rule for this executable.
		-- A more specific allow rule listed after that broader rule could not
		-- stay ahead of it, so leave the rules to the user instead.
		local broader_seen = false
		for _, rule in ipairs(controls.overrides) do
			if rule.exe == exe and rule.title ~= title then
				if rule.title == "" or title:find(rule.title, 1, true) then broader_seen = true
				elseif broader_seen and rule.enabled ~= false and rule.title:find(title, 1, true) then
					controls.notice = 'Excluding this window would override your rule for "' .. rule.title
						.. '". Adjust the rules under Per-game settings instead.'
					return true
				end
			end
		end
	end
	local existing = controls.find_editor_rule(key) or {}
	local changes = {{exe = exe, title = title, specific = true, rule = {folder = existing.folder,
		replay_seconds = existing.replay_seconds, fullscreen_only = existing.fullscreen_only, enabled = false}}}
	local turned_off = {}
	if title == "" then
		for _, rule in ipairs(controls.overrides) do
			if rule.exe == exe and rule.title ~= "" and rule.enabled ~= false then
				changes[#changes + 1] = {exe = exe, title = rule.title, rule = {folder = rule.folder,
					replay_seconds = rule.replay_seconds, fullscreen_only = rule.fullscreen_only, enabled = false}}
				turned_off[#turned_off + 1] = '"' .. rule.title .. '"'
			end
		end
	end
	if not controls.write_editor_rules(changes) then return true end
	controls.select_saved_rule(controls.settings, "")
	local rule = find_game_override(controls.match_info(info))
	if rule and rule.enabled ~= false then
		controls.notice = "Saved, but another rule still allows this window. Check Per-game settings."
		return true
	end
	local process_key = build_process_identity_key(info)
	if active_game_pid and active_process_key == process_key then deactivate_active_game() end
	if controls.last_detected and build_process_identity_key(controls.last_detected) == process_key then
		controls.last_detected = nil
	end
	controls.message = "Excluded: " .. exe
	controls.notice = "Never capturing " .. describe_target(exe, title)
		.. ". To undo, select it under Per-game settings, tick Allow this game, and click Apply."
		.. (#turned_off > 0 and (" This also turned off its title rules " .. table.concat(turned_off, ", ")
			.. "; re-allow each one the same way to restore it.") or "")
	return true
end

local function add_group(props, name, title)
	local content = obs.obs_properties_create()
	obs.obs_properties_add_group(props, name, title, obs.OBS_GROUP_NORMAL, content)
	return content
end
local function add_buttons(props, actions)
	for _, action in ipairs(actions) do
		local fn = action[3]
		obs.obs_properties_add_button(props, action[1], action[2], function(p) fn(); return controls.refresh(p) end)
	end
end
local function describe(property, text)
	if property then obs.obs_property_set_long_description(property, text) end
	return property
end
function controls.add_source_list(props, key, label, source_id)
	local list = obs.obs_properties_add_list(props, key, label, obs.OBS_COMBO_TYPE_EDITABLE, obs.OBS_COMBO_FORMAT_STRING)
	local sources = obs.obs_enum_sources()
	if sources ~= nil then
		for _, source in ipairs(sources) do
			if (obs.obs_source_get_unversioned_id(source) or "") == source_id then
				local name = obs.obs_source_get_name(source)
				obs.obs_property_list_add_string(list, name, name)
			end
		end
		obs.source_list_release(sources)
	end
	return list
end
function controls.toggle_advanced(props, property, settings)
	local group = obs.obs_properties_get(props, "group_advanced")
	if group then obs.obs_property_set_visible(group, obs.obs_data_get_bool(settings, "show_advanced")) end
	return true
end

-- Layout: what users need first (setup, status, basics) at the top; tuning and
-- free-form rules behind "Show advanced settings".
function controls.add_properties(props)
	updates.add_properties(props)
	controls.add_setup_properties(add_group(props, "group_setup", "Setup"))

	local status = add_group(props, "group_status", "Status")
	obs.obs_properties_add_text(status, "automation_status", controls.status_text(), obs.OBS_TEXT_INFO)
	add_buttons(status, {
		{"refresh_status", "Refresh status", function() end},
		{"save", "Save replay now", controls.save_replay},
		{"open", "Open last saved clip", controls.open_last},
		{"pause", "Pause automation", controls.pause},
		{"resume", "Resume / clear session ignores", controls.resume},
		{"ignore", "Ignore current game for this session", controls.ignore},
		{"never_capture", controls.never_capture_label(), controls.never_capture},
	})
	controls.update_status_controls(status)

	local basics = add_group(props, "group_basics", "Basics")
	-- The checklist follows these as they change; OBS runs script_update later.
	obs.obs_property_set_modified_callback(obs.obs_properties_add_path(basics, "output_root", "Clip folder",
		obs.OBS_PATH_DIRECTORY, "", default_output_root), controls.on_basics_changed)
	obs.obs_property_set_modified_callback(controls.add_source_list(basics, "game_capture_source", "Game Capture source",
		"game_capture"), controls.on_basics_changed)
	obs.obs_property_set_modified_callback(controls.add_source_list(basics, "game_audio_source",
		"Application Audio Capture source", "wasapi_process_output_capture"), controls.on_basics_changed)
	obs.obs_properties_add_int(basics, "default_replay_seconds", "Replay length (seconds; 0 uses the OBS profile)", 0, 86400, 1)
	describe(obs.obs_properties_add_bool(basics, "fullscreen_only", "Only activate for fullscreen games"),
		"Borderless fullscreen counts. Turn this off, or add a per-game rule, for games you play in a window.")
	obs.obs_properties_add_bool(basics, "save_sound", "Play a sound when a replay is saved")

	local games = add_group(props, "group_games", "Per-game settings")
	obs.obs_properties_add_text(games, "editor_help", "Pick a saved rule, or focus a game and click Use current game. Changes take effect when you click Apply.", obs.OBS_TEXT_INFO)
	local saved = obs.obs_properties_add_list(games, "editor_saved", "Saved game rules", obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_STRING)
	controls.fill_saved_rules(saved)
	obs.obs_property_set_modified_callback(saved, controls.on_saved_selected)
	obs.obs_properties_add_button(games, "use_current", "Use current game", function(p) controls.use_current(); return controls.refresh(p) end)
	obs.obs_properties_add_text(games, "editor_exe", "Executable", obs.OBS_TEXT_DEFAULT)
	describe(obs.obs_properties_add_text(games, "editor_title", "Window title contains (optional)", obs.OBS_TEXT_DEFAULT),
		"Use this to tell apart games that share an executable, such as javaw.exe.")
	describe(obs.obs_properties_add_text(games, "editor_folder", "Folder name (blank uses the default)", obs.OBS_TEXT_DEFAULT),
		"Blank uses the folder from a matching advanced rule, otherwise a name taken from the game.")
	describe(obs.obs_properties_add_int(games, "editor_seconds", "Replay length (seconds; 0 uses the default)", 0, 86400, 1),
		"0 uses the length from a matching advanced rule, otherwise your default replay length.")
	obs.obs_properties_add_bool(games, "editor_fullscreen", "Require fullscreen for this game")
	obs.obs_properties_add_bool(games, "editor_enabled", "Allow this game (overrides ignored apps)")
	add_buttons(games, {
		{"apply_game", "Apply game settings", function() controls.apply_editor(false) end},
		{"remove_game", "Remove this rule", function() controls.apply_editor(true) end},
	})

	local show = obs.obs_properties_add_bool(props, "show_advanced", "Show advanced settings")
	obs.obs_property_set_modified_callback(show, controls.toggle_advanced)
	local advanced_group_props = obs.obs_properties_create()
	local advanced_group = obs.obs_properties_add_group(props, "group_advanced", "Advanced", obs.OBS_GROUP_NORMAL, advanced_group_props)
	local advanced = advanced_group_props
	describe(obs.obs_properties_add_int(advanced, "fullscreen_min_coverage_percent", "Fullscreen monitor coverage (%)", 1, 100, 1),
		"How much of the monitor a window must cover to count as fullscreen. Lower to 95 if a borderless game barely misses.")
	describe(obs.obs_properties_add_int(advanced, "minimum_window_area_percent", "Minimum window size (% of monitor)", 0, 100, 1),
		"Windows smaller than this are never treated as games, even with fullscreen-only turned off.")
	describe(obs.obs_properties_add_int(advanced, "stable_poll_count", "Checks before switching games", 1, 10, 1),
		"A new window must stay in front for this many checks before capture moves to it.")
	obs.obs_properties_add_int(advanced, "poll_interval_ms", "Check interval (ms)", 500, 10000, 100)
	local priority = describe(obs.obs_properties_add_list(advanced, "match_priority", "Window match priority", obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_INT),
		"How Game Capture finds the game again when its window title changes.")
	-- Values are OBS's enum window_priority: 0 class, 1 title, 2 executable.
	obs.obs_property_list_add_int(priority, "Match title, otherwise find window of same executable", 2)
	obs.obs_property_list_add_int(priority, "Match title, otherwise find window of same type", 0)
	obs.obs_property_list_add_int(priority, "Window title must match", 1)
	obs.obs_properties_add_bool(advanced, "start_replay_buffer", "Start the buffer for a detected game")
	obs.obs_properties_add_bool(advanced, "restart_replay_buffer_on_game_change", "Restart the buffer when the game changes")
	obs.obs_properties_add_bool(advanced, "stop_replay_buffer_when_game_exits", "Stop the buffer when the game exits")
	obs.obs_properties_add_int(advanced, "game_exit_stop_delay_seconds", "Stop delay (seconds)", 0, 3600, 1)
	obs.obs_properties_add_int(advanced, "low_space_gib", "Low-space warning (GiB; 0 = off)", 0, 10000, 1)
	describe(obs.obs_properties_add_path(advanced, "fallback_root", "Fallback clip folder (optional)", obs.OBS_PATH_DIRECTORY, "", nil),
		"Used only while the clip folder is unavailable, for example when its drive is disconnected. The folder must already exist.")
	-- Short labels keep the label column narrow so checkboxes and lists in
	-- this group are not cut off; formats are in the tooltips.
	describe(obs.obs_properties_add_text(advanced, "game_rules", "Game folder names", obs.OBS_TEXT_MULTILINE),
		"One rule per line: game.exe|optional title=Folder Name. The per-game editor above is easier for most changes.")
	describe(obs.obs_properties_add_text(advanced, "game_overrides", "Advanced per-game rules", obs.OBS_TEXT_MULTILINE),
		"One rule per line: game.exe=key=value;key=value. For options the editor does not show, such as anti_cheat_hook=true or root_folder=D:\\Clips. Editor rules take priority.")
	describe(obs.obs_properties_add_text(advanced, "excluded_exes", "Ignored apps", obs.OBS_TEXT_MULTILINE),
		"One executable per line. These apps never trigger automation. Copy the exact name from the OBS log, for example mpc-hc64.exe.")
	obs.obs_property_set_visible(advanced_group, controls.settings ~= nil and obs.obs_data_get_bool(controls.settings, "show_advanced"))

	controls.add_maintenance_properties(add_group(props, "group_maintenance", "Settings and diagnostics"))
end
