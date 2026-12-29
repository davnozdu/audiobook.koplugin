--[[--
«Рая» (davnozdu/raya) talks with a child and hands the reading over to this plugin: she opens the book with
ACTION_VIEW and puts her order into the same intent. The plugin takes the order once, reads aloud with the voice
she names, and gives the talk back when «Позвать Раю» is touched or the book is over.

Extras of the order:  raya_tale — her id of the tale; raya_voice — the engine's voice for this reading;
raya_begin — «1»: from the first page.
raya_read — «1»: just read the book of this intent (she has downloaded it), with raya_voice.
Other requests come while any book, or none, is open:  raya_book — the name of a book to find and read («»: go on with
the last one), with raya_voice or without; raya_call — «1»: the user wants to talk about what is being read.
Extras of the answer: raya_state — called / ended / missing (no such book); raya_tale («» for a book she has not
opened); raya_title; raya_text — what was read last; raya_percent.
Nothing is sent otherwise. Off until the first order is allowed (setting «raya_tales»).
--]]

local Raya = {
    PACKAGE = "com.davnozdu.openvision",
    ACTIVITY = "com.davnozdu.openvision.StoryActivity",
    TEXT_BYTES = 6000,
    PAGES_BACK = 6,
}

local function androidModule()
    local ok, android = pcall(require, "android")
    if ok and android and android.app and android.jni then return android end
    return nil
end

--- The order in the intent KOReader was opened with, or nil. It is removed, so the same book opened later by hand
--- does not begin to read. [any]: also a request that is not about the file in this intent.
function Raya.take(any)
    local android = androidModule()
    if not android then return nil end
    local ffi = require("ffi")
    local order
    local ok, err = pcall(function()
        android.jni:context(android.app.activity.vm, function(jni)
            local env = jni.env
            env[0].PushLocalFrame(env, 32)
            local function jstr(s) return env[0].NewStringUTF(env, s) end
            local activity = android.app.activity.clazz
            local activity_class = env[0].GetObjectClass(env, activity)
            local intent = env[0].CallObjectMethod(env, activity,
                env[0].GetMethodID(env, activity_class, "getIntent", "()Landroid/content/Intent;"))
            if intent ~= nil and tonumber(ffi.cast("intptr_t", intent)) ~= 0 then
                local intent_class = env[0].GetObjectClass(env, intent)
                local get = env[0].GetMethodID(env, intent_class, "getStringExtra", "(Ljava/lang/String;)Ljava/lang/String;")
                local remove = env[0].GetMethodID(env, intent_class, "removeExtra", "(Ljava/lang/String;)V")
                local function extra(name)
                    local value = env[0].CallObjectMethod(env, intent, get, jstr(name))
                    if value == nil or tonumber(ffi.cast("intptr_t", value)) == 0 then return nil end
                    local chars = env[0].GetStringUTFChars(env, value, nil)
                    local s = ffi.string(chars)
                    env[0].ReleaseStringUTFChars(env, value, chars)
                    return s
                end
                local id = extra("raya_tale")
                if any and (id and id ~= "" or extra("raya_read")) then
                    -- That is for the book this intent opens, not for the one still on the screen.
                    order = nil
                elseif not any and extra("raya_read") == "1" then
                    order = { read = true, voice = extra("raya_voice") }
                    env[0].CallVoidMethod(env, intent, remove, jstr("raya_read"))
                elseif id and id ~= "" then
                    order = { id = id, voice = extra("raya_voice"), begin = extra("raya_begin") == "1" }
                    env[0].CallVoidMethod(env, intent, remove, jstr("raya_tale"))
                elseif any then
                    local book, call = extra("raya_book"), extra("raya_call")
                    if book then order = { book = book, voice = extra("raya_voice") } elseif call == "1" then order = { call = true } end
                    if order then
                        env[0].CallVoidMethod(env, intent, remove, jstr("raya_book"))
                        env[0].CallVoidMethod(env, intent, remove, jstr("raya_call"))
                    end
                end
            end
            if env[0].ExceptionCheck(env) ~= 0 then env[0].ExceptionClear(env) end
            env[0].PopLocalFrame(env, nil)
        end)
    end)
    if not ok then require("logger").warn("Raya: no order read:", err) end
    -- With a book by its name an empty voice means «the usual one», none at all «as it is now».
    if order and (order.id or order.read) and order.voice == "" then order.voice = nil end
    return order
end

--- The last [limit] bytes of [text], from the beginning of a word: never half a letter.
function Raya.tail(text, limit)
    text = (text or ""):gsub("%s+$", "")
    if #text <= limit then return text end
    text = text:sub(-limit)
    return (text:gsub("^%S*%s+", ""))
end

--- Where to begin: { xp, page_one }. The kept place counts only while its page is still the one the book opened on
--- (somebody may have read on or turned the pages since).
function Raya.start(order, doc, kept)
    if order.begin then return doc:getPageXPointer(1), true end
    if kept then
        local ok, page = pcall(doc.getPageFromXPointer, doc, kept)
        if ok and page == doc:getCurrentPage() then return kept end
    end
    return doc:getXPointer()
end

--- What was read last, for her answers about the tale: up to the end of sentence [s], or of the book without it.
function Raya.heard(doc, s)
    local ok, text = pcall(function()
        local count = doc:getPageCount()
        local page = s and s.xp0 and doc:getPageFromXPointer(s.xp0) or count
        local from = doc:getPageXPointer(math.max(1, page - Raya.PAGES_BACK))
        local to = s and s.xp1 or doc:getPageXPointer(count)
        return doc:getTextFromXPointers(from, to)
    end)
    return Raya.tail(ok and type(text) == "string" and text or "", Raya.TEXT_BYTES)
end

function Raya.percent(doc, s)
    if not s then return 100 end
    if not s.xp0 then return 1 end
    local ok, p = pcall(function() return math.floor(doc:getPageFromXPointer(s.xp0) * 100 / doc:getPageCount()) end)
    return ok and math.max(1, math.min(99, p)) or 1
end

return Raya
