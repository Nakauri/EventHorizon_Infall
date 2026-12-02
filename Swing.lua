-- EventHorizon Infall: auto attack swing timer. Forever only.

local ns = EventHorizon_Infall
local CONFIG = ns.CONFIG

-- Retail has no swing event: nothing below is defined there.
local SUPPORTED = ns.IS_FOREVER and C_SwingTimer ~= nil
    and (not (C_EventUtils and C_EventUtils.IsEventValid) or C_EventUtils.IsEventValid("PLAYER_SWING"))
if not SUPPORTED then return end

local issecret = issecretvalue or function() return false end

local MAX_MARKS = 24
local PAST_N = 4
local PAST_DIM = 0.5
local STRIP_BG = { 0.08, 0.08, 0.08, 0.8 }
local BORDER_DEFAULT = { 0, 0, 0, 1 }
local ROW_BG_NONE = { 0, 0, 0, 0 }
local LABELS = { "MH", "OH", "R" }
local COLOUR_KEYS = { "swingMainColor", "swingOffColor", "swingRangedColor" }
local DEFAULT_COLOURS = {
    { 0.9, 0.9, 0.9, 0.8 },
    { 0.55, 0.75, 1, 0.8 },
    { 1, 0.75, 0.3, 0.8 },
}
local IMM = Enum and Enum.StatusBarInterpolation and Enum.StatusBarInterpolation.Immediate
local ELAPSED = Enum and Enum.StatusBarTimerDirection and Enum.StatusBarTimerDirection.ElapsedTime

-- Hand 1 main, 2 off, 3 ranged: the swing type plus one.
local hands = {}
for i = 1, 3 do
    hands[i] = { start = 0, dur = 0, endAt = 0, seen = false, past = {}, pastHead = 0 }
end

local strips, rows = {}, {}
local stripRows = {}
local rowSet, rowN = { 0, 0, 0 }, 0
local pendingRows = false
local registered = false
local inCombat, vis = false, true
local stripSig = -1
local eventFrame = CreateFrame("Frame")
-- Redraws the timeline rows every frame; shown only while there are rows to draw.
local rowDriver = CreateFrame("Frame", nil, ns.EH_Parent)
rowDriver:Hide()
local driverOn = false

local function Colour(i)
    return CONFIG[COLOUR_KEYS[i]] or DEFAULT_COLOURS[i]
end

-- RANGE: 0 normal, 1 dead zone (too close to shoot), 2 out of range (dimmed).
local RANGE_POLL = 0.2
local DEAD_DEFAULT = { 1, 0.2, 0.2, 0.9 }
local RANGED_SPELL = { HUNTER = 75, MAGE = 5019, PRIEST = 5019, WARLOCK = 5019 }
local MELEE_SPELL = { WARRIOR = 78, ROGUE = 1752, HUNTER = 2974 }
local rangeState = { 0, 0, 0 }
local rangeName = { nil, nil }
local rangeNext = 0
local CheckInteract = CheckInteractDistance
local lastIn, lastClose = nil, nil

local function RangeDim()
    local d = tonumber(CONFIG.swingRangeDim) or 0.35
    if d < 0.1 then d = 0.1 elseif d > 1 then d = 1 end
    return d
end

-- The hand's colour with its range state applied, as four numbers.
local function HandRGBA(i)
    local st = rangeState[i]
    if st == 1 then
        local d = CONFIG.swingDeadZoneColor or DEAD_DEFAULT
        return d[1], d[2], d[3], d[4] or 1
    end
    local c = Colour(i)
    local a = c[4] or 1
    if st == 2 then a = a * RangeDim() end
    return c[1], c[2], c[3], a
end

-- The known rank's name of a class check spell, or nil.
local function SpellNameFor(id)
    if not id or not (C_Spell and C_Spell.GetSpellName) then return nil end
    local ok, n = pcall(C_Spell.GetSpellName, id)
    if not ok or issecret(n) or type(n) ~= "string" or n == "" then return nil end
    return n
end

local function ResolveRangeSpells()
    local ok, _, tag = pcall(UnitClass, "player")
    if not ok or issecret(tag) or type(tag) ~= "string" then tag = "" end
    rangeName[1] = SpellNameFor(MELEE_SPELL[tag])
    rangeName[2] = SpellNameFor(RANGED_SPELL[tag])
end

