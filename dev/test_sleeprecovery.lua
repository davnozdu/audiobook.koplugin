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

print("sleeprecovery: " .. checks .. " checks passed")
