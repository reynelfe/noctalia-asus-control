--!nonstrict
-- Test harness (concatenated before service.luau by run_tests.sh).
-- Provides a mock `noctalia` host: runAsync/runStream never execute real
-- commands; tests complete the recorded callbacks manually and in order.
-- Parses/produces the small JSON subset used by busctl --json=short output.

H = H or {}
H.scenario = select(1, ...)
H.files = {}
H.dirs = {}
H.config = { show_osd = false, rgb_keyboard = false }
H.calls = {}
H.streams = {}
H.publishedByKey = {}
H.publishLog = {}
H.written = {}
H.osdLog = {}
H.notifyLog = {}
H.watchers = {}

do
  local function trim(s)
    return (string.gsub(s or "", "^%s*(.-)%s*$", "%1"))
  end
  H.trim = trim

  -- Minimal JSON decoder ----------------------------------------------------
  local pos, text
  local parseValue
  local function decodeFail(msg)
    error("json decode: " .. msg .. " at " .. tostring(pos))
  end
  local function skipWs()
    while pos <= #text and string.byte(text, pos) <= 32 do
      pos += 1
    end
  end
  local function parseString()
    pos += 1 -- opening quote
    local out = {}
    while pos <= #text do
      local c = string.sub(text, pos, pos)
      if c == '"' then
        pos += 1
        return table.concat(out)
      elseif c == "\\" then
        local e = string.sub(text, pos + 1, pos + 1)
        if e == "n" then
          table.insert(out, "\n")
        elseif e == "t" then
          table.insert(out, "\t")
        elseif e == "r" then
          table.insert(out, "\r")
        elseif e == "b" then
          table.insert(out, "\b")
        elseif e == "f" then
          table.insert(out, "\f")
        elseif e == "u" then
          local hex = string.sub(text, pos + 2, pos + 5)
          local code = tonumber(hex, 16)
          if code == nil then
            decodeFail("bad unicode escape")
          end
          local ok, ch = pcall(utf8.char, code)
          table.insert(out, ok and ch or "?")
          pos += 4
        else
          table.insert(out, e)
        end
        pos += 2
      else
        table.insert(out, c)
        pos += 1
      end
    end
    decodeFail("unterminated string")
  end
  local function parseNumber()
    local start = pos
    if string.sub(text, pos, pos) == "-" then
      pos += 1
    end
    while pos <= #text and string.find(string.sub(text, pos, pos), "[%d.eE%+%-]") do
      pos += 1
    end
    return tonumber(string.sub(text, start, pos - 1))
  end
  parseValue = function()
    skipWs()
    local c = string.sub(text, pos, pos)
    if c == '"' then
      return parseString()
    elseif c == "{" then
      pos += 1
      local obj = {}
      skipWs()
      if string.sub(text, pos, pos) == "}" then
        pos += 1
        return obj
      end
      while true do
        skipWs()
        local key = parseString()
        skipWs()
        if string.sub(text, pos, pos) ~= ":" then
          decodeFail("expected ':'")
        end
        pos += 1
        obj[key] = parseValue()
        skipWs()
        local sep = string.sub(text, pos, pos)
        if sep == "}" then
          pos += 1
          return obj
        elseif sep ~= "," then
          decodeFail("expected ',' or '}'")
        end
        pos += 1
      end
    elseif c == "[" then
      pos += 1
      local arr = {}
      skipWs()
      if string.sub(text, pos, pos) == "]" then
        pos += 1
        return arr
      end
      while true do
        table.insert(arr, parseValue())
        skipWs()
        local sep = string.sub(text, pos, pos)
        if sep == "]" then
          pos += 1
          return arr
        elseif sep ~= "," then
          decodeFail("expected ',' or ']'")
        end
        pos += 1
      end
    elseif string.sub(text, pos, pos + 3) == "true" then
      pos += 4
      return true
    elseif string.sub(text, pos, pos + 4) == "false" then
      pos += 5
      return false
    elseif string.sub(text, pos, pos + 3) == "null" then
      pos += 4
      return nil
    else
      return parseNumber()
    end
  end
  local function jsonDecode(s)
    if type(s) ~= "string" then
      return nil
    end
    pos, text = 1, s
    local ok, val = pcall(parseValue)
    if not ok then
      return nil
    end
    return val
  end
  H.jsonDecode = jsonDecode

  -- Minimal JSON encoder ------------------------------------------------------
  local function encodeString(s)
    local esc = string.gsub(s, '[\\"]', function(c)
      return "\\" .. c
    end)
    esc = string.gsub(esc, "\n", "\\n")
    return '"' .. esc .. '"'
  end
  local encodeValue
  encodeValue = function(v)
    local t = type(v)
    if t == "string" then
      return encodeString(v)
    elseif t == "number" then
      if math.floor(v) == v then
        return tostring(math.floor(v))
      end
      return tostring(v)
    elseif t == "boolean" then
      return tostring(v)
    elseif t == "table" then
      local count = 0
      for _ in pairs(v) do
        count += 1
      end
      local isArr = count == #v
      local parts = {}
      if isArr then
        for i = 1, #v do
          table.insert(parts, encodeValue(v[i]))
        end
        return "[" .. table.concat(parts, ",") .. "]"
      end
      local keys = {}
      for k in pairs(v) do
        table.insert(keys, tostring(k))
      end
      table.sort(keys)
      for _, k in ipairs(keys) do
        table.insert(parts, encodeString(k) .. ":" .. encodeValue(v[k]))
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
  end
  H.jsonEncode = encodeValue

  local function deepCopy(v, seen)
    if type(v) ~= "table" then
      return v
    end
    seen = seen or {}
    if seen[v] then
      return seen[v]
    end
    local out = {}
    seen[v] = out
    for k, val in pairs(v) do
      out[deepCopy(k, seen)] = deepCopy(val, seen)
    end
    return out
  end
  H.deepCopy = deepCopy

  local function joined(argv)
    local parts = {}
    for _, a in ipairs(argv or {}) do
      table.insert(parts, tostring(a))
    end
    return table.concat(parts, " ")
  end
  H.joined = joined

  -- Per-scenario mock filesystem ---------------------------------------------
  H.dirs["/sys/class/power_supply"] = { "AC0" }
  H.files["/sys/class/power_supply/AC0/type"] = "Mains\n"
  H.files["/sys/class/power_supply/AC0/online"] = "1\n"
  if H.scenario == "power_unknown_profile" then
    H.dirs["/sys/class/power_supply"] = {}
    H.files["/sys/class/power_supply/AC0/type"] = nil
    H.files["/sys/class/power_supply/AC0/online"] = nil
  end

  -- Mock noctalia host ---------------------------------------------------------
  local mock = {}
  mock.pluginDataDir = function()
    return "/data"
  end
  mock.readFile = function(path)
    return H.files[path]
  end
  mock.writeFile = function(path, content)
    H.written[path] = content
  end
  mock.listDir = function(path)
    return H.dirs[path]
  end
  mock.string = { trim = trim }
  mock.json = { decode = jsonDecode, encode = encodeValue }
  mock.state = {
    set = function(key, value)
      local snap = deepCopy(value)
      H.publishedByKey[key] = snap
      table.insert(H.publishLog, { key = key, value = snap })
    end,
    get = function()
      return nil
    end,
    watch = function(key, cb)
      H.watchers[key] = cb
    end,
  }
  mock.notifyError = function(msg, reason)
    table.insert(H.notifyLog, { msg = msg, reason = reason })
  end
  mock.tr = function(key)
    return key
  end
  mock.runAsync = function(argv, cb, timeout)
    table.insert(H.calls, { argv = argv, text = joined(argv), cb = cb, done = false, timeout = timeout })
    return true
  end
  mock.runStream = function(cmd, cb)
    table.insert(H.streams, { cmd = cmd, cb = cb })
    return true
  end
  mock.commandExists = function()
    return true
  end
  mock.getConfig = function(key)
    return H.config[key]
  end
  mock.getColor = function()
    return H.config.color or "#ff0000"
  end
  mock.osd = {
    show = function(glyph, text)
      table.insert(H.osdLog, { glyph = glyph, text = text })
    end,
  }
  mock.setUpdateInterval = function()
  end
  mock.nowMs = function()
    return 0
  end
  noctalia = mock
  H.noctalia = mock

  -- Test driver helpers ---------------------------------------------------------
  function H.ok(stdout)
    return { exitCode = 0, timedOut = false, stdout = stdout or "", stderr = "" }
  end
  function H.failResult()
    return { exitCode = 1, timedOut = false, stdout = "", stderr = "boom" }
  end
  function H.complete(substr, result)
    for _, call in ipairs(H.calls) do
      if not call.done and string.find(call.text, substr, 1, true) then
        call.done = true
        call.cb(result)
        return call
      end
    end
    local pending = {}
    for _, call in ipairs(H.calls) do
      if not call.done then
        table.insert(pending, call.text)
      end
    end
    error("no pending call matching: " .. substr .. " | pending: " .. table.concat(pending, " ;; "))
  end
  function H.pendingCount(substr)
    local n = 0
    for _, call in ipairs(H.calls) do
      if not call.done and string.find(call.text, substr, 1, true) then
        n += 1
      end
    end
    return n
  end
  function H.findStream(substr)
    for _, s in ipairs(H.streams) do
      if string.find(s.cmd, substr, 1, true) then
        return s
      end
    end
    return nil
  end
  function H.emitStream(substr, line)
    local s = H.findStream(substr)
    if s == nil then
      error("no stream matching: " .. substr)
    end
    s.cb(line)
    return s
  end
  function H.req(action, value)
    local cb = H.watchers["asus_control.request"]
    if cb == nil then
      error("no request watcher registered")
    end
    cb({ action = action, value = value })
  end
  function H.latest()
    return H.publishedByKey["asus_control.state"]
  end
  function H.check(cond, msg)
    if not cond then
      error("CHECK FAIL: " .. msg)
    end
  end
  function H.eq(a, b, msg)
    if a ~= b then
      error(string.format("CHECK FAIL: %s (expected %s, got %s)", msg, tostring(b), tostring(a)))
    end
  end

  -- busctl stdout builders -------------------------------------------------------
  function H.managed(opts)
    opts = opts or {}
    local platform = {
      Version = { type = "s", data = "test" },
      PlatformProfile = { type = "u", data = opts.profile or 0 },
      PlatformProfileChoices = { type = "au", data = opts.choices or { 2, 0, 1 } },
    }
    local function put(key, val, sig)
      if val ~= nil then
        platform[key] = { type = sig or "b", data = val }
      end
    end
    put("PlatformProfileOnAc", opts.profileOnAc, "u")
    put("PlatformProfileOnBattery", opts.profileOnBattery, "u")
    put("ChangePlatformProfileOnAc", opts.changeOnAc)
    put("ChangePlatformProfileOnBattery", opts.changeOnBattery)
    put("PlatformProfileLinkedEpp", opts.linkedEpp)
    put("ChargeControlEndThreshold", opts.chargeThreshold, "y")
    local objects = {
      ["/xyz/ljones"] = { ["xyz.ljones.Platform"] = platform },
    }
    if opts.aura ~= nil then
      local auraProps = {
        Brightness = { type = "u", data = opts.aura.brightness or 2 },
        SupportedBrightness = { type = "au", data = opts.aura.choices or { 0, 1, 2, 3 } },
        LedMode = { type = "u", data = opts.aura.mode or 0 },
        SupportedBasicModes = { type = "au", data = opts.aura.modes or { 0, 1, 2, 3, 10 } },
        LedModeData = { type = "(uu(yyy)(yyy)ss)", data = { 0, 0, { 255, 0, 0 }, { 0, 0, 0 }, "Med", "Right" } },
      }
      objects["/xyz/ljones/aura/keyboard"] = { ["xyz.ljones.Aura"] = auraProps }
    end
    return encodeValue({ data = { objects } })
  end
  function H.gfxStdout(mode, pending, action, supported)
    return table.concat({
      encodeValue({ data = { mode } }),
      encodeValue({ data = { pending } }),
      encodeValue({ data = { action } }),
      encodeValue({ data = { supported } }),
    }, "\n") .. "\n"
  end
  function H.kbdStdout(maxB, curB)
    return encodeValue({ data = { maxB } }) .. "\n" .. encodeValue({ data = { curB } }) .. "\n"
  end
  function H.nullLines(n)
    local lines = {}
    for _ = 1, n do
      table.insert(lines, "null")
    end
    return table.concat(lines, "\n") .. "\n"
  end
  function H.chargeStdout(enabled, limit, supported)
    return encodeValue({
      data = { {
        ChargeThresholdSupported = { type = "b", data = supported },
        ChargeThresholdEnabled = { type = "b", data = enabled },
        ChargeEndThreshold = { type = "y", data = limit },
      } },
    })
  end
end
