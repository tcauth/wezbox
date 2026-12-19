return function(config, wezterm, options)
  local key = 'wezbox-' .. (options.pipe or options.name)
  local function state()
    return wezterm.GLOBAL[key] or { request = 0, next_retry = 0, backoff = 2 }
  end
  local function save(value) wezterm.GLOBAL[key] = value end
  local function remote_panes(window)
    local panes = {}
    for _, tab in ipairs(window:tabs()) do
      for _, pane in ipairs(tab:panes()) do
        if pane:get_domain_name() == options.name then table.insert(panes, pane) end
      end
    end
    return panes
  end
  local function tardy(window, milliseconds)
    for _, pane in ipairs(remote_panes(window:mux_window())) do
      local meta = pane:get_metadata() or {}
      if meta.is_tardy and (meta.since_last_response_ms or 0) > milliseconds then return true end
    end
    return false
  end
  local function focused(window)
    if options.is_focused then return options.is_focused(window) end
    return window:is_focused()
  end
  local function anchor_pane(window, id)
    for _, tab in ipairs(window:mux_window():tabs()) do
      for _, pane in ipairs(tab:panes()) do
        if pane:pane_id() == id then return pane end
      end
    end
  end

  -- Presentation frames go only to the local Connection pane and never enter
  -- the reconnect pipe. Cache them to avoid idle PTY traffic or GLOBAL churn.
  local function show_status(window, text)
    local value = state()
    if value.banner == text then return end
    local anchor = anchor_pane(window, value.anchor)
    if not anchor then return end
    -- Existing windows may reload this adapter while retaining an old bridge.
    -- Never feed display frames to that bridge's reconnect request parser.
    local vars = anchor:get_user_vars()
    if not vars or vars.wezbox_banner ~= '1' then return end
    local sent = pcall(function()
      anchor:send_text(wezterm.json_encode { status = text } .. '\r')
    end)
    if sent then
      value = state()
      value.banner = text
      save(value)
    end
  end

  config.default_domain = 'local'
  config.exit_behavior = 'Hold'
  config.status_update_interval = 2000
  wezterm.on('format-window-title', function(tab)
    local prefix = 'WezBox [' .. options.name .. ']'
    if not tab then return prefix end
    local title = tab.tab_title
    if not title or title == '' then title = tab.active_pane and tab.active_pane.title or '' end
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
    if window:window_id() ~= value.window or not value.started or
      not focused(window) or value.busy then return end
    if not force and os.time() < value.next_retry then return end
    -- A listening Dev Tunnel port is not proof of working mux traffic. A
    -- failed attach has no remote panes left to supply tardiness metadata.
    local restart = value.restart_pending == true or tardy(window, 15000)
    local anchor = anchor_pane(window, value.anchor)
    if not anchor then return end
    value.request = value.request + 1
    value.busy = true
    save(value)
    show_status(window, 'CONNECTING')
    -- This writes to the local status pane only. The C# bridge owns blocking
    -- named-pipe I/O; no pipe/file reads run in WezTerm's GUI callbacks.
    anchor:send_text(wezterm.json_encode { request = value.request, restart = restart } .. '\r')
  end

  local function receive(window, pane, name, text)
    local value = state()
    -- Remote panes can emit OSC too; only our local Connection pane may reply.
    if name ~= 'wezbox_result' or pane:pane_id() ~= value.anchor or
      window:window_id() ~= value.window or #text > 4096 then return end
    local parsed, result = pcall(wezterm.json_parse, text)
    if not parsed or type(result) ~= 'table' or result.request ~= value.request or
      value.completing or not (value.busy or not value.started) then return end
    value.started = true
    value.busy = true
    value.completing = true
    save(value)
    show_status(window, 'CONNECTING')
    local attach_failed = false
    local ok, failure = pcall(function()
      if result.inactive or (value.request > 0 and not focused(window)) then return end
      if not result.ok then error(result.error or 'Local connection helper rejected the request') end
      local domain = wezterm.mux.get_domain(options.name)
      local mux_window = window:mux_window()
      if result.restarted or tardy(window, 2000) then domain:detach() end
      if domain:state() == 'Detached' then
        -- Record only a real mux attach failure, not an inactive/helper error
        -- or a later spawn/activation error. Keep it across yielded callbacks.
        attach_failed = true
        domain:attach(mux_window)
        attach_failed = false
        local current = state()
        current.restart_pending = false
        save(current)
        local panes = remote_panes(mux_window)
        if #panes == 0 then
          local _, remote = mux_window:spawn_tab { domain = { DomainName = options.name } }
          remote:activate()
        else panes[1]:activate() end
      end
    end)
    value = state()
    if attach_failed then value.restart_pending = true end
    value.busy = false
    value.completing = false
    if ok then value.backoff = 2 else
      value.backoff = math.min(value.backoff * 2, 30)
      wezterm.log_error('Wezbox reconnect: ' .. tostring(failure))
    end
    value.next_retry = os.time() + value.backoff
    save(value)
    local attached = wezterm.mux.get_domain(options.name):state() ~= 'Detached'
    show_status(window, not ok and 'RETRYING' or (attached and 'READY' or 'OFFLINE'))
  end
  wezterm.on('user-var-changed', receive)
  wezterm.on('window-focus-changed', function(window) recover(window, true) end)
  wezterm.on('update-status', function(window)
    local value = state()
    if window:window_id() ~= value.window then return end
    -- An initial bridge event may precede gui-startup or a config reload.
    -- Recover it from the local pane's in-memory user variable, never a file.
    if not value.started then
      local anchor = anchor_pane(window, value.anchor)
      local text = anchor and anchor:get_user_vars().wezbox_result
      if text then receive(window, anchor, 'wezbox_result', text); value = state() end
    end
    local active = focused(window)
    local was_focused = value.was_focused
    if active ~= was_focused then value.was_focused = active; save(value) end
    if active and not was_focused then recover(window, true) end
    value = state() -- recover may have started an asynchronous request.
    local domain = wezterm.mux.get_domain(options.name)
    if value.started and not value.busy then
      local detached = domain:state() == 'Detached'
      local stale = tardy(window, 2000)
      show_status(window, (detached or stale) and
        (active and 'RETRYING' or 'OFFLINE') or 'READY')
    end
    -- Pinned WezTerm rearms its idle timer through this setter. It now checks
    -- only in-memory state; reconnect responses arrive as pushed GUI events.
    if domain:state() == 'Detached' then
      window:set_right_status(options.name .. ': disconnected; activate to reconnect')
      recover(window, false)
    else
      window:set_right_status('')
      -- Attached-but-tardy domains otherwise never enter the recovery path.
      -- Reading metadata is in-memory only; the bridge does all transport I/O.
      if tardy(window, 15000) then recover(window, false) end
    end
  end)
end
