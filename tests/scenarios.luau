-- Scenarios (concatenated after service.luau by run_tests.sh; service locals
-- such as `state` are in scope here). One scenario runs per process.
do
  local function argvHas(argv, tok)
    for _, v in ipairs(argv) do
      if tostring(v) == tok then
        return true
      end
    end
    return false
  end

  local function startService(opts)
    opts = opts or {}
    H.complete("GetManagedObjects", H.ok(H.managed(opts)))
    if opts.gfx then
      H.complete("supergfxctl.Daemon", H.ok(H.gfxStdout(opts.gfxMode or 0, 0, 4, { 0, 1, 5 })))
    else
      H.complete("supergfxctl.Daemon", H.ok(H.nullLines(4)))
    end
    local devices = opts.devices or { "/org/freedesktop/UPower/devices/battery_BAT0" }
    H.complete("EnumerateDevices", H.ok(H.jsonEncode({ data = { devices } })))
    if opts.batteryFound ~= false and #devices > 0 then
      H.complete("PowerSupply", H.ok(H.jsonEncode({ data = true })))
      H.complete("GetAll", H.ok(H.chargeStdout(true, 80, true)))
    end
    if opts.aura == nil then
      if opts.kbd then
        H.complete("KbdBacklight", H.ok(H.kbdStdout(opts.kbd.max, opts.kbd.cur)))
      else
        H.complete("KbdBacklight", H.ok(H.nullLines(2)))
      end
    end
  end

  local function sentProps()
    local out = {}
    for _, call in ipairs(H.calls) do
      if argvHas(call.argv, "set-property") then
        for _, tok in ipairs({ "PlatformProfile", "PlatformProfileOnAc", "PlatformProfileOnBattery" }) do
          if argvHas(call.argv, tok) then
            table.insert(out, { prop = tok, value = call.argv[#call.argv] })
          end
        end
      end
    end
    return out
  end

  local function sentLedModes()
    local out = {}
    for _, call in ipairs(H.calls) do
      if argvHas(call.argv, "LedMode") then
        table.insert(out, call.argv[#call.argv])
      end
    end
    return out
  end

  local function sentSetBrightness()
    local out = {}
    for _, call in ipairs(H.calls) do
      if argvHas(call.argv, "SetBrightness") then
        table.insert(out, call.argv[#call.argv])
      end
    end
    return out
  end

  local scenarios = {}

  function scenarios.power_unit()
    local power = require("./lib/power")
    local function fakeHost(supplies)
      local files, names = {}, {}
      for i, s in ipairs(supplies) do
        names[i] = s.name
        files[`/sys/class/power_supply/{s.name}/type`] = s.type
        if s.online ~= nil then
          files[`/sys/class/power_supply/{s.name}/online`] = s.online
        end
      end
      return {
        listDir = function(p)
          if p == "/sys/class/power_supply" then
            return names
          end
          return {}
        end,
        readFile = function(p)
          return files[p]
        end,
        string = { trim = H.trim },
      }
    end
    H.eq(
      power.pluggedIn(fakeHost({ { name = "AC0", type = "Mains", online = "0\n" }, { name = "AC1", type = "Mains", online = "1\n" } })),
      true,
      "any readable Mains online=1 -> true"
    )
    H.eq(power.pluggedIn(fakeHost({ { name = "AC0", type = "Mains", online = "0\n" } })), false, "one readable 0 -> false")
    H.eq(
      power.pluggedIn(fakeHost({ { name = "AC0", type = "Mains", online = "0\n" }, { name = "AC1", type = "Mains" } })),
      false,
      "0 plus unreadable -> false"
    )
    H.eq(power.pluggedIn(fakeHost({})), nil, "no supplies -> nil")
    H.eq(power.pluggedIn(fakeHost({ { name = "AC0", type = "Mains" } })), nil, "unreadable online -> nil")
    H.eq(power.pluggedIn(fakeHost({ { name = "BAT0", type = "Battery", online = "1\n" } })), nil, "battery only -> nil")
    H.eq(power.pluggedIn({ listDir = function() return nil end, readFile = function() return nil end, string = { trim = H.trim } }), nil, "nil listDir -> nil")
  end

  function scenarios.profile_cycle_failure_no_false_publish()
    startService({ profile = 0 })
    H.eq(H.latest().asusd.profile, 0, "initial profile 0")
    H.req("cycleProfile", 1)
    H.eq(H.pendingCount("PlatformProfile"), 1, "one profile write in flight")
    H.eq(H.latest().asusd.profile, 0, "no optimistic publish before write completes")
    H.complete("PlatformProfile", H.failResult())
    H.eq(H.latest().asusd.profile, 0, "failed cycle must not publish false profile")
    H.eq(H.latest().failures, 1, "failure counted once")
    H.eq(state.asusd.profile, 0, "confirmed state profile unchanged after failure")
    -- Recovery: cycling again bases on confirmed profile.
    H.req("cycleProfile", 1)
    H.eq(H.pendingCount("PlatformProfile"), 1, "retry write in flight")
    H.complete("PlatformProfile", H.ok(""))
    -- The read launched after the failure can complete after the retry.
    H.complete("GetManagedObjects", H.ok(H.managed({ profile = 0 })))
    H.complete("GetManagedObjects", H.ok(H.managed({ profile = 1 })))
    H.eq(H.latest().asusd.profile, 1, "confirmed profile after successful retry")
  end

  function scenarios.profile_fast_cycles_serialized_coalesced()
    startService({ profile = 0 })
    H.req("cycleProfile", 1) -- 0 -> 1 (in flight)
    H.req("cycleProfile", 1) -- 1 -> 2 (queued)
    H.req("cycleProfile", 1) -- 2 -> 0 (coalesces queued)
    H.eq(H.pendingCount("set-property"), 1, "fast cycles serialize: only one write in flight")
    local sent = sentProps()
    H.eq(#sent, 1, "one profile write sent so far")
    H.eq(tostring(sent[1].value), "1", "first sent target is 1")
    H.complete("PlatformProfile", H.ok(""))
    -- First write done: refresh requested and coalesced next write sent (0).
    H.eq(H.pendingCount("PlatformProfile"), 1, "coalesced write sent after first completes")
    sent = sentProps()
    H.eq(#sent, 2, "exactly two writes sent")
    H.eq(tostring(sent[2].value), "0", "latest coalesced target 0 sent (intermediate 2 skipped)")
    H.complete("GetManagedObjects", H.ok(H.managed({ profile = 1 })))
    H.complete("PlatformProfile", H.ok(""))
    H.complete("GetManagedObjects", H.ok(H.managed({ profile = 0 })))
    H.eq(H.latest().asusd.profile, 0, "final confirmed profile 0")
    H.eq(H.latest().failures, 0, "no failures")
  end

  function scenarios.kbd_upower_cycle_failure_no_false_publish()
    startService({ kbd = { max = 3, cur = 1 } })
    H.check(H.latest().kbd ~= nil, "kbd present")
    H.eq(H.latest().kbd.brightness, 1, "initial brightness 1")
    H.req("cycleKbdBrightness", 1)
    H.eq(H.pendingCount("SetBrightness"), 1, "one UPower brightness write in flight")
    local sent = sentSetBrightness()
    H.eq(#sent, 1, "one SetBrightness sent")
    H.eq(tostring(sent[1]), "2", "target brightness 2")
    H.eq(H.latest().kbd.brightness, 1, "no optimistic publish")
    H.complete("SetBrightness", H.failResult())
    H.eq(H.latest().kbd.brightness, 1, "failed cycle must not publish false brightness")
    H.eq(H.latest().failures, 1, "failure counted")
    H.eq(state.kbd.brightness, 1, "confirmed kbd brightness unchanged")
    H.req("cycleKbdBrightness", 1)
    H.complete("SetBrightness", H.ok(""))
    H.complete("KbdBacklight", H.ok(H.kbdStdout(3, 1)))
    H.complete("KbdBacklight", H.ok(H.kbdStdout(3, 2)))
    H.eq(H.latest().kbd.brightness, 2, "confirmed brightness after retry")
  end

  function scenarios.profile_discards_refresh_older_than_last_write()
    startService({ profile = 0 })
    H.req("cycleProfile", 1) -- 0 -> 1
    H.req("cycleProfile", 1) -- 1 -> 2, queued
    H.complete("PlatformProfile", H.ok("")) -- launches a read and writes 2
    H.complete("PlatformProfile", H.ok("")) -- 2 succeeds before old read returns
    H.complete("GetManagedObjects", H.ok(H.managed({ profile = 1 })))
    H.eq(H.latest().asusd.profile, 0, "old read cannot be mistaken for the post-write confirmation")
    H.req("cycleProfile", 1)
    local sent = sentProps()
    H.eq(tostring(sent[#sent].value), "0", "fast cycle continues from the last requested value, 2")
  end

  function scenarios.aura_effect_cycle_failure_and_fast()
    startService({ aura = { brightness = 2, mode = 0, modes = { 0, 1, 2, 3, 10 }, choices = { 0, 1, 2, 3 } } })
    H.eq(H.latest().asusd.aura.mode, 0, "initial aura mode 0")
    H.req("cycleAura", 1)
    H.eq(H.pendingCount("LedMode"), 1, "LedMode write in flight")
    H.complete("LedMode", H.failResult())
    H.eq(H.latest().asusd.aura.mode, 0, "failed effect cycle must not publish false mode")
    H.eq(H.latest().failures, 1, "failure counted")
    H.eq(state.asusd.aura.mode, 0, "confirmed aura mode unchanged")
    -- Fast repeats: serialize + coalesce to the latest intended mode (10).
    H.complete("GetManagedObjects", H.ok(H.managed({ aura = { brightness = 2, mode = 0, modes = { 0, 1, 2, 3, 10 }, choices = { 0, 1, 2, 3 } } })))
    H.req("cycleAura", 1) -- 0 -> 1 in flight
    H.req("cycleAura", 1) -- 1 -> 10 queued
    H.eq(H.pendingCount("LedMode"), 1, "fast effect cycles serialize")
    H.complete("LedMode", H.ok(""))
    H.eq(H.pendingCount("LedMode"), 1, "coalesced LedMode write sent")
    local modes = sentLedModes()
    H.eq(tostring(modes[#modes]), "10", "latest coalesced mode 10 sent")
    H.complete("LedMode", H.ok(""))
    H.complete("GetManagedObjects", H.ok(H.managed({ aura = { brightness = 2, mode = 10, modes = { 0, 1, 2, 3, 10 }, choices = { 0, 1, 2, 3 } } })))
    H.complete("GetManagedObjects", H.ok(H.managed({ aura = { brightness = 2, mode = 10, modes = { 0, 1, 2, 3, 10 }, choices = { 0, 1, 2, 3 } } })))
    H.eq(H.latest().asusd.aura.mode, 10, "final confirmed aura mode 10")
  end

  function scenarios.aura_brightness_cycle_failure()
    startService({ aura = { brightness = 1, mode = 0, modes = { 0, 1, 10 }, choices = { 0, 1, 2, 3 } } })
    H.eq(H.latest().asusd.aura.brightness, 1, "initial aura brightness 1")
    H.req("cycleKbdBrightness", 1)
    H.eq(H.pendingCount("Brightness"), 1, "Aura brightness write in flight")
    H.complete("Brightness", H.failResult())
    H.eq(H.latest().asusd.aura.brightness, 1, "failed brightness cycle must not publish false value")
    H.eq(H.latest().failures, 1, "failure counted")
    H.eq(state.asusd.aura.brightness, 1, "confirmed aura brightness unchanged")
  end

  function scenarios.power_unknown_profile()
    -- Harness empties /sys/class/power_supply for this scenario.
    startService({ profile = 0, profileOnAc = 0, profileOnBattery = 2, changeOnAc = true, changeOnBattery = true })
    H.req("profile", 1)
    local sent = sentProps()
    H.eq(#sent, 1, "one profile write")
    H.eq(sent[1].prop, "PlatformProfile", "unknown power: write current profile, never AC/battery default")
    H.complete("PlatformProfile", H.ok(""))
    H.complete("GetManagedObjects", H.ok(H.managed({ profile = 1, profileOnAc = 0, profileOnBattery = 2, changeOnAc = true, changeOnBattery = true })))
    -- Known AC: profile action follows the AC default property.
    H.dirs["/sys/class/power_supply"] = { "AC0" }
    H.files["/sys/class/power_supply/AC0/type"] = "Mains\n"
    H.files["/sys/class/power_supply/AC0/online"] = "1\n"
    H.req("profile", 2)
    sent = sentProps()
    H.eq(sent[#sent].prop, "PlatformProfileOnAc", "on AC with changeOnAc: PlatformProfileOnAc")
    H.complete("PlatformProfileOnAc", H.ok(""))
    H.complete("GetManagedObjects", H.ok(H.managed({ profile = 1, profileOnAc = 2, profileOnBattery = 2, changeOnAc = true, changeOnBattery = true })))
    -- Known battery: battery default property.
    H.files["/sys/class/power_supply/AC0/online"] = "0\n"
    H.req("profile", 0)
    sent = sentProps()
    H.eq(sent[#sent].prop, "PlatformProfileOnBattery", "on battery with changeOnBattery: PlatformProfileOnBattery")
  end

  function scenarios.supergfx_late_discovery()
    startService({ gfx = false })
    H.check(H.latest().gpu == nil, "no gpu initially")
    local stream = H.findStream("org.supergfxctl.Daemon")
    H.check(stream ~= nil, "supergfxd monitor stream started even though daemon absent at probe")
    H.emitStream("org.supergfxctl.Daemon", '"org.supergfxctl.Daemon" is owned by :1.99')
    H.eq(H.pendingCount("supergfxctl.Daemon"), 1, "owner-gained reprobes supergfxd")
    H.complete("supergfxctl.Daemon", H.ok(H.gfxStdout(1, 1, 1, { 0, 1, 5 })))
    H.eq(H.latest().gpu.source, "supergfxd", "gpu source supergfxd after late discovery")
    H.eq(H.latest().gpu.mode, 1, "gpu mode eco after late discovery")
  end

  local function rootUpowerStream()
    for _, s in ipairs(H.streams) do
      if string.find(s.cmd, "--dest org.freedesktop.UPower", 1, true)
        and not string.find(s.cmd, "devices/", 1, true)
        and not string.find(s.cmd, "KbdBacklight", 1, true)
      then
        return s
      end
    end
    return nil
  end

  function scenarios.upower_late_discovery_owner()
    startService({ devices = {}, batteryFound = false, kbd = nil })
    H.check(H.latest().kbd == nil, "no kbd initially")
    H.check(H.latest().charge == nil, "no charge state initially")
    local stream = rootUpowerStream()
    H.check(stream ~= nil, "root UPower monitor stream started even though devices absent")
    stream.cb('"org.freedesktop.UPower" is owned by :1.77')
    H.eq(H.pendingCount("EnumerateDevices"), 1, "owner-gained re-enumerates UPower devices")
    H.eq(H.pendingCount("KbdBacklight"), 1, "owner-gained reprobes KbdBacklight")
    H.complete("EnumerateDevices", H.ok(H.jsonEncode({ data = { { "/org/freedesktop/UPower/devices/battery_BAT0" } } })))
    H.complete("PowerSupply", H.ok(H.jsonEncode({ data = true })))
    H.complete("GetAll", H.ok(H.chargeStdout(true, 80, true)))
    H.complete("KbdBacklight", H.ok(H.kbdStdout(3, 2)))
    H.eq(H.latest().kbd.brightness, 2, "kbd brightness discovered late")
    H.check(H.latest().charge ~= nil and H.latest().charge.enabled == true, "charge fallback discovered late")
  end

  function scenarios.upower_device_added_discovers_battery()
    startService({ devices = {}, batteryFound = false, kbd = { max = 3, cur = 1 } })
    H.check(H.latest().charge == nil, "no battery initially")
    local stream = rootUpowerStream()
    H.check(stream ~= nil, "root UPower monitor stream present")
    stream.cb('/org/freedesktop/UPower DeviceAdded("/org/freedesktop/UPower/devices/battery_BAT1")')
    H.eq(H.pendingCount("EnumerateDevices"), 1, "DeviceAdded re-enumerates devices")
    H.complete("EnumerateDevices", H.ok(H.jsonEncode({ data = { { "/org/freedesktop/UPower/devices/battery_BAT1" } } })))
    H.complete("PowerSupply", H.ok(H.jsonEncode({ data = true })))
    H.complete("GetAll", H.ok(H.chargeStdout(true, 80, true)))
    H.check(H.latest().charge ~= nil and H.latest().charge.enabled == true, "battery charge state discovered via DeviceAdded")
  end

  function scenarios.upower_single_monitor_and_battery_replacement()
    startService({ kbd = { max = 3, cur = 1 } })
    local count = 0
    for _, s in ipairs(H.streams) do
      if string.find(s.cmd, "--dest org.freedesktop.UPower", 1, true) then
        count += 1
      end
    end
    H.eq(count, 1, "one all-object UPower monitor is sufficient for both devices")
    local stream = rootUpowerStream()
    stream.cb("/org/freedesktop/UPower/KbdBacklight: org.freedesktop.UPower.KbdBacklight.BrightnessChanged (2,)")
    H.eq(H.pendingCount("KbdBacklight"), 1, "brightness signal refreshes the keyboard")
    H.complete("KbdBacklight", H.ok(H.kbdStdout(3, 2)))
    stream.cb("/org/freedesktop/UPower/devices/battery_BAT0: org.freedesktop.DBus.Properties.PropertiesChanged ('org.freedesktop.UPower.Device', {'ChargeEndThreshold': <byte 80>}, [])")
    H.eq(H.pendingCount("GetAll"), 1, "charge signal refreshes the selected battery")
    stream.cb("/org/freedesktop/UPower: org.freedesktop.UPower.DeviceRemoved (objectpath '/org/freedesktop/UPower/devices/battery_BAT0',)")
    H.check(H.latest().charge == nil, "removal clears the old battery's charge state")
    H.complete("EnumerateDevices", H.ok(H.jsonEncode({ data = { { "/org/freedesktop/UPower/devices/battery_BAT1" } } })))
    H.complete("PowerSupply", H.ok(H.jsonEncode({ data = true })))
    H.complete("GetAll", H.ok(H.chargeStdout(true, 80, true)))
    H.check(H.latest().charge == nil, "a read from the old battery must not repopulate the cleared state")
    H.complete("GetAll", H.ok(H.chargeStdout(true, 70, true)))
    H.eq(H.latest().charge.limit, 70, "replacement battery has its own charge state")
  end

  local name = H.scenario
  local fn = scenarios[name]
  if fn == nil then
    error("unknown scenario: " .. tostring(name))
  end
  fn()
  print("PASS " .. name)
end
