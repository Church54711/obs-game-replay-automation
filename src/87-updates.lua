-- Update notices. At most once a day, Windows' own curl.exe asks GitHub for
-- the newest stable release in a hidden, low-priority process, so OBS never
-- waits on the network. Only that request leaves the PC (the User-Agent names
-- the script version); no settings, paths, or game names are sent.
pcall(ffi.cdef, [[
typedef struct {
	DWORD cb; wchar_t *lpReserved; wchar_t *lpDesktop; wchar_t *lpTitle;
	DWORD dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
	unsigned short wShowWindow, cbReserved2; unsigned char *lpReserved2;
	HANDLE hStdInput, hStdOutput, hStdError;
} REPLAY_STARTUPINFOW;
typedef struct { HANDLE hProcess, hThread; DWORD dwProcessId, dwThreadId; } REPLAY_PROCESS_INFORMATION;
BOOL CreateProcessW(const wchar_t *, wchar_t *, void *, void *, BOOL, DWORD, void *, const wchar_t *,
	REPLAY_STARTUPINFOW *, REPLAY_PROCESS_INFORMATION *);
BOOL TerminateProcess(HANDLE, UINT);
DWORD WaitForSingleObject(HANDLE, DWORD);
UINT GetSystemDirectoryW(wchar_t *, UINT);
DWORD GetTempPathW(DWORD, wchar_t *);
]])
pcall(ffi.cdef, "DWORD GetCurrentProcessId(void);")

updates.repository = "Church54711/obs-game-replay-automation"
updates.installed = "@PACKAGE_VERSION@"
-- Seconds: daily checks, a retry after a failure, the wait after OBS starts,
-- and how long curl may run before it is stopped.
updates.interval, updates.retry, updates.first_delay, updates.timeout = 86400, 21600, 60, 30

function updates.parse(text)
	local major, minor, patch = tostring(text or ""):match("^v?(%d+)%.(%d+)%.(%d+)$")
	if not major or #major > 6 or #minor > 6 or #patch > 6 then return nil end
	return { tonumber(major), tonumber(minor), tonumber(patch) }
end
function updates.is_newer(candidate, current)
	local a, b = updates.parse(candidate), updates.parse(current)
	if not a or not b then return false end
	for index = 1, 3 do
		if a[index] ~= b[index] then return a[index] > b[index] end
	end
	return false
end
function updates.available()
	return updates.latest ~= nil and updates.is_newer(updates.latest, updates.installed)
end
-- Automatic checks; "Check for updates now" works even when they are off.
function updates.enabled()
	return updates.parse(updates.installed) ~= nil and controls.settings ~= nil
		and obs.obs_data_get_bool(controls.settings, "update_checks")
end
function updates.release_url(version)
	return "https://github.com/" .. updates.repository .. "/releases/tag/v" .. version
end

-- The last answer is kept beside the preferences, so restarting OBS neither
-- repeats the request nor hides a known update.
function updates.cache_path()
	return user_store.path and (user_store.directory .. "\\update-check.json") or nil
end
function updates.load_cache()
	local now, path = os.time(), updates.cache_path()
	updates.next_at = now + updates.first_delay
	if not path or not user_store.exists(path) then return end
	local data = obs.obs_data_create_from_json_file(path)
	if not data then return end
	local latest, checked = obs.obs_data_get_string(data, "latestVersion"), obs.obs_data_get_int(data, "checkedAt")
	obs.obs_data_release(data)
	if not updates.parse(latest) or checked <= 0 then return end
	updates.latest, updates.checked_at = latest, checked
	-- A clock set backwards makes the entry look newer than now; check again.
	if checked <= now and now - checked < updates.interval then
		updates.next_at = math.max(checked + updates.interval, updates.next_at)
	end
end
function updates.save_cache()
	local path = updates.cache_path()
	if not path or not user_store.mkdir(user_store.directory) then return end
	local data = obs.obs_data_create()
	obs.obs_data_set_int(data, "schemaVersion", 1)
	obs.obs_data_set_string(data, "latestVersion", updates.latest)
	obs.obs_data_set_int(data, "checkedAt", updates.checked_at)
	obs.obs_data_save_json_safe(data, path, "tmp", "bak")
	obs.obs_data_release(data)
end

-- Win32 pieces, replaced by the behavior tests.
function updates.locations()
	local system, temp = ffi.new("wchar_t[?]", 261), ffi.new("wchar_t[?]", 261)
	local system_length = tonumber(kernel32.GetSystemDirectoryW(system, 261))
	local temp_length = tonumber(kernel32.GetTempPathW(261, temp))
	if system_length == 0 or system_length > 260 or temp_length == 0 or temp_length > 260 then return nil end
	return { system = wide_to_utf8(system), temp = wide_to_utf8(temp), pid = tonumber(kernel32.GetCurrentProcessId()) }
