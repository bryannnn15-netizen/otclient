-- Rune Maker NPC client window. Server messages (hidden from console):
--   "[RuneKeg] I|npcDbId|name|lookType|head|body|legs|feet" -> NPC info
--   "[RuneKeg] O|chunkIdx|id,name|id,name|..."              -> outfit catalog chunks
--   "[RuneKeg] M|price|id,name,charges,seconds|..."         -> rune menu (idle)
--   "[RuneKeg] P|runeId|name|totalSeconds|secondsLeft"      -> job in progress / ready
--   "[RuneKeg] S|text"                                      -> status feedback
--   "[RuneKeg] C"                                           -> close window
local TAG = '[RuneKeg]'
local window, list, bar, status, startButton, feedback
local nameInput, outfitPreview, outfitNameLabel, outfitList, colorGrid
local partButtons = {}
local colorSwatches = {}
local runeMakerIds = {} -- creature ids of House Rune Maker NPCs (sent by server as "L|id,id,...")
local pendingFocus = nil -- 'outfit' or 'rename' when opened from the right-click menu
local currentNpcId = nil -- runemaker_npcs.id of the NPC shown in the window (keeps each NPC independent)

local runes = {}
local outfits = {}
local price = 220
local selectedRuneId = nil
local job = nil -- {name, total, finish}
local jobReady = false
local tickEvent = nil

local curOutfit = {type = 130, head = 95, body = 116, legs = 95, feet = 95}
local activePart = 'head'

local function fmt(s)
    s = math.max(0, math.floor(s))
    local h = math.floor(s / 3600)
    local m = math.floor((s % 3600) / 60)
    local sec = s % 60
    if h > 0 then return string.format('%dh %02dm %02ds', h, m, sec) end
    return string.format('%dm %02ds', m, sec)
end

local function stopTick()
    if tickEvent then removeEvent(tickEvent) tickEvent = nil end
end

local function applyPendingFocus()
    if not pendingFocus or not window then return end
    local f = pendingFocus
    pendingFocus = nil
    if f == 'rename' and nameInput then
        nameInput:focus()
        if nameInput.selectAll then nameInput:selectAll() end
        if feedback then feedback:setText('Type a new name and press Rename.') end
    elseif f == 'outfit' then
        if outfitList then outfitList:focus() end
        if feedback then feedback:setText('Choose an outfit and colors, then press Apply Outfit & Colors.') end
    end
end

local function showWindow()
    window:show()
    window:raise()
    window:focus()
    applyPendingFocus()
end

local function getOutfitName(lookType)
    for _, o in ipairs(outfits) do
        if o.id == lookType then return o.name end
    end
    return 'Outfit #' .. tostring(lookType)
end

local function refreshPreview()
    if not outfitPreview then return end
    outfitPreview:setOutfit({
        type = curOutfit.type,
        head = curOutfit.head,
        body = curOutfit.body,
        legs = curOutfit.legs,
        feet = curOutfit.feet,
        addons = 0,
        mount = 0
    })
    if outfitNameLabel then
        outfitNameLabel:setText(getOutfitName(curOutfit.type))
    end
    local activeColor = curOutfit[activePart] or 0
    for idx, box in pairs(colorSwatches) do
        if idx == activeColor then
            box:setBorderWidth(2)
            box:setBorderColor('#ffffff')
        else
            box:setBorderWidth(1)
            box:setBorderColor('#222222')
        end
    end
    for part, btn in pairs(partButtons) do
        btn:setColor(part == activePart and '#ffd700' or '#dfdfdf')
    end
end

local function refreshOutfitSelection()
    if not outfitList then return end
    for _, c in ipairs(outfitList:getChildren()) do
        local sel = (c.outfitId == curOutfit.type)
        c:setBackgroundColor(sel and '#585858' or 'alpha')
        c:setColor(sel and '#ffffff' or '#c0c0c0')
    end
end

