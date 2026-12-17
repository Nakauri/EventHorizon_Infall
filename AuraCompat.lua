-- EventHorizon Infall: aura timing sources.
-- Bar-configured auras mirror the CDM's bar value; icon-configured auras use a
-- DurationObject built from a recorded start and a learned duration.

local ns = EventHorizon_Infall
local AC = {}
ns.AuraCompat = AC

local issecret = issecretvalue or function() return false end

-- Restriction state

local restrictedStamp = -1

-- True while aura queries raise an error for addons. The probe is the call itself:
-- C_Secrets.ShouldAurasBeSecret reports whether values are secret, not whether the
-- call is refused, so it is trusted to answer YES and never NO.
function AC.AurasRestricted()
    local now = GetTime()
    local secretAuras = C_Secrets and C_Secrets.ShouldAurasBeSecret and C_Secrets.ShouldAurasBeSecret()
    -- Forever can answer with a secret boolean; a secret answer means restricted.
    if secretAuras ~= nil and (issecret(secretAuras) or secretAuras == true) then
        restrictedStamp = now
        return true
    end
    if now == restrictedStamp then return true end
    if pcall(C_UnitAuras.GetAuraDataByIndex, "player", 1, "HELPFUL") then
        return false
    end
    restrictedStamp = now
    return true
end

-- Learned aura data, keyed by spell id

local learnedDuration = {}
local learnedPermanent = {}
-- Last aura instance learned from, per spell, this session. A refresh keeps the
-- instance, so only a new instance is measured.
local learnedInstance = {}

function AC.LoadDB()
    InfallDB = InfallDB or {}
    InfallDB.auraDurations = InfallDB.auraDurations or {}
    InfallDB.auraPermanent = InfallDB.auraPermanent or {}
    InfallDB.auraEstimateOff = InfallDB.auraEstimateOff or {}
    -- Estimate use is session state now; the saved copy is retired.
    InfallDB.auraEstimateUsed, InfallDB.auraEstimateUsedVer = nil, nil
    learnedDuration = InfallDB.auraDurations
    learnedPermanent = InfallDB.auraPermanent
end

-- The cooldown ENTRY a frame belongs to. One spell can hold a fed Tracked Bars
-- entry and an unfed Essential one, so the estimate flag cannot be per spell.
local function FrameCdID(frame)
    if not frame then return nil end
    local ok, cdID = pcall(function() return frame.cooldownID end)
    if not ok then return nil end
    return cdID
end

-- Non-secret spell id for a CDM frame.
function AC.GetConfigSpellID(frame)
    if not frame then return nil end
    local fOk, cdID = pcall(function() return frame.cooldownID end)
    if not fOk or not cdID then return nil end
    local ok, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, cdID)
    if not ok or not info then return nil end
    local id = info.overrideSpellID or info.spellID
    if id and not issecret(id) then return id end

    -- Item entries carry no spellID, so learning and permanence would key off nothing
    -- and the aura falls through to a mirror that renders permanent buffs empty. The
    -- cooldownID is the CDM's own identity; namespace it against spellIDs.
    if info.equipSlot or info.spellCategoryID then
        return "cd:" .. tostring(cdID)
    end
    return nil
end

-- Entries an estimate has driven this session, keyed by cooldownID and wiped on a
-- spec change, so no mark carries over from another character, spec or session.
-- estimateViewer holds the NAME of the viewer the estimated frame sat in.
local estimateUsed = {}
local estimateViewer = {}

-- True while an estimate is what currently drives this ENTRY's bar. Most bars are
-- fed by the game and their measurement is never used, so this is what separates
-- the entries worth marking in the UI from the rest.
function AC.IsEstimateUsed(cdID)
    return cdID ~= nil and estimateUsed[cdID] == true or false
end

function AC.EstimateViewer(cdID)
    return cdID ~= nil and estimateViewer[cdID] or nil
end

-- Both write only on a change: ResolveFill runs from the buff poll, not once.
local function NoteEstimateUsed(cdID, frame)
    if cdID == nil then return end
    if estimateUsed[cdID] ~= true then estimateUsed[cdID] = true end
    if estimateViewer[cdID] == nil and ns.ViewerName then
        local name = ns.ViewerName(frame)
        if name ~= "?" then estimateViewer[cdID] = name end
    end
end

-- Real timing arriving is what retires the notice. Without this the flag latches
-- and the tooltip keeps claiming the bar is unfed.
local function ClearEstimateUsed(cdID)
    if cdID == nil then return end
    if estimateUsed[cdID] ~= nil then estimateUsed[cdID] = nil end
    if estimateViewer[cdID] ~= nil then estimateViewer[cdID] = nil end
end

-- Absence means allowed, so a profile written before this existed is unchanged.
function AC.IsEstimateAllowed(spellID)
    if spellID == nil then return true end
    return not (InfallDB and InfallDB.auraEstimateOff
        and InfallDB.auraEstimateOff[spellID])
end

function AC.SetEstimateAllowed(spellID, allowed)
    if spellID == nil then return end
    AC.LoadDB()
    InfallDB.auraEstimateOff[spellID] = (not allowed) and true or nil
end

-- The game data gives this aura a positive length, so it can never be permanent.
function AC.ProvablyTimed(spellID)
    return ns.AuraTimed ~= nil and ns.AuraTimed(spellID) == true
end

-- A saved flag on a provably timed aura is ignored, not deleted; reported once a session.
local overruled = {}
function AC.LearnedPermanent(spellID)
    if not spellID or learnedPermanent[spellID] ~= true then return false end
    if not AC.ProvablyTimed(spellID) then return true end
    if not overruled[spellID] then
        overruled[spellID] = true
        if ns.Report and ns.Report.Log then
            ns.Report.Log("permflag overruled " .. tostring(spellID) .. " (saved permanent, game data timed)")
        end
    end
    return false
end

