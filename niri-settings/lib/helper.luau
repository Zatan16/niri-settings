--!nonstrict
-- Runs niri_settings.py with JSON request/response files (argv/stdout are size limited).
local M = {}

local counter = 0
M.generation = 0

local WRITE_COMMANDS = {
  set = true, reset = true, discard = true, undo = true, redo = true, save = true,
  bind = true, rule = true, animation = true, preset = true, env = true, startup = true,
  ["output-set"] = true, ["output-add"] = true, ["output-remove"] = true,
  ["backup-create"] = true, restore = true, ["delete-backup"] = true,
  ["anim-preset"] = true, ["preset-download"] = true, ["preset-delete"] = true,
  ["set-config"] = true, ["raw-save"] = true, ["open-config"] = true,
}
local READ_COMMANDS = {
  load = true, state = true, review = true, validate = true, backups = true, about = true,
  ["animations-info"] = true, ["preset-fetch"] = true, ["raw-files"] = true,
}
local READ_TIMEOUT = 20000
local WRITE_TIMEOUT = 60000
local runId = string.format("%d", math.floor(noctalia.nowMs and noctalia.nowMs() or os.time()))

local function fail(cb, message, code)
  cb({ error = message, code = code or "error" }, nil)
end

local function cleanup(...)
  for _, path in ipairs({ ... }) do
    if path and noctalia.fileExists(path) then noctalia.removeFile(path) end
  end
end

function M.call(command, request, cb, opts)
  opts = opts or {}
  if opts.timeout == nil then
    if WRITE_COMMANDS[command] then opts.timeout = WRITE_TIMEOUT
    elseif READ_COMMANDS[command] then opts.timeout = READ_TIMEOUT end
  end
  local pluginDir = noctalia.pluginDir()
  local dataDir, dirError = noctalia.pluginDataDir()
  if not pluginDir or not dataDir then
    fail(cb, "Could not locate plugin directories: " .. tostring(dirError or "unknown error"))
    return false
  end
  local runDir = dataDir .. "/run"
  local made, mkdirError = noctalia.mkdirAll(runDir)
  if not made then
    fail(cb, "Could not create " .. runDir .. ": " .. tostring(mkdirError))
    return false
  end
  counter = counter + 1
  local base = runDir .. "/" .. command .. "-" .. runId .. "-" .. tostring(counter)
  local requestPath, responsePath = base .. ".req.json", base .. ".res.json"
  local encoded, encodeError = noctalia.json.encode(request or {})
  if not encoded then
    fail(cb, "Could not encode request: " .. tostring(encodeError))
    return false
  end
  local written, writeError = noctalia.writeFile(requestPath, encoded)
  if not written then
    fail(cb, "Could not write request: " .. tostring(writeError))
    return false
  end
  local generation = M.generation
  local argv = {
    "python3", "-Xpycache_prefix=" .. dataDir .. "/pycache",
    pluginDir .. "/niri_settings.py", command,
    "--request", requestPath, "--response", responsePath, "--data-dir", dataDir,
  }
  local accepted = noctalia.runAsync(argv, function(result)
    local stale = generation ~= M.generation and not opts.always
    local function finish(err, data)
      cleanup(requestPath, responsePath)
      if not stale then cb(err, data) end
    end
    if result.timedOut then
      finish({ error = "The Niri Settings helper timed out.", code = "timeout" })
      return
    end
    if result.stdoutTruncated then
      finish({ error = "The helper's reply was cut off." })
      return
    end
    local status = noctalia.json.decode(result.stdout or "")
    if type(status) ~= "table" then
      local stderr = result.stderr or ""
      local detail = string.match(stderr, "([^\n]+)%s*$") or ("exit status " .. tostring(result.exitCode))
      if result.exitCode == 127 or string.find(stderr, "No such file", 1, true) then
        finish({ error = "python3 was not found. Install Python 3.", code = "missing_python" })
      else
        finish({ error = "The helper failed: " .. detail })
      end
      return
    end
    if not status.ok then
      finish({ error = tostring(status.error or "Unknown helper error"), code = status.code or "error" })
      return
    end
    local queued = noctalia.readFileAsync(responsePath, function(contents, readError)
      if not contents then
        finish({ error = "Could not read helper reply: " .. tostring(readError) })
        return
      end
      local data, decodeError = noctalia.json.decode(contents)
      if data == nil then
        finish({ error = "The helper's reply is not valid JSON: " .. tostring(decodeError) })
        return
      end
      finish(nil, data)
    end)
    if not queued then finish({ error = "Too many files are being read; try again." }) end
  end, opts.timeout)
  if not accepted then
    cleanup(requestPath)
    fail(cb, "Could not start python3. Install Python 3 and try again.", "missing_python")
    return false
  end
  return true
end

return M
