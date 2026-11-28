-- No OBS process is loaded. Every OBS mutation is an in-memory operation.
fixture = { results = {}, now = 100, alive = {}, callback = nil }
obslua = {
    LOG_INFO = 200, LOG_WARNING = 300,
    OBS_FRONTEND_EVENT_REPLAY_BUFFER_STARTED = 1,
    OBS_FRONTEND_EVENT_REPLAY_BUFFER_STOPPED = 2,
    OBS_FRONTEND_EVENT_REPLAY_BUFFER_STOPPING = 3,
    OBS_FRONTEND_EVENT_PROFILE_CHANGING = 4,
    OBS_FRONTEND_EVENT_PROFILE_CHANGED = 5,
    OBS_FRONTEND_EVENT_REPLAY_BUFFER_SAVED = 6,
    OBS_FRONTEND_EVENT_REPLAY_BUFFER_SAVING = 7,
    script_log = function(level, message) table.insert(fixture.logs, message) end,
    obs_get_source_by_name = function(name) return fixture.sources[name] end,
    obs_source_get_unversioned_id = function(source) return source.id end,
    obs_source_release = function() end,
    obs_source_removed = function(source) return source.removed == true end,
    obs_source_get_settings = function(source) return source.settings end,
    obs_source_update = function() fixture.updates = fixture.updates + 1 end,
    obs_data_get_string = function(settings, key) return settings[key] or "" end,
    obs_data_get_int = function(settings, key) return settings[key] or 0 end,
    obs_data_get_bool = function(settings, key) return settings[key] == true end,
    obs_data_set_string = function(settings, key, value) settings[key] = value end,
    obs_data_set_int = function(settings, key, value) settings[key] = value end,
    obs_data_set_bool = function(settings, key, value) assert(type(value) == "boolean", "Expected boolean: " .. key); settings[key] = value end,
    obs_data_release = function() end,
    obs_frontend_get_profile_config = function() return fixture.profile end,
    obs_frontend_get_current_profile = function() return fixture.profile_name end,
    config_get_string = function(config, section, key) return config[section .. "." .. key] or "" end,
    config_get_int = function(config, section, key) return config[section .. "." .. key] or 0 end,
    config_get_bool = function(config, section, key) return config[section .. "." .. key] == true end,
    config_set_string = function(config, section, key, value) config[section .. "." .. key] = value end,
    config_set_int = function(config, section, key, value) config[section .. "." .. key] = value end,
    config_set_bool = function(config, section, key, value) config[section .. "." .. key] = value end,
    config_has_user_value = function(config, section, key) return config[section .. "." .. key] ~= nil end,
    config_remove_value = function(config, section, key) config[section .. "." .. key] = nil end,
    config_save = function() return fixture.config_save_result or 0 end,
    config_save_safe = function() return fixture.config_save_result or 0 end,
    obs_frontend_replay_buffer_active = function() return fixture.active end,
    obs_frontend_replay_buffer_start = function()
        fixture.starts = fixture.starts + 1
        fixture.start_seconds = fixture.profile["SimpleOutput.RecRBTime"]
        if fixture.defer_start then return end
        fixture.active = true
        fixture.output = { directory = fixture.profile["SimpleOutput.FilePath"], format = "%CCYY-%MM/%DD %hh-%mm-%ss" }
        fixture.callback(obslua.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STARTED)
    end,
    obs_frontend_replay_buffer_stop = function()
        fixture.stops = fixture.stops + 1
        fixture.callback(obslua.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STOPPING)
        if fixture.defer_stop then return end
        fixture.active = false
        fixture.callback(obslua.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STOPPED)
    end,
    obs_frontend_get_replay_buffer_output = function() return fixture.output end,
    obs_output_get_settings = function(output) return output end,
    obs_output_update = function() end,
    obs_output_release = function() end,
    timer_remove = function() end,
    timer_add = function() end,
    obs_frontend_remove_event_callback = function() end,
    obs_frontend_replay_buffer_save = function() fixture.saves = (fixture.saves or 0) + 1 end,
    obs_output_get_proc_handler = function(output) return output end,
    calldata_create = function() return {} end,
    calldata_destroy = function() end,
    calldata_string = function(data, key) return data[key] or "" end,
    proc_handler_call = function(_, name, data) data.path = fixture.saved_path; return true end,
    obs_property_set_description = function(prop, value) prop.text = value end,
}
-- A small model of OBS properties: groups, visibility, list items, callbacks.
-- Like libobs, obs_properties_get also searches inside groups.
local function add_property(props, name, kind, text, extra)
    assert(obslua.obs_properties_get(props, name) == nil, "Duplicate property: " .. name)
    local property = extra or {}
    property.name, property.kind, property.text, property.visible = name, kind, text, true
    props._order[#props._order + 1] = property
    props[name] = property
    return property
end
obslua.OBS_GROUP_NORMAL, obslua.OBS_COMBO_TYPE_LIST, obslua.OBS_COMBO_TYPE_EDITABLE = 1, 1, 2
obslua.OBS_COMBO_FORMAT_INT, obslua.OBS_COMBO_FORMAT_STRING = 1, 3
obslua.obs_properties_create = function() return { _order = {} } end
obslua.obs_properties_get = function(props, key)
    if props[key] then return props[key] end
    for _, property in ipairs(props._order or {}) do
        if property.content then
            local found = obslua.obs_properties_get(property.content, key)
            if found then return found end
        end
    end
end
obslua.obs_properties_add_group = function(props, name, text, _, content) return add_property(props, name, "group", text, { content = content }) end
obslua.obs_properties_add_text = function(props, name, text) return add_property(props, name, "text", text) end
obslua.obs_properties_add_button = function(props, name, text, callback) return add_property(props, name, "button", text, { callback = callback }) end
obslua.obs_properties_add_bool = function(props, name, text) return add_property(props, name, "bool", text) end
obslua.obs_properties_add_int = function(props, name, text, minimum, maximum) return add_property(props, name, "int", text, { minimum = minimum, maximum = maximum }) end
obslua.obs_properties_add_path = function(props, name, text) return add_property(props, name, "path", text) end
obslua.obs_properties_add_list = function(props, name, text, combo, format) return add_property(props, name, "list", text, { combo = combo, format = format, items = {} }) end
obslua.obs_property_list_add_string = function(property, label, value) table.insert(property.items, { label = label, value = value }) end
obslua.obs_property_list_add_int = function(property, label, value) table.insert(property.items, { label = label, value = value }) end
obslua.obs_property_list_clear = function(property) property.items = {} end
obslua.obs_property_set_visible = function(property, visible) property.visible = visible end
obslua.obs_property_set_modified_callback = function(property, callback) property.modified = callback end
obslua.obs_property_set_long_description = function(property, text) property.long_description = text end
-- Scenes: fixture.scene = { items = { [source name] = true } } or nil for none.
obslua.obs_frontend_get_current_scene = function() return fixture.scene end
obslua.obs_scene_from_source = function(source) return source end
obslua.obs_scene_find_source_recursive = function(scene, name) return scene.items[name] end
function script_path() return "" end
