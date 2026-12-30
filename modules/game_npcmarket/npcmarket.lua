-- Universal NPC trade & services window.
-- Server -> client hidden messages (hidden by game_textmessage):
--   "[NpcMarket] HI"                       lore NPC: say "hi"
--   "[NpcMarket] B|<npcId>|<name>"         begin catalog
--   "[NpcMarket] D|<piece>"                catalog piece
--   "[NpcMarket] END"                      catalog complete
--   "[NpcMarket] R|ok|text" / "R|err|text" status
--   "[NpcMarket] M|<carried>|<bank>"       money refresh
-- Client -> server: !npcmarket open|buy|sell|spell|travel|service|refresh ...

NpcMarketUI = NpcMarketUI or {}
local M = NpcMarketUI

M.TAG = '[NpcMarket]'
M.MAX_QTY = 100
M.GOLD_ID = 3031
M.window = nil
M.ui = {}
M.npcId = nil
M.buf = {}
M.receiving = false
M.rows = { b = {}, s = {}, p = {}, t = {}, v = {} }
M.tab = nil
M.pendingHi = false

M.TABS = {
    { key = 'b', id = 'tabBuy', label = 'Buy' },
    { key = 's', id = 'tabSell', label = 'Sell' },
    { key = 'p', id = 'tabSpells', label = 'Spells' },
    { key = 't', id = 'tabTravel', label = 'Travel' },
    { key = 'v', id = 'tabServices', label = 'Services' },
}

function M.w(id)
    return M.window and M.window:recursiveGetChildById(id) or nil
end

function M.fmt(n)
    n = tonumber(n) or 0
    local s = tostring(math.floor(n))
    local out = s:reverse():gsub('(%d%d%d)', '%1,'):reverse()
    if out:sub(1, 1) == ',' then out = out:sub(2) end
    return out
end

function M.clampQty(v)
    v = math.floor(tonumber(v) or 1)
    if v < 1 then v = 1 end
    if v > M.MAX_QTY then v = M.MAX_QTY end
    return v
end

function M.setStatus(kind, text)
    local st = M.ui.status
    if not st then return end
    st:setText(text or '')
    if kind == 'ok' then st:setColor('#80ff80')
    elseif kind == 'err' then st:setColor('#ff8080')
    else st:setColor('#ffd700') end
end

function M.setMoney(carried, bank)
    if M.ui.bank then M.ui.bank:setText('Bank balance: ' .. M.fmt(bank) .. ' gp') end
    if M.ui.carried then M.ui.carried:setText('Carried coins: ' .. M.fmt(carried) .. ' gp') end
end

