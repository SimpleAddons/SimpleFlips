local addon, ns = ...
local AH = C_AuctionHouse
local db, panel
local events = CreateFrame("Frame")
local quote, commodityOrder, itemOrders, searchCache = nil, nil, {}, {}
local mailboxOpen, mailRetry = false, false
local period, page = 3, 1
local ROWS = 5
local refresh

local function readable(value)
    return not (issecretvalue and issecretvalue(value))
end

local function safe(fn, ...)
    if not fn then return end
    local ok, value = pcall(fn, ...)
    if ok and readable(value) then return value end
end

local function positive(value)
    return readable(value) and type(value) == "number" and value > 0 and value == math.floor(value)
end

local function timestamp()
    return safe(GetServerTime) or time()
end

local function itemName(id)
    local name = safe(C_Item and C_Item.GetItemNameByID, id) or safe(C_Item and C_Item.GetItemInfo or GetItemInfo, id)
    if type(name) == "string" and name ~= "" then return name end
end

local function marketPrice(id)
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    local price = safe(api and api.GetAuctionPriceByItemID, addon, id)
    if positive(price) then return price end
end

local function money(copper)
    if copper == nil then return "—" end
    local sign = copper < 0 and "-" or ""
    copper = math.floor(math.abs(copper) + .5)
    local gold, silver, change = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
    if gold > 0 then return string.format("%s%dg %02ds %02dc", sign, gold, silver, change) end
    if silver > 0 then return string.format("%s%ds %02dc", sign, silver, change) end
    return string.format("%s%dc", sign, change)
end

local function announce(message)
    print("|cffffc64aSimpleFlips|r " .. message)
end

local function recordConfirmed(id, quantity, cost)
    if not db or not positive(id) or not positive(quantity) or not positive(cost) then return end
    local name = itemName(id) or ("Item #" .. id)
    if ns.AddPurchase(db, id, name, quantity, cost, timestamp(), true) then
        announce("Bought " .. quantity .. " × " .. name .. " for " .. money(cost))
        refresh()
    end
end

-- Secure post-hooks observe only purchases initiated by the player or another
-- addon. They never submit an Auction House request or mutate its UI.
local function installHooks()
    if not AH or not hooksecurefunc then return end
    local function hook(method, callback)
        if AH[method] then pcall(hooksecurefunc, AH, method, callback) end
    end
    hook("StartCommoditiesPurchase", function(id, quantity)
        if positive(id) and positive(quantity) then quote = { id = id, qty = quantity, requested = GetTime() } end
    end)
    hook("CancelCommoditiesPurchase", function() quote = nil end)
    hook("ConfirmCommoditiesPurchase", function(id, quantity)
        if quote and quote.id == id and quote.qty == quantity and positive(quote.cost)
            and GetTime() - quote.requested < 30 then
            commodityOrder = { id = id, qty = quantity, cost = quote.cost, sent = GetTime() }
        else commodityOrder = nil end
        quote = nil
    end)
    hook("PlaceBid", function(auctionID, amount)
        if not positive(auctionID) or not positive(amount) then return end
        local cached = searchCache[auctionID]
        local info = safe(AH.GetAuctionInfoByID, auctionID)
        local key = type(info) == "table" and readable(info.itemKey) and info.itemKey
        local id = type(key) == "table" and readable(key.itemID) and key.itemID or (cached and cached.id)
        local buyout = type(info) == "table" and readable(info.buyoutAmount) and info.buyoutAmount or (cached and cached.buyout)
        local quantity = cached and cached.qty
        if not quantity and positive(id) then
            local fn = C_Item and C_Item.GetItemMaxStackSizeByID
            if safe(fn, id) == 1 then quantity = 1 end
        end
        if positive(id) and positive(quantity) and positive(buyout) and amount == buyout then
            itemOrders[auctionID] = { id = id, qty = quantity, cost = amount, sent = GetTime() }
        end
    end)
end

