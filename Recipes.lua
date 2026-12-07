-- ProfPath recipes: player's professions, learned recipes, and normalized recipe lists.
local _, ns = ...
local R = {}
ns.Recipes = R

local function charKey() return (UnitName("player") or "?") .. "-" .. (GetRealmName() or "?") end

function R.char()
    local key = charKey()
    ProfPathDB.chars[key] = ProfPathDB.chars[key] or { learned = {}, live = {}, skill = {} }
    return ProfPathDB.chars[key]
end

-- Several skill lines share a name (e.g. 165 and 2945 "Leatherworking"); use the one with recipes.
local recipeCount
local function countRecipes()
    if recipeCount then return recipeCount end
    recipeCount = {}
    for _, d in pairs(ns.Data.recipes) do recipeCount[d[1]] = (recipeCount[d[1]] or 0) + 1 end
    return recipeCount
end

local function skillLineByName(name)
    local best, bestN = nil, 0
    for id, n in pairs(ns.Data.skillLines) do
        local c = countRecipes()[id] or 0
        if n == name and c > bestN then best, bestN = id, c end
    end
    return best
end

local function hasRecipes(skillLine) return skillLine and (countRecipes()[skillLine] or 0) > 0 end
function R.invalidateCounts() recipeCount = nil end -- after ns.Data changes (tests)

