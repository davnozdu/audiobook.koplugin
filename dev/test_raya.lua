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

local s = { xp0 = "85", xp1 = "88" }
local heard = Raya.heard(doc, s)
eq(heard:sub(1, #"слово21 "), "слово21 ", "some pages back")
eq(heard:sub(-#"слово88"), "слово88", "up to the sentence and no further")
eq(Raya.percent(doc, s), 90, "percent"); eq(Raya.percent(doc, nil), 100, "the end"); eq(Raya.percent(doc, {}), 1, "unknown")

local cut = Raya.tail(("жили были "):rep(50), 101)
eq(#cut <= 101, true, "not longer"); eq(cut:sub(1, 2):byte() >= 208, true, "a whole letter")
eq(cut:match("^жили") ~= nil or cut:match("^были") ~= nil, true, "a whole word")
eq(Raya.tail(nil, 10), "", "nothing")
print("raya: " .. n .. " checks passed")
