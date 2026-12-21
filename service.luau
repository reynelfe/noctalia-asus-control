--!nonstrict
-- ASUS Control service: the single entry talking to asusd, UPower and supergfxd.
--
-- Generic ASUS friendly:
--   - Uses asusd (xyz.ljones.Platform) for performance profiles, AC/battery
--     auto-switching, CPU EPP linking, and battery charge limit (20-100%).
--   - Uses xyz.ljones.Aura for keyboard lighting when present; otherwise falls
--     back cleanly to org.freedesktop.UPower.KbdBacklight (Vivobook, Zenbook,
--     ExpertBook, etc.).
--   - Falls back to UPower EnableChargeThreshold only if asusd does not expose
--     ChargeControlEndThreshold.
--   - Supports optional hardware extras (panel_overdrive, boot_sound, Slash,
--     supergfxd / queued dgpu_disable & gpu_mux_mode) when reported.
--
-- Event-driven: one `gdbus monitor` stream per active daemon; no idle polling.

local model = require("./lib/model.luau")

local ASUSD = "xyz.ljones.Asusd"
local PLATFORM_PATH = "/xyz/ljones"
local PLATFORM = "xyz.ljones.Platform"
local ARMOURY = "xyz.ljones.AsusArmoury"
local AURA = "xyz.ljones.Aura"
local SLASH = "xyz.ljones.Slash"

local GFX = "org.supergfxctl.Daemon"
local GFX_PATH = "/org/supergfxctl/Gfx"

local UPOWER = "org.freedesktop.UPower"
local UPOWER_DEVICE = "org.freedesktop.UPower.Device"
local UPOWER_KBD_PATH = "/org/freedesktop/UPower/KbdBacklight"
local UPOWER_KBD = "org.freedesktop.UPower.KbdBacklight"

local CALL_TIMEOUT_MS = 4000
local TICK_MS = 20000
local CLOSED = "@@asus-control-stream-closed"
local GFX_QUERY = [[for m in Mode PendingMode PendingUserAction Supported; do busctl --system --json=short call org.supergfxctl.Daemon /org/supergfxctl/Gfx org.supergfxctl.Daemon "$m" 2>/dev/null || echo null; done]]
local KBD_QUERY = [[for m in GetMaxBrightness GetBrightness; do busctl --system --json=short call org.freedesktop.UPower /org/freedesktop/UPower/KbdBacklight org.freedesktop.UPower.KbdBacklight "$m" 2>/dev/null || echo null; done]]

local state = {
  asusd = nil,
  gpu = nil,
  charge = nil, -- UPower charge-limit fallback state
  kbd = nil, -- UPower KbdBacklight state when Aura is absent
  prefs = { followTheme = false, colour = nil },
  error = nil,
  failures = 0,
}

local streams = { asusd = false, gfx = false, upower = false, kbd = false }
local busy = { asusd = false, gfx = false, upower = false, kbd = false }
local again = { asusd = false, gfx = false, upower = false, kbd = false }
local retry = { asusd = false, gfx = false, upower = false, kbd = false }

local batteryPath = nil
local gfxPresent = nil
local kbdPresent = nil -- nil = not probed yet
local lastProfile = nil
local lastAuraMode = nil
local lastKbdBrightness = nil
local lastAppliedLed = nil
local lastRgbKeyboard = nil

-- Preferences -------------------------------------------------------------

local function prefsPath()
  local dir = noctalia.pluginDataDir()
  return dir ~= nil and `{dir}/prefs.json` or nil
end

local function loadPrefs()
  local path = prefsPath()
  if path == nil then
    return
  end
  local text = noctalia.readFile(path)
  local decoded = text ~= nil and noctalia.json.decode(text) or nil
  if type(decoded) == "table" then
    if type(decoded.followTheme) == "boolean" then
      state.prefs.followTheme = decoded.followTheme
    end
    if type(decoded.colour) == "string" then
      state.prefs.colour = decoded.colour
    end
  end
end

local function savePrefs()
  local path = prefsPath()
  if path ~= nil then
    noctalia.writeFile(path, noctalia.json.encode(state.prefs) or "{}")
  end
end

-- Publishing --------------------------------------------------------------

