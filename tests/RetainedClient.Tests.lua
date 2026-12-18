return function(client_module)
  local events, saved, requests, sent, responses, banners = {}, {}, {}, {}, {}, {}
  local status_calls, global_writes, attaches, detaches, activations = 0, 0, 0, 0, 0
  local focus, domain_state = false, 'Attached'
  local during_attach
  local global = setmetatable({}, {
    -- GLOBAL transfers copies, not references. Match WezTerm so callbacks
    -- cannot accidentally rely on a previously-read table staying current.
    __index = function(_, k)
      if not saved[k] then return nil end
      local copy = {}; for field, value in pairs(saved[k]) do copy[field] = value end; return copy
    end,
    __newindex = function(_, k, v)
      global_writes = global_writes + 1
      local copy = {}; for field, value in pairs(v) do copy[field] = value end; saved[k] = copy
    end,
  })
  local original_open, original_remove, original_rename = io.open, os.remove, os.rename
  local domain = {
    state = function() return domain_state end,
    detach = function() detaches = detaches + 1; domain_state = 'Detached' end,
    attach = function()
      attaches = attaches + 1
      if during_attach then during_attach() end
      domain_state = 'Attached'
    end,
  }
  local anchor = {
    pane_id = function() return 7 end,
    get_domain_name = function() return 'local' end,
    get_user_vars = function() return { wezbox_result = 'initial', wezbox_banner = '1' } end,
    send_text = function(_, text)
      if not text:match('^banner:') then sent[#sent + 1] = text end
    end,
  }
  local remote = {
    pane_id = function() return 8 end,
    get_domain_name = function() return 'Work' end,
    get_metadata = function() return {} end,
    activate = function() activations = activations + 1 end,
    send_text = function() error('Reconnect frames must never be sent to a remote pane') end,
  }
  local tab = { set_title = function() end, panes = function() return {anchor, remote} end }
  local mux = { window_id = function() return 1 end, tabs = function() return {tab} end }
  local window = {
    window_id = function() return 1 end,
    mux_window = function() return mux end,
    is_focused = function() return focus end,
    set_right_status = function() status_calls = status_calls + 1 end,
  }
  local other_window = { window_id = function() return 2 end }
  local wezterm = {
    GLOBAL = global,
    on = function(k, v) events[k] = v end,
    json_parse = function(text)
      assert(responses[text], 'Malformed JSON')
      return responses[text]
    end,
    json_encode = function(value)
      if value.status then banners[#banners + 1] = value.status; return 'banner:' .. value.status end
      requests[#requests + 1] = { request = value.request, restart = value.restart }
      return 'encoded-request-' .. value.request
    end,
    log_error = function(message) error(message) end,
    mux = {
      spawn_window = function() return tab, anchor, mux end,
      get_domain = function(name) assert(name == 'Work'); return domain end,
    },
  }
  local function receive(pane, text, event_window, name)
    events['user-var-changed'](event_window or window, pane, name or 'wezbox_result', text)
  end
  local function shared() return saved['wezbox-test-pipe'] end
  local ok, failure = pcall(function()
    io.open = function() error('GUI callbacks must never open files or named pipes') end
    os.remove = function() error('GUI callbacks must never remove shared-state files') end
    os.rename = function() error('GUI callbacks must never rename shared-state files') end
    local config = {}
    dofile(client_module)(config, wezterm, {
      name = 'Work', pipe = 'test-pipe', status_command = { 'test-bridge' },
    })
    assert(config.status_update_interval == 2000, 'Periodic status is limited to two seconds')
    assert(type(events['user-var-changed']) == 'function', 'Bridge results use pushed user-variable events')
    events['gui-startup']()
    assert(shared().anchor == 7 and shared().window == 1, 'Startup retains the local Connection pane identity')

    responses.initial = { request = 0, ok = true }
    receive(remote, 'initial')
    assert(not shared().started, 'A remote pane cannot spoof the initial bridge response')
    receive(anchor, 'initial')
    assert(shared().started and not shared().busy, 'Initial pushed hello response starts the retained client')
    assert(#requests == 0 and attaches == 0, 'Initial response needs no polling request or redundant attach')
    assert(banners[#banners] == 'READY', 'An attached domain reports READY after the hello result')
    local idle_banners = #banners
    events['update-status'](window)
    local writes = global_writes
    for _ = 1, 2000 do events['update-status'](window) end
    assert(global_writes == writes, 'Connected idle ticks never rewrite GLOBAL state')
    assert(#requests == 0 and attaches == 0 and detaches == 0, 'Idle windows do not reconnect')
    assert(status_calls == 2001, 'Pinned WezTerm idle status timer stays armed')
    assert(#banners == idle_banners, 'Connected idle ticks never resend a banner')

    focus = true
    domain_state = 'Detached'
    events['window-focus-changed'](window)
    for _ = 1, 100 do events['window-focus-changed'](window) end
    assert(#requests == 1 and #sent == 1, 'Focus storms have one outstanding reconnect request')
    assert(requests[1].request == 1 and requests[1].restart == false, 'Focus sends the next request without needless restart')
    assert(sent[1] == 'encoded-request-1\r', 'Requests submit through local Connection pane stdin with a carriage return')
    assert(shared().busy and attaches == 0, 'Sending a request does not synchronously attach')
    assert(banners[#banners] == 'CONNECTING', 'Pending recovery displays CONNECTING, not premature READY')
    for _ = 1, 100 do events['update-status'](window) end
    assert(shared().busy and #requests == 1 and attaches == 0, 'Status ticks do not poll a pending asynchronous result')

    responses.valid = { request = 1, ok = true }
    responses.wrong = { request = 2, ok = true }
    writes = global_writes
    receive(remote, 'valid')
    receive(anchor, 'wrong')
    receive(anchor, 'valid', other_window)
    receive(anchor, 'valid', window, 'unrelated_variable')
    receive(anchor, string.rep('x', 4097))
    receive(anchor, 'malformed')
    receive(anchor, 'initial')
    assert(global_writes == writes, 'Spoofed, malformed, oversized and mismatched responses never mutate shared state')
    assert(shared().busy and attaches == 0, 'Wrong request id and remote-origin result cannot complete the pending request')
    during_attach = function()
      -- Real domain attachment may yield to another GUI callback. Re-enter
      -- while still Detached, but bound the mock even if the guard regresses.
      during_attach = nil
      local attaching_writes = global_writes
      receive(anchor, 'valid')
      events['window-focus-changed'](window)
      assert(shared().busy and shared().completing, 'Attachment keeps both in-flight guards until asynchronous completion')
      assert(global_writes == attaching_writes and #requests == 1 and attaches == 1,
        'A duplicate result and focus callback during attach do not re-enter completion or reconnect')
    end
    receive(anchor, 'valid')
    assert(not shared().busy and not shared().completing and attaches == 1 and activations == 1,
      'A valid pushed result clears both guards, attaches and activates exactly once')
    writes = global_writes
    receive(anchor, 'valid')
    receive(anchor, 'initial')
    for _ = 1, 100 do events['update-status'](window) end
    assert(attaches == 1 and activations == 1 and #requests == 1, 'Duplicate results and idle ticks never repeat the attach')
    assert(global_writes == writes, 'Completed-request duplicates and connected idle ticks have no GLOBAL churn')
    assert(status_calls == 2201, 'Every owned-window status tick rearms the pinned WezTerm idle timer')
    events['update-status'](other_window)
    assert(status_calls == 2201, 'Unrelated windows do not own the retained client status timer')
    assert(banners[#banners] == 'READY', 'Actual successful attachment reports READY')
    domain_state = 'Detached'
    focus = false
    events['update-status'](window)
    assert(banners[#banners] == 'OFFLINE', 'Unfocused detached domain reports OFFLINE')
    local offline_banners = #banners
    events['update-status'](window)
    assert(#banners == offline_banners, 'Repeated offline observations do not resend the banner')
    focus = true
    events['window-focus-changed'](window)
    responses.failed = { request = 2, ok = false, error = 'detailed synthetic failure' }
    wezterm.log_error = function(message) assert(message:match('detailed synthetic failure')) end
    receive(anchor, 'failed')
    assert(banners[#banners] == 'RETRYING', 'Failed recovery reports RETRYING without displaying diagnostic text')
    assert(shared().backoff == 4 and not shared().busy, 'Banner updates preserve the existing failure backoff')
    focus = false
    events['update-status'](window)
    focus = true
    events['update-status'](window)
    assert(shared().busy and banners[#banners] == 'CONNECTING',
      'Focus-triggered asynchronous recovery is not overwritten by an idle snapshot')
    local original_send = anchor.send_text
    anchor.send_text = function(_, text)
      if text:match('^banner:') then error('Synthetic presentation-only send failure') end
      return original_send(anchor, text)
    end
    responses.third = { request = 3, ok = true }
    receive(anchor, 'third')
    assert(not shared().busy and not shared().completing and attaches == 2,
      'A presentation-only send failure cannot strand reconnect completion')
    anchor.send_text = original_send
    anchor.get_user_vars = function() return { wezbox_result = 'initial' } end
    local legacy_banners = #banners
    local value = shared(); value.banner = nil; saved['wezbox-test-pipe'] = value
    events['update-status'](window)
    assert(#banners == legacy_banners, 'Reloaded adapter sends no display frames to an existing legacy bridge')
  end)
  io.open, os.remove, os.rename = original_open, original_remove, original_rename
  assert(ok, failure)
end
