--[[--
Android MediaSession bridge for headset / AirPods stem AVRCP buttons.

Loads android/media_session_helper.dex (MediaSessionHelper) and exposes a
poll-friendly API so Lua does not need Java callbacks.

@module androidmediasession
--]]

local ffi = require("ffi")
local logger = require("logger")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local Wake = require("audiobook_wakeup")

local AndroidMediaSession = {}

AndroidMediaSession.CMD_NONE = 0
AndroidMediaSession.CMD_PLAY_PAUSE = 1
AndroidMediaSession.CMD_PLAY = 2
AndroidMediaSession.CMD_PAUSE = 3
AndroidMediaSession.CMD_STOP = 4
AndroidMediaSession.CMD_NEXT = 5
AndroidMediaSession.CMD_PREV = 6
-- Phone call / audio focus interruption (see MediaSessionHelper.java).
AndroidMediaSession.CMD_INTERRUPT_PAUSE = 7
AndroidMediaSession.CMD_INTERRUPT_RESUME = 8
-- Headphones unplugged / Bluetooth gone (newer helper): pause instead of going on through the speaker.
AndroidMediaSession.CMD_NOISY = 9

local function checkException(env)
    if env[0].ExceptionCheck(env) ~= 0 then
        env[0].ExceptionDescribe(env)
        env[0].ExceptionClear(env)
        return true
    end
    return false
end

local function getMethod(env, clazz, name, sig)
    local mid = env[0].GetMethodID(env, clazz, name, sig)
    if checkException(env) or mid == nil then return nil end
    local ok, nullish = pcall(function()
        return tonumber(ffi.cast("intptr_t", mid)) == 0
    end)
    if ok and nullish then return nil end
    return mid
end

local function fileExists(path)
    local f = io.open(path, "r")
    if f then f:close() return true end
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs and lfs.attributes then
        return lfs.attributes(path, "mode") == "file"
    end
    return false
end

function AndroidMediaSession:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    o._android = nil
    o._helper_ref = nil
    o._helper_class = nil
    o._method = {}
    o._initialized = false
    o._poll_gen = 0
    o._plugin = nil
    return o
end

