-- Auto Combat for Hailstone: fights for you in one of three modes.
--   Manual  full:    run into a pack; it targets the mobs on you (the extended target list's auto haters), keeps in
--                    melee range, attacks, sends the pet, and fires your Spells and Abilities rows.
--           partial: you position yourself and pick the mob; it fires the rows on the NPC you target once it is on
--                    you or you attack it, and only turns to face it.
--   Hunter:          as Manual full, and when nothing is on you it rests, then finds a mob and walks to it
--                    (/nav), roaming the zone or pulling back to a camp, until paused.
--   Assist:          as Manual full, but it fights only what the assist (the group's main assist, or a name) is on,
--                    once its health is low enough, and follows the assist between fights.
-- The Spells and Abilities pages are ordered rows: the first row whose conditions hold and that is ready fires.
--
-- Two windows: a compact one (the mode, Start / Pause, what it is doing; it opens when the script starts) and the
-- settings (its gear button, or /autocombat settings).
--
-- Burn mode (the compact window's Burn, /autocombat burn): the rows marked "only during burn" fire only while it is
-- on; it ends by itself once the extended target list is clear after a fight, or when turned off.
--
-- The extended target window (the Modern pack's, through its lib/xtarget.lua) gets Force (fight this one first, until
-- it dies) and Ignore (leave it alone while anything else is on the list) on each mob.
-- On Project Triune the pet attack goes out as the server's own order (/say #petcmd attack all), not /pet attack.
--
-- /autocombat [show | settings | on | off | toggle | burn [on|off] | force | ignore |
--             mode manual|hunter|assist | style full|partial | camp | profile [name] | status]
-- Settings are kept per server and character in scripts/config/autocombat/, as one or more profiles (lib/profiles). A
-- server may turn modes off in its hailstone.cfg: [autocombat] manual = off, hunter = off, assist = off.
local mq = require('mq')
local hs = require('hailstone')
local catalog = require('lib.catalog')
local settings_mod = require('lib.settings')
local engine = require('lib.engine')
local world_mod = require('lib.world')
local rules = require('lib.rules')
local mobcon = require('lib.mobcon')
local reach_evidence = require('lib.reach_evidence')
local whitelist = require('lib.whitelist')
local server_mod = require('lib.server')
local profiles = require('lib.profiles')
local character_copy = require('lib.character_copy')
local has_lfs, lfs = pcall(require, 'lfs')
local memorize = require('lib.memorize')

local NAME = "autocombat"
local TICK_MS = 100
local SETTINGS_DIR = "autocombat"   -- the settings files' folder, in the script's config folder
local MAX_DIR_ENTRIES = 10000       -- the most names read from that folder
local MAX_SETTINGS_BYTES = 1048576  -- another character's settings file is read only up to this size

local S = settings_mod.defaults()   -- the settings in use: the active profile's
local store = profiles.load(nil, settings_mod.repair) -- the character's profiles (lib/profiles); S is the active one
local rev = 1                       -- bumped on every change, so the window knows to read them again
local dirty_at = nil                -- when an unsaved change was made
local loaded_for = nil              -- the settings file loaded ("" before a character is in the world)
local open = true                   -- the compact window shows (from the start, so /lua run brings it up)
local settings_open = false         -- the settings window shows
local E = engine.new()
local held = false                  -- autoskill held
local row_status = { spells = {}, abilities = {}, items = {} }
local MEM = memorize.new()          -- memorizing the Spells rows into the gems
local mem = { plan = nil, rev = -1, at = -1e9, status = nil, gems = 0, supported = false, broken = nil }
local MEM_PLAN_MS = 1000            -- how often the plan is made again (the spell book and the gems can change)
local spell_cache = nil
local con_cache = mobcon.new() -- bounded, per-zone faction results from OP_Consider packets
local can_read_consider = false
local REACH = reach_evidence.new()  -- swing and "too far" packet times, for repositioning (w.reach)
local reach_tried = false           -- the reach packet handlers were tried (once, see watch_reach)
local reach_me, reach_target = 0, 0 -- my spawn ID and my target's, from the last snapshot (0: none, record nothing)
local reach_forgot_at = -1e9
local reach_zone = nil              -- the zone the evidence belongs to: spawn numbers start over in each
local REACH_FORGET_MS = 5000        -- how often evidence on spawns no longer on me or targeted is dropped

local function say(text) hs.chat('[Auto Combat] ' .. text, 15) end

-- ---------------------------------------------------------------- settings

local function clean(s) return (tostring(s or ""):gsub("[^%w_%-]", "_")) end

-- A character's settings file on a server (both names as the game gives them).
local function profile_path(server, char)
  return SETTINGS_DIR .. "/" .. clean(server) .. "_" .. clean(char) .. ".lua"
end

local function settings_path()
  local server = mq.TLO.EverQuest.Server() or ""
  local char = mq.TLO.Me.Name() or ""
  if server == "" or char == "" then return nil end
  return profile_path(server, char)
end

local function load_settings()
  local path = settings_path()
  if not path or path == loaded_for then return end
  loaded_for = path
  mobcon.set_zone(con_cache, nil) -- the same zone's spawn IDs may belong to another character
  E.consider = nil
  local chunk = loadfile(path)
  local ok, t = false, nil
  if chunk then ok, t = pcall(chunk) end
  store = profiles.load(ok and t or nil, settings_mod.repair)
  S = profiles.current(store)
  rev = rev + 1
  spell_cache = nil
end

local function changed()
  rev = rev + 1
  dirty_at = mq.gettime()
end

-- S is often replaced by a repaired copy: it goes back into the store before the store is used.
local function sync() store.profiles[store.active] = S end

local function save_if_due()
  if dirty_at and loaded_for and mq.gettime() - dirty_at > 1500 then
    sync()
    mq.pickle(loaded_for, profiles.save(store))
    dirty_at = nil
  end
end

-- ---------------------------------------------------------------- the server's rules

local function allowed()
  local a = {}
  for _, m in ipairs(settings_mod.MODES) do
    local v = hs.server_rule("autocombat", m)
    a[m] = not (v and (v:lower() == "off" or v:lower() == "no" or v == "0"))
  end
  return a
end

-- ---------------------------------------------------------------- acting

local act = {
  cmd = function(line) mq.cmd(line) end,
  pet_attack = function() mq.cmd(server_mod.pet_order(hs, mq.gettime())) end,
  pet_back_off = function() mq.cmd(server_mod.pet_back_off(hs, mq.gettime())) end,
  pet_group = function() return server_mod.triune(hs, mq.gettime()) end,
  -- Triune's order reaches every pet, so it goes again less often; nil elsewhere: the engine's own gap.
  pet_retry_ms = function() return server_mod.pet_retry_ms(hs, mq.gettime()) end,
  use = function(kind, name) return hs.use_ability(kind, name) end,
  delay = function(ms, fn) mq.delay(ms, fn) end,
  casting = function() return mq.TLO.Me.Casting() ~= nil end,
  say = say,
  consider = function(id, name)
    if not can_read_consider then return false end
    local player = hs.player()
    local data = mobcon.request(con_cache, id, name, mq.gettime(), player and player.spawn_id)
    if not data then return false end
    -- Send OP_Consider directly for this NPC. Do not change the visible target
    -- or print the server's response to the chat window.
    local ok = pcall(hs.send_packet, 'zone', mobcon.OPCODE, data)
    if not ok then mobcon.cancel(con_cache, true) end
    return ok
  end,
}

local function start()
  load_settings()
  local a = allowed()
  if a[S.mode] == false then
    say("this server does not allow " .. S.mode .. " mode.")
    return
  end
  engine.start(E, act)
  say("on (" .. S.mode .. (S.mode == "manual" and (", " .. S.style) or "") .. ").")
end

local function pause(why)
  MEM.asked = false
  if E.running then engine.pause(E, act, why) end
  mobcon.cancel(con_cache)
  if not why then say("paused.") end
end

-- ---------------------------------------------------------------- the extended target list and the marks

-- Each slot of the extended target list, in order ({ id = 0 } when empty), for the window's buttons; and the ids of
-- its auto haters.
local function xtargets()
  local out, haters = {}, {}
  local n = tonumber(hs.player() and hs.player().xtarget_slots) or 0
  for i = 1, n do
    local x = hs.xtarget(i)
    local id = x and x.spawn_id or 0
    out[i] = { id = id, name = x and x.name or "" }
    if id ~= 0 and x.type == 1 then haters[#haters + 1] = id end
  end
  return out, haters
end

local xt_list = {}

local function mark(kind, id, name)
  if not id or id == 0 then
    local t = mq.TLO.Target
    id, name = tonumber(t.ID()) or 0, t.CleanName()
    if id == 0 then return say("target a mob first.") end
  end
  if kind == "force" then engine.force(E, id, name, act) else engine.ignore(E, id, name, act) end
  say(E.last .. ".")
end

local function burn(on)
  if on == nil then on = not E.burn end
  engine.set_burn(E, on, act)
  say(E.burn and "burn on: the burn rows may fire until the extended target list is clear." or "burn off.")
end

-- ---------------------------------------------------------------- profiles

-- What the window and /autocombat profile do with the profiles: "select", "create", "rename", "delete". Returns
-- true, or nil and why not (said in chat for the command; the window shows it).
local function profile_action(what, a, b, c)
  load_settings()
  if not loaded_for then return nil, "No character yet." end
  sync()
  local before = S
  local ok, why
  if what == "select" then ok, why = profiles.select(store, a)
  elseif what == "create" then
    ok, why = profiles.create(store, a, b, c, settings_mod.defaults, settings_mod.repair)
  elseif what == "rename" then ok, why = profiles.rename(store, a, b)
  elseif what == "delete" then ok, why = profiles.delete(store, a)
  else return nil, "Unknown." end
  if not ok then return nil, why end
  S = profiles.current(store)
  changed()
  if S ~= before then -- another profile in use (not a rename, nor a delete of another one)
    engine.change_profile(E, act)
    row_status = { spells = {}, abilities = {}, items = {} }
    if E.running and allowed()[S.mode] == false then pause("this server does not allow " .. S.mode .. " mode") end
  end
  return true
end

local function set_camp()
  load_settings()
  S.hunter.camp = { x = mq.TLO.Me.X(), y = mq.TLO.Me.Y(), z = mq.TLO.Me.Z(), zone = mq.TLO.Zone.ShortName() or "" }
  S = settings_mod.repair(S)
  changed()
  say(string.format("camp set here (%.0f, %.0f).", S.hunter.camp.y, S.hunter.camp.x))
end

-- Rows from the Ability Book's autoskill list, added to the Abilities page (not twice).
local function import_autoskill()
  local have = {}
  for _, r in ipairs(S.abilities) do have[r.kind .. ":" .. r.name:lower()] = true end
  local added = 0
  for _, a in ipairs(hs.autoskill_list() or {}) do
    local kind = a.key:match("^(%a+):")
    kind = kind == "spell" and "disc" or kind
    if a.name ~= "" and (kind == "aa" or kind == "disc" or kind == "skill") and not have[kind .. ":" .. a.name:lower()] then
      local row = { name = a.name, kind = kind, target = "enemy", phase = "combat", conditions = {} }
      if a.when == "always" then row.phase = "always" elseif a.when == "resting" then row.phase = "rest" end
      if a.when ~= "fighting" then row.target = "self" end
      local c = row.conditions
      if a.endurance > 0 then c[#c + 1] = { who = "me", what = "endurance", op = ">=", value = a.endurance } end
      if a.mana > 0 then c[#c + 1] = { who = "me", what = "mana", op = ">=", value = a.mana } end
      if a.target_hp_below > 0 then c[#c + 1] = { who = "target", what = "hp", op = "<", value = a.target_hp_below } end
      if a.target_hp_above > 0 then c[#c + 1] = { who = "target", what = "hp", op = ">", value = a.target_hp_above } end
      if a.self_hp_below > 0 then c[#c + 1] = { who = "me", what = "hp", op = "<", value = a.self_hp_below } end
      S.abilities[#S.abilities + 1] = row
      have[kind .. ":" .. a.name:lower()] = true
      added = added + 1
    end
  end
  S = settings_mod.repair(S)
  changed()
  return added
end

-- A starting row for a spell (settings.row_for_spell): what the spell is decides its target, phase and conditions.
local function spell_row(sp, name)
  return settings_mod.row_for_spell({
    name = name,
    beneficial = sp.Beneficial() == true,
    target_type = sp.TargetType() or "",
    duration = tonumber(sp.Duration.TotalSeconds()) or 0,
    ae_range = tonumber(sp.AERange()) or 0,
  })
end

-- Rows for the memorized spells (the spell bar), added to the Spells page in gem order (not twice).
local function import_spellbar()
  load_settings()
  local have = {}
  for _, r in ipairs(S.spells) do have[r.name:lower()] = true end
  local added = 0
  local gems = tonumber(mq.TLO.Me.NumGems()) or 0
  for i = 1, gems do
    local g = mq.TLO.Me.Gem(i)
    local name = g.Name()
    if name and name ~= "" and not have[name:lower()] then
      local row = spell_row(g, name)
      if row then
        S.spells[#S.spells + 1] = row
        have[name:lower()] = true
        added = added + 1
      end
    end
  end
  S = settings_mod.repair(S)
  changed()
  return added
end

-- The spells to pick from: the memorized ones first, then the spell book's, by name.
local function spell_names(refresh)
  if spell_cache and not refresh then return spell_cache end
  local out, seen = {}, {}
  local gems = tonumber(mq.TLO.Me.NumGems()) or 0
  for i = 1, gems do
    local n = mq.TLO.Me.Gem(i).Name()
    if n and not seen[n] then out[#out + 1] = { name = n, gem = i } seen[n] = true end
  end
  local book = {}
  for i = 1, 720 do
    local n = mq.TLO.Me.Book(i).Name()
    if n and not seen[n] then book[#book + 1] = n seen[n] = true end
  end
  table.sort(book)
  for _, n in ipairs(book) do out[#out + 1] = { name = n, gem = 0 } end
  spell_cache = out
  return out
end

-- Hunter's next look starts afresh after the targeting changed: a walk to a mob not yet pulled is dropped, so a mob
-- that is now first in line (a whitelisted one) is chosen.
local function look_again()
  if E.hunt and not E.hunt.pulled then
    E.hunt = nil
    if E.nav == "mob" then act.cmd('/nav stop') E.nav = nil end
  end
  E.consider, E.last_look = nil, -1e9
end

-- ---------------------------------------------------------------- copying from another character

-- A file, and not so big that reading it would stall the game (a settings file is a few kilobytes).
local function is_file(path)
  local ok, mode = pcall(lfs.attributes, path, "mode")
  if not ok or mode ~= "file" then return false end
  local sized, size = pcall(lfs.attributes, path, "size")
  return sized and type(size) == "number" and size <= MAX_SETTINGS_BYTES
end

-- The names in the settings folder, or nil and why not (lfs.dir raises when it cannot open the folder).
local function settings_files()
  if not has_lfs or type(lfs) ~= "table" then return nil, "This client cannot list the settings folder." end
  local files = {}
  local ok = pcall(function()
    for entry in lfs.dir(SETTINGS_DIR) do
      if #files >= MAX_DIR_ENTRIES then break end
      if entry ~= "." and entry ~= ".." then files[#files + 1] = entry end
    end
  end)
  if ok then return files end
  local known, mode = pcall(lfs.attributes, SETTINGS_DIR, "mode")
  if known and mode == "directory" then return nil, "The settings folder cannot be read." end
  return nil, "No character has saved settings yet."
end

-- The other characters with settings, on any server (lib/character_copy.lua: { file, name, server, label }), and why there
-- are none when there are none.
local function other_characters()
  local server, me = mq.TLO.EverQuest.Server() or "", mq.TLO.Me.Name() or ""
  if server == "" or me == "" then return {}, "Enter the game first." end
  local files, why = settings_files()
  if not files then return {}, why end
  local mine = profile_path(server, me):sub(#SETTINGS_DIR + 2)
  local out = {}
  for _, c in ipairs(character_copy.characters(files, mine)) do
    if is_file(SETTINGS_DIR .. "/" .. c.file) then out[#out + 1] = c end
  end
  if #out == 0 then return out, "No other character has saved settings yet." end
  return out, ""
end

-- Another character's settings (their file in the settings folder, from the list), repaired, or nil. Their file is
-- only read; the client's loadfile keeps it to the script's config folder and runs it as data, in an empty
-- environment.
local function read_profile(file)
  local path = SETTINGS_DIR .. "/" .. file
  local ok, chunk = pcall(loadfile, path)
  if not ok or type(chunk) ~= "function" then return nil end
  local ran, t = pcall(chunk)
  if not ran or type(t) ~= "table" then return nil end
  -- Older files are flat. A profile store must have a usable active profile before
  -- anything is copied, otherwise repair would silently replace settings with defaults.
  if t.profiles ~= nil or t.profile_format ~= nil then
    if t.profile_format ~= profiles.FORMAT or type(t.profiles) ~= "table"
        or type(t.profiles[t.active]) ~= "table" then return nil end
    t = t.profiles[t.active]
  end
  return settings_mod.repair(t)
end

-- Copies the chosen parts (lib/character_copy.lua's PARTS keys) of another character's settings (`file`, as listed) into this
-- character's, saved as any change is. Returns whether it copied, and what to tell the player.
local function copy_from(file, chosen)
  load_settings()
  if not loaded_for then return false, "Enter the game first." end
  local who = character_copy.entry(other_characters(), file)
  if not who then return false, "That character has no saved settings." end
  local name = who.label
  local theirs = read_profile(who.file)
  if not theirs then return false, name .. "'s settings could not be read." end
  local copied = character_copy.copy(S, theirs, chosen)
  if #copied == 0 then return false, "Nothing chosen to copy." end
  S = settings_mod.repair(S)
  changed()
  look_again()
  local text = table.concat(copied, ", ") .. " from " .. name .. "'s settings"
  engine.note(E, "Copied " .. text)
  say("copied " .. text .. ".")
  return true, "Copied " .. text .. "."
end

-- ---------------------------------------------------------------- memorizing the Spells rows

local function gem_holds(gem) return mq.TLO.Me.Gem(gem).Name() end
-- Whether a spell can go into a gem: "ok", "book" (not in the spell book) or "level" (scribed, but above the player's
-- level: the client's /memspell then does nothing).
-- (The book's own record of the spell: no level for this class reads as nil, and the client refuses it too.)
local function usable(name)
  local at = tonumber(mq.TLO.Me.Book(name)())
  if not at then return "book" end
  local need, mine = tonumber(mq.TLO.Me.Book(at).Level()), tonumber(mq.TLO.Me.Level()) or 0
  if not need or need > mine then return "level" end
  return "ok"
end

-- The plan, made again when the settings change and every MEM_PLAN_MS. /memspell came with Hailstone 0.7.4-beta,
-- as did Me.CastTimeLeft: a number there, nothing before.
local function memorize_plan(now)
  if mem.plan and mem.rev == rev and now - mem.at < MEM_PLAN_MS then return end
  if mem.rev ~= rev then memorize.reset(MEM) end
  mem.supported = type(mq.TLO.Me.CastTimeLeft()) == "number"
  mem.gems = tonumber(mq.TLO.Me.NumGems()) or 0
  -- No gems known (yet): no plan, so no warning that every spell is past the last gem.
  mem.plan = mem.gems > 0 and memorize.plan(S.spells, mem.gems, usable)
    or { want = {}, extra = {}, missing = {}, too_high = {} }
  mem.rev, mem.at = rev, now
end

-- What memorizing sends: /memspell, and the spell book kept open for a pass (see memorize.lua). Clients that do not
-- say whether the book is open leave it to /memspell.
local mem_io = {
  cmd = function(line) mq.cmd(line) end,
  book_open = function()
    local p = hs.player()
    if not p or p.spell_book_open == nil or type(hs.close_spell_book) ~= "function" then return nil end
    return p.spell_book_open == true
  end,
  open_book = function() mq.cmd("/book 1") end,
  close_book = function() hs.close_spell_book() end,
}

-- Nothing in the way of memorizing: no mob on the player, no cast, no walk, not in combat. If something is, what.
local function memorize_free()
  local me = mq.TLO.Me
  if world_mod.hater_count() > 0 or (E.running and E.fight_id ~= 0) then return false, "a mob is on you" end
  if me.Casting() ~= nil then return false, "casting" end
  if me.Moving() == true then return false, "moving" end
  if me.CombatState() == "COMBAT" then return false, "in combat" end
  return true
end

-- One memorizing step while Auto Combat runs with the setting on, or after Memorize now. Returns whether it is
-- memorizing (the tick then waits: a cast or a /stand would break it off).
local function memorize_tick(now)
  if not loaded_for or mq.TLO.EverQuest.GameState() ~= "INGAME" or mem.broken == rev then
    memorize.drop(MEM, mem_io) -- zoning closes the book: a gem it waited for starts again afterwards
    mem.status = nil
    return false
  end
  memorize_plan(now)
  if not mem.supported or mem.broken == rev or not (MEM.asked or (E.running and S.general.memorize_spells)) then
    memorize.drop(MEM, mem_io)
    mem.status = nil
    return false
  end
  local status, line, waits = memorize.step(MEM, mem.plan, mem.gems, gem_holds, memorize_free, now, mem_io)
  if line then
    engine.note(E, line, act)
    -- In chat only what the player needs to see: a stall or Memorize now with nothing to do (each gem: the Log).
    if not line:find("^Memorized ") then say(line .. ".") end
  end
  mem.status = status or waits
  return status ~= nil
end

-- ---------------------------------------------------------------- the window's functions

-- The ids of a table keyed by them, as a list: a table keyed by ids would not cross to the window.
local function id_list(t)
  local out = {}
  for id in pairs(t) do out[#out + 1] = id end
  return out
end

hs.ui_function("state", function()
  return {
    open = open,
    settings_open = settings_open,
    running = E.running,
    burn = E.burn,
    xtargets = xt_list,
    force_id = E.force_id,
    ignored = id_list(E.ignore),
    unreachable = id_list(E.reach.unreachable),
    fight_id = E.running and E.fight_id or 0,
    mode = S.mode,
    style = S.style,
    status = E.running and E.status or "Paused",
    last = E.last,
    log = E.log,
    rev = rev,
    allowed = allowed(),
    rows = row_status,
    memorize = mem.plan and {
      supported = mem.supported,
      gems = mem.gems,
      extra = mem.plan.extra,
      missing = mem.plan.missing,
      too_high = mem.plan.too_high,
      status = mem.status,
    } or nil,
    character = loaded_for ~= nil,
    zone = whitelist.zone(mq.TLO.Zone.ShortName()) or "",
    target_name = (function()
      local t = mq.TLO.Target
      if (tonumber(t.ID()) or 0) <= 0 or t.Type() ~= "NPC" then return nil end
      return t.CleanName() or t.Name()
    end)(),
  }
end)
-- Whether the Auto Combat window and its settings are shown: all a closed window asks for. Kept a tenth of a second
-- (opts.keep), so a window opened by a command comes up within that.
hs.ui_function("windows", function() return { open = open, settings_open = settings_open } end, { keep = 0.1 })
-- What the compact window shows, and no more: read while only it is open (the settings' page is read from state).
-- Kept a tenth of a second too; its status light and burn animate by a clock that asks for each step itself.
hs.ui_function("view", function()
  return {
    open = open,
    settings_open = settings_open,
    running = E.running,
    burn = E.burn,
    status = E.running and E.status or "Paused",
    last = E.last,
    allowed = allowed(),
    rev = rev,
  }
end, { keep = 0.1 })
-- What the extended target window marks: the mobs, the forced and ignored ones, the out of reach ones. Kept a quarter
-- second (opts.keep); a click on the window draws it live.
hs.ui_function("marks", function()
  return {
    xtargets = xt_list,
    force_id = E.force_id,
    ignored = id_list(E.ignore),
    unreachable = id_list(E.reach.unreachable),
    running = E.running,
  }
end, { keep = 0.25 })
hs.ui_function("settings", function() load_settings() return S end)
-- The profiles: { active, order = { names } }; and what the window does with them (profile_action).
hs.ui_function("profiles", function()
  load_settings()
  return { active = store.active, order = store.order, max = profiles.MAX, name_max = profiles.NAME_MAX }
end)
-- (One value crosses to the window: true, or why not.)
hs.ui_function("profile", function(what, a, b, c)
  local ok, why = profile_action(what, a, b, c)
  return ok == true or tostring(why or "That did not work.")
end)
hs.ui_function("catalog", function() return catalog end)
-- The bounds the settings clamp to, so the window's inputs clamp the same way without the module.
hs.ui_function("bounds", function()
  return {
    reposition_after = { settings_mod.REPOSITION_AFTER_MIN, settings_mod.REPOSITION_AFTER_MAX },
    reposition_close = { settings_mod.REPOSITION_CLOSE_MIN, settings_mod.REPOSITION_CLOSE_MAX },
  }
end)
hs.ui_function("spells", function(refresh) return spell_names(refresh) end)
hs.ui_function("row_for_spell", function(name)
  if type(name) ~= "string" or name == "" then return nil end
  return spell_row(mq.TLO.Spell(name), name)
end)
-- The items carried with a click effect (world.clickies), for the Items page; a list of tables, each with the
-- click spell's id and name, cast time, recast and how long it still has to go.
hs.ui_function("clickies", function() return world_mod.clickies() end)
-- Whether a row's spell, click spell or ability cast spell is a slow (Spell.SlowPct > 0), for the window's badge.
hs.ui_function("slow", function(kind, name)
  if type(name) ~= "string" or name == "" then return false end
  if kind == "item" then
    for _, it in ipairs(world_mod.clickies()) do
      if it.name:lower() == name:lower() then return it.slow == true end
    end
    return false
  end
  local sp
  if kind == "aa" then
    local aa = mq.TLO.AltAbility and mq.TLO.AltAbility(name)
    if aa and aa() then sp = aa.Spell end
  else
    local s = mq.TLO.Spell(name)
    if s and s() then sp = s end
  end
  if not sp or not sp() then return false end
  return world_mod.spell_slows ~= nil and world_mod.spell_slows(sp) == true
end)
-- A starting Items row for a carried item, from its click spell (as Import spell bar's rows).
hs.ui_function("row_for_item", function(name)
  if type(name) ~= "string" or name == "" then return nil end
  for _, it in ipairs(world_mod.clickies()) do
    if it.name:lower() == name:lower() then
      return settings_mod.row_for_spell({ kind = "item", name = it.name, spell = it.spell, beneficial = it.beneficial,
        target_type = it.target_type, duration = it.duration, ae_range = it.ae_range })
    end
  end
  return settings_mod.row({ kind = "item", name = name })
end)
hs.ui_function("set", function(path, value)
  local ok
  S, ok = settings_mod.set(S, path, value)
  if ok then
    changed()
    if path == "mode" and E.running and allowed()[S.mode] == false then pause("this server does not allow " .. S.mode .. " mode") end
  end
  return ok
end)
hs.ui_function("set_rows", function(list, rows)
  if list ~= "spells" and list ~= "abilities" and list ~= "items" then return false end
  S[list] = rows or {}
  S = settings_mod.repair(S)
  changed()
  return true
end)
-- The whitelist is kept per zone and per character. Only NPC targets can
-- be added using the button; manual entries are validated by lib/whitelist.
hs.ui_function("whitelist", function(action, name)
  load_settings()
  if mq.TLO.EverQuest.GameState() ~= "INGAME" then return false end
  local zone = whitelist.zone(mq.TLO.Zone.ShortName())
  if not zone then return false end
  if action == "add_target" then
    local t = mq.TLO.Target
    if (tonumber(t.ID()) or 0) <= 0 or t.Type() ~= "NPC" then return false end
    name = t.CleanName() or t.Name()
    action = "add"
  end
  local modified = false
  if action == "add" then modified = whitelist.add(S.targeting.whitelist, zone, name)
  elseif action == "remove" then modified = whitelist.remove(S.targeting.whitelist, zone, name)
  end
  if modified then
    -- A new priority target should be considered on the next Hunter look.
    look_again()
    S = settings_mod.repair(S)
    changed()
  end
  return modified
end)
-- Copying from another character (the General page): the other characters with settings (any server), why there
-- are none, and the parts that can be copied; then the copy, as { ok, message } (a window function hands back one
-- value).
hs.ui_function("characters", function()
  local names, reason = other_characters()
  return { names = names, reason = reason, parts = character_copy.PARTS }
end)
hs.ui_function("copy_from", function(file, chosen)
  local ok, message = copy_from(file, chosen)
  return { ok = ok, message = message }
end)
hs.ui_function("set_ignore", function(list)
  S.targeting.ignore = list or {}
  S = settings_mod.repair(S)
  changed()
  return true
end)
hs.ui_function("command", function(what, arg)
  if what == "start" then start()
  elseif what == "pause" then pause()
  elseif what == "toggle" then if E.running then pause() else start() end
  elseif what == "close" then open = false
  elseif what == "settings" then settings_open = not settings_open
  elseif what == "close_settings" then settings_open = false
  elseif what == "burn" then burn()
  elseif what == "force" or what == "ignore" then
    local id = tonumber(arg) or 0
    local name
    for _, x in ipairs(xt_list) do if x.id == id then name = x.name end end
    if id ~= 0 then mark(what, id, name) end
  elseif what == "target" then
    if (tonumber(arg) or 0) ~= 0 then mq.cmd('/target id ' .. math.floor(tonumber(arg))) end
  elseif what == "camp" then set_camp()
  elseif what == "clear_camp" then S.hunter.camp = nil changed()
  elseif what == "import_autoskill" then return import_autoskill()
  elseif what == "import_spellbar" then return import_spellbar()
  elseif what == "memorize_now" then
    MEM.asked = true
    memorize.reset(MEM)
  end
  return true
end)
hs.menu("Auto Combat", "/autocombat show")

-- ---------------------------------------------------------------- the command

mq.bind('/autocombat', function(a, b, ...)
  local rest = table.concat({ b or "", ... }, " ") -- a profile's name may have spaces
  a = (a or ""):lower()
  if a == "" or a == "show" then open = not open
  elseif a == "settings" or a == "setup" then settings_open = not settings_open
  elseif a == "force" or a == "ignore" then mark(a)
  elseif a == "on" or a == "start" then start()
  elseif a == "off" or a == "pause" or a == "stop" then pause()
  elseif a == "toggle" then if E.running then pause() else start() end
  elseif a == "burn" then
    local v = (b or ""):lower()
    if v == "on" then burn(true) elseif v == "off" then burn(false) else burn() end
  elseif a == "camp" then set_camp()
  elseif a == "mode" or a == "style" then
    local list = a == "mode" and settings_mod.MODES or settings_mod.STYLES
    local v = (b or ""):lower()
    local ok
    for _, m in ipairs(list) do ok = ok or m == v end
    if not ok then return say("usage: /autocombat " .. a .. " " .. table.concat(list, "|")) end
    load_settings()
    S = settings_mod.set(S, a, v)
    changed()
    if E.running and allowed()[S.mode] == false then pause("this server does not allow " .. S.mode .. " mode") end
    say(a .. " " .. v .. ".")
  elseif a == "profile" then
    load_settings()
    b = rest:gsub("^%s+", ""):gsub("%s+$", "")
    if b == "" then
      return say("profile " .. store.active .. " (of " .. table.concat(store.order, ", ")
        .. "); /autocombat profile <name> switches.")
    end
    local want
    -- The command's words come one space apart: names are compared the same way.
    local function squash(n) return (n:lower():gsub("%s+", " ")) end
    for _, n in ipairs(store.order) do if squash(n) == squash(b) then want = n end end
    if not want then return say("there is no profile " .. b .. ".") end
    local ok, why = profile_action("select", want)
    say(ok and ("profile " .. store.active .. ".") or (why or "that did not work."))
  elseif a == "status" then
    say((E.running and E.status or "paused") .. " (" .. S.mode .. (S.mode == "manual" and (", " .. S.style) or "")
      .. (E.burn and ", burning" or "") .. ")")
  else
    say("/autocombat [show | settings | on | off | toggle | burn [on|off] | force | ignore"
      .. " | mode manual|hunter|assist | style full|partial | camp | profile [name] | status]")
  end
end)

-- Intercept our own OP_Consider replies and Triune's separate immunity
-- notices before the client converts them into chat. The latter may arrive
-- through several incoming chat opcodes, not just OP_SpecialMesg.
local consider_hook = pcall(hs.on_packet, 'zone', 'in', mobcon.OPCODE, function(opcode, data)
  return mobcon.record_packet(con_cache, opcode, data, mq.gettime())
end)
local notice_hook = pcall(hs.on_packet, 'zone', 'in', 0, function(opcode, data)
  if not con_cache.notice then return false end -- quick path for ordinary traffic
  return mobcon.record_notice(con_cache, opcode, data, mq.gettime())
end)
-- Do not initiate automatic considerations if we cannot suppress BOTH replies
-- and their associated notices; this avoids noisy, partly configured installs.
can_read_consider = consider_hook and notice_hook

-- One OP_SimpleMessage hook for both: the slow-immunity message (string id 242) feeds the engine, and while
-- repositioning is on the client's "too far away" message feeds the reach evidence. Never drops the packet.
local message_hook = pcall(hs.on_packet, 'zone', 'in', reach_evidence.MESSAGE_OPCODE, function(opcode, data)
  local now = mq.gettime()
  engine.read_slow_packet(E, opcode, data, now)
  if S.general.reposition then
    return reach_evidence.record_message(REACH, data, reach_target, now)
  end
  return false
end)

-- Reach evidence (lib/reach_evidence.lua): my swings (OP_Damage) and the client's "too far" (OP_SimpleMessage).
-- hs.on_packet has no way to take a handler off again, so the damage handler is registered once, lazily, on the
-- first tick repositioning is on (a player who never turns it on pays nothing), and stays: while the option is
-- off, or Auto Combat is paused (no snapshot, so no IDs), it returns at once. Never returns true, which would
-- drop the packet.
local function watch_reach()
  if reach_tried or not S.general.reposition then return end
  reach_tried = true
  local ok_damage = pcall(hs.on_packet, 'zone', 'in', reach_evidence.DAMAGE_OPCODE, function(_, data)
    if not S.general.reposition then return false end
    return reach_evidence.record_damage(REACH, data, reach_me, mq.gettime())
  end)
  REACH.known = ok_damage and message_hook
  if not REACH.known then
    say("cannot read combat packets here: a mob behind a door or with a large hitbox is not noticed when repositioning.")
  end
end

-- ---------------------------------------------------------------- the loop

local last_status = -1e9
while true do
  load_settings()
  local want_hold = E.running and S.general.hold_autoskill
  if want_hold ~= held then
    hs.hold_autoskill(want_hold)
    held = want_hold
  end
  local list, hater_ids = xtargets()
  xt_list = list
  engine.update_marks(E, hater_ids, world_mod.alive, act)
  -- Leaving the world (character select, a relog) drops the evidence even while paused: the client hands spawn
  -- numbers out again in the same zone.
  if S.general.reposition and mq.TLO.EverQuest.GameState() ~= "INGAME" then reach_evidence.forget(REACH, {}) end
  watch_reach()
  local w = E.running and world_mod.read(S, allowed(), function(id, zone, now, name)
    mobcon.set_zone(con_cache, zone)
    return mobcon.lookup(con_cache, id, now, name)
  end, function(id, zone, now, name)
    mobcon.set_zone(con_cache, zone)
    return mobcon.slow_immune(con_cache, id, now, name)
  end) or nil
  if w and w.in_game then mobcon.set_zone(con_cache, w.zone) end
  reach_me = w and w.in_game and tonumber(w.me.id) or 0
  reach_target = w and w.in_game and w.target_id or 0
  if w and w.in_game and (w.zone ~= reach_zone or w.now - reach_forgot_at >= REACH_FORGET_MS) then
    reach_evidence.forget(REACH, w.zone == reach_zone and reach_evidence.live_ids(w) or {})
    reach_forgot_at, reach_zone = w.now, w.zone
  end
  if E.burn and engine.burn_tick(E, w and #w.haters or world_mod.hater_count(), act) then
    say("burn over: the extended target list is clear.")
  end
  local reason = w and engine.pause_reason(w, S)
  if reason then pause(reason) end
  local mem_ok, memorizing = pcall(memorize_tick, mq.gettime())
  if not mem_ok then
    -- Once, and not again until the settings change.
    MEM.asked, MEM.active, mem.status, mem.broken = false, nil, nil, rev
    say("memorizing stopped by an error: " .. tostring(memorizing))
    memorizing = false
  end
  if memorizing then
    E.status = mem.status -- the tick waits: a cast or a /stand would break it off
  elseif w then
    w.burn = E.burn
    w.reach = S.general.reposition and REACH or nil
    w.me.burning = E.burn
    local ok, err = pcall(engine.tick, E, w, S, act)
    if not ok then
      pause("stopped by an error: " .. tostring(err))
    elseif settings_open and w.in_game and mq.gettime() - last_status > 500 then
      -- Why each row would not fire now, for the window.
      last_status = mq.gettime()
      for _, list in ipairs(settings_mod.LISTS) do
        local out = {}
        for i, r in ipairs(S[list]) do out[i] = rules.blocker(list, i, r, w, E.memory) end
        row_status[list] = out
      end
    end
  end
  save_if_due()
  mq.delay(TICK_MS)
end
