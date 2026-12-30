-- raya.lua without a phone: where the reading begins, what goes back to Raya (luajit dev/test_raya.lua).
local Raya = dofile("raya.lua")
local n = 0
local function eq(a, b, name) n = n + 1; assert(a == b, name .. ": " .. tostring(a) .. " ~= " .. tostring(b)) end

-- Ten words on a page; an xpointer is the number of a word.
local words = {}
for i = 1, 100 do words[i] = "слово" .. i end
local doc = { page = 3 }
function doc:getPageXPointer(p) return tostring((p - 1) * 10 + 1) end
function doc:getPageFromXPointer(x) return math.floor((tonumber(x) - 1) / 10) + 1 end
function doc:getCurrentPage() return self.page end
function doc:getPageCount() return 10 end
function doc:getXPointer() return self:getPageXPointer(self.page) end
function doc:getTextFromXPointers(a, b) return table.concat(words, " ", tonumber(a), tonumber(b)) end

eq(Raya.take(), nil, "no order without Android")
eq(Raya.start({}, doc), "21", "the top of the page")
eq(Raya.start({}, doc, "27"), "27", "the kept place on this page")
eq(Raya.start({}, doc, "44"), "21", "somebody has turned the pages")
local xp, first = Raya.start({ begin = true }, doc, "27")
eq(xp, "1", "from the beginning"); eq(first, true, "the page is turned back")

eq(Raya.start({}, doc, nil, "57"), "21", "KOReader's own page is stronger than the place of Skaz")
doc.page = 1
local far, turned = Raya.start({}, doc, nil, "57")
eq(far, "57", "a new copy goes on where Skaz remembers"); eq(turned, true, "and the page is turned")
eq(Raya.start({ begin = true }, doc, nil, "57"), "1", "asked from the beginning"); eq(Raya.start({}, doc, nil, "мусор"), "1", "a broken place")
doc.page = 3

local s = { xp0 = "85", xp1 = "88" }
local heard = Raya.heard(doc, s)
eq(heard:sub(1, #"слово21 "), "слово21 ", "some pages back")
eq(heard:sub(-#"слово88"), "слово88", "up to the sentence and no further")
eq(Raya.percent(doc, s), 90, "percent"); eq(Raya.percent(doc, nil), 100, "the end"); eq(Raya.percent(doc, {}), 1, "unknown")

local cut = Raya.tail(("жили были "):rep(50), 101)
eq(#cut <= 101, true, "not longer"); eq(cut:sub(1, 2):byte() >= 208, true, "a whole letter")
eq(cut:match("^жили") ~= nil or cut:match("^были") ~= nil, true, "a whole word")
eq(Raya.tail(nil, 10), "", "nothing")

-- Which file an order is for. KOReader opens what it can read; the name of Android 17 it cannot.
local hidden, good = "/mnt/user/0/emulated/0/Download/Raya/Т.epub", "/storage/emulated/0/Download/Raya/Т.epub"
local function on17(p) return p == good end
local function plain(p) return p == good or p == "/storage/emulated/0/b.epub" end
local function turn(...) local t, p = Raya.turn(...); return t .. (p and " " .. p or "") end
eq(turn(hidden, "/storage/emulated/0/b.epub", true, on17), "open " .. good, "KOReader has not found it")
eq(turn(hidden, nil, true, on17), "open " .. good, "from the list of books")
eq(turn(hidden, "/storage/emulated/0/b.epub", false, on17), "open " .. good, "the last book came up instead")
eq(turn(hidden, good, false, on17), "take", "the right book is open")
eq(turn(hidden, good, true, on17), "open " .. good, "the same book once more")
eq(turn(good, "/storage/emulated/0/b.epub", true, plain), "wait", "KOReader opens it itself")
eq(turn(good, good, false, plain), "take", "and it is there")
eq(turn(nil, nil, false, plain), "take", "a file from elsewhere was imported")
eq(turn(nil, nil, true, plain), "wait", "and is being imported")
eq(turn(hidden, nil, true, function() return false end), "wait", "no such file")
print("raya: " .. n .. " checks passed")
