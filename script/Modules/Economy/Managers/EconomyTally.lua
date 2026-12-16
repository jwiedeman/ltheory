local Registry = require("Core.ECS.Registry")
local Items = require("Shared.Registries.Items")
local WorldEvents = require("Shared.Helpers.WorldEvents")
local Economy = require("Modules.Economy.Components")
local InventoryManager = require("Modules.Economy.Managers.InventoryManager")
local AccountManager = require("Modules.Economy.Managers.AccountManager")
local SpawnerSystem = require("Modules.Spawning.Systems.SpawnerSystem")
local PeopleManager = require("Modules.People.Managers.PeopleManager")
local FactionManager = require("Modules.Factions.Managers.FactionManager")
local ProjectManager = require("Modules.Projects.Managers.ProjectManager")
local EconomySystems = require("Modules.Economy.Systems")
local Factions = require("Modules.Factions.Components")
local HistorySampler = require("Shared.History.Sampler")

-- Design: doc/script/economy-sim.md ("What it logs")

---Counts what happens in an economy between two samples of an `EconomySampler`, for balancing it: what
---the stations make and use, what is traded and what traders make on it, what starves the stations,
---why ships wait, ships lost and new, what each kind of job earns, and how evenly wealth and stations
---are spread. It listens to the world's events and reads the economy, and changes nothing in it.
---@class EconomyTally
---@overload fun(self: EconomyTally): EconomyTally class internal
---@overload fun(): EconomyTally class external
local EconomyTally = Class("EconomyTally", function(self)
    -- What each line, captain and ship had at the last sample, so that each counts once.
    ---@type table<ProductionLine, { cycles: integer, running: boolean, time: ProductionTime }>
    self.lines = {}
    ---@type table<EconomyAgentComponent, table<string, number>>
    self.earned = {}
    ---@type table<integer, true>|nil Ships seen, by entity id; nil before the first sample
    self.ships = nil
    -- What the goods a ship carries cost it: ship id -> item id -> { units, value }.
    self.holds = {}
    self:startPeriod()
    self.unsubscribe = {
        WorldEvents:subscribe("Traded", function(e) self:onTraded(e) end),
        WorldEvents:subscribe("ShipLost", function(e) self:onShipLost(e) end),
        WorldEvents:subscribe("StationLost", function() self.stationsLost = self.stationsLost + 1 end),
    }
end)

function EconomyTally:startPeriod()
    ---@type table<string, { units: number, value: number, margin: number, brought: number }> By item
    self.trades = {}
    ---@type table<string, number> "kind,killer's faction" -> ships
    self.losses = {}
    self.stationsLost = 0
end

function EconomyTally:finish()
    for _, unsubscribe in ipairs(self.unsubscribe) do unsubscribe() end
    self.unsubscribe = {}
end

---@param e { buyer: Entity, seller: Entity, item: integer, units: number, price: number }
function EconomyTally:onTraded(e)
    local name = Items:getDefinition(e.item).name
    local trade = self.trades[name]
    if not trade then
        trade = { units = 0, value = 0, margin = 0, brought = 0 }
        self.trades[name] = trade
    end
    trade.units, trade.value = trade.units + e.units, trade.value + e.units * e.price
    if not e.buyer:get(Economy.Marketplace) then
        local hold = self.holds[e.buyer.id] or {}
        self.holds[e.buyer.id] = hold
        local lot = hold[e.item] or { units = 0, value = 0 }
        hold[e.item] = lot
        lot.units, lot.value = lot.units + e.units, lot.value + e.units * e.price
    end
    if not e.seller:get(Economy.Marketplace) then
        local lot = (self.holds[e.seller.id] or {})[e.item]
        local bought = lot and math.min(lot.units, e.units) or 0
        if bought > 0 then
            local cost = lot.value / lot.units
            trade.margin = trade.margin + bought * (e.price - cost)
            lot.units, lot.value = lot.units - bought, lot.value - bought * cost
        end
        -- What it never bought it mined, salvaged or took.
        trade.brought = trade.brought + e.units - bought
    end
end

---@param e { ship: Entity, record: LossRecord }
function EconomyTally:onShipLost(e)
    self.holds[e.ship.id] = nil
    local faction = e.record.killerFaction
    local killer = faction and Registry:hasEntity(faction) and faction:get(Factions.Faction):getName() or "no one"
    local by = self.losses[e.record.kind] or {}
    self.losses[e.record.kind] = by
    by[killer] = (by[killer] or 0) + 1
end

---Why a ship that isn't working waits: nil for one at work.
---@param agent EconomyAgentComponent
---@return string|nil
local function waitsFor(agent)
    local State, job = Enums.EconomyAgentState, agent:getJob()
    if job and job.stage == "park" then return "no work, parking" end
    if agent:getState() == State.Waiting then return agent.resume and "no free port" or "no work" end
    if agent:getState() == State.Idle then return "choosing" end
    return nil
end

---Writes what happened since the last sample, and starts over.
---@param row fun(kind: string, name: string, key: string, value: number)
---@param periodS number Simulated seconds since the last sample
function EconomyTally:sample(row, periodS)
    self:sampleProduction(row, periodS)
    local value, margin = 0, 0
    for name, trade in pairs(self.trades) do
        row("trade", name, "units", trade.units)
        row("trade", name, "value", trade.value)
        row("trade", name, "margin", trade.margin)
        row("trade", name, "brought", trade.brought)
        value, margin = value + trade.value, margin + trade.margin
    end
    row("total", "economy", "traded", value)
    row("total", "economy", "tradeMargin", margin)
    self:sampleShips(row)
    self:sampleWealth(row)
    for _, work in ipairs({ "trade", "mining", "patrol" }) do
        row("unfilled", "board", work, EconomySystems.JobBoard:unfilledValue(work,
            function(key) return EconomySystems.EconomyAgent:claimed(key) end))
    end
    self:startPeriod()