-- Drops learned aura state. It lives in SavedVariables, so a reinstall does not clear it.
function AC.ForgetLearned()
    AC.LoadDB()
    local n = 0
    for k in pairs(InfallDB.auraPermanent) do
        InfallDB.auraPermanent[k] = nil
        n = n + 1
    end
    for k in pairs(InfallDB.auraDurations) do
        InfallDB.auraDurations[k] = nil
        n = n + 1
    end
    learnedPermanent = InfallDB.auraPermanent
    learnedDuration = InfallDB.auraDurations
    wipe(learnedInstance)
    return n
end

function AC.GetLearnedDuration(spellID)
    if not spellID then return nil end
    return learnedDuration[spellID]
end

-- Returns state, detail for display:
--   "permanent" | "learned" (detail = seconds) | "unlearned"
function AC.GetLearnState(spellID)
    if not spellID then return "unlearned" end
    if AC.LearnedPermanent(spellID) then return "permanent" end
    local dur = learnedDuration[spellID]
    if dur then return "learned", dur end
    return "unlearned"
end

-- Learn state for a cooldown ENTRY, matched across every id it can present.
function AC.GetLearnStateForFrame(frame)
    if not frame then return "unlearned", nil, nil end
    local fOk, cdID = pcall(function() return frame.cooldownID end)
    if not fOk or not cdID then return "unlearned", nil, nil end
    return AC.GetLearnStateForCooldown(cdID)
end

function AC.GetLearnStateForCooldown(cdID)
    local ids = AC.IdentityIDsForCooldown(cdID)
    if not ids then return "unlearned", nil, nil end
    for i = 1, #ids do
        local state, detail = AC.GetLearnState(ids[i])
        if state ~= "unlearned" then return state, detail, ids[i] end
    end
    return "unlearned", nil, ids[1]
end

-- The one duration rule for permanence. A positive duration is tested first so a
-- transitional read cannot be mistaken for a no-expiry aura. Returns nil when unreadable.
local function PermanentFromDuration(dur)
    if type(dur) ~= "number" then return nil end
    if dur > 0 then return false end
    if dur == 0 then return true end
    return nil
end

-- Caches duration and permanence. No-op while auras are restricted.
function AC.Learn(frame)
    if AC.AurasRestricted() then return end
    local spellID = AC.GetConfigSpellID(frame)
    if not spellID then return end

    local okI, iid = pcall(function() return frame.auraInstanceID end)
    if not okI or iid == nil or issecret(iid) then return end
    if learnedInstance[spellID] == iid then return end

    local ok, ad = pcall(function() return frame.auraDataCached end)
    if not ok or not ad then return end
    -- The frame takes a new instance before its cached data catches up; learning then would
    -- pin the expired aura's length to the new instance.
    local okA, adIID = pcall(function() return ad.auraInstanceID end)
    if not okA or adIID == nil or issecret(adIID) or adIID ~= iid then return end

    local okD, dur = pcall(function() return ad.duration end)
    if not okD or issecret(dur) then return end

    local perm = PermanentFromDuration(dur)
    if perm == false then
        learnedPermanent[spellID] = nil
        learnedDuration[spellID] = dur
        learnedInstance[spellID] = iid
    elseif perm == true and AC.ProvablyTimed(spellID) then
        -- Neither written nor deleted: a wrong timed set must stay undoable by regenerating it.
    elseif perm == true then
        if learnedPermanent[spellID] ~= true and ns.Report and ns.Report.Log then
            ns.Report.Log("permflag learned " .. tostring(spellID) .. " (zero length sighting)")
        end
        learnedPermanent[spellID] = true
        learnedDuration[spellID] = nil
        learnedInstance[spellID] = iid
    end
end

-- Sweeps every viewer, not just ones drawn on a row. The cooldown viewers are
-- included because an ability whose buff entry is never fed still reports its
-- aura on its own Essential or Utility frame.
local VIEWERS = {
    "BuffIconCooldownViewer", "BuffBarCooldownViewer",
    "EssentialCooldownViewer", "UtilityCooldownViewer",
}

function AC.LearnVisible()
    if AC.AurasRestricted() then return end
    for _, name in ipairs(VIEWERS) do
        local viewer = _G[name]
        local pool = viewer and viewer.itemFramePool
        if pool then
            pcall(function()
                for frame in pool:EnumerateActive() do
                    if frame.auraInstanceID ~= nil then AC.Learn(frame) end
                end
            end)
        end
    end
end

-- Aura start times

-- false = the aura was set at a target swap and its start cannot be proved: no estimate.
local auraStart = setmetatable({}, { __mode = "k" })
local auraUpdatedAt = setmetatable({}, { __mode = "k" })

-- Target swaps. The viewer runs OnNewTarget on an item right before the refresh that clears
-- and sets its aura, so a set in that same moment is the swap, never an application.
local swapAt = setmetatable({}, { __mode = "k" })
local stampGUID = setmetatable({}, { __mode = "k" })
local stampCd = setmetatable({}, { __mode = "k" })
local swapMemory = {}
local lastCast = {}
local unnamedCastAt
local SWAP_KEEP = 600
-- A cast this long before leaving may still land on the old target (travel, refresh after SUCCEEDED).
-- Equal to REFRESH_WINDOW below: on Forever a refresh cast may arrive up to that long after its update.
local LAND_MARGIN = 1.5
local PlainCdID
-- An unprovable start at a swap: { best guess start, swap moment }. Absent = nothing to draw.
local swapGuess = setmetatable({}, { __mode = "k" })

function AC.NoteNewTarget(frame)
    if frame then swapAt[frame] = GetTime() end
end

-- The player's choice for an aura start that cannot be proved: "faded", "full" or "empty".
function AC.EstimateUnknown()
    local v = ns.CONFIG and ns.CONFIG.estimateUnknown
    if v == "full" or v == "empty" then return v end
    return "faded"
end

-- The plain GUID of the unit the frame's aura sits on, when that unit is the target.
local function AuraTargetGUID(frame)
    local uOk, unit = pcall(function() return frame.auraDataUnit end)
    if not uOk or unit == nil or issecret(unit) then return nil, nil end
    if unit ~= "target" or not UnitGUID then return nil, unit end
    local ok, guid = pcall(UnitGUID, "target")
    if not ok or guid == nil or issecret(guid) or type(guid) ~= "string" then return nil, unit end
    return guid, unit
