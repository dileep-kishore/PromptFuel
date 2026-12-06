local wire = require("./protocol.luau")
local runtime = noctalia.state
local binary = noctalia.expandPath("~/.local/bin/promptfuel-noctalia")
local generation, owner, candidate = nil, nil, 0
local session, seen, published = 0, -1, -1
local nextStart, waitMs, lastSignal, waitingSince = 0, 1000, nil, nil
local nextRead, readDelay = 0, 500
local pendingRead, sleeping, paused, resuming, panelOpen = false, false, false, false, false
local commands = {}
local readEpoch, disconnects = 0, 0

local function visibleDisplay(display)
    local editing = {}
    for _, provider in ipairs(wire.providers) do
        if commands["billing\n" .. provider .. "\nset"] or commands["billing\n" .. provider .. "\nremove"] then
            editing[provider] = true
        end
    end
    if not next(editing) then return display end
    local result = {}
    for key, value in pairs(display) do result[key] = value end
    -- The wallet appears in pins and Overview. History obtains provider charges from billing.
    for _, key in ipairs({"pins", "overview", "billing"}) do
        local rows = {}
        for _, row in ipairs(display[key]) do
            if not editing[row.id] then rows[#rows+1] = row end
        end
        result[key] = rows
    end
    return result
end

local function hide(code)
    published = -1
    runtime.set("display", nil)
    runtime.set("health", code)
end

local function invalidate()
    session = session + 1
    pendingRead, commands = false, {}
    readEpoch, disconnects = readEpoch + 1, 0
    runtime.set("working", false)
end

local function scheduleStart(code)
    hide(code)
    waitingSince = nil
    nextStart = noctalia.nowMs() + waitMs
    waitMs = math.min(waitMs * 2, 30000)
end

local function run(args, callback, timeout)
    local argv = {binary, "--generation", generation}
    for _, arg in ipairs(args) do argv[#argv+1] = arg end
    local current = session
    local function done(result)
        if current == session then callback(result) end
    end
    if not noctalia.runAsync(argv, done, timeout) then done(nil) end
end

local function pull()
    if not generation or not lastSignal or paused or sleeping or resuming or pendingRead or disconnects > 0
        or published >= seen or noctalia.nowMs() < nextRead then return end
    pendingRead = true
    local epoch = readEpoch
    run({"display"}, function(result)
        if epoch ~= readEpoch then return end
        pendingRead = false
        local reply = wire.reply(result, generation, true)
        if not reply then
            hide(result and result.exitCode == 0 and "protocol" or "lost")
            nextRead = noctalia.nowMs() + readDelay
            readDelay = math.min(readDelay * 2, 30000)
        elseif reply.revision >= seen then
            published, seen = reply.revision, reply.revision
            runtime.set("display", visibleDisplay(reply.display))
            runtime.set("health", "ready")
            readDelay, nextRead = 500, 0
        else
            -- A change arrived during the read. Its predecessor must never reappear.
            nextRead = noctalia.nowMs() + 250
        end
    end, 8000)
end

local function send(args)
    if not generation or not lastSignal or paused then return end
    local cmd = args[1]
    local key = table.concat(args, "\n")
    if commands[key] then return end
    commands[key] = true
    local foreground = cmd == "billing" or cmd == "connect" or cmd == "disconnect"
    if foreground then runtime.set("working", true) end
    if cmd ~= "opened" and cmd ~= "closed" then runtime.set("actionError", false) end
    local editsAccess = cmd == "disconnect" or cmd == "billing"
    if editsAccess then
        readEpoch = readEpoch + 1
        pendingRead = false
        if cmd == "disconnect" then
            disconnects = disconnects + 1
            hide("working")
        else
            local display = runtime.get("display")
            if display then runtime.set("display", visibleDisplay(display)) end
        end
    end
    run(args, function(result)
        commands[key] = nil
        if editsAccess then
            readEpoch, pendingRead, published = readEpoch + 1, false, -1
            if cmd == "disconnect" then disconnects = disconnects - 1 end
        end
        if foreground then
            local stillWorking = false
            for active in pairs(commands) do
                if active:match("^billing\n") or active:match("^connect\n") or active:match("^disconnect\n") then stillWorking = true end
            end
            runtime.set("working", stillWorking)
        end
        if cmd == "resume" then resuming = false end
        if sleeping then return end
        local reply = wire.reply(result, generation, false)
        if not reply then
            runtime.set("actionError", true)
            published = -1
        else
            seen = math.max(seen, reply.revision)
        end
        pull()
    end, foreground and 60000 or 8000)
end

local function line(stream, text)
    if stream ~= candidate and stream ~= owner then return end
    local n, now = wire.notice(text), noctalia.nowMs()
    if not n then
        if stream == owner or not lastSignal then
            invalidate()
            lastSignal = nil
            scheduleStart("protocol")
        end
        return
    end
    if stream ~= owner then
        if n.event == "heartbeat" then waitingSince = now; return end
        if n.event ~= "ready" and n.event ~= "paused" then return end
        invalidate()
        owner, generation, lastSignal = stream, n.generation, now
        waitingSince, readDelay, nextRead = nil, 500, 0
        seen, published, waitMs = -1, -1, 1000
        paused, resuming = n.event == "paused", false
        hide(paused and "paused" or (sleeping and "suspended" or "starting"))
        runtime.set("generation", generation)
        runtime.set("actionError", false)
        if paused then return end
        if sleeping then send({"suspend"}) elseif panelOpen then send({"opened"}) end
    elseif n.generation ~= generation then return end
    -- A delayed heartbeat may recover the lock holder while another launcher is contending.
    if not lastSignal then readDelay, nextRead = 500, 0 end
    lastSignal = now
    if paused then return end
    if n.event == "change" and n.revision > published and published >= 0 and not sleeping then hide("working") end
    if n.revision > seen then
        local prior = seen
        seen = n.revision
        if published >= 0 and not sleeping and (n.event ~= "refresh" or n.revision ~= prior + 1) then hide("working") end
    end
    pull()
end

local function start()
    if not noctalia.fileExists(binary) then scheduleStart("missingHelper"); return end
    candidate = candidate + 1
    local stream = candidate
    waitingSince = noctalia.nowMs()
    local function checked(result)
        if stream ~= candidate or (lastSignal and stream ~= owner) then return end
        if not result or result.exitCode ~= 0 or result.timedOut or result.stderrTruncated then
            local reason = "packageError"
            local err = result and result.stderr or ""
            if type(err) == "string" and #err < 4096 and err:find("Noctalia API support is unverified",1,true) then
                reason = "unsupportedShell"
                local version = err:match("unverified for noctalia v?(%d+%.%d+%.%d+)")
                runtime.set("shellVersion", version and #version <= 24 and version or nil)
            end
            scheduleStart(reason)
            return
        end
        runtime.set("shellVersion", nil)
        if not noctalia.runStream('exec "$HOME/.local/bin/promptfuel-noctalia" serve', function(text) line(stream,text) end) then
            scheduleStart("lost")
        end
    end
    if not noctalia.runAsync({binary, "preflight"}, checked, 5000) then checked(nil) end
end

function update()
    if sleeping then return end
    local now = noctalia.nowMs()
    local stamp = lastSignal or waitingSince
    if stamp and (now - stamp >= 10000 or now < stamp) then
        invalidate()
        lastSignal, resuming = nil, false
        scheduleStart("lost")
    elseif not stamp and now >= nextStart then
        start()
    else
        pull()
    end
end

runtime.watch("action", function(message)
    if type(message) ~= "table" or not wire.validAction(message.args) then return end
    local cmd = message.args[1]
    if cmd == "opened" or cmd == "closed" then panelOpen = cmd == "opened" end
    if not sleeping then send(message.args) end
end)

function onIpc(event)
    if event == "refresh" and not sleeping then send({"refresh"}) end
end

function onSuspend()
    invalidate()
    sleeping = true
    hide("suspended")
    send({"suspend"})
end

function onResume()
    sleeping = false
    if paused then hide("paused"); lastSignal = noctalia.nowMs()
    elseif generation and lastSignal then
        resuming, nextRead, lastSignal = true, 0, noctalia.nowMs()
        send({"resume"})
    else
        nextStart, waitingSince = 0, nil
        update()
    end
end

function onExit()
    invalidate()
    if runtime.get("generation") == generation then
        runtime.set("generation", nil)
        hide("lost")
    end
end

hide("starting")
runtime.set("generation", nil)
runtime.set("working", false)
runtime.set("actionError", false)
noctalia.setUpdateInterval(500)
update()
