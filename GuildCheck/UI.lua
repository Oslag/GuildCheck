-- Guild Check: main window. Flat dark style, drawn with plain textures (no Blizzard art).
local ADDON, ns = ...
local CC = ns.CC

local UI = {}
CC.UI = UI

---------------------------------------------------------------------------
-- Style: change the look here
---------------------------------------------------------------------------
local ACCENT  = { 0.18, 0.82, 0.70 }
local BG      = { 0.055, 0.060, 0.070, 0.97 }
local PANEL   = { 0.085, 0.092, 0.105, 1 }
local CONTROL = { 0.120, 0.130, 0.148, 1 }
local HOVER   = { 0.165, 0.178, 0.200, 1 }
local BORDER  = { 0, 0, 0, 1 }
local EDGE    = { 0.200, 0.215, 0.240, 1 }
local TEXT    = { 0.90, 0.91, 0.93 }
local MUTED   = { 0.52, 0.55, 0.60 }
local GOOD    = { 0.35, 0.90, 0.45 }
local BAD     = { 0.95, 0.35, 0.35 }
local ORANGE  = { 1, 0.55, 0.10 }
local MEDAL   = { { 1, 0.82, 0.20 }, { 0.78, 0.82, 0.90 }, { 0.85, 0.53, 0.25 } }

local ROW_H     = 26
local CONTENT_W = 660
local FRAME_W   = CONTENT_W + 32
local FRAME_H   = 540
local PAD       = 12
local UNKNOWN_ICON = 134400  -- question mark

---------------------------------------------------------------------------
-- Columns
---------------------------------------------------------------------------
local BOARD_COLS = {
  { key = "rank",     label = "#",      width = 34,  nosort = true, justify = "CENTER" },
  { key = "name",     label = "Player", width = 172, justify = "LEFT", asc = true },
  { key = "avg",      label = "Score",  width = 116, bar = true },
  { key = "count",    label = "Rolls",  width = 50 },
  { key = "items",    label = "Items",  width = 50 },
  { key = "won",      label = "Won",    width = 48 },
  { key = "high",     label = "Best",   width = 50 },
  { key = "low",      label = "Worst",  width = 54, asc = true },
  { key = "hundreds", label = "100s",   width = 46 },
  { key = "ones",     label = "1s",     width = 40 },
}

local ITEM_COLS = {
  { key = "item",    label = "Item",    width = 246, justify = "LEFT", icon = true, nosort = true },
  { key = "count",   label = "Rolls",   width = 50, nosort = true },
  { key = "players", label = "Players", width = 60, nosort = true },
  { key = "avg",     label = "Score",   width = 104, bar = true, nosort = true },
  { key = "top",     label = "Top",     width = 46, nosort = true },
  { key = "winner",  label = "Won by",  width = 154, justify = "LEFT", nosort = true },
}

local RECENT_COLS = {
  { key = "when",  label = "When",   width = 108, justify = "LEFT", nosort = true },
  { key = "name",  label = "Player", width = 190, justify = "LEFT", nosort = true },
  { key = "item",  label = "Item",   width = 198, justify = "LEFT", icon = true, nosort = true },
  { key = "roll",  label = "Roll",   width = 50, nosort = true },
  { key = "type",  label = "Type",   width = 62, nosort = true },
  { key = "won",   label = "",       width = 52, nosort = true },
}

-- Fun rolls (anything outside a Gargul roll-off) have no items or winners.
local FUN_COLS = {
  { key = "rank",     label = "#",      width = 34,  nosort = true, justify = "CENTER" },
  { key = "name",     label = "Player", width = 200, justify = "LEFT", asc = true },
  { key = "avg",      label = "Score",  width = 160, bar = true },
  { key = "count",    label = "Rolls",  width = 56 },
  { key = "high",     label = "Best",   width = 56 },
  { key = "low",      label = "Worst",  width = 58, asc = true },
  { key = "hundreds", label = "100s",   width = 50 },
  { key = "ones",     label = "1s",     width = 46 },
}

local FUN_RECENT_COLS = {
  { key = "when",  label = "When",   width = 160, justify = "LEFT", nosort = true },
  { key = "name",  label = "Player", width = 280, justify = "LEFT", nosort = true },
  { key = "roll",  label = "Roll",   width = 100, nosort = true },
  { key = "range", label = "Range",  width = 120, nosort = true },
}