-- State for hand i plus the raw answers as tags: inRange and the close check.
local function Classify(i)
    if not CONFIG.swingRangeColours then return 0, "off", "-" end
    if i ~= 3 and not CONFIG.swingMeleeRange then return 0, "off", "-" end
    local name = rangeName[i == 3 and 2 or 1]
    if not name or not (C_Spell and C_Spell.IsSpellInRange) then return 0, "nospell", "-" end
    local ok, v = pcall(C_Spell.IsSpellInRange, name, "target")
    if not ok then return 0, "err", "-" end
    if v == nil then return 0, "nil", "-" end
    if issecret(v) then return 0, "secret", "-" end
    if v then return 0, "true", "-" end
    if i ~= 3 then return 2, "false", "-" end
    if not CheckInteract then return 1, "false", "missing" end
    local aok, attackable = pcall(UnitCanAttack, "player", "target")
    if not aok or issecret(attackable) or attackable ~= true then return 2, "false", "noattack" end
    local cok, close = pcall(CheckInteract, "target", 3)
    if not cok then return 1, "false", "err" end
    if close == nil then return 1, "false", "nil" end
    if issecret(close) then return 1, "false", "secret" end
    if close then return 1, "false", "true" end
    return 2, "false", "false"
end

local function Wanted(i)
    if i == 3 then return CONFIG.swingRanged ~= false end
    return CONFIG.swingMelee ~= false
end

-- "top" or "bottom"; anything else is bottom.
local function Pos(i)
    local v = (i == 3) and CONFIG.swingRangedPos or CONFIG.swingMeleePos
    return v == "top" and "top" or "bottom"
end

-- "swinging" shows a hand only while its swing runs; anything else is "seen".
local function OnlySwinging(i)
    local v = (i == 3) and CONFIG.swingRangedMode or CONFIG.swingMeleeMode
    return v == "swinging"
end

-- Feature on, group wanted, and the hand has swung this session.
local function Active(i)
    return CONFIG.swingTimer and Wanted(i) and hands[i].seen and true or false
end

-- What is drawn now: Active, not hidden by Show Only in Combat, and running in "swinging" mode.
local function Shown(i)
    return vis and Active(i) and (not OnlySwinging(i) or hands[i].dur > 0)
end

local function StripHeight()
    local h = tonumber(CONFIG.swingStripHeight) or 4
    if h < 2 then h = 2 elseif h > 20 then h = 20 end
    return h
end

-- World latency in seconds, clamped 0 to LAT_MAX, plus the raw read (or a tag) for the log.
local LAT_MAX = 0.5
local function WorldLatency()
    if not GetNetStats then return 0, "missing" end
    local ok, _, _, _, world = pcall(GetNetStats)
    if not ok then return 0, "err" end
    if world == nil then return 0, "nil" end
    if issecret(world) then return 0, "secret" end
    if type(world) ~= "number" or world ~= world then return 0, "nan" end
    local s = world / 1000
    if s < 0 then s = 0 elseif s > LAT_MAX then s = LAT_MAX end
    return s, world
end
ns.Swing_Latency = WorldLatency

function ns.SwingStripWanted()
    local st = CONFIG.swingStyle
    return CONFIG.swingTimer and st ~= "row" and st ~= "overlay" and true or false
end

-- STATE

local function Expire(now)
    for i = 1, 3 do
        local h = hands[i]
        if h.dur > 0 and now > h.endAt + 0.5 * h.dur then
            h.dur = 0
        end
    end
end

-- With Show Only in Combat on: in combat, or while a swing is still running.
local function Visible()
    if not CONFIG.swingCombatOnly or inCombat then return true end
    for i = 1, 3 do
        if hands[i].dur > 0 then return true end
    end
    return false
end

-- Readable speed above 0, or nil when it cannot be read.
local function Equipped(speed)
    if speed == nil then return false end
    if issecret(speed) or type(speed) ~= "number" then return nil end
    return speed > 0
end

-- Hands that have swung on this character, kept across sessions so timeline rows are laid out
-- at login instead of after the first fight. InfallDB.swingSeen[name] = { [1]=true, ... }.
local function SeenStore(create)
    if type(InfallDB) ~= "table" or not ns.CharPrefix then return nil end
    local all = InfallDB.swingSeen
    if type(all) ~= "table" then
        if not create then return nil end
        all = {}
        InfallDB.swingSeen = all
    end
    local key = ns.CharPrefix()
    local t = all[key]
    if type(t) ~= "table" then
        if not create then return nil end
        t = {}
        all[key] = t
    end
    return t
