-- EventHorizon Infall: DoT tick marks.

-- Periods come from TickPeriods.lua, which is generated. This file is not.

local ns = EventHorizon_Infall
local issecret = issecretvalue or function() return false end

-- Haste multiplier, or nil when unknown. UnitSpellHaste is read after UNIT_SPELL_HASTE; in
-- encounters it is secret and the last plain value holds until the next change. Then a GCD
-- seen to scale with haste (1.5 s specs) answers above its 0.75 s floor, between GCDs too.
local hasteMult, hasteSrc, hasteDirty, gcdScales, calibrateAt = nil, nil, true, nil, 0
local hasteWatch = CreateFrame("Frame")
pcall(hasteWatch.RegisterUnitEvent, hasteWatch, "UNIT_SPELL_HASTE", "player")
for _, event in ipairs({ "PLAYER_ENTERING_WORLD", "PLAYER_SPECIALIZATION_CHANGED", "TRAIT_CONFIG_UPDATED",
    "UPDATE_SHAPESHIFT_FORM" }) do
    pcall(hasteWatch.RegisterEvent, hasteWatch, event)
end
hasteWatch:SetScript("OnEvent", function(_, event)
    if event ~= "UNIT_SPELL_HASTE" then gcdScales, calibrateAt = nil, 0 end
    -- A form change moves the GCD, not haste.
    if event ~= "UPDATE_SHAPESHIFT_FORM" then hasteDirty = true end
end)

local function PlainSpellHaste()
    if not UnitSpellHaste then return nil end
    local ok, h = pcall(UnitSpellHaste, "player")
    if not ok or h == nil or issecret(h) or type(h) ~= "number" then return nil end
    return 1 + h / 100
end

local function PlainGcdTotal()
    if not C_Spell or not C_Spell.GetSpellCooldownDuration then return nil end
    local ok, obj = pcall(C_Spell.GetSpellCooldownDuration, ns.GCD_SPELL)
    if not ok or not obj or not obj.GetTotalDuration then return nil end
    local tOk, total = pcall(obj.GetTotalDuration, obj)
    if not tOk or total == nil or issecret(total) or type(total) ~= "number" or total <= 0 then return nil end
    return total
end

-- Whether the GCD is 1.5 s over haste, from the latest GCD at a known haste (twice a second
-- at most). Near zero haste a fixed 1.5 s GCD looks the same, so that proves nothing.
local function Calibrate(m)
    local now = GetTime()
    if now < calibrateAt or m < 1.02 then return end
    calibrateAt = now + 0.5
    local g = PlainGcdTotal()
    if g then gcdScales = m < 1.98 and math.abs(g - 1.5 / m) < 0.02 end
end

local function Answer(src, m)
    hasteMult, hasteSrc = m, src
    if ns.RecHaste then ns.RecHaste(src, m) end
    return m
end

function ns.HasteMultiplier()
    -- A client with no haste read: its ticks are not hasted.
    if not UnitSpellHaste then return 1 end
    if not hasteDirty and hasteMult then
        Calibrate(hasteMult)
        return hasteMult
    end
    local m = PlainSpellHaste()
    if m then
        hasteDirty = false
        Calibrate(m)
        return Answer("spellhaste", m)
    end
    -- Changed while secret: stays dirty, so each GCD is read again until haste is plain.
    if gcdScales then
        local g = PlainGcdTotal()
        if g and g > 0.76 then return Answer("gcd", 1.5 / g) end
        if not g and hasteSrc == "gcd" then return hasteMult end
    end
    return Answer("unknown", nil)
end

-- Forever: the player's combo points as a ring of the last few readable changes, so a
-- finisher's points can still be read after it spent them. CP_SECRET and CP_NIL mark a
-- read that gave no count.
local CP_KEEP, CP_SECRET, CP_NIL = 6, -1, -2
local cpAt, cpVal, cpN = {}, {}, 0

local function ReadCP()
    local pt = (Enum and Enum.PowerType and Enum.PowerType.ComboPoints) or 4
    local ok, v = pcall(UnitPower, "player", pt)
    if not ok or v == nil then return CP_NIL end
    if issecret(v) then return CP_SECRET end
    if type(v) ~= "number" then return CP_NIL end
    return v