local MAX_CELLS = #BOARD_COLS

local frame, scroll, content, scrollBar, statusText, emptyText
local periodBtn, funBtn, clearBtn, announceBtn, filterCb, guildCb
local tabs, headers, rows = {}, {}, {}
local filter = nil  -- { player = name } or { item = id } while drilled into a list of rolls
local funList = false -- Fun rolls tab: list of rolls instead of scores
local dirty = false

---------------------------------------------------------------------------
-- Building blocks
---------------------------------------------------------------------------
local function Fill(parent, color, layer)
  local t = parent:CreateTexture(nil, layer or "BACKGROUND")
  t:SetColorTexture(color[1], color[2], color[3], color[4] or 1)
  return t
end

-- One physical pixel, whatever the UI scale is.
local function Pixel()
  if PixelUtil and PixelUtil.GetNearestPixelSize then
    return PixelUtil.GetNearestPixelSize(1, UIParent:GetEffectiveScale(), 1)
  end
  return 1
end

local function Border(owner, color, inset)
  local px, i = Pixel(), inset or 0
  local e = {}
  for n = 1, 4 do e[n] = Fill(owner, color, "BORDER") end
  e[1]:SetPoint("TOPLEFT", i, -i);    e[1]:SetPoint("TOPRIGHT", -i, -i);      e[1]:SetHeight(px)
  e[2]:SetPoint("BOTTOMLEFT", i, i);  e[2]:SetPoint("BOTTOMRIGHT", -i, i);    e[2]:SetHeight(px)
  e[3]:SetPoint("TOPLEFT", i, -i);    e[3]:SetPoint("BOTTOMLEFT", i, i);      e[3]:SetWidth(px)
  e[4]:SetPoint("TOPRIGHT", -i, -i);  e[4]:SetPoint("BOTTOMRIGHT", -i, i);    e[4]:SetWidth(px)
  return e
end

local function Tint(textures, color)
  for _, t in ipairs(textures) do t:SetColorTexture(color[1], color[2], color[3], color[4] or 1) end
end

local function Text(parent, size, color, justify)
  local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  if STANDARD_TEXT_FONT then fs:SetFont(STANDARD_TEXT_FONT, size, "") end
  fs:SetShadowColor(0, 0, 0, 0.8)
  fs:SetShadowOffset(1, -1)
  fs:SetTextColor(color[1], color[2], color[3])
  fs:SetJustifyH(justify or "LEFT")
  fs:SetWordWrap(false)
  return fs
end

local function SetCell(fs, text, color)
  color = color or TEXT
  fs:SetText(text)
  fs:SetTextColor(color[1], color[2], color[3])
end

local function Caption(b, text)
  b.caption = text
  b.label:SetText(text)
end

local function FlatButton(parent, text, width, onClick)
  local b = CreateFrame("Button", nil, parent)
  b:SetSize(width, 22)
  b.bg = Fill(b, CONTROL)
  b.bg:SetAllPoints()
  b.edge = Border(b, EDGE)
  b.label = Text(b, 11, TEXT, "CENTER")
  b.label:SetPoint("LEFT", 6, 0)
  b.label:SetPoint("RIGHT", -6, 0)
  Caption(b, text)
  b:SetScript("OnEnter", function(self)
    Tint({ self.bg }, HOVER)
    Tint(self.edge, ACCENT)
  end)
  b:SetScript("OnLeave", function(self)
    Tint({ self.bg }, CONTROL)
    Tint(self.edge, self.accent and ACCENT or EDGE)
  end)
  b:SetScript("OnClick", onClick)
  return b
end

