-- EventHorizon Infall: a lane EH can only estimate is timed by Blizzard aura slots, by spell id.

-- Per aura length L, bars L wide: any match faded, an exact match (up to L + 0.05 s) bright, and a
-- shorter one (under L - 0.05 s) under an opaque faded cover L wide, since its length is not L.

-- Every layer sits at the lane's own level, so nothing of a lane draws over the next lane or the
-- cooldown bar; the cover is made after the bars it hides. The lane level is in the slot key.

local ns = EventHorizon_Infall
local issecret = issecretvalue or function() return false end

local SL = {}
ns.SlotLanes = SL

local TEXTURE = "Interface\\AddOns\\EventHorizon_Infall\\Smooth"
-- Lane alpha while an aura is up and nothing can time it, as the estimate's faded guess.
SL.FADE = 0.6
-- Aura lengths one lane may slot: each length takes three slots per unit read.
SL.MAX_LENGTHS = 8
-- Made in this order, so a length's cover always comes after its bars.
local KINDS = { "any", "exact", "cover" }
local MAX_BY_KIND = { exact = 0.05, cover = -0.05 }

-- Present on every client that has the pieces; a refused container turns it off for the session.
SL.ON = CreateFrame ~= nil and Enum ~= nil and Enum.StatusBarTimerDirection ~= nil
    and Enum.StatusBarInterpolation ~= nil
local BUILT = SL.ON
local WHY, IDS = { "_slotWhy1", "_slotWhy2", "_slotWhy3" }, { "_slotIds1", "_slotIds2", "_slotIds3" }
SL.rows = setmetatable({}, { __mode = "k" })
local containers = setmetatable({}, { __mode = "k" })

local function Log(msg)
    if ns.Report and ns.Report.Log then ns.Report.Log(msg) end
end

-- Counted with the report's errors, which also log it. The message names the cause only, so one cause
-- is one entry; which slot and the combat state go to the log.
local faultSeen = {}
local function Fault(msg, detail)
    if ns.Report and ns.Report.Fault then ns.Report.Fault(msg) else Log(msg) end
    if detail and not faultSeen[msg] then
        faultSeen[msg] = true
        Log("fault detail: " .. msg .. " | " .. detail)
    end
end

local function Restricted()
    local AC = ns.AuraCompat
    local ok, r = pcall(AC and AC.AurasRestricted or function() return nil end)
    return ok and r and true or false
end

local function Ctx()
    local okC, combat = pcall(InCombatLockdown)
    return string.format("combat=%s restricted=%s", tostring(okC and combat and true or false),
        tostring(Restricted()))
end

-- Forever casts any rank and the Cooldown Manager names only the highest: every rank is slotted.
local rankOf
local function Ranks(id)
    local groups = ns.IS_FOREVER and ns.AURA_RANKS
    if not groups then return nil end
    if not rankOf then
        rankOf = {}
        for _, g in ipairs(groups) do
            for _, sid in ipairs(g) do rankOf[sid] = g end
        end
    end
    return rankOf[id]
end

-- Full length per aura id, cached per cooldown entry until a talent, gear or combat change. One aura
-- of the entry with no fixed length (a flag, or a modifier that cannot be read) and the whole entry
-- keeps its faded guess: a slot for the others would leave that aura drawing nothing.
local lengthCache, laneCache, noIdLogged = {}, {}, {}
local lengthGen

