--!nonstrict
-- Shared building blocks for the Niri Settings panel.
local M = {}

M.MUTED = "on_surface_variant"
M.FONT = { tiny = 10, caption = 11, small = 12, body = 13, item = 14, large = 16, title = 18 }
M.GLYPH = { small = 14, body = 16, large = 18, row = 20, empty = 32 }
M.RADIUS = { sm = 6, md = 10, lg = 12 }
M.CARD_BORDER, M.CARD_BORDER_WIDTH = "outline_variant", 1

function M.label(text, props)
  props = props or {}
  props.text = text
  props.fontSize = props.fontSize or M.FONT.body
  return ui.label(props)
end

function M.muted(text, props)
  props = props or {}
  props.color = props.color or M.MUTED
  props.fontSize = props.fontSize or M.FONT.small
  return M.label(text, props)
end

function M.badge(text, color, key)
  return ui.row({ key = key, paddingH = 8, paddingV = 2, radius = M.RADIUS.md,
                  fill = (color or "primary") .. "/0.18", align = "center" }, {
    ui.label({ text = text, fontSize = M.FONT.caption, color = color or "primary", fontWeight = "bold" }),
  })
end

function M.card(props, children)
  props = props or {}
  props.padding = props.padding or 12
  props.gap = props.gap or 8
  props.fill = props.fill or "surface_container"
  props.border = props.border or M.CARD_BORDER
  props.borderWidth = props.borderWidth or M.CARD_BORDER_WIDTH
  props.radius = props.radius or M.RADIUS.lg
  return ui.column(props, children)
end

function M.iconButton(glyph, tooltip, onClick, enabled, key)
  return ui.button({ key = key, glyph = glyph, variant = "ghost", controlSize = "sm", tooltip = tooltip,
                     enabled = enabled ~= false, onClick = onClick })
end

function M.button(text, props)
  props = props or {}
  props.text = text
  props.variant = props.variant or "outline"
  props.controlSize = props.controlSize or "sm"
  return ui.button(props)
end

function M.section(text, key)
  return ui.label({ key = key or ("section-" .. text), text = text, fontSize = M.FONT.small,
                    fontWeight = "bold", color = M.MUTED })
end

function M.notice(text, kind, onDismiss, key)
  local color = kind == "error" and "error" or kind == "warning" and "tertiary" or "primary"
  local glyph = kind == "error" and "alert-circle" or kind == "warning" and "alert-triangle" or "info-circle"
  local children = {
    ui.glyph({ name = glyph, size = M.GLYPH.body, color = color }),
    ui.label({ text = text, fontSize = M.FONT.small, flexGrow = 1, maxLines = 8 }),
  }
  if onDismiss then
    table.insert(children, ui.button({ key = (key or "notice") .. ":dismiss", glyph = "x", variant = "ghost",
                                       controlSize = "sm", tooltip = "Dismiss", onClick = onDismiss }))
  end
  return ui.row({ key = key or ("notice-" .. text), gap = 8, align = "center", padding = 10,
                  radius = M.RADIUS.md, fill = color .. "/0.12" }, children)
end

function M.empty(text, glyph)
  return ui.column({ key = "empty", align = "center", gap = 8, paddingV = 32 }, {
    ui.glyph({ name = glyph or "mood-empty", size = M.GLYPH.empty, color = M.MUTED }),
    M.muted(text, { fontSize = M.FONT.body, textAlign = "center" }),
  })
end

function M.loading(text)
  return M.empty(text or "Loading…", "loader")
end

function M.optionRow(key, label, control, tooltip)
  return ui.row({ key = key, gap = 8, align = "center", tooltip = tooltip }, {
    ui.label({ text = label, fontSize = M.FONT.body, flexGrow = 1 }),
    control,
  })
end

function M.confirmButton(ctx, props, action)
  local armed = ctx.view.confirm == props.key
  return ui.button({ key = props.key, text = armed and (props.armedText or ("Confirm " .. props.text)) or props.text,
                     glyph = props.glyph, variant = armed and "destructive" or (props.variant or "outline"),
                     controlSize = props.controlSize or "sm", enabled = props.enabled, tooltip = props.tooltip,
                     onClick = function()
                       if props.check and not props.check() then return end
                       if not armed then
                         ctx.view.confirm = props.key
                         ctx.render()
                         return
                       end
                       ctx.view.confirm = nil
                       action()
                     end })
end