end

local function NoteCP()
    local v = ReadCP()
    if cpN > 0 and cpVal[(cpN - 1) % CP_KEEP + 1] == v then return end
    cpN = cpN + 1
    local i = (cpN - 1) % CP_KEEP + 1
    cpAt[i], cpVal[i] = GetTime(), v
end

-- Points spent by a cast at castAt: the count held just before it or, when that count was
-- already zero, the one before it if it left within 1 s. Returns the count, or nil and
-- why ("0", "nil" or "secret").
local function CPForCast(castAt)
    local oldest = cpN - CP_KEEP + 1
    if oldest < 1 then oldest = 1 end
    local j = cpN
    while j >= oldest and cpAt[(j - 1) % CP_KEEP + 1] >= castAt do j = j - 1 end
    if j < oldest then return nil, "nil" end
    local i = (j - 1) % CP_KEEP + 1
    local v = cpVal[i]
    if v == 0 and j - 1 >= oldest and castAt - cpAt[i] <= 1 then
        v = cpVal[(j - 2) % CP_KEEP + 1]
    end
    if v == CP_SECRET then return nil, "secret" end
    if v == CP_NIL then return nil, "nil" end
    if v <= 0 then return nil, "0" end
    return v
end

-- Forever: length and period modifiers (TICK_LENGTH_MODS_FOREVER, TICK_PERIOD_MODS_FOREVER, rows of six:
-- modifier spell, trait node, trait entry, rank or 0 for any, kind 1 flat ms or 2 percent, value). Gear ones
-- count worn pieces (TICK_GEAR_FOREVER). Known state, ranks and gear are cached until any of them change.
local MODS = ns.IS_FOREVER and ns.TICK_LENGTH_MODS_FOREVER or nil
local MOD_STRIDE, NO_RANK = 6, -1
local modKnown, entryRank = {}, {}
local MOD_EVENTS = { SPELLS_CHANGED = true, PLAYER_TALENT_UPDATE = true,
    TRAIT_CONFIG_UPDATED = true, PLAYER_EQUIPMENT_CHANGED = true }

local PMODS = ns.IS_FOREVER and ns.TICK_PERIOD_MODS_FOREVER or nil
local GEAR = ns.IS_FOREVER and ns.TICK_GEAR_FOREVER or nil
local equipped

-- Set bonus or on-equip item: any group whose pieces worn reach its count (item ids per slot).
-- An empty read (inventory not loaded yet) is used once and not kept.
local function GearHas(groups)
    local seen = equipped
    if not seen then
        seen = {}
        local any = false
        for slot = 1, 19 do
            local id = GetInventoryItemID and GetInventoryItemID("player", slot)
            if type(id) == "number" and not issecret(id) then seen[id] = true; any = true end
        end
        if any then equipped = seen end
    end
    for g = 1, #groups do
        local group, worn = groups[g], 0
        for i = 2, #group do
            if seen[group[i]] then worn = worn + 1 end
        end
        if worn >= group[1] then return true end
    end
    return false
end

local function ModKnown(id)
    local k = modKnown[id]
    if k ~= nil then return k end
    if GEAR and GEAR[id] then
        k = GearHas(GEAR[id])
    else
        k = (ns.IsTalentKnown ~= nil and ns.IsTalentKnown(id) == true)
            or (ns.KnownSpell ~= nil and ns.KnownSpell(id) == true)
    end
    modKnown[id] = k
    return k
end

-- Forever reactive silent openers (Procs.lua): gear groups when given, else the known state.
-- nil when it cannot be told (a secret item id, no slot readable, an unreadable known state); never cached.
local silentKnown = {}
local function GearUnsure()
    local any = false
    for slot = 1, 19 do
        local id = GetInventoryItemID and GetInventoryItemID("player", slot)
        if issecret(id) then return true end
        if id ~= nil then any = true end
    end
    return not any
end

function ns.ModActive(id, groups)
    local k = silentKnown[id]
    if k ~= nil then return k end
    if groups then
        if GearUnsure() then return nil end
        k = GearHas(groups)
    elseif ns.IsTalentKnown ~= nil and ns.IsTalentKnown(id) == true then
        k = true
    else
        k = ns.KnownSpell and ns.KnownSpell(id)
        if k == nil then return nil end
        k = k == true
    end
    silentKnown[id] = k
    return k
