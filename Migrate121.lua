-- EventHorizon Infall: 12.1 aura timing notice. Shown once, then reachable from
-- the 12.1 Note button in settings. Does not modify the Cooldown Manager.

local ns = EventHorizon_Infall
local M = {}
ns.Migrate121 = M

local PAD = 24          -- 8px grid
local GAP = 16
local WIDTH = 540

local win
local SetActionsEnabled   -- defined in the combat section below

local function Say(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cff00ff00[Infall]|r " .. msg)
end

-- Detection

local function NameOf(cdID)
    local iOk, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, cdID)
    if iOk and info then
        local sid = info.overrideSpellID or info.spellID
        if sid then return C_Spell.GetSpellName(sid) end
    end
    return nil
end

local function Untimed(cdID)
    local SL = ns.SlotLanes
    if not (SL and SL.EntryTiming) then return true end
    return not SL.EntryTiming(cdID)
end

local VIEWERS = { "BuffIconCooldownViewer", "BuffBarCooldownViewer", "EssentialCooldownViewer",
    "UtilityCooldownViewer" }

-- Tracked Buffs icons, and buff pairings no viewer displays, that the game cannot time. Reads the live
-- viewers, not GetCooldownViewerCategorySet, which includes entries the player has since hidden.
function M.FindAffected()
    local out, seen, shown = {}, {}, {}
    local function Add(cdID)
        if cdID == nil or seen[cdID] then return end
        seen[cdID] = true
        if Untimed(cdID) then
            out[#out + 1] = { cooldownID = cdID, name = NameOf(cdID) or ("Cooldown " .. tostring(cdID)) }
        end
    end
    local ok = pcall(function()
        for _, vname in ipairs(VIEWERS) do
            local viewer = _G[vname]
            local pool = viewer and viewer.itemFramePool
            if pool then
                for frame in pool:EnumerateActive() do
                    local cdID = frame.cooldownID
                    if cdID then
                        shown[cdID] = true
                        if vname == "BuffIconCooldownViewer" then Add(cdID) end
                    end
                end
            end
        end
        local bm = ns.CONFIG and ns.CONFIG.buffMappings
        for _, row in ipairs(bm and ns.cooldownBars or {}) do
            local maps = (row.cooldownID and bm[row.cooldownID]) or (row.baseSpellID and bm[row.baseSpellID])
                or (row.spellID and bm[row.spellID])
            for l = 1, maps and 3 or 0 do
                local m = maps[l]
                local ids = m and not m.customDuration and not m.glowSource and m.buffCooldownIDs
                for i = 1, ids and #ids or 0 do
                    if not shown[ids[i]] then Add(ids[i]) end
                end
            end
        end
    end)
    if not ok then return {} end

    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

-- Names up to four, otherwise a count.
function M.AffectedNames(list)
    local n = #list
    if n == 0 then return "" end
    if n <= 4 then
        local names = {}
        for _, e in ipairs(list) do names[#names + 1] = e.name end
        return table.concat(names, ", ")
    end
    return string.format("%d buffs, including %s, %s and %s",
        n, list[1].name, list[2].name, list[3].name)
end

-- Window

local function OpenCooldownManager()
    if InCombatLockdown() then
        Say("The Cooldown Manager cannot be opened in combat.")
        return
    end
    if SettingsPanel and SettingsPanel:IsShown() then
        HideUIPanel(SettingsPanel)
    end
    if CooldownViewerSettings and CooldownViewerSettings.TogglePanel then
        pcall(function() CooldownViewerSettings:TogglePanel() end)
    end
end

local function MakeButton(parent, text)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetText(text)
    b:SetHeight(24)
    b:SetWidth(math.max(96, b:GetFontString():GetStringWidth() + 32))
    return b
end

local function BuildWindow()
    local f = CreateFrame("Frame", "InfallMigrationFrame", UIParent, "BasicFrameTemplateWithInset")
    f:SetWidth(WIDTH)
    f:SetPoint("CENTER", UIParent, "CENTER", 0, 120)
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)

    if f.SetTitle then f:SetTitle("EventHorizon Infall")
    elseif f.TitleText then f.TitleText:SetText("EventHorizon Infall") end

    -- Template seats the title against the top edge.
    local title = (f.TitleContainer and f.TitleContainer.TitleText) or f.TitleText
    if title then
        pcall(function()
            title:ClearAllPoints()
            title:SetPoint("TOP", f, "TOP", 0, -8)
        end)
    end

    f.heading = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    f.heading:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, -40)
    f.heading:SetJustifyH("LEFT")

    f.body = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.body:SetPoint("TOPLEFT", f.heading, "BOTTOMLEFT", 0, -GAP)
    f.body:SetWidth(WIDTH - PAD * 2)
    f.body:SetJustifyH("LEFT")
    f.body:SetJustifyV("TOP")
    f.body:SetSpacing(4)

    f.list = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    f.list:SetPoint("TOPLEFT", f.body, "BOTTOMLEFT", 0, -GAP)
    f.list:SetWidth(WIDTH - PAD * 2)
    f.list:SetJustifyH("LEFT")
    f.list:SetJustifyV("TOP")
    f.list:SetSpacing(4)
    f.list:SetTextColor(1, 0.82, 0)

    f.btnPrimary = MakeButton(f, "Open Cooldown Manager")
    f.btnPrimary.combatLocked = true
    f.btnSettings = MakeButton(f, "Open EventHorizon")
    f.btnSecondary = MakeButton(f, "Close")

    f.note = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    f.note:SetJustifyH("RIGHT")
    f.note:SetText("Available after combat.")
    f.note:Hide()

    f.btnPrimary:SetScript("OnClick", OpenCooldownManager)
    f.btnSettings:SetScript("OnClick", function()
        if InCombatLockdown() then
            Say("Settings cannot be opened in combat.")
            return
        end
        f:Hide()
        if ns.OpenSettings then ns.OpenSettings() end
    end)
    f.btnSecondary:SetScript("OnClick", function() f:Hide() end)

    f:Hide()
    return f
