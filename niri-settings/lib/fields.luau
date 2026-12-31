--!nonstrict
-- Renders one schema field row from backend metadata and state.
local kit = require("./kit.luau")

local M = {}

local function labelOfValue(field, value)
  for _, o in ipairs(field.options or {}) do
    if tostring(o.value) == tostring(value) then return o.label or o.value end
  end
  return tostring(value or "")
end

local function applyDraft(ctx, field, info, raw)
  local key = field.key
  local typ = field.type
  ctx.view.errors[key] = nil
  if typ == "int" or typ == "double" then
    local n = kit.parseNumber(raw, typ == "int")
    if n == nil then
      ctx.view.errors[key] = "Enter a valid " .. (typ == "int" and "whole number" or "number") .. "."
      return
    end
    if field.min ~= nil and n < field.min then
      ctx.view.errors[key] = "Must be at least " .. tostring(field.min) .. "."
      return
    end
    if field.max ~= nil and n > field.max then
      ctx.view.errors[key] = "Must be at most " .. tostring(field.max) .. "."
      return
    end
    ctx.setField(key, n)
    return
  end
  if typ == "color" then
    local text = noctalia.string.trim(raw or "")
    if text ~= "" and not string.match(text, "^#%x%x%x%x%x%x$") and not string.match(text, "^#%x%x%x%x%x%x%x%x$") then
      ctx.view.errors[key] = "Use #RRGGBB or #RRGGBBAA."
      return
    end
    ctx.setField(key, string.upper(text))
    return
  end
  ctx.setField(key, raw or "")
end

local function textControl(ctx, field, info, placeholder)
  local key = field.key
  local view = ctx.view
  local value = view.text[key]
  if value == nil then value = tostring(info.value or "") end
  local pending = info.value
  local buttonText = "Apply"
  local controls = {
    kit.textInput({
      key = key .. ":text:" .. ctx.gen(key), value = value, placeholder = placeholder or "", flexGrow = 1,
      onChange = function(text) view.text[key] = text end,
      onSubmit = function(text)
        view.text[key] = text
        applyDraft(ctx, field, info, text)
      end,
    }),
    kit.button(buttonText, {
      key = key .. ":apply", variant = "outline",
      onClick = function()
        local raw = view.text[key]
        if raw == nil then raw = tostring(info.value or "") end
        applyDraft(ctx, field, info, raw)
      end,
    }),
  }
  return controls
end

local function colorControl(ctx, field, info)
  local key, view = field.key, ctx.view
  local effective = info.value or field.default or ""
  local controls = {
    ui.box({ key = key .. ":swatch", width = 34, height = 22, radius = kit.RADIUS.sm, fill = effective,
             border = "outline_variant", borderWidth = 1, tooltip = "Pick a color",
             onClick = function()
               view.openColor = view.openColor ~= key and key or nil
               ctx.render()
             end }),
    kit.textInput({
      key = key .. ":hex:" .. ctx.gen(key), value = effective, width = 130, controlSize = "sm",
      placeholder = "#RRGGBBAA",
      onChange = function(text) view.text[key] = text end,
      onSubmit = function(text) view.text[key] = text; applyDraft(ctx, field, info, text) end,
    }),
    kit.button("Apply", { key = key .. ":apply", onClick = function()
      local raw = view.text[key]
      if raw == nil then raw = effective end
      applyDraft(ctx, field, info, raw)
    end }),
  }
  return controls
end

local function selectControl(ctx, field, info)
  local options, labels = {}, {}
  local selected = 0
  local found = false
  for i, o in ipairs(field.options or {}) do
    table.insert(options, o.label or tostring(o.value))
    if tostring(o.value) == tostring(info.value) then selected = i - 1; found = true end
  end
  if not found and info.value ~= nil then
    table.insert(options, tostring(info.value) .. " (custom)")
    selected = #options - 1
  end
  return {
    kit.select(field.key .. ":select", options, selected, function(idx)
      local o = field.options and field.options[idx + 1]
      if not o then return end
      ctx.setField(field.key, o.value)
    end, { width = 190 }),
  }
end

local function toggleControl(ctx, field, info)
  return {
    kit.toggle(field.key .. ":toggle", info.value == true, function(checked)
      ctx.setField(field.key, checked)
    end),
  }
end

-- spec: field, info
function M.row(ctx, field, info)
  local key = field.key
  local view = ctx.view
  local controls = {}
  if field.type == "bool" then
    controls = toggleControl(ctx, field, info)
  elseif field.type == "select" then
    controls = selectControl(ctx, field, info)
  elseif field.type == "color" then
    controls = colorControl(ctx, field, info)
  elseif field.type == "int" or field.type == "double" then
    controls = textControl(ctx, field, info, field.unit and ("number · " .. field.unit) or "number")
  else
    local placeholder = field.type == "column-width" and "proportion 0.5 or fixed 800" or ""
    if field.help then placeholder = placeholder ~= "" and placeholder or "Leave empty to unset" end
    controls = textControl(ctx, field, info, placeholder)
  end

  local badges = {}
  if info.overridden then table.insert(badges, kit.badge("Customized", "primary", key .. ":override")) end
  if ctx.isFieldChanged(key) then table.insert(badges, kit.badge("Unsaved", "tertiary", key .. ":changed")) end

  local labelChildren = { ui.label({ text = field.label, fontSize = kit.FONT.body, maxLines = 2 }) }
  if field.help then table.insert(labelChildren, kit.muted(field.help, { fontSize = kit.FONT.caption, maxLines = 3 })) end
  local mainChildren = {
    ui.column({ key = key .. ":labelcol", gap = 2, flexGrow = 1 }, labelChildren),
  }
  for _, badge in ipairs(badges) do table.insert(mainChildren, badge) end
  table.insert(mainChildren, ui.row({ key = key .. ":controls", gap = 6, align = "center", width = 330 },
                                   controls))
  table.insert(mainChildren, kit.iconButton("rotate-ccw", "Reset to default", function()
    ctx.resetField(key)
  end, info.set == true, key .. ":reset"))

  local children = {
    ui.row({ key = key .. ":main", gap = 8, align = "center" }, mainChildren),
  }
  if field.type == "color" and view.openColor == key then
    table.insert(children, ui.row({ key = key .. ":pickerrow", justify = "end" }, {
      ui.colorPicker({
        key = key .. ":cp", value = (type(info.value) == "string" and info.value ~= "" and info.value) or "#000000",
        alpha = true, inputs = "hex", width = 280,
        onChangeEnd = function(color)
          if color and color ~= "" then ctx.setField(key, string.upper(color)) end
        end,
      }),
    }))
  end
  local problem = view.errors[key]
  if problem then table.insert(children, kit.notice(problem, "error", nil, key .. ":err")) end
  return ui.column({ key = key .. ":row", gap = 6, paddingV = 6, paddingH = 4 }, children)
end

return M
