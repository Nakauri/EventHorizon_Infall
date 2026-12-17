-- EventHorizon Infall, Report
-- Our errors and blocked actions raise one chat link per session; the window copies
-- a plain text report. Nothing runs per frame; no secret is ever written.

local ns = EventHorizon_Infall
local ADDON = ns.ADDON_NAME

local GITHUB_URL = "https://github.com/Nakauri/EventHorizon_Infall/issues"
local DISCORD_URL = "https://discord.gg/mR8xUUK"
local LOG_SMALL, LOG_DETAILED = 300, 12000
local WINDOW_LINES = 1000
local MAX_ERRORS, MAX_BLOCKED, MAX_FLASHES = 25, 30, 50
local SECRET_ERR = "Secret values are only allowed during untainted execution"

local R = {}
ns.Report = R

-- InfallDB exists from Core.lua's file load, but SavedVariables replace it at ADDON_LOADED;
-- anything written before then is thrown away, so nothing is written until then.
local svReady = false

local function DB()
    if not svReady or not InfallDB then return nil end
    local d = InfallDB.report
    if type(d) ~= "table" then
        d = {}
        InfallDB.report = d
    end
    if type(d.log) ~= "table" then d.log, d.head = {}, 0 end
    if type(d.errors) ~= "table" then d.errors = {} end
    if type(d.blocked) ~= "table" then d.blocked = {} end
    if type(d.head) ~= "number" then d.head = 0 end
    return d
end

local function Readable(v)
    if v == nil then return "nil" end
    if issecretvalue and issecretvalue(v) then return "<secret>" end
    if canaccessvalue and not canaccessvalue(v) then return "<secret>" end
    return tostring(v)
end

-- One clock: wall time advanced by GetTime. time() is whole seconds, so a frame waits for the
-- second to turn over and re-anchors to within a frame (forward only), so stamps line up with
-- the game's combat log to the millisecond.
local clockBase, clockExact, clockFrame
local function Calibrate()
    if clockExact or clockFrame or not CreateFrame then return end
    clockFrame = CreateFrame("Frame")
    -- The turnover counts only between two consecutive frames: a frame after a loading
    -- screen sees a second that turned over long ago (a 0.83 s offset, 12-01).
    local last
    clockFrame:SetScript("OnUpdate", function(self)
        local s = time()
        if last and s ~= last then
            clockBase, clockExact = s - GetTime(), true
            self:SetScript("OnUpdate", nil)
        end
        last = s
    end)
end
local function StampAt(now, ms)
    clockBase = clockBase or (time() - now)
    Calibrate()
    local t = clockBase + now
    if ms then
        return date("%H:%M:%S", math.floor(t)) .. string.format(".%03d", math.floor((t % 1) * 1000))
    end
    return date("%H:%M:%S", math.floor(t)) .. string.format(".%02d", math.floor((t % 1) * 100))
end
local function Stamp() return StampAt(GetTime()) end

local function SpellLabel(id)
    local ok, name = pcall(C_Spell.GetSpellName, id)
    name = ok and name and Readable(name) or "?"
    return name .. " (" .. Readable(id) .. ")"
end

-- The change log, icon flashes and history run only with debug logging on: always in
-- alpha and beta builds, otherwise only when the player ticks it. Players on a public
-- release record nothing but Infall's own errors and blocked actions.
local logOn, preRelease = false, false

local function UpdateLogOn()
    local d = DB()
    local v = C_AddOns.GetAddOnMetadata(ADDON, "Version") or ""
    preRelease = (v:find("alpha", 1, true) or v:find("beta", 1, true)) and true or false
    logOn = (d and d.detailed or preRelease) and true or false
end

function R.Log(text)
    if not logOn then return end
    local d = DB()
    if not d then return end
    local cap = LOG_DETAILED
    d.head = (d.head % cap) + 1
    d.log[d.head] = Stamp() .. " " .. text
    d.cap = cap
end

-- One line per row whenever its charge state changes. Feeds run 10 to 20 times a
-- second in combat, so repeats carry no information and are never written.
function ns.RecCharge(row, recharging, cdShown, timed)
    if not logOn then return end
    -- Combat is not in the signature: the combat start and end lines already mark it.
    -- cd is "?" when the hidden frame's shown state was secret (unknown, not off).
    local cd = cdShown == nil and "?" or (cdShown and "1" or "0")
    local sig = (recharging and "1" or "0") .. cd .. (timed and "1" or "0")
    if row._recSig == sig and row._recSpell == row.spellID then return end
    row._recSig, row._recSpell = sig, row.spellID
    R.Log(string.format("charge %s recharging=%s cd=%s timed=%s combat=%d",
        SpellLabel(row.spellID), sig:sub(1, 1), cd, sig:sub(3, 3), InCombatLockdown() and 1 or 0))
end

-- Per combat counts of repeated reads (charge info, tick aura scans), one line each at
-- combat end with the rate, so a read that runs every frame shows as a number.
local readCounts, combatStartT = {}, nil
function ns.RecCount(kind, id)
    if not logOn or not combatStartT or id == nil or (issecretvalue and issecretvalue(id)) then return end
    local byId = readCounts[kind]
    if not byId then
        byId = {}
        readCounts[kind] = byId
    end
    byId[id] = (byId[id] or 0) + 1
end
function ns.RecChargeRead(row) ns.RecCount("chargereads", row.spellID) end

local function FlushCounts()
    local secs = combatStartT and (GetTime() - combatStartT) or 0
    combatStartT = nil
    if secs <= 0 then wipe(readCounts) return end
    for kind, byId in pairs(readCounts) do
        for id, n in pairs(byId) do
            R.Log(string.format("%s %s n=%d secs=%.1f hz=%.1f", kind, SpellLabel(id), n, secs, n / secs))
        end
    end
    wipe(readCounts)
end

-- One line when a charge row builds its past tracks for a new spell or lane count.
function ns.RecChargePast(row, lanes, ringN)
    if not logOn then return end
    if row._recCpSpell == row.spellID and row._recCpLanes == lanes then return end
    row._recCpSpell, row._recCpLanes = row.spellID, lanes
    R.Log(string.format("chargepast %s lanes=%d ringN=%d", SpellLabel(row.spellID), lanes, ringN or 0))
end

