-- Store, Market & More window. Server -> client hidden messages "[Market] X|...":
--   B|bank|points   S|offer rows   I|item rows   O|itemId|name|have|offer rows   M|my rows   H|history rows   T|ok/err|text
local TAG = '[Market]'
local window, ui = nil, {}
local selected = nil      -- selected market item id
local selOffer = nil      -- {id, sale, amount}
local tab, sub = 'store', 'browse'
local hPage, hPages, hTown, hQuery, hSel, hEvent = 0, 1, 0, '', nil, nil
local hTownsBuilt = false

local function fmt(n)
    n = tonumber(n) or 0
    local s = tostring(math.floor(n))
    local out = s:reverse():gsub('(%d%d%d)', '%1,'):reverse()
    if out:sub(1, 1) == ',' then out = out:sub(2) end
    return out
end

local function icon(id)
    id = tonumber(id) or 0
    if id == 200000 then return 3031 end
    if id > 100000 then return 2854 end
    return id
end

local function w(id) return window:recursiveGetChildById(id) end

local function setStatus(ok, text)
    ui.status:setText(text)
    ui.status:setColor(ok and '#80ff80' or '#ff8080')
end

local function row(list, itemId, text, actionText, onAction, onSelect)
    local r = g_ui.createWidget('MarketRow', list)
    r:getChildById('item'):setItemId(icon(itemId))
    r:getChildById('text'):setText(text)
    local b = r:getChildById('action')
    if not actionText then
        -- No action button: let the name use the full row width instead of stopping before the hidden 60px button.
        local t = r:getChildById('text')
        t:removeAnchor(AnchorRight)
        t:addAnchor(AnchorRight, 'parent', AnchorRight)
        t:setMarginRight(4)
    end
    if actionText then
        b:setText(actionText)
        b:setVisible(true)
        b.onClick = onAction
    end
    if onSelect then r.onFocusChange = function(self, focused) if focused then onSelect() end end end
    return r
end

local function textRow(list, text, color, onSelect)
    local r = g_ui.createWidget('TextRow', list)
    r:setText(text)
    if color then r:setColor(color) end
    if onSelect then r.onFocusChange = function(self, focused) if focused then onSelect() end end end
    return r
end

-- categories (t130u): the Store list is grouped client-side; the server still sends every offer
local STORE_CATS = {
    {id = 'all', name = 'All'},
    {id = 'tools', name = 'Useful Tools'},
    {id = 'premium', name = 'Premium Time'},
    {id = 'outfits', name = 'Outfits'},
    {id = 'other', name = 'Other'},
}
local storeCat = 'all'
local storeOffers = {}      -- offers of the last Store refresh (all chunks)
local storeRenderEvent = nil

local function storeCategory(o)
    if o.otype == 'outfit' then return 'outfits' end
    local n = (o.name or ''):lower()
    local id = tonumber(o.itemId) or 0
    if n:find('premium', 1, true) then return 'premium' end
    if id == 5393 or n:find('keg', 1, true) or n:find('blessing', 1, true) or n:find('change gold', 1, true) then return 'tools' end
    return 'other'
end

-- scrollfix: the store list is rebuilt (in chunks) after a purchase/refresh; keep the scroll position and the focused row
local storeKeep = nil   -- {scroll=, focus=offerId}
local storeGen = 0

local function storeScrollBar()
    return window and window:recursiveGetChildById('storeScroll')
end

local function storeFocusedOffer()
    local kids = ui.storeList:getChildren()
    for _, c in ipairs(kids) do if c:isFocused() and c.offerId then return c.offerId end end
    return nil
end

local function restoreStoreView()
    local keep = storeKeep
    if not keep then return end
    local sb = storeScrollBar()
    if sb then sb:setValue(math.min(keep.scroll, sb:getMaximum())) end
    if keep.focus then
        for _, c in ipairs(ui.storeList:getChildren()) do
            if c.offerId == keep.focus then c:focus() break end
        end
    end
end

local function addStoreRow(o)
    local priceText = o.points == 0 and 'FREE (0 Solo Coins)' or (fmt(o.points) .. ' Solo Coins')
    if o.label and o.label ~= '' then priceText = o.label end -- t118u: per-account keg price label
    local desc = o.desc
    local short = #desc > 70 and (desc:sub(1, 67) .. '...') or desc
    local owned, offerId = o.owned, o.offerId
    local r = row(ui.storeList, o.itemId, o.name .. (o.count > 1 and (' x' .. o.count) or '') .. (o.otype == 'outfit' and ' (Outfit)' or '') .. '  -  ' .. priceText .. '\n' .. short, owned and 'Owned' or 'Buy', function()
        if not owned then g_game.talk('!store buy ' .. offerId) end
    end)
    r.offerId = offerId
    if o.otype == 'outfit' then
        r:setHeight(56)
        local iw = r:getChildById('item')
        iw:setItemId(0)
        iw:setWidth(40)
        local cw = r:getChildById('outfit')
        cw:setVisible(true)
        cw:setOutfit({type = tonumber(o.itemId), head = 78, body = 69, legs = 58, feet = 76, addons = 0, mount = 0})
        r:getChildById('text'):setHeight(50)
        if owned then r:getChildById('action'):setEnabled(false) end
    end
    r:setTooltip(desc)
    r:getChildById('text'):setColor(o.points == 0 and '#80ff80' or '#d0d0d0')
end

local function addStoreHeader(name, n)
    local h = g_ui.createWidget('TextRow', ui.storeList)
    h:setText('  ' .. name .. '  (' .. n .. ')')
    h:setColor('#ffd700')
    h:setHeight(20)
    h:setFocusable(false)
    h:setPhantom(true)
end

local function updateCatButtons(counts)
    for _, c in ipairs(STORE_CATS) do
        local b = window:recursiveGetChildById('cat_' .. c.id)
        if b then
            local n = c.id == 'all' and #storeOffers or (counts[c.id] or 0)
            b:setText(c.id == 'all' and c.name or (c.name .. ' (' .. n .. ')'))
            b:setOn(c.id == storeCat)
            b:setVisible(c.id == 'all' or n > 0)
        end
    end
end

