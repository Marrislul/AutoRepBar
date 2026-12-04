local frame = CreateFrame("Frame")

local EXALTED = 8
local GUILD_FACTION_ID = 1168
local issecretvalue = issecretvalue or function() return false end

-- Retail and WoW Forever: addons may not get to read the reputation chat text
-- there, but the game reports the changed faction by ID (FACTION_STANDING_CHANGED)
-- and the bar can be set by ID. That needs no text matching and no opening of
-- collapsed headers. Classic clients read the chat message instead.
local MODERN = (WOW_PROJECT_ID == WOW_PROJECT_MAINLINE or (WOW_PROJECT_CAMELOT ~= nil and WOW_PROJECT_ID == WOW_PROJECT_CAMELOT))
    and C_Reputation ~= nil and C_Reputation.SetWatchedFactionByID ~= nil and C_Reputation.GetFactionDataByID ~= nil

local pending      -- faction to watch once combat ends (ID on modern clients, name on classic)
local queued = false

-- AutoRepBarDB.skip: factions the bar never switches to, faction ID (or the name if
-- there is no ID) -> faction name. Set with a checkbox in the faction's detail window.
local function IsSkipped(factionID, name)
    local skip = AutoRepBarDB and AutoRepBarDB.skip
    if not skip then return false end
    if factionID then return skip[factionID] ~= nil end
    for _, skippedName in pairs(skip) do
        if skippedName == name then return true end
    end
    return false
end

--------------------------------------------------------------------------------
-- Faction list, old and new API
--------------------------------------------------------------------------------

local GetNumFactions = C_Reputation and C_Reputation.GetNumFactions or GetNumFactions
local ExpandFactionHeader = C_Reputation and C_Reputation.ExpandFactionHeader or ExpandFactionHeader
local CollapseFactionHeader = C_Reputation and C_Reputation.CollapseFactionHeader or CollapseFactionHeader
local SetWatchedFactionIndex = C_Reputation and C_Reputation.SetWatchedFactionByIndex or SetWatchedFactionIndex

local function FactionAt(index)
    if C_Reputation and C_Reputation.GetFactionDataByIndex then
        return C_Reputation.GetFactionDataByIndex(index)
    end
    local name, _, standingID, _, _, barValue, _, _, isHeader, isCollapsed, hasRep, _, _, factionID = GetFactionInfo(index)
    if not name then return nil end
    return {
        name = name,
        reaction = standingID,
        currentStanding = barValue,
        isHeader = isHeader,
        isHeaderWithRep = isHeader and hasRep,
        isCollapsed = isCollapsed,
        factionID = factionID,
    }
end

local function WatchedFaction()
    if C_Reputation and C_Reputation.GetWatchedFactionData then
        local data = C_Reputation.GetWatchedFactionData()
        return data and data.name, data and data.factionID
    end
    local name, _, _, _, _, factionID = GetWatchedFactionInfo()
    return name, factionID
end

local function HeaderKey(data)
    return (data.factionID and data.factionID ~= 0) and data.factionID or data.name
end

-- Calls fn(index, data) for every faction until fn returns true. Collapsed
-- headers, nested ones too, are opened for this and closed again afterwards.
local function ForEachFaction(fn)
    local opened = {}
    for _ = 1, 5 do -- each pass opens one more level of nested headers
        local expanded = false
        for i = GetNumFactions(), 1, -1 do
            local data = FactionAt(i)
            if data and data.isHeader and data.isCollapsed then
                opened[HeaderKey(data)] = true
                ExpandFactionHeader(i)
                expanded = true
            end
        end
        if not expanded then break end
    end

    for i = 1, GetNumFactions() do
        local data = FactionAt(i)
        if data and fn(i, data) then break end
    end

    -- back to front, so inner headers close before their parents
    for i = GetNumFactions(), 1, -1 do
        local data = FactionAt(i)
        if data and data.isHeader and opened[HeaderKey(data)] then
            CollapseFactionHeader(i)
        end
    end
end

--------------------------------------------------------------------------------
-- Switching the bar
--------------------------------------------------------------------------------

-- Several factions can gain from one kill or quest. If the bar's faction is one
-- of them, the bar stays. Otherwise the biggest gain wins.
local function BiggestGain(gains, watched)
    if watched ~= nil and gains[watched] then return nil end
    local best, bestGain
    for faction, gain in pairs(gains) do
        if not bestGain or gain > bestGain then
            best, bestGain = faction, gain
        end
    end
    return best
end

