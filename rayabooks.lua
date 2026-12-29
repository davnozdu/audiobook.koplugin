--[[--
Finds the book the user has named aloud («Рая, почитай Крауч-Энд») among the files of this device. Names come from
speech recognition and in an oblique case, file names are often transliterated («stiven_king-krauch-end-1500915373.epub»):
both sides are brought to one simple Latin spelling and compared by the beginnings of their words.
--]]

local Books = {
    EXT = { epub = true, fb2 = true, fbz = true, txt = true, pdf = true, djvu = true, mobi = true, azw3 = true, html = true, rtf = true, docx = true, doc = true, chm = true },
    LIMIT = 4000, -- files looked at
    DEPTH = 4,
}

local LATIN = {
    ["а"]="a",["б"]="b",["в"]="v",["г"]="g",["д"]="d",["е"]="e",["ё"]="e",["ж"]="zh",["з"]="z",["и"]="i",["й"]="i",["к"]="k",["л"]="l",["м"]="m",
    ["н"]="n",["о"]="o",["п"]="p",["р"]="r",["с"]="s",["т"]="t",["у"]="u",["ф"]="f",["х"]="h",["ц"]="c",["ч"]="ch",["ш"]="sh",["щ"]="sh",["ъ"]="",
    ["ы"]="i",["ь"]="",["э"]="e",["ю"]="iu",["я"]="ia",
}
local UPPER = { ["Ё"]="ё" }
do
    local up = "АБВГДЕЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ"
    local low = "абвгдежзийклмнопрстуфхцчшщъыьэюя"
    for i = 1, #up, 2 do UPPER[up:sub(i, i + 1)] = low:sub(i, i + 1) end
end

--- One simple Latin spelling, however the word was written.
function Books.plain(text)
    text = (text or ""):lower():gsub("[\208\209][\128-\191]", function(c)
        return LATIN[UPPER[c] or c] or " "
    end)
    text = text:gsub("[\194-\244][\128-\191]*", " ")
    text = text:gsub("shch", "sh"):gsub("sch", "sh"):gsub("tch", "ch"):gsub("kh", "h"):gsub("t[cs]", "c")
        :gsub("ph", "f"):gsub("w", "v"):gsub("[yj]", "i"):gsub("x", "ks")
    text = text:gsub("(%a)%1+", "%1") -- «Анна», «Metison»
    return text
end

local function words(text)
    local out = {}
    for w in Books.plain(text):gmatch("%a+") do if #w >= 2 then out[#out + 1] = w end end
    for w in (text or ""):gmatch("%d+") do if #w <= 4 then out[#out + 1] = w end end
    return out
end

local function same(a, b)
    if a == b then return true end
    if a:match("%d") or b:match("%d") then return false end
    local short = math.min(#a, #b)
    -- Endings differ by the case: «Идиота» is «Идиот», but «дом» is not «домовой».
    if short == 3 then
        local long, stem = #a > 3 and a or b, #a > 3 and b or a
        return long:sub(1, 3) == stem and long:match("^...[aeiou][aeiou]?$") ~= nil -- «Даля» is «Даль», «тома» is «том»
    end
    if short < 4 or math.abs(#a - #b) > 4 then return false end
    -- An ending of a long word may take four letters here: «земляничную», «zemlyanichnaya».
    local need = math.max(4, short - (short >= 10 and 4 or 2))
    return a:sub(1, need) == b:sub(1, need)
end

--- How much of [query] is in [name], 0..1, and which part of [name] that is.
function Books.score(query, name)
    local asked, have = words(query), words(name)
    local all, found, named, used = 0, 0, 0, {}
    for _, q in ipairs(asked) do
        all = all + #q
        for i, h in ipairs(have) do
            if not used[i] and same(q, h) then found = found + #q; used[i] = true; break end
        end
    end
    local total = 0
    for i, h in ipairs(have) do total = total + #h; if used[i] then named = named + #h end end
    if all == 0 then return 0, 0 end
    return found / all, total > 0 and named / total or 0
end

--- The best of [list] ({ file, name }, the most recently read first), or nil. Of equals the one read last.
function Books.pick(query, list)
    local best, best_score, best_part
    for _, item in ipairs(list) do
        local s, part = Books.score(query, item.name)
        if s >= 0.6 and (not best or s > best_score + 0.001 or (s > best_score - 0.001 and part > best_part + 0.15)) then
            best, best_score, best_part = item, s, part
        end
    end
    return best
end

local function base(path) return (path:match("([^/]+)$") or path):gsub("%.[^.]+$", "") end

--- The books read before (with their titles, when KOReader knows them), then the other files of the same folders and
--- of the home folder.
function Books.list()
    local lfs = require("libs/libkoreader-lfs")
    local out, seen, folders, looked = {}, {}, {}, 0
    local function known(file)
        local name = base(file)
        pcall(function()
            local DocSettings = require("docsettings")
            if DocSettings:hasSidecarFile(file) then
                local p = DocSettings:open(file):readSetting("doc_props")
                if p then name = name .. " " .. (p.title or "") .. " " .. (p.authors or "") end
            end
        end)
        return name
    end
    for _, h in ipairs(require("readhistory").hist or {}) do
        if h.file and not seen[h.file] and lfs.attributes(h.file, "mode") == "file" then
            seen[h.file] = true
            out[#out + 1] = { file = h.file, name = known(h.file) }
            local dir = h.file:match("^(.*)/[^/]+$")
            if dir and not folders[dir] then folders[dir] = true; folders[#folders + 1] = dir end
        end
    end
    local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if home and not folders[home] then folders[#folders + 1] = home end
    local been = {}
    local function scan(dir, depth)
        if been[dir] or depth > Books.DEPTH or looked > Books.LIMIT then return end
        been[dir] = true
        local ok, iter, obj = pcall(lfs.dir, dir)
        if not ok then return end
        for f in iter, obj do
            looked = looked + 1
            if looked > Books.LIMIT then return end
            if f:sub(1, 1) ~= "." and not f:match("%.sdr$") then
                local path = dir .. "/" .. f
                local ext = f:match("%.([^.]+)$")
                if ext and (Books.EXT[ext:lower()] or f:lower():match("%.fb2%.zip$")) then
                    if not seen[path] then seen[path] = true; out[#out + 1] = { file = path, name = base(f) } end
                elseif lfs.attributes(path, "mode") == "directory" then
                    scan(path, depth + 1)
                end
            end
        end
    end
    for _, dir in ipairs(folders) do scan(dir, 1) end
    return out
end

return Books