end
function updates.spawn(application, command_line, directory)
	local startup = ffi.new("REPLAY_STARTUPINFOW[1]")
	startup[0].cb = ffi.sizeof("REPLAY_STARTUPINFOW")
	startup[0].dwFlags = 1 -- STARTF_USESHOWWINDOW
	startup[0].wShowWindow = 0 -- SW_HIDE
	local info = ffi.new("REPLAY_PROCESS_INFORMATION[1]")
	-- No console window, and below-normal priority so a game keeps the CPU.
	local flags = bit.bor(0x08000000, 0x00004000)
	-- CreateProcessW may modify the command line, so it gets its own buffer.
	if kernel32.CreateProcessW(utf8_to_wide(application), utf8_to_wide(command_line), nil, nil, 0, flags, nil,
		utf8_to_wide(directory), startup, info) == 0 then
		return nil
	end
	kernel32.CloseHandle(info[0].hThread)
	return info[0].hProcess
end
function updates.read_output(path) return user_store.read_text(path) end
function updates.remove_output(path) kernel32.DeleteFileW(utf8_to_wide(path)) end
function updates.has_launcher() return user_store.exists(updates.launcher_path()) end

function updates.start(manual)
	if updates.process then return true end
	updates.next_at = os.time() + updates.retry
	local places = updates.locations()
	if not places then updates.start_error = "Windows did not report its system or temp folder"; return false end
	local curl = places.system .. "\\curl.exe"
	-- curl writes into the temp folder (its working directory) under an ASCII
	-- name, so a user name with any characters works. -q skips .curlrc files.
	local name = string.format("obs-game-replay-update-%d-%d.json", places.pid, math.floor(now_seconds() * 1000))
	local command = table.concat({
		"curl.exe -q --silent --fail --location --proto =https --proto-redir =https",
		"--max-time 20 --max-filesize 1048576",
		"--user-agent obs-game-replay-automation/" .. updates.installed,
		'--header "Accept: application/vnd.github+json" --header "X-GitHub-Api-Version: 2022-11-28"',
		"--output " .. name,
		"https://api.github.com/repos/" .. updates.repository .. "/releases/latest",
	}, " ")
	local handle = updates.spawn(curl, command, places.temp)
	if not handle then
		updates.start_error = "Windows could not run curl.exe from " .. places.system
		return false
	end
	updates.process = { handle = handle, output = places.temp .. name, started = now_seconds(), manual = manual }
	return true
end
-- Timers run on OBS's video thread, so nothing here waits: a stuck curl is
-- stopped, and its file is cleaned up on a later tick once it has exited.
function updates.poll()
	local process = updates.process
	if not process then return end
	local code = ffi.new("DWORD[1]", 0)
	local queried = kernel32.GetExitCodeProcess(process.handle, code) ~= 0
	local running = queried and tonumber(code[0]) == STILL_ACTIVE
	local now = now_seconds()
	if running and now - process.started < updates.timeout then return end
	if running and not process.stopped_at then
		kernel32.TerminateProcess(process.handle, 1)
		process.stopped_at = now
		return
	end
	if running and now - process.stopped_at < 10 then return end
	kernel32.CloseHandle(process.handle)
	updates.process = nil
	local text = (queried and not running and not process.stopped_at and tonumber(code[0]) == 0)
		and updates.read_output(process.output) or nil
	updates.remove_output(process.output)
	updates.finish(text, process.manual)
end
function updates.finish(text, manual)
	local latest = nil
	local data = text and obs.obs_data_create_from_json(text) or nil
	if data then
		local tag = obs.obs_data_get_string(data, "tag_name")
		if updates.parse(tag) and not obs.obs_data_get_bool(data, "draft") and not obs.obs_data_get_bool(data, "prerelease") then
			latest = (tag:gsub("^v", ""))
		end
		obs.obs_data_release(data)
	end
	local now = os.time()
	updates.failed = latest == nil
	if latest then
		updates.latest, updates.checked_at, updates.next_at = latest, now, now + updates.interval
		updates.save_cache()
		if updates.available() and updates.logged ~= latest then
			updates.logged = latest
			obs.script_log(obs.LOG_INFO, "OBS Game Replay Automation " .. latest .. " is available (installed: "
				.. updates.installed .. "): " .. updates.release_url(latest))
		end
	else
		updates.next_at = now + updates.retry
	end
	if not manual then return end
	if not latest then controls.notice = "Could not check for updates. Check your internet connection and try again later."
	elseif updates.available() then controls.notice = "Version " .. latest .. " is available; see Update available at the top."
	else controls.notice = "You have the latest version (" .. updates.installed .. ")." end