local function renderStore()
    storeRenderEvent = nil
    if not window or not ui.storeList then return end
    local counts = {}
    for _, o in ipairs(storeOffers) do counts[o.cat] = (counts[o.cat] or 0) + 1 end
    if storeCat ~= 'all' and (counts[storeCat] or 0) == 0 then storeCat = 'all' end
    updateCatButtons(counts)
    ui.storeList:destroyChildren()
    for _, c in ipairs(STORE_CATS) do
        if c.id ~= 'all' and (storeCat == 'all' or storeCat == c.id) and (counts[c.id] or 0) > 0 then
            if storeCat == 'all' then addStoreHeader(c.name, counts[c.id]) end
            local list = {}
            for i, o in ipairs(storeOffers) do
                if o.cat == c.id then o.idx = i list[#list + 1] = o end
            end
            if c.id ~= 'outfits' then -- cheapest first, the keg always first
                local function key(o) return tonumber(o.itemId) == 5393 and -1 or o.points end
                table.sort(list, function(a, b)
                    local ka, kb = key(a), key(b)
                    if ka ~= kb then return ka < kb end
                    return a.idx < b.idx
                end)
            end
            for _, o in ipairs(list) do addStoreRow(o) end
        end
    end
    -- scrollfix: restore now and again a moment later (after the layout is done)
    restoreStoreView()
    local gen = storeGen
    for _, d in ipairs({50, 200}) do
        scheduleEvent(function() if gen == storeGen then restoreStoreView() end end, d)
    end
end

function setStoreCat(id)
    if not window or storeCat == id then return end
    storeCat = id
    storeKeep = nil
    storeGen = storeGen + 1
    if storeRenderEvent then removeEvent(storeRenderEvent) storeRenderEvent = nil end
    renderStore()
    local sb = storeScrollBar()
    if sb then sb:setValue(0) end
end

local function onStore(parts, append)
    if not append then
        if not storeRenderEvent then
            local sb = storeScrollBar()
            storeKeep = {scroll = sb and sb:getValue() or 0, focus = storeFocusedOffer()}
        end
        storeGen = storeGen + 1
        storeOffers = {}
    end
    for i = 2, #parts do
        local f = parts[i]:split(';')
        if #f >= 5 then
            local o = {offerId = f[1], itemId = f[2], count = tonumber(f[3]) or 1, points = tonumber(f[4]) or 0, name = f[5], desc = f[6] or '', otype = f[7] or '', owned = f[8] == '1', label = f[9]}
            o.cat = storeCategory(o)
            storeOffers[#storeOffers + 1] = o
        end
    end
    -- all chunks of one refresh arrive back to back: draw once, after the last one
    if storeRenderEvent then removeEvent(storeRenderEvent) end
    storeRenderEvent = scheduleEvent(renderStore, 40)
end

local function onItems(parts)
    ui.itemList:destroyChildren()
    if #parts < 2 or parts[2] == '' then
        textRow(ui.itemList, 'No items found.', '#a0a0a0')
        return
    end
    for i = 2, #parts do
        local f = parts[i]:split(';')
        if #f >= 4 then
            local id = tonumber(f[1])
            local rr = row(ui.itemList, id, f[2] .. '\nS:' .. f[3] .. ' B:' .. f[4], nil, nil, function()
                selected = id
                g_game.talk('!market item ' .. id)
            end)
            rr.onClick = function() selected = id g_game.talk('!market item ' .. id) end
            if f[5] and f[5] ~= '' then rr:setTooltip(f[5]) end
        end
    end
end

local function offerText(f)
    local days = math.max(0, math.ceil(((tonumber(f[6]) or 0) - os.time()) / 86400))
    return fmt(f[3]) .. 'x  ' .. fmt(f[4]) .. ' gp each  (' .. fmt((tonumber(f[3]) or 0) * (tonumber(f[4]) or 0)) .. ' total)  ' .. f[5] .. '  ' .. days .. 'd'
end

local function onItem(parts)
    selected = tonumber(parts[2])
    if pendingDropAmount then
        ui.amountEdit:setText(tostring(pendingDropAmount))
        pendingDropAmount = nil
        updateFee()
    end
    selOffer = nil
    ui.selItem:setItemId(icon(selected))
    ui.selName:setText(parts[3] or '?')
    ui.selOwn:setText('You have in depot + inventory: ' .. fmt(parts[4]))
    ui.sellList:destroyChildren()
    ui.buyList:destroyChildren()
    for i = 5, #parts do
        local f = parts[i]:split(';')
        if #f >= 6 then
            local list = f[1] == 'S' and ui.sellList or ui.buyList
            local id, sale, amount = tonumber(f[2]), f[1], tonumber(f[3])
            textRow(list, offerText(f), nil, function() selOffer = {id = id, sale = sale, amount = amount} ui.amountEdit:setText(tostring(amount)) end)
        end
    end
    if ui.sellList:getChildCount() == 0 then textRow(ui.sellList, 'No sell offers.', '#808080') end
    if ui.buyList:getChildCount() == 0 then textRow(ui.buyList, 'No buy offers.', '#808080') end
end

local function onMine(parts)
    ui.myList:destroyChildren()
    for i = 2, #parts do
        local f = parts[i]:split(';')
        if #f >= 7 then
            local days = math.max(0, math.ceil(((tonumber(f[7]) or 0) - os.time()) / 86400))
            row(ui.myList, f[3], (f[2] == 'S' and 'SELL ' or 'BUY ') .. fmt(f[5]) .. 'x ' .. f[4] .. '  at ' .. fmt(f[6]) .. ' gp each  -  expires in ' .. days .. ' days', 'Cancel', function()
                g_game.talk('!market cancel ' .. f[1])
            end)
        end
    end
    if ui.myList:getChildCount() == 0 then textRow(ui.myList, 'You have no active offers.', '#808080') end
end

local function onHistory(parts)
    ui.historyList:destroyChildren()
    for i = 2, #parts do
        local f = parts[i]:split(';')
        if #f >= 7 then
            textRow(ui.historyList, os.date('%Y-%m-%d %H:%M', tonumber(f[7]) or 0) .. '  ' .. f[6] .. '  ' .. (f[1] == 'S' and 'sell ' or 'buy ') .. fmt(f[4]) .. 'x ' .. f[3] .. ' at ' .. fmt(f[5]) .. ' gp')
        end
    end
    if ui.historyList:getChildCount() == 0 then textRow(ui.historyList, 'No history yet.', '#808080') end
end

local function onText(mode, text)
    if type(text) ~= 'string' or text:sub(1, #TAG) ~= TAG or not window then return end
    local parts = text:sub(#TAG + 2):split('|')
    local k = parts[1]
    if k == 'B' then
        ui.balance:setText('Bank: ' .. fmt(parts[2]) .. ' gp  |  Solo Coins: ' .. fmt(parts[3]))
        -- bank panel (market tab)
        local bi = window:recursiveGetChildById('bankInfo')
        if bi then bi:setText('Bank: ' .. fmt(parts[2]) .. ' gp  |  Carried coins: ' .. (parts[4] and (fmt(parts[4]) .. ' gp') or '-')) end
        -- bank tab
        local btb = window:recursiveGetChildById('bankTabBalance')
        if btb then btb:setText('Bank balance: ' .. fmt(parts[2]) .. ' gp') end
        local btc = window:recursiveGetChildById('bankTabCarried')
        if btc then btc:setText('Carried coins: ' .. (parts[4] and (fmt(parts[4]) .. ' gp') or '-')) end
        local bb = window:recursiveGetChildById('buyBank')
        if bb then bb:setText('Bank: ' .. fmt(parts[2]) .. ' gp' .. (parts[4] and ('  +  carried coins: ' .. fmt(parts[4]) .. ' gp') or '') .. '   (Market buys use your bank first, then carried coins)') end
    elseif k == 'S' then onStore(parts)
    elseif k == 'SA' then onStore(parts, true)
    elseif k == 'I' then onItems(parts)
    elseif k == 'O' then onItem(parts)
    elseif k == 'M' then onMine(parts)
    elseif k == 'H' then onHistory(parts)
    elseif k == 'T' then
        setStatus(parts[2] == 'ok', parts[3] or '')
        if parts[2] ~= 'ok' then pendingDropAmount = nil end
        if parts[2] == 'ok' and tab == 'houses' then housesCacheClear(); requestHouses(true) end
    elseif k == 'P' then
        ui.amountEdit:setText(tostring(tonumber(parts[2]) or 1))
        updateFee()
    elseif k == 'W' then onHouses(parts)
    elseif k == 'BX' then onBestiary(parts)
    elseif k == 'D' then
        local items = {}
        for i = 2, #parts do
            local f = parts[i]:split(';')
            if #f >= 3 then items[#items + 1] = f end
        end
        openPicker(items)
    end
end

function updateFee()
    if not window then return end
    local a = tonumber(ui.amountEdit:getText()) or 0
    local p = tonumber(ui.priceEdit:getText()) or 0
    local total = a * p
    local fee = math.min(1000000, math.max(20, math.floor(total * 0.01)))
    ui.feeLabel:setText('Total: ' .. fmt(total) .. ' gp  |  Fee: ' .. fmt(fee) .. ' gp')
end


-- ===== Houses tab =====
-- Houses redesign: top filters (Town / Status / Sort), left house picture + details + bid, right house cards.
-- The server still sends 18 houses per page ("!market houses <page> <town> <query>" -> "[Market] W|...");
-- the client quietly walks every page of the chosen town and then filters / sorts locally.
local function timeLeft(ts)
    local s = (tonumber(ts) or 0) - os.time()
    if s <= 0 then return 'ending' end
    return string.format('%dh %02dm', math.floor(s / 3600), math.floor((s % 3600) / 60))
end

-- entry coordinates (and guildhall flag) of every house, from the server's world/houses.xml; keyed by house id.
-- Used for the guildhall flag (4th value); the coordinates are no longer shown since the minimap preview was replaced by a house picture.
local HOUSE_POS = {
    [1]={32265,32316,7,1}, [2]={32436,32359,7,1}, [3]={32397,32042,7,1}, [4]={32397,32155,7,1}, [5]={32469,32170,7,1}, [6]={32333,32232,7},
    [7]={32333,32237,7}, [8]={32334,32244,7}, [9]={32333,32232,6}, [10]={32333,32237,6}, [11]={32334,32244,6}, [12]={32334,32249,6},
    [13]={32333,32232,5}, [14]={32333,32237,5}, [15]={32334,32244,5}, [16]={32334,32249,5}, [17]={32314,32245,7}, [18]={32314,32240,7},
    [19]={32317,32235,7}, [20]={32313,32235,7}, [21]={32309,32235,7}, [22]={32309,32243,7}, [23]={32314,32243,6}, [24]={32314,32238,6},
    [25]={32314,32234,6}, [26]={32312,32234,6}, [27]={32309,32234,6}, [28]={32303,32244,6}, [29]={32377,32256,7}, [30]={32382,32256,7},
    [31]={32374,32264,7}, [32]={32386,32261,7}, [33]={32386,32268,7}, [34]={32386,32268,7}, [35]={32382,32268,7}, [36]={32377,32268,7},
    [37]={32382,32256,6}, [38]={32377,32256,6}, [39]={32377,32268,6}, [40]={32386,32261,6}, [41]={32386,32268,6}, [42]={32386,32268,6},
    [43]={32382,32268,6}, [44]={32377,32268,6}, [45]={32377,32256,5}, [46]={32382,32256,5}, [47]={32377,32268,5}, [48]={32386,32261,5},
    [49]={32386,32268,5}, [50]={32386,32268,5}, [51]={32382,32268,5}, [52]={32377,32268,5}, [53]={32348,32252,7}, [54]={32360,32252,7},
    [55]={32356,32262,7}, [56]={32368,32262,7}, [57]={32398,32256,7}, [58]={32401,32254,7,1}, [59]={32412,32256,7}, [60]={32419,32256,7},
    [61]={32300,32254,7}, [62]={32300,32251,6}, [63]={32300,32249,6}, [64]={32284,32256,7}, [65]={32297,32273,8}, [66]={32293,32273,8},
    [67]={32305,32274,8}, [68]={32301,32274,8}, [69]={32297,32274,8}, [70]={32293,32274,8}, [71]={32326,32272,7,1}, [72]={32332,32257,7},
    [73]={32333,32255,6}, [74]={32382,32231,8}, [75]={32382,32232,7}, [76]={32382,32233,6}, [77]={32348,32213,7,1}, [78]={32377,32224,7},
    [79]={32377,32222,6}, [80]={32377,32224,6}, [81]={32398,32181,7}, [82]={32404,32181,7}, [83]={32410,32184,7}, [84]={32413,32189,6},
    [85]={32422,32178,7}, [86]={32416,32220,7}, [87]={32416,32220,6}, [88]={32416,32223,7}, [89]={32416,32223,6}, [90]={32416,32226,7},
    [91]={32416,32226,6}, [92]={32419,32237,7}, [93]={32419,32237,6}, [94]={32413,32237,7}, [95]={32413,32237,6}, [96]={32413,32238,7},
    [97]={32413,32238,6}, [98]={32419,32238,7}, [99]={32419,32238,6}, [100]={32419,32247,7}, [101]={32423,32208,7}, [102]={32423,32203,7},
    [103]={32423,32198,7}, [104]={32423,32208,6}, [105]={32423,32203,6}, [106]={32423,32198,6}, [107]={32422,32189,7}, [108]={32422,32189,6},
    [109]={32336,32210,7}, [110]={32336,32222,7}, [111]={32208,32437,7,1}, [112]={32180,32427,7,1}, [113]={32176,32433,7}, [114]={32184,32433,7},
    [115]={32196,32438,7}, [116]={32175,32440,7}, [117]={32171,32440,7}, [118]={32159,32439,7}, [119]={32151,32399,7}, [120]={32178,32373,7,1},
    [121]={32140,32374,7}, [122]={32262,32013,6,1}, [123]={32290,32070,7,1}, [124]={32276,32045,7}, [125]={32278,32052,7}, [126]={32274,32062,7},
    [127]={32264,32042,7}, [128]={32259,32042,7}, [129]={32259,32041,7}, [130]={32264,32041,7}, [131]={32258,32041,6}, [132]={32266,32032,7},
    [133]={32278,32069,7,1}, [134]={32432,31761,7,1}, [135]={32280,31823,7,1}, [136]={32297,31675,7,1}, [137]={32277,31729,7}, [138]={32272,31767,7},
    [139]={32284,31766,7}, [140]={32324,31724,7}, [141]={32345,31800,7}, [142]={32345,31806,7}, [143]={32345,31812,7}, [144]={32335,31767,7},
    [145]={32329,31763,6}, [146]={32329,31764,6}, [147]={32326,31767,7}, [148]={32327,31768,7}, [149]={32335,31768,7}, [150]={32376,31794,7},
    [151]={32376,31794,6}, [152]={32376,31794,7}, [153]={32376,31794,6}, [154]={32375,31794,7}, [155]={32375,31794,6}, [156]={32361,31782,6},
    [157]={32359,31782,6}, [158]={32359,31782,6}, [159]={32361,31782,6}, [160]={32357,31795,6}, [161]={32357,31792,5}, [162]={32349,31786,7},
    [163]={32350,31783,7}, [164]={32350,31780,7}, [165]={32348,31780,7}, [166]={32347,31783,7}, [167]={32348,31786,7}, [168]={32350,31783,6},
    [169]={32350,31783,6}, [170]={32350,31780,6}, [171]={32348,31780,6}, [172]={32347,31783,6}, [173]={32347,31783,6}, [174]={32314,31791,7},
    [175]={32310,31791,7}, [176]={32301,31791,7}, [177]={32314,31781,5}, [178]={32314,31781,5}, [179]={32310,31781,5}, [180]={32307,31801,7},
    [181]={32311,31798,6}, [182]={32311,31795,6}, [183]={32311,31795,6}, [184]={32311,31798,6}, [185]={32324,31804,7}, [186]={32327,31804,7},
    [187]={32322,31802,6}, [188]={32324,31804,7}, [189]={32327,31804,7}, [190]={32322,31807,6}, [191]={32317,31820,7}, [192]={32331,31819,7},
    [193]={32307,31818,7,1}, [194]={32356,31767,7}, [195]={32356,31767,6}, [196]={32357,31767,6}, [197]={32368,31767,6}, [198]={32370,31769,6},
    [199]={32380,31772,7}, [200]={32389,31774,7}, [201]={32366,31799,6}, [202]={32362,31823,7}, [203]={32380,31809,7}, [204]={32383,31809,7},
    [205]={32378,31836,6}, [206]={32376,31840,6}, [207]={32382,31836,6}, [208]={32380,31840,6}, [209]={32386,31836,6}, [210]={32384,31840,6},
    [211]={32389,31836,6}, [212]={32388,31840,6}, [213]={32381,31835,5}, [214]={32385,31835,5}, [215]={32385,31843,5}, [216]={32393,31796,7},
    [217]={32396,31801,6}, [218]={32399,31798,7}, [219]={32341,31847,7,1}, [220]={32319,31839,7}, [221]={32482,31614,7}, [222]={32482,31609,7},
    [223]={32482,31611,6}, [224]={32490,31602,7}, [225]={32520,31600,7,1}, [226]={32503,31605,7}, [227]={32502,31606,7}, [228]={32468,31614,7,1},
    [229]={32160,31663,7}, [230]={32163,31660,6}, [231]={32161,31664,7}, [232]={32155,31663,7}, [233]={32156,31664,7}, [234]={32150,31658,7},
    [235]={32151,31655,7}, [236]={32158,31654,6}, [237]={32132,31659,6}, [238]={32136,31664,7}, [239]={32132,31670,7}, [240]={32144,31674,7},
    [241]={32141,31675,7}, [242]={32168,31664,7,1}, [243]={32643,32025,7,1}, [244]={32593,31826,9,1}, [245]={32762,32128,7,1}, [246]={32627,31921,2},
    [247]={32641,31918,2}, [248]={32645,31908,2}, [249]={32648,31899,2}, [250]={32650,31890,2}, [251]={32629,31888,7}, [252]={32595,31924,4},
    [253]={32602,31919,4}, [254]={32602,31912,4}, [255]={32607,31921,4}, [256]={32612,31921,4}, [257]={32612,31921,4}, [258]={32607,31914,4},
    [259]={32607,31914,4}, [260]={32612,31914,4}, [261]={32605,31923,5}, [262]={32605,31920,5}, [263]={32605,31917,5}, [264]={32605,31914,5},
    [265]={32605,31914,5}, [266]={32605,31917,5}, [267]={32605,31920,5}, [268]={32615,31923,5}, [269]={32615,31920,5}, [270]={32615,31917,5},
    [271]={32615,31914,5}, [272]={32615,31914,5}, [273]={32615,31923,5}, [274]={32631,31922,8}, [275]={32634,31930,8}, [276]={32635,31926,8},
    [277]={32635,31933,8}, [278]={32624,31906,9}, [279]={32625,31906,9}, [280]={32624,31911,9}, [281]={32625,31911,9}, [282]={32624,31916,9},
    [283]={32625,31916,9}, [284]={32624,31921,9}, [285]={32625,31921,9}, [286]={32624,31926,9}, [287]={32625,31926,9}, [288]={32624,31931,9},
    [289]={32625,31931,9}, [290]={32637,31931,9}, [291]={32636,31931,9}, [292]={32637,31926,9}, [293]={32636,31926,9}, [294]={32637,31921,9},
    [295]={32636,31921,9}, [296]={32637,31916,9}, [297]={32636,31916,9}, [298]={32637,31911,9}, [299]={32636,31911,9}, [300]={32637,31906,9},
    [301]={32636,31906,9}, [302]={32606,31908,11}, [303]={32606,31909,11}, [304]={32603,31908,11}, [305]={32602,31909,11}, [306]={32594,31905,11},
    [307]={32594,31910,11}, [308]={32594,31907,12}, [309]={32594,31911,12}, [310]={32605,31924,11}, [311]={32606,31924,11}, [312]={32607,31924,12},
    [313]={32603,31924,12}, [314]={32622,31954,9,1}, [315]={32607,31893,9,1}, [316]={32599,31949,5,1}, [317]={32645,32204,7}, [318]={32649,32212,7},
    [319]={32649,32212,6}, [320]={32657,32209,7}, [321]={32660,32209,7}, [322]={32663,32209,7}, [323]={32648,32212,8}, [324]={32649,32212,8},
    [325]={32657,32209,8}, [326]={32660,32209,8}, [327]={32663,32209,8}, [328]={32661,32200,8}, [329]={32666,32200,8}, [330]={32665,32199,8},
    [331]={32660,32236,7,1}, [332]={32908,32126,6,1}, [333]={32929,32125,6,1}, [334]={32958,32119,6,1}, [335]={32987,32109,6,1}, [336]={32979,32096,6,1},
    [337]={32921,32134,6}, [338]={32942,32126,6}, [339]={32948,32126,6}, [340]={32897,32107,6}, [341]={32898,32077,6}, [342]={32897,32069,6},
    [343]={32898,32042,6}, [344]={32894,32056,6}, [345]={32894,32055,6}, [346]={32902,32056,6}, [347]={32902,32055,6}, [348]={32918,32052,6},
    [349]={32915,32037,6}, [350]={32936,32090,6}, [351]={32918,32094,7}, [352]={32914,32094,7}, [353]={32911,32100,7}, [354]={32906,32099,7},
    [355]={32906,32096,7}, [356]={32906,32092,7}, [357]={32910,32091,7}, [358]={32903,32095,6}, [359]={32904,32096,6}, [360]={32907,32095,6},
    [361]={32909,32096,6}, [362]={32911,32095,6}, [363]={32914,32096,6}, [364]={32915,32095,6}, [365]={32918,32095,6}, [366]={32918,32095,5},
    [367]={32915,32095,5}, [368]={32914,32096,5}, [369]={32911,32095,5}, [370]={32909,32096,5}, [371]={32907,32095,5}, [372]={32904,32096,5},
    [373]={32903,32095,5}, [374]={32918,32095,4}, [375]={32914,32096,4}, [376]={32911,32095,4}, [377]={32906,32095,4}, [378]={32929,32096,6},
    [379]={32967,32096,6}, [380]={32972,32096,6}, [381]={32975,32072,6}, [382]={32979,32072,6}, [383]={32998,32109,6}, [384]={32998,32088,6},
    [385]={32998,32084,6}, [386]={32997,32077,6}, [387]={32981,32059,6}, [388]={32926,32037,6}, [389]={32932,32051,6}, [390]={32944,32053,6},
    [391]={32950,32052,6}, [392]={32960,32052,6}, [393]={32964,32053,6}, [394]={32993,32052,6}, [395]={33004,32052,6}, [396]={32698,31773,7,1},
    [397]={32547,31666,7,1}, [398]={32643,31691,7}, [399]={32646,31676,7}, [400]={32643,31657,7}, [401]={32626,31656,7}, [402]={32652,31668,7},
    [403]={32652,31656,7}, [404]={32677,31678,7}, [405]={32690,31647,7}, [406]={32712,31665,7}, [407]={32626,31657,7}, [408]={32714,31643,7,1},
    [409]={32658,31583,7,1}, [410]={32660,31641,7}, [411]={32663,31641,7}, [412]={32662,31636,7}, [413]={32659,31641,6}, [414]={32662,31642,6},
    [415]={32662,31638,6}, [416]={32662,31635,6}, [417]={32659,31641,5}, [418]={32662,31642,5}, [419]={32662,31638,5}, [420]={32662,31635,5},
    [421]={32660,31641,4}, [422]={32662,31639,4}, [423]={32664,31639,4}, [424]={32664,31639,4}, [425]={32648,31602,7}, [426]={32681,31592,7},
    [427]={32693,31605,7}, [428]={32717,31621,7}, [429]={32636,31689,6}, [430]={32640,31689,6}, [431]={32644,31676,6}, [432]={32644,31672,6},
    [433]={32656,31654,6}, [434]={32642,31661,6}, [435]={32642,31657,6}, [436]={32628,31654,6}, [437]={32624,31654,6}, [438]={32626,31656,6},
    [439]={32688,31642,6}, [440]={32681,31675,6}, [441]={32713,31665,6}, [442]={32647,31603,6}, [443]={32647,31599,6}, [444]={32668,31612,6},
    [445]={32671,31612,6}, [446]={32676,31592,6}, [447]={32691,31592,6}, [448]={32695,31592,6}, [449]={32690,31600,6}, [450]={32688,31614,6},
    [451]={32717,31621,6}, [452]={32654,31672,8}, [453]={32656,31672,8}, [454]={32654,31676,8}, [455]={32656,31676,8}, [456]={32654,31664,9},
    [457]={32656,31664,9}, [458]={32654,31668,9}, [459]={32656,31668,9}, [460]={32654,31672,9}, [461]={32656,31672,9}, [462]={32654,31676,9},
    [463]={32656,31676,9}, [464]={32654,31664,10}, [465]={32656,31664,10}, [466]={32654,31668,10}, [467]={32656,31668,10}, [468]={32654,31672,10},
    [469]={32656,31672,10}, [470]={32654,31676,10}, [471]={32656,31676,10}, [472]={32593,32759,7}, [473]={32601,32761,7}, [474]={32612,32739,7},
    [475]={32616,32752,7}, [476]={32616,32758,7}, [477]={32630,32757,7}, [478]={32638,32750,7}, [479]={32553,32799,6}, [480]={32550,32803,6},
    [481]={32561,32805,6}, [482]={32556,32814,6}, [483]={32571,32794,6}, [484]={32571,32787,6}, [485]={32579,32788,6}, [486]={32592,32792,6},
    [487]={32605,32793,6}, [488]={32618,32787,6}, [489]={32629,32784,6}, [490]={32642,32784,6}, [491]={32653,32782,6}, [492]={32664,32773,6},
    [493]={32672,32774,6}, [494]={32681,32770,6}, [495]={32674,32783,6}, [496]={32664,32786,6}, [497]={32574,32795,7}, [498]={32622,32796,7},
    [499]={32645,32789,7}, [500]={32568,32775,6}, [501]={32577,32766,6}, [502]={32586,32773,6}, [503]={32598,32773,6}, [504]={32618,32773,6},
    [505]={32627,32773,6}, [506]={32634,32773,6}, [507]={32647,32769,6}, [508]={32662,32752,6}, [509]={32673,32746,6}, [510]={32680,32745,6},
    [511]={32674,32757,6}, [512]={32680,32756,6}, [513]={32690,32757,6}, [514]={32556,32767,6,1}, [515]={32664,32791,7,1}, [516]={32747,32697,7,1},
    [517]={33205,31794,7}, [518]={33205,31801,7}, [519]={33205,31808,7}, [520]={33170,31817,5}, [521]={33170,31812,5}, [522]={33169,31812,5},
    [523]={33169,31807,5}, [524]={33170,31807,5}, [525]={33170,31802,5}, [526]={33169,31802,5}, [527]={33170,31817,4}, [528]={33170,31812,4},
    [529]={33169,31812,4}, [530]={33169,31807,4}, [531]={33170,31807,4}, [532]={33170,31802,4}, [533]={33169,31802,4}, [534]={33166,31794,4},
    [535]={33166,31789,4}, [536]={33204,31790,8}, [537]={33204,31791,8}, [538]={33208,31791,8}, [539]={33212,31791,8}, [540]={33212,31790,8},
    [541]={33216,31790,8}, [542]={33216,31791,8}, [543]={33220,31791,8}, [544]={33220,31790,8}, [545]={33167,31835,7}, [546]={33154,31798,7},
    [547]={33150,31797,7}, [548]={33155,31791,7}, [549]={33148,31784,7}, [550]={33189,31844,7}, [551]={33189,31845,7}, [552]={33183,31845,7},
    [553]={33183,31844,7}, [554]={33179,31844,7}, [555]={33179,31845,7}, [556]={33175,31845,7}, [557]={33175,31844,7}, [558]={33189,31844,6},
    [559]={33189,31845,6}, [560]={33183,31845,6}, [561]={33183,31844,6}, [562]={33179,31844,6}, [563]={33179,31845,6}, [564]={33175,31845,6},
    [565]={33175,31844,6}, [566]={33189,31844,5}, [567]={33189,31845,5}, [568]={33183,31845,5}, [569]={33183,31844,5}, [570]={33179,31844,5},
    [571]={33179,31845,5}, [572]={33175,31845,5}, [573]={33175,31844,5}, [574]={33187,31841,8}, [575]={33183,31841,8}, [576]={33203,31841,7},
    [577]={33210,31841,7}, [578]={33201,31848,7}, [579]={33208,31848,7}, [580]={33215,31848,7}, [581]={33214,31864,7}, [582]={33207,31864,7},
    [583]={33200,31864,7}, [584]={33191,31864,7}, [585]={33191,31864,6}, [586]={33230,31801,7}, [587]={33228,31810,7}, [588]={33225,31817,7},
    [589]={33237,31821,7}, [590]={33238,31831,7}, [591]={33225,31841,7}, [592]={33228,31843,6}, [593]={33231,31847,7}, [594]={33231,31854,7},
    [595]={33228,31854,7}, [596]={33228,31850,6}, [597]={33228,31859,7}, [598]={33228,31857,6}, [599]={33231,31861,7}, [600]={33233,31817,6},
    [601]={33233,31817,6}, [602]={33233,31814,6}, [603]={33221,31874,7,1}, [604]={33226,31876,7,1}, [605]={33230,31889,7,1}, [606]={33245,31890,7},
    [607]={33271,31825,6,1}, [608]={33254,31840,8}, [609]={33282,31832,8}, [610]={33282,31832,7}, [611]={33282,31832,5}, [612]={33282,31832,4},
    [613]={33282,31832,3}, [614]={33287,31765,7}, [615]={33311,31774,6}, [616]={33305,31767,6}, [617]={33302,31759,6}, [618]={33326,31771,6},
    [619]={33326,31766,6}, [620]={33313,31753,7}, [621]={33318,31753,7}, [622]={33324,31755,7}, [623]={33299,31781,7}, [624]={33299,31782,7},
    [625]={33294,31782,7}, [626]={33294,31781,7}, [627]={33290,31781,7}, [628]={33290,31782,7}, [629]={33297,31781,6}, [630]={33297,31782,6},
    [631]={33294,31782,6}, [632]={33294,31781,6}, [633]={33290,31781,6}, [634]={33290,31782,6}, [635]={33333,31760,7,1}, [636]={33311,31965,7},
    [637]={33315,31965,7}, [638]={33320,31965,7}, [639]={33320,31966,7}, [640]={33315,31966,7}, [641]={33311,31966,7}, [642]={33311,31965,6},
    [643]={33315,31965,6}, [644]={33318,31965,6}, [645]={33318,31966,6}, [646]={33315,31966,6}, [647]={33311,31966,6}, [648]={33302,31963,7},
    [649]={33297,31968,7}, [650]={33304,31978,7}, [651]={33292,31982,7}, [652]={33278,31980,7}, [653]={33287,31988,7}, [654]={33287,31994,7},
    [655]={33287,32000,7}, [656]={33288,32013,7}, [657]={33286,32012,7}, [658]={33288,32013,6}, [659]={33286,32012,6}, [660]={33294,32005,7},
    [661]={33305,32005,7}, [662]={33297,31986,7,1}, [663]={33099,32857,7}, [664]={33121,32861,7}, [665]={33109,32822,5}, [666]={33114,32821,6},
    [667]={33109,32811,7}, [668]={33109,32826,7}, [669]={33107,32840,5}, [670]={33103,32837,6}, [671]={33104,32837,6}, [672]={33103,32843,6},
    [673]={33104,32843,6}, [674]={33105,32840,7}, [675]={33104,32841,7}, [676]={33105,32841,7}, [677]={33128,32811,7}, [678]={33132,32811,7},
    [679]={33128,32819,7}, [680]={33132,32819,7}, [681]={33199,32831,5}, [682]={33195,32836,6}, [683]={33187,32830,7}, [684]={33199,32838,7},
    [685]={33192,32838,7}, [686]={33213,32853,5}, [687]={33222,32851,6}, [688]={33217,32858,6}, [689]={33209,32849,7}, [690]={33220,32845,7},
    [691]={33213,32860,7}, [692]={33220,32860,7}, [693]={33193,32871,5}, [694]={33195,32865,6}, [695]={33203,32869,6}, [696]={33195,32877,6},
    [697]={33200,32877,6}, [698]={33189,32867,7}, [699]={33201,32863,7}, [700]={33189,32875,7}, [701]={33175,32853,5}, [702]={33169,32855,6},
    [703]={33181,32855,6}, [704]={33173,32863,6}, [705]={33181,32860,6}, [706]={33172,32849,7}, [707]={33179,32849,7}, [708]={33167,32861,7},
    [709]={33180,32865,7}, [710]={33174,32843,7,1}, [711]={33076,32816,6}, [712]={33073,32820,7}, [713]={33072,32830,7}, [714]={33072,32843,7},
    [715]={33089,32805,5}, [716]={33088,32797,6}, [717]={33095,32799,7}, [718]={33089,32808,7}, [719]={33111,32797,5}, [720]={33108,32802,6},
    [721]={33101,32794,7}, [722]={33115,32794,7}, [723]={33105,32804,7}, [724]={33111,32804,7}, [725]={33131,32793,5}, [726]={33123,32794,6},
    [727]={33121,32790,7}, [728]={33131,32786,7}, [729]={33126,32799,7}, [730]={33131,32799,7}, [731]={33088,32827,7,1}, [732]={33084,32840,7},
    [733]={33084,32841,7}, [734]={33084,32841,7}, [735]={33083,32841,7}, [736]={33077,32865,5}, [737]={33070,32858,6}, [738]={33083,32858,6},
    [739]={33070,32863,6}, [740]={33083,32863,6}, [741]={33076,32865,7}, [742]={33076,32860,7}, [743]={33077,32858,7}, [744]={33078,32860,7},
    [745]={33078,32865,7}, [746]={33116,32781,7}, [747]={33137,32777,7}, [748]={33146,32778,7}, [749]={33159,32778,7}, [750]={33177,32778,7},
    [751]={33153,32792,5}, [752]={33150,32785,6}, [753]={33143,32794,6}, [754]={33141,32787,7}, [755]={33157,32788,7}, [756]={33146,32799,7},
    [757]={33153,32799,7}, [758]={33170,32789,6}, [759]={33164,32791,7}, [760]={33176,32791,7}, [761]={33170,32799,7}, [762]={33187,32785,6},
    [763]={33181,32787,7}, [764]={33193,32787,7}, [765]={33185,32795,7}, [766]={33190,32795,7}, [767]={33210,32793,6}, [768]={33200,32790,7},
    [769]={33212,32790,7}, [770]={33207,32798,7}, [771]={33188,32812,5}, [772]={33183,32811,6}, [773]={33193,32811,6}, [774]={33181,32806,7},
    [775]={33195,32806,7}, [776]={33189,32816,7}, [777]={33208,32816,7,1}, [778]={33219,32800,7}, [779]={33227,32813,6}, [780]={33223,32817,7},
    [781]={33241,32820,6}, [782]={33233,32819,7}, [783]={33234,32831,6}, [784]={33229,32832,7}, [785]={33239,32832,7}, [786]={33236,32839,7},
    [787]={33217,32836,6,1}, [788]={33210,32413,7}, [789]={33202,32411,7}, [790]={33201,32414,7}, [791]={33202,32416,7}, [792]={33210,32414,7},
    [793]={33202,32411,6}, [794]={33201,32412,6}, [795]={33206,32416,6}, [796]={33206,32416,6}, [797]={33212,32436,7}, [798]={33207,32434,7},
    [799]={33204,32435,7}, [800]={33204,32438,7}, [801]={33205,32439,7}, [802]={33208,32439,7}, [803]={33212,32437,7}, [804]={33209,32434,6},
    [805]={33208,32434,6}, [806]={33205,32434,6}, [807]={33204,32435,6}, [808]={33204,32439,6}, [809]={33205,32439,6}, [810]={33209,32439,6},
    [811]={33209,32439,6}, [812]={33229,32442,7}, [813]={33227,32447,7}, [814]={33230,32449,7}, [815]={33232,32447,7}, [816]={33230,32442,7},
    [817]={33228,32445,6}, [818]={33227,32446,6}, [819]={33232,32449,6}, [820]={33232,32449,6}, [821]={33250,32424,7}, [822]={33244,32422,7},
    [823]={33241,32425,7}, [824]={33244,32427,7}, [825]={33250,32425,7}, [826]={33242,32422,6}, [827]={33241,32423,6}, [828]={33246,32427,6},
    [829]={33246,32427,6}, [830]={33256,32409,7}, [831]={33254,32403,7}, [832]={33256,32401,7}, [833]={33259,32403,7}, [834]={33257,32409,7},
    [835]={33255,32401,6}, [836]={33254,32402,6}, [837]={33259,32405,6}, [838]={33259,32405,6}, [839]={33273,32405,7}, [840]={33273,32406,7},
    [841]={33259,32424,7}, [842]={33265,32422,7}, [843]={33267,32425,7}, [844]={33265,32427,7}, [845]={33259,32425,7}, [846]={33263,32422,6},
    [847]={33262,32423,6}, [848]={33267,32427,6}, [849]={33267,32427,6}, [850]={33251,32442,7}, [851]={33249,32447,7}, [852]={33252,32449,7},
    [853]={33254,32447,7}, [854]={33252,32442,7}, [855]={33266,32453,7}, [856]={33228,32470,7,1}, [857]={33232,32470,7,1}, [858]={33250,32445,6},
    [859]={33249,32446,6}, [860]={33254,32449,6}, [861]={33254,32449,6},
}

local hAll = {}            -- every house of the current town / search (all pages)
local hYourText = ''
local hSelId = nil         -- id of the selected house (kept across refreshes)
local hStatusFilter = 'all'
local hNameQuery = ''      -- client-side 'Search house...' filter (house name substring)
local hSortMode = 'default'
local hFiltersBuilt = false
local hLoading = false     -- a full page walk is in progress
local hAmountFor = nil     -- house id the bid field was last pre-filled for
local hWalkEvent = nil     -- safety timer: a lost reply must not leave the tab stuck 'loading'
local hReloadQueued = false
local hReloadForce = false
local hExpectPage = nil    -- page number we are waiting for
local hCards = {}          -- house id -> card widget

local housesRender, housesSelect

-- Houses cache: key "<town>|<query>" -> {t = os.time(), list = {...}, your = text}. 60 s TTL.
local H_CACHE_TTL = 60
local H_BATCH = 5          -- parallel page requests per batch (server has no exhaust on !market houses)
local hCache = {}
local hTownNames = {}      -- town id -> town name (from the town list in every W reply)
local hFirstTown = nil     -- first real town in the town list ("All towns" was removed: it loaded every house and lagged)

-- never request town 0 ("all towns"): fall back to the first real town once the town list is known
local function hEnsureTown()
    if (not hTown or hTown == 0) and hFirstTown then hTown = hFirstTown end
end
local hWalk = nil          -- current page walk: {town=, query=, pages=n, got={[page]=rows}, pending={[page]=true}, next=p, your=}

local function hCacheKey(town, query) return tostring(town) .. '|' .. (query or '') end

function housesCacheClear()
    hCache = {}
end

local function hCacheGet(town, query)
    local e = hCache[hCacheKey(town, query)]
    if e and os.time() - e.t <= H_CACHE_TTL then return e end
    if e then hCache[hCacheKey(town, query)] = nil end
    return nil
end

local function hCopy(list)
    local out = {}
    for i, h in ipairs(list) do out[i] = h end
    return out
end

-- cached list for (town, query), or filtered out of a cached "All towns" list for the same query
local function hCacheLookup(town, query)
    local e = hCacheGet(town, query)
    if e then return hCopy(e.list), e.your end
    if town ~= 0 then
        local all = hCacheGet(0, query)
        local name = hTownNames[town]
        if all and name then
            local sub = {}
            for _, h in ipairs(all.list) do
                if h.town == name then sub[#sub + 1] = h end
            end
            hCache[hCacheKey(town, query)] = {t = all.t, list = sub, your = all.your}
            return hCopy(sub), all.your
        end
    end
    return nil
end

local function hShowCached(list, your)
    hAll = list
    hLoading = false
    if your then
        hYourText = your
        if ui.hYour then ui.hYour:setText(hYourText) end
    end
    housesRender()
end

local function hArmTimeout()
    if hWalkEvent then removeEvent(hWalkEvent) end
    hWalkEvent = scheduleEvent(function()
        hWalkEvent = nil
        if hLoading then
            hLoading = false
            hWalk = nil
            hReloadQueued = false
            housesRender()
        end
    end, 5000)
end

local function hSend(page)
    local wk = hWalk
    if not wk then return end
    wk.pending[page] = true
    hArmTimeout()
    g_game.talk('!market houses ' .. page .. ' ' .. wk.town .. ' ' .. wk.query)
end

local function hStartWalk()
    hLoading = true
    hWalk = {town = hTown, query = hQuery, pages = nil, got = {}, pending = {}, next = 1, your = nil}
    hSend(0)
end

-- force = true: skip the cache (after a bid, explicit refresh)
function requestHouses(force)
    hEnsureTown()
    if force ~= true then
        local list, your = hCacheLookup(hTown, hQuery)
        if list then
            if hLoading then
                -- abandon a walk for another town/search; its late replies are dropped
                hLoading = false
                hWalk = nil
                hReloadQueued = false
                if hWalkEvent then removeEvent(hWalkEvent) hWalkEvent = nil end
            end
            hShowCached(list, your)
            return
        end
    end
    if hLoading then
        if hWalk and hWalk.town == hTown and hWalk.query == hQuery and force ~= true then return end
        hReloadQueued = true
        if force == true then hReloadForce = true end
        return
    end
    if force == true then hCache[hCacheKey(hTown, hQuery)] = nil end
    hStartWalk()
end

function housesSearchChanged()
    if not window or not ui.hSearch then return end
    if hEvent then removeEvent(hEvent) hEvent = nil end
    hEvent = scheduleEvent(function()
        hEvent = nil
        local q = ui.hSearch:getText() or ''
        if q ~= hQuery then
            hQuery = q
            hPage = 0
            requestHouses()
        end
    end, 300)
end

function housesNameSearchChanged()
    if not window then return end
    local e = window:recursiveGetChildById('hNameSearch')
    local q = e and (e:getText() or '') or ''
    if q ~= hNameQuery then
        hNameQuery = q
        housesRender()
    end
end

function housesTownChanged()
    if not window or not hTownsBuilt then return end
    local o = ui.hTown:getCurrentOption()
    local t = tonumber(o and o.data) or 0
    if t == 0 then t = hFirstTown or hTown end
    if not t or t == 0 then return end
    if t ~= hTown then
        hTown = t
        hPage = 0
        hSelId = nil
        requestHouses()
    end
end

function housesFilterChanged()
    if not window or not hFiltersBuilt then return end
    local st = ui.hStatus and ui.hStatus:getCurrentOption()
    local so = ui.hSort and ui.hSort:getCurrentOption()
    hStatusFilter = (st and st.data) or 'all'
    hSortMode = (so and so.data) or 'default'
    housesRender()
end

-- legacy paging buttons (hidden in the redesigned layout)
function housesPage(delta)
    local p = hPage + delta
    if p < 0 or p >= hPages then return end
    hPage = p
    requestHouses()
end

-- bank panel
local function bankAmountValue()
    local n = math.floor(tonumber(ui.bankAmount and ui.bankAmount:getText() or '') or 0)
    if n < 1 then setStatus(false, 'Enter an amount of gold.') return nil end
    return n
end

function bankDeposit()
    local n = bankAmountValue()
    if n then g_game.talk('!market bank deposit ' .. n) end
end

function bankDepositAll()
    g_game.talk('!market bank deposit all')
end

function bankWithdraw()
    local n = bankAmountValue()
    if n then g_game.talk('!market bank withdraw ' .. n) end
end

-- bank tab (top tab beside Bestiary)
local function bankTabAmountValue()
    local e = window and window:recursiveGetChildById('bankTabAmount')
    local n = math.floor(tonumber(e and e:getText() or '') or 0)
    if n < 1 then setStatus(false, 'Enter an amount of gold.') return nil end
    if n > 1000000000 then setStatus(false, 'Amount too large.') return nil end
    return n
end

function bankTabDeposit()
    local n = bankTabAmountValue()
    if n then g_game.talk('!market bank deposit ' .. n) end
end

function bankTabWithdraw()
    local n = bankTabAmountValue()
    if n then g_game.talk('!market bank withdraw ' .. n) end
end

-- buy Solo Coins: opens the Donate / Shop page on solorune.com
local BUY_COINS_URL = 'https://solorune.com/shop'
function buyCoins()
    g_platform.openUrl(BUY_COINS_URL)
end

function withdrawCoins()
    local n = math.floor(tonumber(ui.wAmount:getText()) or 0)
    if n < 1 then return setStatus(false, 'Enter how many Solo Coins to withdraw.') end
    g_game.talk('!store withdraw ' .. n)
end

function housesBid()
    if not hSel then return setStatus(false, 'Select a house first.') end
    local a = tonumber(ui.hAmount:getText()) or 0
    g_game.talk('!market housebid ' .. hSel.id .. ' ' .. a)
end

local function splitKeep(s, sep)
    local t, from = {}, 1
    while true do
        local i = s:find(sep, from, true)
        if not i then t[#t + 1] = s:sub(from) break end
        t[#t + 1] = s:sub(from, i - 1)
        from = i + 1
    end
    return t
end

local function hPos(h) return HOUSE_POS[tonumber(h.id) or -1] end

local function hStatusText(h)
    if h.status == 'A' then
        return 'Status: auctioned (highest bid ' .. fmt(h.last) .. ' gp by ' .. h.bidder .. ', ' .. timeLeft(h.endTs) .. ' left)', '#44e044'
    elseif h.status == 'F' then
        return 'Status: available (no bid yet)', '#44e044'
    end
    return 'Status: owned (' .. h.owner .. ')', '#d8b070'
end

local function hYouOwn(h)
    return h.status == 'O' and hYourText:find('Your house: ' .. h.name .. ' (', 1, true) == 1
end

local function hMarkSelected()
    for id, c in pairs(hCards) do
        if not c:isDestroyed() then c:setBorderColor(id == hSelId and '#ffffff' or '#141414') end
    end
end

housesSelect = function(h)
    if not window or not h then return end
    hSelId = h.id
    hMarkSelected()
    local p = hPos(h)
    local lines = {h.name .. '  (' .. h.town .. ')', 'Size: ' .. h.size .. ' sqm' .. ((p and p[4] == 1) and '   (Guildhall)' or '') .. '   Rent: ' .. fmt(h.rent) .. ' gp/month'}
    if h.status == 'A' then
        lines[#lines + 1] = 'Highest bid: ' .. fmt(h.last) .. ' gp by ' .. h.bidder
        lines[#lines + 1] = 'Time left: ' .. timeLeft(h.endTs)
        lines[#lines + 1] = 'Minimum bid: ' .. fmt(h.minBid) .. ' gp'
        lines[#lines + 1] = ''
        lines[#lines + 1] = 'Auction running - enter your bid and click Bid.'
        hSel = h
        if hAmountFor ~= h.id then ui.hAmount:setText(tostring(h.minBid)) hAmountFor = h.id end
    elseif h.status == 'F' then
        lines[#lines + 1] = 'Opening bid: ' .. fmt(h.minBid) .. ' gp'
        lines[#lines + 1] = ''
        lines[#lines + 1] = 'Available - enter a bid and click Bid to start the auction.'
        hSel = h
        if hAmountFor ~= h.id then ui.hAmount:setText(tostring(h.minBid)) hAmountFor = h.id end
    else
        lines[#lines + 1] = 'Owner: ' .. h.owner
        lines[#lines + 1] = ''
        lines[#lines + 1] = hYouOwn(h) and 'You own this house.' or ('Owned by ' .. h.owner .. '.')
        hSel = nil
    end
    ui.hSel:setText(table.concat(lines, '\n'))
    local title = window:recursiveGetChildById('hDetailTitle')
    if title then title:setText(h.status == 'O' and 'House Details' or 'Auction') end
end

local function hPassesStatus(h)
    if hStatusFilter == 'available' then return h.status ~= 'O' end
    if hStatusFilter == 'auction' then return h.status == 'A' end
    if hStatusFilter == 'free' then return h.status == 'F' end
    if hStatusFilter == 'owned' then return h.status == 'O' end
    return true
end

housesRender = function()
    if not window or not ui.hList then return end
    ui.hList:destroyChildren()
    hCards = {}
    local list = {}
    local nq = hNameQuery:lower()
    for _, h in ipairs(hAll) do
        if hPassesStatus(h) and (nq == '' or (h.name or ''):lower():find(nq, 1, true)) then list[#list + 1] = h end
    end
    if hSortMode == 'rent' then
        table.sort(list, function(a, b) if a.rent ~= b.rent then return a.rent < b.rent end return a.name < b.name end)
    elseif hSortMode == 'size' then
        table.sort(list, function(a, b) local sa, sb = tonumber(a.size) or 0, tonumber(b.size) or 0 if sa ~= sb then return sa > sb end return a.name < b.name end)
    elseif hSortMode == 'name' then
        table.sort(list, function(a, b) return a.name < b.name end)
    end
    local keep = nil
    for _, h in ipairs(list) do
        local c = g_ui.createWidget('HouseCard', ui.hList)
        c:getChildById('cardName'):setText(h.name)
        c:getChildById('cardInfo'):setText('Size: ' .. h.size .. ' sqm      Rent: ' .. fmt(h.rent) .. ' gp' .. ((hPos(h) and hPos(h)[4] == 1) and '      Guildhall' or ''))
        local st, col = hStatusText(h)
        local cs = c:getChildById('cardStatus')
        cs:setText(st)
        cs:setColor(col)
        c.houseData = h
        c.onClick = function() housesSelect(h) end
        hCards[h.id] = c
        if h.id == hSelId then keep = h end
    end
    if #list == 0 then
        textRow(ui.hList, hLoading and 'Loading houses...' or 'No houses match your filters.', '#d0d0d0')
    end
    local cnt = window:recursiveGetChildById('hCount')
    if cnt then cnt:setText(#list .. ' / ' .. #hAll .. ' houses' .. (hLoading and ' (loading)' or '')) end
    if keep then
        housesSelect(keep)
    elseif hSelId and not keep then
        hMarkSelected()
    end
    if not hSelId then
        hSel = nil
        ui.hSel:setText('Select a house to see its details and bid on it.')
    end
end

function onHouses(parts)
    local page, pages = tonumber(parts[2]) or 0, tonumber(parts[3]) or 1
    if not hTownsBuilt then
        local firstIdx, count = nil, 0
        for _, t in ipairs((parts[5] or ''):split(';')) do
            local id, name = t:match('^(%d+):(.*)$')
            local idn = tonumber(id)
            if idn and idn > 0 then
                ui.hTown:addOption(name, idn)
                hTownNames[idn] = name
                count = count + 1
                if not hFirstTown then hFirstTown = idn; firstIdx = count end
            end
        end
        if hFirstTown then
            hTownsBuilt = true
            if not hTown or hTown == 0 or not hTownNames[hTown] then hTown = hFirstTown end
            -- select the option that matches hTown (first real town by default)
            local idx = firstIdx
            local opts = ui.hTown.options
            if type(opts) == 'table' then
                for i, op in ipairs(opts) do
                    if tonumber(op.data) == hTown then idx = i break end
                end
            end
            ui.hTown:setCurrentIndex(idx or 1)
        end
    end
    for _, t in ipairs((parts[5] or ''):split(';')) do
        local id, name = t:match('^(%d+):(.*)$')
        if id then hTownNames[tonumber(id)] = name end
    end
    local wk = hWalk
    -- the very first request went out with town 0 (all towns) before the town list was known:
    -- drop that walk and reload only the first real town
    if wk and wk.town == 0 and hTown and hTown ~= 0 then
        hWalk = nil
        hLoading = false
        hReloadQueued = false
        if hWalkEvent then removeEvent(hWalkEvent) hWalkEvent = nil end
        requestHouses()
        return
    end
    if not hLoading or not wk or not wk.pending[page] then return end -- late / stale reply
    wk.pending[page] = nil
    wk.your = parts[6] or wk.your
    local rows = {}
    for i = 7, #parts do
        local f = splitKeep(parts[i], ';')
        if #f >= 11 then
            rows[#rows + 1] = {id = f[1], name = f[2], town = f[3], size = f[4], rent = tonumber(f[5]) or 0, status = f[6], owner = f[7], last = tonumber(f[8]) or 0, bidder = f[9], endTs = f[10], minBid = tonumber(f[11]) or 0}
        end
    end
    wk.got[page] = rows
    if page == 0 then
        wk.pages = pages
        hPages = pages
    end
    -- fill the pipeline: keep up to H_BATCH requests in flight
    if wk.pages then
        local inflight = 0
        for _ in pairs(wk.pending) do inflight = inflight + 1 end
        while inflight < H_BATCH and wk.next < wk.pages do
            hSend(wk.next)
            wk.next = wk.next + 1
            inflight = inflight + 1
        end
    end
    local complete = wk.pages ~= nil
    if complete then
        for p = 0, wk.pages - 1 do
            if not wk.got[p] then complete = false break end
        end
    end
    if not complete then
        hArmTimeout()
        -- progressive display of what has arrived so far (in page order)
        if wk.town == hTown and wk.query == hQuery then
            local partial = {}
            local p = 0
            while wk.got[p] do
                for _, h in ipairs(wk.got[p]) do partial[#partial + 1] = h end
                p = p + 1
            end
            hAll = partial
            housesRender()
        end
        return
    end
    local full = {}
    for p = 0, wk.pages - 1 do
        for _, h in ipairs(wk.got[p]) do full[#full + 1] = h end
    end
    hCache[hCacheKey(wk.town, wk.query)] = {t = os.time(), list = full, your = wk.your}
    hLoading = false
    hWalk = nil
    if hWalkEvent then removeEvent(hWalkEvent) hWalkEvent = nil end
    if hReloadQueued then
        hReloadQueued = false
        local f = hReloadForce
        hReloadForce = false
        if f then housesCacheClear() end
        requestHouses(f and true or false)
        return
    end
    if wk.town ~= hTown or wk.query ~= hQuery then
        requestHouses()
        return
    end
    hPage = 0
    hYourText = wk.your or ''
    ui.hYour:setText(hYourText)
    hAll = hCopy(full)
    housesRender()
end

function housesSetupFilters()
    if not window then return end
    ui.hStatus = window:recursiveGetChildById('hStatus')
    ui.hSort = window:recursiveGetChildById('hSort')
    if not ui.hStatus or not ui.hSort then return end
    ui.hStatus:addOption('All', 'all')
    ui.hStatus:addOption('Available', 'available')
    ui.hStatus:addOption('Auctioned (bid running)', 'auction')
    ui.hStatus:addOption('Owned', 'owned')
    ui.hStatus:setCurrentIndex(1)
    ui.hSort:addOption('Default order', 'default')
    ui.hSort:addOption('Sort by rent', 'rent')
    ui.hSort:addOption('Sort by size', 'size')
    ui.hSort:addOption('Sort by name', 'name')
    ui.hSort:setCurrentIndex(1)
    hFiltersBuilt = true
end

-- ===== Bestiary tab (server: "!bestiary panel" -> hidden "[Market] BX|..." messages) =====
local bData = {[1] = {}, [2] = {}, [3] = {}}
local bTier, bQuery, bEvent = 0, '', nil
local bDone, bTotal, bBonusExp, bBonusLoot, bEvery = 0, 0, 10, 10, 100
bFilterBuilt = false
local bNew = nil

-- star cards view (classic cyclopedia bestiary style): 'cats' = 3 star cards, 'tier' = creatures of one tier
local function bonusStr() return '+' .. bBonusExp .. '% exp, +' .. bBonusLoot .. '% loot' end
local bView = 'cats'
local bLoaded = false

function requestBestiary()
    g_game.talk('!bpanel')
end

local function bestiaryTierCounts(tier)
    local total, known, done = 0, 0, 0
    for _, m in ipairs(bData[tier] or {}) do
        total = total + 1
        if m.kills >= 1 then known = known + 1 end
        if m.kills >= m.goal then done = done + 1 end
    end
    return total, known, done
end

local function bestiaryUpdateCards()
    if not window then return end
    for tier = 1, 3 do
        local card = w('bCard' .. tier)
        if card then
            local icon = card:getChildById('cardIcon')
            if icon then icon:setImageSource('/modules/game_soloshop/bestiary_' .. tier .. 'star') end
            local total, known, done = bestiaryTierCounts(tier)
            local t, k, d = card:getChildById('cardTotal'), card:getChildById('cardKnown'), card:getChildById('cardDone')
            if bLoaded then
                if t then t:setText('Total: ' .. total) end
                if k then k:setText('Known: ' .. known) end
                if d then d:setText('Done: ' .. done) end
            else
                if t then t:setText('Total: -') end
                if k then k:setText('Known: -') end
                if d then d:setText('Done: -') end
            end
            card:setTooltip(tier .. ' Star: ' .. total .. ' creatures, ' .. known .. ' known, ' .. done .. ' completed')
        end
    end
    local info = w('bCatsInfo')
    if info then
        if bLoaded then
            info:setText('Completed ' .. bDone .. ' of ' .. bTotal .. '.  Each completed species: ' .. bonusStr() .. '.')
        else
            info:setText('Bestiary')
        end
    end
end

local function bestiaryApplyView()
    if not window then return end
    local cats, tv = w('bCats'), w('bTierView')
    if cats then cats:setVisible(bView == 'cats') end
    if tv then tv:setVisible(bView == 'tier') end
    local hint = w('bCatsHint')
    if hint then hint:setVisible(bView == 'cats') end
    local title = w('bTierTitle')
    if title and bTier >= 1 then title:setText(bTier .. ' Star Bestiary') end
end

function bestiaryOpenTier(tier)
    tier = tonumber(tier) or 1
    if tier < 1 or tier > 3 then tier = 1 end
    bTier = tier
    bView = 'tier'
    if ui.bSearch and (ui.bSearch:getText() or '') ~= '' then
        bQuery = ''
        ui.bSearch:setText('')
    end
    ui.bSel:setText('Select a monster to see its details.')
    bestiaryApplyView()
    bestiaryRender()
end

function bestiaryBack()
    bView = 'cats'
    bestiaryApplyView()
    bestiaryUpdateCards()
end

function bestiaryShowCategories()
    bView = 'cats'
    bestiaryApplyView()
    bestiaryUpdateCards()
end


local function bestiarySelect(m)
    if m.kills >= m.goal then
        ui.bSel:setText(m.name .. ' (' .. string.rep('*', m.tier) .. '): COMPLETED ' .. fmt(m.kills) .. ' kills. Active bonus: ' .. bonusStr() .. ' from ' .. m.name .. '. Next Elite ' .. m.name .. ' in ' .. m.nxt .. ' kills.')
    else
        ui.bSel:setText(m.name .. ' (' .. string.rep('*', m.tier) .. '): ' .. fmt(m.kills) .. ' / ' .. fmt(m.goal) .. ' kills, ' .. fmt(m.goal - m.kills) .. ' to complete (bonus: ' .. bonusStr() .. '). Next Elite in ' .. m.nxt .. ' kills.')
    end
end

-- Bestiary monster looks (from server monster XML): [lookType, head, body, legs, feet]
local BESTIARY_LOOKS = {
    ['amazon'] = {137, 113, 120, 95, 115}, ['ancient scarab'] = {79}, ['assassin'] = {129, 95, 95, 95, 95},
    ['badger'] = {105}, ['bandit'] = {129, 58, 40, 24, 95}, ['banshee'] = {78},
    ['bat'] = {122}, ['bear'] = {16}, ['behemoth'] = {55},
    ['beholder'] = {17}, ['black knight'] = {131, 95, 95, 95, 95}, ['blue djinn'] = {80},
    ['bonebeast'] = {101}, ['bug'] = {45}, ['carniphila'] = {120},
    ['cave rat'] = {56}, ['centipede'] = {124}, ['cobra'] = {81},
    ['crab'] = {112}, ['crocodile'] = {119}, ['crypt shambler'] = {100},
    ['cyclops'] = {22}, ['dark monk'] = {225}, ['demon'] = {35},
    ['demon skeleton'] = {37}, ['dragon'] = {34}, ['dragon lord'] = {39},
    ['dwarf'] = {69}, ['dwarf geomancer'] = {66}, ['dwarf guard'] = {70},
    ['dwarf soldier'] = {71}, ['dworc fleshhunter'] = {215}, ['dworc venomsniper'] = {216},
    ['dworc voodoomaster'] = {214}, ['efreet'] = {103}, ['elder beholder'] = {108},
    ['elephant'] = {211}, ['elf'] = {62}, ['elf arcanist'] = {63},
    ['elf scout'] = {64}, ['fire devil'] = {40}, ['fire elemental'] = {49},
    ['frost troll'] = {53}, ['gargoyle'] = {95}, ['gazer'] = {109},
    ['ghost'] = {48}, ['ghoul'] = {18}, ['giant spider'] = {38},
    ['goblin'] = {61}, ['green djinn'] = {51}, ['hero'] = {73},
    ['hunter'] = {129, 95, 116, 120, 115}, ['hyaena'] = {94}, ['hydra'] = {121},
    ['kongra'] = {116}, ['larva'] = {82}, ['lich'] = {99},
    ['lion'] = {41}, ['lizard sentinel'] = {114}, ['lizard snakecharmer'] = {115},
    ['lizard templar'] = {113}, ['marid'] = {104}, ['merlkin'] = {117},
    ['minotaur'] = {25}, ['minotaur archer'] = {24}, ['minotaur guard'] = {29},
    ['minotaur mage'] = {23}, ['monk'] = {57}, ['mummy'] = {65},
    ['necromancer'] = {9}, ['orc'] = {5}, ['orc berserker'] = {8},
    ['orc leader'] = {59}, ['orc rider'] = {4}, ['orc shaman'] = {6},
    ['orc spearman'] = {50}, ['orc warlord'] = {2}, ['orc warrior'] = {7},
    ['panda'] = {123}, ['poison spider'] = {36}, ['polar bear'] = {42},
    ['priestess'] = {58}, ['rat'] = {21}, ['rotworm'] = {26},
    ['scarab'] = {83}, ['scorpion'] = {43}, ['sibang'] = {118},
    ['skeleton'] = {33}, ['skunk'] = {106}, ['slime'] = {19},
    ['smuggler'] = {134, 95, 0, 113, 115}, ['snake'] = {28}, ['spider'] = {30},
    ['spit nettle'] = {221}, ['stalker'] = {128, 97, 116, 95, 95}, ['stone golem'] = {67},
    ['swamp troll'] = {76}, ['tarantula'] = {219}, ['terror bird'] = {218},
    ['tiger'] = {125}, ['troll'] = {15}, ['valkyrie'] = {139, 113, 38, 76, 96},
    ['vampire'] = {68}, ['war wolf'] = {3}, ['warlock'] = {130, 0, 52, 128, 95},
    ['wasp'] = {44}, ['wild warrior'] = {131, 38, 38, 38, 38}, ['winter wolf'] = {52},
    ['witch'] = {54}, ['wolf'] = {27},
}

local function bestiaryOutfitWidget(card, name)
    local frame = card:getChildById('frame')
    local cw = frame and frame:getChildById('creature')
    if not cw then return end
    local look = BESTIARY_LOOKS[(name or ''):lower()]
    if not look then cw:setVisible(false) return end
    cw:setVisible(true)
    pcall(function()
        cw:setOutfit({type = look[1], head = look[2] or 0, body = look[3] or 0, legs = look[4] or 0, feet = look[5] or 0, addons = 0})
        local c = cw:getCreature()
        if c then c:setDirection(2) end
    end)
end

local function bestiarySetBar(card, pct)
    local track = card:getChildById('track')
    local fill = track and track:getChildById('fill')
    if not fill then return end
    local function apply()
        if fill:isDestroyed() then return end
        local w = math.max(0, track:getWidth() - 2)
        fill:setWidth(math.floor(w * pct / 100 + 0.5))
    end
    apply()
    addEvent(apply)
end

local function bestiaryCard(line, side, m)
    local card = g_ui.createWidget('BestiaryBattleCard', line)
    if side == 'left' then
        card:addAnchor(AnchorLeft, 'parent', AnchorLeft)
        card:addAnchor(AnchorRight, 'parent', AnchorHorizontalCenter)
        card:setMarginRight(2)
    else
        card:addAnchor(AnchorLeft, 'parent', AnchorHorizontalCenter)
        card:addAnchor(AnchorRight, 'parent', AnchorRight)
        card:setMarginLeft(2)
    end
    local done = m.kills >= m.goal
    local pct = math.min(100, math.floor(m.kills * 100 / math.max(1, m.goal)))
    local nameL = card:getChildById('name')
    local countL = card:getChildById('count')
    nameL:setText(m.name)
    nameL:setColor(done and '#ffd866' or '#e8e8e8')
    local shown = math.min(m.kills, m.goal)
    countL:setText(fmt(shown) .. ' / ' .. fmt(m.goal) .. (done and ' Done' or ''))
    countL:setColor(done and '#ffd866' or '#c8c8c8')
    local fill = card:getChildById('track'):getChildById('fill')
    fill:setBackgroundColor(done and '#f0c030' or '#44e044')
    bestiarySetBar(card, pct)
    bestiaryOutfitWidget(card, m.name)
    card.onFocusChange = function(self, focused) if focused then bestiarySelect(m) end end
    card.onClick = function() card:focus() end
    local tip = m.name .. ': ' .. fmt(m.kills) .. ' / ' .. fmt(m.goal) .. ' kills (' .. pct .. '%)'
    if done then tip = tip .. ' - COMPLETED. ' .. bonusStr() else tip = tip .. ' - ' .. fmt(m.goal - m.kills) .. ' left. Next Elite in ' .. tostring(m.nxt) .. ' kills' end
    card:setTooltip(tip)
    return card
end


function bestiaryRender()
    if not window or not ui.bList then return end
    ui.bList:destroyChildren()
    local q = bQuery:lower()
    local shown = 0
    local function addLines(rows)
        for i = 1, #rows, 2 do
            local line = g_ui.createWidget('BestiaryBattleLine', ui.bList)
            bestiaryCard(line, 'left', rows[i])
            if rows[i + 1] then bestiaryCard(line, 'right', rows[i + 1]) end
        end
    end
    for tier = 1, 3 do
        if bTier == 0 or bTier == tier then
            local rows = {}
            for _, m in ipairs(bData[tier]) do
                if q == '' or m.name:lower():find(q, 1, true) then rows[#rows + 1] = m end
            end
            -- highest progress first; ties: more kills first, then name A-Z
            table.sort(rows, function(a, b)
                local pa = math.min(1, a.kills / math.max(1, a.goal))
                local pb = math.min(1, b.kills / math.max(1, b.goal))
                if pa ~= pb then return pa > pb end
                if a.kills ~= b.kills then return a.kills > b.kills end
                return a.name:lower() < b.name:lower()
            end)
            if #rows > 0 then
                if bTier == 0 then
                    local h = textRow(ui.bList, '== ' .. string.rep('*', tier) .. '  ' .. tier .. ' star' .. (tier > 1 and 's' or '') .. '  (' .. #rows .. ') ==', '#80c0ff')
                    h:setFocusable(false)
                end
                shown = shown + #rows
                addLines(rows)
            end
        end
    end
    if shown == 0 then textRow(ui.bList, 'No monsters match your search.', '#808080') end
    if bTier >= 1 and bTier <= 3 then
        local total, known, done = bestiaryTierCounts(bTier)
        ui.bCount:setText(shown .. ' shown  |  Total: ' .. total .. '  Known: ' .. known .. '  Done: ' .. done)
    else
        ui.bCount:setText(shown .. ' shown')
    end
end

function onBestiary(parts)
    local k = parts[2]
    if k == 'BEGIN' then
        bNew = {[1] = {}, [2] = {}, [3] = {}}
        bDone, bTotal = tonumber(parts[3]) or 0, tonumber(parts[4]) or 0
        bBonusExp, bBonusLoot, bEvery = tonumber(parts[5]) or 10, tonumber(parts[6]) or 10, tonumber(parts[7]) or 100
        ui.bInfo:setText('Completed ' .. bDone .. ' of ' .. bTotal .. '.  Each completed species: ' .. bonusStr() .. '.')
    elseif k == 'T' and bNew then
        local tier = tonumber(parts[3]) or 1
        for _, f in ipairs((parts[4] or ''):split(',')) do
            local p = f:split(';')
            if #p >= 4 then
                table.insert(bNew[tier], {name = p[1], kills = tonumber(p[2]) or 0, goal = tonumber(p[3]) or 1, nxt = tonumber(p[4]) or 0, tier = tier})
            end
        end
    elseif k == 'END' and bNew then
        bData = bNew
        bNew = nil
        bLoaded = true
        bestiaryUpdateCards()
        bestiaryRender()
    end
end

function bestiarySearchChanged()
    if not window or not ui.bSearch then return end
    if bEvent then removeEvent(bEvent) bEvent = nil end
    bEvent = scheduleEvent(function()
        bEvent = nil
        local q = ui.bSearch:getText() or ''
        if q ~= bQuery then
            bQuery = q
            bestiaryRender()
        end
    end, 200)
end

function bestiaryFilterChanged()
    if not window or not bFilterBuilt then return end
    local o = ui.bFilter:getCurrentOption()
    local t = o and o.data or 0
    if t ~= bTier then
        bTier = t
        bestiaryRender()
    end
end


-- ===== drag & drop onto the sell-offer area (t113u) =====
local pendingDropAmount = nil

local function onSellDrop(self, draggedWidget, mousePos)
    local item = draggedWidget and draggedWidget.currentDragThing
    if not item or not item.isItem or not item:isItem() then return false end
    local pos = item:getPosition()
    if not pos or pos.x ~= 65535 then
        setStatus(false, 'Drag the item from your inventory or an open backpack.')
        return true
    end
    local count = item:getCount() or 1
    pendingDropAmount = (item:getId() ~= 2854 and count > 1) and count or 1
    g_game.talk('!market drop ' .. item:getId() .. ' ' .. pos.y .. ' ' .. pos.z)
    return true
end

local function setupSellDrop()
    local dz = w('sellDrop')
    if not dz then return end
    ui.sellDrop = dz
    dz.onDrop = onSellDrop
    for _, c in ipairs(dz:getChildren()) do c.onDrop = onSellDrop end
    for _, id in ipairs({'sellList', 'sellTitle'}) do
        if ui[id] then ui[id].onDrop = onSellDrop end
    end
end

function showTab(name)
    tab = name
    ui.storePanel:setVisible(name == 'store')
    ui.marketPanel:setVisible(name == 'market')
    ui.housesPanel:setVisible(name == 'houses')
    ui.bestiaryPanel:setVisible(name == 'bestiary')
    ui.bankTabPanel:setVisible(name == 'bank')
    ui.storeTab:setOn(name == 'store')
    ui.marketTab:setOn(name == 'market')
    ui.housesTab:setOn(name == 'houses')
    ui.bestiaryTab:setOn(name == 'bestiary')
    ui.bankTab:setOn(name == 'bank')
    if name == 'store' then g_game.talk('!store')
    elseif name == 'houses' then g_game.talk('!market'); requestHouses()
    elseif name == 'bestiary' then bestiaryShowCategories(); g_game.talk('!market'); requestBestiary()
    elseif name == 'bank' then g_game.talk('!market bank info')
    else showSub(sub) end
end

function showSub(name)
    sub = name
    ui.browsePanel:setVisible(name == 'browse')
    ui.myPanel:setVisible(name == 'my')
    ui.historyPanel:setVisible(name == 'history')
    if name == 'browse' then g_game.talk('!market items')
    elseif name == 'my' then g_game.talk('!market my')
    else g_game.talk('!market history') end
end

function search()
    local q = ui.searchEdit:getText()
    if q == '' then return listItems() end
    g_game.talk('!market search ' .. q)
end

function listItems() g_game.talk('!market items') end

-- t115u: search as you type (debounced)
local searchEvent = nil
function searchChanged()
    if not window or not ui.searchEdit then return end
    if searchEvent then removeEvent(searchEvent) searchEvent = nil end
    searchEvent = scheduleEvent(function()
        searchEvent = nil
        if window and ui.searchEdit then search() end
    end, 300)
end

local picker = nil
function closePicker()
    if picker then picker:destroy() picker = nil end
end

function openPicker(items)
    closePicker()
    picker = g_ui.createWidget('MainWindow', g_ui.getRootWidget())
    picker:setId('marketPicker')
    picker:setText('Select an item you have')
    picker:setSize({width = 360, height = 380})
    local list = g_ui.createWidget('TextList', picker)
    list:setId('pickList')
    list:addAnchor(AnchorTop, 'parent', AnchorTop)
    list:addAnchor(AnchorLeft, 'parent', AnchorLeft)
    list:addAnchor(AnchorRight, 'parent', AnchorRight)
    list:addAnchor(AnchorBottom, 'parent', AnchorBottom)
    list:setMarginBottom(30)
    local close = g_ui.createWidget('Button', picker)
    close:setText('Close')
    close:setWidth(80)
    close:addAnchor(AnchorBottom, 'parent', AnchorBottom)
    close:addAnchor(AnchorRight, 'parent', AnchorRight)
    close.onClick = closePicker
    if #items == 0 then
        textRow(list, 'You have no sellable items in your depot or inventory.', '#a0a0a0')
    end
    for _, f in ipairs(items) do
        local id = tonumber(f[1])
        local r = row(list, id, fmt(f[3]) .. 'x  ' .. f[2], 'Select', function()
            selected = id
            g_game.talk('!market item ' .. id)
            closePicker()
        end)
        r.onClick = function()
            selected = id
            g_game.talk('!market item ' .. id)
            closePicker()
        end
    end
    picker:raise()
    picker:focus()
end

function pickOwned()
    g_game.talk('!market owned')
end

function acceptSelected()
    if not selOffer then return setStatus(false, 'Select an offer first.') end
    local a = tonumber(ui.amountEdit:getText()) or 0
    g_game.talk('!market accept ' .. selOffer.id .. ' ' .. a)
end

function createOffer(kind)
    if not selected then return setStatus(false, 'Select an item first.') end
    local a = tonumber(ui.amountEdit:getText()) or 0
    local p = tonumber(ui.priceEdit:getText()) or 0
    g_game.talk('!market ' .. kind .. ' ' .. selected .. ' ' .. a .. ' ' .. p)
end

function show(which)
    if not window then return end
    window:show()
    window:raise()
    window:focus()
    showTab(which or tab)
end

function toggle()
    if window and window:isVisible() then hide() else show() end
end

function hide()
    closePicker()
    if window then window:hide() end
end

-- Bank NPCs: when a banker greets this player, open Store, Market & More on the Bank tab.
-- Greeting replies are sent only to the addressed player (TALKTYPE_SAY, or the NPC channel).
-- Ferks replies without the player's name, so that also requires a recent greeting by this player.
-- Jewellers (Tesha, Briasol, Tezila) only trade and do not open the Bank tab.
local BANK_GREET_WORDS = { hi = true, hello = true, hiho = true }
local BANK_GREET_WINDOW_MS = 5000
local lastBankGreetAt = nil

local function bankLocalName()
    local lp = g_game.getLocalPlayer()
    if lp then return lp:getName() end
    return g_game.getCharacterName()
end

local function bankNorm(text)
    text = tostring(text or ''):gsub('^%s+', ''):gsub('%s+$', ''):lower()
    return (text:gsub('%s+', ' '))
end

-- returns true if the reply is this banker's greeting to this player, 'recent' if it also needs a recent greeting
local function bankGreetingReply(npc, msg, me)
    local n = me:lower()
    if npc == 'ebenizer' then
        return msg == 'yes? what may i do for you, ' .. n .. '?'
    elseif npc == 'eva' or npc == 'suzy' then
        return msg == 'welcome ' .. n .. '! what can i do for you?'
    elseif npc == 'muzir' then
        return msg == "welcome " .. n .. "! daraman's blessings."
    elseif npc == 'rokyn' then
        return msg == 'hiho, hiho, ' .. n .. '! what can i do for you?'
    elseif npc == 'ferks' then
        if msg == 'a good day to you.' then return 'recent' end
    end
    return false
end

function onTalkBankNpc(name, level, mode, message, channelId, creaturePos)
    if type(name) ~= 'string' or type(message) ~= 'string' or not window then return end
    local me = bankLocalName()
    if not me or me == '' then return end
    if name:lower() == me:lower() then
        if (mode == MessageModes.Say or mode == MessageModes.NpcTo) and BANK_GREET_WORDS[bankNorm(message)] then
            lastBankGreetAt = g_clock.millis()
        end
        return
    end
    if mode ~= MessageModes.Say and mode ~= MessageModes.NpcFrom and mode ~= MessageModes.NpcFromStartBlock then return end
    local npc = name:lower()
    if npc ~= 'suzy' and npc ~= 'eva' and npc ~= 'ebenizer' and npc ~= 'rokyn' and npc ~= 'muzir' and npc ~= 'ferks' then return end
    local hit = bankGreetingReply(npc, bankNorm(message), me)
    if not hit then return end
    if hit == 'recent' then
        if not lastBankGreetAt or g_clock.millis() - lastBankGreetAt > BANK_GREET_WINDOW_MS then return end
    end
    lastBankGreetAt = nil
    show('bank')
end

function init()
    window = g_ui.displayUI('soloshop')
    for _, id in ipairs({'storeTab', 'marketTab', 'balance', 'storePanel', 'storeList', 'marketPanel', 'browsePanel', 'myPanel', 'historyPanel', 'itemList', 'searchEdit', 'selItem', 'selName', 'selOwn', 'sellList', 'buyList', 'amountEdit', 'priceEdit', 'feeLabel', 'myList', 'historyList', 'status', 'housesTab', 'housesPanel', 'hSearch', 'hTown', 'hNext', 'hPrev', 'hPage', 'hYour', 'hList', 'hSel', 'hAmount', 'wAmount', 'bankAmount', 'bestiaryTab', 'bestiaryPanel', 'bankTab', 'bankTabPanel', 'bSearch', 'bFilter', 'bCount', 'bInfo', 'bList', 'bSel', 'bCats', 'bTierView'}) do
        ui[id] = w(id)
    end
    housesSetupFilters()
    ui.hNext.onClick = function() housesPage(1) end
    ui.hPrev.onClick = function() housesPage(-1) end
    setupSellDrop()
    ui.bFilter:addOption('All stars', 0)
    ui.bFilter:addOption('1 star', 1)
    ui.bFilter:addOption('2 stars', 2)
    ui.bFilter:addOption('3 stars', 3)
    ui.bFilter:setCurrentIndex(1)
    bFilterBuilt = true
    bestiaryShowCategories()
    for _, mode in pairs(MessageModes) do registerMessageMode(mode, onText) end
    connect(g_game, { onGameEnd = onGameEndClearHouses })
    connect(g_game, { onTalk = onTalkBankNpc })
end

function onGameEndClearHouses()
    housesCacheClear()
    hWalk = nil
    hLoading = false
    lastBankGreetAt = nil
    hide()
end

function terminate()
    for _, mode in pairs(MessageModes) do unregisterMessageMode(mode, onText) end
    disconnect(g_game, { onGameEnd = onGameEndClearHouses })
    disconnect(g_game, { onTalk = onTalkBankNpc })
    if window then window:destroy() window = nil end
end











