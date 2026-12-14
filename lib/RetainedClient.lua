return function(config, wezterm, options)
  local function read_json(path)
    local file = io.open(path, 'rb')
    if not file then return nil end
    local content = file:read('*a')
    file:close()
    local ok, value = pcall(wezterm.json_parse, content)
    if ok then return value end
  end
  local key = 'wezbox-' .. options.request
  local function state()
    return wezterm.GLOBAL[key] or { request = 0, next_retry = 0, backoff = 2 }
  end
  local function save(value)
    wezterm.GLOBAL[key] = value
  end
  local function remote_panes(window)
    local panes = {}
    for _, tab in ipairs(window:tabs()) do
      for _, pane in ipairs(tab:panes()) do
        if pane:get_domain_name() == options.name then table.insert(panes, pane) end
      end
    end
    return panes
  end
  local function focused(window)
    if options.is_focused then return options.is_focused(window) end
    return window:is_focused()
  end

  config.default_domain = 'local'
  config.exit_behavior = 'Hold'
  config.status_update_interval = 2000
  wezterm.on('format-window-title', function(tab)
    local prefix = 'WezBox [' .. options.name .. ']'
    if not tab then return prefix end
    local title = tab.tab_title
    if not title or title == '' then
      title = tab.active_pane and tab.active_pane.title or ''
    end
    if title == '' then return prefix end
    return prefix .. ' — ' .. title
  end)
  wezterm.on('gui-startup', function()
    local tab, pane, window = wezterm.mux.spawn_window {
      domain = { DomainName = 'local' }, args = options.status_command,
    }
    tab:set_title('Connection')
    local value = state()
    value.window = window:window_id()
    value.anchor = pane:pane_id()
    save(value)
  end)

  local function recover(window, force)
    local value = state()
    if window:window_id() ~= value.window or not focused(window) or value.busy then return end
    if not force and os.time() < value.next_retry then return end
    local restart = false
    for _, pane in ipairs(remote_panes(window:mux_window())) do
      local meta = pane:get_metadata() or {}
      if meta.is_tardy and (meta.since_last_response_ms or 0) > 15000 then restart = true end
    end
    value.request = value.request + 1
    local file = assert(io.open(options.request .. '.new', 'wb'))
    file:write(wezterm.json_encode { request = value.request, restart = restart })
    file:close()
    -- The connector only reads this file; it is replaced before recording the new request.
    os.remove(options.request)
    assert(os.rename(options.request .. '.new', options.request))
    value.busy = true
    save(value)
  end

  wezterm.on('window-focus-changed', function(window)
    recover(window, true)
  end)
  wezterm.on('update-status', function(window)
    local value = state()
    if window:window_id() ~= value.window then return end
    local domain = wezterm.mux.get_domain(options.name)
    local mux_window = window:mux_window()
    local result = read_json(options.result)
    if result and result.request == value.request and (value.busy or not value.started) then
      value.started = true
      save(value)
      local ok, failure = pcall(function()
        if result.inactive or (value.request > 0 and not focused(window)) then return end
        if not result.ok then error(result.error) end
        local tardy = false
        for _, pane in ipairs(remote_panes(mux_window)) do
          local meta = pane:get_metadata() or {}
          if meta.is_tardy and (meta.since_last_response_ms or 0) > 2000 then tardy = true end
        end
        if result.restarted or tardy then domain:detach() end
        if domain:state() == 'Detached' then
          domain:attach(mux_window)
          local panes = remote_panes(mux_window)
          if #panes == 0 then
            local _, pane = mux_window:spawn_tab { domain = { DomainName = options.name } }
            pane:activate()
          else
            panes[1]:activate()
          end
        end
      end)
      value = state()
      value.busy = false
      if ok then value.backoff = 2 else
        value.backoff = math.min(value.backoff * 2, 30)
        wezterm.log_error('Wezbox reconnect: ' .. tostring(failure))
      end
      value.next_retry = os.time() + value.backoff
      save(value)
    end
    local active = focused(window)
    local was_focused = value.was_focused
    if active ~= was_focused then
      value.was_focused = active
      save(value)
    end
    if active and not was_focused then recover(window, true) end
    -- The pinned WezTerm rearms idle status timers through this setter, even
    -- when the string is unchanged. Keep it; gate expensive work separately.
    if domain:state() == 'Detached' then
      window:set_right_status(options.name .. ': disconnected; activate to reconnect')
      recover(window, false)
    else
      window:set_right_status('')
    end
  end)
end