function M.split(s)
    local out = {}
    for part in (tostring(s) .. '|'):gmatch('([^|]*)|') do out[#out + 1] = part end
    return out
end

function M.parseRows(text)
    local rows = { b = {}, s = {}, p = {}, t = {}, v = {} }
    for entry in tostring(text or ''):gmatch('[^;]+') do
        local f = M.split(entry)
        local kind = f[1]
        if kind == 'b' or kind == 's' then
            rows[kind][#rows[kind] + 1] = {
                idx = tonumber(f[2]), itemId = tonumber(f[3]), sprite = tonumber(f[4]),
                sub = tonumber(f[5]) or -1, price = tonumber(f[6]) or 0,
                count = tonumber(f[7]) or 0, name = f[8] or ''
            }
        elseif kind == 'p' then
            rows.p[#rows.p + 1] = { idx = tonumber(f[2]), price = tonumber(f[3]) or 0, state = f[4] or 'ok', name = f[5] or '' }
        elseif kind == 't' then
            rows.t[#rows.t + 1] = { idx = tonumber(f[2]), price = tonumber(f[3]) or 0, name = f[4] or '' }
        elseif kind == 'v' then
            rows.v[#rows.v + 1] = { idx = tonumber(f[2]), service = f[3] or '', price = tonumber(f[4]) or 0, name = f[5] or '' }
        end
    end
    return rows
end

function M.setIcon(row, sprite, sub)
    local icon = row:recursiveGetChildById('icon')
    if not icon then return end
    if sprite and sprite > 0 then
        icon:setItemId(sprite)
        if sub and sub >= 0 and icon.setItemSubType then icon:setItemSubType(sub) end
        icon:setVisible(true)
    else
        icon:setItemId(0)
    end
end

-- Keyboard focus for the amount boxes.
-- UISpinBox marks itself non-focusable on creation, so a click never focuses it.
-- The offers list is also focusable: false, and a mouse click does not focus the
-- children of a non-focusable container all the way up, so key presses (which only
-- travel down through focused children) never reach a box inside the list.
-- Fix: make the box focusable and, on click, link every ancestor to its child so
-- the keyboard path from the root window down to the box is complete.
function M.focusInput(widget)
    if not widget or widget:isDestroyed() then return end
    widget:setFocusable(true)
    local child = widget
    local parent = widget:getParent()
    while parent do
        if parent:getFocusedChild() ~= child then
            parent:focusChild(child)
        end
        child = parent
        parent = parent:getParent()
    end
end

function M.releaseInput(widget)
    -- Drop keyboard focus from an amount box and hand it back to the window.
    if widget and not widget:isDestroyed() then
        local parent = widget:getParent()
        if parent and parent:getFocusedChild() == widget then
            parent:focusChild(nil)
        end
    end
    M.releaseHotkeys()
    if M.window and not M.window:isDestroyed() and M.window:isVisible() then
        M.window:focus()
    end
end

function M.blockHotkeys()
    if M.hotkeyBlock then return end
    local hk = modules.game_hotkeys
    if hk and hk.createHotkeyBlock then
        M.hotkeyBlock = hk.createHotkeyBlock('npcmarket_amount')
    end
end

function M.releaseHotkeys()
    if M.hotkeyBlock then
        local block = M.hotkeyBlock
        M.hotkeyBlock = nil
        if block.release then block.release() end
    end
end

-- Make an amount box take keyboard focus when clicked, select its text so the
-- typed number replaces the old one, and block hotkeys while it is being edited.
function M.makeTypable(widget, selectAll)
    if not widget then return end
    widget:setFocusable(true)
    if widget.setEditable then widget:setEditable(true) end
    widget.onMousePress = function(self, mousePos, button)
        if button == MouseLeftButton then
            M.focusInput(self)
            if selectAll and self.selectAll then self:selectAll() end
            self.firstchange = true
        end
        return false
    end
    widget.onFocusChange = function(self, focused)
        if focused then
            M.blockHotkeys()
        else
            M.releaseHotkeys()
            if selectAll then
                -- Leaving the quantity box: show a valid number in [1, MAX_QTY].
                local q = M.clampQty(tonumber(self:getText()) or self:getValue())
                self:setValue(q)
                self:setText(tostring(q))
                self.firstchange = true
            end
        end
    end
    widget.onKeyDown = function(self, keyCode, modifiers)
        if keyCode == KeyEnter or keyCode == KeyEscape then
            M.releaseInput(self)
            return true
        end
        return false
    end
end

function M.qtyOf(row)
    local spin = row:getChildById('qty')
    if not spin then return 1 end
    -- Prefer what the player typed; fall back to the spin value.
    -- gsub returns (string, count); keep it in a local so the count is never
    -- passed to tonumber as its base argument.
    local raw = (spin:getText() or ''):gsub('%s+', '')
    local typed = tonumber(raw)
    local q = M.clampQty(typed or spin:getValue() or 1)
    spin:setValue(q)
    spin:setText(tostring(q))
    return q
end

function M.say(cmd)
    if g_game.isOnline() then g_game.talk('!npcmarket ' .. cmd) end
end

function M.addTradeRow(list, kind, e)
    local row = g_ui.createWidget('NpcMarketRow', list)
    M.setIcon(row, e.sprite, e.sub)
    row:getChildById('name'):setText(e.name)
    local info = row:getChildById('info')
    if kind == 'b' then
        if e.count and e.count > 1 then info:setText(e.count .. ' per purchase') else info:setText('Price each') end
    else
        info:setText('You have: ' .. M.fmt(e.count))
    end
    row:getChildById('price'):setText(M.fmt(e.price) .. ' gp')
    local spin = row:getChildById('qty')
    spin:setMinimum(1)
    spin:setMaximum(M.MAX_QTY)
    spin:setValue(1)
    M.makeTypable(spin, true)
    local b = row:getChildById('action')
    b:setText(kind == 'b' and 'Buy' or 'Sell')
    if kind == 's' and (e.count or 0) < 1 then b:setEnabled(false) end
    b.onClick = function()
        local q = M.qtyOf(row)
        M.setStatus(nil, (kind == 'b' and 'Buying ' or 'Selling ') .. q .. ' x ' .. e.name .. '...')
        local cmd = (kind == 'b' and 'buy ' or 'sell ') .. tostring(M.npcId) .. ' ' .. e.idx .. ' ' .. q
        if kind == 'b' then
            local cb = M.ui.buyWithBp
            cmd = cmd .. ((cb and cb:isChecked()) and ' 1' or ' 0')
        end
        M.say(cmd)
    end
end

function M.addSpellRow(list, e)
    local row = g_ui.createWidget('NpcMarketRow', list)
    row:recursiveGetChildById('icon'):setItemId(3059)
    row:getChildById('name'):setText(e.name)
    row:getChildById('price'):setText(M.fmt(e.price) .. ' gp')
    row:getChildById('qty'):setVisible(false)
    local b = row:getChildById('action')
    b:setText('Learn')
    if e.state == 'known' then
        row:getChildById('info'):setText('Already known')
        b:setEnabled(false)
    elseif e.state == 'locked' then
        row:getChildById('info'):setText('Not available to you')
        b:setEnabled(false)
    else
        row:getChildById('info'):setText('Spell')
    end
    b.onClick = function()
        M.setStatus(nil, 'Learning ' .. e.name .. '...')
        M.say('spell ' .. tostring(M.npcId) .. ' ' .. e.idx)
    end
end

-- Minimap thumbnails for Travel destinations (images/ rendered from map.otbm with the Tibia minimap palette).
M.MINIMAP_DIR = '/modules/game_npcmarket/images/'
M.TRAVEL_MINIMAP = {
    carlin = 'carlin', abdendriel = 'abdendriel', edron = 'edron', venore = 'venore',
    porthope = 'porthope', thais = 'thais', ankrahmun = 'ankrahmun', darashia = 'darashia',
    cormaya = 'cormaya', kazordoon = 'kazordoon', senja = 'senja', folda = 'folda',
    vega = 'vega', tibia = 'tibia', castle = 'castle', eremo = 'eremo', continent = 'continent',
    -- labels taken from the NPC keyword rather than the place name
    hill = 'femorhills', femorhills = 'femorhills', femor = 'femorhills',
    east = 'porthope', cent = 'porthope', centre = 'porthope', west = 'porthope',
    passage = 'isleofthekings', isleofthekings = 'isleofthekings',
    kiss = 'banshee', transport = 'blindprophet',
}
-- Same label used by different NPCs for different places: decide by the NPC.
M.TRAVEL_MINIMAP_BY_NPC = {
    teleport = { angelina = 'angelina', eremo = 'cormaya' },
    knight = { theoracle = 'thais', oracle = 'thais', thegatekeeper = 'abdendriel', gatekeeper = 'abdendriel' },
}

function M.normName(s)
    return (tostring(s or ''):lower():gsub('[^%a%d]', ''))
end

function M.travelMinimap(name, npcName)
    local key = M.normName(name)
    local byNpc = M.TRAVEL_MINIMAP_BY_NPC[key]
    if byNpc then return byNpc[M.normName(npcName)] end
    return M.TRAVEL_MINIMAP[key]
end

function M.setTravelMinimap(row, name)
    local frame = row:getChildById('frame') or row
    local mm = frame:getChildById('minimap') or row:recursiveGetChildById('minimap')
    if not mm then return end
    local img = M.travelMinimap(name, M.npcName)
    if img then
        mm:setImageSource(M.MINIMAP_DIR .. img)
        mm:setVisible(true)
    else
        mm:setVisible(false)
    end
end

function M.addTravelRow(list, e)
    local row = g_ui.createWidget('NpcMarketRow', list)
    row:recursiveGetChildById('icon'):setItemId(0)
    M.setTravelMinimap(row, e.name)
    row:getChildById('name'):setText(e.name)
    row:getChildById('info'):setText('Travel destination')
    row:getChildById('price'):setText(e.price > 0 and (M.fmt(e.price) .. ' gp') or 'Free')
    row:getChildById('qty'):setVisible(false)
    local b = row:getChildById('action')
    b:setText('Travel')
    b.onClick = function()
        M.setStatus(nil, 'Travelling to ' .. e.name .. '...')
        M.say('travel ' .. tostring(M.npcId) .. ' ' .. e.idx)
        M.hide()
    end
end

function M.addServiceRow(list, e)
    local row = g_ui.createWidget('NpcMarketServiceRow', list)
    row:getChildById('name'):setText(e.name)
    local amount = row:getChildById('amount')
    local b = row:getChildById('action')
    local svc = e.service
    local needsAmount = (svc == 'deposit' or svc == 'withdraw' or svc:sub(1, 3) == 'ex_')
    amount:setVisible(needsAmount)
    if needsAmount then M.makeTypable(amount, false) end
    if svc == 'bless' or svc == 'promote' then
        row:getChildById('price'):setText(M.fmt(e.price) .. ' gp')
        b:setText(svc == 'bless' and 'Bless' or 'Promote')
    elseif svc == 'heal' then
        row:getChildById('price'):setText('Free')
        b:setText('Heal')
    elseif svc == 'balance' then
        row:getChildById('price'):setText('')
        b:setText('Balance')
    elseif svc == 'deposit' then
        row:getChildById('price'):setText('')
        b:setText('Deposit')
    elseif svc == 'withdraw' then
        row:getChildById('price'):setText('')
        b:setText('Withdraw')
    else
        row:getChildById('price'):setText('')
        b:setText('Change')
    end
    b.onClick = function()
        local cmd = 'service ' .. tostring(M.npcId) .. ' ' .. e.idx
        if needsAmount then
            local a = amount:getText():gsub('%s+', ''):lower()
            if a == '' then
                M.setStatus('err', 'Enter an amount first.')
                return
            end
            cmd = cmd .. ' ' .. a
        end
        M.setStatus(nil, '...')
        M.say(cmd)
    end
end

-- Scroll the offers list back to the top (tab switch / new NPC).
function M.resetScroll()
    local sb = M.ui.offersScrollBar
    if sb then sb:setValue(sb:getMinimum()) end
    local list = M.ui.list
    if list and list.setVirtualOffset then
        local off = list:getVirtualOffset()
        list:setVirtualOffset({ x = (off and off.x) or 0, y = 0 })
    end
end

-- Recompute the scrollbar range once the new rows have been laid out.
function M.updateScroll()
    local list = M.ui.list
    if list and list.updateScrollBars then list:updateScrollBars() end
end

function M.buildTab(key)
    local list = M.ui.list
    if not list then return end
    M.releaseHotkeys()
    list:destroyChildren()
    for _, e in ipairs(M.rows[key] or {}) do
        if key == 'b' or key == 's' then M.addTradeRow(list, key, e)
        elseif key == 'p' then M.addSpellRow(list, e)
        elseif key == 't' then M.addTravelRow(list, e)
        elseif key == 'v' then M.addServiceRow(list, e) end
    end
    if #(M.rows[key] or {}) == 0 then
        local empty = g_ui.createWidget('Label', list)
        empty:setText('Nothing available here for you.')
        empty:setColor('#a8a8a8')
    end
    M.updateScroll()
    scheduleEvent(M.updateScroll, 50)
end

function M.selectTab(key)
    local changed = (M.tab ~= key)
    M.tab = key
    for _, t in ipairs(M.TABS) do
        local b = M.ui[t.id]
        if b and b.setOn then b:setOn(t.key == key) end
    end
    if M.ui.buyWithBp then M.ui.buyWithBp:setVisible(key == 'b') end
    M.buildTab(key)
    if changed or M.scrollToTop then
        M.scrollToTop = false
        M.resetScroll()
        scheduleEvent(M.resetScroll, 50)
    end
end

function M.showTabs()
    local first = nil
    local keep = false
    for _, t in ipairs(M.TABS) do
        local b = M.ui[t.id]
        local has = #(M.rows[t.key] or {}) > 0
        if b then b:setVisible(has) end
        if has and not first then first = t.key end
        if has and t.key == M.tab then keep = true end
    end
    M.selectTab(keep and M.tab or first or 'b')
end

function M.finish()
    M.receiving = false
    M.rows = M.parseRows(table.concat(M.buf))
    M.buf = {}
    M.showTabs()
    M.window:setText(M.npcName or 'NPC')
    M.window:show()
    M.window:raise()
    M.window:focus()
end

function M.onText(mode, text)
    if type(text) ~= 'string' or text:sub(1, #M.TAG) ~= M.TAG or not M.window then return end
    local body = text:sub(#M.TAG + 2)
    local parts = body:split('|')
    local cmd = parts[1]
    if cmd == 'HI' then
        if g_game.isOnline() then g_game.talk('hi') end
    elseif cmd == 'B' then
        M.receiving = true
        M.buf = {}
        local newId = tonumber(parts[2])
        if newId ~= M.npcId or not M.window:isVisible() then
            M.scrollToTop = true
        end
        M.npcId = newId
        M.npcName = parts[3] or 'NPC'
    elseif cmd == 'D' then
        if M.receiving then M.buf[#M.buf + 1] = body:sub(3) end
    elseif cmd == 'END' then
        if M.receiving then
            M.finish()
            if M.keepStatus then
                M.setStatus(M.keepStatus[1], M.keepStatus[2])
                M.keepStatus = nil
            else
                M.setStatus(nil, 'Choose an offer.')
            end
        end
    elseif cmd == 'R' then
        M.setStatus(parts[2], parts[3] or '')
        M.keepStatus = { parts[2], parts[3] or '' }
        if M.window:isVisible() and M.npcId then
            scheduleEvent(function() M.say('refresh ' .. tostring(M.npcId)) end, 150)
        end
    elseif cmd == 'M' then
        M.setMoney(parts[2], parts[3])
    end
end

function M.hide()
    M.releaseHotkeys()
    if M.window then M.window:hide() end
end

function M.talk()
    M.hide()
    if g_game.isOnline() then g_game.talk('hi') end
end

function M.onGameEnd()
    M.hide()
end

function init()
    M.window = g_ui.displayUI('npcmarket')
    M.ui.carried = M.w('carried')
    M.ui.bank = M.w('bank')
    M.ui.list = M.w('offerList')
    M.ui.offersScrollBar = M.w('offersScrollBar')
    M.ui.buyWithBp = M.w('buyWithBp')
    if M.ui.buyWithBp then M.ui.buyWithBp:setChecked(false) end
    M.ui.status = M.w('status')
    for _, t in ipairs(M.TABS) do
        local b = M.w(t.id)
        M.ui[t.id] = b
        if b then
            local key = t.key
            b.onClick = function() M.selectTab(key) end
        end
    end
    for _, mode in pairs(MessageModes) do registerMessageMode(mode, M.onText) end
    connect(g_game, { onGameEnd = M.onGameEnd })
end

function terminate()
    for _, mode in pairs(MessageModes) do unregisterMessageMode(mode, M.onText) end
    disconnect(g_game, { onGameEnd = M.onGameEnd })
    if M.window then M.window:destroy() M.window = nil end
end
