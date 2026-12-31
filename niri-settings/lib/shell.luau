--!nonstrict
-- Niri Settings panel shell: state, navigation, page rendering.
local kit = require("./kit.luau")
local helper = require("./helper.luau")
local fields = require("./fields.luau")

local COMMON_ACTIONS = {
  "spawn", "spawn-sh", "close-window", "fullscreen-window", "maximize-column",
  "toggle-window-floating", "focus-column-left", "focus-column-right", "focus-window-down",
  "focus-window-up", "focus-workspace-down", "focus-workspace-up", "move-column-left",
  "move-column-right", "move-window-down", "move-window-up", "toggle-overview",
  "switch-preset-column-width", "switch-preset-column-width-back", "set-column-width",
  "set-window-height", "screenshot", "show-hotkey-overlay", "power-off-monitors",
  "power-on-monitors", "suspend", "quit", "toggle-keyboard-shortcuts-inhibit",
}

local RULE_WINDOW_MATCH_FIELDS = {
  { "is-active", "Window is active" },
  { "is-focused", "Window is focused" },
  { "is-floating", "Window is floating" },
  { "is-window-cast-target", "Window is being cast" },
  { "is-urgent", "Window is urgent" },
  { "at-startup", "At Niri startup" },
}

local RULE_LAYER_MATCH_FIELDS = {
  { "at-startup", "At Niri startup" },
}

local RULE_WINDOW_ACTIONS = {
  { "open-floating", "Open floating" },
  { "open-maximized", "Open maximized" },
  { "open-fullscreen", "Open fullscreen" },
  { "open-focused", "Open focused" },
  { "clip-to-geometry", "Clip to geometry" },
  { "baba-is-float", "Float even if it wants to tile" },
  { "variable-refresh-rate", "Variable refresh rate" },
}

local RULE_LAYER_ACTIONS = {
  { "place-within-backdrop", "Place within backdrop" },
  { "baba-is-float", "Float even if it wants to tile" },
}

local ANIM_GROUPS = {
  { title = "Window Management", names = { "window-open", "window-close", "window-movement", "window-resize" } },
  { title = "Workspace", names = { "workspace-switch", "horizontal-view-movement" } },
  { title = "Interface", names = {
    "overview-open-close", "recent-windows-close", "screenshot-ui-open",
    "exit-confirmation-open-close", "config-notification-open-close",
  } },
}

local ANIM_CURVE_PRESETS = {
  { name = "ease", x1 = 0.25, y1 = 0.1, x2 = 0.25, y2 = 1.0 },
  { name = "ease-in", x1 = 0.42, y1 = 0.0, x2 = 1.0, y2 = 1.0 },
  { name = "ease-out", x1 = 0.0, y1 = 0.0, x2 = 0.58, y2 = 1.0 },
  { name = "ease-in-out", x1 = 0.42, y1 = 0.0, x2 = 0.58, y2 = 1.0 },
  { name = "linear", x1 = 0.0, y1 = 0.0, x2 = 1.0, y2 = 1.0 },
  { name = "spring", x1 = 0.17, y1 = 0.67, x2 = 0.83, y2 = 0.67 },
}

local S = {
  open = false, loading = false, loaded = false, error = nil,
  pages = {}, pageMap = {}, state = nil, about = nil,
  stack = { { name = "home" } },
  flashNotice = nil,
  view = {
    confirm = nil, gen = {}, epoch = 0, text = {}, errors = {}, outText = {},
    homeGen = 0, homeQuery = "",
    animTab = "custom", animOpen = nil, animDraft = nil, animInfo = nil,
    animInfoLoading = false, animInfoError = nil, animPresets = {},
    animDur = {}, animSpring = {}, animErrors = {}, animSlowDraft = nil,
    curve = { x1 = 0.25, y1 = 0.1, x2 = 0.25, y2 = 1.0 },
    configPathDraft = nil, configPathGen = 0, configLoading = false,
    rawLoaded = false, rawLoading = false, rawError = nil, rawFiles = {},
    rawPath = nil, rawTexts = {}, rawBase = {}, rawValidation = nil,
    rawValidating = false, rawSaving = false, rawGen = 0,
  },
}

local ctx = { view = S.view, state = nil, changedFields = {}, changedGroups = {} }
local open = false
local renderPanel