end

-- The rank the player holds in a trait entry: 0 when the node is not on it, NO_RANK when
-- the talent config cannot be read.
local function EntryRank(node, entry)
    local r = entryRank[entry]
    if r ~= nil then return r end
    r = NO_RANK
    local CT, T = C_ClassTalents, C_Traits
    if CT and CT.GetActiveConfigID and T and T.GetNodeInfo then
        local ok, cfg = pcall(CT.GetActiveConfigID)
        if ok and type(cfg) == "number" and not issecret(cfg) then
            local iOk, info = pcall(T.GetNodeInfo, cfg, node)
            if iOk and type(info) == "table" and not issecret(info) then
                local a, ar = info.activeEntry, info.activeRank
                local aID = type(a) == "table" and a.entryID
                local aRank = type(a) == "table" and a.rank
                if type(aID) == "number" and not issecret(aID) and aID == entry
                    and type(aRank) == "number" and not issecret(aRank) then
                    r = aRank
                elseif type(ar) == "number" and not issecret(ar) then
                    r = 0
                end
            end
        end
    end
    entryRank[entry] = r
    return r
end

-- Seconds after every modifier the player has (flat first, then percent), and the ids
-- applied as text ("none" when no modifier applied). One row per modifier spell counts.
local function ModifiedLength(id, duration, mods)
    local list = (mods or MODS) and (mods or MODS)[id]
    if not list then return duration, nil end
    local flat, mult, applied, done = 0, 1, nil, nil
    for i = 1, #list, MOD_STRIDE do
        local mod = list[i]
        if mod ~= done and ModKnown(mod) then
            local node, rank = list[i + 1], list[i + 3]
            local have = node == 0 and 1 or EntryRank(node, list[i + 2])
            if have == NO_RANK or (rank == 0 and have >= 1) or (rank ~= 0 and rank == have) then
                if list[i + 4] == 1 then
                    flat = flat + list[i + 5]
                else
                    mult = mult * (1 + list[i + 5] / 100)
                end
                done = mod
                applied = applied and (applied .. "," .. mod) or tostring(mod)
            end
        end
    end
    return (duration + flat / 1000) * mult, applied or "none"
end

-- Aura slot lanes: an aura's full length in seconds after the player's modifiers (AuraLengths.lua).
-- nil plus a reason when there is no row, a flag says the length is not fixed, or a modifier the
-- player may hold cannot be read: the lane then keeps its faded guess instead of a slot.
local auraGen = 0
function ns.AuraModGen() return auraGen end

local function AuraModKnown(id)
    local gear = ns.AURA_GEAR and ns.AURA_GEAR[id]
    if gear then
        if GearUnsure() then return nil end
        return GearHas(gear)
    end
    if ns.IsTalentKnown ~= nil and ns.IsTalentKnown(id) == true then return true end
    local k = ns.KnownSpell and ns.KnownSpell(id)
    if k == nil then return nil end
    return k == true
end

function ns.AuraFullLength(id)
    if id == nil or issecret(id) then return nil, "secret" end
    local base = ns.AURA_LENGTHS and ns.AURA_LENGTHS[id]
    if not base then return nil, "no row" end
    -- Flag 32 alone (a debuff) still has a length; SlotLanes decides where it can be matched.
    local flag = ns.AURA_FLAGS and ns.AURA_FLAGS[id]
    if flag and flag % 32 ~= 0 then return nil, "flag " .. flag end
    local list = ns.AURA_LENGTH_MODS and ns.AURA_LENGTH_MODS[id]
    if not list then return base / 1000 end
    local flat, mult, done = 0, 1, nil
    for i = 1, #list, MOD_STRIDE do
        local mod = list[i]
        if mod ~= done then
            local known = AuraModKnown(mod)
            if known == nil then return nil, "unread " .. mod end
            local node, rank = list[i + 1], list[i + 3]
            local have = node == 0 and (known and 1 or 0) or EntryRank(node, list[i + 2])
            if have == NO_RANK then return nil, "unread rank " .. mod end
            if (known or have >= 1) and ((rank == 0 and have >= 1) or (rank ~= 0 and rank == have)) then
                if list[i + 4] == 1 then
                    flat = flat + list[i + 5]
                else
                    mult = mult * (1 + list[i + 5] / 100)
                end
                done = mod
            end
        end
    end
    return (base + flat) / 1000 * mult
