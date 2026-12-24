--[[--
Sleep recovery for KOReader + Skaz (Pixel Watch / Health Connect + Smart Pause).

Records lightweight reading breadcrumbs (timestamp -> xpointer / page / chapter / snippet)
into the book's own doc_settings while reading aloud, queries Skaz's SmartBookProvider for
watch sleep sessions (Health Connect: sleep stages, heart rate, steps) or Smart Pause, and
offers a one-tap return to where the listener fell asleep — or a short Smart Book recap of
what was missed while asleep.
--]]

local logger = require("logger")

local SleepRecovery = {
    SETTING_TRAIL = "mytts_sleep_trail",
    SETTING_ACK = "mytts_sleep_ack",
    MIN_RECORD_INTERVAL_S = 90,
    FLUSH_INTERVAL_S = 300,
    SESSION_GAP_S = 45 * 60,
    MAX_TRAIL = 120,
    MIN_BREAK_FOR_PROMPT_S = 15 * 60,
    LOOKBACK_S = 36 * 3600,
    READ_ON_LIMIT_S = 30 * 60,
}

local function formatTime(ts)
    if not ts or ts <= 0 then return "?" end
    return os.date("%H:%M", math.floor(ts))
end

local function cleanSnippet(text)
    if type(text) ~= "string" then return "" end
    local s = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #s > 90 then
        s = s:sub(1, 90):gsub("[\192-\255][\128-\191]*$", "") .. "…"
    end
    return s
end

local function chapterOf(plugin, page)
    local ui = plugin and plugin.ui
    if not (ui and ui.toc and page) then return "" end
    local ok, title = pcall(function() return ui.toc:getTocTitleByPage(page) end)
    if ok and type(title) == "string" then return title end
    return ""
end

local function loadTrail(plugin)
    if plugin._sleep_trail then return plugin._sleep_trail end
    local ds = plugin.ui and plugin.ui.doc_settings
    local raw = ds and ds:readSetting(SleepRecovery.SETTING_TRAIL)
    local trail = {}
    if type(raw) == "table" then
        for _, e in ipairs(raw) do
            if type(e) == "table" and tonumber(e.t) then
                table.insert(trail, e)
            end
        end
    end
    plugin._sleep_trail = trail
    return trail
end

--- Saves in-memory breadcrumbs to the book's doc_settings (called on pause/stop and periodically).
function SleepRecovery.flush(plugin)
    if not (plugin and plugin._sleep_trail_dirty and plugin._sleep_trail) then return end
    local ds = plugin.ui and plugin.ui.doc_settings
    if not ds then return end
    plugin._sleep_trail_dirty = false
    plugin._sleep_trail_flushed_t = os.time()
    pcall(function() ds:saveSetting(SleepRecovery.SETTING_TRAIL, plugin._sleep_trail) end)
end

--- Called when a new document is opened/closed so cached trail never leaks across books.
function SleepRecovery.resetBookCache(plugin)
    if not plugin then return end
    SleepRecovery.flush(plugin)
    plugin._sleep_trail = nil
    plugin._sleep_trail_dirty = false
    plugin._sleep_trail_last_t = nil
    plugin._sleep_trail_last_ch = nil
end

--- Records a breadcrumb while read-aloud is playing (throttled to every 90 s or on chapter change).
function SleepRecovery.notePosition(plugin, sentence)
    if not (plugin and sentence) then return end
    local now = os.time()
    local sc = plugin.sync_controller
    local page = sentence.page
    if not page and sc and sc._pageOf then
        pcall(function() page = sc:_pageOf(sentence) end)
    end
    if not page and plugin.ui and plugin.ui.getCurrentPage then
        pcall(function() page = plugin.ui:getCurrentPage() end)
    end
    local ch = chapterOf(plugin, page)
    local changed_ch = ch ~= "" and ch ~= plugin._sleep_trail_last_ch
    if not changed_ch and plugin._sleep_trail_last_t and (now - plugin._sleep_trail_last_t) < SleepRecovery.MIN_RECORD_INTERVAL_S then
        return
    end
    local trail = loadTrail(plugin)
    local entry = {
        t = now,
        xp = sentence.xp0 or sentence.from,
        page = page,
        ch = ch,
        text = cleanSnippet(sentence.text),
    }
    table.insert(trail, entry)
    while #trail > SleepRecovery.MAX_TRAIL do
        table.remove(trail, 1)
    end
    plugin._sleep_trail_last_t = now
    plugin._sleep_trail_last_ch = ch
    plugin._sleep_trail_dirty = true
    if not plugin._sleep_trail_flushed_t or (now - plugin._sleep_trail_flushed_t) >= SleepRecovery.FLUSH_INTERVAL_S then
        SleepRecovery.flush(plugin)
    end
