local M = {}
M.slots = { "claudeWork", "codexPersonal", "codexWork", "antigravityWork", "antigravityPersonal", "grok", "openRouter" }
M.providers = { "openRouter", "anthropic", "openAI" }

function M.contains(values, candidate)
    for _, value in ipairs(values) do
        if value == candidate then return true end
    end
    return false
end

local function stringValue(value)
    return type(value) == "string" and #value <= 8192 and not value:find("[%z\1-\8\11\12\14-\31]")
end

local function finite(value)
    return type(value) == "number" and math.abs(value) < math.huge
end

local function object(required, optional)
    return function(value)
        if type(value) ~= "table" then return false end
        for key in pairs(required) do
            if value[key] == nil then return false end
        end
        for key, item in pairs(value) do
            local check = required[key] or (optional and optional[key])
            if not check or not check(item) then return false end
        end
        return true
    end
end

local function array(check, max)
    return function(values)
        if type(values) ~= "table" or #values > max then return false end
        for i, value in pairs(values) do
            if type(i) ~= "number" or i < 1 or i > #values or i % 1 ~= 0 or not check(value) then return false end
        end
        return true
    end
end

local function slot(value) return M.contains(M.slots, value) end
local function overviewID(value) return slot(value) or value == "grokBot" end
local function provider(value) return M.contains(M.providers, value) end
local function bool(value) return type(value) == "boolean" end
local function host(value) return value == "local" or value == "peer1" or value == "peer2" end
local function version(value) return value == 1 end
local function rev(value) return finite(value) and value >= 0 and value % 1 == 0 end
local function uuid(value)
    if type(value) ~= "string" or #value ~= 36 then return false end
    local a,b,c,d,e = value:match("^(%x+)%-(%x+)%-(%x+)%-(%x+)%-(%x+)$")
    return a ~= nil and #a == 8 and #b == 4 and #c == 4 and #d == 4 and #e == 12
end

local row = object({ id = overviewID, title = stringValue, value = stringValue, stale = bool }, {
    remaining = finite, status = stringValue, paceMark = finite, observedAt = finite, creditCount = stringValue,
})
local fact = object({ title = stringValue, value = stringValue }, { detail = stringValue })
local section = object({ title = stringValue, rows = array(fact, 512) })
local sections = array(section, 128)
local window = object({ label = stringValue, remaining = finite, value = stringValue, expired = bool, generalWeekly = bool }, {
    start = finite, reset = finite, pace = stringValue, delta = finite,
})
local credits = object({ state = stringValue, partial = bool, cached = bool },
    { count = finite, observedAt = finite, nextExpiry = finite })
local week = object({ start = finite, ["end"] = finite }, { budgetUSD = finite, estimatedSpendUSD = finite,
    tokens = finite, pricedRequests = finite, totalRequests = finite, disputedRequests = finite, observedAt = finite })
local coverage = object({ host = host, missing = array(finite, 30) }, { observedAt = finite })
local detail = object({ id = slot, title = stringValue, value = stringValue, state = stringValue, source = stringValue,
    windows = array(window, 64), sections = sections, link = object({title = stringValue, url = stringValue}) },
    { status = stringValue, observedAt = finite, selected = stringValue, connected = bool, credits = credits, workWeek = week })
local bucket = object({ date = finite, partial = bool }, { tokens = finite })
local report = object({ days = function(v) return v == 7 or v == 30 end,
    host = function(v) return v == "all" or host(v) end, start = finite, ["end"] = finite,
    totalRequests = finite, pricedRequests = finite, buckets = array(bucket, 30), coverage = array(coverage, 3), sections = sections },
    { tokens = finite, estimatedUSD = finite })
local billing = object({ id = provider, title = stringValue, url = stringValue, configured = bool, partial = bool, sections = sections },
    { balanceUSD = finite, keyBudgetUSD = finite, spend7USD = finite, spend30USD = finite, observedAt = finite, publishedAt = finite })
local function savedWindows(values)
    if type(values) ~= "table" then return false end
    for key, value in pairs(values) do
        if not slot(key) or not stringValue(value) then return false end
    end
    return true
end
local projection = object({ version = version, now = finite, pins = array(row, 7), overview = array(row, 8),
    details = array(detail, 6), history = array(report, 8), billing = array(billing, 3), hosts = array(host, 3),
    preferences = object({ order = array(slot, 7), enabled = array(slot, 7), windows = savedWindows }) })
local notice = object({ version = version, generation = uuid, revision = rev,
    event = function(v) return v == "ready" or v == "heartbeat" or v == "change" or v == "refresh" or v == "paused" end })
local envelope = object({ version = version, generation = uuid, revision = rev, ok = function(v) return v == true end },
    { display = projection })

local function decode(text, limit)
    if type(text) ~= "string" or #text > limit then return nil end
    local ok, value = pcall(noctalia.json.decode, text)
    if ok and type(value) == "table" then return value end
    return nil
end

function M.notice(line)
    local n = decode(line, 512)
    if n and notice(n) then return n end
    return nil
end

function M.reply(result, generation, wantDisplay)
    if type(result) ~= "table" or result.exitCode ~= 0 or result.timedOut or result.stdoutTruncated
        or result.stderrTruncated then return nil end
    local reply = decode(result.stdout, 131072)
    if reply and envelope(reply) and reply.generation == generation
        and (reply.display ~= nil) == wantDisplay then return reply end
    return nil
end

function M.validAction(args)
    if type(args) ~= "table" then return false end
    local cmd, target, value = args[1], args[2], args[3]
    if cmd == "pin" then return #args == 3 and slot(target) and (value == "on" or value == "off") end
    if cmd == "window" then return #args == 3 and slot(target) and stringValue(value) and #value > 0 and #value <= 128 end
    if cmd == "connect" or cmd == "disconnect" then return #args == 2 and (target == "claudeWork" or target == "grok") end
    if cmd == "billing" then return #args == 3 and provider(target) and (value == "set" or value == "remove") end
    return #args == 1 and (cmd == "opened" or cmd == "closed" or cmd == "refresh")
end

return M