end

-- Any own cast of the aura's spell since `since`, wherever it was aimed: a cast on one target can refresh another.
local function CastSince(cdID, since)
    if unnamedCastAt and unnamedCastAt >= since then return true end
    local ids = AC.IdentityIDsForCooldown(cdID)
    if not ids then return true end
    for castID, at in pairs(lastCast) do
        if at >= since then
            for _, id in ipairs(ids) do
                if id == castID or (ns.SameSpellByName and ns.SameSpellByName(id, castID) == true) then return true end
            end
        end
    end
    return false
end

-- Back on a target this aura was left on: its old start, when no cast since can have moved it and it still runs.
-- Else nil, plus the best guess: the old start if still running, else now (run out = reapplied at an unknown time).
local function RestoredStart(frame, guid, cdID, now)
    if not cdID then return nil, now end
    local byGUID = guid and swapMemory[cdID]
    local m = byGUID and byGUID[guid]
    if not m then return nil, now end
    byGUID[guid] = nil
    local start, left, guessed = m[1], m[2], m[3]
    local _, dur = AC.GetLearnStateForFrame(frame)
    dur = dur or AC.GetLearnedDuration(AC.GetConfigSpellID(frame))
    local running = type(dur) == "number" and not issecret(dur) and start + dur > now
    if running and not guessed and not CastSince(cdID, left - LAND_MARGIN) then return start end
    return nil, running and start or now
end

-- Stamped on first assignment only. The hook fires on every RefreshData, and
-- Blizzard calls ClearAuraInstanceInfo when the instance genuinely changes.
function AC.NoteAuraStart(frame)
    if not frame or auraStart[frame] ~= nil then return end
    local now = GetTime()
    local guid, unit = AuraTargetGUID(frame)
    local cdID = PlainCdID(frame)
    stampGUID[frame], stampCd[frame] = guid, cdID
    swapGuess[frame] = nil
    if swapAt[frame] ~= now or unit == "player" then
        auraStart[frame] = now
        return
    end
    local start, guess = RestoredStart(frame, guid, cdID, now)
    auraStart[frame] = start or false
    if not start and guess then swapGuess[frame] = { guess, now } end
end

function AC.ClearAuraStart(frame)
    if not frame then return end
    local guid, cdID, start = stampGUID[frame], stampCd[frame], auraStart[frame]
    local guess = start == false and swapGuess[frame]
    if guid and cdID then
        local now = GetTime()
        local byGUID = swapMemory[cdID]
        if swapAt[frame] == now and (start or guess) then
            for _, list in pairs(swapMemory) do
                for g, m in pairs(list) do
                    if now - m[2] > SWAP_KEEP then list[g] = nil end
                end
            end
            if not byGUID then
                byGUID = {}
                swapMemory[cdID] = byGUID
            end
            -- A guess is remembered as a guess, never as a known start; so is a start a later cast may have
            -- refreshed (retail keeps the aura instance, so its start stays the first application).
            byGUID[guid] = { start or guess[1], now, not start or CastSince(cdID, start + (ns.IS_FOREVER and LAND_MARGIN or 0.1)) }
        elseif byGUID then
            byGUID[guid] = nil
        end
    end
    auraStart[frame], auraUpdatedAt[frame], stampGUID[frame], stampCd[frame] = nil, nil, nil, nil
    swapGuess[frame] = nil
end

function AC.GetAuraStart(frame)
    return frame and auraStart[frame] or nil
end

-- Forever: a refresh keeps the aura instance and restarts its full length. The start moves
-- when the aura's update and the player's own cast of it land within the window, either
-- order. On the player only a self-only spell counts; others may have gone elsewhere.
local REFRESH_WINDOW = 1.5
local recentCasts = {}
local usedCast = setmetatable({}, { __mode = "k" })

PlainCdID = function(frame)
    local cdID = FrameCdID(frame)
    if cdID == nil or issecret(cdID) then return nil end
    return cdID
end

local function SelfOnly(id)
    local f = C_Spell and C_Spell.GetSpellInfo
    if not f then return false end
    local ok, info = pcall(f, id)
    if not ok or type(info) ~= "table" then return false end
    local r = info.maxRange
    return r ~= nil and not issecret(r) and r == 0
end

-- The newest unused cast time this frame's aura can take, or nil.
local function MatchingCast(frame, now)
    local cdID = PlainCdID(frame)
    local ids = cdID and AC.IdentityIDsForCooldown(cdID)
    if not ids then return nil end
    local uOk, unit = pcall(function() return frame.auraDataUnit end)
    if not uOk or unit == nil or issecret(unit) then return nil end
    -- A cast from before this frame's last target swap was aimed at the old target.
    local floor = swapAt[frame]
    local best, bestID
    for castID, at in pairs(recentCasts) do
        if now - at <= REFRESH_WINDOW and at ~= usedCast[frame] and (not best or at > best)
            and (not floor or at >= floor) then
            for _, id in ipairs(ids) do
                if id == castID or ns.SameSpellByName(id, castID) then best, bestID = at, castID break end
            end
        end
    end
    if not best or (unit == "player" and not SelfOnly(bestID)) then return nil end
    return best
end

function AC.NoteAuraRefresh(frame)
    if not ns.IS_FOREVER or not frame or auraStart[frame] == nil then return end
    local now = GetTime()
    local at = MatchingCast(frame, now)
    if at then
        auraStart[frame], usedCast[frame], auraUpdatedAt[frame] = now, at, nil
    else
        auraUpdatedAt[frame] = now
    end
end

-- onMoved(cdID) runs for each aura whose start moved, so its row redraws.
function AC.NoteOwnCast(spellID, onMoved)
    if spellID == nil then return end
    local now = GetTime()
    if issecret(spellID) then
        unnamedCastAt = now
        return
    end
    if type(spellID) ~= "number" then return end
    lastCast[spellID] = now
    if not ns.IS_FOREVER then return end
    for id, at in pairs(recentCasts) do
        if now - at > REFRESH_WINDOW then recentCasts[id] = nil end
    end
    recentCasts[spellID] = now
    for frame, upd in pairs(auraUpdatedAt) do
        if now - upd > REFRESH_WINDOW then
            auraUpdatedAt[frame] = nil
        elseif auraStart[frame] ~= nil and MatchingCast(frame, now) == now then
            auraStart[frame], usedCast[frame], auraUpdatedAt[frame] = upd, now, nil
            local cdID = PlainCdID(frame)
            if onMoved and cdID then onMoved(cdID) end
        end
    end
