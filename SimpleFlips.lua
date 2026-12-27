local addon, ns = ...
local AH = C_AuctionHouse
local db, panel
local events = CreateFrame("Frame")
local quote, commodityOrder, itemOrders, searchCache = nil, nil, {}, {}
local mailboxOpen, mailRetry = false, 0
local period, page = 2, 1
local selectedRun
local ROWS = 5
local query, stockIndex, sortKey, descending = "", 1, "last", true
local stockFilters = { "All purchases", "Unsold items", "Sold items" }
local periodNames = { "Session", "Today", "Lifetime" }
local HISTORY_ROWS = 6
local refresh
local media = "Interface\\AddOns\\SimpleFlips\\Media\\"
local paper, leather, green = media .. "Parchment", media .. "LeatherButton", media .. "GreenButton"
local serif = media .. "PT_Serif-Web-Bold.ttf"
local ink, muted, cream = { .08, .05, .025 }, { .34, .22, .12 }, { 1, .94, .78 }
local locale = GetLocale and GetLocale()
if locale == "koKR" or locale == "zhCN" or locale == "zhTW" or locale == "jaJP" then
    serif = STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF"
end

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

local market = ns.Market
local scanMessage, scanning
local function scanPurchases(automatic)
    if automatic and scanning then return end
    -- Scan the whole purchase ledger once per item, including mailed, listed
    -- and sold stock. The display filters only affect the visible rows.
    local ids, seen = {}, {}
    for _, record in ipairs(db.records) do
        if record.kind == "buy" and positive(record.id) and not seen[record.id] then
            ids[#ids+1] = record.id
            seen[record.id] = true
        end
    end
    if automatic and #ids == 0 then
        scanMessage = nil
        return refresh()
    end
    market.scan(ids, function(busy, message)
        scanning, scanMessage = busy, message
        panel.priceButton:SetText(busy and "Stop scan" or "Refresh prices")
        refresh()
    end)
end

local function money(copper)
    if copper == nil then return "-" end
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
        announce("Bought " .. quantity .. " x " .. name .. " for " .. money(cost))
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
    -- Seller mail has no reliable sale timestamp. Recognize payouts when
    -- first seen, even if mail delivery crossed a session or midnight.
    local arrived = kind == "seller" and now or math.min(now, expiry - 30 * 86400)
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
        local stack = tonumber(subject:match("%((%d+)%)%s*$") or subject:match("[xX](%d+)%s*$"))
        quantity = positive(count) and count or stack or 1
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
    if not C_Timer or mailRetry ~= 0 then return end
    local function retry()
        if mailboxOpen then scanMailbox() end
        mailRetry = mailRetry - 1
    end
    mailRetry = 3
    C_Timer.After(.25, retry)
    C_Timer.After(1, retry)
    C_Timer.After(3, retry)
end

local function currentRun()
    return selectedRun or db.session[#db.session]
end

local function cutoff()
    if period == 1 then return currentRun() and currentRun().start or math.huge end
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

local function sessionElapsed(range)
    range = range or currentRun()
    return range and math.max(0, (range.finish or timestamp()) - range.start) or 0
end

local function duration(seconds)
    return string.format("%02d:%02d:%02d", math.floor(seconds / 3600), math.floor(seconds / 60) % 60, seconds % 60)
end

local function runName(range)
    return range.name or date("%b %d, %H:%M", range.start)
end

local function stopSession()
    local range = activeSession()
    if range then range.finish, range.lastRecord = timestamp(), #db.records end
end

local function updateTimer()
    if not panel then return end
    local running, range = activeSession(), currentRun()
    panel.running:SetShown(running ~= nil and period ~= 1 and not db.compact)
    if db.compact then
        panel.tabs[1]:SetText(running and period ~= 1 and duration(sessionElapsed(running)) or "Session")
    end
    if running then panel.running:SetText("Session running  " .. duration(sessionElapsed(running))) end
    if period ~= 1 then return end
    panel.timer:SetText(range and ((range.finish and runName(range) or "Running") .. "  " .. duration(sessionElapsed())) or "Start a new session")
    panel.sessionButton.primary = not running
    panel.sessionButton:SetText(running and (selectedRun and "Live" or "Stop") or "Start")
end

local function font(parent, size, color)
    local label = parent:CreateFontString(nil, "OVERLAY")
    if label:SetFont(serif, size, "") == false then label:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", size, "") end
    label:SetTextColor(unpack(color or ink))
    label:SetJustifyH("LEFT")
    return label
end

local function rect(parent, layer, r, g, b, a)
    local texture = parent:CreateTexture(nil, layer)
    texture:SetColorTexture(r, g, b, a)
    return texture
end

local function paintButton(control)
    local enabled = control:IsEnabled()
    local shade = enabled and (control.pressed and .76 or control.hovered and 1 or .96) or control.selected and 1 or .58
    local artwork = (control.selected or control.primary and enabled) and green or leather
    for _, texture in ipairs(control.skin) do
        texture:SetTexture(artwork)
        texture:SetVertexColor(shade, shade, shade, 1)
    end
    control.caption:SetTextColor(unpack((enabled or control.selected) and cream or { .78, .69, .51 }))
end

local function button(parent, title, width, height, x, y, callback)
    local control = CreateFrame("Button", nil, parent)
    control:SetSize(width, height)
    control:SetPoint("TOPLEFT", x, y)
    local cap = math.min(height * .32, width / 2)
    local left = control:CreateTexture(nil, "BACKGROUND")
    left:SetPoint("TOPLEFT"); left:SetPoint("BOTTOMLEFT"); left:SetWidth(cap); left:SetTexCoord(0, .045, 0, 1)
    local right = control:CreateTexture(nil, "BACKGROUND")
    right:SetPoint("TOPRIGHT"); right:SetPoint("BOTTOMRIGHT"); right:SetWidth(cap); right:SetTexCoord(.955, 1, 0, 1)
    local middle = control:CreateTexture(nil, "BACKGROUND")
    middle:SetPoint("TOPLEFT", left, "TOPRIGHT"); middle:SetPoint("BOTTOMRIGHT", right, "BOTTOMLEFT")
    middle:SetTexCoord(.045, .955, 0, 1)
    control.skin = { left, middle, right }
    control.caption = font(control, 12, cream)
    control.caption:SetDrawLayer("OVERLAY", 7)
    control.caption:SetPoint("CENTER"); control.caption:SetSize(width - 6, height - 4)
    control.caption:SetJustifyH("CENTER"); control.caption:SetJustifyV("MIDDLE"); control.caption:SetWordWrap(false)
    function control:SetText(value)
        self.caption:SetText(value); self.caption:Show(); paintButton(self)
    end
    control:SetText(title)
    control:SetScript("OnEnter", function(self) self.hovered = true; paintButton(self) end)
    control:SetScript("OnLeave", function(self) self.hovered = false; self.pressed = false; paintButton(self) end)
    control:SetScript("OnMouseDown", function(self) self.pressed = true; paintButton(self) end)
    control:SetScript("OnMouseUp", function(self) self.pressed = false; paintButton(self) end)
    control:SetScript("OnEnable", paintButton); control:SetScript("OnDisable", paintButton)
    control:SetScript("OnClick", callback)
    return control
end

local function headerControl(tooltip, handler)
    local control = button(panel, "", 25, 25, 0, 0, handler)
    control:ClearAllPoints()
    control:SetScript("OnEnter", function(self)
        self.hovered = true; paintButton(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(type(tooltip) == "function" and tooltip() or tooltip)
        GameTooltip:Show()
    end)
    control:SetScript("OnLeave", function(self)
        self.hovered = false; self.pressed = false; paintButton(self)
        GameTooltip:Hide()
    end)
    return control
end

local function parchment(frame, shade)
    frame:SetBackdrop({ bgFile = paper, edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
    frame:SetBackdropColor(shade, shade * .97, shade * .91, 1)
    frame:SetBackdropBorderColor(.60, .37, .14, 1)
    local top = rect(frame, "BORDER", 1, .94, .76, .65)
    top:SetPoint("TOPLEFT", 2, -2); top:SetPoint("TOPRIGHT", -2, -2); top:SetHeight(1)
    local bottom = rect(frame, "BORDER", .36, .20, .07, .24)
    bottom:SetPoint("BOTTOMLEFT", 2, 2); bottom:SetPoint("BOTTOMRIGHT", -2, 2); bottom:SetHeight(1)
end

local function profitColor(label, value)
    if value == nil then label:SetTextColor(unpack(muted))
    elseif value >= 0 then label:SetTextColor(.13, .34, .12)
    else label:SetTextColor(.58, .10, .055) end
end

local function refreshHistory(summary, from, through, includes)
    local history = panel.history
    if not history:IsShown() then return end
    local sales = history.showSales
    history.icon:SetShown(not sales)
    history.headers.when:SetText(sales and "Sold item" or "Purchased")
    history.headers.each:SetText(sales and "Net payout" or "Price each")
    history.headers.total:SetText(sales and "Flip profit" or "Total paid")
    local entries
    if sales then
        entries = summary.sales
        history.name:SetText("Auction payouts")
        history.summary:SetText(periodNames[period] .. "  |  " .. summary.matchedQty .. " units matched  |  " .. summary.unmatchedSales .. " incomplete sales")
        history.cost:SetText(#entries == 0 and "Open your mailbox before collecting auction payouts." or
            ("Matched net " .. money(summary.received) .. "  -  Cost " .. money(summary.realizedCost) .. "  =  " .. money(summary.realized)))
    else
        local selected
        for _, row in ipairs(summary.rows) do
            if row.id == history.itemID then selected = row break end
        end
        if not selected then history:Hide(); return end
        entries = ns.PurchaseHistory(db, selected.id, from, through, includes)
        history.icon:SetTexture(C_Item and safe(C_Item.GetItemIconByID, selected.id) or "Interface\\Icons\\INV_Misc_QuestionMark")
        history.name:SetText(selected.name)
        history.summary:SetText(periodNames[period] .. "  |  Bought " .. selected.bought .. "  |  Unsold " .. selected.openQty)
        history.cost:SetText("Avg. paid " .. money(selected.average) .. "  |  Break-even " .. money(selected.breakEven) .. " each")
    end
    local pages = math.max(1, math.ceil(#entries / HISTORY_ROWS))
    history.page = math.max(1, math.min(history.page, pages))
    for i, row in ipairs(history.rows) do
        local entry = entries[(history.page - 1) * HISTORY_ROWS + i]
        row.sale = sales and entry or nil
        row:SetShown(entry ~= nil)
        if row.sale then
            row.when:SetText(entry.name)
            row.qty:SetText(entry.qty > 0 and entry.qty or "?")
            row.each:SetText(money(entry.payout))
            row.total:SetText(entry.matched == 0 and "Unmatched" or money(entry.profit) .. (entry.reason and "*" or ""))
        elseif entry then
            local record = entry.record
            row.when:SetText(date("%b %d, %H:%M", record.at))
            row.qty:SetText(record.qty)
            row.each:SetText(money(record.cost / record.qty))
            row.total:SetText(money(record.cost))
        end
    end
    history.pageText:SetText(history.page .. " / " .. pages)
    history.previous:SetEnabled(history.page > 1)
    history.next:SetEnabled(history.page < pages)
end

refresh = function()
    if not panel or not db then return end
    local prices, names, foundPrices = {}, {}, false
    local function price(id)
        if prices[id] == nil then prices[id] = market.price(id) or false end
        if prices[id] then foundPrices = true end
        return prices[id] or nil
    end
    local function name(id)
        if names[id] == nil then names[id] = itemName(id) or false end
        return names[id] or nil
    end
    local range = period == 1 and currentRun()
    local through = range and range.finish or nil
    local from = cutoff()
    local includes = period == 1 and function(at, index) return ns.InRun(range, at, index) end or nil
    local summary = ns.Summarize(db, from, db.fee, price, name, through, includes)
    updateTimer()
    local hasEstimate = summary.pricedCost > 0
    panel.spent:SetText(money(summary.spent))
    panel.bought:SetText(tostring(summary.bought))
    panel.held:SetText(money(summary.openCost))
    panel.resale:SetText(money(hasEstimate and summary.resale or nil))
    panel.estimated:SetText(money(hasEstimate and summary.estimated or nil))
    panel.realized:SetText(money(summary.realizedCost > 0 and summary.realized or nil))
    panel.roi:SetText(summary.roi and string.format("%.1f%%", summary.roi) or "-")
    profitColor(panel.estimated, hasEstimate and summary.estimated or nil)
    profitColor(panel.realized, summary.realizedCost > 0 and summary.realized or nil)
    profitColor(panel.roi, summary.roi)
    if period == 1 then
        local seconds = sessionElapsed()
        local perHour = seconds > 0 and summary.realizedCost > 0 and summary.realized * 3600 / seconds or nil
        panel.rates:SetText("During run: " .. money(summary.realizedCost > 0 and summary.realized or nil)
            .. "    From purchases: " .. money(summary.flipQty > 0 and summary.flipProfit or nil)
            .. (db.compact and "" or "    Realized/hr: " .. money(perHour)))
    end
    panel.fee:SetText("AH cut: " .. db.fee .. "%")
    for index, tab in ipairs(panel.tabs) do
        tab.selected = index == period
        tab:SetEnabled(index ~= period)
        paintButton(tab)
    end
    local filtered = ns.FilterRows(summary.rows, query, stockFilters[stockIndex], sortKey, descending)
    panel.stock:SetText(stockFilters[stockIndex])
    panel.matchCount:SetText(#filtered .. (#filtered == 1 and " item" or " items"))
    panel.recent.selected = sortKey == "last"; paintButton(panel.recent)
    for _, heading in ipairs(panel.headings) do
        local selected = sortKey == heading.key
        heading.caption:SetText(heading.title .. (selected and (descending and " v" or " ^") or ""))
        heading.caption:SetTextColor(unpack(selected and { .13, .34, .12 } or ink))
    end
    panel.checked:SetText(scanMessage or (foundPrices and "Hover an item for scan details" or "Open the AH to price your purchases"))
    local pages = math.max(1, math.ceil(#filtered / ROWS))
    page = math.max(1, math.min(page, pages))
    panel.page:SetText(page .. " / " .. pages)
    panel.previous:SetEnabled(page > 1)
    panel.next:SetEnabled(page < pages)
    for index, row in ipairs(panel.rows) do
        local data = filtered[(page - 1) * ROWS + index]
        row.itemID = data and data.id or nil
        if data then
            local texture = C_Item and safe(C_Item.GetItemIconByID, data.id)
            row.icon:SetTexture(texture or "Interface\\Icons\\INV_Misc_QuestionMark")
            row.name:SetText(data.name)
            row.bought:SetText(data.bought)
            row.open:SetText(data.openQty)
            row.average:SetText(money(data.average))
            row.market:SetText(money(data.market))
            row.breakEven:SetText(money(data.breakEven))
            row.profit:SetText(data.openQty > 0 and money(data.estimated) or "-")
            profitColor(row.profit, data.openQty > 0 and data.estimated or nil)
            row:Show()
        else row:Hide() end
    end
    panel.empty:SetText(#summary.rows == 0 and "No purchases in this period." or "No items match your search or filter.")
    panel.empty:SetShown(#filtered == 0)
    local notes = {}
    if period == 1 then notes[#notes + 1] = "Payouts by collection period | Purchases include later sales"
    elseif #summary.sales == 0 then notes[#notes + 1] = "Open mailbox before collecting payouts"
    else notes[#notes + 1] = "Click Realized profit for sales" end
    if summary.unknownQty > 0 then notes[#notes + 1] = summary.unknownQty .. " units without market prices" end
    if summary.unmatchedSales > 0 then notes[#notes + 1] = summary.unmatchedSales .. " sales lacking full cost data" end
    panel.note:SetText(table.concat(notes, "  |  "))
    refreshHistory(summary, from, through, includes)
end

local function applyLayout()
    local compact = db.compact == true
    local session = period == 1
    local offset = session and 0 or 40
    panel:SetSize(compact and 375 or 660, (compact and 293 or 509) - offset)
    panel.sessionControls:SetShown(session)
    panel.timer:SetWidth(compact and 168 or 436)
    panel.rates:SetWidth(compact and 337 or 614)
    if not compact then panel.tabs[1]:SetText("Session") end
    panel.runList:Hide()
    panel.compactButton.vertical:SetShown(compact)
    if compact then panel.history:Hide() end
    local columns = compact and 2 or 4
    local width = compact and 166 or 152
    local index = 0
    for _, card in ipairs(panel.cards) do
        local show = not compact or card.key ~= "resale"
        card.frame:SetShown(show)
        if show then
            card.frame:ClearAllPoints()
            card.frame:SetSize(width, 44)
            card.frame:SetPoint("TOPLEFT", 18 + (index % columns) * (width + 6), -121 + offset - math.floor(index / columns) * 49)
            index = index + 1
        end
    end
    panel.ledger:ClearAllPoints()
    panel.ledger:SetPoint("TOPLEFT", panel, "TOPLEFT", 0, -223 + offset)
    panel.ledger:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", 0, 0)
    panel.ledger:SetShown(not compact)
end

local function buildRunList(selectPeriod)
    local list = CreateFrame("Frame", nil, panel)
    panel.runList = list
    list:SetSize(592, 338)
    list:SetPoint("CENTER")
    list:SetFrameStrata("FULLSCREEN_DIALOG")
    list:EnableMouse(true)
    local background = list:CreateTexture(nil, "BACKGROUND")
    background:SetAllPoints()
    background:SetTexture(media .. "Journal")
    local function text(parent, title, x, y, width, size)
        local label = font(parent, size or 12)
        label:SetPoint("TOPLEFT", x, y)
        label:SetSize(width, size and size + 6 or 19)
        label:SetWordWrap(false)
        label:SetText(title)
        return label
    end
    text(list, "Session history", 37, -23, 380, 19)
    button(list, "X", 24, 24, 532, -23, function() list:Hide() end)
    text(list, "Click a run to open it. Hover for later sales. Rename the open run below.", 30, -51, 532)
    local fields = {{"Run", 0, 140}, {"Duration", 143, 76}, {"Spent", 222, 93},
        {"During run", 318, 101}, {"Profit/hr", 422, 103}}
    for _, field in ipairs(fields) do text(list, field[1], 34 + field[2], -78, field[3]) end
    local rows, pageIndex, pages = {}, 1, 1
    local function render()
        local count = #db.session - (activeSession() and 1 or 0)
        pages = math.max(1, math.ceil(count / 5))
        pageIndex = math.max(1, math.min(pageIndex, pages))
        list.page:SetText(pageIndex .. " / " .. pages)
        list.empty:SetShown(count == 0)
        for i, row in ipairs(rows) do
            local index = count - (pageIndex-1)*5 - i + 1
            local run = db.session[index]
            row:SetShown(run ~= nil)
            if run then
                local result = ns.Summarize(db, run.start, db.fee, function() end, itemName, run.finish,
                    function(at, pos) return ns.InRun(run, at, pos) end)
                local seconds = sessionElapsed(run)
                local profit = result.realizedCost > 0 and result.realized or nil
                local rate = seconds > 0 and profit and profit * 3600 / seconds or nil
                row.run, row.summary = run, result
                row[1]:SetText(runName(run))
                row[2]:SetText(duration(seconds))
                row[3]:SetText(money(result.spent))
                row[4]:SetText(money(profit))
                row[5]:SetText(money(rate))
                profitColor(row[4], profit)
                profitColor(row[5], rate)
            end
        end
    end
    for i = 1, 5 do
        local row = CreateFrame("Button", nil, list, "BackdropTemplate")
        rows[i] = row
        row:SetSize(536, 29)
        row:SetPoint("TOPLEFT", 28, -99 - (i-1)*32)
        parchment(row, i % 2 == 0 and .87 or .97)
        for j, field in ipairs(fields) do row[j] = text(row, "", 6 + field[2], -5, field[3], 11) end
        row:SetScript("OnClick", function(self) selectPeriod(1, self.run) end)
        row:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText(date("%b %d %Y, %H:%M", self.run.start))
            GameTooltip:AddLine("Units bought: " .. self.summary.bought)
            GameTooltip:AddLine("Profit from these purchases, including later payouts: " ..
                money(self.summary.flipQty > 0 and self.summary.flipProfit or nil), 1, .83, .45, true)
            GameTooltip:AddLine("During run counts payouts recorded while the timer ran.", 1, 1, 1, true)
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end
    list.empty = text(list, "Stop a session to save your first run.", 110, -155, 390, 14)
    list.page = text(list, "", 90, -280, 55)
    button(list, "<", 35, 24, 41, -278, function() pageIndex = pageIndex-1; render() end)
    button(list, ">", 35, 24, 143, -278, function() pageIndex = pageIndex+1; render() end)
    local edit = CreateFrame("EditBox", nil, list, "BackdropTemplate")
    edit:SetPoint("TOPLEFT", 197, -278)
    edit:SetSize(218, 24)
    parchment(edit, 1)
    edit:SetFont(serif, 12, "")
    edit:SetTextInsets(6,6,0,0)
    edit:SetTextColor(unpack(ink))
    edit:SetAutoFocus(false)
    edit:SetMaxLetters(22)
    local function saveName()
        if not list.target then return end
        local name = edit:GetText():gsub("|", ""):match("^%s*(.-)%s*$")
        list.target.name = name ~= "" and name or nil
        edit:SetText(runName(list.target))
        edit:ClearFocus()
        render()
        updateTimer()
    end
    edit:SetScript("OnEnterPressed", saveName)
    edit:SetScript("OnEscapePressed", function() edit:ClearFocus(); list:Hide() end)
    local save = button(list, "Save name", 121, 24, 427, -278, saveName)
    list.open = function()
        local run = currentRun()
        list.target = run
        edit:SetShown(run ~= nil)
        save:SetShown(run ~= nil)
        edit:SetText(run and runName(run) or "")
        pageIndex = 1
        render()
        list:Show()
    end
    list:Hide()
end

local function buildPanel()
    panel = CreateFrame("Frame", "SimpleFlipsPanel", UIParent, "BackdropTemplate")
    panel:SetSize(660, 509)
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
    local cover = panel:CreateTexture(nil, "BACKGROUND")
    cover:SetTexture(media .. "Journal"); cover:SetAllPoints()
    local title = font(panel, 22)
    title:SetPoint("TOPLEFT", 41, -22)
    title:SetText("SimpleFlips")
    local close = headerControl("Close", function() panel:Hide() end)
    close:SetPoint("TOPRIGHT", -37, -21)
    for _, angle in ipairs({ math.pi / 4, -math.pi / 4 }) do
        local stroke = rect(close, "OVERLAY", cream[1], cream[2], cream[3], 1)
        stroke:SetSize(2, 14); stroke:SetPoint("CENTER"); stroke:SetRotation(angle)
    end
    panel.compactButton = headerControl(function() return db.compact and "Expand" or "Minimize" end, function()
        db.compact = not db.compact
        applyLayout()
        refresh()
    end)
    panel.compactButton:SetPoint("RIGHT", close, "LEFT", -4, 0)
    local horizontal = rect(panel.compactButton, "OVERLAY", cream[1], cream[2], cream[3], 1)
    horizontal:SetSize(11, 2)
    horizontal:SetPoint("CENTER")
    panel.compactButton.vertical = rect(panel.compactButton, "OVERLAY", cream[1], cream[2], cream[3], 1)
    panel.compactButton.vertical:SetSize(2, 11)
    panel.compactButton.vertical:SetPoint("CENTER")
    panel.fee = button(panel, "AH cut: 5%", 100, 25, 504, -15, function()
        db.fee = db.fee == 5 and 15 or 5
        refresh()
    end)
    panel.fee:ClearAllPoints()
    panel.fee:SetPoint("RIGHT", panel.compactButton, "LEFT", -8, 0)
    panel.fee:SetScript("OnEnter", function(self)
        self.hovered = true; paintButton(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Estimated resale fee")
        GameTooltip:AddLine("Click to switch between faction (5%) and neutral (15%).", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    panel.fee:SetScript("OnLeave", function(self) self.hovered = false; self.pressed = false; paintButton(self); GameTooltip:Hide() end)
    local function selectPeriod(index, run)
        period, page, selectedRun = index, 1, run
        panel.history:Hide()
        panel.search:SetText("")
        query, stockIndex = "", 1
        applyLayout()
        refresh()
    end
    panel.tabs = {}
    for index, label in ipairs({ "Session", "Today", "Lifetime" }) do
        panel.tabs[index] = button(panel, label, 90, 25, 24 + (index - 1) * 96, -50, function()
            selectPeriod(index)
        end)
    end
    panel.running = button(panel, "", 192, 25, 366, -50, function() selectPeriod(1) end)
    panel.running.primary = true
    panel.running:Hide()
    panel.sessionControls = CreateFrame    panel.sessionControls = CreateFrame("Frame", nil, panel)
    panel.sessionControls:SetAllPoints(panel)
    panel.timer = font(panel.sessionControls, 13)
    panel.timer:SetPoint("TOPLEFT", 20, -85)
    panel.timer:SetWidth(168)
    panel.timer:SetWordWrap(false)
    panel.sessionButton = button(panel.sessionControls, "Start", 62, 23, 0, 0, function()
        if activeSession() then
            if not selectedRun then stopSession() end
        else
            db.session[#db.session+1] = { start = timestamp(), firstRecord = #db.records+1 }
        end
        selectPeriod(1)
    end)
    panel.sessionButton:ClearAllPoints()
    panel.sessionButton:SetPoint("TOPRIGHT", -111, -80)
    local runs = button(panel.sessionControls, "History", 84, 23, 0, 0, function()
        panel.history:Hide()
        panel.runList.open()
    end)
    runs:ClearAllPoints()
    runs:SetPoint("TOPRIGHT", -20, -80)
    panel.rates = font(panel.sessionControls, 11, muted)
    panel.rates:SetPoint("TOPLEFT", 19, -105)
    panel.rates:SetWordWrap(false)

    local metrics = { { "spent", "Total spent" }, { "bought", "Items bought" },
        { "estimated", "Est. open profit" }, { "realized", "Realized profit" },
        { "roi", "Est. return" }, { "held", "Open cost" }, { "resale", "Est. net resale" } }
    panel.cards = {}
    for _, metric in ipairs(metrics) do
        local card = CreateFrame("Frame", nil, panel, "BackdropTemplate")
        panel.cards[#panel.cards + 1] = { key = metric[1], frame = card }
        parchment(card, .95)
        local key = font(card, 11, muted)
        key:SetPoint("TOPLEFT", 10, -6)
        key:SetText(metric[2])
        local value = font(card, 17)
        value:SetPoint("TOPLEFT", 10, -20)
        panel[metric[1]] = value
        if metric[1] == "realized" then
            card:EnableMouse(true)
            card:SetScript("OnMouseUp", function(_, mouse)
                if mouse ~= "LeftButton" then return end
                GameTooltip:Hide()
                panel.history.showSales, panel.history.page = true, 1
                panel.history:Show()
                refresh()
            end)
            card:SetScript("OnEnter", function(self)
                GameTooltip:SetOwner(self, "ANCHOR_TOP")
                GameTooltip:SetText("Click for auction payouts")
                GameTooltip:AddLine("Open your mailbox before collecting gold. Payouts count when first seen. Check Lifetime for sales outside the timer.", 1, .82, .4, true)
                GameTooltip:AddLine("Successful auction sale mail, less returned deposits and recorded purchase costs. Sales without a matching purchase cost are excluded.", 1, 1, 1, true)
                GameTooltip:Show()
            end)
            card:SetScript("OnLeave", function() GameTooltip:Hide() end)
        end
    end
    panel.ledger = CreateFrame("Frame", nil, panel)
    local ledger = panel.ledger
    local search = CreateFrame("EditBox", nil, ledger, "BackdropTemplate")
    panel.search = search
    search:SetPoint("TOPLEFT", 18, -3); search:SetSize(245, 25)
    parchment(search, 1)
    if search:SetFont(serif, 12, "") == false then search:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", 12, "") end
    search:SetTextColor(unpack(ink)); search:SetTextInsets(7, 7, 0, 0); search:SetAutoFocus(false); search:SetMaxLetters(80)
    local placeholder = font(search, 12, muted)
    placeholder:SetPoint("LEFT", 7, 0); placeholder:SetText("Search items...")
    search:SetScript("OnTextChanged", function(self, userInput)
        placeholder:SetShown(self:GetText() == "" and not self:HasFocus())
        if userInput then query, page = self:GetText():lower(), 1; refresh() end
    end)
    search:SetScript("OnEditFocusGained", function() placeholder:Hide() end)
    search:SetScript("OnEditFocusLost", function(self) placeholder:SetShown(self:GetText() == "") end)
    search:SetScript("OnEscapePressed", search.ClearFocus); search:SetScript("OnEnterPressed", search.ClearFocus)
    panel.stock = button(ledger, stockFilters[1], 120, 25, 270, -3, function()
        stockIndex, page = stockIndex % #stockFilters + 1, 1
        refresh()
    end)
    panel.stock:SetScript("OnEnter", function(self)
        self.hovered = true; paintButton(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Filter purchases")
        GameTooltip:AddLine("Unsold items have remaining stock. Sold items include partially sold purchases.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    panel.stock:SetScript("OnLeave", function(self) self.hovered = false; paintButton(self); GameTooltip:Hide() end)
    panel.recent = button(ledger, "Recent first", 108, 25, 397, -3, function()
        sortKey, descending, page = "last", true, 1
        refresh()
    end)
    panel.matchCount = font(ledger, 12, muted)
    panel.matchCount:SetPoint("TOPLEFT", 518, -8); panel.matchCount:SetSize(124, 16); panel.matchCount:SetJustifyH("RIGHT")
    local columns = { { "name", "Purchased item", 44, 130, "name" }, { "bought", "Bought", 174, 52, "bought" },
        { "open", "Unsold", 229, 52, "openQty" }, { "average", "Avg. paid", 285, 78, "average" },
        { "market", "Typical ea.", 367, 83, "market" }, { "breakEven", "Break-even", 454, 88, "breakEven" },
        { "profit", "Est. profit", 546, 92, "estimated" } }
    local tableHeader = CreateFrame("Frame", nil, ledger, "BackdropTemplate")
    tableHeader:SetPoint("TOPLEFT", 18, -36)
    tableHeader:SetSize(624, 23)
    parchment(tableHeader, .83)
    panel.headings = {}
    for _, column in ipairs(columns) do
        local heading = CreateFrame("Button", nil, tableHeader)
        heading:SetPoint("LEFT", tableHeader, "LEFT", column[1] == "name" and 7 or column[3] - 18, 0)
        heading:SetSize(column[1] == "name" and 147 or column[4], 21)
        heading.key, heading.title = column[5], column[2]
        heading.caption = font(heading, 11, ink)
        heading.caption:SetAllPoints(); heading.caption:SetJustifyV("MIDDLE")
        heading.caption:SetWordWrap(false)
        if column[1] ~= "name" then heading.caption:SetJustifyH("RIGHT") end
        heading.caption:SetText(column[2])
        heading:SetScript("OnClick", function(self)
            if sortKey == self.key then descending = not descending
            else sortKey, descending = self.key, self.key ~= "name" end
            page = 1
            refresh()
        end)
        heading:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP"); GameTooltip:SetText("Sort by " .. self.title)
            if self.key == "breakEven" then GameTooltip:AddLine("Minimum resale price per unsold item to cover its remaining cost and Auction House cut.", 1, 1, 1, true) end
            GameTooltip:Show()
        end)
        heading:SetScript("OnLeave", function() GameTooltip:Hide() end)
        panel.headings[#panel.headings + 1] = heading
    end
    panel.rows = {}
    for index = 1, ROWS do
        local y = -62 - (index - 1) * 28
        local row = CreateFrame("Button", nil, ledger, "BackdropTemplate")
        row:SetSize(624, 26)
        row:SetPoint("TOPLEFT", 18, y)
        parchment(row, index % 2 == 1 and .94 or 1)
        row.icon = row:CreateTexture(nil, "ARTWORK")
        row.icon:SetSize(18, 18); row.icon:SetPoint("LEFT", 5, 0); row.icon:SetTexCoord(.07, .93, .07, .93)
        for _, column in ipairs(columns) do
            local label = font(row, 11)
            label:SetPoint("LEFT", row, "LEFT", column[3] - 18, 0)
            label:SetWidth(column[4])
            label:SetWordWrap(false)
            label:SetMaxLines(1)
            if column[1] ~= "name" then label:SetJustifyH("RIGHT") end
            row[column[1]] = label
        end
        row:EnableMouse(true)
        row:SetScript("OnEnter", function(self)
            if not self.itemID then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            if GameTooltip.SetItemByID then GameTooltip:SetItemByID(self.itemID) end
            GameTooltip:AddLine(market.details(self.itemID, money), 1, .83, .45, true)
            GameTooltip:AddLine("Click to view purchase history.", 1, .83, .45, true)
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        row:SetScript("OnClick", function(self)
            if not self.itemID then return end
            GameTooltip:Hide()
            panel.history.showSales = false
            panel.history.itemID, panel.history.page = self.itemID, 1
            panel.history:Show()
            refresh()
        end)
        panel.rows[index] = row
    end
    panel.empty = font(ledger, 13, muted)
    panel.empty:SetPoint("TOP", 0, -109)
    panel.empty:SetText("No purchases in this period. Visit the Auction House or mailbox.")
    panel.note = font(ledger, 11, muted)
    panel.note:SetPoint("TOPLEFT", 19, -210)
    panel.note:SetWidth(622)
    panel.note:SetWordWrap(false)
    panel.previous = button(ledger, "<", 38, 24, 42, -228, function() page = page - 1 refresh() end)
    panel.next = button(ledger, ">", 38, 24, 147, -228, function() page = page + 1 refresh() end)
    panel.page = font(ledger, 11)
    panel.page:SetPoint("TOPLEFT", 91, -235)
    panel.page:SetWidth(49); panel.page:SetJustifyH("CENTER")
    panel.checked = font(ledger, 11, muted)
    panel.checked:SetPoint("TOPLEFT", 192, -235); panel.checked:SetWidth(290); panel.checked:SetJustifyH("CENTER")
    local priceButton = button(ledger, "Refresh prices", 128, 24, 490, -228, function() scanPurchases(false) end)
    panel.priceButton = priceButton
    priceButton:SetScript("OnEnter", function(self)
        self.hovered = true; paintButton(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP"); GameTooltip:SetText(scanning and "Stop scan" or "Refresh prices")
        GameTooltip:AddLine("Prices refresh when you open the AH. Search every purchased item again, even if it is in the mail, listed or sold. Hover an item for scan details.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    priceButton:SetScript("OnLeave", function(self) self.hovered = false; paintButton(self); GameTooltip:Hide() end)

    local history = CreateFrame("Frame", nil, panel)
    panel.history = history
    history:SetSize(540, 342); history:SetPoint("CENTER", panel, "CENTER")
    history:SetFrameStrata("FULLSCREEN_DIALOG"); history:EnableMouse(true)
    local historyCover = history:CreateTexture(nil, "BACKGROUND")
    historyCover:SetTexture(media .. "Journal"); historyCover:SetAllPoints()
    button(history, "X", 25, 25, 479, -21, function() history:Hide() end)
    history.icon = history:CreateTexture(nil, "ARTWORK")
    history.icon:SetSize(42, 42); history.icon:SetPoint("TOPLEFT", 37, -26); history.icon:SetTexCoord(.07, .93, .07, .93)
    history.name = font(history, 20)
    history.name:SetPoint("TOPLEFT", 87, -23); history.name:SetSize(382, 25); history.name:SetWordWrap(false)
    history.summary = font(history, 12)
    history.summary:SetPoint("TOPLEFT", 87, -49); history.summary:SetWidth(382)
    history.cost = font(history, 12, muted)
    history.cost:SetPoint("TOPLEFT", 23, -72); history.cost:SetWidth(494)
    local historyHeader = CreateFrame("Frame", nil, history, "BackdropTemplate")
    historyHeader:SetPoint("TOPLEFT", 21, -94); historyHeader:SetSize(498, 22); parchment(historyHeader, .83)
    local historyColumns = { { "when", "Purchased", 7, 172 }, { "qty", "Qty", 181, 58 },
        { "each", "Price each", 245, 113 }, { "total", "Total paid", 364, 126 } }
    history.headers = {}
    for _, column in ipairs(historyColumns) do
        local label = font(historyHeader, 11)
        history.headers[column[1]] = label
        label:SetPoint("LEFT", column[3], 0); label:SetSize(column[4], 20)
        if column[1] ~= "when" then label:SetJustifyH("RIGHT") end
        label:SetText(column[2])
    end
    history.rows = {}
    for index = 1, HISTORY_ROWS do
        local row = CreateFrame("Frame", nil, history, "BackdropTemplate")
        row:SetPoint("TOPLEFT", 21, -119 - (index - 1) * 25); row:SetSize(498, 23)
        parchment(row, index % 2 == 1 and .94 or 1)
        for _, column in ipairs(historyColumns) do
            local label = font(row, 11)
            label:SetPoint("LEFT", column[3], 0); label:SetSize(column[4], 21)
            if column[1] ~= "when" then label:SetJustifyH("RIGHT") end
            row[column[1]] = label
        end
        row.when:SetWordWrap(false)
        row:EnableMouse(true)
        row:SetScript("OnEnter", function(self)
            local sale = self.sale
            if not sale then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText(sale.name)
            GameTooltip:AddLine(date("%b %d, %H:%M", sale.at))
            GameTooltip:AddLine("After AH cut, excluding deposit: " .. money(sale.payout))
            GameTooltip:AddLine("Matched units: " .. sale.matched .. "   Cost: " .. money(sale.cost))
            if sale.reason then GameTooltip:AddLine(sale.reason .. ". Only matched units count toward profit.", 1, .75, .3, true) end
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        history.rows[index] = row
    end
    history.previous = button(history, "<", 38, 24, 41, -280, function() history.page = history.page - 1; refresh() end)
    history.next = button(history, ">", 38, 24, 146, -280, function() history.page = history.page + 1; refresh() end)
    history.pageText = font(history, 12)
    history.pageText:SetPoint("TOPLEFT", 84, -287); history.pageText:SetWidth(58); history.pageText:SetJustifyH("CENTER")
    button(history, "Back to ledger", 130, 24, 369, -280, function() history:Hide() end)
    history:Hide()
    buildRunList(selectPeriod)
    applyLayout()
    panel:Hide()
    panel.openToday = function() selectPeriod(2) end
    panel:SetScript("OnShow", panel.openToday)
    panel:SetScript("OnHide", function()
        panel.runList:Hide()
        panel.history:Hide()
    end)
    table.insert(UISpecialFrames, "SimpleFlipsPanel")
end

local elapsed, timerElapsed = 0, 0
events:SetScript("OnUpdate", function(_, delta)
    elapsed = elapsed + delta
    timerElapsed = timerElapsed + delta
    if timerElapsed >= 1 then
        timerElapsed = 0
        if panel and panel:IsShown() then updateTimer() end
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
        market.init(db)
        db.records = db.records or {}
        db.invoices = db.invoices or {}
        db.session = db.session or {}
        db.fee = db.fee == 15 and 15 or 5
        period, db.period = 2, nil
        buildPanel()
        installHooks()
        self:UnregisterEvent("ADDON_LOADED")
        announce("Type /simpleflips to open your ledger. Visit your mailbox to reconcile invoices.")
    elseif not db then return
    elseif event == "PLAYER_LOGOUT" then stopSession()
    elseif event == "AUCTION_HOUSE_SHOW" then
        searchCache = {}
        if panel:IsShown() then panel.openToday() else panel:Show() end
        scanPurchases(true)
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
