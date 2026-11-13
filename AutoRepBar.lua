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
            if gain > 0 and factionID ~= GUILD_FACTION_ID and data.reaction ~= EXALTED then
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
    local name = BiggestGain(chatGains, (WatchedFaction()))
    wipe(chatGains)
    if name then
        Request(name)
    end
end

--------------------------------------------------------------------------------
-- Events
--------------------------------------------------------------------------------

frame:SetScript("OnEvent", function(_, event, arg1)
    if event == "FACTION_STANDING_CHANGED" then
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