local function WatchByID(factionID)
    local _, watchedID = WatchedFaction()
    if watchedID == factionID then return end
    local data = C_Reputation.GetFactionDataByID(factionID)
    if data and data.reaction ~= EXALTED then
        C_Reputation.SetWatchedFactionByID(factionID)
    end
end

local function WatchByName(factionName)
    if WatchedFaction() == factionName then return end
    local function TryWatch(index, data)
        if data.name == factionName and (not data.isHeader or data.isHeaderWithRep) then
            if data.reaction ~= EXALTED then
                SetWatchedFactionIndex(index)
            end
            return true
        end
    end
    -- Fast path: the faction is visible already, no need to touch the headers.
    for i = 1, GetNumFactions() do
        local data = FactionAt(i)
        if data and TryWatch(i, data) then return end
    end
    ForEachFaction(TryWatch)
end

local function Switch(faction)
    if MODERN then
        WatchByID(faction)
    else
        WatchByName(faction)
    end
end

-- The bar only changes outside of combat; the last gain during a fight wins.
local function Request(faction)
    if UnitAffectingCombat("player") then
        pending = faction
    else
        Switch(faction)
    end
end

--------------------------------------------------------------------------------
-- Modern clients: FACTION_STANDING_CHANGED gives the faction ID
--------------------------------------------------------------------------------

local standings = {} -- factionID -> standing, to tell gains from losses
local changed = {}

local function Remember(_, data)
    if data.factionID and data.factionID > 0 and not issecretvalue(data.currentStanding) then
        standings[data.factionID] = data.currentStanding
    end
end

local function ProcessStandingChanges()
    queued = false
    local _, watchedID = WatchedFaction()
    local gains = {}
    for factionID in pairs(changed) do
        local data = C_Reputation.GetFactionDataByID(factionID)
        if data and not issecretvalue(data.currentStanding) then
            local previous = standings[factionID]
            standings[factionID] = data.currentStanding
            -- a faction we haven't seen before (new this session) counts as a gain
            local gain = previous and (data.currentStanding - previous) or 1
            if gain > 0 and factionID ~= GUILD_FACTION_ID and data.reaction ~= EXALTED and not IsSkipped(factionID) then
                gains[factionID] = gain
            end
        end
    end
    wipe(changed)
    local factionID = BiggestGain(gains, watchedID)
    if factionID then
        Request(factionID)
    end
end

--------------------------------------------------------------------------------
-- Classic clients: the reputation chat message gives the faction name
--------------------------------------------------------------------------------

-- Locale-safe patterns from the game's own strings, e.g.
-- FACTION_STANDING_INCREASED = "Reputation with %s increased by %d."
local function ToPattern(text)
    text = text:gsub("%%%d?%$?s", "\001"):gsub("%%%d?%$?d", "\002")
    text = text:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
    text = text:gsub("\001", "(.+)"):gsub("\002", "(%%d+)")
    return "^" .. text
end