end

-- Spell identity

-- Every spell id one CDM entry can present. linkedSpellIDs is the only field
-- that names an untalented variant, because it is absent from the spellbook.
-- Keyed by cooldownID, never by frame: frames are recycled.
local identityCache = {}

function AC.ClearIdentityCache()
    wipe(identityCache)
end

local function AddID(set, list, id)
    if type(id) ~= "number" or issecret(id) or id <= 0 or set[id] then return end
    set[id] = true
    list[#list + 1] = id
end

local function AddDerived(set, list, fn, id)
    if type(fn) ~= "function" then return end
    local ok, res = pcall(fn, id)
    if ok then AddID(set, list, res) end
end

-- Ordered by the Cooldown Manager's own precedence: linked spells, then the
-- tooltip override, then the override, then the base.
function AC.IdentityIDsForCooldown(cdID)
    if not cdID then return nil end

    local cached = identityCache[cdID]
    if cached ~= nil then return cached or nil end

    local tierSpell = ns.TierSpellIDForCooldown and ns.TierSpellIDForCooldown(cdID)
    if tierSpell then
        local tierList = { tierSpell }
        identityCache[cdID] = tierList
        return tierList
    end

    local iOk, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, cdID)
    if not iOk or not info then return nil end

    local set, list = {}, {}
    if type(info.linkedSpellIDs) == "table" and not issecret(info.linkedSpellIDs) then
        for _, id in ipairs(info.linkedSpellIDs) do AddID(set, list, id) end
    end
    AddID(set, list, info.overrideTooltipSpellID)
    AddID(set, list, info.overrideSpellID)
    AddID(set, list, info.spellID)
    if ns.IS_FOREVER then AddID(set, list, info.displaySpellID) end

    -- Both directions: an entry can name either end of a transform.
    local seeded = #list
    for i = 1, seeded do
        AddDerived(set, list, C_Spell and C_Spell.GetOverrideSpell, list[i])
        AddDerived(set, list, C_Spell and C_Spell.GetBaseSpell, list[i])
    end

    -- No ids at all is an answer, not unknown. Item entries carry no spellID.
    -- Cached as false so the two tables above are not rebuilt on every call.
    if #list == 0 then
        identityCache[cdID] = false
        return nil
    end
    identityCache[cdID] = list
    return list
end

function AC.IdentityIDs(frame)
    if not frame then return nil end
    local fOk, cdID = pcall(function() return frame.cooldownID end)
    if not fOk or not cdID then return nil end
    return AC.IdentityIDsForCooldown(cdID)
end

-- Aura read by spell id

-- A spell the client flags secret answers exactly like one that is not there,
-- so the flag is read first rather than inferred from an empty result.
local function AuraReadable(id)
    if not C_Secrets or not C_Secrets.ShouldSpellAuraBeSecret then return true end
    local ok, secret = pcall(C_Secrets.ShouldSpellAuraBeSecret, id)
    if not ok then return false end
    return not secret
end

-- true the player's copy (or, with allowPet, the pet's), false another caster's, nil cannot tell.
-- isFromPlayerOrPlayerPet is true for any player's aura, so only sourceUnit tells.
local function IsOwnCopy(aura, allowPet)
    local okS, src = pcall(function() return aura.sourceUnit end)
    if not okS or issecret(src) then return nil end
    if type(src) ~= "string" or not UnitIsUnit then return false end
    local okU, same = pcall(UnitIsUnit, "player", src)
    if not okU or issecret(same) then return nil end
    if same == true then return true end
    if allowPet then
        local okP, pet = pcall(UnitIsUnit, "pet", src)
        if not okP or issecret(pet) then return nil end
        if pet == true then return true end
    end
    return false
end

local OWN_FILTERS = { "HARMFUL|PLAYER", "HELPFUL|PLAYER" }

local function OwnByIndex(unit, spellID)
    if not C_UnitAuras.GetAuraDataByIndex then return "unknown" end
    for f = 1, #OWN_FILTERS do
        local ended = false
        for i = 1, 40 do
            local ok, aura = pcall(C_UnitAuras.GetAuraDataByIndex, unit, i, OWN_FILTERS[f])
            if not ok or issecret(aura) then return "unknown" end
            if aura == nil then ended = true break end
            local okS, sid = pcall(function() return aura.spellId end)
            if not okS or issecret(sid) then return "unknown" end
            if sid == spellID then return "aura", aura end
        end
        if not ended then return "unknown" end
    end
    return "none"
end

-- The player's own copy of an aura by spell id: "aura", data; "none" when every read was
-- readable and the player has no copy on the unit; "unknown" otherwise.
local function OwnAura(unit, spellID, allowPet)
    if spellID == nil or issecret(spellID) then return "unknown" end
    unit = unit or "player"
    local ok, aura
    if unit == "player" then
        if not C_UnitAuras.GetPlayerAuraBySpellID then return "unknown" end
        ok, aura = pcall(C_UnitAuras.GetPlayerAuraBySpellID, spellID)
    else
        local okX, exists = pcall(UnitExists, unit)
        if not okX or issecret(exists) or not exists then return "unknown" end
        if not C_UnitAuras.GetUnitAuraBySpellID then return "unknown" end
        ok, aura = pcall(C_UnitAuras.GetUnitAuraBySpellID, unit, spellID)
    end
    if not ok or issecret(aura) then return "unknown" end
    if aura == nil then return "none" end
    local own = IsOwnCopy(aura, allowPet)
    if own == nil then return "unknown" end
    if own then return "aura", aura end
    return OwnByIndex(unit, spellID)
end

