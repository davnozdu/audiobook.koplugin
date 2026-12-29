-- Names of books as they are said aloud against names of files (luajit dev/test_rayabooks.lua).
local Books = dofile("rayabooks.lua")
local files = {
    "stiven_king-krauch-end-1500915373", "stiven_king-chelovek_kotorij_lyubil_tcveti-1490791807", "richard_metison-dobicha-1503036419",
    "aleksandr_ivanovich_kuprin-granatovij_braslet-1489015486 Гранатовый браслет Александр Куприн", "Достоевский Ф.М. - Идиот", "Преступление и наказание",
    "Глуховский - Метро 2033", "Метро 2034", "Щелкунчик и Мышиный король", "Анна Каренина. Том 1", "Дом, в котором", "Домовой",
    "roald_dal-hozyajka-1497877504", "stiven_king-zemlyanichnaya_vesna-1506524656", "Преступники",
}
local list = {}
for i, f in ipairs(files) do list[i] = { file = i, name = f } end
local n = 0
local function check(query, want)
    local got = Books.pick(query, list)
    n = n + 1
    assert((got and got.file) == want, query .. " → " .. tostring(got and got.name))
end
check("Крауч-Энд", 1); check("крауч энд стивена кинга", 1); check("Человек, который любил цветы", 2); check("добычу Мэтисона", 3); check("добычу", 3)
check("гранатовый браслет", 4); check("Идиота", 5); check("идиота достоевского", 5); check("преступление и наказание", 6)
check("метро 2034", 8); check("метро 2033", 7); check("щелкунчика", 9); check("Анну Каренину", 10); check("домовой", 12)
check("стивена кинга", 1) -- the one read last
check("Роальда Даля", 13); check("хозяйку", 13); check("земляничную весну", 14); check("преступление и наказание", 6)
check("войну и мир", nil); check("", nil); check("колобок", nil)
print("rayabooks: " .. n .. " checks passed")
