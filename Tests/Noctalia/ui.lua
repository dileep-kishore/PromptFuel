-- Run from the checkout: lua Tests/Noctalia/ui.lua [display.json]
local root = "Plugins/Noctalia/promptfuel/"
local checks = 0
local function check(value, message)
    assert(value, message)
    checks = checks + 1
end

-- Use the same standard-library JSON decoder as the required history projector. The output
-- is a length-delimited value stream so fixture text never becomes executable Lua code.
local function loadJSON(path)
    local python = [[
import json, sys
out = sys.stdout.buffer
def emit(value):
    if isinstance(value, dict):
        out.write(b'o%d\n' % len(value))
        for key, item in value.items():
            emit(key)
            emit(item)
    elif isinstance(value, list):
        out.write(b'a%d\n' % len(value))
        for item in value: emit(item)
    elif isinstance(value, str):
        data = value.encode()
        out.write(b's%d\n' % len(data) + data)
    elif value is None: out.write(b'z\n')
    elif isinstance(value, bool): out.write(b't\n' if value else b'f\n')
    else: out.write(b'n' + str(value).encode() + b'\n')
with open(sys.argv[1], encoding='utf8') as source:
    emit(json.load(source))
]]
    local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
    local pipe = assert(io.popen("python3 -c " .. quote(python) .. " " .. quote(path), "r"))
    local function consume()
        local header = assert(pipe:read("*l"))
        local kind, n = header:sub(1,1), tonumber(header:sub(2))
        if kind == "s" then return n == 0 and "" or assert(pipe:read(n)) end
        if kind == "n" then return n end
        if kind == "t" or kind == "f" then return kind == "t" end
        if kind == "z" then return nil end
        assert(kind == "o" or kind == "a", "fixture header")
        local result = {}
        for i = 1,n do
            local key = kind == "o" and consume() or i
            result[key] = consume()
        end
        return result
    end
    local result = consume()
    assert(pipe:close())
    return result
end