end

---@param row fun(kind: string, name: string, key: string, value: number)
---@param periodS number
function EconomyTally:sampleProduction(row, periodS)
    local made, used = {}, {}
    for _, station in ipairs(SpawnerSystem:getStations()) do
        local entity = station.entity
        local production = Registry:hasEntity(entity) and entity:get(Economy.Production)
        local inventory = production and entity:get(Economy.Inventory)
        local spent, all, short = {}, 0, {}
        for _, line in ipairs(production and production:getLines() or {}) do
            local before = self.lines[line] or { cycles = 0, running = false, time = {} }
            local ended = line.cycles - before.cycles
            -- A cycle takes its inputs when it starts and gives its outputs when it ends.
            local started = ended + (line.running and 1 or 0) - (before.running and 1 or 0)
            for _, stack in ipairs(line.recipe.outputs) do
                local name = Items:getDefinition(stack.item.id).name
                made[name] = (made[name] or 0) + ended * stack.count * line.size
            end
            for _, stack in ipairs(line.recipe.inputs) do
                local name = Items:getDefinition(stack.item.id).name
                used[name] = (used[name] or 0) + started * stack.count * line.size
                -- A sideline waits for what is brought to it: it isn't short of anything.
                if line.waiting == "starved" and not line.recipe.optional and inventory
                    and InventoryManager:count(inventory, stack.item.id) < stack.count * line.size then
                    short[name] = periodS
                end
            end
            local time = {}
            for state, seconds in pairs(line.time) do
                time[state] = seconds
                if not line.recipe.optional then
                    local s = seconds - (before.time[state] or 0)
                    spent[state], all = (spent[state] or 0) + s, all + s
                end
            end
            self.lines[line] = { cycles = line.cycles, running = line.running, time = time }
        end
        for state, seconds in pairs(spent) do
            if all > 0 then row("lines", station.name, state, seconds / all) end
        end
        for name, seconds in pairs(short) do row("short", station.name, name, seconds) end
    end
    for name, units in pairs(made) do row("made", "system", name, units) end
    for name, units in pairs(used) do row("used", "system", name, units) end
end

---@param row fun(kind: string, name: string, key: string, value: number)
function EconomyTally:sampleShips(row)
    local ships, joined, waiting, income = {}, 0, {}, {}
    for _, ship in ipairs(SpawnerSystem:getAgents()) do
        if Registry:hasEntity(ship.entity) then
            ships[ship.entity.id] = true
            if self.ships and not self.ships[ship.entity.id] then joined = joined + 1 end
            local agent = PeopleManager:commandOf(ship.entity, Economy.EconomyAgent)
            local reason = agent and waitsFor(agent)
            if reason then waiting[reason] = (waiting[reason] or 0) + 1 end
        end
    end
    self.ships = ships
    local lost = 0
    for kind, by in pairs(self.losses) do
        for killer, count in pairs(by) do
            row("lost", kind, killer, count)
            lost = lost + count
        end
    end
    row("fleet", "system", "lost", lost)
    row("fleet", "system", "joined", joined)
    row("fleet", "system", "stationsLost", self.stationsLost)
    for reason, count in pairs(waiting) do row("waiting", "ships", reason, count) end
    for _, agent in Registry:view(Economy.EconomyAgent) do
        local before, now = self.earned[agent] or {}, {}
        for job, credits in pairs(agent.earnedBy) do
            now[job] = credits
            income[job] = (income[job] or 0) + credits - (before[job] or 0)
        end
        self.earned[agent] = now
    end
    for job, credits in pairs(income) do row("income", "jobs", job, credits) end
end

---@param row fun(kind: string, name: string, key: string, value: number)
function EconomyTally:sampleWealth(row)
    local stations, owners, seen, held, escrow = {}, {}, {}, {}, 0
    local function partOf(faction)
        if not held[faction.id] then
            held[faction.id] = { name = faction:get(Factions.Faction):getName(), stations = 0, ships = 0 }
        end
        return held[faction.id]
    end
    for _, station in ipairs(SpawnerSystem:getStations()) do
        if Registry:hasEntity(station.entity) then
            stations[#stations + 1] = AccountManager:balanceOf(station.entity)
                + EconomySystems.Marketplace:creditsHeldBy(station.entity, station.entity)
            local faction = FactionManager:factionOf(station.entity)
            if faction then partOf(faction).stations = partOf(faction).stations + 1 end
        end
    end
    for _, ship in ipairs(SpawnerSystem:getAgents()) do
        if Registry:hasEntity(ship.entity) then
            local account = AccountManager:accountOf(ship.entity)
            if account and not seen[account] then
                seen[account] = true
                owners[#owners + 1] = account:getAccountBalance()
            end
            local faction = FactionManager:factionOf(ship.entity)
            if faction then partOf(faction).ships = partOf(faction).ships + 1 end
        end
    end
    for _, part in pairs(held) do
        row("faction", part.name, "stations", part.stations)
        row("faction", part.name, "ships", part.ships)
    end
    -- Credits in no account: what open bids and projects hold.
    for _, marketplace in Registry:view(Economy.Marketplace) do
        for _, bid in ipairs(marketplace:getBids()) do
            escrow = escrow + bid:get(Economy.Quantity):getQuantity() * bid:get(Economy.Price):getPrice()
        end
    end
    for _, project in ipairs(ProjectManager:all()) do escrow = escrow + ProjectManager:dataOf(project).escrow end
    row("total", "economy", "escrow", escrow)
    row("total", "economy", "stationGini", HistorySampler.gini(stations))
    row("total", "economy", "ownerGini", HistorySampler.gini(owners))
end

return EconomyTally