local function FlatCheck(parent, text, width, onClick)
  local b = CreateFrame("Button", nil, parent)
  b:SetSize(width, 20)
  local box = CreateFrame("Frame", nil, b)
  box:SetSize(14, 14)
  box:SetPoint("LEFT", 0, 0)
  Fill(box, CONTROL):SetAllPoints()
  b.edge = Border(box, EDGE)
  b.mark = Fill(box, ACCENT, "ARTWORK")
  b.mark:SetPoint("TOPLEFT", 3, -3)
  b.mark:SetPoint("BOTTOMRIGHT", -3, 3)
  b.label = Text(b, 11, MUTED)
  b.label:SetPoint("LEFT", box, "RIGHT", 7, 0)
  Caption(b, text)
  b:SetScript("OnEnter", function(self) Tint(self.edge, ACCENT); self.label:SetTextColor(TEXT[1], TEXT[2], TEXT[3]) end)
  b:SetScript("OnLeave", function(self) Tint(self.edge, EDGE); self.label:SetTextColor(MUTED[1], MUTED[2], MUTED[3]) end)
  b:SetScript("OnClick", onClick)
  return b
end

---------------------------------------------------------------------------
-- Names and items
---------------------------------------------------------------------------
local function ClassColor(name)
  local class = CC.ClassOf(name)
  local c = class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[class]
  if c then return { c.r, c.g, c.b } end
  return TEXT
end

local function ColoredName(name)
  local c = ClassColor(name)
  return string.format("|cff%02x%02x%02x%s|r", c[1] * 255, c[2] * 255, c[3] * 255, CC.DisplayName(name))
end

-- Item name in its quality color, without the [brackets].
local function ItemText(id)
  local link, icon = CC.ItemInfo(id)
  return (link:gsub("|h%[(.-)%]|h", "|h%1|h")), icon or UNKNOWN_ICON
end

---------------------------------------------------------------------------
-- Rows
---------------------------------------------------------------------------
local function SetView(view, newFilter, asList)
  CC.db.settings.view = view
  filter = newFilter
  funList = asList or false
  scrollBar:SetValue(0)
  UI.Refresh()
end

local function RowEnter(self)
  self.hover:Show()
  local e = self.entry
  if not e then return end
  local a = ACCENT
  GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
  local itemID = e.item or e.i
  if itemID then
    GameTooltip:SetHyperlink("item:" .. itemID)
    if e.t then GameTooltip:AddLine("Rolled " .. date("%A %d %B %Y, %H:%M:%S", e.t), a[1], a[2], a[3]) end
    if e.item then GameTooltip:AddLine("Click to see who rolled", a[1], a[2], a[3]) end
  elseif e.avg then
    GameTooltip:AddLine(ColoredName(e.name))
    GameTooltip:AddDoubleLine("Average score", string.format("%.2f", e.avg), 1, 1, 1, 1, 1, 1)
    GameTooltip:AddDoubleLine("Rolls", e.count, 1, 1, 1, 1, 1, 1)
    GameTooltip:AddDoubleLine("Different items rolled on", e.items, 1, 1, 1, 1, 1, 1)
    GameTooltip:AddDoubleLine("Items won", e.won, 1, 1, 1, 1, 1, 1)
    GameTooltip:AddDoubleLine("Last rolled", date("%a %d %b %H:%M", e.last), 1, 1, 1, 1, 1, 1)
    GameTooltip:AddLine("Click to see their rolls", a[1], a[2], a[3])
  else
    GameTooltip:AddLine(ColoredName(e.n))
    GameTooltip:AddLine(date("%A %d %B %Y, %H:%M:%S", e.t), 1, 1, 1)
  end
  GameTooltip:Show()
end

local function RowLeave(self)
  self.hover:Hide()
  GameTooltip:Hide()
end

local function RowClick(self)
  local e = self.entry
  if not e then return end
  local itemID = e.item or e.i
  if itemID and IsModifiedClick() then
    HandleModifiedItemClick((CC.ItemInfo(itemID))) -- shift-click links the item in chat
  elseif e.item then
    SetView("recent", { item = e.item })
  elseif e.avg then
    if CC.db.settings.view == "fun" then
      SetView("fun", { player = e.name }, true)
    else
      SetView("recent", { player = e.name })
    end
  end
end