end

-- Returns true when a remembered hand was marked seen. An off hand or ranged hand comes back
-- only once its weapon reads equipped; item data can be missing just after login.
local function RestoreSeen()
    local t = SeenStore(false)
    if not t then return false end
    local okS, _, oh, rs = pcall(UnitAttackSpeed, "player")
    local changed = false
    for i = 1, 3 do
        if t[i] == true and not hands[i].seen then
            local eq = true
            if i == 2 then eq = okS and Equipped(oh) == true
            elseif i == 3 then eq = okS and Equipped(rs) == true end
            if eq then hands[i].seen, changed = true, true end
        end
    end
    return changed
end

-- An off hand or ranged weapon that reads as gone is no longer seen. Returns true on a change.
local function CheckHands()
    local ok, _, oh, rs = pcall(UnitAttackSpeed, "player")
    if not ok then return false end
    local eo, er = Equipped(oh), Equipped(rs)
    local changed = false
    if eo == false and hands[2].seen then hands[2].seen, changed = false, true end
    if er == false and hands[3].seen then hands[3].seen, changed = false, true end
    if changed and ns.RecSwing then ns.RecSwing("hands", nil, hands[2].seen, hands[3].seen) end
    return changed
end

-- STRIP: one borrowed row per hand in the top or bottom pip container.

local function BuildStrip(i)
    local s = strips[i]
    if s then return s end
    local frame = CreateFrame("Frame", nil, UIParent)
    frame:Hide()
    local pip = CreateFrame("Frame", nil, frame)
    local borders = {}
    for b = 1, 4 do borders[b] = pip:CreateTexture(nil, "BACKGROUND") end
    local bg = pip:CreateTexture(nil, "BORDER")
    local bar = CreateFrame("StatusBar", nil, pip)
    bar:SetStatusBarTexture("Interface\\Buttons\\WHITE8x8")
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    local tex = bar:GetStatusBarTexture()
    if tex then
        tex:SetSnapToPixelGrid(false)
        tex:SetTexelSnappingBias(0)
    end
    s = { frame = frame, pips = { pip }, height = 4, position = "BOTTOM", gap = 0,
        bar = bar, bg = bg, borders = borders, bs = -1, fed = false, manual = false }
    strips[i] = s
    return s
end

local function StripBorder(s)
    local pip = s.pips[1]
    local bs = ns.OnePxForFrame(pip)
    if bs == s.bs then return end
    s.bs = bs
    local b = s.borders
    b[1]:ClearAllPoints() b[1]:SetPoint("TOPLEFT") b[1]:SetPoint("TOPRIGHT") b[1]:SetHeight(bs)
    b[2]:ClearAllPoints() b[2]:SetPoint("BOTTOMLEFT") b[2]:SetPoint("BOTTOMRIGHT") b[2]:SetHeight(bs)
    b[3]:ClearAllPoints() b[3]:SetPoint("TOPLEFT", 0, -bs) b[3]:SetPoint("BOTTOMLEFT", 0, bs) b[3]:SetWidth(bs)
    b[4]:ClearAllPoints() b[4]:SetPoint("TOPRIGHT", 0, -bs) b[4]:SetPoint("BOTTOMRIGHT", 0, bs) b[4]:SetWidth(bs)
    s.bg:ClearAllPoints()
    s.bg:SetPoint("TOPLEFT", bs, -bs)
    s.bg:SetPoint("BOTTOMRIGHT", -bs, bs)
    s.bar:ClearAllPoints()
    s.bar:SetPoint("TOPLEFT", bs, -bs)
    s.bar:SetPoint("BOTTOMRIGHT", -bs, bs)
end

local function StripColours(i)
    local s = strips[i]
    if not s then return end
    local bc = CONFIG.bordercolor or BORDER_DEFAULT
    for b = 1, 4 do s.borders[b]:SetColorTexture(bc[1], bc[2], bc[3], bc[4] or 1) end
    local bgc = CONFIG.swingBgColor or STRIP_BG
    s.bg:SetColorTexture(bgc[1], bgc[2], bgc[3], bgc[4] or 1)
    s.bar:SetStatusBarColor(HandRGBA(i))
end

-- Bit i set for each strip that is drawn now.
local function StripMask()
    if not ns.SwingStripWanted() then return 0 end
    local m = 0
    if Shown(1) then m = m + 1 end
    if Shown(2) then m = m + 2 end
    if Shown(3) then m = m + 4 end
    return m