local function publish()
  noctalia.state.set(model.STATE, {
    available = state.asusd ~= nil,
    error = state.error,
    asusd = state.asusd,
    gpu = state.gpu,
    charge = state.charge,
    kbd = state.kbd,
    prefs = state.prefs,
    failures = state.failures,
  })
end

local function fail(action, result)
  local reason = result ~= nil and noctalia.string.trim(result.stderr or "") or ""
  noctalia.notifyError(noctalia.tr("notify.failed", { action = noctalia.tr(action) }), reason)
  state.failures += 1
  publish()
end

-- Helpers -----------------------------------------------------------------

local function props(objects, path, iface)
  local object = objects[path]
  local raw = object ~= nil and object[iface] or nil
  if raw == nil then
    return nil
  end
  local out = {}
  for key, value in pairs(raw) do
    if type(value) == "table" then
      out[key] = value.data
    else
      out[key] = value
    end
  end
  return out
end

local function findPath(objects, prefix, iface)
  for path, ifaces in pairs(objects) do
    if string.sub(path, 1, #prefix) == prefix and ifaces[iface] ~= nil then
      return path
    end
  end
  return nil
end

local applyThemeColour
local startStreams
local refreshKbd

-- Graphics firmware helper ------------------------------------------------

local function gpuModeOf(dgpuOff, discrete)
  if dgpuOff then
    return model.GPU_ECO
  end
  return discrete and model.GPU_ULTIMATE or model.GPU_STANDARD
end

local function firmwareGpu()
  local fw = state.asusd ~= nil and state.asusd.gpuFirmware or nil
  if fw == nil then
    return nil
  end
  local running = gpuModeOf(fw.dgpuDisabled, fw.muxDiscrete)
  local nextDgpuOff, nextDiscrete = fw.dgpuDisabled, fw.muxDiscrete
  if fw.dgpuQueued ~= nil then
    nextDgpuOff = fw.dgpuQueued == 1
  end
  if fw.muxQueued ~= nil then
    nextDiscrete = fw.muxQueued == 0
  end
  local configured = gpuModeOf(nextDgpuOff, nextDiscrete)

  local supported = { running }
  if fw.canQueue then
    supported = { model.GPU_STANDARD }
    if fw.hasDgpu then
      table.insert(supported, model.GPU_ECO)
    end
    if fw.hasMux then
      table.insert(supported, model.GPU_ULTIMATE)
    end
  end
  local pending = configured ~= running and configured or nil
  return {
    source = "asusd",
    mode = running,
    pending = pending,
    action = pending ~= nil and model.GPU_ACTION_REBOOT or model.GPU_ACTION_NONE,
    supported = supported,
  }
end

local function queuedGpuValue(attribute)
  local q = attribute ~= nil and attribute.QueuedGpuValue or nil
  return (type(q) == "number" and q >= 0) and q or nil
end

-- asusd -------------------------------------------------------------------

local function applyAsusd(objects)
  local platform = props(objects, PLATFORM_PATH, PLATFORM)
  if platform == nil then
    state.asusd = nil
    state.error = noctalia.tr("error.no_platform")
    publish()
    return
  end

  local overdrive = props(objects, "/xyz/ljones/asus_armoury/panel_overdrive", ARMOURY)
  local bootSound = props(objects, "/xyz/ljones/asus_armoury/boot_sound", ARMOURY)
  local dgpu = props(objects, "/xyz/ljones/asus_armoury/dgpu_disable", ARMOURY)
  local mux = props(objects, "/xyz/ljones/asus_armoury/gpu_mux_mode", ARMOURY)

  local auraPath = findPath(objects, "/xyz/ljones/aura/", AURA)
  local slashPath = findPath(objects, "/xyz/ljones/aura/", SLASH)
  local aura = auraPath ~= nil and props(objects, auraPath, AURA) or nil
  local slash = slashPath ~= nil and props(objects, slashPath, SLASH) or nil

  local fresh = {
    version = platform.Version,
    profile = model.canonicalProfile(platform.PlatformProfile),
    profileOnAc = platform.PlatformProfileOnAc ~= nil and model.canonicalProfile(platform.PlatformProfileOnAc) or nil,
    profileOnBattery = platform.PlatformProfileOnBattery ~= nil and model.canonicalProfile(platform.PlatformProfileOnBattery) or nil,
    changeOnAc = platform.ChangePlatformProfileOnAc,
    changeOnBattery = platform.ChangePlatformProfileOnBattery,
    linkedEpp = platform.PlatformProfileLinkedEpp,
    profileChoices = platform.PlatformProfileChoices or {},
    chargeLimit = platform.ChargeControlEndThreshold,
    overdrive = overdrive ~= nil and overdrive.CurrentValue or nil,
    bootSound = bootSound ~= nil and bootSound.CurrentValue or nil,
    gpuFirmware = (dgpu ~= nil or mux ~= nil) and {
      hasDgpu = dgpu ~= nil,
      hasMux = mux ~= nil,
      dgpuDisabled = dgpu ~= nil and dgpu.CurrentValue == 1,
      muxDiscrete = mux ~= nil and mux.CurrentValue == 0,
      dgpuQueued = queuedGpuValue(dgpu),
      muxQueued = queuedGpuValue(mux),
      canQueue = (dgpu == nil or dgpu.QueuedGpuValue ~= nil) and (mux == nil or mux.QueuedGpuValue ~= nil),
    } or nil,
    aura = aura ~= nil and {
      path = auraPath,
      brightness = aura.Brightness,
      brightnessChoices = aura.SupportedBrightness or {},
      mode = aura.LedMode,
      modes = aura.SupportedBasicModes or {},
      data = aura.LedModeData,
    } or nil,
    slash = slash ~= nil and {
      path = slashPath,
      enabled = slash.Enabled,
      mode = slash.Mode,
    } or nil,
  }

  if lastProfile ~= nil and fresh.profile ~= lastProfile and noctalia.getConfig("show_osd") ~= false then
    local p = model.profile(fresh.profile)
    if p ~= nil then
      noctalia.osd.show(p.glyph, noctalia.tr(p.key))
    end
  end
  lastProfile = fresh.profile

  local auraMode = fresh.aura ~= nil and fresh.aura.mode or nil
  if lastAuraMode ~= nil and auraMode ~= nil and auraMode ~= lastAuraMode and noctalia.getConfig("show_osd") ~= false then
    local key = model.AURA_MODES[auraMode]
    if key ~= nil then
      noctalia.osd.show("keyboard", noctalia.tr(key))
    end
  end
  lastAuraMode = auraMode

  state.asusd = fresh
  state.error = nil
  if gfxPresent == false then
    state.gpu = firmwareGpu()
  end
  publish()
  applyThemeColour()

  -- Generic ASUS laptops (Vivobook/Zenbook/etc.) have no Aura interface;
  -- probe UPower.KbdBacklight once so keyboard brightness still works.
  if fresh.aura == nil and kbdPresent == nil then
    refreshKbd()
  end
end

local function refreshAsusd()
  if busy.asusd then
    again.asusd = true
    return
  end
  busy.asusd = true
  local started = noctalia.runAsync({
    "busctl", "--system", "--json=short", "call", ASUSD, "/",
    "org.freedesktop.DBus.ObjectManager", "GetManagedObjects",
  }, function(result)
    busy.asusd = false
    local decoded = nil
    if result.exitCode == 0 and not result.timedOut then
      decoded = noctalia.json.decode(result.stdout)
    end
    if type(decoded) == "table" and type(decoded.data) == "table" and type(decoded.data[1]) == "table" then
      applyAsusd(decoded.data[1])
    else
      state.asusd = nil
      state.error = noctalia.tr("error.no_asusd")
      publish()
      retry.asusd = not string.find(result.stderr or "", "not activatable", 1, true)
    end
    if again.asusd then
      again.asusd = false
      refreshAsusd()
    end
  end, CALL_TIMEOUT_MS)
  if not started then
    busy.asusd = false
    retry.asusd = true
  end
end

-- UPower keyboard backlight (generic ASUS fallback) -----------------------

refreshKbd = function()
  if busy.kbd then
    again.kbd = true
    return
  end
  busy.kbd = true
  local started = noctalia.runAsync({ "sh", "-c", KBD_QUERY }, function(result)
    busy.kbd = false
    local values = {}
    for line in string.gmatch(result.stdout or "", "[^\n]+") do
      local decoded = noctalia.json.decode(line)
      table.insert(values, type(decoded) == "table" and decoded.data or false)
    end
    local maxB, curB = values[1], values[2]
    if type(maxB) == "table" and type(curB) == "table" and type(maxB[1]) == "number" and maxB[1] > 0 then
      local first = kbdPresent ~= true
      kbdPresent = true
      local newBrightness = math.clamp(curB[1], 0, maxB[1])
      if lastKbdBrightness ~= nil and newBrightness ~= lastKbdBrightness and noctalia.getConfig("show_osd") ~= false then
        local key = model.kbdLevelLabel(newBrightness, maxB[1])
        local label = key ~= nil and noctalia.tr(key) or `{newBrightness}/{maxB[1]}`
        noctalia.osd.show("keyboard", label)
      end
      lastKbdBrightness = newBrightness
      state.kbd = {
        maxBrightness = maxB[1],
        brightness = newBrightness,
      }
      if first then
        startStreams()
      end
    else
      kbdPresent = false
      state.kbd = nil
    end
    publish()
    if again.kbd then
      again.kbd = false
      refreshKbd()
    end
  end, CALL_TIMEOUT_MS)
  if not started then
    busy.kbd = false
    retry.kbd = true
  end
end

-- supergfxd ---------------------------------------------------------------

local function refreshGfx()
  if busy.gfx then
    again.gfx = true
    return
  end
  busy.gfx = true
  local started = noctalia.runAsync({ "sh", "-c", GFX_QUERY }, function(result)
    busy.gfx = false
    local values = {}
    for line in string.gmatch(result.stdout or "", "[^\n]+") do
      local decoded = noctalia.json.decode(line)
      table.insert(values, type(decoded) == "table" and decoded.data or false)
    end
    local mode, pending, action, supported = values[1], values[2], values[3], values[4]
    if type(mode) == "table" and type(supported) == "table" then
      local first = gfxPresent ~= true
      gfxPresent = true
      if first then
        startStreams()
      end
      state.gpu = {
        source = "supergfxd",
        mode = mode[1],
        pending = type(pending) == "table" and pending[1] or nil,
        action = type(action) == "table" and action[1] or model.GPU_ACTION_NONE,
        supported = supported[1] or {},
      }
    else
      gfxPresent = false
      state.gpu = firmwareGpu()
    end
    publish()
    if again.gfx then
      again.gfx = false
      refreshGfx()
    end
  end, CALL_TIMEOUT_MS)
  if not started then
    busy.gfx = false
    retry.gfx = true
  end
end

-- UPower charge limit (fallback when asusd doesn't expose threshold) ------

local function refreshCharge()
  if batteryPath == nil then
    return
  end
  if busy.upower then
    again.upower = true
    return
  end
  busy.upower = true
  local started = noctalia.runAsync({
    "busctl", "--system", "--json=short", "call", UPOWER, batteryPath,
    "org.freedesktop.DBus.Properties", "GetAll", "s", UPOWER_DEVICE,
  }, function(result)
    busy.upower = false
    local decoded = result.exitCode == 0 and noctalia.json.decode(result.stdout) or nil
    local p = type(decoded) == "table" and type(decoded.data) == "table" and decoded.data[1] or nil
    local function value(key)
      local v = type(p) == "table" and p[key] or nil
      if type(v) == "table" then
        return v.data
      end
      return nil
    end
    if value("ChargeThresholdSupported") == true then
      state.charge = {
        enabled = value("ChargeThresholdEnabled") == true,
        limit = value("ChargeEndThreshold"),
      }
    else
      state.charge = nil
    end
    publish()
    if again.upower then
      again.upower = false
      refreshCharge()
    end
  end, CALL_TIMEOUT_MS)
  if not started then
    busy.upower = false
    retry.upower = true
  end
end

local findingBattery = false
local noBattery = false

local function tryBattery(candidates, i)
  local path = candidates[i]
  if path == nil then
    findingBattery = false
    noBattery = true
    return
  end
  local started = noctalia.runAsync({
    "busctl", "--system", "--json=short", "get-property", UPOWER, path, UPOWER_DEVICE, "PowerSupply",
  }, function(result)
    local decoded = result.exitCode == 0 and noctalia.json.decode(result.stdout) or nil
    if type(decoded) == "table" and decoded.data == true then
      findingBattery = false
      batteryPath = path
      refreshCharge()
      startStreams()
    else
      tryBattery(candidates, i + 1)
    end
  end, CALL_TIMEOUT_MS)
  if not started then
    findingBattery = false
  end
end

local function findBattery()
  if batteryPath ~= nil or findingBattery or noBattery then
    return
  end
  findingBattery = true
  local started = noctalia.runAsync({
    "busctl", "--system", "--json=short", "call", UPOWER, "/org/freedesktop/UPower", UPOWER, "EnumerateDevices",
  }, function(result)
    local decoded = result.exitCode == 0 and noctalia.json.decode(result.stdout) or nil
    if type(decoded) ~= "table" then
      findingBattery = false
      return
    end
    local devices = type(decoded.data) == "table" and decoded.data[1] or {}
    local candidates = {}
    for _, path in ipairs(devices) do
      if string.find(path, "/battery_", 1, true) then
        table.insert(candidates, path)
      end
    end
    tryBattery(candidates, 1)
  end, CALL_TIMEOUT_MS)
  if not started then
    findingBattery = false
  end
end

-- Streams -----------------------------------------------------------------

local function onAsusdLine(line)
  if line == CLOSED then
    streams.asusd = false
    return
  end
  if string.find(line, " does not have an owner", 1, true) then
    state.asusd = nil
    state.error = noctalia.tr("error.no_asusd")
    retry.asusd = false
    publish()
    return
  end
  if string.find(line, "PropertiesChanged", 1, true)
    or string.find(line, "InterfacesAdded", 1, true)
    or string.find(line, "InterfacesRemoved", 1, true)
    or string.find(line, " is owned by ", 1, true)
  then
    refreshAsusd()
  end
end

local function onGfxLine(line)
  if line == CLOSED then
    streams.gfx = false
    return
  end
  if string.find(line, ".Notify", 1, true) or string.find(line, " is owned by ", 1, true) then
    refreshGfx()
  end
end

local function onUpowerLine(line)
  if line == CLOSED then
    streams.upower = false
    return
  end
  if string.find(line, "ChargeThreshold", 1, true) or string.find(line, "ChargeEndThreshold", 1, true) then
    refreshCharge()
  end
end

local function onKbdLine(line)
  if line == CLOSED then
    streams.kbd = false
    return
  end
  if string.find(line, "BrightnessChanged", 1, true) then
    refreshKbd()
  end
end

startStreams = function()
  if not noctalia.commandExists("gdbus") or not noctalia.commandExists("busctl") then
    state.error = noctalia.tr("error.no_tools")
    publish()
    return
  end
  if not streams.asusd then
    streams.asusd = noctalia.runStream(`gdbus monitor --system --dest {ASUSD}; echo '{CLOSED}'`, onAsusdLine)
  end
  if gfxPresent and not streams.gfx then
    streams.gfx = noctalia.runStream(`gdbus monitor --system --dest {GFX}; echo '{CLOSED}'`, onGfxLine)
  end
  if batteryPath ~= nil and not streams.upower then
    streams.upower = noctalia.runStream(
      `gdbus monitor --system --dest {UPOWER} --object-path {batteryPath}; echo '{CLOSED}'`,
      onUpowerLine
    )
  end
  if kbdPresent and not streams.kbd then
    streams.kbd = noctalia.runStream(
      `gdbus monitor --system --dest {UPOWER} --object-path {UPOWER_KBD_PATH}; echo '{CLOSED}'`,
      onKbdLine
    )
  end
end

-- Aura theme colour matching ----------------------------------------------

local function ledData()
  local aura = state.asusd ~= nil and state.asusd.aura or nil
  if aura == nil or type(aura.data) ~= "table" then
    return nil
  end
  return aura
end

local function setLedColour(r, g, b)
  local aura = ledData()
  if aura == nil then
    return
  end
  local d = aura.data
  local second = type(d[4]) == "table" and d[4] or { 0, 0, 0 }
  noctalia.runAsync({
    "busctl", "--system", "set-property", ASUSD, aura.path, AURA, "LedModeData", "(uu(yyy)(yyy)ss)",
    tostring(d[1] or 0), tostring(d[2] or 0), tostring(r), tostring(g), tostring(b),
    tostring(second[1]), tostring(second[2]), tostring(second[3]),
    tostring(d[5] or "Med"), tostring(d[6] or "Right"),
  }, function(result)
    if result.exitCode ~= 0 or result.timedOut then
      fail("action.keyboard_colour", result)
    end
  end, CALL_TIMEOUT_MS)
end

local COLOUR_MODES = { [0] = true, [1] = true, [10] = true }

local function colourKeyboard()
  return noctalia.getConfig("rgb_keyboard") == true
end

applyThemeColour = function()
  local aura = ledData()
  if aura == nil or not colourKeyboard() or not state.prefs.followTheme or not COLOUR_MODES[aura.mode] then
    return
  end
  local r, g, b = model.ledColour(noctalia.getColor("primary"))
  if r == nil then
    return
  end
  local target = model.hex(r, g, b)
  local live = type(aura.data[3]) == "table" and model.hex(aura.data[3][1], aura.data[3][2], aura.data[3][3]) or nil
  if target ~= live and target ~= lastAppliedLed then
    lastAppliedLed = target
    setLedColour(r, g, b)
  end
end

-- Actions -----------------------------------------------------------------

local function pluggedIn()
  local supplies = noctalia.listDir("/sys/class/power_supply") or {}
  for _, name in ipairs(supplies) do
    local base = `/sys/class/power_supply/{name}`
    if noctalia.string.trim(noctalia.readFile(`{base}/type`) or "") == "Mains" then
      return noctalia.string.trim(noctalia.readFile(`{base}/online`) or "") == "1"
    end
  end
  return true
end

local function run(argv, actionKey, after)
  local started = noctalia.runAsync(argv, function(result)
    if result.exitCode ~= 0 or result.timedOut then
      fail(actionKey, result)
    end
    if after ~= nil then
      after(result)
    end
  end, CALL_TIMEOUT_MS)
  if not started then
    fail(actionKey, { stderr = noctalia.tr("error.busy") })
  end
  return started
end

local function setProperty(path, iface, prop, signature, value, actionKey, after)
  run({ "busctl", "--system", "set-property", ASUSD, path, iface, prop, signature, tostring(value) }, actionKey, after)
end

local ACTIONS = {}

function ACTIONS.profile(value)
  local a = state.asusd
  local onAc = pluggedIn()
  local prop = "PlatformProfile"
  if onAc and a ~= nil and a.changeOnAc == true then
    prop = "PlatformProfileOnAc"
  elseif (not onAc) and a ~= nil and a.changeOnBattery == true then
    prop = "PlatformProfileOnBattery"
  end
  setProperty(PLATFORM_PATH, PLATFORM, prop, "u", value, "action.profile")
end

function ACTIONS.profileOnAc(value)
  setProperty(PLATFORM_PATH, PLATFORM, "PlatformProfileOnAc", "u", value, "action.power_tuning")
end

function ACTIONS.profileOnBattery(value)
  setProperty(PLATFORM_PATH, PLATFORM, "PlatformProfileOnBattery", "u", value, "action.power_tuning")
end

function ACTIONS.changeOnAc(on)
  setProperty(PLATFORM_PATH, PLATFORM, "ChangePlatformProfileOnAc", "b", on and "true" or "false", "action.power_tuning")
end

function ACTIONS.changeOnBattery(on)
  setProperty(PLATFORM_PATH, PLATFORM, "ChangePlatformProfileOnBattery", "b", on and "true" or "false", "action.power_tuning")
end

function ACTIONS.linkedEpp(on)
  setProperty(PLATFORM_PATH, PLATFORM, "PlatformProfileLinkedEpp", "b", on and "true" or "false", "action.power_tuning")
end

function ACTIONS.cycleProfile(delta)
  local a = state.asusd
  if a == nil then
    return
  end
  local target = model.stepProfile(a.profile, a.profileChoices, delta or 1)
  if target ~= nil then
    ACTIONS.profile(target)
    a.profile = target
  end
end

function ACTIONS.chargeLimitValue(value)
  local clamped = model.clampChargeLimit(value)
  if clamped == nil then
    return
  end
  setProperty(PLATFORM_PATH, PLATFORM, "ChargeControlEndThreshold", "y", clamped, "action.charge_limit", function()
    refreshAsusd()
  end)
end

function ACTIONS.chargeLimit(on)
  if batteryPath == nil then
    return
  end
  run({
    "busctl", "--system", "call", UPOWER, batteryPath, UPOWER_DEVICE, "EnableChargeThreshold", "b", on and "true" or "false",
  }, "action.charge_limit", function()
    refreshCharge()
  end)
end

function ACTIONS.fullCharge()
  run({ "busctl", "--system", "call", ASUSD, PLATFORM_PATH, PLATFORM, "OneShotFullCharge" }, "action.full_charge", function()
    refreshAsusd()
  end)
end

function ACTIONS.overdrive(on)
  setProperty("/xyz/ljones/asus_armoury/panel_overdrive", ARMOURY, "CurrentValue", "i", on and 1 or 0, "action.overdrive")
end

function ACTIONS.bootSound(on)
  setProperty("/xyz/ljones/asus_armoury/boot_sound", ARMOURY, "CurrentValue", "i", on and 1 or 0, "action.boot_sound")
end

local function setGpuSwitch(attribute, value)
  run({
    "busctl", "--system", "set-property", ASUSD, `/xyz/ljones/asus_armoury/{attribute}`, ARMOURY,
    "CurrentValue", "i", tostring(value),
  }, "action.gpu_mode", function()
    refreshAsusd()
  end)
end

function ACTIONS.gpuMode(value)
  if gfxPresent then
    run({ "busctl", "--system", "call", GFX, GFX_PATH, GFX, "SetMode", "u", tostring(value) }, "action.gpu_mode", function()
      refreshGfx()
    end)
    return
  end
  local fw = state.asusd ~= nil and state.asusd.gpuFirmware or nil
  local gpu = state.gpu
  if fw == nil or not fw.canQueue or gpu == nil or gpu.source ~= "asusd" then
    return
  end
  if (value == model.GPU_ULTIMATE and not fw.hasMux) or (value == model.GPU_ECO and not fw.hasDgpu) then
    return
  end
  local wantDgpuOff = value == model.GPU_ECO
  local wantDiscrete = value == model.GPU_ULTIMATE
  local nextDgpuOff = fw.dgpuQueued ~= nil and fw.dgpuQueued == 1 or (fw.dgpuQueued == nil and fw.dgpuDisabled)
  local nextDiscrete = fw.muxQueued ~= nil and fw.muxQueued == 0 or (fw.muxQueued == nil and fw.muxDiscrete)
  if fw.hasDgpu and nextDgpuOff ~= wantDgpuOff then
    setGpuSwitch("dgpu_disable", wantDgpuOff and 1 or 0)
  end
  if fw.hasMux and nextDiscrete ~= wantDiscrete then
    setGpuSwitch("gpu_mux_mode", wantDiscrete and 0 or 1)
  end
end

function ACTIONS.keyboardBrightness(value)
  local aura = ledData()
  if aura ~= nil then
    setProperty(aura.path, AURA, "Brightness", "u", value, "action.keyboard")
    return
  end
  if state.kbd ~= nil then
    local target = math.clamp(math.round(tonumber(value) or 0), 0, state.kbd.maxBrightness)
    run({
      "busctl", "--system", "call", UPOWER, UPOWER_KBD_PATH, UPOWER_KBD, "SetBrightness", "i", tostring(target),
    }, "action.keyboard", function()
      refreshKbd()
    end)
  end
end

function ACTIONS.cycleKbdBrightness(delta)
  local aura = ledData()
  if aura ~= nil then
    local choices = aura.brightnessChoices or {}
    if #choices == 0 then
      return
    end
    local idx = 1
    for i, v in ipairs(choices) do
      if v == aura.brightness then
        idx = i
        break
      end
    end
    local nextVal = choices[((idx - 1 + (delta or 1)) % #choices) + 1]
    ACTIONS.keyboardBrightness(nextVal)
    aura.brightness = nextVal
    return
  end
  if state.kbd ~= nil and state.kbd.maxBrightness > 0 then
    local count = state.kbd.maxBrightness + 1
    local nextVal = ((state.kbd.brightness + (delta or 1)) % count)
    ACTIONS.keyboardBrightness(nextVal)
    state.kbd.brightness = nextVal
  end
end

function ACTIONS.keyboardMode(value)
  local aura = ledData()
  if aura ~= nil then
    setProperty(aura.path, AURA, "LedMode", "u", value, "action.keyboard")
  end
end

function ACTIONS.cycleAura(delta)
  local aura = ledData()
  local modes = aura ~= nil and model.auraModes(aura.modes, colourKeyboard()) or {}
  if #modes == 0 then
    return
  end
  local current = 0
  for i, m in ipairs(modes) do
    if m == aura.mode then
      current = i
      break
    end
  end
  local nextIndex = current == 0 and 1 or ((current - 1 + delta) % #modes) + 1
  ACTIONS.keyboardMode(modes[nextIndex])
  aura.mode = modes[nextIndex]
end

function ACTIONS.followTheme(on)
  state.prefs.followTheme = on
  savePrefs()
  publish()
  if on then
    lastAppliedLed = nil
    applyThemeColour()
  elseif state.prefs.colour ~= nil then
    ACTIONS.keyboardColour(state.prefs.colour)
  end
end

function ACTIONS.keyboardColour(hex)
  local h = string.match(hex or "", "^#?(%x%x%x%x%x%x)")
  if h == nil then
    return
  end
  state.prefs.colour = `#{h}`
  state.prefs.followTheme = false
  savePrefs()
  publish()
  setLedColour(tonumber(string.sub(h, 1, 2), 16), tonumber(string.sub(h, 3, 4), 16), tonumber(string.sub(h, 5, 6), 16))
end

function ACTIONS.slash(on)
  local s = state.asusd ~= nil and state.asusd.slash or nil
  if s ~= nil then
    setProperty(s.path, SLASH, "Enabled", "b", on and "true" or "false", "action.slash")
  end
end

function ACTIONS.slashMode(value)
  local s = state.asusd ~= nil and state.asusd.slash or nil
  if s ~= nil then
    setProperty(s.path, SLASH, "Mode", "y", value, "action.slash")
  end
end

noctalia.state.watch(model.REQUEST, function(request)
  if type(request) ~= "table" or type(request.action) ~= "string" then
    return
  end
  local handler = ACTIONS[request.action]
  if handler ~= nil then
    handler(request.value)
  end
end)

-- Lifecycle ---------------------------------------------------------------

function update()
  startStreams()
  if retry.asusd then
    retry.asusd = false
    refreshAsusd()
  end
  if gfxPresent == nil or retry.gfx then
    retry.gfx = false
    refreshGfx()
  end
  if retry.upower then
    retry.upower = false
    refreshCharge()
  end
  if retry.kbd then
    retry.kbd = false
    refreshKbd()
  end
  if batteryPath == nil then
    findBattery()
  end
  applyThemeColour()
end

function onConfigChanged()
  local rgb = colourKeyboard()
  if rgb ~= lastRgbKeyboard then
    lastRgbKeyboard = rgb
    lastAppliedLed = nil
    applyThemeColour()
  end
end

function onIpc(event, payload)
  if event == "refresh" then
    refreshAsusd()
    refreshGfx()
    if state.asusd == nil or state.asusd.aura == nil then
      kbdPresent = nil
      refreshKbd()
    end
    if batteryPath == nil then
      noBattery = false
      findBattery()
    else
      refreshCharge()
    end
  elseif event == "next-profile" then
    ACTIONS.cycleProfile(1)
  elseif event == "previous-profile" then
    ACTIONS.cycleProfile(-1)
  elseif event == "next-kbd-brightness" then
    ACTIONS.cycleKbdBrightness(1)
  elseif event == "previous-kbd-brightness" then
    ACTIONS.cycleKbdBrightness(-1)
  elseif event == "next-aura" then
    ACTIONS.cycleAura(1)
  elseif event == "previous-aura" then
    ACTIONS.cycleAura(-1)
  elseif event == "set-charge-limit" and payload ~= nil then
    ACTIONS.chargeLimitValue(payload)
  end
end

noctalia.setUpdateInterval(TICK_MS)
lastRgbKeyboard = colourKeyboard()
loadPrefs()
publish()
refreshAsusd()
refreshGfx()
findBattery()
startStreams()