local function LengthsFor(cdID)
    local gen = ns.AuraModGen and ns.AuraModGen() or 0
    if lengthGen ~= gen then
        wipe(lengthCache)
        wipe(laneCache)
        wipe(noIdLogged)
        lengthGen = gen
    end
    local c = lengthCache[cdID]
    if c ~= nil then return c.list, c.why end
    local AC = ns.AuraCompat
    local ids = AC and AC.IdentityIDsForCooldown(cdID)
    local cand, have = {}, {}
    for i = 1, ids and #ids or 0 do
        local g = Ranks(ids[i]) or { ids[i] }
        for j = 1, #g do
            if not have[g[j]] then
                have[g[j]] = true
                cand[#cand + 1] = g[j]
            end
        end
    end
    local list, why
    local FullLength = ns.AuraFullLength
    if not FullLength then return nil, "no length table" end
    for _, id in ipairs(cand) do
        local len, w = FullLength(id)
        if len and len > 0.1 then
            list = list or {}
            local flag = ns.AURA_FLAGS and ns.AURA_FLAGS[id]
            list[#list + 1] = { id = id, len = len, harmful = flag ~= nil and flag >= 32 }
        elseif w and w ~= "no row" then
            list, why = nil, string.format("%d %s", id, tostring(w))
            break
        end
    end
    if not list and not why then why = ids and "no length in the game data" or "no aura id" end
    -- No aura ids yet can mean the Cooldown Manager's data is not loaded: asked again next pass.
    if ids then
        lengthCache[cdID] = { list = list, why = why }
    elseif noIdLogged[cdID] then
        return list, why
    else
        noIdLogged[cdID] = true
    end
    local parts = {}
    for i = 1, list and #list or 0 do parts[i] = string.format("%d=%.2f", list[i].id, list[i].len) end
    Log(string.format("slot length cdm %d: %s", cdID, list and table.concat(parts, " ") or why))
    return list, why
end

-- One slot per length: ranks and paired auras of one length share it. Every paired entry must be
-- timed, or an aura the lane cannot draw could be the one that is up.
local sigOf = setmetatable({}, { __mode = "k" })
local function LaneLengths(entry)
    local ids = entry.slotCdIDs
    if not ids or #ids == 0 then return nil, "no paired entry" end
    for i = 1, #ids do
        local cdID = ids[i]
        if cdID == nil or issecret(cdID) then return nil, "paired entry unreadable" end
    end
    local sc = sigOf[ids]
    local same = sc ~= nil and sc.n == #ids
    for i = 1, same and sc.n or 0 do
        if sc[i] ~= ids[i] then
            same = false
            break
        end
    end
    if not same then
        sc = { n = #ids }
        local parts = {}
        for i = 1, #ids do
            sc[i] = ids[i]
            parts[i] = tostring(ids[i])
        end
        sc.sig = table.concat(parts, ",")
        sigOf[ids] = sc
    end
    local sig = sc.sig
    LengthsFor(ids[1])
    local c = laneCache[sig]
    if c then return c.groups, c.why end
    local byLen, groups, why = {}, {}, nil
    for i = 1, #ids do
        local got, w = LengthsFor(ids[i])
        if not got then
            why = w
            break
        end
        for _, t in ipairs(got) do
            local lk = string.format("%.2f", t.len)
            local g = byLen[lk]
            if not g then
                g = { len = t.len, lk = lk, ids = {}, set = {} }
                byLen[lk] = g
                groups[#groups + 1] = g
            end
            if not g.set[t.id] then
                g.set[t.id] = true
                g.ids[#g.ids + 1] = t.id
            end
            if t.harmful then groups.harmful = true end
        end
    end
    if why then
        groups = nil
    elseif #groups > SL.MAX_LENGTHS then
        groups, why = nil, "too many aura lengths (" .. #groups .. ")"
    else
        for _, g in ipairs(groups) do
            table.sort(g.ids)
            g.sig = "a" .. table.concat(g.ids, ",") .. "/" .. g.lk
        end
    end
    if why ~= "no aura id" then laneCache[sig] = { groups = groups, why = why } end
    return groups, why
end

-- Blizzard matches spell ids only for buffs on a friendly unit and debuffs on an enemy, so a unit gets
-- both filters and only the right one can match. No pairing unit, or the player: the player's own
-- buffs and the player's debuffs on the target, as the Cooldown Manager reads them.
local BOTH = { { "player", "HELPFUL|PLAYER" }, { "target", "HARMFUL|PLAYER" } }
local byUnit = {}

local function UnitsFor(u)
    if u == nil then return BOTH end
    if issecret(u) or type(u) ~= "string" or #u > 16 or not u:match("^%a+%d*$") then return nil end
    if u == "player" then return BOTH end
    local t = byUnit[u]
    if not t then
        t = { { u, "HELPFUL|PLAYER" }, { u, "HARMFUL|PLAYER" } }
        byUnit[u] = t
    end
    return t
end

local function Lane(row, l, laneBar)
    row._slotLanes = row._slotLanes or {}
    local lane = row._slotLanes[l]
    if lane then return lane end
    if C_AddOns and C_AddOns.IsAddOnLoaded and C_AddOns.LoadAddOn
        and not C_AddOns.IsAddOnLoaded("Blizzard_AuraContainer") then
        pcall(C_AddOns.LoadAddOn, "Blizzard_AuraContainer")
    end
    -- A child of the lane's own bar: the bar's show state, fade and pandemic pulse reach the slots.
    local holder = CreateFrame("Frame", nil, laneBar)
    holder:SetAllPoints(laneBar)
    lane = { holder = holder, bar = laneBar, cs = {}, proxies = {}, cache = {}, active = {} }
    row._slotLanes[l] = lane
    SL.rows[row] = true
    return lane
end

local function Container(lane, unit)
    local have = lane.cs[unit]
    if have ~= nil then return have or nil end
    lane.cs[unit] = false
    local ok, c = pcall(CreateFrame, "AuraContainer", nil, lane.holder, "CustomAuraContainerTemplate")
    if not ok or not c then
        SL.ON = false
        Fault("buff slots off: no aura container", tostring(c) .. " " .. Ctx())
        return nil
    end
    c:SetAllPoints(lane.holder)
    if c.SetEditModePreviewEnabled then pcall(c.SetEditModePreviewEnabled, c, false) end
    if not pcall(c.SetUnit, c, unit) then
        Fault("buff slots: container refused", unit .. " " .. Ctx())
        return nil
    end
    lane.cs[unit] = c
    containers[c] = unit
    return c
end

-- The container never rereads a unit whose token now names someone else; these events do it.
local REFRESH = {
    PLAYER_TARGET_CHANGED = "target", PLAYER_FOCUS_CHANGED = "focus", UNIT_PET = "pet",
    INSTANCE_ENCOUNTER_ENGAGE_UNIT = "boss", GROUP_ROSTER_UPDATE = "party", UPDATE_MOUSEOVER_UNIT = "mouseover",
    ARENA_OPPONENT_UPDATE = "arena",
}

local function Refresh(_, event, unit)
    local prefix = REFRESH[event]
    if not prefix or (event == "UNIT_PET" and unit ~= "player") then return end
    for c, u in pairs(containers) do
        if u:sub(1, #prefix) == prefix or (prefix == "party" and u:sub(1, 4) == "raid") then
            pcall(c.UpdateAllAuras, c)
        end
    end
end

if CreateFrame then
    local ev = CreateFrame("Frame")
    for event in pairs(REFRESH) do pcall(ev.RegisterEvent, ev, event) end
    ev:SetScript("OnEvent", Refresh)
end
SL.Refresh = Refresh

-- One proxy per length: L seconds wide from the now line, the lane's full height.
local function Proxy(lane, len, pxs)
    local key = string.format("%.2f", len)
    local p = lane.proxies[key]
    if not p then
        p = CreateFrame("Frame", nil, lane.holder)
        p:SetPoint("TOPLEFT", lane.bar, "TOPLEFT", 0, 0)
        p:SetPoint("BOTTOMLEFT", lane.bar, "BOTTOMLEFT", 0, 0)
        p.len = len
        lane.proxies[key] = p
    end
    local w = math.max(1, len * pxs)
    if p.w ~= w then
        p.w = w
        p:SetWidth(w)
    end
    return p
end

local function ColKey(c)
    return string.format("%.3f:%.3f:%.3f:%.3f", c[1] or 1, c[2] or 1, c[3] or 1, c[4] or 1)
end

-- An exact match always shows over its any layer (same colour, same length), so the exact layer takes
-- the alpha that brings the pair to the lane's own: 1 - (1 - 0.6a)(1 - x) = a. The cover is opaque,
-- coloured as the faded lane over the panel colour.
local function Paint(s, color, ck)
    local r, g, b, a = color[1] or 1, color[2] or 1, color[3] or 1, color[4] or 1
    local fa = a * SL.FADE
    local ok
    if s.kind == "cover" then
        local bg = ns.CONFIG.bgcolor or { 0, 0, 0, 1 }
        ok = s.tex ~= nil and pcall(s.tex.SetVertexColor, s.tex, r * fa + (bg[1] or 0) * (1 - fa),
            g * fa + (bg[2] or 0) * (1 - fa), b * fa + (bg[3] or 0) * (1 - fa), 1)
    else
        local alpha = s.kind == "exact" and (fa < 1 and (a - fa) / (1 - fa) or 1) or fa
        ok = s.bar ~= nil and pcall(s.bar.SetStatusBarColor, s.bar, r, g, b, alpha)
    end
    s.col = ok and ck or nil
end

-- What the slot is made of is fixed here, inside the game's setup call, and nowhere else.
local function NewSlot(row, l, lane, c, key, g, kind, filter, color, ck, level, proxy)
    local s = { key = key, c = c, kind = kind, ok = false }
    local inc = {}
    for _, id in ipairs(g.ids) do inc[id] = true end
    local cand = { includeSpellIDs = inc }
    if MAX_BY_KIND[kind] then cand.maxDuration = g.len + MAX_BY_KIND[kind] end
    local okS, err = pcall(c.AddAuraSlot, c, key, filter, {
        candidateFilters = cand,
        initializeFrame = function(btn)
            local okI, errI = pcall(function()
                btn:SetMouseClickEnabled(false)
                btn:SetMouseMotionEnabled(false)
                btn:SetAllPoints(proxy)
                if kind == "cover" then
                    local f = CreateFrame("Frame", nil, btn)
                    f:SetAllPoints(btn)
                    f:SetFrameLevel(level)
                    local tex = f:CreateTexture(nil, "ARTWORK")
                    tex:SetAllPoints(f)
                    tex:SetTexture(TEXTURE)
                    tex:SetSnapToPixelGrid(false)
                    tex:SetTexelSnappingBias(0)
                    s.frame, s.tex = f, tex
                    Paint(s, color, ck)
                    return
                end
                local bar = CreateFrame("StatusBar", nil, btn)
                bar:SetStatusBarTexture(TEXTURE)
                local bt = bar:GetStatusBarTexture()
                bt:SetSnapToPixelGrid(false)
                bt:SetTexelSnappingBias(0)
                bt:SetHorizTile(false)
                bt:SetVertTile(false)
                bar:SetOrientation("HORIZONTAL")
                bar:SetMinMaxValues(0, 1)
                bar:SetAllPoints(btn)
                bar:SetFrameLevel(level)
                s.bar = bar
                Paint(s, color, ck)
                btn:SetDurationBar(bar, {
                    direction = Enum.StatusBarTimerDirection.RemainingTime,
                    interpolation = Enum.StatusBarInterpolation.Immediate,
                })
            end)
            s.ok, s.failed = okI, not okI
            Log(string.format("slot bind %s lane %d %s %s %s", tostring(row._slotSpell), l, key,
                okI and "ok" or ("failed " .. tostring(errI)), Ctx()))
            if not okI then Fault("buff slot did not bind: " .. tostring(errI), Ctx()) end
        end,
    })
    if not okS then
        Fault("buff slot refused: " .. tostring(err), Ctx())
        -- Kept, so the refusal is not asked again every pass; leaving combat clears it.
        s.refused = true
    end
    return s
end

local function Disable(lane, k, s)
    lane.active[k] = nil
    if not pcall(s.c.SetAuraSlotEnabled, s.c, s.key, false) then
        -- Left on, it would keep drawing over whatever the lane shows next: the lane's slots go
        -- invisible until a switch lands again (SL.Recover, out of combat).
        lane.broken = true
        lane.off = lane.off or {}
        lane.off[k] = s
        pcall(lane.holder.SetAlpha, lane.holder, 0)
        Fault("buff slot switch off refused", k .. " " .. Ctx())
    end
end

function SL.Release(row, l)
    local lane = row._slotLanes and row._slotLanes[l]
    if not lane then return end
    for k, s in pairs(lane.active) do Disable(lane, k, s) end
end

-- A pooled row taking another spell: its slots belong to the old one.
function SL.ResetRow(row)
    for l = 1, 3 do SL.Release(row, l) end
    row._slotWhy1, row._slotWhy2, row._slotWhy3 = nil, nil, nil
    row._slotIds1, row._slotIds2, row._slotIds3 = nil, nil, nil
end

local function RowName(row)
    local sid = row.spellID
    if sid == nil or issecret(sid) then return "?" end
    return tostring(sid)
end

-- A slot matches spell ids only for buffs on a friendly unit and debuffs on an enemy: a debuff on the
-- player never draws (second value true: it lasts); a friendly, absent or unreadable unit does not draw now.
local function Field(t, k) return t[k] end
local function DebuffUnmatchable(entry)
    local u = entry.unit
    if u == nil and entry.frame ~= nil then
        local ok, fu = pcall(Field, entry.frame, "auraDataUnit")
        if not ok then return true, false end
        u = fu
    end
    if u == nil then return false, false end
    if issecret(u) or type(u) ~= "string" then return true, false end
    if u == "player" then return true, true end
    local ok, attack = pcall(UnitCanAttack, "player", u)
    return not ok or attack == nil or issecret(attack) or attack ~= true, false
end

-- Whether slots can time these paired entries for this frame's unit: a frame whose viewer the game hid
-- is set aside only then, and otherwise keeps feeding the lane as before.
local probe = {}
function SL.CanTime(cdIDs, frame, row, l)
    if not SL.ON or not cdIDs then return false end
    local lane = row and row._slotLanes and row._slotLanes[l]
    if lane then
        if lane.broken then return false end
        for _, s in pairs(lane.cache) do
            if s.failed or s.refused or s.onRefused then return false end
        end
        for _, c in pairs(lane.cs) do
            if c == false then return false end
        end
    end
    probe.slotCdIDs, probe.frame, probe.unit = cdIDs, frame, nil
    local groups = LaneLengths(probe)
    local ok = groups ~= nil and not (groups.harmful and DebuffUnmatchable(probe))
    probe.slotCdIDs, probe.frame = nil, nil
    return ok
end

-- A lasting reason is kept with a copy of the lane's paired ids (the lane's own list is shared between rows),
-- so settings can say which entry the game could not time and why; a passing one (ids nil) keeps none.
local function Skip(row, l, why, ids)
    if row[WHY[l]] ~= why then
        row[WHY[l]] = why
        Log(string.format("slotskip %s lane %d %s", RowName(row), l, why))
    end
    local have, n = row[IDS[l]], ids and #ids or 0
    local same = have ~= nil and #have == n
    for i = 1, same and n or 0 do
        local v = ids[i]
        if issecret(v) or have[i] ~= v then
            same = false
            break
        end
    end
    if not same then
        have = {}
        for i = 1, n do
            if not issecret(ids[i]) then have[#have + 1] = ids[i] end
        end
        row[IDS[l]] = have
    end
end

-- Whether the slots can time this Cooldown Manager entry, as far as is known: false and the reason when
-- not. Its own lengths are checked now; a lane's lasting reason (a debuff on the player, a refused slot,
-- a slot partner's length) counts while that lane still pairs the entry, until the lane is timed again.
local single = {}
local function Holds(list, cdID)
    for i = 1, list and #list or 0 do
        if list[i] == cdID then return true end
    end
    return false
end
local function LengthWhy(w)
    return w:match("^%d+ ") or w:match("^no length in") or w:match("^too many") or w:match("^no aura id")
end
function SL.EntryTiming(cdID)
    if not BUILT then return false, "no api" end
    if not SL.ON then return false, "off" end
    if cdID == nil or issecret(cdID) then return false, "paired entry unreadable" end
    single[1] = cdID
    probe.slotCdIDs, probe.frame, probe.unit = single, nil, nil
    local groups, why = LaneLengths(probe)
    probe.slotCdIDs = nil
    if not groups then return false, why end
    local bm = ns.CONFIG and ns.CONFIG.buffMappings
    for _, row in ipairs(bm and ns.cooldownBars or {}) do
        local maps = (row.cooldownID and bm[row.cooldownID]) or (row.baseSpellID and bm[row.baseSpellID])
            or (row.spellID and bm[row.spellID])
        for l = 1, maps and 3 or 0 do
            local w, m = row[WHY[l]], maps[l]
            if w and m and Holds(m.buffCooldownIDs, cdID) and Holds(row[IDS[l]], cdID) then
                if LengthWhy(w) then w = "shared " .. w end
                if SL.Reason(w) then return false, w end
            end
        end
    end
    return true
end

-- The player's words for a reason EntryTiming gives; nil for the rare internal ones.
local REASONS = {
    { "^shared too many", "the buffs sharing its slot have too many possible lengths" },
    { "^shared ", "a buff sharing its slot cannot be timed" },
    { "^no api$", "this game version cannot time buffs for addons" },
    { "^off$", "the game turned this off for the session" },
    { "^%d+ flag", "its length is not fixed" },
    { "^no length in the game data$", "Infall does not know its length" },
    { "^too many aura lengths", "it has too many possible lengths" },
    { "^%d+ unread", "a talent that changes its length could not be read" },
    { "^%d+ secret$", "its aura could not be read" },
    { "^no aura id$", "the Cooldown Manager has not named its aura yet" },
    { "^stack gated$", "its row waits on a stack count" },
    { "^unit unreadable$", "the row's unit could not be read" },
    { "^a debuff on the player", "it is a debuff on yourself" },
    { "^a slot ", "the game refused it for now" },
    { "^slot switch refused", "the game refused it for now" },
}
function SL.Reason(why)
    if type(why) ~= "string" then return nil end
    for _, r in ipairs(REASONS) do
        if why:match(r[1]) then return r[2] end
    end
    return nil
end

-- Binds lane l's slots to the entry's auras. True when the slots draw the lane, so the lane's own
-- bar must stay empty; false (slots switched off) when the lane keeps showing the aura its own way.
local want, wantC, wantF, wantP, order = {}, {}, {}, {}, {}
function SL.Use(row, l, laneBar, entry, color)
    if not (SL.ON and entry and laneBar and color) then
        SL.Release(row, l)
        return false
    end
    local sg = row._sgLane and row._sgLane[l]
    local future = ns.CONFIG.future or 0
    local width = laneBar:GetWidth()
    local pxs = future > 0 and width and width > 0 and width / future or nil
    local units = UnitsFor(entry.unit)
    local groups, why, lasting = nil, nil, false
    if sg and sg.gated then
        why = "stack gated"
    elseif not pxs then
        why = "no timeline"
    elseif not units then
        why = "unit unreadable"
    else
        groups, why = LaneLengths(entry)
        lasting = true
        if groups and groups.harmful then
            local no, lasts = DebuffUnmatchable(entry)
            if no then
                groups, lasting = nil, lasts
                why = lasts and "a debuff on the player slots cannot match" or "a debuff on a unit slots cannot match now"
            end
        end
    end
    local lane = row._slotLanes and row._slotLanes[l]
    if not groups or (lane and lane.broken) then
        if lane and lane.broken then lasting = true end
        Skip(row, l, why or "slot switch refused earlier", lasting and entry.slotCdIDs or nil)
        SL.Release(row, l)
        return false
    end
    row._slotSpell = RowName(row)
    lane = Lane(row, l, laneBar)
    local level = laneBar:GetFrameLevel()
    local ck = ColKey(color) .. "|" .. ColKey(ns.CONFIG.bgcolor or {})
    wipe(want)
    wipe(wantC)
    wipe(wantF)
    wipe(wantP)
    wipe(order)
    for u = 1, #units do
        local unit, filter = units[u][1], units[u][2]
        local c = Container(lane, unit)
        if not c then
            SL.Release(row, l)
            return false
        end
        for i = 1, #groups do
            local g = groups[i]
            local k = unit .. ":" .. filter .. "/" .. g.sig .. "/L" .. level .. "/"
            local proxy = Proxy(lane, g.len, pxs)
            for _, kind in ipairs(KINDS) do
                if kind ~= "cover" or g.len > 0.15 then
                    local kk = k .. kind
                    want[kk], wantC[kk], wantF[kk], wantP[kk] = g, c, filter, proxy
                    order[#order + 1] = kk
                end
            end
        end
    end
    for k, s in pairs(lane.active) do
        if not want[k] then Disable(lane, k, s) end
    end
    if lane.broken then return false end
    -- One slot that did not bind, or that the game refused, and the lane keeps its guess: checked
    -- before any slot is switched on, so the others are not switched on and off every pass.
    for _, k in ipairs(order) do
        local s = lane.cache[k]
        if s and (s.failed or s.refused or s.onRefused) then
            Skip(row, l, s.failed and "a slot did not bind" or "a slot was refused", entry.slotCdIDs)
            SL.Release(row, l)
            return false
        end
    end
    for _, k in ipairs(order) do
        local g = want[k]
        local s = lane.active[k] or lane.cache[k]
        if not lane.active[k] then
            if s then
                if not pcall(s.c.SetAuraSlotEnabled, s.c, s.key, true) then
                    Fault("buff slot switch on refused", k .. " " .. Ctx())
                    s.onRefused = true
                    SL.Release(row, l)
                    return false
                end
            else
                local kind = k:match("/([a-z]+)$")
                s = NewSlot(row, l, lane, wantC[k], k, g, kind, wantF[k], color, ck, level, wantP[k])
                lane.cache[k] = s
                if s.refused or s.failed then
                    if s.failed then lane.active[k] = s end
                    Skip(row, l, s.failed and "a slot did not bind" or "a slot was refused", entry.slotCdIDs)
                    SL.Release(row, l)
                    return false
                end
            end
            lane.active[k] = s
        end
        if s.col ~= ck then Paint(s, color, ck) end
    end
    row[WHY[l]] = nil
    return true
end

-- A lane whose switch was refused: try every slot off again; it draws again once all land.
local function Recover(lane)
    for k, s in pairs(lane.off) do
        if pcall(s.c.SetAuraSlotEnabled, s.c, s.key, false) then lane.off[k] = nil end
    end
    if next(lane.off) == nil then
        lane.broken = nil
        pcall(lane.holder.SetAlpha, lane.holder, 1)
        Log("slot lane recovered " .. Ctx())
    end
end

-- Talents, gear or leaving combat: lengths are asked again on the next pass of every slotted row.
function ns.SlotLanes_ModsChanged()
    wipe(lengthCache)
    wipe(laneCache)
    local calm = not InCombatLockdown()
    for row in pairs(SL.rows) do
        row._buffDirty = true
        for _, lane in pairs(row._slotLanes or {}) do
            if lane.broken and calm then Recover(lane) end
            if calm then
                for k, s in pairs(lane.cache) do
                    if s.refused then lane.cache[k] = nil end
                    s.onRefused = nil
                end
            end
        end
    end
end