function M.header(ctx, title, subtitle, actions)
  local left = {}
  if ctx.canGoBack() then
    table.insert(left, ui.button({ key = "back", glyph = "arrow-left", variant = "ghost",
                                   tooltip = "Back (Alt+Left)", onClick = function() ctx.back() end }))
  end
  local titles = { ui.label({ text = title, fontSize = M.FONT.title, fontWeight = "bold", color = "primary" }) }
  if subtitle and subtitle ~= "" then table.insert(titles, M.muted(subtitle, { maxLines = 2 })) end
  table.insert(left, ui.column({ key = "header-titles", gap = 0, flexGrow = 1 }, titles))
  for _, action in ipairs(actions or {}) do table.insert(left, action) end
  table.insert(left, ui.button({ key = "close", glyph = "x", variant = "ghost", tooltip = "Close (Esc)",
                                 onClick = function() panel.close() end }))
  return ui.row({ key = "header", gap = 8, align = "center" }, left)
end

function M.navRow(props)
  local text = { ui.label({ text = props.title, fontSize = M.FONT.item, fontWeight = props.bold and "bold" or nil,
                            maxLines = 1 }) }
  if props.subtitle and props.subtitle ~= "" then
    table.insert(text, M.muted(props.subtitle, { maxLines = props.subtitleLines or 2 }))
  end
  local children = {}
  if props.glyph then
    table.insert(children, ui.glyph({ name = props.glyph, size = M.GLYPH.row, color = "primary" }))
  end
  table.insert(children, ui.column({ key = (props.key or "nav") .. ":text", gap = 2, flexGrow = 1 }, text))
  for i, badge in ipairs(props.badges or {}) do table.insert(children, badge) end
  if props.onClick then
    table.insert(children, ui.glyph({ name = "chevron-right", size = M.GLYPH.body, color = M.MUTED }))
  end
  return ui.row({ key = props.key, gap = 12, align = "center", paddingH = 12, paddingV = 8, radius = M.RADIUS.md,
                  border = M.CARD_BORDER, borderWidth = M.CARD_BORDER_WIDTH,
                  fill = props.fill, tooltip = props.tooltip, onClick = props.onClick },
                children)
end

function M.textInput(props)
  props = props or {}
  props.controlSize = props.controlSize or "sm"
  if props.multiline ~= true then
    return ui.input(props)
  end
  -- Native multiline inputs scale their corner radius with height (a tall KDL
  -- editor turns into a capsule), so code boxes get a fixed-radius frame.
  local key = props.key
  local boxHeight = props.height or 140
  local inner = {
    key = key ~= nil and (tostring(key) .. ":input") or nil,
    value = props.value,
    placeholder = props.placeholder,
    fontSize = props.fontSize,
    controlSize = props.controlSize,
    multiline = true,
    submitOnEnter = props.submitOnEnter,
    focus = props.focus,
    enabled = props.enabled,
    frameVisible = false,
    flexGrow = 1,
    height = math.max(40, boxHeight - 12),
    onChange = props.onChange,
    onSubmit = props.onSubmit,
  }
  return ui.row({
    key = key ~= nil and (tostring(key) .. ":frame") or nil,
    width = props.width,
    height = boxHeight,
    flexGrow = props.flexGrow,
    fill = "surface_container_low",
    border = "outline_variant",
    borderWidth = 1,
    radius = M.RADIUS.md,
    paddingH = 8,
    paddingV = 6,
    align = "center",
    tooltip = props.tooltip,
  }, { ui.input(inner) })
end

function M.toggle(key, checked, onChange)
  return ui.toggle({ key = key, checked = checked == true, onChange = function(text) onChange(text == "true") end })
end

function M.select(key, options, selectedIndex, onChange, props)
  props = props or {}
  options = options or {}
  props.key = key
  props.options = options
  props.selectedIndex = tonumber(selectedIndex) or 0
  props.controlSize = props.controlSize or "sm"
  props.onChange = function(index)
    local i = tonumber(index) or 0
    onChange(i, options[i + 1] or "")
  end
  return ui.select(props)
end

function M.parseNumber(text, integer)
  if text == nil then return nil end
  text = noctalia.string.trim(tostring(text))
  if text == "" then return nil end
  local n = tonumber(text)
  if not n then return nil end
  if integer and math.abs(n - math.floor(n + 0.5)) > 1e-9 then return nil end
  return integer and math.floor(n + 0.5) or n
end

return M