local function route() return S.stack[#S.stack] end
local function routeKey(r)
  return table.concat({ r.name or "", r.id or "", tostring(r.index or ""), r.kind or "" }, ":")
end

-- ------------------------------------------------------------------ state helpers

local function applyState(st)
  S.state = st
  ctx.state = st
  local changed = {}
  for _, key in ipairs(st.changedFields or {}) do changed[key] = true end
  ctx.changedFields = changed
  local groups = {}
  for _, g in ipairs(st.changedGroups or {}) do groups[g] = true end
  ctx.changedGroups = groups
  local pending = 0
  if st.dirty then pending = (st.pending and st.pending > 0) and st.pending or 1 end
  if noctalia.state and noctalia.state.set then noctalia.state.set("niri-settings.pending", pending) end
  S.view.review = nil
end

local function applyLoadPayload(data)
  S.pages = data.pages or {}
  S.pageMap = {}
  for _, p in ipairs(S.pages) do S.pageMap[p.id] = p end
  S.about = data.about
  if data.state then applyState(data.state) end
end

local function clearConfigCaches()
  local v = S.view
  v.configPathDraft = nil
  v.configPathGen = (v.configPathGen or 0) + 1
  v.animInfo = nil
  v.animInfoError = nil
  v.animPresets = {}
  v.animOpen = nil
  v.animDraft = nil
  v.animDur = {}
  v.animSpring = {}
  v.animErrors = {}
  v.animSlowDraft = nil
  v.rawLoaded = false
  v.rawLoading = false
  v.rawError = nil
  v.rawFiles = {}
  v.rawPath = nil
  v.rawTexts = {}
  v.rawBase = {}
  v.rawValidation = nil
  v.rawValidating = false
  v.rawGen = (v.rawGen or 0) + 1
  v.epoch = (v.epoch or 0) + 1
  v.text = {}
  v.errors = {}
  v.outText = {}
  v.homeGen = (v.homeGen or 0) + 1
end

ctx.isFieldChanged = function(key) return ctx.changedFields[key] == true end
ctx.gen = function(key)
  return tostring(S.view.gen[key] or 0) .. ":" .. tostring(S.view.epoch or 0)
end
ctx.bump = function(key) S.view.gen[key] = (S.view.gen[key] or 0) + 1 end

function ctx.flash(text, kind, noRender)
  S.flashNotice = { text = tostring(text or ""), kind = kind or "info" }
  if not noRender then ctx.render() end
end

ctx.render = function()
  if renderPanel then renderPanel() end
end

function ctx.canGoBack() return #S.stack > 1 end
function ctx.back()
  if #S.stack > 1 then
    table.remove(S.stack)
    ctx.view.confirm = nil
    ctx.view.errors = {}
    if route().name == "review" then ctx.loadReview() end
    ctx.render()
  end
end
function ctx.home()
  S.stack = { { name = "home" } }
  ctx.view.confirm = nil
  ctx.view.errors = {}
  ctx.render()
end
function ctx.go(r)
  if r.name == "raw" then
    S.view.rawLoaded = false
    S.view.rawError = nil
    S.view.rawTexts = {}
    S.view.rawBase = {}
    S.view.rawValidation = nil
    S.view.rawValidating = false
    S.view.rawGen = (S.view.rawGen or 0) + 1
  end
  table.insert(S.stack, r)
  ctx.view.confirm = nil
  ctx.view.errors = {}
  if r.name == "review" then ctx.loadReview() end
  if r.name == "backups" then ctx.loadBackups() end
  ctx.render()
end
function ctx.replace(r)
  S.stack[#S.stack] = r
  ctx.view.confirm = nil
  ctx.view.errors = {}
  ctx.render()
end

-- ------------------------------------------------------------------ backend calls

function ctx.setField(key, value)
  S.view.errors[key] = nil
  helper.call("set", { key = key, value = value }, function(err, data)
    if err then
      S.view.errors[key] = err.error
      ctx.render()
      return
    end
    S.view.text[key] = nil
    ctx.bump(key)
    if data and data.state then applyState(data.state) end
    ctx.render()
  end)
end

function ctx.resetField(key)
  S.view.errors[key] = nil
  helper.call("reset", { key = key }, function(err, data)
    if err then
      S.view.errors[key] = err.error
      ctx.render()
      return
    end
    S.view.text[key] = nil
    ctx.bump(key)
    if data and data.state then applyState(data.state) end
    ctx.render()
  end)
end

function ctx.mutate(command, request, onSuccess)
  S.view.confirm = nil
  helper.call(command, request or {}, function(err, data)
    if err then
      ctx.flash(err.error or "The helper failed.", "error")
      return
    end
    if data and data.state then applyState(data.state) end
    if onSuccess then onSuccess(data) end
    ctx.render()
  end)
end

-- ------------------------------------------------------------------ config path / raw editor

function ctx.switchConfig()
  if S.view.configLoading then return end
  local path = noctalia.string.trim(S.view.configPathDraft or "")
  if path == "" then
    ctx.flash("Enter a path to a Niri config file.", "warning")
    return
  end
  if S.state and path == S.state.primary then
    S.view.configPathDraft = nil
    ctx.render()
    return
  end
  if S.state and S.state.dirty then
    ctx.flash("Save or discard your changes before opening another config.", "warning")
    return
  end
  S.view.configLoading = true
  S.view.configPathDraft = path
  ctx.render()
  helper.call("set-config", { config = path }, function(err, data)
    S.view.configLoading = false
    if err then
      ctx.flash(err.error or "Could not open that config file.", "error")
      return
    end
    applyLoadPayload(data)
    clearConfigCaches()
    S.stack = { { name = "home" } }
    S.view.confirm = nil
    ctx.flash("Opened " .. tostring((data.state and data.state.primary) or path), "info")
  end, { always = true, timeout = 30000 })
end

local function syncRawTextsAfterSave(data, savedPath)
  if data.state then applyState(data.state) end
  if data.files then S.view.rawFiles = data.files end
  for _, f in ipairs(S.view.rawFiles or {}) do
    local content = f.content or ""
    if f.path == savedPath then
      S.view.rawTexts[f.path] = content
      S.view.rawBase[f.path] = content
    elseif S.view.rawTexts[f.path] == nil or S.view.rawTexts[f.path] == S.view.rawBase[f.path] then
      S.view.rawTexts[f.path] = content
      S.view.rawBase[f.path] = content
    end
  end
  S.view.rawGen = (S.view.rawGen or 0) + 1
end

function ctx.loadRawFiles(force)
  if S.view.rawLoading then return end
  if S.view.rawLoaded and not force then return end
  S.view.rawLoading = true
  S.view.rawError = nil
  helper.call("raw-files", {}, function(err, data)
    S.view.rawLoading = false
    if err then
      S.view.rawError = err.error or "Could not load the configuration files."
      S.view.rawLoaded = false
      if route().name == "raw" then ctx.render() end
      return
    end
    if data.state then applyState(data.state) end
    S.view.rawFiles = data.files or {}
    local keepPath = S.view.rawPath
    local exists = false
    for _, f in ipairs(S.view.rawFiles) do
      if f.path == keepPath then exists = true; break end
    end
    if not exists then
      S.view.rawPath = data.primary or (S.view.rawFiles[1] and S.view.rawFiles[1].path)
    end
    S.view.rawTexts = {}
    S.view.rawBase = {}
    for _, f in ipairs(S.view.rawFiles) do
      local content = f.content or ""
      S.view.rawTexts[f.path] = content
      S.view.rawBase[f.path] = content
    end
    S.view.rawLoaded = true
    S.view.rawValidation = nil
    S.view.rawGen = (S.view.rawGen or 0) + 1
    if route().name == "raw" then ctx.render() end
  end, { timeout = 20000 })
end

function ctx.rawApply()
  if S.view.rawSaving or S.view.rawValidating then return end
  local path = S.view.rawPath
  if not path then return end
  local text = S.view.rawTexts[path]
  if text == nil then text = S.view.rawBase[path] or "" end
  if text == (S.view.rawBase[path] or "") then
    ctx.flash("No raw changes to apply.", "info")
    return
  end
  S.view.rawSaving = true
  ctx.render()
  helper.call("raw-save", { path = path, text = text }, function(err, data)
    S.view.rawSaving = false
    if err then
      ctx.flash(err.error or "Could not apply the raw config changes.", "error")
      return
    end
    syncRawTextsAfterSave(data, path)
    ctx.flash("Raw changes applied to draft.", "info")
  end, { timeout = 60000 })
end

function ctx.rawOpenExternal()
  local path = S.view.rawPath
  if not path then return end
  helper.call("open-config", { path = path }, function(err, data)
    if err then
      ctx.flash(err.error or "Could not open the external editor.", "error")
      return
    end
    local editor = data and data.editor or "the default editor"
    ctx.flash("Opened the file on disk with " .. tostring(editor) .. ".", "info")
  end, { timeout = 20000 })
end

function ctx.rawValidate()
  if S.view.rawValidating or S.view.rawSaving then return end
  local path = S.view.rawPath
  if not path then return end
  local text = S.view.rawTexts[path]
  if text == nil then text = S.view.rawBase[path] or "" end
  local function runValidate()
    S.view.rawValidating = true
    S.view.rawValidation = nil
    ctx.render()
    helper.call("validate", {}, function(err, data)
      S.view.rawValidating = false
      if err then
        S.view.rawValidation = { valid = false, output = err.error or "Validation failed." }
      else
        S.view.rawValidation = { valid = data.valid == true, output = data.output or "" }
      end
      ctx.render()
    end)
  end
  if text ~= (S.view.rawBase[path] or "") then
    S.view.rawValidating = true
    S.view.rawValidation = nil
    ctx.render()
    helper.call("raw-save", { path = path, text = text }, function(err, data)
      if err then
        S.view.rawValidating = false
        ctx.flash(err.error or "Could not apply the raw config changes.", "error")
        return
      end
      syncRawTextsAfterSave(data, path)
      runValidate()
    end, { timeout = 60000 })
  else
    runValidate()
  end
end

-- ------------------------------------------------------------------ animation presets / info

function ctx.loadAnimInfo(force, cb)
  if S.view.animInfoLoading and not force then return end
  if S.view.animInfo and not force then
    if cb then cb(S.view.animInfo) end
    return
  end
  S.view.animInfoLoading = true
  S.view.animInfoError = nil
  helper.call("animations-info", {}, function(err, data)
    S.view.animInfoLoading = false
    if err then
      S.view.animInfoError = err.error or "Could not load animation information."
    else
      S.view.animInfo = data and data.info or nil
      S.view.animInfoError = nil
    end
    if cb then cb(S.view.animInfo) end
    if route().name == "page" and route().id == "animations" then ctx.render() end
  end)
end

function ctx.loadPresetList(sourceId, refresh)
  local cache = S.view.animPresets[sourceId] or {}
  if cache.loading then return end
  S.view.animPresets[sourceId] = { loading = true, entries = cache.entries, error = nil }
  if route().name == "page" and route().id == "animations" then ctx.render() end
  helper.call("preset-fetch", { source = sourceId, refresh = refresh == true }, function(err, data)
    local current = S.view.animPresets[sourceId] or {}
    if err then
      S.view.animPresets[sourceId] = {
        loading = false, entries = current.entries,
        error = err.error or "Unable to fetch presets.",
      }
    else
      S.view.animPresets[sourceId] = {
        loading = false, entries = (data and data.entries) or {}, error = nil,
      }
    end
    if route().name == "page" and route().id == "animations" then ctx.render() end
  end, { timeout = 30000 })
end

function ctx.ensureAnimPresetsLoaded(info)
  if S.view.animTab ~= "presets" or not info then return end
  for _, source in ipairs(info.sources or {}) do
    local cache = S.view.animPresets[source.id]
    if not cache or (not cache.loading and not cache.entries and not cache.error) then
      ctx.loadPresetList(source.id, false)
    end
  end
end

function ctx.setAnimTab(tab)
  S.view.animTab = tab == "presets" and "presets" or "custom"
  S.view.confirm = nil
  ctx.loadAnimInfo(false, function(info) ctx.ensureAnimPresetsLoaded(info) end)
  ctx.render()
end

function ctx.applyAnimPreset(source, name, displayName, localPreset)
  helper.call("anim-preset", {
    op = "apply", source = source, name = name,
    displayName = displayName, ["local"] = localPreset == true,
  }, function(err, data)
    if err then
      ctx.flash(err.error or "Could not apply the animation preset.", "error")
      return
    end
    if data and data.state then applyState(data.state) end
    if data and data.animInfo then S.view.animInfo = data.animInfo end
    S.view.animOpen = nil
    S.view.animDraft = nil
    S.view.animDur = {}
    S.view.animSpring = {}
    S.view.epoch = (S.view.epoch or 0) + 1
    ctx.flash("Animation preset applied: " .. tostring(displayName or name), "info")
  end, { timeout = 60000 })
end

function ctx.restoreAnimations()
  helper.call("anim-preset", { op = "restore" }, function(err, data)
    if err then
      ctx.flash(err.error or "Could not restore animations.", "error")
      return
    end
    if data and data.state then applyState(data.state) end
    if data and data.animInfo then S.view.animInfo = data.animInfo end
    S.view.animOpen = nil
    S.view.animDraft = nil
    S.view.animDur = {}
    S.view.animSpring = {}
    S.view.epoch = (S.view.epoch or 0) + 1
    ctx.flash("Previous animations restored.", "info")
  end, { timeout = 60000 })
end

function ctx.downloadPreset(source, name, displayName)
  helper.call("preset-download", { source = source, name = name }, function(err, data)
    if err then
      ctx.flash(err.error or "Could not download the preset.", "error")
      return
    end
    if data and data.info then S.view.animInfo = data.info end
    ctx.flash(tostring(displayName or name) .. " saved locally.", "info")
  end, { timeout = 30000 })
end

function ctx.deletePreset(source, name, displayName)
  helper.call("preset-delete", { source = source, name = name }, function(err, data)
    if err then
      ctx.flash(err.error or "Could not delete the preset.", "error")
      return
    end
    if data and data.info then S.view.animInfo = data.info end
    ctx.flash(tostring(displayName or name) .. " deleted.", "info")
  end)
end

local function refreshRawAfterHistory()
  if route().name ~= "raw" then return end
  S.view.rawLoaded = false
  S.view.rawTexts = {}
  S.view.rawBase = {}
  S.view.rawValidation = nil
  S.view.rawGen = (S.view.rawGen or 0) + 1
  ctx.loadRawFiles(true)
end

function ctx.undo()
  helper.call("undo", {}, function(err, data)
    if err then ctx.flash(err.error, "warning"); return end
    S.view.epoch = (S.view.epoch or 0) + 1
    S.view.text = {}
    S.view.errors = {}
    if data and data.state then applyState(data.state) end
    refreshRawAfterHistory()
    ctx.render()
  end)
end

function ctx.redo()
  helper.call("redo", {}, function(err, data)
    if err then ctx.flash(err.error, "warning"); return end
    S.view.epoch = (S.view.epoch or 0) + 1
    S.view.text = {}
    S.view.errors = {}
    if data and data.state then applyState(data.state) end
    refreshRawAfterHistory()
    ctx.render()
  end)
end

function ctx.discard()
  helper.call("discard", {}, function(err, data)
    if err then ctx.flash(err.error, "error"); return end
    S.view.epoch = (S.view.epoch or 0) + 1
    S.view.text = {}
    S.view.errors = {}
    if data and data.state then applyState(data.state) end
    if route().name == "review" then ctx.home() end
    refreshRawAfterHistory()
    ctx.flash("Discarded unsaved changes.", "info")
  end)
end

function ctx.reload()
  S.loading = true
  if not S.state then ctx.render() end
  helper.call("load", {}, function(err, data)
    S.loading = false
    if err then
      S.error = err.error
      S.loaded = false
      ctx.render()
      return
    end
    S.error = nil
    S.loaded = true
    applyLoadPayload(data)
    S.loaded = true
    S.view.configPathDraft = nil
    S.view.rawLoaded = false
    S.view.rawTexts = {}
    S.view.rawBase = {}
    S.view.rawValidation = nil
    S.view.rawGen = (S.view.rawGen or 0) + 1
    if route().name == "review" then ctx.loadReview() end
    if route().name == "backups" then ctx.loadBackups() end
    if route().name == "raw" then ctx.loadRawFiles(true) end
    ctx.render()
  end)
end

function ctx.refreshState()
  helper.call("state", {}, function(err, data)
    if err then ctx.flash(err.error, "error"); return end
    if data and data.state then applyState(data.state) end
    ctx.render()
  end)
end

function ctx.loadReview()
  local current = ctx.view.review
  if current and current.loading then return end
  ctx.view.review = { loading = true }
  ctx.render()
  helper.call("review", {}, function(err, data)
    if err then
      ctx.view.review = { error = err.error }
      ctx.render()
      return
    end
    ctx.view.review = { diff = data.diff or "", dirty = data.dirty == true,
                        validation = nil, validating = false, saveError = ctx.view.saveError }
    ctx.render()
  end)
end

function ctx.validateReview()
  local r = ctx.view.review
  if not r or r.validating then return end
  r.validating = true
  r.validation = nil
  ctx.render()
  helper.call("validate", {}, function(err, data)
    local r2 = ctx.view.review
    if not r2 then return end
    r2.validating = false
    if err then
      r2.validation = { valid = false, output = err.error }
    else
      r2.validation = { valid = data.valid == true, output = data.output or "" }
    end
    ctx.render()
  end)
end

function ctx.save()
  if S.saving then return end
  S.saving = true
  S.view.saveError = nil
  ctx.render()
  helper.call("save", {}, function(err, data)
    S.saving = false
    if err then
      S.view.saveError = err.error or "Save failed."
      ctx.view.review = nil
      ctx.flash(err.error or "Save failed.", "error")
      return
    end
    S.view.saveError = nil
    if data and data.state then applyState(data.state) end
    S.view.epoch = (S.view.epoch or 0) + 1
    S.view.text = {}
    S.view.rawLoaded = false
    S.view.rawTexts = {}
    S.view.rawBase = {}
    S.view.rawValidation = nil
    S.stack = { { name = "home" } }
    ctx.flash("Configuration validated and saved. A backup was created.", "info")
  end)
end

function ctx.loadBackups()
  ctx.view.backups = { loading = true }
  ctx.render()
  helper.call("backups", {}, function(err, data)
    if err then
      ctx.view.backups = { error = err.error }
    else
      ctx.view.backups = { items = data.backups or {} }
    end
    ctx.render()
  end)
end

-- ------------------------------------------------------------------ field pages

local function pageOverriddenCount(page)
  local n = 0
  if not S.state then return 0 end
  for _, sec in ipairs(page.sections or {}) do
    for _, f in ipairs(sec.fields or {}) do
      local info = S.state.fields[f.key]
      if info and info.overridden then n = n + 1 end
    end
  end
  return n
end

local function renderFieldSection(section)
  local rows = {}
  for i, f in ipairs(section.fields or {}) do
    if i > 1 then
      table.insert(rows, ui.separator({ key = "sep:" .. f.key, thickness = 1, opacity = 0.35 }))
    end
    local info = S.state.fields[f.key] or { value = f.default, set = false, overridden = false }
    table.insert(rows, fields.row(ctx, f, info))
  end
  return {
    kit.section(section.title),
    ui.column({ key = "fcard:" .. section.title, gap = 0, paddingH = 10, paddingV = 4 }, rows),
  }
end

local function renderPresetEditor(target, title)
  local list = target == "window" and S.state.lists.presetHeights or S.state.lists.presetWidths
  local rows = {}
  for _, p in ipairs(list or {}) do
    table.insert(rows, ui.row({ key = "preset:" .. target .. ":" .. p.index, gap = 8, align = "center" }, {
      ui.glyph({ name = p.mode == "fixed" and "ruler" or "percent", size = kit.GLYPH.body, color = "primary" }),
      ui.label({ text = p.text, fontSize = kit.FONT.body, flexGrow = 1 }),
      kit.iconButton("trash", "Remove preset", function()
        ctx.mutate("preset", { target = target, op = "remove", index = p.index })
      end, true, "preset-remove:" .. target .. ":" .. p.index),
    }))
  end
  if #rows == 0 then table.insert(rows, kit.muted("No presets configured.")) end
  local formKey = "presetform:" .. target
  local draft = S.view[formKey] or { mode = "proportion", value = "" }
  S.view[formKey] = draft
  table.insert(rows, ui.row({ key = "preset-add:" .. target, gap = 6, align = "center" }, {
    kit.select(formKey .. ":mode", { "proportion", "fixed" },
      draft.mode == "fixed" and 1 or 0, function(idx)
        draft.mode = idx == 1 and "fixed" or "proportion"
        ctx.render()
      end, { width = 120 }),
    kit.textInput({ key = formKey .. ":value:" .. ctx.gen(formKey), value = draft.value, flexGrow = 1,
                    placeholder = draft.mode == "fixed" and "pixels, e.g. 900" or "0.0 – 1.0, e.g. 0.5",
                    onChange = function(text) draft.value = text end,
                    onSubmit = function(text) draft.value = text; ctx.mutate("preset",
                      { target = target, op = "add", mode = draft.mode, value = text }, function()
                        draft.value = ""
                        ctx.bump(formKey)
                      end) end }),
    kit.button("Add", { key = "preset-add-btn:" .. target, glyph = "plus", variant = "outline", onClick = function()
      ctx.mutate("preset", { target = target, op = "add", mode = draft.mode, value = draft.value }, function()
        draft.value = ""
        ctx.bump(formKey)
      end)
    end }),
  }))
  return { kit.section(title), kit.card({ key = "presetcard:" .. target, gap = 6 }, rows) }
end

local function cubicBezier(a, b, c, d, t)
  local u = 1 - t
  return u * u * u * a + 3 * u * u * t * b + 3 * u * t * t * c + t * t * t * d
end

local function curvePreviewValues(cp, count)
  local values = {}
  for i = 0, count do
    local x = i / count
    local lo, hi = 0, 1
    for _ = 1, 24 do
      local mid = (lo + hi) / 2
      local xm = cubicBezier(0, cp.x1 or 0.25, cp.x2 or 0.25, 1, mid)
      if xm < x then lo = mid else hi = mid end
    end
    local y = cubicBezier(0, cp.y1 or 0.1, cp.y2 or 1, 1, (lo + hi) / 2)
    if y < 0 then y = 0 elseif y > 1 then y = 1 end
    values[#values + 1] = y
  end
  return values
end

local function applyAnimDuration(name, raw)
  local n = kit.parseNumber(raw, true)
  if not n or n < 10 or n > 2000 then
    ctx.flash("Duration must be a whole number between 10 and 2000 ms.", "error")
    return
  end
  helper.call("animation", { op = "duration", name = name, durationMs = n }, function(err, data)
    if err then
      ctx.flash(err.error or "Could not update the duration.", "error")
      return
    end
    S.view.animDur[name] = nil
    ctx.bump("anim:" .. name)
    if data and data.state then applyState(data.state) end
    ctx.render()
  end)
end

local function applyAnimSpring(name, a)
  local sp = S.view.animSpring[name] or {}
  local dText = sp.dampingRatio ~= nil and sp.dampingRatio or tostring(a.dampingRatio)
  local sText = sp.stiffness ~= nil and sp.stiffness or tostring(a.stiffness)
  local eText = sp.epsilon ~= nil and sp.epsilon or tostring(a.epsilon)
  local d = kit.parseNumber(dText, false)
  local st = kit.parseNumber(sText, true)
  local ep = kit.parseNumber(eText, false)
  if not d or not st or not ep or d <= 0 or st <= 0 or ep <= 0 then
    ctx.flash("Spring values must be positive numbers (stiffness is a whole number).", "error")
    return
  end
  ctx.mutate("animation", {
    op = "set", name = name, kind = "spring",
    dampingRatio = d, stiffness = st, epsilon = ep,
  }, function()
    S.view.animSpring[name] = nil
    ctx.bump("anim:" .. name)
  end)
end

local function renderAnimationRow(a)
  local animName = a.name
  local isOpen = S.view.animOpen == animName
  local headerKids = {}
  table.insert(headerKids, ui.glyph({
    name = a.glyph or "sparkles", size = kit.GLYPH.row,
    color = a.enabled and "primary" or kit.MUTED,
  }))
  table.insert(headerKids, ui.column({ key = "animtext:" .. animName, gap = 2, flexGrow = 1 }, {
    ui.label({ text = a.label, fontSize = kit.FONT.item, fontWeight = "bold" }),
    kit.muted(a.summary or "", { maxLines = 2 }),
  }))
  if a.present then
    table.insert(headerKids, kit.badge("Customized", "primary", "animbadge:" .. animName))
  end
  table.insert(headerKids, kit.button(isOpen and "Close" or "Edit", {
    key = "animedit:" .. animName,
    glyph = isOpen and "chevron-up" or "chevron-down",
    onClick = function()
      if isOpen then
        S.view.animOpen = nil
      else
        S.view.animOpen = animName
      end
      ctx.render()
    end,
  }))
  local kids = {
    ui.row({ key = "animrow:" .. animName, gap = 10, align = "center" }, headerKids),
  }
  if isOpen then
    local expanded = {}
    if a.customShader then
      table.insert(expanded, kit.notice(
        "This animation has a custom shader. Enabled, duration and curve edits preserve it.",
        "info", nil, "animshader:" .. animName))
    end
    table.insert(expanded, ui.row({ key = "anim-enabled-row:" .. animName, gap = 8, align = "center" }, {
      ui.label({ text = "Enabled", fontSize = kit.FONT.body, flexGrow = 1 }),
      kit.toggle("anim-enabled:" .. animName, a.enabled, function(checked)
        ctx.mutate("animation", { op = "enable", name = animName, enabled = checked }, function()
          ctx.bump("anim:" .. animName)
        end)
      end),
    }))
    local durKey = "anim:" .. animName
    local durText = S.view.animDur[animName]
    if durText == nil then durText = tostring(a.durationMs) end
    table.insert(expanded, ui.row({ key = "anim-dur-row:" .. animName, gap = 8, align = "center" }, {
      ui.label({ text = "Duration (ms)", fontSize = kit.FONT.body, flexGrow = 1 }),
      kit.textInput({
        key = "animdur:" .. animName .. ":" .. ctx.gen(durKey), value = durText, width = 100,
        placeholder = "250",
        onChange = function(text) S.view.animDur[animName] = text end,
        onSubmit = function(text)
          S.view.animDur[animName] = text
          applyAnimDuration(animName, text)
        end,
      }),
      kit.button("Apply", {
        key = "animdur-apply:" .. animName, variant = "outline",
        onClick = function()
          applyAnimDuration(animName, S.view.animDur[animName] or durText)
        end,
      }),
    }))
    local curveDesc = a.animationKind == "spring"
      and "Spring animation (applying a curve replaces spring)"
      or (a.curve or "Default")
    table.insert(expanded, ui.row({ key = "anim-curve-row:" .. animName, gap = 8, align = "center" }, {
      ui.column({ key = "anim-curve-text:" .. animName, gap = 2, flexGrow = 1 }, {
        ui.label({ text = "Easing Curve", fontSize = kit.FONT.body }),
        kit.muted(curveDesc, { fontSize = kit.FONT.caption, maxLines = 2 }),
      }),
      kit.button("Apply Editor Curve", {
        key = "animapplycurve:" .. animName, variant = "outline", glyph = "check",
        tooltip = "Apply the cubic-bezier from the editor above",
        onClick = function()
          local cp = S.view.curve
          local curveText = string.format("cubic-bezier %.3f %.3f %.3f %.3f", cp.x1, cp.y1, cp.x2, cp.y2)
          ctx.mutate("animation", { op = "curve", name = animName, curve = curveText }, function()
            S.view.animDur[animName] = nil
            ctx.bump("anim:" .. animName)
          end)
        end,
      }),
    }))
    local sp = S.view.animSpring[animName] or {}
    local function springField(label, key)
      local text = sp[key]
      if text == nil then
        if key == "dampingRatio" then text = tostring(a.dampingRatio)
        elseif key == "stiffness" then text = tostring(a.stiffness)
        else text = tostring(a.epsilon) end
      end
      return ui.column({ key = "animspringf:" .. animName .. ":" .. key, gap = 2, flexGrow = 1 }, {
        kit.muted(label, { fontSize = kit.FONT.caption }),
        kit.textInput({
          key = "animspring:" .. animName .. ":" .. key .. ":" .. ctx.gen("anim:" .. animName),
          value = text, placeholder = key == "epsilon" and "0.0001" or "",
          onChange = function(value)
            local cur = S.view.animSpring[animName] or {}
            cur[key] = value
            S.view.animSpring[animName] = cur
          end,
        }),
      })
    end
    table.insert(expanded, ui.row({ key = "anim-spring-row:" .. animName, gap = 6, align = "end" }, {
      springField("Damping ratio", "dampingRatio"),
      springField("Stiffness", "stiffness"),
      springField("Epsilon", "epsilon"),
      kit.button("Apply spring", {
        key = "animapplyspring:" .. animName, variant = "outline",
        onClick = function() applyAnimSpring(animName, a) end,
      }),
    }))
    table.insert(expanded, ui.row({ key = "animactions:" .. animName, gap = 6, justify = "end" }, {
      kit.confirmButton(ctx, {
        key = "animclear:" .. animName, text = "Use default", armedText = "Confirm reset",
        glyph = "rotate-ccw",
      }, function()
        ctx.mutate("animation", { op = "clear", name = animName }, function()
          S.view.animOpen = nil
          S.view.animDur[animName] = nil
          S.view.animSpring[animName] = nil
          ctx.bump("anim:" .. animName)
        end)
      end),
    }))
    table.insert(kids, ui.column({
      key = "anim-expanded:" .. animName, gap = 4, paddingH = 8, paddingV = 6,
      fill = "surface_container_low", radius = kit.RADIUS.md,
    }, expanded))
  end
  return ui.column({ key = "animitem:" .. animName, gap = 6 }, kids)
end

local function renderAnimationsGlobalCard()
  local offField = S.state.fields["animations.off"] or { value = false }
  local slowField = S.state.fields["animations.slowdown"] or { value = 1.0 }
  local animationsEnabled = offField.value ~= true
  local slowVal = tonumber(S.view.animSlowDraft) or tonumber(slowField.value) or 1.0
  local kids = {
    ui.row({ key = "anim-global-enabled", gap = 10, align = "center" }, {
      ui.glyph({ name = "media-playback-start", size = kit.GLYPH.row, color = "primary" }),
      ui.column({ gap = 2, flexGrow = 1 }, {
        ui.label({ text = "Enable Animations", fontSize = kit.FONT.body }),
        kit.muted("Toggle all desktop animations on or off", { fontSize = kit.FONT.caption }),
      }),
      kit.toggle("anim-enabled", animationsEnabled, function(checked)
        ctx.setField("animations.off", not checked)
      end),
    }),
    ui.separator({ key = "anim-global-sep", thickness = 1, opacity = 0.35 }),
    ui.row({ key = "anim-global-slowdown", gap = 10, align = "center" }, {
      ui.glyph({ name = "clock", size = kit.GLYPH.row, color = "primary" }),
      ui.column({ gap = 2, flexGrow = 1 }, {
        ui.label({ text = "Global Slowdown Factor", fontSize = kit.FONT.body }),
        kit.muted("Multiply all animation durations by this factor", { fontSize = kit.FONT.caption }),
      }),
      ui.slider({
        key = "anim-slowdown", width = 220, min = 0.1, max = 10, step = 0.1, value = slowVal,
        onChange = function(text)
          local n = tonumber(text)
          if n then
            S.view.animSlowDraft = n
            ctx.render()
          end
        end,
        onDragEnd = function()
          local n = S.view.animSlowDraft
          if n then
            S.view.animSlowDraft = nil
            ctx.setField("animations.slowdown", n)
          end
        end,
      }),
      ui.label({ text = string.format("%.1f", slowVal), width = 36, fontSize = kit.FONT.small, textAlign = "end" }),
    }),
  }
  return kit.card({ key = "anim-global-card", gap = 8 }, kids)
end

local function renderCurveEditorCard()
  local cp = S.view.curve
  if not cp then
    cp = { x1 = 0.25, y1 = 0.1, x2 = 0.25, y2 = 1.0 }
    S.view.curve = cp
  end
  local sliders = {}
  for _, spec in ipairs({ { "x1", "X1" }, { "y1", "Y1" }, { "x2", "X2" }, { "y2", "Y2" } }) do
    local field, label = spec[1], spec[2]
    table.insert(sliders, ui.row({ key = "curve-slider-row:" .. field, gap = 8, align = "center" }, {
      ui.label({ text = label, width = 26, fontSize = kit.FONT.caption, color = kit.MUTED }),
      ui.slider({
        key = "curve-slider:" .. field, flexGrow = 1, min = 0, max = 1, step = 0.01,
        value = cp[field] or 0,
        onChange = function(text)
          local n = tonumber(text)
          if n then
            cp[field] = math.floor(n * 100 + 0.5) / 100
            ctx.render()
          end
        end,
        onDragEnd = function() ctx.render() end,
      }),
      ui.label({
        text = string.format("%.2f", cp[field] or 0), width = 42,
        fontSize = kit.FONT.small, textAlign = "end",
      }),
    }))
  end
  local presetRows = {}
  for i = 1, #ANIM_CURVE_PRESETS, 2 do
    local rowKids = {}
    for j = i, math.min(i + 1, #ANIM_CURVE_PRESETS) do
      local preset = ANIM_CURVE_PRESETS[j]
      table.insert(rowKids, kit.button(preset.name, {
        key = "curve-preset:" .. preset.name, variant = "outline", flexGrow = 1,
        onClick = function()
          S.view.curve = { x1 = preset.x1, y1 = preset.y1, x2 = preset.x2, y2 = preset.y2 }
          ctx.render()
        end,
      }))
    end
    table.insert(presetRows, ui.row({ key = "curve-presets-row:" .. i, gap = 6 }, rowKids))
  end
  local coordText = string.format("%.3f, %.3f, %.3f, %.3f",
    cp.x1 or 0, cp.y1 or 0, cp.x2 or 0, cp.y2 or 0)
  local controls = {
    ui.label({ text = "Quick Presets", fontSize = kit.FONT.small, fontWeight = "bold", color = kit.MUTED }),
  }
  for _, node in ipairs(presetRows) do table.insert(controls, node) end
  table.insert(controls, ui.separator({ key = "curve-sliders-sep", thickness = 1, opacity = 0.35 }))
  for _, node in ipairs(sliders) do table.insert(controls, node) end
  return ui.row({
    key = "curve-editor", gap = 16, align = "start", padding = 12,
    radius = kit.RADIUS.lg, border = kit.CARD_BORDER,
    borderWidth = kit.CARD_BORDER_WIDTH, fill = "surface_container",
  }, {
    ui.column({ key = "curve-preview-col", gap = 6, align = "center" }, {
      ui.graph({
        key = "anim-curve-graph", width = 240, height = 170,
        values = curvePreviewValues(cp, 80), color = "primary",
        lineWidth = 2, fillOpacity = 0.12,
      }),
      ui.label({ key = "curve-coords", text = coordText, fontSize = kit.FONT.caption, color = kit.MUTED }),
    }),
    ui.column({ key = "curve-controls-col", gap = 8, flexGrow = 1 }, controls),
  })
end

local function renderAnimationsCustom(info)
  local content = {}
  if info and info.activePreset then
    local kids = {
      ui.glyph({ name = "alert-triangle", size = kit.GLYPH.row, color = "tertiary" }),
      ui.column({ key = "anim-banner-text", gap = 2, flexGrow = 1 }, {
        ui.label({ text = "Community Preset Active", fontSize = kit.FONT.body, fontWeight = "bold" }),
        kit.muted("Active preset: " .. tostring(info.activePreset) ..
          (info.canRestore and ". Switch to Custom restores the animations from before the preset." or "."),
          { maxLines = 3 }),
      }),
    }
    if info.canRestore then
      table.insert(kids, kit.button("Switch to Custom", {
        key = "anim-switch-custom", variant = "primary", glyph = "arrow-back-up",
        onClick = function() ctx.restoreAnimations() end,
      }))
    end
    table.insert(content, ui.row({
      key = "anim-preset-banner", gap = 10, align = "center", padding = 10,
      radius = kit.RADIUS.md, fill = "tertiary/0.12",
    }, kids))
  end
  table.insert(content, kit.section("Global Settings"))
  table.insert(content, renderAnimationsGlobalCard())
  table.insert(content, kit.section("Easing Curve Editor"))
  table.insert(content, kit.muted("Design a custom easing curve to apply to any animation below.", { fontSize = kit.FONT.caption }))
  table.insert(content, renderCurveEditorCard())
  local byName = {}
  for _, a in ipairs(S.state.lists.animations or {}) do byName[a.name] = a end
  for _, group in ipairs(ANIM_GROUPS) do
    local rows = {}
    for _, name in ipairs(group.names) do
      local a = byName[name]
      if a then
        if #rows > 0 then
          table.insert(rows, ui.separator({ key = "animsep:" .. name, thickness = 1, opacity = 0.35 }))
        end
        table.insert(rows, renderAnimationRow(a))
      end
    end
    if #rows > 0 then
      table.insert(content, kit.section(group.title))
      table.insert(content, kit.card({ key = "animgroup:" .. group.title, gap = 8 }, rows))
    end
  end
  return content
end

local function renderAnimationsPresets()
  local info = S.view.animInfo
  local content = {}
  if not info then
    if S.view.animInfoError then
      table.insert(content, kit.notice(S.view.animInfoError, "error"))
      table.insert(content, ui.row({ key = "anim-info-retry-row" }, {
        kit.button("Try again", {
          key = "anim-info-retry", glyph = "refresh", variant = "primary",
          onClick = function() ctx.loadAnimInfo(true) end,
        }),
      }))
    else
      table.insert(content, kit.loading("Loading animation presets…"))
    end
    return content
  end
  local localRows = {}
  for _, p in ipairs(info.localPresets or {}) do
    local slug = p.slug or p.source
    local rowKids = {}
    table.insert(rowKids, ui.glyph({ name = "device-floppy", size = kit.GLYPH.body, color = "primary" }))
    table.insert(rowKids, ui.column({ key = "preset-local-name:" .. slug .. ":" .. p.name, gap = 2, flexGrow = 1 }, {
      ui.label({ text = p.displayName or p.name, fontSize = kit.FONT.body, fontWeight = "semibold" }),
      kit.muted(tostring(p.sourceLabel or slug) .. " · " .. tostring(p.name), { fontSize = kit.FONT.caption, maxLines = 2 }),
    }))
    table.insert(rowKids, kit.confirmButton(ctx, {
      key = "preset-delete:" .. slug .. ":" .. p.name, text = "Delete", armedText = "Confirm delete",
      glyph = "trash", variant = "ghost",
    }, function() ctx.deletePreset(slug, p.name, p.displayName) end))
    table.insert(rowKids, kit.confirmButton(ctx, {
      key = "preset-apply-local:" .. slug .. ":" .. p.name, text = "Apply", armedText = "Confirm apply",
      variant = "primary",
    }, function() ctx.applyAnimPreset(slug, p.name, p.displayName, true) end))
    table.insert(localRows, ui.row({
      key = "localpreset:" .. slug .. ":" .. p.name, gap = 8, align = "center", paddingV = 4,
    }, rowKids))
  end
  if #localRows == 0 then
    table.insert(localRows, kit.muted("No presets downloaded yet. Use the download button next to any online preset below.", { fontSize = kit.FONT.small }))
  end
  table.insert(content, kit.section("Downloaded Presets"))
  table.insert(content, kit.card({ key = "local-presets-card", gap = 6 }, localRows))
  for _, source in ipairs(info.sources or {}) do
    local cache = S.view.animPresets[source.id] or { loading = false, entries = nil, error = nil }
    local rows = {}
    table.insert(rows, ui.row({ key = "preset-source-head:" .. source.id, gap = 8, align = "center" }, {
      ui.column({ key = "preset-source-title:" .. source.id, gap = 2, flexGrow = 1 }, {
        ui.label({ text = source.title, fontSize = kit.FONT.body, fontWeight = "bold" }),
        kit.muted(source.description or "", { fontSize = kit.FONT.caption, maxLines = 3 }),
      }),
      kit.iconButton("refresh", "Refresh preset list from GitHub", function()
        ctx.loadPresetList(source.id, true)
      end, not cache.loading, "preset-refresh:" .. source.id),
    }))
    if cache.loading then
      table.insert(rows, ui.row({ key = "preset-loading:" .. source.id, gap = 8, align = "center", paddingV = 8 }, {
        ui.glyph({ name = "loader", size = kit.GLYPH.body, color = "primary" }),
        kit.muted("Fetching presets…"),
      }))
    elseif cache.error then
      table.insert(rows, kit.notice("Unable to fetch presets: " .. tostring(cache.error), "error", nil, "preset-err:" .. source.id))
      table.insert(rows, ui.row({ key = "preset-retry-row:" .. source.id, gap = 6 }, {
        kit.button("Retry", {
          key = "preset-retry:" .. source.id, glyph = "refresh",
          onClick = function() ctx.loadPresetList(source.id, true) end,
        }),
      }))
    elseif cache.entries then
      if #cache.entries == 0 then
        table.insert(rows, kit.muted("No presets found in this repository.", { fontSize = kit.FONT.small }))
      else
        for _, entry in ipairs(cache.entries) do
          local isLocal = false
          for _, lp in ipairs(info.localPresets or {}) do
            if lp.slug == source.id and lp.name == entry.name then isLocal = true; break end
          end
          local kids = {}
          table.insert(kids, ui.column({ key = "preset-name:" .. source.id .. ":" .. entry.name, gap = 2, flexGrow = 1 }, {
            ui.label({ text = entry.displayName or entry.name, fontSize = kit.FONT.body, fontWeight = "semibold" }),
            kit.muted(entry.name, { fontSize = kit.FONT.caption, maxLines = 1 }),
          }))
          if isLocal then
            table.insert(kids, kit.iconButton("check", "Already downloaded", function() end, false,
              "preset-dl-done:" .. source.id .. ":" .. entry.name))
          else
            table.insert(kids, kit.iconButton("download", "Download preset for offline use", function()
              ctx.downloadPreset(source.id, entry.name, entry.displayName)
            end, true, "preset-dl:" .. source.id .. ":" .. entry.name))
          end
          table.insert(kids, kit.confirmButton(ctx, {
            key = "preset-apply:" .. source.id .. ":" .. entry.name, text = "Apply",
            armedText = "Confirm apply", variant = "primary",
          }, function()
            ctx.applyAnimPreset(source.id, entry.name, entry.displayName, isLocal)
          end))
          table.insert(rows, ui.row({
            key = "preset-row:" .. source.id .. ":" .. entry.name, gap = 8, align = "center", paddingV = 4,
          }, kids))
        end
      end
    else
      table.insert(rows, ui.row({ key = "preset-idle:" .. source.id, gap = 6, align = "center", paddingV = 6 }, {
        kit.button("Load presets", {
          key = "preset-load-btn:" .. source.id, glyph = "download",
          onClick = function() ctx.loadPresetList(source.id, false) end,
        }),
      }))
    end
    table.insert(content, kit.card({ key = "preset-source:" .. source.id, gap = 8 }, rows))
  end
  return content
end

local function renderAnimationsHeader()
  local info = S.view.animInfo
  local subtitle = "Using custom animations"
  if info and info.activePreset then subtitle = "Active preset: " .. tostring(info.activePreset) end
  local tab = S.view.animTab or "custom"
  return kit.header(ctx, "Animations", subtitle, {
    kit.button("Custom", {
      key = "anim-tab-custom", glyph = "adjustments-horizontal",
      variant = tab == "custom" and "primary" or "ghost",
      onClick = function() ctx.setAnimTab("custom") end,
    }),
    kit.button("Presets", {
      key = "anim-tab-presets", glyph = "download",
      variant = tab == "presets" and "primary" or "ghost",
      onClick = function() ctx.setAnimTab("presets") end,
    }),
  })
end

local function renderAnimationsPage()
  local header = renderAnimationsHeader()
  local content
  if (S.view.animTab or "custom") == "presets" then
    content = renderAnimationsPresets()
  else
    content = renderAnimationsCustom(S.view.animInfo)
  end
  return { header = header, content = content }
end

local function renderGenericPage(page)
  local content = {}
  for _, sec in ipairs(page.sections or {}) do
    for _, node in ipairs(renderFieldSection(sec)) do table.insert(content, node) end
  end
  for _, extra in ipairs(page.extras or {}) do
    if extra == "preset-widths" then
      for _, node in ipairs(renderPresetEditor("column", "Preset column widths")) do table.insert(content, node) end
      for _, node in ipairs(renderPresetEditor("window", "Preset window heights")) do table.insert(content, node) end
    end
  end
  local header = kit.header(ctx, page.title, page.description)
  return { header = header, content = content }
end

-- ------------------------------------------------------------------ home

local function pageMatches(page, query)
  if query == "" then return true end
  local hay = string.lower(page.title .. " " .. (page.description or "") .. " " .. page.id)
  if string.find(hay, query, 1, true) then return true end
  return false
end

local function renderHome()
  local view = S.view
  local query = string.lower(noctalia.string.trim(view.homeQuery or ""))
  local content = {}
  local headerActions = {}
  if S.state.dirty then
    table.insert(headerActions, kit.button("Review & save", { key = "home-review", variant = "primary",
      glyph = "check", onClick = function() ctx.go({ name = "review" }) end }))
  end
  local header = kit.header(ctx, "Niri Settings", "Niri configuration overview", headerActions)

  table.insert(content, ui.row({ key = "home-search-row", gap = 6, align = "center" }, {
    kit.textInput({ key = "home-search:" .. tostring(view.homeGen or 0), value = view.homeQuery or "",
                    flexGrow = 1, placeholder = "Search settings, keybinds, rules, pages…",
                    onChange = function(text) view.homeQuery = text; ctx.render() end,
                    onSubmit = function(text) view.homeQuery = text; ctx.render() end }),
    kit.iconButton("eraser", "Clear search", function()
      view.homeQuery = ""
      view.homeGen = (view.homeGen or 0) + 1
      ctx.render()
    end, true, "home-search-clear"),
  }))

  if query ~= "" then
    local pageHits, fieldHits = {}, {}
    for _, page in ipairs(S.pages) do
      if pageMatches(page, query) then table.insert(pageHits, page) end
      if page.id ~= "home" then
        for _, sec in ipairs(page.sections or {}) do
          for _, f in ipairs(sec.fields or {}) do
            local hay = string.lower(f.label .. " " .. (f.help or "") .. " " .. f.key .. " " .. sec.title)
            if string.find(hay, query, 1, true) then
              table.insert(fieldHits, { page = page, section = sec.title, field = f })
            end
          end
        end
      end
    end
    if #pageHits == 0 and #fieldHits == 0 then
      table.insert(content, kit.empty("Nothing matches “" .. noctalia.string.trim(view.homeQuery or "") .. "”.", "search-x"))
    else
      if #pageHits > 0 then
        table.insert(content, kit.section("Pages"))
        for _, p in ipairs(pageHits) do
          table.insert(content, kit.navRow({ key = "hpagesearch:" .. p.id, glyph = p.glyph, title = p.title,
            subtitle = p.description, onClick = function() ctx.go({ name = "page", id = p.id }) end }))
        end
      end
      if #fieldHits > 0 then
        table.insert(content, kit.section("Settings"))
        for i, hit in ipairs(fieldHits) do
          if i > 12 then
            table.insert(content, kit.muted("…and " .. (#fieldHits - 12) .. " more. Open a page to see all settings."))
            break
          end
          table.insert(content, kit.navRow({
            key = "hfield:" .. hit.field.key, glyph = "sliders-horizontal",
            title = hit.field.label, subtitle = hit.page.title .. " · " .. hit.section,
            onClick = function() ctx.go({ name = "page", id = hit.page.id }) end,
          }))
        end
      end
    end
    return { header = header, content = content }
  end

  if S.state.dirty then
    local labels = {}
    for _, name in ipairs(S.state.changedLists or {}) do
      local label = (S.state.listLabels and S.state.listLabels[name]) or name
      table.insert(labels, label)
    end
    local summary = (S.state.pending or 1) .. " unsaved change" .. ((S.state.pending or 1) == 1 and "" or "s") .. "."
    if #labels > 0 then summary = summary .. " Lists changed: " .. table.concat(labels, ", ") .. "." end
    table.insert(content, ui.column({ key = "home-dirty", gap = 8 }, {
      kit.notice(summary .. " Nothing is written until you review and save; niri validate runs first.", "warning"),
      ui.row({ key = "home-dirty-actions", gap = 8 }, {
        kit.button("Review diff", { key = "home-dirty-review", glyph = "git-compare",
          onClick = function() ctx.go({ name = "review" }) end }),
        kit.button("Save & apply", { key = "home-dirty-save", glyph = "check", variant = "primary",
          onClick = function() ctx.go({ name = "review" }) end }),
        kit.button("Backups", { key = "home-dirty-backups", glyph = "archive",
          onClick = function() ctx.go({ name = "backups" }) end }),
      }),
    }))
  else
    table.insert(content, kit.notice("No unsaved changes. Configuration is loaded from disk; edits stay in a draft until you save.",
      "info", nil, "home-info"))
  end

  local cols = { {}, {} }
  local shown = 0
  for _, p in ipairs(S.pages) do
    if pageMatches(p, query) and p.id ~= "review" then
      local customized = pageOverriddenCount(p)
      local badges = {}
      if ctx.changedGroups[p.id] then
        table.insert(badges, kit.badge("Unsaved", "tertiary", "home-unsaved:" .. p.id))
      end
      if customized > 0 then
        table.insert(badges, kit.badge(tostring(customized) .. " customized", "primary", "home-custom:" .. p.id))
      end
      local row = kit.navRow({
        key = "home-page:" .. p.id, glyph = p.glyph, title = p.title, subtitle = p.description,
        badges = badges, subtitleLines = 2,
        onClick = function() ctx.go({ name = "page", id = p.id }) end,
      })
      table.insert(cols[(shown % 2) + 1], row)
      shown = shown + 1
    end
  end
  table.insert(content, ui.row({ key = "home-grid", gap = 8, align = "start" }, {
    ui.column({ key = "home-col1", gap = 8, flexGrow = 1 }, cols[1]),
    ui.column({ key = "home-col2", gap = 8, flexGrow = 1 }, cols[2]),
  }))

  local pathValue = view.configPathDraft
  if pathValue == nil then pathValue = S.state.primary or "" end
  table.insert(content, ui.column({ key = "home-config-footer", gap = 8 }, {
    kit.section("Config file"),
    ui.row({ key = "config-path-row", gap = 8, align = "center" }, {
      kit.textInput({
        key = "config-path:" .. tostring(view.configPathGen or 0),
        value = pathValue,
        flexGrow = 1,
        placeholder = "~/.config/niri/config.kdl",
        enabled = not view.configLoading,
        onChange = function(text) view.configPathDraft = text end,
        onSubmit = function(text) view.configPathDraft = text; ctx.switchConfig() end,
      }),
      kit.button("Open", {
        key = "config-open", tooltip = "Load this config file", enabled = not view.configLoading,
        onClick = function() ctx.switchConfig() end,
      }),
      kit.iconButton("refresh", "Reload from disk", function() ctx.reload() end, not view.configLoading,
        "config-reload"),
    }),
    ui.row({ key = "home-tools", gap = 8 }, {
      kit.button("Edit file", {
        key = "home-raw-edit", glyph = "file-text", tooltip = "Edit the plain KDL config manually",
        onClick = function() ctx.go({ name = "raw" }) end,
      }),
      kit.button("Backups", {
        key = "home-backups", glyph = "archive", tooltip = "View saved backups",
        onClick = function() ctx.go({ name = "page", id = "backups" }) end,
      }),
      kit.button("About", {
        key = "home-about", glyph = "info-circle", variant = "ghost",
        onClick = function() ctx.go({ name = "page", id = "about" }) end,
      }),
    }),
  }))
  return { header = header, content = content }
end

-- ------------------------------------------------------------------ keybinds

local function openBind(index)
  local form
  if index and S.state.lists.binds[index + 1] then
    local b = S.state.lists.binds[index + 1]
    form = {
      index = index, combo = b.combo or "", action = b.action or "", argsText = b.argsText or "",
      repeatHeld = b["repeat"] ~= false, allowWhenLocked = b.allowWhenLocked == true,
      overlayTitle = b.overlayTitle or "", cooldownMs = b.cooldownMs ~= nil and tostring(b.cooldownMs) or "",
    }
  else
    form = { index = nil, combo = "Mod+", action = "spawn", argsText = "", repeatHeld = true,
             allowWhenLocked = false, overlayTitle = "", cooldownMs = "" }
  end
  S.view.bindForm = form
  S.view.bindEpoch = (S.view.bindEpoch or 0) + 1
  ctx.go({ name = "bind-edit", index = index })
end

local function renderKeybinds()
  local view = S.view
  local edits = S.state.lists.bindConflicts or {}
  local header = kit.header(ctx, "Keybinds", "Binds from config.kdl. Conflicts are flagged by key combination.", {
    kit.button("Add keybind", { key = "binds-add", glyph = "plus", variant = "primary",
      onClick = function() openBind(nil) end }),
  })
  local content = {}
  local conflictKeys = {}
  for combo, _ in pairs(edits) do table.insert(conflictKeys, combo) end
  table.sort(conflictKeys)
  if #conflictKeys > 0 then
    local parts = {}
    for _, combo in ipairs(conflictKeys) do table.insert(parts, combo) end
    table.insert(content, kit.notice("Duplicate keybindings: " .. table.concat(parts, ", "), "error"))
  end
  table.insert(content, ui.row({ key = "bind-filter-row", gap = 6, align = "center" }, {
    kit.textInput({ key = "bind-filter:" .. tostring(view.bindFilterGen or 0), value = view.bindQuery or "",
                    flexGrow = 1, placeholder = "Filter by key, action or argument…",
                    onChange = function(text) view.bindQuery = text; ctx.render() end }),
    kit.iconButton("eraser", "Clear filter", function()
      view.bindQuery = ""
      view.bindFilterGen = (view.bindFilterGen or 0) + 1
      ctx.render()
    end, true, "bind-filter-clear"),
  }))
  local q = string.lower(noctalia.string.trim(view.bindQuery or ""))
  local binds = S.state.lists.binds or {}
  local shown = 0
  local cap = 80
  for _, b in ipairs(binds) do
    local hay = string.lower(b.combo .. " " .. b.action .. " " .. (b.summary or "") .. " " .. (b.argsText or ""))
    if q == "" or string.find(hay, q, 1, true) then
      if shown < cap then
        local badges = {}
        if (edits[b.combo] or {})[1] and #edits[b.combo] > 1 then
          table.insert(badges, kit.badge("Conflict", "error", "bind-conflict:" .. b.index))
        end
        table.insert(content, kit.navRow({
          key = "bind-row:" .. b.index, glyph = "keyboard", title = b.combo,
          subtitle = b.summary, badges = badges,
          onClick = function() openBind(b.index) end,
        }))
        shown = shown + 1
      end
    end
  end
  if #binds == 0 then
    table.insert(content, kit.empty("No keybindings found in your config.", "keyboard"))
  elseif shown == 0 then
    table.insert(content, kit.empty("No keybindings match your filter.", "search-x"))
  elseif shown >= cap then
    table.insert(content, kit.muted("Showing the first " .. cap .. " matches. Use the filter to narrow the list."))
  end
  return { header = header, content = content }
end

local function renderBindEditor()
  local view = S.view
  local form = view.bindForm
  if not form then ctx.home(); return renderHome() end
  local e = tostring(view.bindEpoch or 0)
  local editing = form.index ~= nil
  local header = kit.header(ctx, editing and "Edit keybind" or "Add keybind",
    editing and ("Bind #" .. tostring(form.index + 1)) or "Adds a bind to config.kdl under binds { }")
  local function textField(label, field, placeholder, hint)
    local children = {
      ui.label({ text = label, fontSize = kit.FONT.body }),
      kit.muted(hint or "", { fontSize = kit.FONT.caption }),
      kit.textInput({
        key = "bf:" .. field .. ":" .. e, value = tostring(form[field] or ""), placeholder = placeholder or "",
        flexGrow = 1,
        onChange = function(text) form[field] = text end,
        onSubmit = function(text) form[field] = text; ctx.render() end,
      }),
    }
    return ui.column({ key = "bfrow:" .. field, gap = 4 }, children)
  end
  local options = {}
  local selected = 0
  for i, a in ipairs(COMMON_ACTIONS) do
    table.insert(options, a)
    if a == form.action then selected = i - 1 end
  end
  local actionKnown = false
  for _, a in ipairs(COMMON_ACTIONS) do if a == form.action then actionKnown = true end end
  if not actionKnown then
    table.insert(options, "Custom: " .. tostring(form.action or ""))
  end
  local actionForm = {
    textField("Key combination", "combo", "e.g. Mod+Shift+T", "Modifiers + XKB key name, joined with +."),
    ui.column({ key = "bfrow:quickaction", gap = 4 }, {
      kit.muted("Quick pick an action", { fontSize = kit.FONT.caption }),
      kit.select("bf:quickaction", options, selected, function(idx)
        local a = COMMON_ACTIONS[idx + 1]
        if a then
          form.action = a
          view.bindEpoch = (view.bindEpoch or 0) + 1
          ctx.render()
        end
      end, { width = 260 }),
    }),
    textField("Action", "action", "e.g. spawn, spawn-sh, close-window", "Any niri action name."),
    textField("Arguments (KDL)", "argsText", 'e.g. "kitty" "--class" "KittyFloat"', "Leave empty for actions without arguments."),
    textField("Hotkey overlay title (optional)", "overlayTitle", "", "Shown instead of the action when the overlay is visible."),
    textField("Cooldown ms (optional)", "cooldownMs", "e.g. 150", ""),
    kit.optionRow("bfrow:repeat", "Repeat while held", kit.toggle("bf:repeat", form.repeatHeld, function(v)
      form.repeatHeld = v; ctx.render()
    end), "Writes repeat=false when disabled."),
    kit.optionRow("bfrow:locked", "Allow while locked", kit.toggle("bf:locked", form.allowWhenLocked, function(v)
      form.allowWhenLocked = v; ctx.render()
    end), "Writes allow-when-locked."),
  }
  local actionsRow = {}
  if editing then
    table.insert(actionsRow, kit.confirmButton(ctx, { key = "bind-remove", text = "Remove keybind", armedText = "Confirm remove",
      glyph = "trash", variant = "outline" }, function()
      ctx.mutate("bind", { op = "remove", index = form.index }, function() ctx.back() end)
    end))
  end
  table.insert(actionsRow, kit.button("Cancel", { key = "bind-cancel", glyph = "x", onClick = function() ctx.back() end }))
  table.insert(actionsRow, kit.button("Save keybind", { key = "bind-save", glyph = "check", variant = "primary", onClick = function()
    local req = {
      op = editing and "update" or "add", index = form.index,
      combo = form.combo, action = form.action, argsText = form.argsText,
      ["repeat"] = form.repeatHeld, allowWhenLocked = form.allowWhenLocked,
      overlayTitle = form.overlayTitle, cooldownMs = form.cooldownMs == "" and nil or form.cooldownMs,
    }
    ctx.mutate("bind", req, function()
      S.view.bindForm = nil
      ctx.back()
    end)
  end }))
  local content = {
    kit.card({ key = "bindform", gap = 10 }, actionForm),
    ui.row({ key = "bindform-actions", gap = 8, justify = "end" }, actionsRow),
  }
  local kids = {}
  for _, n in ipairs(content) do if n ~= nil then table.insert(kids, n) end end
  return { header = header, content = kids }
end

-- ------------------------------------------------------------------ rules

local function defaultRuleForm(kind)
  local isLayer = kind == "layer"
  local match = { ["at-startup"] = false }
  local exclude = { ["at-startup"] = false }
  if isLayer then
    match.namespace, match.layer = "", ""
    exclude.namespace, exclude.layer = "", ""
  else
    match["app-id"], match.title = "", ""
    exclude["app-id"], exclude.title = "", ""
    for _, item in ipairs(RULE_WINDOW_MATCH_FIELDS) do
      local name = item[1]
      if name ~= "at-startup" then match[name] = false; exclude[name] = false end
    end
  end
  local actions = {
    ["block-out-from"] = "",
    opacity = "",
    ["geometry-corner-radius"] = "",
  }
  if isLayer then
    for _, item in ipairs(RULE_LAYER_ACTIONS) do actions[item[1]] = false end
  else
    for _, item in ipairs(RULE_WINDOW_ACTIONS) do actions[item[1]] = false end
    actions["open-on-output"] = ""
    actions["default-column-display"] = ""
    actions["default-column-width-mode"] = ""
    actions["default-column-width-value"] = ""
    actions["default-window-height-mode"] = ""
    actions["default-window-height-value"] = ""
    actions["floating-x"] = ""
    actions["floating-y"] = ""
    actions["floating-relative-to"] = ""
    actions["min-width"] = ""
    actions["min-height"] = ""
    actions["max-width"] = ""
    actions["max-height"] = ""
  end
  return { match = match, exclude = exclude, actions = actions }
end

local function cloneRuleForm(kind, src)
  local base = defaultRuleForm(kind)
  if type(src) == "table" then
    for _, section in ipairs({ "match", "exclude", "actions" }) do
      local values = src[section]
      if type(values) == "table" then
        for k, v in pairs(values) do base[section][k] = v end
      end
    end
  end
  return base
end

local function ruleSectionCount(section)
  local n = 0
  for _, v in pairs(section or {}) do
    if v == true then n = n + 1
    elseif type(v) == "string" and v ~= "" then n = n + 1 end
  end
  return n
end

local function openRule(kind, index)
  local r
  if index ~= nil and kind then
    local list = kind == "layer" and S.state.lists.layerRules or S.state.lists.windowRules
    r = list and list[index + 1]
  end
  local view = S.view
  view.ruleKind = kind
  view.ruleForm = cloneRuleForm(kind, r and r.form)
  view.ruleMode = "gui"
  view.ruleExcludeOpen = ruleSectionCount(view.ruleForm.exclude) > 0
  local text = r and r.text
  if not text then
    text = kind == "layer" and 'layer-rule {\n    match namespace="^waybar$"\n}' or
      'window-rule {\n    match app-id=r#"^app-id$"#\n}'
  end
  view.ruleText = text
  view.ruleEpoch = (view.ruleEpoch or 0) + 1
  ctx.go({ name = "rule-edit", kind = kind, index = index })
end

local function renderRules(kind)
  local isLayer = kind == "layer"
  local list = isLayer and S.state.lists.layerRules or S.state.lists.windowRules
  local title = isLayer and "Layer Rules" or "Window Rules"
  local header = kit.header(ctx, title,
    isLayer and "Rules for layer-shell surfaces (bars, panels, notifications). Built with forms or raw KDL, validated on save." or
      "Rules for regular windows. Built with forms or raw KDL, validated on save.", {
    kit.button("Add rule", { key = "rules-add:" .. kind, glyph = "plus", variant = "primary",
      onClick = function() openRule(kind, nil) end }),
  })
  local content = {}
  if not list or #list == 0 then
    table.insert(content, kit.empty("No " .. (isLayer and "layer" or "window") .. " rules configured yet.", "layers"))
  end
  for _, r in ipairs(list or {}) do
    local children = {
      ui.row({ key = "rulehead:" .. kind .. ":" .. r.index, gap = 8, align = "center" }, {
        ui.glyph({ name = isLayer and "layers" or "app-window", size = kit.GLYPH.row, color = "primary" }),
        ui.label({ text = r.summary, fontSize = kit.FONT.body, flexGrow = 1, maxLines = 2 }),
      }),
      kit.muted(r.text, { fontSize = kit.FONT.caption, maxLines = 4 }),
      ui.row({ key = "rulebtns:" .. kind .. ":" .. r.index, gap = 6, justify = "end", align = "center" }, {
        kit.iconButton("arrow-up", "Move up", function()
          ctx.mutate("rule", { kind = kind, op = "move-up", index = r.index })
        end, r.index > 0, "rule-up:" .. kind .. ":" .. r.index),
        kit.iconButton("arrow-down", "Move down", function()
          ctx.mutate("rule", { kind = kind, op = "move-down", index = r.index })
        end, r.index < #list - 1, "rule-down:" .. kind .. ":" .. r.index),
        kit.iconButton("copy", "Duplicate", function()
          ctx.mutate("rule", { kind = kind, op = "duplicate", index = r.index })
        end, true, "rule-dup:" .. kind .. ":" .. r.index),
        kit.button("Edit", { key = "rule-edit:" .. kind .. ":" .. r.index, glyph = "pencil",
          onClick = function() openRule(kind, r.index) end }),
        kit.confirmButton(ctx, { key = "rule-remove:" .. kind .. ":" .. r.index, text = "Remove",
          armedText = "Confirm remove", glyph = "trash" }, function()
          ctx.mutate("rule", { kind = kind, op = "remove", index = r.index })
        end),
      }),
    }
    table.insert(content, kit.card({ key = "rulecard:" .. kind .. ":" .. r.index, gap = 8 }, children))
  end
  return { header = header, content = content }
end

local function renderRuleEditor()
  local view = S.view
  local r = route()
  local kind = r.kind == "layer" and "layer" or "window"
  local index = r.index
  if not view.ruleForm or view.ruleKind ~= kind then
    openRule(kind, index)
    return { header = kit.header(ctx, "Opening rule…"), content = { kit.loading("Loading rule…") } }
  end
  local isLayer = kind == "layer"
  local form = view.ruleForm
  local e = tostring(view.ruleEpoch or 0)
  local formKey = "rule:" .. e
  local editing = index ~= nil
  local mode = view.ruleMode or "gui"
  local title = (isLayer and "Layer rule" or "Window rule") .. (editing and (" #" .. tostring(index + 1)) or " (new)")
  local header = kit.header(ctx, title,
    "Build the rule with form controls, or switch to raw KDL. Changes are validated by niri before saving.", {
      kit.button("Form", { key = "rule-mode-gui", glyph = "list", variant = mode == "gui" and "primary" or "ghost",
        onClick = function() view.ruleMode = "gui"; ctx.render() end }),
      kit.button("Raw KDL", { key = "rule-mode-raw", glyph = "code", variant = mode == "raw" and "primary" or "ghost",
        onClick = function() view.ruleMode = "raw"; ctx.render() end }),
    })

  local function textStack(label, hint, key, value, placeholder, width, flexGrow, onChange, onSubmit)
    local kids = { ui.label({ text = label, fontSize = kit.FONT.body }) }
    if hint and hint ~= "" then
      table.insert(kids, kit.muted(hint, { fontSize = kit.FONT.caption }))
    end
    table.insert(kids, kit.textInput({
      key = key, value = tostring(value or ""), placeholder = placeholder or "",
      width = width, flexGrow = flexGrow, onChange = onChange, onSubmit = onSubmit,
    }))
    return ui.column({ key = key .. ":field", gap = 4, flexGrow = flexGrow }, kids)
  end

  local function selectStack(label, hint, key, labels, values, current, onPick, width)
    local idx = 0
    for i, v in ipairs(values) do
      if tostring(current or "") == v then idx = i - 1 end
    end
    local kids = { ui.label({ text = label, fontSize = kit.FONT.body }) }
    if hint and hint ~= "" then
      table.insert(kids, kit.muted(hint, { fontSize = kit.FONT.caption }))
    end
    table.insert(kids, kit.select(key, labels, idx, function(i)
      onPick(values[i + 1] or "")
      ctx.render()
    end, { width = width or 220 }))
    return ui.column({ key = key .. ":field", gap = 4 }, kids)
  end

  local function toggleGrid(keyBase, items, target)
    local columns = { {}, {} }
    for i, item in ipairs(items) do
      local name = item[1]
      local row = kit.optionRow(keyBase .. ":o:" .. name, item[2],
        kit.toggle(keyBase .. ":t:" .. name, target[name] == true, function(on)
          target[name] = on
          ctx.render()
        end))
      table.insert(columns[(i % 2 == 1) and 1 or 2], row)
    end
    return ui.row({ key = keyBase .. ":grid", gap = 12, align = "start" }, {
      ui.column({ key = keyBase .. ":col1", gap = 6, flexGrow = 1 }, columns[1]),
      ui.column({ key = keyBase .. ":col2", gap = 6, flexGrow = 1 }, columns[2]),
    })
  end

  local function matchRows(sectionName)
    local target = form[sectionName]
    if type(target) ~= "table" then
      target = {}
      form[sectionName] = target
    end
    local base = formKey .. ":" .. sectionName
    local rows = {}
    if isLayer then
      table.insert(rows, textStack("Namespace (regex)",
        "Layer-shell namespace such as ^waybar$ or ^notifications$. Empty matches any.",
        base .. ":namespace", target.namespace, "e.g. ^waybar$", nil, 1,
        function(t) target.namespace = t end,
        function(t) target.namespace = t; ctx.render() end))
      table.insert(rows, selectStack("Layer", "Restrict to a layer-shell stacking layer.",
        base .. ":layer", { "Any layer", "Background", "Bottom", "Top", "Overlay" },
        { "", "background", "bottom", "top", "overlay" }, target.layer,
        function(v) target.layer = v end, 220))
    else
      table.insert(rows, textStack("App ID (regex)",
        "Wayland app_id such as ^firefox$ or ^org\\.wez\\.Term$. Empty matches any.",
        base .. ":app-id", target["app-id"], "e.g. ^firefox$", nil, 1,
        function(t) target["app-id"] = t end,
        function(t) target["app-id"] = t; ctx.render() end))
      table.insert(rows, textStack("Title (regex)",
        "Window title such as ^Picture-in-Picture$. Empty matches any.",
        base .. ":title", target.title, "e.g. ^Picture-in-Picture$", nil, 1,
        function(t) target.title = t end,
        function(t) target.title = t; ctx.render() end))
    end
    table.insert(rows, toggleGrid(base .. ":bools", isLayer and RULE_LAYER_MATCH_FIELDS or RULE_WINDOW_MATCH_FIELDS, target))
    return rows
  end

  local function sizeStack(label, field, hint, propPlaceholder, fixedPlaceholder)
    local a = form.actions
    local base = formKey .. ":actions:" .. field
    local modes = { "", "auto", "proportion", "fixed" }
    local labels = { "Not set", "Automatic (empty block)", "Proportion (0 to 1)", "Fixed (pixels)" }
    local modeValue = tostring(a[field .. "-mode"] or "")
    local idx = 0
    for i, v in ipairs(modes) do
      if modeValue == v then idx = i - 1 end
    end
    local kids = {
      ui.label({ text = label, fontSize = kit.FONT.body }),
      kit.muted(hint, { fontSize = kit.FONT.caption }),
      kit.select(base .. ":mode", labels, idx, function(i)
        local picked = modes[i + 1] or ""
        a[field .. "-mode"] = picked
        if picked == "" or picked == "auto" then a[field .. "-value"] = "" end
        ctx.render()
      end, { width = 220 }),
    }
    if modeValue == "proportion" or modeValue == "fixed" then
      table.insert(kids, kit.textInput({
        key = base .. ":value", value = tostring(a[field .. "-value"] or ""),
        placeholder = modeValue == "proportion" and propPlaceholder or fixedPlaceholder,
        width = 180,
        onChange = function(t) a[field .. "-value"] = t end,
        onSubmit = function(t) a[field .. "-value"] = t; ctx.render() end,
      }))
    end
    return ui.column({ key = base .. ":field", gap = 4 }, kids)
  end

  local function actionRows()
    local a = form.actions
    if type(a) ~= "table" then
      a = {}
      form.actions = a
    end
    local base = formKey .. ":actions"
    local rows = {}
    table.insert(rows, toggleGrid(base .. ":bools", isLayer and RULE_LAYER_ACTIONS or RULE_WINDOW_ACTIONS, a))
    if not isLayer then
      table.insert(rows, textStack("Open on output", "Output connector name such as eDP-1 or HDMI-A-1.",
        base .. ":open-on-output", a["open-on-output"], "e.g. eDP-1", 220, nil,
        function(t) a["open-on-output"] = t end,
        function(t) a["open-on-output"] = t; ctx.render() end))
      table.insert(rows, selectStack("Default column display", "Initial display mode for windows opened by this rule.",
        base .. ":default-column-display", { "Not set", "Normal", "Tabbed" }, { "", "normal", "tabbed" },
        a["default-column-display"], function(v) a["default-column-display"] = v end, 220))
      table.insert(rows, sizeStack("Default column width",
        "default-column-width", "Proportion leaves width flexible; fixed sets pixel width.",
        "e.g. 0.5", "e.g. 800"))
      table.insert(rows, sizeStack("Default window height",
        "default-window-height", "Proportion leaves height flexible; fixed sets pixel height.",
        "e.g. 0.6", "e.g. 600"))

      local relValues = { "", "top-left", "top-right", "bottom-left", "bottom-right" }
      local relLabels = { "Any corner", "Top left", "Top right", "Bottom left", "Bottom right" }
      local relIdx = 0
      local relCurrent = tostring(a["floating-relative-to"] or "")
      for i, v in ipairs(relValues) do if relCurrent == v then relIdx = i - 1 end end
      table.insert(rows, ui.column({ key = base .. ":floating-field", gap = 4 }, {
        ui.label({ text = "Floating position", fontSize = kit.FONT.body }),
        kit.muted("Both X and Y are needed to enable. Coordinates are in logical pixels.", { fontSize = kit.FONT.caption }),
        ui.row({ key = base .. ":floating-row", gap = 8, align = "center" }, {
          kit.textInput({ key = base .. ":floating-x", value = tostring(a["floating-x"] or ""), placeholder = "X", width = 90,
            onChange = function(t) a["floating-x"] = t end,
            onSubmit = function(t) a["floating-x"] = t; ctx.render() end }),
          kit.textInput({ key = base .. ":floating-y", value = tostring(a["floating-y"] or ""), placeholder = "Y", width = 90,
            onChange = function(t) a["floating-y"] = t end,
            onSubmit = function(t) a["floating-y"] = t; ctx.render() end }),
          kit.select(base .. ":floating-relative", relLabels, relIdx, function(i)
            a["floating-relative-to"] = relValues[i + 1] or ""
            ctx.render()
          end, { width = 160 }),
        }),
      }))

      local function compactNumber(label, field, placeholder)
        return ui.column({ key = base .. ":" .. field .. ":field", gap = 4, flexGrow = 1 }, {
          ui.label({ text = label, fontSize = kit.FONT.body }),
          kit.textInput({
            key = base .. ":" .. field, value = tostring(a[field] or ""), placeholder = placeholder,
            flexGrow = 1,
            onChange = function(t) a[field] = t end,
            onSubmit = function(t) a[field] = t; ctx.render() end,
          }),
        })
      end
      table.insert(rows, ui.row({ key = base .. ":minsize-row", gap = 10, align = "start" }, {
        compactNumber("Minimum width (px)", "min-width", "e.g. 400"),
        compactNumber("Minimum height (px)", "min-height", "e.g. 300"),
      }))
      table.insert(rows, ui.row({ key = base .. ":maxsize-row", gap = 10, align = "start" }, {
        compactNumber("Maximum width (px)", "max-width", "e.g. 1200"),
        compactNumber("Maximum height (px)", "max-height", "e.g. 900"),
      }))
    end
    table.insert(rows, textStack("Opacity", "Float from 0 to 1. Leave empty to not set.",
      base .. ":opacity", a.opacity, "e.g. 0.9", 180, nil,
      function(t) a.opacity = t end,
      function(t) a.opacity = t; ctx.render() end))
    table.insert(rows, textStack("Corner radius (px)", "Leave empty to not set.",
      base .. ":geometry-corner-radius", a["geometry-corner-radius"], "e.g. 12", 180, nil,
      function(t) a["geometry-corner-radius"] = t end,
      function(t) a["geometry-corner-radius"] = t; ctx.render() end))
    table.insert(rows, selectStack("Block out from", "Hide the window or surface from capture tools.",
      base .. ":block-out-from", { "Not set", "Screen capture", "Screencast" },
      { "", "screen-capture", "screencast" }, a["block-out-from"],
      function(v) a["block-out-from"] = v end, 220))
    return rows
  end

  local content = {}
  if mode == "raw" then
    table.insert(content, kit.notice("Raw KDL is written directly and replaces the whole rule when applied. " ..
      "It is validated with niri before saving.", "info", nil, "rule-help"))
    table.insert(content, kit.textInput({
      key = "rule-text:" .. e, value = view.ruleText or "", multiline = true,
      height = 380, fontSize = kit.FONT.small, flexGrow = 1,
      onChange = function(text) view.ruleText = text end,
      onSubmit = function(text) view.ruleText = text end,
    }))
  else
    table.insert(content, kit.section("Match"))
    table.insert(content, kit.card({ key = formKey .. ":match-card", gap = 8 }, matchRows("match")))
    local excludeOpen = view.ruleExcludeOpen == true
    local excludeCount = ruleSectionCount(form.exclude)
    local excludeRows = {
      ui.row({ key = formKey .. ":exclude-head", gap = 8, align = "center" }, {
        ui.label({ text = "Exclude conditions", fontSize = kit.FONT.body, fontWeight = "bold", flexGrow = 1 }),
        kit.button(excludeOpen and "Hide" or (excludeCount > 0 and ("Show (" .. excludeCount .. " active)") or "Show"), {
          key = formKey .. ":exclude-toggle", glyph = excludeOpen and "chevron-up" or "chevron-down", variant = "ghost",
          onClick = function() view.ruleExcludeOpen = not excludeOpen; ctx.render() end,
        }),
      }),
    }
    if excludeOpen then
      for _, node in ipairs(matchRows("exclude")) do table.insert(excludeRows, node) end
    else
      table.insert(excludeRows, kit.muted("Skip windows or surfaces that match these conditions.", { fontSize = kit.FONT.caption }))
    end
    table.insert(content, kit.card({ key = formKey .. ":exclude-card", gap = 8 }, excludeRows))
    table.insert(content, kit.section("Actions"))
    table.insert(content, kit.card({ key = formKey .. ":actions-card", gap = 8 }, actionRows()))
    table.insert(content, kit.notice("Unknown directives already in this rule stay untouched. Form changes enter the draft only after Apply rule.",
      "info", nil, "rule-form-note"))
  end

  local applyLabel = editing and "Apply rule" or "Add rule"
  table.insert(content, ui.row({ key = formKey .. ":footer", gap = 8, justify = "end", align = "center" }, {
    kit.muted(mode == "gui" and "A backup is made when the draft is saved." or
      "The whole rule block is replaced when you apply.", { flexGrow = 1 }),
    kit.button("Cancel", { key = formKey .. ":cancel", glyph = "x", onClick = function()
      S.view.ruleForm = nil
      S.view.ruleText = nil
      S.view.ruleMode = nil
      S.view.ruleExcludeOpen = nil
      ctx.back()
    end }),
    kit.button(applyLabel, { key = formKey .. ":apply", glyph = "check", variant = "primary", onClick = function()
      local req = { kind = kind, op = editing and "update" or "add", index = index }
      if mode == "gui" then req.form = form else req.text = view.ruleText or "" end
      ctx.mutate("rule", req, function()
        S.view.ruleForm = nil
        S.view.ruleText = nil
        S.view.ruleMode = nil
        S.view.ruleExcludeOpen = nil
        ctx.back()
      end)
    end }),
  }))
  return { header = header, content = content }
end

-- ------------------------------------------------------------------ outputs

local function outputFieldRow(out, field, label, value, placeholder, width)
  local key = "out:" .. out.name .. ":" .. field
  local view = S.view
  local text = view.outText[key]
  if text == nil then text = tostring(value or "") end
  return ui.row({ key = "ofrow:" .. key, gap = 8, align = "center" }, {
    ui.label({ text = label, fontSize = kit.FONT.body, flexGrow = 1 }),
    kit.textInput({ key = "of:" .. key .. ":" .. ctx.gen(key), value = text, width = width or 150,
                    placeholder = placeholder or "", onChange = function(t) view.outText[key] = t end,
                    onSubmit = function(t) view.outText[key] = t; ctx.applyOutput(out.name, field, t) end }),
    kit.button("Apply", { key = "ofapply:" .. key, onClick = function()
      local raw = view.outText[key]
      if raw == nil then raw = tostring(value or "") end
      ctx.applyOutput(out.name, field, raw)
    end }),
  })
end

function ctx.applyOutput(name, field, raw)
  local value = raw
  if field == "x" or field == "y" or field == "scale" then
    value = noctalia.string.trim(tostring(raw or ""))
    if value == "" then value = nil else
      local n = tonumber(value)
      if not n then ctx.flash(field .. " must be a number.", "error"); return end
      value = field == "scale" and n or math.floor(n + 0.5)
    end
  end
  helper.call("output-set", { name = name, field = field, value = value }, function(err, data)
    if err then ctx.flash(err.error, "error"); return end
    local key = "out:" .. name .. ":" .. field
    S.view.outText[key] = nil
    ctx.bump(key)
    if data and data.state then applyState(data.state) end
    ctx.render()
  end)
end

local function renderOutputs()
  local view = S.view
  local header = kit.header(ctx, "Outputs",
    S.state.niriRunning and "Live information from `niri msg --json outputs` plus configured output blocks." or
      "niri is not running in this session; only configured output blocks are shown.", {
    kit.iconButton("refresh", "Refresh live outputs and state", function() ctx.refreshState() end, true, "out-refresh"),
  })
  local content = {}
  local outputs = S.state.lists.outputs or {}
  if #outputs == 0 then
    table.insert(content, kit.empty("No outputs reported. Connect a monitor or refresh.", "monitor"))
  end
  for _, out in ipairs(outputs) do
    local f = out.fields or {}
    local live = out.live
    local titleKids = {
      ui.label({ text = out.name, fontSize = kit.FONT.large, fontWeight = "bold" }),
    }
    if live then
      table.insert(titleKids, kit.muted((live.make or "") .. " " .. (live.model or "")))
    end
    local headKids = {
      ui.glyph({ name = "monitor", size = kit.GLYPH.row, color = "primary" }),
      ui.column({ key = "outtitle:" .. out.name, gap = 0, flexGrow = 1 }, titleKids),
    }
    if live then table.insert(headKids, kit.badge("Live", "primary", "outlive:" .. out.name)) end
    if out.configured then table.insert(headKids, kit.badge("In config", "tertiary", "outcfg:" .. out.name)) end
    local kids = {
      ui.row({ key = "outhead:" .. out.name, gap = 10, align = "center" }, headKids),
    }
    if live then
      local modes = live.modes or {}
      local modeParts = {}
      for _, m in ipairs(modes) do
        table.insert(modeParts, tostring(m.width) .. "×" .. tostring(m.height) .. "@" .. string.format("%.1f", m.refresh or 0))
      end
      local logical = live.logical or {}
      table.insert(kids, kit.muted("Live: " .. tostring(logical.width) .. "×" .. tostring(logical.height) ..
        " at (" .. tostring(logical.x) .. ", " .. tostring(logical.y) .. ") · scale " .. tostring(logical.scale) ..
        " · " .. tostring(logical.transform) .. " · VRR " .. (live.vrrSupported and (live.vrrEnabled and "on" or "off") or "unsupported"),
        { fontSize = kit.FONT.caption, maxLines = 3 }))
      if #modeParts > 0 then table.insert(kids, kit.muted("Modes: " .. table.concat(modeParts, ", "), { fontSize = kit.FONT.caption, maxLines = 3 })) end
    end
    if out.configured then
      table.insert(kids, kit.optionRow("out-off:" .. out.name, "Disable this output (off)", kit.toggle("out-off-toggle:" .. out.name,
        f.off == true, function(v) ctx.applyOutput(out.name, "off", v) end)))
      -- Mode select
      local modeOptions, modeSelected = { "Automatic (highest available)" }, 0
      if live then
        for i, m in ipairs(live.modes or {}) do
          table.insert(modeOptions, tostring(m.width) .. "x" .. tostring(m.height) .. "@" .. string.format("%.3f", m.refresh or 0) ..
            (m.preferred and " (preferred)" or ""))
          if m.current then modeSelected = i end
        end
      end
      local configuredMode = tostring(f.mode or "")
      local modeIndex = nil
      if configuredMode ~= "" then
        for i, opt in ipairs(modeOptions) do
          local plain = string.gsub(opt, " %(preferred%)$", "")
          if plain == configuredMode then modeIndex = i - 1 end
        end
        if not modeIndex then
          table.insert(modeOptions, configuredMode .. " (configured)")
          modeIndex = #modeOptions - 1
        end
      end
      table.insert(kids, kit.optionRow("out-mode:" .. out.name, "Mode", kit.select("out-mode-select:" .. out.name,
        modeOptions, modeIndex or 0, function(idx, text)
          if idx == 0 then ctx.applyOutput(out.name, "mode", "")
          elseif modeIndex and idx == modeIndex and string.find(modeOptions[idx + 1], " (configured)", 1, true) then
            return
          else
            local value = string.gsub(modeOptions[idx + 1], " %(preferred%)$", "")
            value = string.gsub(value, " %(configured%)$", "")
            ctx.applyOutput(out.name, "mode", value)
          end
        end, { flexGrow = 1 })))
      table.insert(kids, outputFieldRow(out, "scale", "Scale", f.scale ~= nil and tostring(f.scale) or "", "e.g. 1.5 or 1.0"))
      local transforms = { "normal", "90", "180", "270", "flipped", "flipped-90", "flipped-180", "flipped-270" }
      local tSel = 0
      for i, t in ipairs(transforms) do if t == (f.transform ~= "" and f.transform or "normal") then tSel = i - 1 end end
      table.insert(kids, kit.optionRow("out-transform:" .. out.name, "Transform", kit.select("out-transform-select:" .. out.name,
        transforms, tSel, function(idx) ctx.applyOutput(out.name, "transform", transforms[idx + 1] or "normal") end,
        { flexGrow = 1 })))
      table.insert(kids, kit.optionRow("out-vrr:" .. out.name, "Variable refresh rate", kit.toggle("out-vrr-toggle:" .. out.name,
        f.vrr == true, function(v) ctx.applyOutput(out.name, "vrr", v) end)))
      table.insert(kids, outputFieldRow(out, "x", "Position X", f.x ~= nil and tostring(f.x) or "", "logical px", 130))
      table.insert(kids, outputFieldRow(out, "y", "Position Y", f.y ~= nil and tostring(f.y) or "", "logical px", 130))
      table.insert(kids, ui.row({ key = "outactions:" .. out.name, gap = 8, justify = "end" }, {
        kit.confirmButton(ctx, { key = "out-remove:" .. out.name, text = "Remove output block", armedText = "Confirm remove effect",
          glyph = "trash" }, function()
          ctx.mutate("output-remove", { name = out.name })
        end),
      }))
    else
      table.insert(kids, ui.row({ key = "outaddrow:" .. out.name, gap = 8 }, {
        kit.button("Add output configuration block", { key = "outadd:" .. out.name, glyph = "plus",
          onClick = function() ctx.mutate("output-add", { name = out.name }) end }),
      }))
    end
    table.insert(content, kit.card({ key = "outcard:" .. out.name, gap = 8 }, kids))
  end

  local draft = view.outAddName or ""
  table.insert(content, kit.section("Add an output block"))
  table.insert(content, kit.card({ key = "out-add-card", gap = 8 }, {
    kit.muted("For monitors not currently connected, enter the connector name (e.g. HDMI-A-1, DP-1)."),
    ui.row({ key = "out-add-row", gap = 6, align = "center" }, {
      kit.textInput({ key = "out-add:" .. tostring(view.outAddGen or 0), value = draft, flexGrow = 1,
                      placeholder = "Connector name, e.g. HDMI-A-1",
                      onChange = function(t) view.outAddName = t end }),
      kit.button("Add", { key = "out-add-btn", glyph = "plus", variant = "outline", onClick = function()
        local name = noctalia.string.trim(view.outAddName or "")
        if name == "" then ctx.flash("Enter an output name first.", "warning"); return end
        ctx.mutate("output-add", { name = name }, function()
          view.outAddName = ""
          view.outAddGen = (view.outAddGen or 0) + 1
        end)
      end }),
    }),
  }))
  return { header = header, content = content }
end

-- ------------------------------------------------------------------ environment & startup

local function renderEnvironment()
  local view = S.view
  local header = kit.header(ctx, "Environment & Startup", "Environment variables and processes spawned when niri starts.")
  local content = {}

  local envDraft = view.envDraft or { name = "", value = "" }
  view.envDraft = envDraft
  local envRows = {}
  for _, e in ipairs(S.state.lists.environment or {}) do
    table.insert(envRows, ui.row({ key = "envrow:" .. e.index, gap = 8, align = "center" }, {
      ui.label({ text = e.name, fontSize = kit.FONT.body, fontWeight = "bold" }),
      ui.label({ text = e.value, fontSize = kit.FONT.body, color = kit.MUTED, flexGrow = 1, maxLines = 2 }),
      kit.confirmButton(ctx, { key = "env-remove:" .. e.index, text = "Remove", armedText = "Confirm remove",
        glyph = "trash" }, function()
        ctx.mutate("env", { op = "remove", index = e.index })
      end),
    }))
  end
  if #envRows == 0 then table.insert(envRows, kit.muted("No environment variables set in config.kdl.")) end
  table.insert(envRows, ui.row({ key = "env-add-row", gap = 6, align = "center" }, {
    kit.textInput({ key = "env-name:" .. tostring(view.envGen or 0), value = envDraft.name, width = 180,
                    placeholder = "VARIABLE_NAME", onChange = function(t) envDraft.name = t end }),
    kit.textInput({ key = "env-value:" .. tostring(view.envGen or 0), value = envDraft.value, flexGrow = 1,
                    placeholder = "value", onChange = function(t) envDraft.value = t end }),
    kit.button("Add", { key = "env-add-btn", glyph = "plus", onClick = function()
      ctx.mutate("env", { op = "add", name = envDraft.name, value = envDraft.value }, function()
        view.envDraft = { name = "", value = "" }
        view.envGen = (view.envGen or 0) + 1
      end)
    end }),
  }))
  table.insert(content, kit.section("Environment variables"))
  table.insert(content, kit.card({ key = "envcard", gap = 8 }, envRows))

  local stDraft = view.startupDraft or { kind = "spawn", text = "" }
  view.startupDraft = stDraft
  local stRows = {}
  for _, s in ipairs(S.state.lists.startup or {}) do
    table.insert(stRows, ui.row({ key = "strow:" .. s.index, gap = 8, align = "center" }, {
      kit.badge(s.kind == "spawn-sh" and "spawn-sh" or "spawn", s.kind == "spawn-sh" and "tertiary" or "primary",
        "stbadge:" .. s.index),
      ui.label({ text = s.text, fontSize = kit.FONT.small, flexGrow = 1, maxLines = 3 }),
      kit.iconButton("arrow-up", "Move up", function()
        ctx.mutate("startup", { op = "move-up", index = s.index })
      end, s.index > 0, "st-up:" .. s.index),
      kit.iconButton("arrow-down", "Move down", function()
        ctx.mutate("startup", { op = "move-down", index = s.index })
      end, s.index < #S.state.lists.startup - 1, "st-down:" .. s.index),
      kit.confirmButton(ctx, { key = "st-remove:" .. s.index, text = "Remove", armedText = "Confirm remove",
        glyph = "trash" }, function()
        ctx.mutate("startup", { op = "remove", index = s.index })
      end),
    }))
  end
  if #stRows == 0 then table.insert(stRows, kit.muted("No startup commands configured.")) end
  table.insert(stRows, ui.row({ key = "st-add-row", gap = 6, align = "center" }, {
    kit.select("st-kind:" .. tostring(view.stGen or 0), { "spawn-at-startup", "spawn-sh-at-startup" },
      stDraft.kind == "spawn-sh" and 1 or 0, function(idx) stDraft.kind = idx == 1 and "spawn-sh" or "spawn"; ctx.render() end,
      { width = 190 }),
    kit.textInput({ key = "st-text:" .. tostring(view.stGen or 0), value = stDraft.text, flexGrow = 1,
                    placeholder = stDraft.kind == "spawn-sh" and "shell command" or '"command" "arg1"',
                    onChange = function(t) stDraft.text = t end }),
    kit.button("Add", { key = "st-add-btn", glyph = "plus", onClick = function()
      ctx.mutate("startup", { op = "add", kind = stDraft.kind, text = stDraft.text }, function()
        view.startupDraft = { kind = stDraft.kind, text = "" }
        view.stGen = (view.stGen or 0) + 1
      end)
    end }),
  }))
  table.insert(content, kit.section("Startup commands"))
  table.insert(content, kit.card({ key = "stcard", gap = 8 }, stRows))
  return { header = header, content = content }
end

-- ------------------------------------------------------------------ review

local function renderReview()
  local header = kit.header(ctx, "Review & Save", S.state.primary)
  local r = ctx.view.review
  local content = {}
  if ctx.view.saveError then
    table.insert(content, kit.notice("Save failed: " .. ctx.view.saveError, "error"))
  end
  if not r or r.loading then
    table.insert(content, kit.loading("Computing diff…"))
    return { header = header, content = content }
  end
  if r.error then
    table.insert(content, kit.notice(r.error, "error"))
    table.insert(content, kit.button("Try again", { key = "review-retry", glyph = "refresh",
      onClick = function() ctx.loadReview() end }))
    return { header = header, content = content }
  end
  local validation = r.validation
  table.insert(content, ui.row({ key = "review-actions", gap = 8, align = "center" }, {
    kit.button("Validate now", { key = "review-validate", glyph = "shield-check", enabled = not r.validating,
      onClick = function() ctx.validateReview() end }),
    kit.button(S.saving and "Saving…" or "Save & apply", { key = "review-save", glyph = "check", variant = "primary",
      enabled = r.dirty and not S.saving, onClick = function() ctx.save() end }),
    kit.muted(r.dirty and "niri validate runs before anything is written. A backup is created first." or
      "There are no unsaved changes.", { flexGrow = 1 }),
  }))
  if validation then
    if validation.valid then
      table.insert(content, kit.notice("niri validate accepted the draft configuration.", "info", nil, "review-valid"))
    else
      table.insert(content, ui.column({ key = "review-invalid", gap = 6 }, {
        kit.notice("niri validate rejected the draft configuration:", "error", nil, "review-invalid-head"),
        kit.card({ key = "review-invalid-card", padding = 10 }, {
          ui.label({ text = validation.output ~= "" and validation.output or "No output.", fontSize = kit.FONT.caption,
                     maxLines = 40 }),
        }),
      }))
    end
  end
  if not r.dirty then
    table.insert(content, kit.empty("No unsaved changes. Edit a setting to see a diff here.", "git-compare"))
    return { header = header, content = content }
  end
  table.insert(content, kit.section("Unified diff"))
  local diffLines = {}
  local count = 0
  local maxLines = 400
  local truncated = false
  for line in string.gmatch((r.diff or "") .. "\n", "([^\n]*)\n") do
    count = count + 1
    if count > maxLines then truncated = true; break end
    local color = nil
    local first = string.sub(line, 1, 1)
    if string.sub(line, 1, 3) == "+++" or string.sub(line, 1, 3) == "---" then color = "primary"
    elseif first == "+" then color = "primary"
    elseif first == "-" then color = "error"
    elseif string.sub(line, 1, 2) == "@@" then color = "tertiary"
    elseif first == " " then color = kit.MUTED end
    table.insert(diffLines, ui.label({ key = "diff:" .. count, text = line ~= "" and line or " ", fontSize = 10,
                                      color = color, maxLines = 1 }))
  end
  if truncated then
    table.insert(diffLines, kit.muted("Diff truncated after " .. maxLines .. " lines; save or inspect the config file for the rest."))
  end
  table.insert(content, kit.card({ key = "review-diff-card", padding = 10, gap = 1, fill = "surface_container_low" }, diffLines))
  return { header = header, content = content }
end

-- ------------------------------------------------------------------ backups & about

local function renderBackups()
  local header = kit.header(ctx, "Backups", "Snapshots saved before each save or restore (last 10 kept).", {
    kit.button("Create backup now", { key = "backup-create", glyph = "plus", variant = "primary", onClick = function()
      helper.call("backup-create", {}, function(err, data)
        if err then ctx.flash(err.error, "error"); return end
        ctx.view.backups = { items = data.backups or {} }
        ctx.flash("Created backup " .. tostring(data.created or "") .. ".", "info")
      end)
    end }),
  })
  local content = {}
  local b = ctx.view.backups
  if not b or b.loading then
    table.insert(content, kit.loading("Reading backups…"))
    return { header = header, content = content }
  end
  if b.error then
    table.insert(content, kit.notice(b.error, "error"))
    table.insert(content, kit.button("Try again", { key = "backups-retry", glyph = "refresh",
      onClick = function() ctx.loadBackups() end }))
    return { header = header, content = content }
  end
  local items = b.items or {}
  if #items == 0 then
    table.insert(content, kit.empty("No backups yet. One is created automatically before every save.", "archive"))
    return { header = header, content = content }
  end
  for _, item in ipairs(items) do
    table.insert(content, kit.card({ key = "backup:" .. item.name, gap = 6, padding = 10 }, {
      ui.row({ key = "backuphead:" .. item.name, gap = 8, align = "center" }, {
        ui.glyph({ name = "archive", size = kit.GLYPH.row, color = "primary" }),
        ui.column({ key = "backuptext:" .. item.name, gap = 2, flexGrow = 1 }, {
          ui.label({ text = item.name, fontSize = kit.FONT.item, fontWeight = "bold" }),
          kit.muted((item.created or "") .. " · " .. (item.kind or "save") .. " · " ..
            tostring(#(item.files or {})) .. " file(s): " .. table.concat(item.files or {}, ", "), { maxLines = 2 }),
        }),
        kit.confirmButton(ctx, { key = "backup-restore:" .. item.name, text = "Restore", armedText = "Confirm restore",
          glyph = "rotate-ccw" }, function()
          helper.call("restore", { name = item.name }, function(err, data)
            if err then ctx.view.saveError = err.error; ctx.flash(err.error, "error"); return end
            if data and data.state then applyState(data.state) end
            ctx.view.epoch = (ctx.view.epoch or 0) + 1
            ctx.flash("Restored backup " .. item.name .. ".", "info")
            ctx.loadBackups()
          end)
        end),
        kit.confirmButton(ctx, { key = "backup-delete:" .. item.name, text = "Delete", armedText = "Confirm delete",
          glyph = "trash" }, function()
          helper.call("delete-backup", { name = item.name }, function(err, data)
            if err then ctx.flash(err.error, "error"); return end
            ctx.view.backups = { items = data.backups or {} }
            ctx.render()
          end)
        end),
      }),
    }))
  end
  return { header = header, content = content }
end

local function renderAbout()
  local a = S.about or {}
  local header = kit.header(ctx, "About", "Niri Settings for Noctalia")
  local rows = {}
  local function infoRow(label, value)
    table.insert(rows, ui.row({ key = "about:" .. label, gap = 8, align = "center" }, {
      ui.label({ text = label, fontSize = kit.FONT.body, color = kit.MUTED, width = 160 }),
      ui.label({ text = tostring(value or "—"), fontSize = kit.FONT.body, flexGrow = 1, maxLines = 4 }),
    }))
  end
  infoRow("Plugin", (a.pluginId or "zayaan/niri-settings") .. " v" .. tostring(a.version or "0.1.0"))
  infoRow("Niri version", a.niriVersion ~= "" and a.niriVersion or "Unknown")
  infoRow("Session", S.state.niriRunning and "niri is running (NIRI_SOCKET set)" or "niri IPC is not available")
  infoRow("Config path", S.state.primary)
  infoRow("Source files", table.concat(S.state.sourceFiles or {}, "\n"))
  infoRow("Draft state", S.state.dirty and (tostring(S.state.pending) .. " unsaved change group(s)") or "Clean — no unsaved changes")
  local content = {
    kit.card({ key = "about-card", gap = 8 }, rows),
    kit.notice(a.inspiration or "Inspired by NiriMod and Umbriel Settings.", "info", nil, "about-credit"),
    kit.notice("NiriMod's KDL parser and writer are vendored under MIT. Niri Settings is an independent Noctalia plugin " ..
      "and does not require NiriMod. Changes are validated with `niri validate` and written atomically after a backup.",
      "info", nil, "about-license"),
    kit.notice("Noctalia also manages layout colors in noctalia.kdl through its own theming. If that file is imported, " ..
      "colors written there may be regenerated by Noctalia.", "warning", nil, "about-noctalia"),
  }
  return { header = header, content = content }
end

local function renderRawConfig()
  local view = S.view
  local header = kit.header(ctx, "Raw Config",
    "Plain KDL editor · changes go into the draft and are written only after Review & save.")
  if view.rawError and not view.rawLoaded then
    return {
      header = header,
      content = {
        kit.notice(view.rawError, "error", nil, "raw-load-error"),
        ui.row({ key = "raw-retry-row" }, {
          kit.button("Try again", {
            key = "raw-retry", glyph = "refresh", variant = "primary",
            onClick = function() ctx.loadRawFiles(true) end,
          }),
        }),
      },
    }
  end
  if not view.rawLoaded then
    return { header = header, content = { kit.loading("Loading configuration files…") } }
  end
  local files = view.rawFiles or {}
  if #files == 0 then
    return { header = header, content = { kit.empty("No configuration files found.", "file-text") } }
  end
  local options = {}
  local selected = 0
  local current = nil
  for i, f in ipairs(files) do
    local label = f.display or f.path
    if f.primary then label = label .. " (primary)" end
    local rawText = view.rawTexts[f.path]
    local localDirty = rawText ~= nil and rawText ~= (view.rawBase[f.path] or "")
    if localDirty then
      label = label .. " • edited"
    elseif f.modified then
      label = label .. " • draft modified"
    end
    table.insert(options, label)
    if f.path == view.rawPath then
      selected = i - 1
      current = f
    end
  end
  if not current then
    current = files[1]
    selected = 0
    S.view.rawPath = current.path
  end
  local path = current.path
  local text = view.rawTexts[path]
  if text == nil then text = view.rawBase[path] or current.content or "" end
  local localDirty = text ~= (view.rawBase[path] or "")

  local content = {}
  local toolbarKids = {
    ui.label({ text = "Config file", fontSize = kit.FONT.body, fontWeight = "bold" }),
    kit.select("raw-file-select:" .. tostring(view.rawGen or 0), options, selected, function(idx)
      local picked = files[idx + 1]
      if picked then
        S.view.rawPath = picked.path
        S.view.rawValidation = nil
      end
      ctx.render()
    end, { flexGrow = 1 }),
  }
  if localDirty then table.insert(toolbarKids, kit.badge("Local edits not applied", "tertiary", "raw-local-badge")) end
  if current.modified then table.insert(toolbarKids, kit.badge("Modified in draft", "primary", "raw-modified-badge")) end
  table.insert(toolbarKids, kit.iconButton("refresh", "Reload files from draft", function()
    ctx.loadRawFiles(true)
  end, not view.rawLoading, "raw-files-reload"))
  table.insert(content, ui.row({ key = "raw-toolbar", gap = 8, align = "center" }, toolbarKids))

  local actionKids = {
    kit.button("Apply to draft", {
      key = "raw-apply", glyph = "check", variant = "primary",
      enabled = not view.rawValidating and not view.rawSaving,
      tooltip = "Write this exact text into the draft",
      onClick = function() ctx.rawApply() end,
    }),
    kit.button(view.rawValidating and "Validating…" or (view.rawSaving and "Applying…" or "Validate"), {
      key = "raw-validate", glyph = "shield-check",
      enabled = not view.rawValidating and not view.rawSaving,
      tooltip = "Apply pending edits, then validate the draft with niri validate",
      onClick = function() ctx.rawValidate() end,
    }),
    kit.button("External editor", {
      key = "raw-external", glyph = "external-link",
      enabled = not view.rawValidating and not view.rawSaving,
      tooltip = "Open this file on disk in your external editor",
      onClick = function() ctx.rawOpenExternal() end,
    }),
    kit.muted("Exact file text: comments, spacing and included files are preserved.",
      { fontSize = kit.FONT.caption, flexGrow = 1, maxLines = 2 }),
  }
  table.insert(content, ui.row({ key = "raw-actions", gap = 8, align = "center" }, actionKids))

  if localDirty then
    table.insert(content, kit.notice(
      "This editor has local edits not yet in the draft. Apply to draft or Validate to save them into the draft.",
      "warning", nil, "raw-local-notice"))
  end
  if view.rawValidating then
    table.insert(content, ui.row({ key = "raw-validating-row", gap = 8, align = "center" }, {
      ui.glyph({ name = "loader", size = kit.GLYPH.body, color = "primary" }),
      kit.muted("Running niri validate…"),
    }))
  elseif view.rawValidation then
    local v = view.rawValidation
    if v.valid then
      table.insert(content, kit.notice("Draft is valid according to niri validate.", "info", nil, "raw-validation"))
    else
      local out = v.output ~= "" and v.output or "(niri validate produced no output)"
      table.insert(content, kit.notice("niri validate rejected the draft:\n" .. out, "error", nil, "raw-validation"))
    end
  end
  local lineCount = 1
  for _ in string.gmatch(text, "\n") do lineCount = lineCount + 1 end
  local editorHeight = math.max(430, lineCount * 18 + 24)
  table.insert(content, ui.row({
    key = "raw-editor-frame:" .. tostring(path) .. ":" .. tostring(view.rawGen or 0),
    height = 430,
    flexGrow = 0,
    fill = "surface_container_low",
    border = "outline_variant",
    borderWidth = 1,
    radius = kit.RADIUS.md,
    align = "stretch",
  }, {
    ui.scroll({
      key = "raw-scroll:" .. tostring(path) .. ":" .. tostring(view.rawGen or 0),
      flexGrow = 1,
      paddingH = 8,
      paddingV = 6,
    }, {
      ui.input({
        key = "raw-editor:" .. tostring(path) .. ":" .. tostring(view.rawGen or 0) .. ":" .. ctx.gen("raw"),
        value = text,
        multiline = true,
        height = editorHeight,
        fontSize = kit.FONT.small,
        frameVisible = false,
        placeholder = "KDL configuration…",
        onChange = function(t) view.rawTexts[path] = t end,
        onSubmit = function(t) view.rawTexts[path] = t; ctx.render() end,
      }),
    }),
  }))
  return { header = header, content = content }
end

-- ------------------------------------------------------------------ root renderer

local function saveBar()
  local st = S.state
  if not st then return nil end
  local left = st.dirty and
    ((st.pending or 1) .. " unsaved change" .. ((st.pending or 1) == 1 and "" or "s") ..
      " · loaded from disk into a draft") or "No unsaved changes"
  local children = {
    ui.label({ key = "savebar-text", text = left, fontSize = kit.FONT.small, color = st.dirty and "primary" or kit.MUTED,
               flexGrow = 1, maxLines = 2 }),
    kit.button("Undo", { key = "savebar-undo", glyph = "undo-2", enabled = st.canUndo == true, tooltip = "Undo (Ctrl+Z)",
      onClick = function() ctx.undo() end }),
    kit.button("Redo", { key = "savebar-redo", glyph = "redo-2", enabled = st.canRedo == true, tooltip = "Redo (Ctrl+Y)",
      onClick = function() ctx.redo() end }),
    kit.confirmButton(ctx, { key = "discard", text = "Discard", armedText = "Confirm discard", glyph = "trash",
      enabled = st.dirty == true, tooltip = "Throw away all unsaved changes" }, function() ctx.discard() end),
    kit.button("Review & save", { key = "savebar-review", glyph = "check", variant = "primary", enabled = st.dirty == true,
      onClick = function()
        if route().name == "review" then ctx.save() else ctx.go({ name = "review" }) end
      end }),
  }
  return ui.row({ key = "savebar", gap = 6, align = "center", paddingH = 4, paddingV = 2 }, children)
end

local function renderCurrent()
  local r = route()
  if r.name == "home" then return renderHome()
  elseif r.name == "page" then
    local page = S.pageMap[r.id]
    if not page then return { header = kit.header(ctx, "Missing page"), content = { kit.empty("This page is no longer available.") } } end
    if page.id == "keybinds" then return renderKeybinds() end
    if page.id == "window-rules" then return renderRules("window") end
    if page.id == "layer-rules" then return renderRules("layer") end
    if page.id == "outputs" then return renderOutputs() end
    if page.id == "environment" then return renderEnvironment() end
    if page.id == "review" then return renderReview() end
    if page.id == "backups" then return renderBackups() end
    if page.id == "about" then return renderAbout() end
    if page.id == "animations" then
      if not S.view.animInfo and not S.view.animInfoLoading then ctx.loadAnimInfo(false) end
      return renderAnimationsPage()
    end
    return renderGenericPage(page)
  elseif r.name == "bind-edit" then return renderBindEditor()
  elseif r.name == "rule-edit" then return renderRuleEditor()
  elseif r.name == "raw" then
    if not S.view.rawLoaded and not S.view.rawLoading and not S.view.rawError then
      ctx.loadRawFiles(false)
    end
    return renderRawConfig()
  end
  return renderHome()
end

renderPanel = function()
  local children = {}
  if not S.state then
    table.insert(children, kit.header(ctx, "Niri Settings", ""))
    if S.error then
      table.insert(children, kit.notice(S.error, "error"))
      table.insert(children, ui.row({ key = "load-retry-row", gap = 8 }, {
        kit.button("Try again", { key = "load-retry", glyph = "refresh", variant = "primary", onClick = function()
          ctx.reload()
        end }),
      }))
    else
      table.insert(children, kit.loading("Loading niri configuration…"))
    end
  else
    local ok, parts = pcall(renderCurrent)
    if not ok then
      table.insert(children, kit.header(ctx, "Niri Settings", S.state.primary))
      table.insert(children, kit.notice("Could not render this page: " .. tostring(parts), "error"))
      table.insert(children, kit.button("Home", { key = "rendererr-home", glyph = "home", variant = "primary",
        onClick = function() ctx.home() end }))
    else
      table.insert(children, parts.header)
      if S.flashNotice then
        local notice = S.flashNotice
        table.insert(children, kit.notice(notice.text, notice.kind, function()
          S.flashNotice = nil; ctx.render()
        end, "flash-notice"))
      elseif route().name == "home" and not S.view.hideWarning and S.state.warnings and #S.state.warnings > 0 then
        table.insert(children, kit.notice(S.state.warnings[1], "warning", function()
          S.view.hideWarning = true; ctx.render()
        end, "warning-notice"))
      end
      table.insert(children, ui.scroll({ key = "page-scroll:" .. routeKey(route()), gap = 10, flexGrow = 1 }, parts.content))
      local sb = saveBar()
      if sb then table.insert(children, sb) end
    end
  end
  panel.render(ui.column({ gap = 10, flexGrow = 1, padding = 4 }, children))
end

-- ------------------------------------------------------------------ entry points

local handlers = {}

-- Remembered only for this plugin instance (not persisted across restarts).
local lastPageId = nil

local function rememberCurrentPage()
  local r = route()
  if r.name == "page" then
    lastPageId = r.id
  elseif r.name == "raw" then
    lastPageId = "raw"
  elseif r.name == "home" then
    lastPageId = "home"
  else
    for i = #S.stack, 1, -1 do
      if S.stack[i].name == "page" then
        lastPageId = S.stack[i].id
        return
      end
    end
    lastPageId = "home"
  end
end

function handlers.onOpen()
  open = true
  S.open = true
  helper.generation = helper.generation + 1
  S.flashNotice = nil
  S.view.errors = {}
  S.view.confirm = nil
  S.view.ruleForm = nil
  S.view.ruleText = nil
  S.view.ruleMode = nil
  S.view.ruleExcludeOpen = nil
  S.view.rawLoaded = false
  S.view.rawError = nil
  S.view.rawTexts = {}
  S.view.rawBase = {}
  S.view.rawValidation = nil
  S.view.rawValidating = false
  S.view.rawGen = (S.view.rawGen or 0) + 1
  S.stack = { { name = "home" } }
  if lastPageId == "raw" then
    table.insert(S.stack, { name = "raw" })
  elseif lastPageId and lastPageId ~= "home" and S.pageMap[lastPageId] then
    table.insert(S.stack, { name = "page", id = lastPageId })
  end
  ctx.state = S.state
  -- Render the restored page immediately; the async reload refreshes it in place.
  ctx.render()
  ctx.reload()
end

function handlers.onClose()
  rememberCurrentPage()
  open = false
  S.open = false
  helper.generation = helper.generation + 1
end

function handlers.onExit()
  open = false
  S.open = false
  helper.generation = helper.generation + 1
end

function handlers.onConfigChanged()
  if open and S.state then ctx.render() end
end

function handlers.onFrameTick()
  panel.setNeedsFrameTick(false)
  if open then ctx.render() end
end

function handlers.onKey(chord, pressed)
  if not pressed or not S.state then return end
  if chord == "ctrl+f" then
    S.stack = { { name = "home" } }
    S.view.homeGen = (S.view.homeGen or 0) + 1
    ctx.render()
  elseif chord == "ctrl+s" then
    if route().name == "review" then ctx.save()
    elseif S.state.dirty then ctx.go({ name = "review" }) end
  elseif chord == "alt+Left" then
    ctx.back()
  elseif chord == "ctrl+z" then
    ctx.undo()
  elseif chord == "ctrl+y" or chord == "ctrl+shift+z" then
    ctx.redo()
  end
end

return handlers
