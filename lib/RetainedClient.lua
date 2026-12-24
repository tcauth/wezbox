return function(config, wezterm, options)
  local key = 'wezbox-' .. (options.pipe or options.name)
  local stale_ms, observe_seconds, resume_seconds = 15000, 8, 5
  local displaced_reason = 'Disconnected because another client signed in.'
  local reconnect_warning = 'Reconnect? This will disconnect the other client. Remote shells will keep running.'
  local function state()
    return wezterm.GLOBAL[key] or { request = 0, next_retry = 0, backoff = 2 }
  end
  local function save(value) wezterm.GLOBAL[key] = value end
  local function diagnostic(event, fields)
    if wezterm.log_info then
      wezterm.log_info('Wezbox recovery [' .. options.name .. '] ' .. event .. (fields or ''))
    end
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
  local function anchor_pane(window, id)
    for _, tab in ipairs(window:mux_window():tabs()) do
      for _, pane in ipairs(tab:panes()) do
        if pane:pane_id() == id then return pane end
      end
    end
  end
  local function health(window)
    if wezterm.mux.get_domain(options.name):state() == 'Detached' then return 'detached', 0 end
    local age = 0
    for _, pane in ipairs(remote_panes(window:mux_window())) do
      local meta = pane:get_metadata() or {}
      if meta.is_tardy then age = math.max(age, meta.since_last_response_ms or 0) end
    end
    return age > stale_ms and 'stale' or 'healthy', age
  end

  -- Presentation frames stay in the local PTY; no network or pipe request.
  local function display(window, frame)
    local value = state()
    local anchor = anchor_pane(window, value.anchor)
    if not anchor then return false end
    -- Preserve compatibility with an already-running pre-banner bridge.
    local vars = anchor:get_user_vars()
    if not vars or vars.wezbox_banner ~= '1' or (frame.refresh and vars.wezbox_refresh ~= '1') then return false end
    return pcall(function() anchor:send_text(wezterm.json_encode(frame) .. '\r') end)
  end
  local function show_status(window, text)
    local value = state()
    if value.banner ~= text and display(window, { status = text }) then
      value = state(); value.banner = text; save(value)
    end
  end
  local function displace(window, revision)
    local value = state()
    if revision and revision <= (value.ownership_revision or -1) then return end
    if revision then value.ownership_revision = revision end
    value.displaced, value.started = true, true
    value.busy, value.completing, value.deadline, value.action = false, false, nil, nil
    value.confirmation, value.takeover_request = nil, nil
    value.displacement = (value.displacement or 0) + 1
    save(value)
    pcall(function() wezterm.mux.get_domain(options.name):detach() end)
    -- A failed attach can leave a local Connecting... tab behind. Make the
    -- authoritative reason visible without closing or sending input elsewhere.
    local anchor = anchor_pane(window, value.anchor)
    if anchor then pcall(function() anchor:activate() end) end
    show_status(window, 'DISPLACED')
    window:set_right_status(displaced_reason .. ' Ctrl+Shift+R: reconnect')
  end
  local function failed(window, reason)
    local value = state()
    value.busy, value.completing, value.deadline, value.action = false, false, nil, nil
    value.ignore_completion, value.takeover_request = nil, nil
    if value.displaced then save(value); show_status(window, 'DISPLACED'); return end
    if reason == 'attach' then value.attach_failures = (value.attach_failures or 0) + 1 end
    value.backoff = math.min(value.backoff * 2, 30)
    value.next_retry = os.time() + value.backoff
    save(value)
    diagnostic('request-failed', ' request=' .. value.request .. ' reason=' .. reason)
    show_status(window, focused(window) and 'RETRYING' or 'OFFLINE')
  end

  local retained = state()
  retained.confirmation, retained.confirmation_serial = nil, (retained.confirmation_serial or 0) + 1
  save(retained)
  diagnostic('adapter-loaded', ' version=power-aware-v1')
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
    value.window, value.anchor = window:window_id(), pane:pane_id()
    save(value)
  end)

  -- Confirmation is reachable only from this local key action, never an OSC.
  -- Cancel is the first/default InputSelector choice; nil selection is cancel too.
  local function confirm_takeover(window)
    local value = state()
    if window:window_id() ~= value.window or not value.displaced or value.busy or value.confirmation then return end
    local anchor = anchor_pane(window, value.anchor)
    if not anchor then return end
    local token = (value.confirmation_serial or 0) + 1
    local displacement = value.displacement
    value.confirmation_serial, value.confirmation = token, token
    save(value)
    local shown = pcall(function()
      window:perform_action(wezterm.action.InputSelector {
        title = reconnect_warning,
        choices = { { id = 'cancel', label = 'Cancel' }, { id = 'reconnect', label = 'Reconnect' } },
        action = wezterm.action_callback(function(callback_window, _, id)
          local current = state()
          if callback_window:window_id() ~= current.window or current.confirmation ~= token or
            current.displacement ~= displacement then return end
          current.confirmation = nil; save(current)
          if id ~= 'reconnect' or not current.displaced or current.busy or not focused(callback_window) then return end
          local local_anchor = anchor_pane(callback_window, current.anchor)
          if not local_anchor then return end
          current.request = current.request + 1
          current.busy, current.action, current.takeover_request = true, 'takeover', current.request
          current.deadline = os.time() + (options.response_timeout or 90)
          current.last_tick, current.ignore_completion = os.time(), nil
          save(current)
          local sent = pcall(function()
            local_anchor:send_text(wezterm.json_encode {
              request = current.request, restart = false, takeover = true,
            } .. '\r')
          end)
          if not sent then failed(callback_window, 'submission') end
        end),
      }, anchor)
    end)
    if not shown then
      value = state(); if value.confirmation == token then value.confirmation = nil; save(value) end
    end
  end
  if wezterm.action and wezterm.action_callback then
    config.keys = config.keys or {}
    local binding
    for _, candidate in ipairs(config.keys) do
      local mods, count = {}, 0
      for modifier in (candidate.mods or ''):upper():gmatch('[^|]+') do
        if not mods[modifier] then count = count + 1; mods[modifier] = true end
      end
      if (candidate.key == 'R' or candidate.key == 'r') and mods.CTRL and mods.SHIFT and count == 2 then
        binding = candidate
      end
    end
    local fallback = binding and binding.action or wezterm.action.ReloadConfiguration
    local action = wezterm.action_callback(function(window, pane)
      if state().displaced then confirm_takeover(window)
      elseif fallback then window:perform_action(fallback, pane) end
    end)
    if binding then binding.action = action
    else table.insert(config.keys, { key = 'R', mods = 'CTRL|SHIFT', action = action }) end
  end

  local function recover(window)
    local value, now = state(), os.time()
    if window:window_id() ~= value.window or not value.started or value.busy or value.displaced then return end
    local active = focused(window)
    local condition, age = health(window)
    local observed = active and condition or 'background'
    if value.observed ~= observed then
      diagnostic('state', ' from=' .. (value.observed or 'unknown') .. ' to=' .. observed)
      value.observed = observed
      save(value)
    end
    if not active or condition == 'healthy' then
      -- Time asleep or backgrounded is not evidence of persistent active failure.
      if value.stale_since or value.reattached_at then
        value.stale_since, value.reattached_at = nil, nil
        save(value)
      end
      if condition == 'healthy' and (value.backoff ~= 2 or value.attach_failures) then
        value.backoff, value.attach_failures = 2, nil; save(value)
      end
      return
    end
    -- A real mux attachment already waits through the transport timeout. Once
    -- that fails, repeating the same attach adds a minute without new evidence.
    local action = (value.attach_failures or 0) >= 1 and 'restart' or 'attach'
    if condition == 'stale' then
      if not value.stale_since then
        value.stale_since = now; save(value); return
      end
      if now - value.stale_since < observe_seconds then return end
      if value.reattached_at then
        -- Give WezTerm and the relay time to answer after a domain-only recovery.
        if now - value.reattached_at < stale_ms / 1000 + observe_seconds then return end
        action = 'restart'
      else action = 'reattach' end
    end
    if now < value.next_retry then return end
    local anchor = anchor_pane(window, value.anchor)
    if not anchor then
      if value.observed ~= 'bridge-missing' then
        diagnostic('bridge-missing'); value.observed = 'bridge-missing'; save(value)
      end
      return
    end
    value.request = value.request + 1
    value.busy, value.action = true, action
    value.deadline = now + (options.response_timeout or 90)
    save(value)
    diagnostic('request', ' request=' .. value.request .. ' action=' .. action ..
      ' condition=' .. condition .. ' response_age_ms=' .. math.floor(age))
    show_status(window, 'CONNECTING')
    local ok = pcall(function()
      -- Only the local bridge performs blocking IPC. A focus event alone never
      -- replaces a tunnel, and a single tardiness snapshot never detaches it.
      anchor:send_text(wezterm.json_encode {
        request = value.request, restart = action == 'restart', takeover = false,
      } .. '\r')
    end)
    if not ok then failed(window, 'submission') end
  end

  local function observation_gap(value, now)
    local gap = value.last_tick and now - value.last_tick or 0
    if gap > 10 or gap < 0 then
      value.stale_since, value.reattached_at = nil, nil
      value.next_retry = now + resume_seconds
      -- A result requested before suspension must not apply destructive stale
      -- evidence on resume, regardless of OSC-versus-status callback ordering.
      if value.busy and not value.completing then value.ignore_completion = true end
      diagnostic('observation-gap', ' seconds=' .. gap .. ' grace=' .. resume_seconds)
    end
    if value.last_tick ~= now then value.last_tick = now; save(value) end
  end

  local function receive(window, pane, name, text)
    local value = state()
    -- Only our local Connection pane can report ownership or complete requests.
    if pane:pane_id() ~= value.anchor or window:window_id() ~= value.window or
      type(text) ~= 'string' or #text > 4096 then return end
    if name == 'wezbox_displaced' then
      local revision = tonumber(text)
      if revision and revision >= 0 and revision == math.floor(revision) then displace(window, revision) end
      return
    end
    if name ~= 'wezbox_result' then return end
    local parsed, result = pcall(wezterm.json_parse, text)
    if not parsed or type(result) ~= 'table' then return end
    local revision = type(result.ownershipRevision) == 'number' and result.ownershipRevision or nil
    if result.displaced == true then
      -- Unsolicited ownership truth supersedes an ordinary stale request, but a
      -- revision already cleared by a confirmed success must not latch again.
      displace(window, revision); return
    end
    if result.request ~= value.request or value.completing or not (value.busy or not value.started) then return end
    local takeover = value.displaced and value.takeover_request == result.request
    if value.displaced and not takeover then return end
    if takeover and revision and revision < (value.ownership_revision or -1) then return end
    observation_gap(value, os.time())
    value.started, value.busy, value.completing = true, true, true
    local action, ignored = value.action, value.ignore_completion
    value.ignore_completion = nil
    save(value)
    local outcome = result.inactive and 'inactive' or (result.deferred and 'deferred' or 'ok')
    local attach_failed = false
    local ok = pcall(function()
      if ignored or result.inactive or result.deferred or (value.request > 0 and not focused(window)) then return end
      if not result.ok then error('Connection helper rejected the request') end
      if takeover then
        value = state()
        value.displaced, value.takeover_request = false, nil
        if revision then value.ownership_revision = revision end
        save(value)
      end
      local domain = wezterm.mux.get_domain(options.name)
      local mux_window = window:mux_window()
      local condition = health(window)
      -- A stale observation may have cleared while the helper was answering.
      if result.restarted or (action == 'reattach' and condition == 'stale') then
        diagnostic('detach', ' request=' .. value.request .. ' reason=' ..
          (result.restarted and 'tunnel-replaced' or 'persistent-active-stall'))
        domain:detach()
      end
      if domain:state() == 'Detached' then
        -- Do not count later spawn/activation failures as transport failures.
        attach_failed = true
        domain:attach(mux_window)
        attach_failed = false
        if state().displaced then domain:detach(); return end
        local panes = remote_panes(mux_window)
        if #panes == 0 then
          local _, remote = mux_window:spawn_tab { domain = { DomainName = options.name } }
          remote:activate()
        else panes[1]:activate() end
        -- If this new attachment also stalls, allow eventual tunnel escalation.
        value = state(); value.reattached_at = os.time(); value.stale_since = os.time(); save(value)
      end
    end)
    if not ok then failed(window, attach_failed and 'attach' or (result.ok and 'completion' or 'helper')); return end
    value = state()
    if value.displaced then
      value.busy, value.completing, value.deadline, value.takeover_request = false, false, nil, nil
      save(value); show_status(window, 'DISPLACED'); return
    end
    value.busy, value.completing, value.deadline, value.action = false, false, nil, nil
    value.backoff = 2
    value.next_retry = math.max(value.next_retry, os.time() + ((result.deferred or ignored) and resume_seconds or value.backoff))
    save(value)
    diagnostic('complete', ' request=' .. value.request .. ' outcome=' .. outcome)
    local condition = health(window)
    show_status(window, condition == 'healthy' and 'READY' or (focused(window) and 'RETRYING' or 'OFFLINE'))
  end

  local function observe(window)
    local value, now = state(), os.time()
    if window:window_id() ~= value.window then return end
    local anchor = anchor_pane(window, value.anchor)
    local vars = anchor and anchor:get_user_vars()
    if vars and vars.wezbox_displaced then
      receive(window, anchor, 'wezbox_displaced', vars.wezbox_displaced)
      value = state()
    end
    if value.displaced and value.busy and vars and vars.wezbox_result then
      receive(window, anchor, 'wezbox_result', vars.wezbox_result); value = state()
    end
    if value.displaced then
      if value.busy and value.deadline and now >= value.deadline then failed(window, 'deadline') end
      show_status(window, 'DISPLACED')
      window:set_right_status(displaced_reason .. ' Ctrl+Shift+R: reconnect')
      return
    end
    observation_gap(value, now)
    -- A hot reload may inherit an outstanding request from the old adapter.
    if value.busy and not value.completing and not value.deadline then
      value.deadline = now + (options.response_timeout or 90); save(value)
    end
    -- Events can be coalesced during startup/reload. Reconcile retained responses
    -- while a request is pending as well, without any disk or pipe polling.
    if not value.started or (value.busy and not value.completing) then
      local anchor = anchor_pane(window, value.anchor)
      local vars = anchor and anchor:get_user_vars()
      local text = vars and vars.wezbox_result
      if text then receive(window, anchor, 'wezbox_result', text); value = state() end
    end
    if value.busy and not value.completing and value.deadline and now >= value.deadline then
      failed(window, 'deadline')
    end
    recover(window)
    value = state()
    local condition = health(window)
    if value.started and not value.busy then
      show_status(window, condition == 'healthy' and 'READY' or (focused(window) and 'RETRYING' or 'OFFLINE'))
    end
    -- Pinned WezTerm rearms its idle timer through this setter. Work here stays
    -- local and in-memory; no keepalive traffic or sleep-prevention requests.
    window:set_right_status(condition == 'healthy' and '' or
      (options.name .. (focused(window) and ': recovering connection' or ': offline; activate to reconnect')))
  end
  wezterm.on('user-var-changed', receive)
  wezterm.on('window-focus-changed', observe)
  wezterm.on('update-status', observe)
  wezterm.on('window-resized', function(window) display(window, { refresh = true }) end)
end