end

local function SyncStrips()
    stripSig = StripMask()
    for i = 1, 3 do
        local on = stripSig % (2 * 2 ^ (i - 1)) >= 2 ^ (i - 1)
        if on then BuildStrip(i) end
        local s = strips[i]
        if s then
            s.position = Pos(i) == "top" and "TOP" or "BOTTOM"
            if on then
                StripColours(i)
                local rev = (i == 2 and CONFIG.swingMirrorOffHand) and true or false
                if s.reverse ~= rev then
                    s.reverse = rev
                    s.bar:SetReverseFill(rev)
                end
                s.frame:Show()
            else
                s.frame:Hide()
                s.bar:SetValue(0)
                s.fed = false
            end
        end
    end
end

-- Strips shown or hidden since the last layout get a new layout. Combat safe.
local function StripsIfChanged()
    if StripMask() == stripSig then return end
    SyncStrips()
    if ns.SyncStackContainerLayout then ns.SyncStackContainerLayout() end
end

-- The rows SyncStackLayout places: {frame, pips, height, position, gap}.
function ns.GetSwingStripRows()
    for k = #stripRows, 1, -1 do stripRows[k] = nil end
    if not ns.SwingStripWanted() then return stripRows end
    local h = StripHeight()
    for i = 1, 3 do
        local s = strips[i]
        if s and Shown(i) then
            s.height = h
            StripBorder(s)
            StripColours(i)
            stripRows[#stripRows + 1] = s
        end
    end
    return stripRows
end

local function FeedStrip(i)
    local s = strips[i]
    if not s or not ns.SwingStripWanted() or not Shown(i) then return end
    local h = hands[i]
    local ok = false
    if C_DurationUtil and C_DurationUtil.CreateDuration and s.bar.SetTimerDuration then
        local d = C_DurationUtil.CreateDuration()
        ok = pcall(d.SetTimeFromStart, d, h.start, h.dur)
            and pcall(s.bar.SetTimerDuration, s.bar, d, IMM, ELAPSED)
    end
    s.manual = not ok
    if not ok then s.bar:SetValue(0) end
    s.fed = true
end

local function UpdateStrips(now)
    for i = 1, 3 do
        local s = strips[i]
        if s and s.fed then
            local h = hands[i]
            if h.dur <= 0 or now >= h.endAt then
                s.bar:SetValue(0)
                s.fed = false
            elseif s.manual then
                s.bar:SetValue((now - h.start) / h.dur)
            end
        end
    end
end

-- TIMELINE ROW: one row per hand above or below the bars, parented to the frame.

local function BuildRow(i)
    local r = rows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, ns.EH_Parent)
    r:Hide()
    r.bg = r:CreateTexture(nil, "BACKGROUND")
    r.nowLine = r:CreateTexture(nil, "OVERLAY", nil, 7)
    r.label = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.label:SetPoint("LEFT", r, "LEFT", 2, 0)
    r.label:SetText(LABELS[i])
    r.marks = {}
    r.bar = r:CreateTexture(nil, "ARTWORK")
    r.bar:SetSnapToPixelGrid(false)
    r.bar:SetTexelSnappingBias(0)
    r.bar:Hide()
    r.contentOn = true
    rows[i] = r
    return r
end

local function ChooseRows()
    rowN = 0
    local want = CONFIG.swingTimer and CONFIG.swingStyle == "row"
    for i = 1, 3 do
        if want and Active(i) then
            rowN = rowN + 1
            rowSet[rowN] = i
        end
    end
    for k = rowN + 1, 3 do rowSet[k] = 0 end
    pendingRows = false
    local on = want and rowN > 0 and true or false
    if on ~= driverOn then
        driverOn = on
        if on then rowDriver:Show() else rowDriver:Hide() end
    end
end

function ns.Swing_RowCount()
    return rowN
end

-- A row keeps its space; its contents show only while the hand is Shown.
local function RowContents(r, on)
    r.contentOn = on
    r.nowLine:SetShown(on)
    r.bg:SetShown(on)
    r.label:SetShown(on and not CONFIG.hideIcons)
    if not on then
        local marks = r.marks
        for k = 1, #marks do marks[k]:Hide() end
        r.bar:Hide()
    end
end

