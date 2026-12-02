-- EventHorizon Infall: the one answer to "is this spell procced", for bars and the icon strip.

-- Two sources. Overlay (both clients): Blizzard's activation glow, read live and never cached.
-- Reactive (Forever only): spells the game unlocks after a combat event (Reactive.lua),
-- lit while C_Spell.IsSpellUsable says usable, keyed by spell name so every rank agrees.

local ns = EventHorizon_Infall
local issecret = issecretvalue or function() return false end

local REACTIVE = ns.IS_FOREVER and ns.REACTIVE_FOREVER or nil
local TICK = 0.25
local SUSPECT_AFTER = 30

local subscribers = {}
local loggedOverlay = {}    -- [spellID] = last overlay answer logged, so repeated events log once
local knownByName = {}      -- [name] = the known rank id sampled for it
local lit = {}              -- [name] = one open window: id, since, and the timing fields below
local ticker

function ns.OnProcChanged(fn)
    subscribers[#subscribers + 1] = fn
end

-- Each subscriber runs on its own: one that errors reaches the installed error handler
-- (the report's error list) with its stack, and the rest still run.
local function Dispatch(spellID, on, source)
    local handler = geterrorhandler()
    for i = 1, #subscribers do
        local fn = subscribers[i]
        xpcall(function() return fn(spellID, on, source) end, handler)
    end
end

-- true or false; nil only when the game could not be asked. A secret answer counts as false.
local function Overlayed(spellID)
    local api = C_SpellActivationOverlay
    if not api or not api.IsSpellOverlayed then return false end
    local ok, on = pcall(api.IsSpellOverlayed, spellID)
    if not ok then return nil end
    return (on and not issecret(on)) and true or false
end

-- A name that cannot be read yet comes back nil and is asked again next time (Core's cache).
local function NameOf(spellID)
    local n = ns.SpellNamePlain and ns.SpellNamePlain(spellID)
    return (type(n) == "string" and n ~= "") and n or nil
end

-- The reactive half: an open window for this spell's name. Always false on retail.
local function ReactiveOn(spellID)
    if not REACTIVE or not next(lit) then return false end
    local name = NameOf(spellID)
    return name ~= nil and lit[name] ~= nil
end

-- true when either half is on; nil only when the glow could not be read and no window is
-- open (the reactive half is always readable); otherwise false.
function ns.ProcActive(spellID)
    if spellID == nil or issecret(spellID) then return false end
    if ReactiveOn(spellID) then return true end
    return Overlayed(spellID)
end

-- The counted window's DurationObject and end time while its name is lit. False (the lane draws
-- nothing, the icon still glows) while lit uncounted and from a counted window's end until it closes.
-- Nil when no reactive window is lit, and on retail.
function ns.ProcWindow(spellID)
    if not REACTIVE or spellID == nil or issecret(spellID) or not next(lit) then return nil end
    local name = NameOf(spellID)
    local info = name and lit[name]
    if not info then return nil end
    if not info.dur then return false end
    if GetTime() >= info.ends then return false end
    return info.dur, info.ends
end

-- Overlay events on both clients: always dispatched, never compared with a cached answer.
local frame = CreateFrame and CreateFrame("Frame")
if frame then
    pcall(frame.RegisterEvent, frame, "SPELL_ACTIVATION_OVERLAY_GLOW_SHOW")
    pcall(frame.RegisterEvent, frame, "SPELL_ACTIVATION_OVERLAY_GLOW_HIDE")
end
local OnReactiveEvent

local function OnEvent(_, event, spellID, a2, a3)
    local show = event == "SPELL_ACTIVATION_OVERLAY_GLOW_SHOW"
    if show or event == "SPELL_ACTIVATION_OVERLAY_GLOW_HIDE" then
        if spellID == nil or issecret(spellID) then return end
        if ns.RecProc and loggedOverlay[spellID] ~= show then ns.RecProc(spellID, "overlay", show, "event") end
        loggedOverlay[spellID] = show
        -- The event is the overlay's answer; a live read inside HIDE can still say true.
        Dispatch(spellID, show or ReactiveOn(spellID), "overlay")
    elseif OnReactiveEvent then
        OnReactiveEvent(event, spellID, a2, a3)
    end
end
if frame then frame:SetScript("OnEvent", OnEvent) end

-- Forever reactive source from here down; retail returns before registering anything.
if not REACTIVE or not frame then return end

local WINDOW = ns.REACTIVE_WINDOW_FOREVER or {}
local RESTART = ns.REACTIVE_RESTART_FOREVER or {}
local SILENT = ns.REACTIVE_SILENT_FOREVER or {}
-- GRACE: the game's off edge trails a window's end by up to half a second.
local GRACE, CAST_GAP = 0.5, 0.4
-- The opening trigger's UNIT_COMBAT report trails the usable edge by up to 1.5 s.
local OPENER_LAG = 1.6
local ARM_EVENTS = { "UNIT_COMBAT", "UNIT_SPELLCAST_SUCCEEDED" }

local remapPending = false
local prevKnown = {}
local pending = {}          -- [name] = GetTime() of a trigger report while that name was not lit
local owed = {}             -- [name] = GetTime() of an edge whose own trigger report has not arrived yet
local castAt = {}           -- [name] = GetTime() of the player's last cast while that name was lit or closing
local ownCastAt = {}        -- [name] = GetTime() of the player's last cast of that spell itself
local closing = {}          -- closed windows, oldest first, waiting for Settle to sort their close
local silentOn = {}         -- [state] = a silent opener for that state is active, or cannot be told
local silentFresh, blind, armed, castsArmed = false, false, false, false
local Sample, Settle, ArmCasts

local function Plain(v)
    if issecret(v) then return nil end
    return v
end

local function OnTick() Sample("timer") end

local function UpdateTicker()
    if next(lit) then
        if not ticker and C_Timer and C_Timer.NewTicker then
            ticker = C_Timer.NewTicker(TICK, OnTick)
        end
    elseif ticker then
        ticker:Cancel()
        ticker = nil
    end
    if ArmCasts then ArmCasts() end
end

local function ArmEvent(e, on)
    if on then
        pcall(frame.RegisterUnitEvent, frame, e, "player")
    else
        pcall(frame.UnregisterEvent, frame, e)
    end
end

-- UNIT_COMBAT is listened to only while a counted spell is known.
local function Arm(on)
    if on == armed then return end
    armed = on
    ArmEvent(ARM_EVENTS[1], on)
end

-- The player's casts are listened to while any window is lit or waits for its close verdict.
ArmCasts = function()
    local on = next(lit) ~= nil or #closing > 0
    if on == castsArmed then return end
    castsArmed = on
    ArmEvent(ARM_EVENTS[2], on)
end

-- Log only, while any reactive spell is known: the reactive combat text edge, and the target's
-- dodge, parry or block (the trigger Overpower's window needs and the player's UNIT_COMBAT never reports).
local probe = CreateFrame("Frame")
local probeText, probeTarget = false, false
local function ArmProbe(text, target)
    if text ~= probeText then
        probeText = text
        if text then pcall(probe.RegisterEvent, probe, "COMBAT_TEXT_UPDATE")
        else pcall(probe.UnregisterEvent, probe, "COMBAT_TEXT_UPDATE") end
    end
    if target ~= probeTarget then
        probeTarget = target
        if target then pcall(probe.RegisterUnitEvent, probe, "UNIT_COMBAT", "target")
        else pcall(probe.UnregisterEvent, probe, "UNIT_COMBAT") end
    end
end
probe:SetScript("OnEvent", function(_, event, a1, a2)
    if not ns.RecProcSignal then return end
    if event == "COMBAT_TEXT_UPDATE" then
        if not issecret(a1) and a1 == "SPELL_ACTIVE" then ns.RecProcSignal("ctext SPELL_ACTIVE") end
    elseif not issecret(a1) and a1 == "target" and not issecret(a2)
        and (a2 == "DODGE" or a2 == "PARRY" or a2 == "BLOCK") then
        ns.RecProcSignal("target " .. a2)
    end
end)

local function LogClose(info)
    if ns.RecProc then
        ns.RecProc(info.id, "reactive", false, info.via, info.closeAt - info.since, info.usable,
            info.closeNoPower, info)
    end
end

-- Any known rank carries the same aura state; the highest id is the one sampled and logged.
-- "Cannot tell" (a loading screen) keeps a name's previous rank; an unreadable name retries.
local function Remap()
    prevKnown, knownByName = knownByName, prevKnown
    wipe(knownByName)
    remapPending = false
    local counted = false
    for id in pairs(REACTIVE) do
        local known = ns.KnownSpell and ns.KnownSpell(id)
        local name = known ~= false and NameOf(id) or nil
        if known == true and name then
            if not knownByName[name] or id > knownByName[name] then knownByName[name] = id end
        elseif known == nil and name and prevKnown[name] then
            knownByName[name] = prevKnown[name]
        elseif known == true or known == nil then
            remapPending = true
        end
    end
    for _, id in pairs(knownByName) do
        if RESTART[id] then counted = true end
    end
    Arm(counted)
    ArmProbe(next(knownByName) ~= nil, next(knownByName) ~= nil)
    local now = GetTime()
    for name, info in pairs(lit) do
        if not knownByName[name] then
            lit[name] = nil
            info.close, info.closeAt, info.via = "rebuild", now, "rebuild"
            LogClose(info)
            Dispatch(info.id, Overlayed(info.id) == true, "reactive")
        end
    end
    UpdateTicker()
end

local function AskSilent()
    if not ns.ModActive then return end
    local sure = true
    for state, list in pairs(SILENT) do
        local on = false
        for i = 1, #list do
            local k = ns.ModActive(list[i][1], list[i][2] or nil)
            if k == nil then sure = false end
            if k ~= false then on = true end
        end
        silentOn[state] = on
    end
    silentFresh = sure
end

-- DotTicks calls this after it forgets known talents, runes and gear.
function ns.OnModsChanged()
    silentFresh = false
    AskSilent()
end

local function Countable()
    return C_DurationUtil and C_DurationUtil.CreateDuration and C_Timer and C_Timer.After
end

-- A counted window: one DurationObject from the trigger time, and Settle after its end.
local function Count(info, start, now)
    local dur = C_DurationUtil.CreateDuration()
    dur:SetTimeFromStart(start, info.len)
    info.dur, info.start, info.ends, info.corrob, info.why = dur, start, start + info.len, now - start, nil
    info.rescheduled = nil
    C_Timer.After(start + info.len + 0.05 - now, Settle)
end

-- Every trigger restarts the window: the countdown starts again from that report.
local function RestartWindow(info, start, now)
    local dur = C_DurationUtil.CreateDuration()
    dur:SetTimeFromStart(start, info.len)
    info.dur, info.start, info.ends, info.restarts, info.rescheduled = dur, start, start + info.len, info.restarts + 1, nil
    info.why = nil
    C_Timer.After(start + info.len + 0.05 - now, Settle)
    Dispatch(info.id, true, "window")
end

-- The lane draws nothing; the glowing icon is what the game shows while the spell is usable.
local function Uncount(info, why)
    info.dur, info.why = nil, why
    Dispatch(info.id, true, "window")
end

-- The window counts from the latest trigger heard while the spell was not lit (a dodge during its
-- cooldown or while short of power), else from the usable edge, whatever opened it. An edge with
-- no trigger heard yet owes one: its own report, arriving late, is not a second trigger.
local function OpenWindow(name, info, now)
    local state = REACTIVE[info.id]
    local len = WINDOW[state] and WINDOW[state] / 1000 or nil
    info.state, info.len, info.restarts = state, len, 0
    info.shadowEnd = len and info.since + len or nil
    local heard = pending[name]
    pending[name] = nil
    if not len or not Countable() then info.why = "nolength" return end
    -- A restart the player cannot hear would end the countdown early: glow only. That is
    -- every window with no restart signal (the target dodging again, another kill).
    if not RESTART[info.id] then info.why = "unheard" return end
    if blind then info.why = "blind" return end
    if heard and now - heard < len then
        owed[name] = nil
        info.from = "trigger"
        Count(info, heard, now)
        return
    end
    owed[name] = RESTART[info.id] and now or nil
    info.from = "edge"
    Count(info, now, now)
end

-- The verdict on a close, by where it falls on the window's timeline.
local function Classify(name, info)
    local at, cast = info.closeAt, castAt[name]
    local own = ownCastAt[name]
    local ends = info.ends or info.shadowEnd
    if own and own >= info.since and own <= at + TICK and at - own <= CAST_GAP then return "cast" end
    if ends and at >= ends - TICK and at >= info.since + TICK then return "expired" end
    if cast and cast >= info.since and cast <= at + TICK and at - cast <= CAST_GAP then return "cast" end
    if not ends then return "ended" end
    if at < info.since + TICK then return "flicker" end
    return "early"
end

local function CloseWindow(name, info, now, via, usable, noPower)
    info.closeAt, info.via, info.usable, info.closeNoPower = now, via, usable, noPower
    if noPower == true then
        info.close = "power"
        LogClose(info)
        return
    end
    if not (C_Timer and C_Timer.After) then
        info.close = Classify(name, info)
        LogClose(info)
        return
    end
    info.name = name
    closing[#closing + 1] = info
    C_Timer.After(0, Settle)
end

-- Samples every known reactive spell, then dispatches the changes.
Sample = function(via)
    local now = GetTime()
    local changes
    for name, id in pairs(knownByName) do
        local ok, usable, noPower = pcall(C_Spell.IsSpellUsable, id)
        if ok and usable ~= nil and not issecret(usable) then
            local on = usable == true
            local was = lit[name]
            if on and not was then
                local info = { id = id, since = now, noPower = noPower }
                lit[name] = info
                OpenWindow(name, info, now)
                changes = changes or {}
                changes[#changes + 1] = { id, true, via, 0, usable, noPower, info }
            elseif not on and was then
                lit[name] = nil
                CloseWindow(name, was, now, via, usable, noPower)
                changes = changes or {}
                changes[#changes + 1] = { id, false }
            elseif on and was and not was.suspect and now - was.since > SUSPECT_AFTER then
                was.suspect = true
                if ns.RecProc then ns.RecProc(id, "reactive", true, "suspect", now - was.since, usable, noPower) end
            end
        end
    end
    UpdateTicker()
    if not changes then return end
    for i = 1, #changes do
        local c = changes[i]
        if c[2] and ns.RecProc then ns.RecProc(c[1], "reactive", true, c[3], c[4], c[5], c[6], c[7]) end
        Dispatch(c[1], c[2] or Overlayed(c[1]) == true, "reactive")
    end
end

-- Sorts closes from an earlier frame, samples, then ends a counted window the game outran.
Settle = function()
    local now = GetTime()
    local n, kept = #closing, 0
    for i = 1, n do
        local info = closing[i]
        if info.closeAt < now then
            info.close = Classify(info.name, info)
            LogClose(info)
        else
            kept = kept + 1
            closing[kept] = info
        end
    end
    for i = n, kept + 1, -1 do closing[i] = nil end
    Sample("expiry")
    for _, info in pairs(lit) do
        if info.dur and now >= info.ends then
            if now >= info.ends + GRACE then
                -- Still usable past the end: the report taken as the opener's was a second trigger.
                local maybe = info.maybe
                info.maybe = nil
                if maybe and maybe + info.len > now then
                    info.act = "late"
                    RestartWindow(info, maybe, now)
                else
                    Uncount(info, "overran")
                end
            elseif not info.rescheduled then
                info.rescheduled = true
                C_Timer.After(info.ends + GRACE + 0.05 - now, Settle)
            end
        end
    end
end

-- A secret action or flag: restarts can no longer be heard, so every window a trigger restarts
-- shows the glow only, lit ones included, until the next loading screen.
local function GoBlind()
    if blind then return end
    blind = true
    if ns.RecProcSignal then ns.RecProcSignal("restart signal secret") end
    for _, info in pairs(lit) do
        if info.dur and RESTART[info.id] then Uncount(info, "blind") end
    end
end

-- The player's own dodge, parry, block or partial block, read before any compare.
local function Classifier(action, flag)
    if issecret(action) or issecret(flag) then return "blind" end
    if action == "DODGE" or action == "PARRY" or action == "BLOCK" then return action end
    if action == "WOUND" and (flag == "BLOCK" or flag == "BLOCK_REDUCED") then return "PBLOCK" end
    return nil
end

local function OnCombat(unit, action, flag)
    if Plain(unit) ~= "player" then return end
    local key = Classifier(action, flag)
    if not key then return end
    if key == "blind" then GoBlind() return end
    if blind then return end
    if ns.RecProcSignal then ns.RecProcSignal("combat " .. key) end
    local now = GetTime()
    for name, id in pairs(knownByName) do
        local modes = RESTART[id]
        if modes and modes[key] then
            local info = lit[name]
            if owed[name] and now - owed[name] <= OPENER_LAG then
                -- The report of the trigger that opened the window, even when it closed already.
                owed[name] = nil
                if info then info.maybe = now end
            elseif not info then
                owed[name] = nil
                pending[name] = now
            elseif info.dur then
                owed[name] = nil
                info.act = key
                RestartWindow(info, now, now)
            elseif info.len and Countable() then
                owed[name] = nil
                info.act = key
                Count(info, now, now)
                if ns.RecProc then ns.RecProc(info.id, "reactive", true, "promoted", 0, nil, nil, info) end
                Dispatch(info.id, true, "window")
            end
        end
    end
end

-- Any of the player's casts can spend a window (a melee special uses its charge), so every
-- lit or closing name takes the cast time; a cast of the spell itself is kept apart.
local function OnCast(unit, spellID)
    if Plain(unit) ~= "player" then return end
    local now = GetTime()
    local castName = spellID ~= nil and not issecret(spellID) and NameOf(spellID) or nil
    if castName and knownByName[castName] then ownCastAt[castName] = now end
    for name in pairs(lit) do castAt[name] = now end
    for i = 1, #closing do
        local name = closing[i].name
        if name then castAt[name] = now end
    end
end

for _, e in ipairs({ "SPELL_UPDATE_USABLE", "SPELLS_CHANGED", "PLAYER_ENTERING_WORLD", "UPDATE_SHAPESHIFT_FORM" }) do
    pcall(frame.RegisterEvent, frame, e)
end
OnReactiveEvent = function(event, a1, a2, a3)
    if event == "UNIT_COMBAT" then return OnCombat(a1, a2, a3) end
    if event == "UNIT_SPELLCAST_SUCCEEDED" then return OnCast(a1, a3) end
    if event == "PLAYER_ENTERING_WORLD" then
        blind = false
        wipe(pending)
        wipe(owed)
    end
    if event ~= "SPELL_UPDATE_USABLE" or remapPending then Remap() end
    Sample(event == "SPELL_UPDATE_USABLE" and "event" or event)
end
