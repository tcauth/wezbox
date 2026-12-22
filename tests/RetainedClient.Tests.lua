return function(client_module)
  local original_time = os.time
  local now, checks = 1000, 0
  os.time = function() return now end
  local function check(condition, message) assert(condition, message); checks = checks + 1 end
  local function harness(banner)
    local h = {events = {}, saved = {}, requests = {}, frames = {}, responses = {}, focus = true,
      domain_state = 'Attached', metadata = {}, detaches = 0, attaches = 0, activations = 0,
      logs = {}, vars = {}, anchor_present = true, has_remote = true}
    if banner then h.vars.wezbox_banner, h.vars.wezbox_refresh = '1', '1' end
    local domain = {
      state = function() return h.domain_state end,
      detach = function() h.detaches = h.detaches + 1; h.domain_state = 'Detached' end,
      attach = function()
        h.attaches = h.attaches + 1
        if h.during_attach then h.during_attach() end
        if h.attach_failure then error('fixture attach failed') end
        h.domain_state = 'Attached'
      end,
    }
    local anchor = {
      pane_id = function() return 7 end,
      get_domain_name = function() return 'local' end,
      get_user_vars = function() return h.vars end,
      send_text = function(_, text)
        if h.submission_failure then error('fixture send failed') end
        h.frames[#h.frames + 1] = text
      end,
    }
    local remote = {
      pane_id = function() return 8 end,
      get_domain_name = function() return 'Work' end,
      get_metadata = function() return h.metadata end,
      activate = function() h.activations = h.activations + 1 end,
      send_text = function() error('Never send reconnect frames to a remote pane') end,
    }
    local tab = {set_title = function() end, panes = function()
      local panes = {}
      if h.anchor_present then panes[#panes + 1] = anchor end
      if h.has_remote then panes[#panes + 1] = remote end
      return panes
    end}
    local mux = {window_id = function() return 1 end, tabs = function() return {tab} end}
    local window = {
      window_id = function() return 1 end, mux_window = function() return mux end,
      is_focused = function() return h.focus end,
      set_right_status = function(_, text) h.right_status = text end,
    }
    local function copy(value)
      if not value then return nil end
      local result = {}; for k, v in pairs(value) do result[k] = v end; return result
    end
    local global = setmetatable({}, {
      -- Match WezTerm GLOBAL's value-copy semantics across yielding callbacks.
      __index = function(_, k) return copy(h.saved[k]) end,
      __newindex = function(_, k, value) h.saved[k] = copy(value) end,
    })
    local mock = {
      GLOBAL = global, on = function(name, callback) h.events[name] = callback end,
      json_parse = function(text) assert(h.responses[text], 'Malformed JSON'); return h.responses[text] end,
      json_encode = function(value)
        if value.request then h.requests[#h.requests + 1] = value end
        h.last_encoded = value
        return value.request and ('request-' .. value.request) or 'presentation'
      end,
      log_info = function(text) h.logs[#h.logs + 1] = text end,
      mux = {spawn_window = function() return tab, anchor, mux end,
        get_domain = function(name) assert(name == 'Work'); return domain end},
    }
    local config = {}
    dofile(client_module)(config, mock, {name = 'Work', pipe = 'test', status_command = {}})
    h.events['gui-startup']()
    h.receive = function(result, origin, event_window, name)
      local text = 'result-' .. #h.logs .. '-' .. tostring(result.request)
      h.responses[text] = result
      h.events['user-var-changed'](event_window or window, origin or anchor, name or 'wezbox_result', text)
      return text
    end
    h.receive {request = 0, ok = true}
    h.state = setmetatable({}, {
      __index = function(_, k) return h.saved['wezbox-test'][k] end,
      __newindex = function(_, k, value) h.saved['wezbox-test'][k] = value end,
    })
    h.state.next_retry = now
    h.tick = function(seconds)
      now = now + (seconds or 0)
      h.events['update-status'](window)
    end
    h.advance = function(seconds) for _ = 1, seconds do h.tick(1) end end
    h.activate = function() h.events['window-focus-changed'](window) end
    h.resize = function() h.events['window-resized'](window) end
    h.remote, h.anchor, h.window, h.config = remote, anchor, window, config
    return h
  end
  local ok, failure = pcall(function()
    do
      local h = harness(true)
      check(h.config.status_update_interval == 2000, 'Use bounded local status checks')
      h.tick()
      local frames, logs = #h.frames, #h.logs
      for _ = 1, 2000 do h.activate() end
      check(#h.requests == 0 and h.detaches == 0, 'Healthy focus storms never reconnect')
      check(#h.frames == frames and #h.logs == logs, 'Healthy focus storms have no IPC or diagnostic churn')
      h.resize()
      check(h.last_encoded.refresh == true and #h.requests == 0, 'Resize is presentation-only')
      h.vars.wezbox_refresh = nil
      frames = #h.frames; h.resize()
      check(#h.frames == frames, 'Old bridge never receives unsupported resize frames')
    end
    do
      local h = harness()
      h.metadata = {is_tardy = true, since_last_response_ms = 3001}
      h.activate(); h.advance(10)
      check(#h.requests == 0 and h.detaches == 0, 'Brief tardiness never tears down an attached domain')
    end
    do
      local h = harness()
      h.metadata = {is_tardy = true, since_last_response_ms = 60000}
      h.activate(); h.advance(7)
      check(#h.requests == 0, 'Persistent stall must pass observation grace')
      h.tick(1)
      check(#h.requests == 1 and not h.requests[1].restart, 'Recover stale-attached connection without replacing tunnel first')
      for _ = 1, 100 do h.activate() end
      check(#h.requests == 1 and h.state.busy, 'One pending request despite focus storms')
      h.receive {request = 1, ok = true, restarted = false}
      check(h.detaches == 1 and h.attaches == 1, 'Persistent stall can reattach domain once')
      h.advance(22)
      check(#h.requests == 1, 'Allow response grace after reattach')
      h.tick(1)
      check(#h.requests == 2 and h.requests[2].restart, 'Only persistent failure after reattach escalates to tunnel replacement')
    end
    do
      local h = harness()
      h.metadata = {is_tardy = true, since_last_response_ms = 60000}
      h.activate(); h.advance(8)
      h.metadata = {}
      h.receive {request = 1, ok = true}
      check(h.detaches == 0, 'Stall clearing while request is pending cancels destructive recovery')
    end
    do
      local h = harness()
      h.metadata = {is_tardy = true, since_last_response_ms = 60000}
      h.focus = false; h.advance(30)
      check(#h.requests == 0 and not h.state.stale_since, 'No background active retries or accumulated failure evidence')
      h.focus = true; h.activate()
      check(#h.requests == 0, 'Time backgrounded does not satisfy active observation grace')
      h.advance(8)
      check(#h.requests == 1, 'Foreground stale connection eventually recovers')
      h.focus = false
      h.receive {request = 1, ok = true}
      check(h.detaches == 0 and not h.state.busy, 'Losing focus before reply never detaches')
    end
    do
      local h = harness()
      h.metadata = {is_tardy = true, since_last_response_ms = 60000}
      h.activate(); h.advance(7); h.tick(3600)
      check(#h.requests == 0, 'Sleep-sized observation gap resets stale evidence')
      h.advance(7)
      check(#h.requests == 0, 'Resume gets network grace and fresh persistent observation')
      h.tick(1)
      check(#h.requests == 1, 'Recovery resumes after bounded post-wake grace')
    end
    do
      local h = harness()
      h.domain_state = 'Detached'; h.submission_failure = true
      h.activate()
      check(not h.state.busy and #h.requests == 1, 'Submission exception rolls back busy')
      h.submission_failure = false; h.advance(4)
      check(h.state.busy and #h.requests == 2, 'Submission failure retries after backoff')
    end
    do
      local h = harness()
      h.domain_state = 'Detached'; h.activate()
      h.advance(90)
      check(not h.state.busy, 'Unanswered request has a deadline')
      h.advance(4)
      check(#h.requests == 2 and h.state.busy, 'Deadline enables subsequent correlated retry')
      h.receive {request = 1, ok = true}
      check(h.state.busy and h.attaches == 0, 'Late old response cannot complete a newer request')
      h.vars.wezbox_result = 'retained'
      h.responses.retained = {request = 2, ok = true}
      h.tick()
      check(not h.state.busy and h.attaches == 1, 'Pending retained user variable recovers missed completion event')
    end
    do
      local h = harness()
      h.domain_state = 'Detached'; h.activate()
      h.receive({request = 1, ok = true}, h.remote)
      h.receive({request = 1, ok = true}, nil, {window_id = function() return 2 end})
      h.receive {request = 2, ok = true}
      check(h.state.busy and h.attaches == 0, 'Remote-origin, wrong-window and wrong-id replies cannot complete')
      h.during_attach = function()
        h.during_attach = nil
        h.receive {request = 1, ok = true}; h.activate()
        check(h.state.busy and h.state.completing and h.attaches == 1, 'Reentrant completion guarded during yielding attach')
      end
      h.receive {request = 1, ok = true}
      h.receive {request = 1, ok = true}
      check(h.attaches == 1 and h.activations == 1 and not h.state.busy, 'Successful attach and duplicate reply are idempotent')
    end
    for _, retained in ipairs({false, true}) do
      local h = harness()
      h.metadata = {is_tardy = true, since_last_response_ms = 60000}
      h.activate(); h.advance(8)
      check(h.state.action == 'reattach', 'Fixture has a pending domain-only request before sleep')
      now = now + 3600
      if retained then
        h.vars.wezbox_result = 'post-wake'
        h.responses['post-wake'] = {request = 1, ok = true}
        h.tick()
      else h.receive {request = 1, ok = true} end
      check(h.detaches == 0 and not h.state.busy, 'Pre-sleep completion never applies stale evidence before resume grace')
      h.advance(4)
      check(#h.requests == 1, 'Completion after resume preserves grace')
    end
    do
      local h = harness()
      h.domain_state, h.attach_failure, h.has_remote = 'Detached', true, false
      h.activate(); h.receive {request = 1, ok = true}
      h.advance(4)
      check(#h.requests == 2 and h.requests[2].restart, 'Real failed attachment escalates after backoff even if local listener accepts TCP')
      h.receive {request = 2, ok = false}
      h.advance(8)
      check(#h.requests == 3 and h.requests[3].restart, 'Helper failure preserves tunnel replacement intent')
      h.attach_failure, h.has_remote = false, true
      h.receive {request = 3, ok = true, restarted = true}
      h.tick()
      check(not h.state.attach_failures and not h.state.busy, 'Healthy recovery resets attachment-failure escalation')
    end
    do
      local h = harness()
      h.domain_state, h.attach_failure = 'Detached', true
      h.activate(); h.receive {request = 1, ok = true}
      h.advance(4); h.focus = false
      h.receive {request = 2, ok = true}
      check(h.state.attach_failures == 1, 'Skipped completion on focus loss preserves actual attachment-failure count')
    end
    do
      local h = harness()
      h.domain_state = 'Detached'; h.activate()
      h.receive {request = 1, ok = false, deferred = true}
      check(not h.state.busy and h.attaches == 0, 'Network/power deferral completes request without attach')
      h.advance(4); check(#h.requests == 1, 'Environment deferral backs off')
      h.tick(1); check(#h.requests == 2, 'Environment deferral can retry while foreground')
    end
  end)
  os.time = original_time
  assert(ok, failure)
  return checks
end