function AndroidMediaSession:init(plugin_dir)
    if self._initialized then return true end

    local Device = require("device")
    if not (Device.isAndroid and Device:isAndroid()) then
        return false
    end

    local ok, android = pcall(require, "android")
    if not ok or not android then
        logger.err("AndroidMediaSession: cannot load android module")
        return false
    end
    self._android = android

    plugin_dir = (plugin_dir or "."):gsub("//+", "/"):gsub("/+$", "")
    -- Prefer uniquely-named dex builds when present (MTP same-name overwrite is flaky).
    local dex_path = nil
    for _, name in ipairs({
        "media_session_helper.fix27.dex",
        "media_session_helper.fix25.dex",
        "media_session_helper.v25.dex",
        "media_session_helper.dex",
    }) do
        local candidate = plugin_dir .. "/android/" .. name
        if fileExists(candidate) then
            dex_path = candidate
            break
        end
    end
    if not dex_path then
        logger.warn("AndroidMediaSession: dex not found under", plugin_dir .. "/android/")
        return false
    end
    logger.warn("AndroidMediaSession: loading dex", dex_path)

    local cache_dir = nil
    pcall(function()
        cache_dir = android.getExternalDir("cache") or android.getExternalDir("files")
    end)
    if not cache_dir or cache_dir == "" then
        cache_dir = plugin_dir .. "/cache"
    end
    local opt_dir = cache_dir .. "/audiobook"
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and lfs.mkdir then
        pcall(lfs.mkdir, cache_dir)
        pcall(lfs.mkdir, opt_dir)
    else
        os.execute('mkdir -p "' .. opt_dir:gsub('"', '\\"') .. '" 2>/dev/null')
    end

    local load_ok = false
    android.jni:context(android.app.activity.vm, function(jni)
        local env = jni.env

        local ctx_class = env[0].GetObjectClass(env, android.app.activity.clazz)
        if checkException(env) or ctx_class == nil then return end
        local get_cl = env[0].GetMethodID(env, ctx_class,
            "getClassLoader", "()Ljava/lang/ClassLoader;")
        env[0].DeleteLocalRef(env, ctx_class)
        if checkException(env) or get_cl == nil then return end
        local parent_cl = env[0].CallObjectMethod(env,
            android.app.activity.clazz, get_cl)
        if checkException(env) or parent_cl == nil then return end

        local dcl_class = env[0].FindClass(env, "dalvik/system/DexClassLoader")
        if checkException(env) or dcl_class == nil then
            env[0].DeleteLocalRef(env, parent_cl)
            return
        end
        local dcl_init = env[0].GetMethodID(env, dcl_class, "<init>",
            "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/ClassLoader;)V")
        if checkException(env) or dcl_init == nil then
            env[0].DeleteLocalRef(env, parent_cl)
            env[0].DeleteLocalRef(env, dcl_class)
            return
        end

        local j_dex = env[0].NewStringUTF(env, dex_path)
        local j_opt = env[0].NewStringUTF(env, opt_dir)
        local dcl = env[0].NewObject(env, dcl_class, dcl_init,
            j_dex, j_opt, nil, parent_cl)
        env[0].DeleteLocalRef(env, j_dex)
        env[0].DeleteLocalRef(env, j_opt)
        env[0].DeleteLocalRef(env, parent_cl)
        env[0].DeleteLocalRef(env, dcl_class)
        if checkException(env) or dcl == nil then
            logger.err("AndroidMediaSession: DexClassLoader failed")
            return
        end

        local cl_class = env[0].GetObjectClass(env, dcl)
        local load_class = env[0].GetMethodID(env, cl_class,
            "loadClass", "(Ljava/lang/String;)Ljava/lang/Class;")
        env[0].DeleteLocalRef(env, cl_class)
        if checkException(env) or load_class == nil then
            env[0].DeleteLocalRef(env, dcl)
            return
        end

        local j_name = env[0].NewStringUTF(env,
            "org.koreader.plugin.audiobook.MediaSessionHelper")
        local helper_class = env[0].CallObjectMethod(env, dcl, load_class, j_name)
        env[0].DeleteLocalRef(env, j_name)
        env[0].DeleteLocalRef(env, dcl)
        if checkException(env) or helper_class == nil then
            logger.err("AndroidMediaSession: loadClass failed")
            return
        end

        local init = getMethod(env, helper_class, "<init>",
            "(Landroid/content/Context;)V")
        self._method.start = getMethod(env, helper_class,
            "start", "(Ljava/lang/String;Ljava/lang/String;)V")
        self._method.stop = getMethod(env, helper_class, "stop", "()V")
        self._method.setPlaying = getMethod(env, helper_class,
            "setPlaying", "(ZJ)V")
        self._method.setMetadata = getMethod(env, helper_class,
            "setMetadata", "(Ljava/lang/String;Ljava/lang/String;)V")
        self._method.getPendingCommand = getMethod(env, helper_class,
            "getPendingCommand", "()I")
        self._method.shutdown = getMethod(env, helper_class, "shutdown", "()V")
        -- Optional (newer helper): wake channel instead of polling.
        self._method.setWakeFd = getMethod(env, helper_class, "setWakeFd", "(I)V")

        if not init or not self._method.start or not self._method.getPendingCommand then
            logger.err("AndroidMediaSession: required methods missing")
            env[0].DeleteLocalRef(env, helper_class)
            return
        end

        local helper = env[0].NewObject(env, helper_class, init,
            android.app.activity.clazz)
        if checkException(env) or helper == nil then
            logger.err("AndroidMediaSession: constructor failed")
            env[0].DeleteLocalRef(env, helper_class)
            return
        end

        self._helper_class = env[0].NewGlobalRef(env, helper_class)
        self._helper_ref = env[0].NewGlobalRef(env, helper)
        env[0].DeleteLocalRef(env, helper)
        env[0].DeleteLocalRef(env, helper_class)
        load_ok = true
    end)

    if not load_ok then return false end
    self._initialized = true
    if self._method.setWakeFd and Wake.init() then
        local fd = Wake.fd()
        local ok, set_ok = pcall(function()
            return android.jni:context(android.app.activity.vm, function(jni)
                local args = ffi.new("jvalue[1]"); args[0].i = fd
                jni.env[0].CallVoidMethodA(jni.env, self._helper_ref, self._method.setWakeFd, args)
                return not checkException(jni.env)
            end)
        end)
        self._wake = ok and set_ok == true
    end
    logger.warn("AndroidMediaSession: ready", self._wake and "(wake channel)" or "(polling)")
    return true
end

function AndroidMediaSession:startSession(title, artist)
    if not self._initialized or not self._helper_ref then return end
    local android = self._android
    android.jni:context(android.app.activity.vm, function(jni)
        local env = jni.env
        local j_title = env[0].NewStringUTF(env, title or "Audiobook")
        local j_artist = env[0].NewStringUTF(env, artist or "")
        env[0].CallVoidMethod(env, self._helper_ref, self._method.start,
            j_title, j_artist)
        checkException(env)
        env[0].DeleteLocalRef(env, j_title)
        env[0].DeleteLocalRef(env, j_artist)
    end)
