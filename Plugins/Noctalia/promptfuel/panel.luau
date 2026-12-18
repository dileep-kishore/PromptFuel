local v = require("./view.luau")
local report = require("./reports.luau")
local wire = require("./protocol.luau")
local store = noctalia.state
local state = {tab = "overview", days = 7, host = "all", daily = false, open = false, sequence = 0}
local display, health = nil, "starting"
local render

local function action(args)
    state.sequence = state.sequence + 1
    store.set("action", {args = args, at = noctalia.nowMs(), sequence = state.sequence})
end

local function go(tab, id)
    state.tab, state.id, state.remove = tab, id, nil
    render()
end

local function pinToggle(id, title)
    local enabled = wire.contains(display.preferences.enabled, id)
    return v.line({v.label(title), v.space(), ui.toggle({key = "pin-" .. id, checked = enabled, onChange = function(value)
        local checked = value == true or value == "true"
        action({"pin", id, checked and "on" or "off"})
    end})})
end

local function connection(detail)
    if detail.connected == nil then return nil end
    local verb = detail.connected and "disconnect" or "connect"
    local name = detail.id == "claudeWork" and "Claude" or "Cursor"
    return v.button("grant-" .. detail.id, v.tr(verb .. name), function() action({verb, detail.id}) end,
        {glyph = "plug", enabled = not state.working})
end