local function fillOutfits()
    if not outfitList then return end
    outfitList:destroyChildren()
    for _, o in ipairs(outfits) do
        local row = g_ui.createWidget('Label', outfitList)
        row:setText(string.format('%s (#%d)', o.name, o.id))
        row:setHeight(16)
        row:setPhantom(false)
        row:setFocusable(true)
        row:setBackgroundColor('alpha')
        row.outfitId = o.id
        row.onClick = function()
            curOutfit.type = o.id
            refreshOutfitSelection()
            refreshPreview()
        end
        row:setColor('#c0c0c0')
    end
    refreshOutfitSelection()
    refreshPreview()
end

local function buildColorGrid()
    if not colorGrid then return end
    colorGrid:destroyChildren()
    colorSwatches = {}
    local cols = 19
    local rows = 7
    local cell = 16
    for r = 0, rows - 1 do
        for c = 0, cols - 1 do
            local idx = r * cols + c
            local box = g_ui.createWidget('UIWidget', colorGrid)
            box:setSize({width = cell - 1, height = cell - 1})
            box:setPosition({x = colorGrid:getX() + c * cell, y = colorGrid:getY() + r * cell})
            box:addAnchor(AnchorTop, 'parent', AnchorTop)
            box:addAnchor(AnchorLeft, 'parent', AnchorLeft)
            box:setMarginTop(r * cell)
            box:setMarginLeft(c * cell)
            box:setPhantom(false)
            box:setBorderWidth(1)
            box:setBorderColor('#222222')
            local ok, col = pcall(getOutfitColor, idx)
            if ok and col then
                box:setBackgroundColor(col)
            else
                box:setBackgroundColor('#888888')
            end
            box.onMouseRelease = function()
                curOutfit[activePart] = idx
                refreshPreview()
                return true
            end
            colorSwatches[idx] = box
        end
    end
end

local function updateJob()
    if not window or not job then return end
    local left = job.finish - g_clock.seconds()
    local pct = 100
    if job.total > 0 then pct = math.floor(100 * (job.total - math.max(0, left)) / job.total) end
    bar:setPercent(math.max(0, math.min(100, pct)))
    if left > 0 then
        jobReady = false
        startButton:setEnabled(false)
        startButton:setText('Crafting...')
        status:setText(job.name .. ': ' .. pct .. '% - ' .. fmt(left) .. ' left')
        tickEvent = scheduleEvent(updateJob, 1000)
    else
        jobReady = true
        bar:setPercent(100)
        startButton:setEnabled(true)
        startButton:setText('Collect Backpack')
        status:setText(job.name .. ' ready! Click Collect Backpack.')
        tickEvent = nil
    end
end

local function fillRuneList()
    list:destroyChildren()
    for _, r in ipairs(runes) do
        local row = g_ui.createWidget('Label', list)
        row:setText(string.format('%s x%d | %s | %d gp', r.name, 20 * r.charges, fmt(r.seconds), price))
        row:setHeight(16)
        row:setPhantom(false)
        row:setFocusable(true)
        row:setBackgroundColor('alpha')
        row.runeId = r.id
        row.onClick = function()
            selectedRuneId = r.id
            for _, c in ipairs(list:getChildren()) do
                c:setBackgroundColor(c.runeId == selectedRuneId and '#585858' or 'alpha')
                c:setColor(c.runeId == selectedRuneId and '#ffffff' or '#c0c0c0')
            end
        end
        row:setColor('#c0c0c0')
    end
end

local function onInfo(parts)
    currentNpcId = tonumber(parts[2]) or currentNpcId
    local npcName = parts[3] or 'Rune Maker'
    curOutfit.type = tonumber(parts[4]) or 130
    curOutfit.head = tonumber(parts[5]) or 95
    curOutfit.body = tonumber(parts[6]) or 116
    curOutfit.legs = tonumber(parts[7]) or 95
    curOutfit.feet = tonumber(parts[8]) or 95
    window:setText('Rune Maker NPC - ' .. npcName)
    if nameInput then nameInput:setText(npcName) end
    refreshOutfitSelection()
    refreshPreview()