end

-- A talent, gear or spell change, or leaving combat (an unreadable rank is cached as unread until
-- then), drops every cached answer; slot lanes re-ask on the next pass.
local function ModsChanged()
    modKnown, entryRank, equipped, silentKnown = {}, {}, nil, {}
    auraGen = auraGen + 1
    if ns.SlotLanes_ModsChanged then ns.SlotLanes_ModsChanged() end
end

if not ns.IS_FOREVER and CreateFrame then
    local modFrame = CreateFrame("Frame")
    for event in pairs(MOD_EVENTS) do pcall(modFrame.RegisterEvent, modFrame, event) end
    pcall(modFrame.RegisterEvent, modFrame, "PLAYER_REGEN_ENABLED")
    modFrame:SetScript("OnEvent", ModsChanged)
end

if ns.IS_FOREVER and CreateFrame then
    local cpFrame = CreateFrame("Frame")
    pcall(cpFrame.RegisterUnitEvent, cpFrame, "UNIT_POWER_FREQUENT", "player")
    pcall(cpFrame.RegisterEvent, cpFrame, "PLAYER_TARGET_CHANGED")
    pcall(cpFrame.RegisterEvent, cpFrame, "PLAYER_ENTERING_WORLD")
    pcall(cpFrame.RegisterEvent, cpFrame, "PLAYER_REGEN_ENABLED")
    for event in pairs(MOD_EVENTS) do pcall(cpFrame.RegisterEvent, cpFrame, event) end
    cpFrame:SetScript("OnEvent", function(_, event, _, powerType)
        if event == "PLAYER_REGEN_ENABLED" then
            ModsChanged()
            return
        end
        if MOD_EVENTS[event] then
            ModsChanged()
            if ns.ClearTalentCache then ns.ClearTalentCache() end
            if ns.OnModsChanged then ns.OnModsChanged() end
            return
        end
        if event == "UNIT_POWER_FREQUENT" and not issecret(powerType) and powerType ~= "COMBO_POINTS" then
            return
        end
        NoteCP()
    end)
end


local CONFIG = ns.CONFIG
local MAX_MARKS = 20

-- This client's period table. A secret id cannot be a table key, and the lookup
-- errors rather than missing.
local function Period(id)
    if id == nil or issecret(id) or not ns.TickPeriodFor then return nil end
    return (ns.TickPeriodFor(id))
end

-- Forever: the rank actually cast decides period and length when the tables know it,
-- since the tick spell is a fixed pick (Serpent Sting drew 13553 while 13549 was cast).
local function CastRank(row, spellID, lookup)
    local castID = row._tickCastSpell
    if ns.IS_FOREVER and castID and castID ~= spellID and not issecret(castID) and lookup(castID) then
        return castID
    end
    return spellID
end

-- The paired buff's spell id, if any id it can present has a known period.
local function TickSpell(row)
    if row._tickSpellResolved then return row._tickSpellID, row._tickFromCast end
    row._tickSpellResolved = true
    row._tickSpellID, row._tickUnit, row._tickPairCd = nil, nil, nil
    local maps = row.cooldownID and CONFIG.buffMappings
        and (CONFIG.buffMappings[row.cooldownID]
            or CONFIG.buffMappings[row.baseSpellID]
            or CONFIG.buffMappings[row.spellID])
    local first = maps and maps[1]
    local AC = ns.AuraCompat
    -- A paired aura first: its real start and end beat anything reconstructed.
    if first and first.buffCooldownIDs then
        for _, cdID in ipairs(first.buffCooldownIDs) do
            local ids = AC and AC.IdentityIDsForCooldown and AC.IdentityIDsForCooldown(cdID)
            if ids then
                for i = 1, #ids do
                    if Period(ids[i]) then
                        row._tickSpellID = ids[i]
                        row._tickUnit = first.unit
                        row._tickPairCd = cdID
                        row._tickFromCast = false
                        return row._tickSpellID, false
                    end
                end
            end
        end
    end
    -- Otherwise the row's own spell, timed from when it was cast. This is what
    -- reaches a DoT the Cooldown Manager has no entry for.
    local own = row.spellID
    if Period(own) then
        row._tickSpellID, row._tickFromCast = own, true
        return own, true
    end
    own = row.baseSpellID
    if Period(own) then
        row._tickSpellID, row._tickFromCast = own, true
        return own, true
    end
    if ns.RecTicks then
        local sid = row.spellID
        if issecret(sid) then sid = nil end
        ns.RecTicks(row, sid, nil, 0, first and "no tick spell (paired)" or "no tick spell")
    end
    return nil
