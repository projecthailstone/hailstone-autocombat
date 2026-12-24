-- Exercise the script's actual command handlers and loop, one tick per resume.
local settings = require('lib.settings')
local profiles = require('lib.profiles')
local fake = require('fake')
local root = arg[0]:match("^(.*)/tests/run%.lua$") or "."
local function value(x) return function() return x end end
local function noop() end

local function session(store, w, other)
  local command
  local io = fake.io()
  local ui = { keeps = {} } -- keeps: each function's opts.keep, by name
  local hs = { chat = io.cmd, menu = noop, player = value({}), server_rule = noop,
    ui_function = function(k, fn, opts) ui[k], ui.keeps[k] = fn, opts and opts.keep end,
    hold_autoskill = noop }
  local me = { Name = value("Test"), CastTimeLeft = value(0), NumGems = value(8), Level = value(42),
    Gem = value({ Name = noop }), Casting = noop, Moving = value(false), CombatState = value("ACTIVE"),
    Book = function(k)
      if type(k) == "string" then return value(1) end
      return { Level = value(1) }
    end }
  local mq = { TLO = { Me = me, EverQuest = { Server = value("Test"), GameState = value("INGAME") } },
    gettime = value(1000), cmd = io.cmd, bind = function(_, fn) command = fn end, delay = coroutine.yield }
  local modules = { lfs = {
    dir = function() return ("Test_Other.lua"):gmatch(".+") end,
    attributes = function(_, k) return k == "mode" and "file" or 200 end,
  }, mq = mq, hailstone = hs,
    ["lib.world"] = { read = value(w), hater_count = value(0), alive = noop } }
  local env = setmetatable({
    require = function(name) return modules[name] or require(name) end,
    loadfile = function(path)
      return value(path == "autocombat/Test_Other.lua" and other or profiles.save(store))
    end,
  }, { __index = _G })
  local tick = coroutine.wrap(assert(loadfile(root .. "/autocombat/init.lua", "t", env)))
  tick()
  command("on")
  return tick, command, io, ui
end

-- The two functions the windows ask for: marks (the extended target window) and windows (the closed window). Their
-- keep is set, and their answers are the fields the state gives those windows.
case("session: marks and windows answer what their windows draw, each kept as set", function()
  local tick, _, _, ui = session(profiles.load(nil, settings.repair), fake.world())
  tick()
  eq(ui.keeps.marks, 0.25, "marks is kept a quarter second")
  eq(ui.keeps.windows, 0.1, "windows is kept a tenth of a second")
  eq(ui.keeps.state, nil, "state is not kept: an open window reads it on every draw")
  local m, w = ui.marks(), ui.windows()
  check(m.running ~= nil, "marks says whether it runs")
  eq(m.force_id, 0, "no mob forced")
  eq(#m.ignored, 0, "no mob ignored")
  eq(#m.unreachable, 0, "no mob out of reach")
  eq(#m.xtargets, 0, "no mob on the list")
  eq(w.open, true, "the compact window shows from the start")
  eq(w.settings_open, false, "settings closed")
  ui.command("close")
  eq(ui.windows().open, false, "closed by its close button")
  ui.command("settings")
  eq(ui.windows().settings_open, true, "settings shown by its command")
  check(ui.marks().xtargets ~= nil, "marks still answers while settings are open")
end)

-- The compact window's answer: the fields it reads, kept a tenth of a second; the commands that change them show in it.
case("session: view answers the compact window's fields, kept a tenth of a second", function()
  local tick, _, _, ui = session(profiles.load(nil, settings.repair), fake.world())
  tick()
  eq(ui.keeps.view, 0.1, "view is kept a tenth of a second")
  local v = ui.view()
  eq(v.open, true, "the compact window shows from the start")
  eq(v.settings_open, false, "settings closed")
  check(type(v.running) == "boolean", "running says whether it runs")
  if not v.running then eq(v.status, "Paused", "paused says so") end
  eq(v.burn, false, "no burn from the start")
  check(type(v.allowed) == "table", "allowed is a table of modes")
  check(v.rev ~= nil, "the settings' revision is there")
  ui.command("close")
  eq(ui.view().open, false, "closed by its close button")
  ui.command("settings")
  eq(ui.view().settings_open, true, "settings shown by its command")
  eq(ui.windows().settings_open, true, "the closed-window answer agrees")
end)

case("session: switching from assist to manual ends follow", function()
  local store = profiles.load({ mode = "assist", assist = { follow = true } }, settings.repair)
  profiles.create(store, "Manual", nil, {}, settings.defaults, settings.repair)
  store.active = "Default"
  local tick, command, io = session(store, fake.world({ assist = { id = 33, name = "Other", distance = 200 } }))
  tick()
  check(io.has("/nav id 33 distance=20"), "following")
  io.clear()
  command("profile", "Manual")
  tick()
  check(io.has("/nav stop"), "old navigation stopped")
  check(not io.has("/nav id 33 distance=20"), "no new follow")
end)

case("session: character copy reads the active profile and still accepts flat settings", function()
  local src = profiles.load(nil, settings.repair)
  profiles.create(src, "Raid", nil, {}, settings.defaults, settings.repair)
  local raid = profiles.current(src)
  raid.general.action_gap, raid.general.stick = 2, false
  for _, data in ipairs({ profiles.save(src), raid }) do
    local _, _, _, ui = session(profiles.load(nil, settings.repair), fake.world(), data)
    check(ui.copy_from("Test_Other.lua", { "general" }).ok, "copy succeeded")
    eq(ui.settings().general.action_gap, 2, "source gap")
    eq(ui.settings().general.stick, false, "source stick")
  end
  src.active = "Missing"
  local _, _, _, ui = session(profiles.load({ general = { action_gap = 1 } }, settings.repair),
    fake.world(), profiles.save(src))
  check(not ui.copy_from("Test_Other.lua", { "general" }).ok, "invalid profile rejected")
  eq(ui.settings().general.action_gap, 1, "existing value preserved")
end)

case("session: safety pauses preempt memorizing before and during a pass", function()
  local store = profiles.load({ rest = { stop_hp = 25 }, general = { memorize_spells = true },
    spells = { { name = "Heal", kind = "spell", target = "self" } } }, settings.repair)
  for _, reason in ipairs({ "low", "dead", "forbidden" }) do
    local w = fake.world()
    local tick, _, io, ui = session(store, w)
    if reason ~= "low" then
      tick()
      check(io.has('/memspell 1 "Heal"'), "started while safe")
    end
    io.clear()
    if reason == "low" then w.me.hp = 10
    elseif reason == "dead" then w.me.dead = true
    else w.allowed.manual = false end
    ui.command("memorize_now")
    tick()
    check(not io.has('/memspell 1 "Heal"'), "no cast on " .. reason)
    check(table.concat(io.lines, "|"):find("Auto Combat: ", 1, true), "paused on " .. reason)
    w.me.hp, w.me.dead, w.allowed.manual = 100, false, true
    tick()
    check(not io.has('/memspell 1 "Heal"'), "stays paused")
  end
end)