local function overview()
    local nodes, previous = {}, nil
    for _, row in ipairs(display.overview) do
        local id = row.id
        local pinID = id == "grokBot" and "grok" or id
        local group = id == "openRouter" and "wallet" or (wire.contains(display.preferences.enabled,pinID) and "pinned" or "others")
        if group ~= previous and group ~= "wallet" then
            nodes[#nodes+1] = v.heading(v.tr(previous == nil and group == "others" and "subscriptions" or group))
        end
        previous = group
        local info = {v.line({v.mark(id, 18), v.label(row.title), v.space(), v.heading(row.value),
            ui.glyph({name = "chevron-right", size = 13, color = "on_surface_variant"})})}
        if row.reset then info[#info+1] = v.label(row.reset, 12, true) end
        if row.remaining ~= nil then
            info[#info+1] = ui.progress({progress = math.max(0,math.min(1,row.remaining/100)), marker = row.paceMark,
                fill = row.stale and "outline" or "primary", track = "outline_variant", height = 4, radius = 2})
        end
        local meta = {}
        if row.status then meta[#meta+1] = row.status end
        if row.creditCount then meta[#meta+1] = row.creditCount end
        if #meta > 0 then info[#info+1] = v.label(table.concat(meta, " · "), 12, true) end
        nodes[#nodes+1] = ui.column({key = "account-" .. id, padding = 8, gap = 4, align = "stretch", radius = 7,
            fill = "surface_container", onClick = function()
                if id == "openRouter" then go("api") else go("overview", id) end
            end}, info)
        if id == "claudeWork" then
            local d = v.byID(display.details,id)
            if d and d.connected == false then nodes[#nodes+1] = connection(d) end
        end
    end
    return nodes
end

local function details(id)
    local d = v.byID(display.details, id == "grokBot" and "grok" or id)
    if not d then return {v.label(v.tr("unknown"))} end
    local bot = id == "grokBot" and v.byID(display.overview, id) or nil
    local nodes = {v.button("back", v.tr("back"), function() go("overview") end, {glyph = "chevron-left"}),
        v.line({v.mark(d.id,22), v.heading(bot and bot.title or d.title), v.space(), v.heading(bot and bot.value or d.value)}),
        pinToggle(d.id, v.tr("pin"))}
    if d.status then nodes[#nodes+1] = v.label(d.status, 12, true) end
    local function isBot(section) return section.title:lower():find("grok bot",1,true) ~= nil end
    if bot then
        for _, section in ipairs(d.sections) do if isBot(section) then v.appendSection(nodes, section) end end
    end
    for _, w in ipairs(d.windows) do
        local entries = {v.heading(w.label), v.metric(v.tr(w.expired and "previous" or "allowance"), w.value)}
        if w.reset then entries[#entries+1] = v.metric(v.tr(w.expired and "expired" or "reset"), v.date(w.reset,false)) end
        if w.pace then
            entries[#entries+1] = v.metric(v.tr("pace"), w.pace, w.delta and string.format("%+.1f pp", w.delta) or nil)
        end
        nodes[#nodes+1] = v.card(entries)
    end
    for _, section in ipairs(d.sections) do
        if not bot or not isBot(section) then v.appendSection(nodes, section) end
    end
    nodes[#nodes+1] = connection(d)
    nodes[#nodes+1] = report.link("detail-link", d.link.title, d.link.url)
    return nodes
end

local function settings()
    local nodes = {v.heading(v.tr("menu")), v.label(v.tr("pinnedHelp"), 12, true)}
    for _, id in ipairs(wire.slots) do
        local controls = {pinToggle(id, v.names[id])}
        local detail = v.byID(display.details,id)
        if detail and wire.contains(display.preferences.enabled,id) then
            local saved = display.preferences.windows[id]
            local options = {}
            for _, w in ipairs(detail.windows) do
                if not wire.contains(options,w.label) then options[#options+1] = w.label end
            end
            if saved and not wire.contains(options,saved) then options[#options+1] = saved end
            table.sort(options)
            if #options > 0 then
                local names = {v.tr("automatic")}
                local selected = 0
                for index, name in ipairs(options) do
                    names[#names+1] = name
                    if saved == name then selected = index end
                end
                controls[#controls+1] = v.line({v.label(v.tr("window"),12,true), v.space(),
                    ui.select({key = "window-" .. id, options = names, selectedIndex = selected, width = 180,
                        controlSize = "sm", onChange = function(index)
                            local i = tonumber(index)
                            if i and i >= 0 and i <= #options then action({"window",id,i == 0 and "auto" or options[i]}) end
                        end})})
            end
        end
        nodes[#nodes+1] = v.card(controls, "settings-" .. id)
    end
    nodes[#nodes+1] = v.button("preview", v.tr("preview"), function() store.set("preview",noctalia.nowMs()) end,
        {glyph = "sparkles", enabled = v.animationAllowed()})
    nodes[#nodes+1] = v.label(v.tr("setupHelp"),12,true)
    return nodes
end

render = function()
    if not state.open then return end
    local header = {v.mark(nil,24), v.heading("PromptFuel"), v.space()}
    if display then
        header[#header+1] = v.button("settings", nil, function() go(state.tab == "settings" and "overview" or "settings") end,
            {glyph = state.tab == "settings" and "chevron-left" or "adjustments-horizontal", tooltip = v.tr("settings")})
    end
    local chrome = {v.line(header)}
    if display and state.tab ~= "settings" then
        local tabs = {}
        for _, tab in ipairs({"overview","history","api"}) do
            tabs[#tabs+1] = v.button("tab-" .. tab, v.tr(tab), function() go(tab) end,
                {selected = state.tab == tab, variant = state.tab == tab and "secondary" or "ghost"})
        end
        chrome[#chrome+1] = v.line(tabs)
    end
    local rows
    if not display then rows = {v.label(v.healthMessage(health), 13, true)}
    elseif state.tab == "settings" then rows = settings()
    elseif state.tab == "history" then rows = report.history(display,state,render)
    elseif state.tab == "api" then rows = report.api(display,state,render,action)
    elseif state.id then rows = details(state.id)
    else rows = overview() end
    chrome[#chrome+1] = ui.scroll({key = state.tab .. "-" .. (state.id or "list"), gap = 7, align = "stretch", flexGrow = 1}, rows)
    if state.error or state.working then chrome[#chrome+1] = v.label(v.tr(state.error and "actionError" or "working"), 12, true) end
    chrome[#chrome+1] = v.line({v.button("refresh", v.tr("refresh"), function() action({"refresh"}) end,
        {glyph = "refresh", enabled = display ~= nil}), v.space(), v.button("close", v.tr("close"), function() panel.close() end)})
    panel.render(ui.column({key = "promptfuel", height = 540, padding = 12, gap = 9, align = "stretch"}, chrome))
end

store.watch("display", function(value) display = value; render() end)
store.watch("health", function(value) health = value or "starting"; render() end)
store.watch("actionError", function(value) state.error = value; render() end)
store.watch("working", function(value) state.working = value; render() end)
function onOpen()
    state.open = true
    state.tab, state.id, state.remove, state.daily = "overview", nil, nil, false
    display, health = store.get("display"), store.get("health") or "starting"
    state.working, state.error = store.get("working"), store.get("actionError")
    action({"opened"})
    render()
end
function onClose()
    state.open = false
    state.remove = nil
    display = nil
    action({"closed"})
end
function onKey(chord, pressed)
    if not pressed then return end
    chord = tostring(chord):lower()
    if chord == "escape" then
        if state.id or state.tab == "settings" then go("overview") else panel.close() end
    elseif chord == "r" and display then action({"refresh"})
    elseif chord == "1" or chord == "2" or chord == "3" then go(({"overview","history","api"})[tonumber(chord)]) end
end
function onConfigChanged() render() end