local function GetRow(i)
  local row = rows[i]
  if row then return row end
  row = CreateFrame("Button", nil, content)
  row:SetSize(CONTENT_W, ROW_H)
  row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
  if i % 2 == 0 then Fill(row, { 1, 1, 1, 0.025 }):SetAllPoints() end
  row.mine = Fill(row, { ACCENT[1], ACCENT[2], ACCENT[3], 0.08 }, "BORDER")
  row.mine:SetAllPoints()
  row.strip = Fill(row, ACCENT, "ARTWORK")
  row.strip:SetPoint("TOPLEFT", 0, 0)
  row.strip:SetPoint("BOTTOMLEFT", 0, 0)
  row.strip:SetWidth(2)
  row.hover = Fill(row, { 1, 1, 1, 0.06 }, "BORDER")
  row.hover:SetAllPoints()
  row.hover:Hide()

  row.barBg = Fill(row, { 1, 1, 1, 0.06 }, "ARTWORK")
  row.barBg:SetHeight(6)
  row.bar = Fill(row, ACCENT, "OVERLAY")
  row.bar:SetHeight(6)
  row.bar:SetPoint("LEFT", row.barBg, "LEFT", 0, 0)

  row.iconBg = Fill(row, BORDER, "ARTWORK")
  row.iconBg:SetSize(20, 20)
  row.icon = row:CreateTexture(nil, "OVERLAY")
  row.icon:SetSize(18, 18)
  row.icon:SetPoint("CENTER", row.iconBg, "CENTER", 0, 0)
  row.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92) -- crop Blizzard's rounded icon edge

  row.cells = {}
  for c = 1, MAX_CELLS do row.cells[c] = Text(row, 12, TEXT) end
  row:SetScript("OnClick", RowClick)
  row:SetScript("OnEnter", RowEnter)
  row:SetScript("OnLeave", RowLeave)
  rows[i] = row
  return row
end

local BAR_NUMBER_W = 36  -- room for "100.0" left of the bar

local function LayoutRow(row, cols)
  if row.layout == cols then return end
  row.layout = cols
  local x = 0
  row.barBg:Hide(); row.bar:Hide(); row.barWidth = nil
  for i, fs in ipairs(row.cells) do
    local col = cols[i]
    fs:ClearAllPoints()
    if col then
      local left, width = x + 8, col.width - 12
      if col.icon then
        row.iconBg:ClearAllPoints()
        row.iconBg:SetPoint("LEFT", row, "LEFT", left, 0)
        left, width = left + 27, width - 27
      elseif col.bar then
        row.barBg:ClearAllPoints()
        row.barBg:SetPoint("LEFT", row, "LEFT", left + BAR_NUMBER_W + 6, 0)
        row.barWidth = width - BAR_NUMBER_W - 6
        row.barBg:SetWidth(row.barWidth)
        row.barBg:Show(); row.bar:Show()
        width = BAR_NUMBER_W
      end
      fs:SetPoint("LEFT", row, "LEFT", left, 0)
      fs:SetWidth(width)
      fs:SetJustifyH(col.justify or "RIGHT")
      fs:Show()
      x = x + col.width
    else
      fs:Hide()
    end
  end
end

local function StartRow(i, entry, cols, isMe)
  local row = GetRow(i)
  LayoutRow(row, cols)
  row.entry = entry
  row.mine:SetShown(isMe)
  row.strip:SetShown(isMe)
  row.icon:Hide()
  row.iconBg:Hide()
  row:Show()
  return row, row.cells
end

local function SetIcon(row, icon)
  row.icon:SetTexture(icon)
  row.icon:Show()
  row.iconBg:Show()
end

-- Bar runs from red (low) through yellow to the accent color (high).
local function SetScore(row, fs, avg)
  SetCell(fs, string.format("%.1f", avg))
  local p = math.max(0, math.min(1, avg / 100))
  row.bar:SetWidth(math.max(1, row.barWidth * p))
  local r, g, b
  if p < 0.5 then
    local k = p / 0.5
    r, g, b = 0.90, 0.35 + 0.40 * k, 0.30
  else
    local k = math.min(1, (p - 0.5) / 0.25)
    r, g, b = 0.90 + (ACCENT[1] - 0.90) * k, 0.75 + (ACCENT[2] - 0.75) * k, 0.30 + (ACCENT[3] - 0.30) * k
  end
  row.bar:SetColorTexture(r, g, b, 1)
end

local function SetCount(fs, n, color)
  if n > 0 then SetCell(fs, n, color) else SetCell(fs, "-", MUTED) end
end