local function cacheItems(key)
    if not readable(key) or type(key) ~= "table" or not readable(key.itemID) or not positive(key.itemID) then return end
    local count = safe(AH and AH.GetNumItemSearchResults, key)
    if not positive(count) then return end
    for index = 1, count do
        local row = safe(AH.GetItemSearchResultInfo, key, index)
        if type(row) == "table" and positive(row.auctionID) and positive(row.quantity) and positive(row.buyoutAmount) then
            searchCache[row.auctionID] = { id = key.itemID, qty = row.quantity, buyout = row.buyoutAmount }
        end
    end
end

local function invoiceAt(index, now)
    local ok, _, _, sender, subject, attachedMoney, _, daysLeft = pcall(GetInboxHeaderInfo, index)
    if not ok or not readable(subject) or not readable(daysLeft) or not readable(attachedMoney)
        or type(subject) ~= "string" or type(daysLeft) ~= "number" or type(attachedMoney) ~= "number" then return end
    local success, kind, name, other, bid, buyout, deposit, fee, _, _, _, count = pcall(GetInboxInvoiceInfo, index)
    if not success or not readable(kind) or (kind ~= "buyer" and kind ~= "seller")
        or not readable(name) or type(name) ~= "string" or name == "" then return end
    if not readable(bid) or not readable(buyout) or not readable(deposit) or not readable(fee) or not readable(count) then return end
    bid, buyout, deposit, fee = tonumber(bid) or 0, tonumber(buyout) or 0, tonumber(deposit) or 0, tonumber(fee) or 0
    local expiry = math.floor(now + daysLeft * 86400 + .5)
    local arrived = math.min(now, expiry - 30 * 86400)
    local id, quantity, cost, proceeds
    if kind == "buyer" then
        local attachmentCount = 0
        for slot = 1, ATTACHMENTS_MAX_RECEIVE or 16 do
            local got, _, itemID, _, stack = pcall(GetInboxItem, index, slot)
            if got and positive(itemID) and positive(stack) then
                if id and id ~= itemID then return end
                id, attachmentCount = itemID, attachmentCount + stack
            end
        end
        if not id then return end -- invoice may already have been collected
        quantity = positive(count) and count or attachmentCount
        cost = positive(bid) and bid or buyout
        if not positive(quantity) or not positive(cost) then return end
    else
        if attachedMoney <= 0 then return end -- sale-pending mail is not revenue
        quantity = positive(count) and count or tonumber(subject:match("%((%d+)%)")) or 0
        proceeds = math.max(0, attachedMoney - deposit)
    end
    -- The partner and attachment count can change as the inbox loads or a
    -- stack is collected. Deduplicate using stable invoice values instead.
    local signature = table.concat({ kind, name, bid, buyout, deposit, fee, attachedMoney }, "\031")
    return { kind = kind, id = id, name = name, qty = quantity, cost = cost, proceeds = proceeds,
        at = arrived, expiry = expiry, signature = signature }
end