end

local function onOutfits(parts)
    local chunkIdx = tonumber(parts[2]) or 1
    if chunkIdx == 1 then outfits = {} end
    for i = 3, #parts do
        local id, name = parts[i]:match('^(%d+),(.+)$')
        if id then table.insert(outfits, {id = tonumber(id), name = name}) end
    end
    fillOutfits()
end

local function onMenu(parts)
    price = tonumber(parts[2]) or 220
    runes = {}
    for i = 3, #parts do
        local id, name, ch, secs = parts[i]:match('^(%d+),([^,]+),(%d+),(%d+)$')
        if id then table.insert(runes, {id = tonumber(id), name = name, charges = tonumber(ch), seconds = tonumber(secs)}) end
    end
    stopTick()
    job = nil
    jobReady = false
    selectedRuneId = nil
    fillRuneList()
    list:setEnabled(true)
    startButton:setEnabled(true)
    startButton:setText('Start (' .. price .. ' gp)')
    bar:setPercent(0)
    status:setText('Select a rune and press Start.')
    showWindow()
end

local function onProgress(parts)
    local name = parts[3] or '?'
    local total = tonumber(parts[4]) or 0
    local left = tonumber(parts[5]) or 0
    job = {name = name, total = total, finish = g_clock.seconds() + left}
    list:destroyChildren()
    local row = g_ui.createWidget('Label', list)
    row:setText('Making: ' .. name .. ' (backpack of 20)')
    row:setColor('#ffd700')
    list:setEnabled(false)
    stopTick()
    updateJob()
    showWindow()
end

