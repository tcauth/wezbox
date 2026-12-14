return function(client_module)
  local events, saved, requests = {}, {}, {}
  local status_calls, global_writes, attaches, focus = 0, 0, 0, false
  local domain_state = 'Attached'
  local global = setmetatable({}, {
    __index = function(_, k) return saved[k] end,
    __newindex = function(_, k, v) global_writes = global_writes + 1; saved[k] = v end,
  })
  local result = { request = 0, ok = true }
  local original_open, original_remove, original_rename = io.open, os.remove, os.rename
  local domain = {
    state = function() return domain_state end,
    detach = function() domain_state = 'Detached' end,
    attach = function() attaches = attaches + 1; domain_state = 'Attached' end,
  }
  local pane = {
    pane_id = function() return 7 end,
    get_domain_name = function() return 'Work' end,
    get_metadata = function() return {} end,
    activate = function() end,
  }
  local tab = { set_title = function() end, panes = function() return {pane} end }
  local mux = { window_id = function() return 1 end, tabs = function() return {tab} end }
  local window = {
    window_id = function() return 1 end,
    mux_window = function() return mux end,
    is_focused = function() return focus end,
    set_right_status = function() status_calls = status_calls + 1 end,
  }
  local wezterm = {
    GLOBAL = global,
    on = function(k, v) events[k] = v end,
    json_parse = function() return result end,
    json_encode = function(value) requests[#requests + 1] = value; return '{}' end,
    log_error = function(message) error(message) end,
    mux = {
      spawn_window = function() return tab, pane, mux end,
      get_domain = function() return domain end,
    },
  }
  local ok, failure = pcall(function()
    io.open = function(path, mode)
      assert(path == 'result' or path == 'request.new', 'No presence heartbeat reads')
      return { read = function() return '{}' end, write = function() end, close = function() end }
    end
    os.remove = function() return true end
    os.rename = function() return true end
    local config = {}
    dofile(client_module)(config, wezterm, { name = 'Work', request = 'request', result = 'result' })
    assert(config.status_update_interval == 2000, 'Periodic status is limited to two seconds')
    events['gui-startup']()
    events['update-status'](window)
    local writes = global_writes
    for _ = 1, 2000 do events['update-status'](window) end
    assert(global_writes == writes, 'Connected idle ticks never rewrite GLOBAL state')
    assert(#requests == 0 and attaches == 0, 'Idle windows do not reconnect')
    assert(status_calls == 2001, 'Pinned WezTerm idle status timer stays armed')
    focus = true
    domain_state = 'Detached'
    events['window-focus-changed'](window)
    for _ = 1, 100 do events['window-focus-changed'](window) end
    assert(#requests == 1, 'Focus storms have one outstanding reconnect request')
    result = { request = 1, ok = true }
    events['update-status'](window)
    assert(attaches == 1, 'Idle timer consumes asynchronous reconnect result')
    for _ = 1, 100 do events['update-status'](window) end
    assert(attaches == 1, 'A completed request is attached only once')
  end)
  io.open, os.remove, os.rename = original_open, original_remove, original_rename
  assert(ok, failure)
end
