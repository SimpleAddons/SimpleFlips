local _, ns = ...

local function integer(value)
    return type(value) == "number" and value >= 0 and value == math.floor(value)
end

local function portion(total, qty, taken)
    if taken == qty then return total end
    return math.floor(total * taken / qty + .5)
end

local function nameKey(value)
    if type(value) ~= "string" then return "" end
    return value:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):match("^%s*(.-)%s*$"):lower()
end

function ns.AddPurchase(db, id, name, quantity, cost, timestamp, live)
    if not integer(id) or id == 0 or not integer(quantity) or quantity == 0 or not integer(cost) or cost == 0 then return end
    local purchase = { kind = "buy", id = id, name = name, qty = quantity, cost = cost, at = timestamp }
    if live then purchase.pendingQty, purchase.pendingCost = quantity, cost end
    db.records[#db.records + 1] = purchase
    return purchase
end

-- Invoices can combine orders or split them into several mails. Reconcile the
-- quantity and copper amount against recent confirmed orders before importing.
function ns.AddBuyerInvoice(db, id, name, quantity, cost, timestamp)
    if not integer(id) or id == 0 or not integer(quantity) or quantity <= 0 or not integer(cost) or cost <= 0 then return false end
    local available = {}
    for _, purchase in ipairs(db.records) do
        if purchase.kind == "buy" and purchase.id == id and (purchase.pendingQty or 0) > 0
            and math.abs(purchase.at - timestamp) <= 3600 then
            available[#available + 1] = purchase
        end
    end
    -- Prefer an exact order to consuming portions of unrelated purchases.
    for _, purchase in ipairs(available) do
        if purchase.pendingQty == quantity and purchase.pendingCost == cost then
            purchase.pendingQty, purchase.pendingCost = nil, nil
            return true
        end
    end
    local plan, matchedQty, matchedCost = {}, 0, 0
    for _, purchase in ipairs(available) do
        if matchedQty >= quantity then break end
        local take = math.min(purchase.pendingQty, quantity - matchedQty)
        local value = portion(purchase.pendingCost, purchase.pendingQty, take)
        plan[#plan + 1] = { purchase = purchase, qty = take, cost = value }
        matchedQty, matchedCost = matchedQty + take, matchedCost + value
    end
    -- Only reconcile an entire invoice when the totals agree. For a partially
    -- observed invoice the remaining units and their cost become a new lot.
    if matchedQty > 0 and ((matchedQty == quantity and matchedCost == cost)
        or (matchedQty < quantity and matchedCost < cost)) then
        for _, entry in ipairs(plan) do
            local purchase = entry.purchase
            purchase.pendingQty = purchase.pendingQty - entry.qty
            purchase.pendingCost = purchase.pendingCost - entry.cost
            if purchase.pendingQty == 0 then purchase.pendingQty, purchase.pendingCost = nil, nil end
        end
        quantity, cost = quantity - matchedQty, cost - matchedCost
        if quantity == 0 then return true end
    elseif matchedQty == quantity and #plan == 1 then
        -- A server invoice supersedes a confirmed quote if its exact quantity
        -- matches a single complete, previously unreconciled order.
        local purchase = plan[1].purchase
        if purchase.qty == quantity and purchase.pendingQty == quantity and #available == 1 then
            purchase.cost = cost
            purchase.pendingQty, purchase.pendingCost = nil, nil
            return true
        end
        -- Ambiguous same-item invoices are recorded separately for review rather
        -- than silently changing the price of an unrelated purchase.
    end
    return ns.AddPurchase(db, id, name, quantity, cost, timestamp, false) ~= nil
end

function ns.AddSale(db, name, quantity, proceeds, timestamp)
    if type(name) ~= "string" or name == "" or not integer(quantity) or not integer(proceeds) then return false end
    db.records[#db.records + 1] = { kind = "sell", name = name, qty = quantity, proceeds = proceeds, at = timestamp }
    return true
end

-- No unique inbox mail ID is exposed. Stable invoice fields plus approximate
-- expiry identify each message; the per-scan claimed set handles identical mails.
function ns.MatchInvoice(db, signature, expiry, claimed)
    for index, entry in ipairs(db.invoices) do
        if entry.signature == signature and not claimed[index] and math.abs(entry.expiry - expiry) <= 120 then
            claimed[index] = true
            return true
        end
    end
    return false
end

function ns.RememberInvoice(db, signature, expiry, claimed)
    db.invoices[#db.invoices + 1] = { signature = signature, expiry = expiry }
    claimed[#db.invoices] = true
end

-- Inclusive timestamps use record indices to separate stops and starts in the same second.
function ns.InRun(run, at, index)
    if not run or at < run.start or (at == run.start and index < (run.firstRecord or 1)) then return false end
    return not run.finish or at < run.finish or (at == run.finish and index <= (run.lastRecord or math.huge))
end

function ns.Summarize(db, cutoff, fee, getPrice, getName, through, includes)
    local result = { spent = 0, openCost = 0, pricedCost = 0, resale = 0, estimated = 0, realized = 0,
        realizedCost = 0, unmatched = 0, unmatchedSales = 0, unknownQty = 0, bought = 0, rows = {} }
    result.flipProfit, result.flipQty = 0, 0
    local ordered, lots, rows = {}, {}, {}
    result.sales, result.received, result.matchedQty = {}, 0, 0
    for index, record in ipairs(db.records) do ordered[#ordered + 1] = { record = record, index = index } end
    table.sort(ordered, function(a, b)
        if a.record.at == b.record.at then
            -- Mail arrival estimates can round a buy and sale to the same second.
            if a.record.kind ~= b.record.kind then return a.record.kind == "buy" end
            return a.index < b.index
        end
        return a.record.at < b.record.at
    end)

    for _, entry in ipairs(ordered) do
        local record = entry.record
        -- Later payouts close earlier lots, but only payouts inside the window
        -- contribute to its cash flow. Keep the two views independent.
        local inPeriod = (not through or record.at <= through) and record.at >= cutoff and (not includes or includes(record.at, entry.index))
        if record.kind == "buy" then
            local name = getName(record.id) or record.name or ("Item #" .. record.id)
            local lot = { id = record.id, name = name, original = record.name, qty = record.qty, cost = record.cost, inPeriod = inPeriod }
            lots[#lots + 1] = lot
            if inPeriod then
                local row = rows[record.id] or { id = record.id, name = name, bought = 0, spent = 0, openQty = 0, openCost = 0, last = 0 }
                rows[record.id] = row
                row.bought = row.bought + record.qty
                row.spent = row.spent + record.cost
                row.last = math.max(row.last, record.at)
                result.spent = result.spent + record.cost
                result.bought = result.bought + record.qty
            end
        elseif record.kind == "sell" then
            local itemID, ambiguous
            local saleName = nameKey(record.name)
            for _, lot in ipairs(lots) do
                if lot.qty > 0 and (nameKey(lot.name) == saleName or nameKey(lot.original) == saleName) then
                    if itemID and itemID ~= lot.id then ambiguous = true break end
                    itemID = lot.id
                end
            end
            local quantity, proceeds = record.qty, record.proceeds
            local matched, basis = 0, 0
            if itemID and not ambiguous and quantity > 0 then
                for _, lot in ipairs(lots) do
                    if quantity == 0 then break end
                    if lot.id == itemID and lot.qty > 0 then
                        local take = math.min(quantity, lot.qty)
                        local cost = portion(lot.cost, lot.qty, take)
                        local net = portion(proceeds, quantity, take)
                        lot.qty, lot.cost = lot.qty - take, lot.cost - cost
                        quantity, proceeds = quantity - take, proceeds - net
                        matched = matched + take
                        basis = basis + cost
                        if lot.inPeriod then
                            result.flipProfit = result.flipProfit + net - cost
                            result.flipQty = result.flipQty + take
                        end
                        if inPeriod then
                            result.realized = result.realized + net - cost
                            result.realizedCost = result.realizedCost + cost
                        end
                    end
                end
            end
            if inPeriod then
                local net = record.proceeds - proceeds
                result.received = result.received + net
                result.matchedQty = result.matchedQty + matched
                result.sales[#result.sales + 1] = {
                    name = record.name, at = record.at, qty = record.qty, matched = matched,
                    payout = record.proceeds, cost = basis, profit = matched > 0 and net - basis or nil,
                    reason = record.qty == 0 and "Missing quantity" or ambiguous and "Multiple matching items"
                        or quantity > 0 and "Missing purchase cost" or nil,
                }
            end
            if inPeriod and (quantity > 0 or matched == 0) then
                result.unmatched = result.unmatched + proceeds
                result.unmatchedSales = result.unmatchedSales + 1
            end
        end
    end

    for _, lot in ipairs(lots) do
        local row = rows[lot.id]
        if row and lot.inPeriod and lot.qty > 0 then
            row.openQty = row.openQty + lot.qty
            row.openCost = row.openCost + lot.cost
        end
    end
    for _, row in pairs(rows) do
        row.average = row.bought > 0 and math.floor(row.spent / row.bought + .5) or 0
        -- Use remaining FIFO cost, since sold lots may have been purchased at a different price.
        row.breakEven = row.openQty > 0 and math.ceil(row.openCost * 100 / (row.openQty * (100 - fee))) or nil
        row.market = getPrice(row.id)
        result.openCost = result.openCost + row.openCost
        if row.market and row.market > 0 then
            row.net = math.floor(row.market * row.openQty * (1 - fee / 100) + .5)
            row.estimated = row.net - row.openCost
            result.resale = result.resale + row.net
            result.pricedCost = result.pricedCost + row.openCost
            result.estimated = result.estimated + row.estimated
        elseif row.openQty > 0 then
            result.unknownQty = result.unknownQty + row.openQty
        end
        result.rows[#result.rows + 1] = row
    end
    table.sort(result.rows, function(a, b)
        if a.last == b.last then return a.name < b.name end
        return a.last > b.last
    end)
    local sales = result.sales
    for i = 1, math.floor(#sales / 2) do
        sales[i], sales[#sales-i+1] = sales[#sales-i+1], sales[i]
    end
    result.roi = result.pricedCost > 0 and result.estimated / result.pricedCost * 100 or nil
    return result
end

function ns.FilterRows(rows, query, stock, sortKey, descending)
    local filtered = {}
    query = (query or ""):lower()
    for _, row in ipairs(rows) do
        local matches = query == "" or row.name:lower():find(query, 1, true) or tostring(row.id):find(query, 1, true)
        local inStock = stock == "All purchases" or stock == "Unsold items" and row.openQty > 0
            or stock == "Sold items" and row.openQty < row.bought
        if matches and inStock then filtered[#filtered + 1] = row end
    end
    local function sortValue(row)
        if sortKey == "name" then return row.name:lower() end
        if sortKey == "estimated" and row.openQty == 0 then return nil end
        return row[sortKey]
    end
    table.sort(filtered, function(a, b)
        local av, bv = sortValue(a), sortValue(b)
        if av == bv then
            if a.name == b.name then return a.id < b.id end
            return a.name < b.name
        end
        if av == nil then return false end
        if bv == nil then return true end
        if descending then return av > bv end
        return av < bv
    end)
    return filtered
end

function ns.PurchaseHistory(db, id, cutoff, through, includes)
    local records = {}
    for index, record in ipairs(db.records) do
        if record.kind == "buy" and record.id == id and record.at >= cutoff
            and (not through or record.at <= through) and (not includes or includes(record.at, index)) then
            records[#records + 1] = { record = record, index = index }
        end
    end
    table.sort(records, function(a, b)
        if a.record.at == b.record.at then return a.index > b.index end
        return a.record.at > b.record.at
    end)
    return records
end