local function onText(mode, text)
    if type(text) ~= 'string' or text:sub(1, #TAG) ~= TAG then return end
    local body = text:sub(#TAG + 2)
    local parts = body:split('|')
    local cmd = parts[1]
    if cmd == 'I' then onInfo(parts)
    elseif cmd == 'O' then onOutfits(parts)
    elseif cmd == 'M' then onMenu(parts)
    elseif cmd == 'P' then onProgress(parts)
    elseif cmd == 'S' then if feedback then feedback:setText(parts[2] or '') end
    elseif cmd == 'C' then hide()
    elseif cmd == 'W' then onOutfitWindow(parts)
    elseif cmd == 'L' then
        runeMakerIds = {}
        for id in (parts[2] or ''):gmatch('%d+') do runeMakerIds[tonumber(id)] = true end
    end
end

function onPrimaryAction()
    if job and jobReady then
        g_game.talk('!runekeg collect ' .. tostring(currentNpcId or ''))
        return
    end
    if not selectedRuneId then
        if feedback then feedback:setText('Select a rune first.') end
        return
    end
    if feedback then feedback:setText('') end
    g_game.talk('!runekeg start ' .. selectedRuneId .. ' ' .. tostring(currentNpcId or ''))
end

function saveName()
    if not nameInput then return end
    local nm = nameInput:getText():gsub('^%s+', ''):gsub('%s+$', '')
    if #nm < 2 or #nm > 24 then
        if feedback then feedback:setText('Name must be 2 to 24 characters.') end
        return
    end
    g_game.talk('!runekeg rename ' .. tostring(currentNpcId or 0) .. ' ' .. nm)
end

function selectColorPart(part)
    activePart = part
    refreshPreview()
end

function applyOutfit()
    g_game.talk(string.format('!runekeg outfit %d %d %d %d %d %d',
        currentNpcId or 0, curOutfit.type, curOutfit.head, curOutfit.body, curOutfit.legs, curOutfit.feet))
end

function packNpc()
    g_game.talk('!runekeg pack ' .. tostring(currentNpcId or ''))
end

function onGameEnd()
    runeMakerIds = {}
    hide()
end

function hide()
    stopTick()
    pendingFocus = nil
    if window then window:hide() end
end

local function requestIds()
    if g_game.isOnline() then g_game.talk('!runekeg ids') end
end

-- Used by game_interface right-click menu.
function isRuneMakerNpc(creature)
    if not creature or not creature:isNpc() then return false end
    if runeMakerIds[creature:getId()] then return true end
    -- fallback (before the id list arrives): default name
    return creature:getName() == 'Rune Maker'
end

local function openFor(creature, focus)
    pendingFocus = focus
    local p = creature and creature:getPosition()
    if p then
        g_game.talk(string.format('!runekeg status %d %d %d', p.x, p.y, p.z))
    else
        g_game.talk('!runekeg status')
    end
    if window and window:isVisible() then
        -- window already open: apply focus now (server reply will refresh it)
        scheduleEvent(applyPendingFocus, 50)
    end
end

function openOutfit(creature)
    -- opens the main character's outfit picker for this specific Rune Maker NPC
    posCmd(creature, 'outfitwindow')
end

local function posCmd(creature, cmd)
    local p = creature and creature:getPosition()
    if p then
        g_game.talk(string.format('!runekeg %s %d %d %d', cmd, p.x, p.y, p.z))
    end
end

function openOptions(creature)
    pendingFocus = nil
    posCmd(creature, 'status')
end

function collectToInbox(creature)
    posCmd(creature, 'packat')
end

-- Server reply to "!runekeg outfitwindow x y z":
--   "W|npcDbId|lookType|head|body|legs|feet|id,name|id,name|..."
function onOutfitWindow(parts)
    local npcId = tonumber(parts[2])
    if not npcId then return end
    local outfit = {
        type = tonumber(parts[3]) or 130,
        head = tonumber(parts[4]) or 0,
        body = tonumber(parts[5]) or 0,
        legs = tonumber(parts[6]) or 0,
        feet = tonumber(parts[7]) or 0,
        addons = 0, mount = 0
    }
    local list = {}
    for i = 8, #parts do
        local id, name = parts[i]:match('^(%d+),(.+)$')
        if id then table.insert(list, {tonumber(id), name, 0}) end
    end
    if modules.game_outfit and modules.game_outfit.openForRuneMaker then
        modules.game_outfit.openForRuneMaker(npcId, outfit, list)
    end
end

function applyNpcOutfit(npcId, outfit)
    if not npcId or not outfit then return end
    g_game.talk(string.format('!runekeg outfit %d %d %d %d %d %d',
        npcId, outfit.type or 128, outfit.head or 0, outfit.body or 0, outfit.legs or 0, outfit.feet or 0))
end


function openRename(creature)
    openFor(creature, 'rename')
end

function init()
    window = g_ui.displayUI('runekeg')
    local left = window:getChildById('leftPanel')
    local right = window:getChildById('rightPanel')
    list = left:getChildById('runeList')
    bar = left:getChildById('bar')
    status = left:getChildById('status')
    startButton = left:getChildById('startButton')
    feedback = window:getChildById('feedback')

    nameInput = right:getChildById('nameInput')
    local previewBox = right:getChildById('previewBox')
    outfitPreview = previewBox:getChildById('outfitPreview')
    outfitNameLabel = previewBox:getChildById('outfitNameLabel')
    outfitList = right:getChildById('outfitList')
    colorGrid = right:getChildById('colorGrid')
    local pb = right:getChildById('partButtons')
    partButtons = {
        head = pb:getChildById('partHead'),
        body = pb:getChildById('partBody'),
        legs = pb:getChildById('partLegs'),
        feet = pb:getChildById('partFeet'),
    }
    buildColorGrid()
    refreshPreview()

    for _, mode in pairs(MessageModes) do registerMessageMode(mode, onText) end
    connect(g_game, { onGameEnd = onGameEnd, onGameStart = requestIds })
    requestIds()
end

function terminate()
    for _, mode in pairs(MessageModes) do unregisterMessageMode(mode, onText) end
    disconnect(g_game, { onGameEnd = onGameEnd, onGameStart = requestIds })
    stopTick()
    if window then window:destroy() window = nil end
end