-- One line when a cooldown row's "real cooldown running" verdict changes; src says whether
-- the hidden frame answered plainly or the NeverSecret flags decided.
function ns.RecCdRow(row, sid, on, src)
    if not logOn then return end
    R.Log(string.format("cdrow %s run=%d src=%s combat=%d", SpellLabel(sid), on and 1 or 0,
        Readable(src), InCombatLockdown() and 1 or 0))
end

-- One line when the NeverSecret isActive behind a live cooldown trail changes (the end oracle).
function ns.RecCdOracle(row, sid, active)
    if not logOn or row._recOracle == active then return end
    row._recOracle = active
    R.Log(string.format("cdoracle %s active=%s combat=%d", SpellLabel(sid), Readable(active),
        InCombatLockdown() and 1 or 0))
end

-- One line when the haste reading's source changes: the GCD total plain or secret, and the
-- cast time of reference spells (a candidate haste source with no secret annotation).
local HASTE_REF = { 19434, 686, 8936 }
function ns.RecHaste(src, mult)
    if not logOn or (R._hasteSrc == src and R._hasteMult == mult) then return end
    R._hasteSrc, R._hasteMult = src, mult
    local casts = {}
    for _, id in ipairs(HASTE_REF) do
        local ok, info = pcall(C_Spell.GetSpellInfo, id)
        local ct = ok and info and info.castTime
        casts[#casts + 1] = id .. "=" .. ((ct ~= nil and issecretvalue(ct)) and "secret" or Readable(ct))
    end
    R.Log(string.format("haste src=%s mult=%.3f casttime %s combat=%d", Readable(src),
        mult or 0, table.concat(casts, " "), InCombatLockdown() and 1 or 0))
end

-- One line when the icon strip's real cooldown verdict for a spell changes: which event
-- routing decided it, the event's spell and start recovery category, and the raw fields.
-- Each spell's last sample also rides on its next flash (a Concussive Shot blip lost it, 11-06).
local lastCd = {}
function ns.RecCdSample(sid, event, source, on, cd, evSpell, evSRC)
    if not logOn then return end
    local active, gcd, cat, rec, enabled = nil, nil, nil, nil, nil
    if cd then
        active, gcd, cat = cd.isActive, cd.isOnGCD, cd.activeCategory
        rec, enabled = cd.timeUntilEndOfStartRecovery, cd.isEnabled
    end
    if sid ~= nil and not (issecretvalue and issecretvalue(sid)) then
        lastCd[sid] = { GetTime(), string.format("src=%s on=%d ev=%s evsrc=%s gcd=%s", Readable(source),
            on and 1 or 0, Readable(evSpell), Readable(evSRC), Readable(gcd)) }
    end
    R.Log(string.format("cdsample %s %s src=%s on=%d ev=%s evsrc=%s active=%s gcd=%s cat=%s rec=%s enabled=%s",
        Readable(sid), Readable(event), Readable(source), on and 1 or 0, Readable(evSpell), Readable(evSRC),
        Readable(active), Readable(gcd), Readable(cat), Readable(rec), Readable(enabled)))
end

-- One line per buff lane whenever its route or its Blizzard frame changes. Runs every
-- update tick, so the unchanged case is two table reads and two compares.
local function Field(frame, key)
    local ok, v = pcall(function() return frame[key] end)
    if not ok then return "err" end
    return Readable(v)
end

-- One line per Blizzard buff frame whenever the KIND of stack count it gives changes
-- (secret, number or none), never the count itself. Feeds the stack gate decision.
-- Runs on every stack read in test builds: no closure, no string until it logs.
local stackKind = {}
local function RawField(t, k) return t[k] end
function ns.RecStack(frame, source, value)
    if not logOn then return end
    local secret = issecretvalue and issecretvalue(value)
    local kind = value == nil and "none" or secret and "secret" or type(value)
    local okC, cdm = pcall(RawField, frame, "cooldownID")
    local key = (okC and cdm ~= nil and not (issecretvalue and issecretvalue(cdm))) and cdm or frame
    local okA, aura = pcall(RawField, frame, "auraInstanceID")
    local live = (okA and aura ~= nil) and 1 or 0
    -- A plain count is logged so a change is visible; a secret one only as its kind.
    local num = (kind == "number") and value or nil
    local st = stackKind[key]
    if st and st.source == source and st.kind == kind and st.live == live and st.num == num then return end
    if not st then
        st = {}
        stackKind[key] = st
    end
    st.source, st.kind, st.live, st.num = source, kind, live, num
    local n = num and tostring(num) or "-"
    local ac = ns.AuraCompat
    local restricted = ac and ac.AurasRestricted and ac.AurasRestricted()
    R.Log(string.format("stack cdm=%s aura=%d source=%s kind=%s n=%s restricted=%s combat=%d",
        Readable(cdm), live, source, kind, n, Readable(restricted), InCombatLockdown() and 1 or 0))
end

-- The first named ancestor of a Cooldown Manager frame, which is the viewer that owns
-- it. Shared: AuraCompat records it for the Settings tooltip.
function ns.ViewerName(frame)
    local f = frame
    for _ = 1, 4 do
        local ok, p = pcall(function() return f:GetParent() end)
        if not ok or not p then return "?" end
        local okN, name = pcall(function() return p:GetName() end)
        if okN and type(name) == "string" then return name end
        f = p
    end
    return "?"
end

-- One line per cooldown entry whenever the estimate branch sees its frame's aura
-- instance change between readable, secret and none.
local estimateGate = {}
-- Runs on every estimated lane pass in test builds: no closure, no string until it logs.
local estimateGateVia = {}
local function ReadIID(f) return f.auraInstanceID end
-- DoT tick marks: which aura a row ticks, from where, and why nothing drew. Once per change;
-- runs every update from DotTicks, so the unchanged case is four compares.
function ns.RecTicks(row, spellID, fromCast, period, why)
    if not logOn then return end
    if row._tickLogSpell == spellID and row._tickLogWhy == why
        and row._tickLogUnit == row._tickUnit and row._tickLogCast == fromCast then return end
    row._tickLogSpell, row._tickLogWhy = spellID, why
    row._tickLogUnit, row._tickLogCast = row._tickUnit, fromCast
    R.Log(string.format("ticks %s spell=%s cast=%s unit=%s fromCast=%s period=%.2f %s", Readable(row.spellName),
        Readable(spellID), Readable(row._tickCastSpell), Readable(row._tickUnit or "player"), Readable(fromCast),
        period or 0, why))
end

-- Once per cast of a DoT whose length is set by combo points: the points read for that
-- cast (a count, 0, nil or secret), the length used and where it came from (cp or max).
function ns.RecTickCP(row, spellID, cp, duration, source)
    if not logOn then return end
    R.Log(string.format("tickcp %s spell=%s cp=%s dur=%.2f %s", Readable(row.spellName),
        Readable(spellID), Readable(cp), duration or 0, source))
end

-- Once per Forever cast with length modifiers: which applied (ids or none), base and final length.
function ns.RecTickMods(row, spellID, applied, base, duration)
    if not logOn then return end
    R.Log(string.format("tickmods %s spell=%s mods=%s base=%.2f dur=%.2f", Readable(row.spellName),
        Readable(spellID), Readable(applied), base or 0, duration or 0))
end

-- A cast whose id differs from its row's spell (a Forever rank, a transform). Once per
-- row and cast id, so a new rank after a level up shows exactly once.
function ns.RecRankCast(row, castID)
    if not logOn or castID == nil or issecretvalue(castID) then return end
    row._rankLogged = row._rankLogged or {}
    if row._rankLogged[castID] then return end
    row._rankLogged[castID] = true
    local known = ns.KnownSpell and ns.KnownSpell(castID)
    R.Log(string.format("rank %s row=%s base=%s cast=%s cdm=%s known=%s", Readable(row.spellName),
        Readable(row.spellID), Readable(row.baseSpellID), Readable(castID), Readable(row.cooldownID), Readable(known)))
end

-- At a cast that arms tick marks: whether the target's GUID is readable, in and out of
-- combat, by instance type. Once per change of that state.
local tickTargetLast
function ns.RecTickTarget(row)
    if not logOn then return end
    local ok, guid = pcall(UnitGUID, "target")
    local state = (not ok and "error") or (guid == nil and "none") or (issecretvalue(guid) and "secret") or "readable"
    local pred = "n/a"
    if C_Secrets and C_Secrets.ShouldUnitIdentityBeSecret then
        local pok, v = pcall(C_Secrets.ShouldUnitIdentityBeSecret, "target")
        pred = (not pok and "error") or (issecretvalue(v) and "secret") or tostring(v)
    end
    local _, instType = IsInInstance()
    local key = state .. pred .. tostring(InCombatLockdown()) .. tostring(instType)
    if key == tickTargetLast then return end
    tickTargetLast = key
    R.Log(string.format("ticktarget %s guid=%s identitySecret=%s combat=%s inst=%s", Readable(row.spellName),
        state, pred, tostring(InCombatLockdown()), Readable(instType)))
end

local function Secs(v)
    if issecretvalue(v) or type(v) ~= "number" then return "-" end
    return string.format("%.2f", v)
end

-- A Forever reactive window's timing: on the open its length and whether it counts down,
-- on the close how it closed and how far the close fell from the window's end.
local function WindowText(on, w)
    if type(w) ~= "table" then return "" end
    local counted = w.dur ~= nil
    if on then
        return string.format(" len=%s counted=%s why=%s corrob=%s from=%s", Secs(w.len), tostring(counted),
            Readable(w.why), Secs(w.corrob), Readable(w.from))
    end
    local at = w.closeAt
    return string.format(" len=%s close=%s counted=%s why=%s act=%s restarts=%d shadow=%s corrob=%s endgap=%s from=%s maybe=%s",
        Secs(w.len), Readable(w.close), tostring(counted), Readable(w.why), Readable(w.act), w.restarts or 0,
        Secs(at and w.shadowEnd and at - w.shadowEnd), Secs(w.corrob), Secs(at and w.ends and at - w.ends),
        Readable(w.from), Secs(w.maybe and w.since and w.maybe - w.since))
end

-- A proc source edge: source, why it was seen, seconds it was on, and the raw usable pair.
function ns.RecProc(spellID, source, on, via, held, usable, noPower, window)
    if not logOn or spellID == nil or issecretvalue(spellID) then return end
    R.Log(string.format("proc %s %s %s via=%s held=%.2f usable=%s noPower=%s%s", SpellLabel(spellID),
        source, on and "on" or "off", Readable(via), held or 0, Readable(usable), Readable(noPower),
        WindowText(on, window)))
end

-- A Forever reactive restart signal that could not be read; once per loading screen.
function ns.RecProcSignal(text)
    if not logOn then return end
    R.Log("proc " .. tostring(text))
end

-- Channel start: every power cost row as the game reports it, plus max power, so one
-- channel settles whether costPerSec is an amount or a percent.
function ns.RecChannelCost(spellID, powerType)
    if not logOn or spellID == nil or issecretvalue(spellID) then return end
    local fn = (C_Spell and C_Spell.GetSpellPowerCost) or GetSpellPowerCost
    if not fn then return end
    local ok, costs = pcall(fn, spellID)
    if not ok or type(costs) ~= "table" then return end
    local mOk, maxP = pcall(UnitPowerMax, "player", powerType)
    for i = 1, #costs do
        local c = costs[i]
        R.Log(string.format("chancost %s type=%s cost=%s min=%s pct=%s perSec=%s max=%s",
            Readable(spellID), Readable(c.type), Readable(c.cost), Readable(c.minCost),
            Readable(c.costPercent), Readable(c.costPerSec), Readable(mOk and maxP or nil)))
    end
end

-- Stack text: whether the mapped frame was found, reads live, and what count it gave.
-- Once per change of that state; the count itself is logged only when it is plain.
function ns.RecStackText(row, cdID, frame, apps)
    if not logOn then return end
    local AC = ns.AuraCompat
    local found = frame ~= nil
    local live = found and AC and AC.FrameLive and AC.FrameLive(frame) or false
    local appState = apps == nil and -1 or ((issecretvalue and issecretvalue(apps)) and -2 or apps)
    if row._stackLogCd == cdID and row._stackLogFound == found and row._stackLogLive == live
        and row._stackLogApps == appState then return end
    row._stackLogCd, row._stackLogFound, row._stackLogLive, row._stackLogApps = cdID, found, live, appState
    local appText = appState == -1 and "nil" or appState == -2 and "secret" or tostring(appState)
    R.Log(string.format("stack %s cdm=%s frame=%s live=%s apps=%s viewer=%s combat=%d", Readable(row.spellName),
        Readable(cdID), tostring(found), tostring(live), appText, found and ns.ViewerName(frame) or "none",
        InCombatLockdown() and 1 or 0))
end

-- Swing timer: the first swing of each type per session, each hand check that changed,
-- and the showSwingTimer CVar, which shows whether the event needs it.
local swingFirst = {}
local function SwingCVar()
    local get = C_CVar and C_CVar.GetCVar
    if not get then return "?" end
    local ok, v = pcall(get, "showSwingTimer")
    return ok and Readable(v) or "err"
end
-- Every swing, millisecond stamped, in its own ring so the change log cannot scroll it away.
-- Lined up against the game's combat log it measures whether the timer lands late.
local MAX_SWINGS = 600
function ns.RecSwingHit(swingType, dur, at)
    if not logOn then return end
    local d = DB()
    if not d then return end
    if type(d.swings) ~= "table" then d.swings, d.swingHead = {}, 0 end
    d.swingHead = ((tonumber(d.swingHead) or 0) % MAX_SWINGS) + 1
    d.swings[d.swingHead] = string.format("%s type=%s dur=%.3f", StampAt(at or GetTime(), true),
        Readable(swingType), tonumber(dur) or 0)
end

function ns.RecSwing(kind, swingType, a, b)
    if not logOn then return end
    if kind == "first" then
        if swingType == nil or swingFirst[swingType] then return end
        swingFirst[swingType] = true
        local lat = "?"
        if ns.Swing_Latency then
            local _, raw = ns.Swing_Latency()
            lat = Readable(raw)
        end
        R.Log(string.format("swing first type=%s dur=%.2f cvar=%s combat=%d lat=%s comp=%d", Readable(swingType),
            tonumber(a) or 0, SwingCVar(), InCombatLockdown() and 1 or 0, lat, ns.CONFIG and ns.CONFIG.swingLatencyComp and 1 or 0))
    elseif kind == "hands" then
        R.Log(string.format("swing hands off=%d ranged=%d", a and 1 or 0, b and 1 or 0))
    elseif kind == "on" then
        R.Log(string.format("swing on cvar=%s", SwingCVar()))
    elseif kind == "range" then
        local st = (swingType == 1 and "deadzone") or (swingType == 2 and "far") or "normal"
        R.Log(string.format("swing range state=%s inRange=%s close=%s combat=%d", st,
            Readable(a), Readable(b), InCombatLockdown() and 1 or 0))
    end
end

function ns.RecEstimateGate(frame, cdID, via)
    if not logOn or cdID == nil then return end
    local okA, iid = pcall(ReadIID, frame)
    local state = not okA and "err" or iid == nil and "none"
        or (issecretvalue and issecretvalue(iid)) and "secret" or "readable"
    if estimateGate[cdID] == state and estimateGateVia[cdID] == via then return end
    estimateGate[cdID], estimateGateVia[cdID] = state, via
    local ac = ns.AuraCompat
    local restricted = ac and ac.AurasRestricted and ac.AurasRestricted()
    R.Log(string.format("estimategate cdm=%s iid=%s via=%s viewer=%s restricted=%s combat=%d",
        Readable(cdID), state, Readable(via), ns.ViewerName(frame), Readable(restricted),
        InCombatLockdown() and 1 or 0))
end

-- Count and id sum of each static category set, with the spec id, logged when it
-- changes per stage. The spec id only: the profile key carries the character name.
local SET_CATS = { "Essential", "Utility", "TrackedBuff", "TrackedBar" }
local SET_CAT_FALLBACK = { Essential = 0, Utility = 1, TrackedBuff = 2, TrackedBar = 3 }
local lastPrint = {}
function ns.RecSetFingerprint(stage)
    if not logOn then return end
    local get = C_CooldownViewer and C_CooldownViewer.GetCooldownViewerCategorySet
    if not get then return end
    local enum = Enum and Enum.CooldownViewerCategory
    local parts = {}
    for _, name in ipairs(SET_CATS) do
        local cat = enum and enum[name]
        if cat == nil then cat = SET_CAT_FALLBACK[name] end
        local ok, set = pcall(get, cat, true)
        local n, sum, hidden = 0, 0, 0
        if ok and type(set) == "table" then
            for _, id in ipairs(set) do
                n = n + 1
                if type(id) == "number" and not (issecretvalue and issecretvalue(id)) then
                    sum = sum + id
                else
                    hidden = hidden + 1
                end
            end
            parts[#parts + 1] = string.format("%s=%d/%d%s", name, n, sum,
                hidden > 0 and ("/s" .. hidden) or "")
        else
            parts[#parts + 1] = name .. "=err"
        end
    end
    local specID = ns.SpecIDFor and ns.SpecIndex and ns.SpecIDFor(ns.SpecIndex())
    local sig = Readable(specID) .. " " .. table.concat(parts, " ")
    if lastPrint[stage] == sig then return end
    lastPrint[stage] = sig
    R.Log(string.format("setprint stage=%s spec=%s combat=%d", Readable(stage), sig,
        InCombatLockdown() and 1 or 0))
end

function ns.RecLane(row, lane, route, frame)
    if not logOn then return end
    local routes, frames = row._recLaneRoute, row._recLaneFrame
    if not routes or row._recLaneSpell ~= row.spellID then
        routes, frames = {}, {}
        row._recLaneRoute, row._recLaneFrame, row._recLaneSpell = routes, frames, row.spellID
    end
    local key = frame or false
    local via = frame and ns.AuraCompat and ns.AuraCompat.FillVia and ns.AuraCompat.FillVia(frame)
    if via then route = route .. "/" .. via end
    if routes[lane] == route and frames[lane] == key then return end
    routes[lane], frames[lane] = route, key
    local detail = ""
    if frame then
        local okA, aura = pcall(function() return frame.auraInstanceID end)
        local okT, totem = pcall(function() return frame.totemData end)
        local okB, bar = pcall(function() return frame.Bar end)
        -- Whether the expiry Blizzard times its own icon from can be read here: plain, secret, none or err.
        local okE, exp = pcall(function()
            local ad = frame.auraDataCached
            return ad and ad.expirationTime
        end)
        local expRead = not okE and "err" or exp == nil and "none"
            or (issecretvalue and issecretvalue(exp)) and "secret" or "plain"
        detail = string.format(" cdm=%s active=%s aura=%d totem=%d bar=%d viewer=%s exp=%s", Field(frame, "cooldownID"),
            Field(frame, "isActive"), (okA and aura ~= nil) and 1 or 0, (okT and totem ~= nil) and 1 or 0,
            (okB and bar ~= nil) and 1 or 0, ns.ViewerName(frame), expRead)
    end
    R.Log(string.format("lane %s %s %s%s combat=%d target=%d", Readable(row.spellName), lane, route,
        detail, InCombatLockdown() and 1 or 0, ns.HasTarget() and 1 or 0))
end

-- One line per row lane per second of hidden timer feeds, ends and clears. A lane fed on
-- every poll reads about feed=10.
function ns.RecBuffTrace(row, lane, what)
    if not logOn or not row then return end
    local t = row._recBuffTrace
    if not t then
        t = {}
        row._recBuffTrace = t
    end
    local now = GetTime()
    local s = t[lane]
    if not s then
        s = { at = now, feed = 0, done = 0, clear = 0 }
        t[lane] = s
    end
    if now - s.at >= 1 then
        if s.feed + s.done + s.clear > 0 then
            R.Log(string.format("bufftrace %s %s feed=%d done=%d clear=%d secs=%.1f combat=%d",
                Readable(row.spellName), lane, s.feed, s.done, s.clear, now - s.at,
                InCombatLockdown() and 1 or 0))
        end
        s.at, s.feed, s.done, s.clear = now, 0, 0, 0
    end
    s[what] = s[what] + 1
end

-- One line per icon state change, with how long the previous state lasted, so a flash
-- reads as a short-lived state. Runs on every paint; the unchanged case is one compare.
function ns.RecIcon(ic, entry, spellID, state)
    if not logOn then return end
    if ic._recEntry ~= entry then
        ic._recEntry, ic._recState, ic._recShown, ic._recSince = entry, nil, nil, nil
    end
    if ic._recState == state then return end
    local now = GetTime()
    local was = ic._recShown
    local held = ic._recSince and (now - ic._recSince) or nil
    -- Unusable carries the game's reason (mana or other), so a short unusable flash
    -- says why without the ring lines around it, which a long session scrolls away.
    local shown = state
    if state == "unusable" and spellID and ns.IconUsableWhy then
        shown = "unusable(" .. (ns.IconUsableWhy[spellID] or "?") .. ")"
    end
    ic._recState, ic._recShown, ic._recSince = state, shown, now
    state = shown
    -- A buff icon with no castable spell (Plainsrunning on Forever) has no spellID;
    -- its own label names it, so the log does not call it "item".
    local label = spellID and SpellLabel(spellID)
        or (type(entry) == "table" and type(entry.label) == "string" and entry.label ~= "" and entry.label)
        or "item"
    R.Log(string.format("icon %s %s%s combat=%d", label, state,
        was and string.format(", after %s for %.2fs", was, held) or "", InCombatLockdown() and 1 or 0))
    -- A state that lived under a second is a flash. Kept apart from the ring so a long
    -- session cannot scroll it away.
    local d = DB()
    if d and was and held and held < 1 then
        d.flashes = type(d.flashes) == "table" and d.flashes or {}
        if #d.flashes >= MAX_FLASHES then table.remove(d.flashes, 1) end
        local cdNote = ""
        local c = spellID and lastCd[spellID]
        if c and now - c[1] < 2 then cdNote = string.format(" | cd %.2fs ago: %s", now - c[1], c[2]) end
        d.flashes[#d.flashes + 1] = string.format("%s %s %s for %.2fs, then %s%s%s", date("%H:%M:%S"),
            label, was, held, state, InCombatLockdown() and ", in combat" or "", cdNote)
    end
end

-- Which addon wrote a tainted field. issecurevariable returns false plus the writer.
local function Writer(t, key)
    if not issecurevariable then return nil end
    local ok, secure, by = pcall(issecurevariable, t, key)
    if ok and secure == false then return by or "unknown" end
    return nil
end

local function FindCulprits()
    local found = {}
    local function check(label, t, key)
        local by = Writer(t, key)
        if by then found[#found + 1] = label .. " tainted by " .. by end
    end
    for _, g in ipairs({ "ActionButton_UpdateCooldown", "ActionButton_ApplyCooldown", "pairs" }) do
        check(g, _G, g)
    end
    local fields = { "action", "spellID", "cooldown" }
    local buttons = ActionBarButtonEventsFrame and ActionBarButtonEventsFrame.frames
    if type(buttons) == "table" then
        for i = 1, #buttons do
            local b = buttons[i]
            local n = (b and b.GetName and b:GetName()) or ("button " .. i)
            check("button list slot " .. i, buttons, i)
            if type(b) == "table" then
                for _, k in ipairs(fields) do check(n .. "." .. k, b, k) end
            end
        end
    end
    return found
end

local prompted = false
local function Prompt()
    if prompted then return end
    prompted = true
    print("|cff00ff00[Infall]|r Something went wrong in Infall. "
        .. "|cff71d5ff|Haddon:" .. ADDON .. ":report|h[Copy report]|h|r")
end

local function IsOurs(msg, stack)
    return (msg and msg:find(ADDON, 1, true)) or (stack and stack:find(ADDON, 1, true))
end

-- Errors raised while later files load arrive before SavedVariables; hold a few until then.
-- A file that fails to load (over 200 locals, for example) errors exactly here.
local pending = {}

local function Capture(msg, stack, locals)
    local d = DB()
    if not d then
        if #pending < 10 then pending[#pending + 1] = { msg, stack, locals } end
        return
    end
    msg = Readable(msg):sub(1, 500)
    stack = stack and Readable(stack):sub(1, 3000) or ""
    local ours = IsOurs(msg, stack) and true or false
    local isTaint = msg:find(SECRET_ERR, 1, true) or msg:find("Lua Taint", 1, true)
    if not ours and not isTaint then return end
    if ours then
        locals = locals and Readable(locals):sub(1, 2000) or nil
    else
        -- Another addon's error: its locals hold that addon's data, so keep only where it broke.
        locals = nil
        stack = stack:match("^([^\n]*\n?[^\n]*)") or ""
    end
    for _, e in ipairs(d.errors) do
        if e.msg == msg then
            e.count = e.count + 1
            if ours then Prompt() end
            return
        end
    end
    if #d.errors >= MAX_ERRORS then table.remove(d.errors, 1) end
    d.errors[#d.errors + 1] = {
        msg = msg, stack = stack, locals = locals,
        count = 1, ours = ours, when = date("%Y-%m-%d %H:%M"),
        culprits = isTaint and FindCulprits() or nil,
    }
    R.Log((ours and "error " or "taint error ") .. msg:sub(1, 120))
    if ours then Prompt() end
end

-- A fault found by a check rather than raised: counted with the errors so every report shows it.
-- stack, when given, is where a caught error was raised.
function R.Fault(msg, stack)
    Capture(ADDON .. ": " .. msg, stack or "")
end

-- Runs at file load so load-time errors are caught, and again at login in case BugGrabber
-- loaded after us and replaced the handler.
local hookedBugGrabber, chained = false, false
local function InstallErrorHook()
    local bg = BugGrabber
    if bg and bg.RegisterCallback then
        if hookedBugGrabber then return end
        local ok = pcall(bg.RegisterCallback, R, "BugGrabber_BugGrabbed", function(_, err)
            if type(err) == "table" then pcall(Capture, err.message, err.stack, err.locals) end
        end)
        if ok then hookedBugGrabber = true return end
    end
    if chained then return end
    chained = true
    local prev = geterrorhandler()
    seterrorhandler(function(msg, ...)
        pcall(Capture, msg, debugstack(2))
        if prev then return prev(msg, ...) end
    end)
end

local function OnBlocked(event, who, func)
    local d = DB()
    if not d then return end
    who, func = Readable(who), Readable(func)
    if #d.blocked >= MAX_BLOCKED then table.remove(d.blocked, 1) end
    local _, zone = IsInInstance()
    if not func:find("%)$") then func = func .. "()" end
    d.blocked[#d.blocked + 1] = string.format("%s %s %s by %s, %s, %s",
        date("%H:%M:%S"), event == "ADDON_ACTION_FORBIDDEN" and "forbidden" or "blocked",
        func, who, (zone and zone ~= "none") and zone or "open world",
        InCombatLockdown() and "in combat" or "out of combat")
    if who == ADDON then Prompt() end
end

-- The report -----------------------------------------------------------------

local function AddonList()
    local out = {}
    local get = C_AddOns and C_AddOns.GetNumAddOns
    if not get then return out end
    for i = 1, C_AddOns.GetNumAddOns() do
        if C_AddOns.IsAddOnLoaded(i) then
            local name = C_AddOns.GetAddOnInfo(i)
            local v = C_AddOns.GetAddOnMetadata(i, "Version")
            out[#out + 1] = name .. (v and (" " .. v) or "")
        end
    end
    table.sort(out)
    return out
end

-- The report is pasted in public, so the character's name and realm, and every name and
-- realm in the saved profile keys, become placeholders. Built only when the window opens.
local WORD = "\128-\255%w"
local function PlainString(v)
    if type(v) ~= "string" or (issecretvalue and issecretvalue(v)) then return nil end
    return v
end

local function IdentityWords()
    local words, seen = {}, {}
    local function addWord(s, placeholder)
        s = PlainString(s)
        if not s or #s < 2 or s == "Unknown" or seen[s] then return end
        seen[s] = true
        words[#words + 1] = { s, placeholder }
    end
    addWord(UnitName("player"), "<player>")
    if GetRealmName then addWord(GetRealmName(), "<realm>") end
    if GetNormalizedRealmName then addWord(GetNormalizedRealmName(), "<realm>") end
    local profiles = InfallDB and InfallDB.profiles
    if type(profiles) == "table" then
        for key in pairs(profiles) do
            local who = type(key) == "string" and key:match("^(.+)%-%d+$")
            local name = who and who:match("^[^%-]+")
            if name then
                addWord(name, "<player>")
                addWord(who:sub(#name + 2), "<realm>")
            end
        end
    end
    -- Longest first, so a realm that contains a name is replaced whole.
    table.sort(words, function(a, b) return #a[1] > #b[1] end)
    for _, w in ipairs(words) do
        w[1] = "%f[" .. WORD .. "]" .. w[1]:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0") .. "%f[^" .. WORD .. "]"
    end
    return words
end

local function Scrub(text, words)
    for _, w in ipairs(words) do text = string.gsub(text, w[1], w[2]) end
    return text
end

function R.Build()
    local d = DB() or { log = {}, errors = {}, blocked = {}, head = 0 }
    local lines, scrubbed = {}, {}
    local function add(s) lines[#lines + 1] = s end
    local words = IdentityWords()
    local build, buildNum = GetBuildInfo()
    local className = UnitClass("player")
    local specName
    if ns.SpecIndex and ns.SpecInfo then
        local _, name = ns.SpecInfo(ns.SpecIndex())
        specName = name
    end
    local _, instType = IsInInstance()
    add("EventHorizon Infall report")
    add("Infall " .. Readable(C_AddOns.GetAddOnMetadata(ADDON, "Version")) .. ", WoW " .. build .. "." .. buildNum)
    add(Readable(specName) .. " " .. Readable(className) .. ", "
        .. ((instType and instType ~= "none") and instType or "open world")
        .. ", debug logging " .. (logOn and "on" or "off") .. (preRelease and " (test build)" or ""))
    add("")
    add("Errors (" .. #d.errors .. "):")
    for _, e in ipairs(d.errors) do
        add(string.format("[%s] x%d %s%s", e.when or "?", e.count or 1, e.ours and "" or "(not Infall) ", e.msg))
        if e.culprits and #e.culprits > 0 then
            for _, c in ipairs(e.culprits) do add("  culprit: " .. c) end
        elseif e.culprits then
            add("  culprit: none found in the action bar checks")
        end
        if e.stack and e.stack ~= "" then add("  " .. e.stack:gsub("\n", "\n  ")) end
        -- Scrubbed before the cut, so a name split by it cannot survive in part.
        if type(e.locals) == "string" then
            add("  locals: " .. Scrub(e.locals, words):sub(1, 600):gsub("\n", "\n  "))
            scrubbed[#lines] = true
        end
    end
    add("")
    add("Blocked actions (" .. #d.blocked .. "):")
    for _, b in ipairs(d.blocked) do add("  " .. b) end
    add("")
    local flashes = type(d.flashes) == "table" and d.flashes or {}
    add("Icon flashes, states under a second (" .. #flashes .. "):")
    for _, f in ipairs(flashes) do add("  " .. f) end
    add("")
    local cap = d.cap or LOG_SMALL
    local ring = {}
    for i = 1, cap do
        local line = d.log[((d.head + i - 1) % cap) + 1]
        if line then ring[#ring + 1] = line end
    end
    local n = #ring
    local first = math.max(1, n - WINDOW_LINES + 1)
    add("Change log (" .. n .. " lines" .. (first > 1 and (", newest " .. WINDOW_LINES .. " shown") or "")
        .. ", oldest first):")
    for i = first, n do add("  " .. ring[i]) end
    add("")
    local bars = ns.cooldownBars or {}
    local maps = ns.CONFIG and ns.CONFIG.buffMappings or {}
    add("Bars (" .. #bars .. "):")
    for _, row in ipairs(bars) do
        local paired = maps[row.cooldownID]
        local n = type(paired) == "table" and #paired or 0
        -- Item rows (potions, healthstones) carry no spellID, only the row's own name.
        local label = row.spellID and SpellLabel(row.spellID)
            or (Readable(row.spellName or "unnamed") .. " (item)")
        add(string.format("  %s, cooldown %s%s, %d buff%s paired%s", label,
            Readable(row.cooldownID), row.isChargeSpell and (", " .. Readable(row.maxCharges) .. " charges") or "",
            n, n == 1 and "" or "s", row:IsShown() and "" or ", hidden"))
    end
    add("")
    local key = ns.currentSpecKey
    local profile = key and InfallDB and InfallDB.profiles and InfallDB.profiles[key]
    local ok, str = pcall(function() return profile and ns.ExportProfile and ns.ExportProfile(profile, true) end)
    add("Profile (import this to see their setup):")
    -- The export is encoded; a replacement inside it would break the import.
    add((ok and type(str) == "string" and str) or "  unavailable")
    scrubbed[#lines] = true
    add("")
    add("Loaded addons: " .. table.concat(AddonList(), ", "))
    for i = 1, #lines do
        if not scrubbed[i] then lines[i] = Scrub(lines[i], words) end
    end
    return table.concat(lines, "\n"), #d.errors, #d.blocked, n
end

function R.Clear()
    local d = DB()
    if not d then return end
    d.log, d.head, d.errors, d.blocked, d.flashes = {}, 0, {}, {}, {}
end

-- A new Infall version starts a fresh report: older errors describe code that is gone.
local function ClearOnNewVersion()
    local d = DB()
    if not d then return end
    local v = C_AddOns.GetAddOnMetadata(ADDON, "Version")
    if d.version ~= v then
        d.log, d.head, d.errors, d.blocked, d.flashes, d.version = {}, 0, {}, {}, {}, v
        d.cdmLayout = nil
    end
end

-- The window -----------------------------------------------------------------

local win

local function CopyBox(parent, label, url, anchor)
    local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    fs:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, -16)
    fs:SetWidth(64)
    fs:SetJustifyH("LEFT")
    fs:SetText(label)
    local eb = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    eb:SetAutoFocus(false)
    eb:SetHeight(24)
    eb:SetPoint("LEFT", fs, "RIGHT", 8, 0)
    eb:SetPoint("RIGHT", parent, "RIGHT", -24, 0)
    eb:SetText(url)
    eb:SetCursorPosition(0)
    eb:SetScript("OnTextChanged", function(self, user) if user then self:SetText(url) self:HighlightText() end end)
    eb:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    eb:SetScript("OnMouseUp", function(self) self:SetFocus() self:HighlightText() end)
    eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    return fs
end

local function Refresh()
    local text, errs, blocked, lines = R.Build()
    win.text = text
    win.edit:SetText(text)
    win.edit:SetCursorPosition(0)
    win.status:SetText(string.format("%d %s, %d blocked %s, %d %s logged",
        errs, errs == 1 and "error" or "errors", blocked, blocked == 1 and "action" or "actions",
        lines, lines == 1 and "change" or "changes"))
    win.detail:SetChecked(logOn)
    if preRelease then
        win.detail:Disable()
        win.sub:SetText("Always on in test builds.")
    else
        win.detail:Enable()
        win.sub:SetText("Records what Infall is doing, so a bug can be traced. Off unless you turn it on.")
    end
    win.hint:SetText("")
end

local function CreateWindow()
    win = CreateFrame("Frame", "InfallReportFrame", UIParent, "BasicFrameTemplateWithInset")
    win:SetSize(620, 500)
    win:SetPoint("CENTER")
    win:SetFrameStrata("DIALOG")
    win:SetMovable(true)
    win:EnableMouse(true)
    win:RegisterForDrag("LeftButton")
    win:SetScript("OnDragStart", win.StartMoving)
    win:SetScript("OnDragStop", win.StopMovingOrSizing)
    win:SetClampedToScreen(true)
    tinsert(UISpecialFrames, "InfallReportFrame")
    win.TitleText:SetText("Infall report")

    local intro = win:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    intro:SetPoint("TOPLEFT", 20, -36)
    intro:SetPoint("RIGHT", win, "RIGHT", -20, 0)
    intro:SetJustifyH("LEFT")
    intro:SetText("Found a bug? Send us this report on GitHub or Discord.")

    local scroll = CreateFrame("ScrollFrame", nil, win, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", intro, "BOTTOMLEFT", 0, -12)
    scroll:SetPoint("RIGHT", win, "RIGHT", -40, 0)
    scroll:SetHeight(220)
    local bg = scroll:CreateTexture(nil, "BACKGROUND")
    bg:SetPoint("TOPLEFT", -4, 4)
    bg:SetPoint("BOTTOMRIGHT", 4, -4)
    bg:SetColorTexture(0, 0, 0, 0.45)
    local edit = CreateFrame("EditBox", nil, scroll)
    edit:SetMultiLine(true)
    edit:SetAutoFocus(false)
    edit:SetFontObject("ChatFontSmall")
    edit:SetWidth(540)
    edit:SetScript("OnTextChanged", function(self, user) if user then self:SetText(win.text or "") self:HighlightText() end end)
    edit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    scroll:SetScrollChild(edit)
    win.edit = edit

    local copy = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
    copy:SetSize(160, 32)
    copy:SetPoint("TOPLEFT", scroll, "BOTTOMLEFT", 0, -16)
    -- CopyToClipboard is forbidden to addons, so the player copies with Ctrl+C.
    copy:SetText("Select all")
    copy:SetScript("OnClick", function()
        edit:SetFocus()
        edit:HighlightText()
        win.hint:SetText("Now press Ctrl+C, then paste it into Discord or GitHub.")
    end)

    win.hint = win:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    win.hint:SetPoint("LEFT", copy, "RIGHT", 12, 0)
    win.status = win:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    win.status:SetPoint("TOPLEFT", copy, "BOTTOMLEFT", 0, -8)

    local gh = CopyBox(win, "GitHub", GITHUB_URL, win.status)
    local dc = CopyBox(win, "Discord", DISCORD_URL, gh)

    local detail = CreateFrame("CheckButton", nil, win, "UICheckButtonTemplate")
    detail:SetPoint("TOPLEFT", dc, "BOTTOMLEFT", -4, -14)
    detail.text = detail.text or detail.Text
    if detail.text then detail.text:SetText("Debug logging") end
    detail:SetScript("OnClick", function(self)
        local d = DB()
        if d then
            d.detailed = self:GetChecked() and true or nil
            UpdateLogOn()
            if not logOn then d.log, d.head, d.flashes = {}, 0, {} end
            R.Log("debug logging on")
        end
        Refresh()
    end)
    win.detail = detail
    local sub = win:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    sub:SetPoint("LEFT", detail.text or detail, "RIGHT", 8, 0)
    win.sub = sub

    local clear = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
    clear:SetSize(80, 24)
    clear:SetPoint("BOTTOMRIGHT", -20, 16)
    clear:SetText("Clear")
    clear:SetScript("OnClick", function() R.Clear() Refresh() end)
    clear:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText("Clear the report")
        GameTooltip:AddLine("Removes errors, blocked actions and the change log. Bars and profile stay.", 0.7, 0.7, 0.7, true)
        GameTooltip:Show()
    end)
    clear:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

function R.Open()
    if not win then CreateWindow() end
    Refresh()
    win:Show()
end

-- Settings header button, beside the version text. Called by Settings.lua; adds no local there.
function ns.AddReportButton(parent, after)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(72, 22)
    b:SetPoint("LEFT", after, "RIGHT", 12, 0)
    b:SetText("Report")
    b:SetScript("OnClick", R.Open)
    b:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText("Report a problem")
        GameTooltip:AddLine("Errors and recent events, ready to send to us.", 0.7, 0.7, 0.7, true)
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

-- Wiring ---------------------------------------------------------------------

pcall(InstallErrorHook)

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("ADDON_ACTION_BLOCKED")
ev:RegisterEvent("ADDON_ACTION_FORBIDDEN")
ev:RegisterEvent("PLAYER_REGEN_DISABLED")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:RegisterEvent("ZONE_CHANGED_NEW_AREA")
ev:RegisterEvent("PLAYER_SPECIALIZATION_CHANGED")
ev:SetScript("OnEvent", function(_, event, a1, a2)
    if event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
        pcall(OnBlocked, event, a1, a2)
    elseif event == "ADDON_LOADED" and a1 == ADDON then
        svReady = true
        pcall(ClearOnNewVersion)
        pcall(UpdateLogOn)
        local d = DB()
        if d then d.build = ns.BUILD end
        for _, p in ipairs(pending) do pcall(Capture, p[1], p[2], p[3]) end
        pending = {}
    elseif event == "PLAYER_LOGIN" then
        pcall(InstallErrorHook)
        EventRegistry:RegisterCallback("SetItemRef", function(_, link)
            if type(link) == "string" and link == "addon:" .. ADDON .. ":report" then
                C_Timer.After(0, R.Open)
            end
        end, R)
        R.Log("login build " .. tostring(ns.BUILD))
        -- Alpha and beta builds only: one copy of the Cooldown Manager's own saved layouts, read only.
        if preRelease and C_CooldownViewer and C_CooldownViewer.GetLayoutData then
            C_Timer.After(5, function()
                local ok, data = pcall(C_CooldownViewer.GetLayoutData)
                local d = DB()
                if d and ok and type(data) == "string" then
                    d.cdmLayout = { at = date("%Y-%m-%d %H:%M"), data = data }
                    R.Log("cdm layout read len=" .. #data)
                end
            end)
        end
    elseif event == "PLAYER_REGEN_DISABLED" then
        R.Log("combat start")
        wipe(readCounts)
        combatStartT = GetTime()
    elseif event == "PLAYER_REGEN_ENABLED" then
        FlushCounts()
        R.Log("combat end")
    elseif event == "ZONE_CHANGED_NEW_AREA" then
        local _, t = IsInInstance()
        R.Log("zone " .. Readable(GetRealZoneText()) .. " (" .. (t or "none") .. ")")
    elseif event == "PLAYER_SPECIALIZATION_CHANGED" and a1 == "player" then
        -- Each swap logs its own first reading at every stage.
        wipe(lastPrint)
        R.Log("spec change")
    end
end)

-- Forever: a row read a rank other than the one its entry names. Once per key and pick.
local rankPicked = {}
function ns.RecRankPick(name, key, display, chosen, why)
    if not logOn then return end
    local tag = tostring(key) .. ">" .. tostring(chosen)
    if rankPicked[tag] then return end
    rankPicked[tag] = true
    R.Log(string.format("rankpick %s key=%s display=%s chosen=%s why=%s", Readable(name), Readable(key),
        Readable(display), Readable(chosen), Readable(why)))
end

-- Forever Evocation: the mana regen read at the start and each second for 2 s.
function ns.RecChannelRegen(spellID)
    if not logOn or not ns.IS_FOREVER or spellID == nil or issecretvalue(spellID) then return end
    if spellID ~= 12051 or not GetManaRegen then return end
    local n = 0
    local function read()
        local ok, base, casting = pcall(GetManaRegen)
        R.Log(string.format("evoregen t=%d base=%s casting=%s", n, Readable(ok and base or nil),
            Readable(ok and casting or nil)))
        n = n + 1
    end
    read()
    C_Timer.NewTicker(1, read, 2)
end