---------------------------------------------------------------------------
-- Column headers
---------------------------------------------------------------------------
local function HeaderClick(self)
  local col = self.col
  if not col or col.nosort then return end
  local s = CC.db.settings
  if s.sortKey == col.key then
    s.sortAsc = not s.sortAsc
  else
    s.sortKey = col.key
    s.sortAsc = col.asc or false
  end
  UI.Refresh()
end

local function GetHeader(i)
  local h = headers[i]
  if h then return h end
  h = CreateFrame("Button", nil, frame)
  h:SetHeight(22)
  h.label = Text(h, 11, MUTED)
  h.label:SetPoint("LEFT", 8, 0)
  h.label:SetPoint("RIGHT", -4, 0)
  h.line = Fill(h, ACCENT, "ARTWORK")
  h.line:SetPoint("BOTTOMLEFT", 6, 0)
  h.line:SetPoint("BOTTOMRIGHT", -2, 0)
  h.line:SetHeight(2)
  h:SetScript("OnClick", HeaderClick)
  h:SetScript("OnEnter", function(self)
    if self.col and not self.col.nosort then self.label:SetTextColor(TEXT[1], TEXT[2], TEXT[3]) end
  end)
  h:SetScript("OnLeave", function(self)
    local c = self.sorted and ACCENT or MUTED
    self.label:SetTextColor(c[1], c[2], c[3])
  end)
  headers[i] = h
  return h
end

local function LayoutHeaders(cols, sortKey)
  local x = PAD
  for i, col in ipairs(cols) do
    local h = GetHeader(i)
    h.col = col
    h.sorted = sortKey ~= nil and col.key == sortKey
    h:ClearAllPoints()
    h:SetPoint("TOPLEFT", frame, "TOPLEFT", x, -78)
    h:SetWidth(col.width)
    h.label:SetJustifyH((col.bar and "LEFT") or col.justify or "RIGHT")
    SetCell(h.label, col.label, h.sorted and ACCENT or MUTED)
    h.line:SetShown(h.sorted)
    h:Show()
    x = x + col.width
  end
  for i = #cols + 1, #headers do headers[i]:Hide() end
end

---------------------------------------------------------------------------
-- Refresh
---------------------------------------------------------------------------
local function DrawBoard(data, cols, me, s)
  local ranked = not s.sortAsc and (s.sortKey == "avg" or s.sortKey == "won")
  for i, e in ipairs(data) do
    local row, c = StartRow(i, e, cols, e.name == me)
    SetCell(c[1], i, ranked and MEDAL[i] or MUTED)
    SetCell(c[2], CC.DisplayName(e.name), ClassColor(e.name))
    SetScore(row, c[3], e.avg)
    if e.count == 0 then SetCell(c[3], "-", MUTED) end -- won something, but no roll recorded
    SetCount(c[4], e.count)
    SetCount(c[5], e.items)
    SetCount(c[6], e.won, GOOD)
    SetCount(c[7], e.high)
    SetCount(c[8], e.low)
    SetCount(c[9], e.hundreds, ORANGE)
    SetCount(c[10], e.ones, BAD)
  end
end

local function DrawFunBoard(data, cols, me, ranked)
  for i, e in ipairs(data) do
    local row, c = StartRow(i, e, cols, e.name == me)
    SetCell(c[1], i, ranked and MEDAL[i] or MUTED)
    SetCell(c[2], CC.DisplayName(e.name), ClassColor(e.name))
    SetScore(row, c[3], e.avg)
    SetCell(c[4], e.count)
    SetCell(c[5], e.high)
    SetCell(c[6], e.low)
    SetCount(c[7], e.hundreds, ORANGE)
    SetCount(c[8], e.ones, BAD)
  end
end

local function DrawFunRolls(data, cols, me)
  for i, r in ipairs(data) do
    local _, c = StartRow(i, r, cols, r.n == me)
    SetCell(c[1], date("%d %b  %H:%M", r.t), MUTED)
    SetCell(c[2], CC.DisplayName(r.n), ClassColor(r.n))
    SetCell(c[3], r.v, (r.v == r.hi and ORANGE) or (r.v == r.lo and BAD) or TEXT)
    SetCell(c[4], r.lo .. "-" .. r.hi, MUTED)
  end
end