-- The only two aura reads a tainted caller may make while auras are secret. On the player a
-- buff holds one copy whoever cast it, so any copy is true. On another unit each caster's copy
-- runs on its own, so only the player's (or the pet's) draws.
local function ReadAura(unit, id)
    if unit == nil or unit == "player" then
        if not C_UnitAuras.GetPlayerAuraBySpellID then return nil end
        local ok, aura = pcall(C_UnitAuras.GetPlayerAuraBySpellID, id)
        return ok and aura or nil
    end
    local kind, aura = OwnAura(unit, id, true)
    if kind == "aura" then return aura end
    return nil
end

-- One DurationObject per frame, rebuilt only when the aura's own timing moves.
-- The hidden Cooldown skips a re-feed by comparing pointers, so a fresh object
-- every tick would re-feed it forever and its OnCooldownDone would never fire.
local fillCache = setmetatable({}, { __mode = "k" })

-- Returns kind, payload for the first identity whose aura is live and reads
-- non-secret. Every DurationObject setter refuses secret arguments from a
-- tainted caller, so a secret duration is skipped, not half read.
local function AuraInstanceOf(aura)
    if not aura then return nil end
    local ok, iid = pcall(function() return aura.auraInstanceID end)
    if not ok or iid == nil or issecret(iid) then return nil end
    return iid
end

function AC.AuraFill(frame, unit)
    local ids = AC.IdentityIDs(frame)
    if not ids then return nil end

    for i = 1, #ids do
        local id = ids[i]
        if AuraReadable(id) then
            local aura = ReadAura(unit, id)
            if aura then
                local okD, dur = pcall(function() return aura.duration end)
                local okE, exp = pcall(function() return aura.expirationTime end)
                if okD and okE and not issecret(dur) and not issecret(exp)
                    and type(dur) == "number" and type(exp) == "number" then
                    if AC.IsAuraPermanent(unit, AuraInstanceOf(aura), dur) then
                        fillCache[frame] = nil
                        return "permanent", nil
                    end
                    local c = fillCache[frame]
                    if c and c.id == id and c.exp == exp and c.dur == dur then
                        return "durobj", c.durObj
                    end
                    local durObj = C_DurationUtil.CreateDuration()
                    durObj:SetTimeFromStart(exp - dur, dur)
                    fillCache[frame] = { id = id, exp = exp, dur = dur, durObj = durObj }
                    return "durobj", durObj
                end
            end
        end
    end
    fillCache[frame] = nil
    return nil
end

-- Stack count by spell id, nil when the buff is down or secret.
function AC.ApplicationsBySpellID(spellID)
    if not spellID or not AuraReadable(spellID) then return nil end
    local aura = ReadAura(nil, spellID)
    if not aura then return nil end
    local ok, apps = pcall(function() return aura.applications end)
    if not ok or apps == nil or issecret(apps) then return nil end
    return apps
end

-- Forever: a Cooldown Manager entry can name a passive while the stacks sit on a buff
-- of the same name. Found by name while readable, then kept by id for later reads.
local nameAuraID, entryName, entrySpell = {}, {}, {}
local function NamedAura(cdID)
    if not cdID then return nil end
    local known = nameAuraID[cdID]
    if known and AuraReadable(known) then
        local aura = ReadAura(nil, known)
        if aura and not issecret(aura) then return aura end
    end
    if not (C_UnitAuras and C_UnitAuras.GetAuraDataBySpellName and C_Spell and C_Spell.GetSpellName) then
        return nil
    end
    local name = entryName[cdID]
    if name == nil then
        local ids = AC.IdentityIDsForCooldown(cdID)
        local first = ids and ids[1]
        local ok, n = false, nil
        if first then ok, n = pcall(C_Spell.GetSpellName, first) end
        name = (ok and type(n) == "string" and not issecret(n)) and n or false
        if name then entryName[cdID], entrySpell[cdID] = name, first end
    end
    if not name then return nil end
    local ok, aura = pcall(C_UnitAuras.GetAuraDataBySpellName, "player", name, "HELPFUL|PLAYER")
    if not ok or aura == nil or issecret(aura) then return nil end
    if IsOwnCopy(aura, true) == false then return nil end
    local sid = aura.spellId
    if sid ~= nil and not issecret(sid) then
        -- One name, two catalogue entries (zhCN Blood Fury and Bloodrage): not this entry's aura.
        if ns.SameSpellByName and ns.SameSpellByName(sid, entrySpell[cdID]) == false then return nil end
        nameAuraID[cdID] = sid
    end
    return aura
end

function AC.ApplicationsByCooldownName(cdID)
    local aura = NamedAura(cdID)
    local apps = aura and aura.applications
    if apps == nil or issecret(apps) then return nil end
    return apps
end

-- True only for a same-name player buff with no duration; a timed buff never draws full.
function AC.PermanentByCooldownName(cdID)
    local aura = NamedAura(cdID)
    local dur = aura and aura.duration
    return dur ~= nil and not issecret(dur) and dur == 0
end

-- true permanent, false expires, nil unknown or secret.
local function GameSaysPermanent(unit, iid)
    if not (C_UnitAuras and C_UnitAuras.DoesAuraHaveExpirationTime) then return nil end
    if not unit or not iid then return nil end
    local ok, hasExp = pcall(C_UnitAuras.DoesAuraHaveExpirationTime, unit, iid)
    if not ok or hasExp == nil or issecret(hasExp) then return nil end
    return hasExp == false
end

-- The single question. The game's answer wins; the duration read is the fallback for
-- when it will not answer. Every fill path asks through here.
function AC.IsAuraPermanent(unit, iid, dur)
    if iid ~= nil then
        local live = GameSaysPermanent(unit, iid)
        if live ~= nil then return live end
    end
    return PermanentFromDuration(dur)
end

-- Fill resolution

-- Returns kind, payload, resolvedUnit: "mirror" widget, "durobj" object, "permanent", or nil.
-- lastVia names the branch that answered, for the report.

local lastVia
local fillVia = setmetatable({}, { __mode = "k" })

function AC.FillVia(frame)
    return frame and fillVia[frame]
end

-- True while the frame's last fill is the faded best guess after a target swap.
function AC.FillFaded(frame)
    return frame ~= nil and fillVia[frame] == "estimate-swap-faded"
