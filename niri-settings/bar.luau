--!nonstrict
local pending = 0

local ICONS = {
  ["settings"] = true,
  ["settings-2"] = true,
  ["settings-cog"] = true,
  ["adjustments-horizontal"] = true,
  ["adjustments-cog"] = true,
  ["tool"] = true,
  ["tools"] = true,
  ["layout-dashboard"] = true,
  ["sliders-horizontal"] = true,
  ["keyboard"] = true,
}

local function display()
  local value = noctalia.getConfig and noctalia.getConfig("display")
  if value == "icon_text" or value == "text" then return value end
  return "icon"
end

local function icon()
  local value = noctalia.getConfig and noctalia.getConfig("icon")
  return ICONS[value] and value or "adjustments-horizontal"
end

local function refresh()
  local text = pending > 0 and
    ("Niri Settings: " .. pending .. (pending == 1 and " unsaved change" or " unsaved changes")) or
    "Open Niri Settings"
  barWidget.setTooltip(text)
  local mode = display()
  if barWidget.isVertical and barWidget.isVertical() then mode = "icon" end
  local accent = pending > 0 and "primary" or nil
  local children = {}
  if mode ~= "text" then
    table.insert(children, ui.glyph({ name = icon(), color = accent }))
  end
  if mode ~= "icon" then
    table.insert(children, ui.label({ text = "Niri Settings", color = mode == "text" and accent or nil }))
  end
  barWidget.render(ui.row({ gap = 6, align = "center" }, children))
end

function update()
  refresh()
end

function onClick()
  noctalia.togglePanel("zayaan/niri-settings:main")
end

function onExit()
  pending = 0
end

if noctalia.state and noctalia.state.watch then
  noctalia.state.watch("niri-settings.pending", function(value)
    pending = tonumber(value) or 0
    refresh()
  end)
end

refresh()
