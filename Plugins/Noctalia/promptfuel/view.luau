local M = {}
local brands = { claudeWork = "claude", codexPersonal = "codex", codexWork = "codex",
    antigravityWork = "antigravity", antigravityPersonal = "antigravity", grok = "grok",
    grokBot = "grok", openRouter = "openrouter" }
M.names = { claudeWork = "Claude Work", codexPersonal = "Codex Personal", codexWork = "Codex Work",
    antigravityWork = "Antigravity Work", antigravityPersonal = "Antigravity Personal",
    grok = "Grok Build / Bot", openRouter = "OpenRouter wallet" }

function M.tr(key) return noctalia.tr("ui." .. key) end

function M.healthMessage(code)
    local version = code == "unsupportedShell" and noctalia.state.get("shellVersion")
    return M.tr(code) .. (version and (" (" .. version .. ")") or "")
end

function M.mark(id, size, opacity)
    local brand = brands[id]
    local path = brand and ("marks/" .. brand .. (noctalia.isDarkMode() and "-dark.svg" or "-light.svg")) or "marks/PromptFuel.svg"
    return ui.image({path = path, width = size, height = size, fit = "contain", opacity = opacity or 1})
end

function M.label(text, size, muted)
    return ui.label({text = text, fontSize = size or 13, color = muted and "on_surface_variant" or "on_surface"})
end

function M.heading(text)
    return ui.label({text = text, fontSize = 14, fontWeight = "bold", color = "on_surface"})
end

function M.button(key, text, click, options)
    options = options or {}
    return ui.button({key = key, text = text, glyph = options.glyph, onClick = click, enabled = options.enabled ~= false,
        tooltip = options.tooltip, selected = options.selected, controlSize = "sm", variant = options.variant or "ghost"})
end

function M.line(nodes, gap)
    return ui.row({gap = gap or 6, align = "center"}, nodes)
end

function M.card(nodes, key)
    return ui.column({key = key, gap = 6, align = "stretch", padding = 10, radius = 8, fill = "surface_container"}, nodes)
end

function M.space() return ui.spacer({flexGrow = 1}) end

function M.metric(title, value, detail)
    local nodes = {M.line({M.label(title), M.space(), M.label(value)})}
    if detail and detail ~= "" then nodes[#nodes+1] = M.label(detail, 12, true) end
    return ui.column({gap = 3, align = "stretch"}, nodes)
end

function M.appendSection(list, section)
    local nodes = {M.heading(section.title)}
    for _, fact in ipairs(section.rows) do nodes[#nodes+1] = M.metric(fact.title, fact.value, fact.detail) end
    list[#list+1] = M.card(nodes)
end

function M.byID(items, id)
    for _, item in ipairs(items) do
        if item.id == id then return item end
    end
    return nil
end

function M.age(stamp, now)
    if not stamp then return nil end
    local diff = math.max(0, math.floor(now - stamp))
    if diff < 60 then return "<1m" end
    if diff < 3600 then return math.floor(diff/60) .. "m" end
    if diff < 86400 then return math.floor(diff/3600) .. "h" end
    return math.floor(diff/86400) .. "d"
end

function M.amount(value)
    return value ~= nil and string.format("$%.2f", value) or M.tr("unknown")
end

function M.count(value)
    if value == nil then return M.tr("unknown") end
    local int = string.format("%.0f", value)
    local grouped = int:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
    return grouped
end

function M.date(value, utc)
    return os.date(utc and "!%Y-%m-%d" or "%b %d, %H:%M", math.floor(value))
end

function M.animationAllowed()
    return noctalia.getSetting("shell.animation.enabled") ~= false
end

return M