end
-- Automatic checks wait while you play, record, or stream, so starting curl
-- never costs a frame at a moment that matters.
function updates.busy()
	return active_game_pid ~= nil or obs.obs_frontend_recording_active() == true
		or obs.obs_frontend_streaming_active() == true
end
function updates.tick()
	if updates.process then updates.poll(); return end
	if updates.enabled() and updates.next_at and os.time() >= updates.next_at and not updates.busy() then
		updates.start(false)
	end
end
function updates.stop()
	local process = updates.process
	if not process then return end
	updates.process = nil
	kernel32.TerminateProcess(process.handle, 1)
	kernel32.WaitForSingleObject(process.handle, 200)
	kernel32.CloseHandle(process.handle)
	updates.remove_output(process.output)
end

-- Buttons. Button callbacks share the script's lock with its timers, so the
-- check is only started here; the timer reports the answer.
function updates.check_now()
	if not updates.parse(updates.installed) then controls.notice = "Update checks need a released build"; return end
	if not updates.start(true) then controls.notice = "Could not check for updates: " .. updates.start_error; return end
	updates.process.manual = true
	controls.notice = "Checking for updates; click Refresh status in a few seconds."
end
function updates.launcher_path()
	return (script_path() .. "Update OBS Game Replay Automation.cmd"):gsub("/", "\\")
end
function updates.open_url(url)
	local result = controls.shell.ShellExecuteW(nil, utf8_to_wide("open"), utf8_to_wide(url), nil, nil, 1)
	return tonumber(ffi.cast("intptr_t", result)) > 32
end
function updates.open_notes()
	if not updates.latest then return end
	if not updates.open_url(updates.release_url(updates.latest)) then
		controls.notice = "Windows could not open " .. updates.release_url(updates.latest)
	end
end
-- The updater waits for OBS to close, so it must outlive OBS. A launcher may
-- run OBS in a job that ends its processes with it; leave that job when the
-- job allows it, otherwise start the updater normally.
function updates.start_updater(path)
	local places = updates.locations()
	if places and not path:find("%", 1, true) then
		local startup = ffi.new("REPLAY_STARTUPINFOW[1]")
		startup[0].cb = ffi.sizeof("REPLAY_STARTUPINFOW")
		local info = ffi.new("REPLAY_PROCESS_INFORMATION[1]")
		-- cmd /c strips the outer quotes and runs the quoted path as given.
		local command = 'cmd.exe /c ""' .. path .. '""'
		-- CREATE_NEW_CONSOLE, first with CREATE_BREAKAWAY_FROM_JOB.
		for _, flags in ipairs({0x01000010, 0x00000010}) do
			if kernel32.CreateProcessW(utf8_to_wide(places.system .. "\\cmd.exe"), utf8_to_wide(command), nil, nil, 0,
				flags, nil, nil, startup, info) ~= 0 then
				kernel32.CloseHandle(info[0].hThread)
				kernel32.CloseHandle(info[0].hProcess)
				return true
			end
		end
	end
	return updates.open_url(path)
end
function updates.install()
	if not updates.has_launcher() then updates.open_notes(); return end
	controls.notice = updates.start_updater(updates.launcher_path())
		and "The updater is open. When it asks, close OBS and choose Retry."
		or "Windows could not start the updater; use Check for Updates in the Start Menu."
end

-- A group at the top of the panel, shown only while an update is available.
function updates.add_properties(props)
	local content = add_group(props, "group_update", "Update available")
	obs.obs_properties_add_text(content, "update_text", "", obs.OBS_TEXT_INFO)
	add_buttons(content, {
		{"install_update", "Install update", updates.install},
		{"update_notes", "What's new", updates.open_notes},
	})
	updates.render(props)
end
function updates.render(props)
	local group = obs.obs_properties_get(props, "group_update")
	if not group then return end
	local available = updates.available()
	obs.obs_property_set_visible(group, available)
	if not available then return end
	local launcher = updates.has_launcher()
	local text, install, notes = obs.obs_properties_get(props, "update_text"),
		obs.obs_properties_get(props, "install_update"), obs.obs_properties_get(props, "update_notes")
	if text then
		obs.obs_property_set_description(text, "Version " .. updates.latest .. " is available (you have "
			.. updates.installed .. ")." .. (launcher and " The updater asks you to close OBS, then installs it and keeps your settings."
			or " Download it from the release page."))
	end
	if install then obs.obs_property_set_visible(install, launcher) end
	if notes then obs.obs_property_set_description(notes, launcher and ("What's new in " .. updates.latest)
		or ("Open the " .. updates.latest .. " release page")) end
end