end

local function ResolveFillInner(frame, unit)
    local spellID = AC.GetConfigSpellID(frame)

    -- Matched across every id the entry can present, never on one field.
    local learnState, learnDur, learnKey = AC.GetLearnStateForFrame(frame)

    local restricted = AC.AurasRestricted()
    local iOk, iid = pcall(function() return frame.auraInstanceID end)
    -- select(2, pcall(...)) hands back the error string on failure, which then
    -- travels as a unit token. Nil is the only honest answer.
    local uOk, cdmUnit = pcall(function() return frame.auraDataUnit end)
    if not uOk then cdmUnit = nil end

    -- The game's own answer wins. The learned flag is only the fallback for when it
    -- cannot be read, which is auras on a restricted map.
    local live
    if not restricted and iOk and iid then
        live = AC.IsAuraPermanent(unit, iid, nil)
        if live == nil and cdmUnit and cdmUnit ~= unit then
            live = AC.IsAuraPermanent(cdmUnit, iid, nil)
        end
    end
    if live == true then lastVia = "game-permanent" return "permanent", nil end
    if live == nil and learnState == "permanent" then lastVia = "learned-permanent" return "permanent", nil end

    if not restricted and iOk and iid then
        lastVia = "aura"
        local ok, durObj = pcall(C_UnitAuras.GetAuraDuration, unit, iid)
        if ok and durObj then return "durobj", durObj, unit end
        if cdmUnit and cdmUnit ~= unit then
            local rOk, rDur = pcall(C_UnitAuras.GetAuraDuration, cdmUnit, iid)
            if rOk and rDur then return "durobj", rDur, cdmUnit end
        end
    end

    -- No aura instance means nothing feeds the bar; the spell id read below covers it.
    local okIID, iid = pcall(function() return frame.auraInstanceID end)
    local okBar, bar = pcall(function() return frame.Bar end)
    local canMirror = (okBar and bar and bar.GetValue) and true or false

    if canMirror and okIID and iid ~= nil then
        lastVia = "mirror"
        return "mirror", bar
    end

    -- A totem entry carries no aura; the game times it by slot.
    if not canMirror and not (okIID and iid ~= nil) and GetTotemDuration then
        local tOk, slot, exp = pcall(function()
            local t = frame.totemData
            if t then return t.slot, t.expirationTime end
        end)
        local over = exp ~= nil and not issecretvalue(exp) and exp <= GetTime()
        if tOk and slot ~= nil and not issecretvalue(slot) and not over then
            local dOk, tDur = pcall(GetTotemDuration, slot)
            if dOk and tDur then lastVia = "totem" return "durobj", tDur, nil end
        end
    end

    local kind, payload = AC.AuraFill(frame, unit)
    if kind then lastVia = "aurafill" return kind, payload, unit end

    if canMirror then
        lastVia = "mirror-noaura"
        return "mirror", bar
    end

    -- Last resort, and the only estimated one: a measured length replayed from
    -- when the aura appeared. Needs one unrestricted sighting to learn, and it
    -- cannot follow a refresh, so the player can switch it off per spell.
    local start = AC.GetAuraStart(frame)
    local dur = learnDur or AC.GetLearnedDuration(spellID)
    local key = learnKey or spellID
    if dur and (start or auraStart[frame] == false) then
        -- Flagged estimated either way: switched off still means the game is not
        -- feeding it, which is what the tooltip and the right click affordance say.
        if AC.IsEstimateAllowed(key) then
            if start then
                lastVia = "estimate"
            else
                -- Unprovable after a target swap: the player's choice of faded guess, full bar or nothing.
                local mode, guess = AC.EstimateUnknown(), swapGuess[frame]
                if mode == "empty" or not guess then
                    lastVia = "estimate-swap"
                    return nil, nil, nil, true
                end
                lastVia = mode == "full" and "estimate-swap-full" or "estimate-swap-faded"
                start = mode == "full" and guess[2] or guess[1]
            end
            local durObj = C_DurationUtil.CreateDuration()
            durObj:SetTimeFromStart(start, dur)
            return "durobj", durObj, nil, true
        end
        lastVia = "estimate-off"
        return nil, nil, nil, true
    end

    lastVia = "none"
    return nil
end

-- Plain answer from a timer method; nil when absent, failing or secret.
local function DurAsk(d, name)
    local okF, fn = pcall(AC.Field, d, name)
    if not okF or type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, d)
    if not ok or issecret(v) then return nil end
    return v
end

-- A plain timer with nothing left to draw: zero length or ended. Secret or unanswerable is not spent.
function AC.DurSpent(d)
    if d == nil then return false end
    if DurAsk(d, "HasSecretValues") ~= false then return false end
    if DurAsk(d, "IsZero") == true then return true end
    return DurAsk(d, "HasExpired") == true
end

function AC.ResolveFill(frame, unit)
    if not frame then return nil end
    lastVia = nil
    local kind, payload, resolved, estimated = ResolveFillInner(frame, unit)
    -- A present aura with a plain zero length timer has no expiry: permanent, as the game counts it.
    if kind == "durobj" and lastVia == "aura" and DurAsk(payload, "HasSecretValues") == false
        and DurAsk(payload, "IsZero") == true then
        lastVia = "aura-permanent"
        kind, payload, resolved = "permanent", nil, nil
    end
    if kind == "durobj" and AC.DurSpent(payload) then
        lastVia = (lastVia or "durobj") .. "-spent"
        kind, payload, resolved = nil, nil, nil
    end
    if fillVia[frame] ~= lastVia then fillVia[frame] = lastVia end
    -- Runs per lane per row at 30Hz, and FrameCdID builds a closure for its pcall.
    -- Nothing to clear on an empty table, which is the normal case.
    if estimated then
        local cdID = FrameCdID(frame)
        NoteEstimateUsed(cdID, frame)
        if ns.RecEstimateGate then ns.RecEstimateGate(frame, cdID, lastVia) end
    elseif kind and next(estimateUsed) ~= nil then
        ClearEstimateUsed(FrameCdID(frame))
    end
    return kind, payload, resolved
end

