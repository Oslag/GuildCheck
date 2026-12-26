-- Guild Check: records /roll results and shares them with guildmates who run the addon.
local ADDON, ns = ...

local CC = {}
ns.CC = CC
_G.GuildCheck = CC

local PREFIX        = "GuildCheck"
local MAX_ROLLS     = 20000  -- rolls kept in saved variables
local DUPE_WINDOW   = 5      -- same player + value + range within this many seconds = same roll
local SEND_INTERVAL = 1.1    -- seconds between addon messages (stays under Blizzard's throttle)
local MAX_MSG       = 240    -- bytes per addon message
local SYNC_CAP      = 400    -- most rolls sent in one sync answer
local ROUND_WINDOW  = 10     -- seconds without a new roll that end a roll-off

CC.PREFIX = PREFIX

local defaults = {
  guildOnly    = true,      -- only record rolls by guild members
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

local function Trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

function CC.FullName(name)
  if not name or name == "" then return nil end
  if IS_FOREVER then
    name = Trim(name)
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
  return sender == myName or BaseName(sender) == myName or sender == BaseName(myName)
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
local function DupeKey(r) return r.n .. ":" .. r.v .. ":" .. r.lo .. ":" .. r.hi end

local function FindDupe(r)
  local list = dupeIndex[DupeKey(r)]
  if list then
    for _, o in ipairs(list) do
      if math.abs(o.t - r.t) <= DUPE_WINDOW then return o end
    end
  end
end

local function Index(r)
  local k = DupeKey(r)
  local l = dupeIndex[k]
  if not l then l = {}; dupeIndex[k] = l end
  l[#l + 1] = r
end

local function RebuildIndex()
  wipe(dupeIndex)
  for _, r in ipairs(db.rolls) do Index(r) end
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

-- Optional fields on a roll: i = item ID, b = bracket label ("MS"), w = winner marker.
-- w only ever counts up: odd = won the item, even = award was undone. That way two
-- guildies' copies can be merged by simply keeping the highest number.
local function Won(r) return (r.w or 0) % 2 == 1 end
CC.Won = Won

-- Copy item info we lacked from r into o. Returns true if o learned something.
local function Merge(o, r)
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

local classOf = {}  -- name -> class token ("MAGE"), for coloring names
function CC.ClassOf(name) return classOf[name] end

local function RefreshRoster()
  if not IsInGuild() then wipe(guildSet) return end
  local n = GetNumGuildMembers()
  if not n or n == 0 then return end
  wipe(guildSet)
  for i = 1, n do
    local name, _, _, _, _, _, _, _, _, _, class = GetGuildRosterInfo(i)
    if name then
      local full = CC.FullName(name)
      guildSet[full] = true
      local base = BaseName(full) -- also match rolls that show the name without its suffix
      if base and IS_FOREVER then guildSet[base] = true end
      if class then
        classOf[full] = class
        if base and IS_FOREVER then classOf[base] = class end
      end
    end
  end
end

function CC.IsGuildie(full, raw)
  if not IsInGuild() then return false end
  if guildSet[full] then return true end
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
    C_Timer.After(SEND_INTERVAL, Pump)
  else
    item.tries = item.tries + 1
    if item.tries > 60 then table.remove(queue, 1) end -- give up after ~10 minutes
    C_Timer.After(10, Pump)
  end
end

local function Enqueue(msg, front)
  local item = { msg = msg, tries = 0 }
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
  local buf, len = {}, #header
  for _, r in ipairs(list) do
    local e = encode(r)
    if #buf > 0 and len + 1 + #e > MAX_MSG then
      Enqueue(header .. table.concat(buf, ";"))
      buf, len = {}, #header
    end
    buf[#buf + 1] = e
    len = len + #e + 1
  end
  if #buf > 0 then Enqueue(header .. table.concat(buf, ";")) end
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
    if not heard[r] then plain[#plain + 1] = r; heard[r] = true end
    if r.i and not heardItem[r] then items[#items + 1] = r; heardItem[r] = true end
  end
  wipe(pendingLive)
  if #plain > 0 then SendRolls("R\t", plain) end
  if #items > 0 then SendItemRolls("I\t", items) end
end

local function QueueLive(r)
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

function CC.RequestSync(full)
  if not IsInGuild() then Print("You're not in a guild, nothing to sync.") return end
  local since = 0
  if not full then
    local latest = 0
    for _, r in ipairs(db.rolls) do if r.t > latest then latest = r.t end end
    if latest > 0 then since = latest - 6 * 3600 end
  end
  Enqueue("Q\t" .. since, true)
  Enqueue("V\t2", true) -- sent before the Q: "I understand item rolls"
  if full then Print("Asked the guild for their rolls. Anything new shows up within a minute or so.") end
end

local function AnswerSync(target, since)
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
    if sendItems then SendItemRolls("J\t" .. target .. "\t", list) end
    if sendPlain then
      local plain = {}
      for _, r in ipairs(list) do
        if not (r.i and sendItems and knowsItems[target]) then plain[#plain + 1] = r end
      end
      SendRolls("S\t" .. target .. "\t", plain)
    end
  end)
end

local function OnAddonMessage(prefix, text, channel, sender)
  if prefix ~= PREFIX or channel ~= "GUILD" then return end
  if IsSecret(text) or IsSecret(sender) then return end
  sender = CC.FullName(sender)
  if not sender or IsMe(sender) then return end

  local kind, rest = text:match("^(%a)\t(.*)$")
  if not kind then return end

  if kind == "R" or kind == "S" then
    local payload = rest
    if kind == "S" then
      local target
      target, payload = rest:match("^([^\t]*)\t(.*)$")
      if not target then return end
      syncAnsweredAt[target] = GetTime()
    end
    local added = 0
    for entry in payload:gmatch("[^;]+") do
      local t, v, lo, hi, n = entry:match("^(%d+),(%d+),(%d+),(%d+),(.+)$")
      if t then
        local r = { n = n, v = tonumber(v), lo = tonumber(lo), hi = tonumber(hi), t = tonumber(t) }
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
      if not target then return end
      itemsAnsweredAt[target] = GetTime()
      syncAnsweredAt[target] = GetTime()
    end
    local id, payload = rest:match("^(%d+)\t(.*)$")
    id = tonumber(id)
    if not id then return end
    local added = 0
    for entry in payload:gmatch("[^;]+") do
      local t, v, lo, hi, w, b, n = entry:match("^(%d+),(%d+),(%d+),(%d+),(%d+),([^,]*),(.+)$")
      if t then
        local r = { n = n, v = tonumber(v), lo = tonumber(lo), hi = tonumber(hi), t = tonumber(t),
                    i = id, b = CleanBracket(b) }
        if tonumber(w) > 0 then r.w = tonumber(w) end
        local rec, changed = AddRoll(r)
        if rec then
          heard[rec] = true
          if (r.w or 0) >= (rec.w or 0) then heardItem[rec] = true end
        end
        if changed then added = added + 1 end
      end
    end
    if added > 0 then CC.NotifyChanged() end
  elseif kind == "V" then
    knowsItems[sender] = (tonumber(rest) or 0) >= 2
  elseif kind == "Q" then
    local since = tonumber(rest)
    if since then AnswerSync(sender, since) end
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
  "%s se adjudicó a %s por %s. ¡Enhorabuena!",
  "%s a été attribué à %s pour %s. Félicitations !",
  "%s è stato assegnato a %s per %s. Complimenti!",
  "%s을(를) %s님에게 %s에 분배했습니다. 축하합니다!",
  "%s foi entregue a %s por %s. Parabéns!",
  "%s достаётся %s за %s. Поздравляю!",
  "%s 分配給 %s，價格 %s。恭喜！",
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

local AWARD_WINDOW = 3600  -- an award belongs to a roll at most this many seconds older
local awardedRoll  = {}    -- Gargul award checksum -> roll record

local function SetWon(r, won)
  if Won(r) == won then return end
  r.w = (r.w or 0) + 1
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
    if r.i == id and Won(r) == won and r.t <= at + 60 and at - r.t <= AWARD_WINDOW and SamePlayer(r.n, name) then
      if not best or r.t > best.t + 120 or (math.abs(r.t - best.t) <= 120 and r.v > best.v) then best = r end
    end
  end
  return best
end

-- The same award can reach us twice: from our own Gargul and from the chat announcement.
local AWARD_ECHO = 30     -- seconds within which the two are the same award
local recentAwards = {}   -- { id, name, at, chat, roll }

local function TakeEcho(id, name, fromChat)
  local now = GetTime()
  for i = #recentAwards, 1, -1 do
    local a = recentAwards[i]
    if now - a.at > AWARD_ECHO then
      table.remove(recentAwards, i)
    elseif a.id == id and a.chat ~= fromChat and SamePlayer(a.name, name) then
      return table.remove(recentAwards, i)
    end
  end
end

local function HandleAward(award, fromChat)
  local id, name, key = tonumber(award.itemID), award.awardedTo, award.checksum
  if not id or type(name) ~= "string" then return end
  if key and awardedRoll[key] then return end
  local echo = TakeEcho(id, name, fromChat)
  if echo then
    if key then awardedRoll[key] = echo.roll end
    return
  end
  local r = FindAwardRoll(award, false)
  recentAwards[#recentAwards + 1] = { id = id, name = name, at = GetTime(), chat = fromChat, roll = r }
  if not r then return end
  if key then awardedRoll[key] = r end
  SetWon(r, true)
end

local function OnAwarded(_, award)
  if type(award) ~= "table" or not db then return end
  HandleAward(award, false)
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
      HandleAward({ itemID = id, awardedTo = name, timestamp = GetServerTime() }, true)
      return
    end
  end
end

local function OnUnawarded(_, award)
  if type(award) ~= "table" or not db then return end
  local key = award.checksum
  local r = (key and awardedRoll[key]) or FindAwardRoll(award, true)
  if key then awardedRoll[key] = nil end
  if r then SetWon(r, false) end
end

local function OnAwardEdited(_, award)
  if type(award) ~= "table" or not db then return end
  local old = award.checksum and awardedRoll[award.checksum]
  if old then
    if type(award.awardedTo) == "string" and SamePlayer(old.n, award.awardedTo) then return end
    awardedRoll[award.checksum] = nil
    SetWon(old, false)
  end
  OnAwarded(nil, award)
end

local function HookGargul()
  local events = type(Gargul) == "table" and Gargul.Events
  if type(events) ~= "table" or type(events.register) ~= "function" then return end
  pcall(events.register, events, "GuildCheckAwarded", "GL.ITEM_AWARDED", OnAwarded)
  pcall(events.register, events, "GuildCheckUnawarded", "GL.ITEM_UNAWARDED", OnUnawarded)
  pcall(events.register, events, "GuildCheckAwardEdited", "GL.ITEM_AWARD_EDITED", OnAwardEdited)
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
local function OnSystemMessage(msg)
  if not msg or IsSecret(msg) then return end
  local name, v, lo, hi = msg:match(ROLL_PATTERN)
  if not name then return end
  local r = { n = CC.FullName(name), v = tonumber(v), lo = tonumber(lo), hi = tonumber(hi), t = GetServerTime() }
  if not r.n or not r.v then return end

  local rollOff = CurrentRollOff()
  if rollOff then
    r.i = tonumber(rollOff.itemID)
    r.b = BracketFor(rollOff, r.lo, r.hi)
  else
    TrackRound(r) -- Gargul announces its own winners
  end

  if db.settings.guildOnly and not CC.IsGuildie(r.n, name) then return end
  local rec, changed = AddRoll(r)
  if changed then
    QueueLive(rec)
    CC.NotifyChanged()
  end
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

-- Gargul roll-offs and fun rolls (every other /roll) are kept fully apart.
local function Counts(r, fun)
  if r.i then
    -- Item rolls count whatever the bracket (MS 1-100, OS 1-99, ...), except silly ranges like 1-2.
    return not fun and r.hi - r.lo >= 50
  end
  return fun and r.hi > r.lo and (not db.settings.standardOnly or (r.lo == 1 and r.hi == 100)) or false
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
  local out = {}
  for _, e in ipairs(list) do
    e.avg = e.sum / e.count
    if e.count >= (s.minRolls or 1) then out[#out + 1] = e end
  end
  table.sort(out, function(a, b)
    local x, y = a[sortKey], b[sortKey]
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
    if r.i and r.t >= cutoff and r.hi - r.lo >= 50 then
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
  for _, e in ipairs(list) do e.avg = e.sum / e.count end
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
    if item then counts = r.i == item else counts = Counts(r, fun) and (not player or r.n == player) end
    if counts and r.t >= cutoff then list[#list + 1] = r end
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
      send(string.format("%d. %s - %d item%s won (average score %.1f)", i, CC.DisplayName(e.name),
        e.won, e.won == 1 and "" or "s", e.avg), chan)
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
  elseif cmd == "sync" then
    CC.RequestSync(true)
  elseif cmd == "announce" then
    CC.Announce(arg ~= "" and arg or nil)
  elseif cmd == "guildonly" then
    s.guildOnly = not s.guildOnly
    Print("Record guild members only: " .. OnOff(s.guildOnly))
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
    print("  /gc sync - ask guildmates for all the rolls they have")
    print("  /gc min <n> - hide players with fewer than n rolls")
    print("  /gc guildonly - toggle recording only guild members (" .. OnOff(s.guildOnly) .. ")")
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
    for k, v in pairs(defaults) do
      if db.settings[k] == nil then db.settings[k] = v end
    end
    db.settings.source = nil -- replaced by the Fun rolls tab
    CC.db = db
    RebuildIndex()
    C_ChatInfo.RegisterAddonMessagePrefix(PREFIX)
  elseif event == "PLAYER_LOGIN" then
    myName = CC.FullName(UnitName("player"))
    RequestRoster()
    HookGargul()
    C_Timer.After(15, function() if IsInGuild() then CC.RequestSync(false) end end)
  elseif event == "GUILD_ROSTER_UPDATE" or event == "PLAYER_GUILD_UPDATE" then
    RefreshRoster()
    CC.NotifyChanged() -- class colors
  elseif event == "GET_ITEM_INFO_RECEIVED" then
    if itemRequested[...] then CC.NotifyChanged() end
  elseif event == "CHAT_MSG_SYSTEM" then
    if db then OnSystemMessage(...) end
  elseif event == "CHAT_MSG_ADDON" then
    if db then OnAddonMessage(...) end
  elseif GROUP_CHAT[event] then
    if db then OnGroupChat(...) end
  end
end)
