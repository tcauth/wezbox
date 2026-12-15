return function(config, wezterm, options)
  local function warn(window, message)
    window:toast_notification('WezBox paste image', message, nil, 5000)
  end
  config.keys = config.keys or {}
  table.insert(config.keys, {
    key = 'v', mods = 'CTRL|SHIFT|ALT',
    action = wezterm.action_callback(function(window, pane)
      if pane:get_domain_name() ~= options.name then
        warn(window, 'Select a remote WezBox agent pane before pasting an image.')
        return
      end
      local domain = wezterm.mux.get_domain(options.name)
      local meta = pane:get_metadata() or {}
      if not domain or domain:state() ~= 'Attached' or meta.is_tardy then
        warn(window, 'Reconnect before pasting an image.')
        return
      end
      local args = {}
      for _, arg in ipairs(options.command) do table.insert(args, arg) end
      table.insert(args, '-PaneId')
      table.insert(args, tostring(pane:pane_id()))
      local tab = window:mux_window():spawn_tab {
        domain = { DomainName = 'local' }, args = args,
      }
      tab:set_title('Paste image')
    end),
  })
end