local function RowArt(r, i, h)
    local barOffset = ns.GetBarOffset and ns.GetBarOffset() or 0
    local nw = CONFIG.nowLineWidth or 2
    local nowPx = ns.GetNowPixelOffset and ns.GetNowPixelOffset() or 0
    local nc = CONFIG.nowLineColor or DEFAULT_COLOURS[1]
    r.nowLine:ClearAllPoints()
    r.nowLine:SetPoint("TOPLEFT", r, "TOPLEFT", barOffset + nowPx - nw / 2, 0)
    r.nowLine:SetSize(nw, h)
    r.nowLine:SetColorTexture(nc[1], nc[2], nc[3], nc[4] or 1)
    local rb = CONFIG.swingRowBgColor or ROW_BG_NONE
    r.bg:ClearAllPoints()
    r.bg:SetPoint("TOPLEFT", r, "TOPLEFT", barOffset, 0)
    r.bg:SetPoint("BOTTOMRIGHT", r, "BOTTOMRIGHT", 0, 0)
    r.bg:SetColorTexture(rb[1], rb[2], rb[3], rb[4] or 1)
    r.label:SetTextColor(HandRGBA(i))
    RowContents(r, Shown(i))
end

-- yOff nil hides every row. Otherwise places the chosen rows whose position is
-- where ("top" or "bottom") and returns the new yOff.
function ns.Swing_LayoutRows(yOff, barHeight, where)
    if yOff ~= nil and rowN > 0 then
        local parent = ns.EH_Parent
        local h = math.max(2, (barHeight or CONFIG.height or 20) * 0.5)
        for n = 1, rowN do
            local i = rowSet[n]
            if Pos(i) == (where or "bottom") then
                local r = BuildRow(i)
                r:ClearAllPoints()
                r:SetPoint("TOPLEFT", parent, "TOPLEFT", CONFIG.paddingLeft, -CONFIG.paddingTop - yOff)
                r:SetPoint("TOPRIGHT", parent, "TOPRIGHT", -CONFIG.paddingRight, -CONFIG.paddingTop - yOff)
                r:SetHeight(h)
                RowArt(r, i, h)
                r:Show()
                r.placed = true
                yOff = yOff + h + CONFIG.spacing
            end
        end
    end
    for i = 1, 3 do
        local r = rows[i]
        if r then
            local keep = false
            if yOff ~= nil then
                for n = 1, rowN do
                    if rowSet[n] == i then keep = true end
                end
            end
            if not keep then
                r:Hide()
                r.placed = false
            end
        end
    end
    return yOff
end

local function SwingMark(r, n)
    local m = r.marks[n]
    if not m then
        m = r:CreateTexture(nil, "OVERLAY", nil, 6)
        m:SetSnapToPixelGrid(false)
        m:SetTexelSnappingBias(0)
        r.marks[n] = m
    end
    return m
end

local function PlaceMark(r, n, offset, barOffset, left, onePx, cr, cg, cb, ca)
    local x = barOffset + ns.TimeToPixel(offset)
    if left then
        x = math.floor((left + x) / onePx + 0.5) * onePx - left
    end
    local m = SwingMark(r, n)
    m:SetColorTexture(cr, cg, cb, ca)
    m:ClearAllPoints()
    m:SetPoint("TOPLEFT", r, "TOPLEFT", x, 0)
    m:SetPoint("BOTTOMRIGHT", r, "BOTTOMLEFT", x + 2 * onePx, 0)
    m:Show()
end

local function DrawRow(r, i, now, barOffset, past, future)
    local h = hands[i]
    local cr, cg, cb, ca = HandRGBA(i)
    local onePx = ns.OnePxForFrame(r)
    if not onePx or onePx <= 0 then onePx = 1 end
    local left = r:GetLeft()
    local n = 0
    for k = 1, PAST_N do
        local t = h.past[k]
        if t and t <= now and now - t < past then
            n = n + 1
            PlaceMark(r, n, t - now, barOffset, left, onePx, cr, cg, cb, ca * PAST_DIM)
        end
    end
    local bar = r.bar
    if CONFIG.swingRowStyle == "bar" then
        local remain = h.endAt - now
        if h.dur > 0 and remain > 0 then
            if remain > future then remain = future end
            local x0 = barOffset + ns.TimeToPixel(0)
            local x1 = barOffset + ns.TimeToPixel(remain)
            if left then
                x0 = math.floor((left + x0) / onePx + 0.5) * onePx - left
                x1 = math.floor((left + x1) / onePx + 0.5) * onePx - left
            end
            bar:SetColorTexture(cr, cg, cb, ca)
            bar:ClearAllPoints()
            bar:SetPoint("TOPLEFT", r, "TOPLEFT", x0, 0)
            bar:SetPoint("BOTTOMRIGHT", r, "BOTTOMLEFT", x1, 0)
            bar:Show()
        else
            bar:Hide()
        end
    elseif h.dur > 0 then
        bar:Hide()
        for k = 1, 64 do
            local t = h.start + k * h.dur
            local offset = t - now
            if offset >= future or n >= MAX_MARKS then break end
            if offset > -past then
                n = n + 1
                PlaceMark(r, n, offset, barOffset, left, onePx, cr, cg, cb, ca)
            end
        end
    else
        bar:Hide()
    end
    local marks = r.marks
    for k = n + 1, #marks do marks[k]:Hide() end
