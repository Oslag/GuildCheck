-- Tests for Guild Check. Run from the repository: lua5.1 tests/run.lua
package.path = ((arg[0] or ""):match("^(.*)/[^/]*$") or ".") .. "/?.lua;" .. package.path
local World = require("wow")

local RAID = { "Lee Root", "Ann Oak", "Bo Elm", "Cy Ash" }
local SILENT = { announce = false }
local tests, only = {}, arg[1]
local function Test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end
local function Equal(got, want, what)
  if got ~= want then error((what and what .. ": " or "") .. "expected [" .. tostring(want) .. "], got [" .. tostring(got) .. "]", 0) end
end
local function NewWorld(seed, opts)
  opts = opts or {}
  opts.seed, opts.raid, opts.guild = seed or 1, opts.raid or RAID, opts.guild or RAID
  return World.New(opts)
end
-- One finished roll-off: Ann 77, Bo 42
local function RollOff(w, lm, id, opts)
  w:StartRollOff(lm, id, 20, opts); w:Advance(3)
  w:Roll("Ann Oak", 77); w:Roll("Bo Elm", 42); w:Advance(8)
  w:StopRollOff(lm, opts); w:Advance(4)
end

Test("a normal roll-off: one winner, same list for everyone", function()
  local w = NewWorld()
  local all = { w:Login("Lee Root", { gargul = true }), w:Login("Ann Oak", { gargul = true }), w:Login("Bo Elm") }
  w:Advance(30)
  RollOff(w, all[1], 5001)
  w:Award(all[1], 5001, "Ann Oak"); w:Loot("Ann Oak", 5001); w:Advance(40)
  for _, c in ipairs(all) do Equal(World.Summary(c), "Ann Oak:1/1 Bo Elm:1/0", c.name) end
end)

Test("a win isn't counted twice when a guildie's message beats Gargul's", function()
  for seed = 1, 60 do
    local w = NewWorld(seed)
    local lm, bo = w:Login("Lee Root", { gargul = true }), w:Login("Bo Elm", { gargul = true })
    w:Advance(30)
    w:StartRollOff(lm, 5001, 20, SILENT); w:Advance(3); w:Roll("Lee Root", 77); w:Roll("Bo Elm", 42); w:Advance(8)
    w:StopRollOff(lm, SILENT); w:Advance(4)
    w:Award(lm, 5001, "Lee Root", SILENT); w:Advance(40)
    Equal(World.Summary(bo), "Bo Elm:1/0 Lee Root:1/1", "seed " .. seed)
  end
end)

Test("an item that is looted first and awarded after a reload counts once", function()
  local w = NewWorld()
  local lm, bo = w:Login("Lee Root", { gargul = true }), w:Login("Bo Elm")
  w:Advance(30); RollOff(w, lm, 5001)
  w:Loot("Ann Oak", 5001); w:Advance(40)
  bo = w:Reload(bo); w:Advance(20)
  w:Award(lm, 5001, "Ann Oak"); w:Advance(40)
  Equal(World.Summary(bo), "Ann Oak:1/1 Bo Elm:1/0")
end)

Test("two copies of an item for the same player are two wins", function()
  local w = NewWorld()
  local lm, bo = w:Login("Lee Root", { gargul = true }), w:Login("Bo Elm", { gargul = true })
  w:Advance(30); RollOff(w, lm, 5001)
  w:Award(lm, 5001, "Ann Oak"); w:Advance(2); w:Award(lm, 5001, "Ann Oak"); w:Advance(20)
  w.rollOff = nil
  w:Award(lm, 5002, "Cy Ash"); w:Advance(2); w:Award(lm, 5002, "Cy Ash"); w:Advance(40)
  for _, c in ipairs({ lm, bo }) do Equal(World.Summary(c), "Ann Oak:1/2 Bo Elm:1/0 Cy Ash:0/2", c.name) end
end)