-- Bonus messages ("... increased by 10. (+1 bonus)") start like the plain one.
local patterns = {}
for _, text in ipairs({ FACTION_STANDING_INCREASED, FACTION_STANDING_INCREASED_GENERIC }) do
    if type(text) == "string" then
        patterns[#patterns + 1] = ToPattern(text)
    end
end

local function ParseGain(msg)
    for _, pattern in ipairs(patterns) do
        local name, amount = msg:match(pattern)
        if name then
            if amount and tonumber(name) and not tonumber(amount) then
                name, amount = amount, name -- the locale puts the number first
            end
            return name, tonumber(amount) or 1
        end
    end
end

local chatGains = {}

local function ProcessChatGains()
    queued = false
    for name in pairs(chatGains) do
        if IsSkipped(nil, name) then chatGains[name] = nil end
    end
    local name = BiggestGain(chatGains, (WatchedFaction()))
    wipe(chatGains)
    if name then
        Request(name)
    end
end

--------------------------------------------------------------------------------
-- "Skip in Auto Rep Bar" checkbox in the faction's detail window
--------------------------------------------------------------------------------

local GetSelectedFaction = C_Reputation and C_Reputation.GetSelectedFaction or GetSelectedFaction
local checkbox

-- The faction shown in the detail window; nil for none or a header without reputation.
local function SelectedFaction()
    local index = GetSelectedFaction()
    if not index or index <= 0 then return nil end
    local data = FactionAt(index)
    if not data or issecretvalue(data.name) or issecretvalue(data.factionID) then return nil end
    if data.isHeader and not data.isHeaderWithRep then return nil end
    return data
end

local function SkipKey(data)
    return (data.factionID and data.factionID > 0) and data.factionID or data.name
end

local function UpdateCheckbox()
    local data = SelectedFaction()
    checkbox:SetShown(data ~= nil)
    if data then
        checkbox:SetChecked(AutoRepBarDB.skip[SkipKey(data)] ~= nil)
    end
end

local function OnCheckboxClick(self)
    local data = SelectedFaction()
    if data then
        AutoRepBarDB.skip[SkipKey(data)] = self:GetChecked() and data.name or nil
    end
    PlaySound(self:GetChecked() and SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON or SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_OFF)
end

local function OnCheckboxEnter(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText("Auto Rep Bar won't switch your reputation bar to this faction. You can still pick it yourself.", nil, nil, nil, nil, true)
end

-- Forever and retail: a side pane with the checkboxes in its footer. Ours goes below
-- "Show as Experience Bar".
local function SetUpSidePane(detail)
    checkbox = CreateFrame("CheckButton", nil, detail)
    checkbox:SetSize(26, 26)
    checkbox:SetPoint("TOPLEFT", detail.WatchFactionCheckbox, "BOTTOMLEFT", 0, -2)
    checkbox:SetNormalAtlas("checkbox-minimal")
    checkbox:SetPushedAtlas("checkbox-minimal")
    local check = checkbox:CreateTexture(nil, "ARTWORK")
    check:SetAtlas("checkmark-minimal")
    check:SetAllPoints()
    checkbox:SetCheckedTexture(check)
    local label = checkbox:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    label:SetPoint("LEFT", checkbox, "RIGHT", 2, 0)
    label:SetWidth(158)
    label:SetJustifyH("LEFT")
    label:SetText("Skip in Auto Rep Bar")

    hooksecurefunc(detail, "Refresh", UpdateCheckbox)
    -- picking another faction calls the pane's Refresh from before the hook
    EventRegistry:RegisterCallback("ReputationFrame.NewFactionSelected", UpdateCheckbox, checkbox)
end

-- Returns false while the reputation window isn't loaded yet. Forever only for now;
-- classic clients have no checkbox yet, so nothing is skipped there.
local function SetUpCheckbox()
    if checkbox then return true end
    if ReputationFrame and ReputationFrame.ReputationDetailFrame
        and ReputationFrame.ReputationDetailFrame.WatchFactionCheckbox then
        SetUpSidePane(ReputationFrame.ReputationDetailFrame)
    else
        return false
    end
    checkbox:SetScript("OnClick", OnCheckboxClick)
    checkbox:SetScript("OnEnter", OnCheckboxEnter)
    checkbox:SetScript("OnLeave", GameTooltip_Hide)
    checkbox:Hide()
    return true
end

--------------------------------------------------------------------------------
-- Events
--------------------------------------------------------------------------------

frame:SetScript("OnEvent", function(_, event, arg1)
    if event == "ADDON_LOADED" then
        if arg1 == "AutoRepBar" then
            AutoRepBarDB = AutoRepBarDB or {}
            AutoRepBarDB.skip = AutoRepBarDB.skip or {}
        end
        if AutoRepBarDB and (not MODERN or SetUpCheckbox()) then
            frame:UnregisterEvent("ADDON_LOADED")
        end

    elseif event == "FACTION_STANDING_CHANGED" then
        if type(arg1) ~= "number" or issecretvalue(arg1) then return end
        changed[arg1] = true
        if not queued then
            queued = true
            C_Timer.After(0, ProcessStandingChanges) -- collect all factions of this kill first
        end

    elseif event == "CHAT_MSG_COMBAT_FACTION_CHANGE" then
        if type(arg1) ~= "string" or issecretvalue(arg1) then return end
        local name, amount = ParseGain(arg1)
        if not name then return end
        chatGains[name] = (chatGains[name] or 0) + amount
        if not queued then
            queued = true
            C_Timer.After(0, ProcessChatGains)
        end

    elseif event == "PLAYER_ENTERING_WORLD" then
        -- starting values, so a later change can be told apart as gain or loss
        frame:UnregisterEvent("PLAYER_ENTERING_WORLD")
        ForEachFaction(Remember)

    elseif event == "PLAYER_REGEN_ENABLED" then
        if pending then
            local faction = pending
            pending = nil
            Switch(faction)
        end
    end
end)

if MODERN then
    frame:RegisterEvent("FACTION_STANDING_CHANGED")
    frame:RegisterEvent("PLAYER_ENTERING_WORLD")
else
    frame:RegisterEvent("CHAT_MSG_COMBAT_FACTION_CHANGE")
end
frame:RegisterEvent("PLAYER_REGEN_ENABLED")
frame:RegisterEvent("ADDON_LOADED")
