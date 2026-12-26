local _, ns = ...
local market = ns.Market
local AH = C_AuctionHouse
-- One outstanding search at a time. Ignore replies for unrelated items.
local frame = CreateFrame("Frame")
local open, queue, index, key, deadline, nextQuery, hits, update
local function finish(message)
    queue, key = nil, nil
    frame:SetScript("OnUpdate", nil)
    update(false, message)
end

local function advance()
    key = nil
    index = index + 1
    if index > #queue then
        finish(("Priced %d of %d"):format(hits, #queue))
    else
        deadline = GetTime() + 18
        update(true, ("Scanning %d/%d"):format(index, #queue))
    end
end

local function tick()
    local t = GetTime()
    if t >= deadline then return advance() end
    if key or t < nextQuery or InCombatLockdown() then return end
    nextQuery = t + .5
    if AH.IsThrottledMessageSystemReady and not AH.IsThrottledMessageSystemReady() then return end
    key = AH.MakeItemKey(queue[index])
    nextQuery = t + 3
    if not key or not pcall(AH.SendSearchQuery, key, {}, true) then advance() end
end

function market.scan(ids, callback)
    if queue then return finish("Scan stopped") end
    if not open and not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then
        return callback(false, "Open the Auction House")
    end
    if not AH or not AH.SendSearchQuery or not AH.MakeItemKey then return callback(false, "AH search unavailable") end
    if #ids == 0 then return callback(false, "No items to scan") end
    queue, update, index, hits = ids, callback, 0, 0
    nextQuery = math.max(nextQuery or 0, GetTime())
    advance()
    frame:SetScript("OnUpdate", tick)
end

frame:SetScript("OnEvent", function(_, event, value)
    if event == "AUCTION_HOUSE_SHOW" then open = true; return end
    if event == "AUCTION_HOUSE_CLOSED" or event == "PLAYER_REGEN_DISABLED" then
        if event == "AUCTION_HOUSE_CLOSED" then open = false end
        if queue then finish("Scan stopped") end
        return
    end
    if not key then return end
    local commodity = event == "COMMODITY_SEARCH_RESULTS_UPDATED"
    if commodity then
        if value ~= key.itemID then return end
    elseif not value or value.itemID ~= key.itemID or (value.itemSuffix or 0) ~= (key.itemSuffix or 0)
        or (value.battlePetSpeciesID or 0) ~= (key.battlePetSpeciesID or 0)
        or ((key.itemLevel or 0) ~= 0 and value.itemLevel ~= key.itemLevel) then return end
    if market.record(key, commodity) then hits = hits + 1 end
    advance()
end)
for _, event in ipairs({"AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED", "PLAYER_REGEN_DISABLED",
    "COMMODITY_SEARCH_RESULTS_UPDATED", "ITEM_SEARCH_RESULTS_UPDATED"}) do
    frame:RegisterEvent(event)
end
