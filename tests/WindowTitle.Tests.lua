return function(client_module)
  for _, name in ipairs { 'Work', 'Other-Box' } do
    local events = {}
    local wezterm = {
      on = function(event, handler) events[event] = handler end,
    }
    local config = {}
    dofile(client_module)(config, wezterm, { name = name, request = 'unused' })
    local format = assert(events['format-window-title'], 'Window title handler is registered')
    local prefix = 'WezBox [' .. name .. ']'
    assert(format(nil) == prefix, 'Missing tab retains profile name')
    assert(format({}) == prefix, 'Missing pane retains profile name')
    assert(format({ tab_title = '', active_pane = { title = '' } }) == prefix,
      'Empty title has no trailing separator')
    assert(format({ tab_title = '', active_pane = { title = 'PowerShell' } }) ==
      prefix .. ' — PowerShell', 'Default tab uses active pane title')
    assert(format({ active_pane = { title = 'Build output' } }) == prefix .. ' — Build output',
      'Pane title is used when tab title is missing')
    assert(format({ tab_title = 'Connection', active_pane = { title = 'pwsh.exe' } }) ==
      prefix .. ' — Connection', 'Connection tab keeps profile name')
    assert(format({ tab_title = 'Tests', active_pane = { title = 'pwsh.exe' } }) ==
      prefix .. ' — Tests', 'Explicit tab title takes precedence over pane title')
  end
end
