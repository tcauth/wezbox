return function(client_module)
  local original_time = os.time
  local now, checks = 1000, 0
  os.time = function() return now end
  local function check(condition, message) assert(condition, message); checks = checks + 1 end
  local function harness(banner, shortcut_action)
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
      activate = function() h.anchor_activated = true end,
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
      perform_action = function(_, action, pane)
        if action == 'reload-configuration' or action == shortcut_action then
          h.fallback_action, h.fallback_pane = action, pane; return
        end
        assert(pane == anchor, 'Confirmation must belong to local anchor')
        if h.modal_failure then error('fixture unsupported modal') end
        h.modal, h.modals = action, (h.modals or 0) + 1
      end,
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
      action_callback = function(callback) return callback end,
      action = {InputSelector = function(value) return value end, ReloadConfiguration = 'reload-configuration'},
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
    local function load()
      config.keys = shortcut_action and {{ key = 'r', mods = 'SHIFT|CTRL', action = shortcut_action }} or nil
      dofile(client_module)(config, mock, {name = 'Work', pipe = 'test', status_command = {}})
    end
    load()
    h.reload = load
    h.shortcut = function() config.keys[#config.keys].action(window, remote) end
    h.displace = function(revision, pane)
      h.events['user-var-changed'](window, pane or anchor, 'wezbox_displaced', tostring(revision or 1))
    end
    h.choose = function(id, target) h.modal.action(target or window, anchor, id) end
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
    do
      local h = harness(true)
      h.shortcut()
      check(not h.modal and #h.requests == 0 and h.fallback_action == 'reload-configuration' and
        h.fallback_pane == h.remote, 'Healthy shortcut preserves default ReloadConfiguration without modal or claim')
      h.displace(1, h.remote)
      h.receive({request = 0, displaced = true}, h.remote)
      check(not h.state.displaced and h.detaches == 0, 'Remote OSC cannot displace or open confirmation')
      h.displace(1)
      check(h.state.displaced and h.detaches == 1 and h.anchor_activated, 'Local pushed displacement latches, detaches and activates the reason pane immediately while idle')
      check(h.right_status:find('Disconnected because another client signed in.', 1, true) and
        h.right_status:find('Ctrl+Shift+R', 1, true), 'Exact displaced reason and explicit shortcut in right status')
      check(h.last_encoded.status == 'DISPLACED', 'Connection banner receives displaced state')
      h.domain_state = 'Attached'
      h.advance(300); h.focus = false; h.tick(3600); h.focus = true; h.activate(); h.reload(); h.tick()
      check(h.state.displaced and #h.requests == 0, 'Healthy snapshots, focus, wake and reload never clear displaced latch or retry')
      h.shortcut()
      check(h.modal.title == 'Reconnect? This will disconnect the other client. Remote shells will keep running.', 'Exact confirmation warning')
      check(h.modal.choices[1].id == 'cancel' and h.modal.choices[1].label == 'Cancel', 'Cancel is the default selector choice')
      h.choose(nil); h.shortcut(); h.choose('cancel')
      check(#h.requests == 0 and h.state.displaced, 'Dismissal and cancellation never claim ownership')
      h.modal_failure = true; h.shortcut(); h.modal_failure = false
      check(not h.state.confirmation and #h.requests == 0, 'Unavailable confirmation fails closed without claims')
      h.shortcut(); h.choose('reconnect', {window_id = function() return 2 end})
      check(#h.requests == 0, 'Confirmation callback cannot target a different window')
      h.choose('reconnect')
      check(#h.requests == 1 and h.requests[1].takeover == true and not h.requests[1].restart, 'Only confirmed local callback submits takeover true')
      h.choose('reconnect'); h.shortcut(); h.advance(2)
      check(#h.requests == 1, 'Duplicate callback and shortcut cannot duplicate a pending claim')
      h.receive {request = 0, ok = true, ownershipRevision = 2}
      check(h.state.displaced and h.state.busy, 'Unrelated healthy late completion cannot clear displacement')
      h.vars.wezbox_result = 'confirmed-retained'
      h.responses['confirmed-retained'] = {request = 1, ok = true, ownershipRevision = 2}
      h.tick()
      check(not h.state.displaced and not h.state.busy, 'Correlated retained confirmed success clears displacement')
      h.displace(1)
      h.receive {request = 0, displaced = true, ownershipRevision = 1}
      check(not h.state.displaced, 'Delayed old push and reply cannot relatch after a newer confirmed success')
      h.displace(3)
      check(h.state.displaced, 'New ownership revision can displace again')
    end
    do
      local h = harness()
      h.domain_state = 'Detached'; h.activate()
      check(h.requests[1].takeover == false, 'Ordinary GUI recovery explicitly preserves ownership')
      h.receive {request = 1, ok = false, displaced = true, ownershipRevision = 1}
      h.receive {request = 1, ok = true, restarted = true}
      h.advance(100)
      check(h.state.displaced and h.attaches == 0 and #h.requests == 1, 'Displaced reply cancels pending ordinary recovery and rejects its late success')
      h.shortcut(); local old = h.modal.action
      h.reload(); old(h.window, h.anchor, 'reconnect')
      check(#h.requests == 1, 'Config reload invalidates already-open confirmation callbacks')
      h.shortcut(); old = h.modal.action
      h.displace(2); old(h.window, h.anchor, 'reconnect')
      check(#h.requests == 1, 'New displacement invalidates older confirmation callback')
      h.shortcut(); h.choose('reconnect'); h.receive {request = 2, ok = false}
      h.advance(100)
      check(h.state.displaced and not h.state.busy and #h.requests == 2, 'Failed confirmed claim stays latched with no automatic retries')
    end
    do
      local h = harness()
      h.domain_state = 'Detached'; h.activate()
      h.during_attach = function() h.displace(1) end
      h.receive {request = 1, ok = true}
      check(h.state.displaced and h.domain_state == 'Detached', 'Displacement during yielding attachment wins over its late completion')
    end
    do
      local h = harness(false, 'custom-user-action')
      h.shortcut()
      check(h.fallback_action == 'custom-user-action' and #h.config.keys == 1 and not h.modal and #h.requests == 0,
        'Healthy shortcut preserves an existing user action independent of key case and modifier order')
      h.displace(1); h.shortcut()
      check(h.modal and h.modal.choices[1].id == 'cancel' and #h.requests == 0,
        'Displaced shortcut temporarily replaces the preserved user action with local confirmation')
    end
    do
      local h = harness()
      h.vars.wezbox_displaced = '1'; h.tick()
      check(h.state.displaced and #h.requests == 0, 'Retained notification recovers a coalesced idle push without network polling')
      h.shortcut(); h.choose('reconnect'); h.advance(90)
      check(h.state.displaced and not h.state.busy and #h.requests == 1, 'Confirmed request timeout never resumes automatic claims')
    end
  end)
  os.time = original_time
  assert(ok, failure)
  return checks
end
