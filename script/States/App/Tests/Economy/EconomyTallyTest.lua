-- Checks what an economy run logs for balancing (`EconomySampler` with its `EconomyTally`): what a
-- station is said to have made and used is what its stores gained and lost, a starved line names what
-- it is short of, a trader's margin is what it sold for over what it paid, what a ship never bought
-- counts as brought, and every row of the CSV has its five fields, whatever the names.
-- Logs each failed check and ends with a failure exit code.
--
-- Run: LTHEORY_BACKGROUND=1 ./bin/ltr.exe Economy/EconomyTallyTest
local Application = require("States.Application")
local Entity = require("Core.ECS.Entity")
local Economy = require("Modules.Economy.Components")
local EconomySampler = require("Modules.Economy.Managers.EconomySampler")
local ProductionSystem = require("Modules.Economy.Systems.ProductionSystem")
local InventoryManager = require("Modules.Economy.Managers.InventoryManager")
local SpawnerSystem = require("Modules.Spawning.Systems.SpawnerSystem")
local WorldEvents = require("Shared.Helpers.WorldEvents")
local Items = require("Shared.Registries.Items")
require("Shared.Definitions.ItemDefs")
local Recipes = require("Shared.Definitions.RecipeDefs")
local ProductionModules = require("Shared.Definitions.ProductionModuleDefs")

---@class EconomyTallyTest: Application
local EconomyTallyTest = Subclass("EconomyTallyTest", Application)

function EconomyTallyTest:check(ok, what, ...)
    if ok then
        self.passed = self.passed + 1
    else
        self.failed = self.failed + 1
        Log.Error("EconomyTallyTest: " .. what .. " failed", ...)
    end
end

function EconomyTallyTest:onInit()
    self.passed, self.failed = 0, 0
    local recipe = Recipes.IronRefinery
    local station = Entity.Create("Works", Economy.Inventory(1e9),
        Economy.Production({ { module = ProductionModules.Smelter, recipe = recipe, size = 2 } }, 1e6))
    local inventory = station:get(Economy.Inventory)
    local comma
    for id = 1, Items:getItemCount() do
        if Items:getDefinition(id).name:find(",") then comma = id end
    end
    self:check(comma, "some item's name has a comma")
    InventoryManager:add(inventory, comma, 1)

    local getStations = SpawnerSystem.getStations
    SpawnerSystem.getStations = function() return { { entity = station, name = "Works, North" } } end
    local path = os.tmpname()
    local sampler = EconomySampler({ csvPath = path, tally = true })
    sampler:sample(0)

    -- Enough for ten cycles; the line runs out and starves.
    local fed, gained, lost = {}, {}, {}
    for _, stack in ipairs(recipe.inputs) do
        fed[stack.item.id] = stack.count * 2 * 10
        InventoryManager:add(inventory, stack.item.id, fed[stack.item.id])
    end
    local now, running = 0, 0
    for _ = 1, 5 do
        -- Some samples fall in the middle of a cycle, which has taken its inputs and made nothing yet.
        for _ = 1, math.ceil(recipe.duration * 2.5) do
            ProductionSystem:update(1)
            now = now + 1
        end
        if station:get(Economy.Production):getLines()[1].running then running = running + 1 end
        sampler:sample(now)
    end
    self:check(running > 0, "a sample falls in the middle of a cycle")
    for id, count in pairs(fed) do lost[Items:getDefinition(id).name] = count - InventoryManager:count(inventory, id) end
    for _, stack in ipairs(recipe.outputs) do
        gained[Items:getDefinition(stack.item.id).name] = InventoryManager:count(inventory, stack.item.id)
    end

    -- A ship buys ten at 5, then sells twelve at 8: ten at a margin of 3, two it found itself.
    local item = recipe.outputs[1].item
    local ship, market = Entity.Create("Ship"), Entity.Create("Market", Economy.Marketplace())
    WorldEvents:report("Traded", { buyer = ship, seller = market, item = item.id, units = 10, price = 5 })
    sampler:sample(now + 1)
    WorldEvents:report("Traded", { buyer = market, seller = ship, item = item.id, units = 12, price = 8 })
    sampler:sample(now + 2)
    sampler:finish()
    SpawnerSystem.getStations = getStations
    self:check(not WorldEvents:heard("ShipLost"), "a finished tally listens no more")

    local sums, bad, short, sawComma = {}, 0, 0, false
    for line in io.lines(path) do
        if line:sub(1, 1) ~= "#" then
            local _, commas = line:gsub(",", "")
            if commas ~= 4 then bad = bad + 1 end
            if line:find(Items:getDefinition(comma).name:gsub(",", " "), 1, true) then sawComma = true end
            local kind, name, key, value = line:match("^[%d.]+,([^,]*),([^,]*),([^,]*),([%d.-]+)$")
            if kind then
                sums[kind .. "/" .. key] = (sums[kind .. "/" .. key] or 0) + tonumber(value)
                if kind == "short" and name == "Works  North" then short = short + 1 end
            end
        end
    end
    os.remove(path)
    self:check(bad == 0, "every row has five fields (%d have not)", bad)
    self:check(sawComma, "the item with a comma in its name is logged")
    for name, count in pairs(gained) do
        self:check(count > 0 and sums["made/" .. name] == count, "%s made is what the stores gained (%s, %s)", name,
            tostring(sums["made/" .. name]), count)
    end
    for name, count in pairs(lost) do
        self:check(count > 0 and sums["used/" .. name] == count, "%s used is what the stores lost (%s, %s)", name,
            tostring(sums["used/" .. name]), count)
    end
    self:check(short > 0, "the starved line says what it is short of")
    self:check(sums["trade/units"] == 22, "both trades are counted (%s units)", tostring(sums["trade/units"]))
    self:check(sums["trade/margin"] == 30, "the margin is 10 units at 3 (%s)", tostring(sums["trade/margin"]))
    self:check(sums["trade/brought"] == 2, "two units were never bought (%s)", tostring(sums["trade/brought"]))

    Log.Info("EconomyTallyTest: %d checks passed, %d failed", self.passed, self.failed)
    self:quit(self.failed == 0 and Core.ExitCode.Success or Core.ExitCode.Failure)
end

return EconomyTallyTest