-- List of { name, skillLine, rank, max } for the player's crafting professions.
function R.professions()
    local list, seen = {}, {}
    local function add(name, rank, max, skillLine)
        if not name or seen[name] then return end
        if not hasRecipes(skillLine) then skillLine = skillLineByName(name) end
        local hasLive = next(R.char().live[name] or {}) ~= nil
        if not (hasRecipes(skillLine) or hasLive) then return end -- gathering, weapon skills, etc.
        seen[name] = true
        list[#list + 1] = { name = name, skillLine = skillLine, rank = rank, max = max }
    end
    if GetProfessions and GetProfessionInfo then
        -- GetProfessions returns nil for slots you don't have (e.g. 1, 2, nil, nil, nil, 6), so check
        -- every slot instead of stopping at the first gap.
        local res = { pcall(GetProfessions) }
        if res[1] then
            for i = 2, 8 do
                local idx = res[i]
                if idx then
                    local name, _, rank, max, _, _, skillLine = GetProfessionInfo(idx)
                    add(name, rank, max, skillLine)
                end
            end
        end
    end
    if #list == 0 and GetNumSkillLines and GetSkillLineInfo then
        for i = 1, GetNumSkillLines() do
            local name, isHeader, _, rank, _, _, max = GetSkillLineInfo(i)
            if not isHeader then add(name, rank, max) end
        end
    end
    -- Last resort: whatever the profession window last reported.
    for name, s in pairs(R.char().skill) do add(name, s.rank, s.max, s.skillLine) end
    table.sort(list, function(x, y) return x.name < y.name end)
    return list
end

-- Gathering professions you have: { mining = rank, herbalism = rank, skinning = rank }.
-- Matched by skill line ID, so it works in every client language.
function R.gatherSkills()
    local out = {}
    local G = ns.Gather
    if not (G and GetProfessions and GetProfessionInfo) then return out end
    local res = { pcall(GetProfessions) }
    if not res[1] then return out end
    for i = 2, 8 do
        local idx = res[i]
        if idx then
            local _, _, rank, _, _, _, skillLine = GetProfessionInfo(idx)
            local kind = skillLine and G.lines[skillLine]
            if kind then out[kind] = math.max(out[kind] or 0, rank or 0) end
        end
    end
    return out
end

-- Per-unit value of an item you would gather yourself, or nil if you can't. Planning a gathering
-- profession itself (Mining): its ore is always available, the recipes' skill gates it.
function R.gatherValue(itemID, skills, planningLine)
    local g = ns.Gather and ns.Gather.items[itemID]
    if not g then return nil end
    local kind = g[1]
    local own = planningLine and ns.Gather.lines[planningLine] == kind
    if not own and (skills[kind] or -1) < g[2] then return nil end
    local sell = ns.Prices.vendorSell(itemID)
    return math.max(sell or 0, 1), kind
end

-- ---------- live capture from the profession window ----------

local DIFF = { [0] = "orange", [1] = "yellow", [2] = "green", [3] = "gray" }

local function currentLine()
    local T = C_TradeSkillUI
    if T.GetBaseProfessionInfo then
        local ok, info = pcall(T.GetBaseProfessionInfo)
        if ok and type(info) == "table" and info.professionName then
            return info.professionName, info.skillLevel, info.maxSkillLevel, info.professionID
        end
    end
    if T.GetTradeSkillLine then
        local ok, id, name, rank, max = pcall(T.GetTradeSkillLine)
        if ok and name then return name, rank, max, id end
    end
end

local function schematic(id)
    local T = C_TradeSkillUI
    if not T.GetRecipeSchematic then return end
    local ok, s = pcall(T.GetRecipeSchematic, id, false)
    if not ok or type(s) ~= "table" then return end
    local reagents = {}
    for _, slot in ipairs(s.reagentSlotSchematics or {}) do
        local r = slot.reagents and slot.reagents[1]
        if r and r.itemID and (slot.quantityRequired or 0) > 0 then
            reagents[#reagents + 1] = { r.itemID, slot.quantityRequired }
        end
    end
    return reagents, s.outputItemID, s.quantityMin
end

function R.captureWindow()
    local T = C_TradeSkillUI
    if not (T and T.GetAllRecipeIDs and T.GetRecipeInfo) then return end
    local name, rank, max, lineID = currentLine()
    if not name then return end
    local c = R.char()
    local line = hasRecipes(lineID) and lineID or skillLineByName(name)
    if not line then return end -- gathering profession window (e.g. Skinning): nothing to craft
    -- Someone else's profession (a link in chat, a guild member, an NPC): not yours, so don't read it.
    -- Otherwise their recipes count as known and the plan skips learning them.
    for _, f in ipairs({ "IsTradeSkillLinked", "IsTradeSkillGuild", "IsNPCCrafting", "IsTradeSkillGuildMember" }) do
        if T[f] then
            local ok, yes = pcall(T[f])
            if ok and yes then return end
        end
    end
    if GetProfessions and GetProfessionInfo then -- and the skill must be yours
        local res = { pcall(GetProfessions) }
        for i = 2, 8 do
            if res[1] and res[i] then
                local pName, _, pRank = GetProfessionInfo(res[i])
                if pName == name and pRank and rank and pRank ~= rank then return end
            end
        end
    end
    c.skill[name] = { rank = rank, max = max, skillLine = line, t = time() }
    -- You just opened this profession's window: show it in ProfPath too (once per opening).
    if R.switchOnOpen then c.selectedProf, R.switchOnOpen = name, false end
    local learned, live = {}, {}
    local mismatches = 0
    -- GetAllRecipeIDs also returns recipes of other professions; keep only this skill line's.
    local function inLine(id)
        local d = ns.Data.recipes[id]
        if d then return d[1] == line end
        if T.IsRecipeInSkillLine then
            local ok, yes = pcall(T.IsRecipeInSkillLine, id, lineID)
            return ok and yes
        end
        return false
    end
    for _, id in ipairs(T.GetAllRecipeIDs() or {}) do
        local ok, info = pcall(T.GetRecipeInfo, id)
        if ok and info and not info.isGatheringRecipe and inLine(id) then
            if info.learned then learned[id] = true end
            local color = DIFF[info.relativeDifficulty]
            local data = ns.Data.recipes[id]
            if data and color and rank then
                local r = { minSkill = data[2], yellow = data[3], gray = data[4] }
                local expect = rank >= r.gray and "gray" or rank >= (r.yellow + r.gray) / 2 and "green"
                    or rank >= r.yellow and "yellow" or "orange"
                if expect ~= color then mismatches = mismatches + 1 end
            elseif not data and color then
                local reagents, product, qty = schematic(id)
                if reagents and #reagents > 0 then
                    live[id] = { name = info.name, color = color, atSkill = rank, reagents = reagents,
                        productID = product, productQty = qty or 1, learned = info.learned }
                end
            end
        end
    end
    if not next(learned) and not next(live) then return end -- the list is still loading: try again later
    c.learned[name] = learned
    c.live[name] = live
    c.mismatches = c.mismatches or {}
    c.mismatches[name] = mismatches
    if ns.requestRecalc then ns.requestRecalc() end
end

-- ---------- normalized recipes for the optimizer ----------

-- Rough thresholds from a single colour reading, for recipes missing from the static data.
local function estimate(color, s)
    if color == "orange" then return s + 5, s + 25 end
    if color == "yellow" then return s, s + 15 end
    if color == "green" then return s - 10, s + 5 end
    return s - 20, s
end

-- ---------- profession ranks ----------
-- Classic values; replaced by what the trainer shows once it lists the rank (Capture.lua).
R.RANKS = {
    { name = "Apprentice", cap = 75, req = 1, level = 5, cost = 10 },
    { name = "Journeyman", cap = 150, req = 50, level = 10, cost = 500 },
    { name = "Expert", cap = 225, req = 125, level = 20, cost = 10000 },
    { name = "Artisan", cap = 300, req = 200, level = 35, cost = 50000 },
}

-- Ranks to train to plan up to `want`, in order, and the highest cap reachable. Stops at a rank
-- your character level does not allow yet. Each entry: name, cap, req (skill), level, cost, estimated.
function R.rankPath(prof, want, playerLevel)
    local cap = prof.max or 75
    local list, blocked = {}, nil
    local captured = ProfPathDB.ranks and ProfPathDB.ranks[prof.name] or {}
    for _, rk in ipairs(R.RANKS) do
        if rk.cap > cap and want > cap then
            local c = captured[rk.name]
            -- ranks from a book (Expert First Aid, Cooking): level and price from the game data
            local src = R.RANK_SOURCES[prof.name] and R.RANK_SOURCES[prof.name][rk.name]
            local known = src and src.book
            local e = { name = rk.name, cap = rk.cap, req = c and c.req or rk.req,
                level = c and c.level or known and src.level or rk.level,
                cost = c and c.cost or known and src.cost or rk.cost, estimated = c == nil and not known }
            if playerLevel and playerLevel < e.level then blocked = e; break end
            list[#list + 1] = e
            cap = rk.cap
        end
    end
    return list, cap, blocked
end

-- ---------- where the trainers are ----------
-- World position of a map point: continent and yards, so distances can be compared.
local function worldPos(mapID, x, y)
    if not (mapID and x and y and C_Map and C_Map.GetWorldPosFromMapPos and CreateVector2D) then return nil end
    local ok, cont, pos = pcall(C_Map.GetWorldPosFromMapPos, mapID, CreateVector2D(x, y))
    if not ok or not cont or not pos then return nil end
    local wx, wy = pos:GetXY()
    return cont, wx, wy
end

local function playerWorldPos()
    if not (C_Map and C_Map.GetBestMapForUnit) then return nil end
    local map = C_Map.GetBestMapForUnit("player")
    local p = map and C_Map.GetPlayerMapPosition and C_Map.GetPlayerMapPosition(map, "player")
    if not p then return nil end
    local x, y = p:GetXY()
    return worldPos(map, x, y)
end

local RANK_CAP = {}
for _, rk in ipairs(R.RANKS) do RANK_CAP[rk.name] = rk.cap end

-- All known trainers for a profession on your side: the built-in list (Data/Trainers.lua, from
-- Wowhead) merged with trainers you have opened (what you saw in game wins).
local function knownTrainers(profName)
    local faction = UnitFactionGroup and UnitFactionGroup("player") or nil
    local side = faction == "Alliance" and 1 or faction == "Horde" and 2 or nil
    local out, byKey = {}, {}
    for _, row in ipairs(ns.TrainerData and ns.TrainerData[profName] or {}) do
        if not side or row[4] == 0 or row[4] == side then
            local loc = { npc = row[2], title = row[3], mapID = row[5], zone = row[6], x = row[7] / 100, y = row[8] / 100,
                cap = row[9], static = true }
            byKey[row[2]] = loc
            out[#out + 1] = loc
        end
    end
    for _, seen in pairs(ProfPathDB.trainerLocs and ProfPathDB.trainerLocs[profName] or {}) do
        if not (faction and seen.faction and seen.faction ~= faction) then
            local loc = byKey[seen.npc]
            if loc then -- same NPC: keep the list's title/cap, add what we saw
                loc.ranks, loc.visited = seen.ranks, true
                if seen.x then loc.mapID, loc.x, loc.y, loc.zone = seen.mapID, seen.x, seen.y, seen.zone end
            else
                local copy = {}
                for k, v in pairs(seen) do copy[k] = v end
                copy.visited = true
                out[#out + 1] = copy
            end
        end
    end
    return out
end

-- Trainers for a profession (and rank, if given), best first:
--   * for a rank: trainers seen teaching it in game, then those whose title says they teach it;
--     trainers whose title shows a lower rank are left out;
--   * nearest on your continent first, then everything else.
-- Returns a list of { loc, dist } (dist in yards, nil if on another continent or unknown).
function R.trainersFor(profName, rankName, forRecipe)
    local need = rankName and RANK_CAP[rankName]
    local pc, px, py = playerWorldPos()
    local list = {}
    -- A rank the usual trainers don't teach (First Aid, Cooking): only its own NPC, plus any trainer
    -- actually seen offering it in game. A book rank has no trainer at all.
    local special = rankName and not forRecipe and R.RANK_SOURCES[profName] and R.RANK_SOURCES[profName][rankName]
    local trainers = knownTrainers(profName)
    if special then
        local src = R.rankSource(profName, rankName)
        if src.loc then trainers[#trainers + 1] = { npc = src.loc.npc, mapID = src.loc.mapID, x = src.loc.x,
            y = src.loc.y, zone = src.loc.zone, title = src.quest and ("quest: " .. src.quest) or "",
            ranks = { [rankName] = true } } end
    end
    for _, loc in ipairs(trainers) do
        -- forRecipe: a trainer seen offering the rank training need not teach that rank's recipes
        -- (a Journeyman trainer can list Expert), so only its title counts.
        local seenTeaches = rankName and not forRecipe and loc.ranks and loc.ranks[rankName]
        local titleOk = not special and (not need or (loc.cap or 0) == 0 or loc.cap >= need)
        if seenTeaches or titleOk then
            local c, wx, wy = worldPos(loc.mapID, loc.x, loc.y)
            local dist = (pc and c == pc) and math.sqrt((wx - px) ^ 2 + (wy - py) ^ 2) or nil
            -- Trainers known to teach it (seen in game, or by title) come first, nearest first;
            -- trainers of unknown rank after them.
            local tier = (seenTeaches or (need and (loc.cap or 0) >= need)) and 0 or 1
            list[#list + 1] = { loc = loc, dist = dist, tier = tier, seen = seenTeaches and true or false }
        end
    end
    table.sort(list, function(a, b)
        if a.tier ~= b.tier then return a.tier < b.tier end
        if (a.dist ~= nil) ~= (b.dist ~= nil) then return a.dist ~= nil end
        if a.dist and b.dist and a.dist ~= b.dist then return a.dist < b.dist end
        if a.seen ~= b.seen then return a.seen end -- same distance: the one you saw teach it
        return (a.loc.zone or "") .. a.loc.npc < (b.loc.zone or "") .. b.loc.npc
    end)
    return list
end

-- ---------- ranks that trainers don't teach ----------
-- First Aid and Cooking trainers only teach Apprentice and Journeyman (seen in game: Arnok, Mary Edras,
-- Nissa Firestone and Thamner Pol list nothing past Journeyman). Expert comes from a book sold by
-- vendors (item IDs from the game data); Artisan from a quest giver or a single master trainer.
-- npc coordinates are a fallback: Questie's spawn data replaces them when it is installed.
R.RANK_SOURCES = {
    ["First Aid"] = {
        -- level 1: the books and their spells have no level requirement in the game data
        Expert = { book = 16084, bookName = "Expert First Aid - Under Wraps", level = 1, cost = 10000,
            sellers = { Alliance = "Deneb Walker in Stromgarde (Arathi Highlands)",
                Horde = "Balai Lok'Wein in Brackenwall Village (Dustwallow Marsh)" } },
        Artisan = { quest = "Triage", npcs = {
            Alliance = { npcID = 12939, npc = "Doctor Gustaf VanHowzen", mapID = 1445, x = 0.678, y = 0.488, zone = "Dustwallow Marsh" },
            Horde = { npcID = 12920, npc = "Doctor Gregory Victor", mapID = 1417, x = 0.734, y = 0.368, zone = "Arathi Highlands" } } },
    },
    Cooking = {
        Expert = { book = 16072, bookName = "Expert Cookbook", level = 1, cost = 10000,
            sellers = { Alliance = "cooking supply vendors such as Shandrina (Ashenvale) or Kriggon Talsone (Westfall)",
                Horde = "cooking supply vendors such as Wulan (Desolace)" } },
        Artisan = { npcs = {
            any = { npcID = 8125, npc = "Dirge Quikcleave", mapID = 1446, x = 0.526, y = 0.282, zone = "Tanaris" } } },
    },
}

-- Where an NPC stands, from Questie's database when installed: { mapID, x, y, zone } or nil.
local function questieSpawn(npcID)
    local QDB = _G.LibQuestieDB
    if not (QDB and QDB.Npc and QDB.Npc.Get) then return nil end
    local ok, spawns = pcall(QDB.Npc.Get, npcID, "spawns")
    for areaID, points in pairs(ok and type(spawns) == "table" and spawns or {}) do
        local z = ns.Zones and ns.Zones[areaID]
        local p = type(points) == "table" and points[1]
        if z and p and p[1] and p[2] and p[1] >= 0 then
            return { mapID = z[1], x = p[1] / 100, y = p[2] / 100, zone = z[2] }
        end
    end
end

-- How a rank is learned when it isn't from the usual trainers, or nil (normal trainer rank).
-- Returns { book, bookName, sellers (text) } or { quest, loc (the NPC, for a waypoint) }.
function R.rankSource(profName, rankName)
    local src = R.RANK_SOURCES[profName] and R.RANK_SOURCES[profName][rankName]
    if not src then return nil end
    local faction = UnitFactionGroup and UnitFactionGroup("player") or nil
    if src.book then
        return { book = src.book, bookName = src.bookName,
            sellers = src.sellers and (src.sellers[faction] or src.sellers.Alliance) }
    end
    local n = src.npcs[faction] or src.npcs.any or src.npcs.Alliance
    local loc = { npc = n.npc, npcID = n.npcID, mapID = n.mapID, x = n.x, y = n.y, zone = n.zone }
    local q = questieSpawn(n.npcID)
    if q then loc.mapID, loc.x, loc.y, loc.zone = q.mapID, q.x, q.y, q.zone end
    return { quest = src.quest, loc = loc }
end

-- One line on where to get a rank: "the book X from a vendor", "the quest Y from Z", or "a trainer".
function R.rankWhere(profName, rankName)
    local s = R.rankSource(profName, rankName)
    if not s then return "a trainer" end
    if s.book then return ("the book \"%s\", sold by vendors"):format(s.bookName) end
    if s.quest then return ("the quest \"%s\" from %s, %s"):format(s.quest, s.loc.npc, s.loc.zone) end
    return ("%s, %s"):format(s.loc.npc, s.loc.zone)
end

-- Lowest trainer rank that can teach a recipe needing `skill`: a trainer teaches recipes below its
-- cap (Journeyman, cap 150, up to skill 149; skill 150 needs an Expert). nil = any trainer.
function R.rankForSkill(skill)
    for _, rk in ipairs(R.RANKS) do
        if (skill or 0) < rk.cap then return rk.name end
    end
    return R.RANKS[#R.RANKS].name
end

-- Best trainer: loc, distance.
function R.trainerFor(profName, rankName)
    local first = R.trainersFor(profName, rankName)[1]
    if first then return first.loc, first.dist end
end

function R.trainerText(loc, dist)
    if not loc then return nil end
    local s = loc.x and loc.y and ("%s, %s (%.1f, %.1f)"):format(loc.npc, loc.zone, loc.x * 100, loc.y * 100)
        or ("%s, %s"):format(loc.npc, loc.zone)
    if dist then
        s = s .. (dist < 60 and ", right here" or (", about %d yd away"):format(math.floor(dist / 10 + 0.5) * 10))
    end
    return s
end

-- Map pin on a trainer: TomTom if loaded, otherwise the game's own waypoint.
function R.waypoint(loc)
    if not (loc and loc.mapID and loc.x and loc.y) then return false end
    if TomTom and TomTom.AddWaypoint then
        pcall(TomTom.AddWaypoint, TomTom, loc.mapID, loc.x, loc.y, { title = loc.npc, persistent = false })
        return true
    end
    if C_Map and C_Map.SetUserWaypoint and UiMapPoint and UiMapPoint.CreateFromCoordinates then
        local ok = pcall(function()
            C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(loc.mapID, loc.x, loc.y))
            if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then C_SuperTrack.SetSuperTrackedUserWaypoint(true) end
        end)
        return ok
    end
    return false
end

-- ---------- vendors ----------
-- Vendors selling crafting materials: an optional built-in list (ns.VendorData) merged
-- with vendors you have opened (Capture.lua). Only vendors friendly or neutral to your faction.

local function vendorsSelling(itemID)
    local faction = UnitFactionGroup and UnitFactionGroup("player") or nil
    local side = faction == "Alliance" and 1 or faction == "Horde" and 2 or nil
    local VD = ns.VendorData
    local out, seenIDs = {}, {}
    for _, id in ipairs(VD and VD.items[itemID] or {}) do
        local n = VD.npcs[id]
        if n and (not side or n[2] == 0 or n[2] == side) then
            seenIDs[id] = true
            out[#out + 1] = { npcID = id, npc = n[1], mapID = n[3], x = n[4] / 100, y = n[5] / 100,
                zone = ns.Recipes.mapName(n[3]) }
        end
    end
    -- Questie's database, when it is installed: who sells the item and where they stand. Read at
    -- runtime from the player's own Questie; nothing of it is shipped with ProfPath.
    for _, loc in ipairs(R.questieVendors(itemID, faction)) do
        if not seenIDs[loc.npcID] then
            seenIDs[loc.npcID] = true
            out[#out + 1] = loc
        end
    end
    for _, v in pairs(ProfPathDB and ProfPathDB.vendorLocs or {}) do
        if v.items and v.items[itemID] and not (v.npcID and seenIDs[v.npcID])
            and not (faction and v.faction and v.faction ~= faction) then
            out[#out + 1] = { npcID = v.npcID, npc = v.npc, mapID = v.mapID, x = v.x, y = v.y, zone = v.zone, visited = true }
        end
    end
    return out
end

-- Vendors of an item from Questie's database (LibQuestieDB), friendly to `faction`; cached per item
-- for the session. Empty when Questie isn't installed or its database can't be read.
local questieCache = {}
function R.questieVendors(itemID, faction)
    local key = itemID .. ":" .. tostring(faction)
    if questieCache[key] then return questieCache[key] end
    local out = {}
    local QDB = _G.LibQuestieDB
    if QDB and QDB.Item and QDB.Npc and QDB.Item.Get and QDB.Npc.Get then
        local letter = faction == "Alliance" and "A" or faction == "Horde" and "H" or nil
        local ok, vendors = pcall(QDB.Item.Get, itemID, "vendors")
        for _, npcID in ipairs(ok and type(vendors) == "table" and vendors or {}) do
            local ok2, friendly = pcall(QDB.Npc.Get, npcID, "friendlyToFaction")
            friendly = ok2 and friendly or nil
            if friendly and (not letter or friendly:find(letter, 1, true)) then
                local _, spawns = pcall(QDB.Npc.Get, npcID, "spawns")
                local _, name = pcall(QDB.Npc.Get, npcID, "name")
                for areaID, points in pairs(type(spawns) == "table" and spawns or {}) do
                    local z = ns.Zones and ns.Zones[areaID]
                    local p = type(points) == "table" and points[1]
                    if z and p and p[1] and p[2] and p[1] >= 0 then
                        out[#out + 1] = { npcID = npcID, npc = type(name) == "string" and name or "Vendor",
                            mapID = z[1], x = p[1] / 100, y = p[2] / 100, zone = z[2], questie = true }
                        break
                    end
                end
            end
        end
    end
    if QDB then questieCache[key] = out end -- not cached before Questie has loaded
    return out
end

-- Map name for a uiMapID (game API, else the zone table).
function R.mapName(mapID)
    local info = C_Map and C_Map.GetMapInfo and mapID and C_Map.GetMapInfo(mapID)
    if info and info.name then return info.name end
    for _, z in pairs(ns.Zones or {}) do if z[1] == mapID then return z[2] end end
    return "?"
end

-- Vendors that sell an item, nearest first: list of { loc, dist } (dist nil off your continent).
function R.vendorsFor(itemID)
    local pc, px, py = playerWorldPos()
    local list = {}
    for _, loc in ipairs(vendorsSelling(itemID)) do
        local c, wx, wy = worldPos(loc.mapID, loc.x, loc.y)
        local dist = (pc and c == pc) and math.sqrt((wx - px) ^ 2 + (wy - py) ^ 2) or nil
        list[#list + 1] = { loc = loc, dist = dist }
    end
    table.sort(list, function(a, b)
        if (a.dist ~= nil) ~= (b.dist ~= nil) then return a.dist ~= nil end
        if a.dist and b.dist and a.dist ~= b.dist then return a.dist < b.dist end
        return (a.loc.zone or "") .. a.loc.npc < (b.loc.zone or "") .. b.loc.npc
    end)
    return list
end

-- ---------- auction houses ----------
-- Auctioneers friendly to you: from Questie's database when it is installed (one pass over its
-- NPCs, a few hundred per frame, once per session) plus auction houses you have opened (Capture.lua).
local ahQuestie, ahBusy
local function playerLetter()
    local faction = UnitFactionGroup and UnitFactionGroup("player") or nil
    return faction, faction == "Alliance" and "A" or faction == "Horde" and "H" or nil
end

local function scanQuestieAuctioneers()
    if ahQuestie or ahBusy then return end
    local QDB = _G.LibQuestieDB
    local flags = QDB and QDB.Enum and QDB.Enum.npcFlags
    local band = bit and bit.band
    if not (QDB and QDB.Npc and QDB.Npc.Get and QDB.Npc.GetAllIds and flags and flags.AUCTIONEER and band) then return end
    local okIds, ids = pcall(QDB.Npc.GetAllIds)
    if not okIds or type(ids) ~= "table" then return end
    ahBusy = true
    local _, letter = playerLetter()
    local out, i = {}, 1
    local function chunk()
        local stop = math.min(i + 399, #ids)
        for k = i, stop do
            local id = ids[k]
            local ok, f = pcall(QDB.Npc.Get, id, "npcFlags")
            if ok and type(f) == "number" and band(f, flags.AUCTIONEER) ~= 0 then
                local _, friendly = pcall(QDB.Npc.Get, id, "friendlyToFaction")
                if type(friendly) == "string" and (not letter or friendly:find(letter, 1, true)) then
                    local loc = questieSpawn(id)
                    if loc then
                        local _, name = pcall(QDB.Npc.Get, id, "name")
                        loc.npcID, loc.npc, loc.questie = id, type(name) == "string" and name or "Auctioneer", true
                        out[#out + 1] = loc
                    end
                end
            end
        end
        i = stop + 1
        if i <= #ids then
            if C_Timer and C_Timer.After then C_Timer.After(0, chunk) else return chunk() end
        else
            ahQuestie, ahBusy = out, nil
            if ns.requestRedraw then ns.requestRedraw() end
        end
    end
    chunk()
end

-- Auction houses, nearest first: list of { loc, dist }, and true while Questie is still being read.
function R.auctioneersFor()
    scanQuestieAuctioneers()
    local faction = playerLetter()
    local pc, px, py = playerWorldPos()
    local list, seen = {}, {}
    local function add(loc)
        local key = (loc.npcID or loc.npc) .. "@" .. tostring(loc.mapID)
        if seen[key] then return end
        seen[key] = true
        local c, wx, wy = worldPos(loc.mapID, loc.x, loc.y)
        list[#list + 1] = { loc = loc, dist = (pc and c == pc) and math.sqrt((wx - px) ^ 2 + (wy - py) ^ 2) or nil }
    end
    for _, a in pairs(ProfPathDB and ProfPathDB.ahLocs or {}) do
        if not (faction and a.faction and a.faction ~= faction) then
            add({ npcID = a.npcID, npc = a.npc, mapID = a.mapID, x = a.x, y = a.y, zone = a.zone, visited = true })
        end
    end
    for _, loc in ipairs(ahQuestie or {}) do add(loc) end
    table.sort(list, function(a, b)
        if (a.dist ~= nil) ~= (b.dist ~= nil) then return a.dist ~= nil end
        if a.dist and b.dist and a.dist ~= b.dist then return a.dist < b.dist end
        return (a.loc.zone or "") .. a.loc.npc < (b.loc.zone or "") .. b.loc.npc
    end)
    return list, ahBusy or false
end

-- Vendor for each of `itemIDs`: one stop where it's not much further. A vendor that sells all of
-- them wins when it's at most 300 yards further than the closest vendor of each item.
-- Returns { [itemID] = { loc, dist } } (missing when no vendor is known).
function R.vendorPlan(itemIDs)
    local best, lists = {}, {}
    for _, id in ipairs(itemIDs) do
        lists[id] = R.vendorsFor(id)
        best[id] = lists[id][1]
    end
    if #itemIDs < 2 then return best end
    local function key(l) return (l.npcID or l.npc) .. "@" .. l.mapID end
    local count, entry = {}, {}
    for _, id in ipairs(itemIDs) do
        for _, v in ipairs(lists[id]) do
            local k = key(v.loc)
            count[k] = (count[k] or 0) + 1
            entry[k] = entry[k] or v
        end
    end
    local stop
    for k, n in pairs(count) do
        local v = entry[k]
        if n == #itemIDs and v.dist then
            local ok = true
            for _, id in ipairs(itemIDs) do
                local b = best[id]
                if b and b.dist and v.dist > b.dist + 300 then ok = false end
            end
            if ok and (not stop or v.dist < stop.dist) then stop = v end
        end
    end
    if stop then for _, id in ipairs(itemIDs) do best[id] = stop end end
    return best
end

-- ---------- trainer recipes the trainer has not shown yet ----------
-- Trainers only list recipes up to your current rank, so recipes past the cap have no captured
-- cost. Required skill: from your trainer data, gear is learnable at yellow minus the yellow-gray
-- gap (Light Leather Pants: yellow 100, gray 130, needs 70); materials (gap 10 or less) at yellow.
local function estimateReq(r)
    local gap = r.gray - r.yellow
    return gap <= 10 and r.yellow or (r.yellow - gap)
end

-- Cost: from captured trainer costs near that skill; above the highest captured skill, scaled
-- up with the square of the skill (trainer prices climb steeply).
local function costModel(prof)
    local rows, byName = {}, ProfPathDB.trainer[prof.name] or {}
    for _, v in pairs(byName) do
        if type(v) == "table" and v.req and v.cost and v.cost > 0 then rows[#rows + 1] = v end
    end
    local maxReq = 0
    for _, v in ipairs(rows) do maxReq = math.max(maxReq, v.req) end
    local function median(list)
        if #list == 0 then return nil end
        table.sort(list)
        return list[math.floor((#list + 1) / 2)]
    end
    return function(req)
        if #rows == 0 then return math.max(100, math.floor(2000 * (req / 150) ^ 2)) end
        if req <= maxReq then
            local near = {}
            for _, v in ipairs(rows) do if math.abs(v.req - req) <= 15 then near[#near + 1] = v.cost end end
            local m = median(near)
            if m then return m end
        end
        local top = {}
        for _, v in ipairs(rows) do if v.req >= maxReq - 10 then top[#top + 1] = v.cost end end
        return math.floor(median(top) * math.max(1, (req / math.max(maxReq, 1)) ^ 2))
    end
end

-- Recipe name in the client's language (the data has English names), for display and for
-- matching what trainers list.
local spellName = C_Spell and C_Spell.GetSpellName or (GetSpellInfo and function(id) return (GetSpellInfo(id)) end)
local function localName(id, english)
    local n = spellName and spellName(id)
    return (type(n) == "string" and n ~= "") and n or english
end

-- Learn cost and required skill for an unlearned recipe: recipe item (AH or vendor price, item's
-- required skill) or trainer (captured cost and requirement). Cost nil = unknown.
local function learnInfo(prof, id, name)
    local ri = ns.Data.recipeItems[id]
    local t = ProfPathDB.trainer[prof.name]
    local te = t and (t[name] or (ns.Data.recipes[id] and t[ns.Data.recipes[id][8]]))
    if type(te) == "number" then te = { cost = te } end -- older saved format
    local cost, req, source
    if te then cost, req, source = te.cost, te.req, { kind = "trainer" } end
    if ri then
        local v = ns.Prices.vendorBuy(ri[1])
        local ah = ns.Prices.ahUnit(ri[1])
        local itemCost = (v and ah) and math.min(v, ah) or v or ah
        if itemCost and (not cost or itemCost < cost) then
            cost, req = itemCost, ri[2]
            source = { kind = "item", itemID = ri[1], from = (v and (not ah or v <= ah)) and "vendor" or "AH" }
        end
        req = req or ri[2]
    end
    return cost, req, source
end

-- ---------- specializations and tools ----------

-- Do you know this spell (a specialization such as Tribal Leatherworking or Armorsmith)?
local function knowsSpell(spellID)
    if C_SpellBook and C_SpellBook.IsSpellKnown then
        local ok, known = pcall(C_SpellBook.IsSpellKnown, spellID)
        if ok and known then return true end
    end
    if IsPlayerSpell then
        local ok, known = pcall(IsPlayerSpell, spellID)
        if ok and known then return true end
    end
    return false
end
R.knowsSpell = knowsSpell

local function inBags(itemID)
    local count = (C_Item and C_Item.GetItemCount) or GetItemCount
    return count and (count(itemID) or 0) > 0
end

-- Cheapest way to get one of an item: vendor, auction house, or crafting it from a recipe in the
-- data (one level: its materials at vendor/AH prices). Returns cost, "vendor"|"AH"|"craft", or nil.
local makers -- [itemID] = recipe data rows that create it (built once)
local function itemCost(itemID)
    if not makers then
        makers = {}
        for _, d in pairs(ns.Data.recipes) do
            if d[5] then makers[d[5]] = makers[d[5]] or {}; table.insert(makers[d[5]], d) end
        end
    end
    local best, how
    local v = ns.Prices.vendorBuy(itemID)
    if v then best, how = v, "vendor" end
    local ah = ns.Prices.ahUnit(itemID)
    if ah and (not best or ah < best) then best, how = ah, "AH" end
    for _, d in ipairs(makers[itemID] or {}) do
        local c, rg = 0, d[7]
        for i = 1, #rg, 2 do
            local u = ns.Prices.vendorBuy(rg[i]) or ns.Prices.ahUnit(rg[i])
            if not u then c = nil; break end
            c = c + u * rg[i + 1]
        end
        if c and (not best or c / (d[6] or 1) < best) then best, how = c / (d[6] or 1), "craft" end
    end
    return best, how
end

-- Per tool category: do you carry one, and what does the cheapest one cost? Cached per build
-- (many recipes share a tool), cleared at the start of every R.build.
local toolCache = {}
local function toolStatus(c)
    local s = toolCache[c]
    if s then return s end
    local items = ns.Data.toolItems and ns.Data.toolItems[c] or {}
    s = { name = ns.Data.toolNames and ns.Data.toolNames[c] or "a tool" }
    for _, id in ipairs(items) do if inBags(id) then s.have = true end end
    if not s.have then
        for _, id in ipairs(items) do
            local cost, how = itemCost(id)
            if cost and (not s.cost or cost < s.cost) then s.cost, s.how, s.itemID = cost, how, id end
        end
    end
    toolCache[c] = s
    return s
end

-- For a recipe's required tools: which you lack, and what getting them costs.
-- Returns missing = { {name, cost, how, itemID}, ... }, totalCost (nil if one has no known cost).
function R.toolsNeeded(recipeID)
    local cats = ns.Data.tools and ns.Data.tools[recipeID]
    if not cats then return nil end
    local missing, total = {}, 0
    for _, c in ipairs(cats) do
        local s = toolStatus(c)
        if not s.have then
            missing[#missing + 1] = s
            total = (total and s.cost) and total + s.cost or nil
        end
    end
    if #missing == 0 then return nil end
    return missing, total
end

-- Returns recipes, info = { unknownLearn = n, estimated = n, noLearnedData = bool }
function R.build(prof)
    local c = R.char()
    local learned = c.learned[prof.name]
    local info = { unknownLearn = 0, estimated = 0, estimatedLearn = 0, specSkipped = 0, cooldownSkipped = 0,
        toolSkipped = 0, noLearnedData = learned == nil,
        trainerSeen = ProfPathDB.trainerSeen[prof.name] ~= nil, mismatches = c.mismatches and c.mismatches[prof.name] }
    learned = learned or {}
    local list = {}
    local estCost = costModel(prof)
    toolCache = {} -- bags and prices may have changed since the last build
    for id, d in pairs(ns.Data.recipes) do
        -- Keep learned gray recipes: they can still craft intermediates for other recipes.
        if d[1] == prof.skillLine and (d[4] > (prof.rank or 0) or learned[id]) then
            local reagents = {}
            local rg = d[7]
            for i = 1, #rg, 2 do reagents[#reagents + 1] = { rg[i], rg[i + 1] } end
            local r = { id = id, name = localName(id, d[8]), minSkill = d[2], yellow = d[3], gray = d[4],
                productID = d[5], productQty = d[6] or 1, reagents = reagents, learned = learned[id] == true,
                focus = ns.Data.focus and ns.Data.focus[id], castTime = ns.Data.castTime and ns.Data.castTime[id] }
            local ri = ns.Data.recipeItems[id]
            local skip
            -- Long cooldown (transmutes, Mooncloth): never a leveling step; still a known producer.
            if ns.Data.cooldown and ns.Data.cooldown[id] then
                r.noLevel, r.cooldown = true, ns.Data.cooldown[id]
                if not r.learned then skip = true; info.cooldownSkipped = info.cooldownSkipped + 1 end
            end
            -- Specialization recipe you can't learn (e.g. Tribal Leatherworking without that spec).
            if not skip and not r.learned and ri and (ri[3] or 0) ~= 0 and not knowsSpell(ri[3]) then
                skip = true
                info.specSkipped = info.specSkipped + 1
            end
            -- Starter recipes come with the profession.
            if not skip and not r.learned and ns.Data.autoLearn and ns.Data.autoLearn[id] then
                r.learned = true
            end
            -- Tools you don't carry: the cheapest way to get them is a one-time cost of this recipe.
            if not skip then
                local missing, toolCost = R.toolsNeeded(id)
                if missing then
                    if toolCost then
                        r.toolCost, r.toolsMissing = toolCost, missing
                    else
                        skip = true
                        info.toolSkipped = info.toolSkipped + 1
                    end
                end
            end
            if skip then r = nil end
            if r and not r.learned then
                local cost, req, source = learnInfo(prof, id, r.name)
                -- No recipe item and no trainer entry: a trainer recipe the trainer could not show yet
                -- (needs a higher rank, or the trainer was never visited). Estimate it. If the trainer
                -- was visited and should have listed it (within your current cap), it is a drop or
                -- quest recipe: leave it unknown.
                if not cost and not ns.Data.recipeItems[id] then
                    local er = estimateReq(r)
                    if not info.trainerSeen or er > (prof.max or 0) then
                        cost, req = estCost(er), er
                        source = { kind = "trainer", estimated = true }
                        info.estimatedLearn = info.estimatedLearn + 1
                    end
                end
                r.learnCost, r.learnSource, r.learnReq = cost, source, req
                if req and req > r.minSkill then r.minSkill = req end
                if not cost then info.unknownLearn = info.unknownLearn + 1 end
            end
            if r then list[#list + 1] = r end
        end
    end
    for id, l in pairs(c.live[prof.name] or {}) do
        if not ns.Data.recipes[id] and l.color ~= "gray" then
            local y, g = estimate(l.color, l.atSkill or prof.rank or 1)
            local r = { id = id, name = l.name, minSkill = 0, yellow = y, gray = g, productID = l.productID,
                productQty = l.productQty, reagents = l.reagents, learned = l.learned, estimated = true }
            if not r.learned then
                local cost, req, source = learnInfo(prof, id, r.name)
                r.learnCost, r.minSkill, r.learnSource, r.learnReq = cost, req or 0, source, req
                if not cost then info.unknownLearn = info.unknownLearn + 1 end
            end
            info.estimated = info.estimated + 1
            list[#list + 1] = r
        end
    end
    table.sort(list, function(a, b) return a.id < b.id end) -- deterministic tie-breaks
    return list, info
end

-- Items worth pricing: reagents, products and recipe items of recipes that can give points
-- between rank and target, plus reagents of learned recipes that make one of those reagents
-- (intermediates such as cured hides), followed down the chain.
function R.itemsToPrice(recipes, rank, target)
    local set, out = {}, {}
    local function add(id) if id and not set[id] then set[id] = true; out[#out + 1] = id end end
    local makers = {}
    for _, r in ipairs(recipes) do
        if r.learned and r.productID then makers[r.productID] = makers[r.productID] or {}; table.insert(makers[r.productID], r) end
    end
    -- users[itemID] = recipes (that can give points) whose cost depends on the item
    local users = {}
    local function use(id, root)
        if not id then return end
        add(id)
        users[id] = users[id] or {}
        users[id][#users[id] + 1] = root
    end
    local function addReagents(r, root, seen)
        if seen[r] then return end
        seen[r] = true
        for _, rg in ipairs(r.reagents) do
            use(rg[1], root)
            for _, m in ipairs(makers[rg[1]] or {}) do addReagents(m, root, seen) end
        end
    end
    for _, r in ipairs(recipes) do
        local ri = ns.Data.recipeItems[r.id]
        -- Unlearned with no trainer cost and no recipe item: cannot be learned, so not worth scanning.
        local learnable = r.learned or r.learnCost or ri
        local relevant = learnable and r.gray > (rank or 0) and (r.minSkill or 0) < (target or math.huge)
        if relevant then
            addReagents(r, r, {})
            use(r.productID, r)
            if not r.learned and ri then use(ri[1], r) end
        end
    end
    -- Scan items of learned recipes first (they set the price bar others are pruned against),
    -- then items used by many recipes.
    local learnedItem = {}
    for id, us in pairs(users) do
        for _, r in ipairs(us) do if r.learned then learnedItem[id] = true end end
    end
    table.sort(out, function(a, b)
        if (learnedItem[a] or false) ~= (learnedItem[b] or false) then return learnedItem[a] == true end
        local na, nb = #(users[a] or {}), #(users[b] or {})
        if na ~= nb then return na > nb end
        return a < b
    end)
    return out, users
end
