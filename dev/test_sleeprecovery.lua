-- Unit tests for sleeprecovery.lua (run with luajit dev/test_sleeprecovery.lua).

package.preload["logger"] = function()
    return { warn = function() end, dbg = function() end }
end

local SR = dofile("sleeprecovery.lua")

local checks = 0
local function ok(cond, msg)
    checks = checks + 1
    assert(cond, msg or ("check #" .. checks .. " failed"))
end

local t0 = 1700000000
local trail = {
    { t = t0 - 80000, xp = "/old", page = 1, ch = "Старая", text = "Вчерашнее" },
    { t = t0, xp = "/a", page = 10, ch = "Глава 1", text = "Начало чтения" },
    { t = t0 + 600, xp = "/b", page = 12, ch = "Глава 1", text = "Середина сцены" },
    { t = t0 + 900, xp = "/c", page = 13, ch = "Глава 1", text = "Момент перед сном" },
    { t = t0 + 1800, xp = "/d", page = 18, ch = "Глава 2", text = "Уже во сне" },
    { t = t0 + 3600, xp = "/e", page = 25, ch = "Глава 3", text = "Автопауза" },
}

local session = SR.lastSession(trail)
ok(#session == 5, "lastSession should isolate the latest continuous session")
ok(session[1].xp == "/a", "first entry of latest session should be /a")

local fake_settings = {}
local plugin = {
    ui = {
        doc_settings = {
            readSetting = function(_, k) return fake_settings[k] end,
            saveSetting = function(_, k, v) fake_settings[k] = v end,
        },
    },
}

-- 1. Watch sleep match with 5 min rewind buffer.
local status = {
    buffer_minutes = 5,
    acknowledged_at = 0,
    watch_sessions = {
        { start = (t0 + 1200) * 1000, ["end"] = (t0 + 25000) * 1000, source = "Pixel Watch / Fitbit" },
    },
}
local m = SR.findMatch(plugin, session, status)
ok(m ~= nil, "expected watch match")
ok(m.source == "watch", "expected watch source")
ok(m.label == "Pixel Watch / Fitbit", "expected Pixel Watch label")
ok(m.entry.xp == "/c", "expected rewind to /c (t0 + 900)")
ok(m.extra_min == 40, "expected 40 extra minutes after sleep onset")
ok(m.acked == false, "should not be acknowledged yet")

-- 2. Acknowledged sleep session is marked acked.
status.acknowledged_at = (t0 + 1200) * 1000
local m_ack = SR.findMatch(plugin, session, status)
ok(m_ack ~= nil and m_ack.acked == true, "acknowledged session must report acked=true")

-- 3. Smart Pause fallback when no watch sleep overlaps.
local fb = SR.findMatch(plugin, session, {
    buffer_minutes = 5,
    watch_sessions = {},
    last_auto_pause = (t0 + 3600) * 1000,
    last_activity = (t0 + 900) * 1000,
})
ok(fb ~= nil and fb.source == "autopause", "expected Smart Pause fallback")
ok(fb.entry.xp == "/b", "expected rewind to /b (t0 + 600)")

-- 4. Unrelated sleep from a previous day returns nil.
local none = SR.findMatch(plugin, session, {
    buffer_minutes = 5,
    watch_sessions = {
        { start = (t0 - 90000) * 1000, ["end"] = (t0 - 65000) * 1000, source = "Pixel Watch / Fitbit" },
    },
})
ok(none == nil, "unrelated sleep session must not match")

-- 5. The dialogs, with mock widgets: whatever the listener answers, reading starts.
local shown, later = {}, {}
package.preload["ui/uimanager"] = function()
    return { show = function(_, d) shown[#shown + 1] = d end, close = function() end,
        scheduleIn = function(_, _, f) later[#later + 1] = f end }
end
package.preload["ui/widget/buttondialog"] = function() return { new = function(_, o) return o end } end
package.preload["ui/widget/infomessage"] = function() return { new = function(_, o) return o end } end
package.preload["ui/event"] = function() return { new = function(_, n, a) return { n, a } end } end

local now = os.time()
local n0 = now - 8 * 3600
local function press(pattern)
    for _, row in ipairs(shown[#shown].buttons) do
        for _, b in ipairs(row) do
            if b.text:find(pattern, 1, true) then return b.callback() end
        end
    end
    error("no button " .. pattern)
end
local function book()
    local settings = { [SR.SETTING_TRAIL] = {} }
    for i = 0, 40 do
        settings[SR.SETTING_TRAIL][i + 1] = { t = n0 + i * 90, xp = "/x" .. i, page = i, ch = "c", text = "t" .. i }
    end
    local p = { started = 0, acks = 0, settings = settings }
    p.ui = { rolling = true, document = {}, handleEvent = function() end, doc_settings = {
        readSetting = function(_, k) return settings[k] end,
        saveSetting = function(_, k, v) settings[k] = v end,
    } }
    p.getSetting = function(_, _, d) return d end
    p.status = { buffer_minutes = 5, watch_sessions = { { start = (n0 + 1200) * 1000, ["end"] = now * 1000, source = "W" } } }
    p._mytts = { available = function() return true end, sleepStatus = function() return p.status end,
        sleepAck = function() p.acks = p.acks + 1 end, recapRange = function() return false end, recap = function() return false end }
    p.startReadAlong = function(self, _, _, anchor)
        if not anchor and SR.checkOnStart(self, function() self:startReadAlong() end) then return end
        self.started = self.started + 1
        self.anchor = anchor
    end
    shown, later = {}, {}
    return p
end

local p = book()
p:startReadAlong()
ok(p.started == 0 and #shown == 1, "the dialog waits for an answer")
press("Выбрать другое время"); press("Отмена")
ok(p.started == 1 and #shown == 2, "cancel in the time picker must start reading, not the same dialog again")
ok(not p._sleep_answered, "the answer is good for one start only")

p = book()
p:startReadAlong(); press("Выбрать другое время")
shown[#shown].buttons[3][1].callback(); press("Вернуться к")
for _, f in ipairs(later) do f() end
ok(p.started == 1 and p.anchor and p.acks == 1, "a hand-picked time starts reading there and settles the night")

p = book()
p:startReadAlong(); press("Что я пропустил")
ok(p.started == 1, "no recap possible: reading goes on")
p = book()
p:startReadAlong(); press("Вернуться и напомнить")
for i = 1, 5 do if later[i] then later[i]() end end
ok(p.started == 1, "no reminder possible: reading goes on")

p = book()
p._app_in_background = true
p:startReadAlong()
ok(p.started == 1 and #shown == 0, "no dialog behind a dark screen")

-- 6. «Я уснул» after a few morning sentences still finds the night, after an hour of reading it does not.
p = book()
local t = p.settings[SR.SETTING_TRAIL]
t[#t + 1] = { t = now - 200, xp = "/m1", page = 41 }
t[#t + 1] = { t = now - 100, xp = "/m2", page = 41 }
ok(#SR.recentSessions(t) == 2, "the night before is still looked at")
SR.openManual(p)
ok(shown[1].title:find("По часам", 1, true), "the night must be offered")
for i = 1, 40 do t[#t + 1] = { t = now + i * 90, xp = "/m", page = 42 } end
ok(#SR.recentSessions(t) == 1, "read on for an hour: only the present session")

-- 7. The order in main.lua: the check first, the activity after it, and also on resume.
local f = assert(io.open("main.lua")); local src = f:read("*a"); f:close()
local body = src:match("function Audiobook:startReadAlong%(.-\nend\n")
ok(body:find("checkOnStart", 1, true) < body:find("sleepActivity", 1, true), "start: activity must not come before the check")
body = src:match("function Audiobook:resumeReadAlong%(.-\nend\n")
ok(body:find("checkOnStart", 1, true) < body:find("sleepActivity", 1, true), "resume: activity must not come before the check")

print("sleeprecovery: " .. checks .. " checks passed")