end

local function Layout(f)
    local contentBottom = 40 + f.heading:GetStringHeight() + GAP
        + f.body:GetStringHeight() + GAP + f.list:GetStringHeight()

    f.btnSecondary:ClearAllPoints()
    f.btnSecondary:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -PAD, PAD - 8)
    f.btnSettings:ClearAllPoints()
    f.btnSettings:SetPoint("RIGHT", f.btnSecondary, "LEFT", -8, 0)
    f.btnPrimary:ClearAllPoints()
    f.btnPrimary:SetPoint("RIGHT", f.btnSettings, "LEFT", -8, 0)
    -- Above the buttons, in room kept for it, so it never sits under one.
    f.note:ClearAllPoints()
    f.note:SetPoint("BOTTOMRIGHT", f.btnSecondary, "TOPRIGHT", 0, 6)

    f:SetHeight(contentBottom + GAP + 18 + 24 + PAD)
end

function M.ShowNote()
    win = win or BuildWindow()
    local list = M.FindAffected()

    local n = "|cffffd100%d.|r  "
    win.heading:SetText("Setting up EventHorizon")
    win.body:SetText(
        "EventHorizon builds its bars from Blizzard's Cooldown Manager.\n\n"
        .. n:format(1) .. "Put the abilities you want as bars in the Essential section.\n\n"
        .. n:format(2) .. "On the Buffs tab, drag their buffs and DoTs into Tracked Bars for the "
        .. "most exact timing. Tracked Buffs works too: where addons cannot read a buff, the game "
        .. "times it when it can, and Infall fades it when unsure. If the game cannot, the bar is "
        .. "at best an estimate from your cast, which misses refreshes and haste.\n\n"
        .. n:format(3) .. "In EventHorizon's Bars tab, pair each ability with its buff or DoT, "
        .. "or let Pair Buffs Automatically in Toggles do it for you.\n\n"
        .. "Type /ehz to open EventHorizon any time. This guide is the Setup Guide button on its Bars tab."
    )
    win.list:SetText(#list > 0 and ("The game cannot time these:\n" .. M.AffectedNames(list)) or "")

    Layout(win)
    SetActionsEnabled(not InCombatLockdown())
    win:Show()
end

-- Combat. The window stays up; only opening Blizzard's panel is restricted.

local queuedPrompt = false

SetActionsEnabled = function(enabled)
    if not win then return end
    if win.btnPrimary.combatLocked then
        if enabled then win.btnPrimary:Enable() else win.btnPrimary:Disable() end
    end
    if enabled then win.btnSettings:Enable() else win.btnSettings:Disable() end
    if win.note then win.note:SetShown(not enabled) end
end

local combatWatcher = CreateFrame("Frame")
combatWatcher:RegisterEvent("PLAYER_REGEN_DISABLED")
combatWatcher:RegisterEvent("PLAYER_REGEN_ENABLED")
combatWatcher:SetScript("OnEvent", function(_, event)
    if event == "PLAYER_REGEN_DISABLED" then
        SetActionsEnabled(false)
    else
        SetActionsEnabled(true)
        if queuedPrompt then
            queuedPrompt = false
            C_Timer.After(1, function() M.CheckOnLogin() end)
        end
    end
end)

-- Login

function M.CheckOnLogin()
    if InfallDB and InfallDB.seen121Note then return end
    -- Deferred until combat ends.
    if InCombatLockdown() then
        queuedPrompt = true
        return
    end
    if #M.FindAffected() == 0 then return end

    InfallDB = InfallDB or {}
    InfallDB.seen121Note = true
    M.ShowNote()
end