end

local function Mark(row, index)
    row.tickMarks = row.tickMarks or {}
    local m = row.tickMarks[index]
    if not m then
        -- On the same overlay as the now line, so nothing draws over them.
        m = (ns.linesOverlay or row):CreateTexture(nil, "OVERLAY", nil, 6)
        m:SetSnapToPixelGrid(false)
        m:SetTexelSnappingBias(0)
        row.tickMarks[index] = m
    end
    return m
end

local function HideFrom(row, index)
    local marks = row.tickMarks
    if type(marks) ~= "table" then return end
    for i = index, #marks do
        if marks[i] then marks[i]:Hide() end
    end
end

-- The player's own copy only: "aura", start, end; "none" when readable and absent; else "unknown".
local function ReadOn(spellID, unit)
    local AC = ns.AuraCompat
    if not AC or not AC.OwnAuraWindow then return "unknown" end
    if ns.RecCount then ns.RecCount("tickreads", spellID) end
    return AC.OwnAuraWindow(spellID, unit)
end

-- Forever: the moment the paired bar comes on is when the DoT landed, travel
-- time included; that gap is kept for recasts while it is already up.
local function WatchLanding(row, spellID, fromCast, period)
    local cdID = row._tickPairCd
    local AC = ns.AuraCompat
    if not cdID or not ns.GetPersistentBuffFrame or not AC or not AC.FrameLive then return end
    local frame = ns.GetPersistentBuffFrame(cdID)
    -- A frame whose viewer the game hid is stale: it backs no ticks, and its return is no landing.
    if frame and AC.ViewerFrozen and AC.ViewerFrozen(frame) then
        row._tickPairLive, row._tickDownAt, row._tickFrozen = false, nil, true
        return
    end
    local wasFrozen = row._tickFrozen
    row._tickFrozen = nil
    local live = (frame and AC.FrameLive(frame)) and true or false
    -- A target swap onto a DoT already up also turns the bar on; only a cast made
    -- since the last swap can land.
    local cast = row._tickCastAt
    local swap = ns.lastTargetSwap
    if live and not row._tickPairLive and not wasFrozen and cast and (not swap or cast > swap) then
        local now = GetTime()
        row._tickLandAt = now
        if now >= cast and now - cast < 2 then row._tickTravel = now - cast end
        if ns.RecTicks then ns.RecTicks(row, spellID, fromCast, period, "landed") end
    end
    -- When the bar goes down: a DoT whose length is set by combo points ends there.
    if live then
        row._tickDownAt = nil
    elseif row._tickPairLive then
        row._tickDownAt = GetTime()
    end
    row._tickPairLive = live
end

-- Forever: a group entry's other member (Curse of Doom on a Curses row) is not this row's
-- DoT and must not restart its marks. Retail casts always arm.
function ns.CastArmsTicks(row, castID)
    if not ns.IS_FOREVER or castID == nil or issecret(castID) then return true end
    if castID == row.spellID or castID == row.baseSpellID then return true end
    local own = row._tickSpellID or row.spellID
    if ns.SameSpellByName ~= nil and ns.SameSpellByName(castID, own) == true then return true end
    if not ns.TickPeriodFor then return false end
    local pc, po = ns.TickPeriodFor(castID), ns.TickPeriodFor(own)
    return pc ~= nil and po ~= nil and pc == po
end

-- Forever, open world only: each target keeps its own cast, so swapping back times its
-- marks from the cast on it. Off in instances and whenever the target's GUID is secret.
local TARGET_KEYS = { "_tickCastAt", "_tickCastSpell", "_tickLandAt", "_tickDownAt",
    "_tickCPCast", "_tickCPDur", "_tickCPHasted", "_tickStart", "_tickEnd",
    "_tickLatchUnit", "_tickLatchGUID" }