end

local function UpdateRows(now)
    if rowN == 0 or not ns.TimeToPixel then return end
    local barOffset = ns.GetBarOffset and ns.GetBarOffset() or 0
    local past, future = CONFIG.past or 2.5, CONFIG.future or 16
    for n = 1, rowN do
        local i = rowSet[n]
        local r = rows[i]
        if r and r.placed then
            local on = Shown(i)
            if on ~= r.contentOn then RowContents(r, on) end
            if on then DrawRow(r, i, now, barOffset, past, future) end
        end
    end
end

local function RowDriverOnUpdate()
    UpdateRows(GetTime())
end
rowDriver:SetScript("OnUpdate", RowDriverOnUpdate)

-- OVERLAY: a translucent bar on every cooldown row from the now line to the next swing.
-- Group 1 is melee (the earlier of main and off hand), group 2 is ranged.
local OV_KEYS = { "swingOverlayMeleeColor", "swingOverlayRangedColor" }
local OV_DEFAULT = { { 0.55, 0.75, 1, 0.15 }, { 1, 0.75, 0.3, 0.15 } }
local ovRGBA = { 0, 0, 0, 0, 0, 0, 0, 0 }
local ovAt, ovMelee, ovRanged = -1, nil, nil

local function OverlayWanted()
    return CONFIG.swingTimer and CONFIG.swingStyle == "overlay"
end

-- Group g's colour with hand i's range state applied, written into ovRGBA.
local function OverlayColour(g, i)
    local c = CONFIG[OV_KEYS[g]] or OV_DEFAULT[g]
    local r, gr, b, a = c[1], c[2], c[3], c[4] or 1
    local st = rangeState[i]
    if st == 1 then
        local d = CONFIG.swingDeadZoneColor or DEAD_DEFAULT
        r, gr, b = d[1], d[2], d[3]
    elseif st == 2 then
        a = a * RangeDim()
    end
    local o = (g - 1) * 4
    ovRGBA[o + 1], ovRGBA[o + 2], ovRGBA[o + 3], ovRGBA[o + 4] = r, gr, b, a
end

-- Seconds to the next melee and the next ranged swing, nil for a group with nothing to show.
-- Worked out once per frame; every row reads the same answer.
local function OverlayRemaining()
    local now = GetTime()
    if now == ovAt then return ovMelee, ovRanged end
    ovAt, ovMelee, ovRanged = now, nil, nil
    if not OverlayWanted() then return nil, nil end
    Expire(now)
    local mHand = 0
    for i = 1, 2 do
        local h = hands[i]
        if h.dur > 0 and Shown(i) then
            local left = h.endAt - now
            if left > 0 and (not ovMelee or left < ovMelee) then ovMelee, mHand = left, i end
        end
    end
    local h = hands[3]
    if h.dur > 0 and Shown(3) then
        local left = h.endAt - now
        if left > 0 then ovRanged = left end
    end
    if ovMelee then OverlayColour(1, mHand) end
    if ovRanged then OverlayColour(2, 3) end
    return ovMelee, ovRanged
end
ns.Swing_OverlayRemaining = OverlayRemaining

local function OverlayBar(bar, left, o, interp)
    if not bar then return end
    if not left then
        if bar:IsShown() then bar:Hide() end
        return
    end
    local future = CONFIG.future or 16
    if bar.ehMax ~= future then
        bar.ehMax = future
        bar:SetMinMaxValues(0, future)
    end
    local r, g, b, a = ovRGBA[o + 1], ovRGBA[o + 2], ovRGBA[o + 3], ovRGBA[o + 4]
    if bar.ehR ~= r or bar.ehG ~= g or bar.ehB ~= b or bar.ehA ~= a then
        bar.ehR, bar.ehG, bar.ehB, bar.ehA = r, g, b, a
        bar:SetStatusBarColor(r, g, b, a)
    end
    if bar:IsShown() then
        bar:SetValue(left, interp)
    else
        bar:SetValue(left, IMM)
        bar:Show()
    end
