local v = require("./view.luau")
local discFont = noctalia.loadFont("marks/usage-disc.ttf")
local display, health = noctalia.state.get("display"), noctalia.state.get("health") or "starting"
local stamps, startedAt = {}, nil

local function extent(vertical)
    local name = barWidget.outputName()
    for _, output in ipairs(noctalia.outputs()) do
        if output.name == name then
            return math.max(160, math.min(540, (vertical and output.height or output.width) * 0.30))
        end
    end
    return 160
end

local function render()
    local vertical = barWidget.isVertical()
    local group = vertical and ui.column or ui.row
    local items, tooltip = {}, {}
    local pins = display and display.pins or {}
    local used, budget = 0, extent(vertical)
    local opacity = 1
    if startedAt then
        local t = (noctalia.nowMs() - startedAt) / 740
        if t < 0 or t >= 1 or not v.animationAllowed() then
            startedAt = nil
            noctalia.setUpdateInterval(30000)
        else
            opacity = 1 - 0.42 * math.sin(math.pi * t)
        end
    end
    for i, pin in ipairs(pins) do
        local width = vertical and 48 or (pin.id == "openRouter" and 77 or (pin.id == "antigravityWork" and 74 or 67))
        local cost = width + (i == 1 and 0 or 7)
        if #items > 0 and used + cost > budget then
            tooltip[#tooltip+1] = {key = v.tr("more"), value = tostring(#pins-i+1)}
            break
        end
        used = used + cost
        local mark = v.mark(pin.id, 18, opacity)
        local value = ui.label({text = pin.value, fontSize = 11, fontWeight = "semibold",
            color = pin.stale and "on_surface_variant" or "on_surface"})
        local chip = {mark}
        if discFont and pin.remaining ~= nil then
            local percent = math.max(0, math.min(100, math.floor(pin.remaining + 0.5)))
            local first = pin.stale and (0xE000 + 101) or 0xE000
            chip[#chip+1] = ui.label({text = utf8.char(first + percent), fontFamily = discFont, fontSize = 15,
                fontWeight = "normal", baseline = "inkCentered", color = "on_surface", opacity = opacity})
        end
        chip[#chip+1] = value
        if pin.stale then chip[#chip+1] = ui.glyph({name = "clock", size = 10, color = "on_surface_variant"}) end
        items[#items+1] = group({key = pin.id, gap = 2, align = "center"}, chip)
        local parts = {pin.value}
        if pin.status then parts[#parts+1] = pin.status end
        if pin.stale then parts[#parts+1] = v.tr("stale") end
        if pin.observedAt then parts[#parts+1] = v.age(pin.observedAt, os.time()) end
        tooltip[#tooltip+1] = {key = pin.title, value = table.concat(parts, " · ")}
    end
    if #items == 0 then
        items[1] = ui.label({text = "PF", fontWeight = "semibold"})
        tooltip = {{key = "PromptFuel", value = display and v.tr("open") or v.healthMessage(health)}}
    end
    barWidget.render(group({align = "center", gap = 7}, items))
    barWidget.setTooltip(tooltip)
end

local function pulse()
    if not display or not v.animationAllowed() then return end
    startedAt = noctalia.nowMs()
    noctalia.setUpdateInterval(40)
    render()
end

noctalia.state.watch("display", function(new)
    display = new
    if not new then startedAt = nil; noctalia.setUpdateInterval(30000); render(); return end
    local updated, nextStamps = false, {}
    for _, pin in ipairs(new.pins) do
        nextStamps[pin.id] = pin.observedAt
        if pin.observedAt and stamps[pin.id] ~= pin.observedAt then updated = true end
    end
    stamps = nextStamps
    render()
    if updated then pulse() end
end)
noctalia.state.watch("health", function(code)
    health = code or "starting"
    if code == "lost" or code == "suspended" or code == "protocol" then stamps = {} end
    render()
end)
noctalia.state.watch("preview", pulse)
function onClick() noctalia.togglePanel("dileep-kishore/promptfuel:panel") end
function update() render() end
function onConfigChanged() render() end
noctalia.setUpdateInterval(30000)
render()