local byTarget, curGUID = {}, nil
local TARGET_KEEP = 120

local function ReadableTargetGUID()
    if not ns.IS_FOREVER or not UnitGUID then return nil end
    if IsInInstance and IsInInstance() then return nil end
    local ok, guid = pcall(UnitGUID, "target")
    if not ok or guid == nil or issecret(guid) or type(guid) ~= "string" then return nil end
    return guid
end

local function Snapshot(row)
    local s = {}
    for _, k in ipairs(TARGET_KEYS) do s[k] = row[k] end
    return s
end

local function Prune(now)
    for guid, rows in pairs(byTarget) do
        local keep = false
        for _, s in pairs(rows) do
            if s._tickCastAt and now - s._tickCastAt < TARGET_KEEP then keep = true break end
        end
        if not keep then byTarget[guid] = nil end
    end
end

-- Paired DoT rows only: an unpaired row is a channel or a self latch, not tied to a target.
local function PerTarget(row)
    return row.cooldownID ~= nil and row._tickPairCd ~= nil
end

-- After a cast arms a row: remember it against the current target.
function ns.TickNoteTarget(row)
    local guid = ReadableTargetGUID()
    if not guid or not PerTarget(row) then return end
    curGUID = guid
    byTarget[guid] = byTarget[guid] or {}
    byTarget[guid][row.cooldownID] = Snapshot(row)
end

-- On a target change: file every paired row's state under the old target, then load the
-- new target's, or none, so a DoT never cast on it draws no marks. With no target, a
-- secret GUID or inside an instance the rows keep their state, as before.
function ns.TickTargetSwap(rows)
    local guid = ReadableTargetGUID()
    if guid == curGUID then return end
    for _, row in ipairs(rows) do
        if PerTarget(row) then
            local cd = row.cooldownID
            if curGUID then
                byTarget[curGUID] = byTarget[curGUID] or {}
                byTarget[curGUID][cd] = Snapshot(row)
            end
            if guid then
                local s = byTarget[guid] and byTarget[guid][cd]
                for _, k in ipairs(TARGET_KEYS) do row[k] = s and s[k] or nil end
            end
        end
    end
    curGUID = guid
    Prune(GetTime())
end

local function CastAnchor(row, fromCast)
    local cast = row._tickCastAt
    if fromCast or not ns.IS_FOREVER then return cast end
    local land = row._tickLandAt
    if land and land >= cast - 0.05 and land - cast < 2 then return land end
    return cast + (row._tickTravel or 0)
end

-- Any client: the target's GUID, or nil when there is none or it is secret.
local function TargetGUID()
    if not UnitGUID then return nil end
    local ok, guid = pcall(UnitGUID, "target")
    if not ok or guid == nil or issecret(guid) or type(guid) ~= "string" then return nil end
    return guid
end

-- A latch taken from the target belongs to that target. True when the current target is
-- that one, or when either GUID cannot be read.
local function LatchHere(row)
    if row._tickLatchUnit ~= "target" or not row._tickLatchGUID then return true end
    local guid = TargetGUID()
    return guid == nil or guid == row._tickLatchGUID
end

-- Proof that the current target IS the latch's own: both GUIDs readable and equal. Only
-- then may a target read or a dead target drop the latch.
local function LatchProvenHere(row)
    if row._tickLatchUnit ~= "target" then return true end
    return row._tickLatchGUID ~= nil and TargetGUID() == row._tickLatchGUID
end

local function TargetDead()
    if not UnitIsDead then return false end
    local ok, dead = pcall(UnitIsDead, "target")
    return ok and not issecret(dead) and dead == true
end

