local frame = CreateFrame("Frame")
local pendingFaction = nil

-- Build a locale-safe pattern from the global format string
-- FACTION_STANDING_INCREASED = "Reputation with %s increased by %d."
local incPattern = FACTION_STANDING_INCREASED:gsub("%.", "%%."):gsub("%%s", "(.+)"):gsub("%%d", "%%d+")

-- Find the faction among the currently enumerable factions and watch it
-- (skip if Exalted). Returns true if the faction was found.
local function TryWatch(factionName)
    for i = 1, GetNumFactions() do
        local name, _, standingId, _, _, _, _, _, isHeader = GetFactionInfo(i)
        if not isHeader and name == factionName then
            if standingId ~= 8 then
                SetWatchedFactionIndex(i)
            end
            return true
        end
    end
    return false
end

local function SwitchRepBar(factionName)
    -- Already the watched bar? Nothing to do.
    if GetWatchedFactionInfo() == factionName then return end

    -- Fast path: faction is already visible, no header churn needed.
    if TryWatch(factionName) then return end

    -- Otherwise expand collapsed headers so all factions are enumerable,
    -- search again, then restore the headers we expanded.
    local collapsedHeaders = {}
    for i = GetNumFactions(), 1, -1 do
        local name, _, _, _, _, _, _, _, isHeader, isCollapsed = GetFactionInfo(i)
        if isHeader and isCollapsed then
            collapsedHeaders[name] = true
            ExpandFactionHeader(i)
        end
    end

    TryWatch(factionName)

    -- Re-collapse any headers we expanded
    for i = GetNumFactions(), 1, -1 do
        local name, _, _, _, _, _, _, _, isHeader = GetFactionInfo(i)
        if isHeader and collapsedHeaders[name] then
            CollapseFactionHeader(i)
        end
    end
end

frame:SetScript("OnEvent", function(self, event, msg)
    if event == "CHAT_MSG_COMBAT_FACTION_CHANGE" then
        local faction = msg:match(incPattern)
        if not faction then return end

        if UnitAffectingCombat("player") then
            pendingFaction = faction
        else
            SwitchRepBar(faction)
        end

    elseif event == "PLAYER_REGEN_ENABLED" then
        if pendingFaction then
            SwitchRepBar(pendingFaction)
            pendingFaction = nil
        end
    end
end)

frame:RegisterEvent("CHAT_MSG_COMBAT_FACTION_CHANGE")
frame:RegisterEvent("PLAYER_REGEN_ENABLED")