local function DrawItems(data, cols)
  for i, e in ipairs(data) do
    local row, c = StartRow(i, e, cols, false)
    local text, icon = ItemText(e.item)
    SetIcon(row, icon)
    SetCell(c[1], text)
    SetCount(c[2], e.count)
    SetCount(c[3], e.players)
    SetScore(row, c[4], e.avg)
    if e.count == 0 then SetCell(c[4], "-", MUTED) end
    SetCount(c[5], e.top)
    if e.winner then
      local more = e.wins > 1 and ("  +" .. (e.wins - 1)) or ""
      SetCell(c[6], ColoredName(e.winner.n) .. "  " .. (CC.NoRoll(e.winner) and "no roll" or e.winner.v) .. more, MUTED)
    else
      SetCell(c[6], "-", MUTED)
    end
  end
end

local function DrawRolls(data, cols, me)
  for i, r in ipairs(data) do
    local row, c = StartRow(i, r, cols, r.n == me)
    SetCell(c[1], date("%d %b  %H:%M", r.t), MUTED)
    SetCell(c[2], CC.DisplayName(r.n), ClassColor(r.n))
    if r.i then
      local text, icon = ItemText(r.i)
      SetIcon(row, icon)
      SetCell(c[3], text)
    else
      SetCell(c[3], "-", MUTED)
    end
    if CC.NoRoll(r) then
      SetCell(c[4], "-", MUTED)
      SetCell(c[5], "no roll", MUTED)
    else
      SetCell(c[4], r.v, (r.v == r.hi and ORANGE) or (r.v == r.lo and BAD) or TEXT)
      SetCell(c[5], r.b or (r.lo .. "-" .. r.hi), MUTED)
    end
    SetCell(c[6], CC.Won(r) and "WON" or "", GOOD)
  end
end

local function UpdateScroll(count)
  local height, view = math.max(1, count * ROW_H), scroll:GetHeight()
  if view < ROW_H then view = FRAME_H - 147 end -- not laid out yet on the very first show
  content:SetHeight(height)
  local range = math.max(0, height - view)
  scrollBar:SetMinMaxValues(0, range)
  scrollBar:SetValue(math.min(scrollBar:GetValue(), range))
  scrollBar:SetShown(range > 0)
  if range > 0 then scrollBar.thumb:SetHeight(math.max(28, view * view / height)) end
end