-- Read on whichever unit carries it, then LATCHED: a momentary unreadable read must not
-- blank marks that are still running. A readable read with no copy of the player's, or a
-- dead target, drops the latch; a latch from another target is kept but not drawn.
function ns.TickWindow(row, spellID, fromCast, haste)
    local unit = row._tickUnit or "player"
    local st, startT, endT = ReadOn(spellID, unit)
    local latchSt = (row._tickLatchUnit or unit) == unit and st or nil
    if st ~= "aura" and not row._tickUnit then
        local st2, s2, e2 = ReadOn(spellID, "target")
        if row._tickLatchUnit == "target" then latchSt = st2 end
        if st2 == "aura" then unit, st, startT, endT = "target", st2, s2, e2 end
    end
    if st == "aura" then
        row._tickSrc = "aura"
        row._tickStart, row._tickEnd = startT, endT
        row._tickLatchUnit = unit
        row._tickLatchGUID = unit == "target" and TargetGUID() or nil
        return startT, endT
    end
    if row._tickEnd and LatchProvenHere(row)
        and (latchSt == "none" or (row._tickLatchUnit == "target" and TargetDead())) then
        row._tickStart, row._tickEnd, row._tickLatchUnit, row._tickLatchGUID = nil, nil, nil, nil
    end
    local now = GetTime()
    -- Forever: a cast after the latched start is a refresh the latch never saw.
    local recast = ns.IS_FOREVER and row._tickCastAt and row._tickStart and row._tickCastAt > row._tickStart
    -- A target that provably has no copy of the player's never shows the latch, even one
    -- whose own target cannot be told.
    local shownHere = LatchHere(row) and not (row._tickLatchUnit == "target" and latchSt == "none")
    if row._tickEnd and now <= row._tickEnd and not recast and shownHere then
        row._tickSrc = "latch"
        return row._tickStart, row._tickEnd
    end
    row._tickSrc = "cast"
    -- Forever keeps every aura secret for all of combat, so a paired DoT is timed
    -- from its cast there too.
    if (fromCast or ns.IS_FOREVER) and row._tickCastAt then
        -- Forever ranks differ in length (Corruption 12 to 18 s); the rank cast decides it.
        local lenID = CastRank(row, spellID, ns.TickDurationFor)
        local duration, dHasted = ns.TickDurationFor(lenID)
        local upTo = ns.TickDurationIsMax and ns.TickDurationIsMax(lenID)
        -- A combo point length: base plus per point for the points this cast spent,
        -- read once per cast; without a readable count it stays at its maximum.
        if upTo and duration and ns.TickDurationForCP then
            local castAt = row._tickCastAt
            if row._tickCPCast ~= castAt then
                row._tickCPCast = castAt
                local cp, why = CPForCast(castAt)
                local d, h
                if cp then d, h = ns.TickDurationForCP(lenID, cp) end
                row._tickCPDur, row._tickCPHasted = d, h
                if ns.RecTickCP then ns.RecTickCP(row, lenID, cp or why, d or duration, d and "cp" or "max") end
            end
            if row._tickCPDur then duration, dHasted = row._tickCPDur, row._tickCPHasted end
        end
        -- Talent, rune and class length modifiers the player has, worked out once per cast.
        if MODS and duration and MODS[lenID] then
            local castAt = row._tickCastAt
            if row._tickModCast ~= castAt or row._tickModID ~= lenID or row._tickModBase ~= duration then
                row._tickModCast, row._tickModID, row._tickModBase = castAt, lenID, duration
                local applied
                row._tickModDur, applied = ModifiedLength(lenID, duration)
                if ns.RecTickMods then ns.RecTickMods(row, lenID, applied, duration, row._tickModDur) end
            end
            duration = row._tickModDur
        end
        if duration then
            if dHasted then
                if not haste then return nil end
                duration = duration / haste
            end
            local anchor = CastAnchor(row, fromCast)
            local endT = anchor + duration
            -- The paired bar going down is the real end, for any length worked out
            -- from data (combo points, talents, an unreadable talent rank).
            local down = row._tickDownAt
            if not fromCast and down and down > anchor and down < endT then
                endT = down
            end
            return anchor, endT
        end
    end
    return nil
end