end

function AndroidMediaSession:stopSession()
    if not self._initialized or not self._helper_ref or not self._method.stop then return end
    local android = self._android
    android.jni:context(android.app.activity.vm, function(jni)
        jni.env[0].CallVoidMethod(jni.env, self._helper_ref, self._method.stop)
        checkException(jni.env)
    end)
end

function AndroidMediaSession:setPlaying(playing, pos_ms)
    if not self._initialized or not self._helper_ref or not self._method.setPlaying then return end
    local android = self._android
    android.jni:context(android.app.activity.vm, function(jni)
        local env = jni.env
        local args = ffi.new("jvalue[2]")
        args[0].z = playing and 1 or 0
        args[1].j = ffi.cast("jlong", math.floor(tonumber(pos_ms) or 0))
        env[0].CallVoidMethodA(env, self._helper_ref, self._method.setPlaying, args)
        checkException(env)
    end)
end

function AndroidMediaSession:pollCommand()
    if not self._initialized or not self._helper_ref then return self.CMD_NONE end
    local android = self._android
    local cmd = android.jni:context(android.app.activity.vm, function(jni)
        local c = jni.env[0].CallIntMethod(jni.env,
            self._helper_ref, self._method.getPendingCommand)
        if checkException(jni.env) then return 0 end
        return tonumber(c) or 0
    end)
    return cmd or self.CMD_NONE
end

