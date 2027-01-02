-- A small fake WoW: several clients that share one clock, one raid and one guild channel.
-- Each client runs the real Core.lua and UI.lua in its own environment. Plain Lua 5.1, no dependencies.
local World = {}
World.__index = World

local DIR = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
local ROOT = os.getenv("GUILDCHECK_DIR") or (DIR .. "/../GuildCheck")

local LATENCY = 0.1          -- seconds for a chat or addon message to arrive (plus up to world.jitter)
local GARGUL_DEBOUNCE, GARGUL_CEILING = 1.5, 4  -- Gargul batches awards before telling the raid (AwardedLoot.lua)

---------------------------------------------------------------------------
-- Widgets: remember what matters (text, shown, scripts, slider value), swallow the rest
---------------------------------------------------------------------------
local Widget = {}
local function NewWidget(kind, parent)
  return setmetatable({ kind = kind, parent = parent, shown = true, scripts = {}, value = 0, lo = 0, hi = 0, children = {} }, Widget)
end
local methods = {}
function methods:CreateTexture() local w = NewWidget("Texture", self); table.insert(self.children, w); return w end
function methods:CreateFontString() local w = NewWidget("FontString", self); table.insert(self.children, w); return w end
function methods:SetScript(name, fn) self.scripts[name] = fn end
function methods:GetScript(name) return self.scripts[name] end
function methods:Run(name, ...) if self.scripts[name] then return self.scripts[name](self, ...) end end
function methods:IsShown() return self.shown end
function methods:Show() local was = self.shown; self.shown = true; if not was then self:Run("OnShow") end end
function methods:Hide() self.shown = false end
function methods:SetShown(b) if b then self:Show() else self:Hide() end end
function methods:SetText(t) self.text = t ~= nil and tostring(t) or nil end
function methods:GetText() return self.text end
function methods:SetWidth(w) assert(type(w) == "number", "SetWidth needs a number"); self.width = w end
function methods:SetHeight(h) assert(type(h) == "number", "SetHeight needs a number"); self.height = h end
function methods:SetSize(w, h) self:SetWidth(w); self:SetHeight(h) end
function methods:GetHeight() return self.height or 0 end
function methods:GetWidth() return self.width or 0 end
function methods:GetEffectiveScale() return 1 end
function methods:SetMinMaxValues(a, b) self.lo, self.hi = a, b end
function methods:GetMinMaxValues() return self.lo, self.hi end
function methods:GetValue() return self.value end
function methods:SetValue(v) self.value = v; self:Run("OnValueChanged", v) end
function methods:RegisterEvent(e) self.events = self.events or {}; self.events[e] = true end
Widget.__index = function(_, k)
  if methods[k] then return methods[k] end
  if type(k) == "string" and k:match("^%u") then return function() end end -- any other API method: does nothing
end

---------------------------------------------------------------------------
-- World
---------------------------------------------------------------------------
function World.New(opts)
  opts = opts or {}
  math.randomseed(opts.seed or 1)
  for _ = 1, 5 do math.random() end
  local w = setmetatable({}, World)
  w.now = 0
  w.epoch = opts.epoch or 1798750000
  w.timers, w.seq = {}, 0
  w.clients = {}
  w.raid = opts.raid or {}        -- full names
  w.guild = opts.guild or {}      -- names as the roster writes them
  w.classes = opts.classes or {}
  w.iface = opts.iface or 16001
  w.sent = 0
  return w
end

function World:ServerTime() return math.floor(self.epoch + self.now) end

function World:Lag() return LATENCY + (self.jitter and math.random() * self.jitter or 0) end

function World:After(delay, fn)
  self.seq = self.seq + 1
  local t = { at = self.now + delay, seq = self.seq, fn = fn }
  table.insert(self.timers, t)
  return t
end

function World:Advance(seconds)
  local stop = self.now + seconds
  while true do
    local best, bi
    for i, t in ipairs(self.timers) do
      if t.at <= stop and (not best or t.at < best.at or (t.at == best.at and t.seq < best.seq)) then best, bi = t, i end
    end
    if not best then break end
    table.remove(self.timers, bi)
    self.now = math.max(self.now, best.at)
    if not best.cancelled then best.fn() end
  end
  self.now = stop
end

local function Has(list, name)
  for _, n in ipairs(list) do if n == name then return true end end
  return false
end

