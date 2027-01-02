-- Guild Check: records /roll results and shares them with guildmates who run the addon.
local ADDON, ns = ...

local CC = {}
ns.CC = CC
_G.GuildCheck = CC

local PREFIX        = "GuildCheck"
local MAX_ROLLS     = 20000  -- rolls kept in saved variables
local DUPE_WINDOW   = 5      -- same player + value + range within this many seconds = same roll
local NO_ROLL_WINDOW = 3600  -- a win without a roll: raiders can hear about it minutes apart, e.g. after a boss fight
local SEND_INTERVAL = 1.1    -- seconds between addon messages (stays under Blizzard's throttle)
local MAX_MSG       = 240    -- bytes per addon message
local SYNC_CAP      = 400    -- most rolls sent in one sync answer
local ROUND_WINDOW  = 10     -- seconds without a new roll that end a roll-off

CC.PREFIX = PREFIX

local defaults = {
  guildOnly    = true,      -- fun rolls only: skip people outside the guild (item rolls always record everyone)
  standardOnly = true,      -- count only 1-100 for rolls that aren't on an item
  roundAlerts  = true,      -- print the winner of each roll-off in your group
  minRolls     = 1,         -- hide players with fewer rolls than this from the leaderboard
  period       = "tonight",
  view         = "board",
  sortKey      = "avg",
  sortAsc      = false,
}

local db, myName
local dupeIndex = {}                                -- "name:v:lo:hi" -> list of roll records
-- Rolls the guild already knows about, so we don't broadcast them again.
local heard     = setmetatable({}, { __mode = "k" })  -- the roll itself
local heardItem = setmetatable({}, { __mode = "k" })  -- the roll including its item/bracket/winner info
local guildSet  = {}
local lastRosterRequest = 0

local function Print(...)
  print("|cff2ed1b2Guild Check|r:", ...)
end
CC.Print = Print

local function IsSecret(v)
  return issecretvalue ~= nil and issecretvalue(v) or false
end

---------------------------------------------------------------------------
-- Names
---------------------------------------------------------------------------
local function MyRealm()
  local r = GetNormalizedRealmName and GetNormalizedRealmName()
  if not r or r == "" then r = (GetRealmName() or ""):gsub("[%s%-]", "") end
  return r
end

-- WoW Forever (internal name "Camelot") has no realms: character names are unique
-- across the region and may include a surname, so the name itself is the key.
local IS_FOREVER = (WOW_PROJECT_CAMELOT ~= nil and WOW_PROJECT_ID == WOW_PROJECT_CAMELOT)
  or (WOW_PROJECT_ID == 18)
  or (function()
    local iface = GetBuildInfo and select(4, GetBuildInfo())
    return iface and iface >= 16000 and iface < 17000
  end)()
CC.IS_FOREVER = IS_FOREVER

-- One spelling for comparing names: "Ann-Oak" and "Ann Oak" are the same person on Forever.
local function NameKey(name)
  if not IS_FOREVER then return name:lower() end
  return (name:lower():gsub("%-", " "))
end

local function Trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- GetRealmName() still returns a server label on Forever, and some names arrive with it attached.
local function IsServerLabel(s)
  local label = (GetRealmName() or ""):gsub("[%s%-]", "")
  return label ~= "" and s:gsub("[%s%-]", ""):lower() == label:lower()
end

-- The one way we write a name on Forever: "Ann-Oak" and "Ann-Oak-Label" are both "Ann Oak".
local function StoredName(name)
  name = Trim(name)
  local before, after = name:match("^(.+)[%s%-]([^%s%-]+)$")
  if before and IsServerLabel(after) then name = before end
  if not name:find(" ", 1, true) then name = name:gsub("%-", " ", 1) end
  return name
end

function CC.FullName(name)
  if not name or name == "" then return nil end
  if IS_FOREVER then
    name = StoredName(name)
    if name == "" then return nil end
    return name
  end
  name = name:gsub("%s+", "")
  if not name:find("-", 1, true) then name = name .. "-" .. MyRealm() end
  return name
end

function CC.DisplayName(full)
  if IS_FOREVER then return full end
  if Ambiguate then return Ambiguate(full, "none") end
  return full
end

function CC.MyName() return myName end

-- The name with a trailing "-Realm"/"-Ruleset" removed (nil if there is none).
local function BaseName(name)
  return name and name:match("^(.-)%-[^%-%s]+$") or nil
end

local function IsMe(sender)
  if not sender or not myName then return false end
  return NameKey(sender) == NameKey(myName) or BaseName(sender) == myName or sender == BaseName(myName)
end

---------------------------------------------------------------------------
-- Roll message pattern, built from the client's own localized string
-- ("%s rolls %d (%d-%d)" on English clients)
---------------------------------------------------------------------------
local ROLL_PATTERN
do
  local s = RANDOM_ROLL_RESULT or "%s rolls %d (%d-%d)"
  s = s:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
  s = s:gsub("%%s", "(.+)")
  s = s:gsub("%%d", "(%%d+)")
  ROLL_PATTERN = "^" .. s .. "$"
end
CC.ROLL_PATTERN = ROLL_PATTERN

---------------------------------------------------------------------------
-- Storage
---------------------------------------------------------------------------
local function DupeKey(r) return NameKey(r.n) .. ":" .. r.v .. ":" .. r.lo .. ":" .. r.hi end

-- Optional fields on a roll: i = item ID, b = bracket label ("MS"), w = winner marker.
-- w only ever counts up: odd = won the item, even = award was undone. That way two
-- guildies' copies can be merged by simply keeping the highest number.
-- Three more stay on this computer and are never sent: c = Gargul's ID for the award that won it,
-- u = a win we only heard about from a guildie or guessed from a loot message (the award itself may
-- still reach us, and must then not be counted as a second win), and p = not sent to the guild yet.
local function Won(r) return (r.w or 0) % 2 == 1 end
CC.Won = Won

-- Someone got an item without a roll we know of: stored with the item ID as value and range,
-- which keeps it out of every average.
local function NoRoll(r) return r.i ~= nil and r.lo == r.i and r.hi == r.i end
CC.NoRoll = NoRoll

-- The record we already have of this roll or win. Further copies of an item that someone won without
-- rolling are told apart by their label (see AddWinWithoutRoll), not by their time.
local function FindDupe(r, strict)
  local list = dupeIndex[DupeKey(r)]
  if not list then return end
  local noRoll = NoRoll(r)
  local window = noRoll and not strict and NO_ROLL_WINDOW or DUPE_WINDOW
  for _, o in ipairs(list) do
    if math.abs(o.t - r.t) <= window and (not noRoll or o.b == r.b) then return o end
  end
end

local function Index(r)
  local k = DupeKey(r)
  local l = dupeIndex[k]
  if not l then l = {}; dupeIndex[k] = l end
  l[#l + 1] = r
end

-- Every roll by one person is stored under the same spelling, or they'd get two lines on the leaderboard.
local spelling = {}  -- name as it arrived, or name key -> the spelling we store
local function OneSpelling(name)
  if not IS_FOREVER then return name end
  if spelling[name] then return spelling[name] end
  local full = CC.FullName(name) or name
  local k = NameKey(full)
  spelling[k] = spelling[k] or full
  spelling[name] = spelling[k]
  return spelling[k]
end

local Merge
-- Also fixes names saved by older versions; two copies of a roll that turn out to be the same one are merged.
local function RebuildIndex()
  wipe(dupeIndex)
  local keep = {}
  for _, r in ipairs(db.rolls) do
    r.n = OneSpelling(r.n)
    local same = FindDupe(r, true) -- strict: older versions didn't label further copies
    if same then
      if Merge(same, r) then same.u, same.c = same.u or r.u, same.c or r.c end
    else
      keep[#keep + 1] = r
      Index(r)
    end
  end
  db.rolls = keep
end

-- Bracket labels come from the loot master's settings; keep them short and wire-safe.
local function CleanBracket(b)
  if type(b) ~= "string" then return nil end
  b = b:gsub("[,;|%c]", ""):sub(1, 10)
  return b ~= "" and b or nil
end

local function Valid(r)
  return type(r.n) == "string" and r.n ~= "" and not r.n:find("[,;\t]")
     and r.v and r.lo and r.hi and r.t
     and r.lo <= r.v and r.v <= r.hi and r.hi <= 1000000
     and r.t <= GetServerTime() + 300 -- a roll from the future would stay on top forever
end

local function Prune()
  if #db.rolls <= MAX_ROLLS * 1.1 then return end
  table.sort(db.rolls, function(a, b) return a.t < b.t end)
  local keep, first = {}, #db.rolls - MAX_ROLLS + 1
  for i = first, #db.rolls do keep[#keep + 1] = db.rolls[i] end
  db.rolls = keep
  RebuildIndex()
end

function CC.NotifyChanged()
  if CC.UI and CC.UI.MarkDirty then CC.UI.MarkDirty() end
end

-- Copy item info we lacked from r into o. Returns true if o learned something.
function Merge(o, r)
  local changed = false
  if r.i and not o.i then o.i, changed = r.i, true end
  if r.i and r.i == o.i then
    if r.b and not o.b then o.b, changed = r.b, true end
    if (r.w or 0) > (o.w or 0) then o.w, changed = r.w, true end
  end
  return changed
end

-- Returns the stored record and whether it is new or gained information.
local function AddRoll(r)
  if not Valid(r) then return nil, false end
  r.n = OneSpelling(r.n)
  local existing = FindDupe(r)
  if existing then return existing, Merge(existing, r) end
  db.rolls[#db.rolls + 1] = r
  Index(r)
  Prune()
  return r, true
end

function CC.Reset()
  wipe(db.rolls)
  wipe(dupeIndex)
  CC.NotifyChanged()
  Print("All rolls deleted.")
end

---------------------------------------------------------------------------
-- Guild roster
---------------------------------------------------------------------------
local function RequestRoster()
  if not IsInGuild() then return end
  if GetTime() - lastRosterRequest < 30 then return end
  lastRosterRequest = GetTime()
  if C_GuildInfo and C_GuildInfo.GuildRoster then C_GuildInfo.GuildRoster()
  elseif GuildRoster then GuildRoster() end
end

-- Forever can write one player as "Ann Oak", "Ann-Oak" or just "Ann", so names are compared
-- in one spelling, and a lone first name is looked up when only one person has it.
local guildKeys, firstNames = {}, {}  -- name key -> true; first name -> full name (false: several people)

local function AddFirstName(map, full)
  local first = full:match("^([^%s%-]+)[%s%-]")
  if not first then return end
  if not full:find(" ", 1, true) then full = full:gsub("%-", " ", 1) end
  local k = first:lower()
  if map[k] == nil then map[k] = full
  elseif map[k] and NameKey(map[k]) ~= NameKey(full) then map[k] = false end
end

-- UnitName gives the surname separately on Forever.
local function UnitFullName(unit)
  local first, last = UnitName(unit)
  if not first or IsSecret(first) or IsSecret(last) then return nil end
  if IS_FOREVER and last and last ~= "" and not IsServerLabel(last) then return CC.FullName(first .. " " .. last) end
  return CC.FullName(first)
end

-- Calls fn(unit, name) for you and everyone in your group. Returns false if some name wasn't readable.
local function EachGroupMember(fn)
  local complete = true
  local function Visit(unit)
    local full = UnitFullName(unit)
    if full then fn(unit, full) else complete = false end
  end
  Visit("player")
  local prefix = IsInRaid() and "raid" or "party"
  local n = GetNumGroupMembers and GetNumGroupMembers() or 0
  for i = 1, (prefix == "raid" and n or n - 1) do Visit(prefix .. i) end
  return complete
end

-- "Ann" -> "Ann Oak" when that's clear from the group or the guild; otherwise unchanged.
local function ResolveName(name)
  if not IS_FOREVER or not name or name:find("[%s%-]") or guildKeys[name:lower()] then return name end
  local inGroup = {}
  EachGroupMember(function(_, full) AddFirstName(inGroup, full) end)
  local k = name:lower()
  if inGroup[k] ~= nil then return inGroup[k] or name end
  return firstNames[k] or name
end

local classOf = {}  -- name -> class token ("MAGE"), for coloring names
function CC.ClassOf(name)
  return classOf[name] or classOf[NameKey(name)] or (db.classes and db.classes[NameKey(name)])
end

-- Remember the class of raiders who aren't in the guild list, for coloring their names.
local function RememberClass(name, class)
  if type(class) == "string" and RAID_CLASS_COLORS and RAID_CLASS_COLORS[class] then
    db.classes[NameKey(name)] = class
  end
end

-- Is this person in our group? Returns the unit and their full name; nil, nil, true if we can't tell.
local function FindInGroup(name)
  local key, unit, found = NameKey(name), nil, nil
  local complete = EachGroupMember(function(u, full)
    if not unit and NameKey(full) == key then unit, found = u, full end
  end)
  return unit, found, not complete
end

-- Older versions saved some rolls under a first name only; give them the full name once it's known.
local function RepairNames()
  local fixed = false
  for _, r in ipairs(db.rolls) do
    if not r.n:find("[%s%-]") and not guildKeys[r.n:lower()] then
      local full = firstNames[r.n:lower()]
      if full then r.n, fixed = full, true end
    end
  end
  if fixed then RebuildIndex() end
end

local function RefreshRoster()
  if not IsInGuild() then wipe(guildSet) wipe(guildKeys) wipe(firstNames) return end
  local n = GetNumGuildMembers()
  if not n or n == 0 then return end
  wipe(guildSet) wipe(guildKeys) wipe(firstNames)
  for i = 1, n do
    local name, _, _, _, _, _, _, _, _, _, class = GetGuildRosterInfo(i)
    if name then
      local full = CC.FullName(name)
      guildSet[full] = true
      local base = BaseName(full) -- also match rolls that show the name without its suffix
      if base and IS_FOREVER then guildSet[base] = true end
      if IS_FOREVER then
        guildKeys[NameKey(full)] = true
        -- "Ann Oak-Label": the part after the hyphen can be a server label instead of a surname
        if base and base:find(" ", 1, true) then guildKeys[NameKey(base)] = true; AddFirstName(firstNames, base)
        else AddFirstName(firstNames, full) end
      end
      if class then
        if IS_FOREVER then classOf[NameKey(full)] = class end
        classOf[full] = class
        if base and IS_FOREVER then classOf[base] = class end
      end
    end
  end
  if IS_FOREVER and db then RepairNames() end
end

function CC.IsGuildie(full, raw)
  if not IsInGuild() then return false end
  if guildSet[full] or (IS_FOREVER and guildKeys[NameKey(full)]) then return true end
  if UnitIsInMyGuild and raw and UnitExists(raw) and UnitIsInMyGuild(raw) then return true end
  RequestRoster()
  return false
end

---------------------------------------------------------------------------
-- Outgoing addon messages (throttled queue, retries when blocked,
-- e.g. while addon comms are restricted during an encounter)
---------------------------------------------------------------------------
local queue, pumping = {}, false
local SUCCESS = (Enum and Enum.SendAddonMessageResult and Enum.SendAddonMessageResult.Success) or 0

local function TrySend(msg)
  if not IsInGuild() then return true end -- nobody to send to; drop it
  local ok, res = pcall(C_ChatInfo.SendAddonMessage, PREFIX, msg, "GUILD")
  if not ok or res == false then return false end
  if type(res) == "number" and res ~= SUCCESS then return false end
  return true
end

local function InLockdown()
  return C_ChatInfo.InChatMessagingLockdown ~= nil and C_ChatInfo.InChatMessagingLockdown() or false
end

local Pump
function Pump()
  local item = queue[1]
  if not item then pumping = false return end
  if InLockdown() then -- addon chat is locked (e.g. boss fight): wait it out, don't count as a failure
    C_Timer.After(5, Pump)
    return
  end
  if TrySend(item.msg) then
    table.remove(queue, 1)
    for _, r in ipairs(item.rolls or {}) do r.p = nil end
    C_Timer.After(SEND_INTERVAL, Pump)
  else
    item.tries = item.tries + 1
    if item.tries > 60 then table.remove(queue, 1) end -- give up after ~10 minutes
    C_Timer.After(10, Pump)
  end
end

-- rolls: the records that are known to the guild once this message is out
local function Enqueue(msg, front, rolls)
  local item = { msg = msg, tries = 0, rolls = rolls }
  if front then table.insert(queue, 1, item) else queue[#queue + 1] = item end
  if not pumping then
    pumping = true
    C_Timer.After(0.1, Pump)
  end
end

-- Wire format for one roll: "time,value,min,max,Name-Realm"; several joined by ";"
local function Encode(r) return r.t .. "," .. r.v .. "," .. r.lo .. "," .. r.hi .. "," .. r.n end

-- Item rolls go in their own message kinds, one item per message, so that older versions
-- of the addon ignore them: "time,value,min,max,winner,bracket,Name"
local function EncodeItemRoll(r)
  return table.concat({ r.t, r.v, r.lo, r.hi, r.w or 0, r.b or "", r.n }, ",")
end

local function SendRolls(header, list, encode)
  encode = encode or Encode
  local buf, len, done = {}, #header, {}
  for _, r in ipairs(list) do
    local e = encode(r)
    if #buf > 0 and len + 1 + #e > MAX_MSG then
      Enqueue(header .. table.concat(buf, ";"), false, done)
      buf, len, done = {}, #header, {}
    end
    buf[#buf + 1] = e
    len = len + #e + 1
    if encode == EncodeItemRoll or not r.i then done[#done + 1] = r end -- item rolls still follow in full
  end
  if #buf > 0 then Enqueue(header .. table.concat(buf, ";"), false, done) end
end

local function SendItemRolls(header, list)
  local byItem, order = {}, {}
  for _, r in ipairs(list) do
    if r.i then
      if not byItem[r.i] then byItem[r.i] = {}; order[#order + 1] = r.i end
      table.insert(byItem[r.i], r)
    end
  end
  for _, id in ipairs(order) do SendRolls(header .. id .. "\t", byItem[id], EncodeItemRoll) end
end

-- Live rolls: wait a random moment so that, when several raiders with the addon
-- all see the same roll, usually only one of them broadcasts it.
local pendingLive, liveTimer = {}, nil

local function FlushLive()
  liveTimer = nil
  local plain, items = {}, {}
  for _, r in ipairs(pendingLive) do
    if not heard[r] and not NoRoll(r) then plain[#plain + 1] = r; heard[r] = true end
    if r.i and not heardItem[r] then items[#items + 1] = r; heardItem[r] = true
    elseif r.i or plain[#plain] ~= r then r.p = nil end -- a guildie was faster
  end
  wipe(pendingLive)
  if #plain > 0 then SendRolls("R\t", plain) end
  if #items > 0 then SendItemRolls("I\t", items) end
end

local function QueueLive(r)
  r.p = true
  pendingLive[#pendingLive + 1] = r
  local delay = (r.n == myName) and 0.2 or (0.8 + math.random() * 2.5) -- the roller goes first
  if liveTimer then
    if r.n ~= myName then return end
    liveTimer:Cancel()
  end
  liveTimer = C_Timer.NewTimer(delay, FlushLive)
end

---------------------------------------------------------------------------
-- Sync: on login you ask the guild for rolls you missed; one guildie answers
---------------------------------------------------------------------------
local syncAnsweredAt, itemsAnsweredAt, syncPending = {}, {}, {}
local knowsItems = {}   -- guildies whose version understands item rolls

-- Called at login, before new rolls come in: what we have ends here. Kept until a guildie answers, so
-- that rolls you missed aren't forgotten when nobody was online to send them.
local function RememberSyncPoint()
  local latest = 0
  for _, r in ipairs(db.rolls) do if r.t > latest then latest = r.t end end
  local since = latest > 0 and latest - 6 * 3600 or 0
  db.syncFrom = math.min(db.syncFrom or since, since)
end

function CC.RequestSync(full)
  if not IsInGuild() then Print("You're not in a guild, nothing to sync.") return end
  local since = not full and db.syncFrom or 0
  Enqueue("Q\t" .. since, true)
  Enqueue("V\t2", true) -- sent before the Q: "I understand item rolls"
  if full then Print("Asked the guild for their rolls. Anything new shows up within a minute or so.") end
end

-- target is the name as it arrived: other versions of the addon look for that exact spelling.
local function AnswerSync(wire, since)
  local target = CC.FullName(wire)
  if syncPending[target] then return end
  syncPending[target] = true
  local asked = GetTime()
  C_Timer.After(1.5 + math.random() * 6, function()
    syncPending[target] = nil
    local sendItems = (itemsAnsweredAt[target] or 0) < asked
    local sendPlain = (syncAnsweredAt[target] or 0) < asked
    if not sendItems and not sendPlain then return end -- someone beat us to it
    local list = {}
    for _, r in ipairs(db.rolls) do
      if r.t > since then list[#list + 1] = r end
    end
    if #list == 0 then return end
    table.sort(list, function(a, b) return a.t > b.t end)
    for i = #list, SYNC_CAP + 1, -1 do list[i] = nil end
    -- Items first: seeing that tells other guildies we're answering the whole request.
    if sendItems then SendItemRolls("J\t" .. wire .. "\t", list) end
    if sendPlain then
      local plain = {}
      for _, r in ipairs(list) do
        if not NoRoll(r) and not (r.i and sendItems and knowsItems[target]) then plain[#plain + 1] = r end
      end
      SendRolls("S\t" .. wire .. "\t", plain)
    end
  end)
end

local function OnAddonMessage(prefix, text, channel, sender)
  if prefix ~= PREFIX or channel ~= "GUILD" then return end
  if IsSecret(text) or IsSecret(sender) then return end
  local wire = IS_FOREVER and sender and Trim(sender) or CC.FullName(sender)
  sender = CC.FullName(sender)
  if not sender or IsMe(sender) then return end

  local kind, rest = text:match("^(%a)\t(.*)$")
  if not kind then return end

  if kind == "R" or kind == "S" then
    local payload = rest
    if kind == "S" then
      local target
      target, payload = rest:match("^([^\t]*)\t(.*)$")
      target = CC.FullName(target)
      if not target then return end
      syncAnsweredAt[target] = GetTime()
      if IsMe(target) then db.syncFrom = nil end
    end
    local added = 0
    for entry in payload:gmatch("[^;]+") do
      local t, v, lo, hi, n = entry:match("^(%d+),(%d+),(%d+),(%d+),(.+)$")
      if t then
        local r = { n = ResolveName(CC.FullName(n) or n), v = tonumber(v), lo = tonumber(lo), hi = tonumber(hi), t = tonumber(t) }
        local rec, changed = AddRoll(r)
        if rec then heard[rec] = true end
        if changed then added = added + 1 end
      end
    end
    if added > 0 then CC.NotifyChanged() end
  elseif kind == "I" or kind == "J" then
    if kind == "J" then
      local target
      target, rest = rest:match("^([^\t]*)\t(.*)$")
      target = CC.FullName(target)
      if not target then return end
      itemsAnsweredAt[target] = GetTime()
      syncAnsweredAt[target] = GetTime()
      if IsMe(target) then db.syncFrom = nil end
    end
    local id, payload = rest:match("^(%d+)\t(.*)$")
    id = tonumber(id)
    if not id then return end
    local added = 0
    for entry in payload:gmatch("[^;]+") do
      local t, v, lo, hi, w, b, n = entry:match("^(%d+),(%d+),(%d+),(%d+),(%d+),([^,]*),(.+)$")
      if t then
        local r = { n = ResolveName(CC.FullName(n) or n), v = tonumber(v), lo = tonumber(lo), hi = tonumber(hi), t = tonumber(t),
                    i = id, b = CleanBracket(b) }
        if tonumber(w) > 0 then r.w = tonumber(w) end
        local known = FindDupe(r)
        local wasWon = known and Won(known)
        local rec, changed = AddRoll(r)
        if rec then
          heard[rec] = true
          if (r.w or 0) >= (rec.w or 0) then heardItem[rec] = true end
          if changed and Won(rec) and not wasWon then rec.u = true end
        end
        if changed then added = added + 1 end
      end
    end
    if added > 0 then CC.NotifyChanged() end
  elseif kind == "V" then
    knowsItems[sender] = (tonumber(rest) or 0) >= 2
  elseif kind == "Q" then
    local since = tonumber(rest)
    if since then AnswerSync(wire, since) end
  end
end

---------------------------------------------------------------------------
-- Roll-offs: when your group rolls together, announce the winner (locally)
---------------------------------------------------------------------------
local round

local function FinishRound()
  local rd = round
  round = nil
  if not rd then return end
  local list = {}
  for n, v in pairs(rd.rolls) do list[#list + 1] = { n = n, v = v } end
  if #list < 2 then return end
  table.sort(list, function(a, b) return a.v > b.v end)
  local top, bottom = list[1], list[#list]
  local winners = {}
  for _, e in ipairs(list) do
    if e.v == top.v then winners[#winners + 1] = CC.DisplayName(e.n) end
  end
  local head
  if #winners > 1 then
    head = string.format("Tie at the top between |cff00ff00%s|r with %d!", table.concat(winners, " & "), top.v)
  else
    head = string.format("|cff00ff00%s|r wins with %d!", winners[1], top.v)
  end
  Print(string.format("Roll-off over (%d players). %s Smallest: |cffff4040%s|r with %d.",
    #list, head, CC.DisplayName(bottom.n), bottom.v))
end

local function TrackRound(r)
  if not db.settings.roundAlerts or not IsInGroup() then return end
  local unit, _, unsure = FindInGroup(r.n)
  if not unit and not unsure then return end -- someone nearby who isn't in your group
  if round and (round.lo ~= r.lo or round.hi ~= r.hi) then
    round.timer:Cancel()
    FinishRound()
  end
  if not round then round = { rolls = {}, lo = r.lo, hi = r.hi } end
  if round.rolls[r.n] == nil then round.rolls[r.n] = r.v end -- only first roll counts, no rerolls
  if round.timer then round.timer:Cancel() end
  round.timer = C_Timer.NewTimer(ROUND_WINDOW, FinishRound)
end

---------------------------------------------------------------------------
-- Gargul: which item is being rolled off, and who it was awarded to.
-- Gargul keeps this up to date for every raider who runs it, not just the loot master.
---------------------------------------------------------------------------
local function GargulRollOff()
  local ro = type(Gargul) == "table" and Gargul.RollOff
  if type(ro) ~= "table" or not ro.listeningForRolls then return nil end
  local cur = ro.CurrentRollOff
  if type(cur) ~= "table" or not tonumber(cur.itemID) then return nil end
  return cur
end

-- Backup: read the loot master's Gargul chat announcements, "{rt3} Gargul : You have 20 seconds
-- to roll on [item]". Works when our own Gargul is missing, outdated or didn't get the start signal.
-- The loot master's language decides the wording, so all of Gargul's translations are listed.
local CHAT_START = {
  "You have %s seconds to roll on %s",
  "Du hast %s Sekunden, um auf %s zu würfeln",
  "你有 %s 秒时间对 %s Roll点",
  "Tienes %s segundos para tirar por %s",
  "Tu as %s secondes pour roll sur %s",
  "Hai %s secondi per tirare su %s",
  "%s 주사위를 굴릴 시간은 %s초입니다",
  "Você tem %s segundos para rolar em %s",
  "У тебя %s сек., чтобы кинуть ролл на %s",
  "你有 %s 秒對 %s 擲骰",
}
local CHAT_STOP = {
  "Stop your rolls!",
  "Nicht mehr würfeln!",
  "停止Roll点！",
  "¡Detened las tiradas!",
  "Arrêtez vos rolls !",
  "Fermate i tiri!",
  "주사위를 멈추세요!",
  "Parem as rolagens!",
  "Хватит роллить!",
  "停止擲骰！",
}
-- With a price first: the plain wording would swallow "for 10 points" into the name.
local CHAT_AWARD = {
  "%s was awarded to %s for %s. Congrats!",
  "%s wurde an %s vergeben, für %s. Glückwunsch!",
  "%s 已分配给 %s，价格 %s。恭喜！",
  "%s 已分配给 %s，花费 %s 积分。恭喜！",
  "%s se adjudicó a %s por %s. ¡Enhorabuena!",
  "%s a été attribué à %s pour %s. Félicitations !",
  "%s è stato assegnato a %s per %s. Complimenti!",
  "%s을(를) %s님에게 %s에 분배했습니다. 축하합니다!",
  "%s foi entregue a %s por %s. Parabéns!",
  "%s достаётся %s за %s. Поздравляю!",
  "%s 分配給 %s，價格 %s。恭喜！",
  "%s 分配給 %s，花費 %s 點。恭喜！",
  "%s was awarded to %s. Congrats!",
  "%s wurde an %s vergeben. Glückwunsch!",
  "%s 已分配给 %s。恭喜！",
  "%s se adjudicó a %s. ¡Enhorabuena!",
  "%s a été attribué à %s. Félicitations !",
  "%s è stato assegnato a %s. Complimenti!",
  "%s을(를) %s님에게 분배했습니다. 축하합니다!",
  "%s foi entregue a %s. Parabéns!",
  "%s достаётся %s. Поздравляю!",
  "%s 分配給 %s。恭喜！",
}

-- Templates to patterns. The item link is swapped for \1 before matching.
local function ToPattern(template)
  return (template:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1"):gsub("%%s", "(.-)"))
end
for _, list in ipairs({ CHAT_START, CHAT_STOP, CHAT_AWARD }) do
  for i, template in ipairs(list) do list[i] = "^" .. ToPattern(template) end
end

local CHAT_LEEWAY = 3     -- seconds a roll may arrive after the timer ran out
local DEFAULT_BRACKETS = { { "MS", 1, 100 }, { "OS", 1, 99 } }  -- Gargul's defaults
local chatRollOff         -- { itemID, SupportedRolls, sender, ends }
local lastSeen            -- for /gc status

local function ChatRollOff()
  if chatRollOff and GetTime() <= chatRollOff.ends then return chatRollOff end
  chatRollOff = nil
end

local function CurrentRollOff()
  local cur = GargulRollOff()
  if cur then
    lastSeen = { item = tonumber(cur.itemID), how = "your Gargul", t = GetServerTime() }
    return cur
  end
  return ChatRollOff()
end

local function BracketFor(cur, lo, hi)
  if type(cur.SupportedRolls) ~= "table" then return nil end
  for _, b in pairs(cur.SupportedRolls) do
    if type(b) == "table" and tonumber(b[2]) == lo and tonumber(b[3]) == hi then return CleanBracket(b[1]) end
  end
end

-- Roll messages can show just a first name where Gargul has first + last name.
local function SamePlayer(a, b)
  a, b = a:lower():gsub("%-", " "), b:lower():gsub("%-", " ")
  if a == b then return true end
  local fa, fb = a:match("^%S+"), b:match("^%S+")
  return fa == fb and (fa == a or fb == b)
end

local function Record(r)
  local rec, changed = AddRoll(r)
  if changed then
    QueueLive(rec)
    CC.NotifyChanged()
  end
end

local AWARD_WINDOW = 3600  -- an award belongs to a roll at most this many seconds older
local SAME_ROLLOFF = 60    -- rolls by one player on one item this close together belong to the same roll-off
local awardedRoll  = {}    -- Gargul award checksum -> roll record

-- Saved with the roll, so that changing an award still finds the old winner after a /reload.
local function LinkAward(key, r)
  if not key or not r then return end
  awardedRoll[key] = r
  r.c = key
end

local function UnlinkAward(key)
  local r = key and awardedRoll[key]
  if not r then return nil end
  awardedRoll[key] = nil
  if r.c == key then r.c = nil end
  return r
end

local function SetWon(r, won)
  if Won(r) == won then return end
  r.w = (r.w or 0) + 1
  r.u = nil
  heardItem[r] = nil
  QueueLive(r)
  CC.NotifyChanged()
end

-- The roll that won this award: the player's best roll in their latest roll-off for the item.
local function FindAwardRoll(award, won)
  local id, name, at = tonumber(award.itemID), award.awardedTo, tonumber(award.timestamp) or GetServerTime()
  if not id or type(name) ~= "string" then return nil end
  local best
  for _, r in ipairs(db.rolls) do
    if r.i == id and Won(r) == won and (won or not NoRoll(r)) and r.t <= at + 60 and at - r.t <= AWARD_WINDOW and SamePlayer(r.n, name) then
      if not best or r.t > best.t + SAME_ROLLOFF or (math.abs(r.t - best.t) <= SAME_ROLLOFF and r.v > best.v) then best = r end
    end
  end
  return best
end

-- Their latest win on this item that we only know second-hand. This award is most likely where it came from.
local function FindHeardWin(id, name, at, noRoll)
  local best
  for _, r in ipairs(db.rolls) do
    if r.u and r.i == id and Won(r) and NoRoll(r) == noRoll and r.t <= at + 60 and at - r.t <= AWARD_WINDOW and SamePlayer(r.n, name)
      and (not best or r.t > best.t) then best = r end
  end
  return best
end

-- One award can reach us up to three times: from our own Gargul, from the chat announcement
-- and from the loot message. Each source is only counted once per award.
local AWARD_ECHO  = 60    -- seconds between Gargul's own message and the chat announcement
local LOOT_ECHO   = 3600  -- the winner may loot or be handed the item much later
local LOOT_WINDOW = 900   -- looting an item this soon after rolling on it counts as winning it
local LOOT_DELAY  = 10    -- ... unless Gargul says otherwise within this many seconds
local FRESH       = 120   -- only awards made just now can add a win for someone without a roll
local recentAwards = {}   -- { id, name, at, from = { gargul/chat/loot = true }, roll }
local lastAward           -- for /gc status

local function KnownAward(id, name, source)
  local now = GetTime()
  for i = #recentAwards, 1, -1 do
    local a = recentAwards[i]
    local age = now - a.at
    if age > LOOT_ECHO then
      table.remove(recentAwards, i)
    elseif a.id == id and not a.from[source] and SamePlayer(a.name, name)
      and (age <= AWARD_ECHO or source == "loot" or not (a.from.gargul or a.from.chat)) then
      a.from[source] = true
      return a
    end
  end
end

-- Gargul's saved rolls for an award fill in any we didn't see ourselves.
local function AddGargulRolls(award)
  if type(award.Rolls) ~= "table" then return end
  local id = tonumber(award.itemID)
  for _, g in pairs(award.Rolls) do
    if type(g) == "table" and type(g.player) == "string" and tonumber(g.time) then
      local n = ResolveName(CC.FullName(g.player))
      if n then
        Record({ n = n, v = tonumber(g.amount), lo = tonumber(g.min), hi = tonumber(g.max),
                 t = tonumber(g.time), i = id, b = CleanBracket(g.classification) })
        if type(g.class) == "string" then RememberClass(n, (g.class:upper():gsub("%s", ""))) end
      end
    end
  end
end

-- A win by someone whose roll we don't have.
local function AddWinWithoutRoll(id, name, at)
  local r = { n = name, v = id, lo = id, hi = id, t = at, i = id, w = 1 }
  local copy = 1
  for _, o in ipairs(db.rolls) do
    if o.i == id and Won(o) and not NoRoll(o) and o.t <= at + 60 and at - o.t <= AWARD_WINDOW and SamePlayer(o.n, name) then
      copy = 2 -- their roll already won one (see WinsWithoutRoll)
      break
    end
  end
  local same
  repeat -- an undone win comes back; if it still stands, this is one more copy
    r.b = copy > 1 and "extra" .. (copy > 2 and copy or "") or nil
    same = FindDupe(r)
    copy = copy + 1
  until not same or not Won(same)
  if same then SetWon(same, true) else Record(r) end
  return same or FindDupe(r)
end

-- edited: the loot master changed the winner of an award we had already counted.
local function HandleAward(award, source, edited)
  local id, name, key = tonumber(award.itemID), award.awardedTo, award.checksum
  if not id or type(name) ~= "string" or name:find("|", 1, true) then return end -- "||de||" = disenchanted
  if key and awardedRoll[key] then return end
  AddGargulRolls(award)
  local known = KnownAward(id, name, source)
  if known then
    if known.roll then known.roll.u = nil end
    LinkAward(key, known.roll)
    return
  end
  -- We guessed a winner from a loot message, but the loot master gave it to someone else.
  -- If the item has been rolled off again since, that's another copy and the guess still stands.
  local lastRoll = 0
  for _, o in ipairs(db.rolls) do if o.i == id and not NoRoll(o) and o.t > lastRoll then lastRoll = o.t end end
  for i = #recentAwards, 1, -1 do
    local a = recentAwards[i]
    if a.id == id and a.roll and a.from.loot and not a.from.gargul and not a.from.chat and lastRoll <= a.roll.t + SAME_ROLLOFF then
      SetWon(a.roll, false)
      table.remove(recentAwards, i)
    end
  end

  local at = tonumber(award.timestamp) or GetServerTime()
  local heardWin, roll = FindHeardWin(id, name, at, false), FindAwardRoll(award, false)
  local r, how
  if heardWin and not (roll and roll.t > heardWin.t + SAME_ROLLOFF) then -- unless they rolled on it again since
    r, how = heardWin, "already marked as won"
  elseif roll then
    r, how = roll, "marked as won"
    SetWon(r, true)
  else
    r, how = FindHeardWin(id, name, GetServerTime(), true), "already marked as won"
  end
  if r then r.u = nil end
  if not r and (edited or math.abs(GetServerTime() - at) <= FRESH) then
    local full = ResolveName(CC.FullName(name))
    local _, found, unsure = FindInGroup(full)
    if found or unsure or CC.IsGuildie(full, name) then
      -- Gargul keeps the first award's time when the winner changes, which can be long ago.
      r, how = AddWinWithoutRoll(id, found or full, edited and IsInGroup() and GetServerTime() or at), "added without a roll"
    else
      how = "ignored, not in your group or guild"
    end
  end
  lastAward = { item = id, name = name, t = at, how = how, source = source }
  recentAwards[#recentAwards + 1] = { id = id, name = name, at = GetTime(), from = { [source] = true }, roll = r }
  LinkAward(key, r)
end

local function OnAwarded(_, award)
  if type(award) ~= "table" or not db then return end
  HandleAward(award, "gargul")
end

local ITEM_LINK = "|Hitem:(%d+)[^|]*|h%[.-%]|h"

local function OnGroupChat(text, sender)
  if not text or IsSecret(text) or IsSecret(sender) then return end
  -- The raid icon in front can arrive as {rt3}, {diamond} or a texture, so only look for the name.
  local first, last = text:find("Gargul : ", 1, true)
  if not first or first > 100 then return end
  local msg = text:sub(last + 1)

  for _, pattern in ipairs(CHAT_STOP) do
    if msg:find(pattern) then
      if chatRollOff and chatRollOff.sender == sender then
        chatRollOff.ends = math.min(chatRollOff.ends, GetTime() + CHAT_LEEWAY)
      end
      return
    end
  end

  local id = tonumber(msg:match(ITEM_LINK))
  if not id then return end
  local plain = msg:gsub("|c[^|]*" .. ITEM_LINK .. "|r", "\1"):gsub(ITEM_LINK, "\1")

  for _, pattern in ipairs(CHAT_START) do
    if plain:find(pattern) then
      local seconds = tonumber(plain:match("%d+")) or 30
      chatRollOff = { itemID = id, SupportedRolls = DEFAULT_BRACKETS, sender = sender,
                      ends = GetTime() + math.min(seconds, 600) + CHAT_LEEWAY }
      lastSeen = { item = id, how = "raid chat", t = GetServerTime() }
      return
    end
  end
  for _, pattern in ipairs(CHAT_AWARD) do
    local link, name = plain:match(pattern)
    if link == "\1" and name ~= "" then
      if chatRollOff and chatRollOff.itemID == id and chatRollOff.sender == sender then chatRollOff = nil end
      HandleAward({ itemID = id, awardedTo = name, timestamp = GetServerTime() }, "chat")
      return
    end
  end
end

-- Loot messages, in the client's own language: "%s receives loot: %s." / "You receive loot: %s."
local LOOT_OTHER = "^" .. ToPattern(LOOT_ITEM or "%s receives loot: %s.") .. "$"
local LOOT_SELF  = "^" .. ToPattern(LOOT_ITEM_SELF or "You receive loot: %s.") .. "$"

local function AwardedByGargul(id)
  for _, a in ipairs(recentAwards) do
    if a.id == id and (a.from.gargul or a.from.chat) and GetTime() - a.at <= LOOT_WINDOW then return true end
  end
end

-- Backup for loot handed out without Gargul's award button: someone rolled on an item and then looted it.
local function OnLoot(msg)
  if not msg or IsSecret(msg) then return end
  local id = tonumber(msg:match(ITEM_LINK))
  if not id then return end
  local name
  if msg:find(LOOT_SELF) then name = myName else name = msg:match(LOOT_OTHER) end
  if not name or name == "" then return end
  name = ResolveName(CC.FullName(name))
  if KnownAward(id, name, "loot") or AwardedByGargul(id) then return end
  local at = GetServerTime()
  local r = FindAwardRoll({ itemID = id, awardedTo = name, timestamp = at }, false)
  if not r or r.t > at or at - r.t > LOOT_WINDOW then return end
  C_Timer.After(LOOT_DELAY, function()
    if Won(r) or KnownAward(id, name, "loot") or AwardedByGargul(id) then return end
    SetWon(r, true)
    r.u = true
    lastAward = { item = id, name = name, t = at, how = "marked as won", source = "loot" }
    recentAwards[#recentAwards + 1] = { id = id, name = name, at = GetTime(), from = { loot = true }, roll = r }
  end)
end

local function OnUnawarded(_, award)
  if type(award) ~= "table" or not db then return end
  local r = UnlinkAward(award.checksum) or FindAwardRoll(award, true)
  if r then SetWon(r, false) end
end

local function OnAwardEdited(_, award)
  if type(award) ~= "table" or not db then return end
  local old = award.checksum and awardedRoll[award.checksum]
  if old then
    if type(award.awardedTo) == "string" and SamePlayer(old.n, award.awardedTo) then return end
    UnlinkAward(award.checksum)
    SetWon(old, false)
  end
  HandleAward(award, "gargul", old ~= nil)
end

local function HookGargul()
  local events = type(Gargul) == "table" and Gargul.Events
  if type(events) ~= "table" or type(events.register) ~= "function" then return end
  pcall(events.register, events, "GuildCheckAwarded", "GL.ITEM_AWARDED", OnAwarded)
  pcall(events.register, events, "GuildCheckUnawarded", "GL.ITEM_UNAWARDED", OnUnawarded)
  pcall(events.register, events, "GuildCheckAwardEdited", "GL.ITEM_AWARD_EDITED", OnAwardEdited)
end

-- /gc import: rebuild rolls and winners from the award history our own Gargul saved.
-- Running it again changes nothing: every award first claims a win that's already there.
function CC.ImportGargul(days)
  local history = type(Gargul) == "table" and type(Gargul.DB) == "table" and Gargul.DB.AwardHistory
  if type(history) ~= "table" then Print("No Gargul award history found on this character.") return end
  local since, awards = GetServerTime() - days * 86400, {}
  for _, a in pairs(history) do
    if type(a) == "table" and tonumber(a.itemID) and type(a.awardedTo) == "string"
      and not a.awardedTo:find("|", 1, true) and (tonumber(a.timestamp) or 0) >= since then
      awards[#awards + 1] = a
    end
  end
  table.sort(awards, function(a, b)
    if a.timestamp ~= b.timestamp then return a.timestamp < b.timestamp end
    return tostring(a.checksum) < tostring(b.checksum)
  end)
  local before, wins, claimed = #db.rolls, 0, {}
  for _, a in ipairs(awards) do AddGargulRolls(a) end
  for _, a in ipairs(awards) do
    local id, at = tonumber(a.itemID), tonumber(a.timestamp)
    local won = a.checksum and awardedRoll[a.checksum]
    if won and (not Won(won) or claimed[won]) then won = nil end
    for _, r in ipairs(won and {} or db.rolls) do
      if r.i == id and Won(r) and not claimed[r] and r.t <= at + 60 and at - r.t <= AWARD_WINDOW and SamePlayer(r.n, a.awardedTo) then
        won = r
        break
      end
    end
    if not won then
      won = FindAwardRoll(a, false)
      if won then SetWon(won, true)
      else won = AddWinWithoutRoll(id, ResolveName(CC.FullName(a.awardedTo)), at) end
      wins = wins + 1
    end
    if won then
      claimed[won] = true
      won.u = nil
      LinkAward(a.checksum, won)
    end
  end
  CC.NotifyChanged()
  Print(string.format("Read %d Gargul award%s from the last %d day%s: added %d record%s and %d win%s.",
    #awards, #awards == 1 and "" or "s", days, days == 1 and "" or "s",
    #db.rolls - before, #db.rolls - before == 1 and "" or "s", wins, wins == 1 and "" or "s"))
end

---------------------------------------------------------------------------
-- /gc status: is Gargul being picked up?
function CC.PrintStatus()
  local gargul = type(Gargul) == "table" and type(Gargul.RollOff) == "table"
  Print(gargul and "Your own Gargul: found." or "Your own Gargul: not found. Using the loot master's chat messages instead.")
  if lastSeen then
    Print(string.format("Last Gargul roll-off seen: %s at %s, via %s.", (CC.ItemInfo(lastSeen.item)),
      date("%H:%M:%S", lastSeen.t), lastSeen.how))
  else
    Print("No Gargul roll-off seen since you logged in.")
  end
  if lastAward then
    Print(string.format("Last award seen: %s to %s at %s, via %s (%s).", (CC.ItemInfo(lastAward.item)), lastAward.name,
      date("%H:%M:%S", lastAward.t), ({ gargul = "your Gargul", chat = "raid chat", loot = "loot message" })[lastAward.source],
      lastAward.how))
  else
    Print("No award seen since you logged in.")
  end
  local count, names = CC.Skipped()
  if count > 0 then
    Print(string.format("Skipped %d fun roll%s from outside the guild: %s. Type /gc guildonly to record everyone.",
      count, count == 1 and "" or "s", names))
  end
end

---------------------------------------------------------------------------
-- Items: names and links load from the server the first time they're needed
---------------------------------------------------------------------------
local itemRequested = {}

-- Returns link, icon (or a placeholder until the client has loaded the item)
function CC.ItemInfo(id)
  local get = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  local name, link, _, _, _, _, _, _, _, icon = get(id)
  if name then return link or name, icon end
  icon = C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(id) or nil
  if not itemRequested[id] and C_Item and C_Item.RequestLoadItemDataByID then
    itemRequested[id] = true
    C_Item.RequestLoadItemDataByID(id)
  end
  return "Item " .. id, icon
end

---------------------------------------------------------------------------
-- Seeing a /roll in chat
---------------------------------------------------------------------------
-- Rolls by people who aren't in the guild list (yet). A new recruit shows up once the list
-- refreshes; the others stay skipped and are listed by /gc status.
local RETRY_FOR = 120
local notGuild = {}                             -- { roll, raw, at }
local skipped, skippedNames = 0, {}

function CC.Skipped()
  local names = {}
  for n in pairs(skippedNames) do names[#names + 1] = CC.DisplayName(n) end
  table.sort(names)
  local more = #names - 8
  for i = #names, 9, -1 do names[i] = nil end
  return skipped, table.concat(names, ", ") .. (more > 0 and " and " .. more .. " more" or "")
end

local function RetryNotGuild()
  for i = #notGuild, 1, -1 do
    local p = notGuild[i]
    if GetTime() - p.at > RETRY_FOR then
      table.remove(notGuild, i)
    elseif CC.IsGuildie(p.roll.n, p.raw) then
      table.remove(notGuild, i)
      skipped = skipped - 1
      skippedNames[p.roll.n] = nil
      Record(p.roll)
    end
  end
end

local function OnSystemMessage(msg)
  if not msg or IsSecret(msg) then return end
  local name, v, lo, hi = msg:match(ROLL_PATTERN)
  if not name then return end
  local r = { n = ResolveName(CC.FullName(name)), v = tonumber(v), lo = tonumber(lo), hi = tonumber(hi), t = GetServerTime() }
  if not r.n or not r.v then return end

  local rollOff = CurrentRollOff()
  local unit, _, unsure
  if rollOff then
    unit, _, unsure = FindInGroup(r.n)
    -- Someone standing nearby who isn't in the raid: not part of the roll-off.
    if IsInGroup() and not unit and not unsure then rollOff = nil end
  end
  if rollOff then
    if unit and UnitClass then RememberClass(r.n, select(2, UnitClass(unit))) end
    r.i = tonumber(rollOff.itemID)
    r.b = BracketFor(rollOff, r.lo, r.hi)
  else
    TrackRound(r) -- Gargul announces its own winners
  end

  if not r.i and db.settings.guildOnly and not CC.IsGuildie(r.n, name) then
    if #notGuild >= 200 then table.remove(notGuild, 1) end
    notGuild[#notGuild + 1] = { roll = r, raw = name, at = GetTime() }
    skipped = skipped + 1
    skippedNames[r.n] = true
    return
  end
  Record(r)
end

---------------------------------------------------------------------------
-- Stats
---------------------------------------------------------------------------
CC.PERIODS = {
  { key = "tonight", label = "Tonight (12h)", secs = 12 * 3600 },
  { key = "week",    label = "Last 7 days",   secs = 7 * 86400 },
  { key = "month",   label = "Last 30 days",  secs = 30 * 86400 },
  { key = "all",     label = "All time" },
}

function CC.PeriodInfo(key)
  for _, p in ipairs(CC.PERIODS) do if p.key == key then return p end end
  return CC.PERIODS[#CC.PERIODS]
end

function CC.NextPeriod(key)
  for i, p in ipairs(CC.PERIODS) do
    if p.key == key then return CC.PERIODS[i % #CC.PERIODS + 1].key end
  end
  return CC.PERIODS[1].key
end

local function Cutoff()
  local p = CC.PeriodInfo(db.settings.period)
  return p.secs and (GetServerTime() - p.secs) or 0
end

-- Item rolls count whatever the bracket (MS 1-100, OS 1-99, transmog 1-50, ...), except silly ranges like 1-2.
local function GoodRange(r) return r.hi - r.lo >= 49 end

-- Gargul roll-offs and fun rolls (every other /roll) are kept fully apart.
local function Counts(r, fun)
  if r.i then return not fun and GoodRange(r) end
  return fun and r.hi > r.lo and (not db.settings.standardOnly or (r.lo == 1 and r.hi == 100)) or false
end

-- Wins without a roll, minus those where a guildmate did see the winning roll.
local function WinsWithoutRoll(cutoff)
  local real, out = {}, {}
  for _, r in ipairs(db.rolls) do
    if r.i and Won(r) and not NoRoll(r) then
      local k = NameKey(r.n) .. ":" .. r.i
      real[k] = real[k] or {}
      table.insert(real[k], r)
    end
  end
  for _, r in ipairs(db.rolls) do
    if NoRoll(r) and Won(r) and r.t >= cutoff then
      local list, covered = not (r.b and r.b:find("^extra")) and real[NameKey(r.n) .. ":" .. r.i] or nil, nil
      for i, o in ipairs(list or {}) do
        if o.t <= r.t + DUPE_WINDOW and r.t - o.t <= AWARD_WINDOW then covered = i break end -- rolls come before the award
      end
      if covered then table.remove(list, covered) else out[#out + 1] = r end
    end
  end
  return out
end

-- A roll on a 1-100 scale, so brackets with different ranges can be averaged together.
local function Score(r)
  if r.lo == 1 and r.hi == 100 then return r.v end
  return 1 + 99 * (r.v - r.lo) / (r.hi - r.lo)
end

-- fun: false/nil = Gargul roll-offs, true = every other roll
function CC.GetBoard(sortKey, sortAsc, fun)
  local s = db.settings
  sortKey = sortKey or s.sortKey
  if sortAsc == nil then sortAsc = s.sortAsc end
  local cutoff = Cutoff()
  local by, list = {}, {}
  for _, r in ipairs(db.rolls) do
    if r.t >= cutoff and Counts(r, fun) then
      local e = by[r.n]
      if not e then
        e = { name = r.n, count = 0, sum = 0, high = -math.huge, low = math.huge,
              hundreds = 0, ones = 0, last = 0, items = 0, won = 0, seen = {} }
        by[r.n] = e
        list[#list + 1] = e
      end
      e.count = e.count + 1
      e.sum = e.sum + Score(r)
      if r.i and not e.seen[r.i] then e.seen[r.i] = true; e.items = e.items + 1 end
      if Won(r) then e.won = e.won + 1 end
      if r.v > e.high then e.high = r.v end
      if r.v < e.low then e.low = r.v end
      if r.v == r.hi then e.hundreds = e.hundreds + 1 end
      if r.v == r.lo then e.ones = e.ones + 1 end
      if r.t > e.last then e.last = r.t end
    end
  end
  if not fun then
    for _, r in ipairs(WinsWithoutRoll(cutoff)) do
      local e = by[r.n]
      if not e then
        e = { name = r.n, count = 0, sum = 0, high = 0, low = 0, hundreds = 0, ones = 0, last = 0, items = 0, won = 0 }
        by[r.n] = e
        list[#list + 1] = e
      end
      e.won = e.won + 1
      if r.t > e.last then e.last = r.t end
    end
  end
  local out = {}
  for _, e in ipairs(list) do
    e.avg = e.count > 0 and e.sum / e.count or 0
    -- Winners without a recorded roll only show as long as no minimum is set.
    if e.count >= (s.minRolls or 1) or ((s.minRolls or 1) <= 1 and e.won > 0) then out[#out + 1] = e end
  end
  table.sort(out, function(a, b)
    local x, y = a[sortKey], b[sortKey]
    -- No recorded roll means no score, which isn't the same as the worst score.
    if (sortKey == "avg" or sortKey == "high" or sortKey == "low") and (a.count == 0) ~= (b.count == 0) then return b.count == 0 end
    if sortKey == "name" then x, y = x:lower(), y:lower() end
    if x ~= y then
      if sortAsc then return x < y else return x > y end
    end
    if a.avg ~= b.avg then return a.avg > b.avg end
    return a.name < b.name
  end)
  return out
end

-- One entry per item: how often it was rolled on, by how many people, and who won it.
function CC.GetItems()
  local cutoff = Cutoff()
  local by, list = {}, {}
  for _, r in ipairs(db.rolls) do
    if r.i and r.t >= cutoff and GoodRange(r) then
      local e = by[r.i]
      if not e then
        e = { item = r.i, count = 0, sum = 0, top = 0, players = 0, wins = 0, last = 0, seen = {} }
        by[r.i] = e
        list[#list + 1] = e
      end
      e.count = e.count + 1
      e.sum = e.sum + Score(r)
      if r.v > e.top then e.top = r.v end
      if not e.seen[r.n] then e.seen[r.n] = true; e.players = e.players + 1 end
      if r.t > e.last then e.last = r.t end
      if Won(r) then
        e.wins = e.wins + 1
        if not e.winner or r.t > e.winner.t then e.winner = r end
      end
    end
  end
  for _, r in ipairs(WinsWithoutRoll(cutoff)) do
    local e = by[r.i]
    if not e then
      e = { item = r.i, count = 0, sum = 0, top = 0, players = 0, wins = 0, last = 0 }
      by[r.i] = e
      list[#list + 1] = e
    end
    e.wins = e.wins + 1
    if r.t > e.last then e.last = r.t end
    if not e.winner or r.t > e.winner.t then e.winner = r end
  end
  for _, e in ipairs(list) do e.avg = e.count > 0 and e.sum / e.count or 0 end
  table.sort(list, function(a, b)
    if a.last ~= b.last then return a.last > b.last end
    return a.item < b.item
  end)
  return list
end

-- filter: optional { player = name } or { item = id }
function CC.GetRecent(limit, filter, fun)
  local cutoff = Cutoff()
  local player, item = filter and filter.player, filter and filter.item
  local list = {}
  for _, r in ipairs(db.rolls) do
    local counts
    if item then counts = r.i == item and not NoRoll(r) else counts = Counts(r, fun) and (not player or r.n == player) end
    if counts and r.t >= cutoff then list[#list + 1] = r end
  end
  if not fun then
    for _, r in ipairs(WinsWithoutRoll(cutoff)) do
      if (not item or r.i == item) and (not player or r.n == player) then list[#list + 1] = r end
    end
  end
  table.sort(list, function(a, b)
    if a.t ~= b.t then return a.t > b.t end
    if a.v ~= b.v then return a.v > b.v end
    return a.n < b.n
  end)
  for i = #list, (limit or 300) + 1, -1 do list[i] = nil end
  return list
end

function CC.TotalRolls() return #db.rolls end

function CC.Announce(what)
  -- Sorted by Won in the window? Then announce who won the most items instead of the best score.
  local fun = what == "fun"
  local byWins = (what == "wins") or (not what and db.settings.sortKey == "won")
  local board = CC.GetBoard(byWins and "won" or "avg", false, fun)
  if byWins then
    for i = #board, 1, -1 do if board[i].won == 0 then table.remove(board, i) end end
  else
    for i = #board, 1, -1 do if board[i].count == 0 then table.remove(board, i) end end
  end
  if #board == 0 then Print("Nothing in this period to announce.") return end
  local chan
  if IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then chan = "INSTANCE_CHAT"
  elseif IsInRaid() then chan = "RAID"
  elseif IsInGroup() then chan = "PARTY"
  elseif IsInGuild() then chan = "GUILD"
  else Print("Not in a group or guild, nobody to announce to.") return end
  local send = (C_ChatInfo and C_ChatInfo.SendChatMessage) or SendChatMessage
  send(string.format("Guild Check - %s (%s):",
    (fun and "fun rolls, average score") or (byWins and "most items won") or "average score on items",
    CC.PeriodInfo(db.settings.period).label), chan)
  for i = 1, math.min(5, #board) do
    local e = board[i]
    if byWins then
      send(string.format("%d. %s - %d item%s won%s", i, CC.DisplayName(e.name), e.won, e.won == 1 and "" or "s",
        e.count > 0 and string.format(" (average score %.1f)", e.avg) or ""), chan)
    elseif fun then
      send(string.format("%d. %s - average score %.1f over %d roll%s (best %d)", i, CC.DisplayName(e.name),
        e.avg, e.count, e.count == 1 and "" or "s", e.high), chan)
    else
      send(string.format("%d. %s - average score %.1f over %d roll%s (best %d, %d won)", i, CC.DisplayName(e.name),
        e.avg, e.count, e.count == 1 and "" or "s", e.high, e.won), chan)
    end
  end
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
StaticPopupDialogs["GUILDCHECK_RESET"] = {
  text = "Delete ALL recorded rolls?\n(Guildmates with the addon can sync them back to you.)",
  button1 = YES, button2 = NO,
  OnAccept = function() CC.Reset() end,
  timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
}

local function OnOff(b) return b and "|cff00ff00on|r" or "|cffff4040off|r" end

local function Slash(input)
  local cmd, arg = (input or ""):lower():match("^%s*(%S*)%s*(.-)%s*$")
  local s = db.settings
  if cmd == "" or cmd == "show" then
    CC.UI.Toggle()
  elseif cmd == "items" then
    CC.UI.ShowItems()
  elseif cmd == "fun" then
    CC.UI.ShowFun()
  elseif cmd == "status" then
    CC.PrintStatus()
  elseif cmd == "import" then
    CC.ImportGargul(math.max(1, math.min(60, math.floor(tonumber(arg) or 2))))
  elseif cmd == "sync" then
    CC.RequestSync(true)
  elseif cmd == "announce" then
    CC.Announce(arg ~= "" and arg or nil)
  elseif cmd == "guildonly" then
    s.guildOnly = not s.guildOnly
    Print("Fun rolls from guild members only: " .. OnOff(s.guildOnly))
  elseif cmd == "alerts" then
    s.roundAlerts = not s.roundAlerts
    Print("Roll-off winner alerts: " .. OnOff(s.roundAlerts))
  elseif cmd == "min" then
    local n = tonumber(arg)
    if n and n >= 1 then
      s.minRolls = math.floor(n)
      Print("Leaderboard now needs at least " .. s.minRolls .. " roll(s) per player.")
      CC.NotifyChanged()
    else
      Print("Usage: /gc min 5")
    end
  elseif cmd == "reset" then
    StaticPopup_Show("GUILDCHECK_RESET")
  else
    Print("commands:")
    print("  /gc - open or close the leaderboard")
    print("  /gc items - open the list of items people rolled on")
    print("  /gc fun - open the leaderboard for rolls outside Gargul")
    print("  /gc announce - post the top 5 to raid/party/guild chat (add 'score', 'wins' or 'fun' to choose which)")
    print("  /gc status - check whether Gargul roll-offs are being picked up")
    print("  /gc import <days> - fill in missed rolls and winners from your Gargul award history (default 2 days)")
    print("  /gc sync - ask guildmates for all the rolls they have")
    print("  /gc min <n> - hide players with fewer than n rolls")
    print("  /gc guildonly - toggle recording fun rolls from guild members only (" .. OnOff(s.guildOnly) .. ")")
    print("  /gc alerts - toggle roll-off winner messages (" .. OnOff(s.roundAlerts) .. ")")
    print("  /gc reset - delete every recorded roll")
  end
end

SLASH_GUILDCHECK1 = "/gc"
SLASH_GUILDCHECK2 = "/guildcheck"
SlashCmdList.GUILDCHECK = Slash

function GuildCheck_OnAddonCompartmentClick() CC.UI.Toggle() end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("GUILD_ROSTER_UPDATE")
ev:RegisterEvent("PLAYER_GUILD_UPDATE")
ev:RegisterEvent("CHAT_MSG_SYSTEM")
ev:RegisterEvent("CHAT_MSG_ADDON")
ev:RegisterEvent("CHAT_MSG_LOOT")
local GROUP_CHAT = {}
for _, kind in ipairs({ "RAID", "RAID_LEADER", "RAID_WARNING", "PARTY", "PARTY_LEADER", "INSTANCE_CHAT", "INSTANCE_CHAT_LEADER" }) do
  GROUP_CHAT["CHAT_MSG_" .. kind] = true
  ev:RegisterEvent("CHAT_MSG_" .. kind)
end
ev:RegisterEvent("GET_ITEM_INFO_RECEIVED")

ev:SetScript("OnEvent", function(_, event, ...)
  if event == "ADDON_LOADED" then
    if ... ~= ADDON then return end
    GuildCheckDB = GuildCheckDB or {}
    db = GuildCheckDB
    db.rolls = db.rolls or {}
    db.settings = db.settings or {}
    db.classes = db.classes or {}
    for k, v in pairs(defaults) do
      if db.settings[k] == nil then db.settings[k] = v end
    end
    db.settings.source = nil -- replaced by the Fun rolls tab
    CC.db = db
    RebuildIndex()
    for _, r in ipairs(db.rolls) do if r.c then awardedRoll[r.c] = r end end
    C_ChatInfo.RegisterAddonMessagePrefix(PREFIX)
  elseif event == "PLAYER_LOGIN" then
    myName = UnitFullName("player")
    RememberSyncPoint()
    RequestRoster()
    HookGargul()
    C_Timer.After(15, function()
      if not IsInGuild() then return end
      CC.RequestSync(false)
      for _, r in ipairs(db.rolls) do if r.p then QueueLive(r) end end -- you logged out before these were sent
    end)
  elseif event == "GUILD_ROSTER_UPDATE" or event == "PLAYER_GUILD_UPDATE" then
    RefreshRoster()
    if db then RetryNotGuild() end
    CC.NotifyChanged() -- class colors
  elseif event == "GET_ITEM_INFO_RECEIVED" then
    if itemRequested[...] then CC.NotifyChanged() end
  elseif event == "CHAT_MSG_SYSTEM" then
    if db then OnSystemMessage(...) end
  elseif event == "CHAT_MSG_ADDON" then
    if db then OnAddonMessage(...) end
  elseif event == "CHAT_MSG_LOOT" then
    if db then OnLoot(...) end
  elseif GROUP_CHAT[event] then
    if db then OnGroupChat(...) end
  end
end)
