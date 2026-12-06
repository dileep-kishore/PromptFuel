local v = require("./view.luau")
local M = {}
local allowed = {
    ["https://openrouter.ai/settings/credits"] = true,
    ["https://platform.claude.com/settings/billing"] = true,
    ["https://platform.openai.com/settings/organization/billing/overview"] = true,
    ["https://claude.ai/settings/usage"] = true,
    ["https://chatgpt.com/codex/settings/usage"] = true,
    ["https://grok.com/dashboard"] = true,
    ["https://antigravity.google/docs/plans/"] = true,
}

function M.link(key, title, url)
    if not allowed[url] then return nil end
    return v.button(key, title, function() noctalia.runAsync({"xdg-open", url}) end, {glyph = "external-link"})
end

local function chart(buckets)
    local max = 1
    for _, day in ipairs(buckets) do max = math.max(max, day.tokens or 0) end
    local bars = {}
    for _, day in ipairs(buckets) do
        local height = day.tokens ~= nil and math.max(2, math.floor(day.tokens/max*48)) or 2
        local summary = day.tokens ~= nil and v.count(day.tokens) or v.tr("missing")
        if day.partial and day.tokens then summary = summary .. " · " .. v.tr("partial") end
        bars[#bars+1] = ui.column({key = "day-" .. day.date, flexGrow = 1, height = 50, justify = "end",
            align = day.tokens == nil and "center" or "stretch", tooltip = v.date(day.date, true) .. " · " .. summary}, {
            ui.box({height = height, width = day.tokens == nil and 3 or nil, radius = 1,
                fill = day.tokens == nil and "outline" or (day.partial and "surface_container" or "primary"),
                border = day.partial and "secondary" or nil, borderWidth = day.partial and 1 or 0}),
        })
    end
    return ui.row({height = 50, align = "end", gap = 2}, bars)
end

function M.period(state, redraw)
    local choices = {}
    for _, days in ipairs({7,30}) do
        choices[#choices+1] = v.button("days-" .. days, v.tr("days" .. days),
            function() state.days = days; redraw() end, {selected = state.days == days})
    end
    return v.line(choices)
end

function M.history(display, state, redraw)
    local list = {v.line({v.heading(v.tr("usageHistory")), v.space(), M.period(state, redraw)})}
    local hosts = {}
    local available = {"all"}
    for _, h in ipairs(display.hosts) do available[#available+1] = h end
    local selected = false
    for _, h in ipairs(available) do if h == state.host then selected = true end end
    if not selected then state.host = "all" end
    for _, h in ipairs(available) do
        hosts[#hosts+1] = v.button("host-" .. h, v.tr(h), function() state.host = h; redraw() end,
            {selected = state.host == h})
    end
    if #display.hosts > 1 then list[#list+1] = v.line(hosts) end
    local report
    for _, r in ipairs(display.history) do if r.host == state.host and r.days == state.days then report = r; break end end
    if not report then
        list[#list+1] = v.label(v.tr("noHistory"), 13, true)
    else
        list[#list+1] = v.label(v.date(report.start,true) .. " – " .. v.date(report["end"]-1,true) .. " · " .. v.tr("captured"), 12, true)
        local daily = {v.heading(v.tr("tokens")), v.label(v.count(report.tokens), 21)}
        if #report.buckets > 0 then
            daily[#daily+1] = chart(report.buckets)
            daily[#daily+1] = v.label(v.tr("chartLegend"), 11, true)
            daily[#daily+1] = v.button("daily", v.tr("daily"), function() state.daily = not state.daily; redraw() end,
                {glyph = state.daily and "chevron-up" or "chevron-down"})
            if state.daily then
                for _, day in ipairs(report.buckets) do
                    daily[#daily+1] = v.metric(v.date(day.date, true), day.tokens and v.count(day.tokens) or v.tr("missing"),
                        day.partial and day.tokens ~= nil and v.tr("partial") or nil)
                end
            end
        end
        list[#list+1] = v.card(daily, "daily-records")
        for _, section in ipairs(report.sections) do v.appendSection(list, section) end
    end
    local charges = {v.heading(v.tr("charges"))}
    for _, p in ipairs(display.billing) do
        for _, section in ipairs(p.sections) do
            if section.title == tostring(state.days) .. " completed UTC days" then
                for _, field in ipairs(section.rows) do
                    if field.title == "Reported spend" then
                        charges[#charges+1] = v.metric(p.title, field.value, field.detail)
                        break
                    end
                end
            end
        end
    end
    list[#list+1] = v.card(charges)
    return list
end

function M.api(display, state, redraw, action)
    local list = {v.line({v.heading(v.tr("apiBilling")), v.space(), M.period(state, redraw)})}
    for _, p in ipairs(display.billing) do
        local key = p.id
        local nodes = {v.line({v.heading(p.title), v.space(), M.link("url-" .. key, v.tr("provider"), p.url)})}
        if p.partial then nodes[#nodes+1] = v.label(v.tr("partial"), 12, true) end
        for _, section in ipairs(p.sections) do
            local days = section.title:match("^(%d+) completed UTC days$")
            if not days or tonumber(days) == state.days then
                if section.title ~= p.title and section.title ~= "" then nodes[#nodes+1] = v.heading(section.title) end
                for _, row in ipairs(section.rows) do nodes[#nodes+1] = v.metric(row.title, row.value, row.detail) end
            end
        end
        local edit = {v.button("key-set-" .. key, v.tr(p.configured and "replace" or "add"),
            function() action({"billing",key,"set"}) end, {glyph = "key", enabled = not state.working})}
        if p.configured then
            if state.remove == key then
                edit[#edit+1] = v.button("confirm-" .. key, v.tr("confirmRemove"), function()
                    state.remove = nil
                    action({"billing",key,"remove"})
                end, {variant = "destructive", enabled = not state.working})
                edit[#edit+1] = v.button("cancel-" .. key, v.tr("cancel"), function() state.remove = nil; redraw() end)
            else
                edit[#edit+1] = v.button("remove-" .. key, v.tr("remove"), function() state.remove = key; redraw() end,
                    {enabled = not state.working})
            end
        end
        nodes[#nodes+1] = v.line(edit)
        list[#list+1] = v.card(nodes, "billing-" .. key)
    end
    return list
end

return M