Test("changing an award after a reload takes the win from the old winner", function()
  local w = NewWorld()
  local lm, bo = w:Login("Lee Root", { gargul = true }), w:Login("Bo Elm")
  w:Advance(30); RollOff(w, lm, 5001)
  local award = w:Award(lm, 5001, "Ann Oak"); w:Advance(20)
  lm = w:Reload(lm); w:Advance(20)
  w:EditAward(lm, award, "Bo Elm"); w:Advance(40)
  for _, c in ipairs({ lm, bo }) do Equal(World.Summary(c), "Ann Oak:1/0 Bo Elm:1/1", c.name) end
end)

Test("changing an older award to someone who didn't roll", function()
  for _, announce in ipairs({ true, false }) do
    for _, wait in ipairs({ 30, 300 }) do
      local w, o = NewWorld(), { announce = announce }
      local lm, bo = w:Login("Lee Root", { gargul = true }), w:Login("Bo Elm", { gargul = not announce })
      w:Advance(30); RollOff(w, lm, 5001, o)
      local award = w:Award(lm, 5001, "Ann Oak", o); w:Advance(wait)
      w:EditAward(lm, award, "Cy Ash", o); w:Advance(40)
      for _, c in ipairs({ lm, bo }) do
        Equal(World.Summary(c), "Ann Oak:1/0 Bo Elm:1/0 Cy Ash:0/1", c.name .. (announce and "" or ", chat messages off") .. ", after " .. wait .. " s")
      end
    end
  end
end)

Test("undoing an award, also after a reload", function()
  local w = NewWorld()
  local lm = w:Login("Lee Root", { gargul = true })
  w:Advance(30); RollOff(w, lm, 5001)
  local award = w:Award(lm, 5001, "Ann Oak"); w:Advance(20)
  lm = w:Reload(lm); w:Advance(20)
  w:UndoAward(lm, award); w:Advance(20)
  Equal(World.Summary(lm), "Ann Oak:1/0 Bo Elm:1/0")
end)

Test("an award during a boss fight, when addons can't send anything", function()
  local w = NewWorld()
  local all = { w:Login("Lee Root", { gargul = true }), w:Login("Ann Oak", { gargul = true }), w:Login("Bo Elm") }
  w:Advance(30); RollOff(w, all[1], 5001)
  w:Lockdown(60)
  local award = w:Award(all[1], 5001, "Ann Oak"); w:Advance(5)
  w:EditAward(all[1], award, "Cy Ash"); w:Advance(120)
  for _, c in ipairs(all) do Equal(World.Summary(c), "Ann Oak:1/0 Bo Elm:1/0 Cy Ash:0/1", c.name) end
end)

Test("a win still reaches the guild if the loot master logs out right away", function()
  local w = NewWorld()
  local lm, bo = w:Login("Lee Root", { gargul = true }), w:Login("Bo Elm")
  w:Advance(30); RollOff(w, lm, 5001, SILENT); w:Advance(20)
  w:Award(lm, 5001, "Ann Oak", SILENT); w:Advance(0.2)
  lm = w:Reload(lm); w:Advance(60)
  Equal(World.Summary(bo), World.Summary(lm)); assert(World.Summary(bo):find("Ann Oak:%d/1"), World.Summary(bo))
end)