local function scanMailbox()
    if not db or not mailboxOpen or not GetInboxNumItems or not GetInboxInvoiceInfo then return end
    local count = safe(GetInboxNumItems)
    if not positive(count) then return end
    local now = timestamp()
    for index = #db.invoices, 1, -1 do
        if db.invoices[index].expiry < now - 86400 then table.remove(db.invoices, index) end
    end
    local claimed, invoices = {}, {}
    for index = 1, count do
        local invoice = invoiceAt(index, now)
        if invoice then invoices[#invoices + 1] = invoice end
    end
    table.sort(invoices, function(a, b)
        if a.at == b.at then return a.kind == "buyer" and b.kind ~= "buyer" end
        return a.at < b.at
    end)
    local changed = false
    for _, invoice in ipairs(invoices) do
        if not ns.MatchInvoice(db, invoice.signature, invoice.expiry, claimed) then
            local recorded
            if invoice.kind == "buyer" then
                recorded = ns.AddBuyerInvoice(db, invoice.id, invoice.name, invoice.qty, invoice.cost, invoice.at)
            else
                recorded = ns.AddSale(db, invoice.name, invoice.qty, invoice.proceeds, invoice.at)
            end
            if recorded then
                ns.RememberInvoice(db, invoice.signature, invoice.expiry, claimed)
                changed = true
            end
        end
    end
    if changed then refresh() end
end

local function checkMailbox()
    scanMailbox()
    if not mailRetry and C_Timer then
        mailRetry = true
        C_Timer.After(.55, function()
            mailRetry = false
            if mailboxOpen then scanMailbox() end
        end)
    end
end

local function cutoff()
    if period == 1 then return db.session[1] and db.session[1].start or math.huge end
    if period == 2 then
        local today = date("*t", timestamp())
        today.hour, today.min, today.sec = 0, 0, 0
        return time(today)
    end
    return 0
end

local function activeSession()
    local range = db.session[#db.session]
    return range and not range.finish and range or nil
end

local function sessionIncludes(at, index)
    for _, range in ipairs(db.session) do
        local afterStart = at > range.start or (at == range.start and index >= (range.firstRecord or 1))
        local beforeStop = not range.finish or at < range.finish
            or (at == range.finish and index <= (range.lastRecord or math.huge))
        if afterStart and beforeStop then return true end
    end
    return false
end

local function sessionElapsed()
    local seconds = 0
    for _, range in ipairs(db.session) do
        seconds = seconds + math.max(0, (range.finish or timestamp()) - range.start)
    end
    return seconds
end

local function stopSession()
    local range = activeSession()
    if range then range.finish, range.lastRecord = timestamp(), #db.records end
end

local function updateTimer()
    if not panel then return end
    local seconds = sessionElapsed()
    panel.timer:SetText(string.format("%s  %02d:%02d:%02d", activeSession() and "Running" or "Stopped",
        math.floor(seconds / 3600), math.floor(seconds / 60) % 60, seconds % 60))
    panel.sessionButton:SetText(activeSession() and "Stop" or "Start")
end

local function font(parent, size, color)
    local label = parent:CreateFontString(nil, "OVERLAY")
    label:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", size, "OUTLINE")
    label:SetTextColor(unpack(color or { .91, .94, .97 }))
    label:SetJustifyH("LEFT")
    return label
end

local function rect(parent, layer, r, g, b, a)
    local texture = parent:CreateTexture(nil, layer)
    texture:SetColorTexture(r, g, b, a)
    return texture
end

local function button(parent, title, width, height, x, y, callback)
    local control = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    control:SetSize(width, height)
    control:SetPoint("TOPLEFT", x, y)
    control:SetText(title)
    control:SetScript("OnClick", callback)
    return control
end

local function headerControl(tooltip, handler)
    local control = CreateFrame("Button", nil, panel, "BackdropTemplate")
    control:SetSize(23, 23)
    control:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
    control:SetBackdropColor(.12, .065, .035, .96)
    control:SetBackdropBorderColor(.58, .44, .24, .95)
    control:SetScript("OnClick", handler)
    control:SetScript("OnEnter", function(self)
        self:SetBackdropColor(.27, .15, .055, 1)
        self:SetBackdropBorderColor(.96, .72, .31, 1)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(type(tooltip) == "function" and tooltip() or tooltip)
        GameTooltip:Show()
    end)
    control:SetScript("OnLeave", function(self)
        self:SetBackdropColor(.12, .065, .035, .96)
        self:SetBackdropBorderColor(.58, .44, .24, .95)
        GameTooltip:Hide()
    end)
    return control
end

local function profitColor(label, value)
    if value == nil then label:SetTextColor(.65, .71, .78)
    elseif value >= 0 then label:SetTextColor(.43, .94, .52)
    else label:SetTextColor(1, .39, .35) end
end

refresh = function()
    if not panel or not db then return end
    local prices, names = {}, {}
    local function price(id)
        if prices[id] == nil then prices[id] = marketPrice(id) or false end
        return prices[id] or nil
    end
    local function name(id)
        if names[id] == nil then names[id] = itemName(id) or false end
        return names[id] or nil
    end
    local lastRange = db.session[#db.session]
    local through = period == 1 and lastRange and lastRange.finish or nil
    local summary = ns.Summarize(db, cutoff(), db.fee, price, name, through, period == 1 and sessionIncludes or nil)
    local hasEstimate = summary.pricedCost > 0
    panel.spent:SetText(money(summary.spent))
    panel.bought:SetText(tostring(summary.bought))
    panel.held:SetText(money(summary.openCost))
    panel.resale:SetText(money(hasEstimate and summary.resale or nil))
    panel.estimated:SetText(money(hasEstimate and summary.estimated or nil))
    panel.realized:SetText(money(summary.realizedCost > 0 and summary.realized or nil))
    panel.roi:SetText(summary.roi and string.format("%.1f%%", summary.roi) or "—")
    profitColor(panel.estimated, hasEstimate and summary.estimated or nil)
    profitColor(panel.realized, summary.realizedCost > 0 and summary.realized or nil)
    profitColor(panel.roi, summary.roi)
    if period == 1 then
        updateTimer()
        local seconds = sessionElapsed()
        local estimatedRate = seconds > 0 and hasEstimate and summary.estimated * 3600 / seconds or nil
        local realizedRate = seconds > 0 and summary.realizedCost > 0 and summary.realized * 3600 / seconds or nil
        panel.rates:SetText("Est/hr " .. money(estimatedRate) .. "    Real/hr " .. money(realizedRate))
    end
    panel.fee:SetText("AH cut: " .. db.fee .. "%")
    for index, tab in ipairs(panel.tabs) do tab:SetEnabled(index ~= period) end
    local pages = math.max(1, math.ceil(#summary.rows / ROWS))
    page = math.max(1, math.min(page, pages))
    panel.page:SetText(page .. " / " .. pages)
    panel.previous:SetEnabled(page > 1)
    panel.next:SetEnabled(page < pages)
    for index, row in ipairs(panel.rows) do
        local data = summary.rows[(page - 1) * ROWS + index]
        row.itemID = data and data.id or nil
        if data then
            row.name:SetText(data.name)
            row.bought:SetText(data.bought)
            row.open:SetText(data.openQty)
            row.average:SetText(money(data.average))
            row.market:SetText(money(data.market))
            row.profit:SetText(data.openQty > 0 and money(data.estimated) or "—")
            profitColor(row.profit, data.openQty > 0 and data.estimated or nil)
            row:Show()
        else row:Hide() end
    end
    panel.empty:SetShown(#summary.rows == 0)
    local notes = {}
    if summary.unknownQty > 0 then notes[#notes + 1] = summary.unknownQty .. " units without market prices" end
    if summary.unmatchedSales > 0 then notes[#notes + 1] = summary.unmatchedSales .. " sales lacking full cost data" end
    if #notes == 0 then
        panel.note:SetText(Auctionator and "Auctionator price estimates • Open stock after AH cut" or "Install Auctionator for market price estimates")
    else panel.note:SetText(table.concat(notes, "  |  ")) end
end

local function applyLayout()
    local compact = db.compact == true
    local session = period == 1
    local offset = session and 0 or 40
    panel:SetSize(compact and 375 or 660, (compact and 268 or 437) - offset)
    panel.sessionControls:SetShown(session)
    panel.compactButton.vertical:SetShown(compact)
    local columns = compact and 2 or 4
    local width = compact and 169 or 154
    local index = 0
    for _, card in ipairs(panel.cards) do
        local show = not compact or card.key ~= "resale"
        card.frame:SetShown(show)
        if show then
            card.frame:ClearAllPoints()
            card.frame:SetSize(width, 43)
            card.frame:SetPoint("TOPLEFT", 15 + (index % columns) * (width + 5), -113 + offset - math.floor(index / columns) * 48)
            index = index + 1
        end
    end
    panel.ledger:ClearAllPoints()
    panel.ledger:SetPoint("TOPLEFT", panel, "TOPLEFT", 0, -210 + offset)
    panel.ledger:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", 0, 0)
    panel.ledger:SetShown(not compact)
end

local function buildPanel()
    panel = CreateFrame("Frame", "SimpleFlipsPanel", UIParent, "BackdropTemplate")
    panel:SetSize(660, 437)
    panel:SetPoint("CENTER", UIParent, "CENTER", db.x or 380, db.y or 0)
    panel:SetFrameStrata("DIALOG")
    panel:SetClampedToScreen(true)
    panel:SetMovable(true)
    panel:EnableMouse(true)
    panel:RegisterForDrag("LeftButton")
    panel:SetScript("OnDragStart", panel.StartMoving)
    panel:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local x, y = self:GetCenter()
        local cx, cy = UIParent:GetCenter()
        if x and y and cx and cy then db.x, db.y = x - cx, y - cy end
    end)
    panel:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 15 })
    panel:SetBackdropColor(.027, .042, .055, .98)
    panel:SetBackdropBorderColor(.65, .48, .22, 1)
    local title = font(panel, 21, { 1, .76, .30 })
    title:SetPoint("TOPLEFT", 15, -11)
    title:SetText("SimpleFlips")
    local close = headerControl("Close", function() panel:Hide() end)
    close:SetPoint("TOPRIGHT", -7, -8)
    local closeIcon = font(close, 17, { 1, .77, .32 })
    closeIcon:SetPoint("CENTER", 0, 0)
    closeIcon:SetText("X")
    panel.compactButton = headerControl(function() return db.compact and "Expand" or "Minimize" end, function()
        db.compact = not db.compact
        applyLayout()
        refresh()
    end)
    panel.compactButton:SetPoint("RIGHT", close, "LEFT", -4, 0)
    local horizontal = rect(panel.compactButton, "OVERLAY", 1, .77, .32, 1)
    horizontal:SetSize(11, 2)
    horizontal:SetPoint("CENTER")
    panel.compactButton.vertical = rect(panel.compactButton, "OVERLAY", 1, .77, .32, 1)
    panel.compactButton.vertical:SetSize(2, 11)
    panel.compactButton.vertical:SetPoint("CENTER")
    panel.fee = button(panel, "AH cut: 5%", 100, 23, 504, -13, function()
        db.fee = db.fee == 5 and 15 or 5
        refresh()
    end)
    panel.fee:ClearAllPoints()
    panel.fee:SetPoint("RIGHT", panel.compactButton, "LEFT", -8, 0)
    panel.fee:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Estimated resale fee")
        GameTooltip:AddLine("Click to switch between faction (5%) and neutral (15%).", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    panel.fee:SetScript("OnLeave", function() GameTooltip:Hide() end)
    panel.tabs = {}
    for index, label in ipairs({ "Session", "Today", "Lifetime" }) do
        panel.tabs[index] = button(panel, label, 90, 25, 15 + (index - 1) * 96, -45, function()
            period, page = index, 1
            db.period = index
            applyLayout()
            refresh()
        end)
    end
    panel.sessionControls = CreateFrame("Frame", nil, panel)
    panel.sessionControls:SetAllPoints(panel)
    panel.timer = font(panel.sessionControls, 12, { .87, .91, .96 })
    panel.timer:SetPoint("TOPLEFT", 16, -79)
    panel.sessionButton = button(panel.sessionControls, "Start", 62, 23, 0, 0, function()
        if activeSession() then stopSession()
        else db.session[#db.session + 1] = { start = timestamp(), firstRecord = #db.records + 1 } end
        period, page, db.period = 1, 1, 1
        refresh()
    end)
    panel.sessionButton:ClearAllPoints()
    panel.sessionButton:SetPoint("TOPRIGHT", -86, -73)
    local reset = button(panel.sessionControls, "Reset", 62, 23, 0, 0, function()
        local running = activeSession()
        db.session = running and { { start = timestamp(), firstRecord = #db.records + 1 } } or {}
        period, page, db.period = 1, 1, 1
        refresh()
    end)
    reset:ClearAllPoints()
    reset:SetPoint("TOPRIGHT", -17, -73)
    panel.rates = font(panel.sessionControls, 11, { .69, .80, .88 })
    panel.rates:SetPoint("TOPLEFT", 16, -98)
    panel.rates:SetWidth(343)
    panel.rates:SetWordWrap(false)

    local metrics = { { "spent", "Total spent" }, { "bought", "Items bought" },
        { "estimated", "Est. open profit" }, { "realized", "Realized profit" },
        { "roi", "Est. return" }, { "held", "Open cost" }, { "resale", "Est. net resale" } }
    panel.cards = {}
    for _, metric in ipairs(metrics) do
        local card = CreateFrame("Frame", nil, panel)
        panel.cards[#panel.cards + 1] = { key = metric[1], frame = card }
        local background = rect(card, "BACKGROUND", .075, .095, .13, .95)
        background:SetAllPoints()
        local key = font(card, 10, { .68, .74, .81 })
        key:SetPoint("TOPLEFT", 10, -6)
        key:SetText(metric[2])
        local value = font(card, 16, { 1, .80, .38 })
        value:SetPoint("TOPLEFT", 10, -20)
        panel[metric[1]] = value
        if metric[1] == "realized" then
            card:EnableMouse(true)
            card:SetScript("OnEnter", function(self)
                GameTooltip:SetOwner(self, "ANCHOR_TOP")
                GameTooltip:SetText("Realized profit")
                GameTooltip:AddLine("Successful auction sale mail, less returned deposits and recorded purchase costs. Sales without a matching purchase cost are excluded.", 1, 1, 1, true)
                GameTooltip:Show()
            end)
            card:SetScript("OnLeave", function() GameTooltip:Hide() end)
        end
    end
    panel.ledger = CreateFrame("Frame", nil, panel)
    local ledger = panel.ledger
    local line = rect(ledger, "ARTWORK", .67, .48, .23, .65)
    line:SetPoint("TOPLEFT", 15, 0)
    line:SetSize(630, 1)
    local columns = { { "name", "Purchased item", 22, 183 }, { "bought", "Bought", 211, 56 },
        { "open", "Open", 272, 54 }, { "average", "Avg. paid", 329, 91 },
        { "market", "Market", 423, 95 }, { "profit", "Est. profit", 522, 116 } }
    for _, column in ipairs(columns) do
        local label = font(ledger, 11, { .75, .79, .85 })
        label:SetPoint("TOPLEFT", column[3], -10)
        label:SetWidth(column[4])
        label:SetText(column[2])
    end
    panel.rows = {}
    for index = 1, ROWS do
        local y = -30 - (index - 1) * 25
        local row = CreateFrame("Frame", nil, ledger)
        row:SetSize(630, 24)
        row:SetPoint("TOPLEFT", 15, y)
        local background = rect(row, "BACKGROUND", .07, .09, .12, index % 2 == 1 and .8 or .38)
        background:SetAllPoints()
        for _, column in ipairs(columns) do
            local label = font(row, 11)
            label:SetPoint("LEFT", row, "LEFT", column[3] - 15, 0)
            label:SetWidth(column[4])
            label:SetWordWrap(false)
            label:SetMaxLines(1)
            row[column[1]] = label
        end
        row:EnableMouse(true)
        row:SetScript("OnEnter", function(self)
            if not self.itemID then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            if GameTooltip.SetItemByID then GameTooltip:SetItemByID(self.itemID) end
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        panel.rows[index] = row
    end
    panel.empty = font(ledger, 13, { .65, .72, .79 })
    panel.empty:SetPoint("TOP", 0, -76)
    panel.empty:SetText("No purchases in this period. Visit the Auction House or mailbox.")
    panel.note = font(ledger, 10, { .65, .72, .79 })
    panel.note:SetPoint("TOPLEFT", 17, -164)
    panel.note:SetWidth(630)
    panel.note:SetWordWrap(false)
    panel.previous = button(ledger, "<", 38, 24, 15, -185, function() page = page - 1 refresh() end)
    panel.next = button(ledger, ">", 38, 24, 123, -185, function() page = page + 1 refresh() end)
    panel.page = font(ledger, 11)
    panel.page:SetPoint("TOPLEFT", 67, -192)
    button(ledger, "Refresh prices", 124, 24, 521, -185, refresh)
    applyLayout()
    panel:Hide()
    panel:SetScript("OnShow", refresh)
    table.insert(UISpecialFrames, "SimpleFlipsPanel")
end

local elapsed, timerElapsed = 0, 0
events:SetScript("OnUpdate", function(_, delta)
    elapsed = elapsed + delta
    timerElapsed = timerElapsed + delta
    if timerElapsed >= 1 then
        timerElapsed = 0
        if period == 1 and panel and panel:IsShown() then updateTimer() end
    end
    if elapsed >= 5 then
        elapsed = 0
        if panel and panel:IsShown() then refresh() end
    end
end)

events:SetScript("OnEvent", function(self, event, a, b)
    if event == "ADDON_LOADED" then
        if a ~= addon then return end
        SimpleFlipsDB = SimpleFlipsDB or {}
        db = SimpleFlipsDB
        db.records = db.records or {}
        db.invoices = db.invoices or {}
        db.session = db.session or {}
        db.fee = db.fee == 15 and 15 or 5
        period = db.period == 3 and 3 or db.period == 2 and 2 or 1
        buildPanel()
        installHooks()
        self:UnregisterEvent("ADDON_LOADED")
        announce("Type /simpleflips to open your ledger. Visit your mailbox to reconcile invoices.")
    elseif not db then return
    elseif event == "PLAYER_LOGOUT" then stopSession()
    elseif event == "AUCTION_HOUSE_SHOW" then
        searchCache = {}
        panel:Show()
        refresh()
    elseif event == "AUCTION_HOUSE_CLOSED" then
        quote, searchCache = nil, {}
    elseif event == "ITEM_SEARCH_RESULTS_UPDATED" or event == "ITEM_SEARCH_RESULTS_ADDED" then
        cacheItems(a)
    elseif event == "COMMODITY_PRICE_UPDATED" then
        if quote and positive(a) and positive(b) then quote.cost = b end
    elseif event == "COMMODITY_PRICE_UNAVAILABLE" then quote = nil
    elseif event == "COMMODITY_PURCHASE_FAILED" then quote, commodityOrder = nil, nil
    elseif event == "COMMODITY_PURCHASE_SUCCEEDED" or event == "COMMODITY_PURCHASED" then
        local order = commodityOrder
        if order and GetTime() - order.sent < 30 and (event == "COMMODITY_PURCHASE_SUCCEEDED"
            or (readable(a) and readable(b) and a == order.id and b == order.qty)) then
            commodityOrder = nil
            recordConfirmed(order.id, order.qty, order.cost)
        end
    elseif event == "AUCTION_HOUSE_PURCHASE_COMPLETED" then
        if readable(a) and positive(a) then
            local order = itemOrders[a]
            itemOrders[a] = nil
            if order and GetTime() - order.sent < 30 then recordConfirmed(order.id, order.qty, order.cost) end
        end
    elseif event == "MAIL_SHOW" then
        mailboxOpen = true
        checkMailbox()
    elseif event == "MAIL_INBOX_UPDATE" then checkMailbox()
    elseif event == "MAIL_CLOSED" then mailboxOpen = false
    elseif event == "ITEM_DATA_LOAD_RESULT" then if panel:IsShown() then refresh() end end
end)

events:RegisterEvent("ADDON_LOADED")
for _, event in ipairs({ "PLAYER_LOGOUT", "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED", "ITEM_SEARCH_RESULTS_UPDATED", "ITEM_SEARCH_RESULTS_ADDED",
    "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE", "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASED",
    "COMMODITY_PURCHASE_FAILED", "AUCTION_HOUSE_PURCHASE_COMPLETED", "MAIL_SHOW", "MAIL_INBOX_UPDATE", "MAIL_CLOSED", "ITEM_DATA_LOAD_RESULT" }) do
    pcall(events.RegisterEvent, events, event)
end

SLASH_SIMPLEFLIPS1 = "/simpleflips"
SLASH_SIMPLEFLIPS2 = "/sflips"
SlashCmdList.SIMPLEFLIPS = function()
    if not panel then return end
    if panel:IsShown() then panel:Hide() else panel:Show() refresh() end
end
