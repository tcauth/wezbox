return function(module)
  local callback, spawned, title, warnings = nil, {}, nil, {}
  local attached, tardy, name = 'Attached', false, 'Work'
  local wezterm = {
    action_callback = function(fn) callback = fn; return fn end,
    mux = { get_domain = function(domain)
      assert(domain == 'Work')
      return { state = function() return attached end }
    end },
  }
  local window = {
    toast_notification = function(_, _, message) table.insert(warnings, message) end,
    mux_window = function() return {
      spawn_tab = function(_, options)
        table.insert(spawned, options)
        return { set_title = function(_, value) title = value end }
      end,
    } end,
  }
  local pane = {
    get_domain_name = function() return name end,
    get_metadata = function() return { is_tardy = tardy } end,
    pane_id = function() return 42 end,
    send_text = function() error('Shortcut must never send commands to the agent') end,
  }
  local command = { 'pwsh.exe', '-STA', '-File', 'paste.ps1', '-ProfilePath', 'Work.json' }
  local existing = { key = 'x', mods = 'ALT' }
  local config = { keys = { existing } }
  dofile(module)(config, wezterm, { name = 'Work', command = command })
  assert(#config.keys == 2 and config.keys[1] == existing, 'Preserve existing key bindings')
  assert(config.keys[2].key == 'v' and config.keys[2].mods == 'CTRL|SHIFT|ALT', 'Dedicated image shortcut')
  callback(window, pane)
  assert(#spawned == 1 and spawned[1].domain.DomainName == 'local', 'Clipboard helper always runs on laptop')
  assert(spawned[1].args[7] == '-PaneId' and spawned[1].args[8] == '42', 'Pin original target pane identity')
  assert(#command == 6 and title == 'Paste image', 'Do not mutate configured command')
  callback(window, pane)
  assert(#spawned[2].args == 8, 'Repeated shortcut does not append duplicate arguments')
  name = 'local'; callback(window, pane)
  name = 'Other'; callback(window, pane)
  name = 'Work'; attached = 'Detached'; callback(window, pane)
  attached = 'Attached'; tardy = true; callback(window, pane)
  assert(#spawned == 2 and #warnings == 4, 'Reject local, wrong-profile, detached and unresponsive panes')
end