--- Headphones (Bluetooth A2DP or wired) are the audio route now; nil when unknown.
function AndroidMediaSession:headphonesOn()
    local android = self._android
    if not android then return nil end
    local ok, on = pcall(function()
        return android.jni:context(android.app.activity.vm, function(jni)
            local env = jni.env
            env[0].PushLocalFrame(env, 16)
            local activity = android.app.activity.clazz
            local cls = env[0].GetObjectClass(env, activity)
            local get = env[0].GetMethodID(env, cls, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;")
            local am = env[0].CallObjectMethod(env, activity, get, env[0].NewStringUTF(env, "audio"))
            local result
            if not checkException(env) and am ~= nil and tonumber(ffi.cast("intptr_t", am)) ~= 0 then
                local am_cls = env[0].GetObjectClass(env, am)
                local a2dp = env[0].GetMethodID(env, am_cls, "isBluetoothA2dpOn", "()Z")
                local wired = env[0].GetMethodID(env, am_cls, "isWiredHeadsetOn", "()Z")
                if not checkException(env) then
                    result = env[0].CallBooleanMethod(env, am, a2dp) ~= 0 or env[0].CallBooleanMethod(env, am, wired) ~= 0
                    if checkException(env) then result = nil end
                end
            end
            env[0].PopLocalFrame(env, nil)
            return result
        end)
    end)
    if ok then return on end
    return nil
end

local function isPlaying(p)
    local sc, ms = p.sync_controller, p.media_sync
    return (sc and sc.isPlaying and sc:isPlaying()) or (ms and ms.isPlaying and ms:isPlaying()) or false
end

function AndroidMediaSession:startPolling(plugin)
    self._plugin = plugin
    self._poll_gen = (self._poll_gen or 0) + 1
    local gen = self._poll_gen
    -- Commands: on every wake from Java (instantly) and on the fallback tick below.
    local function process()
        if self._poll_gen ~= gen then return end
        for _ = 1, 3 do
            local cmd = self:pollCommand()
            if not cmd or cmd == self.CMD_NONE then return end
            self:_handle(cmd)
        end
    end
    if self._wake then
        -- Events wake KOReader by themselves (buttons, calls, unplug): no periodic tick at all.
        Wake.on("mediasession", process)
        UIManager:scheduleIn(0.2, process)   -- anything queued before the channel was set up
        return
    end
    local function tick()
        if self._poll_gen ~= gen then return end
        process()
        -- Headphones gone while playing (Bluetooth off, cable out): pause, as media apps do, instead of going on
        -- through the speaker. (With the wake channel Java reports it at once and this tick does not run.)
        local p = self._plugin
        local playing = p and isPlaying(p)
        local bg = p and p._app_in_background
        self._route_ticks = (self._route_ticks or 0) + 1
        -- The route matters only while something plays (pause on unplug); idle, it is not asked at all.
        if p and playing and self._route_ticks >= (bg and 1 or 5) then
            self._route_ticks = 0
            local on = self:headphonesOn()
            if playing and on == false and self._headphones == true then
                logger.warn("AndroidMediaSession: headphones disconnected, pausing")
                pcall(function() p:onMediaPause() end)
                playing = false
            end
            if on ~= nil then self._headphones = on end
        end
        local sc, ms = p and p.sync_controller, p and p.media_sync
        local paused = (sc and sc.isPaused and sc:isPaused()) or (ms and ms.state == "paused")
        local delay = playing and (bg and 1 or 0.2) or paused and 0.5 or (bg and 2 or 1)
        UIManager:scheduleIn(delay, tick)
    end
    UIManager:scheduleIn(0.2, tick)
end

function AndroidMediaSession:_handle(cmd)
    do
        if cmd == self.CMD_NOISY and self._plugin then
            logger.warn("AndroidMediaSession: headphones disconnected (noisy), pausing")
            local p = self._plugin
            self._headphones = false
            self._noisy_paused = true
            if isPlaying(p) then pcall(function() p:onMediaPause() end) end
        elseif (cmd == self.CMD_INTERRUPT_PAUSE or cmd == self.CMD_INTERRUPT_RESUME)
                and self._plugin then
            -- Not a button press: explicit pause/resume, no debounce/toggle.
            logger.warn("AndroidMediaSession: interruption", cmd)
            local DL = package.loaded["audiobook_debuglog"]
            if DL and DL.log then pcall(DL.log, "interrupt", cmd == self.CMD_INTERRUPT_PAUSE and "pause" or "resume") end
            local p = self._plugin
            if cmd == self.CMD_INTERRUPT_PAUSE then
                self._noisy_paused = false
                self._hp_at_interrupt = self:headphonesOn() or self._headphones == true
                pcall(function() p:onMediaPause() end)
            elseif not self._noisy_paused then
                -- Resume after transient interruptions (e.g. Gemini reading a notification) even when
                -- deprecated isBluetoothA2dpOn()/isWiredHeadsetOn() return false on Android 16 / BLE / USB-C.
                pcall(function() p:onMediaPlay(true) end)
                if p._afterInterruptionResume then
                    pcall(function() p:_afterInterruptionResume() end)
                end
            else
                if DL and DL.log then pcall(DL.log, "interrupt resume skipped: noisy disconnect") end
            end
        elseif cmd and cmd ~= self.CMD_NONE and self._plugin then
            -- Extra Lua debounce: AVRCP may still deliver a second command on
            -- the next poll tick after Java's 700ms window starts.
            local now = UIManager:getTime()
            local gap_ms = 0
            if self._last_dispatch_time then
                gap_ms = time.to_ms(now - self._last_dispatch_time) or 0
            end
            if self._last_dispatch_time and gap_ms < 750 then
                logger.warn("AndroidMediaSession: debounced command", cmd,
                    "gap_ms=", gap_ms)
            else
                self._last_dispatch_time = now
                logger.warn("AndroidMediaSession: command", cmd)
                local p = self._plugin
                -- Some headsets (AirPods Pro stem over AVRCP) repeat
                -- KEYCODE_MEDIA_PAUSE for both clicks and never send PLAY.
                -- Route every play/pause variant through the state-based
                -- toggle so the plugin's real state decides.
                if cmd == self.CMD_PLAY_PAUSE
                    or cmd == self.CMD_PLAY
                    or cmd == self.CMD_PAUSE then
                    pcall(function() p:onMediaPlayPause() end)
                elseif cmd == self.CMD_STOP then
                    pcall(function() p:onMediaStop() end)
                elseif cmd == self.CMD_NEXT then
                    pcall(function() p:onMediaNext() end)
                elseif cmd == self.CMD_PREV then
                    pcall(function() p:onMediaPrev() end)
                end
            end
        end
    end
end

function AndroidMediaSession:stopPolling()
    self._poll_gen = (self._poll_gen or 0) + 1
    Wake.off("mediasession")
    self._plugin = nil
end

function AndroidMediaSession:shutdown()
    self:stopPolling()
    self:stopSession()
    if self._helper_ref and self._android and self._method.shutdown then
        pcall(function()
            self._android.jni:context(self._android.app.activity.vm, function(jni)
                jni.env[0].CallVoidMethod(jni.env,
                    self._helper_ref, self._method.shutdown)
                checkException(jni.env)
                jni.env[0].DeleteGlobalRef(jni.env, self._helper_ref)
            end)
        end)
        self._helper_ref = nil
    end
    if self._helper_class and self._android then
        pcall(function()
            self._android.jni:context(self._android.app.activity.vm, function(jni)
                jni.env[0].DeleteGlobalRef(jni.env, self._helper_class)
            end)
        end)
        self._helper_class = nil
    end
    self._initialized = false
end

return AndroidMediaSession