function ns.UpdateDotTicks(row)
    if not CONFIG.dotTicks then
        if ns.RecTicks then ns.RecTicks(row, nil, nil, 0, "off") end
        HideFrom(row, 1)
        return
    end
    local spellID, fromCast = TickSpell(row)
    if not spellID then
        HideFrom(row, 1)
        return
    end
    local periodID = CastRank(row, spellID, Period)
    local period, pHasted = ns.TickPeriodFor(periodID)
    if not period then
        if ns.RecTicks then ns.RecTicks(row, spellID, fromCast, 0, "no period") end
        HideFrom(row, 1)
        return
    end
    if PMODS and PMODS[periodID] then period = ModifiedLength(periodID, period, PMODS) end
    local haste = ns.HasteMultiplier()
    if pHasted then
        if not haste then
            if ns.RecTicks then ns.RecTicks(row, spellID, fromCast, 0, "haste unknown") end
            HideFrom(row, 1)
            return
        end
        period = period / haste
    end
    if period <= 0.05 then
        HideFrom(row, 1)
        return
    end

    if ns.IS_FOREVER and not fromCast then WatchLanding(row, spellID, fromCast, period) end
    local startT, endT = ns.TickWindow(row, spellID, fromCast, haste)
    -- Marks need backing the game shows: an aura read, the paired bar, or for an unpaired
    -- row a channel of its own spell. A missed cast has none.
    local src, backed = row._tickSrc
    if src == "aura" then
        backed = true
    elseif not fromCast then
        if ns.IS_FOREVER then
            backed = row._tickPairLive == true
        else
            -- A frameless slotted lane keeps its bar shown while the aura is down.
            backed = row.buffBar ~= nil and row.buffBar:IsShown() and not row._slotFL1 and true or false
        end
    elseif src == "latch" then
        backed = true
    else
        local chID = UnitChannelInfo and select(8, UnitChannelInfo("player"))
        backed = chID ~= nil and not issecret(chID)
            and (chID == spellID or chID == row.spellID or chID == row.baseSpellID
                or (ns.SameSpellByName ~= nil and ns.SameSpellByName(chID, spellID)))
            or false
    end
    if ns.RecTicks then
        local why = not startT and "no window" or (GetTime() > endT and "expired")
            or (not backed and (fromCast and "unpaired, not channelling" or "pair not shown")) or "drawn"
        ns.RecTicks(row, spellID, fromCast, period, why)
    end
    if not startT or not endT or GetTime() > endT or not backed then
        HideFrom(row, 1)
        return
    end

    local now = GetTime()
    local barOffset = ns.GetBarOffset()
    local height = row:GetHeight()
    -- Notches along the top edge, not full-height rules: the bar under them is
    -- the thing being read.
    local notchH = math.max(2, height * 0.35)
    local width = CONFIG.dotTickWidth or 1
    local colour = CONFIG.dotTickColor or {1, 1, 1, 0.45}
    local anchor = ns.linesOverlay or row
    local overlayLeft = anchor:GetLeft()
    local onePx = ns.OnePxForFrame(anchor)
    local shown = 0

    -- Start at the first tick that can be inside the window. Counting from tick 1
    -- spends the budget on ticks that already scrolled off, so a long fast DoT drew
    -- nothing. floor+1, not ceil: a tick landing exactly on the edge is excluded.
    local firstK = math.floor((now - CONFIG.past - startT) / period) + 1
    if firstK < 1 then firstK = 1 end
    -- A hasted DoT ends with a partial tick at expiry, after the last whole period;
    -- that tick is drawn at endT unless a whole-period tick already sits there.
    local lastWhole = math.floor((endT - startT) / period + 0.01)
    local extra = (endT - (startT + lastWhole * period)) > 0.05
    for k = firstK, firstK + MAX_MARKS - 1 do
        local at = startT + k * period
        if at > endT + 0.01 then
            if not extra then break end
            at, extra = endT, false
        end
        local offset = at - now
        if offset > -CONFIG.past and offset < CONFIG.future then
            shown = shown + 1
            local x = barOffset + ns.TimeToPixel(offset)
            if overlayLeft and onePx and onePx > 0 then
                x = math.floor((overlayLeft + x) / onePx + 0.5) * onePx - overlayLeft
            end
            local m = Mark(row, shown)
            m:SetColorTexture(colour[1], colour[2], colour[3], colour[4] or 1)
            m:ClearAllPoints()
            m:SetSize(width, notchH)
            m:SetPoint("TOPLEFT", row, "TOPLEFT", x, 0)
            m:Show()
        end
    end
    HideFrom(row, shown + 1)
end