local function shell()
    local h = {ms = 100000, files = true, motion = true, dark = true, width = 2400, streams = {}, calls = {},
        values = {}, watchers = {}, json = {}, intervals = {}, panels = 0}
    local translations = loadJSON(root .. "translations/en.json").ui
    local store = {}
    function store.get(k) return h.values[k] end
    function store.set(k,v)
        h.values[k] = v
        for _, cb in ipairs(h.watchers[k] or {}) do cb(v) end
    end
    function store.watch(k,cb)
        h.watchers[k] = h.watchers[k] or {}
        table.insert(h.watchers[k],cb)
    end
    function h:jsonToken(value)
        self.json[#self.json+1] = value
        return tostring(#self.json)
    end
    function h:load(entry)
        local api = {
            state = store, json = {decode = function(s) return assert(self.json[tonumber(s)]) end},
            nowMs = function() return self.ms end, isDarkMode = function() return self.dark end,
            loadFont = function(path)
                local font = assert(io.open(root .. path, "rb"))
                assert(font:read(4) == "\0\1\0\0")
                font:close()
                return "PromptFuel Usage Disc"
            end,
            getSetting = function(path) assert(path == "shell.animation.enabled"); return self.motion end,
            expandPath = function() return "/fixture/.local/bin/promptfuel-noctalia" end,
            fileExists = function() return self.files end,
            outputs = function() return {{name = "TEST", width = self.width, height = 1080}} end,
            setUpdateInterval = function(ms) self.intervals[entry] = ms end,
            tr = function(key) return assert(translations[key:sub(4)],key) end,
            togglePanel = function(id) assert(id == "dileep-kishore/promptfuel:panel"); self.panels = self.panels+1 end,
            runStream = function(cmd,cb) assert(cmd == 'exec "$HOME/.local/bin/promptfuel-noctalia" serve')
                table.insert(self.streams, cb); return true end,
            runAsync = function(argv,cb,timeout)
                assert(type(argv) == "table")
                if argv[2] == "preflight" then cb(self.preflight or {exitCode=0}); return true end
                table.insert(self.calls,{argv = argv,callback = cb,timeout = timeout}); return true end,
        }
        local env = setmetatable({noctalia = api}, {__index = _G})
        env.ui = setmetatable({}, {__index = function(_,kind)
            return function(props, children) return {kind = kind, props = props, children = children or {}} end
        end})
        env.barWidget = {render = function(tree) env.tree = tree end, setTooltip = function(t) env.tooltip = t end,
            isVertical = function() return self.vertical == true end, outputName = function() return "TEST" end}
        env.panel = {render = function(tree) env.tree = tree end, close = function() env.onClose() end}
        local modules = {}
        env.require = function(path)
            modules[path] = modules[path] or assert(loadfile(root .. path:sub(3),"t",env))()
            return modules[path]
        end
        assert(loadfile(root .. entry .. ".luau","t",env))()
        return env
    end
    function h:take(verb)
        for i, r in ipairs(self.calls) do
            if r.argv[4] == verb then table.remove(self.calls,i); return r end
        end
        error("expected command " .. verb)
    end
    function h:send(event, rev, gen, stream)
        self.streams[stream or #self.streams](self:jsonToken({version = 1, generation = gen, revision = rev, event = event}))
    end
    function h:answer(call, gen, rev, display)
        call.callback({exitCode = 0,stdout = self:jsonToken({version = 1,generation = gen,revision = rev,ok = true,display = display})})
    end
    h.store = store
    return h
end

-- Runs the packaged launcher with a stub helper, so an accepted shell fails at the library check instead.
local function launcherError(version)
    local pipe = assert(io.popen(([[
        set -e; dir=$(mktemp -d); trap 'rm -rf -- "$dir"' EXIT
        mkdir -p "$dir/bin/PromptFuel_PromptFuelCore.resources" "$dir/path"
        cp Packaging/Linux/promptfuel-noctalia "$dir/bin/"
        touch "$dir/bin/PromptFuel_PromptFuelCore.resources/history_projector.py"
        printf '#!/bin/sh\n' > "$dir/bin/promptfuel-noctalia-core"
        printf '#!/bin/sh\necho "noctalia v%s (v%s)"\n' > "$dir/path/noctalia"
        chmod +x "$dir/bin/promptfuel-noctalia-core" "$dir/path/noctalia"
        PATH="$dir/path:$PATH" "$dir/bin/promptfuel-noctalia" preflight 2>&1 || true
    ]]):gsub("%%s", version), "r"))
    local message = pipe:read("*a")
    pipe:close()
    assert(message:find("^PromptFuel: "), message)
    return message
end

local function find(node, predicate)
    if predicate(node) then return node end
    for _, child in ipairs(node.children) do
        local found = find(child,predicate)
        if found then return found end
    end
end
local function keyed(tree,key) return assert(find(tree,function(n) return n.props.key == key end),key) end
local function contains(tree,text)
    return find(tree,function(n) return n.props.text == text end) ~= nil
end
local function click(panel,key) keyed(panel.tree,key).props.onClick() end
local function groups(tree)
    local keys = {}
    for _, chip in ipairs(tree.children) do keys[#keys+1] = chip.props.key end
    return keys
end

local ids = {"claudeWork","codexPersonal","codexWork","antigravityWork","antigravityPersonal","grok","openRouter"}
local function sample()
    local d = {version = 1,pins = {},overview = {},details = {},history = {},billing = {},
        hosts = {"local"}, preferences = {order = ids, enabled = ids, windows = {claudeWork = "Weekly"}}}
    for i,id in ipairs(ids) do
        local row = {id = id, title = id, value = tostring(i*10) .. "%", remaining = i*10, stale = false}
        if id == "claudeWork" then row.reset = "Resets Tue 9:38 PM · 3d 20h" end
        d.pins[#d.pins+1] = row
        d.overview[#d.overview+1] = row
        if id ~= "openRouter" then
            local detail = {id = id,title = id,value = row.value,state = "observed",source = "Fixture",windows = {
                {label = "Weekly",remaining = i*10,value = row.value,expired = false,pace = "On track",delta = 2}},
                sections = {{title = "Reset credits",rows = {{title = "Inventory",value = "2 available"}}}},
                link = {title = "Open usage",url = "https://claude.ai/settings/usage"}}
            if id == "claudeWork" or id == "grok" then detail.connected = false end
            d.details[#d.details+1] = detail
        end
    end
    table.insert(d.overview,7,{id = "grokBot",title = "Grok Bot",value = "19%",stale = false})
    return d
end

local g1 = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"
local g2 = "bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb"
local function interactions()
    local h, d = shell(), sample()
    d.details[1].windows[1].remaining, d.details[1].windows[1].value = 0.4, "<1%"
    d.details[6].connected = nil
    d.pins[2].remaining, d.pins[3].remaining, d.pins[3].stale = 25, 25, true
    d.pins[4].remaining, d.pins[5].remaining, d.pins[6].remaining = 100, 0, nil
    d.pins[6].value, d.pins[6].stale = "Reset", true
    local service, bar, twin, panel = h:load("service"), h:load("bar"), h:load("bar"), h:load("panel")
    check(#h.streams == 1 and #h.calls == 0, "only service can spawn helper")
    check(contains(bar.tree,"PF"), "no unverified startup readings")
    h:send("ready",1,g1)
    h:answer(h:take("display"),g1,1,d)
    check(#groups(twin.tree) == 7, "all seven fitted pins")
    local function disc(id)
        return find(keyed(twin.tree,id),function(n) return n.props.fontFamily == "PromptFuel Usage Disc" end)
    end
    check(disc(ids[2]) and disc(ids[2]).props.text == utf8.char(0xE000+25), "25% uses the clockwise quarter disc")
    check(disc(ids[3]).props.text == utf8.char(0xE000+101+25), "cached usage has a dashed perimeter")
    check(disc(ids[4]).props.text == utf8.char(0xE000+100) and disc(ids[5]).props.text == utf8.char(0xE000),
        "full and empty discs remain distinct")
    check(not disc(ids[6]), "an unknown allowance has no disc")
    local reset = keyed(twin.tree,ids[6])
    local cachedTip = false
    for _, t in ipairs(twin.tooltip) do cachedTip = cachedTip or (t.key == ids[6] and t.value:find("Cached",1,true) ~= nil) end
    check(find(reset,function(n) return n.props.text == "Reset" end).props.color == "on_surface_variant" and cachedTip
        and not find(reset,function(n) return n.kind == "glyph" end), "a cached reading without a disc stays marked")
    bar.onClick(); check(h.panels == 1,"real bar hook toggles target")
    panel.onOpen(); h:answer(h:take("opened"),g1,1)
    check(keyed(panel.tree,"account-grokBot"), "non-default profile reachable")
    check(contains(keyed(panel.tree,"account-claudeWork"),"Resets Tue 9:38 PM · 3d 20h"),"overview row shows the next reset")
    click(panel,"account-grokBot")
    check(not find(panel.tree,function(n) return n.props.key == "grant-grok" end),"unavailable backend offers no connection")
    click(panel,"back"); click(panel,"account-claudeWork")
    check(contains(panel.tree,"<1%"),"window uses the shared Swift boundary percentage")
    check(contains(panel.tree,"2 available") and contains(panel.tree,"On track"),"detail credit and pace")
    click(panel,"grant-claudeWork"); local grant = h:take("connect")
    check(grant.argv[5] == "claudeWork" and grant.timeout <= 60000, "owner-scoped connection")
    h:answer(grant,g1,1)
    click(panel,"settings")
    keyed(panel.tree,"window-claudeWork").props.onChange("0")
    local win = h:take("window")
    check(win.argv[5] == "claudeWork" and win.argv[6] == "auto", "automatic window")
    h:answer(win,g1,1)
    keyed(panel.tree,"pin-grok").props.onChange("false")
    local pin = h:take("pin"); check(pin.argv[5] == "grok" and pin.argv[6] == "off","pin command")
    h:answer(pin,g1,1)
    click(panel,"preview"); check(h.intervals.bar == 40,"refresh preview starts frames")
    h.motion = false; bar.update(); panel.onConfigChanged()
    check(h.intervals.bar == 30000 and not keyed(panel.tree,"preview").props.enabled,"honors reduced motion")
    h.width = 440; bar.update()
    check(#groups(bar.tree) == 2 and bar.tooltip[#bar.tooltip].value == "5","narrow strip fits leading pins")
    h.vertical = true; bar.update(); check(bar.tree.kind == "column","vertical bar")
    h.dark = false; bar.update()
    check(find(bar.tree,function(n) return n.props.path and n.props.path:match("light.svg$") end),"light-theme marks")
    panel.onKey("2",true); check(contains(panel.tree,"Awaiting completed UTC days."),"empty history")
    local history = {days=7, host="all", start=0, ["end"]=3*86400, sections={}, buckets={
        {date=0,tokens=40,partial=false}, {date=86400,tokens=20,partial=true}, {date=2*86400,partial=true}}}
    local rows = panel.require("./reports.luau").history({hosts={"local"},history={history},billing={}},
        {host="all",days=7},function() end)
    local chart = {props={}, children=rows}
    local complete, partial, missing = keyed(chart,"day-0").children[1], keyed(chart,"day-86400").children[1],
        keyed(chart,"day-172800").children[1]
    check(complete.props.fill == "primary" and not complete.props.border, "complete history bars are solid")
    check(partial.props.fill == "on_surface_variant" and not partial.props.border and partial.props.height == 24,
        "partial days use a solid muted bar scaled to recorded tokens")
    check(missing.props.width == 3 and missing.props.height == 2, "missing days keep their dot")
    panel.onKey("3",true); check(contains(panel.tree,"API billing"),"API tab")
    panel.onClose(); h:answer(h:take("closed"),g1,1)
    h:send("heartbeat",1,g1); check(#h.calls == 0,"heartbeat has no provider or display work")
    panel.onOpen(); h:answer(h:take("opened"),g1,1); panel.onKey("3",true)
    h:send("refresh",2,g1); local obsolete = h:take("display")
    check(contains(bar.tree,"10%") and contains(panel.tree,"API billing"),"verified refresh keeps both views visible")
    h:send("change",3,g1)
    check(h.values.display == nil,"revocation clears both views before the outstanding pull completes")
    panel.onClose(); h:answer(h:take("closed"),g1,3)
    h:answer(obsolete,g1,2,d); check(contains(bar.tree,"PF"),"old projection suppressed before callback")
    h.ms = h.ms + 500; service.update()
    local newest = sample(); newest.pins = {}; h:answer(h:take("display"),g1,3,newest)
    check(contains(bar.tree,"PF") and not contains(bar.tree,"10%"),"closed panel honors new empty pins")
    service.onSuspend(); h:answer(h:take("suspend"),g1,3)
    h.ms = h.ms + 20000; service.update()
    check(#h.calls == 0 and #h.streams == 1 and h.values.display == nil,"no sleep polls")
    service.onResume(); h:answer(h:take("resume"),g1,3); h:answer(h:take("display"),g1,3,d)
    check(contains(bar.tree,"10%"),"resume re-verifies display")
    h:send("change",4,g1); local delayed = h:take("display")
    h.ms = h.ms + 10000; service.update()
    check(h.values.display == nil and h.values.health == "lost","two missed heartbeats hide private values")
    h.ms = h.ms + 1000; service.update(); h:send("ready",1,g2)
    h:answer(delayed,g1,4,d)
    check(h.values.display == nil,"old generation callback ignored")
    local newCall = h:take("display"); newCall.callback({exitCode=0,stdoutTruncated=true,stdout="bad"})
    check(h.values.display == nil and h.values.health == "protocol","truncated display rejected")
    h.ms = h.ms+30000; service.update()
    h:send("ready",1,g2); local bad = sample(); bad.secret = "fixture-private-canary"
    h:answer(h:take("display"),g2,1,bad)
    check(h.values.display == nil,"unknown display fields are never published")
    local wallet = sample()
    wallet.pins, wallet.preferences.enabled = {wallet.pins[7]}, {"openRouter"}
    local single = shell(); single:load("service")
    local walletPanel = single:load("panel")
    single:send("ready",1,g1); single:answer(single:take("display"),g1,1,wallet)
    walletPanel.onOpen()
    check(contains(walletPanel.tree,"Subscriptions") and not contains(walletPanel.tree,"Other subscriptions"),
        "wallet alone leaves one subscription group")
    local cold = shell(); local waiting = cold:load("service")
    for _ = 1,4 do
        cold.ms = cold.ms + 5000
        cold:send("heartbeat",0,g1); waiting.update()
    end
    check(#cold.streams == 1 and #cold.calls == 0,"cold startup heartbeat preserves sole owner until handshake")
    cold:send("paused",0,g1); waiting.onIpc("refresh"); waiting.onSuspend(); waiting.onResume()
    check(cold.values.health == "paused" and cold.values.display == nil and #cold.calls == 0,"corrupt saved state pauses reads and actions")
    local recovered = shell(); local owner = recovered:load("service")
    recovered:send("ready",5,g1); recovered:take("display").callback({exitCode = 1})
    recovered.ms = recovered.ms+500; owner.update()
    recovered:answer(recovered:take("display"),g1,5,d)
    check(#recovered.streams == 1 and recovered.values.health == "ready","failed health read recovers without replacing healthy lock holder")
    recovered.ms = recovered.ms+10000; owner.update()
    recovered.ms = recovered.ms+1000; owner.update()
    recovered:send("heartbeat",6,g1,1); recovered:answer(recovered:take("display"),g1,6,d)
    check(#recovered.streams == 2 and recovered.values.health == "ready","returning lock holder recovers during a competing launch")
    recovered:send("ready",1,g2,2)
    check(recovered.values.display == nil,"old projection hidden before replacement generation confirms ownership")
    recovered:answer(recovered:take("display"),g2,1,newest)
    recovered:send("change",9,g1,1)
    check(#recovered.calls == 0 and #recovered.values.display.pins == 0,"retired owner cannot overwrite new owner")
    for _, version in ipairs({"5.6.0", "5.8.0", "5.10.1", "6.0.0"}) do
        check(launcherError(version):find("cannot inspect the helper",1,true),"launcher accepts Noctalia " .. version)
    end
    local unsupported = shell()
    unsupported.preflight = {exitCode=1, stderr=launcherError("5.5.0")}
    unsupported:load("service")
    local badShell = unsupported:load("panel"); badShell.onOpen()
    check(#unsupported.streams == 0 and unsupported.values.health == "unsupportedShell" and unsupported.values.shellVersion == "5.5.0",
        "unsupported API detected before collector startup")
    check(find(badShell.tree,function(n) return n.props.text and n.props.text:find("5.5.0",1,true) end),
        "unsupported shell version reaches the panel")
    local failed = shell(); failed.files = false; local svc = failed:load("service")
    check(failed.values.health == "missingHelper" and #failed.streams == 0,"missing executable")
    failed.files = true; failed.ms = failed.ms+1000; svc.update(); failed:send("ready",1,g1)
    failed:answer(failed:take("display"),g1,1,sample()); check(failed.values.health == "ready","reinstalled helper recovered")
end

local function projected(display)
    local h = shell()
    h:load("service")
    local bar, pane = h:load("bar"), h:load("panel")
    h:send("ready",1,g1); h:answer(h:take("display"),g1,1,display)
    check(h.values.health == "ready","production projection must satisfy protocol")
    check(#groups(bar.tree) == #display.pins,"every projected pin reaches the bar")
    pane.onOpen()
    h:answer(h:take("opened"),g1,1)
    for _, row in ipairs(display.overview) do
        if row.reset then check(contains(keyed(pane.tree,"account-" .. row.id),row.reset),"projected reset renders: " .. row.id) end
    end
    for _, detail in ipairs(display.details) do
        click(pane,"account-" .. detail.id)
        for _, section in ipairs(detail.sections) do
            check(contains(pane.tree,section.title),"detail section renders: " .. detail.id .. " " .. section.title)
        end
        click(pane,"back")
    end
    click(pane,"account-grokBot")
    check(contains(pane.tree,"Dashboard allowance"),"dashboard allowance renders")
    click(pane,"back")
    click(pane,"tab-history")
    click(pane,"days-30")
    for _, section in ipairs(display.billing[1].sections) do
        if section.title == "30 completed UTC days" and section.rows[1].detail then
            check(contains(pane.tree,section.rows[1].detail),"history shows the selected period's billing detail")
        end
    end
    click(pane,"daily")
    check(find(pane.tree,function(n) return n.props.text and n.props.text:match("^%d%d%d%d%-%d%d%-%d%d$") end),
        "daily values disclose coverage")
    click(pane,"tab-api")
    for _, days in ipairs({7,30}) do
        click(pane,"days-" .. days)
        for _, p in ipairs(display.billing) do
            local card = keyed(pane.tree,"billing-" .. p.id)
            check(not p.partial or contains(card,"Partial"),"partial organization billing: " .. p.id)
            for _, section in ipairs(p.sections) do
                if section.title == days .. " completed UTC days" then
                    for _, row in ipairs(section.rows) do
                        check(contains(card,row.value),"billing period row: " .. p.id .. " " .. days)
                    end
                end
            end
        end
    end
    h:send("refresh",2,g1)
    local beforeEdit = h:take("display")
    local walletPinned = false
    for _, pin in ipairs(display.pins) do walletPinned = walletPinned or pin.id == "openRouter" end
    check(walletPinned,"the projection pins the wallet the editor must hide")
    click(pane,"key-set-openRouter")
    local change = h:take("billing")
    check(#change.argv == 6 and change.argv[5] == "openRouter" and change.argv[6] == "set","secure billing editor")
    local function onlyEditedWalletHidden()
        local shown = h.values.display
        if not shown or #shown.history == 0 or #shown.pins == 0 or #shown.billing ~= #display.billing - 1 then return false end
        for _, rows in ipairs({shown.pins, shown.overview, shown.billing}) do
            for _, row in ipairs(rows) do if row.id == "openRouter" then return false end end
        end
        return true
    end
    check(onlyEditedWalletHidden(),"billing replacement suppresses only the edited provider before editing")
    h:answer(beforeEdit,g1,2,display)
    check(onlyEditedWalletHidden(),"a reply started before the edit cannot restore the old wallet")
    h:send("change",3,g1)
    h:answer(h:take("display"),g1,3,display)
    check(onlyEditedWalletHidden(),"the pending dialog permits fresh unrelated readings and hides the edited wallet")
    h:answer(change,g1,3); h:answer(h:take("display"),g1,3,display)
    click(pane,"remove-openRouter"); click(pane,"confirm-openRouter")
    check(h:take("billing").argv[6] == "remove","confirmed removal only")
end

interactions()
if arg[1] then projected(loadJSON(arg[1])) end
print(string.format("PromptFuel Noctalia UI: %d checks passed",checks))
