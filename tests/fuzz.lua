-- Random raid nights: roll-offs, awards, undone and changed awards, reloads and looting, with a mix of
-- raiders who do and don't run Gargul. Afterwards every copy of the addon must show what really happened.
-- Usage: lua5.1 tests/fuzz.lua [nights] [first seed] [verbose]
-- NO_LM=1: the loot master doesn't run Guild Check. OLD=<folder>: half the raiders run the version in that folder.
package.path = ((arg[0] or ""):match("^(.*)/[^/]*$") or ".") .. "/?.lua;" .. package.path
local World = require("wow")

local NAMES = { "Lee Root", "Ann Oak", "Bo Elm", "Cy Ash", "Di Fir", "Ed Yew", "Flo Bay", "Gus Box" }

local function Night(seed, log)
  local guild = {}
  for i = 1, 6 do guild[i] = NAMES[i] end -- the last two raiders are pugs
  local w = World.New({ seed = seed, raid = NAMES, guild = guild })
  w.jitter = 0.4
  if math.random() < 0.5 then -- Forever isn't consistent about names
    local function Spell(name)
      local f, l = name:match("^(%S+) (%S+)$")
      local styles = { name, f .. "-" .. l, f .. "-" .. l .. "-ClassicBetaPvP2", f }
      return styles[math.random(#styles)]
    end
    w.spell, w.senderName = Spell, function(n) return (n:gsub(" ", "-")) end
  end
  local announce = math.random() < 0.6
  local o = { announce = announce }
  local noLM, old = os.getenv("NO_LM") == "1", os.getenv("OLD")
  local function Dir() return old and math.random() < 0.5 and old or nil end
  local lm = w:Login("Lee Root", { gargul = true, guildcheck = not noLM, dir = Dir() })
  local clients = { lm }
  for i = 2, 5 do clients[i] = w:Login(NAMES[i], { gargul = i == 2 or (not announce) or math.random() < 0.5, dir = Dir() }) end
  w:Advance(40)
  local function Say(...) if log then print(("%7.1f "):format(w.now) .. string.format(...)) end end

  local rolls, awards = {}, {} -- the truth
  for _, n in ipairs(NAMES) do rolls[n] = 0 end
  local lastItem, away
  for round = 1, math.random(3, 7) do
    local id = 5000 + math.random(1, 4)
    if id == lastItem then id = id + 10 end
    lastItem = id
    while w:Locked() do w:Advance(5) end
    w:StartRollOff(lm, id, 20, o)
    Say("roll-off %d", id)
    local rolled = {}
    for _, n in ipairs(NAMES) do
      if math.random() < 0.5 then
        w:Advance(math.random() * 2)
        local v = math.random(1, 99)
        w:Roll(n, v, 1, math.random() < 0.7 and 100 or 99)
        rolls[n] = rolls[n] + 1
        rolled[#rolled + 1] = n
        Say("  %s rolls %d", n, v)
      end
    end
    w:Advance(2); w:StopRollOff(lm, o); w:Advance(3 + math.random() * 10)
    local copies = math.random() < 0.25 and 2 or 1
    for _ = 1, copies do
      local winner = (#rolled > 0 and math.random() < 0.9) and rolled[math.random(#rolled)] or NAMES[math.random(#NAMES)]
      if math.random() < 0.15 then
        local seconds = math.random(5, 90)
        w:Lockdown(seconds); Say("  boss fight, %d s without addon chat", seconds)
      end
      Say("  award to %s", winner)
      local a = { award = w:Award(lm, id, winner, o), winner = winner, id = id }
      awards[#awards + 1] = a
      w:Advance(6 + math.random() * 20)
      if math.random() < 0.5 then w:Loot(winner, id); Say("  %s loots", winner); w:Advance(12) end
    end
    local i = math.random(2, #clients)
    if math.random() < 0.3 and not (away and away.i == i) then
      Say("  %s reloads", clients[i].name)
      clients[i] = w:Reload(clients[i]); w:Advance(20)
    end
    if math.random() < 0.2 and not away then -- someone drops out and misses things
      local i = math.random(3, #clients)
      away = { i = i, name = clients[i].name, gargul = clients[i].gargul ~= nil, history = clients[i].gargul and clients[i].gargul.DB.AwardHistory, dir = clients[i].dir, back = round + 1 }
      away.saved = w:Logout(clients[i])
      Say("  %s goes offline", away.name)
    elseif away and round >= away.back then
      clients[away.i] = w:Login(away.name, away); w:Advance(40)
      Say("  %s is back", away.name)
      away = nil
    end
    if math.random() < 0.15 then Say("  loot master reloads"); lm = w:Reload(lm); clients[1] = lm; w:Advance(20) end
    if math.random() < 0.3 then
      local a = awards[#awards]
      if math.random() < 0.5 then
        Say("  undo award to %s", a.winner)
        w:UndoAward(lm, a.award); table.remove(awards)
      else
        local winner = NAMES[math.random(#NAMES)]
        if winner ~= a.winner then
          Say("  change award from %s to %s", a.winner, winner)
          w:EditAward(lm, a.award, winner, o); a.winner = winner
        end
      end
      w:Advance(10 + math.random() * 20)
    end
  end
  if away then clients[away.i] = w:Login(away.name, away) end
  w:Advance(120)

  local wins = {}
  for _, a in ipairs(awards) do wins[a.winner] = (wins[a.winner] or 0) + 1 end
  local truth = {}
  for _, n in ipairs(NAMES) do
    if rolls[n] > 0 or wins[n] then truth[#truth + 1] = ("%s:%d/%d"):format(n, rolls[n], wins[n] or 0) end
  end
  table.sort(truth, function(a, b) return a:lower() < b:lower() end) -- the order World.Summary uses
  truth = table.concat(truth, " ")
  local wrong = {}
  for i, c in ipairs(clients) do
    local got = (noLM and i == 1) and truth or World.Summary(c)
    if got ~= truth then wrong[#wrong + 1] = ("%s%s sees %s"):format(c.name, c.gargul and " (Gargul)" or "", got) end
  end
  return truth, wrong, announce
end

local nights, first, verbose = tonumber(arg[1]) or 300, tonumber(arg[2]) or 1, arg[3]
local bad = 0
for seed = first, first + nights - 1 do
  local truth, wrong, announce = Night(seed, verbose)
  if #wrong > 0 then
    bad = bad + 1
    if bad <= 5 then print(("seed %d (announcements %s): really %s\n  %s"):format(seed, announce and "on" or "off", truth, table.concat(wrong, "\n  "))) end
  end
end
print(("%d of %d random raid nights came out wrong."):format(bad, nights))
os.exit(bad == 0 and 0 or 1)