-- Frame field reads

-- Application count. May be secret; only pass it to a widget setter.
function AC.ReadApplications(frame)
    if not frame then return nil end
    local ok, ad = pcall(function() return frame.auraDataCached end)
    if ok and ad then
        local okA, apps = pcall(function() return ad.applications end)
        if okA and apps ~= nil then
            if ns.RecStack then ns.RecStack(frame, "cache", apps) end
            return apps
        end
    end
    if AC.AurasRestricted() then
        if ns.RecStack then ns.RecStack(frame, "restricted", nil) end
        return nil
    end
    local uOk, unit = pcall(function() return frame.auraDataUnit end)
    local iOk, iid = pcall(function() return frame.auraInstanceID end)
    if not iOk or not iid then return nil end
    local okD, d = pcall(C_UnitAuras.GetAuraDataByAuraInstanceID,
        (uOk and unit) or "player", iid)
    if okD and d then return d.applications end
    return nil
end

-- Field read for pcall without a closure.
function AC.Field(t, k) return t[k] end

function AC.IsBuffViewerFrame(frame)
    local ok, viewer = pcall(AC.Field, frame, "viewerFrame")
    if not ok or not viewer then return false end
    return viewer == _G["BuffIconCooldownViewer"] or viewer == _G["BuffBarCooldownViewer"]
end

-- A frame whose viewer the game has hidden (Edit Mode visibility Hidden, or out of combat on In
-- Combat): the viewer stops listening for aura and target changes, so the frame's state is stale.
function AC.ViewerFrozen(frame)
    local ok, viewer = pcall(AC.Field, frame, "viewerFrame")
    if not ok or not viewer then return false end
    return ns.PlainShown ~= nil and ns.PlainShown(viewer) == false
end

-- Liveness of a viewer frame. A bar frame answers with isActive; a secret read is
-- unknown and falls back to the aura test every frame can answer.
function AC.FrameLive(frame)
    local okB, bar = pcall(AC.Field, frame, "Bar")
    local isBuff = AC.IsBuffViewerFrame(frame)
    if (okB and bar) or isBuff then
        local okA, active = pcall(AC.Field, frame, "isActive")
        if okA and not issecret(active) then return active == true end
    end
    local okI, iid = pcall(AC.Field, frame, "auraInstanceID")
    if okI and iid ~= nil then return true end
    if isBuff then return false end
    -- Cooldown tile totem: a readable slot, and not past a readable expiry.
    local okT, td = pcall(AC.Field, frame, "totemData")
    if not okT or td == nil or issecret(td) then return false end
    local okS, slot = pcall(AC.Field, td, "slot")
    if not okS or slot == nil or issecret(slot) then return false end
    local okE, exp = pcall(AC.Field, td, "expirationTime")
    if okE and exp ~= nil and not issecret(exp) and exp <= GetTime() then return false end
    return true
end

-- Stack count of a live frame; nil when the frame is down or the count unreadable.
function AC.LiveApplications(frame)
    if not frame or not AC.FrameLive(frame) then return nil end
    return AC.ReadApplications(frame)
end

local spellFillCache = {}

function AC.AuraFillBySpellID(spellID, unit)
    if not spellID or not AuraReadable(spellID) then
        spellFillCache[spellID or 0] = nil
        return nil
    end
    local aura = ReadAura(unit, spellID)
    if not aura then
        spellFillCache[spellID] = nil
        return nil
    end
    local okD, dur = pcall(function() return aura.duration end)
    local okE, exp = pcall(function() return aura.expirationTime end)
    if not okD or not okE or issecret(dur) or issecret(exp)
        or type(dur) ~= "number" or type(exp) ~= "number" then
        spellFillCache[spellID] = nil
        return nil
    end
    if AC.IsAuraPermanent(unit, AuraInstanceOf(aura), dur) then
        spellFillCache[spellID] = nil
        return "permanent", nil
    end
    local c = spellFillCache[spellID]
    if c and c.exp == exp and c.dur == dur and c.unit == unit then
        return "durobj", c.durObj
    end
    local durObj = C_DurationUtil.CreateDuration()
    durObj:SetTimeFromStart(exp - dur, dur)
    spellFillCache[spellID] = { exp = exp, dur = dur, durObj = durObj, unit = unit }
    return "durobj", durObj
end

-- Tick marks: the player's own copy of an aura by spell id. Returns "aura", start, end;
-- "none" when every read was readable and the player has no copy on the unit; otherwise
-- "unknown" (secret, no readable unit, an owner that cannot be told).
local function OwnWindowOf(aura)
    local okD, dur = pcall(function() return aura.duration end)
    local okE, exp = pcall(function() return aura.expirationTime end)
    if not okD or not okE or issecret(dur) or issecret(exp)
        or type(dur) ~= "number" or type(exp) ~= "number" or dur <= 0 then
        return nil
    end
    return exp - dur, exp
end

function AC.OwnAuraWindow(spellID, unit)
    if spellID == nil or issecret(spellID) or not AuraReadable(spellID) then return "unknown" end
    local kind, aura = OwnAura(unit, spellID, false)
    if kind ~= "aura" then return kind end
    local s, e = OwnWindowOf(aura)
    if not s then return "unknown" end
    return "aura", s, e
end

-- Aura spell id for variant naming. May be secret; safe for GetSpellName.
function AC.ReadAuraSpellID(frame)
    if not frame then return nil end
    local ok, ad = pcall(function() return frame.auraDataCached end)
    if ok and ad then
        local okS, sid = pcall(function() return ad.spellId end)
        if okS and sid ~= nil then return sid end
    end
    return nil
end

-- Learning ticker

local learnTicker = CreateFrame("Frame")
learnTicker:RegisterEvent("PLAYER_LOGIN")
learnTicker:RegisterEvent("PLAYER_SPECIALIZATION_CHANGED")
learnTicker:SetScript("OnEvent", function(_, event, unit)
    if event == "PLAYER_SPECIALIZATION_CHANGED" then
        if unit == "player" then
            wipe(estimateUsed)
            wipe(estimateViewer)
        end
        return
    end
    C_Timer.NewTicker(2, AC.LearnVisible)
end)