Test("nothing is sent twice after logging in again", function()
  local w = NewWorld()
  local lm = w:Login("Lee Root", { gargul = true }); w:Login("Bo Elm")
  w:Advance(30); RollOff(w, lm, 5001); w:Award(lm, 5001, "Ann Oak"); w:Advance(60)
  lm = w:Reload(lm)
  local sent = {}
  w.onSend = function(c, msg) if c == lm then sent[#sent + 1] = msg:sub(1, 1) end end
  w:Advance(60)
  Equal(table.concat(sent), "VQ")
end)

Test("one player, one line, however the game writes the name", function()
  for _, style in ipairs({ "%s %s", "%s-%s", "%s %s-ClassicBetaPvP2", "%s-%s-ClassicBetaPvP2" }) do
    local guild = {}
    for i, n in ipairs(RAID) do guild[i] = style:format(n:match("(%S+) (%S+)")) end
    local w = NewWorld(1, { guild = guild })
    local bo = w:Login("Bo Elm"); w:Advance(30)
    for i, n in ipairs({ "Ann Oak", "Ann-Oak", "Ann-Oak-ClassicBetaPvP2", "Ann" }) do w:Roll(n, 50 + i); w:Advance(20) end
    Equal(World.Summary(bo, true), "Ann Oak:4/0", "guild list written as " .. style)
  end
end)

Test("names saved by 1.7.0 are merged into one line", function()
  local w = NewWorld()
  local t = w:ServerTime() - 1000
  local bo = w:Login("Bo Elm", { saved = { rolls = {
    { n = "Ann Oak", v = 10, lo = 1, hi = 100, t = t }, { n = "Ann-Oak", v = 20, lo = 1, hi = 100, t = t + 100 },
    { n = "Ann-Oak-ClassicBetaPvP2", v = 30, lo = 1, hi = 100, t = t + 200 }, { n = "Ann Oak", v = 30, lo = 1, hi = 100, t = t + 201 },
  } } })
  Equal(World.Summary(bo, true), "Ann Oak:3/0")
end)

Test("rolls you missed arrive even if a new roll comes in right after login", function()
  local w = NewWorld()
  local ann, bo = w:Login("Ann Oak"), w:Login("Bo Elm")
  w:Advance(30); w:Roll("Ann Oak", 50); w:Advance(20)
  local saved = w:Logout(bo); w:Advance(86400)
  for i = 1, 5 do w:Roll("Ann Oak", 10 + i); w:Advance(20) end
  w:Advance(86400)
  bo = w:Login("Bo Elm", { saved = saved }); w:Advance(5); w:Roll("Ann Oak", 33); w:Advance(120)
  Equal(bo.CC.TotalRolls(), ann.CC.TotalRolls())
end)

Test("rolls you missed arrive even if nobody was online the first time you looked", function()
  local w = NewWorld()
  local ann, bo = w:Login("Ann Oak"), w:Login("Bo Elm")
  w:Advance(30); w:Roll("Ann Oak", 50); w:Advance(20)
  local savedBo = w:Logout(bo); w:Advance(86400)
  for i = 1, 5 do w:Roll("Ann Oak", 10 + i); w:Advance(20) end
  local savedAnn = w:Logout(ann); w:Advance(10 * 3600)
  bo = w:Login("Bo Elm", { saved = savedBo }); w:Advance(30); w:Roll("Bo Elm", 99); w:Advance(60)
  savedBo = w:Logout(bo); w:Advance(8 * 3600)
  ann = w:Login("Ann Oak", { saved = savedAnn }); w:Advance(60)
  bo = w:Login("Bo Elm", { saved = savedBo }); w:Advance(120)
  Equal(bo.CC.TotalRolls(), 7)
end)

Test("only one guildie answers a request", function()
  local w = NewWorld()
  for _, n in ipairs({ "Lee Root", "Ann Oak", "Cy Ash" }) do w:Login(n) end
  w.senderName = function(n) return (n:gsub(" ", "-")) end
  w:Advance(30)
  for i = 1, 20 do w:Roll("Ann Oak", i); w:Advance(15) end
  local answers = {}
  w.onSend = function(c, msg) if msg:match("^[SJ]\t") then answers[c.name] = true end end
  local bo = w:Login("Bo Elm"); w:Advance(120)
  local n = 0
  for _ in pairs(answers) do n = n + 1 end
  Equal(n, 1); Equal(bo.CC.TotalRolls(), 20)
end)

Test("awards announced in every language Gargul has", function()
  for _, text in ipairs({
    "%s was awarded to %s. Congrats!", "%s was awarded to %s for 10 points. Congrats!", "%s was awarded to %s for 5g. Congrats! Ann Oak now has +2",
    "%s wurde an %s vergeben. Glückwunsch!", "%s wurde an %s vergeben, für 10 Punkte. Glückwunsch!",
    "%s 已分配给 %s。恭喜！", "%s 已分配给 %s，花费 10 积分。恭喜！", "%s 已分配给 %s，价格 5g。恭喜！",
    "%s se adjudicó a %s. ¡Enhorabuena!", "%s se adjudicó a %s por 10 puntos. ¡Enhorabuena!",
    "%s a été attribué à %s. Félicitations !", "%s a été attribué à %s pour 10 points. Félicitations !",
    "%s è stato assegnato a %s. Complimenti!", "%s è stato assegnato a %s per 10 punti. Complimenti!",
    "%s을(를) %s님에게 분배했습니다. 축하합니다!", "%s을(를) %s님에게 10포인트에 분배했습니다. 축하합니다!",
    "%s foi entregue a %s. Parabéns!", "%s foi entregue a %s por 10 pontos. Parabéns!",
    "%s достаётся %s. Поздравляю!", "%s достаётся %s за 10 очк. Поздравляю!",
    "%s 分配給 %s。恭喜！", "%s 分配給 %s，花費 10 點。恭喜！", "%s 分配給 %s，價格 5g。恭喜！",
  }) do
    local w = NewWorld()
    local bo = w:Login("Bo Elm"); w:Advance(30)
    w:ToRaid("CHAT_MSG_RAID", "{rt3} Gargul : " .. text:format(World.Link(5001), "Ann Oak"), "Lee Root"); w:Advance(20)
    Equal(World.Summary(bo), "Ann Oak:0/1", text)
  end
end)

Test("a roll for fun after the award isn't tied to the item", function()
  local w = NewWorld()
  local lm, bo = w:Login("Lee Root", { gargul = true, guildcheck = false }), w:Login("Bo Elm")
  w:Advance(30); w:StartRollOff(lm, 5001, 30); w:Advance(3); w:Roll("Ann Oak", 77); w:Advance(3)
  w:StopRollOff(lm, SILENT); w:Award(lm, 5001, "Ann Oak"); w:Advance(5); w:Roll("Ann Oak", 12); w:Advance(20)
  Equal(World.Summary(bo), "Ann Oak:1/1"); Equal(World.Summary(bo, true), "Ann Oak:1/0")
end)

Test("the winner message ignores bystanders", function()
  local w = NewWorld()
  local bo = w:Login("Bo Elm"); w:Advance(30)
  w:Roll("Ann Oak", 44); w:Roll("Bo Elm", 30); w:ToRaid("CHAT_MSG_SYSTEM", "Random Guy rolls 99 (1-100)"); w:Advance(20)
  local said = bo.printed[#bo.printed]
  assert(said:find("2 players", 1, true) and said:find("Ann Oak", 1, true) and not said:find("Random Guy", 1, true), said)
end)

Test("winners without a roll don't get a score of 0", function()
  local w = NewWorld()
  local lm = w:Login("Lee Root", { gargul = true }); w:Advance(30); RollOff(w, lm, 5001)
  w:Award(lm, 5001, "Cy Ash"); w:Advance(30)
  lm.CC.Announce("score")
  assert(not table.concat(lm.said, "\n"):find("Cy Ash", 1, true), "announced with a score")
  Equal(lm.CC.GetBoard("low", true)[1].name, "Bo Elm", "lowest roll first")
  lm.said = {}; lm.CC.Announce("wins")
  assert(table.concat(lm.said, "\n"):find("Cy Ash - 1 item won", 1, true), "missing from the winners")
end)

Test("/gc min hides everyone below the minimum", function()
  local w = NewWorld()
  local lm = w:Login("Lee Root", { gargul = true }); w:Advance(30); RollOff(w, lm, 5001)
  w:Award(lm, 5001, "Cy Ash"); w:Advance(30)
  Equal(World.Summary(lm), "Ann Oak:1/0 Bo Elm:1/0 Cy Ash:0/1")
  lm.env.SlashCmdList.GUILDCHECK("min 2")
  Equal(World.Summary(lm), "")
end)

Test("a 1-50 bracket counts like any other", function()
  local w = NewWorld()
  local lm = w:Login("Lee Root", { gargul = true }); w:Advance(30)
  w:StartRollOff(lm, 5001, 30, { brackets = { { "MS", 1, 100 }, { "TMOG", 1, 50 } } }); w:Advance(3); w:Roll("Ann Oak", 44, 1, 50)
  w:Advance(10); w:StopRollOff(lm); w:Award(lm, 5001, "Ann Oak"); w:Advance(30)
  Equal(World.Summary(lm), "Ann Oak:1/1"); Equal(#lm.CC.GetItems(), 1)
end)

Test("/gc import fills in a missed raid, and only once", function()
  local w = NewWorld()
  local lm = w:Login("Lee Root", { gargul = true, guildcheck = false }); w:Advance(30)
  for i = 1, 4 do RollOff(w, lm, 5000 + i % 2); w:Award(lm, 5000 + i % 2, i < 3 and "Ann Oak" or "Cy Ash"); w:Advance(70) end
  lm = w:Login("Lee Root", { gargul = true, history = lm.gargul.DB.AwardHistory }); w:Advance(30)
  for _ = 1, 2 do lm.env.SlashCmdList.GUILDCHECK("import"); Equal(World.Summary(lm), "Ann Oak:4/2 Bo Elm:4/0 Cy Ash:0/2") end
end)

Test("rolls dated in the future are refused", function()
  local w = NewWorld()
  local ann, bo = w:Login("Ann Oak"), w:Login("Bo Elm"); w:Advance(30)
  ann.env.C_ChatInfo.SendAddonMessage("GuildCheck", "R\t9999999999,50,1,100,Cy Ash", "GUILD"); w:Advance(5)
  Equal(bo.CC.TotalRolls(), 0)
end)

Test("every tab, button and row of the window works", function()
  local w = NewWorld()
  local lm = w:Login("Lee Root", { gargul = true }); w:Advance(30)
  for i = 1, 12 do RollOff(w, lm, 5000 + i); w:Award(lm, 5000 + i, ({ "Ann Oak", "Bo Elm", "Cy Ash" })[i % 3 + 1]); w:Advance(70) end
  for i = 1, 30 do w:Roll("Ann Oak", i); w:Advance(8) end
  local slash = lm.env.SlashCmdList.GUILDCHECK
  slash(""); slash("items"); slash("fun"); slash("status"); slash("help"); slash("guildonly"); slash("guildonly"); slash("alerts"); slash("alerts")
  for _ = 1, 3 do -- three rounds, because what a click does depends on the tab
    for i = 1, #lm.frames do
      local f = lm.frames[i]
      if f.kind == "Button" and f.shown then
        for _, script in ipairs({ "OnEnter", "OnClick", "OnLeave" }) do f:Run(script) end
        w:Advance(1)
      end
    end
    slash("")
    slash("")
  end
end)

local failed = 0
for _, t in ipairs(tests) do
  if not only or t.name:find(only, 1, true) then
    local ok, err = xpcall(t.fn, function(e) return type(e) == "string" and e:find("^%S+%.lua:%d+") and debug.traceback(e, 2) or e end)
    if not ok then failed = failed + 1 end
    print((ok and "ok    " or "FAIL  ") .. t.name .. (ok and "" or "\n      " .. tostring(err)))
  end
end
print(failed == 0 and "All tests passed." or failed .. " failed.")
os.exit(failed == 0 and 0 or 1)