end

-- Called per cooldown row from the bar loop: draws or hides that row's two overlays.
function ns.Swing_OverlayUpdate(row, interp)
    local mb = row.swingMeleeBar
    if not mb then return end
    local m, r = OverlayRemaining()
    OverlayBar(mb, m, 0, interp)
    OverlayBar(row.swingRangedBar, r, 4, interp)
end

local function HideOverlays()
    ovAt = -1
    local bars = ns.cooldownBars
    if not bars then return end
    for _, row in ipairs(bars) do
        if row.swingMeleeBar then row.swingMeleeBar:Hide() end
        if row.swingRangedBar then row.swingRangedBar:Hide() end
    end
end

-- EVENTS

local function ApplyRowChoice()
    ChooseRows()
    if ns.ApplyLayoutToAllBars then ns.ApplyLayoutToAllBars() end
end

-- True from the opening hit, before PLAYER_REGEN_DISABLED has arrived.
local function Fighting()
    if inCombat or InCombatLockdown() then return true end
    local ok, c = pcall(UnitAffectingCombat, "player")
    return ok and (issecret(c) or c == true)
end

-- The set of seen hands changed. Strips relayout at once; timeline rows wait for combat to end.
local function HandsChanged()
    if ns.SwingStripWanted() then
        StripsIfChanged()
    elseif CONFIG.swingTimer and CONFIG.swingStyle == "row" then
        if Fighting() then pendingRows = true else ApplyRowChoice() end
    end
end

local function UpdateSwingVis()
    vis = Visible()
    if ns.SwingStripWanted() then StripsIfChanged() end
end

-- Repaints a hand's strip fill and row label; row marks take the colour as they draw.
local function Recolour(i)
    local s = strips[i]
    if s then s.bar:SetStatusBarColor(HandRGBA(i)) end
    local r = rows[i]
    if r then r.label:SetTextColor(HandRGBA(i)) end
end

-- One pass over the three hands; only a changed state repaints or logs.
local function UpdateRange()
    for i = 1, 3 do
        local st, inTag, closeTag = 0, "-", "-"
        if Active(i) then st, inTag, closeTag = Classify(i) end
        if i == 3 and (st ~= rangeState[3] or inTag ~= lastIn or closeTag ~= lastClose) then
            lastIn, lastClose = inTag, closeTag
            if ns.RecSwing then ns.RecSwing("range", st, inTag, closeTag) end
        end
        if st ~= rangeState[i] then
            rangeState[i] = st
            Recolour(i)
        end
    end
end

function ns.Swing_Update()
    if not CONFIG.swingTimer then return end
    local now = GetTime()
    Expire(now)
    UpdateSwingVis()
    if now >= rangeNext then
        rangeNext = now + RANGE_POLL
        UpdateRange()
    end
    if CONFIG.swingStyle ~= "row" then UpdateStrips(now) end
end

local function OnSwing(dur, swingType)
    if dur == nil or swingType == nil or issecret(dur) or issecret(swingType) then return end
    if type(dur) ~= "number" or type(swingType) ~= "number" then return end
    if swingType ~= 0 and swingType ~= 1 and swingType ~= 2 then return end
    if not (dur > 0) then return end
    local i = swingType + 1
    local h = hands[i]
    local now = GetTime()
    -- The arrival time, before latency compensation: what the combat log is compared to.
    if ns.RecSwingHit then ns.RecSwingHit(swingType, dur, now) end
    -- World latency is a round trip; the swing message only travels one way.
    if CONFIG.swingLatencyComp then now = now - (WorldLatency()) / 2 end
    h.start, h.dur, h.endAt = now, dur, now + dur
    h.pastHead = h.pastHead % PAST_N + 1
    h.past[h.pastHead] = now
    if not h.seen then
        h.seen = true
        local store = SeenStore(true)
        if store then store[i] = true end
        HandsChanged()
    end
    UpdateSwingVis()
    FeedStrip(i)
    if ns.RecSwing then ns.RecSwing("first", swingType, dur) end
end

local function Stop(i)
    hands[i].dur = 0
    local s = strips[i]
    if s and s.fed then
        s.bar:SetValue(0)
        s.fed = false
    end