end

--- Extracts the most recent continuous reading session from [trail] (breaks <= 45 min).
function SleepRecovery.lastSession(trail)
    if not trail or #trail == 0 then return {} end
    local start_idx = #trail
    while start_idx > 1 and (trail[start_idx].t - trail[start_idx - 1].t) <= SleepRecovery.SESSION_GAP_S do
        start_idx = start_idx - 1
    end
    local out = {}
    for i = start_idx, #trail do
        table.insert(out, trail[i])
    end
    return out
end

--- The sessions a night is looked for in, the latest first: the one before still counts while little has been read
--- since (some sentences in the morning before «Я уснул» was opened).
function SleepRecovery.recentSessions(trail)
    local last = SleepRecovery.lastSession(trail)
    if #last == 0 then return {} end
    local out = { last }
    local rest = {}
    for i = 1, #trail - #last do rest[i] = trail[i] end
    local before = SleepRecovery.lastSession(rest)
    if #before > 0 and last[#last].t - last[1].t <= SleepRecovery.READ_ON_LIMIT_S
            and last[#last].t - before[#before].t <= SleepRecovery.LOOKBACK_S then
        out[2] = before
    end
    return out
end

--- Finds the trail entry at or immediately before [target_t].
function SleepRecovery.findAt(session, target_t)
    if not session or #session == 0 then return nil end
    local best = nil
    for _, e in ipairs(session) do
        if e.t <= target_t then
            best = e
        else
            break
        end
    end
    return best or session[1]
end

local function isAcked(plugin, sleep_s, status)
    local ds = plugin.ui and plugin.ui.doc_settings
    local local_ack = ds and tonumber(ds:readSetting(SleepRecovery.SETTING_ACK)) or 0
    local skaz_ack = status and tonumber(status.acknowledged_at) and math.floor(status.acknowledged_at / 1000) or 0
    if local_ack > 0 and math.abs(local_ack - sleep_s) < 15 * 60 then return true end
    if skaz_ack > 0 and math.abs(skaz_ack - sleep_s) < 15 * 60 then return true end
    return false
end

local function acknowledge(plugin, sleep_s)
    if not sleep_s or sleep_s <= 0 then return end
    local ds = plugin.ui and plugin.ui.doc_settings
    if ds then pcall(function() ds:saveSetting(SleepRecovery.SETTING_ACK, math.floor(sleep_s)) end) end
    local MyTTS = plugin._mytts
    if MyTTS and MyTTS.sleepAck then pcall(MyTTS.sleepAck, math.floor(sleep_s) * 1000) end
end

--- Matches Skaz's watch sleep / Smart Pause status against this book's last reading session.
function SleepRecovery.findMatch(plugin, session, status)
    if not (session and #session > 0 and status) then return nil end
    local first_t = session[1].t
    local last_t = session[#session].t
    local buffer_s = (tonumber(status.buffer_minutes) or 5) * 60

    -- 1. Check watch sleep sessions from Health Connect (sleep stages or HR+steps fallback).
    local sessions = status.watch_sessions
    if type(sessions) ~= "table" or #sessions == 0 then
        if tonumber(status.watch_sleep_start) and status.watch_sleep_start > 0 then
            sessions = {{ start = status.watch_sleep_start, ["end"] = status.watch_sleep_end or 0, source = status.watch_source or "Часы" }}
        else
            sessions = {}
        end
    end

    local best_watch = nil
    for _, w in ipairs(sessions) do
        local start_s = math.floor((tonumber(w.start) or 0) / 1000)
        if start_s > 0 and start_s >= (first_t - 15 * 60) and start_s <= (last_t + 15 * 60) then
            if not best_watch or start_s > best_watch.start_s then
                best_watch = {
                    start_s = start_s,
                    end_s = math.floor((tonumber(w["end"]) or 0) / 1000),
                    source = w.source or "Часы",
                }
            end
        end
    end

    if best_watch then
        local target_t = math.max(first_t, best_watch.start_s - buffer_s)
        local entry = SleepRecovery.findAt(session, target_t)
        local extra_min = math.max(0, math.floor((last_t - best_watch.start_s) / 60))
        return {
            source = "watch",
            label = best_watch.source,
            sleep_s = best_watch.start_s,
            target_t = target_t,
            entry = entry,
            extra_min = extra_min,
            acked = isAcked(plugin, best_watch.start_s, status),
        }
    end

    -- 2. Fallback: Smart Pause fired during this reading session.
    local auto_s = math.floor((tonumber(status.last_auto_pause) or 0) / 1000)
    if auto_s > 0 and auto_s >= (first_t - 5 * 60) and auto_s <= (last_t + 10 * 60) then
        local act_s = math.floor((tonumber(status.last_activity) or 0) / 1000)
        local guess_s
        if act_s >= first_t and act_s <= auto_s then
            guess_s = act_s
        else
            local half = math.min(30 * 60, math.max(10 * 60, math.floor((auto_s - first_t) / 2)))
            guess_s = math.max(first_t, auto_s - half)
        end
        local target_t = math.max(first_t, guess_s - buffer_s)
        local entry = SleepRecovery.findAt(session, target_t)
        local extra_min = math.max(0, math.floor((last_t - guess_s) / 60))
        return {
            source = "autopause",
            label = "Умная пауза",
            sleep_s = auto_s,
            target_t = target_t,
            entry = entry,
            extra_min = extra_min,
            acked = isAcked(plugin, auto_s, status),
        }
    end

    return nil
end

--- Jumps KOReader to [entry]'s exact xpointer (or page).
function SleepRecovery.jumpTo(plugin, entry)
    if not (plugin and entry) then return false end
    local Event = require("ui/event")
    local ui = plugin.ui
    if not (ui and ui.document) then return false end
    if plugin.sync_controller and plugin.sync_controller.stop then
        pcall(plugin.sync_controller.stop, plugin.sync_controller)
    end
    if entry.xp and ui.rolling then
        ui:handleEvent(Event:new("GotoXPointer", entry.xp, entry.xp))
        return true
    elseif entry.page then
        ui:handleEvent(Event:new("GotoPage", entry.page))
        return true
    end
    return false
end

--- Extracts text around [entry] so Skaz's SmartMatcher can locate the exact paragraph for «Что пропустил».
local function textAtEntry(plugin, entry)
    if not (plugin and entry) then return "" end
    local ui = plugin.ui
    local doc = ui and ui.document
    if entry.xp and ui and ui.rolling and doc and doc.getTextFromXPointers and doc.getPageFromXPointer and doc.getPageXPointer then
        local ok, text = pcall(function()
            local p = doc:getPageFromXPointer(entry.xp)
            if not p then return nil end
            local p2 = math.min(p + 1, doc:getPageCount())
            local xp2 = doc:getPageXPointer(p2)
            if not xp2 then return nil end
            return doc:getTextFromXPointers(entry.xp, xp2)
        end)
        if ok and type(text) == "string" and #text > 40 then return text end
    end
    return entry.text or ""
end

local function resumeReading(plugin, entry)
    local UIManager = require("ui/uimanager")
    UIManager:scheduleIn(0.25, function()
        if entry and entry.xp and plugin.startReadAlong then
            pcall(plugin.startReadAlong, plugin, nil, nil, entry.xp)
        elseif plugin.startReadAlong then
            pcall(plugin.startReadAlong, plugin)
        end
    end)
end

--- Shows the action dialog for a chosen [entry] (either watch-detected or manually picked from trail).
function SleepRecovery.showEntryActions(plugin, opts)
    local UIManager = require("ui/uimanager")
    local ButtonDialog = require("ui/widget/buttondialog")
    local MyTTS = plugin._mytts
    local entry = opts.entry
    local match = opts.match
    local on_continue = opts.on_continue
    local session = opts.session

    local header_lines = {}
    if match then
        if match.source == "watch" then
            table.insert(header_lines, string.format("По часам (%s) сон начался около %s.", match.label, formatTime(match.sleep_s)))
        else
            table.insert(header_lines, string.format("Сработала %s (%s).", match.label, formatTime(match.sleep_s)))
        end
        if match.extra_min and match.extra_min >= 2 then
            table.insert(header_lines, string.format("Книга продолжала читать ещё ~%d мин.", match.extra_min))
        end
    end
    local place_desc = formatTime(entry.t)
    if entry.ch and entry.ch ~= "" then place_desc = place_desc .. " · " .. entry.ch end
    if entry.page then place_desc = place_desc .. string.format(" (стр. %d)", entry.page) end
    table.insert(header_lines, "Точка возврата: " .. place_desc)
    if entry.text and entry.text ~= "" then
        table.insert(header_lines, "«" .. entry.text .. "»")
    end

    local dialog
    local function doneAck()
        if match and match.sleep_s then acknowledge(plugin, match.sleep_s) end
    end

    local buttons = {
        {{
            text = string.format("Вернуться к %s и продолжить", formatTime(entry.t)),
            callback = function()
                UIManager:close(dialog)
                doneAck()
                SleepRecovery.jumpTo(plugin, entry)
                resumeReading(plugin, entry)
            end,
        }},
        {{
            text = "Вернуться и напомнить (перед сном)",
            callback = function()
                UIManager:close(dialog)
                doneAck()
                SleepRecovery.jumpTo(plugin, entry)
                UIManager:scheduleIn(0.3, function()
                    -- No recap possible (no text on the page, Skaz not answering): reading goes on all the same.
                    if not (MyTTS and MyTTS.recap and
                            MyTTS.recap(plugin, "BEFORE_SLEEP", function() resumeReading(plugin, entry) end)) then
                        resumeReading(plugin, entry)
                    end
                end)
            end,
        }},
        {{
            text = "Что я пропустил во сне (кратко)",
            callback = function()
                UIManager:close(dialog)
                doneAck()
                local from_text = textAtEntry(plugin, entry)
                if not (MyTTS and MyTTS.recapRange and MyTTS.recapRange(plugin, "MISSED", from_text, on_continue))
                        and on_continue then
                    pcall(on_continue)
                end
            end,
        }},
    }

    if session and #session > 1 then
        table.insert(buttons, {{
            text = "Выбрать другое время из истории",
            callback = function()
                UIManager:close(dialog)
                SleepRecovery.showTrailPicker(plugin, session, on_continue, match)
            end,
        }})
    end

    table.insert(buttons, {{
        text = on_continue and "Остаться здесь и читать" or "Закрыть",
        callback = function()
            UIManager:close(dialog)
            doneAck()
            if on_continue then pcall(on_continue) end
        end,
    }})

    dialog = ButtonDialog:new{
        title = table.concat(header_lines, "\n"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

--- Lets the listener pick any breadcrumb from the recent session manually (works even without a watch).
--- [match]: the detected sleep the picker was opened from; a place chosen for it settles that sleep.
function SleepRecovery.showTrailPicker(plugin, session, on_continue, match)
    local UIManager = require("ui/uimanager")
    local ButtonDialog = require("ui/widget/buttondialog")
    local InfoMessage = require("ui/widget/infomessage")
    if not session or #session == 0 then
        UIManager:show(InfoMessage:new{ text = "История позиций чтения для этой книги пока пуста.", timeout = 3 })
        if on_continue then pcall(on_continue) end
        return
    end
    local dialog
    local buttons = {}
    -- Show newest first, up to 10 evenly-spaced points so the dialog fits any screen.
    local step = math.max(1, math.floor(#session / 10))
    local shown = {}
    for i = #session, 1, -step do
        table.insert(shown, session[i])
        if #shown >= 10 then break end
    end
    for _, entry in ipairs(shown) do
        local label = formatTime(entry.t)
        if entry.ch and entry.ch ~= "" then label = label .. " · " .. entry.ch
        elseif entry.page then label = label .. string.format(" · стр. %d", entry.page) end
        if entry.text and entry.text ~= "" then
            local short = entry.text:sub(1, 36):gsub("[\192-\255][\128-\191]*$", "")
            label = label .. " — " .. short
        end
        table.insert(buttons, {{
            text = label,
            callback = function()
                UIManager:close(dialog)
                SleepRecovery.showEntryActions(plugin, { entry = entry, match = match, session = session, on_continue = on_continue })
            end,
        }})
    end
    table.insert(buttons, {{
        text = "Отмена",
        callback = function()
            UIManager:close(dialog)
            if on_continue then pcall(on_continue) end
        end,
    }})
    dialog = ButtonDialog:new{
        title = "Выберите время, когда вы ещё не спали",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

--- Manual menu action: «Я уснул (по часам)».
function SleepRecovery.openManual(plugin)
    local UIManager = require("ui/uimanager")
    local InfoMessage = require("ui/widget/infomessage")
    local trail = loadTrail(plugin)
    local session = SleepRecovery.lastSession(trail)
    local MyTTS = plugin._mytts
    local status = nil
    if MyTTS and MyTTS.sleepStatus then
        for i, s in ipairs(SleepRecovery.recentSessions(trail)) do
            -- Health Connect is read afresh once; the next question only adds the pulse of the earlier session.
            status = MyTTS.sleepStatus(i == 1, s[1].t * 1000, s[#s].t * 1000) or status
            local match = SleepRecovery.findMatch(plugin, s, status)
            if match and match.entry then
                SleepRecovery.showEntryActions(plugin, { entry = match.entry, match = match, session = s })
                return true
            end
        end
    end
    if #session > 0 then
        if status and not status.watch_connected then
            UIManager:show(InfoMessage:new{
                text = "Часы не подключены в Skaz (Меню → Таймер сна → Подключить Health Connect). Можно выбрать время вручную.",
                timeout = 4,
            })
        end
        SleepRecovery.showTrailPicker(plugin, session, nil)
        return true
    end
    UIManager:show(InfoMessage:new{
        text = "Для этой книги ещё нет записанных точек сна. Они сохраняются автоматически во время чтения вслух.",
        timeout = 4,
    })
    return false
end

--- Automatic morning check when starting read-aloud after a break (>= 15 min).
--- Returns true when a dialog is shown (playback waits for the user's choice), false to proceed immediately.
function SleepRecovery.checkOnStart(plugin, on_continue)
    if not (plugin and plugin:getSetting("sleep_watch_recovery", true)) then return false end
    -- The start asked for by the dialog itself: whatever was answered (also «Отмена» in the time picker), reading begins.
    if plugin._sleep_answered then
        plugin._sleep_answered = nil
        return false
    end
    -- Started from the headset with the phone put away: a dialog nobody sees would only keep the book silent.
    if plugin._app_in_background then return false end
    local MyTTS = plugin._mytts
    if not (MyTTS and MyTTS.available and MyTTS.available() and MyTTS.sleepStatus) then return false end
    local trail = loadTrail(plugin)
    if #trail < 2 then return false end
    local session = SleepRecovery.lastSession(trail)
    if #session < 2 then return false end
    local last_t = session[#session].t
    -- Fast path: active listening or short pause (< 15 min) — never query Health Connect.
    if os.time() - last_t < SleepRecovery.MIN_BREAK_FOR_PROMPT_S then return false end
    -- Only check recent sessions (within 36 hours).
    if os.time() - last_t > 36 * 3600 then return false end

    local status = MyTTS.sleepStatus(false, session[1].t * 1000, last_t * 1000)
    local match = SleepRecovery.findMatch(plugin, session, status)
    if not (match and match.entry and not match.acked) then return false end
    -- Skip prompting if playback stopped right as the user fell asleep (< 2 min extra) and entry is already current.
    if match.source == "watch" and (match.extra_min or 0) < 2 then return false end

    logger.warn("SleepRecovery: detected sleep during reading (", match.label, "), offering recovery")
    SleepRecovery.showEntryActions(plugin, {
        entry = match.entry,
        match = match,
        session = session,
        on_continue = on_continue and function()
            plugin._sleep_answered = true
            local ok, err = pcall(on_continue)
            plugin._sleep_answered = nil
            if not ok then logger.warn("SleepRecovery: could not go on reading:", err) end
        end,
    })
    return true
end

return SleepRecovery