-- opts: gargul = true (runs Gargul), guildcheck = false (doesn't run our addon), saved = SavedVariables from an earlier session
function World:Login(name, opts)
  opts = opts or {}
  local world = self
  local c = { name = name, world = world, online = true, printed = {}, said = {}, guildcheck = opts.guildcheck ~= false, dir = opts.dir }
  local first, last = name:match("^(%S+)%s+(.+)$")
  first = first or name

  local env = {}
  env._G = env
  setmetatable(env, { __index = _G })
  c.env = env

  env.print = function(...)
    local t = {}
    for i = 1, select("#", ...) do t[i] = tostring((select(i, ...))) end
    table.insert(c.printed, table.concat(t, " "))
  end
  env.wipe = function(t) for k in pairs(t) do t[k] = nil end return t end
  env.tinsert, env.tremove = table.insert, table.remove
  env.date, env.time = os.date, os.time
  env.GetTime = function() return 1000 + world.now end
  env.GetServerTime = function() return world:ServerTime() end
  env.GetBuildInfo = function() return "1.60.1", "1", "", world.iface end
  env.GetRealmName = function() return "ClassicBetaPvP2" end
  env.GetNormalizedRealmName = env.GetRealmName
  env.WOW_PROJECT_ID = world.iface == 16001 and 18 or 2
  env.RANDOM_ROLL_RESULT = "%s rolls %d (%d-%d)"
  env.LOOT_ITEM = "%s receives loot: %s."
  env.LOOT_ITEM_SELF = "You receive loot: %s."
  env.YES, env.NO = "Yes", "No"
  env.STANDARD_TEXT_FONT = "font"
  env.LE_PARTY_CATEGORY_INSTANCE = 2
  env.RAID_CLASS_COLORS = { MAGE = { r = 0.2, g = 0.7, b = 0.9 }, WARRIOR = { r = 0.7, g = 0.6, b = 0.4 } }
  env.StaticPopupDialogs, env.SlashCmdList, env.UISpecialFrames = {}, {}, {}
  env.StaticPopup_Show = function(which) c.popup = which end
  env.UIParent = NewWidget("Frame")
  env.GameTooltip = NewWidget("GameTooltip")
  env.IsModifiedClick = function() return false end
  env.CreateFrame = function(kind, _, parent)
    local f = NewWidget(kind, parent)
    c.frames = c.frames or {}
    table.insert(c.frames, f)
    return f
  end
  env.C_Timer = {
    After = function(d, fn) world:After(d, function() if c.online then fn() end end) end,
    NewTimer = function(d, fn)
      local t = world:After(d, function() if c.online then fn() end end)
      return { Cancel = function() t.cancelled = true end }
    end,
  }
  env.C_Item = {
    GetItemInfo = function(id)
      return "Item" .. id, "|cffa335ee|Hitem:" .. id .. "::::::::60:::::|h[Item" .. id .. "]|h|r", 4, 60, 60, "", "", 1, "", 134400
    end,
    GetItemIconByID = function() return 134400 end,
    RequestLoadItemDataByID = function() end,
  }

  local function InGroup() return Has(world.raid, name) and #world.raid > 1 end
  env.IsInRaid = InGroup
  env.IsInGroup = function(category) return category == nil and InGroup() end
  env.GetNumGroupMembers = function() return InGroup() and #world.raid or 0 end
  env.UnitName = function(unit)
    local full
    if unit == "player" then full = name else full = world.raid[tonumber(unit:match("^raid(%d+)$"))] end
    if not full then return nil end
    local f, l = full:match("^(%S+)%s+(.+)$")
    return f or full, l
  end
  env.UnitClass = function() return "Mage", "MAGE" end
  env.UnitExists = function() return false end
  env.IsInGuild = function() return true end
  env.GetNumGuildMembers = function() return #world.guild end
  env.GetGuildRosterInfo = function(i)
    return world.guild[i], "Member", 3, 60, "Mage", "", "", "", true, 0, "MAGE"
  end
  env.C_GuildInfo = { GuildRoster = function() world:After(0.5, function() c:Fire("GUILD_ROSTER_UPDATE") end) end }
  env.C_ChatInfo = {
    RegisterAddonMessagePrefix = function() return true end,
    InChatMessagingLockdown = function() return world:Locked() end,
    SendAddonMessage = function(prefix, msg, channel)
      assert(#msg <= 255, "addon message too long: " .. #msg)
      world.sent = world.sent + 1
      if world.onSend then world.onSend(c, msg) end
      for _, other in ipairs(world.clients) do
        world:After(world:Lag(), function()
          if other.online then other:Fire("CHAT_MSG_ADDON", prefix, msg, channel, world.senderName and world.senderName(name) or name) end
        end)
      end
      return 0
    end,
    SendChatMessage = function(msg, channel) table.insert(c.said, channel .. ": " .. msg) end,
  }

  if opts.gargul then
    local listeners = {}
    env.Gargul = {
      RollOff = { listeningForRolls = false, CurrentRollOff = {} },
      DB = { AwardHistory = opts.history or {} },
      Events = { register = function(_, id, event, fn)
        listeners[event] = listeners[event] or {}
        listeners[event][id] = fn
        return true
      end },
    }
    function c:GargulFire(event, award)
      for _, fn in pairs(listeners[event] or {}) do
        local ok, err = pcall(fn, event, award) -- Gargul swallows errors; we want to see them
        if not ok then error("error in " .. event .. ": " .. tostring(err), 0) end
      end
    end
    c.gargul = env.Gargul
  end

  function c:Fire(event, ...)
    for _, f in ipairs(self.frames or {}) do
      if f.events and f.events[event] then f.scripts.OnEvent(f, event, ...) end
    end
  end

  if c.guildcheck then
    env.GuildCheckDB = opts.saved
    local ns = {}
    for _, file in ipairs({ "Core.lua", "UI.lua" }) do
      local chunk = assert(loadfile((opts.dir or ROOT) .. "/" .. file))
      setfenv(chunk, env)
      chunk("GuildCheck", ns)
    end
    c.CC = ns.CC
    c:Fire("ADDON_LOADED", "GuildCheck")
    c:Fire("PLAYER_LOGIN")
  end
  table.insert(self.clients, c)
  return c
end

-- Log out and hand back what WoW would have written to disk.
function World:Logout(c)
  c.online = false
  for i, o in ipairs(self.clients) do if o == c then table.remove(self.clients, i) break end end
  return c.env.GuildCheckDB
end

function World:Reload(c)
  local history = c.gargul and c.gargul.DB.AwardHistory
  local saved = self:Logout(c)
  return self:Login(c.name, { gargul = c.gargul ~= nil, saved = saved, history = history, guildcheck = c.guildcheck, dir = c.dir })
end

-- During a boss fight addons can't send messages or read chat. Gargul and Guild Check both wait until it's over.
function World:Lockdown(seconds) self.lockedUntil = self.now + seconds end
function World:Locked() return self.now < (self.lockedUntil or 0) end

-- What everyone in the raid sees
function World:ToRaid(event, ...)
  if self:Locked() and event ~= "CHAT_MSG_SYSTEM" then return end
  local args, n = { ... }, select("#", ...)
  for _, c in ipairs(self.clients) do
    if Has(self.raid, c.name) then
      self:After(self:Lag(), function() if c.online then c:Fire(event, unpack(args, 1, n)) end end)
    end
  end
end

function World:Roll(name, value, lo, hi)
  lo, hi = lo or 1, hi or 100
  local shown = self.spell and self.spell(name) or name -- how the game writes the name this time
  self:ToRaid("CHAT_MSG_SYSTEM", ("%s rolls %d (%d-%d)"):format(shown, value, lo, hi))
  if self.rollOff then
    table.insert(self.rollOff.Rolls, { player = name, class = "mage", amount = value, min = lo, max = hi,
      time = self:ServerTime(), classification = hi == 99 and "OS" or "MS" })
  end
end

function World.Link(id) return "|cffa335ee|Hitem:" .. id .. "::::::::60:::::|h[Item" .. id .. "]|h|r" end

-- The loot master starts a roll-off. opts.announce = false: Gargul's chat announcements are turned off.
function World:StartRollOff(lm, id, seconds, opts)
  opts = opts or {}
  self.rollOff = { itemID = id, SupportedRolls = { { "MS", 1, 100 }, { "OS", 1, 99 } }, Rolls = {} }
  if opts.brackets then self.rollOff.SupportedRolls = opts.brackets end
  for _, c in ipairs(self.clients) do
    if c.gargul then
      c.gargul.RollOff.listeningForRolls = true
      c.gargul.RollOff.CurrentRollOff = self.rollOff
    end
  end
  if opts.announce ~= false then
    self:ToRaid("CHAT_MSG_RAID_WARNING", ("{rt3} Gargul : You have %d seconds to roll on %s"):format(seconds or 20, self.Link(id)), lm.name)
  end
end

function World:StopRollOff(lm, opts)
  if not (opts and opts.announce == false) then
    self:ToRaid("CHAT_MSG_RAID_WARNING", "{rt3} Gargul : Stop your rolls!", lm.name)
  end
  for _, c in ipairs(self.clients) do if c.gargul then c.gargul.RollOff.listeningForRolls = false end end
end

local checksums = 0
local function Copy(t) local o = {} for k, v in pairs(t) do o[k] = v end return o end

-- Gargul collects awards, edits and undos and sends them in one batch (AwardedLoot:queue*Mutation):
-- 1.5 s after the last change, at most 4 s after the first. An award that is undone before the batch
-- went out is never mentioned, and one that is edited goes out once, with the new winner.
local Flush
function Flush(world, lm)
  if world:Locked() then
    lm.flushTimer = world:After(world.lockedUntil - world.now + 0.5, function() if lm.online then Flush(world, lm) end end)
    return
  end
  local batch = lm.pending
  lm.pending, lm.pendingSince = nil, nil
  for _, c in ipairs(world.clients) do
    if c ~= lm and c.gargul then
      world:After(world:Lag(), function()
        if not c.online then return end
        for _, m in ipairs(batch or {}) do
          local history, known = c.gargul.DB.AwardHistory, c.gargul.DB.AwardHistory[m.checksum]
          if m.op == "delete" then
            if known then history[m.checksum] = nil; c:GargulFire("GL.ITEM_UNAWARDED", known) end
          else
            history[m.checksum] = m.award
            c:GargulFire((m.op == "edit" and known) and "GL.ITEM_AWARD_EDITED" or "GL.ITEM_AWARDED", m.award)
          end
        end
      end)
    end
  end
end

local function Queue(world, lm, op, award)
  lm.pending = lm.pending or {}
  lm.pendingSince = lm.pendingSince or world.now
  local index
  for i, m in ipairs(lm.pending) do if m.checksum == award.checksum then index = i end end
  if op == "edit" and index then
    lm.pending[index].award = Copy(award)
    return
  elseif op == "delete" and index then
    local was = table.remove(lm.pending, index)
    if was.op == "award" then return end
  end
  table.insert(lm.pending, { op = op, checksum = award.checksum, award = Copy(award) })
  if lm.flushTimer then lm.flushTimer.cancelled = true end
  local delay = math.min(GARGUL_DEBOUNCE, math.max(0, GARGUL_CEILING - (world.now - lm.pendingSince)))
  lm.flushTimer = world:After(delay, function() if lm.online then Flush(world, lm) end end)
end

-- Same order as Gargul: chat message, queue the broadcast, tell the loot master's own addons.
function World:Award(lm, id, winner, opts)
  opts = opts or {}
  checksums = checksums + 1
  local award = { checksum = ("%020d"):format(checksums), itemID = id, awardedTo = winner, timestamp = self:ServerTime(),
                  Rolls = opts.rolls ~= false and self.rollOff and self.rollOff.Rolls or {} }
  if opts.announce ~= false then
    self:ToRaid("CHAT_MSG_RAID_WARNING", ("{rt3} Gargul : %s was awarded to %s. Congrats!"):format(self.Link(id), winner), lm.name)
  end
  Queue(self, lm, "award", award)
  lm.gargul.DB.AwardHistory[award.checksum] = award
  lm:GargulFire("GL.ITEM_AWARDED", award)
  return award
end

function World:EditAward(lm, award, winner, opts)
  opts = opts or {}
  award = lm.gargul.DB.AwardHistory[award.checksum]
  award.awardedTo = winner
  if opts.announce ~= false then
    self:ToRaid("CHAT_MSG_RAID_WARNING", ("{rt3} Gargul : %s was awarded to %s. Congrats!"):format(self.Link(award.itemID), winner), lm.name)
  end
  Queue(self, lm, "edit", award)
  lm:GargulFire("GL.ITEM_AWARD_EDITED", award)
end

function World:UndoAward(lm, award)
  award = lm.gargul.DB.AwardHistory[award.checksum]
  lm.gargul.DB.AwardHistory[award.checksum] = nil
  lm:GargulFire("GL.ITEM_UNAWARDED", award)
  Queue(self, lm, "delete", award)
end

function World:Loot(name, id)
  for _, c in ipairs(self.clients) do
    if Has(self.raid, c.name) then
      local msg = c.name == name and ("You receive loot: " .. self.Link(id) .. ".") or (name .. " receives loot: " .. self.Link(id) .. ".")
      self:After(self:Lag(), function() if c.online then c:Fire("CHAT_MSG_LOOT", msg) end end)
    end
  end
end

---------------------------------------------------------------------------
-- Reading the leaderboard back
---------------------------------------------------------------------------
function World.Board(c, fun, period)
  c.CC.db.settings.period = period or "all"
  local out = {}
  for _, e in ipairs(c.CC.GetBoard("name", true, fun)) do out[#out + 1] = e end
  return out
end

-- "Ann Oak:3/1 Bo Elm:3/0" = name:rolls/wins
function World.Summary(c, fun)
  local t = {}
  for _, e in ipairs(World.Board(c, fun)) do t[#t + 1] = ("%s:%d/%d"):format(e.name, e.count, e.won) end
  return table.concat(t, " ")
end

return World