end

local function ClearAll()
    for i = 1, 3 do
        local h = hands[i]
        Stop(i)
        h.start, h.endAt, h.pastHead = 0, 0, 0
        for k = 1, PAST_N do h.past[k] = nil end
    end
end

-- A running swing restarts now at the new weapon's speed; an unreadable speed keeps the old swing.
-- first..last limits it to the hands whose slot changed.
local function RestartRunning(first, last)
    local ok, mh, oh, rs = pcall(UnitAttackSpeed, "player")
    if not ok then return end
    local now = GetTime()
    if CONFIG.swingLatencyComp then now = now - (WorldLatency()) / 2 end
    for i = first or 1, last or 3 do
        local h = hands[i]
        local speed = rs
        if i == 1 then speed = mh elseif i == 2 then speed = oh end
        if h.dur > 0 and speed ~= nil and not issecret(speed) and type(speed) == "number" and speed > 0 then
            h.start, h.dur, h.endAt = now, speed, now + speed
            FeedStrip(i)
        end
    end
end

local function WeaponChanged(first, last)
    Expire(GetTime())
    RestartRunning(first, last)
    local restored = RestoreSeen()
    local dropped = CheckHands()
    if restored or dropped then HandsChanged() end
end

function ns.Swing_OnEvent(event, a1, a2)
    if event == "PLAYER_SWING" then
        OnSwing(a1, a2)
    elseif event == "PLAYER_LEAVE_COMBAT" then
        Stop(1)
        Stop(2)
        UpdateSwingVis()
    elseif event == "STOP_AUTOREPEAT_SPELL" then
        Stop(3)
        UpdateSwingVis()
    elseif event == "PLAYER_ENTERING_WORLD" then
        ClearAll()
        local restored = RestoreSeen()
        local dropped = CheckHands()
        if restored or dropped then HandsChanged() end
        UpdateSwingVis()
    elseif event == "PLAYER_REGEN_DISABLED" then
        inCombat = true
        UpdateSwingVis()
    elseif event == "PLAYER_REGEN_ENABLED" then
        inCombat = false
        if pendingRows then ApplyRowChoice() end
        UpdateSwingVis()
    elseif event == "WEAPON_SLOT_CHANGED" then
        WeaponChanged(1, 2)
    elseif event == "PLAYER_EQUIPMENT_CHANGED" then
        if a1 ~= nil and not issecret(a1) and (a1 == 16 or a1 == 17 or a1 == 18) then
            WeaponChanged(a1 - 15, a1 - 15)
        end
    else
        local restored = RestoreSeen()
        local dropped = CheckHands()
        if restored or dropped then HandsChanged() end
    end
end

local EVENTS = {
    "PLAYER_SWING", "WEAPON_SLOT_CHANGED", "PLAYER_EQUIPMENT_CHANGED", "PLAYER_ENTERING_WORLD",
    "PLAYER_REGEN_ENABLED", "PLAYER_REGEN_DISABLED", "PLAYER_LEAVE_COMBAT", "STOP_AUTOREPEAT_SPELL",
}
local UNIT_EVENTS = { "UNIT_ATTACK_SPEED", "UNIT_INVENTORY_CHANGED" }

local function Register()
    if registered then return end
    registered = true
    for _, e in ipairs(EVENTS) do pcall(eventFrame.RegisterEvent, eventFrame, e) end
    for _, e in ipairs(UNIT_EVENTS) do pcall(eventFrame.RegisterUnitEvent, eventFrame, e, "player") end
    if ns.RecSwing then ns.RecSwing("on") end
end

local function Unregister()
    if not registered then return end
    registered = false
    eventFrame:UnregisterAllEvents()
end

eventFrame:SetScript("OnEvent", function(_, event, a1, a2)
    ns.Swing_OnEvent(event, a1, a2)
end)

-- Settings and profile loads call this, then lay the frame out again.
function ns.Swing_Refresh()
    if CONFIG.swingTimer then
        Register()
        RestoreSeen()
        CheckHands()
        inCombat = InCombatLockdown() and true or false
        vis = Visible()
    else
        Unregister()
        ClearAll()
    end
    ResolveRangeSpells()
    for i = 1, 3 do rangeState[i] = 0 end
    rangeNext = 0
    SyncStrips()
    ChooseRows()
    if OverlayWanted() then ovAt = -1 else HideOverlays() end
end