function UI.Refresh()
  dirty = false
  if not frame or not frame:IsShown() then return end
  local s = CC.db.settings
  local me = CC.MyName()
  if not tabs[s.view] then s.view = "board" end
  local fun = s.view == "fun"

  for view, t in pairs(tabs) do
    t.active = view == s.view
    t.line:SetShown(t.active)
    local c = t.active and TEXT or MUTED
    t.label:SetTextColor(c[1], c[2], c[3])
  end
  Caption(periodBtn, CC.PeriodInfo(s.period).label)
  funBtn:SetShown(fun and not filter)
  Caption(funBtn, funList and "Show scores" or "Show rolls")
  Caption(announceBtn, (fun and "Announce fun") or (s.sortKey == "won" and "Announce wins") or "Announce scores")
  filterCb:SetShown(fun)
  filterCb.mark:SetShown(s.standardOnly)
  guildCb:SetShown(fun)
  guildCb.mark:SetShown(s.guildOnly)

  clearBtn:SetShown(filter ~= nil)
  if filter then
    Caption(clearBtn, "x   " .. (filter.player and ColoredName(filter.player) or (ItemText(filter.item))))
  end

  local data, cols, unit
  if s.view == "board" then
    data, cols, unit = CC.GetBoard(), BOARD_COLS, "player"
    LayoutHeaders(cols, s.sortKey)
    DrawBoard(data, cols, me, s)
  elseif fun and funList then
    data, cols, unit = CC.GetRecent(300, filter, true), FUN_RECENT_COLS, "roll"
    LayoutHeaders(cols)
    DrawFunRolls(data, cols, me)
  elseif fun then
    -- Sorted by a column this tab doesn't have (Items, Won)? Use the score.
    local key, asc = s.sortKey, s.sortAsc
    if key == "won" or key == "items" then key, asc = "avg", false end
    data, cols, unit = CC.GetBoard(key, asc, true), FUN_COLS, "player"
    LayoutHeaders(cols, key)
    DrawFunBoard(data, cols, me, key == "avg" and not asc)
  elseif s.view == "items" then
    data, cols, unit = CC.GetItems(), ITEM_COLS, "item"
    LayoutHeaders(cols)
    DrawItems(data, cols)
  else
    data, cols, unit = CC.GetRecent(300, filter), RECENT_COLS, "roll"
    LayoutHeaders(cols)
    DrawRolls(data, cols, me)
  end
  for i = #data + 1, #rows do
    rows[i]:Hide()
    rows[i].entry = nil
  end
  UpdateScroll(#data)

  if #data == 0 then
    if fun then
      emptyText:SetText("No fun rolls in this period.\nType /roll and see who's packing.")
    else
      emptyText:SetText("No Gargul rolls in this period.\nThey're recorded when Gargul starts a roll-off.\nAll other rolls are in the Fun rolls tab.")
    end
  end
  emptyText:SetShown(#data == 0)
  statusText:SetText(string.format("%d %s%s shown   |cff444a54/|r   %d rolls stored",
    #data, unit, #data == 1 and "" or "s", CC.TotalRolls()))
end

function UI.MarkDirty()
  if dirty or not frame or not frame:IsShown() then return end
  dirty = true
  C_Timer.After(0.25, UI.Refresh)
end

---------------------------------------------------------------------------
-- Window
---------------------------------------------------------------------------
local function MakeTab(view, text, width)
  local t = CreateFrame("Button", nil, frame)
  t:SetSize(width, 30)
  t.label = Text(t, 13, MUTED, "CENTER")
  t.label:SetPoint("CENTER", 0, 0)
  Caption(t, text)
  t.line = Fill(t, ACCENT, "ARTWORK")
  t.line:SetPoint("BOTTOMLEFT", 0, 0)
  t.line:SetPoint("BOTTOMRIGHT", 0, 0)
  t.line:SetHeight(2)
  t:SetScript("OnClick", function() SetView(view) end)
  t:SetScript("OnEnter", function(self) self.label:SetTextColor(TEXT[1], TEXT[2], TEXT[3]) end)
  t:SetScript("OnLeave", function(self)
    local c = self.active and TEXT or MUTED
    self.label:SetTextColor(c[1], c[2], c[3])
  end)
  tabs[view] = t
  return t
end

function UI.Create()
  frame = CreateFrame("Frame", "GuildCheckFrame", UIParent)
  frame:Hide()
  frame:SetSize(FRAME_W, FRAME_H)
  frame:SetPoint("CENTER")
  frame:SetFrameStrata("HIGH")
  frame:SetToplevel(true)
  frame:SetClampedToScreen(true)
  frame:SetMovable(true)
  frame:EnableMouse(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", frame.StartMoving)
  frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
  tinsert(UISpecialFrames, "GuildCheckFrame") -- Escape closes it

  Fill(frame, BG):SetAllPoints()
  Border(frame, BORDER)
  Border(frame, EDGE, Pixel())

  -- Title bar
  local bar = Fill(frame, PANEL, "BORDER")
  bar:SetPoint("TOPLEFT", 2, -2)
  bar:SetPoint("TOPRIGHT", -2, -2)
  bar:SetHeight(32)
  local title = Text(frame, 14, TEXT)
  title:SetPoint("TOPLEFT", PAD, -11)
  title:SetText("Guild|cff2ed1b2Check|r")
  statusText = Text(frame, 11, MUTED, "RIGHT")
  statusText:SetPoint("TOPRIGHT", -44, -12)

  local close = FlatButton(frame, "x", 22, function() frame:Hide() end)
  close:SetPoint("TOPRIGHT", -7, -7)

  -- Tabs and filters
  local t1 = MakeTab("board", "Leaderboard", 98)
  t1:SetPoint("TOPLEFT", PAD, -38)
  local t2 = MakeTab("items", "Items", 56)
  t2:SetPoint("LEFT", t1, "RIGHT", 6, 0)
  local t3 = MakeTab("recent", "Rolls", 56)
  t3:SetPoint("LEFT", t2, "RIGHT", 6, 0)

  local t4 = MakeTab("fun", "Fun rolls", 74)
  t4:SetPoint("LEFT", t3, "RIGHT", 6, 0)

  clearBtn = FlatButton(frame, "x", 206, function() SetView(CC.db.settings.view) end)
  clearBtn:SetPoint("TOPRIGHT", -PAD - 98, -42)
  clearBtn.accent = true
  Tint(clearBtn.edge, ACCENT)

  periodBtn = FlatButton(frame, "Tonight", 92, function()
    local s = CC.db.settings
    s.period = CC.NextPeriod(s.period)
    UI.Refresh()
  end)
  periodBtn:SetPoint("TOPRIGHT", -PAD, -42)
  funBtn = FlatButton(frame, "Show rolls", 92, function() SetView("fun", nil, not funList) end)
  funBtn:SetPoint("RIGHT", periodBtn, "LEFT", -6, 0)

  -- List
  local list = CreateFrame("Frame", nil, frame)
  list:SetPoint("TOPLEFT", PAD, -101)
  list:SetPoint("BOTTOMRIGHT", -PAD, 44)
  Fill(list, PANEL):SetAllPoints()
  Border(list, BORDER)

  scroll = CreateFrame("ScrollFrame", nil, list)
  scroll:SetPoint("TOPLEFT", 1, -1)
  scroll:SetPoint("BOTTOMRIGHT", -8, 1)
  content = CreateFrame("Frame", nil, scroll)
  content:SetSize(CONTENT_W, 1)
  scroll:SetScrollChild(content)

  scrollBar = CreateFrame("Slider", nil, list)
  scrollBar:SetPoint("TOPRIGHT", -1, -1)
  scrollBar:SetPoint("BOTTOMRIGHT", -1, 1)
  scrollBar:SetWidth(6)
  scrollBar:SetOrientation("VERTICAL")
  Fill(scrollBar, { 1, 1, 1, 0.04 }):SetAllPoints()
  scrollBar.thumb = Fill(scrollBar, ACCENT, "ARTWORK")
  scrollBar.thumb:SetSize(6, 40)
  scrollBar:SetThumbTexture(scrollBar.thumb)
  scrollBar:SetMinMaxValues(0, 0)
  scrollBar:SetValueStep(1)
  scrollBar:SetValue(0)
  scrollBar:SetScript("OnValueChanged", function(_, value) scroll:SetVerticalScroll(value) end)
  scroll:EnableMouseWheel(true)
  scroll:SetScript("OnMouseWheel", function(_, delta)
    local _, max = scrollBar:GetMinMaxValues()
    scrollBar:SetValue(math.max(0, math.min(max, scrollBar:GetValue() - delta * ROW_H * 3)))
  end)

  emptyText = Text(list, 12, MUTED, "CENTER")
  emptyText:SetWordWrap(true)
  emptyText:SetPoint("CENTER", 0, 10)

  -- Footer
  filterCb = FlatCheck(frame, "Only count 1-100 rolls", 150, function()
    CC.db.settings.standardOnly = not CC.db.settings.standardOnly
    UI.Refresh()
  end)
  guildCb = FlatCheck(frame, "Fun rolls: guild only", 140, function()
    CC.db.settings.guildOnly = not CC.db.settings.guildOnly
    UI.Refresh()
  end)
  guildCb:SetPoint("BOTTOMLEFT", PAD, 12)
  filterCb:SetPoint("LEFT", guildCb, "RIGHT", 14, 0)

  announceBtn = FlatButton(frame, "Announce scores", 118, function()
    CC.Announce(CC.db.settings.view == "fun" and "fun" or nil)
  end)
  announceBtn:SetPoint("BOTTOMRIGHT", -PAD, 11)
  local syncBtn = FlatButton(frame, "Sync", 60, function() CC.RequestSync(true) end)
  syncBtn:SetPoint("RIGHT", announceBtn, "LEFT", -6, 0)

  frame:SetScript("OnShow", UI.Refresh)
end

function UI.Toggle()
  if not frame then UI.Create() end
  frame:SetShown(not frame:IsShown())
end

function UI.ShowItems()
  if not frame then UI.Create() end
  frame:Show()
  SetView("items")
end

function UI.ShowFun()
  if not frame then UI.Create() end
  frame:Show()
  SetView("fun")
end