-- Viewer visibility: Blizzard applies a saved Edit Mode layout only after a reload, and a viewer that
-- is not on Always stops updating while hidden, which blanks Infall's aura history.
do
    local VG = {}
    ns.ViewerGuard = VG

    local VIEWERS = {
        { "EssentialCooldownViewer", "Essential Cooldowns", "hideEssentialCD", "Hide Essential CDs" },
        { "UtilityCooldownViewer", "Utility Cooldowns", "hideUtilityCD", "Hide Utility CDs" },
        { "BuffIconCooldownViewer", "Tracked Buffs", "hideBuffIconCD", "Hide Buff Icons" },
        { "BuffBarCooldownViewer", "Tracked Bars", "hideBuffBarCD", "Hide Buff Bars" },
    }

    -- Where the player hides these viewers with Infall: its own toggles, read live, never assumed on.
    function VG.Where(off)
        local cfg = ns.CONFIG or {}
        local untick, named = {}, {}
        for _, name in ipairs(off) do named[name] = true end
        for _, v in ipairs(VIEWERS) do
            if named[v[2]] and not cfg[v[3]] then untick[#untick + 1] = v[4] end
        end
        local it = #off == 1 and "it" or "them"
        if #untick == 0 then return "Infall already hides " .. it .. " for you." end
        return "To keep " .. it .. " off screen, let Infall hide " .. it .. ": type /ehz, open the Toggles tab and tick "
            .. table.concat(untick, " and ") .. "."
    end

    local function Log(msg)
        if ns.Report and ns.Report.Log then ns.Report.Log("viewers " .. msg) end
    end

    -- The viewers whose Edit Mode visibility is not Always, from Blizzard's own field.
    function VG.Off()
        local always = Enum and Enum.CooldownViewerVisibleSetting and Enum.CooldownViewerVisibleSetting.Always or 0
        local off = {}
        for _, v in ipairs(VIEWERS) do
            local f = _G[v[1]]
            local s = f and f.visibleSetting
            if s ~= nil and not issecret(s) and type(s) == "number" and s ~= always then off[#off + 1] = v[2] end
        end
        return off
    end

    local lastNotice = ""
    local HIDDEN_DIALOG = { button1 = OKAY or "Okay", timeout = 0, whileDead = true, hideOnEscape = true,
        preferredIndex = 3 }

    -- ask: also a popup, for the moment a player leaves Edit Mode having just switched a viewer off.
    function VG.Notice(off, ask)
        local key = table.concat(off, ", ")
        if key == lastNotice then return end
        lastNotice = key
        if key == "" then return end
        local it = #off == 1 and "it" or "them"
        local stops = #off == 1 and "it stops" or "they stop"
        print("|cff00ff00[Infall]|r Edit Mode visibility for " .. key .. " is not Always. While Blizzard hides "
            .. it .. ", " .. stops .. " updating and Infall's aura history goes blank. Set " .. it
            .. " to Always. " .. VG.Where(off))
        Log("notice " .. key .. (ask and " with popup" or ""))
        if not ask or not StaticPopupDialogs or InCombatLockdown() then return end
        HIDDEN_DIALOG.text = key .. (#off == 1 and " is" or " are") .. " not set to Always in Edit Mode. While Blizzard"
            .. " hides " .. it .. ", " .. stops .. " updating and Infall's aura history goes blank.\n\nOpen Edit Mode"
            .. " and set " .. it .. " back to Always. " .. VG.Where(off)
        StaticPopupDialogs.INFALL_VIEWER_HIDDEN = StaticPopupDialogs.INFALL_VIEWER_HIDDEN or HIDDEN_DIALOG
        StaticPopup_Show("INFALL_VIEWER_HIDDEN")
    end

    local RELOAD_DIALOG = {
        button1 = "Reload now",
        button2 = "Later",
        OnAccept = function() ReloadUI() end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
    }

    local waiter, pendingOff
    local function Ask()
        if InCombatLockdown() then
            if not waiter then
                waiter = CreateFrame("Frame")
                waiter:SetScript("OnEvent", function(self)
                    self:UnregisterAllEvents()
                    Ask()
                end)
            end
            waiter:RegisterEvent("PLAYER_REGEN_ENABLED")
            Log("reload ask waits for combat to end")
            return
        end
        Log("reload asked")
        if not StaticPopupDialogs then return end
        RELOAD_DIALOG.text = "Infall set Blizzard's cooldown viewers to Always in Edit Mode, so its timers stay live. "
            .. VG.Where(pendingOff or {}) .. "\n\nBlizzard applies the change after a reload."
        StaticPopupDialogs.INFALL_VIEWER_RELOAD = StaticPopupDialogs.INFALL_VIEWER_RELOAD or RELOAD_DIALOG
        StaticPopup_Show("INFALL_VIEWER_RELOAD")
    end

    -- Bars.lua ForceViewersAlways calls this after its one login save. Asks only when a viewer still reads
    -- off a second later, and once per change: a save that did not stick last session gets the chat line.
    function VG.Saved()
        C_Timer.After(1, function()
            local off = VG.Off()
            if #off == 0 then
                Log("save applied without a reload")
                if InfallDB then InfallDB.viewerSavePending = nil end
                return
            end
            if InfallDB and InfallDB.viewerSavePending then
                Log("save did not stick last session: " .. table.concat(off, ", "))
                VG.Notice(off)
                return
            end
            if InfallDB then InfallDB.viewerSavePending = true end
            pendingOff = off
            Ask()
        end)
    end

    -- Every viewer already reads Always at login: an earlier save stuck.
    function VG.Settled()
        if InfallDB then InfallDB.viewerSavePending = nil end
    end

    -- Bars.lua's login pass calls this: Blizzard interactions wait for PLAYER_LOGIN.
    function VG.Watch()
        if VG.watching or not (EventRegistry and EventRegistry.RegisterCallback) then return end
        VG.watching = true
        EventRegistry:RegisterCallback("EditMode.Exit", function()
            C_Timer.After(0, function() VG.Notice(VG.Off(), true) end)
        end, VG)
    end
end
