-- Private to this addon's namespace and character. No cross-addon price cache.
local _, ns = ...
local AH = C_AuctionHouse
local market = {}
ns.Market = market
local history
local function now()
    return GetServerTime and GetServerTime() or time()
end

function market.init(db)
    db.marketHistory = db.marketHistory or {}
    local scope = (GetRealmName() or "") .. ":" .. (UnitFactionGroup("player") or "")
    db.marketHistory[scope] = db.marketHistory[scope] or {}
    history = db.marketHistory[scope]
end

local function getHistory(id)
    local list = history and history[id]
    if list then
        while list[1] and now() - list[1].at > 7 * 86400 do table.remove(list, 1) end
        if #list > 0 then return list end
        history[id] = nil
    end
end

function market.unavailable(id)
    local list = getHistory(id)
    if list then list.unavailable = true end
end

function market.price(id)
    local list = getHistory(id)
    if not list or list.unavailable then return end
    local prices = {}
    for i, point in ipairs(list) do prices[i] = point.typical end
    table.sort(prices)
    local n = #prices
    return math.floor((prices[math.ceil(n/2)] + prices[math.floor(n/2)+1]) / 2 + .5)
end

function market.details(id, money)
    local list = getHistory(id)
    if not list then return "No recent AH scan" end
    if list.unavailable then return "No current buyouts found" end
    local last = list[#list]
    local age = math.max(0, now() - last.at)
    local when = age < 60 and "just now" or age < 3600 and math.floor(age/60) .. "m ago" or math.floor(age/3600) .. "h ago"
    local lines = { (#list == 1 and "Based on one scan" or #list .. " scans") .. " • " .. when,
        "Lowest listing: " .. money(last.low), "Typical asking price: " .. money(market.price(id)) }
    if last.partial then lines[#lines+1] = "Partial results from the AH" end
    for _, level in ipairs(last.levels) do
        lines[#lines+1] = level.qty .. " at " .. money(level.price) .. " each"
    end
    return table.concat(lines, "\n")
end

local function snapshot(key, commodity)
    local target = commodity and key.itemID or key
    local count = commodity and AH.GetNumCommoditySearchResults or AH.GetNumItemSearchResults
    local info = commodity and AH.GetCommoditySearchResultInfo or AH.GetItemSearchResultInfo
    local full = commodity and AH.HasFullCommoditySearchResults or AH.HasFullItemSearchResults
    local partial = full and not full(target)
    local levels, total = {}, 0
    for i = 1, count(target) do
        local row = info(target, i)
        if row and not row.containsOwnerItem and not row.containsAccountItem and row.quantity > 0 then
            local k = row.itemKey
            local price
            if commodity and row.itemID == key.itemID then
                price = row.unitPrice
            elseif not commodity and k and k.itemID == key.itemID and (k.itemSuffix or 0) == (key.itemSuffix or 0)
                and (k.battlePetSpeciesID or 0) == (key.battlePetSpeciesID or 0)
                and ((key.itemLevel or 0) == 0 or k.itemLevel == key.itemLevel) and row.buyoutAmount then
                price = math.ceil(row.buyoutAmount / row.quantity)
            end
            if price and price > 0 then
                levels[price] = (levels[price] or 0) + row.quantity
                total = total + row.quantity
            end
        end
    end
    if total == 0 then return end
    local prices = {}
    for price in pairs(levels) do prices[#prices+1] = price end
    table.sort(prices)
    local point = { partial = partial, at = now(), low = prices[1], levels = {} }
    local units = 0
    for i, price in ipairs(prices) do
        if i <= 3 then point.levels[i] = { price = price, qty = levels[price] } end
        units = units + levels[price]
        if units * 2 >= total and not point.typical then point.typical = price end
    end
    return point
end

function market.record(key, commodity)
    local ok, point = pcall(snapshot, key, commodity)
    if not ok then return nil end
    if not point then
        market.unavailable(key.itemID)
        return false
    end
    local list = getHistory(key.itemID) or {}
    list.unavailable = nil
    history[key.itemID] = list
    -- Repeated sniper checks within one minute represent one sample.
    if #list > 0 and point.at - list[#list].at < 60 then table.remove(list) end
    list[#list+1] = point
    if #list > 12 then table.remove(list, 1) end
    return true
end
